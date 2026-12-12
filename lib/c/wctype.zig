const builtin = @import("builtin");

const std = @import("std");
const wint_t = std.c.wint_t;

const symbol = @import("../c.zig").symbol;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&iswalnum, "iswalnum");
        symbol(&iswblank, "iswblank");
        symbol(&iswdigit, "iswdigit");
        symbol(&iswgraph, "iswgraph");
        symbol(&iswprint, "iswprint");
        symbol(&iswspace, "iswspace");
        symbol(&iswxdigit, "iswxdigit");

        symbol(&__iswalnum_l, "__iswalnum_l");
        symbol(&__iswblank_l, "__iswblank_l");
        symbol(&__iswdigit_l, "__iswdigit_l");
        symbol(&__iswgraph_l, "__iswgraph_l");
        symbol(&__iswprint_l, "__iswprint_l");
        symbol(&__iswspace_l, "__iswspace_l");
        symbol(&__iswxdigit_l, "__iswxdigit_l");

        symbol(&__iswalnum_l, "iswalnum_l");
        symbol(&__iswblank_l, "iswblank_l");
        symbol(&__iswdigit_l, "iswdigit_l");
        symbol(&__iswgraph_l, "iswgraph_l");
        symbol(&__iswprint_l, "iswprint_l");
        symbol(&__iswspace_l, "iswspace_l");
        symbol(&__iswxdigit_l, "iswxdigit_l");
    }
}

fn iswalnum(wc: wint_t) callconv(.c) c_int {
    const c = std.math.cast(u8, wc) orelse return 0;
    return @intFromBool(std.ascii.isAlphanumeric(c));
}

fn __iswalnum_l(wc: wint_t, locale: *anyopaque) callconv(.c) c_int {
    _ = locale;
    return iswalnum(wc);
}

fn iswblank(wc: wint_t) callconv(.c) c_int {
    const c = std.math.cast(u8, wc) orelse return 0;
    return std.c.isblank(c);
}

fn __iswblank_l(wc: wint_t, locale: *anyopaque) callconv(.c) c_int {
    _ = locale;
    return iswblank(wc);
}

fn iswdigit(wc: wint_t) callconv(.c) c_int {
    const c = std.math.cast(u8, wc) orelse return 0;
    return @intFromBool(std.ascii.isDigit(c));
}

fn __iswdigit_l(wc: wint_t, locale: *anyopaque) callconv(.c) c_int {
    _ = locale;
    return iswdigit(wc);
}

fn iswgraph(wc: wint_t) callconv(.c) c_int {
    const c = std.math.cast(u8, wc) orelse return 0;
    return @intFromBool(iswspace(c) == 0 and iswprint(c) != 0);
}

fn __iswgraph_l(wc: wint_t, locale: *anyopaque) callconv(.c) c_int {
    _ = locale;
    return iswgraph(wc);
}

fn iswprint(wc: wint_t) callconv(.c) c_int {
    if (wc < 0xff)
        return @intFromBool(((wc +% 1) & 0x7f) >= 0x21);
    if (wc < 0x2028 or wc -% 0x202a < 0xd800 -% 0x202a or wc -% 0xe000 < 0xfff9 -% 0xe000)
        return 1;
    if (wc -% 0xfffc > 0x10ffff -% 0xfffc or (wc & 0xfffe) == 0xfffe)
        return 0;
    return 1;
}

fn __iswprint_l(wc: wint_t, locale: *anyopaque) callconv(.c) c_int {
    _ = locale;
    return iswprint(wc);
}

fn iswspace(wc: wint_t) callconv(.c) c_int {
    return switch (wc) {
        '\t', '\n'...'\r', ' ', 0x0085, 0x2000...0x2006, 0x2008...0x200a, 0x2028, 0x2029, 0x205f, 0x3000 => 1,
        else => 0,
    };
}

fn __iswspace_l(wc: wint_t, locale: *anyopaque) callconv(.c) c_int {
    _ = locale;
    return iswspace(wc);
}

fn iswxdigit(wc: wint_t) callconv(.c) c_int {
    const c = std.math.cast(u8, wc) orelse return 0;
    return @intFromBool(std.ascii.isHex(c));
}

fn __iswxdigit_l(wc: wint_t, locale: *anyopaque) callconv(.c) c_int {
    _ = locale;
    return iswxdigit(wc);
}
