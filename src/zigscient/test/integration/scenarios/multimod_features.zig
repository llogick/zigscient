//! Feature-query scenario: drive hover, definition, and inlay hints over the
//! real wire against a multi-module fixture, then inject an update failure and
//! prove the recovery.
//!
//! Flow: `initialize` (declaring `window/workDoneProgress`) → `initialized` →
//! wait the compilation-attach hook → `didOpen` the clean exe root → wait
//! `publishDiagnostics` (empty) → corroborate the compiled view is live →
//! hover/definition/inlayHint over the wire with the compiled-view corroboration
//! in the same scenario (an AST-only fallback cannot produce the proof signals)
//! → arm the update-failure seam → `didChange` injects a semantic error → the
//! compilation progress token ends "Failure" (the failing update returns before
//! the diagnostics push, so this round publishes nothing; the no-diagnostics
//! guarantee is asserted through the wire-independent collection) → disarm →
//! `didChange` re-sends the error text → the real update diagnoses it, publishes
//! the error, and the token ends "Success".
//!
//! The failure seam is driven through the inspection adapter's
//! arm/disarm functions; the scenario never touches the hook seam itself.
//! Ordering: a round publishes its diagnostics before closing its progress token
//! (the end is the deferred close of the project-diagnostics pass, which
//! publishes before returning), so each round waits the publish first, then the
//! token end; the failure round publishes nothing, so it waits only the token.
//!
//! Assertions: the build-system check lands on `.success`, the clean open
//! publishes no diagnostics, the compiled-view proof signals hold, the hover
//! response carries the compiled type string for the fixture's anonymous
//! struct, the definition lands on the dependency module's `distance` decl,
//! the parameter-name hints appear at the two-argument call site, the armed
//! failure closes the token "Failure" with no diagnostics anywhere, the
//! recovery round diagnoses the injected error and closes the token "Success",
//! and teardown is clean.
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
    .name = "feature_queries",
    .fixture = "multimod",
    .run = run,
};

/// Fixture facts the drive phase needs, derived from the workspace copy.
const Fixture = struct {
    main_uri: []const u8,
    main_src: []const u8,
    geometry_uri: []const u8,
    geometry_src: []const u8,
    build_uri: []const u8,
    workspace_uri: []const u8,
};

/// Access protocol: the scenario's drive thread writes this immediately
/// before each wait and reads it only through that wait, on the same
/// thread; one scenario runs per child process, so no other writer exists.
var wanted_diag_uri: []const u8 = "";

/// Access protocol: as above — the drive thread sets the wanted progress-end
/// message ("Failure"/"Success") immediately before the matching `$/progress`
/// wait and reads it only through that wait.
var wanted_progress_message: []const u8 = "";

/// The compiled type string the hover response must carry for the fixture's
/// anonymous struct: the compiler reifies `.{ .x = u8, .y = u8 }` into a named
/// container-level type, and the compiled hover path renders that type by its
/// reified symbol (`main.main__struct_<n>`). The AST-only fallback stringifier
/// works from syntax and cannot emit a reification symbol, so this prefix is a
/// compiled-path signature; the `<n>` counter is toolchain-coupled and not
/// asserted. The compiled-view corroboration in this same scenario independently
/// proves the compiled path produced the string.
const expected_hover_type_prefix = "main.main__struct_";

fn run(ctx: *Context) anyerror!void {
    const io = ctx.rtctx.io;
    const alloc = ctx.rtctx.arena;

    const ws = try std.Io.Dir.openDirAbsolute(io, ctx.workspace, .{});
    defer ws.close(io);
    const main_src = try std.Io.Dir.readFileAlloc(ws, io, "src/main.zig", alloc, .unlimited);
    const geometry_src = try std.Io.Dir.readFileAlloc(ws, io, "src/geometry.zig", alloc, .unlimited);

    const fx = Fixture{
        .main_uri = try ls_kit.uri_util.fromPath(alloc, try std.fs.path.join(alloc, &.{ ctx.workspace, "src", "main.zig" })),
        .main_src = main_src,
        .geometry_uri = try ls_kit.uri_util.fromPath(alloc, try std.fs.path.join(alloc, &.{ ctx.workspace, "src", "geometry.zig" })),
        .geometry_src = geometry_src,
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
            std.debug.print("feature_queries: server loop died: {s}\n", .{@errorName(lerr)});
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
            .window = .{ .workDoneProgress = true },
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
    // is the timing endpoint and the gate for the feature queries (the
    // update round completed before the publish, so workers are idle).
    const t0 = std.Io.Clock.Timestamp.now(io, .awake);
    try ctx.client.notify("textDocument/didOpen", try openParams(alloc, fx.main_uri, fx.main_src, 1));
    wanted_diag_uri = fx.main_uri;
    const diag_open = try ctx.client.waitForNotification("textDocument/publishDiagnostics", &diagForWantedUri, watchdog);
    const t1 = std.Io.Clock.Timestamp.now(io, .awake);
    std.debug.print("feature_queries: didOpen → first publishDiagnostics: {d}ms\n", .{
        @divFloor(t0.durationTo(t1).raw.nanoseconds, std.time.ns_per_ms),
    });
    try assertEmptyDiagnostics(diag_open, "clean open");

    // The compiled-view proof runs first: it establishes the compiled view
    // is live before the queries that consume it, and it is the corroboration
    // that the hover string below came from the compiled path.
    try assertCompiledView(adapter, fx);

    // Feature queries over the wire: the responses the client receives ARE
    // the user-visible feature results.
    try assertHover(adapter, ctx, fx);
    try assertDefinition(ctx, fx);
    try assertInlayHints(ctx, fx);

    // Arm the failure seam, then inject a semantic error. The hook replaces
    // the update step, so the round fails without a real compiler failure:
    // the compilation progress token must close "Failure". The failing update
    // returns before the diagnostics push, so this round publishes nothing —
    // the no-diagnostics guarantee is asserted through the wire-independent
    // collection instead. Source edits do not re-trigger the Maker run, so the
    // attached compilation stays live.
    std.debug.print(
        "feature_queries: arming the update-failure seam — the [FORCED-FAILURE] line below is the injected failure\n",
        .{},
    );
    inspect_mod.armUpdateFailure();
    const changed_src = try std.mem.replaceOwned(
        u8,
        alloc,
        fx.main_src,
        "_ = point;",
        "_ = point;\n    const bad: u8 = \"not a u8\";\n    _ = bad;",
    );
    const bad_line = lineOf(changed_src, "const bad");
    try ctx.client.notify("textDocument/didChange", try changeParams(alloc, fx.main_uri, changed_src, 2));
    wanted_progress_message = "Failure";
    _ = try ctx.client.waitForNotification("$/progress", &progressEndForWanted, watchdog);
    std.debug.print("feature_queries: forced failure observed as expected\n", .{});

    // The error is present in the source, so a non-empty collection would mean
    // the failure was not the hook: the armed round must have pushed no
    // diagnostics. This is the wire-independent form of the no-diagnostics
    // check (the failing round emits no publish to inspect on the wire).
    var collected: std.ArrayList(ls_kit.lsp.types.Diagnostic) = .empty;
    try adapter.documentDiagnostics(fx.main_uri, .@"utf-8", alloc, &collected);
    if (collected.items.len != 0) {
        return fail("armed-failure round collected {d} diagnostics, expected 0", .{collected.items.len});
    }

    // Recovery: disarm, re-send the same error text with a bumped version.
    // The real update must run, diagnose the error, and close the token
    // "Success" — proving the failure above was the hook, not a wedged
    // compilation. The round publishes before it closes its token, so wait
    // the publish (non-empty, unique to this round) first, then the token end.
    inspect_mod.disarmUpdateFailure();
    try ctx.client.notify("textDocument/didChange", try changeParams(alloc, fx.main_uri, changed_src, 3));
    wanted_diag_uri = fx.main_uri;
    const diag_rec = try ctx.client.waitForNotification("textDocument/publishDiagnostics", &diagNonEmptyForWantedUri, watchdog);
    try assertErrorDiagnostic(diag_rec, bad_line);
    wanted_progress_message = "Success";
    _ = try ctx.client.waitForNotification("$/progress", &progressEndForWanted, watchdog);
}

/// Prove the fixture's function-local declaration resolves through the
/// *compiled* Aira view, not the AST-only fallback (same two signals as the
/// basic compile scenario: a compiled debug-variable instruction for the
/// declaration, and a generation-matched AirEntry for `main`'s proto).
fn assertCompiledView(adapter: inspect_mod.Adapter, fx: Fixture) !void {
    const doc = adapter.handle(fx.main_uri) orelse
        return fail("no document handle for {s}", .{fx.main_uri});
    const bld = adapter.buildFile(fx.build_uri) orelse
        return fail("no build-file handle for {s}", .{fx.build_uri});
    const build = &bld.build;

    const nodes = findNodes(&doc.tree) orelse
        return fail("fixture tree has no `point` var-decl or `main` fn-decl", .{});

    if (!try adapter.compiledViewResolvesDecl(doc, nodes.point)) {
        return fail("`point` does not resolve through the compiled Aira view (no compiled dbg_var, or an Aira precondition is unmet)", .{});
    }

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

const Pos = struct { line: i64, character: i64 };

/// 0-based position of the first occurrence of `needle`, advanced `skip`
/// bytes (e.g. past a prefix like `const ` or `geometry.`). The fixture is
/// ASCII-only, so byte offsets are utf-16 code units.
fn findPos(src: []const u8, needle: []const u8, skip: usize) ?Pos {
    const idx = std.mem.indexOf(u8, src, needle) orelse return null;
    return posAt(src, idx + skip);
}

fn posAt(src: []const u8, at: usize) Pos {
    var line: i64 = 0;
    var line_start: usize = 0;
    for (src[0..at], 0..) |c, i| {
        if (c == '\n') {
            line += 1;
            line_start = i + 1;
        }
    }
    return .{ .line = line, .character = @intCast(at - line_start) };
}

/// Hover on the `point` identifier: the response must carry the compiled
/// type's reified symbol (the AST-only fallback cannot emit one). The
/// compiled-view corroboration in this same scenario makes the string's
/// provenance unambiguous.
fn assertHover(adapter: inspect_mod.Adapter, ctx: *Context, fx: Fixture) !void {
    _ = adapter;
    const alloc = ctx.rtctx.arena;
    const pos = findPos(fx.main_src, "const point = ", "const ".len) orelse
        return fail("fixture main.zig has no `const point = ` decl", .{});

    const params = .{
        .textDocument = .{ .uri = fx.main_uri },
        .position = .{ .line = pos.line, .character = pos.character },
    };
    const params_json = try std.json.Stringify.valueAlloc(alloc, params, .{ .emit_null_optional_fields = false });
    const id = try ctx.client.request("textDocument/hover", params_json);
    const resp = try ctx.client.waitForResponse(id, watchdog);
    const result = switch (resp.result_or_error) {
        .@"error" => |e| return fail("hover failed: {s}", .{e.message}),
        .result => |r| r orelse return fail("hover response has no result", .{}),
    };
    const value = nested(result, &.{ "contents", "value" }) orelse
        return fail("hover result has no contents.value", .{});
    if (value != .string) return fail("hover contents.value is not a string", .{});
    std.debug.print("feature_queries: hover value: {s}\n", .{value.string});
    if (std.mem.indexOf(u8, value.string, expected_hover_type_prefix) == null) {
        return fail("hover value does not contain the compiled type symbol prefix {s}: {s}", .{ expected_hover_type_prefix, value.string });
    }
}

/// Definition on the `distance` identifier at the call site: the client
/// declares no link support, so the server returns a single location, which
/// the payload-only union serializer renders as a bare `Location` landing on
/// the dependency module's `fn distance` declaration.
fn assertDefinition(ctx: *Context, fx: Fixture) !void {
    const alloc = ctx.rtctx.arena;
    const pos = findPos(fx.main_src, "geometry.distance(", "geometry.".len) orelse
        return fail("fixture main.zig has no `geometry.distance(` call", .{});

    const params = .{
        .textDocument = .{ .uri = fx.main_uri },
        .position = .{ .line = pos.line, .character = pos.character },
    };
    const params_json = try std.json.Stringify.valueAlloc(alloc, params, .{ .emit_null_optional_fields = false });
    const id = try ctx.client.request("textDocument/definition", params_json);
    const resp = try ctx.client.waitForResponse(id, watchdog);
    const result = switch (resp.result_or_error) {
        .@"error" => |e| return fail("definition failed: {s}", .{e.message}),
        .result => |r| r orelse return fail("definition response has no result", .{}),
    };
    // The result union is serialized payload-only (the lsp_kit union parser
    // writes the active field's value, not a tag), and the client declares no
    // link support, so the server's single-location result unwraps to a bare
    // `Location`.
    const uri = nested(result, &.{"uri"}) orelse
        return fail("definition result has no uri", .{});
    if (!(uri == .string and std.mem.eql(u8, uri.string, fx.geometry_uri))) {
        return fail("definition targetUri is {s}, expected {s}", .{
            if (uri == .string) uri.string else "<not a string>",
            fx.geometry_uri,
        });
    }
    const decl_line = lineOf(fx.geometry_src, "pub fn distance");
    const start_line = nested(result, &.{ "range", "start", "line" }) orelse
        return fail("definition result has no range.start.line", .{});
    if (!(start_line == .integer and start_line.integer == decl_line)) {
        return fail("definition target line is {any}, expected {d} (`pub fn distance` in geometry.zig)", .{ start_line, decl_line });
    }
}

/// Inlay hints over the whole main.zig range: the two-argument call site
/// must carry the parameter-name hints `a:` and `b:` at the arguments. All
/// hints print (the inferred-type hint for `point` comes from the AST
/// stringifier and is recorded, not asserted beyond presence).
fn assertInlayHints(ctx: *Context, fx: Fixture) !void {
    const alloc = ctx.rtctx.arena;

    const call_idx = std.mem.indexOf(u8, fx.main_src, "geometry.distance(") orelse
        return fail("fixture main.zig has no `geometry.distance(` call", .{});
    const arg1_idx = std.mem.indexOfPos(u8, fx.main_src, call_idx, "@as(u8, ") orelse
        return fail("fixture call has no first `@as(u8, ` argument", .{});
    const arg2_idx = std.mem.indexOfPos(u8, fx.main_src, arg1_idx + 1, "@as(u8, ") orelse
        return fail("fixture call has no second `@as(u8, ` argument", .{});
    const arg1 = posAt(fx.main_src, arg1_idx);
    const arg2 = posAt(fx.main_src, arg2_idx);

    var line_count: i64 = 0;
    for (fx.main_src) |c| {
        if (c == '\n') line_count += 1;
    }
    const params = .{
        .textDocument = .{ .uri = fx.main_uri },
        .range = .{
            .start = .{ .line = 0, .character = 0 },
            .end = .{ .line = line_count, .character = 0 },
        },
    };
    const params_json = try std.json.Stringify.valueAlloc(alloc, params, .{ .emit_null_optional_fields = false });
    const id = try ctx.client.request("textDocument/inlayHint", params_json);
    const resp = try ctx.client.waitForResponse(id, watchdog);
    const result = switch (resp.result_or_error) {
        .@"error" => |e| return fail("inlayHint failed: {s}", .{e.message}),
        .result => |r| r orelse return fail("inlayHint response has no result", .{}),
    };
    if (result != .array) return fail("inlayHint result is not an array", .{});

    var found_a = false;
    var found_b = false;
    for (result.array.items) |hint| {
        const label = nested(hint, &.{"label"}) orelse continue;
        const line = nested(hint, &.{ "position", "line" }) orelse continue;
        const character = nested(hint, &.{ "position", "character" }) orelse continue;
        if (label == .string) {
            std.debug.print("feature_queries: inlay hint {s} at ({any},{any})\n", .{ label.string, line, character });
        }
        if (label != .string) continue;
        const at_pos = line == .integer and character == .integer and
            line.integer == arg1.line and character.integer == arg1.character;
        const at_pos2 = line == .integer and character == .integer and
            line.integer == arg2.line and character.integer == arg2.character;
        if (std.mem.eql(u8, label.string, "a:") and at_pos) found_a = true;
        if (std.mem.eql(u8, label.string, "b:") and at_pos2) found_b = true;
    }
    if (!found_a) return fail("no `a:` parameter hint at the first call argument", .{});
    if (!found_b) return fail("no `b:` parameter hint at the second call argument", .{});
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

/// Like `diagForWantedUri` but additionally requires a non-empty diagnostics
/// array — the recovery round's publish is the only non-empty one for the
/// wanted uri, which makes the match unambiguous against earlier empty rounds.
fn diagNonEmptyForWantedUri(params: ?std.json.Value) bool {
    const params_value = params orelse return false;
    const uri = nested(params_value, &.{"uri"}) orelse return false;
    if (!(uri == .string and std.mem.eql(u8, uri.string, wanted_diag_uri))) return false;
    const diags = nested(params_value, &.{"diagnostics"}) orelse return false;
    return diags == .array and diags.array.items.len != 0;
}

/// Matches a `$/progress` notification whose token belongs to the compilation
/// lane and whose value is an End carrying `wanted_progress_message`.
fn progressEndForWanted(params: ?std.json.Value) bool {
    const params_value = params orelse return false;
    const token = nested(params_value, &.{"token"}) orelse return false;
    if (!(token == .string and std.mem.startsWith(u8, token.string, "s2c-wdp-compilations-"))) return false;
    const kind = nested(params_value, &.{ "value", "kind" }) orelse return false;
    if (!(kind == .string and std.mem.eql(u8, kind.string, "end"))) return false;
    const message = nested(params_value, &.{ "value", "message" }) orelse return false;
    return message == .string and std.mem.eql(u8, message.string, wanted_progress_message);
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
            std.debug.print("feature_queries: line {d} diagnostic: {s}\n", .{ line_int(line), message.string });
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
    std.debug.print("feature_queries: " ++ fmt ++ "\n", args);
    return error.ScenarioFailure;
}
