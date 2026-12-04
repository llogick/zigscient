//! LSP entry point for [`textDocument/signatureHelp`](https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/#textDocument_signatureHelp).

const types = @import("lsp").types;

const FeatureContext = @import("FeatureContext.zig");
const Error = FeatureContext.Error;
const signature_help = @import("../handlers/signature_help.zig");

pub fn signatureHelpHandler(ctx: FeatureContext, request: types.SignatureHelp.Params) Error!?types.SignatureHelp {
    const handle = ctx.zigHandle(request.textDocument.uri) orelse return null;
    const source_index = ctx.positionToIndex(handle, request.position);

    const markup_kind: types.MarkupKind = if (ctx.client_capabilities.signature_help_supports_md) .markdown else .plaintext;

    var asta = ctx.initAsta(handle);
    defer asta.deinit();

    const signature_info = (try signature_help.getSignatureInfo(
        &asta,
        ctx.arena,
        handle,
        source_index,
        markup_kind,
    )) orelse return null;

    var signatures = try ctx.arena.alloc(types.SignatureHelp.Signature, 1);
    signatures[0] = signature_info;

    return .{
        .signatures = signatures,
        .activeSignature = 0,
        .activeParameter = signature_info.activeParameter,
    };
}
