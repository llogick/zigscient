const std = @import("std");
const assert = std.safety.assert;

const my_pkg = @import("my_pkg");

pub fn main() void {
    assert(my_pkg.add(10, 20) == 30);
}
