//! Single source of truth for the LSP methods this server supports.
//!
//! Adding a method means adding one descriptor here and implementing the
//! handler it points at. The request/notification unions and the blocking
//! policy are derived from this table, so there is no second list to update.

const std = @import("std");

const ls_kit = @import("ls-kit");
const lsp = ls_kit.lsp;

const handlers = @import("handlers.zig");
const documents = @import("documents.zig");
const lifecycle = @import("lifecycle.zig");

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
    .{ .name = "textDocument/semanticTokens/full", .kind = .request, .blocking = false, .scope = .feature, .Module = handlers, .func = "semanticTokensFullHandler" },
    .{ .name = "textDocument/semanticTokens/range", .kind = .request, .blocking = false, .scope = .feature, .Module = handlers, .func = "semanticTokensRangeHandler" },
    .{ .name = "textDocument/inlayHint", .kind = .request, .blocking = false, .scope = .feature, .Module = handlers, .func = "inlayHintHandler" },
    .{ .name = "textDocument/completion", .kind = .request, .blocking = false, .scope = .feature, .Module = handlers, .func = "completionHandler" },
    .{ .name = "textDocument/signatureHelp", .kind = .request, .blocking = false, .scope = .feature, .Module = handlers, .func = "signatureHelpHandler" },
    .{ .name = "textDocument/definition", .kind = .request, .blocking = false, .scope = .feature, .Module = handlers, .func = "gotoDefinitionHandler" },
    .{ .name = "textDocument/typeDefinition", .kind = .request, .blocking = false, .scope = .feature, .Module = handlers, .func = "gotoTypeDefinitionHandler" },
    .{ .name = "textDocument/implementation", .kind = .request, .blocking = false, .scope = .feature, .Module = handlers, .func = "gotoImplementationHandler" },
    .{ .name = "textDocument/declaration", .kind = .request, .blocking = false, .scope = .feature, .Module = handlers, .func = "gotoDeclarationHandler" },
    .{ .name = "textDocument/hover", .kind = .request, .blocking = false, .scope = .feature, .Module = handlers, .func = "hoverHandler" },
    .{ .name = "textDocument/documentSymbol", .kind = .request, .blocking = false, .scope = .feature, .Module = handlers, .func = "documentSymbolsHandler" },
    .{ .name = "textDocument/formatting", .kind = .request, .blocking = false, .scope = .feature, .Module = handlers, .func = "formattingHandler" },
    .{ .name = "textDocument/rename", .kind = .request, .blocking = false, .scope = .feature, .Module = handlers, .func = "renameHandler" },
    .{ .name = "textDocument/prepareRename", .kind = .request, .blocking = false, .scope = .feature, .Module = handlers, .func = "prepareRenameHandler" },
    .{ .name = "textDocument/references", .kind = .request, .blocking = false, .scope = .feature, .Module = handlers, .func = "referencesHandler" },
    .{ .name = "textDocument/documentHighlight", .kind = .request, .blocking = false, .scope = .feature, .Module = handlers, .func = "documentHighlightHandler" },
    .{ .name = "textDocument/codeAction", .kind = .request, .blocking = false, .scope = .feature, .Module = handlers, .func = "codeActionHandler" },
    .{ .name = "textDocument/foldingRange", .kind = .request, .blocking = false, .scope = .feature, .Module = handlers, .func = "foldingRangeHandler" },
    .{ .name = "textDocument/selectionRange", .kind = .request, .blocking = false, .scope = .feature, .Module = handlers, .func = "selectionRangeHandler" },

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
