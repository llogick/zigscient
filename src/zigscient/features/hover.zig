//! LSP entry point for [`textDocument/hover`](https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/#textDocument_hover).

const types = @import("lsp").types;

const FeatureContext = @import("FeatureContext.zig");
const Error = FeatureContext.Error;
const hover_impl = @import("../handlers/hover.zig");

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
