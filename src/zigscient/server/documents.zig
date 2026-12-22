//! `textDocument/didOpen`, `didChange`, `didSave`, `didClose` and
//! `willSaveWaitUntil` handlers.

const std = @import("std");

const ls_kit = @import("ls-kit");
const types = ls_kit.lsp.types;
const Server = @import("Server.zig");
const Error = Server.Error;
const DocumentStore = ls_kit.DocumentStore;
const BuildOnSaveSupport = @import("../build_system_support/protocol.zig").BuildOnSaveSupport;
const autofix = @import("../features/autofix.zig");
const request_ids = @import("../util/request_ids.zig");
const transport = @import("transport.zig");

const log = std.log.scoped(.ls_documents);

pub fn openDocumentHandler(server: *Server, _: std.mem.Allocator, notification: types.TextDocument.DidOpenParams) Error!void {
    server.assertLoopThread();
    if (notification.textDocument.text.len > std.zig.max_src_size) {
        log.err("open document '{s}' failed: text size ({d}) is above maximum length ({d})", .{
            notification.textDocument.uri,
            notification.textDocument.text.len,
            std.zig.max_src_size,
        });
        // Deliberately not fatal: this is deterministic, so restarting would
        // replay the same `didOpen` and fail again, crash-looping the server.
        return error.InternalError;
    }

    server.document_store.openLspSyncedDocument(notification.textDocument.uri, notification.textDocument.text) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        // The document is left untracked, so every later `didChange` would be
        // silently dropped; only a restart can resync it.
        error.OutOfMemory => return failFastOnDesync(server, "textDocument/didOpen", notification.textDocument.uri, err),
    };
    server.generateDiagnostics(server.document_store.getHandle(notification.textDocument.uri).?);
}

pub fn changeDocumentHandler(server: *Server, _: std.mem.Allocator, notification: types.TextDocument.DidChangeParams) Error!void {
    server.assertLoopThread();
    if (notification.contentChanges.len == 0) return;

    const old_cancel_protect = server.io.swapCancelProtection(.blocked);
    defer _ = server.io.swapCancelProtection(old_cancel_protect);

    const handle = server.document_store.getHandle(notification.textDocument.uri) orelse return;

    handle.applyContentChanges(
        notification.contentChanges,
        server.offset_encoding,
        &server.diagnostics_collection,
    ) catch |err| return failFastOnDesync(server, "textDocument/didChange", notification.textDocument.uri, err);

    handle.handleRootIdComment(&server.document_store, false) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        // The text was already updated above, so a failure here also leaves the
        // handle inconsistent (`version` and `change_pending` are not updated).
        error.OutOfMemory => return failFastOnDesync(server, "textDocument/didChange", notification.textDocument.uri, err),
    };

    handle.version = notification.textDocument.version;
    handle.mtime = .now(server.io, .real);
    handle.setChangePending(false);

    server.generateDiagnostics(handle);
}

/// The document store is the server's only source of truth for buffer
/// contents, and LSP has no way to ask the client to resend a buffer. Failing
/// to open a handle leaves it untracked (later `didChange`s are silently
/// dropped); failing to update one leaves it partially updated (later edits are
/// applied to a base the client has already moved past). There is no in-process
/// recovery: exit and let the client restart the server and replay
/// `textDocument/didOpen` for its open buffers.
fn failFastOnDesync(server: *Server, method: []const u8, uri: []const u8, err: anyerror) noreturn {
    log.err("failed to apply '{s}' for '{s}': {}; document is out of sync with the client, exiting", .{ method, uri, err });
    transport.showMessage(
        server,
        .Error,
        "Zigscient lost sync with the editor buffer and must restart. If the language server does not restart automatically, reload the window.",
        .{},
    );
    std.process.exit(1);
}

pub fn saveDocumentHandler(server: *Server, arena: std.mem.Allocator, notification: types.TextDocument.DidSaveParams) Error!void {
    server.assertLoopThread();
    const uri = notification.textDocument.uri;

    if (DocumentStore.supports_build_system) {
        if (DocumentStore.isBuildFile(uri)) {
            server.document_store.invalidateBuildFile(uri, .did_save);
        } else if (DocumentStore.isBuildZonFile(uri)) {
            if (server.document_store.getBuildFile(uri[0 .. uri.len - 4])) |bf| server.document_store.invalidateBuildFile(bf.flat_uri, .did_save);
        }
    }

    if (autofix.workaround(server.featureContext(arena)) == .on_save) {
        const handle = server.document_store.getHandle(uri) orelse return;
        var text_edits = try autofix.apply(server.featureContext(arena), handle);

        var workspace_edit: types.WorkspaceEdit = .{ .changes = .{} };
        try workspace_edit.changes.?.map.putNoClobber(arena, uri, try text_edits.toOwnedSlice(arena));

        const json_message = try transport.sendToClientRequest(
            server,
            .{ .string = request_ids.apply_edit },
            "workspace/applyEdit",
            types.workspace.apply_workspace_edit.Params{
                .label = "autofix",
                .edit = workspace_edit,
            },
        );
        server.allocator.free(json_message);
    }

    if (BuildOnSaveSupport.isSupportedComptime()) {
        for (server.workspaces.values()) |workspace| {
            workspace.sendManualWatchUpdate();
        }
    }
}

pub fn closeDocumentHandler(server: *Server, _: std.mem.Allocator, notification: types.TextDocument.DidCloseParams) error{Canceled}!void {
    server.assertLoopThread();
    // server.document_store.closeLspSyncedDocument(notification.textDocument.uri);

    const handle = server.document_store.getHandle(notification.textDocument.uri) orelse return;
    _ = handle.setLspSynced(false);

    if (server.client_capabilities.supports_publish_diagnostics) {
        server.diagnostics_collection.clearSingleDocumentDiagnostics(notification.textDocument.uri);
        server.diagnostics_collection.publishDiagnostics() catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => log.err("failed to publish diagnostics: {}", .{err}),
        };
    }
}

pub fn willSaveWaitUntilHandler(server: *Server, arena: std.mem.Allocator, request: types.TextDocument.WillSaveParams) Error!?[]types.TextEdit {
    if (autofix.workaround(server.featureContext(arena)) != .will_save_wait_until) return null;

    switch (request.reason) {
        .Manual => {},
        .AfterDelay,
        .FocusOut,
        => return null,
        _ => return null,
    }

    const handle = server.document_store.getHandle(request.textDocument.uri) orelse return null;

    var text_edits = try autofix.apply(server.featureContext(arena), handle);

    return try text_edits.toOwnedSlice(arena);
}
