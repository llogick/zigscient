//! Gated client writes: the one chokepoint every component's client-bound
//! traffic goes through.
//!
//! The channel owns only write state that is safe to touch from any lane: the
//! transport, the shutdown gate (atomic), the io, and the allocator. Server
//! lifecycle policy — `showMessage`'s pending queue, log mirroring,
//! status-dependent behavior — lives in `transport.zig` and must not move
//! here: the gate is safe for worker lanes to read *because* it is atomic,
//! while `Server.status` is loop-thread confined.
//!
//! Every send is one frame: stringified with null optional fields omitted and
//! written uncancelable, because a cancellation mid-write would truncate the
//! JSON-RPC frame and desync the stream. Announcements (notifications and
//! server→client requests) are dropped — logged at debug level so the drop
//! stays diagnosable — once the owning server has handled `shutdown`.
//! Responses are never dropped: the client is owed the answer to its own
//! `shutdown` request, and a request that arrives too late must be answered
//! with `InvalidRequest` (LSP §shutdown).

const std = @import("std");
const lsp = @import("lsp");

const log = std.log.scoped(.ls_transport);

const ClientChannel = @This();

transport: ?*lsp.Transport = null,
/// Non-null when the channel belongs to a server: the server sets the pointee
/// once it has handled `shutdown`, after which nothing more may be announced
/// to the client (see `Server.clientWritesClosed`). Null in standalone uses
/// (tests), which never close their writes.
gate: ?*const std.atomic.Value(bool) = null,
io: std.Io,
allocator: std.mem.Allocator,

/// Sends a server→client request. An announcement: gated like `notify`. Write
/// errors propagate so the caller can log which message failed.
pub fn request(
    self: *ClientChannel,
    id: lsp.JsonRPCMessage.ID,
    method: []const u8,
    params: anytype,
) (std.mem.Allocator.Error || lsp.Transport.WriteError)!void {
    const message = lsp.TypedJsonRPCRequest(@TypeOf(params)){
        .id = id,
        .method = method,
        .params = params,
    };
    try self.sendAnnouncement(message);
}

/// Sends a notification. An announcement: gated. Write errors propagate so
/// the caller can log which message failed.
pub fn notify(self: *ClientChannel, method: []const u8, params: anytype) (std.mem.Allocator.Error || lsp.Transport.WriteError)!void {
    const message = lsp.TypedJsonRPCNotification(@TypeOf(params)){
        .method = method,
        .params = params,
    };
    try self.sendAnnouncement(message);
}

/// Sends a response to a client request. Not an announcement: the gate does
/// not apply (see the module doc). Write errors propagate so the caller can
/// log which message failed.
pub fn respond(
    self: *ClientChannel,
    id: lsp.JsonRPCMessage.ID,
    result: anytype,
) (std.mem.Allocator.Error || lsp.Transport.WriteError)!void {
    const message = lsp.TypedJsonRPCResponse(@TypeOf(result)){
        .id = id,
        .result_or_error = .{ .result = result },
    };
    try self.sendResponse(message);
}

/// Sends an error response. Same ungated policy as `respond`. Write errors
/// propagate so the caller can log which message failed.
pub fn respondError(
    self: *ClientChannel,
    id: lsp.JsonRPCMessage.ID,
    err: lsp.JsonRPCMessage.Response.Error,
) (std.mem.Allocator.Error || lsp.Transport.WriteError)!void {
    const message = lsp.JsonRPCMessage{
        .response = .{ .id = id, .result_or_error = .{ .@"error" = err } },
    };
    try self.sendResponse(message);
}

/// Announcements: dropped — debug-logged so the drop stays diagnosable —
/// once the gate is set.
fn sendAnnouncement(self: *ClientChannel, message: anytype) (std.mem.Allocator.Error || lsp.Transport.WriteError)!void {
    const json_message = try self.stringify(message);
    defer self.allocator.free(json_message);

    if (self.gate) |gate| {
        if (gate.load(.acquire)) {
            log.debug("dropping client-bound message after shutdown: {s}", .{json_message});
            return;
        }
    }
    try self.writeFrame(json_message);
}

/// Responses: never dropped — the gate governs announcements only.
fn sendResponse(self: *ClientChannel, message: anytype) (std.mem.Allocator.Error || lsp.Transport.WriteError)!void {
    const json_message = try self.stringify(message);
    defer self.allocator.free(json_message);
    try self.writeFrame(json_message);
}

fn stringify(self: *ClientChannel, message: anytype) std.mem.Allocator.Error![]u8 {
    return std.json.Stringify.valueAlloc(
        self.allocator,
        message,
        .{ .emit_null_optional_fields = false },
    );
}

fn writeFrame(self: *ClientChannel, json_message: []const u8) lsp.Transport.WriteError!void {
    const transport = self.transport orelse return;
    // A client-bound frame is written atomically or not at all: the write is
    // not a cancel point (`lsp.Transport` recommends the uncancelable
    // variant for this).
    try transport.writeJsonMessageUncancelable(self.io, json_message);
}
