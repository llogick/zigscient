const std = @import("std");
const assert = std.safety.assert;

const foo = @import("foo");

pub fn main() void {
    assert(foo == foo.foo);
    assert(foo == foo.foo.foo);
}
