//! - Store global state
//! - The main loop
//! - Job/Request scheduling

const Server = @This();

const std = @import("std");
const assert = std.safety.assert;
const hooks_mod = @import("../hooks.zig");

const ls_kit = @import("ls-kit");

const lsp = ls_kit.lsp;
const types = lsp.types;
const capabilities = ls_kit.capabilities;
const settings = ls_kit.settings;
const DocumentStore = ls_kit.DocumentStore;
const Asta = ls_kit.Asta;
const offsets = ls_kit.offsets;
const tracy = @import("tracy");
const InternPool = ls_kit.asta.InternPool;
const DiagnosticsCollection = ls_kit.DiagnosticsCollection;
const request_ids = @import("../util/request_ids.zig");
const logkv = @import("../util/logkv.zig");
const registry = @import("registry.zig");
const cancel = @import("cancel.zig");
const FeatureContext = @import("../features/FeatureContext.zig");
const lifecycle = @import("lifecycle.zig");
const jsonrpc = @import("transport.zig");
const builtin = @import("builtin");
const build_options = @import("build_options");
const autofix = @import("../features/autofix.zig");
const BuildOnSaveSupport = @import("../build_system_support/protocol.zig").BuildOnSaveSupport;

const diagnostics_gen = ls_kit.diagnostics;

pub const Workspace = @import("Workspace.zig");
const WorkspaceStore = @import("WorkspaceStore.zig");
const Preopen = @import("Preopen.zig");
const ClientChannel = @import("ClientChannel.zig");
const Progress = @import("Progress.zig");

const loop_log = std.log.scoped(.ls_loop);
const configuration_log = std.log.scoped(.ls_configuration);
const show_log = std.log.scoped(.ls_transport);
const settings_log = std.log.scoped(.ls_settings);

// public fields
io: std.Io,
allocator: std.mem.Allocator,
settings_manager: *settings.Manager,
document_store: DocumentStore,
transport: ?*lsp.Transport = null,
offset_encoding: offsets.Encoding = .@"utf-16",
status: Status = .uninitialized,
/// Set when `shutdown` is handled. From then on the server stops *announcing*
/// anything (`window/showMessage`, progress, `publishDiagnostics`, server→client
/// requests): the client asked the server to stop and the document set is about
/// to be torn down, so any further output describes state that is going away.
/// Responses are still written, because the protocol requires the response to
/// `shutdown` itself and an `InvalidRequest` answer for requests that arrive
/// after it.
///
/// Atomic because in-flight `wait_group` tasks read it from other threads while
/// the loop thread sets it.
client_writes_closed: std.atomic.Value(bool) = .init(false),

// private fields
wait_group: std.Io.Group = .init,
/// The thread running `loop`, set for the duration of the loop. Serialized
/// messages are drained and then processed on this thread; see
/// `assertLoopThread`.
loop_thread: ?std.Thread.Id = null,
/// Number of `workspace/configuration` requests sent so far. Loop-thread only:
/// the three sites that touch the configuration round (`initialized`,
/// `workspace/didChangeConfiguration`, the configuration response) are all
/// `.serialized`.
config_request_seq: u64 = 0,
/// Whether a `workspace/configuration` request is waiting for its response.
/// Loop-thread only, like `config_request_seq`.
config_request_in_flight: bool = false,
/// A change arrived while a request was in flight, so exactly one more request
/// is needed once the current one is answered. Loop-thread only.
config_request_pending: bool = false,
/// Set by the reader lane after it has answered a `shutdown` request and
/// enqueued the in-order marker. The lane has already closed the write gate and
/// written the response; moving `status` (and therefore the validation gate) is
/// left to the loop thread. Monotonic.
shutdown_observed: std.atomic.Value(bool) = .init(false),
/// Published by `initializedHandler`'s exit `defer` (success or failure) via
/// `publishInitializedObserved`. The reader lane answers a `shutdown` request
/// at receipt only when this bit is set: a `shutdown` read before it
/// is queued normally, without the lane consuming it. Loop→lane only, like
/// `shutdown_observed` is lane→loop; it is not `status` and no other worker
/// reads it. `.release` store / `.acquire` load.
initialized_observed: std.atomic.Value(bool) = .init(false),
/// In-flight request cancellation. The reader lane writes it (registers
/// at read time, applies cancels at receipt), workers read it (the
/// post-handler verdict), and workers plus the loop's disposal sites remove entries.
/// Mutex-protected; ownership and lifetime rules live in `cancel.zig`.
cancel_table: cancel.Table,
/// How many `.concurrent` requests the loop has spawned, so tests can
/// prove the pre-dispatch cancellation skip never spawned the task. It counts the messages the loop
/// classified as cancellable, not successful registrations: `register` can
/// degrade to `null` on OOM, and that request still dispatches
/// un-cancellable. Loop-thread only — the loop is the only writer, so no
/// atomics are needed. The harness reads it after `run()` returns.
requests_dispatched: usize = 0,
/// Test observation hooks; see `TestHooks`. Installed and cleared by
/// `test/harness/loop.zig`; production code never reads them.
test_hooks: TestHooks = .{},
ip: InternPool = undefined,
/// Stores messages that should be displayed with `window/showMessage` once the server has been initialized.
pending_show_messages: std.ArrayList(types.window.ShowMessageParams) = .empty,
client_capabilities: capabilities.ClientCapabilities = .{},
diagnostics_collection: DiagnosticsCollection,
/// Gated client-write chokepoint for component-originated traffic
/// (notifications, server→client requests). Components hold a
/// `*ClientChannel`; the server owns the value, so it outlives every
/// holder (`destroy` cancels the groups before teardown).
channel: ClientChannel,
/// Work-done progress surface; components hold a `*Progress`.
progress: Progress,
workspaces: WorkspaceStore = .{},
/// One cancellable background walk per registered workspace. Loop-owned like
/// `workspaces`; `destroy` cancels and waits for it before the store deinits.
preopen: Preopen,

pub const Error = FeatureContext.Error;

pub const Status = enum {
    /// the server has not received a `initialize` request
    uninitialized,
    /// the server has received a `initialize` request and is awaiting the `initialized` notification
    initializing,
    /// the server has been initialized and is ready to received requests
    initialized,
    /// the server has been shutdown and can't handle any more requests
    shutdown,
    /// the server is received a `exit` notification and has been shutdown
    exiting_success,
    /// the server is received a `exit` notification but has not been shutdown
    exiting_failure,
};

/// Builds the request-scoped view handed to feature implementations.
pub fn featureContext(server: *Server, arena: std.mem.Allocator) FeatureContext {
    return .{
        .io = server.io,
        .allocator = server.allocator,
        .arena = arena,
        .document_store = &server.document_store,
        .ip = &server.ip,
        .settings = &server.settings_manager.settings,
        .client_capabilities = &server.client_capabilities,
        .offset_encoding = server.offset_encoding,
        .diagnostics_collection = &server.diagnostics_collection,
        .progress = &server.progress,
    };
}

pub fn initAsta(server: *Server, arena: std.mem.Allocator, handle: ?*DocumentStore.Handle) Asta {
    return server.featureContext(arena).initAsta(handle);
}

pub fn generateDiagnostics(server: *Server, handle: *DocumentStore.Handle) void {
    if (!server.client_capabilities.supports_publish_diagnostics) return;
    const do = struct {
        fn do(param_server: *Server, param_handle: *DocumentStore.Handle) std.Io.Cancelable!void {
            const ctx = param_server.featureContext(param_server.allocator);
            return diagnostics_gen.generateProjectDiagnostics(ctx, param_handle);
        }
    }.do;
    server.wait_group.async(server.io, do, .{ server, handle });
}

pub fn createResolvedSettings(settings_manager: *const settings.Manager) DocumentStore.ResolvedSettings {
    return .{
        .self_file_path = settings_manager.self_file_path,
        .zig_exe_path = settings_manager.settings.zig_exe_path,
        .zig_lib_dir = settings_manager.zig_lib_dir,
        .builtin_path = settings_manager.settings.builtin_path,
        .bss_check = settings_manager.bss_check,
        .environ_map = settings_manager.environ_map,
        .global_cache_dir = settings_manager.global_cache_dir,
        .wasi_preopens = settings_manager.wasi_preopens,
        .disable_notifications = settings_manager.settings.disable_notifications,
        .disable_compilations = settings_manager.settings.disable_compilations,
        .disable_aira = settings_manager.settings.disable_aira,
    };
}

/// Loads the frontend settings (file or system defaults) into the manager and
/// shows load failures. Bootstrap-time, loop-thread: failures queue as
/// `window/showMessage` while the server is `.uninitialized` and are delivered
/// when `initialize` is handled.
pub fn loadFrontendSettings(server: *Server, maybe_settings_path: ?[]const u8) error{ Canceled, OutOfMemory }!void {
    var loaded = try server.settings_manager.loadValues(server.allocator, maybe_settings_path);
    defer loaded.deinit(server.allocator);
    for (loaded.messages) |msg| {
        server.showMessage(.Error, "{s}", .{msg});
    }
}

/// Resolves the manager's pending changes and applies them: shows validation
/// messages, publishes the resolved settings into the document store, and
/// invalidates/regenerates what the changes affect.
/// Loop-thread policy: message queueing and the `.initialized` gates read
/// `server.status`.
pub fn resolveAndApply(server: *Server) error{ Canceled, OutOfMemory }!void {
    var result = try server.settings_manager.resolveSettings(server.allocator);
    defer result.deinit(server.allocator);

    for (result.messages) |msg| {
        server.showMessage(.Error, "{s}", .{msg});
    }

    const new_zig_exe_path: bool = result.did_change.zig_exe_path;
    const new_zig_lib_path: bool = result.did_change.zig_lib_path;
    const new_force_autofix: bool = result.did_change.force_autofix;
    const disable_compilations_did_change: bool = result.did_change.disable_compilations;

    server.document_store.settings = Server.createResolvedSettings(server.settings_manager);

    if (server.status == .initialized and DocumentStore.supports_build_system) {
        if (new_zig_exe_path or new_zig_lib_path) {
            // Snapshot under the store mutex: `wait_group` workers can insert
            // into `build_files` (build-file loads) while this loop runs.
            var build_file_uris = try server.document_store.snapshotBuildFileUris(server.allocator);
            defer build_file_uris.deinit(server.allocator);
            for (build_file_uris.items) |build_file_uri| {
                server.document_store.invalidateBuildFile(build_file_uri, .other);
            }
        }
        if (disable_compilations_did_change) {
            for (server.workspaces.values()) |wrkspc| {
                const bld_doc_uri = wrkspc.buildFileUri() orelse continue;
                const bld_doc = server.document_store.getBuildFile(bld_doc_uri) orelse continue;
                try bld_doc.triggerRedoCompilation(&server.document_store);
            }
        }
    }

    if (server.status == .initialized and
        (new_zig_exe_path or new_zig_lib_path) and
        server.client_capabilities.supports_publish_diagnostics)
    {
        // Snapshot under the store mutex: `wait_group` workers can insert into
        // `handles` (lazy loads) while diagnostics are regenerated below.
        var handles_snapshot = try server.document_store.snapshotHandles(server.allocator);
        defer handles_snapshot.deinit(server.allocator);
        for (handles_snapshot.items) |handle| {
            if (!handle.isLspSynced()) continue;
            server.generateDiagnostics(handle);
        }
    }

    // <---------------------------------------------------------->
    //  don't modify settings after here, only show messages
    // <---------------------------------------------------------->

    check: {
        if (!std.process.can_spawn) break :check;
        if (server.status != .initialized) break :check;

        // TODO there should a way to suppress this message
        if (server.settings_manager.zig_info == null) {
            server.showMessage(.Warning, "The `zig` executable could not be found.", .{});
        } else if (server.settings_manager.zig_lib_dir == null) {
            server.showMessage(.Warning, "The Zig standard library directory could not be resolved.", .{});
        }
    }

    check: {
        if (server.status != .initialized) break :check;

        switch (server.settings_manager.bss_check) {
            .pending, .success => break :check,
            .failure_self_exe_path_null => {
                server.showMessage(
                    .Warning,
                    "Zigscient: build system: could not determine the path to the server executable; build-system support is unavailable.",
                    .{},
                );
            },
            .failure_unsupported_zig_version => {
                const zig_version = server.settings_manager.zig_info.?.version;

                server.showMessage(
                    .Warning,
                    "Zigscient: build system: unsupported Zig version `{f}`. Minimum supported Zig version is {q}.",
                    .{ zig_version, build_options.minimum_runtime_zig_version_string },
                );
            },
            .failure_unsupported_config_format => {
                const zig_version = server.settings_manager.zig_info.?.version;

                server.showMessage(
                    .Warning,
                    "Zigscient: build system: Zig `{f}` writes build configurations in a format this Zigscient cannot read (built against Zig `{f}`); build-system support is unavailable. Check for a newer Zigscient version.",
                    .{ zig_version, builtin.zig_version },
                );
            },
        }
    }

    if (server.settings_manager.settings.enable_build_on_save orelse false) {
        if (!BuildOnSaveSupport.isSupportedComptime()) {
            // This message is not very helpful but it relatively uncommon to happen anyway.
            settings_log.info("'enable_build_on_save' is ignored because build-on-save is not supported by this build of the server", .{});
        } else if (server.status == .initialized and (server.settings_manager.settings.zig_exe_path == null or server.settings_manager.zig_lib_dir == null)) {
            settings_log.warn("'enable_build_on_save' is ignored because Zig could not be found", .{});
        } else if (server.status == .initialized and !server.client_capabilities.supports_publish_diagnostics) {
            settings_log.warn("'enable_build_on_save' is ignored because it is not supported by {s}", .{server.client_capabilities.client_name orelse "your editor"});
        } else if (server.status == .initialized and server.settings_manager.bss_check != .success) {
            settings_log.warn("'enable_build_on_save' is ignored because the Build System check failed", .{});
        } else if (server.status == .initialized and server.settings_manager.zig_info != null) {
            switch (BuildOnSaveSupport.isSupportedRuntime(server.settings_manager.zig_info.?.version)) {
                .supported => {},
                .invalid_linux_kernel_version => |*utsname_release| settings_log.warn("build-on-save cannot run in watch mode because the Linux version '{s}' could not be parsed", .{std.mem.sliceTo(utsname_release, 0)}),
                .unsupported_linux_kernel_version => |kernel_version| settings_log.warn("build-on-save cannot run in watch mode because it is not supported by Linux '{f}' (requires at least {f})", .{ kernel_version, BuildOnSaveSupport.minimum_linux_version }),
                .unsupported_zig_version => settings_log.warn("build-on-save cannot run in watch mode because it is not supported on {t} with Zig {f} (requires ≥ {f})", .{ builtin.os.tag, server.settings_manager.zig_info.?.version, BuildOnSaveSupport.minimum_zig_version }),
                .unsupported_os => settings_log.warn("build-on-save cannot run in watch mode because it is not supported on {t}", .{builtin.os.tag}),
            }
        }
    }

    if (new_force_autofix) {
        switch (autofix.workaround(server.featureContext(server.allocator))) {
            .none => {},
            .unavailable => {
                settings_log.warn("`force_autofix` is ignored because it is not supported by {s}", .{server.client_capabilities.client_name orelse "your editor"});
            },
            .on_save, .will_save_wait_until => |workaround| {
                settings_log.info("autofix workaround enabled: '{t}'", .{workaround});
            },
        }
    }
}

/// Send a `window/showMessage` notification to the client that will display a message in the user interface.
/// Loop-thread policy: the queueing decision reads and writes `status` and
/// `pending_show_messages`, which only the loop thread touches.
pub fn showMessage(
    server: *Server,
    message_type: types.window.MessageType,
    comptime fmt: []const u8,
    args: anytype,
) void {
    var message = server.allocator.print(fmt, args) catch return;
    defer server.allocator.free(message);
    switch (message_type) {
        .Error => show_log.err("{s}", .{message}),
        .Warning => show_log.warn("{s}", .{message}),
        .Info => show_log.info("{s}", .{message}),
        .Log, .Debug => show_log.debug("{s}", .{message}),
        _ => show_log.debug("{s}", .{message}),
    }
    switch (server.status) {
        .uninitialized => {
            server.pending_show_messages.ensureUnusedCapacity(server.allocator, 1) catch return;
            server.pending_show_messages.appendAssumeCapacity(.{
                .type = message_type,
                .message = message,
            });
            // Ownership moved into `pending_show_messages`; clear so the defer above does not free it.
            message = "";
            return;
        },
        .initializing,
        .initialized,
        => {},
        .shutdown,
        .exiting_success,
        .exiting_failure,
        => return,
    }
    server.channel.notify("window/showMessage", types.window.ShowMessageParams{
        .type = message_type,
        .message = message,
    }) catch |err| show_log.warn("failed to show message: {}", .{err});
}

const SupportedRequests = registry.Requests;
const SupportedNotifications = registry.Notifications;

const Message = lsp.Message(SupportedRequests, SupportedNotifications, .{});

/// One decoded client message plus the arena it was parsed into. Ownership moves
/// with the value: the loop hands the arena to the handler (or task) and frees
/// the JSON after the handler returns.
const Inbound = struct {
    message: Message,
    arena: std.heap.ArenaAllocator.State,
    json: []u8,
    /// The cancellation token for this request, registered by the reader lane
    /// at read time; `null` for everything else. The message arena owns
    /// the token and the table only borrows it: whoever owns this `Inbound`
    /// removes the token from the table *before* the arena deinits.
    token: ?*cancel.Token,
};

/// One item in the reader lane's FIFO. The `.shutdown` marker is enqueued
/// by the reader after it has answered the request and before it publishes
/// `shutdown_observed`; entries ahead of it were received before `shutdown`.
const Entry = union(enum) {
    message: Inbound,
    shutdown: void,
};

/// How many messages the reader lane may read ahead of the loop. A drain that
/// outruns this still delays `shutdown` (the reader blocks on `put`); that is
/// the honest residual limit, chosen over an unbounded buffer.
const reader_capacity = 256;

/// The reader lane. Mandatory: `loop` starts it at loop entry and a
/// start failure is fatal, so there is no lane-less mode. It is the only
/// transport reader; it queues entries and exits when the queue is closed or
/// the future is cancelled. `loop`'s `defer stopReader` is the single teardown
/// owner.
const Reader = struct {
    queue: std.Io.Queue(Entry),
    buffer: []Entry,
    /// Owned by the loop thread only (`Future` is not threadsafe, §10.1).
    future: std.Io.Future(LoopError!void),
};

/// Test-facing descriptor for a loop dispatch event. The hooks only need
/// to name a message, so they never see the parsed `Message` or the generated
/// unions.
pub const DispatchEvent = union(enum) {
    /// The reader lane's in-order `shutdown` marker, as the loop applies it.
    shutdown,
    /// A request or notification: the method name. `.other` messages carry
    /// their `method` field here.
    method: []const u8,
    /// A response: its id. A numeric id is formatted into a thread-local
    /// buffer, so the slice is only valid during the hook call.
    response_id: []const u8,
};

/// Comptime-gated test observation hooks, installed by
/// `test/harness/loop.zig`. Every call site is inside `if (hooks_mod.enabled)`,
/// so a production build has no hook branch. Observation only: the hooks may
/// not change any decision.
pub const TestHooks = if (hooks_mod.enabled) struct {
    /// Loop thread: after validation, before the serialized drain /
    /// `wait_group.async`, and for the `.shutdown` marker when the loop
    /// applies it (both from `nextEntry` and from the shutdown-backlog discard path).
    on_dispatch: ?*const fn (ctx: *anyopaque, event: DispatchEvent) void = null,
    on_dispatch_ctx: ?*anyopaque = null,
    /// Reader lane: immediately after it loads `initialized_observed` for a
    /// `shutdown` request. `fast_path` is the decision the lane is about to
    /// make.
    on_shutdown_decision: ?*const fn (ctx: *anyopaque, fast_path: bool) void = null,
    on_shutdown_decision_ctx: ?*anyopaque = null,
    /// Worker or loop thread: immediately after a known request's handler
    /// returns and before the cancellation verdict. Lets the seam test
    /// observe that the verdict runs after the handler, not before it.
    on_handler: ?*const fn (ctx: *anyopaque, method: []const u8) void = null,
    on_handler_ctx: ?*anyopaque = null,
} else struct {};

/// Whether client-bound announcements are closed; see `client_writes_closed`.
pub fn clientWritesClosed(server: *const Server) bool {
    return server.client_writes_closed.load(.acquire);
}

const Dispatch = registry.Dispatch;

fn dispatchOf(msg: Message) Dispatch {
    switch (msg) {
        .request => |request| switch (request.params) {
            .other => return .concurrent,
            inline else => |_, method| return comptime registry.request(@tagName(method)).dispatch,
        },
        .notification => |notification| switch (notification.params) {
            .other => return .concurrent,
            inline else => |_, method| return comptime registry.notification(@tagName(method)).dispatch,
        },
        .response => |response| return (if (response.id != null and response.id.? == .string and
            std.mem.eql(u8, response.id.?.string, request_ids.configuration))
            .serialized
        else
            .concurrent),
    }
}

/// The one predicate for cancellation registration and the `requests_dispatched`
/// counter, so the two cannot drift: known `.concurrent` requests.
/// `.other` requests are answered immediately, so a token would be pure
/// churn; notifications and responses are not requests; the
/// `.serialized`/`.ordered` requests (`initialize`, `shutdown`) are not
/// cancellable here.
fn isCancellableRequest(message: Message) bool {
    return switch (message) {
        .request => |request| switch (request.params) {
            .other => false,
            inline else => |_, method| comptime registry.request(@tagName(method)).dispatch == .concurrent,
        },
        .notification, .response => false,
    };
}

/// Registers the cancel token for a cancellable request in the message arena
/// — the arena owns the token, the table only borrows it; the caller removes
/// it from the table before the arena deinits. `null` on OOM: the request
/// runs un-cancellable, which must never fail the request (accepted residual).
fn registerForCancel(server: *Server, arena: std.mem.Allocator, message: Message) ?*cancel.Token {
    assert(isCancellableRequest(message));
    const request = switch (message) {
        .request => |request| request,
        else => unreachable, // guaranteed by the predicate
    };
    switch (request.params) {
        .other => unreachable, // guaranteed by the predicate
        inline else => |_, method| return server.cancel_table.register(arena, request.id, @tagName(method)),
    }
}

pub const CreateOptions = struct {
    /// An implementation that doesn't support `concurrent` is permitted but will not be able to provide some features like build on save.
    io: std.Io,
    /// Must be thread-safe unless this module is in single_threaded mode or the Io implementation has no parallelism.
    allocator: std.mem.Allocator,
    /// Must be set when running `loop`. Controls how the server will send and receive messages.
    transport: ?*lsp.Transport,
    settings_manager: *settings.Manager,
};

pub fn create(options: CreateOptions) std.mem.Allocator.Error!*Server {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    const io = options.io;
    const allocator = options.allocator;

    const server = try allocator.create(Server);
    errdefer allocator.destroy(server);

    server.* = .{
        .io = io,
        .allocator = allocator,
        .settings_manager = options.settings_manager,
        .document_store = .{
            .io = io,
            .allocator = allocator,
            .settings = undefined, // set below
            .workspaces = &server.workspaces,
            .diagnostics_collection = &server.diagnostics_collection,
            .progress = &server.progress,
            .channel = &server.channel,
        },
        .diagnostics_collection = .{
            .io = io,
            .allocator = allocator,
            .channel = &server.channel,
        },
        .channel = .{
            .io = io,
            .allocator = allocator,
            .gate = &server.client_writes_closed,
        },
        .progress = Progress.init(&server.channel, &server.settings_manager.settings),
        .cancel_table = cancel.Table.init(io, allocator),
        .preopen = Preopen.init(io, allocator),
    };
    server.document_store.settings = createResolvedSettings(server.settings_manager);

    server.ip = try InternPool.init(io, allocator);
    errdefer server.ip.deinit(allocator);

    if (options.transport) |transport| {
        server.setTransport(transport);
    }

    return server;
}

pub fn destroy(server: *Server) void {
    server.wait_group.cancel(server.io);
    // Every token must have left the table by now: workers remove theirs
    // before the arena deinits and the loop's disposal sites remove the
    // rest. `cancel` above blocks until the tasks finished, so a non-zero
    // count here is a forgotten deregistration.
    assert(server.cancel_table.count() == 0);
    server.cancel_table.deinit();
    server.preopen.deinit();
    server.document_store.deinit();
    server.ip.deinit(server.allocator);
    server.workspaces.deinit(server.allocator);
    server.diagnostics_collection.deinit();
    server.client_capabilities.deinit(server.allocator);
    for (server.pending_show_messages.items) |params| server.allocator.free(params.message);
    server.pending_show_messages.deinit(server.allocator);
    server.allocator.destroy(server);
}

pub fn setTransport(server: *Server, transport: *lsp.Transport) void {
    server.transport = transport;
    server.channel.transport = transport;
}

pub fn keepRunning(server: Server) bool {
    switch (server.status) {
        .exiting_success, .exiting_failure => return false,
        else => return true,
    }
}

/// Blocking messages are drained and then processed on the loop thread. The
/// invariants that make the document store safe (no concurrent mutation of
/// `DocumentStore.handles`, `ZigDoc.tree`, or `document_store.settings`) depend
/// on that: see `server-loop-semantics.md` §9.
///
/// When handlers are driven directly (`sendRequestSync`, tests, embedding
/// without `loop`) there is no loop thread, so the assertion is skipped.
pub fn assertLoopThread(server: *const Server) void {
    const loop_thread = server.loop_thread orelse return;
    assert(loop_thread == std.Thread.getCurrentId());
}

pub const LoopError = std.mem.Allocator.Error ||
    std.Io.Cancelable ||
    std.Io.ConcurrentError ||
    std.Io.File.Reader.Error ||
    lsp.BaseProtocolHeader.ParseError ||
    error{ EndOfStream, ParseError };

/// The server's main loop
pub fn loop(server: *Server) LoopError!void {
    assert(server.transport != null);
    assert(server.loop_thread == null); // one loop per server
    server.loop_thread = std.Thread.getCurrentId();
    defer server.loop_thread = null;
    defer server.wait_group.cancel(server.io);

    // The reader lane is mandatory: no reader == no server. One
    // long-lived read-only task is the only transport reader, from before the
    // first message on. It queues messages into a bounded FIFO so a serialized
    // drain can never hide `shutdown` behind a burst of requests or behind a
    // backlog of further serialized messages. It never runs a handler, never
    // touches document state and never writes `status` (its one exception is
    // answering `shutdown` at receipt). A start failure
    // (`error.ConcurrencyUnavailable`) is fatal: it propagates out of `loop`
    // and `main` reports it instead of serving without a reader. `defer
    // stopReader` is the single teardown owner: `nextEntry`/`discardBacklog`
    // never destroy the reader.
    const reader: *Reader = try startReader(server);
    defer stopReader(server, reader);

    while (server.keepRunning()) {
        // The reader publishes `shutdown_observed` only after enqueueing the
        // marker, so once the flag is visible the marker is in the queue. Drop
        // the pre-shutdown backlog instead of running one drain per queued
        // serialized message after the client has stopped.
        if (server.status == .initialized and server.shutdownObserved()) {
            try discardBacklog(server, reader);
            continue;
        }

        var inbound: Inbound = undefined;
        switch (try nextEntry(server, reader)) {
            .shutdown => {
                // The reader lane's in-order marker. It has already answered
                // the request and closed the write gate; only the loop-thread
                // status transition is left.
                server.applyObservedShutdown();
                continue;
            },
            .message => |message| inbound = message,
        }

        // Validate on the loop thread when the message is read, not in the worker
        // that eventually gets to it. The decision must follow receive order: a
        // request read before `shutdown` runs normally even if a worker reaches
        // it afterwards, and a message read after `shutdown` is rejected here,
        // before the drain below, instead of pointlessly waiting for in-flight
        // work and then reporting `InvalidRequest`.
        if (server.validateMessage(inbound.message)) |_| {
            defer server.allocator.free(inbound.json);
            // Cancellation verdict before dispatch: a request cancelled at
            // receipt is answered without spawning the task — the loop-only
            // table could not cover this, because the cancel notification
            // would sit behind the same drain. `disposeInbound` would
            // double-free `json` (the defer above owns it), so the token and
            // the arena are disposed here, in the same order.
            if (inbound.token) |token| {
                if (token.isCancelled()) {
                    loop_log.debug("skipping {f}: cancelled before dispatch", .{fmtMessage(inbound.message)});
                    // Cleanup is a `defer`, not a trailing sequence: `try`
                    // propagates `error.Canceled` in the type even though the
                    // current write path cannot produce it. If that ever
                    // changes, the token must still leave the table (or
                    // `destroy`'s teardown assertion fires) and the arena must
                    // still be freed.
                    defer {
                        server.cancel_table.remove(token);
                        inbound.arena.promote(server.allocator).deinit();
                    }
                    try server.sendErrorMessage(inbound.message, error.RequestCancelled);
                    continue;
                }
            }
            // Test hook: after validation, before the drain and before any
            // dispatch, so a task a probe spawns here is already in
            // `wait_group` when the drain below awaits it.
            if (hooks_mod.enabled) server.reportDispatch(inbound.message);
            switch (dispatchOf(inbound.message)) {
                .concurrent => {
                    // The loop thread is the only writer. Count the
                    // messages the loop classifies as cancellable, so
                    // the harness can prove the skip above never spawned.
                    // Registration may have degraded to `null` on OOM; the
                    // count is "would have been cancellable", not "registered".
                    if (isCancellableRequest(inbound.message)) server.requests_dispatched += 1;
                    server.wait_group.async(server.io, processMessageInTask, .{ server, inbound.arena, inbound.message, inbound.token });
                },
                .serialized, .ordered => |dispatch| {
                    const start = std.Io.Timestamp.now(server.io, .awake);
                    if (dispatch == .serialized) {
                        if (inbound.message == .notification and
                            inbound.message.notification.params == .@"textDocument/didChange")
                        {
                            if (server.document_store.getHandle(inbound.message.notification.params.@"textDocument/didChange".textDocument.uri)) |handle| {
                                handle.setChangePending(true);
                            }
                        }
                        try server.document_store.maker_run_group.await(server.io);
                        try server.wait_group.await(server.io);
                        server.wait_group = .init;
                    }
                    const drained_at = std.Io.Timestamp.now(server.io, .awake);

                    // The message and everything the handler allocates live in
                    // this arena. The defer is scoped to this branch, so the
                    // slow log below still reads a live message.
                    var arena_allocator = inbound.arena.promote(server.allocator);
                    defer arena_allocator.deinit();

                    try server.processMessageReportError(arena_allocator.allocator(), inbound.message, inbound.token);

                    const handled_ns = std.Io.Timestamp.now(server.io, .awake).nanoseconds - start.nanoseconds;
                    const waited_ns = drained_at.nanoseconds - start.nanoseconds;
                    // Debug-only, so an editor session can be profiled after the fact
                    // without changing behavior. 1ms threshold keeps it quiet.
                    if (handled_ns > std.time.ns_per_ms) {
                        const waited_us = @divTrunc(waited_ns, std.time.ns_per_us);
                        const handled_us = @divTrunc(handled_ns - waited_ns, std.time.ns_per_us);
                        // Requests and notifications are identified by their LSP
                        // method; responses by the id of the request they answer
                        // (null only on parse-error responses).
                        switch (inbound.message) {
                            .response => |response| logkv.debug(loop_log, "dispatch", .{
                                .mode = dispatch,
                                .type = "response",
                                .id = response.id,
                                .waited_us = waited_us,
                                .handled_us = handled_us,
                            }),
                            .request => |request| logkv.debug(loop_log, "dispatch", .{
                                .mode = dispatch,
                                .type = "request",
                                .method = methodName(request.params),
                                .waited_us = waited_us,
                                .handled_us = handled_us,
                            }),
                            .notification => |notification| logkv.debug(loop_log, "dispatch", .{
                                .mode = dispatch,
                                .type = "notification",
                                .method = methodName(notification.params),
                                .waited_us = waited_us,
                                .handled_us = handled_us,
                            }),
                        }
                    }
                },
            }
        } else |err| {
            // Unlike the dispatch paths, nothing takes ownership of the parsed
            // message here: `disposeInbound` is the one funnel for reject,
            // shutdown-backlog discard and free-queued teardown, so the token
            // removal has a single site. Declared before the send so a `try`
            // failure cannot leak the token, arena or json.
            defer disposeInbound(server, inbound);
            try server.rejectMessage(inbound.message, err);
        }
    }
}

fn parseMessage(allocator: std.mem.Allocator, json: []const u8) LoopError!Message {
    const tracy_zone = tracy.traceNamed(@src(), "Message.parse");
    defer tracy_zone.end();
    return Message.parseFromSliceLeaky(
        allocator,
        json,
        .{ .ignore_unknown_fields = true, .max_value_len = null, .allocate = .alloc_always },
    ) catch return error.ParseError;
}

/// Starts the mandatory reader lane. A start failure is fatal: there is
/// no degraded direct-read mode. `single_threaded` is not a supported build
/// (hard-coded false in `build.zig`), so `ConcurrencyUnavailable` here means
/// the runtime could not give the lane a task (OOM or thread-spawn failure);
/// `main` reports it and the client can restart the server. Every failure path
/// frees exactly what has been allocated so far — deliberately no `errdefer`,
/// so the `io.concurrent` failure cannot double-free the buffer.
fn startReader(server: *Server) (std.mem.Allocator.Error || std.Io.ConcurrentError)!*Reader {
    const buffer = try server.allocator.alloc(Entry, reader_capacity);

    const reader = server.allocator.create(Reader) catch |err| {
        server.allocator.free(buffer);
        return err;
    };
    reader.* = .{ .queue = .init(buffer), .buffer = buffer, .future = undefined };
    reader.future = server.io.concurrent(readerLoop, .{ server, &reader.queue }) catch |err| {
        server.allocator.destroy(reader);
        server.allocator.free(buffer);
        return err;
    };
    return reader;
}

/// The only transport reader, from before the loop's first message on. It
/// parses and queues; it never dispatches, never touches document state and
/// never writes `status`. The loop validates queued messages in receive order.
fn readerLoop(server: *Server, queue: *std.Io.Queue(Entry)) LoopError!void {
    errdefer queue.close(server.io);

    var shutdown_seen = false;
    while (true) {
        const json = try server.transport.?.readJsonMessage(server.io, server.allocator);
        errdefer server.allocator.free(json);

        var arena: std.heap.ArenaAllocator = .init(server.allocator);
        errdefer arena.deinit();

        // A typed parse failure is fatal: the lane exits with `ParseError` and
        // `main` exits. That includes a known method whose `params` do not
        // match, e.g. `$/cancelRequest` with no valid `id`; see
        // `server-loop-semantics.md` §7.4.
        const message = try parseMessage(arena.allocator(), json);

        // Apply the cancel at receipt — the lane's one non-read mutation
        // (recorded in `server-loop-semantics.md` §1/§7.4). The notification
        // is still enqueued: the handler re-applies it idempotently, so
        // the verdict never depends on lane timing and the loop still sees the
        // notification in receive order. Cancelling an unknown or finished id
        // is a no-op.
        if (message == .notification and message.notification.params == .@"$/cancelRequest") {
            server.cancel_table.cancel(message.notification.params.@"$/cancelRequest".id);
        }

        // Register at read time — after the mandatory lane there is exactly one reader,
        // so exactly one registration site, with no `status`/`shutdown_seen`
        // gate. A pre-init or post-shutdown request briefly has a
        // token; the loop rejects it and the reject path removes it. OOM
        // degrades to an un-cancellable request, never a failure.
        var token: ?*cancel.Token = null;
        if (isCancellableRequest(message)) {
            token = registerForCancel(server, arena.allocator(), message);
        }
        // If the enqueue below fails, the `arena.deinit` errdefer above frees
        // the token; take it out of the table first (errdefers run in reverse
        // declaration order).
        errdefer if (token) |t| server.cancel_table.remove(t);

        if (!shutdown_seen) {
            if (isShutdownRequest(message)) |id| {
                // Gate on `initialized_observed`, not `status`: the
                // lane must not read `status` (the loop thread owns it), and a
                // `shutdown` read before the bit is queued normally *without*
                // setting `shutdown_seen`, so a later valid one is still
                // answered. The bit is published at `initializedHandler` exit,
                // after its registration/configuration requests; a pre-bit
                // `shutdown` can therefore wait behind bounded startup work
                // (workspace/settings work, dynamic registration, the
                // configuration request), not only behind a drain.
                const fast_path = server.initialized_observed.load(.acquire);
                if (hooks_mod.enabled) server.reportShutdownDecision(fast_path);
                if (fast_path) {
                    // Set before the answer on purpose: if `answerShutdown`
                    // fails, the request is queued for the loop. Leaving this
                    // false would let a later `shutdown` take the fast path,
                    // publish `shutdown_observed`, and let the shutdown-backlog discard
                    // handle it.
                    // queued first request before the loop answers it. Do not
                    // move this after the send.
                    shutdown_seen = true;
                    server.answerShutdown(id) catch |err| {
                        loop_log.debug("reader lane could not answer shutdown: {}", .{err});
                        // Hand it to the loop's ordered path instead; it will answer.
                        try enqueue(server, queue, .{ .message = .{ .message = message, .arena = arena.state, .json = json, .token = token } });
                        continue;
                    };
                    // Enqueue the marker *before* publishing the flag: the loop's
                    // discard path relies on it already being in the queue, and on
                    // entries ahead of it being the pre-shutdown backlog.
                    try enqueue(server, queue, .shutdown);
                    server.shutdown_observed.store(true, .release);
                    arena.deinit();
                    server.allocator.free(json);
                    continue;
                }
            }
        }

        try enqueue(server, queue, .{ .message = .{ .message = message, .arena = arena.state, .json = json, .token = token } });
    }
}

fn enqueue(server: *Server, queue: *std.Io.Queue(Entry), entry: Entry) LoopError!void {
    queue.putOne(server.io, entry) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        // Only teardown closes the queue; treat it as the end of the stream.
        error.Closed => return error.EndOfStream,
    };
}

/// The next entry from the reader lane's FIFO. On `Closed` the lane is done:
/// await its future and return the outcome, but do not destroy it — `loop`'s
/// `defer stopReader` is the single teardown owner, and `Future.cancel`
/// after a completed `await` is idempotent, so the terminating path cannot
/// double-free.
fn nextEntry(server: *Server, reader: *Reader) LoopError!Entry {
    return reader.queue.getOne(server.io) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.Closed => {
            const outcome = reader.future.await(server.io);
            if (outcome) |_| return error.EndOfStream else |e| return e;
        },
    };
}

/// D8a: after the lane has answered `shutdown`, discard the messages it queued
/// ahead of the marker. They were received before `shutdown`, but the client has
/// stopped and cancelled its pending requests; processing them would run one
/// drain per queued serialized message after the client is gone.
fn discardBacklog(server: *Server, reader: *Reader) LoopError!void {
    while (true) {
        const entry = reader.queue.getOne(server.io) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.Closed => {
                const outcome = reader.future.await(server.io);
                if (outcome) |_| return error.EndOfStream else |e| return e;
            },
        };
        switch (entry) {
            .shutdown => {
                server.applyObservedShutdown();
                return;
            },
            .message => |inbound| {
                loop_log.debug("discarding {f} read before shutdown", .{fmtMessage(inbound.message)});
                disposeInbound(server, inbound);
            },
        }
    }
}

/// Frees everything that came off the lane but was never handed to a handler:
/// the JSON and the parse arena. One funnel for the reject path, the shutdown-backlog
/// discard and `freeQueued`, so the token removal has a single site.
fn disposeInbound(server: *Server, inbound: Inbound) void {
    // The token must leave the table before the arena deinits — the
    // table key is the arena-backed id.
    if (inbound.token) |token| server.cancel_table.remove(token);
    server.allocator.free(inbound.json);
    inbound.arena.promote(server.allocator).deinit();
}

fn destroyReader(server: *Server, reader: *Reader) void {
    freeQueued(server, reader);
    server.allocator.free(reader.buffer);
    server.allocator.destroy(reader);
}

fn stopReader(server: *Server, reader: *Reader) void {
    if (reader.future.cancel(server.io)) |_| {} else |err| {
        loop_log.debug("reader lane stopped with: {}", .{err});
    }
    destroyReader(server, reader);
}

/// Frees anything the lane read but the loop never consumed. Runs only after the
/// reader task has stopped (awaited or cancelled).
fn freeQueued(server: *Server, reader: *Reader) void {
    var buffer: [8]Entry = undefined;
    while (true) {
        // Uncancelable: this only runs after the reader task has stopped, and a
        // cancellation here would leak whatever is still in the queue.
        const count = reader.queue.getUncancelable(server.io, &buffer, 0) catch break;
        if (count == 0) break;
        for (buffer[0..count]) |entry| switch (entry) {
            .message => |inbound| disposeInbound(server, inbound),
            .shutdown => {},
        };
    }
}

/// Returns the id if `message` is a `shutdown` request.
fn isShutdownRequest(message: Message) ?lsp.JsonRPCMessage.ID {
    return switch (message) {
        .request => |request| switch (request.params) {
            .shutdown => request.id,
            else => null,
        },
        else => null,
    };
}

/// Writes the `shutdown` response and closes the write gate. Called only by the
/// reader lane. Deliberately does not touch `status`: there is exactly one
/// writer of `status`, the loop thread. The lane publishes `shutdown_observed`
/// after it has enqueued the marker.
fn answerShutdown(server: *Server, id: lsp.JsonRPCMessage.ID) error{ Canceled, OutOfMemory }!void {
    // Same order as `shutdownHandler`: stop announcing, then answer. The client
    // is owed this response even though its `exit` is not read yet.
    server.client_writes_closed.store(true, .release);

    try jsonrpc.sendToClientResponse(&server.channel, id, @as(?void, null));
}

fn shutdownObserved(server: *const Server) bool {
    return server.shutdown_observed.load(.acquire);
}

/// Applies the loop-thread status transition for a shutdown the reader lane
/// already answered. Idempotent: the top-of-loop discard and a popped marker
/// may both observe the same shutdown, and by then the status may already be
/// `.shutdown` (or an `exit` may even have moved it to an exiting state, which
/// must not be undone).
fn applyObservedShutdown(server: *Server) void {
    server.assertLoopThread();
    // Test hook: the loop taking the marker, whether from `nextEntry`
    // or from the shutdown-backlog discard path.
    if (hooks_mod.enabled) server.reportShutdownMarker();
    if (server.status == .initialized) server.status = .shutdown;
}

/// Publishes `initialized_observed` (`.release`). Called from
/// `initializedHandler`'s exit `defer`, so the store runs after the
/// handler's registration/configuration requests, on both success and error.
/// Loop→lane only; see the field comment.
pub fn publishInitializedObserved(server: *Server) void {
    server.initialized_observed.store(true, .release);
}

/// Test-only accessor for the publication assertions; the
/// field itself stays private.
pub fn initializedObserved(server: *const Server) bool {
    return server.initialized_observed.load(.acquire);
}

/// Test-only setter for the pre-set tests (`PostShutdownTask`, `RejectProbe`),
/// which need the lane's fast path from the first read.
pub fn setInitializedObserved(server: *Server, value: bool) void {
    server.initialized_observed.store(value, .release);
}

/// Test-only seam for the post-handler cancellation verdict: a cancel during a
/// running handler is hard to make deterministic through real dispatch, so
/// this exercises `processMessage` directly with a token the test pre-cancels.
/// Parses `json` in `arena`. Production code never calls this.
pub fn testProcessMessage(server: *Server, arena: std.mem.Allocator, json: []const u8, token: ?*cancel.Token) Error!void {
    const message = parseMessage(arena, json) catch return error.ParseError;
    try server.processMessage(arena, message, token);
}

/// Test hook call sites; the only readers of `test_hooks`. Comptime-
/// gated at the call sites, so production builds never reach them.
fn reportDispatch(server: *const Server, message: Message) void {
    const hooks = server.test_hooks;
    const on_dispatch = hooks.on_dispatch orelse return;
    on_dispatch(hooks.on_dispatch_ctx.?, dispatchEventOf(message));
}

fn reportShutdownMarker(server: *const Server) void {
    const hooks = server.test_hooks;
    const on_dispatch = hooks.on_dispatch orelse return;
    on_dispatch(hooks.on_dispatch_ctx.?, .shutdown);
}

fn reportShutdownDecision(server: *const Server, fast_path: bool) void {
    const hooks = server.test_hooks;
    const on_shutdown_decision = hooks.on_shutdown_decision orelse return;
    on_shutdown_decision(hooks.on_shutdown_decision_ctx.?, fast_path);
}

fn reportHandler(server: *const Server, method: []const u8) void {
    const hooks = server.test_hooks;
    const on_handler = hooks.on_handler orelse return;
    on_handler(hooks.on_handler_ctx.?, method);
}

fn dispatchEventOf(message: Message) DispatchEvent {
    return switch (message) {
        .request => |request| switch (request.params) {
            .other => |info| .{ .method = info.method },
            inline else => |_, method| .{ .method = @tagName(method) },
        },
        .notification => |notification| switch (notification.params) {
            .other => |info| .{ .method = info.method },
            inline else => |_, method| .{ .method = @tagName(method) },
        },
        .response => |response| .{ .response_id = responseIdText(response.id) },
    };
}

/// Only the loop thread builds dispatch events, so a per-thread buffer is
/// enough for the rare numeric id; the slice it produces is only valid during
/// the hook call.
threadlocal var numeric_response_id_buf: [24]u8 = undefined;

fn responseIdText(id: ?lsp.JsonRPCMessage.ID) []const u8 {
    const resolved = id orelse return "";
    return switch (resolved) {
        .string => |s| s,
        .number => |n| std.mem.print(&numeric_response_id_buf, "{d}", .{n}) catch "?",
    };
}

pub fn sendRequestSync(server: *Server, arena: std.mem.Allocator, comptime method: []const u8, params: lsp.ParamsType(method)) Error!lsp.ResultType(method) {
    comptime assert(lsp.isRequestMethod(method));
    const tracy_zone = tracy.traceNamed(@src(), "sendRequestSync(" ++ method ++ ")");
    defer tracy_zone.end();
    tracy_zone.setName(method);

    const descriptor = comptime registry.request(method);
    if (comptime descriptor.scope == .feature) {
        return @field(descriptor.Module, descriptor.func)(server.featureContext(arena), params);
    }
    return @field(descriptor.Module, descriptor.func)(server, arena, params);
}

pub fn sendNotificationSync(server: *Server, arena: std.mem.Allocator, comptime method: []const u8, params: lsp.ParamsType(method)) Error!void {
    comptime assert(lsp.isNotificationMethod(method));
    const tracy_zone = tracy.traceNamed(@src(), "sendNotificationSync(" ++ method ++ ")");
    defer tracy_zone.end();
    tracy_zone.setName(method);

    const descriptor = comptime registry.notification(method);
    return @field(descriptor.Module, descriptor.func)(server, arena, params);
}

fn processMessage(server: *Server, arena: std.mem.Allocator, message: Message, token: ?*cancel.Token) Error!void {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    // `loop` validated this message on the loop thread when it was read. Do not
    // re-validate here: for `.concurrent` messages this runs on a worker, and
    // the status it would read may already belong to a later message.

    switch (message) {
        .request => |request| switch (request.params) {
            .other => try jsonrpc.sendToClientResponse(&server.channel, request.id, @as(?void, null)),
            inline else => |params, method| {
                const result = try server.sendRequestSync(arena, @tagName(method), params);
                if (hooks_mod.enabled) server.reportHandler(@tagName(method));
                // Read the verdict after the handler returned and before
                // the response write; a cancel that arrives during or after the
                // write is deliberately ignored. The result is arena-allocated,
                // so discarding it is free. Cancellation never stops the
                // compiler: a handler already inside `comp.update` finishes,
                // and the client gets `RequestCancelled` afterwards.
                if (token) |t| {
                    if (t.isCancelled()) return error.RequestCancelled;
                }
                try jsonrpc.sendToClientResponse(&server.channel, request.id, result);
            },
        },
        .notification => |notification| switch (notification.params) {
            .other => {},
            inline else => |params, method| try server.sendNotificationSync(arena, @tagName(method), params),
        },
        .response => |response| try server.handleResponse(response),
    }
}

/// Runs one already-validated message. `arena` must stay alive until this
/// returns: the message and everything the handler allocates live there.
fn processMessageReportError(
    server: *Server,
    arena: std.mem.Allocator,
    message: Message,
    token: ?*cancel.Token,
) std.Io.Cancelable!void {
    // The token must leave the table before the arena deinits — the table key
    // is the arena-backed id, and the lane dereferences the token under the
    // mutex. Both callers dispose the arena after this returns: the loop's
    // defer encloses the synchronous call, and `processMessageInTask` declares
    // its defer before calling. Keep both orderings.
    defer if (token) |t| server.cancel_table.remove(t);

    server.processMessage(arena, message, token) catch |err| {
        if (err == error.Canceled) return error.Canceled;
        try server.reportMessageError(message, err);
    };
}

/// Detached-task entry point. The loop hands over the parse arena by value so
/// it can keep reading; this task owns the arena for the message's lifetime.
fn processMessageInTask(
    server: *Server,
    arena_state: std.heap.ArenaAllocator.State,
    message: Message,
    token: ?*cancel.Token,
) std.Io.Cancelable!void {
    var arena_allocator = arena_state.promote(server.allocator);
    defer arena_allocator.deinit();
    try server.processMessageReportError(arena_allocator.allocator(), message, token);
}

/// Report a handler failure. Runs on whichever thread handled the message, so it
/// must not read loop-thread state (`status`): the loop may be moving it on.
fn reportMessageError(server: *Server, message: Message, err: Error) std.Io.Cancelable!void {
    // A cancellation is expected client behavior, not a server failure: log
    // at debug and skip the error-return trace.
    if (err == error.RequestCancelled) {
        loop_log.debug("discarding the result of {f}: cancelled", .{fmtMessage(message)});
        return server.sendErrorMessage(message, err);
    }
    loop_log.err("failed to process {f}: {}", .{ fmtMessage(message), err });
    if (@errorReturnTrace()) |trace| {
        std.debug.dumpErrorReturnTrace(trace);
    }
    return server.sendErrorMessage(message, err);
}

/// Report a message `validateMessage` rejected. Always runs on the loop thread,
/// so `status == .shutdown` can be treated as the expected case: a client may
/// race the server's shutdown, and a notification has no response to carry the
/// error. A request still gets the protocol-mandated `InvalidRequest`.
fn rejectMessage(server: *Server, message: Message, err: Error) std.Io.Cancelable!void {
    if (server.status == .shutdown) {
        loop_log.debug("rejecting {f} after shutdown: {}", .{ fmtMessage(message), err });
    } else {
        loop_log.err("failed to process {f}: {}", .{ fmtMessage(message), err });
        if (@errorReturnTrace()) |trace| {
            std.debug.dumpErrorReturnTrace(trace);
        }
    }
    return server.sendErrorMessage(message, err);
}

fn sendErrorMessage(server: *Server, message: Message, err: Error) std.Io.Cancelable!void {
    switch (message) {
        .request => |request| {
            // Best-effort: if the error response itself cannot be written
            // there is no channel left to report it on — the log line above
            // is the record.
            jsonrpc.sendToClientResponseError(&server.channel, request.id, .{
                .code = @fromBackingInt(@intCast(switch (err) {
                    error.Canceled => unreachable, // checked by the caller
                    error.OutOfMemory => @backingInt(types.ErrorCodes.InternalError),
                    error.ParseError => @backingInt(types.ErrorCodes.ParseError),
                    error.InvalidRequest => @backingInt(types.ErrorCodes.InvalidRequest),
                    error.MethodNotFound => @backingInt(types.ErrorCodes.MethodNotFound),
                    error.InvalidParams => @backingInt(types.ErrorCodes.InvalidParams),
                    error.InternalError => @backingInt(types.ErrorCodes.InternalError),
                    error.ServerNotInitialized => @backingInt(types.ErrorCodes.ServerNotInitialized),
                    error.RequestFailed => @backingInt(types.LSPErrorCodes.RequestFailed),
                    error.ServerCancelled => @backingInt(types.LSPErrorCodes.ServerCancelled),
                    error.ContentModified => @backingInt(types.LSPErrorCodes.ContentModified),
                    error.RequestCancelled => @backingInt(types.LSPErrorCodes.RequestCancelled),
                })),
                .message = @errorName(err),
            }) catch {};
        },
        .notification, .response => return,
    }
}

fn validateMessage(server: *const Server, message: Message) Error!void {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    // Validation is a decision about receive order and must happen on the loop
    // thread when `loop` reads the message. Running it on a worker would let a
    // later lifecycle message change `status` first, misclassifying a request
    // that the client sent before `shutdown`.
    server.assertLoopThread();

    const method = switch (message) {
        .request => |request| switch (request.params) {
            .other => |info| info.method,
            else => @tagName(request.params),
        },
        .notification => |notification| switch (notification.params) {
            .other => |info| info.method,
            else => @tagName(notification.params),
        },
        .response => return, // validation happens in `handleResponse`
    };

    // https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/#dollarRequests
    if (message == .request and std.mem.startsWith(u8, method, "$/")) return error.MethodNotFound;
    if (message == .notification and std.mem.startsWith(u8, method, "$/")) return;

    switch (server.status) {
        .uninitialized => blk: {
            if (std.mem.eql(u8, method, "initialize")) break :blk;
            if (std.mem.eql(u8, method, "exit")) break :blk;

            return error.ServerNotInitialized; // server received a request before being initialized!
        },
        .initializing => blk: {
            if (std.mem.eql(u8, method, "initialized")) break :blk;
            if (std.mem.eql(u8, method, "$/progress")) break :blk;

            return error.InvalidRequest; // server received a request during initialization!
        },
        .initialized => {},
        .shutdown => blk: {
            if (std.mem.eql(u8, method, "exit")) break :blk;

            return error.InvalidRequest; // server received a request after shutdown!
        },
        .exiting_success,
        .exiting_failure,
        => unreachable,
    }
}

// If a response needs to be handled in a serialized manner see the condition in dispatchOf
fn handleResponse(server: *Server, response: lsp.JsonRPCMessage.Response) Error!void {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    if (response.id == null) {
        loop_log.warn("received response from client without id", .{});
        return;
    }

    const id: []const u8 = switch (response.id.?) {
        .string => |id| id,
        .number => |id| {
            loop_log.warn("received response from client with numeric id '{d}' that has no handler", .{id});
            return;
        },
    };

    const result = switch (response.result_or_error) {
        .result => |result| result,
        .@"error" => |err| {
            loop_log.err("error response for '{s}': {}, {s}", .{ id, err.code, err.message });
            if (std.mem.eql(u8, id, request_ids.configuration)) {
                logkv.debug(configuration_log, "response_failed", .{ .seq = server.config_request_seq });
                server.config_request_in_flight = false;
                // Do not re-request here: a client that errors on
                // `workspace/configuration` would then be asked forever. A later
                // change starts a fresh round.
                if (server.config_request_pending) {
                    server.config_request_pending = false;
                    configuration_log.warn("dropping a pending configuration request after the client returned an error", .{});
                }
                try server.resolveAndApply();
            }
            return;
        },
    };

    if (std.mem.eql(u8, id, request_ids.configuration)) {
        logkv.debug(configuration_log, "response_handled", .{ .seq = server.config_request_seq });
        const handled = lifecycle.handleConfiguration(server, result orelse .null);
        // Clear the in-flight flag *before* the follow-up, otherwise
        // `requestConfiguration` would see it still set and only re-arm `pending`.
        server.config_request_in_flight = false;
        if (handled) |_| {
            server.sendPendingConfigurationRequest() catch |err| {
                configuration_log.err("failed to send follow-up configuration request: {}", .{err});
            };
        } else |_| {}
        try handled;
    } else if (std.mem.eql(u8, id, request_ids.semantic_tokens_refresh) or
        std.mem.eql(u8, id, request_ids.inlay_hints_refresh) or
        std.mem.eql(u8, id, request_ids.apply_edit) or
        std.mem.startsWith(u8, id, request_ids.progress_prefix) or
        std.mem.startsWith(u8, id, request_ids.register_prefix))
    {
        // Responses we deliberately ignore; the request itself already did its job.
    } else {
        loop_log.warn("received response from client with string id '{s}' that has no handler", .{id});
    }
}

/// Issue the follow-up `workspace/configuration` request if a change arrived
/// while the previous one was in flight. Loop-thread only.
fn sendPendingConfigurationRequest(server: *Server) Error!void {
    if (!server.config_request_pending) return;
    try lifecycle.requestConfiguration(server, .coalesced);
}

fn formatMessage(message: Message, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    switch (message) {
        .request => |request| try writer.print("request-{f}-{t}", .{ std.json.fmt(request.id, .{}), request.params }),
        .notification => |notification| try writer.print("notification-{t}", .{notification.params}),
        .response => |response| try writer.print("response-{f}", .{std.json.fmt(response.id, .{})}),
    }
}

fn fmtMessage(message: Message) std.fmt.Alt(Message, formatMessage) {
    return .{ .data = message };
}

/// The LSP method name for a params union: the union's active tag is the
/// method name (`other` for methods not in the registry).
fn methodName(params: anytype) []const u8 {
    return @tagName(std.meta.activeTag(params));
}
