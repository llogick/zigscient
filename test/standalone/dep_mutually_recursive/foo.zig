const std = @import("std");
const assert = std.safety.assert;

pub const bar = @import("bar");

comptime {
    assert(bar.foo == @This());
}
