//! The diagnostics progress guard's exit paths, driven through the
//! `diagnostics.test_hooks.update` seam.
//!
//! The seam replaces the compilation-update step, so a synthetic build slot
//! (a `Build` with a dummy compilation and a state carrying the project
//! root) can drive every outcome without a real compiler: on the failure
//! paths the hook fails before anything else touches the compilation. Each
//! round must put exactly one create + one begin + one End on the wire, with
//! the End carrying "Failure" — the server-crash regression (a failing round
//! leaving the token dangling or ended twice) generalized to every failure
//! outcome, including cancellation, which must also propagate.
//!
//! The success outcome's End-Success pair needs a real compilation (the path
//! after a successful update calls into it) and is covered end-to-end by the
//! integration scenario's disarm round.

const std = @import("std");
const ls_kit = @import("ls-kit");

const context = @import("../harness/context.zig");
const TestTransport = @import("../harness/loop.zig").TestTransport;

const allocator = std.testing.allocator;

const token_prefix = "s2c-wdp-compilations-";

const Outcome = enum { unexpected, out_of_memory, canceled };

var outcome: Outcome = .unexpected;

fn seamHook(comp: *ls_kit.compiler.Compilation) ls_kit.compiler.Compilation.UpdateError!void {
    _ = comp;
    return switch (outcome) {
        .unexpected => error.Unexpected,
        .out_of_memory => error.OutOfMemory,
        .canceled => error.Canceled,
    };
}

test "project diagnostics - a failed update ends the token once, as Failure" {
    try testRound(.unexpected, false);
}

test "project diagnostics - an OOM update ends the token once, as Failure" {
    try testRound(.out_of_memory, false);
}

test "project diagnostics - a canceled update propagates and ends the token once, as Failure" {
    try testRound(.canceled, true);
}

fn testRound(expected: Outcome, expect_canceled: bool) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var tt = TestTransport.init(std.testing.io, allocator);
    const server = try context.createServer(&tt.transport);
    defer tt.deinit();
    defer server.destroy();

    // The synthetic build stands in for an attached compilation; the progress
    // and publish-diagnostics capabilities the initialize handshake would set
    // are set directly.
    server.progress.supports_work_done_progress = true;
    server.client_capabilities.supports_publish_diagnostics = true;

    const uri = "file:///nonexistent/project_diagnostics.zig";
    try server.document_store.openLspSyncedDocument(uri, "pub const x: i32 = 1;\n");
    const handle = server.document_store.getHandle(uri) orelse return error.MissingHandle;

    // The failure paths touch the compilation only through `file_system_inputs`
    // (before the seam) and the seam itself; every other field stays untouched.
    var inputs: std.ArrayList(u8) = .empty;
    var dummy: ls_kit.compiler.Compilation = undefined;
    dummy.file_system_inputs = &inputs;
    const comp_id = ls_kit.BldDoc.CompilationId.next();
    dummy.lsp_compilation_id = comp_id;

    var state: ls_kit.compiler.CompilationState = .{};
    state.project_root_path = "/nonexistent";

    var build: ls_kit.BldDoc.Build = .{
        .state = &state,
        .compilation = &dummy,
        .compilation_id = comp_id,
    };
    handle.computed_data.build = &build;
    defer handle.computed_data.build = null;

    outcome = expected;
    ls_kit.diagnostics.test_hooks.update = seamHook;
    defer ls_kit.diagnostics.test_hooks.update = null;

    const base = tt.outbound.items.len;
    const call = ls_kit.diagnostics.generateProjectDiagnostics(server.featureContext(arena.allocator()), handle);
    if (expect_canceled) {
        try std.testing.expectError(error.Canceled, call);
    } else {
        try call;
    }

    // Exactly one progress round hit the wire: create + begin + End on the
    // compilation lane, with the End carrying Failure. A failed round falls
    // through to parse diagnostics (a canceled round returns before the
    // fall-through), whose publish traffic is outside this test's subject,
    // so filter to the lane by token prefix.
    var lane_count: usize = 0;
    for (tt.outbound.items[base..]) |message| {
        if (std.mem.indexOf(u8, message, token_prefix) != null) lane_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), lane_count);

    var lane: [3]usize = undefined;
    var lane_i: usize = 0;
    for (tt.outbound.items[base..], base..) |message, index| {
        if (std.mem.indexOf(u8, message, token_prefix) != null) {
            lane[lane_i] = index;
            lane_i += 1;
        }
    }

    var p0 = try std.json.parseFromSlice(std.json.Value, allocator, tt.outbound.items[lane[0]], .{});
    defer p0.deinit();
    var p1 = try std.json.parseFromSlice(std.json.Value, allocator, tt.outbound.items[lane[1]], .{});
    defer p1.deinit();
    var p2 = try std.json.parseFromSlice(std.json.Value, allocator, tt.outbound.items[lane[2]], .{});
    defer p2.deinit();

    try std.testing.expectEqualStrings("window/workDoneProgress/create", try stringAt(p0.value, &.{"method"}));
    const token = try stringAt(p0.value, &.{"id"});
    try std.testing.expect(std.mem.startsWith(u8, token, token_prefix));

    try std.testing.expectEqualStrings("$/progress", try stringAt(p1.value, &.{"method"}));
    try std.testing.expectEqualStrings(token, try stringAt(p1.value, &.{ "params", "token" }));
    try std.testing.expectEqualStrings("begin", try stringAt(p1.value, &.{ "params", "value", "kind" }));
    try std.testing.expectEqualStrings("Updating Compilation", try stringAt(p1.value, &.{ "params", "value", "title" }));
    try std.testing.expectEqualStrings("/nonexistent", try stringAt(p1.value, &.{ "params", "value", "message" }));

    try std.testing.expectEqualStrings("$/progress", try stringAt(p2.value, &.{"method"}));
    try std.testing.expectEqualStrings(token, try stringAt(p2.value, &.{ "params", "token" }));
    try std.testing.expectEqualStrings("end", try stringAt(p2.value, &.{ "params", "value", "kind" }));
    try std.testing.expectEqualStrings("Failure", try stringAt(p2.value, &.{ "params", "value", "message" }));
}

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
