const std = @import("std");
const builtin = @import("builtin");
const ls_kit = @import("ls-kit");
const test_options = @import("test_options");

const io = std.testing.io;
const allocator = std.testing.allocator;

test "LSP Server lifecycle" {
    var environ_map: std.process.Environ.Map = .init(std.testing.failing_allocator);
    var settings_manager: ls_kit.settings.Manager = try .init(io, allocator, &environ_map, null);
    defer settings_manager.deinit();

    var arena_allocator: std.heap.ArenaAllocator = .init(allocator);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();

    if (builtin.target.os.tag != .wasi) {
        const cwd = try std.process.currentPathAlloc(io, allocator);
        defer allocator.free(cwd);

        try settings_manager.setSettings(.frontend, &.{
            .zig_exe_path = try std.fs.path.resolveAlloc(arena, &.{ cwd, test_options.zig_exe_path }),
            .zig_lib_path = try std.fs.path.resolveAlloc(arena, &.{ cwd, test_options.zig_lib_path }),
            .global_cache_path = try std.fs.path.resolveAlloc(arena, &.{ cwd, test_options.global_cache_path }),
        });
    }

    var server: *ls_kit.Server = try .create(.{
        .io = io,
        .allocator = allocator,
        .transport = null,
        .settings_manager = &settings_manager,
    });
    defer server.destroy();

    try std.testing.expectEqual(ls_kit.Server.Status.uninitialized, server.status);
    _ = try server.sendRequestSync(arena, "initialize", .{ .capabilities = .{} });
    try std.testing.expectEqual(ls_kit.Server.Status.initializing, server.status);
    try server.sendNotificationSync(arena, "initialized", .{});
    try std.testing.expectEqual(ls_kit.Server.Status.initialized, server.status);
    _ = try server.sendRequestSync(arena, "shutdown", {});
    try std.testing.expectEqual(ls_kit.Server.Status.shutdown, server.status);
    try server.sendNotificationSync(arena, "exit", {});
    try std.testing.expectEqual(ls_kit.Server.Status.exiting_success, server.status);
}

test "rejected shutdown does not change the server status" {
    var environ_map: std.process.Environ.Map = .init(std.testing.failing_allocator);
    var settings_manager: ls_kit.settings.Manager = try .init(io, allocator, &environ_map, null);
    defer settings_manager.deinit();

    var arena_allocator: std.heap.ArenaAllocator = .init(allocator);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();

    const server: *ls_kit.Server = try .create(.{
        .io = io,
        .allocator = allocator,
        .transport = null,
        .settings_manager = &settings_manager,
    });
    defer server.destroy();

    try std.testing.expectEqual(ls_kit.Server.Status.uninitialized, server.status);
    try std.testing.expectError(error.InvalidRequest, server.sendRequestSync(arena, "shutdown", {}));
    // A rejected `shutdown` must not move the server out of `.uninitialized`.
    try std.testing.expectEqual(ls_kit.Server.Status.uninitialized, server.status);
}

test "exit before initialize exits with failure" {
    var environ_map: std.process.Environ.Map = .init(std.testing.failing_allocator);
    var settings_manager: ls_kit.settings.Manager = try .init(io, allocator, &environ_map, null);
    defer settings_manager.deinit();

    var arena_allocator: std.heap.ArenaAllocator = .init(allocator);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();

    const server: *ls_kit.Server = try .create(.{
        .io = io,
        .allocator = allocator,
        .transport = null,
        .settings_manager = &settings_manager,
    });
    defer server.destroy();

    try std.testing.expectEqual(ls_kit.Server.Status.uninitialized, server.status);
    try server.sendNotificationSync(arena, "exit", {});
    // The LSP specification: exiting without a preceding `shutdown` is a failure.
    try std.testing.expectEqual(ls_kit.Server.Status.exiting_failure, server.status);
}
