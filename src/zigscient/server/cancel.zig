//! In-flight request cancellation.
//!
//! `$/cancelRequest` is applied at receipt by the reader lane and re-applied
//! idempotently by its handler, so the verdict never depends on lane timing:
//! the lane applies the cancel flag and enqueues the notification, the handler
//! re-applies it, so the loop and workers can check the flag without racing
//! the lane. The table is the only shared cancel state: `Server` owns one
//! instance, the lane writes it, the loop and workers read it. No futures, no
//! reaper, no second thread — the JSON-RPC id is the only stable handle and
//! one atomic bit is all the signal needed.
//!
//! Lifetime: the entry (the message arena) owns the token; the table only
//! borrows it. `remove` must run before the arena deinits — the key is the
//! arena-backed id and the lane dereferences the token under the mutex. The
//! removal sites are `processMessageReportError`'s defer (dispatched
//! concurrent requests), the loop's cancelled-at-receipt skip, and
//! `disposeInbound` (reject and discarded backlog).
//!
//! Rule: only read-only requests may be registered. Every `.concurrent`
//! request is currently read-only (`rename`/`willSaveWaitUntil` return edits;
//! the client applies them), so discarding a cancelled result is safe.
//! Registering a mutating request later would break that.

const std = @import("std");

const ls_kit = @import("ls-kit");

const lsp = ls_kit.lsp;
const types = lsp.types;

const Server = @import("Server.zig");

const ID = types.ID;

pub const Token = struct {
    /// Arena-backed (the message arena); lives exactly as long as the
    /// `Inbound`/worker that registered it.
    id: ID,
    /// Arena-backed or a comptime string literal; logging and table dumps
    /// only.
    method: []const u8,
    /// The only signal. Set by the lane at receipt and re-applied by
    /// the notification handler (idempotent); read by the loop before
    /// dispatch and by the worker after the handler, before the
    /// response write.
    cancelled: std.atomic.Value(bool) = .init(false),

    pub fn isCancelled(self: *const Token) bool {
        return self.cancelled.load(.acquire);
    }
};

/// Hash and equality over the tag and the payload. `ID.eql` compares tags
/// first, so a numeric and a string id never collide even when their bytes
/// match.
pub const IdContext = struct {
    pub fn hash(self: IdContext, id: ID) u64 {
        _ = self;
        var hasher = std.hash.Wyhash.init(0);
        std.hash.autoHash(&hasher, std.meta.activeTag(id));
        switch (id) {
            .number => |n| std.hash.autoHash(&hasher, n),
            .string => |s| hasher.update(s),
        }
        return hasher.final();
    }

    pub fn eql(self: IdContext, a: ID, b: ID) bool {
        _ = self;
        return a.eql(b);
    }
};

pub const Table = struct {
    io: std.Io,
    /// Backs the map's own storage, which outlives any single message.
    allocator: std.mem.Allocator,
    /// `lockUncancelable` only; every critical section is tiny and log-free
    /// (the reader blocks on it).
    mutex: std.Io.Mutex = .init,
    map: std.HashMapUnmanaged(ID, *Token, IdContext, 80) = .empty,

    pub fn init(io: std.Io, allocator: std.mem.Allocator) Table {
        return .{ .io = io, .allocator = allocator };
    }

    pub fn deinit(self: *Table) void {
        self.map.deinit(self.allocator);
        self.* = undefined;
    }

    /// Allocates the token in `arena` (the message arena) and inserts it
    /// under the mutex. Returns `null` on OOM: registration degrades — that
    /// one request runs un-cancellable — and must never fail the request.
    pub fn register(self: *Table, arena: std.mem.Allocator, id: ID, method: []const u8) ?*Token {
        const token = arena.create(Token) catch return null;
        token.* = .{ .id = id, .method = method };
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.map.put(self.allocator, id, token) catch return null;
        return token;
    }

    /// Applies a cancel: look up and store under the same lock section. Do
    /// not look up, unlock, then store: the owner may free the token in
    /// between. Cancelling an unknown or finished id is a no-op.
    pub fn cancel(self: *Table, id: ID) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        // `getPtr` yields a pointer to the slot; the entry may be absent.
        if (self.map.getPtr(id)) |slot| slot.*.cancelled.store(true, .release);
    }

    /// Removes the entry only if the stored pointer is `token`: defends
    /// against id reuse overwriting the slot (a stale owner must not delete
    /// someone else's entry).
    pub fn remove(self: *Table, token: *Token) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const slot = self.map.getPtr(token.id) orelse return;
        if (slot.* == token) _ = self.map.remove(token.id);
    }

    /// For the teardown assertion in `Server.destroy`.
    pub fn count(self: *Table) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.map.count();
    }
};

/// `$/cancelRequest`: the lane already applied the cancel at receipt;
/// this re-applies it so the verdict never depends on lane timing, and keeps
/// the notification in receive order like every other message. Idempotent.
pub fn cancelRequestHandler(server: *Server, _: std.mem.Allocator, params: types.CancelParams) Server.Error!void {
    server.cancel_table.cancel(params.id);
}

test "table - register, cancel, remove" {
    var table = Table.init(std.testing.io, std.testing.allocator);
    defer table.deinit();

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const id: ID = .{ .number = 7 };
    const token = table.register(arena.allocator(), id, "textDocument/hover").?;
    try std.testing.expectEqual(@as(usize, 1), table.count());
    try std.testing.expect(!token.isCancelled());

    table.cancel(.{ .number = 8 }); // unknown id: a no-op
    try std.testing.expect(!token.isCancelled());

    table.cancel(id);
    try std.testing.expect(token.isCancelled());

    table.remove(token);
    try std.testing.expectEqual(@as(usize, 0), table.count());
    // The token is arena-owned, so it stays readable after removal.
    try std.testing.expect(token.isCancelled());
}

test "table - duplicate id overwrites; a stale remove is a no-op" {
    var table = Table.init(std.testing.io, std.testing.allocator);
    defer table.deinit();

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const id: ID = .{ .string = "reuse" };
    const first = table.register(arena.allocator(), id, "textDocument/hover").?;
    const second = table.register(arena.allocator(), id, "textDocument/hover").?;
    try std.testing.expect(first != second);
    try std.testing.expectEqual(@as(usize, 1), table.count());

    table.cancel(id);
    try std.testing.expect(!first.isCancelled());
    try std.testing.expect(second.isCancelled());

    // Id reuse (ABA): the stale owner must not delete the live slot.
    table.remove(first);
    try std.testing.expectEqual(@as(usize, 1), table.count());

    table.remove(second);
    try std.testing.expectEqual(@as(usize, 0), table.count());
}

test "table - numeric and string ids do not collide" {
    var table = Table.init(std.testing.io, std.testing.allocator);
    defer table.deinit();

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const number: ID = .{ .number = 3 };
    const string: ID = .{ .string = "3" };
    const number_token = table.register(arena.allocator(), number, "textDocument/hover").?;
    const string_token = table.register(arena.allocator(), string, "textDocument/hover").?;
    try std.testing.expectEqual(@as(usize, 2), table.count());

    table.cancel(number);
    try std.testing.expect(number_token.isCancelled());
    try std.testing.expect(!string_token.isCancelled());

    table.remove(number_token);
    table.remove(string_token);
    try std.testing.expectEqual(@as(usize, 0), table.count());
}

test "table - register degrades to null on OOM" {
    var table = Table.init(std.testing.io, std.testing.allocator);
    defer table.deinit();

    var arena: std.heap.ArenaAllocator = .init(std.testing.failing_allocator);
    defer arena.deinit();

    // One request runs un-cancellable; the table stays usable and empty.
    try std.testing.expectEqual(@as(?*Token, null), table.register(arena.allocator(), .{ .number = 1 }, "m"));
    try std.testing.expectEqual(@as(usize, 0), table.count());
}
