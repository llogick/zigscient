//! End-to-end tests for `Server.loop`, driven through `harness/loop.zig`.
//!
//! These cover what the `sendRequestSync`-based harness cannot: the dispatch
//! policy (what runs on the loop thread, what is drained, what is dropped) and
//! the writes the loop performs itself.
//!
//! The reader lane is the only reader, from before the first
//! message on, so `on_read` fires ahead of the loop and probes that used it as
//! "the loop is about to process X" moved to the comptime-gated dispatch hook
//! on `Server`. The fast-path promptness tests and the lifecycle test hold the
//! lane at its `shutdown` read with `LaneGate` and release it from the target
//! message's dispatch, so they measure the drain and the real publication, not
//! a race with the lane's read-ahead. Probe tasks spawn with
//! `wait_group.concurrent` (never `async`, which can run inline and make the
//! drain assertions vacuous); `ConcurrencyUnavailable` is a test failure.

const std = @import("std");
const assert = std.safety.assert;
const ls_kit = @import("ls-kit");

const LoopHarness = @import("harness/loop.zig").LoopHarness;
const DispatchEvent = ls_kit.Server.DispatchEvent;

const initialize_json =
    \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{}}}
;
const initialized_json =
    \\{"jsonrpc":"2.0","method":"initialized","params":{}}
;
const shutdown_json =
    \\{"jsonrpc":"2.0","id":2,"method":"shutdown"}
;
const exit_json =
    \\{"jsonrpc":"2.0","method":"exit"}
;
/// Serialized, and it does nothing with an empty change list: a convenient
/// in-flight-work barrier that produces no output of its own.
const did_change_watched_files_json =
    \\{"jsonrpc":"2.0","method":"workspace/didChangeWatchedFiles","params":{"changes":[]}}
;
/// Unknown concurrent requests, the shape VS Code sends after a `didChange`.
/// They are `.other`, so they are dispatched concurrently (and answered as
/// unknown methods); the tests only care that they sit in the reader lane's
/// FIFO and are never dispatched on the loop.
const burst_request_1_json =
    \\{"jsonrpc":"2.0","id":10,"method":"textDocument/readAheadBurstOne","params":{}}
;
const burst_request_2_json =
    \\{"jsonrpc":"2.0","id":11,"method":"textDocument/readAheadBurstTwo","params":{}}
;
const burst_request_3_json =
    \\{"jsonrpc":"2.0","id":12,"method":"textDocument/readAheadBurstThree","params":{}}
;
/// The message read ahead by the lane in "a message read ahead waits for the
/// serialized drain"; its handle is the observable side effect.
const drain_open_uri = "file:///nonexistent/drain-read-ahead.zig";
const drain_open_json =
    \\{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"file:///nonexistent/drain-read-ahead.zig","languageId":"zig","version":1,"text":"pub fn main() void {}\n"}}}
;

/// Holds the reader lane at its `shutdown` read (transport `on_read`, before
/// the lane parses the message) until the test releases it from the dispatch
/// hook of the message that must be processed first. By then
/// `initializedHandler` has completed, so `initialized_observed` is set and
/// the lane fast-paths `shutdown` at receipt — during the drain the target
/// message's dispatch starts. The bounded wait makes a broken test fail
/// instead of hanging.
///
/// A pre-set bit is not an option here: the lane could then answer `shutdown`
/// before the loop dispatches the target message, and D8a would discard that
/// queued message (`MissingDrainMarker`) or skip its handler (`didOpen`).
const LaneGate = struct {
    io: std.Io,
    release: std.Io.Event = .unset,
    timed_out: std.atomic.Value(bool) = .init(false),

    const bounded = std.Io.Timeout{ .duration = .{
        .raw = .fromMilliseconds(10_000),
        .clock = .awake,
    } };

    fn hold(self: *LaneGate) void {
        self.release.waitTimeout(self.io, bounded) catch {
            self.timed_out.store(true, .release);
        };
    }

    fn open(self: *LaneGate) void {
        self.release.set(self.io);
    }
};

/// Records the reader lane's shutdown decisions (the decision hook) so the
/// promptness and lifecycle tests can assert the fast path was actually
/// exercised. Last decision: -1 none, 0 false, 1 true.
const ShutdownDecisionLog = struct {
    last_fast_path: std.atomic.Value(i8) = .init(-1),

    fn onShutdownDecision(ctx: *anyopaque, fast_path: bool) void {
        const self: *ShutdownDecisionLog = @ptrCast(@alignCast(ctx));
        self.last_fast_path.store(if (fast_path) 1 else 0, .release);
    }
};

fn methodName(event: DispatchEvent) ?[]const u8 {
    return switch (event) {
        .method => |name| name,
        else => null,
    };
}

test "loop - initialize, didOpen, shutdown, exit" {
    const harness = try LoopHarness.init();
    defer harness.deinit();

    // Hold the lane at its `shutdown` read until `didOpen` is dispatched, so
    // the queued `didOpen` is processed (D8a cannot discard it) and the lane's
    // fast path runs against the real publication — not a pre-set bit.
    var gate: LaneGate = .{ .io = harness.io };
    var probe: LifecycleProbe = .{ .harness = harness, .gate = &gate };
    var decision: ShutdownDecisionLog = .{};
    harness.transport.on_read = &LifecycleProbe.onRead;
    harness.transport.on_read_ctx = &probe;
    harness.server.test_hooks.on_dispatch = &LifecycleProbe.onDispatch;
    harness.server.test_hooks.on_dispatch_ctx = &probe;
    harness.server.test_hooks.on_shutdown_decision = &ShutdownDecisionLog.onShutdownDecision;
    harness.server.test_hooks.on_shutdown_decision_ctx = &decision;

    try harness.enqueue(initialize_json);
    try harness.enqueue(initialized_json);
    try harness.enqueue(
        \\{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"file:///nonexistent/loop-test.zig","languageId":"zig","version":1,"text":"pub fn main() void {}\n"}}}
    );
    try harness.enqueue(shutdown_json);
    try harness.enqueue(exit_json);

    try harness.run();

    try std.testing.expectEqual(ls_kit.Server.Status.exiting_success, harness.server.status);
    try std.testing.expect(!gate.timed_out.load(.acquire));
    try std.testing.expectEqual(@as(i8, 1), decision.last_fast_path.load(.acquire));

    // `initialize` and `shutdown` are requests (answered by the loop thread);
    // `initialized`, `didOpen` and `exit` are notifications.
    try std.testing.expectEqual(@as(usize, 2), harness.outboundCount());

    const initialize_response = (try harness.responseIndex(1)) orelse
        return error.MissingInitializeResponse;
    const shutdown_response = (try harness.responseIndex(2)) orelse
        return error.MissingShutdownResponse;
    try std.testing.expect(initialize_response < shutdown_response);

    // `didOpen` ran before the loop stopped and registered the document.
    try std.testing.expect(
        harness.server.document_store.getHandle("file:///nonexistent/loop-test.zig") != null,
    );
}

/// Holds the lane at its `shutdown` read and releases it at the dispatch of
/// `textDocument/didOpen`, so the queued `didOpen` is processed before D8a can
/// discard it and the lane's fast path is exercised by the real publication.
const LifecycleProbe = struct {
    harness: *LoopHarness,
    gate: *LaneGate,

    fn onRead(ctx: *anyopaque, json: []const u8) void {
        const self: *LifecycleProbe = @ptrCast(@alignCast(ctx));
        if (std.mem.find(u8, json, "\"shutdown\"") == null) return;
        self.gate.hold();
    }

    fn onDispatch(ctx: *anyopaque, event: DispatchEvent) void {
        const self: *LifecycleProbe = @ptrCast(@alignCast(ctx));
        const name = methodName(event) orelse return;
        if (!std.mem.eql(u8, name, "textDocument/didOpen")) return;
        self.gate.open();
    }
};

/// Starts a 50 ms task at the dispatch of a cheap serialized sentinel (empty
/// `workspace/didChangeWatchedFiles`) and records whether the task had run by
/// the time the loop dispatched the *next* message. The loop must drain
/// in-flight work before handling a serialized message; without the drain the
/// next dispatch precedes the task. The sleep dominates the sentinel handler,
/// so the assertion is not vacuous.
const SerializedDrainProbe = struct {
    harness: *LoopHarness,
    armed: bool = false,
    task_ran: std.atomic.Value(bool) = .init(false),
    task_ran_when_next_dispatch: std.atomic.Value(bool) = .init(false),
    spawn_failed: bool = false,

    fn onDispatch(ctx: *anyopaque, event: DispatchEvent) void {
        const self: *SerializedDrainProbe = @ptrCast(@alignCast(ctx));
        const name = methodName(event) orelse return;
        if (!self.armed) {
            if (!std.mem.eql(u8, name, "workspace/didChangeWatchedFiles")) return;
            self.armed = true;
            self.harness.server.wait_group.concurrent(self.harness.io, work, .{self}) catch {
                self.spawn_failed = true;
            };
        } else {
            // The previous serialized message's drain must have ended before
            // this dispatch: without it, the task is still sleeping here.
            self.task_ran_when_next_dispatch.store(self.task_ran.load(.acquire), .release);
        }
    }

    fn work(self: *SerializedDrainProbe) std.Io.Cancelable!void {
        self.harness.io.sleep(.fromMilliseconds(50), .awake) catch return error.Canceled;
        self.task_ran.store(true, .release);
    }
};

test "loop - serialized messages drain in-flight work first" {
    const harness = try LoopHarness.init();
    defer harness.deinit();

    var probe: SerializedDrainProbe = .{ .harness = harness };
    harness.server.test_hooks.on_dispatch = &SerializedDrainProbe.onDispatch;
    harness.server.test_hooks.on_dispatch_ctx = &probe;

    try harness.enqueue(initialize_json);
    try harness.enqueue(initialized_json);
    try harness.enqueue(did_change_watched_files_json);
    try harness.enqueue(exit_json);

    try harness.run();

    try std.testing.expectEqual(ls_kit.Server.Status.exiting_failure, harness.server.status);
    try std.testing.expect(!probe.spawn_failed);
    try std.testing.expect(probe.task_ran.load(.acquire));
    // Without the `wait_group` drain this is false: the loop would dispatch
    // `exit` while the task was still sleeping.
    try std.testing.expect(probe.task_ran_when_next_dispatch.load(.acquire));
}

/// Starts a 50 ms task at the dispatch of the draining
/// `workspace/didChangeWatchedFiles` (not at its read: the lane reads ahead),
/// and records whether the message *read ahead* during that drain had already
/// been processed when the task ran. The draining message is a no-op; the
/// parked message is a `didOpen` whose document handle is observable.
const ReadAheadProbe = struct {
    harness: *LoopHarness,
    uri: []const u8,
    task_ran: std.atomic.Value(bool) = .init(false),
    parked_message_processed_early: std.atomic.Value(bool) = .init(false),
    spawn_failed: bool = false,

    fn onDispatch(ctx: *anyopaque, event: DispatchEvent) void {
        const self: *ReadAheadProbe = @ptrCast(@alignCast(ctx));
        const name = methodName(event) orelse return;
        if (!std.mem.eql(u8, name, "workspace/didChangeWatchedFiles")) return;
        self.harness.server.wait_group.concurrent(self.harness.io, work, .{self}) catch {
            self.spawn_failed = true;
        };
    }

    fn work(self: *ReadAheadProbe) std.Io.Cancelable!void {
        self.harness.io.sleep(.fromMilliseconds(50), .awake) catch return error.Canceled;
        // Before the check, so a task cancelled at loop exit (no drain) fails
        // the assertion instead of passing it vacuously.
        self.task_ran.store(true, .release);
        self.parked_message_processed_early.store(
            self.harness.server.document_store.getHandle(self.uri) != null,
            .release,
        );
    }
};

test "loop - a message read ahead waits for the serialized drain" {
    const harness = try LoopHarness.init();
    defer harness.deinit();

    var probe: ReadAheadProbe = .{ .harness = harness, .uri = drain_open_uri };
    harness.server.test_hooks.on_dispatch = &ReadAheadProbe.onDispatch;
    harness.server.test_hooks.on_dispatch_ctx = &probe;

    try harness.enqueue(initialize_json);
    try harness.enqueue(initialized_json);
    try harness.enqueue(did_change_watched_files_json);
    try harness.enqueue(drain_open_json);
    // End with `exit` rather than `shutdown`: a `shutdown` here is answered by
    // the reader lane and the queued `didOpen` is discarded by D8a, which is a
    // different property. This test is about ordering during the drain.
    try harness.enqueue(exit_json);

    try harness.run();

    try std.testing.expectEqual(ls_kit.Server.Status.exiting_failure, harness.server.status);
    try std.testing.expect(!probe.spawn_failed);
    // The task must have run for the check below to mean anything: without the
    // `wait_group` drain the loop exits and cancels it before it runs, which
    // this guards.
    try std.testing.expect(probe.task_ran.load(.acquire));
    // The reader lane read `didOpen` during the drain, but must not act on it
    // until the drain ends: without the `wait_group` drain the task would run
    // after `didOpen` was applied and this would be true.
    try std.testing.expect(!probe.parked_message_processed_early.load(.acquire));
    // The read-ahead message was processed afterwards, not dropped.
    try std.testing.expect(harness.server.document_store.getHandle(drain_open_uri) != null);
}

/// A task that starts when `shutdown` is read and finishes well after the
/// response. It writes through the raw transport (never gated, so its position in
/// the transcript is observable), through the server path, through the document
/// store's progress path, and through the diagnostics publish path (the last
/// three gated, so all must be dropped).
const PostShutdownTask = struct {
    harness: *LoopHarness,

    fn onRead(ctx: *anyopaque, json: []const u8) void {
        const self: *PostShutdownTask = @ptrCast(@alignCast(ctx));
        if (std.mem.find(u8, json, "\"shutdown\"") == null) return;
        // The lane must spawn the task before it answers `shutdown`: the
        // response must not wait for the task, but the task is in flight when
        // the answer is written.
        self.harness.server.wait_group.concurrent(self.harness.io, work, .{self}) catch {
            // No task, no marker: the transcript assertions fail.
        };
    }

    fn work(self: *PostShutdownTask) std.Io.Cancelable!void {
        // Long enough that a draining `shutdown` would have answered first.
        self.harness.io.sleep(.fromMilliseconds(50), .awake) catch return error.Canceled;

        const marker =
            \\{"jsonrpc":"2.0","method":"$/teardown-marker"}
        ;
        self.harness.transport.transport.writeJsonMessage(self.harness.io, marker) catch {};

        // Server-path notification: gated in the `ClientChannel`.
        ls_kit.transport.sendToClientNotification(&self.harness.server.channel, "window/logMessage", ls_kit.lsp.types.window.LogMessageParams{
            .type = .Log,
            .message = "written after shutdown",
        }) catch {};

        // What an in-flight `comp.update` would do when it finishes: a progress
        // notification about work the client no longer cares about. Gated in
        // `ClientChannel`.
        var guard = self.harness.server.progress.start(.config_progress, "written after shutdown");
        guard.status = .success;
        guard.end();

        // What a diagnostics collection finishing after the fact would do:
        // publish its queued files. The gate is already set, so the channel
        // drops the publish per write. The map takes ownership of the key.
        const uri = self.harness.allocator.dupe(u8, "file:///after-shutdown.zig") catch return;
        self.harness.server.diagnostics_collection.outdated_files.put(
            self.harness.allocator,
            uri,
            {},
        ) catch {
            self.harness.allocator.free(uri);
        };
        self.harness.server.diagnostics_collection.publishDiagnostics() catch {};
    }
};

test "loop - shutdown does not wait for in-flight work and drops late output" {
    const harness = try LoopHarness.init();
    defer harness.deinit();

    harness.server.progress.supports_work_done_progress = true;
    // Pre-set the bit: the lane must answer `shutdown` at receipt even if the
    // loop has not dispatched `initialized` yet — the response must not wait
    // for the drain. (The later serialized `exit` drains the task, so its
    // marker is written.)
    harness.server.setInitializedObserved(true);

    var task: PostShutdownTask = .{ .harness = harness };
    harness.transport.on_read = &PostShutdownTask.onRead;
    harness.transport.on_read_ctx = &task;

    try harness.enqueue(initialize_json);
    try harness.enqueue(initialized_json);
    try harness.enqueue(shutdown_json);
    try harness.enqueue(exit_json);

    try harness.run();

    try std.testing.expectEqual(ls_kit.Server.Status.exiting_success, harness.server.status);
    try std.testing.expect(harness.server.clientWritesClosed());

    // `shutdown` answered without waiting: the response was written before the
    // task's marker, which is only possible because the loop did not drain.
    const shutdown_response = (try harness.responseIndex(2)) orelse
        return error.MissingShutdownResponse;
    const marker = (try harness.notificationIndex("$/teardown-marker")) orelse
        return error.MissingTeardownMarker;
    try std.testing.expect(shutdown_response < marker);

    // Nothing else reached the client: the notifications the same task sent
    // through the server, the document store, and the diagnostics collection
    // were all dropped.
    try std.testing.expectEqual(@as(?usize, null), try harness.notificationIndex("window/logMessage"));
    try std.testing.expectEqual(@as(?usize, null), try harness.notificationIndex("$/progress"));
    try std.testing.expectEqual(@as(?usize, null), try harness.notificationIndex("window/workDoneProgress/create"));
    try std.testing.expectEqual(@as(?usize, null), try harness.notificationIndex("textDocument/publishDiagnostics"));
    try std.testing.expectEqual(@as(usize, 3), harness.outboundCount());
}

// Diagnostics publishing is gated per write: with the gate open, queued
// files reach the wire; once the gate is set — what `shutdown` does — the
// channel drops them, so a shutdown landing mid-publish drops every
// remaining file instead of publishing it.
test "diagnostics publish respects the shutdown gate" {
    const harness = try LoopHarness.init();
    defer harness.deinit();

    const collection = &harness.server.diagnostics_collection;
    // The map owns its keys: they must be heap-allocated.
    try collection.outdated_files.put(harness.allocator, try harness.allocator.dupe(u8, "file:///before-shutdown.zig"), {});

    // Gate open: the queued diagnostics reach the wire.
    try collection.publishDiagnostics();
    try std.testing.expectEqual(@as(usize, 1), try harness.countByMethod("textDocument/publishDiagnostics"));

    // Gate set: the channel's per-write check drops the publish.
    harness.server.client_writes_closed.store(true, .release);
    try collection.outdated_files.put(harness.allocator, try harness.allocator.dupe(u8, "file:///after-shutdown.zig"), {});
    try collection.publishDiagnostics();
    try std.testing.expectEqual(@as(usize, 1), try harness.countByMethod("textDocument/publishDiagnostics"));
}

/// Starts a 100 ms task at the dispatch of the first draining
/// `workspace/didChangeWatchedFiles` (not at its read: the lane reads ahead),
/// and holds the lane at its `shutdown` read until that dispatch via `gate`,
/// so the drain — not a race — is what the promptness assertion measures. The
/// task records itself through the raw transport (never gated), so its position
/// relative to the `shutdown` response written during the drain is observable.
const PreemptProbe = struct {
    harness: *LoopHarness,
    gate: *LaneGate,
    spawned: bool = false,
    spawn_failed: bool = false,

    fn onRead(ctx: *anyopaque, json: []const u8) void {
        const self: *PreemptProbe = @ptrCast(@alignCast(ctx));
        if (std.mem.find(u8, json, "\"shutdown\"") == null) return;
        self.gate.hold();
    }

    fn onDispatch(ctx: *anyopaque, event: DispatchEvent) void {
        const self: *PreemptProbe = @ptrCast(@alignCast(ctx));
        const name = methodName(event) orelse return;
        if (!std.mem.eql(u8, name, "workspace/didChangeWatchedFiles")) return;
        if (self.spawned) return;
        self.spawned = true;
        // Release the lane: by this dispatch `initializedHandler` has
        // completed, so the lane fast-paths `shutdown` at receipt — during the
        // drain this dispatch is about to start.
        self.gate.open();
        self.harness.server.wait_group.concurrent(self.harness.io, work, .{self}) catch {
            self.spawn_failed = true;
        };
    }

    fn work(self: *PreemptProbe) std.Io.Cancelable!void {
        self.harness.io.sleep(.fromMilliseconds(100), .awake) catch return error.Canceled;

        const marker =
            \\{"jsonrpc":"2.0","method":"$/drain-marker"}
        ;
        self.harness.transport.transport.writeJsonMessage(self.harness.io, marker) catch {};
    }
};

test "loop - shutdown is answered while a serialized drain is in progress" {
    const harness = try LoopHarness.init();
    defer harness.deinit();

    var gate: LaneGate = .{ .io = harness.io };
    var probe: PreemptProbe = .{ .harness = harness, .gate = &gate };
    var decision: ShutdownDecisionLog = .{};
    harness.transport.on_read = &PreemptProbe.onRead;
    harness.transport.on_read_ctx = &probe;
    harness.server.test_hooks.on_dispatch = &PreemptProbe.onDispatch;
    harness.server.test_hooks.on_dispatch_ctx = &probe;
    harness.server.test_hooks.on_shutdown_decision = &ShutdownDecisionLog.onShutdownDecision;
    harness.server.test_hooks.on_shutdown_decision_ctx = &decision;

    try harness.enqueue(initialize_json);
    try harness.enqueue(initialized_json);
    try harness.enqueue(did_change_watched_files_json);
    try harness.enqueue(shutdown_json);
    try harness.enqueue(exit_json);

    try harness.run();

    try std.testing.expectEqual(ls_kit.Server.Status.exiting_success, harness.server.status);
    try std.testing.expect(!gate.timed_out.load(.acquire));
    try std.testing.expect(!probe.spawn_failed);
    // The lane was held until the drain's message was dispatched, so the fast
    // path ran: the decision hook saw it.
    try std.testing.expectEqual(@as(i8, 1), decision.last_fast_path.load(.acquire));

    // The drain started when `didChangeWatchedFiles` was dispatched. Without
    // the reader lane, `shutdown` is not even read until the 100 ms drain ends,
    // so its response would follow the marker.
    const shutdown_response = (try harness.responseIndex(2)) orelse
        return error.MissingShutdownResponse;
    const marker = (try harness.notificationIndex("$/drain-marker")) orelse
        return error.MissingDrainMarker;
    try std.testing.expect(shutdown_response < marker);
}

test "loop - shutdown is answered behind a request burst during a drain" {
    const harness = try LoopHarness.init();
    defer harness.deinit();

    var gate: LaneGate = .{ .io = harness.io };
    var probe: PreemptProbe = .{ .harness = harness, .gate = &gate };
    harness.transport.on_read = &PreemptProbe.onRead;
    harness.transport.on_read_ctx = &probe;
    harness.server.test_hooks.on_dispatch = &PreemptProbe.onDispatch;
    harness.server.test_hooks.on_dispatch_ctx = &probe;

    try harness.enqueue(initialize_json);
    try harness.enqueue(initialized_json);
    try harness.enqueue(did_change_watched_files_json);
    // The real client's follow-up burst, all read into the lane's FIFO while
    // the drain runs; `shutdown` is behind them and must still be answered
    // during the drain.
    try harness.enqueue(burst_request_1_json);
    try harness.enqueue(burst_request_2_json);
    try harness.enqueue(burst_request_3_json);
    try harness.enqueue(shutdown_json);
    try harness.enqueue(exit_json);

    try harness.run();

    try std.testing.expectEqual(ls_kit.Server.Status.exiting_success, harness.server.status);
    try std.testing.expect(!gate.timed_out.load(.acquire));
    try std.testing.expect(!probe.spawn_failed);

    const shutdown_response = (try harness.responseIndex(2)) orelse
        return error.MissingShutdownResponse;
    const marker = (try harness.notificationIndex("$/drain-marker")) orelse
        return error.MissingDrainMarker;
    try std.testing.expect(shutdown_response < marker);
}

test "loop - shutdown is answered behind a backlog of serialized messages" {
    const harness = try LoopHarness.init();
    defer harness.deinit();

    var gate: LaneGate = .{ .io = harness.io };
    var probe: PreemptProbe = .{ .harness = harness, .gate = &gate };
    harness.transport.on_read = &PreemptProbe.onRead;
    harness.transport.on_read_ctx = &probe;
    harness.server.test_hooks.on_dispatch = &PreemptProbe.onDispatch;
    harness.server.test_hooks.on_dispatch_ctx = &probe;

    try harness.enqueue(initialize_json);
    try harness.enqueue(initialized_json);
    // Rapid typing: several serialized messages, each of which would drain on
    // its own. A one-message-per-drain read-ahead would leave `shutdown` behind
    // every one of these drains; the lane reads it into the queue at receipt.
    try harness.enqueue(did_change_watched_files_json);
    try harness.enqueue(did_change_watched_files_json);
    try harness.enqueue(did_change_watched_files_json);
    try harness.enqueue(shutdown_json);
    try harness.enqueue(exit_json);

    try harness.run();

    try std.testing.expectEqual(ls_kit.Server.Status.exiting_success, harness.server.status);
    try std.testing.expect(!gate.timed_out.load(.acquire));
    try std.testing.expect(!probe.spawn_failed);

    const shutdown_response = (try harness.responseIndex(2)) orelse
        return error.MissingShutdownResponse;
    const marker = (try harness.notificationIndex("$/drain-marker")) orelse
        return error.MissingDrainMarker;
    try std.testing.expect(shutdown_response < marker);
}

/// Starts a 100 ms task when the loop takes the `.shutdown` marker (the lane
/// consumed the `shutdown` message itself, so the loop never sees it), so the
/// task is in flight when a message *after* shutdown is read. The task records
/// itself through the raw transport (never gated), making its position in the
/// transcript observable.
const RejectProbe = struct {
    harness: *LoopHarness,

    fn onDispatch(ctx: *anyopaque, event: DispatchEvent) void {
        const self: *RejectProbe = @ptrCast(@alignCast(ctx));
        switch (event) {
            .shutdown => {},
            else => return,
        }
        self.harness.server.wait_group.concurrent(self.harness.io, work, .{self}) catch {
            // No task, no marker: the transcript assertions fail.
        };
    }

    fn work(self: *RejectProbe) std.Io.Cancelable!void {
        self.harness.io.sleep(.fromMilliseconds(100), .awake) catch return error.Canceled;

        const marker =
            \\{"jsonrpc":"2.0","method":"$/drain-marker"}
        ;
        self.harness.transport.transport.writeJsonMessage(self.harness.io, marker) catch {};
    }
};

test "loop - a message read after shutdown is rejected without draining" {
    const harness = try LoopHarness.init();
    defer harness.deinit();

    // Pre-set the bit: the lane fast-paths `shutdown` at receipt and the loop
    // only sees its marker, which is where the probe triggers.
    harness.server.setInitializedObserved(true);

    var probe: RejectProbe = .{ .harness = harness };
    harness.server.test_hooks.on_dispatch = &RejectProbe.onDispatch;
    harness.server.test_hooks.on_dispatch_ctx = &probe;

    try harness.enqueue(initialize_json);
    try harness.enqueue(initialized_json);
    try harness.enqueue(shutdown_json);
    // A second `initialize` is a serialized request that `validateMessage`
    // rejects once the status is `.shutdown`. With validation at receipt the
    // error response is written immediately; with validation in the serialized
    // handler the loop would first drain the 100ms task and the marker would
    // come first.
    try harness.enqueue(
        \\{"jsonrpc":"2.0","id":3,"method":"initialize","params":{"capabilities":{}}}
    );
    try harness.enqueue(exit_json);

    try harness.run();

    try std.testing.expectEqual(ls_kit.Server.Status.exiting_success, harness.server.status);

    const rejected = (try harness.responseIndex(3)) orelse
        return error.MissingRejectedResponse;
    const marker = (try harness.notificationIndex("$/drain-marker")) orelse
        return error.MissingDrainMarker;
    try std.testing.expect(rejected < marker);

    const rejected_message = harness.outbound(rejected);
    try std.testing.expect(std.mem.find(u8, rejected_message, "\"error\"") != null);
    try std.testing.expect(std.mem.find(u8, rejected_message, "-32600") != null);
}

const configuration_capabilities_json =
    \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{"workspace":{"configuration":true,"didChangeConfiguration":{"dynamicRegistration":true}}}}}
;
/// Push-model change: the server is expected to pull the new values.
const did_change_configuration_json =
    \\{"jsonrpc":"2.0","method":"workspace/didChangeConfiguration","params":{"settings":null}}
;
/// Answers with an empty object, so every setting stays unset and resolving is a
/// no-op: this test is about the request count, not about resolution.
const configuration_response_json =
    \\{"jsonrpc":"2.0","id":"i_haz_configuration","result":[{}]}
;

/// Counts how many `workspace/configuration` requests had been written when the
/// loop dispatched the configuration *response* (the dispatch hook): the
/// loop is about to handle it, which is what the coalescing property is about.
const ConfigurationProbe = struct {
    harness: *LoopHarness,
    requests_when_response_dispatched: usize = 0,
    count_failed: bool = false,

    fn onDispatch(ctx: *anyopaque, event: DispatchEvent) void {
        const self: *ConfigurationProbe = @ptrCast(@alignCast(ctx));
        const id = switch (event) {
            .response_id => |id| id,
            else => return,
        };
        if (!std.mem.eql(u8, id, "i_haz_configuration")) return;
        const count = self.harness.countByMethod("workspace/configuration") catch {
            self.count_failed = true;
            return;
        };
        self.requests_when_response_dispatched = count;
    }
};

test "loop - configuration requests are coalesced" {
    const harness = try LoopHarness.init();
    defer harness.deinit();

    var probe: ConfigurationProbe = .{ .harness = harness };
    harness.server.test_hooks.on_dispatch = &ConfigurationProbe.onDispatch;
    harness.server.test_hooks.on_dispatch_ctx = &probe;

    try harness.enqueue(configuration_capabilities_json);
    try harness.enqueue(initialized_json);
    try harness.enqueue(did_change_configuration_json);
    try harness.enqueue(did_change_configuration_json);
    try harness.enqueue(configuration_response_json);
    // `exit` without `shutdown` (the failure path) ends the loop without
    // preempting the response: a `shutdown` here would be read ahead and answered
    // during the response's drain, closing the write gate before the follow-up
    // request is sent, which is correct but not what this test measures.
    try harness.enqueue(exit_json);

    try harness.run();

    try std.testing.expectEqual(ls_kit.Server.Status.exiting_failure, harness.server.status);
    try std.testing.expect(!probe.count_failed);
    // The two changes arrived while the initial request was still unanswered, so
    // neither of them may have produced a request of its own.
    try std.testing.expectEqual(@as(usize, 1), probe.requests_when_response_dispatched);
    // ...and exactly one follow-up is sent in response, so the total is two.
    // One request per change would have made this three, and no follow-up one.
    try std.testing.expectEqual(@as(usize, 2), try harness.countByMethod("workspace/configuration"));
}

/// Gate-order test (deterministic pre-bit path): the lane reads `shutdown`
/// before `initializedHandler` has run, so it queues the request without
/// answering. The dispatch hook at `initialized` waits (bounded) for the
/// decision hook before the handler runs, so the loop cannot publish the bit
/// first; the lane is not held — read-ahead does the rest. The loop's
/// `workspace/configuration` request (sent by `initializedHandler`) must then
/// precede the shutdown response written by the loop's own handler later.
const GateOrderProbe = struct {
    harness: *LoopHarness,
    decision_seen: std.Io.Event = .unset,
    fast_path: std.atomic.Value(i8) = .init(-1),
    wait_failed: bool = false,

    fn onDispatch(ctx: *anyopaque, event: DispatchEvent) void {
        const self: *GateOrderProbe = @ptrCast(@alignCast(ctx));
        const name = methodName(event) orelse return;
        if (!std.mem.eql(u8, name, "initialized")) return;
        // Wait for the lane's shutdown decision before the handler runs: the
        // handler's exit publishes the bit, and the lane must decide first.
        self.decision_seen.waitTimeout(self.harness.io, .{ .duration = .{
            .raw = .fromMilliseconds(10_000),
            .clock = .awake,
        } }) catch {
            self.wait_failed = true;
        };
    }

    fn onShutdownDecision(ctx: *anyopaque, fast_path: bool) void {
        const self: *GateOrderProbe = @ptrCast(@alignCast(ctx));
        self.fast_path.store(if (fast_path) 1 else 0, .release);
        self.decision_seen.set(self.harness.io);
    }
};

test "loop - a shutdown read before the bit is queued behind bounded startup work" {
    const harness = try LoopHarness.init();
    defer harness.deinit();

    var probe: GateOrderProbe = .{ .harness = harness };
    harness.server.test_hooks.on_dispatch = &GateOrderProbe.onDispatch;
    harness.server.test_hooks.on_dispatch_ctx = &probe;
    harness.server.test_hooks.on_shutdown_decision = &GateOrderProbe.onShutdownDecision;
    harness.server.test_hooks.on_shutdown_decision_ctx = &probe;

    try harness.enqueue(configuration_capabilities_json);
    try harness.enqueue(initialized_json);
    try harness.enqueue(shutdown_json);
    try harness.enqueue(exit_json);

    try harness.run();

    try std.testing.expectEqual(ls_kit.Server.Status.exiting_success, harness.server.status);
    try std.testing.expect(!probe.wait_failed);
    // The lane decided before `initializedHandler` ran: no fast path, the
    // request sits in the FIFO and is answered by the loop's handler.
    try std.testing.expectEqual(@as(i8, 0), probe.fast_path.load(.acquire));

    const config_request = (try harness.notificationIndex("workspace/configuration")) orelse
        return error.MissingConfigurationRequest;
    const shutdown_response = (try harness.responseIndex(2)) orelse
        return error.MissingShutdownResponse;
    try std.testing.expect(config_request < shutdown_response);
}

/// Publication timing: with the configuration-capable `initialize`, the
/// test-only bit is checked from the outbound-write hook when
/// `workspace/configuration` is written: it must still be false (the handler's
/// exit `defer` has not run), and true after the loop. This catches publishing
/// at the top of `initializedHandler`.
const PublicationProbe = struct {
    harness: *LoopHarness,
    observed_at_configuration_write: std.atomic.Value(i8) = .init(-1),

    fn onWrite(ctx: *anyopaque, json: []const u8) void {
        const self: *PublicationProbe = @ptrCast(@alignCast(ctx));
        if (std.mem.find(u8, json, "\"workspace/configuration\"") == null) return;
        self.observed_at_configuration_write.store(
            if (self.harness.server.initializedObserved()) 1 else 0,
            .release,
        );
    }
};

test "loop - initialized_observed is published at handler exit, not before the configuration request" {
    const harness = try LoopHarness.init();
    defer harness.deinit();

    var probe: PublicationProbe = .{ .harness = harness };
    harness.transport.on_write = &PublicationProbe.onWrite;
    harness.transport.on_write_ctx = &probe;

    try harness.enqueue(configuration_capabilities_json);
    try harness.enqueue(initialized_json);
    try harness.enqueue(exit_json);

    try harness.run();

    try std.testing.expectEqual(ls_kit.Server.Status.exiting_failure, harness.server.status);
    // The `defer` has not run when the configuration request is written (it
    // runs at `initializedHandler` exit, after it); publishing at the top of
    // the handler would make this 1.
    try std.testing.expectEqual(@as(i8, 0), probe.observed_at_configuration_write.load(.acquire));
    // ...and is published by the time the loop has returned.
    try std.testing.expect(harness.server.initializedObserved());
}

// Forces `initializedHandler` to fail after it has set `.initialized`, at
// the first allocation of workspace activation: a failing allocator swapped
// in for the server, which `Workspace.activate` allocates its path-
// conversion arena from (the registered workspace folder makes activation
// the handler's first work). The `defer` publication must still run — that
// is the point of the defer. Transport write errors are swallowed by the
// `server/transport.zig` front-ends, so they cannot force this; the
// allocator seam can.
test "initialized - handler failure still publishes initialized_observed" {
    const harness = try LoopHarness.init();
    defer harness.deinit();
    const server = harness.server;
    const arena = harness.arena.allocator();

    const init_params_json =
        \\{"capabilities":{"workspace":{"configuration":true,"didChangeConfiguration":{"dynamicRegistration":true}}},"workspaceFolders":[{"uri":"file:///does-not-exist","name":"does-not-exist"}]}
    ;
    const init_params = try std.json.parseFromSliceLeaky(
        ls_kit.lsp.types.InitializeParams,
        arena,
        init_params_json,
        .{ .ignore_unknown_fields = true },
    );

    // Drive `initialize` directly (no loop): the status becomes `.initializing`.
    _ = try server.sendRequestSync(arena, "initialize", init_params);

    // Fail the handler's first activation allocation.
    const saved_allocator = server.allocator;
    server.allocator = std.testing.failing_allocator;
    const result = server.sendNotificationSync(arena, "initialized", .{});
    server.allocator = saved_allocator;

    try std.testing.expectError(error.OutOfMemory, result);
    // The status was set before the failure, and the `defer` published even
    // though the handler returned an error.
    try std.testing.expectEqual(ls_kit.Server.Status.initialized, server.status);
    try std.testing.expect(server.initializedObserved());
}

/// Starts a 100 ms task at the dispatch of the serialized sentinel. The drain
/// gives the reader lane time to read ahead and apply the `$/cancelRequest`
/// before the loop pops the request it cancels — that head start is the
/// determinism of the acceptance test below, not a race. No shutdown read
/// gate: the test ends with `exit`, and P3 shares the hook without adding
/// shutdown-specific steps to it.
const CancelDrainProbe = struct {
    harness: *LoopHarness,
    spawn_failed: bool = false,

    fn onDispatch(ctx: *anyopaque, event: DispatchEvent) void {
        const self: *CancelDrainProbe = @ptrCast(@alignCast(ctx));
        const name = methodName(event) orelse return;
        if (!std.mem.eql(u8, name, "workspace/didChangeWatchedFiles")) return;
        self.harness.server.wait_group.concurrent(self.harness.io, work, .{self}) catch {
            self.spawn_failed = true;
        };
    }

    fn work(self: *CancelDrainProbe) std.Io.Cancelable!void {
        self.harness.io.sleep(.fromMilliseconds(100), .awake) catch return error.Canceled;
    }
};

const cancel_hover_json =
    \\{"jsonrpc":"2.0","id":42,"method":"textDocument/hover","params":{"textDocument":{"uri":"file:///nonexistent/cancel-test.zig"},"position":{"line":0,"character":0}}}
;
const cancel_request_json =
    \\{"jsonrpc":"2.0","method":"$/cancelRequest","params":{"id":42}}
;

// Cancellation acceptance: a request cancelled at receipt is answered `RequestCancelled`
// and never spawned; an un-cancelled control request on the same queue runs
// and answers normally. `requests_dispatched` counts exactly the control
// requests.
//
// Recipe: `initialize`, `initialized`, the serialized sentinel that starts the
// 100 ms drain, a hover on a nonexistent document (known `.concurrent`
// request: it would run → `result: null`; skipped → error), `$/cancelRequest`
// for it, an un-cancelled control hover (id 43: exercises the worker path and
// the reporter's token removal, whose leak the `destroy` teardown assertion
// would catch), and **`exit`** — not `shutdown`: a `shutdown` read during the
// drain is answered at receipt by the lane, and the shutdown-backlog discard would then discard the
// queued hovers before they can be answered — correct teardown behavior, but
// not what this test measures.
//
// Teeth: disable the lane-side apply and the cancelled hover is popped
// after the drain and spawned before the queued cancel notification is handled,
// so the counter is 2 and this fails even if the post-handler verdict happens
// to win the response race. Remove the loop-side verdict alone and the
// cancelled hover is spawned: the counter is 2, and its response is decided by
// the race the counter was added to pin down. Remove the reporter's removal
// and the control's token leaks into `destroy`'s teardown assertion.
test "loop - a request cancelled at receipt is answered without being dispatched" {
    const harness = try LoopHarness.init();
    defer harness.deinit();

    var probe: CancelDrainProbe = .{ .harness = harness };
    harness.server.test_hooks.on_dispatch = &CancelDrainProbe.onDispatch;
    harness.server.test_hooks.on_dispatch_ctx = &probe;

    try harness.enqueue(initialize_json);
    try harness.enqueue(initialized_json);
    try harness.enqueue(did_change_watched_files_json);
    try harness.enqueue(cancel_hover_json);
    try harness.enqueue(cancel_request_json);
    try harness.enqueue(
        \\{"jsonrpc":"2.0","id":43,"method":"textDocument/hover","params":{"textDocument":{"uri":"file:///nonexistent/cancel-test-control.zig"},"position":{"line":0,"character":0}}}
    );
    try harness.enqueue(exit_json);

    try harness.run();

    try std.testing.expect(!probe.spawn_failed);
    try std.testing.expectEqual(ls_kit.Server.Status.exiting_failure, harness.server.status);

    // Only the control hover was spawned: the cancelled one was skipped on the
    // loop thread before dispatch.
    try std.testing.expectEqual(@as(usize, 1), harness.server.requests_dispatched);

    // The cancelled request's response is the cancellation, not the result.
    const cancelled_response = (try harness.responseIndex(42)) orelse
        return error.MissingHoverResponse;
    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        harness.allocator,
        harness.outbound(cancelled_response),
        .{},
    );
    defer parsed.deinit();
    const error_object = parsed.value.object.get("error") orelse
        return error.MissingErrorObject;
    const code = error_object.object.get("code") orelse
        return error.MissingErrorCode;
    try std.testing.expectEqual(
        @as(i64, @backingInt(ls_kit.lsp.types.LSPErrorCodes.RequestCancelled)),
        code.integer,
    );

    // The control answered normally: a `result` field, no `error`.
    const control_response = (try harness.responseIndex(43)) orelse
        return error.MissingControlResponse;
    var control_parsed = try std.json.parseFromSlice(
        std.json.Value,
        harness.allocator,
        harness.outbound(control_response),
        .{},
    );
    defer control_parsed.deinit();
    try std.testing.expect(control_parsed.value.object.contains("result"));
    try std.testing.expect(!control_parsed.value.object.contains("error"));

    // Nothing is published for either request: feature requests are read-only
    // and produce no diagnostics.
    try std.testing.expectEqual(
        @as(usize, 0),
        try harness.countByMethod("textDocument/publishDiagnostics"),
    );
}

// The post-handler cancellation verdict at the seam: a cancel during a running
// handler is hard to make deterministic through real dispatch, so this
// exercises `processMessage` directly. Same hover request, two tokens: the
// un-cancelled control runs the handler and writes the (null) result; the
// pre-cancelled token answers `error.RequestCancelled` after the handler ran
// and writes nothing.
test "seam - processMessage answers RequestCancelled for a cancelled token" {
    const harness = try LoopHarness.init();
    defer harness.deinit();

    // The handler must run *before* the cancellation verdict: a cancelled request is
    // not short-circuited, the client just gets the error instead of the
    // result. Without this probe the test would still pass if the token were
    // checked before `sendRequestSync`, because the error and the missing
    // response are identical.
    const HandlerProbe = struct {
        calls: usize = 0,

        fn onHandler(ctx: *anyopaque, method: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            assert(std.mem.eql(u8, method, "textDocument/hover"));
            self.calls += 1;
        }
    };
    var handler_probe: HandlerProbe = .{};
    harness.server.test_hooks.on_handler = &HandlerProbe.onHandler;
    harness.server.test_hooks.on_handler_ctx = &handler_probe;

    // Control: no token, the handler runs and its (null) result is written.
    {
        var arena: std.heap.ArenaAllocator = .init(harness.allocator);
        defer arena.deinit();
        try ls_kit.Server.testProcessMessage(
            harness.server,
            arena.allocator(),
            cancel_hover_json,
            null,
        );
    }
    try std.testing.expectEqual(@as(usize, 1), handler_probe.calls);

    // Cancelled: registered and cancelled through the table — the real path —
    // then the verdict must fire instead of writing the response.
    {
        var arena: std.heap.ArenaAllocator = .init(harness.allocator);
        defer arena.deinit();
        const token = harness.server.cancel_table.register(
            arena.allocator(),
            .{ .number = 42 },
            "textDocument/hover",
        ) orelse return error.TokenRegistrationFailed;
        harness.server.cancel_table.cancel(.{ .number = 42 });
        try std.testing.expectError(
            error.RequestCancelled,
            ls_kit.Server.testProcessMessage(harness.server, arena.allocator(), cancel_hover_json, token),
        );
        // Leave the table empty for `destroy`'s teardown assertion.
        harness.server.cancel_table.remove(token);
    }
    // The handler ran for the cancelled request too; only the response was
    // replaced by the error.
    try std.testing.expectEqual(@as(usize, 2), handler_probe.calls);

    // Only the control wrote a response.
    try std.testing.expectEqual(@as(usize, 1), harness.outboundCount());
}
