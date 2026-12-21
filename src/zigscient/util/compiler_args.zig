const std = @import("std");
const assert = std.safety.assert;

/// Returns `args` without the zigscient `mzc` dispatch marker. The marker
/// belongs to zigscient's own CLI dispatch; the vendored compiler assumes a
/// bare `zig <cmd> ...` argv layout — the command sits at `args[1]`, its
/// argument scan starts at `args[2]`, and child-process argv construction
/// shaves off only `args[0]` — so the marker must not cross this boundary.
/// Precondition: `args.len >= 2` and `args[1]` is the marker; the caller's
/// dispatch guarantees both.
pub fn stripDispatchMarker(
    arena: std.mem.Allocator,
    args: []const [:0]const u8,
) ![]const [:0]const u8 {
    assert(args.len >= 2);
    const stripped = try arena.alloc([:0]const u8, args.len - 1);
    stripped[0] = args[0];
    @memcpy(stripped[1..], args[2..]);
    return stripped;
}

test "stripDispatchMarker removes the mzc dispatch marker" {
    var arena_instance = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_instance.deinit();

    const argv = [_][:0]const u8{ "zigscient", "mzc", "build-exe", "main.zig" };
    const stripped = try stripDispatchMarker(arena_instance.allocator(), &argv);
    try std.testing.expectEqual(@as(usize, 3), stripped.len);
    try std.testing.expectEqualStrings("zigscient", stripped[0]);
    try std.testing.expectEqualStrings("build-exe", stripped[1]);
    try std.testing.expectEqualStrings("main.zig", stripped[2]);
}

test "stripDispatchMarker with only the marker leaves the program path" {
    var arena_instance = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_instance.deinit();

    const argv = [_][:0]const u8{ "zigscient", "mzc" };
    const stripped = try stripDispatchMarker(arena_instance.allocator(), &argv);
    try std.testing.expectEqual(@as(usize, 1), stripped.len);
    try std.testing.expectEqualStrings("zigscient", stripped[0]);
}
