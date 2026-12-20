//! Basic compile scenario: open a clean fixture, prove a declaration is
//! resolved through the *compiled* Aira view rather than an AST-only
//! fallback, then drive a semantic-error edit and its revert through the
//! real diagnostics pipeline.
//!
//! Flow: `initialize` → `initialized` → wait the compilation-attach hook →
//! `didOpen` the clean exe root → wait `publishDiagnostics` (an empty
//! array; this round runs the real `comp.update`) → resolve a
//! function-local declaration through the compiled Aira view → `didChange`
//! injects a semantic error (with a reference in the same edit, so
//! demand-driven analysis flags it) → wait `publishDiagnostics` carrying
//! the error on the injected line → `didChange` reverts → wait
//! `publishDiagnostics` empty again.
//!
//! The compiled-view proof: two signals, neither producible by an AST-only
//! fallback (which never touches compiled AIR). (1) The live compilation's
//! AIR contains a debug-variable instruction for the declaration — this
//! requires the enclosing function's compiled AIR to be cached and active
//! and the declaration to have a compiled representation. (2) A
//! generation-checked AirEntry for the enclosing function's proto
//! corroborates: the current compilation incarnation produced that
//! function's AIR.
//!
//! The query target is function-local because the compiled view resolves
//! nodes through the enclosing function's compiled AIR — a top-level
//! declaration would silently fall back.
//!
//! Assertions: the build-system check lands on `.success`, the clean open
//! publishes no diagnostics, the query resolves through the compiled view,
//! the injected error is diagnosed on its line, the revert clears
//! diagnostics, and teardown is clean (spec-compliant `shutdown` → `exit`,
//! `.exiting_success`, no leaked state).
//!
//! Timing: t0 = just before the root file's `didOpen` send, t1 = its
//! `publishDiagnostics` arrival; the delta prints in ms.

const std = @import("std");
const ls_kit = @import("ls-kit");

const inspect_mod = @import("../inspect.zig");
const scenarios_mod = @import("../scenarios.zig");

const Context = scenarios_mod.Context;
const Ast = std.zig.Ast;

/// Watchdog budget for one wait. The watchdog only converts a hang into a
/// failure; it never orders anything. Two minutes covers a cold first Maker
/// run on a small fixture with room to spare.
const watchdog: std.Io.Timeout = .{
    .duration = .{ .raw = .fromMilliseconds(120_000), .clock = .awake },
};

pub const scenario: scenarios_mod.Scenario = .{
    .name = "basic_compile",
    .fixture = "basic",
    .run = run,
};

/// Fixture facts the drive phase needs, derived from the workspace copy.
const Fixture = struct {
    main_uri: []const u8,
    main_src: []const u8,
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

    const ws = try std.Io.Dir.openDirAbsolute(io, ctx.workspace, .{});
    defer ws.close(io);
    const main_src = try std.Io.Dir.readFileAlloc(ws, io, "src/main.zig", alloc, .unlimited);

    const fx = Fixture{
        .main_uri = try ls_kit.uri_util.fromPath(alloc, try std.fs.path.join(alloc, &.{ ctx.workspace, "src", "main.zig" })),
        .main_src = main_src,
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
            std.debug.print("basic_compile: server loop died: {s}\n", .{@errorName(lerr)});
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

    // The root file's open drives the real `comp.update` round; its publish
    // is the timing endpoint and the gate for the compiled-view query (the
    // update round completed before the publish, so workers are idle).
    const t0 = std.Io.Clock.Timestamp.now(io, .awake);
    try ctx.client.notify("textDocument/didOpen", try openParams(alloc, fx.main_uri, fx.main_src, 1));
    wanted_diag_uri = fx.main_uri;
    const diag_open = try ctx.client.waitForNotification("textDocument/publishDiagnostics", &diagForWantedUri, watchdog);
    const t1 = std.Io.Clock.Timestamp.now(io, .awake);
    std.debug.print("basic_compile: didOpen → first publishDiagnostics: {d}ms\n", .{
        @divFloor(t0.durationTo(t1).raw.nanoseconds, std.time.ns_per_ms),
    });
    try assertEmptyDiagnostics(diag_open, "clean open");

    // The compiled-view query runs here, on the drive thread, with the
    // update round complete and workers idle.
    try assertCompiledView(adapter, fx);

    // Inject a semantic error after the first update. The reference lives in
    // the same edit, so Zig's demand-driven analysis flags it on the next
    // round. Source edits do not re-trigger the Maker run, so the attached
    // compilation stays live.
    const changed_src = try std.mem.replaceOwned(
        u8,
        alloc,
        fx.main_src,
        "_ = point;",
        "_ = point;\n    const bad: u8 = \"not a u8\";\n    _ = bad;",
    );
    const bad_line = lineOf(changed_src, "const bad");
    try ctx.client.notify("textDocument/didChange", try changeParams(alloc, fx.main_uri, changed_src, 2));
    wanted_diag_uri = fx.main_uri;
    const diag_err = try ctx.client.waitForNotification("textDocument/publishDiagnostics", &diagForWantedUri, watchdog);
    try assertErrorDiagnostic(diag_err, bad_line);

    // Revert to the original text: the error is gone, so diagnostics clear.
    try ctx.client.notify("textDocument/didChange", try changeParams(alloc, fx.main_uri, fx.main_src, 3));
    wanted_diag_uri = fx.main_uri;
    const diag_revert = try ctx.client.waitForNotification("textDocument/publishDiagnostics", &diagForWantedUri, watchdog);
    try assertEmptyDiagnostics(diag_revert, "revert");
}

/// Prove the fixture's function-local declaration resolves through the
/// *compiled* Aira view, not the AST-only fallback. Both signals below are
/// impossible via the fallback path, which never touches compiled AIR: the
/// live compilation's AIR contains a debug-variable instruction for the
/// declaration, and the current compilation generation produced `main`'s
/// AIR.
fn assertCompiledView(adapter: inspect_mod.Adapter, fx: Fixture) !void {
    const doc = adapter.handle(fx.main_uri) orelse
        return fail("no document handle for {s}", .{fx.main_uri});
    const bld = adapter.buildFile(fx.build_uri) orelse
        return fail("no build-file handle for {s}", .{fx.build_uri});
    const build = &bld.build;

    const nodes = findNodes(&doc.tree) orelse
        return fail("fixture tree has no `point` var-decl or `main` fn-decl", .{});

    // The compiled-view proof: the live compilation's AIR must contain a
    // debug-variable instruction for `point`. This requires the function's
    // compiled AIR to be cached and active and the declaration to have a
    // compiled representation; an AST-only fallback never reaches it.
    if (!try adapter.compiledViewResolvesDecl(doc, nodes.point)) {
        return fail("`point` does not resolve through the compiled Aira view (no compiled dbg_var, or an Aira precondition is unmet)", .{});
    }

    // Corroboration: the live compilation incarnation produced `main`'s AIR
    // (generation-checked — a stale entry counts as absent).
    if (inspect_mod.airEntryForBuild(doc, build, nodes.main_proto) == null) {
        return fail("no generation-matched AirEntry for `main`'s fn proto", .{});
    }
}

/// The two nodes the compiled-view query needs: the `point` var-decl and
/// `main`'s fn proto (the key the compiled AIR is cached under).
const Nodes = struct {
    point: Ast.Node.Index,
    main_proto: Ast.Node.Index,
};

fn findNodes(tree: *const Ast) ?Nodes {
    var point: ?Ast.Node.Index = null;
    var main_proto: ?Ast.Node.Index = null;
    var buf: [1]Ast.Node.Index = undefined;
    for (tree.nodes.items(.tag), 0..) |tag, i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        switch (tag) {
            .local_var_decl,
            .global_var_decl,
            .simple_var_decl,
            .aligned_var_decl,
            => {
                const name_tok = tree.nodeMainToken(node) + 1;
                if (std.mem.eql(u8, tree.tokenSlice(name_tok), "point")) point = node;
            },
            .fn_decl => {
                const proto = tree.fullFnProto(&buf, node) orelse continue;
                const name_tok = proto.name_token orelse continue;
                if (std.mem.eql(u8, tree.tokenSlice(name_tok), "main")) {
                    main_proto = proto.ast.proto_node;
                }
            },
            else => {},
        }
    }
    const p = point orelse return null;
    const m = main_proto orelse return null;
    return .{ .point = p, .main_proto = m };
}

fn openParams(alloc: std.mem.Allocator, uri: []const u8, text: []const u8, version: i32) ![]const u8 {
    const params = .{
        .textDocument = .{
            .uri = uri,
            .languageId = "zig",
            .version = version,
            .text = text,
        },
    };
    return std.json.Stringify.valueAlloc(alloc, params, .{ .emit_null_optional_fields = false });
}

fn changeParams(alloc: std.mem.Allocator, uri: []const u8, text: []const u8, version: i32) ![]const u8 {
    const Change = ls_kit.lsp.types.TextDocument.ContentChangeEvent;
    const params = .{
        .textDocument = .{ .uri = uri, .version = version },
        .contentChanges = [_]Change{.{
            .text_document_content_change_whole_document = .{ .text = text },
        }},
    };
    return std.json.Stringify.valueAlloc(alloc, params, .{ .emit_null_optional_fields = false });
}

fn diagForWantedUri(params: ?std.json.Value) bool {
    const params_value = params orelse return false;
    const uri = nested(params_value, &.{"uri"}) orelse return false;
    return uri == .string and std.mem.eql(u8, uri.string, wanted_diag_uri);
}

fn assertEmptyDiagnostics(diag: anytype, context: []const u8) !void {
    const params = diag.params orelse
        return fail("publishDiagnostics without params ({s})", .{context});
    const diags = nested(params, &.{"diagnostics"}) orelse
        return fail("publishDiagnostics without diagnostics ({s})", .{context});
    if (diags != .array) return fail("diagnostics is not an array ({s})", .{context});
    if (diags.array.items.len != 0) {
        return fail("{s} publish has {d} diagnostics, expected 0", .{ context, diags.array.items.len });
    }
}

fn assertErrorDiagnostic(diag: anytype, bad_line: i64) !void {
    const params = diag.params orelse return fail("publishDiagnostics without params", .{});
    const diags = nested(params, &.{"diagnostics"}) orelse return fail("publishDiagnostics without diagnostics", .{});
    if (diags != .array) return fail("diagnostics is not an array", .{});

    var found = false;
    for (diags.array.items) |d| {
        const line = nested(d, &.{ "range", "start", "line" }) orelse continue;
        const message = nested(d, &.{"message"}) orelse continue;
        if (message == .string) {
            std.debug.print("basic_compile: line {d} diagnostic: {s}\n", .{ line_int(line), message.string });
        }
        if (line == .integer and line.integer == bad_line and
            message == .string and std.mem.indexOf(u8, message.string, "expected type 'u8'") != null)
        {
            found = true;
        }
    }
    if (!found) {
        return fail("no diagnostic for the injected u8 error on line {d}", .{bad_line});
    }
}

/// 0-based line index of the first occurrence of `needle` in `src`.
fn lineOf(src: []const u8, needle: []const u8) i64 {
    const idx = std.mem.indexOf(u8, src, needle) orelse return -1;
    var line: i64 = 0;
    for (src[0..idx]) |c| {
        if (c == '\n') line += 1;
    }
    return line;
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
    std.debug.print("basic_compile: " ++ fmt ++ "\n", args);
    return error.ScenarioFailure;
}
