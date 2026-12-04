//! LSP entry points for [`textDocument/rename`](https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/#textDocument_rename)
//! and [`textDocument/prepareRename`](https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/#textDocument_prepareRename).

const types = @import("lsp").types;

const offsets = @import("../offsets.zig");

const FeatureContext = @import("FeatureContext.zig");
const Error = FeatureContext.Error;
const references = @import("../handlers/references.zig");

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
