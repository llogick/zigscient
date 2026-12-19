const std = @import("std");
const ls_kit = @import("ls-kit");

const Preopen = ls_kit.Preopen;
const WorkspaceId = Preopen.WorkspaceId;

fn workspaceId(value: u32) WorkspaceId {
    return @fromBackingInt(@intCast(value));
}

fn expectActive(preopen: *Preopen, expected: usize) !void {
    try std.testing.expectEqual(expected, preopen.activeCount());
}

fn requireConcurrency(preopen: *Preopen) !void {
    if (preopen.test_hooks.walk_skips.load(.acquire) != 0) return error.SkipZigTest;
}

test "preopen - enqueue starts one walk and completion unregisters" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var preopen = Preopen.init(io, allocator);
    defer preopen.deinit();

    var started: std.Io.Event = .unset;
    var finished: std.Io.Event = .unset;
    preopen.test_hooks.walk_started = &started;
    preopen.test_hooks.walk_finished = &finished;

    try preopen.enqueue(allocator, workspaceId(1), "file:///workspace/a");
    try requireConcurrency(&preopen);

    try started.wait(io);
    try finished.wait(io);

    try expectActive(&preopen, 0);
    try std.testing.expectEqual(@as(usize, 1), preopen.test_hooks.walk_starts.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), preopen.test_hooks.walk_completions.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), preopen.test_hooks.walk_cancellations.load(.acquire));
}

test "preopen - cancel stops a gated walk and frees it" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var preopen = Preopen.init(io, allocator);
    defer preopen.deinit();

    var started: std.Io.Event = .unset;
    var gate: std.Io.Event = .unset;
    var cancelled: std.Io.Event = .unset;
    preopen.test_hooks.walk_started = &started;
    preopen.test_hooks.walk_gate = &gate;
    preopen.test_hooks.walk_cancelled = &cancelled;

    const id = workspaceId(1);
    try preopen.enqueue(allocator, id, "file:///workspace/a");
    try requireConcurrency(&preopen);
    try started.wait(io);
    try expectActive(&preopen, 1);

    preopen.cancel(workspaceId(99));
    try expectActive(&preopen, 1);

    preopen.cancel(id);
    // `cancel` only sets the token; the task owns the cleanup.
    try expectActive(&preopen, 1);

    gate.set(io);
    try cancelled.wait(io);

    try expectActive(&preopen, 0);
    try std.testing.expectEqual(@as(usize, 1), preopen.test_hooks.walk_cancellations.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), preopen.test_hooks.walk_completions.load(.acquire));
}

test "preopen - duplicate enqueue does not clobber the live walk" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var preopen = Preopen.init(io, allocator);
    defer preopen.deinit();

    var started: std.Io.Event = .unset;
    var gate: std.Io.Event = .unset;
    var finished: std.Io.Event = .unset;
    preopen.test_hooks.walk_started = &started;
    preopen.test_hooks.walk_gate = &gate;
    preopen.test_hooks.walk_finished = &finished;

    const id = workspaceId(1);
    try preopen.enqueue(allocator, id, "file:///workspace/first");
    try requireConcurrency(&preopen);
    try started.wait(io);

    try preopen.enqueue(allocator, id, "file:///workspace/second");
    try expectActive(&preopen, 1);
    try std.testing.expectEqual(@as(usize, 1), preopen.test_hooks.walk_starts.load(.acquire));

    gate.set(io);
    try finished.wait(io);

    try expectActive(&preopen, 0);
    try std.testing.expectEqual(@as(usize, 1), preopen.test_hooks.walk_completions.load(.acquire));
}

test "preopen - enqueue allocation failure leaves no registry entry" {
    const allocator = std.testing.allocator;

    var preopen = Preopen.init(std.testing.io, allocator);
    defer preopen.deinit();

    // The walk allocation fails.
    try std.testing.expectError(
        error.OutOfMemory,
        preopen.enqueue(std.testing.failing_allocator, workspaceId(1), "file:///workspace/a"),
    );
    try expectActive(&preopen, 0);

    // The URI copy fails after the walk allocation succeeded.
    var failing: std.testing.FailingAllocator = .init(allocator, .{ .fail_index = 1 });
    try std.testing.expectError(
        error.OutOfMemory,
        preopen.enqueue(failing.allocator(), workspaceId(1), "file:///workspace/a"),
    );
    try expectActive(&preopen, 0);

    try std.testing.expectEqual(@as(usize, 0), preopen.test_hooks.walk_starts.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), preopen.test_hooks.walk_skips.load(.acquire));
}

test "preopen - concurrency unavailable skips cleanly" {
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    const allocator = std.testing.allocator;

    var preopen = Preopen.init(io, allocator);
    defer preopen.deinit();

    try preopen.enqueue(allocator, workspaceId(1), "file:///workspace/a");
    try std.testing.expectEqual(@as(usize, 0), preopen.activeCount());
    try std.testing.expectEqual(@as(usize, 1), preopen.test_hooks.walk_skips.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), preopen.test_hooks.walk_starts.load(.acquire));
}

test "preopen - deinit cancels a gated walk and drains the registry" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var preopen = Preopen.init(io, allocator);

    var started: std.Io.Event = .unset;
    var gate: std.Io.Event = .unset;
    var cancelled: std.Io.Event = .unset;
    preopen.test_hooks.walk_started = &started;
    preopen.test_hooks.walk_gate = &gate;
    preopen.test_hooks.walk_cancelled = &cancelled;

    try preopen.enqueue(allocator, workspaceId(1), "file:///workspace/a");
    if (preopen.test_hooks.walk_skips.load(.acquire) != 0) {
        preopen.deinit();
        return error.SkipZigTest;
    }
    try started.wait(io);

    preopen.deinit();
    try cancelled.wait(io);

    try std.testing.expectEqual(@as(usize, 1), preopen.test_hooks.walk_cancellations.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), preopen.test_hooks.walk_completions.load(.acquire));
}
