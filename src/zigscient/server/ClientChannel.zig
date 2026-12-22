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
    try self.send(message);
}

/// Sends a notification. An announcement: gated. Write errors propagate so
/// the caller can log which message failed.
pub fn notify(self: *ClientChannel, method: []const u8, params: anytype) (std.mem.Allocator.Error || lsp.Transport.WriteError)!void {
    const message = lsp.TypedJsonRPCNotification(@TypeOf(params)){
        .method = method,
        .params = params,
    };
    try self.send(message);
}

fn send(self: *ClientChannel, message: anytype) (std.mem.Allocator.Error || lsp.Transport.WriteError)!void {
    const json_message = try std.json.Stringify.valueAlloc(
        self.allocator,
        message,
        .{ .emit_null_optional_fields = false },
    );
    defer self.allocator.free(json_message);

    if (self.gate) |gate| {
        if (gate.load(.acquire)) {
            // Logged rather than silently discarded: dropping teardown output
            // must stay diagnosable without changing the protocol behavior.
            log.debug("dropping client-bound message after shutdown: {s}", .{json_message});
            return;
        }
    }
    const transport = self.transport orelse return;
    // A client-bound frame is written atomically or not at all: the write is
    // not a cancel point (`lsp.Transport` recommends the uncancelable
    // variant for this).
    try transport.writeJsonMessageUncancelable(self.io, json_message);
}
