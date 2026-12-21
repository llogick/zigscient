//! Configuration format fingerprint for the Zig runtime ↔ Zigscient boundary.
//!
//! The runtime zig's configurer serializes `std.Build.Configuration` with the
//! runtime's own std; the Maker and the LSP host read it back with Zigscient's
//! vendored std. This file computes a fingerprint of that serialization graph —
//! field names, order, types, enum tags/values, container layouts — so the two
//! sides can compare *format*, not version. Equal fingerprints mean the two
//! stds lay the serialized structs out identically, so a configuration cache
//! file written by one is safe for the other to read; a mismatch means reads
//! would silently misinterpret (same-size shifts) or crash (changed lengths).
//!
//! The file plays two roles, compiled against two different stds:
//! - Zigscient imports it and evaluates `configFormatFingerprint` at comptime
//!   against the vendored std (the "expected" side) — zero runtime cost.
//! - At runtime its source is embedded, written into the global cache
//!   directory, compiled and run by the runtime zig (`main` prints the
//!   fingerprint as hex on stdout) to measure the runtime's std.
//!
//! Consequences for this file: it may import nothing but `std`; every language
//! feature it uses must exist in both the vendored tree and the supported
//! runtime range. If the runtime cannot compile it, the caller treats the check
//! as "couldn't verify" (fail open), not "incompatible".

const std = @import("std");

/// Fingerprint of the vendored-or-runtime `std.Build.Configuration`
/// serialization graph, as seen through whatever `std` this file is compiled
/// against.
pub fn configFormatFingerprint() u64 {
    // The recursive walk of the whole Configuration type graph needs far more
    // than the default 1000 backwards branches when evaluated at comptime;
    // the raised quota also covers every nested call it memoizes into. Legal
    // in runtime call sites too (the probe binary's `main`).
    @setEvalBranchQuota(100_000);
    return hashType(std.Build.Configuration, 0);
}

const max_depth = 128;

fn hashType(comptime T: type, depth: comptime_int) u64 {
    if (depth > max_depth) {
        @compileError("config format fingerprint: type graph too deep at '" ++ @typeName(T) ++ "'");
    }
    var h = std.hash.Wyhash.init(0x3a5d_1a7e_c0de_a11c);
    writeType(&h, T, depth);
    return h.final();
}

fn writeType(h: *std.hash.Wyhash, comptime T: type, depth: comptime_int) void {
    // Container names are deliberately not hashed. Anonymous containers get
    // compiler-synthesized names (`Parent__union_1099`) whose counter depends
    // on the compilation context, and instantiated generic names embed those
    // synthesized names, so @typeName is context-dependent. The fingerprint
    // asks whether the two stds serialize identically, and the serialized
    // layout is carried entirely by the structural data below: field names
    // and order, field types, layouts, tag types, backing integers.
    // Structurally identical containers serialize identically whatever they
    // are named.
    switch (@typeInfo(T)) {
        .void => updateScalar(h, 1),
        .bool => updateScalar(h, 2),
        .int => |i| {
            updateScalar(h, 3);
            updateU32(h, i.bits);
            updateScalar(h, @backingInt(i.signedness));
        },
        .float => |f| {
            updateScalar(h, 4);
            updateU32(h, f.bits);
        },
        .@"struct" => |s| {
            updateScalar(h, 5);
            updateScalar(h, @backingInt(s.layout));
            updateScalar(h, @intFromBool(s.is_tuple));
            if (s.backing_integer) |BI| {
                updateScalar(h, 1);
                writeType(h, BI, depth + 1);
            } else updateScalar(h, 0);
            writeFields(h, s.field_names, s.field_types, depth);
        },
        .@"union" => |u| {
            updateScalar(h, 6);
            updateScalar(h, @backingInt(u.layout));
            if (u.tag_type) |Tag| {
                updateScalar(h, 1);
                writeType(h, Tag, depth + 1);
            } else updateScalar(h, 0);
            if (u.backing_integer) |BI| {
                updateScalar(h, 1);
                writeType(h, BI, depth + 1);
            } else updateScalar(h, 0);
            writeFields(h, u.field_names, u.field_types, depth);
        },
        .@"enum" => |e| {
            updateScalar(h, 7);
            // The tag type determines the backing integer width the
            // serialized bytes carry; `void` for enums without one.
            writeType(h, e.tag_type, depth + 1);
            updateU32(h, e.field_names.len);
            inline for (e.field_names, e.field_values) |name, value| {
                h.update(name);
                updateScalar(h, 0);
                updateI64(h, @intCast(value));
            }
        },
        .optional => |o| {
            updateScalar(h, 8);
            writeType(h, o.child, depth + 1);
        },
        .array => |a| {
            updateScalar(h, 9);
            updateU32(h, a.len);
            writeType(h, a.child, depth + 1);
        },
        // Slices are pointers with size `.slice`; the size class is hashed
        // with the pointer. Sentinels and constness do not change the
        // serialized bytes; child only.
        .pointer => |p| {
            updateScalar(h, 10);
            updateScalar(h, @backingInt(p.size));
            writeType(h, p.child, depth + 1);
        },
        .@"fn" => |f| {
            updateScalar(h, 12);
            updateScalar(h, @intFromBool(f.attrs.varargs));
            if (f.return_type) |rt| {
                updateScalar(h, 1);
                writeType(h, rt, depth + 1);
            } else updateScalar(h, 0);
            updateU32(h, f.param_types.len);
            inline for (f.param_types) |param_type| {
                if (param_type) |pt| {
                    updateScalar(h, 1);
                    writeType(h, pt, depth + 1);
                } else updateScalar(h, 0); // anytype parameter
            }
        },
        .error_set => |es| {
            updateScalar(h, 13);
            if (es.error_names) |names| {
                updateU32(h, names.len);
                for (names) |name| {
                    h.update(name);
                    updateScalar(h, 0);
                }
            } else updateU32(h, 0);
        },
        .error_union => |eu| {
            updateScalar(h, 24);
            writeType(h, eu.error_set, depth + 1);
            writeType(h, eu.payload, depth + 1);
        },
        .vector => |v| {
            updateScalar(h, 15);
            updateU32(h, v.len);
            writeType(h, v.child, depth + 1);
        },
        // Value-less kinds (or kinds whose payloads can never appear in a
        // serialized field): the kind byte is the whole identity.
        .comptime_float => updateScalar(h, 16),
        .comptime_int => updateScalar(h, 17),
        .null => updateScalar(h, 18),
        .undefined => updateScalar(h, 19),
        .@"anyframe" => updateScalar(h, 20),
        .noreturn => updateScalar(h, 21),
        .frame => updateScalar(h, 22),
        .@"opaque" => updateScalar(h, 14),
        .enum_literal => updateScalar(h, 25),
        .spirv => updateScalar(h, 26),
        // A `type` field's identity is the referenced type; nothing in the
        // serialized graph uses one today, so the kind byte suffices and a
        // future use shows up as a fingerprint change when the walk is extended.
        .type => updateScalar(h, 23),
        // No `else` prong: the switch is exhaustive over `lang.Type`, so a
        // runtime zig whose tag set differs (newer tags, older tags) fails to
        // compile the probe — the caller treats that as "couldn't verify".
    }
}

fn writeFields(h: *std.hash.Wyhash, comptime names: anytype, comptime types: anytype, depth: comptime_int) void {
    updateU32(h, names.len);
    inline for (names, types) |name, field_type| {
        h.update(name);
        updateScalar(h, 0);
        writeType(h, field_type, depth + 1);
    }
}

fn updateScalar(h: *std.hash.Wyhash, byte: u8) void {
    h.update(&[_]u8{byte});
}

/// Endianness- and ABI-independent integer encoding: the fingerprint is
/// computed by Zigscient at build time and by the runtime zig at probe time,
/// which need not share a byte order or integer width.
fn updateU32(h: *std.hash.Wyhash, value: anytype) void {
    const v: u32 = @intCast(value);
    var i: u5 = 0;
    while (i < 4) : (i += 1) h.update(&[_]u8{@truncate(v >> @intCast(i * 8))});
}

fn updateI64(h: *std.hash.Wyhash, value: i64) void {
    var i: u6 = 0;
    while (i < 8) : (i += 1) h.update(&[_]u8{@truncate(@as(u64, @bitCast(value)) >> @intCast(i * 8))});
}

pub fn main(init: std.process.Init.Minimal) !void {
    var arena_allocator: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_allocator.deinit();
    var threaded: std.Io.Threaded = .init(arena_allocator.allocator(), .{
        .environ = init.environ,
        .argv0 = .init(init.args),
    });
    defer threaded.deinit();

    var buffer: [64]u8 = undefined;
    var writer = std.Io.File.stdout().writerStreaming(threaded.io(), &buffer);
    try writer.interface.print("{x}\n", .{configFormatFingerprint()});
    try writer.interface.flush();
}

const testing = std.testing;

fn fp(comptime T: type) u64 {
    return hashType(T, 0);
}

fn Box(comptime T: type) type {
    return struct { t: T };
}

test "config format probe: fingerprint is deterministic and walks the real Configuration graph" {
    const a = configFormatFingerprint();
    const b = configFormatFingerprint();
    try testing.expectEqual(a, b);
}

test "config format probe: field order matters" {
    const A = struct { a: u8, b: u16 };
    const B = struct { b: u16, a: u8 };
    try testing.expect(fp(A) != fp(B));
}

test "config format probe: field type matters" {
    const A = struct { a: u8 };
    const B = struct { a: u16 };
    try testing.expect(fp(A) != fp(B));
}

test "config format probe: field name matters" {
    const A = struct { a: u8 };
    const B = struct { b: u8 };
    try testing.expect(fp(A) != fp(B));
}

test "config format probe: added and removed fields matter" {
    const A = struct { a: u8 };
    const B = struct { a: u8, b: u8 };
    try testing.expect(fp(A) != fp(B));
}

test "config format probe: container layout matters" {
    const A = struct { a: u8 };
    const B = extern struct { a: u8 };
    try testing.expect(fp(A) != fp(B));
}

test "config format probe: enum tag names and values matter" {
    const A = enum(u8) { x = 1, y = 2 };
    const B = enum(u8) { x = 2, y = 1 };
    const C = enum(u8) { x = 1, z = 2 };
    try testing.expect(fp(A) != fp(B));
    try testing.expect(fp(A) != fp(C));
}

test "config format probe: union kind matters" {
    const A = union(enum) { a: u8, b: u16 };
    const B = struct { a: u8, b: u16 };
    try testing.expect(fp(A) != fp(B));
}

test "config format probe: optional and slice children matter" {
    const optA = struct { a: ?u8 };
    const optB = struct { a: ?u16 };
    try testing.expect(fp(optA) != fp(optB));

    const sliceA = struct { a: []u8 };
    const sliceB = struct { a: []u16 };
    try testing.expect(fp(sliceA) != fp(sliceB));
}

test "config format probe: pointer size class matters" {
    const A = struct { a: *u8 };
    const B = struct { a: []u8 };
    const C = struct { a: [*]u8 };
    try testing.expect(fp(A) != fp(B));
    try testing.expect(fp(B) != fp(C));
}

test "config format probe: container names do not affect the fingerprint" {
    // Regression: anonymous containers get compiler-synthesized names
    // (`Parent__union_1099`) whose counter varies with the compilation
    // context, and instantiated generic names embed those synthesized names,
    // so hashing @typeName made the fingerprint context-dependent. Shape is
    // the identity: same structure, same fingerprint, whatever the names.
    const Named = struct { z: u8 };
    const anon_inner = struct { f: struct { z: u8 } };
    const named_inner = struct { f: Named };
    try testing.expectEqual(fp(anon_inner), fp(named_inner));

    const G = struct { z: u8 };
    const H = struct { z: u8 };
    try testing.expectEqual(fp(G), fp(H));

    try testing.expectEqual(fp(Box(Named)), fp(Box(G)));
}

test "config format probe: fingerprint integer encoders round-trip through the hasher" {
    // Same value, same bytes regardless of host endianness: encode twice via
    // distinct hash seeds would be overkill; instead pin known encodings.
    var h1 = std.hash.Wyhash.init(0);
    var h2 = std.hash.Wyhash.init(0);
    updateU32(&h1, 0x01020304);
    updateU32(&h2, 0x01020304);
    try testing.expectEqual(h1.final(), h2.final());

    var le: [4]u8 = .{ 0x04, 0x03, 0x02, 0x01 }; // LSB-first wire order
    var h3 = std.hash.Wyhash.init(0);
    h3.update(&le);
    try testing.expectEqual(h1.final(), h3.final());
}
