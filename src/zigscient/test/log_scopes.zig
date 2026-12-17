//! Enforces the logging-scope convention: every log scope in the zigscient source
//! tree must be declared with an `ls_`-prefixed name. `server/Logger.zig` forwards
//! only `ls_`-prefixed scopes (plus `.err` at any scope) to the client, so a scope
//! that drifts from the prefix has its `warn`/`info`/`debug` messages silently dropped.

const std = @import("std");
const builtin = @import("builtin");
const test_options = @import("test_options");

// Built so this file's own source never contains a matchable scope declaration.
const needle = "std.log.scoped" ++ "(.";

test "zigscient log scopes use the ls_ prefix" {
    // The source tree is not readable inside the WASI sandbox.
    if (builtin.target.os.tag == .wasi) return;

    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const cwd = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(cwd);
    const src_root = try std.fs.path.resolveAlloc(allocator, &.{ cwd, test_options.zigscient_src_dir });
    defer allocator.free(src_root);

    const src_dir = try std.Io.Dir.cwd().openDir(io, src_root, .{ .iterate = true });
    defer std.Io.Dir.close(src_dir, io);

    var walker = try std.Io.Dir.walk(src_dir, allocator);
    defer walker.deinit(io);

    var violations: std.ArrayList([]const u8) = .empty;
    defer {
        for (violations.items) |violation| allocator.free(violation);
        violations.deinit(allocator);
    }

    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.basename, ".zig")) continue;

        const contents = try entry.dir.readFileAlloc(io, entry.basename, allocator, .limited(16 * 1024 * 1024));
        defer allocator.free(contents);

        var line_no: usize = 0;
        var lines = std.mem.splitScalar(u8, contents, '\n');
        while (lines.next()) |line| : (line_no += 1) {
            var search_start: usize = 0;
            while (std.mem.findPos(u8, line, search_start, needle)) |match_start| {
                const ident_start = match_start + needle.len;
                var ident_end = ident_start;
                while (ident_end < line.len and (std.ascii.isAlphanumeric(line[ident_end]) or line[ident_end] == '_')) {
                    ident_end += 1;
                }
                const ident = line[ident_start..ident_end];
                if (ident.len > 0 and !std.mem.startsWith(u8, ident, "ls_")) {
                    try violations.append(allocator, try std.fmt.allocPrint(
                        allocator,
                        "{s}:{d}: '.{s}' must be prefixed with 'ls_'",
                        .{ entry.path, line_no + 1, ident },
                    ));
                }
                search_start = ident_start;
            }
        }
    }

    if (violations.items.len != 0) {
        std.debug.print("\nlog-scope convention violations:\n", .{});
        for (violations.items) |violation| {
            std.debug.print("  {s}\n", .{violation});
        }
    }
    try std.testing.expectEqual(@as(usize, 0), violations.items.len);
}
