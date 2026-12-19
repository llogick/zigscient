const std = @import("std");
const ls_kit = @import("ls-kit");

const LoopHarness = @import("harness/loop.zig").LoopHarness;

const Workspace = ls_kit.Server.Workspace;
const WorkspaceStore = ls_kit.WorkspaceStore;
const WorkspaceId = WorkspaceStore.WorkspaceId;

/// A temp directory plus its absolute path, for tests that activate real
/// workspace folders (which require absolute fs paths).
const TempDir = struct {
    tmp: std.testing.TmpDir,
    abs_path: []u8,

    fn init(allocator: std.mem.Allocator) !TempDir {
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const cwd = try std.process.currentPathAlloc(io, allocator);
        defer allocator.free(cwd);
        const abs_path = try std.fs.path.join(allocator, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
        errdefer allocator.free(abs_path);
        return .{ .tmp = tmp, .abs_path = abs_path };
    }

    fn deinit(self: *TempDir, allocator: std.mem.Allocator) void {
        allocator.free(self.abs_path);
        self.tmp.cleanup();
    }

    fn uriFor(self: *TempDir, allocator: std.mem.Allocator, name: []const u8) ![]u8 {
        const path = try std.fs.path.join(allocator, &.{ self.abs_path, name });
        defer allocator.free(path);
        return try ls_kit.uri_util.fromPath(allocator, path);
    }

    fn writeFile(self: *TempDir, name: []const u8, data: []const u8) !void {
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = data });
    }
};

/// An allocator that fails every allocation whose index (0-based) falls in
/// `[fail_from, fail_until)` and lets every other allocation through,
/// including the ones after the induced failure. Unlike
/// `std.testing.FailingAllocator`, the failure is not sticky, so a later
/// workspace's activation can succeed after an earlier one failed.
///
/// The window must span more than one index when the failure targets an
/// allocation behind an `ArenaAllocator`: a failed amortized buffer request
/// makes the arena retry with an exact-fit size, so a single-index failure
/// gets absorbed by the fallback and never surfaces. Resizes pass through
/// and do not consume an index.
const FailNthAllocator = struct {
    inner: std.mem.Allocator,
    fail_from: usize,
    fail_until: usize,
    index: std.atomic.Value(usize) = .init(0),

    fn allocator(self: *FailNthAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    fn alloc(
        ctx: *anyopaque,
        len: usize,
        alignment: std.mem.Alignment,
        ra: usize,
    ) ?[*]u8 {
        const self: *FailNthAllocator = @ptrCast(@alignCast(ctx));
        const i = self.index.fetchAdd(1, .monotonic);
        if (i >= self.fail_from and i < self.fail_until) return null;
        return self.inner.rawAlloc(len, alignment, ra);
    }

    fn resize(
        ctx: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        ra: usize,
    ) bool {
        const self: *FailNthAllocator = @ptrCast(@alignCast(ctx));
        return self.inner.rawResize(memory, alignment, new_len, ra);
    }

    fn remap(
        ctx: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        ra: usize,
    ) ?[*]u8 {
        const self: *FailNthAllocator = @ptrCast(@alignCast(ctx));
        return self.inner.rawRemap(memory, alignment, new_len, ra);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *FailNthAllocator = @ptrCast(@alignCast(ctx));
        self.inner.rawFree(memory, alignment, ra);
    }
};

fn expectSame(expected: *Workspace, actual: *Workspace) !void {
    try std.testing.expectEqual(@intFromPtr(expected), @intFromPtr(actual));
}

fn expectValues(store: *const WorkspaceStore, expected: []const *Workspace) !void {
    const actual = store.values();
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |want, got| try expectSame(want, got);
}

test "workspace_store - register allocates only the record and URI" {
    const allocator = std.testing.allocator;
    const id: WorkspaceId = @fromBackingInt(7);
    const uri = "file:///workspace/a";

    var workspace = try Workspace.register(allocator, id, uri);
    defer workspace.deinit(allocator);

    try std.testing.expectEqual(id, workspace.id);
    try std.testing.expectEqualStrings(uri, workspace.uri);
    try std.testing.expect(@intFromPtr(workspace.uri.ptr) != @intFromPtr(uri.ptr));
    try std.testing.expect(workspace.buildFileUri() == null);
}

test "workspace_store - duplicate live URI returns the existing record without allocating" {
    const allocator = std.testing.allocator;
    var store: WorkspaceStore = .{};
    defer store.deinit(allocator);

    const first = try store.register(allocator, "file:///workspace/a");
    const first_id = first.id;

    // Same bytes in a separately allocated buffer, through an allocator that
    // fails on any allocation: the lookup must be content-based and must not
    // allocate an ID or a record.
    const equal_uri = try std.fmt.allocPrint(allocator, "file:///workspace/{s}", .{"a"});
    defer allocator.free(equal_uri);
    var failing: std.testing.FailingAllocator = .init(allocator, .{ .fail_index = 0 });
    try expectSame(first, try store.register(failing.allocator(), equal_uri));

    const next = try store.register(allocator, "file:///workspace/b");
    try std.testing.expectEqual(@as(usize, 2), store.len());
    try std.testing.expectEqual(@as(u32, 1), @backingInt(next.id) - @backingInt(first_id));
}

test "workspace_store - IDs are never reused after removal" {
    const allocator = std.testing.allocator;
    var store: WorkspaceStore = .{};
    defer store.deinit(allocator);

    const first = try store.register(allocator, "file:///workspace/a");
    const first_id = first.id;
    try std.testing.expect(store.byId(first_id) == first);

    try std.testing.expect(store.remove(allocator, "file:///workspace/a"));
    try std.testing.expectEqual(@as(usize, 0), store.len());
    try std.testing.expect(store.byId(first_id) == null);
    try std.testing.expect(!store.remove(allocator, "file:///workspace/a"));

    const readded = try store.register(allocator, "file:///workspace/a");
    try std.testing.expect(readded.id != first_id);
    try std.testing.expect(@backingInt(readded.id) > @backingInt(first_id));
}

test "workspace_store - values preserves insertion order across inserts and removals" {
    const allocator = std.testing.allocator;
    var store: WorkspaceStore = .{};
    defer store.deinit(allocator);

    const a = try store.register(allocator, "file:///workspace/a");
    const b = try store.register(allocator, "file:///workspace/b");
    const c = try store.register(allocator, "file:///workspace/c");
    const b_id = b.id;
    try expectValues(&store, &.{ a, b, c });

    // Growing the containers must not move records.
    for (0..16) |i| {
        var buf: [64]u8 = undefined;
        const uri = try std.fmt.bufPrint(&buf, "file:///workspace/extra{d}", .{i});
        _ = try store.register(allocator, uri);
    }
    try std.testing.expectEqual(@as(usize, 19), store.len());
    try expectSame(a, store.values()[0]);
    try expectSame(b, store.values()[1]);
    try expectSame(c, store.values()[2]);

    try std.testing.expect(store.remove(allocator, "file:///workspace/b"));
    try std.testing.expectEqual(@as(usize, 18), store.len());
    try expectSame(a, store.values()[0]);
    try expectSame(c, store.values()[1]);
    try std.testing.expect(store.find("file:///workspace/b") == null);
    try std.testing.expect(store.byId(b_id) == null);

    const d = try store.register(allocator, "file:///workspace/d");
    try expectSame(a, store.values()[0]);
    try expectSame(c, store.values()[1]);
    try expectSame(d, store.values()[18]);
}

test "workspace_store - single returns only a lone workspace" {
    const allocator = std.testing.allocator;
    var store: WorkspaceStore = .{};
    defer store.deinit(allocator);

    try std.testing.expect(store.single() == null);

    const a = try store.register(allocator, "file:///workspace/a");
    try expectSame(a, store.single().?);

    _ = try store.register(allocator, "file:///workspace/b");
    try std.testing.expect(store.single() == null);
}

test "workspace_store - reserve, assume-capacity registration, and rollback" {
    const allocator = std.testing.allocator;
    var store: WorkspaceStore = .{};
    defer store.deinit(allocator);

    try store.ensureUnusedCapacity(allocator, 3);
    const a = try store.registerAssumeCapacity(allocator, "file:///workspace/a");
    const b = try store.registerAssumeCapacity(allocator, "file:///workspace/b");
    const c = try store.registerAssumeCapacity(allocator, "file:///workspace/c");
    const c_id = c.id;
    try expectValues(&store, &.{ a, b, c });

    // A duplicate consumes no reserved room and appends nothing.
    try expectSame(a, try store.registerAssumeCapacity(allocator, "file:///workspace/a"));
    try expectValues(&store, &.{ a, b, c });

    // Roll back the appends made by the folder loop.
    store.removeLast(allocator);
    store.removeLast(allocator);
    try expectValues(&store, &.{a});
    try std.testing.expect(store.find("file:///workspace/b") == null);
    try std.testing.expect(store.find("file:///workspace/c") == null);

    const d = try store.registerAssumeCapacity(allocator, "file:///workspace/d");
    try expectValues(&store, &.{ a, d });
    try std.testing.expect(@backingInt(d.id) > @backingInt(c_id));
}

test "workspace_store - failed registration leaves no partial record" {
    const allocator = std.testing.allocator;
    var store: WorkspaceStore = .{};
    defer store.deinit(allocator);

    // Record allocation fails.
    var no_record: std.testing.FailingAllocator = .init(allocator, .{ .fail_index = 0 });
    try std.testing.expectError(
        error.OutOfMemory,
        store.register(no_record.allocator(), "file:///workspace/a"),
    );
    try std.testing.expectEqual(@as(usize, 0), store.len());
    try std.testing.expect(store.find("file:///workspace/a") == null);

    // URI allocation fails after the record was created.
    try store.ensureUnusedCapacity(allocator, 1);
    var no_uri: std.testing.FailingAllocator = .init(allocator, .{ .fail_index = 1 });
    try std.testing.expectError(
        error.OutOfMemory,
        store.registerAssumeCapacity(no_uri.allocator(), "file:///workspace/a"),
    );
    try std.testing.expectEqual(@as(usize, 0), store.len());
    try std.testing.expect(store.find("file:///workspace/a") == null);

    // The reserved capacity is still usable.
    const a = try store.registerAssumeCapacity(allocator, "file:///workspace/a");
    try expectValues(&store, &.{a});
}

test "workspace_store - deinit frees records and URIs" {
    const allocator = std.testing.allocator;
    var store: WorkspaceStore = .{};

    _ = try store.register(allocator, "file:///workspace/a");
    _ = try store.register(allocator, "file:///workspace/b");
    try std.testing.expect(store.remove(allocator, "file:///workspace/a"));
    store.deinit(allocator);
}

test "workspace_store - initialize registers folders without I/O, build loads, or walks" {
    const harness = try LoopHarness.init();
    defer harness.deinit();
    const server = harness.server;
    const arena = harness.arena.allocator();

    const init_params = try std.json.parseFromSliceLeaky(
        ls_kit.lsp.types.InitializeParams,
        arena,
        \\{"capabilities":{},"workspaceFolders":[{"uri":"file:///nonexistent-workspace","name":"nonexistent-workspace"}]}
    ,
        .{ .ignore_unknown_fields = true },
    );
    _ = try server.sendRequestSync(arena, "initialize", init_params);

    // Registration is alloc-only: the record exists with no build link, no
    // build document or source handle was created, and no walk started.
    const workspace = server.workspaces.find("file:///nonexistent-workspace").?;
    try std.testing.expect(workspace.buildFileUri() == null);
    try std.testing.expectEqual(ls_kit.Server.Status.initializing, server.status);
    try std.testing.expectEqual(@as(usize, 0), server.document_store.build_files.count());
    try std.testing.expectEqual(@as(usize, 0), server.document_store.handles.count());
    try std.testing.expectEqual(@as(usize, 0), server.preopen.test_hooks.walk_starts.load(.acquire));
}

test "workspace_store - activation creates the build document and enqueues one walk" {
    if (!ls_kit.DocumentStore.supports_build_system) return error.SkipZigTest;

    const harness = try LoopHarness.init();
    defer harness.deinit();
    const server = harness.server;
    const arena = harness.arena.allocator();
    const allocator = harness.allocator;

    var dir: TempDir = try .init(allocator);
    defer dir.deinit(allocator);
    try dir.writeFile("build.zig", "pub fn build(b: *std.Build) void {}\n");

    const ws_uri = try ls_kit.uri_util.fromPath(allocator, dir.abs_path);
    defer allocator.free(ws_uri);
    const build_uri = try dir.uriFor(allocator, "build.zig");
    defer allocator.free(build_uri);

    // The activation's configuration load is queued to the store's worker;
    // stop it so no build runner is spawned.
    server.document_store.test_hooks.config_worker_stop = true;
    server.document_store.settings.bss_check = .success;

    var started: std.Io.Event = .unset;
    server.preopen.test_hooks.walk_started = &started;

    const init_params_json = try std.fmt.allocPrint(
        allocator,
        "{{\"capabilities\":{{}},\"workspaceFolders\":[{{\"uri\":\"{s}\",\"name\":\"ws\"}}]}}",
        .{ws_uri},
    );
    defer allocator.free(init_params_json);
    const init_params = try std.json.parseFromSliceLeaky(
        ls_kit.lsp.types.InitializeParams,
        arena,
        init_params_json,
        .{ .ignore_unknown_fields = true },
    );
    _ = try server.sendRequestSync(arena, "initialize", init_params);
    _ = try server.sendNotificationSync(arena, "initialized", .{});

    if (server.preopen.test_hooks.walk_skips.load(.acquire) != 0) return error.SkipZigTest;
    try started.wait(std.testing.io);

    const workspace = server.workspaces.find(ws_uri).?;
    try std.testing.expectEqualStrings(build_uri, workspace.buildFileUri().?);
    try std.testing.expect(server.document_store.getBuildFile(build_uri) != null);
    try std.testing.expectEqual(@as(usize, 1), server.preopen.test_hooks.walk_starts.load(.acquire));
    try std.testing.expectEqual(ls_kit.Server.Status.initialized, server.status);
}

test "workspace_store - a repeated initialized does not re-activate a record" {
    if (!ls_kit.DocumentStore.supports_build_system) return error.SkipZigTest;

    const harness = try LoopHarness.init();
    defer harness.deinit();
    const server = harness.server;
    const arena = harness.arena.allocator();
    const allocator = harness.allocator;

    var dir: TempDir = try .init(allocator);
    defer dir.deinit(allocator);
    try dir.writeFile("build.zig", "pub fn build(b: *std.Build) void {}\n");

    const ws_uri = try ls_kit.uri_util.fromPath(allocator, dir.abs_path);
    defer allocator.free(ws_uri);
    const build_uri = try dir.uriFor(allocator, "build.zig");
    defer allocator.free(build_uri);

    // The activation's configuration load is queued to the store's worker;
    // stop it so no build runner is spawned.
    server.document_store.test_hooks.config_worker_stop = true;
    server.document_store.settings.bss_check = .success;

    var started: std.Io.Event = .unset;
    server.preopen.test_hooks.walk_started = &started;
    var finished: std.Io.Event = .unset;
    server.preopen.test_hooks.walk_finished = &finished;

    const init_params_json = try std.fmt.allocPrint(
        allocator,
        "{{\"capabilities\":{{}},\"workspaceFolders\":[{{\"uri\":\"{s}\",\"name\":\"ws\"}}]}}",
        .{ws_uri},
    );
    defer allocator.free(init_params_json);
    const init_params = try std.json.parseFromSliceLeaky(
        ls_kit.lsp.types.InitializeParams,
        arena,
        init_params_json,
        .{ .ignore_unknown_fields = true },
    );
    _ = try server.sendRequestSync(arena, "initialize", init_params);
    _ = try server.sendNotificationSync(arena, "initialized", .{});

    if (server.preopen.test_hooks.walk_skips.load(.acquire) != 0) return error.SkipZigTest;
    try started.wait(std.testing.io);
    // Let the first walk finish so the registry is empty: a repeat that
    // re-activates deterministically enqueues a second walk instead of
    // hitting the duplicate-live skip.
    try finished.wait(std.testing.io);

    // A replayed `initialized` passes validation and re-runs the activation
    // loop; the record must not enqueue another walk or overwrite its
    // committed link.
    _ = try server.sendNotificationSync(arena, "initialized", .{});

    try std.testing.expectEqual(@as(usize, 1), server.preopen.test_hooks.walk_starts.load(.acquire));
    const workspace = server.workspaces.find(ws_uri).?;
    try std.testing.expectEqualStrings(build_uri, workspace.buildFileUri().?);
}

test "workspace_store - one workspace failing activation does not block the next" {
    const harness = try LoopHarness.init();
    defer harness.deinit();
    const server = harness.server;
    const arena = harness.arena.allocator();

    const init_params = try std.json.parseFromSliceLeaky(
        ls_kit.lsp.types.InitializeParams,
        arena,
        \\{"capabilities":{},"workspaceFolders":[{"uri":"file:///ws-first","name":"first"},{"uri":"file:///ws-second","name":"second"}]}
    ,
        .{ .ignore_unknown_fields = true },
    );
    _ = try server.sendRequestSync(arena, "initialize", init_params);

    // Fail the first workspace's path-conversion allocations (the arena's
    // amortized request and its exact-fit fallback both land in the window,
    // so the OOM surfaces instead of being absorbed); the second
    // workspace's activation must still run and enqueue its walk.
    var failer: FailNthAllocator = .{ .inner = harness.allocator, .fail_from = 0, .fail_until = 2 };
    var started: std.Io.Event = .unset;
    server.preopen.test_hooks.walk_started = &started;
    const saved_allocator = server.allocator;
    server.allocator = failer.allocator();
    const result = server.sendNotificationSync(arena, "initialized", .{});
    server.allocator = saved_allocator;

    try std.testing.expectError(error.OutOfMemory, result);
    if (server.preopen.test_hooks.walk_skips.load(.acquire) != 0) return error.SkipZigTest;
    try started.wait(std.testing.io);

    // Both records survive: `initialized` keeps records past a failed
    // activation. The first workspace committed nothing; the second's walk
    // started, proving the loop continued past the failure.
    const first = server.workspaces.find("file:///ws-first").?;
    try std.testing.expect(server.workspaces.find("file:///ws-second") != null);
    try std.testing.expect(first.buildFileUri() == null);
    try std.testing.expectEqual(@as(usize, 2), server.workspaces.len());
    try std.testing.expectEqual(@as(usize, 1), server.preopen.test_hooks.walk_starts.load(.acquire));
    try std.testing.expectEqual(ls_kit.Server.Status.initialized, server.status);
}

test "workspace_store - a failed folder addition keeps its record and removals still run" {
    const harness = try LoopHarness.init();
    defer harness.deinit();
    const server = harness.server;
    const arena = harness.arena.allocator();

    const init_params = try std.json.parseFromSliceLeaky(
        ls_kit.lsp.types.InitializeParams,
        arena,
        \\{"capabilities":{},"workspaceFolders":[{"uri":"file:///ws-remove","name":"remove"}]}
    ,
        .{ .ignore_unknown_fields = true },
    );
    _ = try server.sendRequestSync(arena, "initialize", init_params);

    // Reserve room so the addition's registration itself cannot allocate.
    // Registration then consumes allocations 0 and 1 (record, URI); the
    // activation's path conversion requests the arena's amortized buffer
    // (2) and, on failure, its exact-fit fallback (3) — failing both makes
    // the OOM surface instead of being absorbed by the fallback.
    try server.workspaces.ensureUnusedCapacity(harness.allocator, 4);

    var failer: FailNthAllocator = .{ .inner = harness.allocator, .fail_from = 2, .fail_until = 4 };
    const saved_allocator = server.allocator;
    server.allocator = failer.allocator();
    const did_change = try std.json.parseFromSliceLeaky(
        ls_kit.lsp.types.workspace.folders.DidChangeParams,
        arena,
        \\{"event":{"added":[{"uri":"file:///ws-add","name":"add"}],"removed":[{"uri":"file:///ws-remove","name":"remove"}]}}
    ,
        .{ .ignore_unknown_fields = true },
    );
    const result = server.sendNotificationSync(
        arena,
        "workspace/didChangeWorkspaceFolders",
        did_change,
    );
    server.allocator = saved_allocator;

    try std.testing.expectError(error.OutOfMemory, result);
    // The client already changed folder state: the failed addition keeps
    // its (registered, unactivated) record, the removal took effect, and
    // no walk was started.
    try std.testing.expect(server.workspaces.find("file:///ws-add") != null);
    try std.testing.expect(server.workspaces.find("file:///ws-remove") == null);
    try std.testing.expectEqual(@as(usize, 1), server.workspaces.len());
    try std.testing.expectEqual(@as(usize, 0), server.preopen.test_hooks.walk_starts.load(.acquire));
}

test "workspace_store - a failed activation leaves no partial build file link" {
    if (!ls_kit.DocumentStore.supports_build_system) return error.SkipZigTest;

    const harness = try LoopHarness.init();
    defer harness.deinit();
    const server = harness.server;
    const arena = harness.arena.allocator();
    const allocator = harness.allocator;

    var dir: TempDir = try .init(allocator);
    defer dir.deinit(allocator);
    try dir.writeFile("build.zig", "pub fn build(b: *std.Build) void {}\n");
    const ws_uri = try ls_kit.uri_util.fromPath(allocator, dir.abs_path);
    defer allocator.free(ws_uri);
    const build_uri = try dir.uriFor(allocator, "build.zig");
    defer allocator.free(build_uri);

    server.document_store.test_hooks.config_worker_stop = true;
    server.document_store.settings.bss_check = .success;

    const init_params_json = try std.fmt.allocPrint(
        allocator,
        "{{\"capabilities\":{{}},\"workspaceFolders\":[{{\"uri\":\"{s}\",\"name\":\"ws\"}}]}}",
        .{ws_uri},
    );
    defer allocator.free(init_params_json);
    const init_params = try std.json.parseFromSliceLeaky(
        ls_kit.lsp.types.InitializeParams,
        arena,
        init_params_json,
        .{ .ignore_unknown_fields = true },
    );
    _ = try server.sendRequestSync(arena, "initialize", init_params);

    // Allocation 0 is the path-conversion arena (the amortized request
    // succeeds, so no fallback follows), 1 is the build file URI, and 2 is
    // the walk's first allocation inside `enqueue` — failing it lands after
    // the build document loaded but before the walk is enqueued and before
    // the link is committed. The loaded build document stays owned by the
    // store, and the uncommitted URI is freed (a leak would fail the test's
    // allocator check).
    var failer: FailNthAllocator = .{ .inner = allocator, .fail_from = 2, .fail_until = 3 };
    const saved_allocator = server.allocator;
    server.allocator = failer.allocator();
    const result = server.sendNotificationSync(arena, "initialized", .{});
    server.allocator = saved_allocator;

    try std.testing.expectError(error.OutOfMemory, result);
    const workspace = server.workspaces.find(ws_uri).?;
    try std.testing.expect(workspace.buildFileUri() == null);
    try std.testing.expect(server.document_store.getBuildFile(build_uri) != null);
    try std.testing.expectEqual(@as(usize, 0), server.preopen.test_hooks.walk_starts.load(.acquire));
    try std.testing.expectEqual(ls_kit.Server.Status.initialized, server.status);
}

test "workspace_store - removal cancels the workspace's walk and leaves the other valid" {
    if (!ls_kit.DocumentStore.supports_build_system) return error.SkipZigTest;

    const harness = try LoopHarness.init();
    defer harness.deinit();
    const server = harness.server;
    const io = std.testing.io;
    const arena = harness.arena.allocator();
    const allocator = harness.allocator;

    var dir: TempDir = try .init(allocator);
    defer dir.deinit(allocator);
    try dir.writeFile("build.zig", "pub fn build(b: *std.Build) void {}\n");
    const keep_uri = try ls_kit.uri_util.fromPath(allocator, dir.abs_path);
    defer allocator.free(keep_uri);
    const build_uri = try dir.uriFor(allocator, "build.zig");
    defer allocator.free(build_uri);

    // Both walks wait on the gate (no `walk_gate_id`), so the removal below
    // happens while both walks are registered and in flight.
    var started: std.Io.Event = .unset;
    var gate: std.Io.Event = .unset;
    var cancelled: std.Io.Event = .unset;
    var finished: std.Io.Event = .unset;
    server.preopen.test_hooks.walk_started = &started;
    server.preopen.test_hooks.walk_gate = &gate;
    server.preopen.test_hooks.walk_cancelled = &cancelled;
    server.preopen.test_hooks.walk_finished = &finished;
    server.document_store.test_hooks.config_worker_stop = true;
    server.document_store.settings.bss_check = .success;

    const init_params_json = try std.fmt.allocPrint(
        allocator,
        "{{\"capabilities\":{{}},\"workspaceFolders\":[{{\"uri\":\"{s}\",\"name\":\"keep\"}},{{\"uri\":\"file:///ws-drop\",\"name\":\"drop\"}}]}}",
        .{keep_uri},
    );
    defer allocator.free(init_params_json);
    const init_params = try std.json.parseFromSliceLeaky(
        ls_kit.lsp.types.InitializeParams,
        arena,
        init_params_json,
        .{ .ignore_unknown_fields = true },
    );
    _ = try server.sendRequestSync(arena, "initialize", init_params);
    _ = try server.sendNotificationSync(arena, "initialized", .{});

    if (server.preopen.test_hooks.walk_skips.load(.acquire) != 0) return error.SkipZigTest;
    try started.wait(io);

    // Remove the dropped workspace through the lifecycle: the walk's
    // cancellation token is set before the record leaves the store.
    const keep_before = server.workspaces.find(keep_uri).?;
    const did_change = try std.json.parseFromSliceLeaky(
        ls_kit.lsp.types.workspace.folders.DidChangeParams,
        arena,
        \\{"event":{"added":[],"removed":[{"uri":"file:///ws-drop","name":"drop"}]}}
    ,
        .{ .ignore_unknown_fields = true },
    );
    try server.sendNotificationSync(arena, "workspace/didChangeWorkspaceFolders", did_change);

    try std.testing.expect(server.workspaces.find("file:///ws-drop") == null);
    // The kept workspace's store pointer survived the removal, and the
    // store still works: a fresh registration lands beside it.
    try expectSame(keep_before, server.workspaces.find(keep_uri).?);
    _ = try server.workspaces.register(allocator, "file:///ws-third");
    try std.testing.expect(server.workspaces.find("file:///ws-third") != null);
    try std.testing.expectEqual(@as(usize, 2), server.workspaces.len());

    gate.set(io);
    try cancelled.wait(io);
    try finished.wait(io);

    // Only the removed workspace's walk was cancelled; the kept one ran to
    // completion and its build state is untouched.
    try std.testing.expectEqual(@as(usize, 1), server.preopen.test_hooks.walk_cancellations.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), server.preopen.test_hooks.walk_completions.load(.acquire));
    try std.testing.expectEqual(@as(usize, 2), server.preopen.test_hooks.walk_starts.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), server.preopen.activeCount());
    try std.testing.expect(keep_before.buildFileUri() != null);
    try std.testing.expectEqualStrings(build_uri, keep_before.buildFileUri().?);
    try std.testing.expect(server.document_store.getBuildFile(build_uri) != null);
}

test "workspace_store - handles and build docs survive removal" {
    if (!ls_kit.DocumentStore.supports_build_system) return error.SkipZigTest;

    const harness = try LoopHarness.init();
    defer harness.deinit();
    const server = harness.server;
    const arena = harness.arena.allocator();
    const allocator = harness.allocator;

    var dir: TempDir = try .init(allocator);
    defer dir.deinit(allocator);
    try dir.writeFile("build.zig", "pub fn build(b: *std.Build) void {}\n");
    const ws_uri = try ls_kit.uri_util.fromPath(allocator, dir.abs_path);
    defer allocator.free(ws_uri);
    const build_uri = try dir.uriFor(allocator, "build.zig");
    defer allocator.free(build_uri);
    const doc_path = try std.fs.path.join(allocator, &.{ dir.abs_path, "foo.zig" });
    defer allocator.free(doc_path);
    const doc_uri = try ls_kit.uri_util.fromPath(allocator, doc_path);
    defer allocator.free(doc_uri);

    server.document_store.test_hooks.config_worker_stop = true;
    server.document_store.settings.bss_check = .success;

    const init_params_json = try std.fmt.allocPrint(
        allocator,
        "{{\"capabilities\":{{}},\"workspaceFolders\":[{{\"uri\":\"{s}\",\"name\":\"ws\"}}]}}",
        .{ws_uri},
    );
    defer allocator.free(init_params_json);
    const init_params = try std.json.parseFromSliceLeaky(
        ls_kit.lsp.types.InitializeParams,
        arena,
        init_params_json,
        .{ .ignore_unknown_fields = true },
    );
    _ = try server.sendRequestSync(arena, "initialize", init_params);
    _ = try server.sendNotificationSync(arena, "initialized", .{});

    const text = "pub const x: u8 = 1;\n";
    try server.document_store.openLspSyncedDocument(doc_uri, text);
    try std.testing.expect(server.document_store.getHandle(doc_uri) != null);
    try std.testing.expect(server.document_store.getBuildFile(build_uri) != null);

    // Remove through the store directly: removal must not touch handles or
    // build docs, which live in the `DocumentStore`, not the record.
    try std.testing.expect(server.workspaces.remove(allocator, ws_uri));

    const handle = server.document_store.getHandle(doc_uri) orelse return error.MissingHandle;
    try std.testing.expectEqualStrings(text, handle.tree.source);
    try std.testing.expect(server.document_store.getBuildFile(build_uri) != null);
    try std.testing.expectEqual(@as(usize, 0), server.workspaces.len());
}

test "workspace_store - re-adding a removed URI gets a new workspace id" {
    const harness = try LoopHarness.init();
    defer harness.deinit();
    const server = harness.server;
    const arena = harness.arena.allocator();

    const init_params = try std.json.parseFromSliceLeaky(
        ls_kit.lsp.types.InitializeParams,
        arena,
        \\{"capabilities":{},"workspaceFolders":[{"uri":"file:///ws-readd","name":"readd"}]}
    ,
        .{ .ignore_unknown_fields = true },
    );
    _ = try server.sendRequestSync(arena, "initialize", init_params);
    _ = try server.sendNotificationSync(arena, "initialized", .{});

    const old_id = server.workspaces.find("file:///ws-readd").?.id;

    const remove_params = try std.json.parseFromSliceLeaky(
        ls_kit.lsp.types.workspace.folders.DidChangeParams,
        arena,
        \\{"event":{"added":[],"removed":[{"uri":"file:///ws-readd","name":"readd"}]}}
    ,
        .{ .ignore_unknown_fields = true },
    );
    try server.sendNotificationSync(arena, "workspace/didChangeWorkspaceFolders", remove_params);
    try std.testing.expect(server.workspaces.find("file:///ws-readd") == null);

    const add_params = try std.json.parseFromSliceLeaky(
        ls_kit.lsp.types.workspace.folders.DidChangeParams,
        arena,
        \\{"event":{"added":[{"uri":"file:///ws-readd","name":"readd"}],"removed":[]}}
    ,
        .{ .ignore_unknown_fields = true },
    );
    try server.sendNotificationSync(arena, "workspace/didChangeWorkspaceFolders", add_params);

    const new_id = server.workspaces.find("file:///ws-readd").?.id;
    // IDs are never reused: the re-added workspace gets a larger one.
    try std.testing.expect(@backingInt(new_id) > @backingInt(old_id));
}
