//! Client capability parsing for `initialize`, and the capabilities the server
//! advertises back.

const std = @import("std");

const lsp_server = @import("lsp-server");
const lsp = lsp_server.lsp;
const types = lsp.types;
const offsets = lsp_server.offsets;
const code_actions = lsp_server.code_actions;
const semantic_tokens = lsp_server.semantic_tokens;
const build_options = @import("build_options");

const log = std.log.scoped(.ls_server);

pub const ClientCapabilities = struct {
    supports_snippets: bool = false,
    supports_apply_edits: bool = false,
    supports_will_save_wait_until: bool = false,
    supports_publish_diagnostics: bool = false,
    supports_code_action_fixall: bool = false,
    supports_semantic_tokens_overlapping: bool = false,
    hover_supports_md: bool = false,
    signature_help_supports_md: bool = false,
    completion_doc_supports_md: bool = false,
    supports_completion_insert_replace_support: bool = false,
    /// deprecated can be marked through the `CompletionItem.deprecated` field
    supports_completion_deprecated_old: bool = false,
    /// deprecated can be marked through the `CompletionItem.tags` field
    supports_completion_deprecated_tag: bool = false,
    label_details_support: bool = false,
    /// The client supports `workspace/configuration` requests.
    supports_configuration: bool = false,
    /// The client supports dynamically registering for the `workspace/didChangeConfiguration` notification.
    supports_workspace_did_change_configuration_dynamic_registration: bool = false,
    /// The client supports dynamically registering for the `workspace/didChangeWatchedFiles` notification.
    supports_workspace_did_change_watched_files: bool = false,
    supports_textDocument_definition_linkSupport: bool = false,
    /// The detail entries for big structs such as std.zig.CrossTarget were
    /// bricking the preview window in Sublime Text.
    /// https://github.com/zigtools/zls/pull/261
    max_detail_length: u32 = 1024 * 1024,
    client_name: ?[]const u8 = null,

    pub fn deinit(self: *ClientCapabilities, allocator: std.mem.Allocator) void {
        if (self.client_name) |name| allocator.free(name);
        self.* = undefined;
    }
};

/// Everything derived from the client's `initialize` capabilities.
pub const Parsed = struct {
    client: ClientCapabilities = .{},
    /// The encoding the server will use. Falls back to `fallback_encoding` when
    /// the client does not offer anything we support.
    offset_encoding: offsets.Encoding,
    /// `window.workDoneProgress`, when the client reported it.
    work_done_progress: ?bool = null,
    semantic_tokens_refresh: bool = false,
    inlay_hints_refresh: bool = false,
    /// Whether the server should advertise full-document semantic tokens.
    support_full_semantic_tokens: bool = true,
};

/// Parses the client's capabilities. Allocations (the client name) use
/// `allocator`, not an arena, because they outlive the `initialize` handler.
pub fn parse(
    allocator: std.mem.Allocator,
    request: types.InitializeParams,
    fallback_encoding: offsets.Encoding,
) error{OutOfMemory}!Parsed {
    var parsed: Parsed = .{ .offset_encoding = fallback_encoding };

    if (request.clientInfo) |clientInfo| {
        log.info("Client init: Name: {s} ({s})", .{ clientInfo.name, clientInfo.version orelse "unknown version" });
        parsed.client.client_name = try allocator.dupe(u8, clientInfo.name);

        if (std.mem.startsWith(u8, clientInfo.name, "Visual Studio Code") or
            std.mem.startsWith(u8, clientInfo.name, "VSCodium") or
            std.mem.startsWith(u8, clientInfo.name, "Code - OSS"))
        {
            // VS Code doesn't really utilize `textDocument/semanticTokens/range`.
            // This will cause some visual artifacts when scrolling through the
            // document quickly but will considerably improve performance
            // especially on large files.
            parsed.support_full_semantic_tokens = false;
        } else if (std.mem.eql(u8, clientInfo.name, "Sublime Text LSP")) {
            parsed.client.max_detail_length = 256;
        } else if (std.mem.startsWith(u8, clientInfo.name, "emacs")) {
            // Assumes that `emacs` means `emacs-lsp/lsp-mode`. Eglot uses `Eglot`.
        }
    }

    if (request.capabilities.general) |general| {
        if (general.positionEncodings) |position_encodings| {
            log.debug("Client init: Proposed `PositionEncodingKinds`: {any}", .{position_encodings});
            parsed.offset_encoding = outer: for (position_encodings) |encoding| {
                switch (encoding) {
                    .@"utf-8" => break :outer .@"utf-8",
                    .@"utf-16" => break :outer .@"utf-16",
                    .@"utf-32" => break :outer .@"utf-32",
                    .custom_value => {},
                }
            } else fallback_encoding;
        }
    }
    log.debug("Client init: Selected `PositionEncodingKind`:  '{t}'", .{parsed.offset_encoding});

    if (request.capabilities.textDocument) |textDocument| {
        parsed.client.supports_publish_diagnostics = textDocument.publishDiagnostics != null;
        if (textDocument.hover) |hover| {
            if (hover.contentFormat) |content_format| {
                for (content_format) |format| {
                    if (format == .plaintext) {
                        break;
                    }
                    if (format == .markdown) {
                        parsed.client.hover_supports_md = true;
                        break;
                    }
                }
            }
        }
        if (textDocument.completion) |completion| {
            if (completion.completionItem) |completionItem| {
                parsed.client.label_details_support = completionItem.labelDetailsSupport orelse false;
                parsed.client.supports_snippets = completionItem.snippetSupport orelse false;
                parsed.client.supports_completion_deprecated_old = completionItem.deprecatedSupport orelse false;
                parsed.client.supports_completion_insert_replace_support = completionItem.insertReplaceSupport orelse false;
                if (completionItem.tagSupport) |tagSupport| {
                    for (tagSupport.valueSet) |tag| {
                        switch (tag) {
                            .Deprecated => {
                                parsed.client.supports_completion_deprecated_tag = true;
                                break;
                            },
                            _ => {},
                        }
                    }
                }
                if (completionItem.documentationFormat) |documentation_format| {
                    for (documentation_format) |format| {
                        if (format == .plaintext) {
                            break;
                        }
                        if (format == .markdown) {
                            parsed.client.completion_doc_supports_md = true;
                            break;
                        }
                    }
                }
            }
        }
        if (textDocument.synchronization) |synchronization| {
            parsed.client.supports_will_save_wait_until = synchronization.willSaveWaitUntil orelse false;
        }
        if (textDocument.definition) |definition| {
            parsed.client.supports_textDocument_definition_linkSupport = definition.linkSupport orelse false;
        }
        if (textDocument.signatureHelp) |signature_help_capabilities| {
            if (signature_help_capabilities.signatureInformation) |signature_information| {
                if (signature_information.documentationFormat) |content_format| {
                    for (content_format) |format| {
                        if (format == .plaintext) {
                            break;
                        }
                        if (format == .markdown) {
                            parsed.client.signature_help_supports_md = true;
                            break;
                        }
                    }
                }
            }
        }
        if (textDocument.semanticTokens) |semanticTokens| {
            parsed.client.supports_semantic_tokens_overlapping = semanticTokens.overlappingTokenSupport orelse false;
        }
    }

    if (request.capabilities.window) |window| {
        if (window.workDoneProgress) |wdp| {
            parsed.work_done_progress = wdp;
        }
    }

    if (request.capabilities.workspace) |workspace| {
        parsed.client.supports_apply_edits = workspace.applyEdit orelse false;
        parsed.client.supports_configuration = workspace.configuration orelse false;
        if (workspace.didChangeConfiguration) |did_change| {
            if (did_change.dynamicRegistration orelse false) {
                parsed.client.supports_workspace_did_change_configuration_dynamic_registration = true;
            }
        }
        if (workspace.didChangeWatchedFiles) |did_change| {
            if (did_change.dynamicRegistration orelse false) {
                parsed.client.supports_workspace_did_change_watched_files = true;
            }
        }
        if (workspace.semanticTokens) |workspace_semantic_tokens| {
            parsed.semantic_tokens_refresh = workspace_semantic_tokens.refreshSupport orelse false;
        }
        if (workspace.inlayHint) |inlay_hint| {
            parsed.inlay_hints_refresh = inlay_hint.refreshSupport orelse false;
        }
    }

    return parsed;
}

/// The `initialize` result: server info plus every capability we advertise.
pub fn initializeResult(offset_encoding: offsets.Encoding, support_full_semantic_tokens: bool) types.InitializeResult {
    return .{
        .serverInfo = .{
            .name = "zigscient",
            .version = build_options.version_string,
        },
        .capabilities = .{
            .positionEncoding = switch (offset_encoding) {
                .@"utf-8" => .@"utf-8",
                .@"utf-16" => .@"utf-16",
                .@"utf-32" => .@"utf-32",
            },
            .signatureHelpProvider = .{
                .triggerCharacters = &.{"("},
                .retriggerCharacters = &.{","},
            },
            .textDocumentSync = .{
                .text_document_sync_options = .{
                    .openClose = true,
                    .change = .Incremental,
                    .save = .{ .bool = true },
                    .willSaveWaitUntil = true,
                },
            },
            .renameProvider = .{
                .rename_options = .{ .prepareProvider = true },
            },
            .completionProvider = .{
                .resolveProvider = false,
                .triggerCharacters = &.{ ".", ":", "@", "]", "\"", "/" },
                .completionItem = .{ .labelDetailsSupport = true },
            },
            .documentHighlightProvider = .{ .bool = true },
            .hoverProvider = .{ .bool = true },
            .codeActionProvider = .{ .code_action_options = .{ .codeActionKinds = code_actions.supported_code_actions } },
            .declarationProvider = .{ .bool = true },
            .definitionProvider = .{ .bool = true },
            .typeDefinitionProvider = .{ .bool = true },
            .implementationProvider = .{ .bool = false },
            .referencesProvider = .{ .bool = true },
            .documentSymbolProvider = .{ .bool = true },
            .colorProvider = .{ .bool = false },
            .documentFormattingProvider = .{ .bool = true },
            .documentRangeFormattingProvider = .{ .bool = false },
            .foldingRangeProvider = .{ .bool = true },
            .selectionRangeProvider = .{ .bool = true },
            .workspaceSymbolProvider = .{ .bool = false },
            .workspace = .{
                .workspaceFolders = .{
                    .supported = true,
                    .changeNotifications = .{ .bool = true },
                },
            },
            .semanticTokensProvider = .{
                .semantic_tokens_options = .{
                    .full = .{ .bool = support_full_semantic_tokens },
                    .range = .{ .bool = true },
                    .legend = .{
                        .tokenTypes = std.meta.fieldNames(semantic_tokens.TokenType),
                        .tokenModifiers = std.meta.fieldNames(semantic_tokens.TokenModifiers),
                    },
                },
            },
            .inlayHintProvider = .{ .bool = true },
        },
    };
}

test "parse: picks a supported position encoding" {
    const encodings: [2]types.Position.EncodingKind = .{
        .{ .custom_value = "utf-7" },
        .@"utf-32",
    };
    var parsed = try parse(std.testing.allocator, .{
        .capabilities = .{
            .general = .{ .positionEncodings = &encodings },
        },
    }, .@"utf-16");
    defer parsed.client.deinit(std.testing.allocator);

    try std.testing.expectEqual(offsets.Encoding.@"utf-32", parsed.offset_encoding);
}

test "parse: falls back to the server encoding" {
    var parsed = try parse(std.testing.allocator, .{
        .capabilities = .{},
    }, .@"utf-8");
    defer parsed.client.deinit(std.testing.allocator);

    try std.testing.expectEqual(offsets.Encoding.@"utf-8", parsed.offset_encoding);
}

test "parse: hover markdown support" {
    var parsed = try parse(std.testing.allocator, .{
        .capabilities = .{
            .textDocument = .{ .hover = .{ .contentFormat = &.{ .markdown, .plaintext } } },
        },
    }, .@"utf-16");
    defer parsed.client.deinit(std.testing.allocator);

    try std.testing.expect(parsed.client.hover_supports_md);
}

test "parse: VS Code prefers range semantic tokens" {
    var parsed = try parse(std.testing.allocator, .{
        .clientInfo = .{ .name = "Visual Studio Code" },
        .capabilities = .{},
    }, .@"utf-16");
    defer parsed.client.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("Visual Studio Code", parsed.client.client_name.?);
    try std.testing.expect(!parsed.support_full_semantic_tokens);
}
