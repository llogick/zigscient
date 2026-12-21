//! This file is imported by `../zigscient.zig` to add build system support tests to the build system.
//! See the `../build_system_support_cases` subdirectory.

const std = @import("std");

pub fn addCases(
    b: *std.Build,
    test_step: *std.Build.Step,
    test_filters: []const []const u8,
) void {
    const cases_dir = b.path("src/zigscient/test/build_system_support_cases");
    const cases_path_from_root = b.pathFromRoot("src/zigscient/test/build_system_support_cases");

    const check_exe = b.addExecutable(.{
        .name = "build_system_support_check",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/zigscient/test/harness/build_system_support_check.zig"),
            .target = b.graph.host,
            .imports = &.{
                .{ .name = "ls-kit", .module = b.package.modules.get("ls-kit").? },
            },
        }),
    });

    // https://github.com/ziglang/zig/issues/20605
    var dir = std.Io.Dir.cwd().openDir(b.graph.io, cases_path_from_root, .{ .iterate = true }) catch |err|
        std.debug.panic("failed to open '{s}': {}", .{ cases_path_from_root, err });
    defer dir.close(b.graph.io);

    var it = dir.iterate();

    while (true) {
        const entry = (it.next(b.graph.io) catch |err|
            std.debug.panic("failed to walk directory '{s}': {}", .{ cases_path_from_root, err })) orelse break;

        if (entry.kind != .file) continue;
        if (!std.mem.eql(u8, std.fs.path.extension(entry.name), ".zig")) continue;

        for (test_filters) |test_filter| {
            if (std.mem.find(u8, entry.name, test_filter) != null) break;
        } else if (test_filters.len > 0) continue;

        const build_file = cases_dir.path(b, entry.name);
        const build_config_json_path = b.fmt("{s}/{s}.json", .{ cases_path_from_root, std.fs.path.stem(entry.name) });
        const expected_build_config_json = cases_dir.path(b, build_config_json_path);

        const build_cmd = std.Build.Step.Run.create(b, b.fmt("run build system support ({s})", .{entry.name}));
        build_cmd.addFileArg(.{ .cwd_relative = b.graph.zig_exe });
        build_cmd.addArg("build");
        build_cmd.addArg("--build-file");
        build_cmd.addFileArg(build_file);
        build_cmd.addArg("--build-runner");
        build_cmd.addFileArg(b.path("src/zigscient/build_system_support/build_runner.zig"));
        build_cmd.addArg("--cache-dir");
        build_cmd.addDirectoryArg2(.{ .cwd_relative = b.fmt("{f}", .{b.cache_root}) }, .{});
        build_cmd.addArg("--global-cache-dir");
        build_cmd.addDirectoryArg2(.{ .cwd_relative = b.fmt("{f}", .{b.graph.global_cache_root}) }, .{});
        build_cmd.addArg("--zig-lib-dir");
        build_cmd.addDirectoryArg2(.{ .cwd_relative = b.fmt("{f}", .{b.graph.zig_lib_directory}) }, .{});
        build_cmd.addArg("--dont-create-roots-txt-file");

        const actual_build_config_json = build_cmd.captureStdOut(.{});

        const run_diff = b.addRunArtifact(check_exe);
        run_diff.setName(b.fmt("run {s} ({s})", .{ check_exe.name, entry.name }));
        run_diff.addFileArg(expected_build_config_json);
        run_diff.addFileArg(actual_build_config_json);
        run_diff.addDirectoryArg2(cases_dir, .{});

        test_step.dependOn(&run_diff.step);
    }
}
