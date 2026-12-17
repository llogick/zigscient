const std = @import("std");
const ls_kit = @import("ls-kit");
const builtin = @import("builtin");
const test_options = @import("test_options");

const types = ls_kit.lsp.types;

const io = std.testing.io;
const allocator = std.testing.allocator;

const default_settings: ls_kit.settings.UnresolvedSettings = .{
    .semantic_tokens = .full,
    .prefer_ast_check_as_child_process = false,
    .inlay_hints_exclude_single_argument = false,
    .inlay_hints_show_builtin = true,
};

var cached_settings_arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
var cached_settings_manager: ?ls_kit.settings.Manager = null;

fn ensureSettingsManager() !*ls_kit.settings.Manager {
    if (cached_settings_manager == null) {
        var settings = default_settings;
        defer if (builtin.target.os.tag != .wasi) {
            if (settings.zig_exe_path) |zig_exe_path| allocator.free(zig_exe_path);
            if (settings.zig_lib_path) |zig_lib_path| allocator.free(zig_lib_path);
            if (settings.global_cache_path) |global_cache_path| allocator.free(global_cache_path);
        };
        if (builtin.target.os.tag != .wasi) {
            const cwd = try std.process.currentPathAlloc(io, allocator);
            defer allocator.free(cwd);
            settings.zig_exe_path = try std.fs.path.resolve(allocator, &.{ cwd, test_options.zig_exe_path });
            settings.zig_lib_path = try std.fs.path.resolve(allocator, &.{ cwd, test_options.zig_lib_path });
            settings.global_cache_path = try std.fs.path.resolve(allocator, &.{ cwd, test_options.global_cache_path });
        }

        const environ_map = try cached_settings_arena.allocator().create(std.process.Environ.Map);
        environ_map.* = .init(std.testing.failing_allocator);
        var settings_manager: ls_kit.settings.Manager = try .init(io, cached_settings_arena.allocator(), environ_map, null);
        try settings_manager.setSettings(.frontend, &settings);
        _ = try settings_manager.resolveSettings(cached_settings_arena.allocator());
        cached_settings_manager = settings_manager;
    }
    return &cached_settings_manager.?;
}

/// Creates a server wired to the shared test settings but using `server_io`
/// for server and document-store operations. Tests use this to exercise
/// concurrency limits without changing the process-wide `std.testing.io`.
pub fn createServerWithIo(server_io: std.Io, transport: ?*ls_kit.lsp.Transport) !*ls_kit.Server {
    const server: *ls_kit.Server = try .create(.{
        .io = server_io,
        .allocator = allocator,
        .transport = transport,
        .settings_manager = try ensureSettingsManager(),
    });
    errdefer server.destroy();

    std.debug.assert(server.settings_manager.zig_lib_dir != null);
    std.debug.assert(server.document_store.settings.zig_lib_dir != null);

    std.debug.assert(server.settings_manager.global_cache_dir != null);
    std.debug.assert(server.document_store.settings.global_cache_dir != null);

    return server;
}

/// Creates a server wired to the shared, process-wide test settings, without
/// driving any lifecycle messages. The caller owns the returned server and must
/// call `destroy`; the settings manager is cached for the whole test binary.
pub fn createServer(transport: ?*ls_kit.lsp.Transport) !*ls_kit.Server {
    return createServerWithIo(io, transport);
}

pub const Context = struct {
    server: *ls_kit.Server,
    arena: std.heap.ArenaAllocator,
    file_id: u32 = 0,

    pub fn init() !Context {
        const server = try createServer(null);
        errdefer server.destroy();

        var context: Context = .{
            .server = server,
            .arena = .init(allocator),
        };

        _ = try context.server.sendRequestSync(context.arena.allocator(), "initialize", .{ .capabilities = .{} });
        _ = try context.server.sendNotificationSync(context.arena.allocator(), "initialized", .{});

        return context;
    }

    pub fn deinit(self: *Context) void {
        _ = self.server.sendRequestSync(self.arena.allocator(), "shutdown", {}) catch unreachable;
        self.server.sendNotificationSync(self.arena.allocator(), "exit", {}) catch unreachable;
        std.debug.assert(self.server.status == .exiting_success);
        self.server.destroy();
        self.arena.deinit();
    }

    // helper
    pub fn addDocument(self: *Context, options: struct {
        uri: ?[]const u8 = null,
        source: []const u8,
        mode: std.zig.Ast.Mode = .zig,
    }) ![]const u8 {
        const fmt = switch (builtin.os.tag) {
            .windows => "c:/nonexistent/test-{d}.{t}",
            else => "/nonexistent/test-{d}.{t}",
        };

        const uri = options.uri orelse uri: {
            const path = try std.fmt.allocPrint(
                self.arena.allocator(),
                fmt,
                .{ self.file_id, options.mode },
            );
            break :uri try ls_kit.uri_util.fromPath(self.arena.allocator(), path);
        };

        const params: types.TextDocument.DidOpenParams = .{
            .textDocument = .{
                .uri = uri,
                .languageId = .{ .custom_value = "zig" },
                .version = 420,
                .text = options.source,
            },
        };

        _ = try self.server.sendNotificationSync(self.arena.allocator(), "textDocument/didOpen", params);

        self.file_id += 1;
        return uri;
    }
};
