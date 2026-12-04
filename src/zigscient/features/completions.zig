//! LSP entry point for [`textDocument/completion`](https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/#textDocument_completion).

const lsp = @import("lsp");
const types = lsp.types;

const FeatureContext = @import("FeatureContext.zig");
const Error = FeatureContext.Error;
const completions = @import("../handlers/completions.zig");

pub fn completionHandler(ctx: FeatureContext, request: types.completion.Params) Error!lsp.ResultType("textDocument/completion") {
    const handle = ctx.zigHandle(request.textDocument.uri) orelse return null;
    const source_index = ctx.positionToIndex(handle, request.position);

    var asta = ctx.initAsta(handle);
    defer asta.deinit();

    return .{
        .completion_list = try completions.completionAtIndex(ctx, &asta, handle, source_index) orelse return null,
    };
}
