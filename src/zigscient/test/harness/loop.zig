//! Drives `Server.loop` through an in-memory transport so the main loop, the
//! blocking policy and the client-bound writes can be tested end to end.
//!
//! The transport hands the loop one pre-queued JSON message at a time and
//! records every message the server writes. It deliberately does not reproduce
//! the `Content-Length` framing: the vtable contract is already the decoded
//! payload (compare `lsp.Transport.Stdio.readJsonMessage`), and the framing
//! belongs to lsp_kit.
//!
//! Messages are queued before `run`, and the queue must end with `exit`;
//! `loop` then returns by itself. Reading past the queue returns
//! `error.EndOfStream`, so a test that forgets `exit` fails loudly instead of
//! blocking.

const std = @import("std");
const ls_kit = @import("ls-kit");
const context = @import("context.zig");

const lsp = ls_kit.lsp;

pub const TestTransport = struct {
    transport: lsp.Transport,
    allocator: std.mem.Allocator,
    io: std.Io,

    /// Messages queued for the loop. `inbound[inbound_index..]` is still owned
    /// by this struct; a message moves to the loop when it is read.
    inbound: std.ArrayList([]u8) = .empty,
    inbound_index: usize = 0,

    /// Client-bound messages, in write order, owned by this struct.
    outbound: std.ArrayList([]u8) = .empty,
    outbound_mutex: std.Io.Mutex = .init,
    /// Set if recording a client-bound message failed. Tests assert on it.
    outbound_failed: bool = false,

    /// Called by whichever thread reads an inbound message, before the loop
    /// parses it: normally the loop thread, but during a serialized drain the
    /// one-message read-ahead reads on a scout task. Only one reader is active at
    /// a time, but a hook may run on a worker, so it must be thread-safe and
    /// must not assume it is the loop thread.
    on_read: ?*const fn (ctx: *anyopaque, json: []const u8) void = null,
    on_read_ctx: ?*anyopaque = null,

    pub fn init(io: std.Io, allocator: std.mem.Allocator) TestTransport {
        return .{
            .transport = .{ .vtable = &vtable },
            .allocator = allocator,
            .io = io,
        };
    }

    const vtable: lsp.Transport.VTable = .{
        .readJsonMessage = &TestTransport.readJsonMessage,
        .writeJsonMessage = &TestTransport.writeJsonMessage,
    };

    pub fn deinit(self: *TestTransport) void {
        for (self.inbound.items[self.inbound_index..]) |message| self.allocator.free(message);
        self.inbound.deinit(self.allocator);
        for (self.outbound.items) |message| self.allocator.free(message);
        self.outbound.deinit(self.allocator);
    }

    pub fn enqueue(self: *TestTransport, json: []const u8) !void {
        const copy = try self.allocator.dupe(u8, json);
        errdefer self.allocator.free(copy);
        try self.inbound.append(self.allocator, copy);
    }

    fn readJsonMessage(transport: *lsp.Transport, _: std.Io, _: std.mem.Allocator) lsp.Transport.ReadError![]u8 {
        const self: *TestTransport = @fieldParentPtr("transport", transport);
        if (self.inbound_index == self.inbound.items.len) return error.EndOfStream;

        const message = self.inbound.items[self.inbound_index];
        self.inbound_index += 1;

        if (self.on_read) |on_read| on_read(self.on_read_ctx.?, message);

        // Ownership moves to the loop, which frees it.
        return message;
    }

    fn writeJsonMessage(transport: *lsp.Transport, io: std.Io, json_message: []const u8) lsp.Transport.WriteError!void {
        const self: *TestTransport = @fieldParentPtr("transport", transport);
        self.outbound_mutex.lockUncancelable(io);
        defer self.outbound_mutex.unlock(io);

        const copy = self.allocator.dupe(u8, json_message) catch {
            self.outbound_failed = true;
            return;
        };
        self.outbound.append(self.allocator, copy) catch {
            self.allocator.free(copy);
            self.outbound_failed = true;
        };
    }
};

/// One server, one `loop` call. Allocate with `init` (the server stores a
/// pointer to the transport, so the harness must not move).
pub const LoopHarness = struct {
    server: *ls_kit.Server,
    transport: TestTransport,
    /// Arena for test-owned allocations, mirroring `harness.Context`.
    arena: std.heap.ArenaAllocator,
    allocator: std.mem.Allocator,
    io: std.Io,

    pub fn init() !*LoopHarness {
        const allocator = std.testing.allocator;
        const harness = try allocator.create(LoopHarness);
        errdefer allocator.destroy(harness);

        harness.* = .{
            .server = undefined,
            .transport = .init(std.testing.io, allocator),
            .arena = .init(allocator),
            .allocator = allocator,
            .io = std.testing.io,
        };
        errdefer harness.transport.deinit();

        harness.server = try context.createServer(&harness.transport.transport);
        return harness;
    }

    pub fn deinit(harness: *LoopHarness) void {
        const allocator = harness.allocator;
        harness.server.destroy();
        harness.transport.deinit();
        harness.arena.deinit();
        allocator.destroy(harness);
    }

    pub fn run(harness: *LoopHarness) !void {
        try harness.server.loop();
        try std.testing.expect(!harness.transport.outbound_failed);
    }

    pub fn enqueue(harness: *LoopHarness, json: []const u8) !void {
        try harness.transport.enqueue(json);
    }

    pub fn enqueueFmt(harness: *LoopHarness, comptime fmt: []const u8, args: anytype) !void {
        const json = try std.fmt.allocPrint(harness.allocator, fmt, args);
        defer harness.allocator.free(json);
        try harness.transport.enqueue(json);
    }

    pub fn outboundCount(harness: *const LoopHarness) usize {
        return harness.transport.outbound.items.len;
    }

    pub fn outbound(harness: *const LoopHarness, index: usize) []const u8 {
        return harness.transport.outbound.items[index];
    }

    /// Index of the first client-bound response with the given numeric id.
    pub fn responseIndex(harness: *const LoopHarness, id: i64) !?usize {
        for (harness.transport.outbound.items, 0..) |message, index| {
            var parsed = try std.json.parseFromSlice(std.json.Value, harness.allocator, message, .{});
            defer parsed.deinit();

            const object = switch (parsed.value) {
                .object => |object| object,
                else => continue,
            };
            const response_id = object.get("id") orelse continue;
            switch (response_id) {
                .integer => |value| if (value == id) return index,
                else => continue,
            }
        }
        return null;
    }

    /// Index of the first client-bound notification for `method`.
    pub fn notificationIndex(harness: *const LoopHarness, method: []const u8) !?usize {
        for (harness.transport.outbound.items, 0..) |message, index| {
            var parsed = try std.json.parseFromSlice(std.json.Value, harness.allocator, message, .{});
            defer parsed.deinit();

            const object = switch (parsed.value) {
                .object => |object| object,
                else => continue,
            };
            const message_method = object.get("method") orelse continue;
            switch (message_method) {
                .string => |value| if (std.mem.eql(u8, value, method)) return index,
                else => continue,
            }
        }
        return null;
    }

    /// Number of client-bound messages (requests or notifications) for `method`.
    /// Takes the write mutex because it is also called from `on_read`, where a
    /// `wait_group` task may be writing at the same time.
    pub fn countByMethod(harness: *LoopHarness, method: []const u8) !usize {
        harness.transport.outbound_mutex.lockUncancelable(harness.io);
        defer harness.transport.outbound_mutex.unlock(harness.io);

        var count: usize = 0;
        for (harness.transport.outbound.items) |message| {
            var parsed = try std.json.parseFromSlice(std.json.Value, harness.allocator, message, .{});
            defer parsed.deinit();

            const object = switch (parsed.value) {
                .object => |object| object,
                else => continue,
            };
            const message_method = object.get("method") orelse continue;
            switch (message_method) {
                .string => |value| if (std.mem.eql(u8, value, method)) {
                    count += 1;
                },
                else => continue,
            }
        }
        return count;
    }
};
