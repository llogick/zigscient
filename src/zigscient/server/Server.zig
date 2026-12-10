//! - Store global state
//! - The main loop
//! - Job/Request scheduling

const Server = @This();

const std = @import("std");
const zig_builtin = @import("builtin");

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
const registry = @import("registry.zig");
const FeatureContext = @import("../features/FeatureContext.zig");
const lifecycle = @import("lifecycle.zig");
const jsonrpc = @import("transport.zig");

const diagnostics_gen = ls_kit.diagnostics;

pub const Workspace = @import("Workspace.zig");

const log = std.log.scoped(.ls_server);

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
/// Set by the read-ahead scout after it has answered a `shutdown` request while
/// the loop was draining a serialized message. The scout has already closed the
/// write gate and written the response; moving `status` (and therefore the
/// validation gate) is left to the loop thread. Monotonic.
shutdown_observed: std.atomic.Value(bool) = .init(false),
ip: InternPool = undefined,
/// Stores messages that should be displayed with `window/showMessage` once the server has been initialized.
pending_show_messages: std.ArrayList(types.window.ShowMessageParams) = .empty,
client_capabilities: capabilities.ClientCapabilities = .{},
diagnostics_collection: DiagnosticsCollection,
workspaces: std.ArrayList(Workspace) = .empty,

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
};

/// Result of the one-message read-ahead used while a serialized message drains.
/// A non-shutdown message is carried in the completed `Future` until the loop
/// asks for the next message, so it is never processed out of order.
const ScoutResult = union(enum) {
    message: Inbound,
    /// The scout read a `shutdown` request, closed the write gate and wrote the
    /// response. Only `status` is left for the loop thread.
    shutdown: void,
};

/// One item in the P2.7 reader lane's FIFO. The `.shutdown` marker is enqueued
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

/// The P2.7 reader lane. `loop` owns it; the task owns nothing but the queue
/// pointer and exits when the queue is closed or the future is cancelled.
const Reader = struct {
    queue: std.Io.Queue(Entry),
    buffer: []Entry,
    /// Owned by the loop thread only (`Future` is not threadsafe, §10.1).
    future: std.Io.Future(LoopError!void),
};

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

pub const CreateOptions = struct {
    /// An implementation that doesn't support `concurrent` is permitted but will not be able to provide some features like build on save.
    io: std.Io,
    /// Must be thread-safe unless the ZLS module is in single_threaded mode or the Io implementation has no parallelism.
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
            .write_gate = &server.client_writes_closed,
        },
        .diagnostics_collection = .{
            .io = io,
            .allocator = allocator,
            .write_gate = &server.client_writes_closed,
        },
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
    server.document_store.deinit();
    server.ip.deinit(server.allocator);
    for (server.workspaces.items) |*workspace| workspace.deinit(server.allocator);
    server.workspaces.deinit(server.allocator);
    server.diagnostics_collection.deinit();
    server.client_capabilities.deinit(server.allocator);
    for (server.pending_show_messages.items) |params| server.allocator.free(params.message);
    server.pending_show_messages.deinit(server.allocator);
    server.allocator.destroy(server);
}

pub fn setTransport(server: *Server, transport: *lsp.Transport) void {
    server.transport = transport;
    server.diagnostics_collection.transport = transport;
    server.document_store.transport = transport;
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
    std.debug.assert(loop_thread == std.Thread.getCurrentId());
}

pub const LoopError = std.mem.Allocator.Error ||
    std.Io.Cancelable ||
    std.Io.File.Reader.Error ||
    lsp.BaseProtocolHeader.ParseError ||
    error{ EndOfStream, ParseError };

/// The main loop of ZLS
pub fn loop(server: *Server) LoopError!void {
    std.debug.assert(server.transport != null);
    std.debug.assert(server.loop_thread == null); // one loop per server
    server.loop_thread = std.Thread.getCurrentId();
    defer server.loop_thread = null;
    defer server.wait_group.cancel(server.io);

    // P2.7: after `initialized`, one long-lived read-only task is the only
    // transport reader. It queues messages into a bounded FIFO so a serialized
    // drain can never hide `shutdown` behind a burst of requests or behind a
    // backlog of further serialized messages. It never runs a handler, never
    // touches document state, and never writes `status`.
    var reader: ?*Reader = null;
    defer if (reader) |r| stopReader(server, r);

    // P2.6b fallback: while no reader lane exists (before `initialized`, or when
    // `io.concurrent` is unavailable), a serialized drain may read one message
    // ahead. The message stays in the completed future's result (one slot, not a
    // queue) until this loop asks for it, so it cannot overtake the message being
    // drained. Only a `shutdown` is acted on before then.
    var prefetch: ?std.Io.Future(LoopError!ScoutResult) = null;
    defer if (prefetch) |*future| {
        if (future.cancel(server.io)) |result| {
            switch (result) {
                .message => |inbound| {
                    inbound.arena.promote(server.allocator).deinit();
                    server.allocator.free(inbound.json);
                },
                .shutdown => {},
            }
        } else |err| {
            log.debug("read-ahead cancelled: {}", .{err});
        }
    };

    while (server.keepRunning()) {
        // Start the lane as soon as the server is initialized. Retry on later
        // iterations if the Io implementation had no unit of concurrency yet.
        if (reader == null and prefetch == null and server.status == .initialized) {
            reader = try startReader(server);
        }
        // The reader publishes `shutdown_observed` only after enqueueing the
        // marker, so once the flag is visible the marker is in the queue. Drop
        // the pre-shutdown backlog (D8a) instead of running one drain per queued
        // serialized message after the client has stopped.
        if (reader != null and server.status == .initialized and server.shutdownObserved()) {
            try discardBacklog(server, &reader);
            continue;
        }

        var inbound: Inbound = undefined;
        switch (try nextEntry(server, &reader, &prefetch)) {
            .shutdown => {
                // Either the reader lane's in-order marker or the P2.6b scout's
                // result. Both have already answered the request and closed the
                // write gate; only the loop-thread status transition is left.
                server.applyObservedShutdown();
                continue;
            },
            .message => |message| inbound = message,
        }
        defer server.allocator.free(inbound.json);

        // Validate on the loop thread when the message is read, not in the worker
        // that eventually gets to it. The decision must follow receive order: a
        // request read before `shutdown` runs normally even if a worker reaches
        // it afterwards, and a message read after `shutdown` is rejected here,
        // before the drain below, instead of pointlessly waiting for in-flight
        // work and then reporting `InvalidRequest`.
        if (server.validateMessage(inbound.message)) |_| {
            switch (dispatchOf(inbound.message)) {
                .concurrent => server.wait_group.async(server.io, processMessageReportError, .{ server, inbound.arena, inbound.message }),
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
                        // With no reader lane, read one message ahead while the
                        // drain runs (P2.6b fallback). This is what lets a
                        // `shutdown` sent after an already-draining `didChange`
                        // be answered before the drain ends. The scout only
                        // *answers* a shutdown; every other message waits in the
                        // future for the loop.
                        if (prefetch == null and reader == null and server.status == .initialized) {
                            prefetch = startScout(server);
                        }
                        try server.document_store.maker_run_group.await(server.io);
                        try server.wait_group.await(server.io);
                        server.wait_group = .init;
                    }
                    const drained_at = std.Io.Timestamp.now(server.io, .awake);

                    try server.processMessageReportError(inbound.arena, inbound.message);

                    // The scout fallback answered a `shutdown` during this drain.
                    // That request was read *after* this message, so handling
                    // this message first preserves receive order. With the reader
                    // lane, the top-of-loop discard performs the transition in
                    // queue order instead.
                    if (reader == null and server.status == .initialized and server.shutdownObserved()) {
                        server.applyObservedShutdown();
                    }

                    const handled_ns = std.Io.Timestamp.now(server.io, .awake).nanoseconds - start.nanoseconds;
                    const waited_ns = drained_at.nanoseconds - start.nanoseconds;
                    // Debug-only, so an editor session can be profiled after the fact
                    // without changing behavior. 1ms threshold keeps it quiet.
                    if (handled_ns > std.time.ns_per_ms) {
                        log.debug("{t} {f}: waited {d}us for in-flight work, handled in {d}us", .{
                            dispatch,
                            fmtMessage(inbound.message),
                            @divTrunc(waited_ns, std.time.ns_per_us),
                            @divTrunc(handled_ns - waited_ns, std.time.ns_per_us),
                        });
                    }
                },
            }
        } else |err| {
            // Unlike the dispatch paths, nothing takes ownership of the parsed
            // message's arena here.
            try server.rejectMessage(inbound.message, err);
            inbound.arena.promote(server.allocator).deinit();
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

/// Reads and parses one message on the loop thread.
fn readInbound(server: *Server) LoopError!Inbound {
    const json = try server.transport.?.readJsonMessage(server.io, server.allocator);
    errdefer server.allocator.free(json);

    var arena: std.heap.ArenaAllocator = .init(server.allocator);
    errdefer arena.deinit();

    const message = try parseMessage(arena.allocator(), json);
    return .{ .message = message, .arena = arena.state, .json = json };
}

/// Starts the P2.7 reader lane. Returns `null` when the Io implementation has no
/// unit of concurrency; the loop then keeps the P2.6b direct-read + scout path.
fn startReader(server: *Server) std.mem.Allocator.Error!?*Reader {
    const buffer = try server.allocator.alloc(Entry, reader_capacity);
    errdefer server.allocator.free(buffer);

    const reader = try server.allocator.create(Reader);
    reader.* = .{ .queue = .init(buffer), .buffer = buffer, .future = undefined };
    reader.future = server.io.concurrent(readerLoop, .{ server, &reader.queue }) catch {
        server.allocator.free(buffer);
        server.allocator.destroy(reader);
        return null;
    };
    return reader;
}

/// The only transport reader once `initialized` has been processed. It parses
/// and queues; it never dispatches, never touches document state and never
/// writes `status`. The loop validates queued messages in receive order.
fn readerLoop(server: *Server, queue: *std.Io.Queue(Entry)) LoopError!void {
    errdefer queue.close(server.io);

    var shutdown_seen = false;
    while (true) {
        const json = try server.transport.?.readJsonMessage(server.io, server.allocator);
        errdefer server.allocator.free(json);

        var arena: std.heap.ArenaAllocator = .init(server.allocator);
        errdefer arena.deinit();

        const message = try parseMessage(arena.allocator(), json);

        if (!shutdown_seen) {
            if (isShutdownRequest(message)) |id| {
                shutdown_seen = true;
                server.answerShutdown(id) catch |err| {
                    log.debug("reader lane could not answer shutdown: {}", .{err});
                    // Hand it to the loop's ordered path instead; it will answer.
                    try enqueue(server, queue, .{ .message = .{ .message = message, .arena = arena.state, .json = json } });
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

        try enqueue(server, queue, .{ .message = .{ .message = message, .arena = arena.state, .json = json } });
    }
}

fn enqueue(server: *Server, queue: *std.Io.Queue(Entry), entry: Entry) LoopError!void {
    queue.putOne(server.io, entry) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        // Only teardown closes the queue; treat it as the end of the stream.
        error.Closed => return error.EndOfStream,
    };
}

/// The next message for the loop: from the reader lane if present, else the
/// P2.6b scout's parked result, else the transport directly.
fn nextEntry(
    server: *Server,
    reader: *?*Reader,
    prefetch: *?std.Io.Future(LoopError!ScoutResult),
) LoopError!Entry {
    if (reader.*) |r| {
        return r.queue.getOne(server.io) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.Closed => {
                const outcome = r.future.await(server.io);
                destroyReader(server, r);
                reader.* = null;
                if (outcome) |_| return error.EndOfStream else |e| return e;
            },
        };
    }
    if (prefetch.*) |*future| {
        const result = try future.await(server.io);
        prefetch.* = null;
        switch (result) {
            .shutdown => return .shutdown,
            .message => |message| return .{ .message = message },
        }
    }
    return .{ .message = try readInbound(server) };
}

/// D8a: after the lane has answered `shutdown`, discard the messages it queued
/// ahead of the marker. They were received before `shutdown`, but the client has
/// stopped and cancelled its pending requests; processing them would run one
/// drain per queued serialized message after the client is gone.
fn discardBacklog(server: *Server, reader: *?*Reader) LoopError!void {
    const r = reader.*.?;
    while (true) {
        const entry = r.queue.getOne(server.io) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.Closed => {
                const outcome = r.future.await(server.io);
                destroyReader(server, r);
                reader.* = null;
                if (outcome) |_| return error.EndOfStream else |e| return e;
            },
        };
        switch (entry) {
            .shutdown => {
                server.applyObservedShutdown();
                return;
            },
            .message => |inbound| {
                log.debug("discarding {f} read before shutdown", .{fmtMessage(inbound.message)});
                server.allocator.free(inbound.json);
                inbound.arena.promote(server.allocator).deinit();
            },
        }
    }
}

fn destroyReader(server: *Server, reader: *Reader) void {
    freeQueued(server, reader);
    server.allocator.free(reader.buffer);
    server.allocator.destroy(reader);
}

fn stopReader(server: *Server, reader: *Reader) void {
    if (reader.future.cancel(server.io)) |_| {} else |err| {
        log.debug("reader lane stopped with: {}", .{err});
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
            .message => |inbound| {
                server.allocator.free(inbound.json);
                inbound.arena.promote(server.allocator).deinit();
            },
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

/// Starts the one-message read-ahead used during a serialized drain. Returns
/// `null` when the Io implementation has no concurrency to spare; the loop then
/// keeps its old, non-preemptible behavior.
fn startScout(server: *Server) ?std.Io.Future(LoopError!ScoutResult) {
    return server.io.concurrent(scoutRead, .{server}) catch null;
}

fn scoutRead(server: *Server) LoopError!ScoutResult {
    const json = try server.transport.?.readJsonMessage(server.io, server.allocator);
    errdefer server.allocator.free(json);

    var arena: std.heap.ArenaAllocator = .init(server.allocator);
    errdefer arena.deinit();

    const message = try parseMessage(arena.allocator(), json);

    // The loop only starts a scout when `status == .initialized`, and status is
    // written only by the loop thread, which is inside the drain. So a shutdown
    // read here is necessarily a legal one.
    switch (message) {
        .request => |request| switch (request.params) {
            .shutdown => {
                server.answerShutdownFromScout(request.id) catch |err| {
                    log.debug("read-ahead could not answer shutdown: {}", .{err});
                    // Hand it to the loop and let the normal ordered path try.
                    return .{ .message = .{ .message = message, .arena = arena.state, .json = json } };
                };
                arena.deinit();
                server.allocator.free(json);
                return .shutdown;
            },
            else => {},
        },
        else => {},
    }

    return .{ .message = .{ .message = message, .arena = arena.state, .json = json } };
}

/// Writes the `shutdown` response and closes the write gate. Used by both the
/// P2.7 reader lane and the P2.6b scout. Deliberately does not touch `status`:
/// there is exactly one writer of `status`, the loop thread. The reader lane
/// publishes `shutdown_observed` after it has enqueued the marker; the scout
/// publishes it here and lets the loop pick it up after the drain.
fn answerShutdown(server: *Server, id: lsp.JsonRPCMessage.ID) error{ Canceled, OutOfMemory }!void {
    // Same order as `shutdownHandler`: stop announcing, then answer. The client
    // is owed this response even though its `exit` is not read yet.
    server.client_writes_closed.store(true, .release);

    const json_message = try jsonrpc.sendToClientResponse(server, id, @as(?void, null));
    server.allocator.free(json_message);
}

/// Answer a `shutdown` request from the read-ahead scout.
fn answerShutdownFromScout(server: *Server, id: lsp.JsonRPCMessage.ID) error{ Canceled, OutOfMemory }!void {
    try answerShutdown(server, id);
    server.shutdown_observed.store(true, .release);
    log.debug("answered shutdown while draining in-flight work", .{});
}

fn shutdownObserved(server: *const Server) bool {
    return server.shutdown_observed.load(.acquire);
}

/// Applies the status transition for a shutdown the scout answered during a
/// drain. Runs on the loop thread. Idempotent: the drain check and the later
/// prefetch await may both observe the same shutdown, and by then the status may
/// already be `.shutdown` (or an `exit` may even have moved it to an exiting
/// state, which must not be undone).
fn applyObservedShutdown(server: *Server) void {
    server.assertLoopThread();
    if (server.status == .initialized) server.status = .shutdown;
}

pub fn sendRequestSync(server: *Server, arena: std.mem.Allocator, comptime method: []const u8, params: lsp.ParamsType(method)) Error!lsp.ResultType(method) {
    comptime std.debug.assert(lsp.isRequestMethod(method));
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
    comptime std.debug.assert(lsp.isNotificationMethod(method));
    const tracy_zone = tracy.traceNamed(@src(), "sendNotificationSync(" ++ method ++ ")");
    defer tracy_zone.end();
    tracy_zone.setName(method);

    const descriptor = comptime registry.notification(method);
    return @field(descriptor.Module, descriptor.func)(server, arena, params);
}

fn processMessage(server: *Server, arena: std.mem.Allocator, message: Message) Error!?[]u8 {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    // `loop` validated this message on the loop thread when it was read. Do not
    // re-validate here: for `.concurrent` messages this runs on a worker, and
    // the status it would read may already belong to a later message.

    switch (message) {
        .request => |request| switch (request.params) {
            .other => return try jsonrpc.sendToClientResponse(server, request.id, @as(?void, null)),
            inline else => |params, method| {
                const result = try server.sendRequestSync(arena, @tagName(method), params);
                return try jsonrpc.sendToClientResponse(server, request.id, result);
            },
        },
        .notification => |notification| switch (notification.params) {
            .other => {},
            inline else => |params, method| try server.sendNotificationSync(arena, @tagName(method), params),
        },
        .response => |response| try server.handleResponse(response),
    }
    return null;
}

fn processMessageReportError(server: *Server, arena_state: std.heap.ArenaAllocator.State, message: Message) std.Io.Cancelable!void {
    var arena_allocator = arena_state.promote(server.allocator);
    defer arena_allocator.deinit();

    if (server.processMessage(arena_allocator.allocator(), message)) |json_message| {
        server.allocator.free(json_message orelse return);
    } else |err| {
        if (err == error.Canceled) return error.Canceled;
        try server.reportMessageError(message, err);
    }
}

/// Report a handler failure. Runs on whichever thread handled the message, so it
/// must not read loop-thread state (`status`): the loop may be moving it on.
fn reportMessageError(server: *Server, message: Message, err: Error) std.Io.Cancelable!void {
    log.err("failed to process {f}: {}", .{ fmtMessage(message), err });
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
        log.debug("rejecting {f} after shutdown: {}", .{ fmtMessage(message), err });
    } else {
        log.err("failed to process {f}: {}", .{ fmtMessage(message), err });
        if (@errorReturnTrace()) |trace| {
            std.debug.dumpErrorReturnTrace(trace);
        }
    }
    return server.sendErrorMessage(message, err);
}

fn sendErrorMessage(server: *Server, message: Message, err: Error) std.Io.Cancelable!void {
    switch (message) {
        .request => |request| {
            const json_message = jsonrpc.sendToClientResponseError(server, request.id, .{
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
            }) catch |send_err| switch (send_err) {
                error.Canceled => return error.Canceled,
                else => return,
            };
            server.allocator.free(json_message);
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
        log.warn("received response from client without id!", .{});
        return;
    }

    const id: []const u8 = switch (response.id.?) {
        .string => |id| id,
        .number => |id| {
            log.warn("received response from client with numeric id '{d}' that has no handler!", .{id});
            return;
        },
    };

    const result = switch (response.result_or_error) {
        .result => |result| result,
        .@"error" => |err| {
            log.err("Error response for '{s}': {}, {s}", .{ id, err.code, err.message });
            if (std.mem.eql(u8, id, request_ids.configuration)) {
                log.debug("configuration: response #{d} failed", .{server.config_request_seq});
                server.config_request_in_flight = false;
                // Do not re-request here: a client that errors on
                // `workspace/configuration` would then be asked forever. A later
                // change starts a fresh round.
                if (server.config_request_pending) {
                    server.config_request_pending = false;
                    log.warn("dropping a pending configuration request after the client returned an error", .{});
                }
                try settings.resolveSettings(server);
            }
            return;
        },
    };

    if (std.mem.eql(u8, id, request_ids.configuration)) {
        log.debug("configuration: response #{d} handled", .{server.config_request_seq});
        const handled = lifecycle.handleConfiguration(server, result orelse .null);
        // Clear the in-flight flag *before* the follow-up, otherwise
        // `requestConfiguration` would see it still set and only re-arm `pending`.
        server.config_request_in_flight = false;
        if (handled) |_| {
            server.sendPendingConfigurationRequest() catch |err| {
                log.err("failed to send follow-up configuration request: {}", .{err});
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
        log.warn("received response from client with string id '{s}' that has no handler!", .{id});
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
