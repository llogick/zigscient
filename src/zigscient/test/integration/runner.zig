//! Integration harness runner.
//!
//! A normal executable, not a test artifact: `.test` artifacts ignore the
//! root `main`, but the harness must serve the `maker` subcommand itself
//! (`BldDoc` spawns `self_file_path maker build`), so the runner binary is
//! its own build-system driver. Hooks are compiled in via the `test_hooks`
//! build option, not `builtin.is_test`, so every production behavior gate
//! (build-system check, runtime selection) stays in production form.
//!
//! Modes:
//! - `maker ...` — delegate to the vendored Maker.
//! - `--scenario <name> --workspace <dir> --transcript <path>
//!   --zig-exe <path> --zig-lib <path> --global-cache <path>` — run one
//!   scenario in-process (child mode; one OS process per scenario for
//!   isolation; the child's cwd is the workspace).
//! - default — orchestrator: filter the scenario registry, give each
//!   scenario a fresh temp root with its fixture copied in, re-exec this
//!   binary once per scenario, aggregate exit codes. On success the
//!   workspace/cache is deleted and the transcript kept; on failure (or
//!   `--keep`) everything is kept and the paths print.
//! - `--list` — print scenario names.

const builtin = @import("builtin");
const std = @import("std");

comptime {
    if (builtin.is_test) {
        @compileError("zigscient-integration must be built as a normal executable, not a test artifact");
    }
}

const ls_kit = @import("ls-kit");
const zigscient = @import("zigscient");
const compiler = @import("compiler");
const integration_options = @import("integration_options");

const client_mod = @import("client.zig");
const transport_mod = @import("transport.zig");
const scenarios_mod = @import("scenarios.zig");
const inspect_mod = @import("inspect.zig");

const process = std.process;
const InitMini = process.Init.Minimal;

const Scenario = scenarios_mod.Scenario;
const scenarios = scenarios_mod.scenarios;

// Compiler-internal scopes (.zcu, .sema, ...) log at debug level and would
// flood the child's stderr over a real compilation; warn keeps the ls_*
// warn/err lines visible while dropping that noise. The custom logFn tags
// lines logged while the failure seam is armed [FORCED-FAILURE], so the
// staged error is labeled as harness-injected on the line itself — a
// bracketed tag tooling can grep for, not an alarm event.
pub const std_options: std.Options = .{
    .log_level = .warn,
    .logFn = logFn,
};

fn logFn(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    if (!inspect_mod.updateFailureArmed()) {
        std.log.defaultLog(level, scope, format, args);
        return;
    }
    // Armed window: every line belongs to the staged failure, so the tag
    // travels with the line. Deliberately unlike std.log's shape.
    const level_txt: []const u8 = switch (level) {
        .err => "err",
        .warn => "wrn",
        .info => "inf",
        .debug => "dbg",
    };
    var msg_buf: [3072]u8 = undefined;
    const msg = std.mem.print(&msg_buf, format, args) catch "(message truncated)";

    const io = std.Options.debug_io;
    const prev = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(prev);

    var buffer: [4096]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    writer.print("[FORCED-FAILURE] {s}({s}): {s}\n", .{ level_txt, @tagName(scope), msg }) catch {};

    const stderr = io.lockStderr(&.{}, null) catch |err| switch (err) {
        error.Canceled => unreachable,
    };
    defer io.unlockStderr();
    stderr.file_writer.interface.writeAll(writer.buffered()) catch {};
}

const usage_text =
    \\usage: zigscient-integration [options]
    \\  --list                        print scenario names and exit
    \\  --filter <substr>              run only scenarios whose name contains <substr> (repeatable)
    \\  --keep                         keep scenario workspaces after success
    \\  --scenario <name> --workspace <dir> --transcript <path>
    \\  --zig-exe <path> --zig-lib <path> --global-cache <path>
    \\                                run one scenario in-process (child mode);
    \\                                the toolchain paths must be absolute
    \\
;

pub fn main(init: InitMini) anyerror!u8 {
    var rtctx: *zigscient.RuntimeContext = try .init(init);
    defer rtctx.deinit();

    const args = try init.args.toSlice(rtctx.arena);
    if (args.len > 0) compiler.crash_report.zig_argv0 = args[0];

    if (args.len > 1 and std.mem.eql(u8, args[1], "maker")) {
        try ls_kit.Maker.main(init);
        return 0;
    }

    const CliArgs = struct {
        list: bool = false,
        keep: bool = false,
        filters: std.ArrayList([]const u8) = .empty,
        scenario: ?[]const u8 = null,
        workspace: ?[]const u8 = null,
        transcript: ?[]const u8 = null,
        zig_exe: ?[]const u8 = null,
        zig_lib: ?[]const u8 = null,
        global_cache: ?[]const u8 = null,
    };
    var cli: CliArgs = .{};
    {
        var i: usize = 1;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (std.mem.eql(u8, arg, "--list")) {
                cli.list = true;
            } else if (std.mem.eql(u8, arg, "--keep")) {
                cli.keep = true;
            } else if (std.mem.eql(u8, arg, "--filter")) {
                const value = nextArg(args, &i) orelse {
                    std.debug.print("--filter requires a value\n{s}", .{usage_text});
                    return 2;
                };
                try cli.filters.append(rtctx.arena, value);
            } else if (std.mem.eql(u8, arg, "--scenario")) {
                cli.scenario = nextArg(args, &i) orelse {
                    std.debug.print("--scenario requires a value\n{s}", .{usage_text});
                    return 2;
                };
            } else if (std.mem.eql(u8, arg, "--workspace")) {
                cli.workspace = nextArg(args, &i) orelse {
                    std.debug.print("--workspace requires a value\n{s}", .{usage_text});
                    return 2;
                };
            } else if (std.mem.eql(u8, arg, "--transcript")) {
                cli.transcript = nextArg(args, &i) orelse {
                    std.debug.print("--transcript requires a value\n{s}", .{usage_text});
                    return 2;
                };
            } else if (std.mem.eql(u8, arg, "--zig-exe")) {
                cli.zig_exe = nextArg(args, &i) orelse {
                    std.debug.print("--zig-exe requires a value\n{s}", .{usage_text});
                    return 2;
                };
            } else if (std.mem.eql(u8, arg, "--zig-lib")) {
                cli.zig_lib = nextArg(args, &i) orelse {
                    std.debug.print("--zig-lib requires a value\n{s}", .{usage_text});
                    return 2;
                };
            } else if (std.mem.eql(u8, arg, "--global-cache")) {
                cli.global_cache = nextArg(args, &i) orelse {
                    std.debug.print("--global-cache requires a value\n{s}", .{usage_text});
                    return 2;
                };
            } else {
                std.debug.print("unknown argument: {s}\n{s}", .{ arg, usage_text });
                return 2;
            }
        }
    }

    if (cli.list) {
        for (scenarios) |scenario| {
            std.debug.print("{s}\n", .{scenario.name});
        }
        if (scenarios.len == 0) std.debug.print("(no scenarios registered)\n", .{});
        return 0;
    }

    if (cli.scenario) |name| {
        const workspace = cli.workspace orelse {
            std.debug.print("--scenario requires --workspace\n{s}", .{usage_text});
            return 2;
        };
        const transcript = cli.transcript orelse {
            std.debug.print("--scenario requires --transcript\n{s}", .{usage_text});
            return 2;
        };
        const zig_exe = cli.zig_exe orelse {
            std.debug.print("--scenario requires --zig-exe\n{s}", .{usage_text});
            return 2;
        };
        const zig_lib = cli.zig_lib orelse {
            std.debug.print("--scenario requires --zig-lib\n{s}", .{usage_text});
            return 2;
        };
        const global_cache = cli.global_cache orelse {
            std.debug.print("--scenario requires --global-cache\n{s}", .{usage_text});
            return 2;
        };
        return try runScenarioChild(rtctx, args[0], name, workspace, transcript, .{
            .zig_exe = zig_exe,
            .zig_lib = zig_lib,
            .global_cache = global_cache,
        });
    }

    var env_map = try init.environ.createMap(rtctx.arena);
    const tmp_base = env_map.get("TMPDIR") orelse "/tmp";

    var ran: usize = 0;
    var failed: usize = 0;
    for (scenarios) |scenario| {
        if (!matchesAnyFilter(scenario.name, cli.filters.items)) continue;
        ran += 1;
        orchestrateScenario(rtctx, args[0], scenario, tmp_base, cli.keep) catch |err| {
            std.debug.print("{s}: {s}\n", .{ scenario.name, @errorName(err) });
            failed += 1;
            continue;
        };
    }
    std.debug.print("{d} scenario(s) run, {d} failed\n", .{ ran, failed });
    return if (failed == 0) 0 else 1;
}

fn nextArg(args: []const []const u8, i: *usize) ?[]const u8 {
    i.* += 1;
    if (i.* >= args.len) return null;
    return args[i.*];
}

fn matchesAnyFilter(name: []const u8, filters: []const []const u8) bool {
    if (filters.len == 0) return true;
    for (filters) |filter| {
        if (std.mem.find(u8, name, filter) != null) return true;
    }
    return false;
}

// --- child mode ---

/// One scenario in this process: build the transport/client pair, hand the
/// scenario its Context, and record everything the server sent into the
/// transcript file — on every path, since a failed run's transcript is the
/// first thing to look at.
fn runScenarioChild(
    rtctx: *zigscient.RuntimeContext,
    argv0: []const u8,
    name: []const u8,
    workspace: []const u8,
    transcript: []const u8,
    toolchain: scenarios_mod.ToolchainPaths,
) anyerror!u8 {
    var found: ?Scenario = null;
    for (scenarios) |candidate| {
        if (std.mem.eql(u8, candidate.name, name)) {
            found = candidate;
            break;
        }
    }
    const scenario = found orelse {
        std.debug.print("unknown scenario: {s}\n", .{name});
        return 2;
    };

    const tp = try transport_mod.IntegrationTransport.init(rtctx.gpa);
    defer tp.deinit(rtctx.io);
    var client = client_mod.Client.init(tp, rtctx.io, rtctx.arena);
    defer client.deinit();

    var ctx: scenarios_mod.Context = .{
        .rtctx = rtctx,
        .argv0 = argv0,
        .workspace = workspace,
        .toolchain = toolchain,
        .transport = tp,
        .client = &client,
    };

    const run_result = scenario.run(&ctx);
    dumpTranscript(rtctx, transcript, tp) catch |err| {
        std.debug.print("transcript dump failed: {s}\n", .{@errorName(err)});
    };
    if (run_result) |_| {
        std.debug.print("{s}: ok\n", .{name});
        return 0;
    } else |err| {
        std.debug.print("{s}: {s}\n", .{ name, @errorName(err) });
        return 1;
    }
}

/// The transcript file records the server→client stream verbatim, one
/// JSON-RPC message per line. Called after the scenario returns; the loop
/// has stopped on every path (the scenario's teardown is unconditional), so
/// no writer can race the copy.
fn dumpTranscript(
    rtctx: *zigscient.RuntimeContext,
    path: []const u8,
    tp: *transport_mod.IntegrationTransport,
) !void {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(rtctx.gpa);
    for (tp.transcript.items) |entry| {
        try buf.appendSlice(rtctx.gpa, entry);
        try buf.append(rtctx.gpa, '\n');
    }
    const dir = try std.Io.Dir.openDirAbsolute(
        rtctx.io,
        std.fs.path.dirname(path) orelse ".",
        .{},
    );
    defer dir.close(rtctx.io);
    try std.Io.Dir.writeFile(dir, rtctx.io, .{
        .sub_path = std.fs.path.basename(path),
        .data = buf.items,
    });
}

// --- orchestrator ---

/// One scenario end to end: a fresh temp root, the fixture copied in, the
/// child re-exec, and the artifact policy — success deletes the workspace
/// and keeps the transcript; failure (or `--keep`) keeps everything and
/// prints the paths.
fn orchestrateScenario(
    rtctx: *zigscient.RuntimeContext,
    argv0: []const u8,
    scenario: Scenario,
    tmp_base: []const u8,
    keep: bool,
) !void {
    const io = rtctx.io;
    const alloc = rtctx.arena;

    const root = try makeTempRoot(io, alloc, tmp_base);
    std.debug.print("scenario {s}: artifacts in {s}\n", .{ scenario.name, root });

    const root_dir = try std.Io.Dir.openDirAbsolute(io, root, .{});
    defer root_dir.close(io);
    try root_dir.createDirPath(io, "workspace");
    const workspace = try std.fs.path.join(alloc, &.{ root, "workspace" });

    // The fixture source resolves against the orchestrator's cwd: the `Run`
    // step always executes from the build root.
    const cwd = try std.process.currentPathAlloc(io, alloc);
    const fixture_path = try std.fs.path.join(alloc, &.{
        cwd, "src", "zigscient", "test", "integration", "fixtures", scenario.fixture,
    });
    const fixture_dir = std.Io.Dir.openDirAbsolute(io, fixture_path, .{ .iterate = true }) catch |err| {
        std.debug.print("scenario {s}: cannot open fixture {s}: {s}\n", .{ scenario.name, fixture_path, @errorName(err) });
        return err;
    };
    defer fixture_dir.close(io);
    try copyTree(io, alloc, fixture_dir, root_dir, "workspace");

    const exe_path = if (std.fs.path.isAbsolute(argv0))
        argv0
    else
        try std.fs.path.resolveAlloc(alloc, &.{ cwd, argv0 });
    const transcript = try std.fs.path.join(alloc, &.{ root, "transcript.jsonl" });

    // The child's cwd is its workspace: in-process compilations resolve the
    // compile step's relative module paths against the server process's cwd,
    // and the production contract is that the server's cwd is the workspace
    // root. The toolchain paths therefore travel as absolute argv values,
    // resolved here against the build root.
    const toolchain: scenarios_mod.ToolchainPaths = .{
        .zig_exe = try std.fs.path.resolveAlloc(alloc, &.{ cwd, integration_options.zig_exe_path }),
        .zig_lib = try std.fs.path.resolveAlloc(alloc, &.{ cwd, integration_options.zig_lib_path }),
        .global_cache = try std.fs.path.resolveAlloc(alloc, &.{ cwd, integration_options.global_cache_path }),
    };

    var child = try process.spawn(io, .{
        .argv = &.{
            exe_path,               "--scenario",      scenario.name,
            "--workspace",          workspace,         "--transcript",
            transcript,             "--zig-exe",       toolchain.zig_exe,
            "--zig-lib",            toolchain.zig_lib, "--global-cache",
            toolchain.global_cache,
        },
        .cwd = .{ .path = workspace },
    });
    const term = try child.wait(io);

    const ok = switch (term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!ok) {
        std.debug.print("scenario {s}: child terminated ({s})\n", .{ scenario.name, @tagName(term) });
        std.debug.print("  kept workspace:  {s}\n  kept transcript: {s}\n", .{ workspace, transcript });
        return error.ScenarioFailed;
    }
    if (!keep) try root_dir.deleteTree(io, "workspace");
    std.debug.print("scenario {s}: ok (transcript: {s})\n", .{ scenario.name, transcript });
}

/// mkdtemp-style: a fresh directory under `$TMPDIR` (or `/tmp`), named from
/// the boot clock so concurrent runs cannot plausibly collide; the retry
/// covers the case that the name is taken anyway. Every run prints the path.
fn makeTempRoot(io: std.Io, alloc: std.mem.Allocator, tmp_base: []const u8) ![]const u8 {
    const stamp = std.Io.Timestamp.now(io, .boot).nanoseconds;
    const tmp_dir = try std.Io.Dir.openDirAbsolute(io, tmp_base, .{});
    defer tmp_dir.close(io);

    var attempt: u32 = 0;
    while (attempt < 64) : (attempt += 1) {
        const name = try std.fmt.allocPrint(alloc, "zigscient-integration-{d}-{d}", .{ stamp, attempt });
        tmp_dir.createDirPath(io, name) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        };
        return try std.fs.path.join(alloc, &.{ tmp_base, name });
    }
    return error.TmpRootUnavailable;
}

/// Recursive fixture copy. Only plain files and directories carry over —
/// the fixture is source-only by construction; anything else (symlink,
/// device) is skipped rather than followed.
fn copyTree(
    io: std.Io,
    alloc: std.mem.Allocator,
    src: std.Io.Dir,
    dst_root: std.Io.Dir,
    dst_rel: []const u8,
) !void {
    var it = src.iterate();
    while (try it.next(io)) |entry| {
        const dst_sub = try std.fs.path.join(alloc, &.{ dst_rel, entry.name });
        switch (entry.kind) {
            .directory => {
                try dst_root.createDirPath(io, dst_sub);
                const sub = try src.openDir(io, entry.name, .{ .iterate = true });
                defer sub.close(io);
                try copyTree(io, alloc, sub, dst_root, dst_sub);
            },
            .file => {
                const data = try std.Io.Dir.readFileAlloc(src, io, entry.name, alloc, .unlimited);
                try std.Io.Dir.writeFile(dst_root, io, .{ .sub_path = dst_sub, .data = data });
            },
            else => {},
        }
    }
}
