//! LSP entry point for [`textDocument/documentSymbol`](https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/#textDocument_documentSymbol).

const lsp = @import("lsp");
const types = lsp.types;

const FeatureContext = @import("FeatureContext.zig");
const Error = FeatureContext.Error;
const document_symbol = @import("../handlers/document_symbol.zig");

pub fn documentSymbolsHandler(ctx: FeatureContext, request: types.DocumentSymbol.Params) Error!lsp.ResultType("textDocument/documentSymbol") {
    const handle = ctx.zigHandle(request.textDocument.uri) orelse return null;
    return .{
        .document_symbols = try document_symbol.getDocumentSymbols(ctx.arena, &handle.tree, ctx.offset_encoding),
    };
}
