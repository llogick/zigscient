const CabirGen = @This();

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Cabir = std.zig.Cabir;
const Cache = std.Build.Cache;

const Type = @import("Type.zig");
const Zcu = @import("Zcu.zig");
const InternPool = @import("InternPool.zig");
const link = @import("link.zig");

gpa: Allocator,
/// Lifetime scoped to the CabirGen.fromZcu() call.
arena: Allocator,
cabir: Cabir,
zcu: *Zcu,
diags: *link.Diags,

pub const Error = error{
    Canceled,
    OutOfMemory,
    /// Error message already added to Compilation.link_diags
    AlreadyReported,
};

pub fn emit(io: Io, gpa: Allocator, path: Cache.Path, zcu: *Zcu, diags: *link.Diags) Error!void {
    emitInner(io, gpa, path, zcu, diags) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory, error.AlreadyReported => |e| return e,
        else => |e| return diags.fail("failed to write CABIR file: {t}", .{e}),
    };
}

fn emitInner(io: Io, gpa: Allocator, path: Cache.Path, zcu: *Zcu, diags: *link.Diags) !void {
    const file = try path.root_dir.handle.createFile(io, path.sub_path, .{});
    defer file.close(io);
    var cabir = try fromZcu(gpa, zcu, diags);
    defer cabir.deinit(gpa);
    try cabir.serializeFile(io, file);
}

fn fromZcu(gpa: Allocator, zcu: *Zcu, diags: *link.Diags) Error!Cabir {
    var arena_allocator = std.heap.ArenaAllocator.init(gpa);
    defer arena_allocator.deinit();
    var gen: CabirGen = .{
        .gpa = gpa,
        .arena = arena_allocator.allocator(),
        .cabir = try .init(gpa),
        .zcu = zcu,
        .diags = diags,
    };
    errdefer gen.cabir.deinit(gpa);

    // Two passes: first strong then weak
    for (zcu.single_exports.values()) |index| {
        try gen.genExport(index.ptr(zcu), .strong);
    }
    for (zcu.multi_exports.values()) |multi| {
        for (zcu.all_exports.items[multi.index..][0..multi.len]) |*e| {
            try gen.genExport(e, .strong);
        }
    }
    for (zcu.single_exports.values()) |index| {
        try gen.genExport(index.ptr(zcu), .weak);
    }
    for (zcu.multi_exports.values()) |multi| {
        for (zcu.all_exports.items[multi.index..][0..multi.len]) |*e| {
            try gen.genExport(e, .weak);
        }
    }

    return gen.cabir;
}

fn genExport(gen: *CabirGen, e: *Zcu.Export, linkage: std.lang.GlobalLinkage) Error!void {
    if (e.opts.linkage != linkage) return;
    const found_existing = try gen.cabir.addSymbol(gen.gpa, .{
        .name = try gen.cabir.internString(gen.gpa, e.opts.name.toSlice(&gen.zcu.intern_pool)),
        .value = try gen.genType(gen.zcu.intern_pool.typeOf(e.exported.getValue(gen.zcu).toIntern())),
    });
    if (found_existing) {
        // TODO: how does the linker pick between multiple duplicate weak symbols?
        if (linkage == .strong) {
            return gen.diags.fail("duplicate strong symbol: {s}", .{e.opts.name.toSlice(&gen.zcu.intern_pool)});
        }
    }
}

fn genType(gen: *CabirGen, ty: InternPool.Index) Error!Cabir.Index {
    const target = gen.zcu.getTarget();
    switch (gen.zcu.intern_pool.indexToKey(ty)) {
        .int_type => |int_type| {
            return try gen.cabir.intern(gen.gpa, .{ .type_int = int_type });
        },
        .ptr_type => return gen.diags.fail("TODO CabirGen ptr_type", .{}),
        .array_type => return gen.diags.fail("TODO CabirGen array_type", .{}),
        .vector_type => return gen.diags.fail("TODO CabirGen vector_type", .{}),
        .opt_type => return gen.diags.fail("TODO CabirGen opt_type", .{}),
        .anyframe_type => return gen.diags.fail("TODO CabirGen anyframe_type", .{}),
        .error_union_type => return gen.diags.fail("TODO CabirGen error_union_type", .{}),
        .simple_type => |simple_type| switch (simple_type) {
            .f16 => return gen.diags.fail("TODO CabirGen f16", .{}),
            .f32 => return gen.diags.fail("TODO CabirGen f32", .{}),
            .f64 => return gen.diags.fail("TODO CabirGen f64", .{}),
            .f80 => return gen.diags.fail("TODO CabirGen f80", .{}),
            .f128 => return gen.diags.fail("TODO CabirGen f128", .{}),
            .usize => return gen.diags.fail("TODO CabirGen usize", .{}),
            .isize => return gen.diags.fail("TODO CabirGen isize", .{}),
            .c_char => return gen.diags.fail("TODO CabirGen c_char", .{}),
            .c_short => return gen.diags.fail("TODO CabirGen c_short", .{}),
            .c_ushort => return gen.diags.fail("TODO CabirGen c_ushort", .{}),
            .c_int => return try gen.cabir.intern(gen.gpa, .{ .type_int = .{
                .signedness = .signed,
                .bits = target.cTypeBitSize(.int).?,
            } }),
            .c_uint => return try gen.cabir.intern(gen.gpa, .{ .type_int = .{
                .signedness = .unsigned,
                .bits = target.cTypeBitSize(.uint).?,
            } }),
            .c_long => return gen.diags.fail("TODO CabirGen c_long", .{}),
            .c_ulong => return gen.diags.fail("TODO CabirGen c_ulong", .{}),
            .c_longlong => return gen.diags.fail("TODO CabirGen c_longlong", .{}),
            .c_ulonglong => return gen.diags.fail("TODO CabirGen c_ulonglong", .{}),
            .c_longdouble => return gen.diags.fail("TODO CabirGen c_longdouble", .{}),
            .anyopaque => return gen.diags.fail("TODO CabirGen anyopaque", .{}),
            .bool => return gen.diags.fail("TODO CabirGen bool", .{}),
            .void => return .type_void,
            .type => return gen.diags.fail("TODO CabirGen type", .{}),
            .anyerror => return gen.diags.fail("TODO CabirGen anyerror", .{}),
            .comptime_int => return gen.diags.fail("TODO CabirGen comptime_int", .{}),
            .comptime_float => return gen.diags.fail("TODO CabirGen comptime_float", .{}),
            .noreturn => return gen.diags.fail("TODO CabirGen noreturn", .{}),
            .null => return gen.diags.fail("TODO CabirGen null", .{}),
            .undefined => return gen.diags.fail("TODO CabirGen undefined", .{}),
            .enum_literal => return gen.diags.fail("TODO CabirGen enum_literal", .{}),

            .adhoc_inferred_error_set => unreachable,
            .generic_poison => unreachable,
        },
        .struct_type => return gen.diags.fail("TODO CabirGen struct_type", .{}),
        .tuple_type => return gen.diags.fail("TODO CabirGen tuple_type", .{}),
        .union_type => return gen.diags.fail("TODO CabirGen union_type", .{}),
        .opaque_type => return gen.diags.fail("TODO CabirGen opaque_type", .{}),
        .enum_type => return gen.diags.fail("TODO CabirGen enum_type", .{}),
        .spirv_type => return gen.diags.fail("TODO CabirGen spirv_type", .{}),
        .func_type => |func_type| {
            const return_type = try gen.genType(func_type.return_type);
            const buf = try gen.arena.alloc(Cabir.Index, func_type.param_types.len);
            for (buf, func_type.param_types.get(&gen.zcu.intern_pool)) |*cabir_type, param| {
                cabir_type.* = try gen.genType(param);
            }
            return try gen.cabir.internTypeFunc(gen.gpa, .{
                .return_type = return_type,
                .param_types = buf,
            });
        },
        .error_set_type => return gen.diags.fail("TODO CabirGen error_set_type", .{}),
        .inferred_error_set_type => return gen.diags.fail("TODO CabirGen inferred_error_set_type", .{}),

        .undef,
        .simple_value,
        .@"extern",
        .func,
        .int,
        .err,
        .error_union,
        .enum_literal,
        .enum_tag,
        .float,
        .ptr,
        .slice,
        .opt,
        .aggregate,
        .un,
        .@"bitpack",
        .memoized_call,
        => unreachable, // Not types
    }
}
