//! LSP entry points for [`textDocument/references`](https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/#textDocument_references)
//! and [`textDocument/documentHighlight`](https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/#textDocument_documentHighlight).

const types = @import("lsp").types;

const FeatureContext = @import("FeatureContext.zig");
const Error = FeatureContext.Error;
const references = @import("../handlers/references.zig");

pub fn referencesHandler(ctx: FeatureContext, request: types.reference.Params) Error!?[]types.Location {
    const response = try references.referencesHandler(ctx, .{ .references = request });
    return if (response) |rep| rep.references else null;
}

pub fn documentHighlightHandler(ctx: FeatureContext, request: types.DocumentHighlight.Params) Error!?[]types.DocumentHighlight {
    const response = try references.referencesHandler(ctx, .{ .highlight = request });
    return if (response) |rep| rep.highlight else null;
}
