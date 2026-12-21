const builtin = @import("builtin");
const std = @import("std");
const assert = std.safety.assert;
const expect = std.testing.expect;

comptime {
    assert(@freeze(undef(bool)) == false);
    assert(@freeze(undef(i32)) == 0);

    assert(@freeze(undef(@Vector(2, bool)))[1] == false);
    assert(@freeze(undef(@Vector(2, i32)))[1] == 0);

    assert(@freeze(@Vector(2, bool){ true, undefined })[0] == true);
    assert(@freeze(@Vector(2, bool){ true, undefined })[1] == false);
    assert(@freeze(@Vector(2, i32){ -1, undefined })[0] == -1);
    assert(@freeze(@Vector(2, i32){ -1, undefined })[1] == 0);
}

test "@freeze bool" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    // ubsan panic: load of value 15, which is not valid for type 'bool'
    if (builtin.zig_backend == .stage2_c) return error.SkipZigTest;

    // Tests that we don't trip the "corrupt switch" safety check.
    switch (@freeze(undef(bool))) {
        false, true => {},
    }
}

test "@freeze bool vector" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_wasm) return error.SkipZigTest;
    // ubsan panic: load of value 15, which is not valid for type 'bool'
    if (builtin.zig_backend == .stage2_c) return error.SkipZigTest;

    var v: @Vector(4, bool) = .{ false, undefined, true, undefined };
    v = @freeze(v);
    try expect(@reduce(.Or, v));
    try expect(!v[0]);
    switch (v[1]) {
        false, true => {},
    }
    try expect(v[2]);
    switch (v[3]) {
        false, true => {},
    }
}

test "@freeze integer" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    // Tests that we don't trip the "corrupt switch" safety check.
    switch (@freeze(undef(u2))) {
        0, 1, 2, 3 => {},
    }
    switch (@freeze(undef(i2))) {
        -2, -1, 0, 1 => {},
    }
    switch (@freeze(undef(u10))) {
        else => {},
    }
    switch (@freeze(undef(i10))) {
        else => {},
    }
    switch (@freeze(undef(u50))) {
        else => {},
    }
    switch (@freeze(undef(i50))) {
        else => {},
    }
    switch (@freeze(undef(u81))) {
        else => {},
    }
    switch (@freeze(undef(i81))) {
        else => {},
    }
    switch (@freeze(undef(u128))) {
        else => {},
    }
    switch (@freeze(undef(u128))) {
        else => {},
    }
    switch (@freeze(undef(u129))) {
        else => {},
    }
    switch (@freeze(undef(u129))) {
        else => {},
    }

    try expect(@freeze(runtime(i7, -1)) == -1);
    try expect(@freeze(runtime(i8, -1)) == -1);
    try expect(@freeze(runtime(i11, -1)) == -1);
    try expect(@freeze(runtime(i16, -1)) == -1);
    try expect(@freeze(runtime(i20, -1)) == -1);
    try expect(@freeze(runtime(i32, -1)) == -1);
    try expect(@freeze(runtime(i49, -1)) == -1);
    try expect(@freeze(runtime(i64, -1)) == -1);
    try expect(@freeze(runtime(i100, -1)) == -1);
    try expect(@freeze(runtime(i128, -1)) == -1);
    try expect(@freeze(runtime(i129, -1)) == -1);
}

test "@freeze integer vector" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_wasm) return error.SkipZigTest;

    var v: @Vector(4, i2) = .{ -2, undefined, 1, undefined };
    v = @freeze(v);
    try expect(v[0] == -2);
    switch (v[1]) {
        -2, -1, 0, 1 => {},
    }
    try expect(v[2] == 1);
    switch (v[3]) {
        -2, -1, 0, 1 => {},
    }
}

test "compare frozen integer vector" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_wasm) return error.SkipZigTest;

    var a: @Vector(4, i30) = .{ std.math.minInt(i30), undefined, 10, undefined };
    var b: @Vector(4, i30) = .{ undefined, -1, 1, undefined };
    a = @freeze(a);
    b = @freeze(b);
    const result = a <= b;
    try expect(result[0]);
    switch (result[1]) {
        else => {},
    }
    try expect(!result[2]);
    switch (result[3]) {
        else => {},
    }
}

test "freeze integer comparison" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_wasm) return error.SkipZigTest;

    const a = runtime(@Vector(4, i30), .{ std.math.minInt(i30), undefined, 10, undefined });
    const b = runtime(@Vector(4, i30), .{ undefined, -1, 1, undefined });
    const result = @freeze(a <= b);
    switch (result[0]) {
        else => {},
    }
    switch (result[1]) {
        else => {},
    }
    try expect(!result[2]);
    switch (result[3]) {
        else => {},
    }
}

fn undef(comptime T: type) T {
    return undefined;
}

fn runtime(comptime T: type, value: T) T {
    return value;
}
