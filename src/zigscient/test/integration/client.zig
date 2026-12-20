//! The client end of the integration transport: sends decoded JSON-RPC to the
//! server and waits for client-bound messages without sleeping.
//!
//! Waits scan the transcript first, then subscribe to the transport's outbound
//! event: the event is reset under the outbound mutex before waiting, so a
//! writer can only append and broadcast between the reset and the wait — no
//! lost wakeups. Every wait takes an explicit `std.Io.Timeout`; expiry fails
//! with `error.Timeout`. The watchdog only turns a hang into a failure; it
//! never orders anything.
//!
//! Transcript entries are parsed once, lazily, into `lsp.JsonRPCMessage`
//! (untyped params as `std.json.Value`) and cached in the client's arena;
//! parsed values and the cache live until the caller's arena dies. Waits do
//! not consume transcript entries: a second identical wait matches the same
//! message again — scenarios assert on arrival, not on draining.
//!
//! `workspace/configuration` requests are answered automatically with the
//! toolchain paths the harness graph was built with (`integration_options`),
//! so settings resolve without a real client configuration source.
//!
//! Lifetime: the client borrows the transport and the io; the caller must
//! keep both alive until every wait and send is done (the transport's doc
//! states the loop-side ordering).

const std = @import("std");
const ls_kit = @import("ls-kit");
const lsp = ls_kit.lsp;
const request_ids = ls_kit.request_ids;
const integration_options = @import("integration_options");
const IntegrationTransport = @import("transport.zig").IntegrationTransport;

pub const WaitError = error{
    /// The wait's bounded watchdog expired.
    Timeout,
    /// The transport failed to capture a client-bound message.
    OutboundFailed,
    /// A captured client-bound message did not parse as JSON-RPC.
    BadTranscript,
    /// The inbound queue closed underneath a send (client used past teardown).
    InboundClosed,
} || std.mem.Allocator.Error || std.Io.Cancelable;

pub const Client = struct {
    transport: *IntegrationTransport,
    io: std.Io,
    /// Arena for transcript parsing and outbound params. The caller owns it;
    /// `deinit` frees only the parse cache itself.
    allocator: std.mem.Allocator,

    /// Parse cache, grown in lockstep with the transcript (index-aligned).
    parsed: std.ArrayList(?lsp.JsonRPCMessage) = .empty,
    next_request_id: i64 = 1,
    /// Transcript indices strictly below this have been scanned for pending
    /// `workspace/configuration` requests by the auto-responder. The
    /// transcript is append-only, so a cursor is sufficient.
    config_cursor: usize = 0,
    /// Transcript index of the next notification a wait may match.
    /// Notifications are consumed exactly once: a wait returns the first
    /// matching entry at or after this index and advances it past the match.
    /// Without this, a second wait on a repeated method (two
    /// `publishDiagnostics` for the same document, say) would re-match an
    /// already-observed entry instead of the new one.
    notify_cursor: usize = 0,

    pub fn init(transport: *IntegrationTransport, io: std.Io, allocator: std.mem.Allocator) Client {
        return .{ .transport = transport, .io = io, .allocator = allocator };
    }

    pub fn deinit(self: *Client) void {
        // Parsed values are arena-owned; only the cache itself needs freeing.
        self.parsed.deinit(self.allocator);
    }

    // --- client → server ---

    /// Sends a request and returns its id. `params_json` is pre-serialized
    /// JSON (object or array), or null for no `params` field.
    pub fn request(
        self: *Client,
        method: []const u8,
        params_json: ?[]const u8,
    ) (error{ BadParams, OutOfMemory } || std.Io.QueueClosedError || std.Io.Cancelable)!lsp.JsonRPCMessage.ID {
        const id: lsp.JsonRPCMessage.ID = .{ .number = self.next_request_id };
        self.next_request_id += 1;
        const params = try self.parseParams(params_json);
        try self.sendValue(.{
            .jsonrpc = "2.0",
            .id = id,
            .method = method,
            .params = params,
        });
        return id;
    }

    /// Sends a notification. `params_json` follows `request`'s convention.
    pub fn notify(
        self: *Client,
        method: []const u8,
        params_json: ?[]const u8,
    ) (error{ BadParams, OutOfMemory } || std.Io.QueueClosedError || std.Io.Cancelable)!void {
        const params = try self.parseParams(params_json);
        try self.sendValue(.{
            .jsonrpc = "2.0",
            .method = method,
            .params = params,
        });
    }

    // --- server → client ---

    /// Waits for the response to `id`.
    pub fn waitForResponse(
        self: *Client,
        id: lsp.JsonRPCMessage.ID,
        timeout: std.Io.Timeout,
    ) WaitError!lsp.JsonRPCMessage.Response {
        const message = try self.scan(.{ .kind = .response, .id = id }, timeout);
        return message.response;
    }

    /// Waits for a notification with `method`; `predicate` further filters on
    /// the (untyped) params. Each notification is consumed by at most one
    /// wait: this returns the first match at or after `notify_cursor` (see
    /// the field), so repeated waits observe successive entries.
    pub fn waitForNotification(
        self: *Client,
        method: []const u8,
        predicate: ?*const fn (params: ?std.json.Value) bool,
        timeout: std.Io.Timeout,
    ) WaitError!lsp.JsonRPCMessage.Notification {
        const message = try self.scan(.{ .kind = .notification, .method = method, .predicate = predicate }, timeout);
        return message.notification;
    }

    /// Waits for a server→client request with `method`; `predicate` further
    /// filters on the (untyped) params. `workspace/configuration` is answered
    /// automatically during the scan, so waiting on it only observes.
    pub fn waitForOutboundRequest(
        self: *Client,
        method: []const u8,
        predicate: ?*const fn (params: ?std.json.Value) bool,
        timeout: std.Io.Timeout,
    ) WaitError!lsp.JsonRPCMessage.Request {
        const message = try self.scan(.{ .kind = .request, .method = method, .predicate = predicate }, timeout);
        return message.request;
    }

    const Match = struct {
        kind: enum { response, notification, request },
        method: ?[]const u8 = null,
        id: ?lsp.JsonRPCMessage.ID = null,
        predicate: ?*const fn (params: ?std.json.Value) bool = null,
    };

    fn scan(self: *Client, match: Match, timeout: std.Io.Timeout) WaitError!lsp.JsonRPCMessage {
        while (true) {
            self.transport.outbound_mutex.lockUncancelable(self.io);

            const found = self.scanLocked(match) catch |err| {
                self.transport.outbound_mutex.unlock(self.io);
                return err;
            };

            if (found) |message| {
                self.transport.outbound_mutex.unlock(self.io);
                return message;
            }
            if (self.transport.outbound_failed) {
                self.transport.outbound_mutex.unlock(self.io);
                return error.OutboundFailed;
            }

            // Reset under the mutex, then wait: a writer can only append and
            // set between the two, so the set is always observed.
            self.transport.outbound_event.reset();
            self.transport.outbound_mutex.unlock(self.io);

            self.transport.outbound_event.waitTimeout(self.io, timeout) catch |err| switch (err) {
                error.Timeout => return error.Timeout,
                else => |e| return e,
            };
        }
    }

    /// Called with the outbound mutex held. Grows the parse cache in lockstep
    /// with the transcript, answers any pending `workspace/configuration`
    /// request, and returns the first entry `match` selects.
    fn scanLocked(self: *Client, match: Match) WaitError!?lsp.JsonRPCMessage {
        const transcript = self.transport.transcript.items;
        while (self.parsed.items.len < transcript.len) {
            try self.parsed.append(self.allocator, null);
        }

        for (transcript, 0..) |json, i| {
            if (self.parsed.items[i] == null) {
                self.parsed.items[i] = std.json.parseFromSliceLeaky(
                    lsp.JsonRPCMessage,
                    self.allocator,
                    json,
                    .{
                        .ignore_unknown_fields = true,
                        .max_value_len = null,
                        .allocate = .alloc_always,
                    },
                ) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return error.BadTranscript,
                };
            }
            const message = self.parsed.items[i].?;

            if (i >= self.config_cursor) {
                switch (message) {
                    .request => |req| {
                        // Configuration requests are keyed by id, not method:
                        // the server sends `workspace/configuration` with
                        // id `request_ids.configuration` and matches replies
                        // on that id (Server.handleResponse).
                        if (req.id == .string and
                            std.mem.eql(u8, req.id.string, request_ids.configuration))
                        {
                            self.config_cursor = i + 1;
                            try self.answerConfiguration(req);
                        }
                    },
                    else => {},
                }
            }

            if (message == .notification and i < self.notify_cursor) continue;

            if (matches(message, match)) {
                if (message == .notification) self.notify_cursor = i + 1;
                return message;
            }
        }
        return null;
    }

    /// The auto-responder for `workspace/configuration`: a one-element array
    /// result carrying the toolchain paths the harness graph was built with,
    /// so settings resolve without a real client configuration source.
    fn answerConfiguration(self: *Client, req: lsp.JsonRPCMessage.Request) WaitError!void {
        const section = struct {
            zig_exe_path: []const u8,
            zig_lib_path: []const u8,
            global_cache_path: []const u8,
        }{
            .zig_exe_path = integration_options.zig_exe_path,
            .zig_lib_path = integration_options.zig_lib_path,
            .global_cache_path = integration_options.global_cache_path,
        };
        const envelope = .{
            .jsonrpc = "2.0",
            .id = req.id,
            .result = [_]@TypeOf(section){section},
        };
        const json = try std.json.Stringify.valueAlloc(
            self.allocator,
            envelope,
            .{ .emit_null_optional_fields = false },
        );
        defer self.allocator.free(json);
        self.transport.send(self.io, json) catch |err| switch (err) {
            error.Closed => return error.InboundClosed,
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
        };
    }

    fn sendValue(self: *Client, value: anytype) (error{OutOfMemory} || std.Io.QueueClosedError || std.Io.Cancelable)!void {
        // Same serialization options as the server's write funnel, so the
        // wire shape matches what production sends.
        const json = try std.json.Stringify.valueAlloc(
            self.allocator,
            value,
            .{ .emit_null_optional_fields = false },
        );
        defer self.allocator.free(json);
        try self.transport.send(self.io, json);
    }

    fn parseParams(self: *Client, params_json: ?[]const u8) error{ BadParams, OutOfMemory }!?std.json.Value {
        const json = params_json orelse return null;
        // `params_json` is a scenario-owned literal; a parse failure is a
        // harness bug, so it fails loudly instead of reaching the server.
        return std.json.parseFromSliceLeaky(std.json.Value, self.allocator, json, .{
            .ignore_unknown_fields = true,
            .max_value_len = null,
            .allocate = .alloc_always,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.BadParams,
        };
    }
};

fn matches(message: lsp.JsonRPCMessage, match: Client.Match) bool {
    switch (message) {
        .response => |response| {
            if (match.kind != .response) return false;
            const response_id = response.id orelse return false;
            if (match.id) |wanted| {
                return response_id.eql(wanted);
            }
            return true;
        },
        .notification => |notification| {
            if (match.kind != .notification) return false;
            return matchMethodAndParams(notification.method, notification.params, match);
        },
        .request => |request| {
            if (match.kind != .request) return false;
            return matchMethodAndParams(request.method, request.params, match);
        },
    }
}

fn matchMethodAndParams(method: []const u8, params: ?std.json.Value, match: Client.Match) bool {
    if (match.method) |wanted| {
        if (!std.mem.eql(u8, method, wanted)) return false;
    }
    if (match.predicate) |predicate| {
        return predicate(params);
    }
    return true;
}
