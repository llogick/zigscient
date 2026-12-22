const builtin = @import("builtin");
const std = @import("std");
const assert = std.safety.assert;
const ls_kit = @import("ls-kit");

const Logger = @This();

/// The `<scope:>13>: ` envelope, shared by both renderers so the padded
/// width cannot drift between them.
const scope_colon = "{s:>13}: ";

level: std.log.Level = if (builtin.mode == .debug) .debug else .info,

/// Log messages with the LSP 'window/logMessage' message.
lsp_transport: ?*ls_kit.lsp.Transport = null,
/// Log messages to stderr.
dump_to_stderr: bool = true,

pub fn log(
    self: *Logger,
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    const scope_txt: []const u8 = comptime @tagName(scope);
    if (!std.mem.startsWith(u8, scope_txt, "ls_") and level != .err) return;

    // `ls_` marks internal scopes for the filter above; rendered messages
    // carry the bare scope name. Empty messages (paragraph separators)
    // render bare, with no prefix. The extra leading space on info/warn is
    // deliberate; err/debug do not get it.
    const scope_name: []const u8 = comptime blk: {
        break :blk if (std.mem.startsWith(u8, scope_txt, "ls_")) scope_txt["ls_".len..] else scope_txt;
    };
    const lsp_format: []const u8 = comptime blk: {
        if (format.len == 0) break :blk format;
        break :blk switch (level) {
            .info, .warn => " " ++ scope_colon ++ format,
            .err, .debug => scope_colon ++ format,
        };
    };
    // One expression feeds both the length count and the LSP formatting,
    // so the buffer can never be sized against a different body than the
    // one written.
    const fmt_args = if (format.len == 0) .{} else .{scope_name} ++ args;

    const io = std.Options.debug_io;
    const prev = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(prev);

    // Messages are never truncated: the buffer is sized for the formatted
    // body, with 6x headroom for worst-case JSON escaping on the LSP path
    // (a control character expands to `\uXXXX`) plus the message wrapper.
    // A sizing failure drops the message rather than truncating it; logging
    // must not crash the server.
    const body_len = std.fmt.count(lsp_format, fmt_args);
    const json_allowance: usize = 256;
    comptime assert(json_allowance >= ls_kit.lsp.minimum_logging_buffer_size);
    const buffer = std.heap.page_allocator.alloc(u8, body_len * 6 + json_allowance) catch return;
    defer std.heap.page_allocator.free(buffer);

    if (self.lsp_transport) |transport| {
        const lsp_message_type: ls_kit.lsp.types.window.MessageType = switch (level) {
            .err => .Error,
            .warn => .Warning,
            .info => .Info,
            .debug => .Debug,
        };
        const json_message = ls_kit.lsp.bufPrintLogMessage(buffer, lsp_message_type, lsp_format, fmt_args);
        transport.writeJsonMessage(io, json_message) catch |err| switch (err) {
            error.Canceled => unreachable,
            else => {},
        };
    }

    if (@backingInt(level) > @backingInt(self.level)) return;
    if (!self.dump_to_stderr) return;

    const level_txt: []const u8 = switch (level) {
        .err => "err",
        .warn => "wrn",
        .info => "inf",
        .debug => "dbg",
    };

    // The unescaped header, body, and newline fit the body-scaled buffer:
    // the header adds at most ~10 bytes over `body_len`.
    var writer: std.Io.Writer = .fixed(buffer);
    if (format.len != 0) {
        writer.print("[{s}] " ++ scope_colon, .{ level_txt, scope_name }) catch unreachable;
    }
    writer.print(format, args) catch unreachable;
    writer.writeByte('\n') catch unreachable;

    const stderr = io.lockStderr(&.{}, null) catch |err| switch (err) {
        error.Canceled => unreachable,
    };
    defer io.unlockStderr();
    stderr.file_writer.interface.writeAll(writer.buffered()) catch {};
}
