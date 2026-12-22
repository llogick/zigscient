//! Progress component + client channel: the guard-owned token lifecycle at
//! unit level.
//!
//! Covers the structural guarantees of `server/Progress.zig`: the no-traffic
//! paths (unsupported client, disabled notifications, no transport, closed
//! gate), the create/begin wire pair of a started round, exactly one End
//! carrying the guard's status (a double `end` is a no-op), and monotonic
//! token ids (`std.testing.allocator` fails the test on any leak). The
//! send-failure paths log at err level by design, and the test runner counts
//! every err log as a test failure, so they are not unit-testable through
//! the production catch arms. The frozen wire format is guarded end-to-end
//! by the integration scenarios; the diagnostics call site's exit paths live
//! in `lsp_features/project_diagnostics.zig`.

const std = @import("std");
const ls_kit = @import("ls-kit");

const TestTransport = @import("harness/loop.zig").TestTransport;

const io = std.testing.io;
const allocator = std.testing.allocator;

const token_prefix = "s2c-wdp-";

/// A Progress wired to a recording transport with a default settings snapshot
/// (notifications enabled) and a supporting client. Heap-allocated because
/// the channel points at the transport inside it.
const Env = struct {
    tt: TestTransport,
    channel: ls_kit.ClientChannel,
    progress: ls_kit.Progress,
    settings: ls_kit.Settings,

    fn init() !*Env {
        const env = try allocator.create(Env);
        errdefer allocator.destroy(env);
        env.* = .{
            .tt = TestTransport.init(io, allocator),
            .channel = undefined,
            .progress = undefined,
            .settings = .{},
        };
        env.channel = .{
            .io = io,
            .allocator = allocator,
            .transport = &env.tt.transport,
        };
        env.progress = ls_kit.Progress.init(&env.channel, &env.settings);
        env.progress.supports_work_done_progress = true;
        return env;
    }

    fn deinit(env: *Env) void {
        env.tt.deinit();
        allocator.destroy(env);
    }
};

test "progress - unsupported client produces no traffic" {
    var env = try Env.init();
    defer env.deinit();
    env.progress.supports_work_done_progress = false;

    var guard = env.progress.start(.config_progress, "msg");
    guard.status = .success;
    guard.end();
    guard.end();

    try std.testing.expectEqual(@as(usize, 0), env.tt.outbound.items.len);
}

test "progress - disabled notifications produce no traffic" {
    var env = try Env.init();
    defer env.deinit();
    env.settings.disable_notifications = true;

    var guard = env.progress.start(.config_progress, "msg");
    guard.end();

    try std.testing.expectEqual(@as(usize, 0), env.tt.outbound.items.len);
}

test "progress - no transport produces no traffic and no leak" {
    var env = try Env.init();
    defer env.deinit();
    env.channel.transport = null;

    var guard = env.progress.start(.config_progress, "msg");
    // The token exists (start had somewhere to "send" in principle) but every
    // write is a no-op; `end` must not emit or leak.
    try std.testing.expect(guard.token != null);
    guard.status = .success;
    guard.end();

    try std.testing.expectEqual(@as(usize, 0), env.tt.outbound.items.len);
}

test "progress - closed gate drops every write" {
    var env = try Env.init();
    defer env.deinit();
    var closed: std.atomic.Value(bool) = .init(true);
    env.channel.gate = &closed;

    var guard = env.progress.start(.config_progress, "msg");
    guard.status = .success;
    guard.end();

    try std.testing.expectEqual(@as(usize, 0), env.tt.outbound.items.len);
}

test "progress - started round emits create + begin, ends exactly once with the status" {
    var env = try Env.init();
    defer env.deinit();

    var guard = env.progress.start(.config_progress, "the message");
    try std.testing.expect(guard.token != null);
    try std.testing.expectEqual(@as(usize, 2), env.tt.outbound.items.len);

    guard.status = .success;
    guard.end();
    // A second end is a no-op: the wire keeps exactly one End.
    guard.end();
    try std.testing.expectEqual(@as(usize, 3), env.tt.outbound.items.len);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const round = try extractRound(arena.allocator(), env, 0);
    try std.testing.expectEqualStrings("Retrieving Configuration", round.begin_title);
    try std.testing.expectEqualStrings("the message", round.begin_message);
    try std.testing.expectEqualStrings("Success", round.end_message);
}

test "progress - the default status ends as Failure" {
    var env = try Env.init();
    defer env.deinit();

    var guard = env.progress.start(.maker_progress, "msg");
    guard.end();

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const round = try extractRound(arena.allocator(), env, 0);
    try std.testing.expectEqualStrings("Preparing Build", round.begin_title);
    try std.testing.expectEqualStrings("Failure", round.end_message);
}

test "progress - token ids are monotonic across rounds" {
    var env = try Env.init();
    defer env.deinit();

    var first = env.progress.start(.config_progress, "one");
    first.end();
    var second = env.progress.start(.config_progress, "two");
    second.end();

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const round1 = try extractRound(arena.allocator(), env, 0);
    const round2 = try extractRound(arena.allocator(), env, 3);
    try std.testing.expect(!std.mem.eql(u8, round1.create_id, round2.create_id));

    const suffix = token_prefix ++ "config-";
    const id1 = try std.fmt.parseInt(i32, round1.create_id[suffix.len..], 10);
    const id2 = try std.fmt.parseInt(i32, round2.create_id[suffix.len..], 10);
    try std.testing.expect(id2 > id1);
}

/// The three messages of one round (create request, begin, end), with the
/// wire invariants every round must hold asserted inline: methods, token
/// consistency across the three, the begin/end kinds, and the token prefix.
/// Returns the fields tests compare against, duped into `arena`.
fn extractRound(arena: std.mem.Allocator, env: *Env, base: usize) !RoundFields {
    var p0 = try std.json.parseFromSlice(std.json.Value, allocator, env.tt.outbound.items[base + 0], .{});
    defer p0.deinit();
    var p1 = try std.json.parseFromSlice(std.json.Value, allocator, env.tt.outbound.items[base + 1], .{});
    defer p1.deinit();
    var p2 = try std.json.parseFromSlice(std.json.Value, allocator, env.tt.outbound.items[base + 2], .{});
    defer p2.deinit();

    try std.testing.expectEqualStrings("window/workDoneProgress/create", try stringAt(p0.value, &.{"method"}));
    const create_id = try stringAt(p0.value, &.{"id"});
    try std.testing.expectEqualStrings(create_id, try stringAt(p0.value, &.{ "params", "token" }));
    try std.testing.expect(std.mem.startsWith(u8, create_id, token_prefix));

    try std.testing.expectEqualStrings("$/progress", try stringAt(p1.value, &.{"method"}));
    try std.testing.expectEqualStrings(create_id, try stringAt(p1.value, &.{ "params", "token" }));
    try std.testing.expectEqualStrings("begin", try stringAt(p1.value, &.{ "params", "value", "kind" }));

    try std.testing.expectEqualStrings("$/progress", try stringAt(p2.value, &.{"method"}));
    try std.testing.expectEqualStrings(create_id, try stringAt(p2.value, &.{ "params", "token" }));
    try std.testing.expectEqualStrings("end", try stringAt(p2.value, &.{ "params", "value", "kind" }));

    return .{
        .create_id = try arena.dupe(u8, create_id),
        .begin_title = try arena.dupe(u8, try stringAt(p1.value, &.{ "params", "value", "title" })),
        .begin_message = try arena.dupe(u8, try stringAt(p1.value, &.{ "params", "value", "message" })),
        .end_message = try arena.dupe(u8, try stringAt(p2.value, &.{ "params", "value", "message" })),
    };
}

const RoundFields = struct {
    create_id: []const u8,
    begin_title: []const u8,
    begin_message: []const u8,
    end_message: []const u8,
};

fn stringAt(value: std.json.Value, path: []const []const u8) ![]const u8 {
    var cur = value;
    for (path) |key| {
        cur = switch (cur) {
            .object => |object| object.get(key) orelse return error.MissingKey,
            else => return error.NotAnObject,
        };
    }
    return switch (cur) {
        .string => |string| string,
        else => error.NotAString,
    };
}
