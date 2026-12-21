//! Centralized inspection adapter: the only harness module that reaches
//! into server/store/build internals. Scenarios assert through this module
//! so later ownership moves update one place instead of every scenario.
//!
//! Hooks-only: the checks read state that only exists meaningfully with the
//! test-hook build enabled, and the module refuses to compile otherwise.
//! Functions are thin over the production access paths; every check names
//! the invariant it protects.

const std = @import("std");
const ls_kit = @import("ls-kit");
const hooks = ls_kit.hooks;

comptime {
    if (!hooks.enabled) {
        @compileError("inspect.zig is only available with test hooks enabled");
    }
}

const Server = ls_kit.Server;
const BldDoc = ls_kit.BldDoc;
const ZigDoc = ls_kit.ZigDoc;

// --- build-slot queries ---
//
// These read the slot itself, not server state, so they are plain
// functions over a `BldDoc` rather than adapter methods.

/// True when the build slot holds a live compilation whose generation
/// matches the slot's current id — a stale generation counts as absent.
pub fn compilationAttached(bld: *BldDoc) bool {
    const build = &bld.build;
    return build.compilation != null and
        !build.compilation_id.eql(.zero) and
        build.currentCompilation() != null;
}

pub fn compilationId(bld: *BldDoc) BldDoc.CompilationId {
    return bld.build.compilation_id;
}

/// True once at least one full `comp.update` round succeeded for the
/// compilation currently attached to the slot.
pub fn updateCompleted(bld: *BldDoc) bool {
    return bld.build.has_completed_once;
}

// --- computed data (generation-checked) ---
//
// The production readers below already require the slot's current
// compilation and compare each tagged entry's `compilation_id`; the
// adapter routes scenarios to those readers instead of raw maps, so a
// stale-generation entry can never be mistaken for a live one.

pub fn typeDeclForBuild(
    doc: *ZigDoc,
    build: *BldDoc.Build,
    node: std.zig.Ast.Node.Index,
) ?ZigDoc.ComputedData.TypeDecl {
    return doc.computed_data.typeDeclForBuild(build, node);
}

pub fn airEntryForBuild(
    doc: *ZigDoc,
    build: *BldDoc.Build,
    node: std.zig.Ast.Node.Index,
) ?ZigDoc.ComputedData.AirEntry {
    return doc.computed_data.airForBuild(build, node);
}

// --- update-failure injection ---
//
// The diagnostics pipeline's update seam (`ls_kit.diagnostics.test_hooks.update`)
// replaces the `comp.update` step when installed. This module owns the only
// install site and the armed flag, so scenarios never touch the seam itself.
// While disarmed the hook forwards to the real `comp.update`, so the installed
// state behaves exactly like no hook; while armed it returns `error.Unexpected`
// — the same error real internal compiler failures produce — so a scenario can
// drive the failure exit path of the progress-token lifecycle without an
// actual compiler failure.
//
// Access protocol: the armed flag and the hook install are written by the
// scenario's drive thread ONLY (arm before the `didChange` that must fail,
// disarm before the `didChange` that must succeed); the server thread reads
// the flag only inside an update round, which can only start after the
// matching `didChange` was delivered — the transport inbound queue's mutex
// orders the write before the read. One scenario runs per child process, so
// no other writer exists.
//
// These are free functions because they hold no server state (the seam is a
// module-global of the diagnostics module), matching the other free queries
// above.

var update_failure_armed = std.atomic.Value(bool).init(false);

fn updateHook(comp: *ls_kit.compiler.Compilation) ls_kit.compiler.Compilation.UpdateError!void {
    if (update_failure_armed.load(.acquire)) return error.Unexpected;
    return comp.update(.none);
}

/// Arm the update-failure seam: the next update round fails with
/// `error.Unexpected` instead of running the real compilation update. The
/// hook stays installed after `disarmUpdateFailure` and forwards to the real
/// update, so no retraction of the install is needed.
pub fn armUpdateFailure() void {
    ls_kit.diagnostics.test_hooks.update = updateHook;
    update_failure_armed.store(true, .release);
}

pub fn disarmUpdateFailure() void {
    update_failure_armed.store(false, .release);
}

/// Whether the failure seam is currently armed. The runner's logFn consults
/// this so every line logged inside the staged failure window carries the
/// [FORCED-FAILURE] tag.
pub fn updateFailureArmed() bool {
    return update_failure_armed.load(.acquire);
}

pub const Adapter = struct {
    server: *Server,

    pub fn init(server: *Server) Adapter {
        return .{ .server = server };
    }

    // --- environment / settings ---

    /// Build-system check state. The harness runs with `builtin.is_test`
    /// false, so this is the production check: `.success` means the real
    /// Maker path is available (not skipped).
    pub fn bssCheck(self: Adapter) ls_kit.settings.Manager.BssCheckState {
        return self.server.settings_manager.bss_check;
    }

    /// Aira is left at its default (enabled) unless a setting opts out.
    pub fn airaEnabled(self: Adapter) bool {
        return !self.server.document_store.settings.disable_aira;
    }

    pub fn status(self: Adapter) Server.Status {
        return self.server.status;
    }

    // --- document state ---

    pub fn handle(self: Adapter, uri: []const u8) ?*ZigDoc {
        return self.server.document_store.getHandle(uri);
    }

    pub fn buildFile(self: Adapter, uri: []const u8) ?*BldDoc {
        return self.server.document_store.getBuildFile(uri);
    }

    // --- build file state ---

    /// Maker configuration-run outcome for the build file, read under the
    /// configuration mutex (the writer holds it).
    pub fn makerRunSucceeded(self: Adapter, bld: *BldDoc) bool {
        const config = bld.getConfiguration(self.server.io);
        defer config.mutex.unlock(self.server.io);
        return config.roots.maker_run_state == .success;
    }

    // --- diagnostics collection ---

    /// Fills `out` with the collected LSP diagnostics for one document,
    /// independent of what the transport published.
    pub fn documentDiagnostics(
        self: Adapter,
        uri: []const u8,
        encoding: ls_kit.offsets.Encoding,
        arena: std.mem.Allocator,
        out: *std.ArrayList(ls_kit.lsp.types.Diagnostic),
    ) error{OutOfMemory}!void {
        return self.server.diagnostics_collection.collectLspDiagnosticsForDocumentTesting(
            uri,
            encoding,
            arena,
            out,
        );
    }

    // --- compiled-view query ---

    /// Resolve a declaration through the compiled Aira view: `true` only
    /// when the live compilation's AIR for the declaration's enclosing
    /// function contains a debug-variable instruction for it. An AST-only
    /// fallback never touches compiled AIR, so a `true` result proves the
    /// compiled view is live and was consulted for this declaration.
    /// `false` means an Aira precondition failed (Aira disabled, node not in
    /// fn scope, no cached AIR for the function, workers busy) or no
    /// instruction matched the declaration.
    pub fn compiledViewResolvesDecl(
        self: Adapter,
        doc: *ZigDoc,
        node: std.zig.Ast.Node.Index,
    ) error{OutOfMemory}!bool {
        var aira_opt = try ls_kit.Aira.init(&self.server.document_store, doc, node);
        if (aira_opt) |*aira| {
            defer aira.deinit();
            return (try aira.resolveNode(node)) != null;
        }
        return false;
    }

    // --- test hooks ---

    /// Arm the compilation-attach hook: `initCompilation` signals the event
    /// once a compilation is fully attached to the build slot. Scenarios
    /// gate `didOpen` on it; the attach chain is asynchronous and nothing
    /// re-triggers diagnostics for a document opened before attach.
    pub fn setCompilationAttachedHook(self: Adapter, event: *std.Io.Event) void {
        self.server.document_store.test_hooks.compilation_attached = event;
    }

    // --- teardown ---

    /// State that must be empty once the loop has exited cleanly: every
    /// request token deregistered, no configuration load in flight. Call
    /// before `server.destroy` — destroy blanks the store.
    pub const TeardownLeaks = struct {
        outstanding_requests: usize,
        in_flight_loads: usize,

        pub fn any(self: TeardownLeaks) bool {
            return self.outstanding_requests != 0 or self.in_flight_loads != 0;
        }
    };

    pub fn checkTeardown(self: Adapter) TeardownLeaks {
        return .{
            .outstanding_requests = self.server.cancel_table.count(),
            .in_flight_loads = self.server.document_store.loads.count(),
        };
    }
};
