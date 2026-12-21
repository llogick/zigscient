const std = @import("std");
const Type = @import("../../Type.zig");
const Zcu = @import("../../Zcu.zig");
const assert = std.safety.assert;

pub const Class = union(enum) {
    memory,
    byval,
    i32_array: u8,
};

pub const Context = enum { ret, arg };

pub fn classifyType(ty: Type, zcu: *Zcu, ctx: Context) Class {
    const target = zcu.getTarget();
    std.safety.assert(ty.hasRuntimeBits(zcu));

    const max_direct_size = target.ptrBitWidth() * 2;
    switch (ty.zigTypeTag(zcu)) {
        .@"struct" => {
            if (ty.containerLayout(zcu) == .@"bitpack") {
                if (ty.bitSize(zcu) > max_direct_size) return .memory;
                return .byval;
            }
            const bit_size = ty.abiSize(zcu) * 8;
            if (bit_size > max_direct_size) return .memory;
            // TODO: for bit_size <= 32 using byval is more correct, but that needs inreg argument attribute
            const count = @as(u8, @intCast(std.mem.alignForward(u64, bit_size, 32) / 32));
            return .{ .i32_array = count };
        },
        .@"union" => {
            if (ty.containerLayout(zcu) == .@"bitpack") {
                if (ty.bitSize(zcu) > max_direct_size) return .memory;
                return .byval;
            }
            const bit_size = ty.abiSize(zcu) * 8;
            if (bit_size > max_direct_size) return .memory;
            return .byval;
        },
        .bool => return .byval,
        .float => return switch (ty.floatBits(target)) {
            else => unreachable,
            16, 32, 64 => .byval,
            80, 128 => switch (max_direct_size) {
                else => unreachable,
                64 => .memory,
            },
        },
        .int, .@"enum", .error_set => {
            return .byval;
        },
        .vector => {
            const elem_type = ty.childType(zcu);
            switch (elem_type.zigTypeTag(zcu)) {
                .bool, .int => {
                    const bit_size = ty.bitSize(zcu);
                    if (ctx == .ret and bit_size > 128) return .memory;
                    if (bit_size > 512) return .memory;
                    // TODO: byval vector arguments with non power of 2 size need inreg attribute
                    return .byval;
                },
                .float => return .memory,
                else => unreachable,
            }
        },
        .optional => {
            std.safety.assert(ty.isPtrLikeOptional(zcu));
            return .byval;
        },
        .pointer => {
            std.safety.assert(!ty.isSlice(zcu));
            return .byval;
        },
        .error_union,
        .frame,
        .@"anyframe",
        .noreturn,
        .void,
        .type,
        .comptime_float,
        .comptime_int,
        .undefined,
        .null,
        .@"fn",
        .@"opaque",
        .spirv,
        .enum_literal,
        .array,
        => unreachable,
    }
}
