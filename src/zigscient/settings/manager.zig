//! Reads and resolves settings: loads `zls.json`, keeps the
//! per-source (frontend, initialize, configuration) settings in memory,
//! resolves and validates them, and reports what changed.

const std = @import("std");
const builtin = @import("builtin");

const zig_util = @import("zig_util.zig");
const Default = @import("Default.zig");
const helpers = @import("helpers.zig");
const logkv = @import("../util/logkv.zig");

const known_folders = @import("known-folders");
const tracy = @import("tracy");

const log = std.log.scoped(.ls_settings);

// Pure parse/merge/load helpers live in helpers.zig; aliased here so the
// resolution code below keeps its original names.
const UnresolvedSettings = helpers.UnresolvedSettings;
const DidChange = helpers.DidChange;
const option = helpers.option;
const file_system_settings = helpers.file_system_settings;
const loadFromFile = helpers.loadFromFile;
const loadFromSystem = helpers.loadFromSystem;

pub const Manager = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    environ_map: *std.process.Environ.Map,
    settings: Default,
    self_file_path: ?[]const u8,
    zig_info: ?struct {
        /// Same as `Manager.settings.zig_exe_path.?`
        path: []const u8,
        version: std.SemanticVersion,
        env: zig_util.ZigEnv,
    },
    zig_lib_dir: ?std.Build.Cache.Directory,
    global_cache_dir: ?std.Build.Cache.Directory,
    wasi_preopens: switch (builtin.os.tag) {
        .wasi => std.process.Preopens,
        else => void,
    },
    /// Build System Support check
    bss_check: BssCheckState,
    impl: struct {
        is_dirty: bool,
        settings: std.EnumArray(Tag, UnresolvedSettings),
        /// Every changed setting will increase the amount of memory
        /// allocated by the arena. This is unlikely to cause high memory
        /// consumption since the user is probably not going set settings
        /// often in one session.
        arena: std.heap.ArenaAllocator.State,
    },

    pub const BssCheckState = enum {
        success,
        failure_unsupported_zig_version,
        /// The runtime zig's `std.Build.Configuration` serialization layout
        /// differs from the vendored one; config cache files it writes cannot
        /// be read by this build.
        failure_unsupported_config_format,
        failure_self_exe_path_null,
        pending,
    };

    pub fn init(
        io: std.Io,
        allocator: std.mem.Allocator,
        environ_map: *std.process.Environ.Map,
        self_file_path: ?[]const u8,
    ) error{ OutOfMemory, Unexpected }!Manager {
        var arena_allocator: std.heap.ArenaAllocator = .init(allocator);
        errdefer arena_allocator.deinit();
        return .{
            .io = io,
            .allocator = allocator,
            .environ_map = environ_map,
            .self_file_path = self_file_path,
            .zig_info = null,
            .zig_lib_dir = null,
            .global_cache_dir = null,
            .bss_check = .pending,
            .wasi_preopens = switch (builtin.os.tag) {
                .wasi => try std.process.Preopens.init(arena_allocator.allocator()),
                else => {},
            },
            .settings = .{},
            .impl = .{
                .is_dirty = true,
                .settings = .initFill(.{}),
                .arena = arena_allocator.state,
            },
        };
    }

    pub fn deinit(manager: *Manager) void {
        const io = manager.io;
        const allocator = manager.allocator;
        if (builtin.os.tag != .wasi) {
            if (manager.zig_lib_dir) |*zig_lib_dir| zig_lib_dir.handle.close(io);
            if (manager.global_cache_dir) |*global_cache_dir| global_cache_dir.handle.close(io);
        }
        manager.impl.arena.promote(allocator).deinit();
        manager.* = undefined;
    }

    /// Defines independent settings providers. Ordered in increasing priority.
    pub const Tag = enum {
        /// Settings provided when the server has been created (`main.zig`).
        frontend,
        /// `initializationOptions` during `initialize`
        lsp_initialization,
        /// `workspace/didChangeConfiguration` or `workspace/configuration`
        lsp_configuration,
    };

    /// Owned, pre-formatted load-failure messages for the caller to show;
    /// allocated from the `result_allocator` passed to `loadValues`, so
    /// `deinit` must be called with that same allocator. A bad settings file
    /// never fails the load itself — its message lands here and defaults
    /// stand in.
    pub const LoadValuesResult = struct {
        messages: [][]const u8,

        pub fn deinit(result: *LoadValuesResult, allocator: std.mem.Allocator) void {
            for (result.messages) |msg| allocator.free(msg);
            allocator.free(result.messages);
            result.* = undefined;
        }
    };

    pub fn loadValues(
        settman: *Manager,
        result_allocator: std.mem.Allocator,
        maybe_settings_path: ?[]const u8,
    ) error{ Canceled, OutOfMemory }!LoadValuesResult {
        const tracy_zone = tracy.trace(@src());
        defer tracy_zone.end();

        var arena: std.heap.ArenaAllocator = .init(settman.allocator);
        defer arena.deinit();
        var settings: Default = .{};
        var messages: std.ArrayList([]const u8) = .empty;

        blk: {
            var result = if (maybe_settings_path) |settings_file_path|
                try loadFromFile(settman.io, settman.allocator, settings_file_path)
            else
                try loadFromSystem(settman.io, settman.allocator, settman.environ_map);
            defer result.deinit(settman.allocator);

            switch (result) {
                .success => |*ok| {
                    logkv.info(log, "loaded", .{ .path = ok.path });
                    settings = ok.values;
                    arena.state = ok.arena;
                    ok.arena = .{};
                },
                .failure => |payload| {
                    const message = try payload.toMessage(result_allocator) orelse break :blk;
                    defer result_allocator.free(message);
                    const formatted = try result_allocator.print("Failed to load settings:\n{s}", .{message});
                    try messages.append(result_allocator, formatted);
                },
                .not_found => {},
            }
        }

        if (settings.global_cache_path == null) blk: {
            if (builtin.target.os.tag == .wasi) {
                // will default to `/cache`
                break :blk;
            }

            const cache_dir_path = try known_folders.getPath(settman.io, settman.allocator, settman.environ_map, .cache) orelse {
                try messages.append(result_allocator, try result_allocator.print("Failed to resolve global cache directory.", .{}));
                break :blk;
            };
            defer settman.allocator.free(cache_dir_path);

            settings.global_cache_path = try std.fs.path.join(arena.allocator(), &.{ cache_dir_path, "zig" });
        }

        try settman.setSettingsFromDefault(.frontend, &settings);
        return .{ .messages = try messages.toOwnedSlice(result_allocator) };
    }

    /// Does not resolve or validate settings until `resolveSettings` has been called.
    pub fn setSettings(
        manager: *Manager,
        tag: Tag,
        settings: *const UnresolvedSettings,
    ) error{OutOfMemory}!void {
        // A redundant configuration round must be free: identical settings do
        // not grow the arena, do not mark the manager dirty, and therefore do not
        // re-resolve anything (`resolveSettings` is the only caller of the `zig`
        // probes, see below).
        //
        // The `zig_info` exception keeps a failed resolution retryable: if zig
        // could not be found, an identical configuration nudge is the only thing
        // that would try again, so it must not be swallowed here.
        if (manager.zig_info != null and unresolvedSettingsEql(manager.impl.settings.getPtrConst(tag), settings)) return;

        var arena_allocator: std.heap.ArenaAllocator = manager.impl.arena.promote(manager.allocator);
        defer manager.impl.arena = arena_allocator.state;

        var duped: UnresolvedSettings = .{};
        inline for (comptime std.meta.fieldNames(UnresolvedSettings), comptime std.meta.fieldTypes(UnresolvedSettings)) |field_name, field_type| {
            @field(duped, field_name) = try option.dupe(field_type, @field(settings, field_name), arena_allocator.allocator());
        }
        manager.impl.settings.set(tag, duped);
        manager.impl.is_dirty = true;
    }

    /// Whether two `UnresolvedSettings` request the same values, field by field.
    fn unresolvedSettingsEql(a: *const UnresolvedSettings, b: *const UnresolvedSettings) bool {
        inline for (comptime std.meta.fieldNames(UnresolvedSettings), comptime std.meta.fieldTypes(UnresolvedSettings)) |field_name, field_type| {
            if (!option.eql(field_type, @field(a, field_name), @field(b, field_name))) return false;
        }
        return true;
    }

    /// Does not resolve or validate settings until `resolveSettings` has been called.
    pub fn setSettingsFromDefault(
        manager: *Manager,
        tag: Tag,
        settings: *const Default,
    ) error{OutOfMemory}!void {
        var cfg: UnresolvedSettings = .{};
        inline for (comptime std.meta.fieldNames(Default)) |field_name| {
            @field(cfg, field_name) = @field(settings, field_name);
        }
        try manager.setSettings(tag, &cfg);
    }

    pub const ResolveSettingsResult = struct {
        did_change: DidChange,
        messages: [][]const u8,

        pub fn deinit(result: *ResolveSettingsResult, allocator: std.mem.Allocator) void {
            for (result.messages) |msg| allocator.free(msg);
            allocator.free(result.messages);
            result.* = undefined;
        }
    };

    pub fn resolveSettings(
        manager: *Manager,
        result_allocator: std.mem.Allocator,
    ) error{ Canceled, OutOfMemory }!ResolveSettingsResult {
        if (!manager.impl.is_dirty) {
            return .{
                .did_change = .{},
                .messages = &.{},
            };
        }

        var arena_allocator: std.heap.ArenaAllocator = manager.impl.arena.promote(manager.allocator);
        const arena = arena_allocator.allocator();
        defer manager.impl.arena = arena_allocator.state;

        const io = manager.io;

        var settings: Default = .{
            .zig_lib_path = if (builtin.os.tag == .wasi) "/lib" else null,
            .global_cache_path = if (builtin.os.tag == .wasi) "/cache" else null,
        };
        // Tags apply in increasing priority; the last tag setting a field wins.
        // A field left `null` here was filled by derivation or gap-filling
        // below, not provided by any source, and logs as derived.
        const field_count = comptime @typeInfo(UnresolvedSettings).@"struct".field_names.len;
        comptime std.safety.assert(field_count == @typeInfo(Default).@"struct".field_names.len);
        var winning_sources: [field_count]?Tag = undefined;
        for (&winning_sources) |*source| source.* = null;
        // `EnumArray.values` is ordered by tag declaration; pairing the tags
        // with the values keeps attribution correct even if `Tag` ever gains
        // explicit, non-contiguous backing values.
        const tag_names = @typeInfo(Tag).@"enum".field_names;
        const source_tags: [tag_names.len]Tag = comptime blk: {
            var tags: [tag_names.len]Tag = undefined;
            for (tag_names, 0..) |tag_name, i| {
                tags[i] = @field(Tag, tag_name);
            }
            break :blk tags;
        };
        for (source_tags, manager.impl.settings.values) |source_tag, unresolved_settings| {
            inline for (comptime std.meta.fieldNames(UnresolvedSettings), 0..) |field_name, field_index| {
                if (@field(unresolved_settings, field_name)) |new_value| {
                    @field(settings, field_name) = new_value;
                    winning_sources[field_index] = source_tag;
                }
            }
        }

        var messages: std.ArrayList([]const u8) = .empty;
        defer {
            for (messages.items) |msg| result_allocator.free(msg);
            messages.deinit(result_allocator);
        }

        try validateSettings(io, result_allocator, &settings, &manager.settings, &messages);

        if (settings.zig_exe_path == null) blk: {
            if (!std.process.can_spawn) break :blk;
            const zig_exe_path = try zig_util.findZig(io, manager.allocator, manager.environ_map) orelse break :blk;
            defer manager.allocator.free(zig_exe_path);
            settings.zig_exe_path = try arena.dupe(u8, zig_exe_path);
        }

        // `zig env` and `zig build-exe --show-builtin` are subprocesses, and
        // `--show-builtin` also rewrites `default_builtin_source.zig` in the
        // global cache. Both are only needed when the zig executable changed (or
        // was never resolved); reusing the previous resolution keeps a genuine
        // change to an unrelated setting from paying for them.
        const zig_unchanged = if (manager.zig_info) |zig_info|
            if (settings.zig_exe_path) |exe_path| std.mem.eql(u8, zig_info.path, exe_path) else false
        else
            false;

        if (zig_unchanged) {
            // Values from the configuration still win: only fill the gaps.
            // `zig_lib_path` is deliberately not gap-filled: re-deriving it
            // from the cached `zig_info` below costs no subprocess, and
            // filling the gap here would make unsetting the setting a no-op —
            // the previously resolved value would stick until restart.
            if (settings.global_cache_path == null) settings.global_cache_path = manager.settings.global_cache_path;
            if (settings.builtin_path == null) settings.builtin_path = manager.settings.builtin_path;
        }

        if (settings.zig_exe_path) |exe_path| unresolved_zig: {
            if (!std.process.can_spawn) break :unresolved_zig;
            if (zig_unchanged) break :unresolved_zig; // already probed

            const zig_env = try zig_util.getZigEnv(io, manager.allocator, arena, exe_path) orelse break :unresolved_zig;

            const zig_version = std.SemanticVersion.parse(zig_env.version) catch |err| {
                log.err("zig env returned an invalid semantic version: {}", .{err});
                break :unresolved_zig;
            };

            manager.zig_info = .{
                .path = exe_path,
                .version = zig_version,
                .env = zig_env,
            };
        }

        if (settings.zig_lib_path == null) blk: {
            if (!std.process.can_spawn) break :blk;
            const zig_info = manager.zig_info orelse break :blk;
            const zig_lib_dir = zig_info.env.lib_dir orelse break :blk;

            if (std.fs.path.isAbsolute(zig_lib_dir)) {
                settings.zig_lib_path = try arena.dupe(u8, zig_lib_dir);
            } else {
                const cwd = std.process.currentPathAlloc(io, manager.allocator) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => |e| {
                        log.err("failed to resolve current working directory: {}", .{e});
                        break :blk;
                    },
                };
                defer manager.allocator.free(cwd);
                settings.zig_lib_path = try std.fs.path.join(arena, &.{ cwd, zig_lib_dir });
            }
        }

        for (
            [_]*?[]const u8{ &settings.zig_lib_path, &settings.global_cache_path },
            [_]*?std.Build.Cache.Directory{ &manager.zig_lib_dir, &manager.global_cache_dir },
            [_]enum { open, create }{ .open, .create },
            [_][]const u8{ "zig library", "global cache" },
        ) |opt_path, result_dir, action, name| {
            const path = opt_path.* orelse {
                // No usable path: the resolved directory goes null with it, so
                // consumers gate out instead of reading a stale directory.
                swapResolvedDirectory(result_dir, null, io);
                continue;
            };
            // An unchanged path keeps its handle: reopening would churn the fd
            // for nothing, and a transient reopen failure would otherwise drop
            // a perfectly good directory.
            if (result_dir.*) |current| {
                if (current.path != null and std.mem.eql(u8, current.path.?, path)) continue;
            }
            if (builtin.target.os.tag == .wasi) {
                // TODO The path could be a subdirectory of a preopen directory
                const resource = manager.wasi_preopens.get(path) orelse {
                    log.warn("failed to resolve '{s}' WASI preopen", .{path});
                    opt_path.* = null;
                    swapResolvedDirectory(result_dir, null, io);
                    continue;
                };
                switch (resource) {
                    .dir => |dir| {
                        swapResolvedDirectory(result_dir, .{ .handle = dir, .path = path }, io);
                        continue;
                    },
                    .file => {
                        log.err("failed to resolve {s} directory '{s}': {}", .{ name, path, std.Io.File.OpenError.NotDir });
                        opt_path.* = null;
                        swapResolvedDirectory(result_dir, null, io);
                        continue;
                    },
                }
            } else {
                const dir = switch (action) {
                    .open => std.Io.Dir.cwd().openDir(io, path, .{}),
                    .create => std.Io.Dir.cwd().createDirPathOpen(io, path, .{}),
                } catch |err| switch (err) {
                    error.Canceled => return error.Canceled,
                    else => {
                        log.err("failed to {t} {s} directory '{s}': {}", .{ action, name, path, err });
                        opt_path.* = null;
                        swapResolvedDirectory(result_dir, null, io);
                        continue;
                    },
                };
                swapResolvedDirectory(result_dir, .{ .handle = dir, .path = path }, io);
                continue;
            }
            comptime unreachable;
        }

        bss_check: {
            if (!std.process.can_spawn or builtin.is_test) break :bss_check;
            const zig_info = manager.zig_info orelse break :bss_check;
            if (manager.self_file_path == null) {
                manager.bss_check = .failure_self_exe_path_null;
                break :bss_check;
            }
            if (!@import("../build_system_support/version_support.zig").isBuildSystemSupported(zig_info.version)) {
                manager.bss_check = .failure_unsupported_zig_version;
                break :bss_check;
            }
            // The runtime zig writes the configuration cache with its own
            // std; this build reads it with the vendored one. The fingerprint
            // probe measures the two layouts; equal means the cache is safe
            // to read across. Without a resolvable std directory or a global
            // cache directory there is nowhere to stage the probe, so the
            // semver verdict stands (fail open).
            const global_cache_dir = manager.global_cache_dir orelse break :bss_check;
            const zig_lib_dir = zig_info.env.lib_dir orelse break :bss_check;
            manager.bss_check = switch (try @import("../build_system_support/config_format_check.zig").check(
                io,
                arena,
                .{
                    .zig_exe_path = zig_info.path,
                    .zig_lib_dir = zig_lib_dir,
                    .zig_version = zig_info.version,
                    .global_cache_dir = global_cache_dir,
                },
            )) {
                .match, .unverified => .success,
                .mismatch => .failure_unsupported_config_format,
            };
        }

        if (settings.builtin_path == null) blk: {
            if (!std.process.can_spawn) break :blk;
            const zig_info = manager.zig_info orelse break :blk;
            const global_cache_dir = manager.global_cache_dir orelse break :blk;

            const argv = [_][]const u8{
                zig_info.path,
                "build-exe",
                "--show-builtin",
            };

            const run_result = std.process.run(
                manager.allocator,
                io,
                .{
                    .argv = &argv,
                    .reserve_amount = 16 * 1024 * 1024,
                },
            ) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => {
                    const args = std.mem.join(manager.allocator, " ", &argv) catch break :blk;
                    log.err("failed to run command '{s}': {}", .{ args, err });
                    break :blk;
                },
            };
            defer manager.allocator.free(run_result.stdout);
            defer manager.allocator.free(run_result.stderr);

            global_cache_dir.handle.writeFile(io, .{
                .sub_path = "default_builtin_source.zig",
                .data = run_result.stdout,
            }) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => {
                    log.err("failed to write file '{f}default_builtin_source.zig': {}", .{ global_cache_dir, err });
                    break :blk;
                },
            };

            settings.builtin_path = try global_cache_dir.join(arena, &.{"default_builtin_source.zig"});
        }

        var did_change: DidChange = .{};

        inline for (
            comptime std.meta.fieldNames(Default),
            comptime std.meta.fieldTypes(Default),
            0..,
        ) |field_name, field_type, field_index| {
            const old_value = &@field(manager.settings, field_name);
            const new_value = @field(settings, field_name);

            const is_eql = option.eql(field_type, old_value.*, new_value);
            @field(did_change, field_name) = !is_eql;

            if (!is_eql) {
                // Every change logs its full transition: the old value is the
                // previously resolved value, the declared default on a field's
                // first change.
                const source = if (winning_sources[field_index]) |tag| switch (tag) {
                    .frontend => "file",
                    .lsp_initialization => "init",
                    .lsp_configuration => "workspace",
                } else "derived";
                logkv.info(log, "changed", .{
                    .source = source,
                    .field = field_name,
                    .old = old_value.*,
                    .new = new_value,
                });
                old_value.* = try option.dupe(field_type, new_value, arena_allocator.allocator());
            }
        }

        manager.impl.is_dirty = false;
        return .{
            .did_change = did_change,
            .messages = try messages.toOwnedSlice(result_allocator),
        };
    }

    fn validateSettings(
        io: std.Io,
        allocator: std.mem.Allocator,
        settings: *Default,
        previous: *const Default,
        messages: *std.ArrayList([]const u8),
    ) error{ Canceled, OutOfMemory }!void {
        if (builtin.os.tag == .wasi) return;

        var values: [file_system_settings.len]*?[]const u8 = undefined;
        var prev_values: [file_system_settings.len]*const ?[]const u8 = undefined;
        inline for (file_system_settings, &values, &prev_values) |file_setting, *value, *prev_value| {
            value.* = &@field(settings, file_setting.name);
            prev_value.* = &@field(previous, file_setting.name);
        }

        for (file_system_settings, &values, &prev_values) |file_setting, value, prev_value| {
            const is_ok = if (value.*) |path| ok: {
                // Convert `""` to `null`
                if (path.len == 0) {
                    // Thank you Visual Studio Trash Code
                    value.* = null;
                    break :ok true;
                }

                if (!std.fs.path.isAbsolute(path)) {
                    try messages.ensureUnusedCapacity(allocator, 1);
                    messages.appendAssumeCapacity(try allocator.print(
                        "setting '{s}': expected absolute path but got '{s}'",
                        .{ file_setting.name, path },
                    ));
                    break :ok false;
                }

                switch (file_setting.kind) {
                    .file => {
                        const file = std.Io.Dir.openFileAbsolute(io, path, .{}) catch |err| switch (err) {
                            error.Canceled => return error.Canceled,
                            else => {
                                if (file_setting.is_accessible) {
                                    try messages.ensureUnusedCapacity(allocator, 1);
                                    messages.appendAssumeCapacity(try allocator.print(
                                        "setting '{s}': invalid file path '{s}': {}",
                                        .{ file_setting.name, path, err },
                                    ));
                                    break :ok false;
                                }
                                break :ok true;
                            },
                        };
                        defer file.close(io);

                        const stat = file.stat(io) catch |err| switch (err) {
                            error.Canceled => return error.Canceled,
                            else => {
                                try messages.ensureUnusedCapacity(allocator, 1);
                                messages.appendAssumeCapacity(try allocator.print(
                                    "setting '{s}': failed to access '{s}': {}",
                                    .{ file_setting.name, path, err },
                                ));
                                break :ok true;
                            },
                        };
                        switch (stat.kind) {
                            .directory => {
                                try messages.ensureUnusedCapacity(allocator, 1);
                                messages.appendAssumeCapacity(try allocator.print(
                                    "setting '{s}': expected file path but '{s}' is a directory",
                                    .{ file_setting.name, path },
                                ));
                                break :ok false;
                            },
                            .file => {},
                            // are there file kinds that should warn?
                            // what about symlinks?
                            else => {},
                        }
                        break :ok true;
                    },
                    .directory => {
                        var dir = std.Io.Dir.openDirAbsolute(io, path, .{}) catch |err| switch (err) {
                            error.Canceled => return error.Canceled,
                            else => {
                                if (file_setting.is_accessible) {
                                    try messages.ensureUnusedCapacity(allocator, 1);
                                    messages.appendAssumeCapacity(try allocator.print(
                                        "setting '{s}': invalid directory path '{s}': {}",
                                        .{ file_setting.name, path, err },
                                    ));
                                    break :ok false;
                                }
                                break :ok true;
                            },
                        };
                        defer dir.close(io);
                        const stat = dir.stat(io) catch |err| switch (err) {
                            error.Canceled => return error.Canceled,
                            else => {
                                log.err("failed to get stat of '{s}': {}", .{ path, err });
                                break :ok true;
                            },
                        };
                        switch (stat.kind) {
                            .file => {
                                try messages.ensureUnusedCapacity(allocator, 1);
                                messages.appendAssumeCapacity(try allocator.print(
                                    "setting '{s}': expected directory path but '{s}' is a file",
                                    .{ file_setting.name, path },
                                ));
                                break :ok false;
                            },
                            .directory => {},
                            // are there file kinds that should warn?
                            // what about symlinks?
                            else => {},
                        }
                        if (file_setting.required_child) |subpath| {
                            dir.access(io, subpath, .{}) catch |err| switch (err) {
                                error.Canceled => return error.Canceled,
                                else => {
                                    try messages.ensureUnusedCapacity(allocator, 1);
                                    messages.appendAssumeCapacity(try allocator.print(
                                        "setting '{s}': '{s}' is not a Zig library root: missing '{s}'",
                                        .{ file_setting.name, path, subpath },
                                    ));
                                    break :ok false;
                                },
                            };
                        }
                        break :ok true;
                    },
                }
            } else true;

            if (!is_ok) {
                // A rejected value falls back to the previously resolved one:
                // it passed validation before and its resolved directory is
                // still installed, so the server keeps working while the
                // message tells the client the setting is wrong. With no
                // previous value the path stays null, leaving the gap-fills
                // (zig env, PATH search) to re-derive it.
                value.* = prev_value.*;
            }
        }
    }
};

/// Installs `new` (or null) as the resolved directory, closing the previous
/// handle when this build owns it. Every `resolveSettings` path is a
/// serialized dispatch that drains in-flight workers first, and the store's
/// copy is only swapped after resolution returns, so no reader can still hold
/// the old handle. On WASI the handles belong to preopens and are never
/// closed here.
fn swapResolvedDirectory(
    result_dir: *?std.Build.Cache.Directory,
    new: ?std.Build.Cache.Directory,
    io: std.Io,
) void {
    if (result_dir.*) |old| {
        if (builtin.target.os.tag != .wasi) old.handle.close(io);
    }
    result_dir.* = new;
}
