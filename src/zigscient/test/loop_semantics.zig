//! End-to-end tests for `Server.loop`, driven through `harness/loop.zig`.
//!
//! These cover what the `sendRequestSync`-based harness cannot: the blocking
//! policy, the drain before blocking messages, and the writes the loop
//! performs itself.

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

    // `initialize` and `shutdown` are requests (blocking, answered by the loop
    // thread); `initialized`, `didOpen` and `exit` are notifications.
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

const SlowTask = struct {
    harness: *LoopHarness,

    /// Starts the in-flight task when the `shutdown` request is read, i.e.
    /// exactly when the loop is about to drain before handling it.
    fn onRead(ctx: *anyopaque, json: []const u8) void {
        const self: *SlowTask = @ptrCast(@alignCast(ctx));
        if (std.mem.indexOf(u8, json, "\"shutdown\"") == null) return;
        self.harness.server.wait_group.async(self.harness.io, SlowTask.work, .{self});
    }

    fn work(self: *SlowTask) std.Io.Cancelable!void {
        // Bias the race: a drain that does not wait would answer `shutdown`
        // before this task gets a chance to write.
        self.harness.io.sleep(.fromMilliseconds(10), .awake) catch return error.Canceled;

        const notification =
            \\{"jsonrpc":"2.0","method":"window/logMessage","params":{"type":3,"message":"in-flight task finished"}}
        ;
        self.harness.server.transport.?.writeJsonMessage(self.harness.io, notification) catch {};
    }
};

test "loop - blocking messages wait for in-flight work" {
    const harness = try LoopHarness.init();
    defer harness.deinit();

    var slow_task: SlowTask = .{ .harness = harness };
    harness.transport.on_read = &SlowTask.onRead;
    harness.transport.on_read_ctx = &slow_task;

    try harness.enqueue(initialize_json);
    try harness.enqueue(initialized_json);
    try harness.enqueue(shutdown_json);
    try harness.enqueue(exit_json);

    try harness.run();

    try std.testing.expectEqual(ls_kit.Server.Status.exiting_success, harness.server.status);

    const notification = (try harness.notificationIndex("window/logMessage")) orelse
        return error.MissingInFlightNotification;
    const response = (try harness.responseIndex(2)) orelse
        return error.MissingShutdownResponse;

    // The drain must have waited for the task: its write lands before the
    // shutdown response.
    try std.testing.expect(notification < response);
}
