//! Feasibility spike: drive zigscient's real compilation pipeline end to
//! end over a real fixture workspace — settings resolve → workspace
//! activation → Maker config load → compilation attach → `didOpen` →
//! project diagnostics — and prove each stage is observable.
//!
//! Flow: `initialize` (the client's configuration auto-answer unblocks
//! settings resolution during this wait) → `initialized` → wait the
//! compilation-attach hook → `didOpen` the clean exe root → wait
//! `publishDiagnostics` (this round runs the real `comp.update`) →
//! `didChange` adds a reference to the error declaration → wait
//! `publishDiagnostics` carrying the error. The hook gate is load-bearing: the attach chain is
//! fully asynchronous, and `generateProjectDiagnostics` silently skips
//! documents opened before attach, with no later event re-triggering
//! diagnostics.
//!
//! Fixture shape: the error declaration is unreferenced at check-in, so
//! Zig's demand-driven analysis never flags it and the exe build (and the
//! Maker run that must succeed before a compilation attaches) stays green.
//! The scenario adds a reference to it via `didChange` after the first
//! update, so the next `comp.update` re-analyzes with the new tree and
//! flags the semantic error through the real error bundle. The expected
//! line is derived from the `SPIKE-ERROR` marker.
//!
//! Assertions: the build-system check lands on `.success` (the production
//! check, not the test skip), the Maker run succeeded, a compilation is
//! attached with a non-zero id and a completed update, Aira is at its
//! default-enabled state, the root document's diagnostics carry the
//! semantic error on the marked line, and teardown is clean (spec-compliant
//! `shutdown` → `exit`, `.exiting_success`, no leaked state). The runner's comptime
//! `!builtin.is_test` guard covers the test-artifact assertion for the
//! whole binary.
//!
//! Timing: t0 = just before the root file's `didOpen` send, t1 = its
//! `publishDiagnostics` arrival; the delta prints in ms. The numbers get
//! recorded for default and Debug builds.

const std = @import("std");
const ls_kit = @import("ls-kit");

const inspect_mod = @import("../inspect.zig");
const scenarios_mod = @import("../scenarios.zig");

const Context = scenarios_mod.Context;

/// Watchdog budget for one wait. The watchdog only converts a hang into a
/// failure; it never orders anything. Two minutes covers a cold first Maker
/// run on a small fixture with room to spare.
const watchdog: std.Io.Timeout = .{
    .duration = .{ .raw = .fromMilliseconds(120_000), .clock = .awake },
};

pub const scenario: scenarios_mod.Scenario = .{
    .name = "spike_compile",
    .fixture = "spike",
    .run = run,
};

/// Fixture facts the drive phase needs, derived from the workspace copy.
const Fixture = struct {
    main_uri: []const u8,
    main_src: []const u8,
    /// 0-based line of the `SPIKE-ERROR` marker in `main_src`.
    marker_line: i64,
    build_uri: []const u8,
    workspace_uri: []const u8,
};

/// Access protocol: the scenario's drive thread writes this immediately
/// before each wait and reads it only through that wait, on the same
/// thread; one scenario runs per child process, so no other writer exists.
var wanted_diag_uri: []const u8 = "";

fn run(ctx: *Context) anyerror!void {
    const io = ctx.rtctx.io;
    const alloc = ctx.rtctx.arena;

    // The expected diagnostic line is derived from the fixture itself (the
    // `SPIKE-ERROR` marker), so moving the error does not require touching
    // the scenario.
    const ws = try std.Io.Dir.openDirAbsolute(io, ctx.workspace, .{});
    defer ws.close(io);
    const main_src = try std.Io.Dir.readFileAlloc(ws, io, "src/main.zig", alloc, .unlimited);

    const marker = std.mem.indexOf(u8, main_src, "SPIKE-ERROR") orelse
        return fail("fixture has no SPIKE-ERROR marker", .{});
    var marker_line: i64 = 0;
    for (main_src[0..marker]) |c| {
        if (c == '\n') marker_line += 1;
    }

    const fx = Fixture{
        .main_uri = try ls_kit.uri_util.fromPath(alloc, try std.fs.path.join(alloc, &.{ ctx.workspace, "src", "main.zig" })),
        .main_src = main_src,
        .marker_line = marker_line,
        .build_uri = try ls_kit.uri_util.fromPath(alloc, try std.fs.path.join(alloc, &.{ ctx.workspace, "build.zig" })),
        .workspace_uri = try ls_kit.uri_util.fromPath(alloc, ctx.workspace),
    };

    const manager = try scenarios_mod.createSettingsManager(ctx.rtctx, ctx.toolchain, ctx.argv0, alloc);
    const server = try ls_kit.Server.create(.{
        .io = io,
        .allocator = ctx.rtctx.gpa,
        .transport = &ctx.transport.transport,
        .settings_manager = manager,
    });
    defer server.destroy();

    const adapter = inspect_mod.Adapter.init(server);

    // Deterministic gate for the asynchronous attach chain: the drive waits
    // on this before the first `didOpen`, so the open can never race ahead
    // of the compilation attach.
    var compilation_attached: std.Io.Event = .unset;
    adapter.setCompilationAttachedHook(&compilation_attached);

    var loop_err: ?anyerror = null;
    const loop_thread = try std.Thread.spawn(.{}, runLoop, .{ server, &loop_err });

    // Failure-path cleanup is exit-only: the loop ends only on `exit`, and
    // joining a still-running loop would hang. `shutdown` is deliberately
    // not sent here — in a failed state it can be rejected, while `exit`
    // always stops the loop.
    drive(ctx, adapter, &compilation_attached, fx) catch |err| {
        ctx.client.notify("exit", null) catch {};
        loop_thread.join();
        // A dead loop makes the drive's waits time out; surface the real
        // cause instead of letting the watchdog error stand alone.
        if (loop_err) |lerr| {
            std.debug.print("spike_compile: server loop died: {s}\n", .{@errorName(lerr)});
        }
        return err;
    };

    // Spec-compliant lifecycle: `shutdown` (its response is still delivered —
    // responses are never dropped after the write gate closes), then `exit`.
    // Nothing is observed after this point, so the gate closing is harmless.
    const shutdown_id = try ctx.client.request("shutdown", null);
    const shutdown_resp = try ctx.client.waitForResponse(shutdown_id, watchdog);
    switch (shutdown_resp.result_or_error) {
        .@"error" => |e| return fail("shutdown failed: {s}", .{e.message}),
        .result => {},
    }

    try ctx.client.notify("exit", null);
    loop_thread.join();
    if (loop_err) |err| return err;

    // Teardown assertions; `checkTeardown` must run before `server.destroy`
    // (destroy blanks the store).
    const status = adapter.status();
    if (status != .exiting_success) {
        return fail("status after exit is {s}, expected .exiting_success", .{@tagName(status)});
    }
    const leaks = adapter.checkTeardown();
    if (leaks.any()) {
        return fail("teardown leaked: {d} outstanding requests, {d} in-flight loads", .{
            leaks.outstanding_requests,
            leaks.in_flight_loads,
        });
    }
}

fn drive(
    ctx: *Context,
    adapter: inspect_mod.Adapter,
    attached: *std.Io.Event,
    fx: Fixture,
) anyerror!void {
    const io = ctx.rtctx.io;
    const alloc = ctx.rtctx.arena;

    const Folder = struct { uri: []const u8, name: []const u8 };
    const init_params = .{
        .capabilities = .{
            .textDocument = .{ .publishDiagnostics = .{ .relatedInformation = true } },
        },
        .workspaceFolders = [_]Folder{.{
            .uri = fx.workspace_uri,
            .name = std.fs.path.basename(ctx.workspace),
        }},
    };
    const init_json = try std.json.Stringify.valueAlloc(alloc, init_params, .{ .emit_null_optional_fields = false });
    const init_id = try ctx.client.request("initialize", init_json);
    // This wait also lets the client's auto-responder answer the server's
    // `workspace/configuration` request, which unblocks settings resolution.
    _ = try ctx.client.waitForResponse(init_id, watchdog);

    const bss = adapter.bssCheck();
    if (bss != .success) return fail("bss_check is {s}, expected .success", .{@tagName(bss)});

    // `InitializedParams` is a required (empty) struct: the params object
    // must be present.
    try ctx.client.notify("initialized", "{}");

    attached.waitTimeout(io, watchdog) catch |err| switch (err) {
        error.Timeout => return fail("compilation never attached", .{}),
        else => return err,
    };

    // The root file's open drives the real `comp.update` round; its
    // publish is the timing endpoint.
    const t0 = std.Io.Clock.Timestamp.now(io, .awake);
    try ctx.client.notify("textDocument/didOpen", try openParams(alloc, fx.main_uri, fx.main_src));
    wanted_diag_uri = fx.main_uri;
    _ = try ctx.client.waitForNotification("textDocument/publishDiagnostics", &diagForWantedUri, watchdog);
    const t1 = std.Io.Clock.Timestamp.now(io, .awake);
    const elapsed = t0.durationTo(t1);
    std.debug.print("spike_compile: didOpen → first publishDiagnostics: {d}ms\n", .{
        @divFloor(elapsed.raw.nanoseconds, std.time.ns_per_ms),
    });

    // Reference the error declaration after the first update: Zig analyzes
    // demand-driven, so the unreferenced declaration is never flagged at
    // check-in, and the reference makes the next round re-analyze and flag
    // the semantic error. The Maker run is not re-triggered by source
    // edits (only the root-selection comment re-arms it), so the attached
    // compilation stays live.
    const changed_src = try std.mem.replaceOwned(
        u8,
        alloc,
        fx.main_src,
        "_ = std;",
        "_ = std;\n    _ = spike_error;",
    );
    const Change = ls_kit.lsp.types.TextDocument.ContentChangeEvent;
    const change_params = .{
        .textDocument = .{ .uri = fx.main_uri, .version = 2 },
        .contentChanges = [_]Change{.{
            .text_document_content_change_whole_document = .{ .text = changed_src },
        }},
    };
    const change_json = try std.json.Stringify.valueAlloc(alloc, change_params, .{ .emit_null_optional_fields = false });
    try ctx.client.notify("textDocument/didChange", change_json);
    wanted_diag_uri = fx.main_uri;
    const diag = try ctx.client.waitForNotification("textDocument/publishDiagnostics", &diagForWantedUri, watchdog);
    try assertMarkerDiagnostic(diag, fx);

    // Compilation state after the update round that produced the diagnostics
    // (the flag is set before publish, so this cannot race).
    const bld = adapter.buildFile(fx.build_uri) orelse
        return fail("no build-file handle for {s}", .{fx.build_uri});
    if (!adapter.makerRunSucceeded(bld)) return fail("the maker run did not succeed", .{});
    if (!inspect_mod.compilationAttached(bld)) return fail("compilation is not attached", .{});
    if (inspect_mod.compilationId(bld).eql(.zero)) return fail("compilation id is the zero sentinel", .{});
    if (!inspect_mod.updateCompleted(bld)) return fail("the compilation update never completed", .{});
    if (!adapter.airaEnabled()) return fail("Aira is disabled", .{});
}

fn openParams(alloc: std.mem.Allocator, uri: []const u8, text: []const u8) ![]const u8 {
    const params = .{
        .textDocument = .{
            .uri = uri,
            .languageId = "zig",
            .version = 1,
            .text = text,
        },
    };
    return std.json.Stringify.valueAlloc(alloc, params, .{ .emit_null_optional_fields = false });
}

fn diagForWantedUri(params: ?std.json.Value) bool {
    const params_value = params orelse return false;
    const uri = nested(params_value, &.{"uri"}) orelse return false;
    return uri == .string and std.mem.eql(u8, uri.string, wanted_diag_uri);
}

fn assertMarkerDiagnostic(diag: anytype, fx: Fixture) !void {
    const params = diag.params orelse return fail("publishDiagnostics without params", .{});
    const diags = nested(params, &.{"diagnostics"}) orelse return fail("publishDiagnostics without diagnostics", .{});
    if (diags != .array) return fail("diagnostics is not an array", .{});

    var found = false;
    for (diags.array.items) |d| {
        const line = nested(d, &.{ "range", "start", "line" }) orelse continue;
        if (line == .integer and line.integer == fx.marker_line) found = true;
        const message = nested(d, &.{"message"}) orelse continue;
        if (message == .string) {
            std.debug.print("spike_compile: line {d} diagnostic: {s}\n", .{ line_int(line), message.string });
        }
    }
    if (!found) {
        return fail("no diagnostic for the marked semantic error (line {d})", .{fx.marker_line});
    }
}

fn line_int(line: std.json.Value) i64 {
    return if (line == .integer) line.integer else -1;
}

fn nested(value: std.json.Value, keys: []const []const u8) ?std.json.Value {
    var cur = value;
    for (keys) |key| {
        cur = switch (cur) {
            .object => |obj| obj.get(key) orelse return null,
            else => return null,
        };
    }
    return cur;
}

fn runLoop(server: *ls_kit.Server, err_out: *?anyerror) void {
    server.loop() catch |err| {
        err_out.* = err;
    };
}

fn fail(comptime fmt: []const u8, args: anytype) error{ScenarioFailure} {
    std.debug.print("spike_compile: " ++ fmt ++ "\n", args);
    return error.ScenarioFailure;
}
