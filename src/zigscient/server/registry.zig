//! Single source of truth for the LSP methods this server supports.
//!
//! Adding a method means adding one descriptor here and implementing the
//! handler it points at. The request/notification unions and the blocking
//! policy are derived from this table, so there is no second list to update.

const std = @import("std");

const ls_kit = @import("ls-kit");
const lsp = ls_kit.lsp;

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

pub const Method = struct {
    name: []const u8,
    kind: Kind,
    /// Whether the main loop must finish this message before reading the next
    /// one. Requests that mutate server state are blocking; read-only feature
    /// requests are allowed to run concurrently.
    blocking: bool,
    scope: Scope = .server,
    Module: type,
    func: []const u8,
};

pub const all = [_]Method{
    // requests
    .{ .name = "initialize", .kind = .request, .blocking = true, .Module = lifecycle, .func = "initializeHandler" },
    .{ .name = "shutdown", .kind = .request, .blocking = true, .Module = lifecycle, .func = "shutdownHandler" },
    .{ .name = "textDocument/willSaveWaitUntil", .kind = .request, .blocking = false, .Module = documents, .func = "willSaveWaitUntilHandler" },
    .{ .name = "textDocument/semanticTokens/full", .kind = .request, .blocking = false, .scope = .feature, .Module = semantic_tokens, .func = "semanticTokensFullHandler" },
    .{ .name = "textDocument/semanticTokens/range", .kind = .request, .blocking = false, .scope = .feature, .Module = semantic_tokens, .func = "semanticTokensRangeHandler" },
    .{ .name = "textDocument/inlayHint", .kind = .request, .blocking = false, .scope = .feature, .Module = inlay_hints, .func = "inlayHintHandler" },
    .{ .name = "textDocument/completion", .kind = .request, .blocking = false, .scope = .feature, .Module = completions, .func = "completionHandler" },
    .{ .name = "textDocument/signatureHelp", .kind = .request, .blocking = false, .scope = .feature, .Module = signature_help, .func = "signatureHelpHandler" },
    .{ .name = "textDocument/definition", .kind = .request, .blocking = false, .scope = .feature, .Module = goto, .func = "gotoDefinitionHandler" },
    .{ .name = "textDocument/typeDefinition", .kind = .request, .blocking = false, .scope = .feature, .Module = goto, .func = "gotoTypeDefinitionHandler" },
    .{ .name = "textDocument/implementation", .kind = .request, .blocking = false, .scope = .feature, .Module = goto, .func = "gotoImplementationHandler" },
    .{ .name = "textDocument/declaration", .kind = .request, .blocking = false, .scope = .feature, .Module = goto, .func = "gotoDeclarationHandler" },
    .{ .name = "textDocument/hover", .kind = .request, .blocking = false, .scope = .feature, .Module = hover, .func = "hoverHandler" },
    .{ .name = "textDocument/documentSymbol", .kind = .request, .blocking = false, .scope = .feature, .Module = document_symbol, .func = "documentSymbolsHandler" },
    .{ .name = "textDocument/formatting", .kind = .request, .blocking = false, .scope = .feature, .Module = formatting, .func = "formattingHandler" },
    .{ .name = "textDocument/rename", .kind = .request, .blocking = false, .scope = .feature, .Module = rename, .func = "renameHandler" },
    .{ .name = "textDocument/prepareRename", .kind = .request, .blocking = false, .scope = .feature, .Module = rename, .func = "prepareRenameHandler" },
    .{ .name = "textDocument/references", .kind = .request, .blocking = false, .scope = .feature, .Module = references, .func = "referencesHandler" },
    .{ .name = "textDocument/documentHighlight", .kind = .request, .blocking = false, .scope = .feature, .Module = references, .func = "documentHighlightHandler" },
    .{ .name = "textDocument/codeAction", .kind = .request, .blocking = false, .scope = .feature, .Module = code_actions, .func = "codeActionHandler" },
    .{ .name = "textDocument/foldingRange", .kind = .request, .blocking = false, .scope = .feature, .Module = folding_range, .func = "foldingRangeHandler" },
    .{ .name = "textDocument/selectionRange", .kind = .request, .blocking = false, .scope = .feature, .Module = selection_range, .func = "selectionRangeHandler" },

    // notifications
    .{ .name = "initialized", .kind = .notification, .blocking = true, .Module = lifecycle, .func = "initializedHandler" },
    .{ .name = "exit", .kind = .notification, .blocking = true, .Module = lifecycle, .func = "exitHandler" },
    .{ .name = "textDocument/didOpen", .kind = .notification, .blocking = true, .Module = documents, .func = "openDocumentHandler" },
    .{ .name = "textDocument/didChange", .kind = .notification, .blocking = true, .Module = documents, .func = "changeDocumentHandler" },
    .{ .name = "textDocument/didSave", .kind = .notification, .blocking = true, .Module = documents, .func = "saveDocumentHandler" },
    .{ .name = "textDocument/didClose", .kind = .notification, .blocking = true, .Module = documents, .func = "closeDocumentHandler" },
    .{ .name = "workspace/didChangeWatchedFiles", .kind = .notification, .blocking = true, .Module = lifecycle, .func = "didChangeWatchedFilesHandler" },
    .{ .name = "workspace/didChangeWorkspaceFolders", .kind = .notification, .blocking = true, .Module = lifecycle, .func = "didChangeWorkspaceFoldersHandler" },
    .{ .name = "workspace/didChangeConfiguration", .kind = .notification, .blocking = true, .Module = lifecycle, .func = "didChangeConfigurationHandler" },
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
