//! LSP entry points for [`textDocument/semanticTokens/*`](https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/#textDocument_semanticTokens).

const types = @import("lsp").types;

const FeatureContext = @import("FeatureContext.zig");
const Error = FeatureContext.Error;
const semantic_tokens = @import("../handlers/semantic_tokens.zig");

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
