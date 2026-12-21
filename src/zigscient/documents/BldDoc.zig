//! A build.zig document: its build-system configuration and the lazily-created Compilation.

pub const FlatUri = []const u8;

/// FlatUri path to a `build.zig`
flat_uri: FlatUri,
/// Explicitly specified path to builtin.zig
builtin_uri: ?FlatUri = null,
/// options loaded from a zls.build.json
options: ?std.json.Parsed(BuildOptions) = null,
build: Build = .{},
configuration: Configuration = .{},
/// Dedupe latch for external-change notifications (see
/// `DocumentStore.noteExternalBuildFileChange`): set when the client has been
/// told a build input changed on disk, cleared when a configuration reload
/// succeeds — one notification per staleness episode. Touched from the loop
/// thread (set) and from `wait_group` workers (clear); atomic and lock-free
/// on purpose: the notifier must never wait on `configuration.mutex`, which a
/// worker holds for the whole reload.
external_change_notified: std.atomic.Value(bool) = .init(false),

pub const Configuration = struct {
    mutex: std.Io.Mutex = .init,
    loader_state: LoaderState = .ready,
    version: u32 = 0,
    config: ?std.json.Parsed(BuildSystemConfig) = null,
    cfg_file_path: ?[]const u8 = null,
    roots: Roots = .init,

    pub fn release(cfg: *Configuration, io: std.Io) void {
        cfg.mutex.unlock(io);
    }
};

pub const Roots = struct {
    /// The compile step's index within map.keys()
    index: u32 = 0,
    /// Whether the compile step was explicitly selected with $ls root_id
    explicitly_selected: bool = false,
    maker_run_state: enum {
        pending,
        success,
        failure,
    } = .pending,
    info_file_path: ?[]const u8 = null,
    map: std.array_hash_map.Auto(u32, BldDoc.CompileStep),

    pub const init: Roots = .{ .map = .empty };

    pub fn deinit(roots: *Roots, allocator: std.mem.Allocator) void {
        var map = roots.map;
        for (map.values()) |*value| {
            allocator.free(value.name);
            if (value.args) |args| {
                for (args) |arg| allocator.free(arg);
                allocator.free(args);
            }
            for (value.mods.items) |item| {
                allocator.free(item.name);
                allocator.free(item.path);
            }
            value.mods.deinit(allocator);
        }
        map.deinit(allocator);
        if (roots.info_file_path) |ifp| allocator.free(ifp);
    }
};

pub const CompileStep = struct {
    name: []const u8,
    args: ?[]const []const u8 = null,
    mods: std.ArrayList(NamePathPair) = .empty,
    kind: std.Build.Configuration.Step.Compile.Kind,

    pub const NamePathPair = struct {
        name: []const u8,
        path: []const u8,
    };
};

/// Identifies one `Compilation` incarnation for a `Build` slot. A slot survives
/// a redo; its compilation does not. IDs are allocated from a process-wide
/// monotonic counter and are never reused, so a cache entry tagged with an old
/// ID can never be mistaken for a result of the current compilation.
pub const CompilationId = struct {
    raw: u64,

    pub const zero: CompilationId = .{ .raw = 0 };

    var next_raw: std.atomic.Value(u64) = .init(1);

    pub fn next() CompilationId {
        return .{ .raw = next_raw.fetchAdd(1, .monotonic) };
    }

    pub fn eql(a: CompilationId, b: CompilationId) bool {
        return a.raw == b.raw;
    }
};

pub const Build = struct {
    mutex: std.Io.Mutex = .init,
    arena_instance: std.heap.ArenaAllocator = undefined,
    state: ?*CompilationState = null,
    compilation: ?*Compilation = null,
    /// Generation of `compilation`. Advanced before every new compilation and
    /// when the current one is destroyed.
    compilation_id: CompilationId = .zero,
    args: []const []const u8 = undefined,
    has_completed_once: bool = false,

    /// Returns the attached compilation only when it belongs to the slot's
    /// current generation. A redo advances `compilation_id` before the old
    /// compilation is replaced, so a stale attachment is a miss.
    pub fn currentCompilation(self: *const Build) ?*Compilation {
        const comp = self.compilation orelse return null;
        const id = comp.lsp_compilation_id orelse return null;
        if (!id.eql(self.compilation_id)) return null;
        return comp;
    }
};

const LoaderState = enum {
    ready,
    running,
    running_but_result_already_outdated,
};

pub fn getConfiguration(self: *BldDoc, io: std.Io) *Configuration {
    self.configuration.mutex.lockUncancelable(io);
    return &self.configuration;
}

/// Returns true if the build configuration was loaded; collects the URIs of the
/// packages from the configuration into `package_uris`.
///
/// Usage example:
/// ```zig
/// const package_uris: std.ArrayList(FlatUri) = .empty;
/// defer {
///     for (package_uris.items) |uri| allocator.free(uri);
///     package_uris.deinit(allocator);
/// }
/// const success = try build_file.collectBuildConfigPackageUris(io, allocator, &package_uris);
/// ```
pub fn collectBuildConfigPackageUris(
    self: *BldDoc,
    io: std.Io,
    allocator: std.mem.Allocator,
    package_uris: *std.ArrayList(FlatUri),
) error{OutOfMemory}!bool {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    const cfg = self.getConfiguration(io);
    defer cfg.release(io);
    const build_config = cfg.config orelse return false;

    try package_uris.ensureUnusedCapacity(allocator, build_config.value.modules.len);
    for (build_config.value.modules) |module| {
        package_uris.appendAssumeCapacity(try uri_util.fromPath(allocator, module.path));
    }
    return true;
}

/// Spawns the integrated Maker to extract compile step info for the selected root.
/// Logs and swallows errors; the workspace reads `roots.maker_run_state` for the outcome.
pub fn triggerMakerRun(self: *BldDoc, ds: *DocumentStore) std.Io.Cancelable!void {
    self.runMaker(ds) catch |err| switch (err) {
        error.Canceled => |e| return e,
        error.RootId0TestStepNotExplicitlySelected => {
            log.warn("skipped extracting compile step info for {q}: compile step index 0 is a test and not explicitly selected with '// $ls root_id 0'", .{self.flat_uri});
        },
        else => |e| {
            log.err("failed to extract full compile steps info for {q}: {t}", .{ self.flat_uri, e });
            // This path publishes no diagnostics, so without a message the
            // failure would only reach the log.
            ds.showMessageToClient(
                .Warning,
                "Zigscient: build system: could not extract compile steps for {s} ({t}). See the log for details.",
                .{ self.flat_uri, e },
            );
        },
    };
}

/// Spawns the integrated Maker (`self_file_path maker build`) and refreshes the
/// compile-step `args` and `mods` of the selected root from its output.
pub fn runMaker(build_file: *BldDoc, ds: *DocumentStore) !void {
    if (!std.process.can_spawn) return;
    if (ds.settings.bss_check != .success) return;

    const io = ds.io;
    const self_file_path = ds.settings.self_file_path orelse return;

    const config = build_file.getConfiguration(io);
    defer config.release(io);

    if (config.roots.maker_run_state != .pending) return;
    errdefer config.roots.maker_run_state = .failure;

    const map = config.roots.map;
    if (!(config.roots.index < map.count())) return error.RequestedRootIndexOOB;
    const step_index = map.keys()[config.roots.index];
    if (config.roots.index == 0 and
        map.values()[config.roots.index].kind.isTest() and
        !config.roots.explicitly_selected)
        return error.RootId0TestStepNotExplicitlySelected;

    assert(ds.settings.zig_exe_path != null);
    assert(ds.settings.global_cache_dir != null);
    assert(ds.settings.zig_lib_dir != null);

    var arena_state = std.heap.ArenaAllocator.init(ds.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const build_file_path = try uri_util.toFsPath(arena, build_file.flat_uri);
    const cwd = std.fs.path.dirname(build_file_path).?;
    var args: std.ArrayList([]const u8) = .empty;

    try args.appendSlice(arena, &.{
        self_file_path,
        "maker",
        "build",
        try arena.print("--zig-lib={s}", .{ds.settings.zig_lib_dir.?.path.?}),
        try arena.print("--zig={s}", .{ds.settings.zig_exe_path.?}),
        try arena.print("--global-cache={s}", .{ds.settings.global_cache_dir.?.path.?}),
        try arena.print("--seed=0x{x}", .{@import("compiler").randInt(io, u32)}),
        "--zigscient",
        try arena.print("{s}{}", .{ ls_kit.Maker.step_index_arg_prefix, step_index }),
    });

    var guard = ds.progress.start(.maker_progress, build_file.flat_uri);
    // Ending the progress token is this defer's single responsibility: every
    // exit after `start` ends it exactly once. The status defaults to
    // failure, so only the normal-exit marker below ends it as a success.
    defer guard.end();

    const maker_run_result = blk: {
        const tracy_zone2 = tracy.trace(@src());
        defer tracy_zone2.end();
        break :blk try std.process.run(
            arena,
            io,
            .{
                .argv = args.items,
                .cwd = .{ .path = cwd },
                .reserve_amount = 1024 * 1024,
            },
        );
    };

    const is_ok = switch (maker_run_result.term) {
        .exited => |exit_code| exit_code == 0,
        else => false,
    };

    if (!is_ok) {
        const joined = try std.mem.join(arena, " ", args.items);

        log.err(
            "failed to compile {q} from {q}\nDIR: {s}\nCMD: {s}\nERR:\n{s}",
            .{ map.values()[config.roots.index].name, build_file.flat_uri, cwd, joined, maker_run_result.stderr },
        );

        return error.RunFailed;
    }

    const parse_options: std.json.ParseOptions = .{
        // We ignore unknown fields so people can roll
        // their own build runners in libraries with
        // the only requirement being general adherence
        // to the BuildSystemConfig type
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    };
    const json = std.json.parseFromSlice(
        ls_kit.Maker.CompileStepsInfo,
        arena,
        maker_run_result.stdout[if (std.mem.findLast(u8, maker_run_result.stdout, ls_kit.Maker.custom_json_data_prefix ++ "{")) |cjdi| cjdi + ls_kit.Maker.custom_json_data_prefix.len else 0..],
        parse_options,
    ) catch {
        log.err("unexpected Maker output:\n{s}", .{maker_run_result.stdout});
        return error.InvalidBuildConfig;
    };
    defer json.deinit();

    for (json.value.compile_steps_info) |csi| {
        const cs = config.roots.map.getPtr(@backingInt(csi.index)) orelse {
            log.debug("runMaker: received data for an inactive compile step index: {d}", .{@backingInt(csi.index)});
            continue;
        };

        if (cs.args) |prev_args| {
            for (prev_args) |prev_arg| ds.allocator.free(prev_arg);
            ds.allocator.free(prev_args);
        }
        var new_args: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (new_args.items) |new_arg| ds.allocator.free(new_arg);
            new_args.deinit(ds.allocator);
        }
        for (csi.args) |new_arg| try new_args.append(ds.allocator, try ds.allocator.dupe(u8, new_arg));
        cs.args = try new_args.toOwnedSlice(ds.allocator);

        for (cs.mods.items) |mod| {
            ds.allocator.free(mod.name);
            ds.allocator.free(mod.path);
        }
        cs.mods.items.len = 0;

        for (csi.mods) |mod| {
            try cs.mods.append(ds.allocator, .{ .name = try ds.allocator.dupe(u8, mod.name), .path = try ds.allocator.dupe(u8, mod.path) });
        }
    }

    // Everything fallible is done — the maker ran and the config parsed — so
    // a normal exit from here is a success end; any earlier error return
    // leaves the guard at its default failure.
    guard.status = .success;

    config.roots.maker_run_state = .success;

    for (ds.workspaces.values()) |wrkspc_item| {
        if (std.mem.eql(u8, build_file.flat_uri, wrkspc_item.buildFileUri() orelse continue)) {
            ds.wait_group.async(ds.io, BldDoc.triggerRedoCompilation, .{ build_file, ds });
            break;
        }
    }
}

pub fn triggerRedoCompilation(self: *BldDoc, ds: *DocumentStore) std.Io.Cancelable!void {
    self.redoCompilation(ds) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.OutOfMemory => @panic("OOM"),
    };
}

fn redoCompilation(self: *BldDoc, ds: *DocumentStore) error{ Canceled, OutOfMemory }!void {
    self.destroyCompilation(ds, !ds.settings.disable_compilations);
    if (ds.settings.disable_compilations) return;
    try self.initCompilation(ds);
}

fn destroyCompilation(self: *BldDoc, ds: *DocumentStore, do_retain_capacity: bool) void {
    self.build.mutex.lockUncancelable(ds.io);
    defer self.build.mutex.unlock(ds.io);
    self.build.compilation_id = CompilationId.next();
    if (self.build.compilation) |comp| {
        log.info("destroying the compilation for {q}", .{self.flat_uri});
        comp.destroy();
    }
    if (self.build.state) |state| {
        ds.diagnostics_collection.clearErrorBundle(state.diag_tag);
        state.deinit(ds.allocator);
        self.build.state = null;
    }
    self.build.compilation = null;
    _ = self.build.arena_instance.reset(if (do_retain_capacity) .retain_capacity else .free_all);
    self.build.has_completed_once = false;
}

fn initCompilation(self: *BldDoc, ds: *DocumentStore) error{ Canceled, OutOfMemory }!void {
    if (ds.settings.bss_check != .success) return;

    const cfg = self.getConfiguration(ds.io);
    defer cfg.release(ds.io);

    const roots_count = cfg.roots.map.count();
    if (roots_count == 0 or !(cfg.roots.index < roots_count)) return;
    const cs = cfg.roots.map.values()[cfg.roots.index];

    var cleanup: bool = false;
    defer if (cleanup) {
        self.destroyCompilation(ds, false);
        log.err("failed to create a compilation for {s}", .{self.flat_uri});
    };

    const arena = self.build.arena_instance.allocator();
    var args_dups: std.ArrayList([]const u8) = .empty;
    const proj_path = pp: {
        const fs_path = uri_util.toFsPath(arena, self.flat_uri) catch return;
        const proj_path = std.fs.path.dirname(fs_path).?;
        break :pp proj_path;
    };

    const args = cs.args orelse return;
    for (args) |arg| {
        if (std.mem.startsWith(u8, arg, "--listen")) continue;
        try args_dups.append(arena, try arena.dupe(u8, arg));
    }
    try args_dups.appendSlice(arena, &.{
        "-fincremental",
        "-fno-emit-bin",
        "-fno-emit-asm",
        "-fno-emit-llvm-ir",
        "-fno-emit-llvm-bc",
        "-fno-emit-cabir",
        "-fno-emit-h",
        "-fno-emit-docs",
        "-fno-emit-implib",
        "-fno-llvm",
    });
    self.build.args = try args_dups.toOwnedSlice(arena);

    logkv.info(log, "compilation_creating", .{ .uri = self.flat_uri });
    logkv.debug(log, "compilation_args", .{ .uri = self.flat_uri, .args = self.build.args });

    self.build.state = try arena.create(CompilationState);
    const cs_ptr = self.build.state.?;
    cs_ptr.* = .{};
    cs_ptr.*.project_root_path = proj_path;
    try cs_ptr.initIo();

    var hasher: std.hash.Wyhash = .init(@intFromPtr(cs_ptr));
    hasher.update(proj_path);
    std.hash.autoHash(&hasher, cs_ptr);
    cs_ptr.*.diag_tag = @fromBackingInt(@intCast(@as(u32, @truncate(hasher.final()))));

    const gpa = switch (build_options.io_mode) {
        .threaded => compiler.globals.root_gpa,
        .evented => cs_ptr.io_impl.?.allocator(),
    };

    const cmd = self.build.args[1];
    const arg_mode: compiler.ArgMode =
        if (std.mem.eql(u8, cmd, "build-exe")) .{ .build = .Exe } //
        else if (std.mem.eql(u8, cmd, "build-lib")) .{ .build = .Lib } //
        else if (std.mem.eql(u8, cmd, "build-obj")) .{ .build = .Obj } //
        else {
            log.err("initCompilation: unknown cmd: {s}", .{cmd});
            return;
        };
    const compilation_id = CompilationId.next();
    self.build.compilation_id = compilation_id;
    buildOutputType(
        gpa,
        arena,
        cs_ptr.*.io,
        self.build.args,
        arg_mode,
        ds.settings.environ_map,
        self.build.state.?,
        ds,
        &self.build,
        compilation_id,
    ) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => |e| return e,
        else => cleanup = true,
    };

    if (hooks_mod.enabled) {
        if (!cleanup) {
            if (ds.test_hooks.compilation_attached) |event| event.set(ds.io);
        }
    }
}

pub fn deinit(self: *BldDoc, allocator: std.mem.Allocator) void {
    allocator.free(self.flat_uri);
    if (self.configuration.config) |cfg| cfg.deinit();
    if (self.builtin_uri) |builtin_uri| allocator.free(builtin_uri);
    if (self.options) |opts| opts.deinit();

    if (self.build.compilation) |comp| {
        comp.destroy();
        if (self.build.state) |state| {
            state.deinit(allocator);
            self.build.state = null;
        }
    }
    self.build.arena_instance.deinit();

    if (self.configuration.cfg_file_path) |cfp| allocator.free(cfp);
    self.configuration.roots.deinit(allocator);
}

const BldDoc = @This();

const build_options = @import("build_options");
const hooks_mod = @import("../hooks.zig");
const ls_kit = @import("ls-kit");
const std = @import("std");
const assert = std.safety.assert;
const uri_util = @import("../util/uri.zig");
const logkv = @import("../util/logkv.zig");
const BuildOptions = @import("BuildOptions.zig");
const BuildSystemConfig = @import("../build_system_support/protocol.zig").BuildSystemConfig;
const DocumentStore = @import("DocumentStore.zig");
const tracy = @import("tracy");

const log = std.log.scoped(.ls_build_doc);

/// Compiler and Compilation declarations
pub const compiler = @import("compiler");
pub const Compilation = compiler.Compilation;
const CompilationState = compiler.CompilationState;
const buildOutputType = compiler.buildOutputType;
