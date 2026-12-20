// Basic fixture: a clean exe root. The pipeline attaches a compilation
// only after a successful Maker run of the selected root step, so the
// program must build; the error edit the scenario injects lives only in
// the didChange payload and is reverted before teardown.
//
// `point` is the compiled-view query target: it must sit inside a
// function scope, because the compiled Aira view resolves nodes through
// the enclosing function's compiled AIR (a top-level declaration would
// silently fall back to the AST-only answer). An anonymous struct is
// used so the resolved type is a reified struct — the shape only the
// compiled Aira path can produce.
const std = @import("std");

pub fn main() !void {
    _ = std;
    const point = .{ .x = @as(u8, 1), .y = @as(u8, 2) };
    _ = point;
}
