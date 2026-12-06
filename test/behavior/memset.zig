const std = @import("std");
const builtin = @import("builtin");
const expect = std.testing.expect;

test "@memset on array pointers" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest;
    if (builtin.cpu.arch.isSpirv()) return error.SkipZigTest;

    try testMemsetArray();
    try comptime testMemsetArray();
}

fn testMemsetArray() !void {
    {
        // memset array to non-undefined, ABI size == 1
        var foo: [20]u8 = undefined;
        @memset(&foo, 'A');
        try expect(foo[0] == 'A');
        try expect(foo[11] == 'A');
        try expect(foo[19] == 'A');
    }
    {
        // memset array to non-undefined, ABI size > 1
        var foo: [20]u32 = undefined;
        @memset(&foo, 1234);
        try expect(foo[0] == 1234);
        try expect(foo[11] == 1234);
        try expect(foo[19] == 1234);
    }
}

test "@memset preserves array sentinel" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest;
    if (builtin.cpu.arch.isSpirv()) return error.SkipZigTest;

    try testMemsetArraySentinel();
    try comptime testMemsetArraySentinel();
}

fn testMemsetArraySentinel() !void {
    var value: u32 = 42;
    _ = &value;
    var array: [3:0]u32 = .{ 1, 2, 3 };

    @memset(&array, value);

    try expect(array[0] == value);
    try expect(array[1] == value);
    try expect(array[2] == value);
    try expect(array[3] == 0);
}

test "@memset on slices" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest;
    if (builtin.cpu.arch.isSpirv()) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    try testMemsetSlice();
    try comptime testMemsetSlice();
}

fn testMemsetSlice() !void {
    {
        // memset slice to non-undefined, ABI size == 1
        var array: [20]u8 = undefined;
        var len = array.len;
        _ = &len;
        const slice = array[0..len];
        @memset(slice, 'A');
        try expect(slice[0] == 'A');
        try expect(slice[11] == 'A');
        try expect(slice[19] == 'A');
    }
    {
        // memset slice to non-undefined, ABI size > 1
        var array: [20]u32 = undefined;
        var len = array.len;
        _ = &len;
        const slice = array[0..len];
        @memset(slice, 1234);
        try expect(slice[0] == 1234);
        try expect(slice[11] == 1234);
        try expect(slice[19] == 1234);
    }
}

test "memset with bool element" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest;
    if (builtin.cpu.arch.isSpirv()) return error.SkipZigTest;

    var buf: [5]bool = undefined;
    @memset(&buf, true);
    try expect(buf[2]);
    try expect(buf[4]);
}

test "memset with 1-byte struct element" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest;
    if (builtin.cpu.arch.isSpirv()) return error.SkipZigTest;

    const S = struct { x: bool };
    var buf: [5]S = undefined;
    @memset(&buf, .{ .x = true });
    try expect(buf[2].x);
    try expect(buf[4].x);
}

test "memset with 1-byte array element" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest;
    if (builtin.cpu.arch.isSpirv()) return error.SkipZigTest;

    const A = [1]bool;
    var buf: [5]A = undefined;
    @memset(&buf, .{true});
    try expect(buf[2][0]);
    try expect(buf[4][0]);
}

test "memset with large array element, runtime known" {
    if (builtin.zig_backend == .stage2_aarch64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest;
    if (builtin.cpu.arch.isSpirv()) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    const A = [128]u64;
    var buf: [5]A = undefined;
    var runtime_known_element: A = @splat(0);
    _ = &runtime_known_element;
    @memset(&buf, runtime_known_element);
    for (buf[0]) |elem| try expect(elem == 0);
    for (buf[1]) |elem| try expect(elem == 0);
    for (buf[2]) |elem| try expect(elem == 0);
    for (buf[3]) |elem| try expect(elem == 0);
    for (buf[4]) |elem| try expect(elem == 0);
}

test "memset with large array element, comptime known" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest;
    if (builtin.cpu.arch.isSpirv()) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    const A = [128]u64;
    var buf: [5]A = undefined;
    const comptime_known_element: A = @splat(0);
    @memset(&buf, comptime_known_element);
    for (buf[0]) |elem| try expect(elem == 0);
    for (buf[1]) |elem| try expect(elem == 0);
    for (buf[2]) |elem| try expect(elem == 0);
    for (buf[3]) |elem| try expect(elem == 0);
    for (buf[4]) |elem| try expect(elem == 0);
}

test "@memset provides result type" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest;
    if (builtin.cpu.arch.isSpirv()) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    const S = struct { x: u32 };

    var buf1: [5]S = undefined;
    @memset(&buf1, .{ .x = @intCast(12) });

    var buf2: [5]S = undefined;
    @memset(@as([]S, &buf2), .{ .x = @intCast(34) });

    for (buf1) |s| try expect(s.x == 12);
    for (buf2) |s| try expect(s.x == 34);
}

test "zero keys with @memset" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.cpu.arch.isSpirv()) return error.SkipZigTest;

    const Keys = struct {
        up: bool,
        down: bool,
        left: bool,
        right: bool,
        var keys: @This() = undefined;
    };
    @memset(@as([*]u8, @ptrCast(&Keys.keys))[0..@sizeOf(@TypeOf(Keys.keys))], 0);
    try expect(!Keys.keys.up);
    try expect(!Keys.keys.down);
    try expect(!Keys.keys.left);
    try expect(!Keys.keys.right);
}

test "@memset with zero-length array" {
    var array: [0]usize = undefined;
    @memset(&array, 0);
}

test "@memset a global array" {
    if (builtin.cpu.arch.isSpirv()) return error.SkipZigTest;

    const S = struct {
        var array_u8: [1]u8 = .{1};
        const slice_u8: []u8 = &array_u8;
        var array_u32: [1]u32 = .{10};
        const slice_u32: []u32 = &array_u32;
    };

    try expect(S.array_u8[0] == 1);
    @memset(&S.array_u8, 2);
    try expect(S.array_u8[0] == 2);
    @memset(&S.array_u8, S.array_u8[0] + 1);
    try expect(S.array_u8[0] == 3);
    @memset(S.slice_u8, 4);
    try expect(S.array_u8[0] == 4);
    @memset(S.slice_u8, S.array_u8[0] + 1);
    try expect(S.array_u8[0] == 5);

    try expect(S.array_u32[0] == 10);
    @memset(&S.array_u32, 20);
    try expect(S.array_u32[0] == 20);
    @memset(&S.array_u32, S.array_u32[0] + 10);
    try expect(S.array_u32[0] == 30);
    @memset(S.slice_u32, 40);
    try expect(S.array_u32[0] == 40);
    @memset(S.slice_u32, S.array_u32[0] + 10);
    try expect(S.array_u32[0] == 50);
}

test "@memset array of booleans" {
    if (builtin.cpu.arch.isSpirv()) return error.SkipZigTest;

    const S = struct {
        var x: bool = false;
        var y: [1]bool = undefined;
    };
    @memset(&S.y, S.x);
}

test "@memset a slice with every register in use" {
    if (builtin.cpu.arch.isSpirv()) return error.SkipZigTest;

    const S = struct {
        noinline fn fill(pad: u64, slice: []u32, values: *const [9]u64) u64 {
            const v0 = values[0];
            const v1 = values[1];
            const v2 = values[2];
            const v3 = values[3];
            const v4 = values[4];
            const v5 = values[5];
            const v6 = values[6];
            const v7 = values[7];
            const v8 = values[8];
            @memset(slice, 1);
            return pad +% v0 +% v1 +% v2 +% v3 +% v4 +% v5 +% v6 +% v7 +% v8;
        }
    };
    var array: [3]u32 = @splat(0);
    const values: [9]u64 = @splat(1);
    try expect(S.fill(1, &array, &values) == 10);
    try expect(array[0] == 1 and array[1] == 1 and array[2] == 1);
}

test "@memset an array field with every register in use" {
    if (builtin.cpu.arch.isSpirv()) return error.SkipZigTest;

    const S = struct {
        const Holder = extern struct { head: u8, array: [3]u32 };

        noinline fn fill(pad: u64, holder: *Holder, keep: u64, values: *const [10]u64) u64 {
            const v0 = values[0];
            const v1 = values[1];
            const v2 = values[2];
            const v3 = values[3];
            const v4 = values[4];
            const v5 = values[5];
            const v6 = values[6];
            const v7 = values[7];
            const v8 = values[8];
            const v9 = values[9];
            @memset(&holder.array, 1);
            return pad +% keep +% v0 +% v1 +% v2 +% v3 +% v4 +% v5 +% v6 +% v7 +% v8 +% v9;
        }
    };
    var holder: S.Holder = .{ .head = 0, .array = @splat(0) };
    const values: [10]u64 = @splat(1);
    try expect(S.fill(1, &holder, 1, &values) == 12);
    try expect(holder.array[0] == 1 and holder.array[1] == 1 and holder.array[2] == 1);
}
