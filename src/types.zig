//! Lightweight, same-file type resolution on the AST.
//!
//! Resolves type expressions like `Self`, `@This()`, `Foo`, `Foo.Bar`, `[N]T`, `*T`, and
//! aliases (`const Slice = []T;`) by searching enclosing containers lexically. Anything
//! that leaves the file (`@import`), depends on comptime parameters, or calls a type
//! function resolves to `.unknown`. Callers must treat `.unknown` as "stay quiet".
const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Func = @import("Func.zig");

pub const Type = union(enum) {
    unknown,
    pointer, // single/many/slice/C pointer, optional pointer
    array: Node.Index, // array_type node
    container: Node.Index, // struct/union/enum container decl node
    value, // primitive by-value type (ints, floats, bool, ...)
};

const max_depth = 16;

/// Resolve the type expression `node`, looking up names lexically from `node`.
pub fn resolve(tree: *const Ast, parents: []const Node.OptionalIndex, node: Node.Index) Type {
    return resolveDepth(tree, parents, node, 0);
}

fn resolveDepth(tree: *const Ast, parents: []const Node.OptionalIndex, node: Node.Index, depth: usize) Type {
    if (depth > max_depth) return .unknown;
    const n = Func.ungroup(tree, node);
    switch (tree.nodeTag(n)) {
        .ptr_type_aligned, .ptr_type_sentinel, .ptr_type, .ptr_type_bit_range => return .pointer,
        .optional_type => return switch (resolveDepth(tree, parents, tree.nodeData(n).node, depth + 1)) {
            .pointer => .pointer,
            .unknown => .unknown,
            // `?T` for value T is stored inline; but we don't model field access through it.
            else => .value,
        },
        .array_type, .array_type_sentinel => return .{ .array = n },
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
        => return .{ .container = n },
        .builtin_call_two, .builtin_call_two_comma => {
            if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(n)), "@This")) return .unknown;
            const c = enclosingContainer(tree, parents, n) orelse return .unknown;
            return .{ .container = c };
        },
        .identifier => {
            const name = tree.tokenSlice(tree.nodeMainToken(n));
            if (isPrimitive(name)) return .value;
            const decl = lookupDecl(tree, parents, n, name) orelse return .unknown;
            const init_node = tree.fullVarDecl(decl).?.ast.init_node.unwrap() orelse return .unknown;
            return resolveDepth(tree, parents, init_node, depth + 1);
        },
        .field_access => {
            // `Outer.Inner`: resolve Outer to a container, then find decl Inner in it.
            const d = tree.nodeData(n).node_and_token;
            const outer = resolveDepth(tree, parents, d[0], depth + 1);
            const c = switch (outer) {
                .container => |c| c,
                else => return .unknown,
            };
            const decl = memberDecl(tree, c, tree.tokenSlice(d[1])) orelse return .unknown;
            const init_node = tree.fullVarDecl(decl).?.ast.init_node.unwrap() orelse return .unknown;
            return resolveDepth(tree, parents, init_node, depth + 1);
        },
        else => return .unknown,
    }
}

/// The type of field `name` of container `c`, or unknown.
pub fn fieldType(tree: *const Ast, parents: []const Node.OptionalIndex, c: Node.Index, name: []const u8) Type {
    var buf: [2]Node.Index = undefined;
    const decl = tree.fullContainerDecl(&buf, c).?;
    // Only structs/unions have fields we can address; enums/opaques don't.
    switch (tree.tokenTag(decl.ast.main_token)) {
        .keyword_struct, .keyword_union => {},
        else => return .unknown,
    }
    for (decl.ast.members) |m| {
        const f = tree.fullContainerField(m) orelse continue;
        if (f.ast.tuple_like) continue;
        if (!std.mem.eql(u8, tree.tokenSlice(f.ast.main_token), name)) continue;
        const te = f.ast.type_expr.unwrap() orelse return .unknown;
        return resolve(tree, parents, te);
    }
    return .unknown;
}

pub fn arrayElem(tree: *const Ast, parents: []const Node.OptionalIndex, array: Node.Index) Type {
    return resolve(tree, parents, tree.fullArrayType(array).?.ast.elem_type);
}

pub fn enclosingContainer(tree: *const Ast, parents: []const Node.OptionalIndex, node: Node.Index) ?Node.Index {
    var n = node;
    while (parents[@backingInt(n)].unwrap()) |p| {
        if (p == .root or Func.isContainer(tree.nodeTag(p))) return p;
        n = p;
    }
    return null;
}

fn lookupDecl(tree: *const Ast, parents: []const Node.OptionalIndex, from: Node.Index, name: []const u8) ?Node.Index {
    var n = from;
    while (enclosingContainer(tree, parents, n)) |c| {
        if (memberDecl(tree, c, name)) |d| return d;
        if (c == .root) return null;
        n = c;
    }
    return null;
}

fn memberDecl(tree: *const Ast, c: Node.Index, name: []const u8) ?Node.Index {
    // `buf` may back `members`, so it must outlive the loop (declaring it inside an
    // `else blk: {}` would be a block-scoped stack escape: an idea for a future check).
    var buf: [2]Node.Index = undefined;
    const members = if (c == .root) tree.rootDecls() else tree.fullContainerDecl(&buf, c).?.ast.members;
    for (members) |m| if (declNamed(tree, m, name)) return m;
    return null;
}

fn declNamed(tree: *const Ast, m: Node.Index, name: []const u8) bool {
    const v = tree.fullVarDecl(m) orelse return false;
    return std.mem.eql(u8, tree.tokenSlice(v.ast.mut_token + 1), name);
}

fn isPrimitive(name: []const u8) bool {
    const prims = [_][]const u8{ "bool", "usize", "isize", "f16", "f32", "f64", "f80", "f128", "c_int", "c_uint", "c_long", "c_ulong", "c_char", "c_short", "c_ushort", "c_longlong", "c_ulonglong", "comptime_int", "comptime_float" };
    for (prims) |p| if (std.mem.eql(u8, name, p)) return true;
    if (name.len >= 2 and (name[0] == 'u' or name[0] == 'i')) {
        for (name[1..]) |ch| if (!std.ascii.isDigit(ch)) return false;
        return true;
    }
    return false;
}

/// Parent of every node (root's parent is none).
pub fn computeParents(gpa: std.mem.Allocator, tree: *const Ast) ![]Node.OptionalIndex {
    const walk = @import("walk.zig");
    const parents = try gpa.alloc(Node.OptionalIndex, tree.nodes.len);
    errdefer gpa.free(parents);
    @memset(parents, .none);
    var stack: std.ArrayList(Node.Index) = .empty;
    defer stack.deinit(gpa);
    try stack.append(gpa, .root);
    while (stack.pop()) |node| {
        var it = walk.children(tree, node);
        while (it.next()) |child| {
            parents[@backingInt(child)] = node.toOptional();
            try stack.append(gpa, child);
        }
    }
    return parents;
}
