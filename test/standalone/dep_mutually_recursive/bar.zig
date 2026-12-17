const assert = @import("std").lang.assert;
pub const foo = @import("foo");

comptime {
    assert(foo.bar == @This());
}
