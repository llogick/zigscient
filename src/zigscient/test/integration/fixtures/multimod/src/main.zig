// Multimod fixture exe root: two build modules in one package (this file
// and the "geometry" module), so the compilation graph is multi-file.
//
// `point` is the compiled-view query target: it must sit inside a
// function scope, because the compiled Aira view resolves nodes through
// the enclosing function's compiled AIR (a top-level declaration would
// silently fall back to the AST-only answer). The anonymous struct gives
// a reified type only the compiled path produces.
//
// The `geometry.distance` call keeps the module import analyzed (Zig
// analyzes demand-driven) and is the cross-file definition target plus
// the two-argument call that yields parameter-name inlay hints.
const geometry = @import("geometry");

pub fn main() !void {
    const point = .{ .x = @as(u8, 1), .y = @as(u8, 2) };
    _ = point;
    _ = geometry.distance(@as(u8, 1), @as(u8, 2));
}
