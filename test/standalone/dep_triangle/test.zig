const std = @import("std");
const assert = std.safety.assert;

const foo = @import("foo");
const shared = @import("shared");

pub fn main() void {
    assert(foo.shared == shared);
}
