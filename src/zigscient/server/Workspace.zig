pub const WorkspaceId = enum(u32) { _ };

id: WorkspaceId,
uri: types.URI,
/// `.pending`: no activation side effects have run, so no build-file link
/// exists. `.activated`: side effects ran; carries the committed link (null
/// when the workspace has no `build.zig`). A link exists only under
/// `.activated`, so `deinit` and readers project the tag instead of tracking
/// a second flag that could disagree with it.
state: union(enum) {
    pending,
    activated: ?types.URI,
} = .pending,
build_on_save: if (BuildOnSaveSupport.isSupportedComptime()) ?BuildOnSave else void,
build_on_save_mode: if (BuildOnSaveSupport.isSupportedComptime()) ?enum { watch, manual } else void,

/// Performs the side-effecting half of workspace setup: probe the directory
/// for a `build.zig`, load it (or a plain handle when build-system support is
/// compiled out), and start the workspace's preopen walk. The build file link
/// is committed only after the walk is enqueued, so a failed activation
/// leaves no partial link behind; the walk's URI copy is made by `enqueue`.
/// A URI that cannot be converted to a path is treated as having no build
/// root — only allocation failure propagates. A workspace without a
/// `build.zig` still gets its walk. A `BldDoc` loaded here stays owned by the
/// `DocumentStore` even when activation later fails.
///
/// Side effects run at most once per record: a record that already activated
/// is a no-op, so a replayed notification neither enqueues another walk nor
/// overwrites a committed link.
pub fn activate(
    workspace: *Workspace,
    server: *Server,
) error{ OutOfMemory, Canceled }!void {
    if (workspace.state != .pending) return;

    var arena_state = std.heap.ArenaAllocator.init(server.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const dir_path = uri_util.toFsPath(arena, workspace.uri) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };

    // The build file link is owned here until it is committed to the
    // record; a failed activation frees it instead of leaving a dangling
    // or uncommitted link behind.
    var pending_uri: ?types.URI = null;
    errdefer if (pending_uri) |uri| server.allocator.free(uri);

    if (try DocumentStore.buildDotZigExists(server.io, dir_path)) {
        const bf_path = try std.fs.path.join(arena, &.{ dir_path, "build.zig" });
        const bf_uri = try uri_util.fromPath(server.allocator, bf_path);
        pending_uri = bf_uri;
        // Load the workspace build file's configuration directly. With the
        // config-load triggers gated on lsp_synced, loading the build.zig
        // handle alone no longer cascades into a config load.
        if (DocumentStore.supports_build_system) {
            _ = try server.document_store.getOrLoadBuildFile(bf_uri);
        } else {
            _ = try server.document_store.getOrLoadHandle(bf_uri);
        }
    }

    try server.preopen.enqueue(server.allocator, workspace.id, workspace.uri);

    workspace.state = .{ .activated = pending_uri };
    pending_uri = null;
}

/// The committed build-file link, or null while the record is pending or has
/// no build root.
pub fn buildFileUri(workspace: *const Workspace) ?types.URI {
    return switch (workspace.state) {
        .pending => null,
        .activated => |bf_uri| bf_uri,
    };
}

/// Allocates a record that owns only its copy of `uri`. Registration performs
/// no filesystem probing and loads no build files; activation is the only
/// side-effecting step.
pub fn register(
    allocator: std.mem.Allocator,
    id: WorkspaceId,
    uri: types.URI,
) error{OutOfMemory}!Workspace {
    return .{
        .id = id,
        .uri = try allocator.dupe(u8, uri),
        .build_on_save = if (BuildOnSaveSupport.isSupportedComptime()) null else {},
        .build_on_save_mode = if (BuildOnSaveSupport.isSupportedComptime()) null else {},
    };
}

pub fn deinit(workspace: *Workspace, allocator: std.mem.Allocator) void {
    if (BuildOnSaveSupport.isSupportedComptime()) {
        if (workspace.build_on_save) |*build_on_save| build_on_save.deinit();
    }
    allocator.free(workspace.uri);
    switch (workspace.state) {
        .pending => {},
        .activated => |bf_uri| if (bf_uri) |uri| allocator.free(uri),
    }
}

pub fn sendManualWatchUpdate(workspace: *Workspace) void {
    comptime assert(BuildOnSaveSupport.isSupportedComptime());

    const build_on_save = if (workspace.build_on_save) |*build_on_save| build_on_save else return;
    const mode = workspace.build_on_save_mode orelse return;
    if (mode != .manual) return;

    build_on_save.sendManualWatchUpdate();
}

pub fn refreshBuildOnSave(workspace: *Workspace, args: struct {
    server: *Server,
    /// Whether the build on save process should be restarted if it is already running.
    restart: bool,
}) error{ Canceled, OutOfMemory }!void {
    comptime assert(BuildOnSaveSupport.isSupportedComptime());

    const settings = &args.server.settings_manager.settings;

    if (args.server.settings_manager.zig_exe) |zig_exe| {
        workspace.build_on_save_mode = switch (BuildOnSaveSupport.isSupportedRuntime(zig_exe.version)) {
            .supported => .watch,
            // If if build on save has been explicitly enabled, fallback to the implementation with manual updates
            else => if (settings.enable_build_on_save orelse false) .manual else null,
        };
    } else {
        workspace.build_on_save_mode = null;
    }

    const build_on_save_supported = workspace.build_on_save_mode != null;
    const build_on_save_wanted = settings.enable_build_on_save orelse true;
    const enable = build_on_save_supported and build_on_save_wanted;

    if (workspace.build_on_save) |*build_on_save| {
        if (enable and !args.restart) return;
        log.debug("stopped build-on-save for '{s}'", .{workspace.uri});
        build_on_save.deinit();
        workspace.build_on_save = null;
    }

    if (!enable) return;

    const zig_exe_path = settings.zig_exe_path orelse return;
    const zig_lib_path = settings.zig_lib_path orelse return;
    const build_runner_path = settings.build_runner_path orelse return;

    const workspace_path = uri_util.toFsPath(args.server.allocator, workspace.uri) catch |err| {
        log.err("failed to parse URI '{s}': {}", .{ workspace.uri, err });
        return;
    };
    defer args.server.allocator.free(workspace_path);

    assert(workspace.build_on_save == null);
    workspace.build_on_save = BuildOnSave.init(.{
        .io = args.server.io,
        .allocator = args.server.allocator,
        .workspace_path = workspace_path,
        .build_on_save_args = settings.build_on_save_args,
        .check_step_only = settings.enable_build_on_save == null,
        .zig_exe_path = zig_exe_path,
        .zig_lib_path = zig_lib_path,
        .build_runner_path = build_runner_path,
        .collection = &args.server.diagnostics_collection,
        .document_store = &args.server.document_store,
    }) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => {
            log.err("failed to initialize build-on-save for '{s}': {}", .{ workspace.uri, err });
            return;
        },
    };

    log.info("starting build-on-save for '{s}'", .{workspace.uri});
}

const Workspace = @This();

const std = @import("std");
const assert = std.safety.assert;
const ls_kit = @import("ls-kit");
const Server = ls_kit.Server;
const DocumentStore = ls_kit.DocumentStore;
const lsp = ls_kit.lsp;
const types = lsp.types;
const diagnostics_gen = ls_kit.diagnostics;
const uri_util = ls_kit.uri_util;

const build_system_support = @import("../build_system_support/protocol.zig");
const BuildOnSave = diagnostics_gen.BuildOnSave;
const BuildOnSaveSupport = build_system_support.BuildOnSaveSupport;

const log = std.log.scoped(.ls_workspace);
