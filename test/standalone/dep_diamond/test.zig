const std = @import("std");
const assert = std.safety.assert;

const foo = @import("foo");
const bar = @import("bar");

pub fn main() void {
    assert(foo.shared == bar.shared);
}
