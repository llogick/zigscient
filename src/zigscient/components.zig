pub const build_options = @import("build_options");
pub const compiler = @import("compiler");
pub const hooks = @import("hooks.zig");

pub const cli = @import("server/cli.zig");
pub const Logger = @import("server/Logger.zig");

pub const Asta = @import("analysis/Asta.zig");
pub const Aira = @import("analysis/Aira.zig");
pub const BuildOptions = @import("documents/BuildOptions.zig");
pub const Settings = @import("settings/Default.zig");
pub const Server = @import("server/Server.zig");
pub const Preopen = @import("server/Preopen.zig");
pub const WorkspaceStore = @import("server/WorkspaceStore.zig");
pub const Progress = @import("server/Progress.zig");
pub const ClientChannel = @import("server/ClientChannel.zig");
pub const capabilities = @import("server/capabilities.zig");
pub const FeatureContext = @import("features/FeatureContext.zig");
pub const documents = @import("server/documents.zig");
pub const lifecycle = @import("server/lifecycle.zig");
pub const registry = @import("server/registry.zig");
pub const transport = @import("server/transport.zig");
pub const DocumentStore = @import("documents/DocumentStore.zig");
pub const DocumentScope = @import("analysis/DocumentScope.zig");
pub const ZigDoc = @import("documents/ZigDoc.zig");
pub const BldDoc = @import("documents/BldDoc.zig");
pub const DiagnosticsCollection = @import("documents/DiagnosticsCollection.zig");
pub const Maker = @import("Maker");

pub const ast = @import("analysis/ast.zig");
pub const asta = @import("analysis/pool/pool.zig");
pub const settings = @import("settings/manager.zig");
pub const settings_helpers = @import("settings/helpers.zig");
pub const compiler_args = @import("util/compiler_args.zig");
pub const diff = @import("util/diff.zig");
pub const offsets = @import("util/offsets.zig");
pub const logkv = @import("util/logkv.zig");
pub const request_ids = @import("util/request_ids.zig");
pub const snippets = @import("features/snippets.zig");
pub const uri_util = @import("util/uri.zig");

pub const code_actions = @import("features/code_actions.zig");
pub const completions = @import("features/completions.zig");
pub const diagnostics = @import("features/diagnostics.zig");
pub const document_symbol = @import("features/document_symbol.zig");
pub const folding_range = @import("features/folding_range.zig");
pub const goto = @import("features/goto.zig");
pub const hover = @import("features/hover.zig");
pub const inlay_hints = @import("features/inlay_hints.zig");
pub const references = @import("features/references.zig");
pub const selection_range = @import("features/selection_range.zig");
pub const semantic_tokens = @import("features/semantic_tokens.zig");
pub const signature_help = @import("features/signature_help.zig");
pub const config_format_check = @import("build_system_support/config_format_check.zig");

pub const lsp = @import("lsp");

comptime {
    const std = @import("std");
    std.testing.refAllDecls(@This());

    std.testing.refAllDecls(@import("build_system_support/version_support.zig"));
    std.testing.refAllDecls(@import("build_system_support/protocol.zig"));
    std.testing.refAllDecls(@import("build_system_support/config_format_probe.zig"));
    std.testing.refAllDecls(@import("build_system_support/config_format_check.zig"));
}
