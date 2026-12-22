//! Server lifecycle (`initialize`, `initialized`, `shutdown`, `exit`),
//! dynamic capability registration, configuration, and workspace management.

const std = @import("std");

const ls_kit = @import("ls-kit");
const types = ls_kit.lsp.types;
const Server = @import("Server.zig");
const Error = Server.Error;
const capabilities = @import("capabilities.zig");
const settings = ls_kit.settings;
const request_ids = @import("../util/request_ids.zig");
const logkv = @import("../util/logkv.zig");
const transport = @import("transport.zig");
const uri_util = ls_kit.uri_util;
const tracy = @import("tracy");
const BuildOnSaveSupport = @import("../build_system_support/protocol.zig").BuildOnSaveSupport;
const DocumentStore = @import("../documents/DocumentStore.zig");

const initialize_log = std.log.scoped(.ls_initialize);
const configuration_log = std.log.scoped(.ls_configuration);
const workspace_log = std.log.scoped(.ls_workspace);
const filewatch_log = std.log.scoped(.ls_filewatch);

pub fn initializeHandler(server: *Server, arena: std.mem.Allocator, request: types.InitializeParams) Error!types.InitializeResult {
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
        // Registration is alloc-only: no filesystem I/O, build loads, or
        // walks happen until `initialized` arrives. `initialize` is the
        // only rollback point, so a failed folder registration undoes the
        // partial registrations made here.
        try server.workspaces.ensureUnusedCapacity(server.allocator, workspace_folders.len);
        var registered: usize = 0;
        errdefer {
            while (registered > 0) {
                registered -= 1;
                server.workspaces.removeLast(server.allocator);
            }
        }
        for (workspace_folders) |folder| {
            const is_new = server.workspaces.find(folder.uri) == null;
            _ = try server.workspaces.registerAssumeCapacity(server.allocator, folder.uri);
            if (is_new) registered += 1;
        }
    }

    server.status = .initializing;

    {
        for (server.pending_show_messages.items) |params| {
            if (transport.sendToClientNotification(server, "window/showMessage", params)) |json_message| {
                server.allocator.free(json_message);
            } else |err| {
                initialize_log.warn("failed to show message: {}", .{err});
            }
        }
        for (server.pending_show_messages.items) |params| server.allocator.free(params.message);
        server.pending_show_messages.clearAndFree(server.allocator);
    }

    if (request.initializationOptions) |initialization_options| {
        if (std.json.parseFromValueLeaky(settings.UnresolvedSettings, arena, initialization_options, .{
            .ignore_unknown_fields = true,
        })) |*new_settings| {
            try server.settings_manager.setSettings(.lsp_initialization, new_settings);
            if (server.client_capabilities.supports_configuration) {
                // Do not resolve settings until we received `workspace/configuration`.
            } else {
                try settings.resolveSettings(server);
            }
        } else |err| {
            initialize_log.err("failed to read initialization_options: {}", .{err});
        }
    }

    return capabilities.initializeResult(server.offset_encoding, parsed.support_full_semantic_tokens);
}

pub fn initializedHandler(server: *Server, arena: std.mem.Allocator, notification: types.InitializedParams) Error!void {
    _ = notification;

    if (server.status != .initializing) {
        initialize_log.warn("received an initialized notification but the server has not sent an initialize request", .{});
    }

    server.status = .initialized;
    // Publish `initialized_observed` from the handler's exit `defer`,
    // installed immediately after the status transition: the store runs after
    // the registration/configuration requests below, on both success and error.
    // Publishing at the top would let the reader lane answer a `shutdown`
    // before `initialized`'s output is written; publishing only on the success
    // path would leave the lane's fast path off after a registration or
    // configuration OOM.
    defer server.publishInitializedObserved();

    // Activation happens here rather than in `initialize` so that
    // initialization stays free of filesystem I/O and walk starts. One
    // workspace failing must not keep the others from activating: log each
    // failure with its URI, keep going, and return the first error after
    // the loop.
    var first_error: ?Error = null;
    for (server.workspaces.values()) |workspace| {
        workspace.activate(server) catch |err| {
            workspace_log.warn("failed to activate workspace {s}: {}", .{ workspace.uri, err });
            if (first_error == null) first_error = err;
        };
    }
    if (first_error) |err| return err;

    if (server.client_capabilities.supports_configuration and
        server.client_capabilities.supports_workspace_did_change_configuration_dynamic_registration)
    {
        try registerCapability(server, "workspace/didChangeConfiguration", null);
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

        try registerCapability(server, "workspace/didChangeWatchedFiles", json_val);
    }

    if (server.client_capabilities.supports_configuration) {
        // We defer calling `settings.resolveSettings` until after workspace configuration has been received.
        try requestConfiguration(server, .initialized);
    } else {
        // The client does not support the `workspace/configuration` (pull model) request
        // and it is unknown whether the client will use the
        // `workspace/didChangeConfiguration` (push model) notification instead.
        // In case they don't, we resolve settings early and re-resolve if push model is used.
        try settings.resolveSettings(server);
    }
}

pub fn shutdownHandler(server: *Server, _: std.mem.Allocator, _: void) Error!?void {
    if (server.status != .initialized) return error.InvalidRequest; // received a shutdown request but the server is not initialized!
    server.status = .shutdown;

    // The response to this request is still written (responses are never
    // dropped), but from here on the server stops announcing anything, including
    // the output of tasks that are still in flight. See
    // `Server.clientWritesClosed`; the LSP spec leaves the server free to stay
    // silent after `shutdown` and forbids the client from sending anything but
    // `exit`.
    server.client_writes_closed.store(true, .release);
}

pub fn exitHandler(server: *Server, _: std.mem.Allocator, _: void) Error!void {
    server.status = switch (server.status) {
        // The LSP specification: exit with failure unless `shutdown` was received first.
        // `.uninitialized` is a legal place to receive `exit` (see `validateMessage`).
        .uninitialized, .initialized => .exiting_failure,
        .shutdown => .exiting_success,
        // `.initializing` is rejected by `validateMessage`; the exiting states are terminal.
        else => unreachable,
    };
}

pub fn registerCapability(server: *Server, method: []const u8, registersOptions: ?types.LSPAny) Error!void {
    const id = try server.allocator.print(request_ids.register_format, .{method});
    defer server.allocator.free(id);

    initialize_log.debug("dynamically registering method '{s}'", .{method});

    const json_message = try transport.sendToClientRequest(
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

/// Why a `workspace/configuration` request is being sent. Only used for logging.
pub const ConfigurationRequestReason = enum {
    initialized,
    did_change_configuration,
    /// Re-request triggered by a change that arrived while one was in flight.
    coalesced,
};

/// Request settings with the `workspace/configuration` request.
///
/// At most one request is in flight. A change that arrives while waiting for the
/// response is remembered and answered by exactly one follow-up request, issued
/// from `Server.handleResponse` once the response has been handled. Without this
/// a client that sends one `didChangeConfiguration` per setting produces an
/// unbounded queue of requests, and every one of them re-resolves all settings.
pub fn requestConfiguration(server: *Server, reason: ConfigurationRequestReason) Error!void {
    if (server.config_request_in_flight) {
        if (!server.config_request_pending) {
            server.config_request_pending = true;
            configuration_log.debug("request already in flight, will re-request once it is answered", .{});
        }
        return;
    }

    server.config_request_seq += 1;
    server.config_request_in_flight = true;
    // Any send supersedes a remembered change, so a dropped follow-up cannot
    // leave the flag stuck.
    server.config_request_pending = false;
    logkv.debug(configuration_log, "request_sent", .{ .seq = server.config_request_seq, .reason = reason });

    const configuration_items: [1]types.workspace.configuration.Item = .{
        .{
            .section = "zls",
            .scopeUri = if (server.workspaces.single()) |workspace| workspace.uri else null,
        },
    };

    const json_message = transport.sendToClientRequest(
        server,
        .{ .string = request_ids.configuration },
        "workspace/configuration",
        types.workspace.configuration.Params{
            .items = &configuration_items,
        },
    ) catch |err| {
        // Never leave the server waiting for a request that was not sent.
        server.config_request_in_flight = false;
        return err;
    };
    server.allocator.free(json_message);
}

/// Handle the response of the `workspace/configuration` request.
pub fn handleConfiguration(server: *Server, json: std.json.Value) error{ Canceled, OutOfMemory }!void {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    const result: std.json.Value = switch (json) {
        .array => |arr| blk: {
            if (arr.items.len != 1) {
                configuration_log.err("response to 'workspace/configuration' expects an array of size 1 but received {d}", .{arr.items.len});
                break :blk null;
            }
            break :blk switch (arr.items[0]) {
                .object => arr.items[0],
                .null => null,
                else => {
                    configuration_log.err("response to 'workspace/configuration' expects an array of objects but got an array of {t}", .{json});
                    break :blk null;
                },
            };
        },
        else => blk: {
            configuration_log.err("response to 'workspace/configuration' expects an array but received {t}", .{json});
            break :blk null;
        },
    } orelse {
        try settings.resolveSettings(server);
        return;
    };

    var arena_allocator: std.heap.ArenaAllocator = .init(server.allocator);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();

    var new_settings = std.json.parseFromValueLeaky(
        settings.UnresolvedSettings,
        arena,
        result,
        .{ .ignore_unknown_fields = true },
    ) catch |err| {
        configuration_log.err("failed to parse response from 'workspace/configuration': {}", .{err});
        try settings.resolveSettings(server);
        return;
    };

    const maybe_root_dir: ?[]const u8 = dir: {
        const workspace = server.workspaces.single() orelse break :dir null;
        break :dir uri_util.toFsPath(arena, workspace.uri) catch |err| {
            configuration_log.err("failed to parse root uri for workspace {s}: {}", .{
                workspace.uri, err,
            });
            break :dir null;
        };
    };

    inline for (settings.file_system_settings) |file_setting| {
        const field: *?[]const u8 = &@field(new_settings, file_setting.name);
        if (field.*) |maybe_relative| resolve: {
            if (maybe_relative.len == 0) break :resolve;
            if (std.fs.path.isAbsolute(maybe_relative)) break :resolve;

            const root_dir = maybe_root_dir orelse {
                configuration_log.err("relative path only supported for {s} with exactly one workspace", .{file_setting.name});
                break;
            };

            const absolute = try std.fs.path.resolveAlloc(arena, &.{
                root_dir, maybe_relative,
            });

            field.* = absolute;
        }
    }

    try server.settings_manager.setSettings(.lsp_configuration, &new_settings);
    try settings.resolveSettings(server);
}

pub fn addWorkspace(
    server: *Server,
    uri: types.URI,
) error{ OutOfMemory, Canceled }!void {
    // The store is keyed by URI: a live record for `uri` is already
    // registered, and re-activating it would re-enqueue a duplicate walk
    // and leak the committed build file link.
    if (server.workspaces.find(uri) != null) {
        workspace_log.debug("workspace already registered: {q}", .{uri});
        return;
    }

    // No rollback here: the folder-change caller keeps a record whose
    // activation failed, because the client already changed folder state.
    const workspace = try server.workspaces.register(server.allocator, uri);

    try workspace.activate(server);

    logkv.info(workspace_log, "added", .{ .uri = uri });

    // if (BuildOnSaveSupport.isSupportedComptime() and
    //     // Don't initialize build on save until initialization finished.
    //     // If the client supports the `workspace/configuration` request, wait
    //     // until we have received workspace configuration from the server.
    //     (server.status == .initialized and !server.client_capabilities.supports_configuration))
    // {
    //     try server.workspaces.values()[server.workspaces.len() - 1].refreshBuildOnSave(.{
    //         .server = server,
    //         .restart = false,
    //     });
    // }
}

pub fn removeWorkspace(server: *Server, uri: types.URI) void {
    if (server.workspaces.find(uri)) |workspace| {
        // Cancel before removal: the walk task carries only the ID and a
        // URI copy, so it stays safe across the record's removal, and
        // cancelling first means no walk outlives its workspace.
        server.preopen.cancel(workspace.id);
        _ = server.workspaces.remove(server.allocator, uri);
        logkv.info(workspace_log, "removed", .{ .uri = uri });
    } else {
        workspace_log.warn("failed to remove workspace: {q}: not found", .{uri});
    }
}

pub fn didChangeWatchedFilesHandler(server: *Server, arena: std.mem.Allocator, notification: types.workspace.did_change_watched_files.Params) Error!void {
    var num_files_updated: usize = 0;
    for (notification.changes) |change| {
        const file_path = uri_util.toFsPath(arena, change.uri) catch |err| switch (err) {
            error.UnsupportedScheme => continue,
            else => {
                filewatch_log.err("failed to parse URI '{s}': {}", .{ change.uri, err });
                continue;
            },
        };
        const file_extension = std.fs.path.extension(file_path);
        if (!std.mem.eql(u8, file_extension, ".zig") and !std.mem.eql(u8, file_extension, ".zon")) continue;

        switch (change.type) {
            .Created, .Changed, .Deleted => |kind| {
                // An external change to a build input: tell the client once
                // per staleness episode; the loaded configuration stays in
                // use until a reload. Independent of the text refresh below.
                if (DocumentStore.supports_build_system) server.document_store.noteExternalBuildFileChange(change.uri);
                if (try server.document_store.refreshDocumentFromFileSystem(change.uri, kind == .Deleted)) {
                    num_files_updated += 1;
                    filewatch_log.debug("{t}: '{s}'", .{ kind, change.uri });
                }
            },
            else => {},
        }
    }
    if (num_files_updated != 0) {
        filewatch_log.debug("updated {d} document(s)", .{num_files_updated});
    }
}

pub fn didChangeWorkspaceFoldersHandler(server: *Server, arena: std.mem.Allocator, notification: types.workspace.folders.DidChangeParams) Error!void {
    _ = arena;

    const old_cancel_protect = server.io.swapCancelProtection(.blocked);
    defer _ = server.io.swapCancelProtection(old_cancel_protect);

    // The client already changed folder state, so an addition whose
    // activation fails keeps its record: log it, continue with the rest,
    // process the removals, and return the first error afterwards.
    var first_error: ?Error = null;
    for (notification.event.added) |folder| {
        addWorkspace(server, folder.uri) catch |err| {
            workspace_log.warn("failed to add workspace {s}: {}", .{ folder.uri, err });
            if (first_error == null) first_error = err;
        };
    }

    for (notification.event.removed) |folder| {
        removeWorkspace(server, folder.uri);
    }

    if (first_error) |err| return err;
}

pub fn didChangeConfigurationHandler(server: *Server, arena: std.mem.Allocator, notification: types.workspace.configuration.did_change.Params) Error!void {
    configuration_log.debug("change received (in_flight={}, pending={})", .{
        server.config_request_in_flight, server.config_request_pending,
    });

    const changed_settings = switch (notification.settings) {
        .null => {
            if (server.client_capabilities.supports_configuration and
                server.client_capabilities.supports_workspace_did_change_configuration_dynamic_registration)
            {
                // The client has informed us that the settings have changed.
                // The will request them with `workspace/configuration`.
                try requestConfiguration(server, .did_change_configuration);
            }
            return;
        },
        .object => |object| blk: {
            if (server.client_capabilities.supports_configuration and
                server.client_capabilities.supports_workspace_did_change_configuration_dynamic_registration)
            {
                configuration_log.debug("ignoring 'workspace/didChangeConfiguration' notification in favor of 'workspace/configuration'", .{});
                try requestConfiguration(server, .did_change_configuration);
                return;
            }
            break :blk object.get("zls") orelse notification.settings;
        },
        else => notification.settings, // We will definitely fail to parse this
    };

    const new_settings = std.json.parseFromValueLeaky(
        settings.UnresolvedSettings,
        arena,
        changed_settings,
        .{ .ignore_unknown_fields = true },
    ) catch |err| {
        configuration_log.err("failed to parse 'workspace/didChangeConfiguration' response: {}", .{err});
        return error.ParseError;
    };

    try server.settings_manager.setSettings(.lsp_configuration, &new_settings);
    try settings.resolveSettings(server);
}
