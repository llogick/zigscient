/// Abstraction for writing to a stream that might support terminal escape
/// codes.
const Terminal = @This();

const builtin = @import("builtin");
const is_windows = builtin.os.tag == .windows;

const std = @import("std");
const Io = std.Io;
const File = std.Io.File;

writer: *Io.Writer,
mode: Mode,
style: Style,

pub const Mode = union(enum) {
    no_color,
    escape_codes,
    /// Deprecated, and only supported by the deprecated `setColor` API.
    ///
    /// Windows 10 RS1 introduced support for ANSI escape codes.
    windows_api: WindowsApi,

    pub const WindowsApi = if (!is_windows) noreturn else struct {
        io: Io,
        file: File,
        reset_attributes: u16,
    };

    /// Detect suitable TTY configuration options for the given file (commonly
    /// stdout/stderr).
    ///
    /// Will attempt to enable ANSI escape code support if necessary/possible.
    ///
    /// * `NO_COLOR` indicates whether "NO_COLOR" environment variable is
    ///   present and non-empty.
    /// * `CLICOLOR_FORCE` indicates whether "CLICOLOR_FORCE" environment
    ///   variable is present and non-empty.
    pub fn detect(io: Io, file: File, NO_COLOR: bool, CLICOLOR_FORCE: bool) Io.Cancelable!Mode {
        const force_color: ?bool = if (NO_COLOR) false else if (CLICOLOR_FORCE) true else null;
        if (force_color == false) return .no_color;

        if (file.enableAnsiEscapeCodes(io)) |_| {
            return .escape_codes;
        } else |err| switch (err) {
            error.Canceled => |e| return e,
            error.NotTerminalDevice, error.Unexpected => {},
        }

        if (is_windows and try file.isTty(io)) {
            var get_console_info = std.os.windows.CONSOLE.USER_IO.GET_SCREEN_BUFFER_INFO;
            switch (try get_console_info.operate(io, file)) {
                .SUCCESS => return .{ .windows_api = .{
                    .io = io,
                    .file = file,
                    .reset_attributes = get_console_info.Data.wAttributes,
                } },
                else => {},
            }
        }
        return if (force_color == true) .escape_codes else .no_color;
    }
};

/// Terminal style state, including foreground and background color and font attributes.
pub const Style = struct {
    color: Style.Color = .default,
    background_color: Style.Color = .default,
    weight: Weight = .default,
    italic: bool = false,
    underline: bool = false,
    strikethrough: bool = false,

    /// Backing int value is the ANSI foreground color code for the given color.
    pub const Color = enum(u8) {
        default = 39,
        black = 30,
        red = 31,
        green = 32,
        yellow = 33,
        blue = 34,
        magenta = 35,
        cyan = 36,
        white = 37,
        bright_black = 90,
        bright_red = 91,
        bright_green = 92,
        bright_yellow = 93,
        bright_blue = 94,
        bright_magenta = 95,
        bright_cyan = 96,
        bright_white = 97,
    };

    /// Backing int value is the ANSI code to switch to the given font weight.
    pub const Weight = enum(u8) { default = 22, bold = 1, dim = 2 };

    /// The terminal's initial style, before any `setStyle` or `updateStyle` calls.
    pub const reset: Style = .{};

    /// Any field may be `null` to indicate that the existing state should not be modified.
    pub const UpdateOptions = struct {
        pub const reset: UpdateOptions = .{
            .color = .default,
            .background_color = .default,
            .weight = .default,
            .italic = false,
            .underline = false,
            .strikethrough = false,
        };

        color: ?Style.Color = null,
        background_color: ?Style.Color = null,
        weight: ?Weight = null,
        italic: ?bool = null,
        underline: ?bool = null,
        strikethrough: ?bool = null,
    };

    /// Returns a copy of `Style` with the provided modifications.
    pub fn update(s: Style, changes: UpdateOptions) Style {
        return .{
            // zig fmt: off
            .color            = changes.color            orelse s.color,
            .background_color = changes.background_color orelse s.background_color,
            .weight           = changes.weight           orelse s.weight,
            .italic           = changes.italic           orelse s.italic,
            .underline        = changes.underline        orelse s.underline,
            .strikethrough    = changes.strikethrough    orelse s.strikethrough,
            // zig fmt: on
        };
    }

    pub fn eql(a: Style, b: Style) bool {
        return a.color == b.color and
            a.background_color == b.background_color and
            a.weight == b.weight and
            a.italic == b.italic and
            a.underline == b.underline and
            a.strikethrough == b.strikethrough;
    }
};

/// Writes minimal escape codes to `term` in order to apply the style changes provided in `changes`.
pub fn updateStyle(term: *Terminal, changes: Style.UpdateOptions) Io.Writer.Error!void {
    return setStyle(term, term.style.update(changes));
}

/// Writes minimal escape codes to `term` in order to replace the current style with the provided one.
pub fn setStyle(term: *Terminal, new_style: Style) Io.Writer.Error!void {
    if (term.style.eql(new_style)) return;

    switch (term.mode) {
        .no_color => {},
        .windows_api => {}, // deprecated; only supported by the legacy `setColor` interface
        .escape_codes => {
            // We use our own buffer for this instead of printing directly to the Writer so that we can
            // remove the trailing ';' once we're done. This is easy because we have a small fixed bound
            // on the size of the escape code. Currently, each of our ANSI escape parameters is no more
            // than 3 decimal bytes, followed by the ';' separator, so 4 bytes per parameter.

            // We build a buffer for each strategy: resetting and setting everything, and making a delta
            // modification only. Then we print the smaller of the two.
            var change_buf: [@typeInfo(Style).@"struct".field_names.len * 4]u8 = undefined;
            var change_list: std.ArrayList(u8) = .initBuffer(&change_buf);

            var reset_buf: [change_buf.len]u8 = undefined;
            var reset_list: std.ArrayList(u8) = .initBuffer(&reset_buf);

            if (new_style.color != term.style.color) change_list.printAssumeCapacity("{d};", .{new_style.color});
            if (new_style.color != Style.reset.color) reset_list.printAssumeCapacity("{d};", .{new_style.color});

            // Background color codes are offset by 10 from foreground color codes.
            const bg = @backingInt(new_style.background_color) + 10;
            if (new_style.background_color != term.style.background_color) change_list.printAssumeCapacity("{d};", .{bg});
            if (new_style.background_color != Style.reset.background_color) reset_list.printAssumeCapacity("{d};", .{bg});

            if (new_style.weight != term.style.weight) change_list.printAssumeCapacity("{d};", .{new_style.weight});
            if (new_style.weight != Style.reset.weight) reset_list.printAssumeCapacity("{d};", .{new_style.weight});

            const italic = if (new_style.italic) "3;" else "23;";
            if (new_style.italic != term.style.italic) change_list.appendSliceAssumeCapacity(italic);
            if (new_style.italic != Style.reset.italic) reset_list.appendSliceAssumeCapacity(italic);

            const underline = if (new_style.underline) "4;" else "24;";
            if (new_style.underline != term.style.underline) change_list.appendSliceAssumeCapacity(underline);
            if (new_style.underline != Style.reset.underline) reset_list.appendSliceAssumeCapacity(underline);

            const strikethrough = if (new_style.strikethrough) "9;" else "29;";
            if (new_style.strikethrough != term.style.strikethrough) change_list.appendSliceAssumeCapacity(strikethrough);
            if (new_style.strikethrough != Style.reset.strikethrough) reset_list.appendSliceAssumeCapacity(strikethrough);

            if (change_list.items.len != 0) {
                // At least one property was changed.
                if (reset_list.items.len == 0) {
                    try term.writer.writeAll("\x1b[0m");
                } else if (change_list.items.len < reset_list.items.len + "\x1b[0m".len) {
                    try term.writer.print("\x1b[{s}m", .{change_list.items[0 .. change_list.items.len - 1]});
                } else {
                    try term.writer.print("\x1b[0m\x1b[{s}m", .{reset_list.items[0 .. reset_list.items.len - 1]});
                }
            }
        },
    }

    term.style = new_style;
}

/// Deprecated; use `Style.Color` instead.
///
/// To be deleted before Zig 0.19.0 alongside `setColor`.
pub const Color = enum {
    black,
    red,
    green,
    yellow,
    blue,
    magenta,
    cyan,
    white,
    bright_black,
    bright_red,
    bright_green,
    bright_yellow,
    bright_blue,
    bright_magenta,
    bright_cyan,
    bright_white,
    dim,
    bold,
    reset,
};
/// Deprecated; see doc comment on `setColor`.
///
/// To be deleted before Zig 0.19.0 alongside `setColor`.
pub const SetColorError = Io.Cancelable || Io.UnexpectedError || Io.Writer.Error;
/// Deprecated; use `Style.update` or `Terminal.updateStyle` instead.
///
/// To be deleted before Zig 0.19.0.
pub fn setColor(t: Terminal, color: Color) SetColorError!void {
    switch (t.mode) {
        .no_color => return,
        .escape_codes => {
            const color_string = switch (color) {
                .black => "\x1b[30m",
                .red => "\x1b[31m",
                .green => "\x1b[32m",
                .yellow => "\x1b[33m",
                .blue => "\x1b[34m",
                .magenta => "\x1b[35m",
                .cyan => "\x1b[36m",
                .white => "\x1b[37m",
                .bright_black => "\x1b[90m",
                .bright_red => "\x1b[91m",
                .bright_green => "\x1b[92m",
                .bright_yellow => "\x1b[93m",
                .bright_blue => "\x1b[94m",
                .bright_magenta => "\x1b[95m",
                .bright_cyan => "\x1b[96m",
                .bright_white => "\x1b[97m",
                .bold => "\x1b[1m",
                .dim => "\x1b[2m",
                .reset => "\x1b[0m",
            };
            try t.writer.writeAll(color_string);
        },
        .windows_api => |wa| {
            const windows = std.os.windows;
            const attributes: windows.WORD = switch (color) {
                .black => 0,
                .red => windows.FOREGROUND_RED,
                .green => windows.FOREGROUND_GREEN,
                .yellow => windows.FOREGROUND_RED | windows.FOREGROUND_GREEN,
                .blue => windows.FOREGROUND_BLUE,
                .magenta => windows.FOREGROUND_RED | windows.FOREGROUND_BLUE,
                .cyan => windows.FOREGROUND_GREEN | windows.FOREGROUND_BLUE,
                .white => windows.FOREGROUND_RED | windows.FOREGROUND_GREEN | windows.FOREGROUND_BLUE,
                .bright_black => windows.FOREGROUND_INTENSITY,
                .bright_red => windows.FOREGROUND_RED | windows.FOREGROUND_INTENSITY,
                .bright_green => windows.FOREGROUND_GREEN | windows.FOREGROUND_INTENSITY,
                .bright_yellow => windows.FOREGROUND_RED | windows.FOREGROUND_GREEN | windows.FOREGROUND_INTENSITY,
                .bright_blue => windows.FOREGROUND_BLUE | windows.FOREGROUND_INTENSITY,
                .bright_magenta => windows.FOREGROUND_RED | windows.FOREGROUND_BLUE | windows.FOREGROUND_INTENSITY,
                .bright_cyan => windows.FOREGROUND_GREEN | windows.FOREGROUND_BLUE | windows.FOREGROUND_INTENSITY,
                .bright_white, .bold => windows.FOREGROUND_RED | windows.FOREGROUND_GREEN | windows.FOREGROUND_BLUE | windows.FOREGROUND_INTENSITY,
                // "dim" is not supported using basic character attributes, but let's still make it do *something*.
                // This matches the old behavior of TTY.Color before the bright variants were added.
                .dim => windows.FOREGROUND_INTENSITY,
                .reset => wa.reset_attributes,
            };
            try t.writer.flush();
            var set_text_attribute = windows.CONSOLE.USER_IO.SET_TEXT_ATTRIBUTE(attributes);
            switch (try set_text_attribute.operate(wa.io, wa.file)) {
                .SUCCESS => {},
                else => |status| return windows.unexpectedStatus(status),
            }
        },
    }
}
