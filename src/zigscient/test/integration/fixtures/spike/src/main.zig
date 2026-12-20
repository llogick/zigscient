// Spike fixture: the exe root must compile, because the pipeline only
// attaches a compilation after a successful Maker run of the selected root
// step (a failing run leaves the compile step without args, and
// `initCompilation` then returns without attaching). The error declaration
// is therefore unreferenced at check-in — Zig analyzes demand-driven, so
// an unreferenced declaration is never flagged and the build stays green.
// The scenario adds a reference to it via `didChange` after the first
// compilation update, so the error is diagnosed without the Maker run ever
// seeing it. The error must stay semantic (the file parses cleanly): a
// parse error would skip project diagnostics entirely.
const std = @import("std");

pub const spike_error: u8 = "not a u8"; // SPIKE-ERROR: expected u8, found string literal

pub fn main() !void {
    _ = std;
}
