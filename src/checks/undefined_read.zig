//! undefined-read: a `var x: T = undefined;` whose value is read before anything could
//! have written it (Rust E0381).
//!
//!   var x: u32 = undefined;
//!   _ = &x;
//!   return x + 1; // nothing ever wrote `x`
//!
//! Only reported when certain: the first time `x` appears after its declaration is a
//! plain read. Anything that could write it first stops the check: an assignment to
//! `x`, `x.f` or `x[i]`, `&x` (except the `_ = &x;` idiom), slicing `x[..]`, or a method
//! call `x.m()` (which can take `&x` implicitly). A read inside a loop that also writes
//! `x` later isn't reported: the read may only happen on later iterations.
const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Ctx = @import("../Ctx.zig");
const Func = @import("../Func.zig");

pub const name = "undefined-read";

pub fn run(ctx: *Ctx, f: *Func) !void {
    const tree = ctx.tree;
    for (f.bindings.items) |*b| {
        if (b.kind != .local_var or b.is_comptime) continue;
        const init_node = b.init_node.unwrap() orelse continue;
        if (tree.nodeTag(init_node) != .identifier or !std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(init_node)), "undefined")) continue;
        const decl_end = tree.lastToken(init_node);
        const first = firstOccurrence(tree, f, b, decl_end) orelse continue;
        if (!isPlainRead(tree, first)) continue;
        if (writtenLaterInSameLoop(ctx, f, b, first)) continue;
        try ctx.report(first, name, "'{s}' is read here, but nothing has written it since it was declared undefined (line {d})", .{
            b.name, Func.line(tree, b.name_tok),
        });
    }
}

/// The first token after `after` that refers to `b`, skipping uses that neither read nor
/// write its value.
fn firstOccurrence(tree: *const Ast, f: *Func, b: *const Func.Binding, after: Ast.TokenIndex) ?Ast.TokenIndex {
    var t = after + 1;
    while (t <= b.scope_end) : (t += 1) {
        if (!refersTo(tree, f, b, t)) continue;
        // `_ = &x;` silences "never mutated" without writing.
        if (t >= 3 and tree.tokenTag(t - 1) == .ampersand and tree.tokenTag(t - 2) == .equal and
            tree.tokenTag(t - 3) == .identifier and std.mem.eql(u8, tree.tokenSlice(t - 3), "_") and
            tree.tokenTag(t + 1) == .semicolon) continue;
        // `x.len` of an array is comptime-known.
        if (tree.tokenTag(t + 1) == .period and tree.tokenTag(t + 2) == .identifier and
            std.mem.eql(u8, tree.tokenSlice(t + 2), "len") and tree.tokenTag(t + 3) != .equal) continue;
        // `@TypeOf(x)`, `@sizeOf(x)`: only the type.
        if (insideTypeBuiltin(tree, t)) continue;
        // Deferred code runs at scope exit, after later writes.
        if (insideDefer(tree, f, t)) continue;
        return t;
    }
    return null;
}

fn insideTypeBuiltin(tree: *const Ast, t: Ast.TokenIndex) bool {
    if (t < 2 or tree.tokenTag(t - 1) != .l_paren or tree.tokenTag(t - 2) != .builtin) return false;
    const builtin = tree.tokenSlice(t - 2);
    const type_only = [_][]const u8{ "@TypeOf", "@sizeOf", "@alignOf", "@bitSizeOf", "@typeInfo", "@typeName" };
    for (type_only) |s| if (std.mem.eql(u8, builtin, s)) return true;
    return false;
}

/// Token `t` is inside a `defer`/`errdefer` statement of the function.
fn insideDefer(tree: *const Ast, f: *Func, t: Ast.TokenIndex) bool {
    var d = tree.firstToken(f.body);
    while (d < t) : (d += 1) {
        if (tree.tokenTag(d) != .keyword_defer and tree.tokenTag(d) != .keyword_errdefer) continue;
        // The deferred statement ends at the `;` (or `}`) that closes it at depth 0.
        var end = d + 1;
        var depth: usize = 0;
        while (end < tree.tokens.len) : (end += 1) {
            switch (tree.tokenTag(end)) {
                .l_brace, .l_paren, .l_bracket => depth += 1,
                .r_brace, .r_paren, .r_bracket => {
                    if (depth == 0) break;
                    depth -= 1;
                    if (depth == 0 and tree.tokenTag(end) == .r_brace and tree.tokenTag(d + 1) == .l_brace) break;
                },
                .semicolon => if (depth == 0) break,
                else => {},
            }
        }
        if (t > d and t <= end) return true;
    }
    return false;
}

fn refersTo(tree: *const Ast, f: *Func, b: *const Func.Binding, t: Ast.TokenIndex) bool {
    if (tree.tokenTag(t) != .identifier or !std.mem.eql(u8, tree.tokenSlice(t), b.name)) return false;
    if (t > 0 and tree.tokenTag(t - 1) == .period) return false; // a field with the same name
    const r = f.resolve(b.name, t) orelse return false;
    return r == b;
}

/// `x` used as a value: not written (`x = `, `x.f = `, `x[i] = `), not address-taken or
/// sliced, not a method receiver.
fn isPlainRead(tree: *const Ast, t: Ast.TokenIndex) bool {
    if (t > 0 and tree.tokenTag(t - 1) == .ampersand) return false;
    // `@field(x, name) = ...` writes a field.
    if (t >= 2 and tree.tokenTag(t - 1) == .l_paren and tree.tokenTag(t - 2) == .builtin and
        std.mem.eql(u8, tree.tokenSlice(t - 2), "@field")) return false;
    switch (tree.tokenTag(t + 1)) {
        .equal, .l_bracket => return false,
        // Compound assignment reads first, but `x += 1` on undefined is still a read.
        .period => {
            // `x.f`: a read unless it's assigned or called (`x.f = `, `x.m(`).
            if (tree.tokenTag(t + 2) != .identifier) return false; // `x.*`, `x.?`
            return switch (tree.tokenTag(t + 3)) {
                .equal, .l_paren, .l_bracket, .period => false,
                else => true,
            };
        },
        else => return true,
    }
}

/// The read is inside a loop that also mentions `x` elsewhere: on a later iteration the
/// read may come after a write.
fn writtenLaterInSameLoop(ctx: *Ctx, f: *Func, b: *const Func.Binding, read: Ast.TokenIndex) bool {
    const tree = ctx.tree;
    // Find the node for the read token, then any enclosing loop.
    var node: ?Node.Index = null;
    for (0..tree.nodes.len) |i| {
        const n: Node.Index = @fromBackingInt(@as(u32, @intCast(i)));
        if (tree.nodeTag(n) == .identifier and tree.nodeMainToken(n) == read) {
            node = n;
            break;
        }
    }
    var n = node orelse return true;
    while (ctx.parents[@backingInt(n)].unwrap()) |p| : (n = p) {
        if (Func.isContainer(tree.nodeTag(p))) return false;
        // `while`, `for`, and a labeled `switch` (which loops through `continue :label`).
        const labeled_switch = if (tree.fullSwitch(p)) |sw| sw.label_token != null else false;
        if (tree.fullWhile(p) == null and tree.fullFor(p) == null and !labeled_switch) continue;
        var w = tree.firstToken(p);
        while (w <= tree.lastToken(p)) : (w += 1) if (w != read and refersTo(tree, f, b, w)) return true;
    }
    return false;
}
