//! LSP entry point and implementation for [`textDocument/references`](https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/#textDocument_references)

const std = @import("std");
const assert = std.safety.assert;
const Ast = std.zig.Ast;

const FeatureContext = @import("FeatureContext.zig");
const FeatureError = FeatureContext.Error;
const DocumentStore = @import("../documents/DocumentStore.zig");
const DocumentScope = @import("../analysis/DocumentScope.zig");
const Asta = @import("../analysis/Asta.zig");
const lsp = @import("lsp");
const types = lsp.types;
const offsets = @import("../util/offsets.zig");
const ast = @import("../analysis/ast.zig");
const tracy = @import("tracy");

fn labelReferences(
    allocator: std.mem.Allocator,
    decl: Asta.DeclWithHandle,
    encoding: offsets.Encoding,
    include_decl: bool,
) error{OutOfMemory}!std.ArrayList(types.Location) {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    assert(decl.decl == .label); // use `symbolReferences` instead
    const handle = decl.handle;
    const tree = &handle.tree;

    // Find while / for / block from label -> iterate over children nodes, find break and continues, change their labels if they match.
    // This case can be implemented just by scanning tokens.
    const first_tok = decl.decl.label.identifier;
    const last_tok = ast.lastToken(tree, decl.decl.label.block);

    var locations: std.ArrayList(types.Location) = .empty;
    errdefer locations.deinit(allocator);

    if (include_decl) {
        // The first token is always going to be the label
        try locations.append(allocator, .{
            .uri = handle.uri,
            .range = offsets.tokenToRange(&handle.tree, first_tok, encoding),
        });
    }

    var curr_tok = first_tok + 1;
    while (curr_tok < last_tok - 2) : (curr_tok += 1) {
        const curr_id = tree.tokenTag(curr_tok);

        if (curr_id != .keyword_break and curr_id != .keyword_continue) continue;
        if (tree.tokenTag(curr_tok + 1) != .colon) continue;
        if (tree.tokenTag(curr_tok + 2) != .identifier) continue;

        if (!std.mem.eql(u8, tree.tokenSlice(curr_tok + 2), tree.tokenSlice(first_tok))) continue;

        try locations.append(allocator, .{
            .uri = handle.uri,
            .range = offsets.tokenToRange(&handle.tree, curr_tok + 2, encoding),
        });
    }

    return locations;
}

const Builder = struct {
    allocator: std.mem.Allocator,
    locations: std.ArrayList(types.Location) = .empty,
    /// this is the declaration we are searching for
    decl_handle: Asta.DeclWithHandle,
    /// the decl is local to a function, block, etc
    local_only_decl: bool,
    /// Whether the `decl_handle` has been added
    did_add_decl_handle: bool = false,
    asta: *Asta,
    encoding: offsets.Encoding,

    const Context = struct {
        builder: *Builder,
        handle: *DocumentStore.Handle,
    };

    fn deinit(self: *Builder) void {
        self.locations.deinit(self.allocator);
    }

    fn add(self: *Builder, handle: *DocumentStore.Handle, token_index: Ast.TokenIndex) error{OutOfMemory}!void {
        if (self.decl_handle.handle == handle and
            self.decl_handle.nameToken() == token_index)
        {
            if (self.did_add_decl_handle) return;
            self.did_add_decl_handle = true;
        }
        try self.locations.append(self.allocator, .{
            .uri = handle.uri,
            .range = offsets.tokenToRange(&handle.tree, token_index, self.encoding),
        });
    }

    fn collectReferences(self: *Builder, handle: *DocumentStore.Handle, node: Ast.Node.Index) Asta.Error!void {
        const context = Context{
            .builder = self,
            .handle = handle,
        };
        try referenceNode(&context, &handle.tree, node);
        var walker: ast.Walker = try .init(self.allocator, &handle.tree, node);
        defer walker.deinit(self.allocator);
        while (try walker.nextIgnoreClose(self.allocator, &handle.tree)) |child| try referenceNode(&context, &handle.tree, child);
    }

    fn referenceNode(self: *const Context, tree: *const Ast, node: Ast.Node.Index) Asta.Error!void {
        const builder = self.builder;
        const handle = self.handle;
        const decl_name = offsets.identifierTokenToNameSlice(
            &builder.decl_handle.handle.tree,
            builder.decl_handle.nameToken(),
        );

        switch (tree.nodeTag(node)) {
            .identifier,
            .test_decl,
            => |tag| {
                const name_token = switch (tag) {
                    .identifier => ast.identifierTokenFromIdentifierNode(tree, node) orelse return,
                    .test_decl => blk: {
                        const name_token = tree.nodeData(node).opt_token_and_node[0].unwrap() orelse return;
                        if (tree.tokenTag(name_token) != .identifier) return;
                        break :blk name_token;
                    },
                    else => unreachable,
                };
                const name = offsets.identifierTokenToNameSlice(tree, name_token);
                const is_escaped_identifier = tree.source[tree.tokenStart(name_token)] == '@';

                if (!is_escaped_identifier) {
                    if (std.mem.eql(u8, name, "_")) return;
                    if (std.zig.isPrimitive(name)) return;
                }

                if (!std.mem.eql(u8, name, decl_name)) return;

                const child = try builder.asta.lookupSymbolGlobal(
                    handle,
                    name,
                    tree.tokenStart(name_token),
                ) orelse return;

                if (builder.decl_handle.eql(child)) {
                    try builder.add(handle, name_token);
                }
            },
            .field_access => {
                if (builder.local_only_decl) return;
                const lhs_node, const field_token = tree.nodeData(node).node_and_token;
                const name = offsets.identifierTokenToNameSlice(tree, field_token);
                if (!std.mem.eql(u8, name, decl_name)) return;

                const lhs = try builder.asta.resolveTypeOfNode(.of(lhs_node, handle)) orelse return;
                const deref_lhs = try builder.asta.resolveDerefType(lhs) orelse lhs;

                const child = try deref_lhs.lookupSymbol(builder.asta, name) orelse return;

                if (builder.decl_handle.eql(child)) {
                    try builder.add(handle, field_token);
                }
            },
            .struct_init_one,
            .struct_init_one_comma,
            .struct_init,
            .struct_init_comma,
            .struct_init_dot,
            .struct_init_dot_comma,
            .struct_init_dot_two,
            .struct_init_dot_two_comma,
            => {
                if (builder.local_only_decl) return;
                var buffer: [2]Ast.Node.Index = undefined;
                const struct_init = tree.fullStructInit(&buffer, node).?;
                for (struct_init.ast.fields) |value_node| { // the node of `value` in `.name = value`
                    const name_token = tree.firstToken(value_node) - 2; // math our way two token indexes back to get the `name`
                    const name = offsets.identifierTokenToNameSlice(tree, name_token);
                    if (!std.mem.eql(u8, name, decl_name)) continue;

                    const nodes = switch (tree.nodeTag(node)) {
                        .struct_init_dot,
                        .struct_init_dot_comma,
                        .struct_init_dot_two,
                        .struct_init_dot_two_comma,
                        => try ast.nodesOverlappingIndex(
                            builder.allocator,
                            tree,
                            tree.tokenStart(name_token),
                        ),
                        // if this isn't an anonymous struct the type can be determined from the `T{}` directly
                        .struct_init_one,
                        .struct_init_one_comma,
                        .struct_init,
                        .struct_init_comma,
                        => &.{node},
                        else => unreachable,
                    };

                    const lookup, _ = try builder.asta.lookupSymbolFieldInit(
                        handle,
                        name,
                        nodes[0],
                        nodes[1..],
                    ) orelse return;

                    if (builder.decl_handle.eql(lookup)) {
                        try builder.add(handle, name_token);
                    }
                    // if we get here then we know that the name of the field matched
                    // and duplicate fields are invalid so just return early
                    return;
                }
            },
            .enum_literal => {
                if (builder.local_only_decl) return;
                const name_token = tree.nodeMainToken(node);
                const name = offsets.identifierTokenToNameSlice(&handle.tree, name_token);
                if (!std.mem.eql(u8, name, decl_name)) return;
                const ancestors = try ast.nodesOverlappingIndex(builder.allocator, tree, tree.tokenStart(name_token));
                if (ancestors.len == 0) return;
                const lookup, _ = try builder.asta.lookupSymbolFieldInit(
                    handle,
                    name,
                    ancestors[0],
                    ancestors[1..],
                ) orelse return;

                if (builder.decl_handle.eql(lookup)) {
                    try builder.add(handle, name_token);
                }
            },
            else => {},
        }
    }
};

fn gatherReferences(
    allocator: std.mem.Allocator,
    asta: *Asta,
    curr_handle: *DocumentStore.Handle,
    skip_std_references: bool,
    include_decl: bool,
    builder: anytype,
    handle_behavior: enum { get, get_or_load },
) Asta.Error!void {
    var dependencies: std.array_hash_map.String(void) = .empty;
    defer {
        for (dependencies.keys()) |uri| {
            allocator.free(uri);
        }
        dependencies.deinit(allocator);
    }

    // Snapshot under the store mutex: `wait_group` workers can insert into
    // `handles` (lazy loads) while this loop runs.
    var handles_snapshot = try asta.store.snapshotHandles(allocator);
    defer handles_snapshot.deinit(allocator);

    for (handles_snapshot.items) |handle| {
        if (skip_std_references and std.mem.indexOf(u8, handle.uri, "std") != null) {
            if (!include_decl or !std.mem.eql(u8, handle.uri, curr_handle.uri))
                continue;
        }

        var handle_dependencies: std.ArrayList([]const u8) = .empty;
        defer handle_dependencies.deinit(allocator);
        try asta.store.collectDependencies(allocator, handle, &handle_dependencies);

        try dependencies.ensureUnusedCapacity(allocator, handle_dependencies.items.len);
        for (handle_dependencies.items) |uri| {
            const gop = dependencies.getOrPutAssumeCapacity(uri);
            if (gop.found_existing) {
                allocator.free(uri);
            }
        }
    }

    for (dependencies.keys()) |uri| {
        if (std.mem.eql(u8, uri, curr_handle.uri)) continue;
        const handle = switch (handle_behavior) {
            .get => asta.store.getHandle(uri),
            .get_or_load => try asta.store.getOrLoadHandle(uri),
        } orelse continue;

        try builder.collectReferences(handle, .root);
    }
}

fn symbolReferences(
    allocator: std.mem.Allocator,
    asta: *Asta,
    request: GeneralReferencesRequest,
    decl_handle: Asta.DeclWithHandle,
    encoding: offsets.Encoding,
    /// add `decl_handle` as a references
    include_decl: bool,
    /// exclude references from the std library
    skip_std_references: bool,
    curr_handle: *DocumentStore.Handle,
) Asta.Error!std.ArrayList(types.Location) {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    assert(decl_handle.decl != .label); // use `labelReferences` instead

    const doc_scope = try decl_handle.handle.getDocumentScope();
    const source_index = decl_handle.handle.tree.tokenStart(decl_handle.nameToken());
    const scope_index = DocumentScope.innermostScopeAtIndexWithTag(doc_scope, source_index, .init(.{
        .block = true,
        .container = true,
        .function = false,
        .other = false,
    })).unwrap().?;
    const scope_node = doc_scope.getScopeAstNode(scope_index).?;

    // If `local_node != null`, references to the declaration can only be
    // found inside of the given ast node.
    const local_node: ?Ast.Node.Index = switch (decl_handle.decl) {
        .ast_node => switch (doc_scope.getScopeTag(scope_index)) {
            .block => scope_node,
            .container => null,
            .function, .other => unreachable,
        },
        .optional_payload,
        .error_union_payload,
        .error_union_error,
        .for_loop_payload,
        .assign_destructure,
        => scope_node,
        .switch_payload,
        .switch_inline_tag_payload,
        => |payload| payload.node,
        .function_parameter => |payload| payload.func,
        .label => unreachable, // handled separately by labelReferences
        .error_token => return .empty,
    };

    var builder: Builder = .{
        .allocator = allocator,
        .asta = asta,
        .decl_handle = decl_handle,
        .local_only_decl = local_node != null,
        .encoding = encoding,
    };
    errdefer builder.deinit();

    if (include_decl) try builder.add(decl_handle.handle, decl_handle.nameToken());

    try builder.collectReferences(curr_handle, local_node orelse .root);

    const workspace = local_node == null and request != .highlight and decl_handle.isPublic();
    if (workspace) {
        try gatherReferences(
            allocator,
            asta,
            curr_handle,
            skip_std_references,
            include_decl,
            &builder,
            .get,
        );
    }

    return builder.locations;
}

fn controlFlowReferences(
    allocator: std.mem.Allocator,
    token_handle: Asta.TokenWithHandle,
    encoding: offsets.Encoding,
    include_decl: bool,
) error{OutOfMemory}!std.ArrayList(types.Location) {
    const handle = token_handle.handle;
    const tree = &handle.tree;
    const kw_token = token_handle.token;

    var results: std.ArrayList(Ast.TokenIndex) = .empty;
    defer results.deinit(allocator);

    switch (tree.tokenTag(kw_token)) {
        .keyword_continue,
        .keyword_break,
        => {
            const nodes = try ast.nodesOverlappingIndex(allocator, tree, handle.tree.tokenStart(kw_token));
            defer allocator.free(nodes);

            const maybe_label = blk: {
                if (kw_token + 2 >= tree.tokens.len) break :blk null;
                if (tree.tokenTag(kw_token + 1) != .colon) break :blk null;
                if (tree.tokenTag(kw_token + 2) != .identifier) break :blk null;
                break :blk offsets.identifierTokenToNameSlice(tree, kw_token + 2);
            };
            for (nodes) |node| switch (tree.nodeTag(node)) {
                .for_simple,
                .@"for",
                .while_cont,
                .while_simple,
                .@"while",
                => {
                    // if the break/continue is unlabeled it must belong to the first loop we encounter
                    const main_token = tree.nodeMainToken(node);
                    const label = maybe_label orelse break try results.append(allocator, main_token);
                    const loop_label = if (tree.isTokenPrecededByTags(main_token, &.{ .identifier, .colon }))
                        offsets.identifierTokenToNameSlice(tree, main_token - 2)
                    else
                        continue;
                    if (std.mem.eql(u8, label, loop_label)) {
                        try results.append(allocator, main_token);
                    }
                },
                .switch_comma,
                .@"switch",
                => {
                    const label = maybe_label orelse continue;
                    const main_token = tree.nodeMainToken(node);
                    const switch_label = if (tree.tokenTag(main_token) == .identifier)
                        offsets.identifierTokenToNameSlice(tree, main_token)
                    else
                        continue;
                    if (std.mem.eql(u8, label, switch_label)) {
                        try results.append(
                            allocator,
                            // we already know the switch is labeled so we can just offset
                            main_token + 2,
                        );
                    }
                },
                else => {},
            };
        },
        .keyword_for,
        .keyword_while,
        .keyword_switch,
        => |tag| {
            const maybe_label = if (tree.isTokenPrecededByTags(kw_token, &.{ .identifier, .colon }))
                offsets.identifierTokenToNameSlice(tree, kw_token - 2)
            else
                null;

            if (tag == .keyword_switch and maybe_label == null) return .empty;

            const nodes = try ast.nodesOverlappingIndex(allocator, tree, tree.tokenStart(kw_token));
            defer allocator.free(nodes);

            var walker: ast.Walker = try .init(allocator, tree, nodes[0]);
            defer walker.deinit(allocator);

            _ = try walker.nextIgnoreClose(allocator, tree);

            var loop_depth: usize = 1;

            while (try walker.next(allocator, tree)) |event| {
                switch (event) {
                    .open => |node| switch (tree.nodeTag(node)) {
                        .@"break", .@"continue" => {
                            const label_token = tree.nodeData(node).opt_token_and_opt_node[0].unwrap();
                            if (label_token) |actual_label_token| {
                                const actual_label = offsets.identifierTokenToNameSlice(tree, actual_label_token);
                                if (maybe_label) |expected_label| {
                                    if (!std.mem.eql(u8, expected_label, actual_label)) continue;
                                }
                            } else if (loop_depth > 1) continue;
                            try results.append(allocator, tree.nodeMainToken(node));
                        },

                        .@"while",
                        .while_simple,
                        .while_cont,
                        .@"for",
                        .for_simple,
                        => {
                            if (maybe_label == null) {
                                walker.skip();
                            } else {
                                loop_depth += 1;
                            }
                        },
                        else => {},
                    },
                    .close => |node| switch (tree.nodeTag(node)) {
                        .@"while",
                        .while_simple,
                        .while_cont,
                        .@"for",
                        .for_simple,
                        => {
                            if (maybe_label != null) {
                                loop_depth -= 1;
                            }
                        },
                        else => {},
                    },
                }
            }
        },
        else => return .empty,
    }

    var locations: std.ArrayList(types.Location) = try .initCapacity(allocator, results.items.len + @intFromBool(include_decl));
    errdefer locations.deinit(allocator);

    if (include_decl) {
        locations.appendAssumeCapacity(.{
            .uri = handle.uri,
            .range = offsets.tokenToRange(tree, kw_token, encoding),
        });
    }

    for (results.items) |token| {
        locations.appendAssumeCapacity(.{
            .uri = handle.uri,
            .range = offsets.tokenToRange(tree, token, encoding),
        });
    }
    return locations;
}

pub const Callsite = struct {
    uri: []const u8,
    call_node: Ast.Node.Index,
};

const CallBuilder = struct {
    allocator: std.mem.Allocator,
    callsites: std.ArrayList(Callsite) = .empty,
    /// this is the declaration we are searching for
    decl_handle: Asta.DeclWithHandle,
    asta: *Asta,

    const Context = struct {
        builder: *CallBuilder,
        handle: *DocumentStore.Handle,
    };

    fn deinit(self: *CallBuilder) void {
        self.callsites.deinit(self.allocator);
    }

    fn add(self: *CallBuilder, handle: *DocumentStore.Handle, call_node: Ast.Node.Index) error{OutOfMemory}!void {
        try self.callsites.append(self.allocator, .{
            .uri = handle.uri,
            .call_node = call_node,
        });
    }

    fn collectReferences(self: *CallBuilder, handle: *DocumentStore.Handle, node: Ast.Node.Index) Asta.Error!void {
        const context = Context{
            .builder = self,
            .handle = handle,
        };
        var walker: ast.Walker = try .init(self.allocator, &handle.tree, node);
        defer walker.deinit(self.allocator);
        while (try walker.nextIgnoreClose(self.allocator, &handle.tree)) |child| try referenceNode(&context, &handle.tree, child);
    }

    fn referenceNode(self: *const Context, tree: *const Ast, node: Ast.Node.Index) Asta.Error!void {
        const builder = self.builder;
        const handle = self.handle;

        switch (tree.nodeTag(node)) {
            .call,
            .call_comma,
            .call_one,
            .call_one_comma,
            => {
                var buf: [1]Ast.Node.Index = undefined;
                const call = tree.fullCall(&buf, node).?;

                const called_node = call.ast.fn_expr;

                switch (tree.nodeTag(called_node)) {
                    .identifier => {
                        const identifier_token = ast.identifierTokenFromIdentifierNode(tree, called_node) orelse return;

                        const child = (try builder.asta.lookupSymbolGlobal(
                            handle,
                            offsets.identifierTokenToNameSlice(tree, identifier_token),
                            tree.tokenStart(identifier_token),
                        )) orelse return;

                        if (builder.decl_handle.eql(child)) {
                            try builder.add(handle, node);
                        }
                    },
                    .field_access => {
                        const lhs_node, const field_name = tree.nodeData(called_node).node_and_token;
                        const lhs = (try builder.asta.resolveTypeOfNode(.of(lhs_node, handle))) orelse return;
                        const deref_lhs = try builder.asta.resolveDerefType(lhs) orelse lhs;

                        const symbol = offsets.tokenToSlice(tree, field_name);
                        const child = (try deref_lhs.lookupSymbol(builder.asta, symbol)) orelse return;

                        if (builder.decl_handle.eql(child)) {
                            try builder.add(handle, node);
                        }
                    },
                    else => {},
                }
            },
            else => {},
        }
    }
};

pub fn callsiteReferences(
    allocator: std.mem.Allocator,
    asta: *Asta,
    decl_handle: Asta.DeclWithHandle,
    /// exclude references from the std library
    skip_std_references: bool,
    /// search other files for references
    workspace: bool,
) Asta.Error!std.ArrayList(Callsite) {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    assert(decl_handle.decl == .ast_node);

    var builder = CallBuilder{
        .allocator = allocator,
        .asta = asta,
        .decl_handle = decl_handle,
    };
    errdefer builder.deinit();

    const curr_handle = decl_handle.handle;

    try builder.collectReferences(curr_handle, .root);

    if (!workspace) return builder.callsites;

    try gatherReferences(allocator, asta, curr_handle, skip_std_references, false, &builder, .get_or_load);

    return builder.callsites;
}

pub const GeneralReferencesRequest = union(enum) {
    rename: types.rename.Params,
    references: types.reference.Params,
    highlight: types.DocumentHighlight.Params,

    fn uri(self: @This()) []const u8 {
        return switch (self) {
            .rename => |rename| rename.textDocument.uri,
            .references => |ref| ref.textDocument.uri,
            .highlight => |highlight| highlight.textDocument.uri,
        };
    }

    fn position(self: @This()) types.Position {
        return switch (self) {
            .rename => |rename| rename.position,
            .references => |ref| ref.position,
            .highlight => |highlight| highlight.position,
        };
    }
};

pub const GeneralReferencesResponse = union {
    rename: types.WorkspaceEdit,
    references: []types.Location,
    highlight: []types.DocumentHighlight,
};

pub fn generalReferencesHandler(ctx: FeatureContext, request: GeneralReferencesRequest) FeatureError!?GeneralReferencesResponse {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    const arena = ctx.arena;
    const handle = ctx.document_store.getHandle(request.uri()) orelse return null;
    if (handle.tree.mode == .zon) return null;

    const source_index = offsets.positionToIndex(handle.tree.source, request.position(), ctx.offset_encoding);
    const pos_context = try Asta.getPositionContext(ctx.allocator, &handle.tree, source_index, true);

    var asta = ctx.initAstaWithArena(arena, handle);
    defer asta.deinit();

    const include_decl = switch (request) {
        .references => |ref| ref.context.includeDeclaration,
        else => true,
    };

    // TODO: Make this work with branching types
    const locations = locs: {
        if (pos_context == .keyword and request != .rename) {
            break :locs try controlFlowReferences(
                arena,
                .{ .token = offsets.sourceIndexToTokenIndex(&handle.tree, source_index).preferLeft(), .handle = handle },
                ctx.offset_encoding,
                include_decl,
            );
        }

        const name_loc = offsets.identifierLocFromIndex(&handle.tree, source_index) orelse return null;
        const name = offsets.locToSlice(handle.tree.source, name_loc);

        const decl = switch (pos_context) {
            .var_access, .test_doctest_name => try asta.lookupSymbolGlobal(handle, name, source_index),
            .field_access => |loc| z: {
                const held_loc = offsets.locMerge(loc, name_loc);
                const a = try asta.getSymbolFieldAccesses(arena, handle, source_index, held_loc, name);
                if (a) |b| {
                    if (b.len != 0) break :z b[0];
                }

                break :z null;
            },
            .label_access, .label_decl => try Asta.lookupLabel(handle, name, source_index),
            .enum_literal => blk: {
                const ancestors = try ast.nodesOverlappingIndex(asta.arena, &handle.tree, source_index);
                if (ancestors.len == 0) break :blk null;
                const decl, _ = try asta.lookupSymbolFieldInit(
                    handle,
                    name,
                    ancestors[0],
                    ancestors[1..],
                ) orelse break :blk null;
                break :blk decl;
            },
            .keyword => null,
            else => null,
        } orelse return null;

        break :locs switch (decl.decl) {
            .label => try labelReferences(arena, decl, ctx.offset_encoding, include_decl),
            else => try symbolReferences(
                arena,
                &asta,
                request,
                decl,
                ctx.offset_encoding,
                include_decl,
                ctx.settings.skip_std_references,
                handle,
            ),
        };
    };

    switch (request) {
        .rename => |rename| {
            const escaped_rename = try std.fmt.allocPrint(arena, "{f}", .{std.zig.fmtId(rename.newName)});
            var changes: std.array_hash_map.String(std.ArrayList(types.TextEdit)) = .empty;

            for (locations.items) |loc| {
                const gop = try changes.getOrPutValue(arena, loc.uri, .empty);
                try gop.value_ptr.append(arena, .{
                    .range = loc.range,
                    .newText = escaped_rename,
                });
            }

            // TODO can we avoid having to move map from `changes` to `new_changes`?
            var new_changes: lsp.parser.Map(types.DocumentUri, []const types.TextEdit) = .{};
            try new_changes.map.ensureTotalCapacity(arena, @intCast(changes.count()));

            var changes_it = changes.iterator();
            while (changes_it.next()) |entry| {
                new_changes.map.putAssumeCapacityNoClobber(entry.key_ptr.*, try entry.value_ptr.toOwnedSlice(arena));
            }

            return .{ .rename = .{ .changes = new_changes } };
        },
        .references => return .{ .references = locations.items },
        .highlight => {
            var highlights: std.ArrayList(types.DocumentHighlight) = try .initCapacity(arena, locations.items.len);
            const uri = handle.uri;
            for (locations.items) |loc| {
                if (!std.mem.eql(u8, loc.uri, uri)) continue;
                highlights.appendAssumeCapacity(.{
                    .range = loc.range,
                    .kind = .Text,
                });
            }
            return .{ .highlight = highlights.items };
        },
    }
}

pub fn referencesHandler(ctx: FeatureContext, request: types.reference.Params) FeatureError!?[]types.Location {
    const response = try generalReferencesHandler(ctx, .{ .references = request });
    return if (response) |rep| rep.references else null;
}

pub fn documentHighlightHandler(ctx: FeatureContext, request: types.DocumentHighlight.Params) FeatureError!?[]types.DocumentHighlight {
    const response = try generalReferencesHandler(ctx, .{ .highlight = request });
    return if (response) |rep| rep.highlight else null;
}
