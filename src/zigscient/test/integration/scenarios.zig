//! Comptime scenario registry and the per-scenario runtime context.
//!
//! The runner's orchestrator (filter + re-exec) and child dispatch read the
//! registry from here; scenario implementations live in `scenarios/*.zig`
//! and register by appending to the list below.

const std = @import("std");
const zigscient = @import("zigscient");
const ls_kit = @import("ls-kit");
const client_mod = @import("client.zig");
const transport_mod = @import("transport.zig");

/// Absolute toolchain paths handed to the child by the orchestrator. They
/// travel as argv values resolved against the build root, never resolved
/// from the child's cwd: the child's cwd is its workspace (the production
/// contract — in-process compilations resolve the compile step's relative
/// module paths against the server process's cwd), which is not the build
/// root.
pub const ToolchainPaths = struct {
    zig_exe: []const u8,
    zig_lib: []const u8,
    global_cache: []const u8,
};

/// What a scenario drives. The child process owns a fresh copy of the
/// fixture workspace; the transport/client pair is the only channel to the
/// server the scenario brings up itself (real `Server.loop` on its thread).
/// `argv0` locates the runner exe so the settings manager can run the
/// production build-system check and spawn the Maker through it.
pub const Context = struct {
    rtctx: *zigscient.RuntimeContext,
    argv0: []const u8,
    workspace: []const u8,
    toolchain: ToolchainPaths,
    transport: *transport_mod.IntegrationTransport,
    client: *client_mod.Client,
};

pub const Scenario = struct {
    name: []const u8,
    fixture: []const u8,
    run: *const fn (*Context) anyerror!void,
};

/// Registry consumed by the runner.
pub const scenarios: []const Scenario = &.{
    @import("scenarios/spike_compile.zig").scenario,
    @import("scenarios/basic_compile.zig").scenario,
    @import("scenarios/multimod_features.zig").scenario,
};

/// Builds a settings manager wired to the harness toolchain paths (already
/// absolute — see `ToolchainPaths`), with the production build-system check
/// able to run: a real zig (resolved settings fill `zig_info`) and the
/// runner's own exe path as `self_file_path` (argv0 as-is when absolute,
/// else resolved against the cwd — the production `self_file_path`
/// resolution). The manager and its internals are allocated from
/// `allocator`; the caller owns the lifetime.
pub fn createSettingsManager(
    rtctx: *zigscient.RuntimeContext,
    toolchain: ToolchainPaths,
    argv0: []const u8,
    allocator: std.mem.Allocator,
) anyerror!*ls_kit.settings.Manager {
    const cwd = try std.process.currentPathAlloc(rtctx.io, allocator);
    const exe_path = if (std.fs.path.isAbsolute(argv0))
        argv0
    else
        try std.fs.path.resolveAlloc(allocator, &.{ cwd, argv0 });

    var settings: ls_kit.settings_helpers.UnresolvedSettings = .{
        .semantic_tokens = .full,
        .prefer_ast_check_as_child_process = false,
        .inlay_hints_exclude_single_argument = false,
        .inlay_hints_show_builtin = true,
        .zig_exe_path = toolchain.zig_exe,
        .zig_lib_path = toolchain.zig_lib,
        .global_cache_path = toolchain.global_cache,
    };

    const environ_map = try allocator.create(std.process.Environ.Map);
    environ_map.* = .init(std.testing.failing_allocator);
    const manager = try allocator.create(ls_kit.settings.Manager);
    manager.* = try ls_kit.settings.Manager.init(rtctx.io, allocator, environ_map, exe_path);
    try manager.setSettings(.frontend, &settings);
    _ = try manager.resolveSettings(allocator);
    return manager;
}
