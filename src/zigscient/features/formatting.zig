//! LSP entry point for [`textDocument/formatting`](https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/#textDocument_formatting).

const std = @import("std");

const types = @import("lsp").types;

const FeatureContext = @import("FeatureContext.zig");
const Error = FeatureContext.Error;
const diff = @import("../util/diff.zig");

pub fn formattingHandler(ctx: FeatureContext, request: types.document_formatting.Params) Error!?[]types.TextEdit {
    const handle = ctx.getHandle(request.textDocument.uri) orelse return null;
    if (handle.tree.errors.len != 0) return null;

    const formatted = try handle.tree.renderAlloc(ctx.arena);

    if (std.mem.eql(u8, handle.tree.source, formatted)) return null;

    const text_edits = try diff.edits(ctx.io, ctx.arena, handle.tree.source, formatted, ctx.offset_encoding);
    return text_edits.items;
}
