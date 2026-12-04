//! Adapters between the LSP request types and the `features/*` implementations.
//!
//! Keeping them out of `Server.zig` lets the dispatch table read as a table and
//! makes the feature entry points independently testable. Handlers receive a
//! request-scoped `FeatureContext`, so they never see `Server` or a separate
//! arena allocation.

const std = @import("std");

const lsp = @import("lsp");
const types = lsp.types;
const FeatureContext = @import("features/FeatureContext.zig");
const Error = FeatureContext.Error;

const offsets = @import("offsets.zig");
const semantic_tokens = @import("handlers/semantic_tokens.zig");
const completions = @import("handlers/completions.zig");
const signature_help = @import("handlers/signature_help.zig");
const goto_impl = @import("handlers/goto.zig");
const hover_impl = @import("handlers/hover.zig");
const document_symbol = @import("handlers/document_symbol.zig");
const diff = @import("diff.zig");
const references = @import("handlers/references.zig");
const inlay_hints = @import("handlers/inlay_hints.zig");
const diagnostics_gen = @import("handlers/diagnostics.zig");
const code_actions = @import("handlers/code_actions.zig");
const folding_range = @import("handlers/folding_range.zig");
const selection_range = @import("handlers/selection_range.zig");

pub fn semanticTokensFullHandler(ctx: FeatureContext, request: types.semantic_tokens.Params) Error!?types.semantic_tokens.Result {
    if (ctx.config.semantic_tokens == .none) return null;

    const handle = ctx.getHandle(request.textDocument.uri) orelse return null;

    // Workaround: The Ast on .zon files is unusable when an error occured on the root expr
    if (handle.tree.mode == .zon and handle.tree.errors.len > 0) return null;

    var asta = ctx.initAsta(handle);
    defer asta.deinit();
    // semantic tokens can be quite expensive to compute on large files
    // and disabling callsite references can help with bringing the cost down.
    asta.collect_callsite_references = false;

    return try semantic_tokens.writeSemanticTokens(
        ctx.arena,
        &asta,
        handle,
        null,
        ctx.offset_encoding,
        ctx.config.semantic_tokens == .partial,
        ctx.client_capabilities.supports_semantic_tokens_overlapping,
    );
}

pub fn semanticTokensRangeHandler(ctx: FeatureContext, request: types.semantic_tokens.Params.Range) Error!?types.semantic_tokens.Result {
    if (ctx.config.semantic_tokens == .none) return null;

    const handle = ctx.getHandle(request.textDocument.uri) orelse return null;

    // Workaround: The Ast on .zon files is unusable when an error occured on the root expr
    if (handle.tree.mode == .zon and handle.tree.errors.len > 0) return null;

    const loc = ctx.rangeToLoc(handle, request.range);

    var asta = ctx.initAsta(handle);
    defer asta.deinit();
    // semantic tokens can be quite expensive to compute on large files
    // and disabling callsite references can help with bringing the cost down.
    asta.collect_callsite_references = false;

    return try semantic_tokens.writeSemanticTokens(
        ctx.arena,
        &asta,
        handle,
        loc,
        ctx.offset_encoding,
        ctx.config.semantic_tokens == .partial,
        ctx.client_capabilities.supports_semantic_tokens_overlapping,
    );
}

pub fn completionHandler(ctx: FeatureContext, request: types.completion.Params) Error!lsp.ResultType("textDocument/completion") {
    const handle = ctx.zigHandle(request.textDocument.uri) orelse return null;
    const source_index = ctx.positionToIndex(handle, request.position);

    var asta = ctx.initAsta(handle);
    defer asta.deinit();

    return .{
        .completion_list = try completions.completionAtIndex(ctx, &asta, handle, source_index) orelse return null,
    };
}

pub fn signatureHelpHandler(ctx: FeatureContext, request: types.SignatureHelp.Params) Error!?types.SignatureHelp {
    const handle = ctx.zigHandle(request.textDocument.uri) orelse return null;
    const source_index = ctx.positionToIndex(handle, request.position);

    const markup_kind: types.MarkupKind = if (ctx.client_capabilities.signature_help_supports_md) .markdown else .plaintext;

    var asta = ctx.initAsta(handle);
    defer asta.deinit();

    const signature_info = (try signature_help.getSignatureInfo(
        &asta,
        ctx.arena,
        handle,
        source_index,
        markup_kind,
    )) orelse return null;

    var signatures = try ctx.arena.alloc(types.SignatureHelp.Signature, 1);
    signatures[0] = signature_info;

    return .{
        .signatures = signatures,
        .activeSignature = 0,
        .activeParameter = signature_info.activeParameter,
    };
}

pub fn gotoDefinitionHandler(
    ctx: FeatureContext,
    request: types.Definition.Params,
) Error!?types.Definition.Result {
    return goto_impl.gotoHandler(ctx, .definition, request);
}

pub fn gotoTypeDefinitionHandler(ctx: FeatureContext, request: types.type_definition.Params) Error!?types.Definition.Result {
    return try goto_impl.gotoHandler(ctx, .type_definition, .{
        .textDocument = request.textDocument,
        .position = request.position,
        .workDoneToken = request.workDoneToken,
        .partialResultToken = request.partialResultToken,
    });
}

pub fn gotoImplementationHandler(ctx: FeatureContext, request: types.implementation.Params) Error!?types.Definition.Result {
    return try goto_impl.gotoHandler(ctx, .definition, .{
        .textDocument = request.textDocument,
        .position = request.position,
        .workDoneToken = request.workDoneToken,
        .partialResultToken = request.partialResultToken,
    });
}

pub fn gotoDeclarationHandler(ctx: FeatureContext, request: types.declaration.Params) Error!?types.Definition.Result {
    return try goto_impl.gotoHandler(ctx, .declaration, .{
        .textDocument = request.textDocument,
        .position = request.position,
        .workDoneToken = request.workDoneToken,
        .partialResultToken = request.partialResultToken,
    });
}

pub fn hoverHandler(ctx: FeatureContext, request: types.Hover.Params) Error!?types.Hover {
    const handle = ctx.zigHandle(request.textDocument.uri) orelse return null;
    const source_index = ctx.positionToIndex(handle, request.position);

    const markup_kind: types.MarkupKind = if (ctx.client_capabilities.hover_supports_md) .markdown else .plaintext;

    var asta = ctx.initAsta(handle);
    defer asta.deinit();

    return hover_impl.hover(
        ctx.document_store,
        &asta,
        ctx.arena,
        handle,
        source_index,
        markup_kind,
        ctx.offset_encoding,
    );
}

pub fn documentSymbolsHandler(ctx: FeatureContext, request: types.DocumentSymbol.Params) Error!lsp.ResultType("textDocument/documentSymbol") {
    const handle = ctx.zigHandle(request.textDocument.uri) orelse return null;
    return .{
        .document_symbols = try document_symbol.getDocumentSymbols(ctx.arena, &handle.tree, ctx.offset_encoding),
    };
}

pub fn formattingHandler(ctx: FeatureContext, request: types.document_formatting.Params) Error!?[]types.TextEdit {
    const handle = ctx.getHandle(request.textDocument.uri) orelse return null;
    if (handle.tree.errors.len != 0) return null;

    const formatted = try handle.tree.renderAlloc(ctx.arena);

    if (std.mem.eql(u8, handle.tree.source, formatted)) return null;

    const text_edits = try diff.edits(ctx.io, ctx.arena, handle.tree.source, formatted, ctx.offset_encoding);
    return text_edits.items;
}

pub fn renameHandler(ctx: FeatureContext, request: types.rename.Params) Error!?types.WorkspaceEdit {
    const response = try references.referencesHandler(ctx, .{ .rename = request });
    return if (response) |rep| rep.rename else null;
}

pub fn prepareRenameHandler(ctx: FeatureContext, request: types.prepare_rename.Params) Error!?types.prepare_rename.Result {
    const handle = ctx.getHandle(request.textDocument.uri) orelse return null;

    const source_index = ctx.positionToIndex(handle, request.position);
    const name_loc = offsets.identifierLocFromIndex(&handle.tree, source_index) orelse return null;
    const name = offsets.locToSlice(handle.tree.source, name_loc);
    return .{
        .prepare_rename_placeholder = .{
            .range = ctx.locToRange(handle, name_loc),
            .placeholder = name,
        },
    };
}

pub fn referencesHandler(ctx: FeatureContext, request: types.reference.Params) Error!?[]types.Location {
    const response = try references.referencesHandler(ctx, .{ .references = request });
    return if (response) |rep| rep.references else null;
}

pub fn documentHighlightHandler(ctx: FeatureContext, request: types.DocumentHighlight.Params) Error!?[]types.DocumentHighlight {
    const response = try references.referencesHandler(ctx, .{ .highlight = request });
    return if (response) |rep| rep.highlight else null;
}

pub fn inlayHintHandler(ctx: FeatureContext, request: types.InlayHint.Params) Error!?[]types.InlayHint {
    const handle = ctx.zigHandle(request.textDocument.uri) orelse return null;

    // The Language Server Specification does not provide a client capabilities that allows the client to specify the MarkupKind of inlay hints.
    const hover_kind: types.MarkupKind = if (ctx.client_capabilities.hover_supports_md) .markdown else .plaintext;
    const loc = ctx.rangeToLoc(handle, request.range);

    var asta = ctx.initAsta(handle);
    defer asta.deinit();

    return try inlay_hints.writeRangeInlayHint(
        ctx.arena,
        ctx.config,
        &asta,
        handle,
        loc,
        hover_kind,
        ctx.offset_encoding,
    );
}

pub fn codeActionHandler(ctx: FeatureContext, request: types.CodeAction.Params) Error!lsp.ResultType("textDocument/codeAction") {
    const handle = ctx.getHandle(request.textDocument.uri) orelse return null;

    // as of right now, only ast-check errors may get a code action
    if (handle.tree.errors.len != 0) return null;
    if (handle.tree.mode == .zon) return null;

    var error_bundle = try diagnostics_gen.getAstCheckDiagnostics(ctx, handle);
    defer error_bundle.deinit(ctx.allocator);

    var asta = ctx.initAsta(handle);
    defer asta.deinit();

    const only_kinds = if (request.context.only) |kinds| blk: {
        var set: std.EnumSet(std.meta.Tag(types.CodeAction.Kind)) = .empty;
        for (kinds) |kind| {
            set.setPresent(kind, true);
        }
        break :blk set;
    } else null;

    var builder: code_actions.Builder = .{
        .arena = ctx.arena,
        .asta = &asta,
        .handle = handle,
        .offset_encoding = ctx.offset_encoding,
        .only_kinds = only_kinds,
    };

    try builder.generateCodeAction(error_bundle);
    try builder.generateCodeActionsInRange(request.range);

    const result = try ctx.arena.alloc(types.CodeAction.Result, builder.actions.items.len);
    for (builder.actions.items, result) |action, *out| {
        out.* = .{ .code_action = action };
    }

    return result;
}

pub fn foldingRangeHandler(ctx: FeatureContext, request: types.FoldingRange.Params) Error!?[]types.FoldingRange {
    const handle = ctx.getHandle(request.textDocument.uri) orelse return null;

    return try folding_range.generateFoldingRanges(ctx.arena, &handle.tree, ctx.offset_encoding);
}

pub fn selectionRangeHandler(ctx: FeatureContext, request: types.SelectionRange.Params) Error!?[]types.SelectionRange {
    const handle = ctx.getHandle(request.textDocument.uri) orelse return null;
    return try selection_range.generateSelectionRanges(ctx.arena, handle, request.positions, ctx.offset_encoding);
}
