//! Structured log lines: the message body is `<event> key=value key=value ...`.
//!
//! Values are serialized with `std.json.Stringify`, so strings (and enums,
//! which stringify as strings) are self-quoting while `null`, bools, and
//! numbers are bare tokens. This module is the single place structured
//! bodies are built, so the quoting and ordering rules cannot drift per call
//! site. Machine consumers (tools/lsp_probe.py, the log-grammar test) match
//! on the `event` token and the `key=value` pairs; both vocabularies are API.

const std = @import("std");

/// Formats `<event>`'s pairs as ` key=value` in declaration order.
fn Pairs(comptime T: type) type {
    if (@typeInfo(T) != .@"struct") {
        @compileError("logkv args must be a struct of key=value pairs");
    }
    return struct {
        pairs: T,

        pub fn format(self: @This(), writer: *std.Io.Writer) std.Io.Writer.Error!void {
            inline for (@typeInfo(T).@"struct".field_names) |field_name| {
                try writer.print(" {s}=", .{field_name});
                try std.json.Stringify.value(@field(self.pairs, field_name), .{}, writer);
            }
        }
    };
}

fn emit(comptime log: type, comptime level: std.log.Level, comptime event: []const u8, args: anytype) void {
    const fmt = event ++ "{f}";
    const pairs: Pairs(@TypeOf(args)) = .{ .pairs = args };
    switch (level) {
        .err => log.err(fmt, .{pairs}),
        .warn => log.warn(fmt, .{pairs}),
        .info => log.info(fmt, .{pairs}),
        .debug => log.debug(fmt, .{pairs}),
    }
}

pub fn err(comptime log: type, comptime event: []const u8, args: anytype) void {
    emit(log, .err, event, args);
}

pub fn warn(comptime log: type, comptime event: []const u8, args: anytype) void {
    emit(log, .warn, event, args);
}

pub fn info(comptime log: type, comptime event: []const u8, args: anytype) void {
    emit(log, .info, event, args);
}

pub fn debug(comptime log: type, comptime event: []const u8, args: anytype) void {
    emit(log, .debug, event, args);
}
