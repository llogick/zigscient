const std = @import("std");
const builtin = @import("builtin");
const root = @import("root");
const foo = @import("foo");

pub fn main() void {
    std.safety.assert(root == @This());
    std.safety.assert(std == foo.std);
    std.safety.assert(builtin == foo.builtin);
    std.safety.assert(root == foo.root);
}
