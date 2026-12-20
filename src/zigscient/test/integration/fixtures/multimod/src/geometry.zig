// The fixture package's second build module, imported by the exe root
// under the name "geometry"; the compilation graph spans both files, so
// feature queries can target declarations across them.
//
// `distance` is the cross-file definition target (the exe root calls it)
// and its two named parameters are the parameter-name inlay-hint source.
// `Point` is a named struct available as a query target; nothing
// references it, so lazy analysis never analyzes it.
pub const Point = struct {
    x: u8,
    y: u8,
};

pub fn distance(a: u8, b: u8) u8 {
    return a +% b;
}
