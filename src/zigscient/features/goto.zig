//! LSP entry points and implementation for:
//! - [`textDocument/declaration`](https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/#textDocument_declaration)
//! - [`textDocument/definition`](https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/#textDocument_definition)
//! - [`textDocument/typeDefinition`](https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/#textDocument_typeDefinition)
//! - [`textDocument/implementation`](https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/#textDocument_implementation) (same behaviour as `textDocument/definition`)

const std = @import("std");
const log = std.log.scoped(.ls_goto);

const FeatureContext = @import("FeatureContext.zig");
const FeatureError = FeatureContext.Error;
const lsp = @import("lsp");
const types = lsp.types;
const offsets = @import("../util/offsets.zig");
const ast = @import("../analysis/ast.zig");
const URI = @import("../util/uri.zig");
const tracy = @import("tracy");

const Asta = @import("../analysis/Asta.zig");
const DocumentStore = @import("../documents/DocumentStore.zig");

pub const GotoKind = enum {
    declaration,
    definition,
    type_definition,
};

fn gotoDefinitionSymbol(
    asta: *Asta,
    name_range: types.Range,
    decl_handle: Asta.DeclWithHandle,
    kind: GotoKind,
    offset_encoding: offsets.Encoding,
) Asta.Error!?types.Definition.Link {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    const token_handle: Asta.TokenWithHandle = switch (kind) {
        .declaration => .{ .token = decl_handle.nameToken(), .handle = decl_handle.handle },
        .definition => try decl_handle.definitionToken(asta),
        .type_definition => blk: {
            if (try decl_handle.resolveType(asta)) |ty| {
                var resolved_ty = ty;
                while (true) {
                    resolved_ty =
                        try asta.resolveUnwrapErrorUnionType(resolved_ty, .payload) orelse
                        try asta.resolveDerefType(resolved_ty) orelse
                        try asta.resolveOptionalUnwrap(resolved_ty) orelse break;
                }
                if (resolved_ty.typeDefinitionToken()) |token_handle| break :blk token_handle;
            }
            const type_declaration = try decl_handle.typeDeclarationNode() orelse return null;

            const target_range = offsets.nodeToRange(&type_declaration.handle.tree, type_declaration.node, offset_encoding);
            return .{
                .originSelectionRange = name_range,
                .targetUri = type_declaration.handle.uri,
                .targetRange = target_range,
                .targetSelectionRange = target_range,
            };
        },
    };
    const target_range = offsets.tokenToRange(&token_handle.handle.tree, token_handle.token, offset_encoding);

    return .{
        .originSelectionRange = name_range,
        .targetUri = token_handle.handle.uri,
        .targetRange = target_range,
        .targetSelectionRange = target_range,
    };
}

fn gotoDefinitionLabel(
    asta: *Asta,
    handle: *DocumentStore.Handle,
    pos_index: usize,
    loc: offsets.Loc,
    kind: GotoKind,
    offset_encoding: offsets.Encoding,
) Asta.Error!?types.Definition.Link {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    const name_loc = offsets.identifierLocFromIndex(&handle.tree, pos_index) orelse return null;
    const name = offsets.locToSlice(handle.tree.source, name_loc);
    const decl = (try Asta.lookupLabel(handle, name, pos_index)) orelse return null;
    return try gotoDefinitionSymbol(asta, offsets.locToRange(handle.tree.source, loc, offset_encoding), decl, kind, offset_encoding);
}

fn gotoDefinitionGlobal(
    asta: *Asta,
    handle: *DocumentStore.Handle,
    pos_index: usize,
    kind: GotoKind,
    offset_encoding: offsets.Encoding,
) Asta.Error!?types.Definition.Link {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    const name_token, const name_loc = offsets.identifierTokenAndLocFromIndex(&handle.tree, pos_index) orelse return null;
    const name = offsets.locToSlice(handle.tree.source, name_loc);
    const is_escaped_identifier = handle.tree.source[handle.tree.tokenStart(name_token)] == '@';

    if (!is_escaped_identifier) {
        if (std.mem.eql(u8, name, "_")) return null;
        if (std.zig.isPrimitive(name)) return null;
    }

    const decl = (try asta.lookupSymbolGlobal(handle, name, pos_index)) orelse return null;
    return try gotoDefinitionSymbol(asta, offsets.tokenToRange(&handle.tree, name_token, offset_encoding), decl, kind, offset_encoding);
}

fn gotoDefinitionStructInit(
    asta: *Asta,
    handle: *DocumentStore.Handle,
    source_index: usize,
    kind: GotoKind,
    offset_encoding: offsets.Encoding,
) Asta.Error!?types.Definition.Link {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    if (kind == .declaration) return null;

    const token = offsets.sourceIndexToTokenIndex(&handle.tree, source_index).pickPreferred(&.{.period}, &handle.tree) orelse return null;
    if (token + 1 >= handle.tree.tokens.len) return null;
    if (handle.tree.tokenTag(token + 1) != .l_brace) return null;

    const ancestors = try ast.nodesOverlappingIndex(asta.arena, &handle.tree, source_index);
    if (ancestors.len == 0) return null;
    const resolved_type = try asta.resolveDeclLiteralExpressionType(
        handle,
        ancestors[0],
        ancestors[1..],
    ) orelse return null;

    const token_handle = resolved_type.typeDefinitionToken() orelse return null;
    const target_range = offsets.tokenToRange(&token_handle.handle.tree, token_handle.token, offset_encoding);
    return .{
        .originSelectionRange = offsets.tokenToRange(&handle.tree, token, offset_encoding),
        .targetUri = token_handle.handle.uri,
        .targetRange = target_range,
        .targetSelectionRange = target_range,
    };
}

fn gotoDefinitionEnumLiteral(
    asta: *Asta,
    handle: *DocumentStore.Handle,
    source_index: usize,
    kind: GotoKind,
    offset_encoding: offsets.Encoding,
) Asta.Error!?types.Definition.Link {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    const name_token, const name_loc = offsets.identifierTokenAndLocFromIndex(&handle.tree, source_index) orelse {
        return gotoDefinitionStructInit(asta, handle, source_index, kind, offset_encoding);
    };
    const name = offsets.locToSlice(handle.tree.source, name_loc);

    const ancestors = try ast.nodesOverlappingIndex(asta.arena, &handle.tree, source_index);
    if (ancestors.len == 0) return null;

    const decl, _ = try asta.lookupSymbolFieldInit(
        handle,
        name,
        ancestors[0],
        ancestors[1..],
    ) orelse return null;

    return try gotoDefinitionSymbol(asta, offsets.tokenToRange(&handle.tree, name_token, offset_encoding), decl, kind, offset_encoding);
}

fn gotoDefinitionBuiltin(
    asta: *Asta,
    handle: *DocumentStore.Handle,
    loc: offsets.Loc,
    offset_encoding: offsets.Encoding,
) error{OutOfMemory}!?types.Definition.Link {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    const tree = &handle.tree;
    const name_loc = offsets.tokenIndexToLoc(tree.source, loc.start);
    const name = offsets.locToSlice(tree.source, name_loc);
    if (std.mem.eql(u8, name, "@This")) {
        const ty = try asta.innermostContainer(handle, name_loc.start);
        const definition = ty.typeDefinitionToken() orelse return null;
        const token_loc = offsets.tokenToLoc(tree, definition.token);
        const target_range = offsets.locToRange(tree.source, token_loc, offset_encoding);
        return .{
            .originSelectionRange = offsets.locToRange(tree.source, name_loc, offset_encoding),
            .targetUri = handle.uri,
            .targetRange = target_range,
            .targetSelectionRange = target_range,
        };
    }

    return null;
}

fn gotoDefinitionFieldAccess(
    asta: *Asta,
    arena: std.mem.Allocator,
    handle: *DocumentStore.Handle,
    source_index: usize,
    loc: offsets.Loc,
    kind: GotoKind,
    offset_encoding: offsets.Encoding,
) Asta.Error!?[]const types.Definition.Link {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    const name_token, const name_loc = offsets.identifierTokenAndLocFromIndex(&handle.tree, source_index) orelse return null;
    const name = offsets.locToSlice(handle.tree.source, name_loc);
    const held_loc = offsets.locMerge(loc, name_loc);
    const accesses = (try asta.getSymbolFieldAccesses(arena, handle, source_index, held_loc, name)) orelse return null;
    var locs: std.ArrayList(types.Definition.Link) = .empty;

    for (accesses) |access| {
        if (try gotoDefinitionSymbol(asta, offsets.tokenToRange(&handle.tree, name_token, offset_encoding), access, kind, offset_encoding)) |l|
            try locs.append(arena, l);
    }

    if (locs.items.len == 0)
        return null;

    return try locs.toOwnedSlice(arena);
}

fn gotoDefinitionString(
    document_store: *DocumentStore,
    arena: std.mem.Allocator,
    pos_context: Asta.PositionContext,
    handle: *DocumentStore.Handle,
    offset_encoding: offsets.Encoding,
) Asta.Error!?types.Definition.Link {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    const loc = pos_context.stringLiteralContentLoc(handle.tree.source);
    if (loc.start == loc.end) return null;
    const import_str = offsets.locToSlice(handle.tree.source, loc);

    const uri = switch (pos_context) {
        .import_string_literal,
        .embedfile_string_literal,
        => try document_store.uriFromImportStr(arena, handle, import_str),
        else => unreachable,
    };

    const target_range: types.Range = .{
        .start = .{ .line = 0, .character = 0 },
        .end = .{ .line = 0, .character = 0 },
    };
    return .{
        .originSelectionRange = offsets.locToRange(handle.tree.source, loc, offset_encoding),
        .targetUri = uri orelse return null,
        .targetRange = target_range,
        .targetSelectionRange = target_range,
    };
}

pub fn gotoHandler(
    ctx: FeatureContext,
    kind: GotoKind,
    request: types.Definition.Params,
) FeatureError!?types.Definition.Result {
    const arena = ctx.arena;
    const handle = ctx.document_store.getHandle(request.textDocument.uri) orelse return null;
    if (handle.tree.mode == .zon) return null;

    var asta = ctx.initAstaWithArena(arena, handle);
    defer asta.deinit();

    const source_index = offsets.positionToIndex(handle.tree.source, request.position, ctx.offset_encoding);
    const pos_context = try Asta.getPositionContext(arena, &handle.tree, source_index, true);

    const response = switch (pos_context) {
        .builtin => |loc| try gotoDefinitionBuiltin(&asta, handle, loc, ctx.offset_encoding),
        .var_access, .test_doctest_name => try gotoDefinitionGlobal(&asta, handle, source_index, kind, ctx.offset_encoding),
        .field_access => |loc| blk: {
            const links = try gotoDefinitionFieldAccess(&asta, arena, handle, source_index, loc, kind, ctx.offset_encoding) orelse return null;
            if (ctx.client_capabilities.supports_textDocument_definition_linkSupport) {
                return .{ .definition_links = links };
            }
            switch (links.len) {
                0 => unreachable,
                1 => break :blk links[0],
                else => return null,
            }
        },
        .import_string_literal,
        .embedfile_string_literal,
        => try gotoDefinitionString(ctx.document_store, arena, pos_context, handle, ctx.offset_encoding),
        .label_access, .label_decl => |loc| try gotoDefinitionLabel(&asta, handle, source_index, loc, kind, ctx.offset_encoding),
        .enum_literal => try gotoDefinitionEnumLiteral(&asta, handle, source_index, kind, ctx.offset_encoding),
        else => null,
    } orelse return null;

    if (ctx.client_capabilities.supports_textDocument_definition_linkSupport) {
        return .{
            .definition_links = try arena.dupe(types.Definition.Link, &.{response}),
        };
    }

    return .{
        .definition = .{ .location = .{
            .uri = response.targetUri,
            .range = response.targetSelectionRange,
        } },
    };
}

pub fn gotoDefinitionHandler(
    ctx: FeatureContext,
    request: types.Definition.Params,
) FeatureError!?types.Definition.Result {
    return gotoHandler(ctx, .definition, request);
}

pub fn gotoTypeDefinitionHandler(ctx: FeatureContext, request: types.type_definition.Params) FeatureError!?types.Definition.Result {
    return try gotoHandler(ctx, .type_definition, .{
        .textDocument = request.textDocument,
        .position = request.position,
        .workDoneToken = request.workDoneToken,
        .partialResultToken = request.partialResultToken,
    });
}

pub fn gotoImplementationHandler(ctx: FeatureContext, request: types.implementation.Params) FeatureError!?types.Definition.Result {
    return try gotoHandler(ctx, .definition, .{
        .textDocument = request.textDocument,
        .position = request.position,
        .workDoneToken = request.workDoneToken,
        .partialResultToken = request.partialResultToken,
    });
}

pub fn gotoDeclarationHandler(ctx: FeatureContext, request: types.declaration.Params) FeatureError!?types.Definition.Result {
    return try gotoHandler(ctx, .declaration, .{
        .textDocument = request.textDocument,
        .position = request.position,
        .workDoneToken = request.workDoneToken,
        .partialResultToken = request.partialResultToken,
    });
}
