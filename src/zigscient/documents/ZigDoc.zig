//! Represents a .zig or .zon source file.
//!
//! A `ZigDoc` owns the parsed state of one document: the extension-aware
//! AST (`ast`, with `tree` as the `std.zig.Ast` view of the same data), lazily
//! computed document data (`document_scope`, `zzoiir`), and the handling of
//! `$ls root_id N` comments for documents that are associated with a build.zig.

const std = @import("std");
const builtin = @import("builtin");

const tracy = @import("tracy");
const lsp = @import("lsp");
const extd_zccs = @import("extended-zccs");
const Asta = @import("../analysis/Asta.zig");
const BldDoc = @import("BldDoc.zig");
const DocumentStore = @import("DocumentStore.zig");
const DocumentScope = @import("../analysis/DocumentScope.zig");
const DiagnosticsCollection = @import("DiagnosticsCollection.zig");
const offsets = @import("../util/offsets.zig");

const Ast = std.zig.Ast;
const ZigDoc = @This();
const log = std.log.scoped(.ls_zdoc);

/// Compiler and Compilation declarations
pub const compiler = @import("compiler");
pub const Compilation = compiler.Compilation;

/// The document's uri.
pub const Uri = []const u8;

/// The .zig AST file's associated build file (build.zig) resolution result.
///
/// `document_store.build_files` is guaranteed to contain the Uri.
/// Uri memory is managed by its build file.
const AssociatedBuildFileResolution = union(enum) {
    /// The document has no associated build file (build.zig).
    none,
    /// The associated build file has not been resolved yet — its build
    /// configs are missing. The caller should retry later.
    unresolved,
    /// The associated build file has been successfully resolved.
    resolved: *BldDoc,
};

/// The state of an unresolved associated build file.
pub const UnresolvedBuildFile = struct {
    /// The build files are ordered in decreasing priority.
    potential_build_files: []const *BldDoc,
    /// To avoid checking build files multiple times, a bitset stores whether
    /// or not the build file should be skipped because it has previously been
    /// found to be "unassociated" with the zig_doc.
    has_been_checked: std.DynamicBitSetUnmanaged,

    fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
        allocator.free(self.potential_build_files);
        self.has_been_checked.deinit(allocator);
        self.* = undefined;
    }
};

/// The associated build file state of the document.
pub const AssociatedBuildFileState = union(enum) {
    /// The initial state. The associated build file (build.zig) is resolved lazily.
    init,
    /// The associated build file (build.zig) has been requested but has not yet been resolved.
    unresolved: UnresolvedBuildFile,
    /// The document has no associated build file (build.zig).
    none,
    /// The associated build file (build.zig) has been successfully resolved.
    resolved: *BldDoc,
};

/// The Zir/Zoir holding the parsed contents of the document.
///
/// Use `getZir` and `getZoir`, both which assert the appropriate mode and
/// return the payload for the current mode.
const ZirOrZoir = union(Ast.Mode) {
    zig: std.zig.Zir,
    zon: std.zig.Zoir,
};

/// Cached computed data for the document.
///
/// Guarded by `lock`: readers must hold the shared lock, writers the
/// exclusive lock. Backed by the `store.allocator`.
pub const ComputedData = struct {
    /// A cached type plus the compilation thread that computed it.
    pub const TypeDecl = struct {
        /// The type of the declaration.
        ty: Compilation.Type,
        /// The compilation thread that computed the type.
        tid: Compilation.Zcu.PerThread.Id,
        /// The compilation incarnation that produced this entry.
        compilation_id: BldDoc.CompilationId,
    };

    /// A cached air plus the compilation thread that computed it.
    pub const AirEntry = struct {
        /// The air of the declaration.
        air: Compilation.Zcu.Air,
        /// The compilation thread that computed the air.
        tid: Compilation.Zcu.PerThread.Id,
        /// The compilation incarnation that produced this entry.
        compilation_id: BldDoc.CompilationId,
    };

    /// Guards `build`, `type_decls` and `air`.
    lock: std.Io.RwLock = .init,
    /// The build that owns this document. E.g., the `build.zig` this
    /// document backs.
    build: ?*BldDoc.Build = null,
    /// Known types of the document's declarations, keyed by their AST node index.
    type_decls: std.AutoHashMapUnmanaged(Ast.Node.Index, TypeDecl) = .empty,
    /// Known air of the document's declarations, keyed by their AST node index.
    air: std.AutoHashMapUnmanaged(Ast.Node.Index, AirEntry) = .empty,

    /// Returns the cached type only when it was produced by the current
    /// compilation incarnation of `build`. A missing compilation or an entry
    /// from a replaced compilation is a cache miss.
    pub fn typeDeclForBuild(
        self: *const ComputedData,
        build: *const BldDoc.Build,
        node: Ast.Node.Index,
    ) ?TypeDecl {
        if (build.currentCompilation() == null) return null;
        const entry = self.type_decls.get(node) orelse return null;
        if (!entry.compilation_id.eql(build.compilation_id)) return null;
        return entry;
    }

    /// Returns the cached AIR only when it was produced by the current
    /// compilation incarnation of `build`. A missing compilation or an entry
    /// from a replaced compilation is a cache miss.
    pub fn airForBuild(
        self: *const ComputedData,
        build: *const BldDoc.Build,
        node: Ast.Node.Index,
    ) ?AirEntry {
        if (build.currentCompilation() == null) return null;
        const entry = self.air.get(node) orelse return null;
        if (!entry.compilation_id.eql(build.compilation_id)) return null;
        return entry;
    }

    /// Drops every cached type and AIR. Caller holds the exclusive lock (or
    /// owns the handle at teardown). `build` is cleared as a fallback hint.
    pub fn clear(self: *ComputedData, allocator: std.mem.Allocator) void {
        self.build = null;
        self.type_decls.deinit(allocator);
        self.type_decls = .empty;
        var val_it = self.air.valueIterator();
        while (val_it.next()) |val| val.air.deinit(allocator);
        self.air.deinit(allocator);
        self.air = .empty;
    }
};

/// @bitCast from/to `Status`
const Status = bitpack struct(u32) {
    /// `true` if the document has been directly opened by the client i.e. with `textDocument/didOpen`
    /// `false` indicates the document only exists because it is a dependency of another document
    /// or has been closed with `textDocument/didClose`.
    lsp_synced: bool = false,
    /// true if a thread has acquired the permission to compute the `DocumentScope`
    /// all other threads will wait until the given thread has computed the `DocumentScope` before reading it.
    has_document_scope_lock: bool = false,
    /// true if `zig_doc.impl.document_scope` has been set
    has_document_scope: bool = false,
    /// true if a thread has acquired the permission to compute the `std.zig.Zir` or `std.zig.Zoir`
    /// all other threads will wait until the given thread has computed the `std.zig.Zir` or `std.zig.Zoir` before reading it.
    has_zzoiir_lock: bool = false,
    /// true if `zig_doc.impl.zzoiir` has been set
    has_zzoiir: bool = false,
    _: u27 = 0,
};

/// The document's uri.
uri: Uri,
/// The version number of this document.
version: i32 = 0,
/// Custom AST with extra data. Must be freed with .destroy()
ast: extd_zccs.Ast,
/// std.zig.Ast compatible mapping of the custom AST ('ast`)
/// Never .deinit directly
tree: Ast,

/// Set by the main thread / read by server.generateDiagnostics and AstCheck
change_pending: std.atomic.Value(bool) = .init(false),

/// First build.zig up the dir tree
closest_build_file_uri: ?[]const u8 = null,

mtime: std.Io.Timestamp = .{ .nanoseconds = 0 },

/// Cached computed data (guarded by `computed_data.lock`).
computed_data: ComputedData = .{},

/// private field
impl: struct {
    /// @bitCast from/to `Status`
    status: std.atomic.Value(u32),
    store: *DocumentStore,

    lock: std.Io.Mutex = .init,
    /// See `getLazy`
    lazy_condition: std.Io.Condition = .init,

    import_uris: ?[]Uri = null,
    document_scope: DocumentScope = undefined,
    zzoiir: ZirOrZoir = undefined,

    associated_build_file: AssociatedBuildFileState = .init,
},

/// Takes ownership of `text` on success.
pub fn init(
    store: *DocumentStore,
    uri: Uri,
    text: [:0]const u8,
    lsp_synced: bool,
) error{OutOfMemory}!ZigDoc {
    const kind: extd_zccs.Ast.Kind = if (std.mem.eql(u8, std.fs.path.extension(uri), ".zon")) .zon else .zig;

    const allocator = store.allocator;

    var custom_ast = try createAst(allocator, text, kind, lsp_synced);
    errdefer custom_ast.destroy();

    const std_ast = custom_ast.toStdAst();

    return .{
        .uri = uri,
        .ast = custom_ast,
        .tree = std_ast,
        .impl = .{
            .status = .init(@bitCast(Status{
                .lsp_synced = lsp_synced,
            })),
            .store = store,
        },
    };
}

/// Deinitializing the ast dependencies (document scope, zzoiir and import_uris).
fn deinitAstDeps(self: *ZigDoc) void {
    const status = self.getStatus();

    const allocator = self.impl.store.allocator;

    if (status.has_zzoiir) switch (self.tree.mode) {
        .zig => self.impl.zzoiir.zig.deinit(allocator),
        .zon => self.impl.zzoiir.zon.deinit(allocator),
    };
    if (status.has_document_scope) self.impl.document_scope.deinit(allocator);

    if (self.impl.import_uris) |import_uris| {
        for (import_uris) |uri| allocator.free(uri);
        allocator.free(import_uris);
        self.impl.import_uris = null;
    }
}

/// Caller must free `ZigDoc.uri` if needed.
pub fn deinit(self: *ZigDoc) void {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    const allocator = self.ast.gpa;

    self.deinitAstDeps();
    self.ast.destroy();

    switch (self.impl.associated_build_file) {
        .init, .none, .resolved => {},
        .unresolved => |*payload| payload.deinit(allocator),
    }

    if (self.closest_build_file_uri) |cbfuri| allocator.free(cbfuri);

    self.computed_data.clear(allocator);

    self.* = undefined;
}

/// The content detached from a handle by `replaceParsedContent`, kept alive
/// until the caller has published the new content and released the locks.
pub const ReplacedContent = struct {
    ast: extd_zccs.Ast,
    tree_mode: Ast.Mode,
    import_uris: ?[]Uri,
    document_scope: ?DocumentScope,
    zzoiir: ?ZirOrZoir,

    pub fn deinit(self: *ReplacedContent, allocator: std.mem.Allocator) void {
        if (self.zzoiir) |*zzoiir| switch (self.tree_mode) {
            .zig => zzoiir.zig.deinit(allocator),
            .zon => zzoiir.zon.deinit(allocator),
        };
        if (self.document_scope) |*scope| scope.deinit(allocator);
        if (self.import_uris) |import_uris| {
            for (import_uris) |import_uri| allocator.free(import_uri);
            allocator.free(import_uris);
        }
        self.ast.destroy();
        self.* = undefined;
    }
};

/// Installs freshly parsed source/AST/mtime, preserving the handle's URI,
/// closest-build association, and associated-build resolution. The AST-derived
/// caches (`document_scope`, `zzoiir`, `import_uris`) and the lazily computed
/// status bits are reset; the old state is returned so the caller can destroy
/// it only after the swap.
///
/// The caller must provide exclusive access: the store mutex for the map entry,
/// `impl.lock` for readers of the tree and lazy state, and
/// `computed_data.lock` for compiler-written caches. `computed_data` is not
/// touched here; the caller clears it under the same exclusive window.
pub fn replaceParsedContent(
    self: *ZigDoc,
    ast: extd_zccs.Ast,
    tree: Ast,
    mtime: std.Io.Timestamp,
) ReplacedContent {
    const status = self.getStatus();
    const replaced: ReplacedContent = .{
        .ast = self.ast,
        .tree_mode = self.tree.mode,
        .import_uris = self.impl.import_uris,
        .document_scope = if (status.has_document_scope) self.impl.document_scope else null,
        .zzoiir = if (status.has_zzoiir) self.impl.zzoiir else null,
    };

    self.ast = ast;
    self.tree = tree;
    self.mtime = mtime;
    self.impl.import_uris = null;
    // No lazy computation can be in flight: the caller holds `impl.lock`.
    self.impl.status = .init(@bitCast(Status{}));

    return replaced;
}

/// Get the uri of the imports of this document.
/// Result is cached and freed with `deinit`.
pub fn getImportUris(self: *ZigDoc) error{OutOfMemory}![]const Uri {
    const store = self.impl.store;
    const allocator = store.allocator;
    const io = store.io;

    self.impl.lock.lockUncancelable(io);
    defer self.impl.lock.unlock(io);

    if (self.impl.import_uris) |import_uris| return import_uris;

    var imports = try Asta.collectImports(allocator, &self.tree);

    var i: usize = 0;
    errdefer {
        // only free the uris
        for (imports.items[0..i]) |uri| allocator.free(uri);
        imports.deinit(allocator);
    }

    // Convert to URIs
    while (i < imports.items.len) {
        const import_str = imports.items[i];
        if (!std.mem.endsWith(u8, import_str, ".zig")) {
            _ = imports.swapRemove(i);
            continue;
        }
        // The raw import strings are owned by the document and do not need to be freed here.
        imports.items[i] = try DocumentStore.uriFromFileImportStr(allocator, self, import_str) orelse {
            _ = imports.swapRemove(i);
            continue;
        };
        i += 1;
    }

    self.impl.import_uris = try imports.toOwnedSlice(allocator);
    return self.impl.import_uris.?;
}

/// Get the document scope of this document (lazily computed).
pub fn getDocumentScope(self: *ZigDoc) error{OutOfMemory}!DocumentScope {
    if (self.getStatus().has_document_scope) return self.impl.document_scope;
    return try self.getLazy(DocumentScope, "document_scope", struct {
        fn create(zig_doc: *ZigDoc, allocator: std.mem.Allocator) error{OutOfMemory}!DocumentScope {
            var document_scope: DocumentScope = try .init(allocator, &zig_doc.tree);
            errdefer document_scope.deinit(allocator);

            // remove unused capacity
            document_scope.extra.shrinkAndFree(allocator, document_scope.extra.items.len);
            try document_scope.declarations.setCapacity(allocator, document_scope.declarations.len);
            try document_scope.scopes.setCapacity(allocator, document_scope.scopes.len);

            return document_scope;
        }
    });
}

/// Asserts that `getDocumentScope` has been previously called on `zig_doc`.
pub fn getDocumentScopeCached(self: *ZigDoc) DocumentScope {
    if (builtin.mode == .debug) {
        std.debug.assert(self.getStatus().has_document_scope);
    }
    return self.impl.document_scope;
}

/// Get the Zir of this (.zig) document. Asserts the document is a .zig file.
pub fn getZir(self: *ZigDoc) error{OutOfMemory}!std.zig.Zir {
    std.debug.assert(self.tree.mode == .zig);
    const zir_or_zoir = try self.getZirOrZoir();
    return zir_or_zoir.zig;
}

/// Get the Zoir of this (.zon) document. Asserts the document is a .zon file.
pub fn getZoir(self: *ZigDoc) error{OutOfMemory}!std.zig.Zoir {
    std.debug.assert(self.tree.mode == .zon);
    const zir_or_zoir = try self.getZirOrZoir();
    return zir_or_zoir.zon;
}

fn getZirOrZoir(self: *ZigDoc) error{OutOfMemory}!ZirOrZoir {
    if (self.getStatus().has_zzoiir) return self.impl.zzoiir;
    return try self.getLazy(ZirOrZoir, "zzoiir", struct {
        fn create(zig_doc: *ZigDoc, allocator: std.mem.Allocator) error{OutOfMemory}!ZirOrZoir {
            switch (zig_doc.tree.mode) {
                .zig => {
                    const tracy_zone = tracy.traceNamed(@src(), "AstGen.generate");
                    defer tracy_zone.end();

                    var zir = try extd_zccs.AstCheck.generate(allocator, zig_doc.tree, &zig_doc.change_pending);
                    errdefer zir.deinit(allocator);

                    return .{ .zig = zir };
                },
                .zon => {
                    const tracy_zone = tracy.traceNamed(@src(), "ZonGen.generate");
                    defer tracy_zone.end();

                    const zoir = try std.zig.ZonGen.generate(allocator, zig_doc.tree, .{});

                    return .{ .zon = zoir };
                },
            }
        }
    });
}

/// Returns the associated build file (build.zig) of the zig_doc.
///
/// `DocumentStore.build_files` is guaranteed to contain this Uri.
/// Uri memory is managed by its build_file.
pub fn getAssociatedBuildFileUri(self: *ZigDoc, document_store: *DocumentStore) error{ Canceled, OutOfMemory }!?Uri {
    const resolution = try self.getAssociatedBuildFileResolution(document_store);
    switch (resolution) {
        .none,
        .unresolved,
        => return null,
        .resolved => |build_file| return build_file.flat_uri,
    }
}

/// Returns the resolved associated build file.
///
/// `DocumentStore.build_files` is guaranteed to contain the Uri.
/// Uri memory is managed by its build_file.
fn getAssociatedBuildFileResolution(self: *ZigDoc, document_store: *DocumentStore) error{ Canceled, OutOfMemory }!AssociatedBuildFileResolution {
    comptime std.debug.assert(std.process.can_spawn);

    // Only client-open (LspSync'd) documents resolve an associated build file.
    // Resolving reaches collectPotentialBuildFiles → getOrLoadBuildFile, which
    // would load a build config for a document the client never opened. Return
    // `.unresolved` without caching, so nothing sticks on a handle that may later
    // become synced and the resolution is retried then.
    if (!self.isLspSynced()) return .unresolved;

    try self.impl.lock.lock(document_store.io);
    defer self.impl.lock.unlock(document_store.io);

    const unresolved = switch (self.impl.associated_build_file) {
        .init => blk: {
            const potential_build_files = try document_store.collectPotentialBuildFiles(self.uri);
            errdefer document_store.allocator.free(potential_build_files);

            if (potential_build_files.len == 0) {
                self.impl.associated_build_file = .none;
                return .none;
            }

            var has_been_checked: std.DynamicBitSetUnmanaged = try .initEmpty(document_store.allocator, potential_build_files.len);
            errdefer has_been_checked.deinit(document_store.allocator);

            self.impl.associated_build_file = .{ .unresolved = .{
                .has_been_checked = has_been_checked,
                .potential_build_files = potential_build_files,
            } };

            break :blk &self.impl.associated_build_file.unresolved;
        },
        .unresolved => |*unresolved| unresolved,
        .none => return .none,
        .resolved => |build_file| return .{ .resolved = build_file },
    };

    // special case when there is only one potential build file
    if (unresolved.potential_build_files.len == 1) {
        const build_file = unresolved.potential_build_files[0];
        log.debug("Resolved build file of '{s}' as '{s}'", .{ self.uri, build_file.flat_uri });
        unresolved.deinit(document_store.allocator);
        self.impl.associated_build_file = .{ .resolved = build_file };
        return .{ .resolved = build_file };
    }

    var has_missing_build_config = false;

    var it = unresolved.has_been_checked.iterator(.{
        .kind = .unset,
        .direction = .reverse,
    });
    while (it.next()) |i| {
        const build_file = unresolved.potential_build_files[i];
        const is_associated = try document_store.uriAssociatedWithBuild(build_file, self.uri) orelse {
            has_missing_build_config = true;
            continue;
        };

        if (!is_associated) {
            // the build file should be skipped in future calls.
            unresolved.has_been_checked.set(i);
            continue;
        }

        log.debug("Resolved build file of '{s}' as '{s}'", .{ self.uri, build_file.flat_uri });
        unresolved.deinit(document_store.allocator);
        self.impl.associated_build_file = .{ .resolved = build_file };
        return .{ .resolved = build_file };
    }

    if (has_missing_build_config) {
        // when build configs are missing we keep the state at .unresolved so that
        // future calls will retry until all build config are resolved.
        // Then will have a conclusive result on whether or not there is a associated build file.
        return .unresolved;
    }

    unresolved.deinit(document_store.allocator);
    self.impl.associated_build_file = .none;
    return .none;
}

/// Lazily compute `T` for the document, waiting for concurrent computations.
///
/// Assumes that `name` is the field in `impl` holding the result, and that `T`
/// matches the type of that field. The Status bits `has_<name>` and
/// `has_<name>_lock` in `Status` are used to coordinate between threads.
fn getLazy(
    self: *ZigDoc,
    comptime T: type,
    comptime name: []const u8,
    comptime Context: type,
) error{OutOfMemory}!T {
    @branchHint(.cold);
    const tracy_zone = tracy.traceNamed(@src(), "getLazy(" ++ name ++ ")");
    defer tracy_zone.end();

    const has_data_field_name = "has_" ++ name;
    const has_lock_field_name = "has_" ++ name ++ "_lock";

    const io = self.impl.store.io;

    self.impl.lock.lockUncancelable(io);
    defer self.impl.lock.unlock(io);

    while (true) {
        const status = self.getStatus();
        if (@field(status, has_data_field_name)) break;
        if (@field(status, has_lock_field_name) or
            self.impl.status.bitSet(@bitOffsetOf(Status, has_lock_field_name), .release) != 0)
        {
            // another thread is currently computing the data
            self.impl.lazy_condition.waitUncancelable(io, &self.impl.lock);
            continue;
        }

        @field(self.impl, name) = try Context.create(self, self.impl.store.allocator);
        errdefer comptime unreachable;

        const old_has_data = self.impl.status.bitSet(@bitOffsetOf(Status, has_data_field_name), .release);
        std.debug.assert(old_has_data == 0); // race condition

        // wake up waiters
        self.impl.lazy_condition.broadcast(io);
    }
    return @field(self.impl, name);
}

fn getStatus(self: *const ZigDoc) Status {
    return @bitCast(self.impl.status.load(.acquire));
}

/// Returns true if the document has been directly opened by the client
/// (i.e. with `textDocument/didOpen`).
pub fn isLspSynced(self: *const ZigDoc) bool {
    return self.getStatus().lsp_synced;
}

/// Returns the previous value of the `lsp_synced` status bit.
pub fn setLspSynced(self: *ZigDoc, lsp_synced: bool) bool {
    const bit_offset = @offsetOf(ZigDoc.Status, "lsp_synced");
    if (lsp_synced) {
        return self.impl.status.bitSet(bit_offset, .release) == 1;
    } else {
        return self.impl.status.bitReset(bit_offset, .release) == 1;
    }
}

/// Set the `change_pending` bit. The actual computation of the
/// document scope / Zir / Zoir will clear it.
pub fn setChangePending(self: *ZigDoc, value: bool) void {
    self.change_pending.store(value, .release);
}

/// Returns the value of the `change_pending` bit.
pub fn getChangePending(self: *const ZigDoc) bool {
    return self.change_pending.load(.acquire);
}

fn createAst(allocator: std.mem.Allocator, new_text: [:0]const u8, kind: extd_zccs.Ast.Kind, is_lsp_synced: bool) error{OutOfMemory}!extd_zccs.Ast {
    const tracy_zone_inner = tracy.traceNamed(@src(), "createAst");
    defer tracy_zone_inner.end();

    var custom_ast = try extd_zccs.Ast.createFromBytesSlice(
        allocator,
        new_text,
        kind,
        if (is_lsp_synced) .extended else .standard,
    );
    errdefer custom_ast.deinit(allocator);

    return custom_ast;
}

/// The result of a full-text-change scan: the lowest and highest byte offsets
/// affected by the change(s) and the index of the last full-text change in the
/// original change list (or null when there is none).
const FullTextChange = struct {
    /// Lowest byte index affected by the changes.
    idx_lo: u32,
    /// Highest byte index affected by the changes.
    idx_hi: u32,
    /// The index of the last full-text change in the original change list,
    /// or null when there is none (in which case every change is applied).
    last_full_text_index: ?usize,
};

/// Scan the change list from the tail for a full-text change and apply it.
///
/// A full-text change either replaces the whole text (a
/// `text_document_content_change_whole_document` event) or is a partial change
/// that happens to cover the whole text. Replacements are performed in this
/// function; the remaining changes are applied by `applyPartialChanges`.
fn findFullTextChange(
    self: *ZigDoc,
    content_changes: []const lsp.types.TextDocument.ContentChangeEvent,
    encoding: offsets.Encoding,
    prev_bytes_len: usize,
) error{OutOfMemory}!FullTextChange {
    var i: u32 = @intCast(content_changes.len);
    while (i != 0) {
        i -= 1;
        switch (content_changes[i]) {
            .text_document_content_change_partial => |pcc| {
                if (pcc.rangeLength) |rl| if (rl != self.ast.bytes.items.len - 1) continue;
                // sometimes partial masks a whole
                const loc = offsets.rangeToLoc(self.ast.bytes.items, pcc.range, encoding);
                if (loc.start == 0 and loc.end == self.ast.bytes.items.len - 1) {
                    try self.ast.bytes.replaceRange(self.ast.gpa, 0, self.ast.bytes.items.len - 1, pcc.text);
                    return .{
                        .idx_lo = 0,
                        .idx_hi = @intCast(@max(self.ast.bytes.items.len - 1, prev_bytes_len - 1)),
                        .last_full_text_index = @intCast(i),
                    };
                }
            },
            .text_document_content_change_whole_document => |content_change| {
                try self.ast.bytes.replaceRange(self.ast.gpa, 0, self.ast.bytes.items.len - 1, content_change.text);
                return .{
                    .idx_lo = 0,
                    .idx_hi = @intCast(@max(self.ast.bytes.items.len - 1, prev_bytes_len - 1)),
                    .last_full_text_index = @intCast(i),
                };
            },
        }
    }
    return .{
        .idx_lo = @intCast(self.ast.bytes.items.len - 1),
        .idx_hi = 0,
        .last_full_text_index = null,
    };
}

/// Apply the partial changes after the last full-text change to the buffer,
/// updating `idx_lo`/`idx_hi` to the lowest/highest affected byte offsets.
fn applyPartialChanges(
    self: *ZigDoc,
    changes: []const lsp.types.TextDocument.ContentChangeEvent,
    encoding: offsets.Encoding,
    idx_lo: *u32,
    idx_hi: *u32,
) error{OutOfMemory}!void {
    for (changes) |item| {
        const content_change = item.text_document_content_change_partial;

        const loc = offsets.rangeToLoc(self.ast.bytes.items, content_change.range, encoding);

        if (loc.start < idx_lo.*) idx_lo.* = @intCast(loc.start);
        const upper_index: u32 = @intCast(loc.end);
        if (idx_hi.* < upper_index) idx_hi.* = upper_index;

        try self.ast.bytes.replaceRange(self.ast.gpa, loc.start, loc.end - loc.start, content_change.text);
    }
}

/// Repair the diagnostics that point at this document.
///
/// After a full text change, the errors are cleared (they are stale); otherwise,
/// errors are remapped onto the changed ranges.
fn repairDiagnostics(
    self: *ZigDoc,
    diagnostics_collection: *DiagnosticsCollection,
    changes: []const lsp.types.TextDocument.ContentChangeEvent,
    last_full_text_index: ?usize,
) error{OutOfMemory}!void {
    var arena_state = std.heap.ArenaAllocator.init(self.ast.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for (diagnostics_collection.tag_set.values()) |entry| {
        if (entry.error_bundle.errorMessageCount() == 0) continue;
        const eb = entry.error_bundle;
        for (eb.getMessages()) |message_index| {
            const message = eb.getErrorMessage(message_index);
            if (message.src_loc == .none) continue;

            const loc = eb.getSourceLocation(message.src_loc);
            const path = eb.nullTerminatedString(loc.src_path);
            const uri = try DiagnosticsCollection.pathToUri(
                arena,
                entry.error_bundle_src_base_path,
                path,
            ) orelse continue;
            if (!std.mem.eql(u8, self.uri, uri)) continue;
            if (last_full_text_index != null) {
                // clear the error by setting its src_loc to .none/0
                @constCast(entry.error_bundle.extra)[@backingInt(message.src_loc)] = 0;
                continue;
            }
            for (changes) |change| {
                const ptdc = change.text_document_content_change_partial;
                if (ptdc.range.start.line > loc.line) continue;
                if (ptdc.range.end.line < loc.line) {
                    const num_affected_lines: u32 = @intCast(ptdc.range.end.line - ptdc.range.start.line);
                    const num_new_lines: u32 = @intCast(std.mem.count(u8, ptdc.text, "\n"));
                    if (num_new_lines == num_affected_lines) continue;
                    var new_loc = loc;
                    if (num_new_lines == 0) new_loc.line -= num_affected_lines else new_loc.line += if (num_new_lines > num_affected_lines)
                        (num_new_lines - num_affected_lines)
                    else
                        (num_affected_lines - num_new_lines);
                    setExtra(&entry.error_bundle, @backingInt(message.src_loc), new_loc);
                }
            }
        }
    }
}

/// Apply a set of text content changes to the document and re-parse it.
pub fn applyContentChanges(
    self: *ZigDoc,
    content_changes: []const lsp.types.TextDocument.ContentChangeEvent,
    encoding: offsets.Encoding,
    diagnostics_collection: *DiagnosticsCollection,
) error{ OutOfMemory, InternalError }!void {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    const prev_bytes_len = self.ast.bytes.items.len;

    const full_text_change = try self.findFullTextChange(content_changes, encoding, prev_bytes_len);
    var idx_lo = full_text_change.idx_lo;
    var idx_hi = full_text_change.idx_hi;

    // don't even bother applying changes before a full text change
    const changes = content_changes[if (full_text_change.last_full_text_index) |index| index + 1 else 0..];

    try self.applyPartialChanges(changes, encoding, &idx_lo, &idx_hi);

    std.debug.assert(self.ast.bytes.items[self.ast.bytes.items.len - 1] == 0);

    if (self.ast.bytes.items.len > std.zig.max_src_size) {
        log.err("change document '{s}' failed: text size ({d}) is above maximum length ({d})", .{
            self.uri,
            self.ast.bytes.items.len,
            std.zig.max_src_size,
        });
        return error.InternalError;
    }

    try self.ast.update(@intCast(prev_bytes_len), idx_lo, idx_hi);

    self.deinitAstDeps();

    self.impl.status = .init(@bitCast(Status{ .lsp_synced = self.isLspSynced() }));
    self.tree = self.ast.toStdAst();

    try self.repairDiagnostics(diagnostics_collection, changes, full_text_change.last_full_text_index);
}

/// If this document is also a build.zig (a BldDoc), scan for a `// $ls root_id N`
/// comment and apply the selection.
pub fn handleRootIdComment(zig_doc: *ZigDoc, ds: *DocumentStore, send_notification: bool) error{ Canceled, OutOfMemory }!void {
    if (zig_doc.tree.errors.len != 0) return;

    const build_file = ds.getBuildFile(zig_doc.uri) orelse return;
    const config = build_file.getConfiguration(ds.io);
    defer config.release(ds.io);

    var send_noti = send_notification;
    const outcome = scanAndApplyRootIdComment(zig_doc, config, &send_noti);
    if (outcome == .already_applied) return;

    if (ds.settings.bss_check == .success and config.roots.maker_run_state == .pending)
        ds.maker_run_group.async(ds.io, BldDoc.triggerMakerRun, .{ build_file, ds });

    if (!send_noti or ds.settings.disable_notifications) return;

    sendRootIdNotification(ds, config, zig_doc.uri);
}

/// Scan the document for a `// $ls root_id N` comment and apply the selection.
///
/// Sets `send_noti` to true once a new selection is applied.
///
/// Returns:
/// - `.already_applied` when the comment is already applied — the caller should return immediately.
/// - `.done` otherwise (including on bail-out), after which the caller should continue with
///   the maker run and notification logic.
fn scanAndApplyRootIdComment(
    zig_doc: *ZigDoc,
    config: *BldDoc.Configuration,
    send_noti: *bool,
) enum { already_applied, done } {
    const ttags = zig_doc.tree.tokens.items(.tag);
    var tok_i: u32 = 0;
    while (tok_i < ttags.len) : (tok_i += 1) {
        if (ttags[tok_i] != .keyword_fn) continue;
        if (tok_i + 10 > ttags.len) return .done;
        tok_i += 1;
        if (ttags[tok_i] != .identifier) continue;
        if (!std.mem.eql(u8, "build", zig_doc.tree.tokenSlice(tok_i))) continue;
        while (tok_i < ttags.len - 1 and ttags[tok_i] != .r_brace) tok_i += 1;
        const src_i = zig_doc.tree.tokens.items(.start)[tok_i];
        const source = zig_doc.tree.source;
        if (src_i + 20 > source.len) return .done;
        _ = std.mem.indexOf(u8, source[0 .. src_i + 20], "//") orelse return .done;
        const lsm_i = std.mem.indexOf(u8, source[0 .. src_i + 20], "$ls") orelse return .done;
        var tokenizer: std.zig.Tokenizer = .{ .buffer = source, .index = lsm_i + 3 };
        var tok = tokenizer.next();
        if (tok.tag != .identifier and !std.mem.eql(u8, "root_id", source[tok.loc.start..tok.loc.end])) return .done;
        tok = tokenizer.next();
        if (tok.tag != .number_literal) return .done;
        var roots_index = std.fmt.parseInt(u32, source[tok.loc.start..tok.loc.end], 10) catch return .done;
        if (!(roots_index < config.roots.map.count())) {
            log.err("{s}: roots_index exceeds roots.len; defaulting to 0", .{zig_doc.uri});
            roots_index = 0;
        }
        if (config.roots.index == roots_index and config.roots.explicitly_selected) return .already_applied;
        config.roots.index = roots_index;
        config.roots.maker_run_state = .pending;
        config.roots.explicitly_selected = true;
        send_noti.* = true;
    }
    return .done;
}

/// Send the "Using CompileStep" notification for the current root selection.
/// Silently does nothing if the notification cannot be sent.
fn sendRootIdNotification(ds: *DocumentStore, config: *BldDoc.Configuration, zig_doc_uri: Uri) void {
    if (!(config.roots.index < config.roots.map.count())) return;
    const compile_step = config.roots.map.values()[config.roots.index];
    const message = std.fmt.allocPrint(
        ds.allocator,
        "Using CompileStep \"{s}\" (`roots_index {}`) to resolve module imports for documents with build file {s}.",
        .{
            compile_step.name,
            config.roots.index,
            zig_doc_uri,
        },
    ) catch return;
    defer ds.allocator.free(message);

    ds.sendMessageToClient(
        ds.transport.?,
        lsp.TypedJsonRPCNotification(lsp.types.window.ShowMessageParams){
            .method = "window/showMessage",
            .params = lsp.types.window.ShowMessageParams{ .type = .Info, .message = message },
        },
    ) catch {};
}

fn setExtra(wip: *const std.zig.ErrorBundle, index: usize, extra: anytype) void {
    const extra_info = @typeInfo(@TypeOf(extra)).@"struct";
    const field_names = extra_info.field_names;
    const field_types = extra_info.field_types;
    var i = index;
    inline for (field_names, field_types) |field_name, field_type| {
        @constCast(wip.extra)[i] = switch (field_type) {
            u32 => @field(extra, field_name),
            std.zig.ErrorBundle.MessageIndex => @backingInt(@field(extra, field_name)),
            std.zig.ErrorBundle.SourceLocationIndex => @backingInt(@field(extra, field_name)),
            else => @compileError("bad field type"),
        };
        i += 1;
    }
}
