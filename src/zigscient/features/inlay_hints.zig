//! LSP entry point for [`textDocument/inlayHint`](https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/#textDocument_inlayHint).

const types = @import("lsp").types;

const FeatureContext = @import("FeatureContext.zig");
const Error = FeatureContext.Error;
const inlay_hints = @import("../handlers/inlay_hints.zig");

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
