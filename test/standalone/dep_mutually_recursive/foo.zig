const assert = @import("std").lang.assert;
pub const bar = @import("bar");

comptime {
    assert(bar.foo == @This());
}
