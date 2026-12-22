//! Writing JSON-RPC messages to the client.

const std = @import("std");

const ls_kit = @import("ls-kit");
const lsp = ls_kit.lsp;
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
