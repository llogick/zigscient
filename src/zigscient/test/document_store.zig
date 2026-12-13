//! Document-store invariants that are not observable through the LSP loop:
//! mutex discipline (map access under lock) and handle lifetime (retire, don't free).

const std = @import("std");
const ls_kit = @import("ls-kit");

const context = @import("harness/context.zig");

test "DocumentStore - refresh serializes on the store mutex" {
    const server = try context.createServer(null);
    defer server.destroy();

    const io = std.testing.io;
    var holder: MutexHolder = .{ .store = &server.document_store, .io = io };
    server.wait_group.async(io, MutexHolder.run, .{&holder});

    // If the task ran inline there is no concurrency to observe (single-threaded
    // Io); the assertion below would be meaningless.
    if (holder.finished.load(.acquire)) return error.SkipZigTest;

    while (!holder.locked.load(.acquire)) std.atomic.spinLoopHint();

    const start = std.Io.Timestamp.now(io, .awake);
    const removed = try server.document_store.refreshDocumentFromFileSystem(
        "file:///nonexistent/refresh.zig",
        true,
    );
    const elapsed_ns = std.Io.Timestamp.now(io, .awake).nanoseconds - start.nanoseconds;

    try std.testing.expect(!removed);
    // Without the mutex the lookup would return immediately while the holder is
    // still sleeping. `wait_group` workers mutate the same map.
    try std.testing.expect(elapsed_ns >= 20 * std.time.ns_per_ms);

    try server.wait_group.await(io);
}

const MutexHolder = struct {
    store: *ls_kit.DocumentStore,
    io: std.Io,
    locked: std.atomic.Value(bool) = .init(false),
    finished: std.atomic.Value(bool) = .init(false),

    fn run(self: *MutexHolder) std.Io.Cancelable!void {
        defer self.finished.store(true, .release);

        try self.store.mutex.lock(self.io);
        defer self.store.mutex.unlock(self.io);

        self.locked.store(true, .release);
        try self.io.sleep(.fromMilliseconds(50), .awake);
    }
};

test "DocumentStore - deleting a handle retires it instead of freeing it" {
    const server = try context.createServer(null);
    defer server.destroy();

    const store = &server.document_store;
    const uri = "file:///nonexistent/retired.zig";
    try store.openLspSyncedDocument(uri, "pub fn main() void {}\n");

    const handle = store.getHandle(uri) orelse return error.MissingHandle;
    // What `closeDocumentHandler` does: the document is no longer synced over
    // the LSP protocol, so a watched-files deletion may now remove it.
    _ = handle.setLspSynced(false);

    try std.testing.expect(try store.refreshDocumentFromFileSystem(uri, true));
    try std.testing.expect(store.getHandle(uri) == null);

    // The handle (and its URI key) stays allocated so an in-flight
    // `wait_group` task holding `*Handle` cannot use-after-free.
    try std.testing.expectEqual(@as(usize, 1), store.retired_handles.items.len);
    try std.testing.expectEqualStrings(uri, store.retired_handles.items[0].uri);
}
