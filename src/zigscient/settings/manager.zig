//! Reads and resolves settings: loads `zls.json`, keeps the
//! per-source (frontend, initialize, configuration) settings in memory,
//! resolves and validates them, and reports what changed.

const std = @import("std");
const builtin = @import("builtin");

const zig_util = @import("zig_util.zig");
const Default = @import("Default.zig");
const logkv = @import("../util/logkv.zig");

const known_folders = @import("known-folders");
const tracy = @import("tracy");

const log = std.log.scoped(.ls_settings);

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

    pub fn loadValues(
        settman: *Manager,
        server: *Server,
        maybe_settings_path: ?[]const u8,
    ) error{ Canceled, OutOfMemory }!void {
        const tracy_zone = tracy.trace(@src());
        defer tracy_zone.end();

        var arena: std.heap.ArenaAllocator = .init(settman.allocator);
        defer arena.deinit();
        var settings: Default = .{};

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
                    const message = try payload.toMessage(settman.allocator) orelse break :blk;
                    defer settman.allocator.free(message);
                    jsonrpc.showMessage(server, .Error, "Failed to load settings:\n{s}", .{message});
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
                jsonrpc.showMessage(server, .Error, "Failed to resolve global cache directory.", .{});
                break :blk;
            };
            defer settman.allocator.free(cache_dir_path);

            settings.global_cache_path = try std.fs.path.join(arena.allocator(), &.{ cache_dir_path, "zig" });
        }

        try server.settings_manager.setSettingsFromDefault(.frontend, &settings);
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

/// Helper functions to manage a single setting.
pub const option = struct {
    fn free(comptime T: type, value: T, allocator: std.mem.Allocator) void {
        const val = switch (@typeInfo(T)) {
            .optional => if (value) |val| val else return,
            else => value,
        };
        switch (@typeInfo(@TypeOf(val))) {
            .pointer => switch (@TypeOf(val)) {
                []const []const u8 => {
                    for (val) |str| allocator.free(str);
                    allocator.free(val);
                },
                []const u8 => allocator.free(val),
                else => comptime unreachable,
            },
            .bool, .int, .float, .@"enum" => {},
            else => comptime unreachable,
        }
    }

    fn dupe(comptime T: type, value: T, allocator: std.mem.Allocator) error{OutOfMemory}!T {
        const val = switch (@typeInfo(T)) {
            .optional => if (value) |val| val else return null,
            else => value,
        };
        switch (@TypeOf(val)) {
            []const []const u8 => {
                const copy = try allocator.alloc([]const u8, val.len);
                @memset(copy, "");
                errdefer {
                    for (copy) |str| allocator.free(str);
                    allocator.free(copy);
                }
                for (copy, val) |*duped, original| duped.* = try allocator.dupe(u8, original);
                return copy;
            },
            []const u8 => return try allocator.dupe(u8, val),
            else => return val,
        }
    }

    fn eql(comptime T: type, a: T, b: T) bool {
        const a_val, const b_val = switch (@typeInfo(T)) {
            .optional => blk: {
                if (a == null and b == null) return true;
                if ((a == null) != (b == null)) return false;
                break :blk .{ a.?, b.? };
            },
            else => .{ a, b },
        };

        switch (@TypeOf(a_val)) {
            []const []const u8 => {
                if (a_val.len != b_val.len) return false;
                for (a_val, b_val) |a_elem, b_elem| if (!std.mem.eql(u8, a_elem, b_elem)) return false;
                return true;
            },
            []const u8 => return std.mem.eql(u8, a_val, b_val),
            else => return a_val == b_val,
        }
    }
};

pub const FileSettingInfo = struct {
    name: []const u8,
    kind: enum { file, directory },
    is_accessible: bool,
    /// For a directory setting: a file, sub path relative to it, that must
    /// exist for the value to be usable. E.g. the Zig library root is
    /// identified by std/std.zig as opposed to a parent directory that
    /// merely contains it; without the check, a wrong root fails late inside
    /// the maker.
    required_child: ?[]const u8 = null,
};

/// A list of settings that represent file system paths.
pub const file_system_settings: []const FileSettingInfo = &.{
    .{ .name = "zig_exe_path", .kind = .file, .is_accessible = true },
    .{ .name = "builtin_path", .kind = .file, .is_accessible = true },
    .{ .name = "zig_lib_path", .kind = .directory, .is_accessible = true, .required_child = "std/std.zig" },
    .{ .name = "global_cache_path", .kind = .directory, .is_accessible = false },
};

comptime {
    skip: for (std.meta.fieldNames(Default)) |field_name| {
        @setEvalBranchQuota(2_000);
        if (std.mem.find(u8, field_name, "path") == null) continue;

        for (file_system_settings) |file_setting| {
            if (std.mem.eql(u8, file_setting.name, field_name)) continue :skip;
        }

        @compileError(std.fmt.comptimePrint(
            \\setting '{s}' contains the word 'path'.
            \\Please add setting validation checks below if necessary.
            \\If not necessary, just add a check above to ignore this error.
            \\
        , .{field_name}));
    }
}

/// The same struct as `Default` but every field is optional.
pub const UnresolvedSettings = blk: {
    const struct_info: std.lang.Type.Struct = @typeInfo(Default).@"struct";
    var field_types: [struct_info.field_names.len]type = undefined;
    var field_attrs: [struct_info.field_names.len]std.lang.Type.Struct.FieldAttributes = undefined;
    for (&field_types, &field_attrs, struct_info.field_types) |*ty, *attr, field_type| {
        ty.* = if (@typeInfo(field_type) != .optional) ?field_type else field_type;
        attr.* = .{ .default_value_ptr = &@as(ty.*, null) };
    }
    break :blk @Struct(.auto, null, std.meta.fieldNames(Default), &field_types, &field_attrs);
};

/// A packed struct where every field name is copied from `Default` but the field type is `bool`.
pub const DidChange = @Struct(
    .@"bitpack",
    null,
    std.meta.fieldNames(Default),
    &@splat(bool),
    &@splat(.{ .default_value_ptr = &false }),
);

// TODO

const Result = union(enum) {
    success: struct {
        values: Default,
        arena: std.heap.ArenaAllocator.State,
        /// path of the settings file
        path: []const u8,
    },
    failure: struct {
        /// `null` indicates that the error has already been logged
        error_bundle: ?std.zig.ErrorBundle,

        pub fn toMessage(self: @This(), allocator: std.mem.Allocator) error{OutOfMemory}!?[]u8 {
            const error_bundle = self.error_bundle orelse return null;
            var aw: std.Io.Writer.Allocating = .init(allocator);
            defer aw.deinit();
            error_bundle.renderToWriter(.{}, &aw.writer) catch |err| switch (err) {
                error.WriteFailed => return error.OutOfMemory,
            };
            return try aw.toOwnedSlice();
        }
    },
    not_found,

    pub fn deinit(self: *Result, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .success => |*settings_with_path| {
                settings_with_path.arena.promote(allocator).deinit();
                allocator.free(settings_with_path.path);
            },
            .failure => |*payload| {
                if (payload.error_bundle) |*error_bundle| error_bundle.deinit(allocator);
            },
            .not_found => {},
        }
    }
};

fn loadFromFile(io: std.Io, allocator: std.mem.Allocator, file_path: []const u8) error{ Canceled, OutOfMemory }!Result {
    const file_buf = std.Io.Dir.cwd().readFileAlloc(io, file_path, allocator, .limited(16 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return .not_found,
        error.Canceled, error.OutOfMemory => |e| return e,
        else => {
            log.warn("failed to read settings file: {}", .{err});
            return .{ .failure = .{ .error_bundle = null } };
        },
    };
    defer allocator.free(file_buf);

    const parse_options: std.json.ParseOptions = .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    };
    var parse_diagnostics: std.json.Diagnostics = .{};

    var scanner: std.json.Scanner = .initCompleteInput(allocator, file_buf);
    defer scanner.deinit();
    scanner.enableDiagnostics(&parse_diagnostics);

    var arena_allocator: std.heap.ArenaAllocator = .init(allocator);
    errdefer arena_allocator.deinit();

    @setEvalBranchQuota(10000);
    const settings = std.json.parseFromTokenSourceLeaky(
        Default,
        arena_allocator.allocator(),
        &scanner,
        parse_options,
    ) catch |err| {
        var eb: std.zig.ErrorBundle.Wip = try .init(allocator);
        errdefer eb.deinit();

        const src_path = try eb.addString(file_path);
        const msg = try eb.addString(@errorName(err));

        const src_loc = try eb.addSourceLocation(.{
            .src_path = src_path,
            .line = @intCast(parse_diagnostics.getLine()),
            .column = @intCast(parse_diagnostics.getColumn()),
            .span_start = @intCast(parse_diagnostics.getByteOffset()),
            .span_main = @intCast(parse_diagnostics.getByteOffset()),
            .span_end = @intCast(parse_diagnostics.getByteOffset()),
        });
        try eb.addRootErrorMessage(.{
            .msg = msg,
            .src_loc = src_loc,
        });

        return .{ .failure = .{ .error_bundle = try eb.toOwnedBundle("") } };
    };

    return .{ .success = .{
        .values = settings,
        .arena = arena_allocator.state,
        .path = try allocator.dupe(u8, file_path),
    } };
}

pub fn loadFromSystem(io: std.Io, allocator: std.mem.Allocator, environ_map: *const std.process.Environ.Map) error{ Canceled, OutOfMemory }!Result {
    if (builtin.target.os.tag == .wasi) return .not_found;

    for (
        [_]known_folders.KnownFolder{ .local_configuration, .global_configuration },
    ) |folder| {
        const folder_path = try known_folders.getPath(io, allocator, environ_map, folder) orelse continue;
        defer allocator.free(folder_path);

        for ([_][]const u8{
            "zls",
            "",
        }) |sub| {
            const settings_file_path = try std.fs.path.join(allocator, &.{ folder_path, sub, "zls.json" });
            defer allocator.free(settings_file_path);

            const result = try loadFromFile(io, allocator, settings_file_path);
            switch (result) {
                .success, .failure => return result,
                .not_found => continue,
            }
        }
    }

    return .not_found;
}
const Server = @import("../server/Server.zig");
const jsonrpc = @import("../server/transport.zig");
const DocumentStore = @import("../documents/DocumentStore.zig");
const build_options = @import("build_options");
const build_system_support = @import("../build_system_support/protocol.zig");
const autofix = @import("../features/autofix.zig");
const BuildOnSaveSupport = build_system_support.BuildOnSaveSupport;

pub fn resolveSettings(server: *Server) error{ Canceled, OutOfMemory }!void {
    var result = try server.settings_manager.resolveSettings(server.allocator);
    defer result.deinit(server.allocator);

    for (result.messages) |msg| {
        jsonrpc.showMessage(server, .Error, "{s}", .{msg});
    }

    const new_zig_exe_path: bool = result.did_change.zig_exe_path;
    const new_zig_lib_path: bool = result.did_change.zig_lib_path;
    // const new_enable_build_on_save: bool = result.did_change.enable_build_on_save;
    // const new_build_on_save_args: bool = result.did_change.build_on_save_args;
    const new_force_autofix: bool = result.did_change.force_autofix;
    const disable_compilations_did_change: bool = result.did_change.disable_compilations;

    server.document_store.settings = Server.createResolvedSettings(server.settings_manager);

    // if (BuildOnSaveSupport.isSupportedComptime() and
    //     // If the client supports the `workspace/configuration` request, defer
    //     // build on save initialization until after we have received workspace
    //     // configuration from the server
    //     (!server.client_capabilities.supports_configuration or server.status == .initialized))
    // {
    //     const should_restart =
    //         new_zig_exe_path or
    //         new_zig_lib_path or
    //         new_build_runner_path or
    //         new_enable_build_on_save or
    //         new_build_on_save_args;

    //     for (server.workspaces.values()) |workspace| {
    //         try workspace.refreshBuildOnSave(.{
    //             .server = server,
    //             .restart = should_restart,
    //         });
    //     }
    // }

    if (server.status == .initialized and DocumentStore.supports_build_system) {
        if (new_zig_exe_path or new_zig_lib_path) {
            // Snapshot under the store mutex: `wait_group` workers can insert
            // into `build_files` (build-file loads) while this loop runs.
            var build_file_uris = try server.document_store.snapshotBuildFileUris(server.allocator);
            defer build_file_uris.deinit(server.allocator);
            for (build_file_uris.items) |build_file_uri| {
                server.document_store.invalidateBuildFile(build_file_uri, .other);
            }
            // for (server.workspaces.values()) |wrkspc| {
            //     wrkspc.configuration.reload(server, wrkspc) catch |err| {
            //         std.log.err("Failed to reload configuration for workspace {q} : {t}", .{ wrkspc.uri, err });
            //     };
            // }
        }
        if (disable_compilations_did_change) {
            for (server.workspaces.values()) |wrkspc| {
                const bld_doc_uri = wrkspc.buildFileUri() orelse continue;
                const bld_doc = server.document_store.getBuildFile(bld_doc_uri) orelse continue;
                try bld_doc.triggerRedoCompilation(&server.document_store);
            }
        }
    }

    if (server.status == .initialized and
        (new_zig_exe_path or new_zig_lib_path) and
        server.client_capabilities.supports_publish_diagnostics)
    {
        // Snapshot under the store mutex: `wait_group` workers can insert into
        // `handles` (lazy loads) while diagnostics are regenerated below.
        var handles_snapshot = try server.document_store.snapshotHandles(server.allocator);
        defer handles_snapshot.deinit(server.allocator);
        for (handles_snapshot.items) |handle| {
            if (!handle.isLspSynced()) continue;
            server.generateDiagnostics(handle);
        }
    }

    // <---------------------------------------------------------->
    //  don't modify settings after here, only show messages
    // <---------------------------------------------------------->

    check: {
        if (!std.process.can_spawn) break :check;
        if (server.status != .initialized) break :check;

        // TODO there should a way to suppress this message
        if (server.settings_manager.zig_info == null) {
            jsonrpc.showMessage(server, .Warning, "The `zig` executable could not be found.", .{});
        } else if (server.settings_manager.zig_lib_dir == null) {
            jsonrpc.showMessage(server, .Warning, "The Zig standard library directory could not be resolved.", .{});
        }
    }

    check: {
        if (server.status != .initialized) break :check;

        switch (server.settings_manager.bss_check) {
            .pending, .success => break :check,
            .failure_self_exe_path_null => {
                jsonrpc.showMessage(
                    server,
                    .Warning,
                    "Zigscient: build system: could not determine the path to the server executable; build-system support is unavailable.",
                    .{},
                );
            },
            .failure_unsupported_zig_version => {
                const zig_version = server.settings_manager.zig_info.?.version;

                jsonrpc.showMessage(
                    server,
                    .Warning,
                    "Zigscient: build system: unsupported Zig version `{f}`. Minimum supported Zig version is {q}.",
                    .{ zig_version, build_options.minimum_runtime_zig_version_string },
                );
            },
            .failure_unsupported_config_format => {
                const zig_version = server.settings_manager.zig_info.?.version;

                jsonrpc.showMessage(
                    server,
                    .Warning,
                    "Zigscient: build system: Zig `{f}` writes build configurations in a format this Zigscient cannot read (built against Zig `{f}`); build-system support is unavailable. Check for a newer Zigscient version.",
                    .{ zig_version, builtin.zig_version },
                );
            },
        }
    }

    if (server.settings_manager.settings.enable_build_on_save orelse false) {
        if (!BuildOnSaveSupport.isSupportedComptime()) {
            // This message is not very helpful but it relatively uncommon to happen anyway.
            log.info("'enable_build_on_save' is ignored because build-on-save is not supported by this build of the server", .{});
        } else if (server.status == .initialized and (server.settings_manager.settings.zig_exe_path == null or server.settings_manager.zig_lib_dir == null)) {
            log.warn("'enable_build_on_save' is ignored because Zig could not be found", .{});
        } else if (server.status == .initialized and !server.client_capabilities.supports_publish_diagnostics) {
            log.warn("'enable_build_on_save' is ignored because it is not supported by {s}", .{server.client_capabilities.client_name orelse "your editor"});
        } else if (server.status == .initialized and server.settings_manager.bss_check != .success) {
            log.warn("'enable_build_on_save' is ignored because the Build System check failed", .{});
        } else if (server.status == .initialized and server.settings_manager.zig_info != null) {
            switch (BuildOnSaveSupport.isSupportedRuntime(server.settings_manager.zig_info.?.version)) {
                .supported => {},
                .invalid_linux_kernel_version => |*utsname_release| log.warn("build-on-save cannot run in watch mode because the Linux version '{s}' could not be parsed", .{std.mem.sliceTo(utsname_release, 0)}),
                .unsupported_linux_kernel_version => |kernel_version| log.warn("build-on-save cannot run in watch mode because it is not supported by Linux '{f}' (requires at least {f})", .{ kernel_version, BuildOnSaveSupport.minimum_linux_version }),
                .unsupported_zig_version => log.warn("build-on-save cannot run in watch mode because it is not supported on {t} with Zig {f} (requires ≥ {f})", .{ builtin.os.tag, server.settings_manager.zig_info.?.version, BuildOnSaveSupport.minimum_zig_version }),
                .unsupported_os => log.warn("build-on-save cannot run in watch mode because it is not supported on {t}", .{builtin.os.tag}),
            }
        }
    }

    if (new_force_autofix) {
        switch (autofix.workaround(server.featureContext(server.allocator))) {
            .none => {},
            .unavailable => {
                log.warn("`force_autofix` is ignored because it is not supported by {s}", .{server.client_capabilities.client_name orelse "your editor"});
            },
            .on_save, .will_save_wait_until => |workaround| {
                log.info("autofix workaround enabled: '{t}'", .{workaround});
            },
        }
    }
}
