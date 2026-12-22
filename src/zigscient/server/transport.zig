//! Writing JSON-RPC messages to the client, plus `window/showMessage`.

const std = @import("std");

const ls_kit = @import("ls-kit");
const lsp = ls_kit.lsp;
const types = lsp.types;
const Server = @import("Server.zig");
const tracy = @import("tracy");

const log = std.log.scoped(.ls_transport);

pub fn sendToClientResponse(server: *Server, id: lsp.JsonRPCMessage.ID, result: anytype) error{ Canceled, OutOfMemory }!void {
    const tracy_zone = tracy.traceNamed(@src(), "sendToClientResponse(" ++ @typeName(@TypeOf(result)) ++ ")");
    defer tracy_zone.end();

    // TODO validate result type is a possible response
    // TODO validate response is from a client to server request
    // TODO validate result type

    // Write errors are swallowed here — the message is gone either way and
    // the log is the record; OOM propagates so the caller can report it.
    server.channel.respond(id, result) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => log.err("failed to write message: {}", .{err}),
    };
}

pub fn sendToClientRequest(server: *Server, id: lsp.JsonRPCMessage.ID, method: []const u8, params: anytype) error{ Canceled, OutOfMemory }!void {
    const tracy_zone = tracy.traceNamed(@src(), "sendToClientRequest(" ++ @typeName(@TypeOf(params)) ++ ")");
    defer tracy_zone.end();

    // TODO validate method is a request
    // TODO validate method is server to client
    // TODO validate params type

    // Write errors are swallowed here — the message is gone either way and
    // the log is the record; OOM propagates so the caller can report it.
    server.channel.request(id, method, params) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => log.err("failed to write message: {}", .{err}),
    };
}

pub fn sendToClientNotification(server: *Server, method: []const u8, params: anytype) error{ Canceled, OutOfMemory }!void {
    const tracy_zone = tracy.traceNamed(@src(), "sendToClientNotification(" ++ @typeName(@TypeOf(params)) ++ ")");
    defer tracy_zone.end();

    // TODO validate method is a notification
    // TODO validate method is server to client
    // TODO validate params type

    server.channel.notify(method, params) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => log.err("failed to write message: {}", .{err}),
    };
}

pub fn sendToClientResponseError(server: *Server, id: lsp.JsonRPCMessage.ID, err: lsp.JsonRPCMessage.Response.Error) error{ Canceled, OutOfMemory }!void {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    server.channel.respondError(id, err) catch |send_err| switch (send_err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => log.err("failed to write message: {}", .{send_err}),
    };
}

/// Send a `window/showMessage` notification to the client that will display a message in the user interface.
pub fn showMessage(
    server: *Server,
    message_type: types.window.MessageType,
    comptime fmt: []const u8,
    args: anytype,
) void {
    var message = server.allocator.print(fmt, args) catch return;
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
    server.channel.notify("window/showMessage", types.window.ShowMessageParams{
        .type = message_type,
        .message = message,
    }) catch |err| log.warn("failed to show message: {}", .{err});
}
