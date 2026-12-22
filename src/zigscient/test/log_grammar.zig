//! Grammar test for the log wire format.
//!
//! Every event in the registry below is rendered through the real Logger
//! pipeline — a fake vtable transport captures the JSON-RPC notification — and
//! the wire line must match the structured grammar exactly: `<scope:>13>: `
//! envelope, then `<event> key=value ...` with JSON-quoted strings and bare
//! null/bool/number tokens. The registry is the vocabulary API: renaming a
//! scope or an event, or drifting the envelope, fails this test.

const std = @import("std");
const ls_kit = @import("ls-kit");
const logkv = ls_kit.logkv;

const Transport = ls_kit.lsp.Transport;

var captured: [8192]u8 = undefined;
var captured_len: usize = 0;
var global_logger: *ls_kit.Logger = undefined;

fn captureWrite(_: *Transport, _: std.Io, json_message: []const u8) Transport.WriteError!void {
    if (json_message.len > captured.len) @panic("captured log line exceeds test buffer");
    @memcpy(captured[0..json_message.len], json_message);
    captured_len = json_message.len;
}

fn neverRead(_: *Transport, _: std.Io, _: std.mem.Allocator) Transport.ReadError![]u8 {
    return error.EndOfStream;
}

var fake_transport = Transport{
    .vtable = &.{ .readJsonMessage = &neverRead, .writeJsonMessage = &captureWrite },
};

/// A scoped-logger shim: logkv emits through static level methods, so these
/// route into the one Logger instance under test with the given scope.
fn wireLogType(comptime scope: @EnumLiteral()) type {
    return struct {
        pub fn err(comptime fmt: []const u8, args: anytype) void {
            global_logger.log(.err, scope, fmt, args);
        }
        pub fn warn(comptime fmt: []const u8, args: anytype) void {
            global_logger.log(.warn, scope, fmt, args);
        }
        pub fn info(comptime fmt: []const u8, args: anytype) void {
            global_logger.log(.info, scope, fmt, args);
        }
        pub fn debug(comptime fmt: []const u8, args: anytype) void {
            global_logger.log(.debug, scope, fmt, args);
        }
    };
}

/// Parses the captured notification and asserts the wire line's envelope
/// (the scope name before the first `|`) and the exact body after `| `.
fn expectWireLine(comptime scope: []const u8, comptime expected_body: []const u8) !void {
    const parsed = try std.json.parseFromSlice(
        std.json.Value,
        std.testing.allocator,
        captured[0..captured_len],
        .{},
    );
    defer parsed.deinit();
    const message = parsed.value.object.get("params").?.object.get("message").?.string;

    const colon = std.mem.indexOfScalar(u8, message, ':') orelse return error.MissingColon;
    const scope_part = std.mem.trim(u8, message[0..colon], " ");
    try std.testing.expectEqualStrings(scope, scope_part);
    const body = message[colon + 1 ..];
    try std.testing.expect(body.len >= 1 and body[0] == ' ');
    try std.testing.expectEqualStrings(expected_body, body[1..]);
}

test "log wire grammar: registry events" {
    var logger: ls_kit.Logger = .{ .level = .debug, .lsp_transport = &fake_transport, .dump_to_stderr = false };
    global_logger = &logger;

    const settings_log = wireLogType(.ls_settings);
    logkv.info(settings_log, "loaded", .{ .path = "/x/zls.json" });
    try expectWireLine("settings", "loaded path=\"/x/zls.json\"");

    logkv.info(settings_log, "changed", .{
        .source = "file",
        .field = "enable_build_on_save",
        .old = @as(?bool, null),
        .new = true,
    });
    try expectWireLine(
        "settings",
        "changed source=\"file\" field=\"enable_build_on_save\" old=null new=true",
    );

    const loop_log = wireLogType(.ls_loop);
    logkv.debug(loop_log, "dispatch", .{
        .mode = "serialized",
        .type = "notification",
        .method = "textDocument/didOpen",
        .waited_us = 0,
        .handled_us = 5632,
    });
    try expectWireLine(
        "loop",
        "dispatch mode=\"serialized\" type=\"notification\" method=\"textDocument/didOpen\" waited_us=0 handled_us=5632",
    );
    logkv.debug(loop_log, "dispatch", .{
        .mode = "serialized",
        .type = "response",
        .id = ls_kit.lsp.types.ID{ .string = "i_haz_configuration" },
        .waited_us = 0,
        .handled_us = 1,
    });
    try expectWireLine(
        "loop",
        "dispatch mode=\"serialized\" type=\"response\" id=\"i_haz_configuration\" waited_us=0 handled_us=1",
    );

    const configuration_log = wireLogType(.ls_configuration);
    logkv.debug(configuration_log, "request_sent", .{ .seq = 1, .reason = "initialized" });
    try expectWireLine("configuration", "request_sent seq=1 reason=\"initialized\"");
    logkv.debug(configuration_log, "response_handled", .{ .seq = 1 });
    try expectWireLine("configuration", "response_handled seq=1");
    logkv.debug(configuration_log, "response_failed", .{ .seq = 1 });
    try expectWireLine("configuration", "response_failed seq=1");

    const workspace_log = wireLogType(.ls_workspace);
    logkv.info(workspace_log, "added", .{ .uri = "file:///w" });
    try expectWireLine("workspace", "added uri=\"file:///w\"");
    logkv.info(workspace_log, "removed", .{ .uri = "file:///w" });
    try expectWireLine("workspace", "removed uri=\"file:///w\"");

    const doc_store_log = wireLogType(.ls_doc_store);
    logkv.info(doc_store_log, "loaded", .{ .path = "/w/build.zig" });
    try expectWireLine("doc_store", "loaded path=\"/w/build.zig\"");

    const zig_doc_log = wireLogType(.ls_zig_doc);
    logkv.debug(zig_doc_log, "build_file_resolved", .{
        .doc = "/w/a.zig",
        .build_file = "/w/build.zig",
    });
    try expectWireLine(
        "zig_doc",
        "build_file_resolved doc=\"/w/a.zig\" build_file=\"/w/build.zig\"",
    );

    const build_doc_log = wireLogType(.ls_build_doc);
    logkv.info(build_doc_log, "compilation_creating", .{ .uri = "/w/build.zig" });
    try expectWireLine("build_doc", "compilation_creating uri=\"/w/build.zig\"");
    logkv.debug(build_doc_log, "compilation_args", .{
        .uri = "/w/build.zig",
        .args = .{ .x = 1 },
    });
    try expectWireLine("build_doc", "compilation_args uri=\"/w/build.zig\" args={\"x\":1}");
}
