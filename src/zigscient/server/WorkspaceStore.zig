//! Sole owner of live client workspace records.
//!
//! The store is loop-owned and has no mutex: mutation happens only in
//! serialized lifecycle handlers. The loop drains the document store's
//! background groups before handling a message, so their iterations over
//! `values()` never overlap a mutation. Background work captures a workspace
//! ID and an owned root URI copy; it never receives a `*Workspace` or a store
//! pointer.
//!
//! `by_uri` keys point into each record's heap-owned URI, which is never
//! reallocated while the record is live, so a key stays valid until removal
//! frees the record.

const WorkspaceStore = @This();

const std = @import("std");
const assert = std.safety.assert;
const Workspace = @import("Workspace.zig");
pub const WorkspaceId = Workspace.WorkspaceId;

by_uri: std.array_hash_map.String(*Workspace) = .empty,
/// Insertion order. Records are heap-allocated, so these pointers stay stable
/// across inserts and removals of other records.
ordered: std.ArrayList(*Workspace) = .empty,
/// Next ID to issue. IDs start at 1 and are never reused, so a stale
/// configuration response or a cancelled walk can be matched to the record it
/// was created for.
next_id: u32 = 1,

/// Frees every record and its URI. Handles and build documents that the
/// records refer to are owned elsewhere and are not touched.
pub fn deinit(self: *WorkspaceStore, allocator: std.mem.Allocator) void {
    assert(self.by_uri.count() == self.ordered.items.len);
    for (self.ordered.items) |workspace| {
        workspace.deinit(allocator);
        allocator.destroy(workspace);
    }
    self.ordered.deinit(allocator);
    self.by_uri.deinit(allocator);
}

/// Returns the live record for `uri`, if any.
pub fn find(self: *const WorkspaceStore, uri: []const u8) ?*Workspace {
    return self.by_uri.get(uri);
}

/// Returns the live record issued `id`, if it is still registered.
pub fn byId(self: *const WorkspaceStore, id: WorkspaceId) ?*Workspace {
    for (self.ordered.items) |workspace| {
        if (workspace.id == id) return workspace;
    }
    return null;
}

/// Returns the only live record, or `null` when the store is empty or holds
/// more than one workspace.
pub fn single(self: *const WorkspaceStore) ?*Workspace {
    if (self.ordered.items.len != 1) return null;
    return self.ordered.items[0];
}

/// Insertion-ordered view of the live records.
pub fn values(self: *const WorkspaceStore) []*Workspace {
    return self.ordered.items;
}

pub fn len(self: *const WorkspaceStore) usize {
    return self.ordered.items.len;
}

/// Reserves container room for `additional` more records. After this returns,
/// `registerAssumeCapacity` needs no further container allocation.
pub fn ensureUnusedCapacity(
    self: *WorkspaceStore,
    allocator: std.mem.Allocator,
    additional: usize,
) error{OutOfMemory}!void {
    try self.by_uri.ensureUnusedCapacity(allocator, additional);
    try self.ordered.ensureUnusedCapacity(allocator, additional);
}

/// Registers `uri` and returns its record. A live record for the same URI is
/// returned unchanged, without issuing an ID or allocating.
pub fn register(
    self: *WorkspaceStore,
    allocator: std.mem.Allocator,
    uri: []const u8,
) error{OutOfMemory}!*Workspace {
    if (self.by_uri.get(uri)) |existing| return existing;
    try self.ensureUnusedCapacity(allocator, 1);
    return self.registerAssumeCapacity(allocator, uri);
}

/// `register` without container allocation; `ensureUnusedCapacity` must have
/// reserved room for a new record first. A live duplicate is returned without
/// consuming that room. The record and URI allocations can still fail.
pub fn registerAssumeCapacity(
    self: *WorkspaceStore,
    allocator: std.mem.Allocator,
    uri: []const u8,
) error{OutOfMemory}!*Workspace {
    if (self.by_uri.get(uri)) |existing| return existing;

    const id = self.issueId();
    const workspace = try allocator.create(Workspace);
    errdefer allocator.destroy(workspace);
    workspace.* = try Workspace.register(allocator, id, uri);
    errdefer workspace.deinit(allocator);

    self.by_uri.putAssumeCapacityNoClobber(workspace.uri, workspace);
    self.ordered.appendAssumeCapacity(workspace);
    return workspace;
}

/// Removes and frees the most recently registered record. Used to roll back
/// records appended by `initialize` when a later registration fails.
pub fn removeLast(self: *WorkspaceStore, allocator: std.mem.Allocator) void {
    const workspace = self.ordered.pop() orelse
        @panic("removeLast called on an empty WorkspaceStore");
    const removed = self.by_uri.orderedRemove(workspace.uri);
    assert(removed);
    workspace.deinit(allocator);
    allocator.destroy(workspace);
}

/// Removes and frees the record for `uri`; returns whether one was live.
pub fn remove(
    self: *WorkspaceStore,
    allocator: std.mem.Allocator,
    uri: []const u8,
) bool {
    const workspace = self.by_uri.get(uri) orelse return false;

    // Remove the index entry before freeing the record: the key points into
    // the record's owned URI.
    const removed = self.by_uri.orderedRemove(uri);
    assert(removed);
    const index = std.mem.indexOfScalar(*Workspace, self.ordered.items, workspace) orelse
        unreachable;
    _ = self.ordered.orderedRemove(index);

    workspace.deinit(allocator);
    allocator.destroy(workspace);
    return true;
}

fn issueId(self: *WorkspaceStore) WorkspaceId {
    const raw = self.next_id;
    if (raw == std.math.maxInt(u32)) @panic("workspace ID space exhausted");
    self.next_id = raw + 1;
    return @fromBackingInt(raw);
}
