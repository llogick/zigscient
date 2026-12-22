//! Pure settings helpers: the parse/merge/load building blocks — types and
//! functions only, no `Manager` or `Server` state.

const std = @import("std");
const builtin = @import("builtin");

const Default = @import("Default.zig");
const known_folders = @import("known-folders");

const log = std.log.scoped(.ls_settings);

/// Helper functions to manage a single setting.
pub const option = struct {
    pub fn free(comptime T: type, value: T, allocator: std.mem.Allocator) void {
        const val = switch (@typeInfo(T)) {
            .optional => if (value) |val| val else return,
            else => value,
        };
        switch (@typeInfo(@TypeOf(val))) {
            .pointer => switch (@TypeOf(val)) {
                []const []const u8 => {
                    for (val) |str| allocator.free(str);
                    allocator.free(val);
                },
                []const u8 => allocator.free(val),
                else => comptime unreachable,
            },
            .bool, .int, .float, .@"enum" => {},
            else => comptime unreachable,
        }
    }

    pub fn dupe(comptime T: type, value: T, allocator: std.mem.Allocator) error{OutOfMemory}!T {
        const val = switch (@typeInfo(T)) {
            .optional => if (value) |val| val else return null,
            else => value,
        };
        switch (@TypeOf(val)) {
            []const []const u8 => {
                const copy = try allocator.alloc([]const u8, val.len);
                @memset(copy, "");
                errdefer {
                    for (copy) |str| allocator.free(str);
                    allocator.free(copy);
                }
                for (copy, val) |*duped, original| duped.* = try allocator.dupe(u8, original);
                return copy;
            },
            []const u8 => return try allocator.dupe(u8, val),
            else => return val,
        }
    }

    pub fn eql(comptime T: type, a: T, b: T) bool {
        const a_val, const b_val = switch (@typeInfo(T)) {
            .optional => blk: {
                if (a == null and b == null) return true;
                if ((a == null) != (b == null)) return false;
                break :blk .{ a.?, b.? };
            },
            else => .{ a, b },
        };

        switch (@TypeOf(a_val)) {
            []const []const u8 => {
                if (a_val.len != b_val.len) return false;
                for (a_val, b_val) |a_elem, b_elem| if (!std.mem.eql(u8, a_elem, b_elem)) return false;
                return true;
            },
            []const u8 => return std.mem.eql(u8, a_val, b_val),
            else => return a_val == b_val,
        }
    }
};

pub const FileSettingInfo = struct {
    name: []const u8,
    kind: enum { file, directory },
    is_accessible: bool,
    /// For a directory setting: a file, sub path relative to it, that must
    /// exist for the value to be usable. E.g. the Zig library root is
    /// identified by std/std.zig as opposed to a parent directory that
    /// merely contains it; without the check, a wrong root fails late inside
    /// the maker.
    required_child: ?[]const u8 = null,
};

/// A list of settings that represent file system paths.
pub const file_system_settings: []const FileSettingInfo = &.{
    .{ .name = "zig_exe_path", .kind = .file, .is_accessible = true },
    .{ .name = "builtin_path", .kind = .file, .is_accessible = true },
    .{ .name = "zig_lib_path", .kind = .directory, .is_accessible = true, .required_child = "std/std.zig" },
    .{ .name = "global_cache_path", .kind = .directory, .is_accessible = false },
};

comptime {
    skip: for (std.meta.fieldNames(Default)) |field_name| {
        @setEvalBranchQuota(2_000);
        if (std.mem.find(u8, field_name, "path") == null) continue;

        for (file_system_settings) |file_setting| {
            if (std.mem.eql(u8, file_setting.name, field_name)) continue :skip;
        }

        @compileError(std.fmt.comptimePrint(
            \\setting '{s}' contains the word 'path'.
            \\Please add setting validation checks below if necessary.
            \\If not necessary, just add a check above to ignore this error.
            \\
        , .{field_name}));
    }
}

/// The same struct as `Default` but every field is optional.
pub const UnresolvedSettings = blk: {
    const struct_info: std.lang.Type.Struct = @typeInfo(Default).@"struct";
    var field_types: [struct_info.field_names.len]type = undefined;
    var field_attrs: [struct_info.field_names.len]std.lang.Type.Struct.FieldAttributes = undefined;
    for (&field_types, &field_attrs, struct_info.field_types) |*ty, *attr, field_type| {
        ty.* = if (@typeInfo(field_type) != .optional) ?field_type else field_type;
        attr.* = .{ .default_value_ptr = &@as(ty.*, null) };
    }
    break :blk @Struct(.auto, null, std.meta.fieldNames(Default), &field_types, &field_attrs);
};

/// A packed struct where every field name is copied from `Default` but the field type is `bool`.
pub const DidChange = @Struct(
    .@"bitpack",
    null,
    std.meta.fieldNames(Default),
    &@splat(bool),
    &@splat(.{ .default_value_ptr = &false }),
);

// TODO

const Result = union(enum) {
    success: struct {
        values: Default,
        arena: std.heap.ArenaAllocator.State,
        /// path of the settings file
        path: []const u8,
    },
    failure: struct {
        /// `null` indicates that the error has already been logged
        error_bundle: ?std.zig.ErrorBundle,

        pub fn toMessage(self: @This(), allocator: std.mem.Allocator) error{OutOfMemory}!?[]u8 {
            const error_bundle = self.error_bundle orelse return null;
            var aw: std.Io.Writer.Allocating = .init(allocator);
            defer aw.deinit();
            error_bundle.renderToWriter(.{}, &aw.writer) catch |err| switch (err) {
                error.WriteFailed => return error.OutOfMemory,
            };
            return try aw.toOwnedSlice();
        }
    },
    not_found,

    pub fn deinit(self: *Result, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .success => |*settings_with_path| {
                settings_with_path.arena.promote(allocator).deinit();
                allocator.free(settings_with_path.path);
            },
            .failure => |*payload| {
                if (payload.error_bundle) |*error_bundle| error_bundle.deinit(allocator);
            },
            .not_found => {},
        }
    }
};

pub fn loadFromFile(io: std.Io, allocator: std.mem.Allocator, file_path: []const u8) error{ Canceled, OutOfMemory }!Result {
    const file_buf = std.Io.Dir.cwd().readFileAlloc(io, file_path, allocator, .limited(16 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return .not_found,
        error.Canceled, error.OutOfMemory => |e| return e,
        else => {
            log.warn("failed to read settings file: {}", .{err});
            return .{ .failure = .{ .error_bundle = null } };
        },
    };
    defer allocator.free(file_buf);

    const parse_options: std.json.ParseOptions = .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    };
    var parse_diagnostics: std.json.Diagnostics = .{};

    var scanner: std.json.Scanner = .initCompleteInput(allocator, file_buf);
    defer scanner.deinit();
    scanner.enableDiagnostics(&parse_diagnostics);

    var arena_allocator: std.heap.ArenaAllocator = .init(allocator);
    errdefer arena_allocator.deinit();

    @setEvalBranchQuota(10000);
    const settings = std.json.parseFromTokenSourceLeaky(
        Default,
        arena_allocator.allocator(),
        &scanner,
        parse_options,
    ) catch |err| {
        var eb: std.zig.ErrorBundle.Wip = try .init(allocator);
        errdefer eb.deinit();

        const src_path = try eb.addString(file_path);
        const msg = try eb.addString(@errorName(err));

        const src_loc = try eb.addSourceLocation(.{
            .src_path = src_path,
            .line = @intCast(parse_diagnostics.getLine()),
            .column = @intCast(parse_diagnostics.getColumn()),
            .span_start = @intCast(parse_diagnostics.getByteOffset()),
            .span_main = @intCast(parse_diagnostics.getByteOffset()),
            .span_end = @intCast(parse_diagnostics.getByteOffset()),
        });
        try eb.addRootErrorMessage(.{
            .msg = msg,
            .src_loc = src_loc,
        });

        return .{ .failure = .{ .error_bundle = try eb.toOwnedBundle("") } };
    };

    return .{ .success = .{
        .values = settings,
        .arena = arena_allocator.state,
        .path = try allocator.dupe(u8, file_path),
    } };
}

pub fn loadFromSystem(io: std.Io, allocator: std.mem.Allocator, environ_map: *const std.process.Environ.Map) error{ Canceled, OutOfMemory }!Result {
    if (builtin.target.os.tag == .wasi) return .not_found;

    for (
        [_]known_folders.KnownFolder{ .local_configuration, .global_configuration },
    ) |folder| {
        const folder_path = try known_folders.getPath(io, allocator, environ_map, folder) orelse continue;
        defer allocator.free(folder_path);

        for ([_][]const u8{
            "zls",
            "",
        }) |sub| {
            const settings_file_path = try std.fs.path.join(allocator, &.{ folder_path, sub, "zls.json" });
            defer allocator.free(settings_file_path);

            const result = try loadFromFile(io, allocator, settings_file_path);
            switch (result) {
                .success, .failure => return result,
                .not_found => continue,
            }
        }
    }

    return .not_found;
}
