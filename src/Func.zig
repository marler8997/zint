//! Per-function name resolution.
//!
//! Zig forbids shadowing of locals, so a name used at token `t` resolves to the unique
//! param/local binding with that name whose scope contains `t`. Anything else (globals,
//! captures, decls in containers) resolves to null and is treated as unknown.
const Func = @This();

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const TokenIndex = Ast.TokenIndex;
const walk = @import("walk.zig");

tree: *const Ast,
parents: []const Node.OptionalIndex,
fn_decl: Node.Index,
proto: Node.Index,
body: Node.Index,
name: []const u8,
bindings: std.ArrayList(Binding),

pub const Binding = struct {
    name: []const u8,
    name_tok: TokenIndex,
    kind: Kind,
    /// comptime param, `comptime var`, or declared inside a `comptime` block.
    is_comptime: bool,
    type_node: Node.OptionalIndex,
    init_node: Node.OptionalIndex,
    scope_start: TokenIndex,
    scope_end: TokenIndex,
    /// Set by stack-escape: this const local holds a pointer into the stack frame.
    stack_ptr: bool = false,

    pub const Kind = enum { param, local_var, local_const };
};

pub fn init(gpa: std.mem.Allocator, tree: *const Ast, parents: []const Node.OptionalIndex, fn_decl: Node.Index) !Func {
    const d = tree.nodeData(fn_decl).node_and_node;
    var f: Func = .{
        .tree = tree,
        .parents = parents,
        .fn_decl = fn_decl,
        .proto = d[0],
        .body = d[1],
        .name = "",
        .bindings = .empty,
    };
    errdefer f.bindings.deinit(gpa);
    var buf: [1]Node.Index = undefined;
    const proto = tree.fullFnProto(&buf, f.proto).?;
    if (proto.name_token) |t| f.name = tree.tokenSlice(t);
    const body_first = tree.firstToken(f.body);
    const body_last = tree.lastToken(f.body);
    var it = proto.iterate(tree);
    while (it.next()) |p| {
        const name_tok = p.name_token orelse continue;
        const is_comptime = if (p.comptime_noalias) |t| tree.tokenTag(t) == .keyword_comptime else false;
        try f.bindings.append(gpa, .{
            .name = tree.tokenSlice(name_tok),
            .name_tok = name_tok,
            .kind = .param,
            .is_comptime = is_comptime,
            .type_node = .fromOptional(p.type_expr),
            .init_node = .none,
            .scope_start = body_first,
            .scope_end = body_last,
        });
    }
    try f.collect(gpa, f.body, body_last, false);
    return f;
}

pub fn deinit(f: *Func, gpa: std.mem.Allocator) void {
    f.bindings.deinit(gpa);
}

fn collect(f: *Func, gpa: std.mem.Allocator, node: Node.Index, block_end: TokenIndex, in_comptime: bool) !void {
    const tree = f.tree;
    const tag = tree.nodeTag(node);
    if (isContainer(tag)) return;
    var end = block_end;
    var ct = in_comptime;
    switch (tag) {
        .block, .block_semicolon, .block_two, .block_two_semicolon => end = tree.lastToken(node),
        .@"comptime" => ct = true,
        .local_var_decl, .simple_var_decl, .aligned_var_decl => {
            const v = tree.fullVarDecl(node).?;
            const name_tok = v.ast.mut_token + 1;
            const is_var = tree.tokenTag(v.ast.mut_token) == .keyword_var;
            try f.bindings.append(gpa, .{
                .name = tree.tokenSlice(name_tok),
                .name_tok = name_tok,
                .kind = if (is_var) .local_var else .local_const,
                .is_comptime = in_comptime or v.comptime_token != null,
                .type_node = v.ast.type_node,
                .init_node = v.ast.init_node,
                .scope_start = name_tok,
                .scope_end = block_end,
            });
        },
        else => {},
    }
    var it = walk.children(tree, node);
    while (it.next()) |child| try f.collect(gpa, child, end, ct);
}

pub fn isContainer(tag: Node.Tag) bool {
    return switch (tag) {
        .container_decl,
        .container_decl_trailing,
        .container_decl_two,
        .container_decl_two_trailing,
        .container_decl_arg,
        .container_decl_arg_trailing,
        .tagged_union,
        .tagged_union_trailing,
        .tagged_union_two,
        .tagged_union_two_trailing,
        .tagged_union_enum_tag,
        .tagged_union_enum_tag_trailing,
        => true,
        else => false,
    };
}

pub fn resolve(f: *Func, name: []const u8, at: TokenIndex) ?*Binding {
    for (f.bindings.items) |*b| {
        if (at < b.scope_start or at > b.scope_end) continue;
        if (std.mem.eql(u8, b.name, name)) return b;
    }
    return null;
}

pub fn resolveIdent(f: *Func, node: Node.Index) ?*Binding {
    if (f.tree.nodeTag(node) != .identifier) return null;
    const tok = f.tree.nodeMainToken(node);
    return f.resolve(f.tree.tokenSlice(tok), tok);
}

/// The return type is `type`: the function only runs at comptime.
pub fn returnsType(f: *const Func) bool {
    var buf: [1]Node.Index = undefined;
    const proto = f.tree.fullFnProto(&buf, f.proto).?;
    const rt = proto.ast.return_type.unwrap() orelse return false;
    return f.tree.nodeTag(rt) == .identifier and std.mem.eql(u8, f.tree.tokenSlice(f.tree.nodeMainToken(rt)), "type");
}

/// Does the token range of `node` contain an identifier token `name`
/// (not as a field name after `.`)?
pub fn mentions(tree: *const Ast, node: Node.Index, name: []const u8) bool {
    const first = tree.firstToken(node);
    const last = tree.lastToken(node);
    var t = first;
    while (t <= last) : (t += 1) {
        if (tree.tokenTag(t) != .identifier) continue;
        if (t > 0 and tree.tokenTag(t - 1) == .period) continue;
        if (std.mem.eql(u8, tree.tokenSlice(t), name)) return true;
    }
    return false;
}

/// Strip grouping parens.
pub fn ungroup(tree: *const Ast, node: Node.Index) Node.Index {
    var n = node;
    while (tree.nodeTag(n) == .grouped_expression) n = tree.nodeData(n).node_and_token[0];
    return n;
}

pub fn line(tree: *const Ast, tok: TokenIndex) usize {
    return tree.tokenLocation(0, tok).line + 1;
}
