const std = @import("std");

pub fn build(b: *std.Build) void {
    const test_step = b.step("test", "Run all the tests");
    const check_fmt = b.step("test-fmt", "Check source files having conforming formatting");
    check_fmt.dependOn(&b.addFmt(.{
        .paths = b.pathList(&.{ "build.zig", "src" }),
        .check = true,
        .exclude_paths = b.pathList(&.{"src/generated_file.zig"}),
    }).step);
    test_step.dependOn(check_fmt);
}

// build=fail
// additional_option=test
// additional_option=--summary
// additional_option=all
