comptime {
    _ = @import("harness/helper.zig");

    _ = @import("utility/ast.zig");
    _ = @import("utility/position_context.zig");
    _ = @import("utility/diff.zig");
    _ = @import("utility/logkv.zig");

    _ = @import("log_scopes.zig");
    _ = @import("log_grammar.zig");

    _ = @import("lifecycle.zig");
    _ = @import("loop_semantics.zig");
    _ = @import("progress.zig");
    _ = @import("document_store.zig");
    _ = @import("preopen.zig");
    _ = @import("workspace_store.zig");
    _ = @import("compilation_identity.zig");
    _ = @import("settings_manager.zig");
    _ = @import("config_format.zig");

    // TODO Document Synchronization

    // LSP features
    _ = @import("lsp_features/code_actions.zig");
    _ = @import("lsp_features/completion.zig");
    _ = @import("lsp_features/definition.zig");
    _ = @import("lsp_features/diagnostics.zig");
    _ = @import("lsp_features/document_symbol.zig");
    _ = @import("lsp_features/folding_range.zig");
    _ = @import("lsp_features/hover.zig");
    _ = @import("lsp_features/inlay_hints.zig");
    _ = @import("lsp_features/project_diagnostics.zig");
    _ = @import("lsp_features/references.zig");
    _ = @import("lsp_features/selection_range.zig");
    _ = @import("lsp_features/semantic_tokens.zig");
    _ = @import("lsp_features/signature_help.zig");
}
