//! Writing JSON-RPC messages to the client, plus `window/showMessage`.

const std = @import("std");

const ls_kit = @import("ls-kit");
const lsp = ls_kit.lsp;
const types = lsp.types;
const Server = @import("Server.zig");
const tracy = @import("tracy");

const log = std.log.scoped(.ls_server);

pub fn sendToClientResponse(server: *Server, id: lsp.JsonRPCMessage.ID, result: anytype) error{ Canceled, OutOfMemory }![]u8 {
    const tracy_zone = tracy.traceNamed(@src(), "sendToClientResponse(" ++ @typeName(@TypeOf(result)) ++ ")");
    defer tracy_zone.end();

    // TODO validate result type is a possible response
    // TODO validate response is from a client to server request
    // TODO validate result type

    const response: lsp.TypedJsonRPCResponse(@TypeOf(result)) = .{
        .id = id,
        .result_or_error = .{ .result = result },
    };
    return try sendToClientInternal(server, .response, response);
}

pub fn sendToClientRequest(server: *Server, id: lsp.JsonRPCMessage.ID, method: []const u8, params: anytype) error{ Canceled, OutOfMemory }![]u8 {
    const tracy_zone = tracy.traceNamed(@src(), "sendToClientRequest(" ++ @typeName(@TypeOf(params)) ++ ")");
    defer tracy_zone.end();

    // TODO validate method is a request
    // TODO validate method is server to client
    // TODO validate params type

    const request: lsp.TypedJsonRPCRequest(@TypeOf(params)) = .{
        .id = id,
        .method = method,
        .params = params,
    };
    return try sendToClientInternal(server, .request, request);
}

pub fn sendToClientNotification(server: *Server, method: []const u8, params: anytype) error{ Canceled, OutOfMemory }![]u8 {
    const tracy_zone = tracy.traceNamed(@src(), "sendToClientNotification(" ++ @typeName(@TypeOf(params)) ++ ")");
    defer tracy_zone.end();

    // TODO validate method is a notification
    // TODO validate method is server to client
    // TODO validate params type

    const notification: lsp.TypedJsonRPCNotification(@TypeOf(params)) = .{
        .method = method,
        .params = params,
    };
    return try sendToClientInternal(server, .notification, notification);
}

pub fn sendToClientResponseError(server: *Server, id: lsp.JsonRPCMessage.ID, err: lsp.JsonRPCMessage.Response.Error) error{ Canceled, OutOfMemory }![]u8 {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    const response: lsp.JsonRPCMessage = .{
        .response = .{ .id = id, .result_or_error = .{ .@"error" = err } },
    };

    return try sendToClientInternal(server, .response, response);
}

/// What kind of frame is being written. Only a `response` is still sent after
/// `shutdown`: the client is owed the answer to its own `shutdown` request, and
/// a request that arrives too late must be answered with `InvalidRequest`
/// (LSP §shutdown). Notifications and server→client requests are announcements
/// about a document set that is being torn down.
const MessageKind = enum { response, request, notification };

fn sendToClientInternal(server: *Server, kind: MessageKind, message: anytype) error{ Canceled, OutOfMemory }![]u8 {
    const allocator = server.allocator;
    const message_stringified = try std.json.Stringify.valueAlloc(allocator, message, .{
        .emit_null_optional_fields = false,
    });
    errdefer allocator.free(message_stringified);

    if (server.clientWritesClosed() and kind != .response) {
        // Logged rather than silently discarded: dropping teardown output must
        // stay diagnosable without changing the protocol behavior.
        log.debug("dropping client-bound {t} after shutdown: {s}", .{ kind, message_stringified });
        return message_stringified;
    }

    if (server.transport) |t| {
        const tracy_zone = tracy.traceNamed(@src(), "Transport.writeJsonMessage");
        defer tracy_zone.end();

        // I4: a client-bound frame is written atomically or not at all. A
        // cancellation in the middle of a write would truncate the JSON-RPC
        // frame and desync the stream, so the write must not be a cancel point
        // (`lsp.Transport` recommends the uncancelable variant for this).
        t.writeJsonMessageUncancelable(server.io, message_stringified) catch |err| {
            log.err("failed to write message: {}", .{err});
        };
    }

    return message_stringified;
}

/// Send a `window/showMessage` notification to the client that will display a message in the user interface.
pub fn showMessage(
    server: *Server,
    message_type: types.window.MessageType,
    comptime fmt: []const u8,
    args: anytype,
) void {
    var message = std.fmt.allocPrint(server.allocator, fmt, args) catch return;
    defer server.allocator.free(message);
    switch (message_type) {
        .Error => log.err("{s}", .{message}),
        .Warning => log.warn("{s}", .{message}),
        .Info => log.info("{s}", .{message}),
        .Log, .Debug => log.debug("{s}", .{message}),
        _ => log.debug("{s}", .{message}),
    }
    switch (server.status) {
        .uninitialized => {
            server.pending_show_messages.ensureUnusedCapacity(server.allocator, 1) catch return;
            server.pending_show_messages.appendAssumeCapacity(.{
                .type = message_type,
                .message = message,
            });
            // Ownership moved into `pending_show_messages`; clear so the defer above does not free it.
            message = "";
            return;
        },
        .initializing,
        .initialized,
        => {},
        .shutdown,
        .exiting_success,
        .exiting_failure,
        => return,
    }
    if (sendToClientNotification(server, "window/showMessage", types.window.ShowMessageParams{
        .type = message_type,
        .message = message,
    })) |json_message| {
        server.allocator.free(json_message);
    } else |err| {
        log.warn("failed to show message: {}", .{err});
    }
}
