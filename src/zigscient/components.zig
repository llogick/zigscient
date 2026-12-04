pub const build_options = @import("build_options");

pub const cli = @import("cli.zig");
pub const Logger = @import("Logger.zig");

pub const Asta = @import("Asta.zig");
pub const BuildOptions = @import("BuildOptions.zig");
pub const Settings = @import("Settings.zig");
pub const Server = @import("Server.zig");
pub const capabilities = @import("capabilities.zig");
pub const handlers = @import("handlers.zig");
pub const FeatureContext = @import("features/FeatureContext.zig");
pub const documents = @import("documents.zig");
pub const lifecycle = @import("lifecycle.zig");
pub const registry = @import("registry.zig");
pub const transport = @import("transport.zig");
pub const DocumentStore = @import("DocumentStore.zig");
pub const DocumentScope = @import("DocumentScope.zig");
pub const ZigDoc = @import("ZigDoc.zig");
pub const BldDoc = @import("BldDoc.zig");
pub const DiagnosticsCollection = @import("DiagnosticsCollection.zig");
pub const Maker = @import("Maker");

pub const ast = @import("ast.zig");
pub const print_ast = @import("print_ast.zig");
pub const asta = @import("asta/asta.zig");
pub const settings_handler = @import("settings_handler.zig");
pub const diff = @import("diff.zig");
pub const offsets = @import("offsets.zig");
pub const request_ids = @import("request_ids.zig");
pub const snippets = @import("snippets.zig");
pub const testing = @import("testing.zig");
pub const uri_util = @import("uri.zig");

pub const code_actions = @import("handlers/code_actions.zig");
pub const completions = @import("handlers/completions.zig");
pub const diagnostics = @import("handlers/diagnostics.zig");
pub const document_symbol = @import("handlers/document_symbol.zig");
pub const folding_range = @import("handlers/folding_range.zig");
pub const goto = @import("handlers/goto.zig");
pub const hover = @import("handlers/hover.zig");
pub const inlay_hints = @import("handlers/inlay_hints.zig");
pub const references = @import("handlers/references.zig");
pub const selection_range = @import("handlers/selection_range.zig");
pub const semantic_tokens = @import("handlers/semantic_tokens.zig");
pub const signature_help = @import("handlers/signature_help.zig");

pub const lsp = @import("lsp");

comptime {
    const std = @import("std");
    std.testing.refAllDecls(@This());

    std.testing.refAllDecls(@import("build_runner/check.zig"));
    std.testing.refAllDecls(@import("build_runner/shared.zig"));
}
