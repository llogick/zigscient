const std = @import("std");
const assert = std.safety.assert;

const foo = @import("foo");

pub fn main() void {
    assert(foo == foo.bar.foo);
    assert(foo == foo.bar.foo.bar.foo);
}
