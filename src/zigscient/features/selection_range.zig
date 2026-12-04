//! LSP entry point for [`textDocument/selectionRange`](https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/#textDocument_selectionRange).

const types = @import("lsp").types;

const FeatureContext = @import("FeatureContext.zig");
const Error = FeatureContext.Error;
const selection_range = @import("../handlers/selection_range.zig");

pub fn selectionRangeHandler(ctx: FeatureContext, request: types.SelectionRange.Params) Error!?[]types.SelectionRange {
    const handle = ctx.getHandle(request.textDocument.uri) orelse return null;
    return try selection_range.generateSelectionRanges(ctx.arena, handle, request.positions, ctx.offset_encoding);
}
