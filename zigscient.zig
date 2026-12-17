const std = @import("std");
const bzz = @import("build.zig.zon");
const proj_version = std.SemanticVersion.parse(bzz.version) catch unreachable;
const minimum_build_zig_version = bzz.minimum_zig_version;
const minimum_runtime_zig_version = bzz.minimum_runtime_zig_version;

pub fn configure(
    b: *std.Build,
    exe: *std.Build.Step.Compile,
    target: std.Build.ResolvedTarget,
    optimize: ?std.lang.OptimizeMode,
    test_filters: []const []const u8,
    single_threaded: ?bool,
    exe_options_module: *std.Build.Module,
    use_llvm: ?bool,
    pie: ?bool,
) void {
    const test_options = blk: {
        const test_options = b.addOptions();
        test_options.step.name = "test options";

        test_options.addOptionPath("zig_exe_path", .zig_exe);
        test_options.addOptionPathDirectory("zig_lib_path", .zig_lib);
        test_options.addOptionPathDirectory("global_cache_path", .{ .relative = .{ .base = .global_cache } });
        // Source tree handed to the log-scope convention test so it can scan every
        // `std.log.scoped` declaration; tracking contents re-runs the check on edits.
        test_options.addOptionPathDirectory("zigscient_src_dir", b.path("src/zigscient"));

        break :blk test_options.createModule();
    };

    const settings_generate_exe = b.addExecutable(.{
        .name = "zigscient_settings_generate",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/zigscient/settings/generate.zig"),
            .target = b.graph.host,
            .single_threaded = true,
        }),
    });

    const version_data_module = blk: {
        const gen_version_data_cmd = b.addRunArtifact(settings_generate_exe);
        gen_version_data_cmd.addArgs(&.{ "--langref-version", bzz.langref_version });

        gen_version_data_cmd.addArg("--langref-path");
        gen_version_data_cmd.addFileArg(b.path("doc/langref.html.in"));

        gen_version_data_cmd.addArg("--generate-version-data");
        const version_data_path = gen_version_data_cmd.addOutputFileArg("version_data.zig");

        break :blk b.createModule(.{ .root_source_file = version_data_path });
    };

    { // zig build gen
        const gen_step = b.step("gen", "Regenerate settings files");

        const gen_cmd = b.addRunArtifact(settings_generate_exe);
        // if (b.args) |args| {
        //     gen_cmd.addArgs(args);
        //     gen_step.dependOn(&gen_cmd.step);
        // } else {
        const update_source = b.addUpdateSourceFiles();
        gen_cmd.addArg("--generate-config");
        update_source.addCopyFileToSource(gen_cmd.addOutputFileArg("Default.zig"), "src/zigscient/settings/Default.zig");
        gen_cmd.addArg("--generate-schema");
        update_source.addCopyFileToSource(gen_cmd.addOutputFileArg("settings.schema.json"), "src/zigscient/settings/settings.schema.json");
        gen_step.dependOn(&update_source.step);
        // }
    }

    const ls_kit_module = createLsKitModule(b, .{
        .target = target,
        .optimize = optimize,
        .build_options = exe_options_module,
        .version_data = version_data_module,
    });

    exe.root_module.addImport("ls-kit", ls_kit_module);
    exe.root_module.addImport("tracy", ls_kit_module.import_table.get("tracy").?);

    const compiler_mod = exe.root_module.import_table.get("compiler").?;
    ls_kit_module.addImport("compiler", compiler_mod);
    compiler_mod.addImport("ls-kit", ls_kit_module);

    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/zigscient/test/tests.zig"),
            .target = target,
            .optimize = optimize,
            .single_threaded = single_threaded,
            .pic = pie,
            .imports = &.{
                .{ .name = "ls-kit", .module = ls_kit_module },
                .{ .name = "test_options", .module = test_options },
            },
        }),
        .filters = test_filters,
        .use_llvm = use_llvm,
        .use_lld = use_llvm,
    });

    const src_tests = b.addTest(.{
        .name = "src test",
        .root_module = ls_kit_module,
        .filters = test_filters,
        .use_llvm = use_llvm,
        .use_lld = use_llvm,
    });

    // if (target.result.cpu.arch.isWasm() and b.enable_wasmtime) {
    //     // Zig's build system integration with wasmtime does not support adding custom preopen directories so it is done manually.
    //     const args: []const ?[]const u8 = &.{
    //         "wasmtime",
    //         "--dir=.",
    //         b.fmt("--dir={f}::/lib", .{b.graph.zig_lib_directory}),
    //         b.fmt("--dir={s}::/cache", .{b.cache_root.join(b.allocator, &.{"zigscient"}) catch @panic("OOM")}),
    //         "--",
    //         null,
    //     };
    //     ls_tests.setExecCmd(args);
    //     src_tests.setExecCmd(args);
    // }

    blk: { // zig build test, zig build test-build-system-support, zig build test-analysis
        const test_step = b.step("test", "Run all the LSP Server tests");
        const test_build_system_support_step = b.step("test-build-system-support", "Run all the build system support tests");
        const test_analysis_step = b.step("test-analysis", "Run all the analysis tests");

        // Create run steps
        // @import("src/zigscient/test/harness/add_build_system_support_cases.zig").addCases(b, test_build_system_support_step, test_filters);
        @import("src/zigscient/test/harness/add_analysis_cases.zig").addCases(b, target, optimize, test_analysis_step, test_filters);

        const run_tests = b.addRunArtifact(tests);
        const run_src_tests = b.addRunArtifact(src_tests);

        run_tests.skip_foreign_checks = target.result.cpu.arch.isWasm(); // and b.enable_wasmtime;
        run_src_tests.skip_foreign_checks = target.result.cpu.arch.isWasm(); // and b.enable_wasmtime;

        // Setup dependencies of `zig build test`
        test_step.dependOn(&run_tests.step);
        test_step.dependOn(&run_src_tests.step);
        test_step.dependOn(test_analysis_step);
        if (target.query.eql(b.graph.host.query)) test_step.dependOn(test_build_system_support_step);

        const coverage = b.option(bool, "coverage", "Generate a coverage report with kcov") orelse false;
        if (!coverage) break :blk;

        // Collect all run steps into one ArrayList
        var run_test_steps: std.ArrayList(*std.Build.Step.Run) = .empty;
        run_test_steps.append(b.allocator, run_tests) catch @panic("OOM");
        run_test_steps.append(b.allocator, run_src_tests) catch @panic("OOM");
        for (test_build_system_support_step.dependencies.items) |step| {
            run_test_steps.append(b.allocator, step.cast(std.Build.Step.Run).?) catch @panic("OOM");
        }
        for (test_analysis_step.dependencies.items) |step| {
            run_test_steps.append(b.allocator, step.cast(std.Build.Step.Run).?) catch @panic("OOM");
        }

        const kcov_bin = b.findProgram(.{ .names = &.{"kcov"} }) orelse "kcov";

        const merge_step = std.Build.Step.Run.create(b, "merge coverage");
        merge_step.addArgs(&.{ kcov_bin, "--merge" });
        merge_step.rename_step_with_output_arg = false;
        const merged_coverage_output = merge_step.addOutputFileArg(".");

        for (run_test_steps.items) |run_step| {
            run_step.setName(b.fmt("{s} (collect coverage)", .{run_step.step.name}));

            // prepend the kcov exec args
            const argv = run_step.argv.toOwnedSlice(b.allocator) catch @panic("OOM");
            run_step.addArgs(&.{ kcov_bin, "--collect-only" });
            run_step.addPrefixedDirectoryArg("--include-pattern=", b.path("src"));
            merge_step.addDirectoryArg(run_step.addOutputFileArg(run_step.producer.?.name));
            run_step.argv.appendSlice(b.allocator, argv) catch @panic("OOM");
        }

        const install_coverage = b.addInstallDirectory(.{
            .source_dir = merged_coverage_output,
            .install_dir = .{ .custom = "coverage" },
            .install_subdir = "",
        });
        test_step.dependOn(&install_coverage.step);
    }
}

/// Returns `MAJOR.MINOR.PATCH-dev` when `git describe` failed.
pub fn getVersion(b: *std.Build, opt_version_string: ?[]const u8) !std.SemanticVersion {
    if (opt_version_string) |semver_string| {
        return std.SemanticVersion.parse(semver_string) catch |err| {
            std.debug.panic("Expected -Dversion-string={s} to be a semantic version: {}", .{ semver_string, err });
        };
    }

    if (proj_version.pre == null) return proj_version;

    const argv: []const []const u8 = &.{
        "git", "--git-dir", ".git", "describe", "--match", "*.*.*", "--tags", "--exclude", "*-rc*",
    };
    var code: u8 = undefined;
    const git_describe_untrimmed = b.runAllowFail(argv, &code, .ignore) catch |err| {
        const argv_joined = std.mem.join(b.allocator, " ", argv) catch @panic("OOM");
        std.log.warn(
            \\Failed to run git describe to resolve version: {}
            \\command: {s}
            \\
            \\Consider passing the -Dversion-string flag to specify the version.
        , .{ err, argv_joined });
        return proj_version;
    };

    // Ensure git version changes get picked up.
    git: {
        const io = b.graph.io;
        const git_file = b.root().openFile(io, ".git", .{ .allow_directory = false }) catch |err| switch (err) {
            error.IsDir => {
                b.dependOnFileMetadata(b.path(".git/logs/HEAD"));
                break :git;
            },
            else => |e| return e,
        };
        defer git_file.close(io);
        b.dependOnFileContents(b.path(".git"));
        var line_buffer: ["gitdir: ".len + std.Io.Dir.max_path_bytes + 1]u8 = undefined;
        var git_file_reader = git_file.reader(io, &line_buffer);
        if (std.mem.cutPrefix(u8, std.mem.trimEnd(u8, try git_file_reader.interface.allocRemaining(
            b.graph.arena,
            .limited("gitdir: ".len + std.Io.Dir.max_path_bytes + "\r\n".len),
        ), "\r\n"), "gitdir: ")) |git_dir| {
            const head_file = b.pathJoin(&.{ git_dir, "logs", "HEAD" });
            b.dependOnFileMetadata(if (std.Io.Dir.path.isAbsolute(head_file))
                b.graph.cwdRelativePath(head_file)
            else
                b.path(head_file));
        }
    }

    const git_describe = std.mem.trim(u8, git_describe_untrimmed, " \n\r");

    switch (std.mem.count(u8, git_describe, "-")) {
        0 => {
            // Tagged release version (e.g. 0.10.0).
            std.debug.assert(std.mem.eql(u8, git_describe, b.fmt("{f}", .{proj_version}))); // tagged release must match version string
            return proj_version;
        },
        2 => {
            // Untagged development build (e.g. 0.10.0-dev.216+34ce200).
            var it = std.mem.splitScalar(u8, git_describe, '-');
            // const tagged_ancestor = it.first();
            _ = it.first();
            const commit_height = it.next().?;
            const commit_id = it.next().?;

            // const ancestor_ver = std.SemanticVersion.parse(tagged_ancestor) catch unreachable;
            // std.debug.assert(proj_version.order(ancestor_ver) == .gt); // version must be greater than its previous version
            // std.debug.assert(std.mem.startsWith(u8, commit_id, "g")); // commit hash is prefixed with a 'g'

            return .{
                .major = proj_version.major,
                .minor = proj_version.minor,
                .patch = proj_version.patch,
                .pre = b.fmt("dev.{s}", .{commit_height}),
                .build = commit_id[1..],
            };
        },
        4 => { // zigscient-next-0.14.0-1-g15ffe8330
            // Untagged development build (e.g. 0.10.0-dev.2025+ecf0050a9).
            var it = std.mem.splitScalar(u8, git_describe, '-');
            // const tagged_ancestor = it.first();
            _ = it.first();
            _ = it.next().?;
            _ = it.next().?;
            const commit_height = it.next().?;
            const commit_id = it.next().?;

            // const ancestor_ver = try std.SemanticVersion.parse(tagged_ancestor);
            // if (zig_version.order(ancestor_ver) != .gt) {
            //     std.debug.print("Project's version '{f}' must be greater than tagged ancestor '{f}'\n", .{ zig_version, ancestor_ver });
            //     std.process.exit(1);
            // }

            // Check that the commit hash is prefixed with a 'g' (a Git convention).
            if (commit_id.len < 1 or commit_id[0] != 'g') {
                std.debug.print("Unexpected `git describe` output: {s}\n", .{git_describe});
                return proj_version;
            }

            return .{
                .major = proj_version.major,
                .minor = proj_version.minor,
                .patch = proj_version.patch,
                .pre = b.fmt("dev.{s}", .{commit_height}),
                .build = commit_id[1..],
            };
        },
        else => {
            std.debug.print("Unexpected 'git describe' output: '{s}'\n", .{git_describe});
            std.process.exit(1);
        },
    }
}

fn createLsKitModule(
    b: *std.Build,
    options: struct {
        target: std.Build.ResolvedTarget,
        optimize: ?std.lang.OptimizeMode,
        // tracy_enable: bool,
        // tracy_options: *std.Build.Module,
        build_options: *std.Build.Module,
        version_data: *std.Build.Module,
    },
) *std.Build.Module {
    const known_folders_module = b.dependency("known_folders", .{
        .target = options.target,
        .optimize = options.optimize,
    }).module("known-folders");

    const diffz_module = b.dependency("diffz", .{
        .target = options.target,
        .optimize = options.optimize,
    }).module("diffz");

    const lsp_module = b.dependency("lsp_kit", .{
        .target = options.target,
        .optimize = options.optimize,
    }).module("lsp");

    const tracy_module = createTracyModule(b, .{
        .target = options.target,
        .optimize = options.optimize,
        .enable = false,
        // .tracy_options = options.tracy_options,
    });

    const extended_zccs = b.dependency("extended_zccs", .{
        .target = options.target,
        .optimize = options.optimize,
    }).module("extended-zccs");

    const maker_module = b.createModule(.{
        .root_source_file = b.path("lib/compiler/Maker.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });

    const ls_kit_module = b.createModule(.{
        .root_source_file = b.path("src/zigscient/components.zig"),
        .target = options.target,
        .optimize = options.optimize,
        .imports = &.{
            .{ .name = "diffz", .module = diffz_module },
            .{ .name = "lsp", .module = lsp_module },
            .{ .name = "tracy", .module = tracy_module },
            .{ .name = "extended-zccs", .module = extended_zccs },
            .{ .name = "known-folders", .module = known_folders_module },
            .{ .name = "build_options", .module = options.build_options },
            .{ .name = "version_data", .module = options.version_data },
            .{ .name = "Maker", .module = maker_module },
        },
    });
    ls_kit_module.addImport("ls-kit", ls_kit_module);

    if (options.target.result.os.tag == .windows) {
        ls_kit_module.linkSystemLibrary("advapi32", .{});
    }

    b.package.modules.put(b.graph.arena, "ls-kit", ls_kit_module) catch @panic("OOM");

    return ls_kit_module;
}

fn createTracyModule(
    b: *std.Build,
    options: struct {
        target: std.Build.ResolvedTarget,
        optimize: ?std.lang.OptimizeMode,
        enable: bool,
        // tracy_options: *std.Build.Module,
    },
) *std.Build.Module {
    const enable = false;
    const tracy_module = b.createModule(.{
        .root_source_file = b.path("src/zigscient/util/tracy.zig"),
        .target = options.target,
        .optimize = options.optimize,
        .imports = &.{
            .{ .name = "tracy options", .module = blk: {
                const tracy_options = b.addOptions();
                tracy_options.step.name = "tracy options";
                const enable_allocation = b.option(bool, "enable-tracy-allocation", "Enable using TracyAllocator to monitor allocations.") orelse enable;
                const enable_callstack = b.option(bool, "enable-tracy-callstack", "Enable callstack graphs.") orelse enable;
                if (!enable) std.debug.assert(!enable_allocation and !enable_callstack);
                tracy_options.addOption(bool, "enable", enable);
                tracy_options.addOption(bool, "enable_allocation", enable and enable_allocation);
                tracy_options.addOption(bool, "enable_callstack", enable and enable_callstack);
                break :blk tracy_options.createModule();
            } },
        },
        .link_libc = enable,
        .link_libcpp = enable,
        .sanitize_c = .off,
    });
    if (!enable) return tracy_module;

    const tracy_dependency = b.lazyDependency("tracy", .{
        .target = options.target,
        .optimize = options.optimize,
    }) orelse return tracy_module;

    tracy_module.addCMacro("TRACY_ENABLE", "1");
    tracy_module.addIncludePath(tracy_dependency.path(""));
    tracy_module.addCSourceFile(.{
        .file = tracy_dependency.path("public/TracyClient.cpp"),
    });

    if (options.target.result.os.tag == .windows) {
        tracy_module.linkSystemLibrary("dbghelp", .{});
        tracy_module.linkSystemLibrary("ws2_32", .{});
    }

    return tracy_module;
}

/// Remove steps not relevant to the project
pub fn pruneTopLevelSteps(b: *std.Build) void {
    for (&[_][]const u8{
        "uninstall",
        "test-zig",
        "test-docs",
        "build-docs",
        "langref",
        "std-docs",
        "docs",
        "update-cpu-features",
        "runner",
        "test-modules",
        "test-behavior",
        "test-compiler-rt",
        "test-std",
        "test-libc",
        "test-unit",
        "test-standalone",
        "test-c-abi",
        "test-link",
        "test-cli",
        "update-zig1",
        "update-mingw",
        "check-mingw",
        "gen-parser-oracle",
        "check-parser-oracle",
        "test-libc-nsz",
        "test-compiler",
        "test-debugger",
        "test-errors",
        "test-error-traces",
        "test-incremental",
        "test-llvm",
        "test-safety",
        "test-stack-traces",
        "objdump",
        "maker",
    }) |tls_name| _ = b.package.top_level_steps.orderedRemove(tls_name);
}
