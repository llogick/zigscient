const std = @import("std");
const ls_kit = @import("ls-kit");
const testing = @import("../harness/testing.zig");

const helper = @import("../harness/helper.zig");
const Context = @import("../harness/context.zig").Context;
const ErrorBuilder = @import("../harness/ErrorBuilder.zig");

const types = ls_kit.lsp.types;
const offsets = ls_kit.offsets;

const allocator: std.mem.Allocator = std.testing.allocator;

test "none" {
    try testDiagnostics("", &.{}, .{});
}

test "ast error" {
    try testDiagnostics(
        \\const foo
    , &.{
        .{
            .range = .{
                .start = .{ .line = 0, .character = 9 },
                .end = .{ .line = 0, .character = 9 },
            },
            .severity = .Error,
            .source = "zigscient",
            .message = .{ .string = "expected ';' after declaration" },
        },
    }, .{});
}

test "ast-check" {
    try testDiagnostics(
        \\test {
        \\    const foo = undefined;
        \\}
    , &.{
        .{
            .range = .{
                .start = .{ .line = 1, .character = 10 },
                .end = .{ .line = 1, .character = 13 },
            },
            .severity = .Error,
            .tags = &.{.Unnecessary},
            .source = "zigscient",
            .message = .{ .string = "unused local constant" },
        },
    }, .{});

    try testDiagnostics(
        \\test {
        \\    var foo = undefined;
        \\}
    , &.{
        .{
            .range = .{
                .start = .{ .line = 1, .character = 8 },
                .end = .{ .line = 1, .character = 11 },
            },
            .severity = .Error,
            .tags = &.{.Unnecessary},
            .source = "zigscient",
            .message = .{ .string = "unused local variable" },
        },
    }, .{});
}

test "warn style" {
    try testDiagnostics(
        \\const foo = @import("./foo");
    , &.{
        .{
            .range = .{
                .start = .{ .line = 0, .character = 20 },
                .end = .{ .line = 0, .character = 27 },
            },
            .code = .{ .string = "dot_slash_import" },
            .severity = .Hint,
            .source = "zigscient",
            .message = .{ .string = "Remove the leading `./`; it is not required in `@import` paths." },
        },
    }, .{ .warn_style = true });
    try testDiagnostics(
        \\fn Foo() void {}
        \\fn bar() type {}
    , &.{
        .{
            .range = .{
                .start = .{ .line = 0, .character = 3 },
                .end = .{ .line = 0, .character = 6 },
            },
            .code = .{ .string = "naming_style" },
            .severity = .Hint,
            .source = "zigscient",
            .message = .{ .string = "Function names should be camelCase." },
        },
        .{
            .range = .{
                .start = .{ .line = 1, .character = 3 },
                .end = .{ .line = 1, .character = 6 },
            },
            .code = .{ .string = "naming_style" },
            .severity = .Hint,
            .source = "zigscient",
            .message = .{ .string = "Type-function names should be PascalCase." },
        },
    }, .{ .warn_style = true });
}

test "highlight global var decls" {
    try testDiagnostics(
        \\var foo: u32 = undefined;
    , &.{
        .{
            .range = .{
                .start = .{ .line = 0, .character = 0 },
                .end = .{ .line = 0, .character = 3 },
            },
            .code = .{ .string = "highlight_global_var_declarations" },
            .severity = .Hint,
            .source = "zigscient",
            .message = .{ .string = "Prefer `const` for top-level declarations; use `var` only when the value must change." },
        },
    }, .{ .highlight_global_var_declarations = true });
}

test "autofix comment" {
    try testDiagnostics(
        \\test {
        \\    const foo = undefined;
        \\    _ = foo; // autofix
        \\}
    , &.{
        .{
            .range = .{
                .start = .{ .line = 2, .character = 8 },
                .end = .{ .line = 2, .character = 11 },
            },
            .severity = .Information,
            .source = "zigscient",
            .message = .{ .string = "Unused variable; consider discarding it with `_`." },
            .relatedInformation = &.{
                .{
                    .location = .{
                        .uri = "file:///test.zig",
                        .range = .{
                            .start = .{ .line = 1, .character = 10 },
                            .end = .{ .line = 1, .character = 13 },
                        },
                    },
                    .message = "variable declared here",
                },
            },
        },
    }, .{ .autofix = true });
}

fn testDiagnostics(
    source: []const u8,
    expected_diagnostics: []const types.Diagnostic,
    options: struct {
        warn_style: bool = false,
        highlight_global_var_declarations: bool = false,
        autofix: bool = false,
    },
) !void {
    var context: Context = try .init();
    defer context.deinit();

    const uri = try context.addDocument(.{
        .uri = "file:///test.zig",
        .source = source,
    });

    context.server.settings_manager.settings.warn_style = options.warn_style;
    context.server.settings_manager.settings.highlight_global_var_declarations = options.highlight_global_var_declarations;
    context.server.client_capabilities.supports_code_action_fixall = options.autofix;
    context.server.client_capabilities.supports_publish_diagnostics = true;
    try ls_kit.diagnostics.generateDiagnostics(
        context.server.featureContext(context.arena.allocator()),
        context.server.document_store.getHandle(uri).?,
    );

    var actual_diagnostics: std.ArrayList(types.Diagnostic) = .empty;

    try context.server.diagnostics_collection.collectLspDiagnosticsForDocumentTesting(
        uri,
        .@"utf-8",
        context.arena.allocator(),
        &actual_diagnostics,
    );

    try testing.expectEqual(expected_diagnostics, actual_diagnostics.items);
}
