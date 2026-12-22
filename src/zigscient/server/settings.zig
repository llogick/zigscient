//! Server-side settings orchestration: the glue between the pure settings
//! `Manager` (load + resolve) and server lifecycle policy — queued
//! `window/showMessage` delivery, resolved-settings publishing into the
//! document store, and the invalidation/regeneration a settings change
//! triggers. The settings module stays free of server-layer imports; this
//! file is the only place that knows both sides.

const std = @import("std");
const builtin = @import("builtin");

const Server = @import("Server.zig");
const jsonrpc = @import("transport.zig");
const DocumentStore = @import("../documents/DocumentStore.zig");
const build_options = @import("build_options");
const build_system_support = @import("../build_system_support/protocol.zig");
const autofix = @import("../features/autofix.zig");
const BuildOnSaveSupport = build_system_support.BuildOnSaveSupport;

const log = std.log.scoped(.ls_settings);

/// Loads the frontend settings (file or system defaults) into the manager and
/// shows load failures. Bootstrap-time, loop-thread: failures queue as
/// `window/showMessage` while the server is `.uninitialized` and are delivered
/// when `initialize` is handled.
pub fn loadFrontendSettings(server: *Server, maybe_settings_path: ?[]const u8) error{ Canceled, OutOfMemory }!void {
    var loaded = try server.settings_manager.loadValues(server.allocator, maybe_settings_path);
    defer loaded.deinit(server.allocator);
    for (loaded.messages) |msg| {
        jsonrpc.showMessage(server, .Error, "{s}", .{msg});
    }
}

/// Resolves the manager's pending changes and applies them to the server:
/// shows validation messages, publishes the resolved settings into the
/// document store, and invalidates/regenerates what the changes affect.
/// Loop-thread policy: message queueing and the `.initialized` gates read
/// `server.status`.
pub fn resolveAndApply(server: *Server) error{ Canceled, OutOfMemory }!void {
    var result = try server.settings_manager.resolveSettings(server.allocator);
    defer result.deinit(server.allocator);

    for (result.messages) |msg| {
        jsonrpc.showMessage(server, .Error, "{s}", .{msg});
    }

    const new_zig_exe_path: bool = result.did_change.zig_exe_path;
    const new_zig_lib_path: bool = result.did_change.zig_lib_path;
    // const new_enable_build_on_save: bool = result.did_change.enable_build_on_save;
    // const new_build_on_save_args: bool = result.did_change.build_on_save_args;
    const new_force_autofix: bool = result.did_change.force_autofix;
    const disable_compilations_did_change: bool = result.did_change.disable_compilations;

    server.document_store.settings = Server.createResolvedSettings(server.settings_manager);

    // if (BuildOnSaveSupport.isSupportedComptime() and
    //     // If the client supports the `workspace/configuration` request, defer
    //     // build on save initialization until after we have received workspace
    //     // configuration from the server
    //     (!server.client_capabilities.supports_configuration or server.status == .initialized))
    // {
    //     const should_restart =
    //         new_zig_exe_path or
    //         new_zig_lib_path or
    //         new_build_runner_path or
    //         new_enable_build_on_save or
    //         new_build_on_save_args;

    //     for (server.workspaces.values()) |workspace| {
    //         try workspace.refreshBuildOnSave(.{
    //             .server = server,
    //             .restart = should_restart,
    //         });
    //     }
    // }

    if (server.status == .initialized and DocumentStore.supports_build_system) {
        if (new_zig_exe_path or new_zig_lib_path) {
            // Snapshot under the store mutex: `wait_group` workers can insert
            // into `build_files` (build-file loads) while this loop runs.
            var build_file_uris = try server.document_store.snapshotBuildFileUris(server.allocator);
            defer build_file_uris.deinit(server.allocator);
            for (build_file_uris.items) |build_file_uri| {
                server.document_store.invalidateBuildFile(build_file_uri, .other);
            }
            // for (server.workspaces.values()) |wrkspc| {
            //     wrkspc.configuration.reload(server, wrkspc) catch |err| {
            //         std.log.err("Failed to reload configuration for workspace {q} : {t}", .{ wrkspc.uri, err });
            //     };
            // }
        }
        if (disable_compilations_did_change) {
            for (server.workspaces.values()) |wrkspc| {
                const bld_doc_uri = wrkspc.buildFileUri() orelse continue;
                const bld_doc = server.document_store.getBuildFile(bld_doc_uri) orelse continue;
                try bld_doc.triggerRedoCompilation(&server.document_store);
            }
        }
    }

    if (server.status == .initialized and
        (new_zig_exe_path or new_zig_lib_path) and
        server.client_capabilities.supports_publish_diagnostics)
    {
        // Snapshot under the store mutex: `wait_group` workers can insert into
        // `handles` (lazy loads) while diagnostics are regenerated below.
        var handles_snapshot = try server.document_store.snapshotHandles(server.allocator);
        defer handles_snapshot.deinit(server.allocator);
        for (handles_snapshot.items) |handle| {
            if (!handle.isLspSynced()) continue;
            server.generateDiagnostics(handle);
        }
    }

    // <---------------------------------------------------------->
    //  don't modify settings after here, only show messages
    // <---------------------------------------------------------->

    check: {
        if (!std.process.can_spawn) break :check;
        if (server.status != .initialized) break :check;

        // TODO there should a way to suppress this message
        if (server.settings_manager.zig_info == null) {
            jsonrpc.showMessage(server, .Warning, "The `zig` executable could not be found.", .{});
        } else if (server.settings_manager.zig_lib_dir == null) {
            jsonrpc.showMessage(server, .Warning, "The Zig standard library directory could not be resolved.", .{});
        }
    }

    check: {
        if (server.status != .initialized) break :check;

        switch (server.settings_manager.bss_check) {
            .pending, .success => break :check,
            .failure_self_exe_path_null => {
                jsonrpc.showMessage(
                    server,
                    .Warning,
                    "Zigscient: build system: could not determine the path to the server executable; build-system support is unavailable.",
                    .{},
                );
            },
            .failure_unsupported_zig_version => {
                const zig_version = server.settings_manager.zig_info.?.version;

                jsonrpc.showMessage(
                    server,
                    .Warning,
                    "Zigscient: build system: unsupported Zig version `{f}`. Minimum supported Zig version is {q}.",
                    .{ zig_version, build_options.minimum_runtime_zig_version_string },
                );
            },
            .failure_unsupported_config_format => {
                const zig_version = server.settings_manager.zig_info.?.version;

                jsonrpc.showMessage(
                    server,
                    .Warning,
                    "Zigscient: build system: Zig `{f}` writes build configurations in a format this Zigscient cannot read (built against Zig `{f}`); build-system support is unavailable. Check for a newer Zigscient version.",
                    .{ zig_version, builtin.zig_version },
                );
            },
        }
    }

    if (server.settings_manager.settings.enable_build_on_save orelse false) {
        if (!BuildOnSaveSupport.isSupportedComptime()) {
            // This message is not very helpful but it relatively uncommon to happen anyway.
            log.info("'enable_build_on_save' is ignored because build-on-save is not supported by this build of the server", .{});
        } else if (server.status == .initialized and (server.settings_manager.settings.zig_exe_path == null or server.settings_manager.zig_lib_dir == null)) {
            log.warn("'enable_build_on_save' is ignored because Zig could not be found", .{});
        } else if (server.status == .initialized and !server.client_capabilities.supports_publish_diagnostics) {
            log.warn("'enable_build_on_save' is ignored because it is not supported by {s}", .{server.client_capabilities.client_name orelse "your editor"});
        } else if (server.status == .initialized and server.settings_manager.bss_check != .success) {
            log.warn("'enable_build_on_save' is ignored because the Build System check failed", .{});
        } else if (server.status == .initialized and server.settings_manager.zig_info != null) {
            switch (BuildOnSaveSupport.isSupportedRuntime(server.settings_manager.zig_info.?.version)) {
                .supported => {},
                .invalid_linux_kernel_version => |*utsname_release| log.warn("build-on-save cannot run in watch mode because the Linux version '{s}' could not be parsed", .{std.mem.sliceTo(utsname_release, 0)}),
                .unsupported_linux_kernel_version => |kernel_version| log.warn("build-on-save cannot run in watch mode because it is not supported by Linux '{f}' (requires at least {f})", .{ kernel_version, BuildOnSaveSupport.minimum_linux_version }),
                .unsupported_zig_version => log.warn("build-on-save cannot run in watch mode because it is not supported on {t} with Zig {f} (requires ≥ {f})", .{ builtin.os.tag, server.settings_manager.zig_info.?.version, BuildOnSaveSupport.minimum_zig_version }),
                .unsupported_os => log.warn("build-on-save cannot run in watch mode because it is not supported on {t}", .{builtin.os.tag}),
            }
        }
    }

    if (new_force_autofix) {
        switch (autofix.workaround(server.featureContext(server.allocator))) {
            .none => {},
            .unavailable => {
                log.warn("`force_autofix` is ignored because it is not supported by {s}", .{server.client_capabilities.client_name orelse "your editor"});
            },
            .on_save, .will_save_wait_until => |workaround| {
                log.info("autofix workaround enabled: '{t}'", .{workaround});
            },
        }
    }
}
