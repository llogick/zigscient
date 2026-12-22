//! Request-scoped view of the server passed to feature implementations.
//!
//! Feature modules depend on this struct instead of `Server`, so they cannot
//! reach into unrelated server state (lifecycle, workspace registry, message
//! loop) without a deliberate change to the context.

const std = @import("std");

const Asta = @import("../analysis/Asta.zig");
const DiagnosticsCollection = @import("../documents/DiagnosticsCollection.zig");
const DocumentStore = @import("../documents/DocumentStore.zig");
const Progress = @import("../server/Progress.zig");
const InternPool = @import("../analysis/pool/InternPool.zig");
const Settings = @import("../settings/Default.zig");
const capabilities = @import("../server/capabilities.zig");
const offsets = @import("../util/offsets.zig");

const FeatureContext = @This();
const types = @import("lsp").types;

/// Errors a feature may return to the LSP dispatcher.
///
/// This lives with the feature boundary rather than on `Server` so feature
/// modules can be implemented without importing the server.
pub const Error = error{
    ParseError,
    InvalidRequest,
    MethodNotFound,
    InvalidParams,
    InternalError,
    /// Error code indicating that a server received a notification or
    /// request before the server has received the `initialize` request.
    ServerNotInitialized,
    /// A request failed but it was syntactically correct, e.g the
    /// method name was known and the parameters were valid. The error
    /// message should contain human readable information about why
    /// the request failed.
    ///
    /// @since 3.17.0
    RequestFailed,
    /// The server cancelled the request. This error code should
    /// only be used for requests that explicitly support being
    /// server cancellable.
    ///
    /// @since 3.17.0
    ServerCancelled,
    /// The server detected that the content of a document got
    /// modified outside normal conditions. A server should
    /// NOT send this error code if it detects a content change
    /// in it unprocessed messages. The result even computed
    /// on an older state might still be useful for the client.
    ///
    /// If a client decides that a result is of any use anymore
    /// the client should cancel the request.
    ContentModified,
    /// The client has canceled a request and a server as detected
    /// the cancel.
    RequestCancelled,
} || std.mem.Allocator.Error || std.Io.Cancelable;

/// I/O implementation used for filesystem and child-process work.
io: std.Io,
/// Long-lived allocator owned by the server.
allocator: std.mem.Allocator,
/// Allocation arena scoped to the current request or background job.
arena: std.mem.Allocator,
document_store: *DocumentStore,
ip: *InternPool,
settings: *const Settings,
client_capabilities: *const capabilities.ClientCapabilities,
offset_encoding: offsets.Encoding,
diagnostics_collection: *DiagnosticsCollection,
progress: *Progress,

/// Returns the open document for `uri`, if any.
pub fn getHandle(self: FeatureContext, uri: []const u8) ?*DocumentStore.Handle {
    return self.document_store.getHandle(uri);
}

/// Returns the open document for `uri` when it is Zig source. Most document
/// features are not meaningful on `.zon` files.
pub fn zigHandle(self: FeatureContext, uri: []const u8) ?*DocumentStore.Handle {
    const handle = self.getHandle(uri) orelse return null;
    if (handle.tree.mode == .zon) return null;
    return handle;
}

pub fn positionToIndex(self: FeatureContext, handle: *DocumentStore.Handle, position: types.Position) usize {
    return offsets.positionToIndex(handle.tree.source, position, self.offset_encoding);
}

pub fn rangeToLoc(self: FeatureContext, handle: *DocumentStore.Handle, range: types.Range) offsets.Loc {
    return offsets.rangeToLoc(handle.tree.source, range, self.offset_encoding);
}

pub fn locToRange(self: FeatureContext, handle: *DocumentStore.Handle, loc: offsets.Loc) types.Range {
    return offsets.locToRange(handle.tree.source, loc, self.offset_encoding);
}

/// Initializes an `Asta` in the context's request arena.
pub fn initAsta(self: FeatureContext, handle: ?*DocumentStore.Handle) Asta {
    return self.initAstaWithArena(self.arena, handle);
}

/// Initializes an `Asta` in an explicitly provided arena. Background jobs
/// that already own a short-lived arena use this instead of `initAsta`.
pub fn initAstaWithArena(self: FeatureContext, arena: std.mem.Allocator, handle: ?*DocumentStore.Handle) Asta {
    return .init(self.allocator, arena, self.document_store, self.ip, handle);
}
