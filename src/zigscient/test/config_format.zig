//! Tests for the config cache format compatibility machinery: the
//! fingerprint probe, the runtime check, and the `Configuration.load`
//! bounds validation that guards the fail-open path.

const std = @import("std");
const ls_kit = @import("ls-kit");
const test_options = @import("test_options");

test "config format: Configuration.load accepts an empty configuration" {
    const Configuration = std.Build.Configuration;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const empty: [@sizeOf(Configuration.Header)]u8 = std.mem.toBytes(std.mem.zeroes(Configuration.Header));
    var reader: std.Io.Reader = .fixed(&empty);
    _ = try Configuration.load(arena, &reader, empty.len);
}

test "config format: Configuration.load rejects declared lengths beyond the file size" {
    const Configuration = std.Build.Configuration;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A corrupt header must fail the bounds check before any allocation:
    // without it, arena.alloc would attempt max u32 * @sizeOf(Step) bytes
    // and fail with error.OutOfMemory instead of EndOfStream.
    var corrupt_header = std.mem.zeroes(Configuration.Header);
    corrupt_header.steps_len = std.math.maxInt(u32);
    const corrupt: [@sizeOf(Configuration.Header)]u8 = std.mem.toBytes(corrupt_header);
    var reader: std.Io.Reader = .fixed(&corrupt);
    try std.testing.expectError(
        error.EndOfStream,
        Configuration.load(arena, &reader, corrupt.len),
    );
}

test "config format: check compiles and runs the probe against the runtime zig" {
    if (!std.process.can_spawn) return error.SkipZigTest;
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const cwd = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(cwd);
    const zig_exe = try std.fs.path.resolveAlloc(allocator, &.{ cwd, test_options.zig_exe_path });
    defer allocator.free(zig_exe);
    const zig_lib = try std.fs.path.resolveAlloc(allocator, &.{ cwd, test_options.zig_lib_path });
    defer allocator.free(zig_lib);

    // An isolated cache dir: the real global cache may hold a result file,
    // which would turn the check into a cache hit and never exercise the
    // compile+run path this test exists for.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cache_path = try std.fs.path.join(allocator, &.{ cwd, ".zig-cache", "tmp", tmp.sub_path[0..] });
    defer allocator.free(cache_path);
    const cache_dir: std.Build.Cache.Directory = .{ .handle = tmp.dir, .path = cache_path };

    const result = try ls_kit.config_format_check.check(io, allocator, .{
        .zig_exe_path = zig_exe,
        .zig_lib_dir = zig_lib,
        .zig_version = try std.SemanticVersion.parse("0.0.0"),
        .global_cache_dir = cache_dir,
    });
    // The probe walks the same lib the expected fingerprint was computed
    // from (this build's own), so the two sides must agree exactly: guards
    // both the probe's compile command (a malformed argv made every check
    // fail open) and context-invariance of the fingerprint (hashing
    // context-dependent synthesized names made this a mismatch).
    try std.testing.expectEqual(ls_kit.config_format_check.Result.match, result);
}
