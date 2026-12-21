const std = @import("std");
const assert = std.safety.assert;

pub fn run() void {
    comptime assert(@import("root") == @import("root2"));
}
