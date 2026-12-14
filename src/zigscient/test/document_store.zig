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

test "DocumentStore - lazy load does not load build config; didOpen does" {
    if (!ls_kit.DocumentStore.supports_build_system) return error.SkipZigTest;

    const server = try context.createServer(null);
    defer server.destroy();
    const store = &server.document_store;
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    // A real `build.zig` above a document, so the lazy-load cascade has something
    // to find. The store resolves documents through absolute paths and the test
    // cwd lives under `.zig-cache`, so derive the tmp dir's absolute path from
    // cwd (tmpDir creates `.zig-cache/tmp/<sub>` beneath it).
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(cwd);
    const tmp_abs = try std.fs.path.join(allocator, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    defer allocator.free(tmp_abs);

    try tmp.dir.writeFile(io, .{
        .sub_path = "build.zig",
        .data =
        \\pub fn build(b: *std.Build) {}
        \\
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "a.zig",
        .data =
        \\pub const x: i32 = 1;
        \\
        ,
    });

    const a_path = try std.fs.path.join(allocator, &.{ tmp_abs, "a.zig" });
    defer allocator.free(a_path);
    const a_uri = try ls_kit.uri_util.fromPath(allocator, a_path);
    defer allocator.free(a_uri);

    // Lazy (non-synced) load of a document under a `build.zig` must not load the
    // build configuration. Drain `store.wait_group` (where the load triggers are
    // queued) repeatedly: the cascade nests (handle-load queues build-file load).
    _ = try store.getOrLoadHandle(a_uri);
    for (0..4) |_| try store.wait_group.await(io);

    // Use the store's own computed build.zig uri so the lookup matches exactly;
    // dupe it because the handle is replaced by the later didOpen.
    const build_zig_uri = blk: {
        const handle = store.getHandle(a_uri) orelse return error.MissingHandle;
        break :blk try allocator.dupe(u8, handle.closest_build_file_uri orelse return error.NoBuildZig);
    };
    defer allocator.free(build_zig_uri);
    try std.testing.expect(store.getBuildFile(build_zig_uri) == null);

    // Opening the same document (LspSync'd) loads the build configuration — even
    // though it was lazily loaded first, so the trigger must fire on the sync path.
    try store.openLspSyncedDocument(a_uri, "pub const x: i32 = 2;\n");
    for (0..4) |_| try store.wait_group.await(io);

    try std.testing.expect(store.getBuildFile(build_zig_uri) != null);
}
