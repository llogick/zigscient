//! Minimal preopen seam: one cancellable background walk per workspace.
//!
//! A walk is registered before it is spawned, carries its own copied root URI
//! and cancellation token, and never holds a store pointer: the task captures
//! only its ID, URI, and an owner pointer that outlives the group because
//! `deinit` cancels and waits for every walk. The registry mutex is the only
//! shared state; cancellation stores a token under it and the task removes and
//! frees its walk under the same mutex, so neither can free what the other
//! still reads.
//!
//! This seam only starts and cancels a walk. Workspace traversal belongs to
//! the preopen phase; the task body deliberately does nothing until then.

const Preopen = @This();

const std = @import("std");
const assert = std.safety.assert;
const hooks_mod = @import("../hooks.zig");

const Workspace = @import("Workspace.zig");
pub const WorkspaceId = Workspace.WorkspaceId;

const log = std.log.scoped(.ls_preopen);

/// Comptime-gated test observation hooks. Counters live on the `Preopen`
/// instance; event pointers are copied into each `Walk` at enqueue.
pub const TestHooks = if (hooks_mod.enabled) struct {
    walk_starts: std.atomic.Value(usize) = .init(0),
    walk_completions: std.atomic.Value(usize) = .init(0),
    walk_cancellations: std.atomic.Value(usize) = .init(0),
    walk_skips: std.atomic.Value(usize) = .init(0),
    /// Duplicate live-ID enqueues that were logged and skipped.
    walk_duplicate_skips: std.atomic.Value(usize) = .init(0),
    walk_started: ?*std.Io.Event = null,
    walk_gate: ?*std.Io.Event = null,
    /// When set, only the walk for this workspace waits on `walk_gate`.
    walk_gate_id: ?WorkspaceId = null,
    walk_cancelled: ?*std.Io.Event = null,
    walk_finished: ?*std.Io.Event = null,
    /// When true, `enqueue` fails with `OutOfMemory` before allocating the
    /// walk context or touching the registry. A seam failure, independent of
    /// allocation order or sizes.
    enqueue_fail: bool = false,
} else struct {};

const TestWalkHooks = if (hooks_mod.enabled) struct {
    started: ?*std.Io.Event = null,
    gate: ?*std.Io.Event = null,
    gate_id: ?WorkspaceId = null,
    cancelled_event: ?*std.Io.Event = null,
    finished_event: ?*std.Io.Event = null,
} else struct {};

io: std.Io,
/// Owns the registry map. Walks use the allocator passed to `enqueue`, so a
/// caller swapping the server allocator is observed on activation.
allocator: std.mem.Allocator,
group: std.Io.Group = .init,
/// Guards `active`. Only tiny registry/lookup sections run under it:
/// `lockUncancelable` and no I/O. Walk teardown removes its entry under this
/// lock before freeing.
mutex: std.Io.Mutex = .init,
active: std.hash_map.Auto(WorkspaceId, *Walk) = .empty,
test_hooks: TestHooks = .{},

pub fn init(io: std.Io, allocator: std.mem.Allocator) Preopen {
    return .{ .io = io, .allocator = allocator };
}

/// Cancels every running walk and waits for the tasks to finish. After this
/// returns the registry is empty and every walk has freed its context.
pub fn deinit(self: *Preopen) void {
    self.group.cancel(self.io);
    assert(self.active.count() == 0);
    self.active.deinit(self.allocator);
}

/// Starts one cancellable walk for `id`. `allocator` backs the walk's context
/// and URI copy; the task frees them with the same allocator. A duplicate
/// live `id` is logged and skipped without clobbering the live walk.
/// Concurrency unavailability is a clean skip: no registry entry remains and
/// no task runs inline.
pub fn enqueue(
    self: *Preopen,
    allocator: std.mem.Allocator,
    id: WorkspaceId,
    uri: []const u8,
) error{OutOfMemory}!void {
    if (comptime hooks_mod.enabled) {
        if (self.test_hooks.enqueue_fail) return error.OutOfMemory;
    }

    const walk = try allocator.create(Walk);
    errdefer allocator.destroy(walk);

    const uri_copy = try allocator.dupe(u8, uri);
    errdefer allocator.free(uri_copy);

    walk.* = .{
        .preopen = self,
        .allocator = allocator,
        .id = id,
        .uri = uri_copy,
        .test_hooks = if (comptime hooks_mod.enabled) .{
            .started = self.test_hooks.walk_started,
            .gate = self.test_hooks.walk_gate,
            .gate_id = self.test_hooks.walk_gate_id,
            .cancelled_event = self.test_hooks.walk_cancelled,
            .finished_event = self.test_hooks.walk_finished,
        } else .{},
    };

    var duplicate = false;
    {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.active.contains(id)) {
            duplicate = true;
        } else {
            self.active.put(self.allocator, id, walk) catch return error.OutOfMemory;
        }
    }

    if (duplicate) {
        log.warn("preopen walk already active for workspace {d}", .{@backingInt(id)});
        if (comptime hooks_mod.enabled) _ = self.test_hooks.walk_duplicate_skips.fetchAdd(1, .monotonic);
        destroyWalk(walk);
        return;
    }

    self.group.concurrent(self.io, walkTask, .{walk}) catch {
        // No task was spawned and no group resource was acquired.
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.active.getPtr(id)) |slot| {
                if (slot.* == walk) _ = self.active.remove(id);
            }
        }
        if (comptime hooks_mod.enabled) _ = self.test_hooks.walk_skips.fetchAdd(1, .monotonic);
        log.debug("preopen walk skipped: concurrency unavailable", .{});
        destroyWalk(walk);
    };
}

/// Sets the cancellation token of the live walk for `id`. The task still owns
/// its context and frees it on exit. Unknown or finished IDs are a no-op.
pub fn cancel(self: *Preopen, id: WorkspaceId) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    if (self.active.get(id)) |walk| walk.cancelled.store(true, .release);
}

/// Number of registered live walks. Test-only observation; callers must not
/// hold the mutex.
pub fn activeCount(self: *Preopen) usize {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    return self.active.count();
}

const Walk = struct {
    /// Owner pointer; safe because `Preopen.deinit` cancels and waits for the
    /// group before releasing the instance.
    preopen: *Preopen,
    allocator: std.mem.Allocator,
    id: WorkspaceId,
    uri: []u8,
    cancelled: std.atomic.Value(bool) = .init(false),
    test_hooks: TestWalkHooks = .{},

    fn isCancelled(walk: *const Walk) bool {
        return walk.cancelled.load(.acquire);
    }
};

fn destroyWalk(walk: *Walk) void {
    const allocator = walk.allocator;
    allocator.free(walk.uri);
    allocator.destroy(walk);
}

fn walkTask(walk: *Walk) std.Io.Cancelable!void {
    const preopen = walk.preopen;
    const io = preopen.io;

    var canceled = false;
    defer finishWalk(walk, canceled);

    if (comptime hooks_mod.enabled) {
        _ = preopen.test_hooks.walk_starts.fetchAdd(1, .monotonic);
        if (walk.test_hooks.started) |event| event.set(io);
    }

    if (walk.isCancelled()) {
        canceled = true;
        return error.Canceled;
    }

    if (comptime hooks_mod.enabled) {
        if (walk.test_hooks.gate) |gate| {
            if (walk.test_hooks.gate_id == null or walk.test_hooks.gate_id.? == walk.id) {
                gate.wait(io) catch |err| switch (err) {
                    error.Canceled => {
                        canceled = true;
                        return error.Canceled;
                    },
                };
            }
        }
    }

    if (walk.isCancelled()) {
        canceled = true;
        return error.Canceled;
    }
}

/// Removes the walk from the registry before freeing it. `cancel` reads the
/// registry under the same mutex, so once the entry is gone no one can reach
/// the walk.
fn finishWalk(walk: *Walk, canceled: bool) void {
    const preopen = walk.preopen;
    const io = preopen.io;
    const id = walk.id;
    const test_hooks = walk.test_hooks;

    {
        preopen.mutex.lockUncancelable(io);
        defer preopen.mutex.unlock(io);
        if (preopen.active.getPtr(id)) |slot| {
            if (slot.* == walk) _ = preopen.active.remove(id);
        }
    }

    destroyWalk(walk);

    if (comptime hooks_mod.enabled) {
        if (canceled) {
            _ = preopen.test_hooks.walk_cancellations.fetchAdd(1, .monotonic);
            if (test_hooks.cancelled_event) |event| event.set(io);
        } else {
            _ = preopen.test_hooks.walk_completions.fetchAdd(1, .monotonic);
            if (test_hooks.finished_event) |event| event.set(io);
        }
    }
}
