//! Bidirectional in-memory `lsp.Transport` for the integration harness.
//!
//! Inbound (client → server): the client `send`s decoded JSON-RPC payloads;
//! the server's reader lane consumes them through `readJsonMessage`, which
//! blocks on a cancellable FIFO (`std.Io.Queue` — the same queue type the
//! server's own reader lane uses) until a message arrives, the queue closes,
//! or the lane is cancelled. A closed queue surfaces as `error.EndOfStream`,
//! ending the loop exactly like EOF on a real stream. Blocking here is safe:
//! only the lane reads, and the loop keeps dispatching from its own queue.
//!
//! Outbound (server → client): every client-bound write is captured into an
//! append-only transcript and broadcast through one `std.Io.Event`. Waiters
//! scan the transcript under the outbound mutex, reset the event under that
//! same lock, then wait — a writer can only append and set between the reset
//! and the wait, so no wakeup is lost. There are no sleeps and no timeouts in
//! the ordering path; callers pass an explicit `std.Io.Timeout` whose only job
//! is to turn a hang into a failure.
//!
//! Allocator invariant: the reader lane frees every inbound payload with
//! `server.allocator`, so the transport must be constructed with the same
//! allocator the Server is created with. Outbound copies use it too; `deinit`
//! frees everything the transport still owns.

const std = @import("std");
const ls_kit = @import("ls-kit");
const lsp = ls_kit.lsp;

/// Inbound messages the client may have in flight before the reader lane
/// drains them; `send` blocks the client beyond this. Scenarios send a
/// handful of messages, so the bound is never close in practice.
pub const inbound_capacity = 64;

pub const IntegrationTransport = struct {
    transport: lsp.Transport,
    allocator: std.mem.Allocator,

    /// Client → server. `send` puts; the server's reader lane gets.
    inbound: std.Io.Queue([]u8),
    inbound_buffer: [][]u8,

    /// Server → client transcript, append-only, guarded by `outbound_mutex`.
    outbound_mutex: std.Io.Mutex = .init,
    transcript: std.ArrayList([]u8) = .empty,
    /// Broadcast side of the transcript: set on every capture, including a
    /// capture failure, so waiters wake and can observe `outbound_failed`.
    outbound_event: std.Io.Event = .unset,
    /// Set when capturing an outbound message failed. Waiters surface it
    /// instead of hanging; mirrors `TestTransport.outbound_failed`.
    outbound_failed: bool = false,

    /// The Server stores a pointer to `transport`, so the caller must keep
    /// this allocation stable (heap-allocated, never moved).
    pub fn init(allocator: std.mem.Allocator) error{OutOfMemory}!*IntegrationTransport {
        const self = try allocator.create(IntegrationTransport);
        errdefer allocator.destroy(self);

        const buffer = try allocator.alloc([]u8, inbound_capacity);
        errdefer allocator.free(buffer);

        self.* = .{
            .transport = .{ .vtable = &vtable },
            .allocator = allocator,
            .inbound = .init(buffer),
            .inbound_buffer = buffer,
        };
        return self;
    }

    /// Frees the transcript, any inbound payload the lane never consumed, and
    /// the queue buffer. Call after the server loop has returned: the lane is
    /// stopped by then, so draining with `getUncancelable` cannot race a
    /// reader.
    pub fn deinit(self: *IntegrationTransport, io: std.Io) void {
        var buffer: [8][]u8 = undefined;
        while (true) {
            // The queue is never closed, so `error.Closed` cannot occur;
            // breaking defensively leaks nothing the caller still needs.
            const count = self.inbound.getUncancelable(io, &buffer, 0) catch break;
            if (count == 0) break;
            for (buffer[0..count]) |message| self.allocator.free(message);
        }
        for (self.transcript.items) |message| self.allocator.free(message);
        self.transcript.deinit(self.allocator);
        self.allocator.free(self.inbound_buffer);
        self.allocator.destroy(self);
    }

    /// Client → server: queue one decoded JSON-RPC payload. Ownership moves to
    /// the reader lane, which frees it with `server.allocator`.
    pub fn send(
        self: *IntegrationTransport,
        io: std.Io,
        json: []const u8,
    ) (error{OutOfMemory} || std.Io.QueueClosedError || std.Io.Cancelable)!void {
        const copy = try self.allocator.dupe(u8, json);
        errdefer self.allocator.free(copy);
        // On error nothing was queued, so the errdefer frees the copy; on
        // success ownership moved to the lane.
        try self.inbound.putOne(io, copy);
    }

    const vtable: lsp.Transport.VTable = .{
        .readJsonMessage = &readJsonMessage,
        .writeJsonMessage = &writeJsonMessage,
    };

    fn readJsonMessage(
        transport: *lsp.Transport,
        io: std.Io,
        _: std.mem.Allocator,
    ) lsp.Transport.ReadError![]u8 {
        const self: *IntegrationTransport = @fieldParentPtr("transport", transport);
        return self.inbound.getOne(io) catch |err| switch (err) {
            // Closed inbound = no more client messages: the loop ends on EOF
            // exactly like it would on a closed real stream.
            error.Closed => error.EndOfStream,
            else => |e| e,
        };
    }

    fn writeJsonMessage(
        transport: *lsp.Transport,
        io: std.Io,
        json_message: []const u8,
    ) lsp.Transport.WriteError!void {
        const self: *IntegrationTransport = @fieldParentPtr("transport", transport);
        self.outbound_mutex.lockUncancelable(io);
        defer self.outbound_mutex.unlock(io);

        const copy = self.allocator.dupe(u8, json_message) catch {
            self.outbound_failed = true;
            self.outbound_event.set(io);
            return;
        };
        self.transcript.append(self.allocator, copy) catch {
            self.allocator.free(copy);
            self.outbound_failed = true;
            self.outbound_event.set(io);
            return;
        };
        self.outbound_event.set(io);
    }
};
