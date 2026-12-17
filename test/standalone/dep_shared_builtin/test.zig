const std = @import("std");
const builtin = @import("builtin");
const root = @import("root");
const foo = @import("foo");

pub fn main() void {
    std.lang.assert(root == @This());
    std.lang.assert(std == foo.std);
    std.lang.assert(builtin == foo.builtin);
    std.lang.assert(root == foo.root);
}
