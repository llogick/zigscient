//! Work-done progress notifications: the component that owns the client's
//! progress surface.
//!
//! Progress is client-protocol surface, not document state: this component
//! owns the notification table, the capability flag, and the token
//! lifecycle. The lifecycle is guard-owned: `start` returns a `Guard` whose
//! `end` is the only way an End message is emitted, so "ended exactly once"
//! holds by construction — every caller pairs `start` with `defer guard.end()`
//! and the success path only flips `guard.status`. A guard with no token
//! (client unsupported, notifications disabled, or a failed start send) is a
//! valid no-op, so callers never branch.
//!
//! Sends go through the `ClientChannel` (gated, uncancellable frames).
//! `disable_notifications` is read at call time from the settings manager's
//! current settings — the same source the store's resolved snapshot is built
//! from — so a settings refresh takes effect on the next start/end.

const std = @import("std");
const lsp = @import("lsp");
const Settings = @import("../settings/Default.zig");
const ClientChannel = @import("ClientChannel.zig");
const request_ids = @import("../util/request_ids.zig");

const log = std.log.scoped(.ls_progress);

const Progress = @This();

channel: *ClientChannel,
settings: *const Settings,
/// The client reported `window.workDoneProgress` at `initialize`.
supports_work_done_progress: bool = false,
/// Monotonic token-id source; `acq_rel` so starts from multiple lanes do not
/// collide. Token strings are `"<notification-id>-<token-id>"`.
token_count: std.atomic.Value(i32) = .init(0),
notifications: [@typeInfo(ProgressNotificationIndex).@"enum".field_names.len]Notification = .{
    .{
        .id = request_ids.progress_prefix ++ "config",
        .title = "Retrieving Configuration",
    },
    .{
        .id = request_ids.progress_prefix ++ "maker",
        .title = "Preparing Build",
    },
    .{
        .id = request_ids.progress_prefix ++ "compilations",
        .title = "Updating Compilation",
    },
},

/// window/workDoneProgress notification data.
const Notification = struct {
    /// Prefixed with "s2c-wdp-" (see Server.handleResponse). A suffix of
    /// "-{count}" is added to it.
    id: []const u8,
    title: []const u8,
};

// Keep in sync with the `notifications` field.
const ProgressNotificationIndex = enum {
    config_progress,
    maker_progress,
    compilation_progress,
};

pub const EndStatus = enum { success, failure };

pub fn init(channel: *ClientChannel, settings: *const Settings) Progress {
    return .{ .channel = channel, .settings = settings };
}

/// A started notification. `end` is its single exit funnel; see the type
/// docs for the exactly-once construction and the defer precondition.
pub const Guard = struct {
    progress: *Progress,
    /// Null when `start` had nothing to announce: `end` is then a no-op.
    token: ?lsp.types.ProgressToken = null,
    /// Wire status of the pending End: `.failure` until the work is known
    /// good. Set before the guard's `defer` fires.
    status: EndStatus = .failure,
    ended: bool = false,

    /// Sends the End (when a token was started) and frees the token string
    /// on every path past that. Idempotent: a second call is a no-op, so an
    /// explicit end followed by the defer backstop is safe.
    ///
    /// Precondition: a guard whose `end` never runs leaks the token string —
    /// every `start` must be paired with `defer guard.end()`.
    pub fn end(self: *Guard) void {
        if (self.ended) return;
        self.ended = true;
        const token = self.token orelse return;
        defer self.progress.channel.allocator.free(token.string);
        const message: []const u8 = switch (self.status) {
            .failure => "Failure",
            .success => "Success",
        };
        self.progress.channel.notify("$/progress", .{
            .token = token,
            .value = lsp.types.window.work_done_progress.End{ .message = message },
        }) catch |e| log.err("WorkDoneProgress: failed to send an End message: {}", .{e});
    }
};

/// Announces the start of a work-done progress notification: sends
/// `window/workDoneProgress/create` and a `$/progress` begin for the
/// notification's entry. Returns the guard that owns the token's ending;
/// when progress is unsupported, disabled, or a send fails, the guard is a
/// no-op (no wire traffic, no token).
pub fn start(self: *Progress, kind: ProgressNotificationIndex, message: []const u8) Guard {
    if (!self.supports_work_done_progress) return .{ .progress = self };
    if (self.settings.disable_notifications) return .{ .progress = self };

    const notification = self.notifications[@backingInt(kind)];
    const token_id = self.token_count.fetchAdd(1, .acq_rel);
    const token_string = self.channel.allocator.print("{s}-{d}", .{ notification.id, token_id }) catch return .{ .progress = self };
    const token: lsp.types.ProgressToken = .{ .string = token_string };

    self.channel.request(.{ .string = token_string }, "window/workDoneProgress/create", lsp.types.window.work_done_progress.CreateParams{
        .token = token,
    }) catch |e| {
        log.err("WorkDoneProgress: failed to send a CreateParams message: {}", .{e});
        self.channel.allocator.free(token_string);
        return .{ .progress = self };
    };

    self.channel.notify("$/progress", .{
        .token = token,
        .value = lsp.types.window.work_done_progress.Begin{
            .title = notification.title,
            .message = message,
        },
    }) catch |e| {
        log.err("WorkDoneProgress: failed to send a Begin message: {}", .{e});
        self.channel.allocator.free(token_string);
        return .{ .progress = self };
    };
    return .{ .progress = self, .token = token };
}
