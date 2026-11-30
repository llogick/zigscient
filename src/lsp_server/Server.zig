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
const uri_util = lsp_server.uri_util;
const InternPool = lsp_server.analyser.InternPool;
const DiagnosticsCollection = lsp_server.DiagnosticsCollection;
const build_runner_shared = @import("build_runner/shared.zig");
const request_ids = @import("request_ids.zig");
const handlers = @import("handlers.zig");
const jsonrpc = @import("transport.zig");

const code_actions = lsp_server.code_actions;
const diagnostics_gen = lsp_server.diagnostics;

const BuildOnSaveSupport = build_runner_shared.BuildOnSaveSupport;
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
fn autofix(server: *Server, arena: std.mem.Allocator, handle: *DocumentStore.Handle) error{ Canceled, OutOfMemory }!std.ArrayList(types.TextEdit) {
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

fn initializeHandler(server: *Server, arena: std.mem.Allocator, request: types.InitializeParams) Error!types.InitializeResult {
    const old_cancel_protect = server.io.swapCancelProtection(.blocked);
    defer _ = server.io.swapCancelProtection(old_cancel_protect);

    const parsed = try capabilities.parse(server.allocator, request, server.offset_encoding);
    server.client_capabilities = parsed.client;
    server.offset_encoding = parsed.offset_encoding;
    server.diagnostics_collection.offset_encoding = parsed.offset_encoding;
    if (parsed.work_done_progress) |work_done_progress| {
        server.document_store.lsp_capabilities.supports_work_done_progress = work_done_progress;
    }
    server.document_store.lsp_capabilities.supports_semantic_tokens_refresh = parsed.semantic_tokens_refresh;
    server.document_store.lsp_capabilities.supports_inlay_hints_refresh = parsed.inlay_hints_refresh;

    if (request.workspaceFolders) |workspace_folders| {
        for (workspace_folders) |folder| {
            try server.addWorkspace(folder.uri);
        }
    }

    server.status = .initializing;

    {
        for (server.pending_show_messages.items) |params| {
            if (jsonrpc.sendToClientNotification(server, "window/showMessage", params)) |json_message| {
                server.allocator.free(json_message);
            } else |err| {
                log.warn("failed to show message: {}", .{err});
            }
        }
        for (server.pending_show_messages.items) |params| server.allocator.free(params.message);
        server.pending_show_messages.clearAndFree(server.allocator);
    }

    if (request.initializationOptions) |initialization_options| {
        if (std.json.parseFromValueLeaky(settings_handler.UnresolvedConfig, arena, initialization_options, .{
            .ignore_unknown_fields = true,
        })) |*new_cfg| {
            try server.config_manager.setConfiguration(.lsp_initialization, new_cfg);
            if (server.client_capabilities.supports_configuration) {
                // Do not resolve configuration until we received `workspace/configuration`.
            } else {
                try settings_handler.resolveConfiguration(server);
            }
        } else |err| {
            log.err("failed to read initialization_options: {}", .{err});
        }
    }

    return capabilities.initializeResult(server.offset_encoding, parsed.support_full_semantic_tokens);
}

fn initializedHandler(server: *Server, arena: std.mem.Allocator, notification: types.InitializedParams) Error!void {
    _ = notification;

    if (server.status != .initializing) {
        log.warn("received a initialized notification but the server has not send a initialize request!", .{});
    }

    server.status = .initialized;

    if (server.client_capabilities.supports_configuration and
        server.client_capabilities.supports_workspace_did_change_configuration_dynamic_registration)
    {
        try server.registerCapability("workspace/didChangeConfiguration", null);
    }

    if (server.client_capabilities.supports_workspace_did_change_watched_files) {
        // `{ "watchers": [ { "globPattern": "**/*.{zig,zon}" } ] }`
        var watcher: std.json.ObjectMap = .empty;
        try watcher.putNoClobber(arena, "globPattern", .{ .string = "**/*.{zig,zon}" });
        var watchers_arr: std.json.Array = try .initCapacity(arena, 1);
        watchers_arr.appendAssumeCapacity(.{ .object = watcher });
        var fs_watcher_obj: std.json.ObjectMap = .empty;
        try fs_watcher_obj.putNoClobber(arena, "watchers", .{ .array = watchers_arr });
        const json_val: std.json.Value = .{ .object = fs_watcher_obj };

        try server.registerCapability("workspace/didChangeWatchedFiles", json_val);
    }

    if (server.client_capabilities.supports_configuration) {
        // We defer calling `server.resolveConfiguration()` until after workspace configuration has been received.
        try server.requestConfiguration();
    } else {
        // The client does not support the `workspace/configuration` (pull model) request
        // and it is unknown whether the client will use the
        // `workspace/didChangeConfiguration` (push model) notification instead.
        // In case they don't, we resolve configuration early and re-resolve if push model is used.
        try settings_handler.resolveConfiguration(server);
    }
}

fn shutdownHandler(server: *Server, _: std.mem.Allocator, _: void) Error!?void {
    defer server.status = .shutdown;
    if (server.status != .initialized) return error.InvalidRequest; // received a shutdown request but the server is not initialized!
}

fn exitHandler(server: *Server, _: std.mem.Allocator, _: void) Error!void {
    server.status = switch (server.status) {
        .initialized => .exiting_failure,
        .shutdown => .exiting_success,
        else => unreachable,
    };
}

fn registerCapability(server: *Server, method: []const u8, registersOptions: ?types.LSPAny) Error!void {
    const id = try std.fmt.allocPrint(server.allocator, request_ids.register_format, .{method});
    defer server.allocator.free(id);

    log.debug("Dynamically registering method '{s}'", .{method});

    const json_message = try jsonrpc.sendToClientRequest(
        server,
        .{ .string = id },
        "client/registerCapability",
        types.Registration.Params{ .registrations = &.{
            .{
                .id = id,
                .method = method,
                .registerOptions = registersOptions,
            },
        } },
    );
    server.allocator.free(json_message);
}

/// Request configuration options with the `workspace/configuration` request.
fn requestConfiguration(server: *Server) Error!void {
    const configuration_items: [1]types.workspace.configuration.Item = .{
        .{
            .section = "zls",
            .scopeUri = if (server.workspaces.items.len == 1) server.workspaces.items[0].uri else null,
        },
    };

    const json_message = try jsonrpc.sendToClientRequest(
        server,
        .{ .string = request_ids.configuration },
        "workspace/configuration",
        types.workspace.configuration.Params{
            .items = &configuration_items,
        },
    );
    server.allocator.free(json_message);
}

/// Handle the response of the `workspace/configuration` request.
fn handleConfiguration(server: *Server, json: std.json.Value) error{ Canceled, OutOfMemory }!void {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    const result: std.json.Value = switch (json) {
        .array => |arr| blk: {
            if (arr.items.len != 1) {
                log.err("Response to 'workspace/configuration' expects an array of size 1 but received {d}", .{arr.items.len});
                break :blk null;
            }
            break :blk switch (arr.items[0]) {
                .object => arr.items[0],
                .null => null,
                else => {
                    log.err("Response to 'workspace/configuration' expects an array of objects but got an array of {t}.", .{json});
                    break :blk null;
                },
            };
        },
        else => blk: {
            log.err("Response to 'workspace/configuration' expects an array but received {t}", .{json});
            break :blk null;
        },
    } orelse {
        try settings_handler.resolveConfiguration(server);
        return;
    };

    var arena_allocator: std.heap.ArenaAllocator = .init(server.allocator);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();

    var new_config = std.json.parseFromValueLeaky(
        settings_handler.UnresolvedConfig,
        arena,
        result,
        .{ .ignore_unknown_fields = true },
    ) catch |err| {
        log.err("Failed to parse response from 'workspace/configuration': {}", .{err});
        try settings_handler.resolveConfiguration(server);
        return;
    };

    const maybe_root_dir: ?[]const u8 = dir: {
        if (server.workspaces.items.len != 1) break :dir null;
        break :dir uri_util.toFsPath(arena, server.workspaces.items[0].uri) catch |err| {
            log.err("failed to parse root uri for workspace {s}: {}", .{
                server.workspaces.items[0].uri, err,
            });
            break :dir null;
        };
    };

    inline for (settings_handler.file_system_config_options) |file_config| {
        const field: *?[]const u8 = &@field(new_config, file_config.name);
        if (field.*) |maybe_relative| resolve: {
            if (maybe_relative.len == 0) break :resolve;
            if (std.fs.path.isAbsolute(maybe_relative)) break :resolve;

            const root_dir = maybe_root_dir orelse {
                log.err("relative path only supported for {s} with exactly one workspace", .{file_config.name});
                break;
            };

            const absolute = try std.fs.path.resolve(arena, &.{
                root_dir, maybe_relative,
            });

            field.* = absolute;
        }
    }

    try server.config_manager.setConfiguration(.lsp_configuration, &new_config);
    try settings_handler.resolveConfiguration(server);
}

fn addWorkspace(
    server: *Server,
    uri: types.URI,
) error{ OutOfMemory, Canceled }!void {
    try server.workspaces.ensureUnusedCapacity(server.allocator, 1);
    server.workspaces.appendAssumeCapacity(try Workspace.init(
        server,
        uri,
    ));

    log.info("Added Workspace: {q}", .{uri});

    // if (BuildOnSaveSupport.isSupportedComptime() and
    //     // Don't initialize build on save until initialization finished.
    //     // If the client supports the `workspace/configuration` request, wait
    //     // until we have received workspace configuration from the server.
    //     (server.status == .initialized and !server.client_capabilities.supports_configuration))
    // {
    //     try server.workspaces.items[server.workspaces.items.len - 1].refreshBuildOnSave(.{
    //         .server = server,
    //         .restart = false,
    //     });
    // }
}

fn removeWorkspace(server: *Server, uri: types.URI) void {
    for (server.workspaces.items, 0..) |workspace, i| {
        if (std.mem.eql(u8, workspace.uri, uri)) {
            var removed_workspace = server.workspaces.swapRemove(i);
            removed_workspace.deinit(server.allocator);
            log.info("Removed Workspace: {q}", .{uri});
            break;
        }
    } else {
        log.warn("Failed to remove Workspace: {q}: Not Found", .{uri});
    }
}

fn didChangeWatchedFilesHandler(server: *Server, arena: std.mem.Allocator, notification: types.workspace.did_change_watched_files.Params) Error!void {
    var num_files_updated: usize = 0;
    for (notification.changes) |change| {
        const file_path = uri_util.toFsPath(arena, change.uri) catch |err| switch (err) {
            error.UnsupportedScheme => continue,
            else => {
                log.err("failed to parse URI '{s}': {}", .{ change.uri, err });
                continue;
            },
        };
        const file_extension = std.fs.path.extension(file_path);
        if (!std.mem.eql(u8, file_extension, ".zig") and !std.mem.eql(u8, file_extension, ".zon")) continue;

        switch (change.type) {
            .Created, .Changed, .Deleted => |kind| {
                if (try server.document_store.refreshDocumentFromFileSystem(change.uri, kind == .Deleted)) {
                    num_files_updated += 1;
                    log.debug("FileWatch: {t} : '{s}' .", .{ kind, change.uri });
                }
            },
            else => {},
        }
    }
    if (num_files_updated != 0) {
        log.debug("FileWatch: Updated {d} document(s).", .{num_files_updated});
    }
}

fn didChangeWorkspaceFoldersHandler(server: *Server, arena: std.mem.Allocator, notification: types.workspace.folders.DidChangeParams) Error!void {
    _ = arena;

    const old_cancel_protect = server.io.swapCancelProtection(.blocked);
    defer _ = server.io.swapCancelProtection(old_cancel_protect);

    for (notification.event.added) |folder| {
        try server.addWorkspace(folder.uri);
    }

    for (notification.event.removed) |folder| {
        server.removeWorkspace(folder.uri);
    }
}

fn didChangeConfigurationHandler(server: *Server, arena: std.mem.Allocator, notification: types.workspace.configuration.did_change.Params) Error!void {
    const settings = switch (notification.settings) {
        .null => {
            if (server.client_capabilities.supports_configuration and
                server.client_capabilities.supports_workspace_did_change_configuration_dynamic_registration)
            {
                // The client has informed us that the configuration options have
                // changed. The will request them with `workspace/configuration`.
                try server.requestConfiguration();
            }
            return;
        },
        .object => |object| blk: {
            if (server.client_capabilities.supports_configuration and
                server.client_capabilities.supports_workspace_did_change_configuration_dynamic_registration)
            {
                log.debug("Ignoring 'workspace/didChangeConfiguration' notification in favor of 'workspace/configuration'", .{});
                try server.requestConfiguration();
                return;
            }
            break :blk object.get("zls") orelse notification.settings;
        },
        else => notification.settings, // We will definitely fail to parse this
    };

    const new_config = std.json.parseFromValueLeaky(
        settings_handler.UnresolvedConfig,
        arena,
        settings,
        .{ .ignore_unknown_fields = true },
    ) catch |err| {
        log.err("failed to parse 'workspace/didChangeConfiguration' response: {}", .{err});
        return error.ParseError;
    };

    try server.config_manager.setConfiguration(.lsp_configuration, &new_config);
    try settings_handler.resolveConfiguration(server);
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

fn openDocumentHandler(server: *Server, _: std.mem.Allocator, notification: types.TextDocument.DidOpenParams) Error!void {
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

fn changeDocumentHandler(server: *Server, _: std.mem.Allocator, notification: types.TextDocument.DidChangeParams) Error!void {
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
    jsonrpc.showMessage(
        server,
        .Error,
        "Zigscient lost sync with the editor buffer and must restart. If the language server does not restart automatically, reload the window.",
        .{},
    );
    std.process.exit(1);
}

fn saveDocumentHandler(server: *Server, arena: std.mem.Allocator, notification: types.TextDocument.DidSaveParams) Error!void {
    const uri = notification.textDocument.uri;

    if (DocumentStore.supports_build_system) {
        if (DocumentStore.isBuildFile(uri)) {
            server.document_store.invalidateBuildFile(uri);
        } else if (DocumentStore.isBuildZonFile(uri)) {
            if (server.document_store.getBuildFile(uri[0 .. uri.len - 4])) |bf| server.document_store.invalidateBuildFile(bf.flat_uri);
        }
    }

    if (server.autofixWorkaround() == .on_save) {
        const handle = server.document_store.getHandle(uri) orelse return;
        var text_edits = try server.autofix(arena, handle);

        var workspace_edit: types.WorkspaceEdit = .{ .changes = .{} };
        try workspace_edit.changes.?.map.putNoClobber(arena, uri, try text_edits.toOwnedSlice(arena));

        const json_message = try jsonrpc.sendToClientRequest(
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
        for (server.workspaces.items) |*workspace| {
            workspace.sendManualWatchUpdate();
        }
    }
}

fn closeDocumentHandler(server: *Server, _: std.mem.Allocator, notification: types.TextDocument.DidCloseParams) error{Canceled}!void {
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

fn willSaveWaitUntilHandler(server: *Server, arena: std.mem.Allocator, request: types.TextDocument.WillSaveParams) Error!?[]types.TextEdit {
    if (server.autofixWorkaround() != .will_save_wait_until) return null;

    switch (request.reason) {
        .Manual => {},
        .AfterDelay,
        .FocusOut,
        => return null,
        _ => return null,
    }

    const handle = server.document_store.getHandle(request.textDocument.uri) orelse return null;

    var text_edits = try server.autofix(arena, handle);

    return try text_edits.toOwnedSlice(arena);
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
        .initialize => try server.initializeHandler(arena, params),
        .shutdown => try server.shutdownHandler(arena, params),
        .@"textDocument/willSaveWaitUntil" => try server.willSaveWaitUntilHandler(arena, params),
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
        .initialized => try server.initializedHandler(arena, params),
        .exit => try server.exitHandler(arena, params),
        .@"textDocument/didOpen" => try server.openDocumentHandler(arena, params),
        .@"textDocument/didChange" => try server.changeDocumentHandler(arena, params),
        .@"textDocument/didSave" => try server.saveDocumentHandler(arena, params),
        .@"textDocument/didClose" => try server.closeDocumentHandler(arena, params),
        .@"workspace/didChangeWatchedFiles" => try server.didChangeWatchedFilesHandler(arena, params),
        .@"workspace/didChangeWorkspaceFolders" => try server.didChangeWorkspaceFoldersHandler(arena, params),
        .@"workspace/didChangeConfiguration" => try server.didChangeConfigurationHandler(arena, params),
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
        try server.handleConfiguration(result orelse .null);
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
