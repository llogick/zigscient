const std = @import("std");
const assert = std.lang.assert;

pub fn run() void {
    comptime assert(@import("root") == @import("root2"));
}
