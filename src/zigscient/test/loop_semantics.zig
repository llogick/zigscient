//! End-to-end tests for `Server.loop`, driven through `harness/loop.zig`.
//!
//! These cover what the `sendRequestSync`-based harness cannot: the dispatch
//! policy (what runs on the loop thread, what is drained, what is dropped) and
//! the writes the loop performs itself.

const std = @import("std");
const ls_kit = @import("ls-kit");

const LoopHarness = @import("harness/loop.zig").LoopHarness;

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

test "loop - initialize, didOpen, shutdown, exit" {
    const harness = try LoopHarness.init();
    defer harness.deinit();

    try harness.enqueue(initialize_json);
    try harness.enqueue(initialized_json);
    try harness.enqueue(
        \\{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"file:///nonexistent/loop-test.zig","languageId":"zig","version":1,"text":"pub fn main() void {}\n"}}}
    );
    try harness.enqueue(shutdown_json);
    try harness.enqueue(exit_json);

    try harness.run();

    try std.testing.expectEqual(ls_kit.Server.Status.exiting_success, harness.server.status);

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

/// Starts a task when `initialize` (serialized, and dispatched while the status
/// is still `.uninitialized`, so no reader lane exists yet) is read, and records
/// whether that task had run by the time the loop read the *next* message. The
/// loop must drain in-flight work before handling `initialize`.
const SerializedDrainProbe = struct {
    harness: *LoopHarness,
    task_ran: std.atomic.Value(bool) = .init(false),
    task_ran_when_next_message_read: std.atomic.Value(bool) = .init(false),

    fn onRead(ctx: *anyopaque, json: []const u8) void {
        const self: *SerializedDrainProbe = @ptrCast(@alignCast(ctx));
        if (std.mem.indexOf(u8, json, "\"initialize\"") != null) {
            self.harness.server.wait_group.async(self.harness.io, SerializedDrainProbe.work, .{self});
        } else if (std.mem.indexOf(u8, json, "\"initialized\"") != null) {
            // Reading the next message means the loop finished the previous one,
            // drain included.
            self.task_ran_when_next_message_read.store(self.task_ran.load(.acquire), .release);
        }
    }

    fn work(self: *SerializedDrainProbe) std.Io.Cancelable!void {
        self.harness.io.sleep(.fromMilliseconds(10), .awake) catch return error.Canceled;
        self.task_ran.store(true, .release);
    }
};

test "loop - serialized messages drain in-flight work first" {
    const harness = try LoopHarness.init();
    defer harness.deinit();

    var probe: SerializedDrainProbe = .{ .harness = harness };
    harness.transport.on_read = &SerializedDrainProbe.onRead;
    harness.transport.on_read_ctx = &probe;

    try harness.enqueue(initialize_json);
    try harness.enqueue(initialized_json);
    try harness.enqueue(shutdown_json);
    try harness.enqueue(exit_json);

    try harness.run();

    try std.testing.expectEqual(ls_kit.Server.Status.exiting_success, harness.server.status);
    try std.testing.expect(probe.task_ran.load(.acquire));
    // Without the `wait_group` drain this is false: the loop would read
    // `initialized` while the task was still sleeping.
    try std.testing.expect(probe.task_ran_when_next_message_read.load(.acquire));
}

/// Starts a task when a serialized message that will drain is read, and records
/// whether the message *read ahead* during that drain had already been processed
/// when the task ran. The draining message is a no-op; the parked message is a
/// `didOpen` whose document handle is observable.
const ReadAheadProbe = struct {
    harness: *LoopHarness,
    uri: []const u8,
    parked_message_processed_early: std.atomic.Value(bool) = .init(false),

    fn onRead(ctx: *anyopaque, json: []const u8) void {
        const self: *ReadAheadProbe = @ptrCast(@alignCast(ctx));
        if (std.mem.indexOf(u8, json, "\"workspace/didChangeWatchedFiles\"") == null) return;
        self.harness.server.wait_group.async(self.harness.io, ReadAheadProbe.work, .{self});
    }

    fn work(self: *ReadAheadProbe) std.Io.Cancelable!void {
        self.harness.io.sleep(.fromMilliseconds(50), .awake) catch return error.Canceled;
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
    harness.transport.on_read = &ReadAheadProbe.onRead;
    harness.transport.on_read_ctx = &probe;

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
    // The reader lane read `didOpen` during the drain, but must not act on it
    // until the drain ends: without the `wait_group` drain the task would run
    // after `didOpen` was applied and this would be true.
    try std.testing.expect(!probe.parked_message_processed_early.load(.acquire));
    // The read-ahead message was processed afterwards, not dropped.
    try std.testing.expect(harness.server.document_store.getHandle(drain_open_uri) != null);
}

/// A task that starts when `shutdown` is read and finishes well after the
/// response. It writes through the raw transport (never gated, so its position in
/// the transcript is observable), through the server path and through the
/// document store's progress path (both gated, so both must be dropped).
const PostShutdownTask = struct {
    harness: *LoopHarness,

    fn onRead(ctx: *anyopaque, json: []const u8) void {
        const self: *PostShutdownTask = @ptrCast(@alignCast(ctx));
        if (std.mem.indexOf(u8, json, "\"shutdown\"") == null) return;
        self.harness.server.wait_group.async(self.harness.io, PostShutdownTask.work, .{self});
    }

    fn work(self: *PostShutdownTask) std.Io.Cancelable!void {
        // Long enough that a draining `shutdown` would have answered first.
        self.harness.io.sleep(.fromMilliseconds(50), .awake) catch return error.Canceled;

        const marker =
            \\{"jsonrpc":"2.0","method":"$/teardown-marker"}
        ;
        self.harness.transport.transport.writeJsonMessage(self.harness.io, marker) catch {};

        // Server-path notification: gated in `server/transport.zig`.
        if (ls_kit.transport.sendToClientNotification(self.harness.server, "window/logMessage", ls_kit.lsp.types.window.LogMessageParams{
            .type = .Log,
            .message = "written after shutdown",
        })) |json_message| {
            self.harness.allocator.free(json_message);
        } else |_| {}

        // What an in-flight `comp.update` would do when it finishes: a progress
        // notification about work the client no longer cares about. Gated in
        // `DocumentStore.sendMessageToClient`.
        const store = &self.harness.server.document_store;
        if (store.notifyProgressStart(.config_progress, "written after shutdown")) |token| {
            store.notifyProgressEnd(token, .success);
        }
    }
};

test "loop - shutdown does not wait for in-flight work and drops late output" {
    const harness = try LoopHarness.init();
    defer harness.deinit();

    harness.server.document_store.lsp_capabilities.supports_work_done_progress = true;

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
    // through the server and the document store were both dropped.
    try std.testing.expectEqual(@as(?usize, null), try harness.notificationIndex("window/logMessage"));
    try std.testing.expectEqual(@as(?usize, null), try harness.notificationIndex("$/progress"));
    try std.testing.expectEqual(@as(?usize, null), try harness.notificationIndex("window/workDoneProgress/create"));
    try std.testing.expectEqual(@as(usize, 3), harness.outboundCount());
}

/// Starts a task when a serialized message that will drain is read. The task
/// records itself through the raw transport (never gated) after 100 ms, so its
/// position relative to a response written during that drain is observable.
const PreemptProbe = struct {
    harness: *LoopHarness,

    fn onRead(ctx: *anyopaque, json: []const u8) void {
        const self: *PreemptProbe = @ptrCast(@alignCast(ctx));
        if (std.mem.indexOf(u8, json, "\"workspace/didChangeWatchedFiles\"") == null) return;
        self.harness.server.wait_group.async(self.harness.io, PreemptProbe.work, .{self});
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

    var probe: PreemptProbe = .{ .harness = harness };
    harness.transport.on_read = &PreemptProbe.onRead;
    harness.transport.on_read_ctx = &probe;

    try harness.enqueue(initialize_json);
    try harness.enqueue(initialized_json);
    try harness.enqueue(did_change_watched_files_json);
    try harness.enqueue(shutdown_json);
    try harness.enqueue(exit_json);

    try harness.run();

    try std.testing.expectEqual(ls_kit.Server.Status.exiting_success, harness.server.status);

    // The drain started when `didChangeWatchedFiles` was read. Without the
    // reader lane, `shutdown` is not even read until the 100 ms drain ends, so
    // its response would follow the marker.
    const shutdown_response = (try harness.responseIndex(2)) orelse
        return error.MissingShutdownResponse;
    const marker = (try harness.notificationIndex("$/drain-marker")) orelse
        return error.MissingDrainMarker;
    try std.testing.expect(shutdown_response < marker);
}

test "loop - shutdown is answered behind a request burst during a drain" {
    const harness = try LoopHarness.init();
    defer harness.deinit();

    var probe: PreemptProbe = .{ .harness = harness };
    harness.transport.on_read = &PreemptProbe.onRead;
    harness.transport.on_read_ctx = &probe;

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

    const shutdown_response = (try harness.responseIndex(2)) orelse
        return error.MissingShutdownResponse;
    const marker = (try harness.notificationIndex("$/drain-marker")) orelse
        return error.MissingDrainMarker;
    try std.testing.expect(shutdown_response < marker);
}

test "loop - shutdown is answered behind a backlog of serialized messages" {
    const harness = try LoopHarness.init();
    defer harness.deinit();

    var probe: PreemptProbe = .{ .harness = harness };
    harness.transport.on_read = &PreemptProbe.onRead;
    harness.transport.on_read_ctx = &probe;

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

    const shutdown_response = (try harness.responseIndex(2)) orelse
        return error.MissingShutdownResponse;
    const marker = (try harness.notificationIndex("$/drain-marker")) orelse
        return error.MissingDrainMarker;
    try std.testing.expect(shutdown_response < marker);
}

/// Starts a task when `shutdown` is read, so the task is in flight when a
/// message *after* shutdown is read. The task records itself through the raw
/// transport (never gated), making its position in the transcript observable.
const RejectProbe = struct {
    harness: *LoopHarness,

    fn onRead(ctx: *anyopaque, json: []const u8) void {
        const self: *RejectProbe = @ptrCast(@alignCast(ctx));
        if (std.mem.indexOf(u8, json, "\"shutdown\"") == null) return;
        self.harness.server.wait_group.async(self.harness.io, RejectProbe.work, .{self});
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

    var probe: RejectProbe = .{ .harness = harness };
    harness.transport.on_read = &RejectProbe.onRead;
    harness.transport.on_read_ctx = &probe;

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
    try std.testing.expect(std.mem.indexOf(u8, rejected_message, "\"error\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, rejected_message, "-32600") != null);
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

/// Records how many `workspace/configuration` requests had been written when the
/// configuration *response* was read. Reading the response means the loop is
/// about to handle it. (The read may happen on the reader lane, but still before
/// the response is handled, which is what matters here.)
const ConfigurationProbe = struct {
    harness: *LoopHarness,
    requests_when_response_read: usize = 0,

    fn onRead(ctx: *anyopaque, json: []const u8) void {
        const self: *ConfigurationProbe = @ptrCast(@alignCast(ctx));
        if (std.mem.indexOf(u8, json, "\"i_haz_configuration\"") == null) return;
        self.requests_when_response_read = self.harness.countByMethod("workspace/configuration") catch return;
    }
};

test "loop - configuration requests are coalesced" {
    const harness = try LoopHarness.init();
    defer harness.deinit();

    var probe: ConfigurationProbe = .{ .harness = harness };
    harness.transport.on_read = &ConfigurationProbe.onRead;
    harness.transport.on_read_ctx = &probe;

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
    // The two changes arrived while the initial request was still unanswered, so
    // neither of them may have produced a request of its own.
    try std.testing.expectEqual(@as(usize, 1), probe.requests_when_response_read);
    // ...and exactly one follow-up is sent in response, so the total is two.
    // One request per change would have made this three, and no follow-up one.
    try std.testing.expectEqual(@as(usize, 2), try harness.countByMethod("workspace/configuration"));
}
