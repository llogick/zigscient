//! LSP Server Main
//! Setup std_options, logging, Allocator and IO

const builtin = @import("builtin");
const native_os = builtin.os.tag;

const build_options = @import("build_options");
const compiler = @import("compiler");

const ls_kit = @import("ls-kit");
const cli = ls_kit.cli;
const lsp = ls_kit.lsp;
const Logger = ls_kit.Logger;

const std = @import("std");
const mem = std.mem;
const process = std.process;
const fatal = process.fatal;
const InitMini = process.Init.Minimal;
const EnvMap = process.Environ.Map;
const Allocator = mem.Allocator;
const SafeAllocator = std.heap.SafeAllocator;
const ArenaAllocator = std.heap.ArenaAllocator;

pub const std_options: std.Options = .{
    // Always set this to debug to make std.log call into our handler,
    // then observe the runtime `level` value in the `logger`
    .log_level = .debug,
    .logFn = logFn,
};

var logger: Logger = .{};
fn logFn(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    Logger.log(&logger, level, scope, format, args);
}

const log = std.log.scoped(.ls_start);

pub const RuntimeContext = struct {
    gpa_name: []const u8,
    root_gpa: Allocator,
    gpa: Allocator,

    arena_instance: ArenaAllocator,
    arena: Allocator,

    io_impl: compiler.IoImpl,
    io: std.Io,

    const safe_allocator = struct {
        var instance: SafeAllocator = .init(std.heap.page_allocator, .{
            .stack_trace_frames = build_options.mem_leak_frames,
        });
        const do_use = build_options.debug_gpa or
            (native_os != .wasi and !builtin.link_libc and switch (builtin.mode) {
                .debug, .safe => true,
                .fast, .small => false,
            });
    };

    pub fn init(mini_init: InitMini) anyerror!*@This() {
        // Allocator selection based on build mode and platform:
        // - safe allocator in debug/safe modes for memory-leak detection
        // - WASM allocator on WASI
        // - libc allocator when linking libc
        // - SMP allocator otherwise, for best performance
        const gpa_name, //
        const root_gpa =
            if (safe_allocator.do_use) .{
                "safe",
                safe_allocator.instance.allocator(),
            } else if (native_os == .wasi) .{
                "wasm",
                std.heap.wasm_allocator,
            } else if (builtin.link_libc) .{
                "libc",
                std.heap.c_allocator,
            } else .{
                "smp",
                std.heap.smp_allocator,
            };

        compiler.globals.init = mini_init;
        compiler.globals.root_gpa = root_gpa;

        var io_impl: compiler.IoImpl = switch (build_options.io_mode) {
            .threaded => .init(root_gpa, .{
                .stack_size = compiler.thread_stack_size,

                .argv0 = .init(mini_init.args),
                .environ = mini_init.environ,
            }),
            .evented => try .init(root_gpa, .{
                .argv0 = .init(mini_init.args),
                .environ = mini_init.environ,

                .backing_allocator_needs_mutex = false,
            }),
        };
        errdefer io_impl.deinit();

        switch (build_options.io_mode) {
            .threaded => {
                // Known floor for async concurrency. `getCpuCount` can be 1 (or
                // fail), and `async_limit = cpu - 1` would then make every
                // `Group.async` feature task run inline on the loop. The reader
                // lane uses `Io.concurrent` (`concurrent_limit`), which is left
                // `.unlimited`, so it does not depend on this floor.
                const cpu_count = std.Thread.getCpuCount() catch 12;
                io_impl.setAsyncLimit(.limited(@max(cpu_count, 12)));
            },
            .evented => {}, // Io.Evented has no setAsyncLimit.
        }

        const gpa = switch (build_options.io_mode) {
            .threaded => root_gpa,
            .evented => io_impl.allocator(),
        };

        var arena_instance = std.heap.ArenaAllocator.init(gpa);
        errdefer arena_instance.deinit();
        const arena = arena_instance.allocator();

        var rtctx = try arena.create(@This());

        rtctx.gpa_name = gpa_name;
        rtctx.root_gpa = root_gpa;
        rtctx.gpa = gpa;

        rtctx.arena_instance = arena_instance;
        rtctx.arena = rtctx.arena_instance.allocator();

        rtctx.io_impl = io_impl;
        rtctx.io = rtctx.io_impl.io();

        return rtctx;
    }

    pub fn deinit(rtctx: *@This()) void {
        rtctx.io_impl.deinit();
        rtctx.arena_instance.deinit();
        if (safe_allocator.do_use) {
            _ = safe_allocator.instance.deinit();
        }
    }
};

pub fn main(init: InitMini) anyerror!u8 {
    var rtctx: *RuntimeContext = try .init(init);
    defer rtctx.deinit();

    var env_map = init.environ.createMap(rtctx.arena) catch |err| fatal("failed to parse environment: {t}", .{err});

    const args = try init.args.toSlice(rtctx.arena);
    if (args.len > 0) compiler.crash_report.zig_argv0 = args[0];
    if (args.len > 1) {
        if (mem.eql(u8, args[1], "maker")) {
            try ls_kit.Maker.main(init);
            return 0;
        }
        if (mem.eql(u8, args[1], "mzc")) {
            return try runCompiler(rtctx, init, args, &env_map);
        }
    }

    const cli_opts: cli.Options = try .parseArgs(rtctx.io, rtctx.arena, &env_map, init.args);

    const read_buffer = try rtctx.arena.alloc(u8, 1024 * 4);
    var stdio: lsp.Transport.Stdio = .init(read_buffer, .stdin(), .stdout());
    var thread_safe_stdio: lsp.ThreadSafeTransport(.{
        .thread_safe_read = false,
        .thread_safe_write = true,
    }) = .init(&stdio.transport);
    const jsonio: *lsp.Transport = &thread_safe_stdio.transport;

    logger.lsp_transport = if (cli_opts.disable_logging_to_jsonio) null else jsonio;
    logger.dump_to_stderr = cli_opts.enable_logging_to_stderr;
    logger.level = cli_opts.log_level orelse logger.level;
    defer {
        logger.lsp_transport = null;
        logger.dump_to_stderr = true;
    }

    const self_file_path = sp: {
        if (std.fs.path.isAbsolute(cli_opts.argv0)) break :sp cli_opts.argv0;
        const cur_path = std.process.currentPathAlloc(rtctx.io, rtctx.arena) catch break :sp null;
        break :sp std.fs.path.resolve(rtctx.arena, &.{ cur_path, cli_opts.argv0 }) catch null;
    };

    // "Hello" + "o/": the last `o` doubles as the waver's head.
    log.info("Hello/", .{});
    log.info("", .{});
    log.info("Zigscient {s} ({t}) [gpa: {s}, io: {t}] @", .{
        build_options.version_string,
        builtin.mode,
        rtctx.gpa_name,
        build_options.io_mode,
    });
    log.info("{q}", .{cli_opts.argv0});
    log.info("", .{});

    var settman: ls_kit.settings.Manager = try .init(rtctx.io, rtctx.gpa, &env_map, self_file_path);
    defer settman.deinit();

    const server: *ls_kit.Server = try .create(.{
        .io = rtctx.io,
        .allocator = rtctx.gpa,
        .transport = jsonio,
        .settings_manager = &settman,
    });
    defer server.destroy();

    try ls_kit.server_settings.loadFrontendSettings(server, cli_opts.settings_file_path);
    try ls_kit.server_settings.resolveAndApply(server);

    // The reader lane is mandatory (D16): no reader == no server. A lane-start
    // failure is reported here as a fatal instead of being served in a degraded
    // mode; the client can restart the server.
    server.loop() catch |err| switch (err) {
        error.ConcurrencyUnavailable => fatal(
            "reader lane could not start ({t}): the server does not serve without the reader lane; restart to retry",
            .{err},
        ),
        else => |e| return e,
    };

    return switch (server.status) {
        .exiting_success => 0,
        .exiting_failure => 1,
        else => fatal("unexpected server.status {t}", .{server.status}),
    };
}

/// Runs the Zig compiler with the given arguments.
/// Kept separate from `main` so the LSP server startup path stays focused.
fn runCompiler(
    rtctx: *RuntimeContext,
    init: InitMini,
    args: []const [:0]const u8,
    environ_map: *EnvMap,
) anyerror!u8 {
    if (args.len <= 2) {
        if (build_options.dev != .full) {
            log.info(
                \\
                \\This is a minimal build, '{t}', of the _Modified_ Zig Compiler internals,
                \\only `mzc build-* -fno-emit-bin` commands available.
            , .{build_options.dev});
        } else {
            log.warn("This is a _Modified_ Zig Compiler", .{});
            log.info("{s}", .{compiler.usage});
        }
        fatal("expected command argument", .{});
    }

    const compiler_args = try ls_kit.compiler_args.stripDispatchMarker(rtctx.arena, args);

    var compiler_io_impl: compiler.IoImpl = switch (build_options.io_mode) {
        .threaded => .init(rtctx.root_gpa, .{
            .stack_size = compiler.thread_stack_size,

            .argv0 = .init(init.args),
            .environ = init.environ,
        }),
        .evented => try .init(rtctx.root_gpa, .{
            .argv0 = .init(init.args),
            .environ = init.environ,

            .backing_allocator_needs_mutex = false,
        }),
    };
    defer compiler_io_impl.deinit();
    compiler.globals.io_impl_ptr = &compiler_io_impl;
    const compiler_io = compiler_io_impl.io();

    if (compiler.tracy.enable_allocation) {
        var tracy_allocator: compiler.tracy.Allocator = .{ .parent_allocator = rtctx.gpa };
        try compiler.mainArgs(tracy_allocator.interface(), rtctx.arena, compiler_io, compiler_args, environ_map);
        return 0;
    }

    if (native_os == .wasi) {
        compiler.preopens = try .init(rtctx.arena);
    }

    try compiler.mainArgs(rtctx.gpa, rtctx.arena, compiler_io, compiler_args, environ_map);
    return 0;
}
