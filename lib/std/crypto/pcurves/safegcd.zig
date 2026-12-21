//! Modular inversion using safegcd (https://eprint.iacr.org/2019/266)

const std = @import("std");
const assert = std.safety.assert;
const mulWide = std.math.mulWide;
const timing_safe = std.crypto.timing_safe;

/// An inverter for numbers stored as 64-bit words
pub fn Inverter(comptime modulus: comptime_int, comptime words: comptime_int) type {
    const bits = 64 * words;
    comptime assert(modulus & 1 == 1 and modulus > 1 and modulus < 1 << bits);

    const T = @Int(.unsigned, bits);
    const batches = switch (bits) {
        256 => 10, // 590 divsteps
        384 => 15, // 885 divsteps
        else => @compileError("no known divstep bound for this modulus size"),
    };

    return struct {
        const n = bits / 62 + 1;
        const Limbs = [n]i64;
        const Matrix = [2][2]i64;
        const m62 = (1 << 62) - 1;

        const m_limbs: Limbs = limbs: {
            var limbs: Limbs = undefined;
            var x: @Int(.signed, 64 * n) = modulus;
            for (&limbs) |*limb| {
                const lo: i62 = @truncate(x);
                limb.* = lo;
                x = (x - lo) >> 62;
            }
            break :limbs limbs;
        };

        const m_inv: i64 = inv: {
            const m = m_limbs[0];
            var inv = m;
            for (0..5) |_| inv *%= 2 -% m *% inv;
            break :inv inv;
        };

        const r2: T = (1 << (2 * bits)) % modulus;

        /// Maps a * R to a^-1 * R, or 0 to 0
        pub fn invert(a: [words]u64) [words]u64 {
            var x: T = 0;
            inline for (a, 0..) |word, i| x |= @as(T, word) << (64 * i);
            var f = m_limbs;
            var g = toLimbs(x);
            var d: Limbs = @splat(0);
            var e = comptime toLimbs(r2);
            var zeta, var t = divsteps59(-1, f[0], g[0]); // delta = 1/2
            for (1..batches) |_| {
                f, g = update(false, t, f, g);
                const t_prev = t;
                zeta, t = divsteps59(zeta, f[0], g[0]);
                d, e = update(true, t_prev, d, e); // can overlap the divsteps above
            }
            f, g = @call(.always_inline, update, .{ false, t, f, g }); // inlining this makes inversion about 5% faster
            d, e = @call(.always_inline, update, .{ true, t, d, e });
            const sign = timing_safe.signMask(i64, f[n - 1]); // d is the result up to this sign
            d = addModulusIfNegative(d);
            for (&d) |*limb| limb.* = (limb.* ^ sign) - sign;
            d = addModulusIfNegative(carry(d));
            var y: T = 0;
            inline for (0..n) |i| {
                const limb: T = @intCast(d[n - 1 - i]);
                y = (y << 62) | limb;
            }
            var out: [words]u64 = undefined;
            inline for (&out, 0..) |*word, i| word.* = @truncate(y >> (64 * i));
            return out;
        }

        fn toLimbs(x: T) Limbs {
            var limbs: Limbs = undefined;
            inline for (&limbs, 0..) |*limb, i| limb.* = @intCast((x >> (62 * i)) & m62);
            return limbs;
        }

        fn addModulusIfNegative(x: Limbs) Limbs {
            var r = x;
            const mask = timing_safe.signMask(i64, x[n - 1]);
            inline for (&r, m_limbs) |*limb, m| limb.* += m & mask;
            return carry(r);
        }

        fn carry(x: Limbs) Limbs {
            var r = x;
            inline for (0..n - 1) |i| {
                r[i + 1] += r[i] >> 62;
                r[i] &= m62;
            }
            return r;
        }

        // Returns t * [x, y] / 2^62, modulo the modulus for d and e.
        fn update(comptime reduce: bool, t: Matrix, x: Limbs, y: Limbs) [2]Limbs {
            var md: [2]i64 = undefined;
            if (reduce) {
                const sx = timing_safe.signMask(i64, x[n - 1]);
                const sy = timing_safe.signMask(i64, y[n - 1]);
                inline for (0..2) |r| {
                    md[r] = (t[r][0] & sx) + (t[r][1] & sy);
                    md[r] -= (m_inv *% (t[r][0] *% x[0] +% t[r][1] *% y[0]) +% md[r]) & m62;
                }
            }
            var c: [2]i128 = @splat(0);
            var out: [2]Limbs = undefined;
            inline for (0..n) |i| inline for (0..2) |r| {
                c[r] += @as(i128, t[r][0]) *% x[i] + @as(i128, t[r][1]) *% y[i];
                if (reduce) c[r] += @as(i128, m_limbs[i]) *% md[r];
                if (i > 0) out[r][i - 1] = @intCast(c[r] & m62);
                c[r] >>= 62;
            };
            inline for (0..2) |r| out[r][n - 1] = @intCast(c[r]);
            return out;
        }

        // Runs 59 divsteps on the low bits of f and g, with zeta = -(delta + 1/2), and returns the transition matrix times 2^62.
        fn divsteps59(zeta_in: i64, f_in: i64, g_in: i64) struct { i64, Matrix } {
            var zeta = zeta_in;
            var f = f_in;
            var g = g_in;
            var t: Matrix = .{ .{ 8, 0 }, .{ 0, 8 } };
            inline for (.{ 30, 29 }) |steps| {
                var uv: i64 = 1; // rows are packed as u + v * 2^32 and q + r * 2^32, we have room room for 30 divsteps
                var qr: i64 = 1 << 32;
                for (0..steps) |_| {
                    const c1 = timing_safe.signMask(i64, zeta);
                    const c2 = timing_safe.valueBarrier(-(g & 1));
                    const c3 = c1 & c2;
                    const x = (f ^ c1) -% c1;
                    const y = (uv ^ c1) -% c1;
                    f ^= (f ^ g) & c3;
                    uv ^= (uv ^ qr) & c3;
                    g = (g +% (x & c2)) >> 1;
                    qr +%= y & c2;
                    zeta = (zeta ^ c3) - 1;
                    uv <<= 1;
                }
                const h: Matrix = .{ unpack(uv), unpack(qr) };
                var p: Matrix = undefined;
                inline for (0..2) |i| inline for (0..2) |j| {
                    p[i][j] = h[i][0] *% t[0][j] + h[i][1] *% t[1][j];
                };
                t = p;
            }
            return .{ zeta, t };
        }

        fn unpack(x: i64) [2]i64 {
            const lo: i32 = @truncate(x);
            return .{ lo, (x -% lo) >> 32 };
        }
    };
}

test {
    const moduli = .{
        .{ 4, 3 },
        .{ 4, 65521 },
        .{ 4, (1 << 255) - 19 }, // Curve25519 field
        .{ 4, (1 << 252) + 0x14def9dea2f79cd65812631a5cf5d3ed }, // Edwards25519 scalars
        .{ 4, (1 << 256) - 189 },
        .{ 4, 0xffffffff00000001000000000000000000000000ffffffffffffffffffffffff }, // P256 field
        .{ 4, 0xffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551 }, // P256 scalars
        .{ 4, 0xfffffffffffffffffffffffffffffffffffffffffffffffffffffffefffffc2f }, // secp256k1 field
        .{ 4, 0xfffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364141 }, // secp256k1 scalars
        .{ 6, 3 },
        .{ 6, (1 << 384) - 317 },
        .{ 6, 0xfffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffeffffffff0000000000000000ffffffff }, // P384 field
        .{ 6, 0xffffffffffffffffffffffffffffffffffffffffffffffffc7634d81f4372ddf581a0db248b0a77aecec196accc52973 }, // P384 scalars
    };
    inline for (moduli) |params| try testInverter(params[0], params[1]);
}

fn testInverter(comptime words: comptime_int, comptime m: comptime_int) !void {
    const io = std.testing.io;
    const T = @Int(.unsigned, 64 * words);
    const inverter = Inverter(m, words);
    const r2: T = (1 << (128 * words)) % m;
    const edge_cases = [_]T{ 0, 1, 2, m / 2, m / 2 + 1, m - 2, m - 1 };
    for (0..100) |i| {
        var r: T = undefined;
        io.random(std.mem.asBytes(&r));
        const x = if (i < edge_cases.len) edge_cases[i] else r % m;
        var a: [words]u64 = undefined;
        inline for (&a, 0..) |*word, j| word.* = @truncate(x >> (64 * j));
        var y: T = 0;
        inline for (inverter.invert(a), 0..) |word, j| y |= @as(T, word) << (64 * j);
        try std.testing.expect(y < m);
        const expected: T = if (x == 0) 0 else r2;
        try std.testing.expect(mulWide(T, x, y) % m == expected);
    }
}
