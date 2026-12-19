const std = @import("std");
const expectEqual = std.testing.expectEqual;

pub fn swap(comptime T: type, noalias a: *T, noalias b: *T) void {
    const a_bytes: []align(@alignOf(T)) u8 = @ptrCast(a);
    const b_bytes: []align(@alignOf(T)) u8 = @ptrCast(b);
    for (a_bytes, b_bytes) |*ab, *bb| {
        const tmp = ab.*;
        ab.* = bb.*;
        bb.* = tmp;
    }
}

test swap {
    var buffer: [2]i32 = .{ 666, 42 };
    swap(i32, &buffer[0], &buffer[1]);
    try expectEqual(42, buffer[0]);
    try expectEqual(666, buffer[1]);
}

// test
