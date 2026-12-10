//! stale-payload: a pointer to an optional's payload or a tagged union's field, used after
//! the value is set to null or to another field (Rust E0506).
//!
//!   const rect = &shape.rect;
//!   shape.* = .{ .circle = 1.5 };
//!   rect.w // reads the inactive field
//!
//! Only reported when it's certain: the reassignment is a later statement of the same
//! block as the pointer, and it's a literal (`null`/`undefined` for an optional, a
//! different field for a union). Assigning a new non-null value to an optional, or the
//! same field to a union, updates the payload in place and is fine.
const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Ctx = @import("../Ctx.zig");
const Func = @import("../Func.zig");
const types = @import("../types.zig");
const walk = @import("../walk.zig");

pub const name = "stale-payload";

pub fn run(ctx: *Ctx, f: *Func) !void {
    try visit(ctx, f, f.body);
}

fn visit(ctx: *Ctx, f: *Func, node: Node.Index) !void {
    const tree = ctx.tree;
    if (Func.isContainer(tree.nodeTag(node))) return;
    var buf: [2]Node.Index = undefined;
    if (tree.blockStatements(&buf, node)) |stmts| {
        for (stmts, 0..) |stmt, i| try checkDecl(ctx, f, stmts, i, stmt);
    }
    var it = walk.children(tree, node);
    while (it.next()) |child| try visit(ctx, f, child);
}

const Payload = struct {
    /// The value whose payload is borrowed, as source text without a trailing `.*`.
    value: []const u8,
    /// `null` for an optional's payload, else the union field.
    field: ?[]const u8,
};

fn checkDecl(ctx: *Ctx, f: *Func, stmts: []const Node.Index, i: usize, stmt: Node.Index) !void {
    const tree = ctx.tree;
    const v = tree.fullVarDecl(stmt) orelse return;
    const init_node = v.ast.init_node.unwrap() orelse return;
    const payload = payloadOf(f, init_node) orelse return;
    const ptr_tok = v.ast.mut_token + 1;
    const ptr = f.resolve(tree.tokenSlice(ptr_tok), ptr_tok) orelse return;
    for (stmts[i + 1 ..], i + 1..) |later, j| {
        if (tree.nodeTag(later) != .assign) continue;
        const d = tree.nodeData(later).node_and_node;
        if (!std.mem.eql(u8, valueText(tree, d[0]), payload.value)) continue;
        const what = killsPayload(tree, payload, d[1]) orelse continue;
        // The first use of the pointer in the statements after the reassignment.
        for (stmts[j + 1 ..]) |after| {
            const use = firstUse(tree, f, ptr, after) orelse continue;
            try ctx.report(use, name, "'{s}' points to the {s} of '{s}' (line {d}), but line {d} set '{s}' to {s}", .{
                ptr.name,
                if (payload.field) |fld| try std.fmt.allocPrint(ctx.arena, "'{s}' field", .{fld}) else "payload",
                payload.value,
                Func.line(tree, ptr_tok),
                Func.line(tree, tree.nodeMainToken(later)),
                payload.value,
                what,
            });
            return;
        }
        return;
    }
}

/// `&x.?`, `&x.*.?` (an optional's payload), or `&x.field` / `&x.*.field` where `x` is a
/// tagged union declared in this file.
fn payloadOf(f: *Func, node: Node.Index) ?Payload {
    const tree = f.tree;
    const n = Func.ungroup(tree, node);
    if (tree.nodeTag(n) != .address_of) return null;
    const operand = Func.ungroup(tree, tree.nodeData(n).node);
    switch (tree.nodeTag(operand)) {
        .unwrap_optional => {
            const value = tree.nodeData(operand).node_and_token[0];
            if (!isPath(tree, value)) return null;
            return .{ .value = valueText(tree, value), .field = null };
        },
        .field_access => {
            const d = tree.nodeData(operand).node_and_token;
            if (!isPath(tree, d[0]) or !isTaggedUnion(f, d[0])) return null;
            return .{ .value = valueText(tree, d[0]), .field = tree.tokenSlice(d[1]) };
        },
        else => return null,
    }
}

/// What the assignment's right-hand side does to the payload, if it certainly kills it.
fn killsPayload(tree: *const Ast, payload: Payload, rhs: Node.Index) ?[]const u8 {
    const r = Func.ungroup(tree, rhs);
    if (tree.nodeTag(r) == .identifier and std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(r)), "undefined")) return "undefined";
    const field = payload.field orelse {
        if (tree.nodeTag(r) == .identifier and std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(r)), "null")) return "null";
        return null;
    };
    // `.other` (a void field) or `.{ .other = ... }`.
    const new_field = switch (tree.nodeTag(r)) {
        .enum_literal => tree.tokenSlice(tree.nodeMainToken(r)),
        else => blk: {
            var buf: [2]Node.Index = undefined;
            const init = tree.fullStructInit(&buf, r) orelse return null;
            if (init.ast.type_expr != .none or init.ast.fields.len != 1) return null;
            break :blk tree.tokenSlice(tree.firstToken(init.ast.fields[0]) - 2);
        },
    };
    if (std.mem.eql(u8, new_field, field)) return null;
    return "another field";
}

/// `x`, `x.y`, `x.*`, `x.y.*`: a place, not a computation.
fn isPath(tree: *const Ast, node: Node.Index) bool {
    var n = Func.ungroup(tree, node);
    while (true) switch (tree.nodeTag(n)) {
        .identifier => return true,
        .field_access => n = Func.ungroup(tree, tree.nodeData(n).node_and_token[0]),
        .deref => n = Func.ungroup(tree, tree.nodeData(n).node),
        else => return false,
    };
}

/// Source text of a place, without a trailing `.*` (`s.*` and `s` name the same value
/// when `s` is a pointer to it).
fn valueText(tree: *const Ast, node: Node.Index) []const u8 {
    const n = Func.ungroup(tree, node);
    const text = tree.source[tree.tokenStart(tree.firstToken(n))..tree.tokenStart(tree.lastToken(n) + 1)];
    const trimmed = std.mem.trimEnd(u8, text, " \t\r\n");
    return if (std.mem.endsWith(u8, trimmed, ".*")) trimmed[0 .. trimmed.len - 2] else trimmed;
}

/// `node` is `x` or `x.*`, where `x` is a parameter or local whose type is a tagged union
/// declared in this file (or a pointer to one).
fn isTaggedUnion(f: *Func, node: Node.Index) bool {
    const tree = f.tree;
    var n = Func.ungroup(tree, node);
    if (tree.nodeTag(n) == .deref) n = Func.ungroup(tree, tree.nodeData(n).node);
    if (tree.nodeTag(n) != .identifier) return false;
    const b = f.resolveIdent(n) orelse return false;
    var t = b.type_node.unwrap() orelse return false;
    if (tree.fullPtrType(t)) |p| t = p.ast.child_type;
    const c = switch (types.resolve(tree, f.parents, t)) {
        .container => |c| c,
        else => return false,
    };
    return switch (tree.nodeTag(c)) {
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

/// The first use of `ptr` inside `node`, unless `ptr` is assigned again first.
fn firstUse(tree: *const Ast, f: *Func, ptr: *const Func.Binding, node: Node.Index) ?Ast.TokenIndex {
    var t = tree.firstToken(node);
    const last = tree.lastToken(node);
    while (t <= last) : (t += 1) {
        if (tree.tokenTag(t) != .identifier or !std.mem.eql(u8, tree.tokenSlice(t), ptr.name)) continue;
        if (t > 0 and tree.tokenTag(t - 1) == .period) continue;
        if ((f.resolve(ptr.name, t) orelse continue) != ptr) continue;
        if (tree.tokenTag(t + 1) == .equal) return null;
        return t;
    }
    return null;
}
