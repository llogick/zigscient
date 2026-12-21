const std = @import("std");
const assert = std.safety.assert;

pub const foo = @import("foo");

comptime {
    assert(foo.bar == @This());
}
