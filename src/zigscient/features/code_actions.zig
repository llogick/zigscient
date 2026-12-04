//! LSP entry point for [`textDocument/codeAction`](https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/#textDocument_codeAction).

const std = @import("std");

const lsp = @import("lsp");
const types = lsp.types;

const FeatureContext = @import("FeatureContext.zig");
const Error = FeatureContext.Error;
const diagnostics_gen = @import("../handlers/diagnostics.zig");
const code_actions = @import("../handlers/code_actions.zig");

pub fn codeActionHandler(ctx: FeatureContext, request: types.CodeAction.Params) Error!lsp.ResultType("textDocument/codeAction") {
    const handle = ctx.getHandle(request.textDocument.uri) orelse return null;

    // as of right now, only ast-check errors may get a code action
    if (handle.tree.errors.len != 0) return null;
    if (handle.tree.mode == .zon) return null;

    var error_bundle = try diagnostics_gen.getAstCheckDiagnostics(ctx, handle);
    defer error_bundle.deinit(ctx.allocator);

    var asta = ctx.initAsta(handle);
    defer asta.deinit();

    const only_kinds = if (request.context.only) |kinds| blk: {
        var set: std.EnumSet(std.meta.Tag(types.CodeAction.Kind)) = .empty;
        for (kinds) |kind| {
            set.setPresent(kind, true);
        }
        break :blk set;
    } else null;

    var builder: code_actions.Builder = .{
        .arena = ctx.arena,
        .asta = &asta,
        .handle = handle,
        .offset_encoding = ctx.offset_encoding,
        .only_kinds = only_kinds,
    };

    try builder.generateCodeAction(error_bundle);
    try builder.generateCodeActionsInRange(request.range);

    const result = try ctx.arena.alloc(types.CodeAction.Result, builder.actions.items.len);
    for (builder.actions.items, result) |action, *out| {
        out.* = .{ .code_action = action };
    }

    return result;
}
