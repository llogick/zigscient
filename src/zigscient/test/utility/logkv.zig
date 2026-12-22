const std = @import("std");
const ls_kit = @import("ls-kit");

/// `logkv` emits through the scoped logger's static level methods, so a fake
/// logger type captures the formatted body instead of shipping it to a sink.
var captured: []const u8 = "";

const TestLog = struct {
    pub fn info(comptime fmt: []const u8, args: anytype) void {
        var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
        aw.writer.print(fmt, args) catch @panic("logkv format failed");
        captured = aw.toOwnedSlice() catch @panic("out of memory");
    }
};

test "logkv body" {
    ls_kit.logkv.info(TestLog, "changed", .{
        .source = "file",
        .field = "x",
        .old = @as(?bool, null),
        .new = true,
    });
    defer std.testing.allocator.free(captured);
    try std.testing.expectEqualStrings(
        "changed source=\"file\" field=\"x\" old=null new=true",
        captured,
    );
}
