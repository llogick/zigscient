//! LSP entry point for [`textDocument/foldingRange`](https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/#textDocument_foldingRange).

const types = @import("lsp").types;

const FeatureContext = @import("FeatureContext.zig");
const Error = FeatureContext.Error;
const folding_range = @import("../handlers/folding_range.zig");

pub fn foldingRangeHandler(ctx: FeatureContext, request: types.FoldingRange.Params) Error!?[]types.FoldingRange {
    const handle = ctx.getHandle(request.textDocument.uri) orelse return null;

    return try folding_range.generateFoldingRanges(ctx.arena, &handle.tree, ctx.offset_encoding);
}
