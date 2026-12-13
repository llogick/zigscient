//! Single source of truth for the LSP methods this server supports.
//!
//! Adding a method means adding one descriptor here and implementing the
//! handler it points at. The request/notification unions and the dispatch
//! policy are derived from this table, so there is no second list to update.

const std = @import("std");

const ls_kit = @import("ls-kit");
const lsp = ls_kit.lsp;

const cancel = @import("cancel.zig");
const documents = @import("documents.zig");
const lifecycle = @import("lifecycle.zig");

const code_actions = @import("../features/code_actions.zig");
const completions = @import("../features/completions.zig");
const document_symbol = @import("../features/document_symbol.zig");
const folding_range = @import("../features/folding_range.zig");
const formatting = @import("../features/formatting.zig");
const goto = @import("../features/goto.zig");
const hover = @import("../features/hover.zig");
const inlay_hints = @import("../features/inlay_hints.zig");
const references = @import("../features/references.zig");
const rename = @import("../features/rename.zig");
const selection_range = @import("../features/selection_range.zig");
const semantic_tokens = @import("../features/semantic_tokens.zig");
const signature_help = @import("../features/signature_help.zig");

pub const Kind = enum {
    request,
    notification,
};

/// What the dispatcher passes to the method implementation.
pub const Scope = enum {
    /// Lifecycle and document synchronization methods operate on the server.
    server,
    /// Read-only feature methods operate on a request-scoped `FeatureContext`.
    feature,
};

/// How the main loop runs a message. This is deliberately three values rather
/// than a "blocking" boolean: *where* a handler runs and *what it waits for* are
/// separate decisions, and conflating them is what made `shutdown` wait for a
/// multi-second `comp.update`.
pub const Dispatch = enum {
    /// Runs in `server.wait_group`, concurrently with the loop and with other
    /// tasks. Handlers here must only touch state protected by a lock or by
    /// ownership (see `server-loop-semantics.md` §9). **Requests** here must
    /// also be read-only: P3 registers them for `$/cancelRequest` and may
    /// answer `RequestCancelled` instead of their result after the handler
    /// already ran, so a mutation could land while the client sees an error
    /// (`cancel.zig`, P3 risks). Not expressible in this type.
    concurrent,
    /// Runs on the loop thread after `server.wait_group` and
    /// `document_store.maker_run_group` are drained. For handlers that mutate
    /// state in-flight tasks read without locks (`DocumentStore.handles`,
    /// `ZigDoc.tree`, `document_store.settings`).
    serialized,
    /// Runs on the loop thread in message order, but does **not** drain in-flight
    /// work. Only for lifecycle messages that must be ordered with respect to
    /// later messages yet must not wait for a `comp.update` in flight
    /// (`shutdown`). The handler must not touch state it would need the drain for.
    ordered,
};

pub const Method = struct {
    name: []const u8,
    kind: Kind,
    dispatch: Dispatch,
    scope: Scope = .server,
    Module: type,
    func: []const u8,
};

/// Every entry is a *typed* method: `Message` parses its `params` strictly,
/// so a malformed payload fails parsing instead of falling through to
/// `.other`. In the reader lane that is fatal (`ParseError` -> lane exit ->
/// `main` exit; `server-loop-semantics.md` §7.4). Adding a method therefore
/// changes malformed-input behavior for that name; decide and document it.
pub const all = [_]Method{
    // requests
    .{ .name = "initialize", .kind = .request, .dispatch = .serialized, .Module = lifecycle, .func = "initializeHandler" },
    .{ .name = "shutdown", .kind = .request, .dispatch = .ordered, .Module = lifecycle, .func = "shutdownHandler" },
    .{ .name = "textDocument/willSaveWaitUntil", .kind = .request, .dispatch = .concurrent, .Module = documents, .func = "willSaveWaitUntilHandler" },
    .{ .name = "textDocument/semanticTokens/full", .kind = .request, .dispatch = .concurrent, .scope = .feature, .Module = semantic_tokens, .func = "semanticTokensFullHandler" },
    .{ .name = "textDocument/semanticTokens/range", .kind = .request, .dispatch = .concurrent, .scope = .feature, .Module = semantic_tokens, .func = "semanticTokensRangeHandler" },
    .{ .name = "textDocument/inlayHint", .kind = .request, .dispatch = .concurrent, .scope = .feature, .Module = inlay_hints, .func = "inlayHintHandler" },
    .{ .name = "textDocument/completion", .kind = .request, .dispatch = .concurrent, .scope = .feature, .Module = completions, .func = "completionHandler" },
    .{ .name = "textDocument/signatureHelp", .kind = .request, .dispatch = .concurrent, .scope = .feature, .Module = signature_help, .func = "signatureHelpHandler" },
    .{ .name = "textDocument/definition", .kind = .request, .dispatch = .concurrent, .scope = .feature, .Module = goto, .func = "gotoDefinitionHandler" },
    .{ .name = "textDocument/typeDefinition", .kind = .request, .dispatch = .concurrent, .scope = .feature, .Module = goto, .func = "gotoTypeDefinitionHandler" },
    .{ .name = "textDocument/implementation", .kind = .request, .dispatch = .concurrent, .scope = .feature, .Module = goto, .func = "gotoImplementationHandler" },
    .{ .name = "textDocument/declaration", .kind = .request, .dispatch = .concurrent, .scope = .feature, .Module = goto, .func = "gotoDeclarationHandler" },
    .{ .name = "textDocument/hover", .kind = .request, .dispatch = .concurrent, .scope = .feature, .Module = hover, .func = "hoverHandler" },
    .{ .name = "textDocument/documentSymbol", .kind = .request, .dispatch = .concurrent, .scope = .feature, .Module = document_symbol, .func = "documentSymbolsHandler" },
    .{ .name = "textDocument/formatting", .kind = .request, .dispatch = .concurrent, .scope = .feature, .Module = formatting, .func = "formattingHandler" },
    .{ .name = "textDocument/rename", .kind = .request, .dispatch = .concurrent, .scope = .feature, .Module = rename, .func = "renameHandler" },
    .{ .name = "textDocument/prepareRename", .kind = .request, .dispatch = .concurrent, .scope = .feature, .Module = rename, .func = "prepareRenameHandler" },
    .{ .name = "textDocument/references", .kind = .request, .dispatch = .concurrent, .scope = .feature, .Module = references, .func = "referencesHandler" },
    .{ .name = "textDocument/documentHighlight", .kind = .request, .dispatch = .concurrent, .scope = .feature, .Module = references, .func = "documentHighlightHandler" },
    .{ .name = "textDocument/codeAction", .kind = .request, .dispatch = .concurrent, .scope = .feature, .Module = code_actions, .func = "codeActionHandler" },
    .{ .name = "textDocument/foldingRange", .kind = .request, .dispatch = .concurrent, .scope = .feature, .Module = folding_range, .func = "foldingRangeHandler" },
    .{ .name = "textDocument/selectionRange", .kind = .request, .dispatch = .concurrent, .scope = .feature, .Module = selection_range, .func = "selectionRangeHandler" },

    // notifications
    // `.concurrent` so the handler re-applies the cancel in a worker (P3/D13);
    // the lane already applied it at receipt. The generated `CancelParams` has
    // only `id`, so no method-match guard exists (documented residual: ABA id
    // reuse).
    .{ .name = "$/cancelRequest", .kind = .notification, .dispatch = .concurrent, .Module = cancel, .func = "cancelRequestHandler" },
    .{ .name = "initialized", .kind = .notification, .dispatch = .serialized, .Module = lifecycle, .func = "initializedHandler" },
    .{ .name = "exit", .kind = .notification, .dispatch = .serialized, .Module = lifecycle, .func = "exitHandler" },
    .{ .name = "textDocument/didOpen", .kind = .notification, .dispatch = .serialized, .Module = documents, .func = "openDocumentHandler" },
    .{ .name = "textDocument/didChange", .kind = .notification, .dispatch = .serialized, .Module = documents, .func = "changeDocumentHandler" },
    .{ .name = "textDocument/didSave", .kind = .notification, .dispatch = .serialized, .Module = documents, .func = "saveDocumentHandler" },
    .{ .name = "textDocument/didClose", .kind = .notification, .dispatch = .serialized, .Module = documents, .func = "closeDocumentHandler" },
    .{ .name = "workspace/didChangeWatchedFiles", .kind = .notification, .dispatch = .serialized, .Module = lifecycle, .func = "didChangeWatchedFilesHandler" },
    .{ .name = "workspace/didChangeWorkspaceFolders", .kind = .notification, .dispatch = .serialized, .Module = lifecycle, .func = "didChangeWorkspaceFoldersHandler" },
    .{ .name = "workspace/didChangeConfiguration", .kind = .notification, .dispatch = .serialized, .Module = lifecycle, .func = "didChangeConfigurationHandler" },
};

pub fn byName(comptime name: []const u8) Method {
    @setEvalBranchQuota(100_000);
    inline for (all) |method| {
        if (comptime std.mem.eql(u8, method.name, name)) return method;
    }
    @compileError("unknown LSP method: " ++ name);
}

pub fn request(comptime name: []const u8) Method {
    const method = byName(name);
    if (comptime method.kind != .request) {
        @compileError("'" ++ name ++ "' is not a request method");
    }
    return method;
}

pub fn notification(comptime name: []const u8) Method {
    const method = byName(name);
    if (comptime method.kind != .notification) {
        @compileError("'" ++ name ++ "' is not a notification method");
    }
    return method;
}

fn countOfKind(comptime kind: Kind) usize {
    comptime var count: usize = 0;
    inline for (all) |method| {
        if (method.kind == kind) count += 1;
    }
    return count;
}

fn UnionForKind(comptime kind: Kind) type {
    @setEvalBranchQuota(100_000);

    const method_count = comptime countOfKind(kind);
    const field_count = method_count + 1;

    var names: [field_count][]const u8 = undefined;
    var types: [field_count]type = undefined;

    comptime var index: usize = 0;
    inline for (all) |method| {
        if (method.kind != kind) continue;
        names[index] = method.name;
        types[index] = lsp.ParamsType(method.name);
        index += 1;
    }

    names[method_count] = "other";
    types[method_count] = lsp.MethodWithParams;

    const IntTag = std.math.IntFittingRange(0, field_count);
    const Tag = @Enum(IntTag, .exhaustive, &names, &std.simd.iota(IntTag, field_count));
    return @Union(.auto, Tag, &names, &types, &@splat(.{}));
}

pub const Requests = UnionForKind(.request);
pub const Notifications = UnionForKind(.notification);

test "method names are unique" {
    comptime {
        @setEvalBranchQuota(100_000);
        for (all, 0..) |method, index| {
            for (all[0..index]) |previous| {
                std.debug.assert(!std.mem.eql(u8, method.name, previous.name));
            }
        }
    }
}

test "every descriptor points at a handler" {
    comptime {
        @setEvalBranchQuota(100_000);
        for (all) |method| {
            std.debug.assert(method.name.len != 0);
            std.debug.assert(@hasDecl(method.Module, method.func));
        }
    }
}
