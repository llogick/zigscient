//! `force_autofix` workaround and `source.fixAll` edit generation.
//!
//! Server-scoped callers (`documents.zig`, `settings/manager.zig`) build a
//! request-scoped `FeatureContext` and call these functions. This module must
//! not import `Server.zig`.

const std = @import("std");
const assert = std.safety.assert;

const FeatureContext = @import("FeatureContext.zig");
const DocumentStore = @import("../documents/DocumentStore.zig");
const diagnostics = @import("diagnostics.zig");
const code_actions = @import("code_actions.zig");
const types = @import("lsp").types;

pub const Workaround = enum {
    /// Autofix is implemented using `textDocument/willSaveWaitUntil`.
    will_save_wait_until,
    /// Autofix is implemented by sending a `workspace/applyEdit` request after
    /// receiving a `textDocument/didSave` notification.
    on_save,
    /// No workaround implementation of autofix is possible.
    unavailable,
    /// The `force_autofix` setting is disabled.
    none,
};

pub fn workaround(ctx: FeatureContext) Workaround {
    if (!ctx.settings.force_autofix) return .none;
    if (ctx.client_capabilities.supports_will_save_wait_until) return .will_save_wait_until;
    if (ctx.client_capabilities.supports_apply_edits) return .on_save;
    return .unavailable;
}

/// Caller owns returned memory.
pub fn apply(
    ctx: FeatureContext,
    handle: *DocumentStore.Handle,
) error{ Canceled, OutOfMemory }!std.ArrayList(types.TextEdit) {
    if (handle.tree.errors.len != 0) return .empty;
    if (handle.tree.mode == .zon) return .empty;

    var error_bundle = try diagnostics.getAstCheckDiagnostics(ctx, handle);
    defer error_bundle.deinit(ctx.allocator);
    if (error_bundle.errorMessageCount() == 0) return .empty;

    var asta = ctx.initAsta(handle);
    defer asta.deinit();

    var builder: code_actions.Builder = .{
        .arena = ctx.arena,
        .asta = &asta,
        .handle = handle,
        .offset_encoding = ctx.offset_encoding,
        .only_kinds = .init(.{
            .@"source.fixAll" = true,
        }),
    };

    try builder.generateCodeAction(error_bundle);
    for (builder.actions.items) |action| {
        assert(action.kind.?.eql(.@"source.fixAll")); // We request only source.fixall code actions
    }

    defer builder.fixall_text_edits = .empty;
    return builder.fixall_text_edits;
}
