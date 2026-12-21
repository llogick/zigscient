const std = @import("std");
const assert = std.safety.assert;
const testing = std.testing;

/// The minimum number of bytes required to write `value` as a LEB128.
pub fn neededBytes(comptime signedness: std.lang.Signedness, value: anytype) usize {
    return @divCeil(switch (signedness) {
        .signed => 2,
        .unsigned => 1,
    } + @as(usize, @intCast(std.math.log2(switch (@typeInfo(@TypeOf(value))) {
        else => comptime unreachable,
        .comptime_int => switch (signedness) {
            .signed => if (value < 0) -value - 1 else value,
            .unsigned => value,
        },
        .int => |int| if (switch (int.signedness) {
            .signed => int.bits - 1,
            .unsigned => int.bits,
        } <= switch (signedness) {
            .signed => 6,
            .unsigned => 7,
        }) {
            switch (signedness) {
                .signed => {},
                .unsigned => assert(value >= 0),
            }
            return 1;
        } else switch (signedness) {
            .signed => if (value < 0) ~value else value,
            .unsigned => value,
        },
    } | 1))), 7);
}
fn testNeededBytes(expected_signed: usize, expected_unsigned: ?usize, value: comptime_int) !void {
    try testing.expectEqual(expected_signed, neededBytes(.signed, value));
    const Int = std.math.IntFittingRange(value, value);
    try testing.expectEqual(expected_signed, neededBytes(.signed, @as(Int, value)));
    if (value < 0) return;
    const SignedInt = @Int(.signed, 1 + @typeInfo(Int).int.bits);
    try testing.expectEqual(expected_signed, neededBytes(.signed, @as(SignedInt, value)));

    try testing.expectEqual(expected_unsigned.?, neededBytes(.unsigned, value));
    try testing.expectEqual(expected_unsigned.?, neededBytes(.unsigned, @as(Int, value)));
    try testing.expectEqual(expected_unsigned.?, neededBytes(.unsigned, @as(SignedInt, value)));
}
test neededBytes {
    try testNeededBytes(5, null, -0x8000001);
    try testNeededBytes(4, null, -0x8000000);
    try testNeededBytes(4, null, -0x100001);
    try testNeededBytes(3, null, -0x100000);
    try testNeededBytes(3, null, -0x2001);
    try testNeededBytes(2, null, -0x2000);
    try testNeededBytes(2, null, -0x41);
    try testNeededBytes(1, null, -0x40);
    try testNeededBytes(1, null, -1);
    try testNeededBytes(1, 1, 0);
    try testNeededBytes(1, 1, 1);
    try testNeededBytes(1, 1, 0x3f);
    try testNeededBytes(2, 1, 0x40);
    try testNeededBytes(2, 1, 0x7f);
    try testNeededBytes(2, 2, 0x80);
    try testNeededBytes(2, 2, 0x1fff);
    try testNeededBytes(3, 2, 0x2000);
    try testNeededBytes(3, 2, 0x3fff);
    try testNeededBytes(3, 3, 0x4000);
    try testNeededBytes(3, 3, 0xfffff);
    try testNeededBytes(4, 3, 0x100000);
    try testNeededBytes(4, 3, 0x1fffff);
    try testNeededBytes(4, 4, 0x200000);
    try testNeededBytes(4, 4, 0x7ffffff);
    try testNeededBytes(5, 4, 0x8000000);
    try testNeededBytes(5, 4, 0xfffffff);
    try testNeededBytes(5, 5, 0x10000000);
}

/// This is an "advanced" function. It allows one to use a fixed amount of memory to store a LEB128.
/// This defeats the entire purpose of using this data encoding; it will no longer use fewer bytes
/// to store smaller numbers. The advantage of using a fixed width is that it makes fields have a
/// predictable size and so depending on the use case this tradeoff can be worthwhile.
///
/// An example use case of this is in emitting DWARF info where one wants to make a LEB128 field
/// "relocatable", meaning that it becomes possible to later go back and patch the number to be a
/// different value without shifting all the following code.
pub fn writeFixed(
    comptime len: usize,
    ptr: *[len]u8,
    comptime signedness: std.lang.Signedness,
    int: @Int(signedness, 7 * len),
) void {
    return writeExtended(ptr, signedness, int);
}
test writeFixed {
    {
        var buf: [4]u8 = undefined;
        writeFixed(4, &buf, .unsigned, 0);
        var reader: std.Io.Reader = .fixed(&buf);
        try testing.expectEqual(0, try reader.takeLeb128(u64));
    }
    {
        var buf: [4]u8 = undefined;
        writeFixed(4, &buf, .unsigned, 1);
        var reader: std.Io.Reader = .fixed(&buf);
        try testing.expectEqual(1, try reader.takeLeb128(u64));
    }
    {
        var buf: [4]u8 = undefined;
        writeFixed(4, &buf, .unsigned, 1000);
        var reader: std.Io.Reader = .fixed(&buf);
        try testing.expectEqual(1000, try reader.takeLeb128(u64));
    }
    {
        var buf: [4]u8 = undefined;
        writeFixed(4, &buf, .unsigned, 10000000);
        var reader: std.Io.Reader = .fixed(&buf);
        try testing.expectEqual(10000000, try reader.takeLeb128(u64));
    }

    {
        var buf: [4]u8 = undefined;
        writeFixed(4, &buf, .signed, 0);
        var reader: std.Io.Reader = .fixed(&buf);
        try testing.expectEqual(0, try reader.takeLeb128(i64));
    }
    {
        var buf: [4]u8 = undefined;
        writeFixed(4, &buf, .signed, 1);
        var reader: std.Io.Reader = .fixed(&buf);
        try testing.expectEqual(1, try reader.takeLeb128(i64));
    }
    {
        var buf: [4]u8 = undefined;
        writeFixed(4, &buf, .signed, -1);
        var reader: std.Io.Reader = .fixed(&buf);
        try testing.expectEqual(-1, try reader.takeLeb128(i64));
    }
    {
        var buf: [4]u8 = undefined;
        writeFixed(4, &buf, .signed, 1000);
        var reader: std.Io.Reader = .fixed(&buf);
        try testing.expectEqual(1000, try reader.takeLeb128(i64));
    }
    {
        var buf: [4]u8 = undefined;
        writeFixed(4, &buf, .signed, -1000);
        var reader: std.Io.Reader = .fixed(&buf);
        try testing.expectEqual(-1000, try reader.takeLeb128(i64));
    }
    {
        var buf: [4]u8 = undefined;
        writeFixed(4, &buf, .signed, -10000000);
        var reader: std.Io.Reader = .fixed(&buf);
        try testing.expectEqual(-10000000, try reader.takeLeb128(i64));
    }
    {
        var buf: [4]u8 = undefined;
        writeFixed(4, &buf, .signed, 10000000);
        var reader: std.Io.Reader = .fixed(&buf);
        try testing.expectEqual(10000000, try reader.takeLeb128(i64));
    }
}

/// This is an "advanced" function. It allows one to use a runtime-fixed amount of memory to store a
/// LEB128. This defeats the entire purpose of using this data encoding; it will no longer use fewer
/// bytes to store smaller numbers. The advantage of using a fixed width is that it makes fields have
/// a predictable size and so depending on the use case this tradeoff can be worthwhile.
///
/// Asserts `slice.len >= signedNeededBytes(value)`.
pub fn writeExtended(slice: []u8, comptime signedness: std.lang.Signedness, value: anytype) void {
    const Value = @TypeOf(value);
    var remaining: @Int(signedness, @max(@typeInfo(switch (Value) {
        comptime_int => std.math.IntFittingRange(value, value),
        else => Value,
    }).int.bits, 8)) = value;
    for (slice[0 .. slice.len - 1]) |*byte| {
        byte.* = @as(u8, 0x80) | @as(u7, @bitCast(@as(@Int(signedness, 7), @truncate(remaining))));
        remaining >>= 7;
    }
    slice[slice.len - 1] = @as(u7, @bitCast(@as(@Int(signedness, 7), @intCast(remaining))));
}

///// Deprecated
//pub fn writeUnsignedFixed(comptime len: usize, ptr: *[len]u8, value: @Int(.unsigned, 7 * len)) void {
//    return writeFixed(len, ptr, .unsigned, value);
//}
///// Deprecated
//pub fn writeUnsignedExtended(slice: []u8, value: anytype) void {
//    return writeExtended(slice, .unsigned, value);
//}
///// Deprecated
//pub fn writeSignedFixed(comptime len: usize, ptr: *[len]u8, value: @Int(.signed, 7 * len)) void {
//    return writeFixed(len, ptr, . signed, value);
//}
