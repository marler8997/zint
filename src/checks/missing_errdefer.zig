//! missing-errdefer: `const x = try <alloc>` followed by an error exit in the same block
//! with no `defer`/`errdefer` that mentions `x` before it.
const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const TokenIndex = Ast.TokenIndex;
const Ctx = @import("../Ctx.zig");
const Func = @import("../Func.zig");
const walk = @import("../walk.zig");

pub const name = "missing-errdefer";

const Alloc = struct {
    method: []const u8,
    free_fn: []const u8,
    /// `std.mem.Allocator` method: the receiver (or an argument) must look like an
    /// allocator. `cg.alloc(ty)` in a code generator allocates an IR id, not memory.
    interface: bool = true,
};

/// Allocator-interface methods: `allocator.<method>(...)`.
const allocator_methods = [_]Alloc{
    .{ .method = "alloc", .free_fn = "free" },
    .{ .method = "allocSentinel", .free_fn = "free" },
    .{ .method = "alignedAlloc", .free_fn = "free" },
    .{ .method = "create", .free_fn = "destroy" },
    .{ .method = "dupe", .free_fn = "free" },
    .{ .method = "dupeZ", .free_fn = "free" },
    // Free functions / other receivers that return caller-owned memory.
    .{ .method = "allocPrint", .free_fn = "free", .interface = false },
    .{ .method = "allocPrintSentinel", .free_fn = "free", .interface = false },
    .{ .method = "toOwnedSlice", .free_fn = "free", .interface = false },
    .{ .method = "toOwnedSliceSentinel", .free_fn = "free", .interface = false },
    .{ .method = "readFileAlloc", .free_fn = "free", .interface = false },
    .{ .method = "concat", .free_fn = "free", .interface = false },
    .{ .method = "join", .free_fn = "free", .interface = false },
};

/// Allocators that don't need individual frees (arenas, fixed buffers, pools that are
/// torn down as a whole).
const no_free_markers = [_][]const u8{ "arena", "fba", "fixedbuffer", "pool" };

/// Names that suggest an allocator value.
const allocator_markers = [_][]const u8{ "alloc", "gpa" };

pub fn run(ctx: *Ctx, f: *Func) !void {
    if (std.mem.eql(u8, f.name, "main")) return;
    try visit(ctx, f, f.body);
}

fn visit(ctx: *Ctx, f: *Func, node: Node.Index) !void {
    const tree = ctx.tree;
    const tag = tree.nodeTag(node);
    if (Func.isContainer(tag)) return;
    switch (tag) {
        .block, .block_semicolon, .block_two, .block_two_semicolon => {
            var buf: [2]Node.Index = undefined;
            const stmts = tree.blockStatements(&buf, node).?;
            for (stmts, 0..) |stmt, i| try checkStmt(ctx, f, stmts, i, stmt);
        },
        else => {
            var buf: [2]Node.Index = undefined;
            if (tree.fullStructInit(&buf, node)) |init| {
                try checkInit(ctx, f, init.ast.fields);
            } else if (tree.fullArrayInit(&buf, node)) |init| {
                try checkInit(ctx, f, init.ast.elements);
            }
        },
    }
    var it = walk.children(tree, node);
    while (it.next()) |child| try visit(ctx, f, child);
}

fn checkStmt(ctx: *Ctx, f: *Func, stmts: []const Node.Index, i: usize, stmt: Node.Index) !void {
    const tree = ctx.tree;
    const v = tree.fullVarDecl(stmt) orelse return;
    const init_node = v.ast.init_node.unwrap() orelse return;
    const alloc = allocation(f, init_node) orelse return;
    const method = alloc.method;

    const var_name = tree.tokenSlice(v.ast.mut_token + 1);
    for (stmts[i + 1 ..]) |next| {
        const next_tag = tree.nodeTag(next);
        if (next_tag == .@"errdefer" or next_tag == .@"defer") {
            if (Func.mentions(tree, next, var_name)) return;
            continue;
        }
        const exit_tok = errorExit(tree, next);
        const mentioned = Func.mentions(tree, next, var_name);
        if (exit_tok) |et| {
            // Manual cleanup on the error path: `if (bad) { gpa.free(x); return error.X; }`.
            if (mentioned and freesInside(tree, next)) continue;
            try ctx.report(v.ast.mut_token + 1, name, "'{s}' (from .{s}) leaks if the error exit at line {d} is taken; add `errdefer <allocator>.{s}({s});`", .{
                var_name, method, Func.line(tree, et), alloc.free_fn, var_name,
            });
            return;
        }
        if (mentioned and !writesInto(tree, next, var_name)) return; // moved/stored: ownership unclear
    }
}

/// `try <alloc>(...)` that returns memory the caller must free, or null.
fn allocation(f: *Func, node: Node.Index) ?Alloc {
    const tree = f.tree;
    if (tree.nodeTag(node) != .@"try") return null;
    const call_node = Func.ungroup(tree, tree.nodeData(node).node);
    var call_buf: [1]Node.Index = undefined;
    const call = tree.fullCall(&call_buf, call_node) orelse return null;
    if (tree.nodeTag(call.ast.fn_expr) != .field_access) return null;
    const method = tree.tokenSlice(tree.nodeData(call.ast.fn_expr).node_and_token[1]);
    const alloc = for (allocator_methods) |a| {
        if (std.mem.eql(u8, a.method, method)) break a;
    } else return null;
    if (alloc.interface and !looksLikeAllocatorCall(tree, call)) return null;
    if (usesNoFreeAllocator(f, call_node)) return null;
    return alloc;
}

/// A struct or tuple initializer evaluates its fields in order, so an allocation in one
/// field leaks if a later field's `try` fails:
///
///   return .{
///       .out = try out.toOwnedSlice(gpa),
///       .term = try child.wait(io), // `.out` leaks if this fails
///   };
fn checkInit(ctx: *Ctx, f: *Func, fields: []const Node.Index) !void {
    const tree = ctx.tree;
    for (fields, 0..) |field, i| {
        const alloc = allocation(f, field) orelse continue;
        for (fields[i + 1 ..]) |later| {
            const et = errorExit(tree, later) orelse continue;
            try ctx.report(tree.firstToken(field), name, "this .{s} result leaks if the error exit at line {d}, later in the same initializer, is taken; allocate it before the initializer and add `errdefer <allocator>.{s}(...)`", .{
                alloc.method, Func.line(tree, et), alloc.free_fn,
            });
            return;
        }
    }
}

/// First token of an error exit inside `node`: `try`, `return error.X`, or
/// `catch |e| ... return e`. `try testing.expect...` doesn't count: a leak on a failed
/// test assertion is noise.
fn errorExit(tree: *const Ast, node: Node.Index) ?TokenIndex {
    const first = tree.firstToken(node);
    const last = tree.lastToken(node);
    var capture: ?[]const u8 = null;
    var t = first;
    while (t <= last) : (t += 1) {
        switch (tree.tokenTag(t)) {
            .keyword_try => if (!isTestingCall(tree, t + 1)) return t,
            .keyword_catch => if (t + 3 <= last and tree.tokenTag(t + 1) == .pipe and tree.tokenTag(t + 2) == .identifier) {
                capture = tree.tokenSlice(t + 2);
            },
            .keyword_return => if (t + 1 <= last) switch (tree.tokenTag(t + 1)) {
                .keyword_error => return t,
                .identifier => if (capture) |c| if (std.mem.eql(u8, c, tree.tokenSlice(t + 1))) return t,
                else => {},
            },
            else => {},
        }
    }
    return null;
}

fn freesInside(tree: *const Ast, node: Node.Index) bool {
    const first = tree.firstToken(node);
    const last = tree.lastToken(node);
    var t = first;
    while (t < last) : (t += 1) {
        if (tree.tokenTag(t) != .identifier or tree.tokenTag(t + 1) != .l_paren) continue;
        const s = tree.tokenSlice(t);
        if (std.mem.eql(u8, s, "free") or std.mem.eql(u8, s, "destroy") or std.mem.eql(u8, s, "deinit")) return true;
    }
    return false;
}

/// `x[i] = ...`, `x.* = ...`, `x.f = ...`, `@memcpy(x, ...)`, `@memset(x, ...)` with `x`
/// not appearing elsewhere: writes into the allocation, no ownership change.
fn writesInto(tree: *const Ast, node: Node.Index, var_name: []const u8) bool {
    switch (tree.nodeTag(node)) {
        .assign => {
            const d = tree.nodeData(node).node_and_node;
            return tree.nodeTag(d[0]) != .identifier and Func.mentions(tree, d[0], var_name) and !Func.mentions(tree, d[1], var_name);
        },
        .builtin_call_two, .builtin_call_two_comma => {
            const b = tree.tokenSlice(tree.nodeMainToken(node));
            if (!std.mem.eql(u8, b, "@memcpy") and !std.mem.eql(u8, b, "@memset")) return false;
            var buf: [2]Node.Index = undefined;
            const params = tree.builtinCallParams(&buf, node).?;
            return params.len == 2 and !Func.mentions(tree, params[1], var_name);
        },
        else => return false,
    }
}

fn usesNoFreeAllocator(f: *Func, call_node: Node.Index) bool {
    const tree = f.tree;
    const first = tree.firstToken(call_node);
    const last = tree.lastToken(call_node);
    var t = first;
    while (t <= last) : (t += 1) {
        if (tree.tokenTag(t) != .identifier) continue;
        const s = tree.tokenSlice(t);
        if (hasNoFreeMarker(s)) return true;
        // `b.allocator` (std.Build) is arena-backed; build graphs are never freed.
        if (std.mem.eql(u8, s, "b") and t + 2 <= last and tree.tokenTag(t + 1) == .period and
            std.mem.eql(u8, tree.tokenSlice(t + 2), "allocator")) return true;
        const b = f.resolve(s, t) orelse continue;
        if (b.init_node.unwrap()) |i| if (hasNoFreeMarker(tree.getNodeSource(i))) return true;
    }
    return false;
}

fn hasNoFreeMarker(s: []const u8) bool {
    for (no_free_markers) |m| if (std.ascii.findIgnoreCase(s, m) != null) return true;
    return false;
}

/// `testing.` or `std.testing.` starting at token `t`.
fn isTestingCall(tree: *const Ast, t: TokenIndex) bool {
    if (t + 2 >= tree.tokens.len) return false;
    if (tree.tokenTag(t) != .identifier) return false;
    if (std.mem.eql(u8, tree.tokenSlice(t), "testing")) return true;
    return std.mem.eql(u8, tree.tokenSlice(t), "std") and tree.tokenTag(t + 1) == .period and
        tree.tokenTag(t + 2) == .identifier and std.mem.eql(u8, tree.tokenSlice(t + 2), "testing");
}

/// The receiver's last name component, or some argument, looks like an allocator.
fn looksLikeAllocatorCall(tree: *const Ast, call: Ast.full.Call) bool {
    const receiver = tree.nodeData(call.ast.fn_expr).node_and_token[0];
    if (lastNameLooksLikeAllocator(tree, receiver)) return true;
    for (call.ast.params) |arg| if (lastNameLooksLikeAllocator(tree, arg)) return true;
    return false;
}

fn lastNameLooksLikeAllocator(tree: *const Ast, node: Node.Index) bool {
    const n = Func.ungroup(tree, node);
    const name_tok = switch (tree.nodeTag(n)) {
        .identifier => tree.nodeMainToken(n),
        .field_access => tree.nodeData(n).node_and_token[1],
        // `arena.allocator()`, `std.heap.page_allocator`, ...
        .call_one, .call_one_comma => return true,
        else => return false,
    };
    const s = tree.tokenSlice(name_tok);
    for (allocator_markers) |m| if (std.ascii.findIgnoreCase(s, m) != null) return true;
    return false;
}
