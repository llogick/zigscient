//! - Store global state
//! - The main loop
//! - Job/Request scheduling
//! - many Request handlers defined here. Except for the major ones which are in `src/features`

const Server = @This();

const std = @import("std");
const zig_builtin = @import("builtin");

const lsp_server = @import("lsp-server");

const lsp = lsp_server.lsp;
const types = lsp.types;
const capabilities = lsp_server.capabilities;
const Settings = lsp_server.Settings;
const settings_handler = lsp_server.settings_handler;
const DocumentStore = lsp_server.DocumentStore;
const Analyser = @import("analysis.zig");
const offsets = lsp_server.offsets;
const tracy = @import("tracy");
const InternPool = lsp_server.analyser.InternPool;
const DiagnosticsCollection = lsp_server.DiagnosticsCollection;
const request_ids = @import("request_ids.zig");
const handlers = @import("handlers.zig");
const documents = @import("documents.zig");
const lifecycle = @import("lifecycle.zig");
const jsonrpc = @import("transport.zig");

const code_actions = lsp_server.code_actions;
const diagnostics_gen = lsp_server.diagnostics;

pub const Workspace = @import("Workspace.zig");

const compiler = @import("compiler");

const log = std.log.scoped(.ls_server);

// public fields
io: std.Io,
allocator: std.mem.Allocator,
config_manager: *settings_handler.Manager,
document_store: DocumentStore,
transport: ?*lsp.Transport = null,
offset_encoding: offsets.Encoding = .@"utf-16",
status: Status = .uninitialized,

// private fields
wait_group: std.Io.Group = .init,
ip: InternPool = undefined,
/// Stores messages that should be displayed with `window/showMessage` once the server has been initialized.
pending_show_messages: std.ArrayList(types.window.ShowMessageParams) = .empty,
client_capabilities: capabilities.ClientCapabilities = .{},
diagnostics_collection: DiagnosticsCollection,
workspaces: std.ArrayList(Workspace) = .empty,

// Code was based off of https://github.com/andersfr/zig-lsp/blob/master/server.zig

pub const Error = error{
    ParseError,
    InvalidRequest,
    MethodNotFound,
    InvalidParams,
    InternalError,
    /// Error code indicating that a server received a notification or
    /// request before the server has received the `initialize` request.
    ServerNotInitialized,
    /// A request failed but it was syntactically correct, e.g the
    /// method name was known and the parameters were valid. The error
    /// message should contain human readable information about why
    /// the request failed.
    ///
    /// @since 3.17.0
    RequestFailed,
    /// The server cancelled the request. This error code should
    /// only be used for requests that explicitly support being
    /// server cancellable.
    ///
    /// @since 3.17.0
    ServerCancelled,
    /// The server detected that the content of a document got
    /// modified outside normal conditions. A server should
    /// NOT send this error code if it detects a content change
    /// in it unprocessed messages. The result even computed
    /// on an older state might still be useful for the client.
    ///
    /// If a client decides that a result is not of any use anymore
    /// the client should cancel the request.
    ContentModified,
    /// The client has canceled a request and a server as detected
    /// the cancel.
    RequestCancelled,
} || std.mem.Allocator.Error || std.Io.Cancelable;

pub const Status = enum {
    /// the server has not received a `initialize` request
    uninitialized,
    /// the server has received a `initialize` request and is awaiting the `initialized` notification
    initializing,
    /// the server has been initialized and is ready to received requests
    initialized,
    /// the server has been shutdown and can't handle any more requests
    shutdown,
    /// the server is received a `exit` notification and has been shutdown
    exiting_success,
    /// the server is received a `exit` notification but has not been shutdown
    exiting_failure,
};

pub fn initAnalyser(server: *Server, arena: std.mem.Allocator, handle: ?*DocumentStore.Handle) Analyser {
    return .init(
        server.allocator,
        arena,
        &server.document_store,
        &server.ip,
        handle,
    );
}

/// If `force_autofix` is enabled, implement autofix without relying on a `source.fixall` code action.
pub fn autofixWorkaround(server: *Server) enum {
    /// Autofix is implemented using `textDocument/willSaveWaitUntil`.
    will_save_wait_until,
    /// Autofix is implemented by send a `workspace/applyEdit` request after receiving a `textDocument/didSave` notification.
    on_save,
    /// No workaround implementation of autofix is possible.
    unavailable,
    /// The `force_autofix` config option is disabled.
    none,
} {
    if (!server.config_manager.config.force_autofix) return .none;
    if (server.client_capabilities.supports_will_save_wait_until) return .will_save_wait_until;
    if (server.client_capabilities.supports_apply_edits) return .on_save;
    return .unavailable;
}

/// caller owns returned memory.
pub fn autofix(server: *Server, arena: std.mem.Allocator, handle: *DocumentStore.Handle) error{ Canceled, OutOfMemory }!std.ArrayList(types.TextEdit) {
    if (handle.tree.errors.len != 0) return .empty;
    if (handle.tree.mode == .zon) return .empty;

    var error_bundle = try diagnostics_gen.getAstCheckDiagnostics(server, handle);
    defer error_bundle.deinit(server.allocator);
    if (error_bundle.errorMessageCount() == 0) return .empty;

    var analyser = server.initAnalyser(arena, handle);
    defer analyser.deinit();

    var builder: code_actions.Builder = .{
        .arena = arena,
        .analyser = &analyser,
        .handle = handle,
        .offset_encoding = server.offset_encoding,
        .only_kinds = .init(.{
            .@"source.fixAll" = true,
        }),
    };

    try builder.generateCodeAction(error_bundle);
    for (builder.actions.items) |action| {
        std.debug.assert(action.kind.?.eql(.@"source.fixAll")); // We request only source.fixall code actions
    }

    defer builder.fixall_text_edits = .empty;
    return builder.fixall_text_edits;
}

pub fn generateDiagnostics(server: *Server, handle: *DocumentStore.Handle) void {
    if (!server.client_capabilities.supports_publish_diagnostics) return;
    const do = struct {
        fn do(param_server: *Server, param_handle: *DocumentStore.Handle) std.Io.Cancelable!void {
            if (param_handle.getChangePending() == true) {
                // log.err("!genDiag  : early exit", .{});
                return;
            }

            if (!DocumentStore.isBuildFile(param_handle.uri) and param_handle.tree.errors.len == 0) proj_diags: {
                const build = build: {
                    if (param_handle.computed_data.build) |build| break :build build;
                    if (param_handle.closest_build_file_uri) |build_file_uri| {
                        const build_file = param_server.document_store.getBuildFile(build_file_uri) orelse break :proj_diags;
                        break :build &build_file.build;
                    }
                    break :proj_diags;
                };

                try build.mutex.lock(param_server.io);
                defer build.mutex.unlock(param_server.io);

                const comp = build.compilation orelse break :proj_diags;
                const project_root_path = build.state.?.project_root_path orelse {
                    log.err("compilation_state.project_root_path is null", .{});
                    break :proj_diags;
                };

                const token = param_server.document_store.notifyProgressStart(.compilation_progress, project_root_path);
                errdefer if (token) |t| param_server.document_store.notifyProgressEnd(t, .failure);

                comp.file_system_inputs.?.clearRetainingCapacity();
                compiler.Compilation.Zcu.PerThread.Id.recursive_depth = 1;
                compiler.Compilation.Zcu.PerThread.Id.recursive_tid = .main;
                comp.update(.none) catch |err| switch (err) {
                    error.Canceled => return error.Canceled,
                    error.OutOfMemory => {
                        log.err("generateDiagnostics: out of memory updating compilation", .{});
                        if (token) |t| param_server.document_store.notifyProgressEnd(t, .failure);
                        break :proj_diags;
                    },
                    else => break :proj_diags,
                };

                build.has_completed_once = true;

                var error_bundle = comp.getAllErrorsAlloc() catch {
                    log.err("generateDiagnostics: out of memory collecting errors", .{});
                    if (token) |t| param_server.document_store.notifyProgressEnd(t, .failure);
                    break :proj_diags;
                };
                defer error_bundle.deinit(param_server.document_store.allocator);

                param_server.diagnostics_collection.clearDiagnosticsTagForHandle(.parse, param_handle.uri);
                param_server.diagnostics_collection.clearDiagnosticsTagForHandle(.cimport, param_handle.uri);

                build.state.?.diag_rev_id += 1;

                param_server.diagnostics_collection.pushErrorBundle(
                    build.state.?.diag_tag,
                    build.state.?.diag_rev_id,
                    project_root_path,
                    error_bundle,
                ) catch {
                    log.err("generateDiagnostics: out of memory pushing error bundle", .{});
                    if (token) |t| param_server.document_store.notifyProgressEnd(t, .failure);
                    break :proj_diags;
                };
                param_server.diagnostics_collection.collectNotVisibleErrMessages(
                    &param_server.document_store,
                    build.state.?.diag_tag,
                    build.state.?.diag_rev_id,
                    project_root_path,
                    error_bundle,
                ) catch {
                    log.err("generateDiagnostics: out of memory collecting not-visible error messages", .{});
                    if (token) |t| param_server.document_store.notifyProgressEnd(t, .failure);
                    break :proj_diags;
                };
                diagnostics_gen.generateOptionalDiagnostics(param_server, param_handle) catch |err| switch (err) {
                    error.Canceled => return error.Canceled,
                    error.OutOfMemory => {
                        log.err("generateDiagnostics: out of memory generating optional diagnostics", .{});
                        if (token) |t| param_server.document_store.notifyProgressEnd(t, .failure);
                        return;
                    },
                };
                if (token) |t| param_server.document_store.notifyProgressEnd(t, .success);
                return;
            }

            diagnostics_gen.generateDiagnostics(param_server, param_handle) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.OutOfMemory => {
                    log.err("generateDiagnostics: out of memory generating diagnostics", .{});
                    return;
                },
            };
        }
    }.do;
    server.wait_group.async(server.io, do, .{ server, handle });
}

pub fn createDocumentStoreConfig(config_manager: *const settings_handler.Manager) DocumentStore.Settings {
    return .{
        .self_file_path = config_manager.self_file_path,
        .zig_exe_path = config_manager.config.zig_exe_path,
        .zig_lib_dir = config_manager.zig_lib_dir,
        .builtin_path = config_manager.config.builtin_path,
        .bss_check = config_manager.bss_check,
        .environ_map = config_manager.environ_map,
        .global_cache_dir = config_manager.global_cache_dir,
        .wasi_preopens = config_manager.wasi_preopens,
        .disable_notifications = config_manager.config.disable_notifications,
        .disable_compilations = config_manager.config.disable_compilations,
        .disable_aira = config_manager.config.disable_aira,
    };
}

const SupportedRequests = union(enum) {
    initialize: types.InitializeParams,
    shutdown,
    @"textDocument/willSaveWaitUntil": types.TextDocument.WillSaveParams,
    @"textDocument/semanticTokens/full": types.semantic_tokens.Params,
    @"textDocument/semanticTokens/range": types.semantic_tokens.Params.Range,
    @"textDocument/inlayHint": types.InlayHint.Params,
    @"textDocument/completion": types.completion.Params,
    @"textDocument/signatureHelp": types.SignatureHelp.Params,
    @"textDocument/definition": types.Definition.Params,
    @"textDocument/typeDefinition": types.type_definition.Params,
    @"textDocument/implementation": types.implementation.Params,
    @"textDocument/declaration": types.declaration.Params,
    @"textDocument/hover": types.Hover.Params,
    @"textDocument/documentSymbol": types.DocumentSymbol.Params,
    @"textDocument/formatting": types.document_formatting.Params,
    @"textDocument/rename": types.rename.Params,
    @"textDocument/prepareRename": types.prepare_rename.Params,
    @"textDocument/references": types.reference.Params,
    @"textDocument/documentHighlight": types.DocumentHighlight.Params,
    @"textDocument/codeAction": types.CodeAction.Params,
    @"textDocument/foldingRange": types.FoldingRange.Params,
    @"textDocument/selectionRange": types.SelectionRange.Params,
    other: lsp.MethodWithParams,
};

const SupportedNotifications = union(enum) {
    initialized: types.InitializedParams,
    exit,
    @"textDocument/didOpen": types.TextDocument.DidOpenParams,
    @"textDocument/didChange": types.TextDocument.DidChangeParams,
    @"textDocument/didSave": types.TextDocument.DidSaveParams,
    @"textDocument/didClose": types.TextDocument.DidCloseParams,
    @"workspace/didChangeWatchedFiles": types.workspace.did_change_watched_files.Params,
    @"workspace/didChangeWorkspaceFolders": types.workspace.folders.DidChangeParams,
    @"workspace/didChangeConfiguration": types.workspace.configuration.did_change.Params,
    other: lsp.MethodWithParams,
};

const Message = lsp.Message(SupportedRequests, SupportedNotifications, .{});

fn isBlockingMessage(msg: Message) bool {
    switch (msg) {
        .request => |request| switch (request.params) {
            .initialize,
            .shutdown,
            => return true,
            .@"textDocument/willSaveWaitUntil",
            .@"textDocument/semanticTokens/full",
            .@"textDocument/semanticTokens/range",
            .@"textDocument/inlayHint",
            .@"textDocument/completion",
            .@"textDocument/signatureHelp",
            .@"textDocument/definition",
            .@"textDocument/typeDefinition",
            .@"textDocument/implementation",
            .@"textDocument/declaration",
            .@"textDocument/hover",
            .@"textDocument/documentSymbol",
            .@"textDocument/formatting",
            .@"textDocument/rename",
            .@"textDocument/prepareRename",
            .@"textDocument/references",
            .@"textDocument/documentHighlight",
            .@"textDocument/codeAction",
            .@"textDocument/foldingRange",
            .@"textDocument/selectionRange",
            => return false,
            .other => return false,
        },
        .notification => |notification| switch (notification.params) {
            .initialized,
            .exit,
            .@"textDocument/didOpen",
            .@"textDocument/didChange",
            .@"textDocument/didSave",
            .@"textDocument/didClose",
            .@"workspace/didChangeWatchedFiles",
            .@"workspace/didChangeWorkspaceFolders",
            .@"workspace/didChangeConfiguration",
            => return true,
            .other => return false,
        },
        .response => |response| return (response.id != null and response.id.? == .string and
            std.mem.eql(u8, response.id.?.string, request_ids.configuration)),
    }
}

pub const CreateOptions = struct {
    /// An implementation that doesn't support `concurrent` is permitted but will not be able to provide some features like build on save.
    io: std.Io,
    /// Must be thread-safe unless the ZLS module is in single_threaded mode or the Io implementation has no parallelism.
    allocator: std.mem.Allocator,
    /// Must be set when running `loop`. Controls how the server will send and receive messages.
    transport: ?*lsp.Transport,
    config_manager: *settings_handler.Manager,
};

pub fn create(options: CreateOptions) std.mem.Allocator.Error!*Server {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    const io = options.io;
    const allocator = options.allocator;

    const server = try allocator.create(Server);
    errdefer allocator.destroy(server);

    server.* = .{
        .io = io,
        .allocator = allocator,
        .config_manager = options.config_manager,
        .document_store = .{
            .io = io,
            .allocator = allocator,
            .config = undefined, // set below
            .workspaces = &server.workspaces,
            .diagnostics_collection = &server.diagnostics_collection,
        },
        .diagnostics_collection = .{ .io = io, .allocator = allocator },
    };
    server.document_store.config = createDocumentStoreConfig(server.config_manager);

    server.ip = try InternPool.init(io, allocator);
    errdefer server.ip.deinit(allocator);

    if (options.transport) |transport| {
        server.setTransport(transport);
    }

    return server;
}

pub fn destroy(server: *Server) void {
    server.wait_group.cancel(server.io);
    server.document_store.deinit();
    server.ip.deinit(server.allocator);
    for (server.workspaces.items) |*workspace| workspace.deinit(server.allocator);
    server.workspaces.deinit(server.allocator);
    server.diagnostics_collection.deinit();
    server.client_capabilities.deinit(server.allocator);
    for (server.pending_show_messages.items) |params| server.allocator.free(params.message);
    server.pending_show_messages.deinit(server.allocator);
    server.allocator.destroy(server);
}

pub fn setTransport(server: *Server, transport: *lsp.Transport) void {
    server.transport = transport;
    server.diagnostics_collection.transport = transport;
    server.document_store.transport = transport;
}

pub fn keepRunning(server: Server) bool {
    switch (server.status) {
        .exiting_success, .exiting_failure => return false,
        else => return true,
    }
}

pub const LoopError = std.mem.Allocator.Error ||
    std.Io.Cancelable ||
    std.Io.File.Reader.Error ||
    lsp.BaseProtocolHeader.ParseError ||
    error{ EndOfStream, ParseError };

/// The main loop of ZLS
pub fn loop(server: *Server) LoopError!void {
    std.debug.assert(server.transport != null);
    defer server.wait_group.cancel(server.io);
    while (server.keepRunning()) {
        const json_message = try server.transport.?.readJsonMessage(server.io, server.allocator);
        defer server.allocator.free(json_message);

        var arena_allocator: std.heap.ArenaAllocator = .init(server.allocator);
        errdefer arena_allocator.deinit();

        const message = message: {
            const tracy_zone = tracy.traceNamed(@src(), "Message.parse");
            defer tracy_zone.end();
            break :message Message.parseFromSliceLeaky(
                arena_allocator.allocator(),
                json_message,
                .{ .ignore_unknown_fields = true, .max_value_len = null, .allocate = .alloc_always },
            ) catch return error.ParseError;
        };

        if (isBlockingMessage(message)) {
            if (message == .notification and
                message.notification.params == .@"textDocument/didChange")
            {
                if (server.document_store.getHandle(message.notification.params.@"textDocument/didChange".textDocument.uri)) |handle| {
                    handle.setChangePending(true);
                }
            }
            try server.document_store.tailor_run_group.await(server.io);
            try server.wait_group.await(server.io);
            server.wait_group = .init;
            try server.processMessageReportError(arena_allocator.state, message);
        } else {
            server.wait_group.async(server.io, processMessageReportError, .{ server, arena_allocator.state, message });
        }
    }
}

pub fn sendRequestSync(server: *Server, arena: std.mem.Allocator, comptime method: []const u8, params: lsp.ParamsType(method)) Error!lsp.ResultType(method) {
    comptime std.debug.assert(lsp.isRequestMethod(method));
    const tracy_zone = tracy.traceNamed(@src(), "sendRequestSync(" ++ method ++ ")");
    defer tracy_zone.end();
    tracy_zone.setName(method);

    const Params = std.meta.Tag(SupportedRequests);
    if (!@hasField(Params, method)) return null;

    return switch (@field(Params, method)) {
        .initialize => try lifecycle.initializeHandler(server, arena, params),
        .shutdown => try lifecycle.shutdownHandler(server, arena, params),
        .@"textDocument/willSaveWaitUntil" => try documents.willSaveWaitUntilHandler(server, arena, params),
        .@"textDocument/semanticTokens/full" => try handlers.semanticTokensFullHandler(server, arena, params),
        .@"textDocument/semanticTokens/range" => try handlers.semanticTokensRangeHandler(server, arena, params),
        .@"textDocument/inlayHint" => try handlers.inlayHintHandler(server, arena, params),
        .@"textDocument/completion" => try handlers.completionHandler(server, arena, params),
        .@"textDocument/signatureHelp" => try handlers.signatureHelpHandler(server, arena, params),
        .@"textDocument/definition" => try handlers.gotoDefinitionHandler(server, arena, params),
        .@"textDocument/typeDefinition" => try handlers.gotoTypeDefinitionHandler(server, arena, params),
        .@"textDocument/implementation" => try handlers.gotoImplementationHandler(server, arena, params),
        .@"textDocument/declaration" => try handlers.gotoDeclarationHandler(server, arena, params),
        .@"textDocument/hover" => try handlers.hoverHandler(server, arena, params),
        .@"textDocument/documentSymbol" => try handlers.documentSymbolsHandler(server, arena, params),
        .@"textDocument/formatting" => try handlers.formattingHandler(server, arena, params),
        .@"textDocument/rename" => try handlers.renameHandler(server, arena, params),
        .@"textDocument/prepareRename" => handlers.prepareRenameHandler(server, params),
        .@"textDocument/references" => try handlers.referencesHandler(server, arena, params),
        .@"textDocument/documentHighlight" => try handlers.documentHighlightHandler(server, arena, params),
        .@"textDocument/codeAction" => try handlers.codeActionHandler(server, arena, params),
        .@"textDocument/foldingRange" => try handlers.foldingRangeHandler(server, arena, params),
        .@"textDocument/selectionRange" => try handlers.selectionRangeHandler(server, arena, params),
        .other => return null,
    };
}

pub fn sendNotificationSync(server: *Server, arena: std.mem.Allocator, comptime method: []const u8, params: lsp.ParamsType(method)) Error!void {
    comptime std.debug.assert(lsp.isNotificationMethod(method));
    const tracy_zone = tracy.traceNamed(@src(), "sendNotificationSync(" ++ method ++ ")");
    defer tracy_zone.end();
    tracy_zone.setName(method);

    const Params = std.meta.Tag(SupportedNotifications);
    if (!@hasField(Params, method)) return;

    return switch (@field(Params, method)) {
        .initialized => try lifecycle.initializedHandler(server, arena, params),
        .exit => try lifecycle.exitHandler(server, arena, params),
        .@"textDocument/didOpen" => try documents.openDocumentHandler(server, arena, params),
        .@"textDocument/didChange" => try documents.changeDocumentHandler(server, arena, params),
        .@"textDocument/didSave" => try documents.saveDocumentHandler(server, arena, params),
        .@"textDocument/didClose" => try documents.closeDocumentHandler(server, arena, params),
        .@"workspace/didChangeWatchedFiles" => try lifecycle.didChangeWatchedFilesHandler(server, arena, params),
        .@"workspace/didChangeWorkspaceFolders" => try lifecycle.didChangeWorkspaceFoldersHandler(server, arena, params),
        .@"workspace/didChangeConfiguration" => try lifecycle.didChangeConfigurationHandler(server, arena, params),
        .other => {},
    };
}

fn processMessage(server: *Server, arena: std.mem.Allocator, message: Message) Error!?[]u8 {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    try server.validateMessage(message);

    switch (message) {
        .request => |request| switch (request.params) {
            .other => return try jsonrpc.sendToClientResponse(server, request.id, @as(?void, null)),
            inline else => |params, method| {
                const result = try server.sendRequestSync(arena, @tagName(method), params);
                return try jsonrpc.sendToClientResponse(server, request.id, result);
            },
        },
        .notification => |notification| switch (notification.params) {
            .other => {},
            inline else => |params, method| try server.sendNotificationSync(arena, @tagName(method), params),
        },
        .response => |response| try server.handleResponse(response),
    }
    return null;
}

fn processMessageReportError(server: *Server, arena_state: std.heap.ArenaAllocator.State, message: Message) std.Io.Cancelable!void {
    var arena_allocator = arena_state.promote(server.allocator);
    defer arena_allocator.deinit();

    if (server.processMessage(arena_allocator.allocator(), message)) |json_message| {
        server.allocator.free(json_message orelse return);
    } else |err| {
        if (err == error.Canceled) return error.Canceled;
        log.err("failed to process {f}: {}", .{ fmtMessage(message), err });
        if (@errorReturnTrace()) |trace| {
            std.debug.dumpErrorReturnTrace(trace);
        }

        switch (message) {
            .request => |request| {
                const json_message = jsonrpc.sendToClientResponseError(server, request.id, .{
                    .code = @fromBackingInt(@intCast(switch (err) {
                        error.Canceled => unreachable, // checked above
                        error.OutOfMemory => @backingInt(types.ErrorCodes.InternalError),
                        error.ParseError => @backingInt(types.ErrorCodes.ParseError),
                        error.InvalidRequest => @backingInt(types.ErrorCodes.InvalidRequest),
                        error.MethodNotFound => @backingInt(types.ErrorCodes.MethodNotFound),
                        error.InvalidParams => @backingInt(types.ErrorCodes.InvalidParams),
                        error.InternalError => @backingInt(types.ErrorCodes.InternalError),
                        error.ServerNotInitialized => @backingInt(types.ErrorCodes.ServerNotInitialized),
                        error.RequestFailed => @backingInt(types.LSPErrorCodes.RequestFailed),
                        error.ServerCancelled => @backingInt(types.LSPErrorCodes.ServerCancelled),
                        error.ContentModified => @backingInt(types.LSPErrorCodes.ContentModified),
                        error.RequestCancelled => @backingInt(types.LSPErrorCodes.RequestCancelled),
                    })),
                    .message = @errorName(err),
                }) catch |send_err| switch (send_err) {
                    error.Canceled => return error.Canceled,
                    else => return,
                };
                server.allocator.free(json_message);
            },
            .notification, .response => return,
        }
    }
}

fn validateMessage(server: *const Server, message: Message) Error!void {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    const method = switch (message) {
        .request => |request| switch (request.params) {
            .other => |info| info.method,
            else => @tagName(request.params),
        },
        .notification => |notification| switch (notification.params) {
            .other => |info| info.method,
            else => @tagName(notification.params),
        },
        .response => return, // validation happens in `handleResponse`
    };

    // https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/#dollarRequests
    if (message == .request and std.mem.startsWith(u8, method, "$/")) return error.MethodNotFound;
    if (message == .notification and std.mem.startsWith(u8, method, "$/")) return;

    switch (server.status) {
        .uninitialized => blk: {
            if (std.mem.eql(u8, method, "initialize")) break :blk;
            if (std.mem.eql(u8, method, "exit")) break :blk;

            return error.ServerNotInitialized; // server received a request before being initialized!
        },
        .initializing => blk: {
            if (std.mem.eql(u8, method, "initialized")) break :blk;
            if (std.mem.eql(u8, method, "$/progress")) break :blk;

            return error.InvalidRequest; // server received a request during initialization!
        },
        .initialized => {},
        .shutdown => blk: {
            if (std.mem.eql(u8, method, "exit")) break :blk;

            return error.InvalidRequest; // server received a request after shutdown!
        },
        .exiting_success,
        .exiting_failure,
        => unreachable,
    }
}

// If a response needs to be handled in a blocking manner see the condition in isBlockingMessage
fn handleResponse(server: *Server, response: lsp.JsonRPCMessage.Response) Error!void {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    if (response.id == null) {
        log.warn("received response from client without id!", .{});
        return;
    }

    const id: []const u8 = switch (response.id.?) {
        .string => |id| id,
        .number => |id| {
            log.warn("received response from client with numeric id '{d}' that has no handler!", .{id});
            return;
        },
    };

    const result = switch (response.result_or_error) {
        .result => |result| result,
        .@"error" => |err| {
            log.err("Error response for '{s}': {}, {s}", .{ id, err.code, err.message });
            if (std.mem.eql(u8, id, request_ids.configuration)) {
                try settings_handler.resolveConfiguration(server);
            }
            return;
        },
    };

    if (std.mem.eql(u8, id, request_ids.configuration)) {
        try lifecycle.handleConfiguration(server, result orelse .null);
    } else if (std.mem.eql(u8, id, request_ids.semantic_tokens_refresh) or
        std.mem.eql(u8, id, request_ids.inlay_hints_refresh) or
        std.mem.eql(u8, id, request_ids.apply_edit) or
        std.mem.startsWith(u8, id, request_ids.progress_prefix) or
        std.mem.startsWith(u8, id, request_ids.register_prefix))
    {
        // Responses we deliberately ignore; the request itself already did its job.
    } else {
        log.warn("received response from client with string id '{s}' that has no handler!", .{id});
    }
}

fn formatMessage(message: Message, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    switch (message) {
        .request => |request| try writer.print("request-{f}-{t}", .{ std.json.fmt(request.id, .{}), request.params }),
        .notification => |notification| try writer.print("notification-{t}", .{notification.params}),
        .response => |response| try writer.print("response-{f}", .{std.json.fmt(response.id, .{})}),
    }
}

fn fmtMessage(message: Message) std.fmt.Alt(Message, formatMessage) {
    return .{ .data = message };
}
