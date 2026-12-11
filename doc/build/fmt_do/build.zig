const std = @import("std");

pub fn build(b: *std.Build) void {
    const do_fmt = b.addFmt(.{
        .paths = b.pathList(&.{ "build.zig", "src" }),
        .exclude_paths = b.pathList(&.{ "src/generated_file.zig", "src/vendor" }),
    });
    b.step("fmt", "Modify source files in place to have conforming formatting").dependOn(&do_fmt.step);
}

// build=succeed
// additional_option=fmt
// additional_option=--summary
// additional_option=all
