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

/// Starts a task as soon as the message that must wait for it is read, and
/// records whether that task had already run when the *next* message was read.
const DrainProbe = struct {
    harness: *LoopHarness,
    task_ran: std.atomic.Value(bool) = .init(false),
    task_ran_when_next_message_read: std.atomic.Value(bool) = .init(false),

    fn onRead(ctx: *anyopaque, json: []const u8) void {
        const self: *DrainProbe = @ptrCast(@alignCast(ctx));
        if (std.mem.indexOf(u8, json, "\"workspace/didChangeWatchedFiles\"") != null) {
            self.harness.server.wait_group.async(self.harness.io, DrainProbe.work, .{self});
        } else if (std.mem.indexOf(u8, json, "\"shutdown\"") != null) {
            // Reading the next message means the loop finished the previous one,
            // drain included.
            self.task_ran_when_next_message_read.store(self.task_ran.load(.acquire), .release);
        }
    }

    fn work(self: *DrainProbe) std.Io.Cancelable!void {
        self.harness.io.sleep(.fromMilliseconds(10), .awake) catch return error.Canceled;
        self.task_ran.store(true, .release);
    }
};

test "loop - serialized messages drain in-flight work first" {
    const harness = try LoopHarness.init();
    defer harness.deinit();

    var probe: DrainProbe = .{ .harness = harness };
    harness.transport.on_read = &DrainProbe.onRead;
    harness.transport.on_read_ctx = &probe;

    try harness.enqueue(initialize_json);
    try harness.enqueue(initialized_json);
    try harness.enqueue(did_change_watched_files_json);
    try harness.enqueue(shutdown_json);
    try harness.enqueue(exit_json);

    try harness.run();

    try std.testing.expectEqual(ls_kit.Server.Status.exiting_success, harness.server.status);
    try std.testing.expect(probe.task_ran.load(.acquire));
    // Without the `wait_group` drain this is false: the task would still be
    // sleeping when the loop moved on.
    try std.testing.expect(probe.task_ran_when_next_message_read.load(.acquire));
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

/// Records how many `workspace/configuration` requests had been written when a
/// given inbound message was read. Reading the response means the loop is about
/// to handle it, and reading `shutdown` means it has finished with it.
const ConfigurationProbe = struct {
    harness: *LoopHarness,
    requests_when_response_read: usize = 0,
    requests_when_shutdown_read: usize = 0,

    fn onRead(ctx: *anyopaque, json: []const u8) void {
        const self: *ConfigurationProbe = @ptrCast(@alignCast(ctx));
        const requests = self.harness.countByMethod("workspace/configuration") catch return;

        if (std.mem.indexOf(u8, json, "\"i_haz_configuration\"") != null) {
            self.requests_when_response_read = requests;
        } else if (std.mem.indexOf(u8, json, "\"shutdown\"") != null) {
            self.requests_when_shutdown_read = requests;
        }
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
    try harness.enqueue(shutdown_json);
    try harness.enqueue(exit_json);

    try harness.run();

    // The two changes arrived while the initial request was still unanswered, so
    // neither of them may have produced a request of its own.
    try std.testing.expectEqual(@as(usize, 1), probe.requests_when_response_read);
    // ...and exactly one follow-up is sent, after the response is handled.
    try std.testing.expectEqual(@as(usize, 2), probe.requests_when_shutdown_read);
    try std.testing.expectEqual(@as(usize, 2), try harness.countByMethod("workspace/configuration"));
}
