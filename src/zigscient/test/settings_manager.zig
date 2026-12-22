//! Tests for the cheap paths of `settings.Manager`.
//!
//! A redundant configuration round must not mark the manager dirty: `is_dirty`
//! is what makes `resolveSettings` re-run the `zig` probes, and a client that
//! re-sends identical settings should not cost two subprocesses.

const std = @import("std");
const builtin = @import("builtin");
const ls_kit = @import("ls-kit");
const test_options = @import("test_options");

const Manager = ls_kit.settings.Manager;
const UnresolvedSettings = ls_kit.settings.UnresolvedSettings;

/// A manager that looks like it has already resolved zig, without spawning
/// anything. The redundancy check only looks at `zig_info`, so a fake is enough.
fn initResolvedManager(environ_map: *std.process.Environ.Map) !Manager {
    var manager: Manager = try .init(std.testing.io, std.testing.allocator, environ_map, null);
    manager.zig_info = .{
        .path = "/nonexistent/zig",
        .version = .{ .major = 0, .minor = 15, .patch = 0 },
        .env = .{
            .zig_exe = "/nonexistent/zig",
            .lib_dir = null,
            .std_dir = "/nonexistent/std",
            .global_cache_dir = "/nonexistent/cache",
            .version = "0.15.0",
        },
    };
    return manager;
}

test "setSettings - identical settings are a no-op" {
    var environ_map: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ_map.deinit();

    var manager = try initResolvedManager(&environ_map);
    defer manager.deinit();

    const settings: UnresolvedSettings = .{ .semantic_tokens = .full, .enable_snippets = false };

    manager.impl.is_dirty = false;
    try manager.setSettings(.frontend, &settings);
    try std.testing.expect(manager.impl.is_dirty);

    // Stand in for a completed `resolveSettings`.
    manager.impl.is_dirty = false;

    // The same values again: no store, no dirty flag, so nothing is resolved.
    try manager.setSettings(.frontend, &settings);
    try std.testing.expect(!manager.impl.is_dirty);

    // A real change must still be seen.
    const changed: UnresolvedSettings = .{ .semantic_tokens = .full, .enable_snippets = true };
    try manager.setSettings(.frontend, &changed);
    try std.testing.expect(manager.impl.is_dirty);
}

test "setSettings - identical settings stay retryable without a zig resolution" {
    var environ_map: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ_map.deinit();

    var manager: Manager = try .init(std.testing.io, std.testing.allocator, &environ_map, null);
    defer manager.deinit();
    try std.testing.expect(manager.zig_info == null);

    const settings: UnresolvedSettings = .{ .semantic_tokens = .full };

    try manager.setSettings(.frontend, &settings);
    manager.impl.is_dirty = false;

    // zig was never found. An identical nudge is the only way to retry, so it
    // must not be swallowed by the redundancy check.
    try manager.setSettings(.frontend, &settings);
    try std.testing.expect(manager.impl.is_dirty);
}

// A redundant resolve must not re-run `zig build-exe --show-builtin`. That probe
// is observable because it rewrites `default_builtin_source.zig` in the global
// cache: delete the file, resolve again with an unchanged zig executable, and it
// must stay deleted. Without the cached derived paths the block runs again and
// recreates it.
test "resolveSettings - an unchanged zig is not re-probed" {
    if (builtin.target.os.tag == .wasi or !std.process.can_spawn) return error.SkipZigTest;

    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var arena_allocator: std.heap.ArenaAllocator = .init(allocator);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();

    var environ_map: std.process.Environ.Map = .init(std.testing.failing_allocator);
    defer environ_map.deinit();

    var manager: Manager = try .init(io, allocator, &environ_map, null);
    defer manager.deinit();

    const cwd = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(cwd);

    // A private cache directory, so deleting the generated builtin source cannot
    // affect any other test.
    const global_cache_path = try std.fs.path.join(arena, &.{
        try std.fs.path.resolveAlloc(arena, &.{ cwd, test_options.global_cache_path }),
        "p25-probe-cache",
    });

    try manager.setSettings(.frontend, &.{
        .zig_exe_path = try std.fs.path.resolveAlloc(arena, &.{ cwd, test_options.zig_exe_path }),
        .zig_lib_path = try std.fs.path.resolveAlloc(arena, &.{ cwd, test_options.zig_lib_path }),
        .global_cache_path = global_cache_path,
    });

    {
        var result = try manager.resolveSettings(allocator);
        defer result.deinit(allocator);
    }

    const builtin_path = manager.settings.builtin_path orelse return error.MissingBuiltinPath;
    // `zig env` allocates its result in the manager arena, so an untouched
    // `zig_info` means the probe did not run again.
    const zig_env_ptr = manager.zig_info.?.env.zig_exe.ptr;
    try std.Io.Dir.deleteFileAbsolute(io, builtin_path);

    // Same zig, and nothing that would invalidate the derived paths: this is the
    // round that used to re-run `zig env` and `--show-builtin`.
    manager.impl.is_dirty = true;
    {
        var result = try manager.resolveSettings(allocator);
        defer result.deinit(allocator);
    }

    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.accessAbsolute(io, builtin_path, .{}),
    );
    try std.testing.expectEqual(zig_env_ptr, manager.zig_info.?.env.zig_exe.ptr);
}

// Unsetting `zig_lib_path` must retract the previously resolved value: the
// gap-fill for `zig_unchanged` rounds would otherwise keep the old value
// forever, so a client that clears the setting never sees a re-resolution.
test "resolveSettings - unsetting zig_lib_path re-derives it from zig env" {
    if (builtin.target.os.tag == .wasi or !std.process.can_spawn) return error.SkipZigTest;

    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var arena_allocator: std.heap.ArenaAllocator = .init(allocator);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();

    var environ_map: std.process.Environ.Map = .init(std.testing.failing_allocator);
    defer environ_map.deinit();

    var manager: Manager = try .init(io, allocator, &environ_map, null);
    defer manager.deinit();

    const cwd = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(cwd);

    const global_cache_path = try std.fs.path.join(arena, &.{
        try std.fs.path.resolveAlloc(arena, &.{ cwd, test_options.global_cache_path }),
        "p26-unset-cache",
    });

    // A directory that is certainly not the Zig std lib, so re-derivation
    // after unsetting cannot accidentally produce the same value.
    const explicit_lib = try std.fs.path.join(arena, &.{ cwd, "doc" });

    try manager.setSettings(.frontend, &.{
        .zig_exe_path = try std.fs.path.resolveAlloc(arena, &.{ cwd, test_options.zig_exe_path }),
        .zig_lib_path = explicit_lib,
        .global_cache_path = global_cache_path,
    });

    {
        var result = try manager.resolveSettings(allocator);
        defer result.deinit(allocator);
        try std.testing.expect(result.did_change.zig_lib_path);
        try std.testing.expectEqualStrings(explicit_lib, manager.settings.zig_lib_path.?);
    }

    try manager.setSettings(.frontend, &.{
        .zig_exe_path = try std.fs.path.resolveAlloc(arena, &.{ cwd, test_options.zig_exe_path }),
        .zig_lib_path = null,
        .global_cache_path = global_cache_path,
    });

    {
        var result = try manager.resolveSettings(allocator);
        defer result.deinit(allocator);
        try std.testing.expect(result.did_change.zig_lib_path);

        const lib_dir = manager.zig_info.?.env.lib_dir orelse return error.SkipZigTest;
        const expected = if (std.fs.path.isAbsolute(lib_dir))
            lib_dir
        else
            try std.fs.path.join(arena, &.{ cwd, lib_dir });
        try std.testing.expectEqualStrings(expected, manager.settings.zig_lib_path.?);
    }
}

// The resolved directories must never outlive the path they were opened for.
// A `zig_lib_path` that fails validation is re-derived from `zig env` when
// zig resolves; when it does not (bogus exe), nothing can re-derive it and
// the previously opened directory must go null with it instead of staying
// readable through a stale handle.
test "resolveSettings - an unresolvable zig_lib_path clears the resolved dir" {
    if (builtin.target.os.tag == .wasi or !std.process.can_spawn) return error.SkipZigTest;

    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var arena_allocator: std.heap.ArenaAllocator = .init(allocator);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();

    var environ_map: std.process.Environ.Map = .init(std.testing.failing_allocator);
    defer environ_map.deinit();

    var manager: Manager = try .init(io, allocator, &environ_map, null);
    defer manager.deinit();

    const cwd = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(cwd);

    const global_cache_path = try std.fs.path.join(arena, &.{
        try std.fs.path.resolveAlloc(arena, &.{ cwd, test_options.global_cache_path }),
        "p27-invalid-cache",
    });

    // A zig that does not exist: `zig_info` stays null, so resolution cannot
    // re-derive a missing `zig_lib_path` from `zig env`.
    const bogus_exe = try std.fs.path.join(arena, &.{ cwd, "no-such-zig-p27" });

    const explicit_lib = try std.fs.path.join(arena, &.{ cwd, "doc" });

    try manager.setSettings(.frontend, &.{
        .zig_exe_path = bogus_exe,
        .zig_lib_path = explicit_lib,
        .global_cache_path = global_cache_path,
    });

    {
        var result = try manager.resolveSettings(allocator);
        defer result.deinit(allocator);
        // The precondition for the stale-handle regression: the explicit path
        // opened fine, so a directory is installed even though zig never
        // resolved.
        try std.testing.expect(manager.zig_info == null);
        try std.testing.expect(manager.zig_lib_dir != null);
    }

    const missing_lib = try std.fs.path.join(arena, &.{ cwd, "no-such-lib-dir-p27" });

    try manager.setSettings(.frontend, &.{
        .zig_exe_path = bogus_exe,
        .zig_lib_path = missing_lib,
        .global_cache_path = global_cache_path,
    });

    {
        var result = try manager.resolveSettings(allocator);
        defer result.deinit(allocator);
        // Validation nulls the unusable path and nothing can re-derive it;
        // the resolved dir must go null with it rather than keeping the
        // handle of the previous directory.
        try std.testing.expect(manager.settings.zig_lib_path == null);
        try std.testing.expect(manager.zig_lib_dir == null);
    }
}
