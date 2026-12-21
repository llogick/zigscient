//! Tests for the config cache format compatibility machinery: the
//! fingerprint probe, the runtime check, and the `Configuration.load`
//! bounds validation that guards the fail-open path.

const std = @import("std");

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
