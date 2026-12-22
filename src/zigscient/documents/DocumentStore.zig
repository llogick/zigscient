//! A thread-safe container for all document related state like zig source files including `build.zig`.

const std = @import("std");
const assert = std.safety.assert;
const builtin = @import("builtin");
const ls_kit = @import("ls-kit");
const URI = @import("../util/uri.zig");
const request_ids = @import("../util/request_ids.zig");
const offsets = @import("../util/offsets.zig");
const logkv = @import("../util/logkv.zig");
const hooks_mod = @import("../hooks.zig");
const log = std.log.scoped(.ls_doc_store);
const lsp = @import("lsp");
const Ast = std.zig.Ast;
const extd_zccs = @import("extended-zccs");
const BuildAssociatedConfig = @import("BuildOptions.zig");
const BuildSystemConfig = @import("../build_system_support/protocol.zig").BuildSystemConfig;
const tracy = @import("tracy");
const DocumentScope = @import("../analysis/DocumentScope.zig");
const DiagnosticsCollection = @import("DiagnosticsCollection.zig");
const WorkspaceStore = @import("../server/WorkspaceStore.zig");
pub const Handle = @import("ZigDoc.zig");
pub const BldDoc = @import("BldDoc.zig");
/// window/workDoneProgress Notification Data
const ProgressNotification = struct {
    /// Prefix with "s2c-wdp-" (see Server.handleResponse). A suffix of "-{count}" will be added to it
    id: []const u8,
    title: []const u8,
};

const DocumentStore = @This();

io: std.Io,
allocator: std.mem.Allocator,
workspaces: *WorkspaceStore,
/// the DocumentStore assumes that `settings` is not modified while calling one of its functions.
settings: ResolvedSettings,
mutex: std.Io.Mutex = .init,
/// Tasks that run concurrently with blocking handlers: lazy handle/build-file
/// loads (`triggerGetOrLoad*`) and build invalidation/redo. The loop does **not**
/// await this group before a blocking message, so everything these tasks touch
/// must be lock-protected: `handles`/`build_files` (store mutex), the per-`BldDoc`
/// mutexes, and `DiagnosticsCollection`. Handles removed from `handles` are
/// retired into `retired_handles`, never freed while a task can still hold them.
wait_group: if (supports_build_system) std.Io.Group else void = if (supports_build_system) .init else {},
/// Maker runs, spawned from `ZigDoc.handleRootIdComment`. The loop *does* await
/// this group before every blocking message, so a maker run delays typing.
maker_run_group: if (supports_build_system) std.Io.Group else void = if (supports_build_system) .init else {},
handles: std.array_hash_map.String(*Handle) = .empty,
/// Handles removed from `handles` that may still be referenced by an in-flight
/// `wait_group` task. They are freed in `deinit`; see `refreshDocumentFromFileSystem`.
retired_handles: std.ArrayList(*Handle) = .empty,
/// In-flight lazy loads, keyed by uri. `getOrLoadHandle` claims a load or joins
/// an existing one; the loader publishes the handle and removes this entry
/// under the store mutex. Keys and cells are owned by the store.
loads: std.hash_map.String(*InFlightLoad) = .empty,
/// Test-only observation hooks; call sites check `hooks_mod.enabled`
/// before reading any of these.
test_hooks: TestHooks = .{},
build_files: if (supports_build_system) std.array_hash_map.String(*BldDoc) else void = if (supports_build_system) .empty else {},
diagnostics_collection: *DiagnosticsCollection,
transport: ?*lsp.Transport = null,
/// Non-null when the store belongs to a server: the server sets the pointee once
/// it has handled `shutdown`, after which nothing may be announced to the client
/// any more (see `Server.clientWritesClosed`). Null in standalone uses (tests),
/// which never close their writes.
write_gate: ?*const std.atomic.Value(bool) = null,
lsp_capabilities: struct {
    supports_work_done_progress: bool = false,
    supports_semantic_tokens_refresh: bool = false,
    supports_inlay_hints_refresh: bool = false,
} = .{},
progress_notifications: [@typeInfo(ProgressNotificationIndex).@"enum".field_names.len]ProgressNotification = .{
    .{
        .id = request_ids.progress_prefix ++ "config",
        .title = "Retrieving Configuration",
    },
    .{
        .id = request_ids.progress_prefix ++ "maker",
        .title = "Preparing Build",
    },
    .{
        .id = request_ids.progress_prefix ++ "compilations",
        .title = "Updating Compilation",
    },
},
// Keep in sync with the `progress_notifications` field
const ProgressNotificationIndex = enum {
    config_progress,
    maker_progress,
    compilation_progress,
};

pub const Uri = []const u8;

pub const supports_build_system = std.process.can_spawn;

/// Why a build file's configuration reload was requested. A config-load
/// failure pops a window for every trigger except `.did_save`: on a save the
/// user is actively looking at the file and the published diagnostics are the
/// right channel, while an ambient trigger (first load, settings change) has
/// no such guarantee and must surface the failure directly.
pub const ConfigReloadTrigger = enum { did_save, other };

/// A lazy load that one thread owns and other callers may wait on.
const InFlightLoad = struct {
    event: std.Io.Event = .unset,
    /// Number of threads waiting on `event`. Guarded by the store mutex.
    waiters: usize = 0,
    /// Set by the loader when the entry leaves `loads`, under the store mutex.
    /// The loader or the last waiter frees the cell.
    done: bool = false,
};

/// Comptime-gated test observation hooks for document and build-file loads.
pub const TestHooks = if (hooks_mod.enabled) struct {
    /// Successful non-synced parses performed by `createAndStoreDocument`.
    parse_count: std.atomic.Value(usize) = .init(0),
    /// Set when a load owner has claimed its in-flight entry and is about to
    /// wait on `load_gate`.
    load_started: ?*std.Io.Event = null,
    /// When set, the load owner waits on this event before reading the file
    /// and then clears the hook, so a later retry/load is not gated. A test
    /// holds it to keep a load in flight while another caller joins.
    load_gate: ?*std.Io.Event = null,
    /// Set when another caller joins an existing in-flight load.
    waiter_joined: ?*std.Io.Event = null,
    /// Set after `getOrLoadBuildFile` constructed a new `BldDoc` outside the
    /// store lock and before inserting it.
    build_constructed: ?*std.Io.Event = null,
    /// When set, a constructing loader clears this hook, signals
    /// `build_constructed`, and waits on the event before inserting, so a test
    /// can let a second loader insert first.
    build_construct_gate: ?*std.Io.Event = null,
    /// Count of `invalidateBuildFileWorker` entries.
    config_worker_starts: std.atomic.Value(usize) = .init(0),
    /// When true, `invalidateBuildFileWorker` records its start and returns
    /// before loading a configuration.
    config_worker_stop: bool = false,
    /// Set when `initCompilation` has fully attached a compilation to the
    /// build slot: compilation, compilation_id, and state are all published.
    /// Lets a test wait for the slot instead of racing the async attach.
    compilation_attached: ?*std.Io.Event = null,
} else struct {};

// TODO this shouldn't be a thing -- just take a pointer to the Server's settings
pub const ResolvedSettings = struct {
    self_file_path: ?[]const u8,
    zig_exe_path: ?[]const u8,
    zig_lib_dir: ?std.Build.Cache.Directory,
    builtin_path: ?[]const u8,
    bss_check: ls_kit.settings.Manager.BssCheckState,
    environ_map: *std.process.Environ.Map,
    global_cache_dir: ?std.Build.Cache.Directory,
    wasi_preopens: switch (builtin.os.tag) {
        .wasi => std.process.Preopens,
        else => void,
    },
    disable_notifications: bool,
    disable_compilations: bool,
    disable_aira: bool,
};

/// Frees every loaded handle, every retired handle, and every build file, then
/// blanks the store. Cancels both task groups first, so no worker can touch the
/// maps afterwards — handles are then destroyed outright, without retirement.
/// **Not thread safe**: teardown, call only when no lane can reach the store.
pub fn deinit(self: *DocumentStore) void {
    if (supports_build_system) {
        self.wait_group.cancel(self.io);
        self.maker_run_group.cancel(self.io);
    }

    for (self.handles.keys(), self.handles.values()) |uri, handle| {
        handle.deinit();
        self.allocator.destroy(handle);
        self.allocator.free(uri);
    }
    self.handles.deinit(self.allocator);

    for (self.retired_handles.items) |handle| {
        // `deinit` sets the struct to undefined, so read the URI first (same
        // pattern as the map loop above, which reads the key).
        const uri = handle.uri;
        handle.deinit();
        self.allocator.destroy(handle);
        self.allocator.free(uri);
    }
    self.retired_handles.deinit(self.allocator);

    // Loads are normally gone once the groups above are cancelled; a raw
    // thread outside the groups may still have left one behind. Teardown runs
    // only when no lane can reach the store, so nobody is waiting any more.
    var loads_it = self.loads.iterator();
    while (loads_it.next()) |entry| {
        const key = entry.key_ptr.*;
        const load = entry.value_ptr.*;
        load.event.set(self.io);
        self.allocator.free(key);
        self.allocator.destroy(load);
    }
    self.loads.deinit(self.allocator);

    if (supports_build_system) {
        for (self.build_files.values()) |build_file| {
            build_file.deinit(self.allocator);
            self.allocator.destroy(build_file);
        }
        self.build_files.deinit(self.allocator);
    }

    self.* = undefined;
}

/// Returns a handle to the given document
/// **Thread safe** takes a shared lock
/// This function does not protect against data races from modifying the Handle
pub fn getHandle(self: *DocumentStore, uri: Uri) ?*Handle {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    return self.handles.get(uri);
}

/// Snapshot of the loaded handles, for iterating without holding the mutex:
/// `handles` is shared with `wait_group` workers (lazy loads, build-file
/// invalidations), so iterating the map directly races with concurrent
/// insertions, which can rehash (and reallocate) the map's key/value storage.
/// Copied pointers stay valid: handles removed from `handles` are retired into
/// `retired_handles`, never freed while a task can still hold them. The
/// snapshot simply does not reflect handles added or removed after it was
/// taken — per-uri access must go through `getHandle` / `getOrLoadHandle`,
/// which consult the map under the mutex. Caller frees the result.
pub fn snapshotHandles(self: *DocumentStore, allocator: std.mem.Allocator) error{OutOfMemory}!std.ArrayList(*Handle) {
    var result: std.ArrayList(*Handle) = .empty;
    errdefer result.deinit(allocator);

    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);

    try result.ensureTotalCapacity(allocator, self.handles.count());
    for (self.handles.values()) |handle| result.appendAssumeCapacity(handle);
    return result;
}

/// A document read from disk together with its modification time, obtained
/// from the same open file.
pub const ReadFileWithStat = struct {
    text: [:0]u8,
    mtime: std.Io.Timestamp,
};

/// Reads a document's file and stats it through one open, limited to
/// `std.zig.max_src_size`. Returns `null` (after logging) when the uri does not
/// convert to an absolute fs path or the open/read fails; a failed stat is
/// logged and falls back to the current time. `error.Canceled` and
/// `error.OutOfMemory` propagate. Touches no store maps, so it takes no
/// lock; `settings` must not be concurrently modified (see the field comment).
/// Under wasm without libc the path is matched against the process preopens
/// instead of the cwd.
pub fn readFileWithStat(self: *DocumentStore, uri: Uri) error{ Canceled, OutOfMemory }!?ReadFileWithStat {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    const file_path = URI.toFsPath(self.allocator, uri) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer self.allocator.free(file_path);

    if (!std.fs.path.isAbsolute(file_path)) {
        log.err("file path is not absolute '{s}'", .{file_path});
        return null;
    }

    const dir, const sub_path = blk: {
        if (builtin.target.cpu.arch.isWasm() and !builtin.link_libc) {
            for (self.settings.wasi_preopens.map.keys()[3..], 3..) |name, i| {
                const preopen_dir: std.Io.Dir = .{ .handle = @intCast(i) };
                const preopen_path = std.mem.trimEnd(u8, name, "/");

                if (!std.mem.startsWith(u8, file_path, preopen_path)) continue;
                if (!std.mem.startsWith(u8, file_path[preopen_path.len..], "/")) continue;

                break :blk .{ preopen_dir, std.mem.trimStart(u8, file_path[preopen_path.len..], "/") };
            }
        }
        break :blk .{ std.Io.Dir.cwd(), file_path };
    };

    const file = dir.openFile(self.io, sub_path, .{}) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => {
            log.err("failed to read document '{s}': {}", .{ file_path, err });
            return null;
        },
    };
    defer file.close(self.io);

    const mtime: std.Io.Timestamp = blk: {
        const stat = file.stat(self.io) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => {
                log.warn("failed to stat document '{s}': {}", .{ file_path, err });
                break :blk .now(self.io, .real);
            },
        };
        break :blk stat.mtime;
    };

    var file_reader = file.reader(self.io, &.{});
    const text = file_reader.interface.allocRemainingAlignedSentinel(
        self.allocator,
        .limited(std.zig.max_src_size),
        .of(u8),
        0,
    ) catch |err| switch (err) {
        error.ReadFailed => {
            const read_err = file_reader.err.?;
            if (read_err == error.Canceled) return error.Canceled;
            log.err("failed to read document '{s}': {}", .{ file_path, read_err });
            return null;
        },
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => {
            log.err("failed to read document '{s}': {}", .{ file_path, err });
            return null;
        },
    };

    return .{ .text = text, .mtime = mtime };
}

/// Reads a document's file from disk through the store's `io`, limited to
/// `std.zig.max_src_size`. Returns `null` (after logging) when the uri does not
/// convert to an absolute fs path or the read fails; `error.Canceled` and
/// `error.OutOfMemory` propagate. Touches no store maps, so it takes no lock;
/// `settings` must not be concurrently modified (see the field comment). Under
/// wasm without libc the path is matched against the process preopens instead
/// of the cwd. Single caller outside this file: `features/completions.zig`.
pub fn readFile(self: *DocumentStore, uri: Uri) error{ Canceled, OutOfMemory }!?[:0]u8 {
    const loaded = try self.readFileWithStat(uri) orelse return null;
    return loaded.text;
}

/// Returns a handle to the given document, loading it from disk if it has not
/// been materialized yet.
/// **Thread safe** `getHandle` is a lock-only lookup; on a miss the caller
/// claims the URI's in-flight load or joins one already running, so concurrent
/// loads of one URI converge on a single parse and handle. Waiters wait on the
/// load's event and re-check the map.
/// This function does not protect against data races from modifying the Handle
pub fn getOrLoadHandle(self: *DocumentStore, uri: Uri) error{ Canceled, OutOfMemory }!?*Handle {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    while (true) {
        const claim = try self.claimLoad(uri);
        switch (claim) {
            .materialized => |handle| return handle,
            .joined => |load| {
                load.event.wait(self.io) catch |err| switch (err) {
                    error.Canceled => {
                        _ = self.releaseWaiter(uri, load, false);
                        return error.Canceled;
                    },
                };
                if (self.releaseWaiter(uri, load, true)) |handle| return handle;
                // The owner failed or was cancelled without publishing a
                // handle; try again (which may claim a fresh load).
            },
            .owner => |load| return self.loadOwned(uri, load),
        }
    }
}

const LoadClaim = union(enum) {
    materialized: *Handle,
    joined: *InFlightLoad,
    owner: *InFlightLoad,
};

/// Under the store mutex: returns an existing handle, joins an in-flight load,
/// or claims ownership of a new load for `uri`. Joining increments the load's
/// waiter count while still holding the mutex, so the owner cannot free the
/// cell before the waiter is registered.
fn claimLoad(self: *DocumentStore, uri: Uri) error{ Canceled, OutOfMemory }!LoadClaim {
    try self.mutex.lock(self.io);
    defer self.mutex.unlock(self.io);

    if (self.handles.get(uri)) |handle| return .{ .materialized = handle };
    if (self.loads.get(uri)) |load| {
        load.waiters += 1;
        if (hooks_mod.enabled) {
            if (self.test_hooks.waiter_joined) |event| event.set(self.io);
        }
        return .{ .joined = load };
    }

    const load = try self.allocator.create(InFlightLoad);
    errdefer self.allocator.destroy(load);
    load.* = .{};

    const key = try self.allocator.dupe(u8, uri);
    errdefer self.allocator.free(key);

    try self.loads.put(self.allocator, key, load);
    return .{ .owner = load };
}

/// Finishes a wait on `load`: decrements the waiter count and frees the cell if
/// the owner is done and this was the last waiter. When `read_map` is true, the
/// handle lookup happens under the same mutex acquisition, so the waiter sees
/// whatever the owner published before signaling.
fn releaseWaiter(self: *DocumentStore, uri: Uri, load: *InFlightLoad, comptime read_map: bool) ?*Handle {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);

    load.waiters -= 1;
    const destroy_load = load.done and load.waiters == 0;
    const handle = if (read_map) self.handles.get(uri) else null;
    if (destroy_load) self.allocator.destroy(load);
    return handle;
}

/// Runs a claimed load. The loader is the only thread that reads and parses
/// `uri`; the cleanup below always removes the in-flight entry and wakes
/// waiters, including on cancellation, OOM, and read failure.
fn loadOwned(self: *DocumentStore, uri: Uri, load: *InFlightLoad) error{ Canceled, OutOfMemory }!?*Handle {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    // Registered before the first fallible/cancelable step so cancellation,
    // read failure, or OOM still removes the entry and wakes every waiter.
    defer {
        // Publish + cleanup happen under the store mutex: waiters wake and
        // re-check `handles` under the same lock, so they either see the
        // published handle or retry.
        self.mutex.lockUncancelable(self.io);
        const removed = self.loads.fetchRemove(uri);
        assert(removed != null and removed.?.value == load);
        if (removed) |kv| self.allocator.free(kv.key);
        load.done = true;
        load.event.set(self.io);
        if (load.waiters == 0) self.allocator.destroy(load);
        self.mutex.unlock(self.io);
    }

    if (hooks_mod.enabled) {
        if (self.test_hooks.load_started) |event| event.set(self.io);
        if (self.test_hooks.load_gate) |gate| {
            self.test_hooks.load_gate = null;
            try gate.wait(self.io);
        }
    }

    const loaded = try self.readFileWithStat(uri) orelse return null;
    const closest_build_file_uri = self.findClosestBuildFileUri(uri);
    defer if (closest_build_file_uri) |cbfuri| self.allocator.free(cbfuri);
    return try self.createAndStoreDocument(uri, loaded.text, false, loaded.mtime, closest_build_file_uri);
}

/// **Thread safe** takes a shared lock
/// This function does not protect against data races from modifying the BldDoc
pub fn getBuildFile(self: *DocumentStore, uri: Uri) ?*BldDoc {
    comptime assert(supports_build_system);
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    return self.build_files.get(uri);
}

/// Snapshot of the loaded build files' uris; same rationale as
/// `snapshotHandles` (`build_files` is shared with `wait_group` workers, so
/// iterating the map directly races with concurrent insertions). Entries are
/// only ever added and key strings are owned by the map, so the copied
/// slices remain valid. Caller frees the result. Single caller outside this
/// file: `settings/manager.zig`.
pub fn snapshotBuildFileUris(self: *DocumentStore, allocator: std.mem.Allocator) error{OutOfMemory}!std.ArrayList(Uri) {
    comptime assert(supports_build_system);

    var result: std.ArrayList(Uri) = .empty;
    errdefer result.deinit(allocator);

    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);

    try result.ensureTotalCapacity(allocator, self.build_files.count());
    for (self.build_files.keys()) |uri| result.appendAssumeCapacity(uri);
    return result;
}

/// Returns the loaded build file for `uri`, creating it on first use.
/// Construction, including loading the sibling `zls.build.json` and resolving
/// its paths, happens outside the store lock; the lock only guards the map
/// lookup and insertion. If another loader inserted an entry first, the loser
/// is deinitialized and the existing build file returned. The map key is the
/// inserted build's `flat_uri`; a loser frees its own copy. A newly inserted
/// build file queues a configuration load after unlocking.
/// invalidates any pointers into `DocumentStore.build_files`
/// **Thread safe** takes an exclusive lock
/// This function does not protect against data races from modifying the BldDoc
pub fn getOrLoadBuildFile(self: *DocumentStore, uri: Uri) error{ Canceled, OutOfMemory }!*BldDoc {
    comptime assert(supports_build_system);

    if (self.getBuildFile(uri)) |build_file| return build_file;

    const new_build_file: *BldDoc = try self.allocator.create(BldDoc);
    errdefer self.allocator.destroy(new_build_file);
    new_build_file.* = try self.createBuildFile(uri);
    errdefer new_build_file.deinit(self.allocator);

    // A test can hold one loader after construction and before insertion so a
    // second loader inserts first and exercises the loser path.
    if (hooks_mod.enabled) {
        const gate = self.test_hooks.build_construct_gate;
        self.test_hooks.build_construct_gate = null;
        if (self.test_hooks.build_constructed) |event| event.set(self.io);
        if (gate) |g| try g.wait(self.io);
    }

    var existing: ?*BldDoc = null;
    const inserted = blk: {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);

        const gop = try self.build_files.getOrPut(self.allocator, new_build_file.flat_uri);
        if (gop.found_existing) {
            existing = gop.value_ptr.*;
            break :blk false;
        }
        gop.value_ptr.* = new_build_file;
        break :blk true;
    };

    if (!inserted) {
        new_build_file.deinit(self.allocator);
        self.allocator.destroy(new_build_file);
        return existing.?;
    }

    // this code path is only reached when the build file is new

    self.invalidateBuildFile(new_build_file.flat_uri, .other);

    return new_build_file;
}

/// Opens a document that is synced over the LSP protocol (`textDocument/didOpen`).
/// Safe against `wait_group` workers: every map access takes the store mutex and
/// insertion is serialized by `createAndStoreDocument`. The duplicate-open
/// warning is best-effort (a concurrent insert can win the race).
pub fn openLspSyncedDocument(self: *DocumentStore, uri: Uri, text: []const u8) error{ Canceled, OutOfMemory }!void {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    if (self.getHandle(uri)) |handle| {
        if (handle.isLspSynced()) {
            log.warn("document already open: {s}", .{uri});
        }
    }

    const closest_build_file_uri = self.findClosestBuildFileUri(uri);
    defer if (closest_build_file_uri) |cbfuri| self.allocator.free(cbfuri);

    const duped_text = try self.allocator.dupeSentinel(u8, text, 0);
    _ = try self.createAndStoreDocument(uri, duped_text, true, null, closest_build_file_uri);
}

/// Closes a document that has been synced over the LSP protocol (`textDocument/didClose`).
/// **Not thread safe**
/// Dormant: the only call site (`server/documents.zig`, `closeDocumentHandler`)
/// is commented out — didClose currently only clears the lsp-synced flag.
pub fn closeLspSyncedDocument(self: *DocumentStore, uri: Uri) void {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    const kv = self.handles.fetchSwapRemove(uri) orelse {
        log.warn("document not found: {s}", .{uri});
        return;
    };
    if (!kv.value.isLspSynced()) {
        log.warn("document already closed: {s}", .{uri});
    }

    self.allocator.free(kv.key);
    kv.value.deinit();
    self.allocator.destroy(kv.value);
}

/// Updates a document that is synced over the LSP protocol (`textDocument/didChange`).
/// Takes ownership of `new_text` which has to be allocated with this DocumentStore's allocator.
/// **Not thread safe**
/// Test-only: the production didChange path applies incremental changes via
/// `Handle.applyContentChanges` instead.
pub fn refreshLspSyncedDocument(self: *DocumentStore, uri: Uri, new_text: [:0]const u8) error{ Canceled, OutOfMemory }!void {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    if (self.handles.get(uri)) |old_handle| {
        if (!old_handle.isLspSynced()) {
            log.warn("document modified without being opened: {s}", .{uri});
        }
    } else {
        log.warn("document modified without being opened: {s}", .{uri});
    }

    const closest_build_file_uri = self.findClosestBuildFileUri(uri);
    defer if (closest_build_file_uri) |cbfuri| self.allocator.free(cbfuri);

    _ = try self.createAndStoreDocument(uri, new_text, true, null, closest_build_file_uri);
}

/// Refreshes a document from the file system, unless said document is synced
/// over the LSP protocol. Never creates a handle for a file that is not already
/// present: new files are `didOpen`/preopen's job, not the watcher's.
///
/// For an existing non-synced handle, the file is read, statted, and parsed
/// into temporary state outside the locks. Under the store mutex the handle is
/// re-checked (retired/replaced/became synced aborts the refresh) and its
/// source/AST/mtime are swapped in place, preserving URI identity, map entry,
/// and build association. AST-derived caches and computed data are cleared, and
/// the old state is destroyed only after the swap.
/// **Thread safe**
pub fn refreshDocumentFromFileSystem(self: *DocumentStore, uri: Uri, should_delete: bool) error{ Canceled, OutOfMemory }!bool {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    if (should_delete) {
        // `handles` is shared with `wait_group` workers (lazy loads,
        // build-file invalidations), so every map access takes the mutex.
        self.mutex.lock(self.io) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
        };
        defer self.mutex.unlock(self.io);

        const index = self.handles.getIndex(uri) orelse return false;
        const handle = self.handles.values()[index];
        if (handle.isLspSynced()) return false;

        // A `wait_group` worker may still hold `*Handle`. Retire instead of
        // freeing; `deinit` releases it once no task can be running. Reserve
        // first so the removal below cannot fail halfway.
        try self.retired_handles.ensureUnusedCapacity(self.allocator, 1);
        self.handles.swapRemoveAt(index);
        self.retired_handles.appendAssumeCapacity(handle);
        return true;
    }

    // Advisory check: the handle may be removed or become synced while the
    // file is read and parsed below; the swap re-checks under the mutex.
    const existing = self.getHandle(uri) orelse return false;
    if (existing.isLspSynced()) return false;

    const loaded = try self.readFileWithStat(uri) orelse return false;

    var new_handle = Handle.init(self, uri, loaded.text, false) catch |err| {
        self.allocator.free(loaded.text);
        return err;
    };
    var new_handle_owned = true;
    defer if (new_handle_owned) new_handle.deinit();

    // Lock order is computed_data -> impl -> store: compiler cache writers take
    // computed_data alone, and handle readers take impl before asking the store
    // for another handle or build file.
    var replaced: Handle.ReplacedContent = undefined;
    {
        existing.computed_data.lock.lockUncancelable(self.io);
        defer existing.computed_data.lock.unlock(self.io);

        existing.impl.lock.lockUncancelable(self.io);
        defer existing.impl.lock.unlock(self.io);

        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);

        // The handle may have been retired or replaced while the file was
        // read. If the client opened it, its buffer wins and is not touched.
        const handle = self.handles.get(uri) orelse return false;
        if (handle != existing) return false;
        if (handle.isLspSynced()) return false;

        new_handle_owned = false;
        replaced = handle.replaceParsedContent(new_handle.ast, new_handle.tree, loaded.mtime);
        handle.computed_data.clear(self.allocator);
    }

    // Deinit the old tree and its caches only after the new state is published
    // and the locks are released.
    replaced.deinit(self.allocator);
    return true;
}

/// Invalidates a build file: queues `invalidateBuildFileWorker` on the
/// `wait_group` to reload its configuration. No-op unless the build-system
/// check succeeded, the maker settings are present, and the build file is
/// loaded.
/// **Thread safe** the only store map touched is `build_files`, read under a
/// shared lock via `getBuildFile`.
pub fn invalidateBuildFile(self: *DocumentStore, build_file_uri: Uri, trigger: ConfigReloadTrigger) void {
    comptime assert(supports_build_system);

    if (self.settings.bss_check != .success) return;
    if (self.settings.zig_exe_path == null) return;
    if (self.settings.global_cache_dir == null) return;
    if (self.settings.zig_lib_dir == null) return;

    const build_file = self.getBuildFile(build_file_uri) orelse return;

    self.wait_group.async(self.io, invalidateBuildFileWorker, .{ self, build_file, trigger });
}

/// Notes that a build input — `build.zig` or its `build.zig.zon` — changed on
/// disk without this server being the writer. The session keeps using the
/// loaded configuration; the client is told once per staleness episode via the
/// `BldDoc` latch, which `invalidateBuildFileWorker` clears when a reload
/// succeeds. No-op when no build file is loaded for the path, when the changed
/// file is open and LSP-synced (the client's own save already drives the
/// reload), or when the episode was already announced.
/// **Thread safe** `getBuildFile`/`getHandle` take the store mutex shared;
/// the latch is atomic and takes no lock.
pub fn noteExternalBuildFileChange(self: *DocumentStore, uri: Uri) void {
    comptime assert(supports_build_system);
    if (!isBuildFile(uri) and !isBuildZonFile(uri)) return;

    // A `build.zig.zon` change feeds the configuration of the `build.zig`
    // beside it (the mapping `saveDocumentHandler` uses for saves).
    const build_zig_uri = if (isBuildZonFile(uri)) uri[0 .. uri.len - 4] else uri;
    const build_file = self.getBuildFile(build_zig_uri) orelse return;

    // A watch event for a file the client has open and synced is the echo of
    // the client's own save; checking sync here (rather than correlating
    // events with saves) is order-independent.
    if (self.getHandle(uri)) |handle| {
        if (handle.isLspSynced()) return;
    }

    if (build_file.external_change_notified.load(.acquire)) return;

    self.showMessageToClient(
        .Info,
        "Zigscient: {s} changed on disk. This session is unaffected — it keeps using the loaded configuration until it's reloaded (e.g. on save or reopen).",
        .{uri},
    );
    build_file.external_change_notified.store(true, .release);
}

/// Sends a notification or server→client request to the client, unless the
/// owning server has already handled `shutdown` (`write_gate`).
///
/// All store-originated client traffic goes through here, which is what keeps the
/// gate in one place: progress notifications, refresh requests, and the messages
/// tasks emit while the server is tearing down.
pub fn sendMessageToClient(self: *DocumentStore, transport: *lsp.Transport, message: anytype) !void {
    if (self.clientWritesClosed()) return;

    const json_message = try std.json.Stringify.valueAlloc(
        self.allocator,
        message,
        .{ .emit_null_optional_fields = false },
    );
    defer self.allocator.free(json_message);

    try transport.writeJsonMessageUncancelable(self.io, json_message);
}

/// Best-effort `window/showMessage` for state no other channel surfaces: when
/// the diagnostics bundle carries nothing, or the client simply needs to know
/// (a failure that only reaches the log, an external change the session keeps
/// working around), the editor would otherwise show nothing. Silently does
/// nothing without a transport (standalone uses, tests) or once the client is
/// tearing down.
pub fn showMessageToClient(self: *DocumentStore, message_type: lsp.types.window.MessageType, comptime fmt: []const u8, args: anytype) void {
    const transport = self.transport orelse return;
    const message = self.allocator.print(fmt, args) catch return;
    defer self.allocator.free(message);
    self.sendMessageToClient(
        transport,
        lsp.TypedJsonRPCNotification(lsp.types.window.ShowMessageParams){
            .method = "window/showMessage",
            .params = .{ .type = message_type, .message = message },
        },
    ) catch {};
}

/// True when the owning server has handled `shutdown` and nothing more may be
/// announced to the client (see `write_gate`). Always false in standalone uses
/// (tests), which have no gate.
fn clientWritesClosed(self: *const DocumentStore) bool {
    const gate = self.write_gate orelse return false;
    return gate.load(.acquire);
}

/// Announces the start of a work-done progress notification: sends
/// `window/workDoneProgress/create` and a `$/progress` begin for the entry in
/// `progress_notifications`. Returns a token that **must** be passed to
/// `notifyProgressEnd`, which frees the token string; returns `null` when
/// progress is unsupported or disabled, no transport is set, the token string
/// cannot be allocated, or either send fails — no token means nothing to end.
/// Token ids come from a global atomic counter, so starts from multiple lanes
/// do not collide; sends go through `sendMessageToClient` and are gated on
/// client writes being open.
pub fn notifyProgressStart(
    self: *DocumentStore,
    progress_notification_id: ProgressNotificationIndex,
    message: []const u8,
) ?lsp.types.ProgressToken {
    if (!self.lsp_capabilities.supports_work_done_progress) return null;
    if (self.settings.disable_notifications) return null;

    const transport = self.transport orelse return null;
    const pn = self.progress_notifications[@backingInt(progress_notification_id)];

    const global = struct {
        var work_done_progress_token_count: std.atomic.Value(i32) = .init(0);
    };
    const token_id = global.work_done_progress_token_count.fetchAdd(1, .acq_rel);

    // freed in notifyProgressEnd
    const token_string = self.allocator.print("{s}-{d}", .{ pn.id, token_id }) catch return null;
    const token: lsp.types.ProgressToken = .{ .string = token_string };

    self.sendMessageToClient(transport, .{
        .jsonrpc = "2.0",
        .id = token_string,
        .method = "window/workDoneProgress/create",
        .params = lsp.types.window.work_done_progress.CreateParams{
            .token = token,
        },
    }) catch |err| switch (err) {
        error.Canceled => comptime unreachable,
        else => |e| {
            log.err("WorkDoneProgress: failed to send a CreateParams message: {}", .{e});
            return null;
        },
    };

    self.sendMessageToClient(transport, .{
        .jsonrpc = "2.0",
        .method = "$/progress",
        .params = .{
            .token = token,
            .value = lsp.types.window.work_done_progress.Begin{
                .title = pn.title,
                .message = message,
            },
        },
    }) catch |err| switch (err) {
        error.Canceled => comptime unreachable,
        else => |e| {
            log.err("WorkDoneProgress: failed to send a Begin message: {}", .{e});
            return null;
        },
    };
    return token;
}

pub const EndStatus = enum { success, failure };

/// Announces the end of a work-done progress notification and takes ownership
/// of the token, freeing its string on every path past the early returns. The
/// early returns (unsupported, disabled, no transport) can only be reached
/// when `notifyProgressStart` would have returned `null`, so no token string
/// leaks through them.
pub fn notifyProgressEnd(
    self: *DocumentStore,
    token: lsp.types.ProgressToken,
    status: EndStatus,
) void {
    if (!self.lsp_capabilities.supports_work_done_progress) return;
    if (self.settings.disable_notifications) return;

    const transport = self.transport orelse return;

    const message = switch (status) {
        .failure => "Failure",
        .success => "Success",
    };

    defer self.allocator.free(token.string);
    self.sendMessageToClient(transport, .{
        .jsonrpc = "2.0",
        .method = "$/progress",
        .params = .{
            .token = token,
            .value = lsp.types.window.work_done_progress.End{
                .message = message,
            },
        },
    }) catch |err| switch (err) {
        error.Canceled => comptime unreachable,
        else => |e| {
            log.err("WorkDoneProgress: failed to send an End message: {}", .{e});
            return;
        },
    };
}

/// `wait_group` task: reloads a build file's configuration. First claims the
/// loader state under the `BldDoc` configuration mutex: `.ready` becomes
/// `.running` and the load proceeds; if a load is already running this just
/// marks its result outdated and returns, so concurrent invalidations
/// coalesce. Then loops: bumps `configuration.version` and runs the maker via
/// `loadBuildConfiguration`; an outdated result swaps in the new roots and
/// retries with a fresh version, otherwise the roots are published, the state
/// goes back to `.ready`, and the loop ends. Finally, with cancellation
/// blocked, re-runs the build file's root-comment handle and asks the client
/// to refresh semantic tokens and inlay hints.
fn invalidateBuildFileWorker(self: *DocumentStore, build_file: *BldDoc, trigger: ConfigReloadTrigger) std.Io.Cancelable!void {
    if (hooks_mod.enabled) {
        _ = self.test_hooks.config_worker_starts.fetchAdd(1, .monotonic);
        if (self.test_hooks.config_worker_stop) return;
    }
    {
        try build_file.configuration.mutex.lock(self.io);
        defer build_file.configuration.mutex.unlock(self.io);

        switch (build_file.configuration.loader_state) {
            .ready => build_file.configuration.loader_state = .running,
            .running => {
                build_file.configuration.loader_state = .running_but_result_already_outdated;
                return;
            },
            .running_but_result_already_outdated => return,
        }
    }

    var token = self.notifyProgressStart(.config_progress, build_file.flat_uri);
    errdefer if (token) |t| self.notifyProgressEnd(t, .failure);

    while (true) {
        build_file.configuration.version += 1;
        const new_version = build_file.configuration.version;

        const roots = loadBuildConfiguration(self, build_file, new_version, trigger) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.NewConfigurationSameAsOldConfiguration => {
                build_file.configuration.mutex.lockUncancelable(self.io);
                defer build_file.configuration.mutex.unlock(self.io);
                build_file.configuration.loader_state = .ready;
                // The cache matches disk again: the staleness episode is over.
                build_file.external_change_notified.store(false, .release);
                if (token) |t| self.notifyProgressEnd(t, .success);
                token = null;
                return;
            },
            else => |e| {
                if (e != error.RunFailed) { // already logged
                    log.err("failed to load build configuration for {q} : {t}", .{ build_file.flat_uri, e });
                }
                if (token) |t| self.notifyProgressEnd(t, .failure);
                build_file.configuration.mutex.lockUncancelable(self.io);
                defer build_file.configuration.mutex.unlock(self.io);
                build_file.configuration.loader_state = .ready;
                return;
            },
        };

        build_file.configuration.mutex.lockUncancelable(self.io);
        switch (build_file.configuration.loader_state) {
            .ready => unreachable,
            .running => {
                var old_roots = build_file.configuration.roots;
                build_file.configuration.roots = roots;
                build_file.configuration.loader_state = .ready;
                build_file.configuration.mutex.unlock(self.io);

                old_roots.deinit(self.allocator);
                if (token) |t| self.notifyProgressEnd(t, .success);
                token = null;
                break;
            },
            .running_but_result_already_outdated => {
                var old_roots = build_file.configuration.roots;
                build_file.configuration.roots = roots;
                build_file.configuration.loader_state = .running;
                build_file.configuration.mutex.unlock(self.io);

                old_roots.deinit(self.allocator);
                continue;
            },
        }
    }

    // Only the success path reaches here (errors and coalescing return from
    // inside the loop): the published roots come from the current disk state,
    // so the staleness episode is over.
    build_file.external_change_notified.store(false, .release);

    const old_cancel_protect = self.io.swapCancelProtection(.blocked);
    defer _ = self.io.swapCancelProtection(old_cancel_protect);

    blk: {
        const bf_handle = (self.getOrLoadHandle(build_file.flat_uri) catch break :blk) orelse {
            log.err("failed to get handle for '{s}'", .{build_file.flat_uri});
            break :blk;
        };
        bf_handle.handleRootIdComment(self, true) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.OutOfMemory => @panic("OOM"),
        };
    }

    if (self.transport) |transport| {
        if (self.lsp_capabilities.supports_semantic_tokens_refresh) {
            self.sendMessageToClient(
                transport,
                lsp.TypedJsonRPCRequest(?void){
                    .id = .{ .string = request_ids.semantic_tokens_refresh },
                    .method = "workspace/semanticTokens/refresh",
                    .params = @as(?void, null),
                },
            ) catch |err| switch (err) {
                error.Canceled => comptime unreachable,
                else => {},
            };
        }
        if (self.lsp_capabilities.supports_inlay_hints_refresh) {
            self.sendMessageToClient(
                transport,
                lsp.TypedJsonRPCRequest(?void){
                    .id = .{ .string = request_ids.inlay_hints_refresh },
                    .method = "workspace/inlayHint/refresh",
                    .params = @as(?void, null),
                },
            ) catch |err| switch (err) {
                error.Canceled => comptime unreachable,
                else => {},
            };
        }
    }
}

/// True when the uri ends in `/build.zig`.
pub fn isBuildFile(uri: Uri) bool {
    return std.mem.endsWith(u8, uri, "/build.zig");
}

/// True when the uri ends in `/build.zig.zon`. Single caller outside this
/// file: `server/documents.zig`.
pub fn isBuildZonFile(uri: Uri) bool {
    return std.mem.endsWith(u8, uri, "/build.zig.zon");
}

/// True when the uri ends in `/builtin.zig`.
pub fn isBuiltinFile(uri: Uri) bool {
    return std.mem.endsWith(u8, uri, "/builtin.zig");
}

/// True when the uri contains a `/std/` path segment. Coarse on purpose —
/// see the TODO below.
pub fn isInStd(uri: Uri) bool {
    // TODO: Better logic for detecting std or subdirectories?
    return std.mem.find(u8, uri, "/std/") != null;
}

/// looks for a `zls.build.json` file in the build file directory
/// has to be freed with `json_compat.parseFree`
fn loadBuildAssociatedConfiguration(io: std.Io, allocator: std.mem.Allocator, build_file: BldDoc) !std.json.Parsed(BuildAssociatedConfig) {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    const build_file_path = try URI.toFsPath(allocator, build_file.flat_uri);
    defer allocator.free(build_file_path);
    const config_file_path = try std.fs.path.resolveAlloc(allocator, &.{ build_file_path, "..", "zls.build.json" });
    defer allocator.free(config_file_path);

    const file_buf = try std.Io.Dir.cwd().readFileAlloc(
        io,
        config_file_path,
        allocator,
        .limited(16 * 1024 * 1024),
    );
    defer allocator.free(file_buf);

    return try std.json.parseFromSlice(
        BuildAssociatedConfig,
        allocator,
        file_buf,
        .{ .ignore_unknown_fields = true, .allocate = .alloc_always },
    );
}

/// Appends the build options from the build file's `zls.build.json`
/// (see `loadBuildAssociatedConfiguration`) to the maker argument list,
/// formatted into `arena`. No-op when the build file is not loaded (shared
/// lock via `getBuildFile`) or has no options.
fn appendBuildOptions(
    self: *DocumentStore,
    arena: std.mem.Allocator,
    build_file_uri: []const u8,
    args: *std.ArrayList([]const u8),
) error{OutOfMemory}!void {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    if (self.getBuildFile(build_file_uri)) |build_file| blk: {
        const build_config = build_file.options orelse break :blk;
        const build_options = build_config.value.build_options orelse break :blk;

        try args.ensureUnusedCapacity(arena, build_options.len);
        for (build_options) |option| {
            args.appendAssumeCapacity(try option.formatParam(arena));
        }
    }
}

/// Runs this zigscient's integrated maker (`maker build
/// --print-configuration-path`) in the build file's directory and extracts the
/// configuration: walks the root-owned step graph depth-first into
/// `BldDoc.Roots` (root ids, module name/path pairs, a human-readable overview
/// written beside the cache file) and publishes diagnostics for the run
/// (error bundle on failure, empty bundle on success). Returns
/// `error.NewConfigurationSameAsOldConfiguration` when the configuration path
/// is unchanged so the caller can skip the swap. Asserts the maker settings at
/// entry. Runs on a `wait_group` worker; writes `configuration.cfg_file_path`
/// without the `BldDoc` configuration mutex — safe today only because this is
/// the sole writer.
fn loadBuildConfiguration(
    self: *DocumentStore,
    build_file: *BldDoc,
    build_file_version: u32,
    trigger: ConfigReloadTrigger,
) !BldDoc.Roots {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    assert(self.settings.bss_check == .success);
    assert(self.settings.zig_exe_path != null);
    assert(self.settings.global_cache_dir != null and self.settings.global_cache_dir.?.path != null);
    assert(self.settings.zig_lib_dir != null and self.settings.zig_lib_dir.?.path != null);

    const io = self.io;

    var arena_state = std.heap.ArenaAllocator.init(self.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const build_file_path = try URI.toFsPath(arena, build_file.flat_uri);
    const cwd = std.fs.path.dirname(build_file_path).?;
    var args: std.ArrayList([]const u8) = .empty;

    try args.appendSlice(arena, &.{
        self.settings.self_file_path.?,
        "maker",
        "build",
        try arena.print("--zig-lib={s}", .{self.settings.zig_lib_dir.?.path.?}),
        try arena.print("--zig={s}", .{self.settings.zig_exe_path.?}),
        try arena.print("--global-cache={s}", .{self.settings.global_cache_dir.?.path.?}),
        try arena.print("--seed=0x{x}", .{@import("compiler").randInt(io, u32)}),
        "--print-configuration-path",
    });

    try self.appendBuildOptions(arena, build_file.flat_uri, &args);

    const get_cfg_path_run_result = blk: {
        const tracy_zone2 = tracy.trace(@src());
        defer tracy_zone2.end();
        break :blk std.process.run(
            arena,
            io,
            .{
                .argv = args.items,
                .cwd = .{ .path = cwd },
                .reserve_amount = 1024 * 4 * 4,
            },
        ) catch |err| {
            const jargs = try std.mem.join(arena, " ", args.items);
            log.err("failed to run the integrated Maker: {t}, cmd: {s}", .{ err, jargs });
            // Nothing else will surface this: no diagnostics are pushed on a
            // spawn failure, and the log alone is easy to miss.
            self.showMessageToClient(
                .Warning,
                "Zigscient: build system: could not run the build configuration process for {s} ({t}). See the log for details.",
                .{ build_file.flat_uri, err },
            );
            return error.RunFailed;
        };
    };

    const is_ok = switch (get_cfg_path_run_result.term) {
        .exited => |exit_code| exit_code == 0,
        else => false,
    };

    const diagnostic_tag: DiagnosticsCollection.Tag = tag: {
        var hasher: std.hash.Wyhash = .init(47); // Chosen by the following prompt: Pwease give a wandom nyumbew
        hasher.update(build_file.flat_uri);
        break :tag @fromBackingInt(@intCast(@as(u32, @truncate(hasher.final()))));
    };

    if (!is_ok) {
        const joined = try std.mem.join(arena, " ", args.items);

        log.err(
            "failed to get configuration path for {q}\nDIR: {s}\nCMD: {s}\nERR:\n{s}",
            .{ build_file.flat_uri, cwd, joined, get_cfg_path_run_result.stderr },
        );

        const error_bundle = try ls_kit.diagnostics.getErrorBundleFromStderr(
            arena,
            get_cfg_path_run_result.stderr,
            false,
            .{ .dynamic = .{ .document_store = self, .base_path = cwd } },
        );

        try self.diagnostics_collection.pushErrorBundle(diagnostic_tag, build_file_version, cwd, error_bundle);
        try self.diagnostics_collection.publishDiagnostics();
        if (error_bundle.string_bytes.len == 0 and error_bundle.extra.len == 0) {
            // An empty ErrorBundle (both arrays empty) means stderr parsed to no
            // diagnostics — a crash trace or no output at all — so the editor
            // shows nothing; surface the failure directly instead.
            self.showMessageToClient(
                .Warning,
                "Zigscient: build system: could not load the build configuration for {s}; the Zig process produced no recognizable diagnostics. See the log for details.",
                .{build_file.flat_uri},
            );
        } else if (trigger != .did_save) {
            // Diagnostics were published on the build file, but that is easy to
            // miss — a tab scrolled out of view, or an editor with no problems
            // view — so also pop a window, unless the user just saved and is
            // looking at the file (there the diagnostics are the intended
            // channel).
            self.showMessageToClient(
                .Warning,
                "Zigscient: build system: could not load the build configuration for {s}; see the diagnostics on the build file and the log for details.",
                .{build_file.flat_uri},
            );
        }
        return error.RunFailed;
    } else {
        try self.diagnostics_collection.pushErrorBundle(diagnostic_tag, build_file_version, null, .empty);
        try self.diagnostics_collection.publishDiagnostics();
    }

    const path = try std.fs.path.resolveAlloc(self.allocator, &.{ cwd, std.mem.trimEnd(u8, get_cfg_path_run_result.stdout, " \r\n") });
    log.debug("cfg file: {q}, prev: {?q}", .{ path, build_file.configuration.cfg_file_path });
    if (build_file.configuration.cfg_file_path) |cfg_path| {
        if (std.mem.eql(u8, path, cfg_path)) {
            self.allocator.free(path);
            return error.NewConfigurationSameAsOldConfiguration;
        }
        self.allocator.free(cfg_path);
    }
    build_file.configuration.cfg_file_path = path;

    const roots_info_file_path = try std.fs.path.resolveAlloc(self.allocator, &.{
        cwd,
        ".zig-cache",
        try arena.print("{s}.txt", .{std.fs.path.basename(path)}),
    });
    errdefer self.allocator.free(roots_info_file_path);
    // TODO if file exists no need to redo

    const serialized = c: {
        var file = std.Io.Dir.openFile(.cwd(), io, path, .{}) catch |err| {
            log.err("failed to open configuration file {q}: {t}", .{ path, err });
            return err;
        };
        defer file.close(self.io);
        break :c std.Build.Configuration.loadFile(arena, io, file) catch |err| {
            log.err("failed to load configuration file {q}: {t}", .{ path, err });
            return err;
        };
    };

    var roots: BldDoc.Roots = .init;
    errdefer roots.deinit(self.allocator);
    var roots_info: std.ArrayList(u8) = .empty;
    try roots_info.appendSlice(arena, "Basic Project Configuration Overview\n    Available root IDs are listed under their corresponding Compile Step, eg `ID [N]`.\n");

    var stack: std.ArrayList(StackItem) = .empty;
    const c = &serialized;
    for (c.steps, 0..) |*conf_step, step_index_usize| {
        if (conf_step.owner != .root) continue;
        if (conf_step.flags(c).tag != .top_level) continue;

        try stack.append(arena, .{ .step = @fromBackingInt(@intCast(step_index_usize)), .dep_index = 0, .depth = 0 });

        // Process the graph using the stack
        while (stack.items.len > 0) {
            var current = &stack.items[stack.items.len - 1];
            const step = current.step.ptr(c);
            const deps = step.deps.slice(c);

            // First time seeing this step at this depth
            if (current.dep_index == 0) {
                const name = step.name.slice(c);
                const step_flags = step.flags(c);

                const indent = max_spaces[0..@min(current.depth * 4, max_spaces.len)];
                const sub_indent = max_spaces[0..@min((current.depth + 1) * 4, max_spaces.len)];

                switch (step_flags.tag) {
                    .top_level => {
                        try roots_info.print(arena, "{s}{s}{q} - {q} ({t})\n", .{
                            if (current.depth == 0) "\n" else "",
                            indent,
                            name,
                            step.extended.get(c.extra).top_level.description.slice(c),
                            step_flags.tag,
                        });
                    },
                    .compile => {
                        const compile = step.extended.get(c.extra).compile;
                        const rm = compile.root_module.get(c);
                        var rsf_path: [:0]const u8 = "";
                        if (rm.root_source_file.unwrap()) |rsf| {
                            rsf_path = switch (rsf.get(c)) {
                                .source_path => |sp| sp.sub_path.slice(c),
                                else => "%pending%",
                            };
                        }
                        try roots_info.print(arena, "{s}{q} - {q} ({t} {t})\n", .{
                            indent,
                            compile.root_name.slice(c),
                            name,
                            step_flags.tag,
                            compile.flags3.kind,
                        });
                        const root_index = roots.map.count();
                        const gop = try roots.map.getOrPut(self.allocator, @backingInt(current.step));
                        try roots_info.print(arena, "{s}ID [{}]\n", .{ sub_indent, if (gop.found_existing) gop.index else root_index });
                        var mods: std.ArrayList(BldDoc.CompileStep.NamePathPair) = .empty;
                        if (!gop.found_existing)
                            try mods.append(self.allocator, .{
                                .name = try self.allocator.dupe(u8, "root"),
                                .path = try std.fs.path.resolveAlloc(self.allocator, &.{ cwd, rsf_path }),
                            });
                        try roots_info.print(arena, "{s}-> root={q}\n", .{ sub_indent, rsf_path });
                        const imports = rm.import_table.get(c).imports;
                        for (imports.mal.items(.name), imports.mal.items(.module)) |import_name, other_mod_idx| {
                            const other_mod: std.Build.Configuration.Module = other_mod_idx.get(c);
                            if (other_mod.root_source_file.unwrap()) |rsf| {
                                rsf_path = switch (rsf.get(c)) {
                                    .source_path => |sp| if (other_mod.owner == .root) sp.sub_path.slice(c) else "%pending%",
                                    else => "%pending%",
                                };
                            } else rsf_path = "";
                            const mod_import_name = import_name.slice(c);
                            if (!gop.found_existing)
                                try mods.append(self.allocator, .{
                                    .name = try self.allocator.dupe(u8, mod_import_name),
                                    .path = try std.fs.path.resolveAlloc(self.allocator, &.{ cwd, rsf_path }),
                                });
                            try roots_info.print(arena, "{s}-> {s}={q}\n", .{ sub_indent, mod_import_name, rsf_path });
                        }
                        if (!gop.found_existing) gop.value_ptr.* = .{
                            .name = try self.allocator.dupe(u8, compile.root_name.slice(c)),
                            .mods = mods,
                            .kind = compile.flags3.kind,
                        };
                    },
                    else => try roots_info.print(arena, "{s}{q} ({t})\n", .{
                        indent,
                        name,
                        step_flags.tag,
                    }),
                }
            }

            // Find the next valid dependency to process
            var found_next_dep = false;
            if (!(current.depth != 0 and step.flags(c).tag == .top_level)) while (current.dep_index < deps.len) {
                const dep = deps[current.dep_index];
                current.dep_index += 1; // Advance for the next iteration

                const dep_step = dep.ptr(c);
                if (dep_step.owner != .root) continue;

                // Push the dependency to the stack to process it next
                try stack.append(arena, .{
                    .step = dep,
                    .dep_index = 0,
                    .depth = current.depth + 1,
                });
                found_next_dep = true;
                break;
            };

            // If no more dependencies, pop this step off the stack
            if (!found_next_dep) {
                _ = stack.pop();
            }
        }
    }

    blk: {
        const file = std.Io.Dir.createFileAbsolute(io, roots_info_file_path, .{}) catch |err| {
            log.err("failed to open {q} for writing: {t}", .{ roots_info_file_path, err });
            break :blk;
        };
        defer file.close(io);
        var fw = file.writer(io, &.{});
        fw.interface.writeAll(roots_info.items) catch {
            log.err("failed to write roots info to {q}: {t}", .{ roots_info_file_path, fw.err.? });
            break :blk;
        };
        roots.info_file_path = roots_info_file_path;
    }
    return roots;
}

const StackItem = struct {
    step: std.Build.Configuration.Step.Index,
    dep_index: u32,
    depth: u32,
};
const max_spaces: [64]u8 = @splat(' ');

/// Checks if a `build.zig` is accessible in `dir_path`. Propagates
/// `error.Canceled`; any other open/access failure means "not there". Single
/// caller outside this file: `server/Workspace.zig`.
pub fn buildDotZigExists(io: std.Io, dir_path: []const u8) std.Io.Cancelable!bool {
    var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{}) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return false,
    };
    defer dir.close(io);
    dir.access(io, "build.zig", .{}) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return false,
    };
    return true;
}

/// `wait_group` task: lazily loads the build file for `uri`, running the maker
/// via `getOrLoadBuildFile`. Result discarded; OOM fatal, `error.Canceled`
/// propagates.
fn triggerGetOrLoadBuildFile(self: *DocumentStore, uri: Uri) std.Io.Cancelable!void {
    _ = self.getOrLoadBuildFile(uri) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.OutOfMemory => @panic("OOM"),
    };
}

/// Nearest `build.zig` uri for a document handle, or `null` for build files,
/// builtins, and std files. Caller owns the returned memory. Runs outside the
/// store lock so the filesystem walk does not hold up map access.
fn findClosestBuildFileUri(self: *DocumentStore, uri: Uri) ?Uri {
    if (isBuildFile(uri) or isBuiltinFile(uri) or isInStd(uri)) return null;
    const old_cancel_protect = self.io.swapCancelProtection(.blocked);
    defer _ = self.io.swapCancelProtection(old_cancel_protect);
    return findBuildZig(self.io, self.allocator, uri) catch null;
}

/// Walks from the uri's directory up to the filesystem root and returns the
/// uri of the first `build.zig` found, or `null` when there is none. Used to
/// record `Handle.closest_build_file_uri` when a document is created.
pub fn findBuildZig(io: std.Io, allocator: std.mem.Allocator, uri: []const u8) !?[]const u8 {
    const path = try URI.toFsPath(allocator, uri);
    defer allocator.free(path);

    var it = std.Io.Dir.path.componentIterator(path);
    _ = it.last();
    var did_check_root = false;
    while (true) {
        const dir_path = if (it.previous()) |comp| comp.path else blk: {
            if (did_check_root) break :blk null;
            did_check_root = true;
            break :blk it.root();
        } orelse break;
        if (!try buildDotZigExists(io, dir_path)) continue;

        const joined = try std.Io.Dir.path.join(allocator, &.{ dir_path, "build.zig" });
        defer allocator.free(joined);

        return try URI.fromPath(allocator, joined);
    }

    return null;
}

/// Walk down the tree towards the uri. When we hit `build.zig` files
/// add them to the list of potential build files.
/// `build.zig` files higher in the filesystem have precedence.
/// See `Handle.getAssociatedBuildFileUri`.
/// Caller owns returned memory. Single caller outside this file:
/// `documents/ZigDoc.zig`.
pub fn collectPotentialBuildFiles(self: *DocumentStore, uri: Uri) error{ Canceled, OutOfMemory }![]*BldDoc {
    if (isInStd(uri)) return &.{};

    var potential_build_files: std.ArrayList(*BldDoc) = .empty;
    errdefer potential_build_files.deinit(self.allocator);

    const path = URI.toFsPath(self.allocator, uri) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return &.{},
    };
    defer self.allocator.free(path);

    var current_path: []const u8 = path;
    while (std.fs.path.dirname(current_path)) |potential_root_path| : (current_path = potential_root_path) {
        if (!try buildDotZigExists(self.io, potential_root_path)) continue;

        const build_path = try std.fs.path.join(self.allocator, &.{ potential_root_path, "build.zig" });
        defer self.allocator.free(build_path);

        try potential_build_files.ensureUnusedCapacity(self.allocator, 1);

        const build_file_uri = try URI.fromPath(self.allocator, build_path);
        defer self.allocator.free(build_file_uri);

        const build_file = try self.getOrLoadBuildFile(build_file_uri);
        potential_build_files.appendAssumeCapacity(build_file);
    }
    // The potential build files that come first should have higher priority.
    //
    // `build.zig` files that are higher up in the filesystem are more likely
    // to be the `build.zig` of the entire project/package instead of just a
    // sub-project/package.
    std.mem.reverse(*BldDoc, potential_build_files.items);

    return try potential_build_files.toOwnedSlice(self.allocator);
}

/// Creates the `BldDoc` value for a `build.zig` uri: dupes the uri into
/// `flat_uri`, initializes the build arena, and opportunistically loads the
/// sibling `zls.build.json` — a missing file is fine, other load errors are
/// logged and ignored — picking up `roots_index` and resolving
/// `relative_builtin_path` against the build file's directory. Runs outside
/// the store lock; the caller owns the returned value.
fn createBuildFile(self: *DocumentStore, uri: Uri) error{ Canceled, OutOfMemory }!BldDoc {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    var build_file: BldDoc = .{
        .flat_uri = try self.allocator.dupe(u8, uri),
        .build = .{ .arena_instance = .init(self.allocator) },
        .configuration = .{},
    };

    errdefer build_file.deinit(self.allocator);

    if (loadBuildAssociatedConfiguration(self.io, self.allocator, build_file)) |cfg| {
        build_file.options = cfg;

        if (cfg.value.roots_index) |roots_index| build_file.configuration.roots.index = roots_index;
        if (cfg.value.relative_builtin_path) |relative_builtin_path| blk: {
            const build_file_path = URI.toFsPath(self.allocator, build_file.flat_uri) catch break :blk;
            const absolute_builtin_path = try std.fs.path.resolveAlloc(self.allocator, &.{ build_file_path, "..", relative_builtin_path });
            defer self.allocator.free(absolute_builtin_path);
            build_file.builtin_uri = try URI.fromPath(self.allocator, absolute_builtin_path);
        }
    } else |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.FileNotFound => {},
        else => {
            log.debug("failed to load config associated with build file {s} (error: {})", .{ build_file.flat_uri, err });
        },
    }

    logkv.info(log, "loaded", .{ .path = build_file.flat_uri });

    return build_file;
}

/// Returns whether the `Uri` is a dependency of the given `BldDoc`.
/// May return `null` to indicate an inconclusive result because
/// the required build config has not been resolved yet.
/// Single caller outside this file: `documents/ZigDoc.zig`.
///
/// invalidates any pointers into `build_files`
/// **Thread safe** takes an exclusive lock
pub fn uriAssociatedWithBuild(
    self: *DocumentStore,
    build_file: *BldDoc,
    uri: Uri,
) error{ Canceled, OutOfMemory }!?bool {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    var checked_uris: std.hash_map.String(void) = .empty;
    defer checked_uris.deinit(self.allocator);

    var package_uris: std.ArrayList(Uri) = .empty;
    defer {
        for (package_uris.items) |package_uri| self.allocator.free(package_uri);
        package_uris.deinit(self.allocator);
    }
    const success = try build_file.collectBuildConfigPackageUris(self.io, self.allocator, &package_uris);
    if (!success) return null;

    for (package_uris.items) |package_uri| {
        if (try self.uriInImports(&checked_uris, package_uri, uri))
            return true;
    }

    return false;
}

/// Recursively searches `source_uri`'s imports for `uri`, memoizing visited
/// uris in `checked_uris` so import cycles terminate; std uris prune the walk.
/// Membership is decided purely by import-reachability: a visited source's own
/// associated build file is not consulted, so a synced dep does not truncate the
/// walk (which would abandon reachability beyond it).
/// invalidates any pointers into `DocumentStore.build_files`
/// **Thread safe** takes an exclusive lock
fn uriInImports(
    self: *DocumentStore,
    checked_uris: *std.hash_map.String(void),
    source_uri: Uri,
    uri: Uri,
) error{ Canceled, OutOfMemory }!bool {
    if (std.mem.eql(u8, uri, source_uri)) return true;
    if (isInStd(source_uri)) return false;

    const gop = try checked_uris.getOrPut(self.allocator, source_uri);
    if (gop.found_existing) return false;

    const handle = try self.getOrLoadHandle(source_uri) orelse {
        errdefer assert(checked_uris.remove(source_uri));
        gop.key_ptr.* = try self.allocator.dupe(u8, source_uri);
        return false;
    };
    gop.key_ptr.* = handle.uri;

    for (try handle.getImportUris()) |import_uri| {
        if (try self.uriInImports(checked_uris, import_uri, uri))
            return true;
    }

    return false;
}

/// takes ownership of the `text` passed in.
/// Parses and initializes the handle outside the lock (with cancellation
/// blocked), then inserts or replaces it in `handles` under the exclusive
/// lock; for lsp-synced replaces the old handle's associated build file and
/// computed data move to the new one. `closest_build_file_uri` is borrowed for
/// the call; the stored handle owns a copy. `mtime` is the file's stat time
/// from `readFileWithStat` when the caller already read the file; when null it
/// is probed from the file (falling back to now). Build-config loads are
/// queued on the `wait_group` after releasing the lock, for lsp-synced
/// documents only: the closest build file for regular documents, the build
/// file itself for `build.zig` documents. A non-synced (lazily loaded)
/// document records `closest_build_file_uri` but never triggers a config load.
/// **Thread safe** takes an exclusive lock
fn createAndStoreDocument(
    self: *DocumentStore,
    uri: Uri,
    text: [:0]const u8,
    lsp_synced: bool,
    mtime: ?std.Io.Timestamp,
    closest_build_file_uri: ?Uri,
) error{ Canceled, OutOfMemory }!*Handle {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    const old_cancel_protect = self.io.swapCancelProtection(.blocked);
    defer _ = self.io.swapCancelProtection(old_cancel_protect);

    var new_handle = Handle.init(self, uri, text, lsp_synced) catch |err| {
        self.allocator.free(text);
        return err;
    };
    errdefer new_handle.deinit();

    if (closest_build_file_uri) |cbfuri| {
        new_handle.closest_build_file_uri = try self.allocator.dupe(u8, cbfuri);
    }

    if (hooks_mod.enabled and !lsp_synced) {
        _ = self.test_hooks.parse_count.fetchAdd(1, .monotonic);
    }

    new_handle.mtime = mtime orelse stat: {
        const now: std.Io.Timestamp = .now(self.io, .real);
        const file_path = URI.toFsPath(self.allocator, uri) catch break :stat now;
        defer self.allocator.free(file_path);
        if (!std.fs.path.isAbsolute(file_path)) {
            log.err("stat: path is not absolute '{s}'", .{file_path});
            break :stat now;
        }
        const file = std.Io.Dir.openFileAbsolute(self.io, file_path, .{}) catch break :stat now;
        defer file.close(self.io);
        const stat = file.stat(self.io) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => break :stat now,
        };
        break :stat stat.mtime;
    };

    const triggers_build_file_itself = isBuildFile(uri) and !isInStd(uri);

    var stored_handle: *Handle = undefined;
    var trigger_closest_build_file_uri: ?Uri = null;
    var trigger_build_file_uri: ?Uri = null;
    {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);

        const gop = try self.handles.getOrPut(self.allocator, uri);
        errdefer if (!gop.found_existing) assert(self.handles.swapRemove(uri));

        if (gop.found_existing) {
            if (lsp_synced) {
                new_handle.impl.associated_build_file = gop.value_ptr.*.impl.associated_build_file;
                gop.value_ptr.*.impl.associated_build_file = .init;
                new_handle.computed_data = gop.value_ptr.*.computed_data;
                gop.value_ptr.*.computed_data = .{};
                new_handle.uri = gop.key_ptr.*;
                gop.value_ptr.*.deinit();
                gop.value_ptr.*.* = new_handle;
            } else {
                // A client-open buffer won while this lazy load was reading;
                // keep the open handle and discard the stale parse.
                new_handle.deinit();
            }
        } else {
            gop.key_ptr.* = try self.allocator.dupe(u8, uri);
            errdefer self.allocator.free(gop.key_ptr.*);

            gop.value_ptr.* = try self.allocator.create(Handle);
            errdefer self.allocator.destroy(gop.value_ptr.*);

            new_handle.uri = gop.key_ptr.*;
            gop.value_ptr.*.* = new_handle;
        }

        stored_handle = gop.value_ptr.*;
        if (lsp_synced and supports_build_system) {
            trigger_closest_build_file_uri = stored_handle.closest_build_file_uri;
            if (triggers_build_file_itself) trigger_build_file_uri = stored_handle.uri;
        }
    }

    // Config loads are attributable to client-open (LspSync'd) documents only.
    // Fire on both the new-handle and the didOpen-over-existing path, so a doc
    // lazily loaded first and opened later still loads its build file. Queue
    // after unlocking: `wait_group.async` may run the trigger inline when
    // concurrency is unavailable, and the trigger takes the store lock itself.
    if (lsp_synced and supports_build_system) {
        if (trigger_closest_build_file_uri) |bzfuri| {
            self.wait_group.async(self.io, triggerGetOrLoadBuildFile, .{ self, bzfuri });
        }
        if (trigger_build_file_uri) |bfuri| {
            self.wait_group.async(self.io, triggerGetOrLoadBuildFile, .{ self, bfuri });
        }
    }

    return stored_handle;
}

/// collects every file uri the given handle depends on
/// includes imports and packages
/// **Thread safe** takes a shared lock
pub fn collectDependencies(
    store: *DocumentStore,
    allocator: std.mem.Allocator,
    handle: *Handle,
    dependencies: *std.ArrayList(Uri),
) error{ Canceled, OutOfMemory }!void {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    const import_uris = try handle.getImportUris();

    try dependencies.ensureUnusedCapacity(allocator, import_uris.len);
    for (import_uris) |uri| {
        dependencies.appendAssumeCapacity(try allocator.dupe(u8, uri));
    }

    if (supports_build_system) no_build_file: {
        const build_file_uri = try handle.getAssociatedBuildFileUri(store) orelse break :no_build_file;
        const build_file = store.getBuildFile(build_file_uri) orelse break :no_build_file;
        _ = try build_file.collectBuildConfigPackageUris(store.io, allocator, dependencies);
    }
}

/// takes the string inside a @import() node (without the quotation marks)
/// and returns it's uri
/// caller owns the returned memory
/// Resolves `std`/`builtin` against the settings, package imports of
/// `build.zig` documents against `build.zig.zon`, and module imports against
/// the associated (or, failing that, any workspace) build file's root
/// configuration.
/// **Thread safe** `getBuildFile` takes a shared lock, and every
/// `configuration.roots.index` read/write happens under the `BldDoc`
/// configuration mutex held via `getConfiguration`. The `workspaces`
/// iteration is lock-free: `WorkspaceStore` is loop-owned, mutated only in
/// serialized lifecycle handlers, and the loop drains the background groups
/// that reach this function through analysis before any mutation.
pub fn uriFromImportStr(self: *DocumentStore, allocator: std.mem.Allocator, handle: *Handle, import_str: []const u8) error{ Canceled, OutOfMemory }!?Uri {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    if (std.mem.eql(u8, import_str, "std")) {
        const zig_lib_dir = self.settings.zig_lib_dir orelse return null;

        const std_path = try zig_lib_dir.join(allocator, &.{ "std", "std.zig" });
        defer allocator.free(std_path);

        return try URI.fromPath(allocator, std_path);
    }

    if (std.mem.eql(u8, import_str, "builtin")) {
        if (supports_build_system) {
            if (try handle.getAssociatedBuildFileUri(self)) |build_file_uri| {
                const build_file = self.getBuildFile(build_file_uri).?;
                if (build_file.builtin_uri) |builtin_uri| {
                    return try allocator.dupe(u8, builtin_uri);
                }
            }
        }
        if (self.settings.builtin_path) |builtin_path| {
            return try URI.fromPath(allocator, builtin_path);
        }
        return null;
    }

    if (supports_build_system) {
        if (isBuildFile(handle.uri)) blk: {
            if (std.mem.endsWith(u8, import_str, ".zig")) break :blk;
            var arena_instance: std.heap.ArenaAllocator = .init(allocator);
            defer arena_instance.deinit();
            const arena = arena_instance.allocator();
            const zdoc_path = URI.toFsPath(arena, handle.uri) catch return null;
            const zon_path = try arena.print("{s}.zon", .{zdoc_path});
            std.Io.Dir.accessAbsolute(self.io, zon_path, .{}) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => return null,
            };
            const zon_src = try readFile(self, URI.fromPath(arena, zon_path) catch return null) orelse return null;
            defer self.allocator.free(zon_src);
            const zon_ast = try std.zig.Ast.parse(arena, zon_src, .{ .mode = .zon });
            if (zon_ast.errors.len != 0) return null;
            var buffer: [2]std.zig.Ast.Node.Index = undefined;
            var si = zon_ast.fullStructInit(&buffer, zon_ast.rootDecls()[0]) orelse return null;
            const deps_fld = for (si.ast.fields) |fld| {
                if (std.mem.eql(u8, zon_ast.tokenSlice(zon_ast.firstToken(fld) - 2), "dependencies")) break fld;
            } else return null;
            si = zon_ast.fullStructInit(&buffer, deps_fld) orelse return null;
            const dep_decl_fld = for (si.ast.fields) |fld| {
                if (std.mem.eql(u8, zon_ast.tokenSlice(zon_ast.firstToken(fld) - 2), import_str)) break fld;
            } else return null;
            si = zon_ast.fullStructInit(&buffer, dep_decl_fld) orelse return null;
            for (si.ast.fields) |fld| {
                if (std.mem.eql(u8, zon_ast.tokenSlice(zon_ast.firstToken(fld) - 2), "hash")) {
                    if (zon_ast.nodeTag(fld) != .string_literal) return null;
                    const hash = offsets.nodeToSlice(&zon_ast, fld);
                    if (hash.len < 2) return null;
                    const resolved_path = try std.Io.Dir.path.resolveAlloc(arena, &.{
                        std.Io.Dir.path.dirname(zdoc_path) orelse return null,
                        "zig-pkg",
                        hash[1 .. hash.len - 1],
                        "build.zig",
                    });
                    std.Io.Dir.accessAbsolute(self.io, resolved_path, .{}) catch |err| switch (err) {
                        error.Canceled => return error.Canceled,
                        else => return null,
                    };
                    return try URI.fromPath(allocator, resolved_path);
                }
                if (std.mem.eql(u8, zon_ast.tokenSlice(zon_ast.firstToken(fld) - 2), "path")) {
                    if (zon_ast.nodeTag(fld) != .string_literal) return null;
                    const path = offsets.nodeToSlice(&zon_ast, fld);
                    if (path.len < 2) return null;
                    const resolved_path = try std.Io.Dir.path.resolveAlloc(arena, &.{
                        std.Io.Dir.path.dirname(zdoc_path) orelse return null,
                        path[1 .. path.len - 1],
                        "build.zig",
                    });
                    std.Io.Dir.accessAbsolute(self.io, resolved_path, .{}) catch |err| switch (err) {
                        error.Canceled => return error.Canceled,
                        else => return null,
                    };
                    return try URI.fromPath(allocator, resolved_path);
                }
            }
            break :blk;
        } else {
            closest: {
                const closest_build_zig_uri = handle.closest_build_file_uri orelse break :closest;
                const build_file = self.getBuildFile(closest_build_zig_uri) orelse break :closest;
                const build_cfg = build_file.getConfiguration(self.io);
                defer build_cfg.release(self.io);

                const roots_count = build_cfg.roots.map.count();
                if (roots_count == 0) break :closest;
                if (!(build_cfg.roots.index < roots_count)) {
                    log.err("root_id exceeds roots.len; defaulting to root_id 0", .{});
                    build_cfg.roots.index = 0;
                }

                const cs = build_cfg.roots.map.values()[build_cfg.roots.index];
                for (cs.mods.items) |mod| {
                    if (std.mem.eql(u8, import_str, mod.name)) {
                        return if (!std.mem.endsWith(u8, mod.path, "%pending%")) try URI.fromPath(allocator, mod.path) else null;
                    }
                }
            }

            // gamba
            for (self.workspaces.values()) |wrkspc| search_wrkspc: {
                const wrkspc_bld_fl_uri = wrkspc.buildFileUri() orelse break :search_wrkspc;
                const build_file = self.getBuildFile(wrkspc_bld_fl_uri) orelse break :search_wrkspc;
                const build_cfg = build_file.getConfiguration(self.io);
                defer build_cfg.release(self.io);

                const roots_count = build_cfg.roots.map.count();
                if (roots_count == 0) break :search_wrkspc;
                if (!(build_cfg.roots.index < roots_count)) {
                    log.err("root_id exceeds roots.len; defaulting to root_id 0", .{});
                    build_cfg.roots.index = 0;
                }

                const cs = build_cfg.roots.map.values()[build_cfg.roots.index];
                for (cs.mods.items) |mod| {
                    if (std.mem.eql(u8, import_str, mod.name)) {
                        return if (!std.mem.endsWith(u8, mod.path, "%pending%")) try URI.fromPath(allocator, mod.path) else null;
                    }
                }
            }

            // legacy way
            // if (try handle.getAssociatedBuildFileUri(self)) |build_file_uri| blk: {
            //     const build_file = self.getBuildFile(build_file_uri).?;
            //     const build_config = build_file.tryLockConfig(self.io) orelse break :blk;
            //     defer build_file.unlockConfig(self.io);

            //     if (build_config.roots.len != 0) {
            //         if (!(build_file.roots_index < build_config.roots.len)) {
            //             log.err("root_id exceeds roots.len; defaulting to root_id 0", .{});
            //             build_file.roots_index = 0;
            //         }

            //         for (build_config.roots[build_file.roots_index].mods) |mod| {
            //             if (std.mem.eql(u8, import_str, mod.name)) {
            //                 return try URI.fromPath(allocator, mod.path);
            //             }
            //         }
            //     }

            //     for (build_config.packages) |pkg| {
            //         if (std.mem.eql(u8, import_str, pkg.name)) {
            //             return try URI.fromPath(allocator, pkg.path);
            //         }
            //     }
            // }
        }
    }

    return if (std.mem.endsWith(u8, import_str, ".zig") or std.mem.endsWith(u8, import_str, ".zon"))
        try uriFromFileImportStr(allocator, handle, import_str)
    else
        null;
}

/// Resolves a relative file import (`.zig`/`.zon`, without quotes) against the
/// directory of `handle.uri`; caller owns the returned memory. Pure path
/// arithmetic — touches no store state, takes no lock, safe from any lane.
/// Single caller outside this file: `documents/ZigDoc.zig` (`getImportUris`).
pub fn uriFromFileImportStr(allocator: std.mem.Allocator, handle: *Handle, import_str: []const u8) error{OutOfMemory}!?Uri {
    const base_path = URI.toFsPath(allocator, handle.uri) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer allocator.free(base_path);

    const joined_path = try std.fs.path.resolveAlloc(allocator, &.{ base_path, "..", import_str });
    defer allocator.free(joined_path);

    return try URI.fromPath(allocator, joined_path);
}
