//! Server lifecycle (`initialize`, `initialized`, `shutdown`, `exit`),
//! dynamic capability registration, configuration, and workspace management.

const std = @import("std");

const lsp_server = @import("lsp-server");
const types = lsp_server.lsp.types;
const Server = @import("Server.zig");
const Error = Server.Error;
const Workspace = @import("Workspace.zig");
const capabilities = @import("capabilities.zig");
const settings_handler = lsp_server.settings_handler;
const request_ids = @import("request_ids.zig");
const transport = @import("transport.zig");
const uri_util = lsp_server.uri_util;
const tracy = @import("tracy");
const BuildOnSaveSupport = @import("build_runner/shared.zig").BuildOnSaveSupport;

const log = std.log.scoped(.ls_server);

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
        for (workspace_folders) |folder| {
            try addWorkspace(server, folder.uri);
        }
    }

    server.status = .initializing;

    {
        for (server.pending_show_messages.items) |params| {
            if (transport.sendToClientNotification(server, "window/showMessage", params)) |json_message| {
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

pub fn initializedHandler(server: *Server, arena: std.mem.Allocator, notification: types.InitializedParams) Error!void {
    _ = notification;

    if (server.status != .initializing) {
        log.warn("received a initialized notification but the server has not send a initialize request!", .{});
    }

    server.status = .initialized;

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
        // We defer calling `settings_handler.resolveConfiguration` until after workspace configuration has been received.
        try requestConfiguration(server);
    } else {
        // The client does not support the `workspace/configuration` (pull model) request
        // and it is unknown whether the client will use the
        // `workspace/didChangeConfiguration` (push model) notification instead.
        // In case they don't, we resolve configuration early and re-resolve if push model is used.
        try settings_handler.resolveConfiguration(server);
    }
}

pub fn shutdownHandler(server: *Server, _: std.mem.Allocator, _: void) Error!?void {
    defer server.status = .shutdown;
    if (server.status != .initialized) return error.InvalidRequest; // received a shutdown request but the server is not initialized!
}

pub fn exitHandler(server: *Server, _: std.mem.Allocator, _: void) Error!void {
    server.status = switch (server.status) {
        .initialized => .exiting_failure,
        .shutdown => .exiting_success,
        else => unreachable,
    };
}

pub fn registerCapability(server: *Server, method: []const u8, registersOptions: ?types.LSPAny) Error!void {
    const id = try std.fmt.allocPrint(server.allocator, request_ids.register_format, .{method});
    defer server.allocator.free(id);

    log.debug("Dynamically registering method '{s}'", .{method});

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

/// Request configuration options with the `workspace/configuration` request.
pub fn requestConfiguration(server: *Server) Error!void {
    const configuration_items: [1]types.workspace.configuration.Item = .{
        .{
            .section = "zls",
            .scopeUri = if (server.workspaces.items.len == 1) server.workspaces.items[0].uri else null,
        },
    };

    const json_message = try transport.sendToClientRequest(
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
pub fn handleConfiguration(server: *Server, json: std.json.Value) error{ Canceled, OutOfMemory }!void {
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

pub fn addWorkspace(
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

pub fn removeWorkspace(server: *Server, uri: types.URI) void {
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

pub fn didChangeWatchedFilesHandler(server: *Server, arena: std.mem.Allocator, notification: types.workspace.did_change_watched_files.Params) Error!void {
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

pub fn didChangeWorkspaceFoldersHandler(server: *Server, arena: std.mem.Allocator, notification: types.workspace.folders.DidChangeParams) Error!void {
    _ = arena;

    const old_cancel_protect = server.io.swapCancelProtection(.blocked);
    defer _ = server.io.swapCancelProtection(old_cancel_protect);

    for (notification.event.added) |folder| {
        try addWorkspace(server, folder.uri);
    }

    for (notification.event.removed) |folder| {
        removeWorkspace(server, folder.uri);
    }
}

pub fn didChangeConfigurationHandler(server: *Server, arena: std.mem.Allocator, notification: types.workspace.configuration.did_change.Params) Error!void {
    const settings = switch (notification.settings) {
        .null => {
            if (server.client_capabilities.supports_configuration and
                server.client_capabilities.supports_workspace_did_change_configuration_dynamic_registration)
            {
                // The client has informed us that the configuration options have
                // changed. The will request them with `workspace/configuration`.
                try requestConfiguration(server);
            }
            return;
        },
        .object => |object| blk: {
            if (server.client_capabilities.supports_configuration and
                server.client_capabilities.supports_workspace_did_change_configuration_dynamic_registration)
            {
                log.debug("Ignoring 'workspace/didChangeConfiguration' notification in favor of 'workspace/configuration'", .{});
                try requestConfiguration(server);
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
