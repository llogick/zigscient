//! LSP entry points for the goto family of requests:
//! - [`textDocument/declaration`](https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/#textDocument_declaration)
//! - [`textDocument/definition`](https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/#textDocument_definition)
//! - [`textDocument/typeDefinition`](https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/#textDocument_typeDefinition)
//! - [`textDocument/implementation`](https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/#textDocument_implementation)

const types = @import("lsp").types;

const FeatureContext = @import("FeatureContext.zig");
const Error = FeatureContext.Error;
const goto_impl = @import("../handlers/goto.zig");

pub fn gotoDefinitionHandler(
    ctx: FeatureContext,
    request: types.Definition.Params,
) Error!?types.Definition.Result {
    return goto_impl.gotoHandler(ctx, .definition, request);
}

pub fn gotoTypeDefinitionHandler(ctx: FeatureContext, request: types.type_definition.Params) Error!?types.Definition.Result {
    return try goto_impl.gotoHandler(ctx, .type_definition, .{
        .textDocument = request.textDocument,
        .position = request.position,
        .workDoneToken = request.workDoneToken,
        .partialResultToken = request.partialResultToken,
    });
}

pub fn gotoImplementationHandler(ctx: FeatureContext, request: types.implementation.Params) Error!?types.Definition.Result {
    return try goto_impl.gotoHandler(ctx, .definition, .{
        .textDocument = request.textDocument,
        .position = request.position,
        .workDoneToken = request.workDoneToken,
        .partialResultToken = request.partialResultToken,
    });
}

pub fn gotoDeclarationHandler(ctx: FeatureContext, request: types.declaration.Params) Error!?types.Definition.Result {
    return try goto_impl.gotoHandler(ctx, .declaration, .{
        .textDocument = request.textDocument,
        .position = request.position,
        .workDoneToken = request.workDoneToken,
        .partialResultToken = request.partialResultToken,
    });
}
