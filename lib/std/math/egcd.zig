const std = @import("std");
const builtin = @import("builtin");

/// Result of the Extended Euclidean Algorithm containing the GCD and Bézout coefficients.
/// For inputs a and b, returns gcd, x, y such that: a*x + b*y = gcd
pub fn Egcd(comptime T: type) type {
    const Gcd, const Coeff = switch (@typeInfo(T)) {
        .comptime_int => .{ comptime_int, comptime_int },
        .int => |info| blk: {
            std.debug.assert(info.bits < 65535);
            break :blk .{ @Int(.unsigned, info.bits), @Int(.signed, info.bits + 1) };
        },
        else => @compileError("egcd requires integer arguments"),
    };

    return struct {
        gcd: Gcd,
        x: Coeff,
        y: Coeff,
    };
}

/// Computes the Extended GCD of two integers.
/// Returns gcd(a, b) and Bézout coefficients x, y such that: a*x + b*y = gcd(a, b)
///
/// Works for `comptime_int` and all integer types from u0 to u65534 and i1 to i65534.
/// Note: u65535 and i65535 are not supported as we cannot create i65536 for coefficients.
///
/// Properties:
/// - gcd is always non-negative (following standard mathematical convention)
pub fn egcd(a: anytype, b: anytype) Egcd(@TypeOf(a, b)) {
    const T = @TypeOf(a, b);
    const Coeff = @FieldType(Egcd(T), "x");

    // Special case for (0, 0): the general algorithm would return (gcd=0, x=1, y=0),
    // but this fails for u0 where Coeff is i1 and cannot represent 1.
    // Returning (0, 0, 0) is mathematically valid since 0*0 + 0*0 = 0.
    if (a == 0 and b == 0) {
        return .{
            .gcd = 0,
            .x = 0,
            .y = 0,
        };
    }

    var r0: Coeff = a;
    var r1: Coeff = b;
    var s0: Coeff = 1;
    var s1: Coeff = 0;
    var t0: Coeff = 0;
    var t1: Coeff = 1;

    while (r1 != 0) {
        const q = @divTrunc(r0, r1);

        const r_temp = r0 -% q *% r1;
        r0 = r1;
        r1 = r_temp;

        const s_temp = s0 -% q *% s1;
        s0 = s1;
        s1 = s_temp;

        const t_temp = t0 -% q *% t1;
        t0 = t1;
        t1 = t_temp;
    }

    // Normalize gcd to be non-negative (standard mathematical convention)
    if (T == comptime_int or @typeInfo(T).int.signedness == .signed) {
        if (r0 < 0) {
            r0 = -r0;
            s0 = -s0;
            t0 = -t0;
        }
    }

    return .{
        .gcd = @intCast(r0),
        .x = s0,
        .y = t0,
    };
}

fn testEgcd(comptime T: type, a: T, b: T, gcd: @FieldType(Egcd(T), "gcd")) !void {
    const result = egcd(a, b);
    try std.testing.expectEqual(gcd, result.gcd);
    const Wide = if (T == comptime_int) comptime_int else @Int(.signed, 2 * @typeInfo(T).int.bits + 2);
    try std.testing.expectEqual(gcd, @as(Wide, a) * result.x + @as(Wide, b) * result.y);
}

test "unsigned" {
    try testEgcd(u32, 1071, 462, 21);
    try testEgcd(u32, 49865, 69811, 9973);
    try testEgcd(u32, 89, 144, 1); // consecutive Fibonacci numbers need the most steps for their size
    try testEgcd(u64, 90_000_000_000_000_000, 30_000_000_000_000_000, 30_000_000_000_000_000);
}

test "signed" {
    try testEgcd(i32, -1071, 462, 21);
    try testEgcd(i32, 1071, -462, 21);
    try testEgcd(i32, -1071, -462, 21);
    try testEgcd(i8, -128, -128, 128); // 128 doesn't fit in an i8
    try testEgcd(comptime_int, -1071, 462, 21);
}

test "zero arguments" {
    try std.testing.expectEqual(Egcd(u32){ .gcd = 0, .x = 0, .y = 0 }, egcd(@as(u32, 0), 0));
    try std.testing.expectEqual(Egcd(u32){ .gcd = 5, .x = 0, .y = 1 }, egcd(@as(u32, 0), 5));
    try std.testing.expectEqual(Egcd(u32){ .gcd = 7, .x = 1, .y = 0 }, egcd(@as(u32, 7), 0));
    try std.testing.expectEqual(Egcd(i32){ .gcd = 5, .x = 0, .y = -1 }, egcd(@as(i32, 0), -5));
    try std.testing.expectEqual(Egcd(i32){ .gcd = 7, .x = -1, .y = 0 }, egcd(@as(i32, -7), 0));
}

test "small types" {
    try testEgcd(u0, 0, 0, 0);
    try testEgcd(u1, 1, 1, 1);
    try testEgcd(i1, -1, -1, 1);
    try testEgcd(u3, 6, 4, 2);
    try testEgcd(i3, -3, 2, 1);
}

test "wide types" {
    if (builtin.zig_backend == .stage2_c) return error.SkipZigTest; // TODO: C backend missing big integer helpers
    try testEgcd(u128, 123456789012345678901234567890, 987654321098765432109876543210, 9000000000900000000090);
    try testEgcd(i256, -123456789012345678901234567890, 987654321098765432109876543210, 9000000000900000000090);
    try testEgcd(
        u512,
        123456789012345678901234567890123456789012345678901234567890,
        987654321098765432109876543210987654321098765432109876543210,
        9000000000900000000090000000009000000000900000000090,
    );
}
