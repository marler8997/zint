//! invalidation: a pointer, slice or iterator into a growable container (ArrayList,
//! HashMap, ArrayHashMap, MultiArrayList, ...) used after an operation that may
//! reallocate that container. This is the core bug class Rust's borrow checker rules out
//! (`let r = &v[0]; v.push(x); use(r)`).
//!
//! Containers are identified syntactically by their access path (`list`, `self.map`).
//! Reallocating calls are found directly (`try self.map.put(...)`) and through same-file
//! helpers: each function gets a summary of which of its parameters' paths it may
//! reallocate (`fn intern(self: *Pool, ...)` reallocates `self.map`), computed to a
//! fixpoint so helpers that call helpers are covered.
const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const TokenIndex = Ast.TokenIndex;
const Ctx = @import("../Ctx.zig");
const Func = @import("../Func.zig");
const walk = @import("../walk.zig");
const types = @import("../types.zig");

pub const name = "invalidation";
/// Findings that depend on another function's summary: the borrow comes from a helper,
/// or a helper is what may reallocate. A restriction (Rust's rule), not a bug claim.
const indirect_rule = "invalidation-indirect";
/// A pointer used after a definite free in the same function: wrong as written.
const uaf_rule = "use-after-free";
pub const reports = [_][]const u8{ uaf_rule, name, indirect_rule };

/// Frees for certain (unlike growth, which needs the capacity to run out), and visible in
/// this function.
fn definiteFree(inv: Inval) bool {
    return !inv.indirect and (std.mem.startsWith(u8, inv.what, ".deinit") or std.mem.startsWith(u8, inv.what, ".clearAndFree"));
}

fn ruleFor(b_indirect: bool, inv: Inval) []const u8 {
    if (b_indirect or inv.indirect) return indirect_rule;
    return if (definiteFree(inv)) uaf_rule else name;
}

/// `x.method(...)` returns a pointer/slice/iterator into `x`'s storage.
const borrow_methods = [_][]const u8{
    "getPtr",                  "getPtrAdapted",               "getPtrContext",           "getKeyPtr",
    "getKeyPtrAdapted",        "getEntry",                    "getEntryAdapted",         "getEntryContext",
    "getOrPut",                "getOrPutAdapted",             "getOrPutContext",         "getOrPutContextAdapted",
    "getOrPutAssumeCapacity",  "getOrPutAssumeCapacityAdapted", "getOrPutValue",         "addOne",
    "addOneAssumeCapacity",    "addManyAsSlice",              "addManyAsArray",          "addManyAsSliceAssumeCapacity",
    "addManyAsArrayAssumeCapacity", "unusedCapacitySlice",     "keys",                    "values",
    "iterator",                "keyIterator",                 "valueIterator",           "items",
    "slice",
};

/// May reallocate when it succeeds; only counted under `try`/`catch` (fallible), which
/// filters out fixed-capacity containers with the same method names.
const grow_methods = [_][]const u8{
    "append",              "appendSlice",            "appendNTimes",        "appendUnalignedSlice",
    "addOne",              "addManyAsSlice",         "addManyAsArray",      "insert",
    "insertSlice",         "replaceRange",           "ensureTotalCapacity", "ensureTotalCapacityPrecise",
    "ensureUnusedCapacity", "resize",                "put",                 "putNoClobber",
    "getOrPut",            "getOrPutAdapted",        "getOrPutContext",     "getOrPutContextAdapted",
    "getOrPutValue",       "fetchPut",               "print",
};

/// Frees the storage outright.
const free_methods = [_][]const u8{ "deinit", "clearAndFree", "shrinkAndFree", "toOwnedSlice", "toOwnedSliceSentinel" };

/// Uses of a borrow that don't touch the pointed-to memory.
const harmless_fields = [_][]const u8{ "len", "found_existing", "index", "capacity" };

fn contains(list: []const []const u8, s: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, s)) return true;
    return false;
}

/// Per-file function summaries.
const FnInfo = struct {
    node: Node.Index,
    name: []const u8,
    container: ?Node.Index,
    params: []const []const u8,
    effects: std.ArrayList(Effect) = .empty,
    /// The function returns a pointer into `<param>.<sub>` (`method` unused).
    returns: ?Effect = null,
};

/// Effect paths deeper than this (`a.b.c`) are dropped to keep summaries finite.
const max_sub_depth = 2;

/// Calling the function may reallocate `<param>.<sub>` (`sub` empty: the param itself).
const Effect = struct { param: u32, sub: []const u8, method: []const u8 };

const File = struct {
    ctx: *Ctx,
    fns: []FnInfo,
    /// Function name -> indices into `fns`.
    by_name: std.StringHashMapUnmanaged(std.ArrayList(u32)) = .empty,

    /// The function `fn_name` in the caller's container, else the only one in the file.
    fn lookup(file: *const File, fn_name: []const u8, from_container: ?Node.Index) ?*const FnInfo {
        const list = file.by_name.get(fn_name) orelse return null;
        for (list.items) |i| if (file.fns[i].container == from_container) return &file.fns[i];
        return if (list.items.len == 1) &file.fns[list.items[0]] else null;
    }
};

/// A reallocating operation on `container`.
const Inval = struct {
    node: Node.Index,
    tok: TokenIndex,
    end: TokenIndex,
    container: []const u8,
    /// What reallocates, for the message: `.put` or `intern()`.
    what: []const u8,
    /// Through another function's summary (reported as `invalidation-indirect`).
    indirect: bool = false,
};

/// A local (or capture) that points into `container` from `decl_end` until `scope_end`.
/// `name` is empty for a `for` loop iterating over the container itself.
const Borrow = struct {
    name: []const u8,
    name_tok: TokenIndex,
    decl_end: TokenIndex,
    scope_end: TokenIndex,
    container: []const u8,
    for_loop: ?Node.Index = null,
    /// The pointer came from a helper's returned-borrow summary.
    indirect: bool = false,
};

pub fn runFile(ctx: *Ctx, fn_nodes: []const Node.Index) !void {
    const tree = ctx.tree;
    const fns = try ctx.arena.alloc(FnInfo, fn_nodes.len);
    for (fn_nodes, fns) |n, *fi| {
        var buf: [1]Node.Index = undefined;
        const proto = tree.fullFnProto(&buf, tree.nodeData(n).node_and_node[0]).?;
        var params: std.ArrayList([]const u8) = .empty;
        var it = proto.iterate(tree);
        while (it.next()) |p| try params.append(ctx.arena, if (p.name_token) |t| tree.tokenSlice(t) else "_");
        fi.* = .{
            .node = n,
            .name = if (proto.name_token) |t| tree.tokenSlice(t) else "",
            .container = types.enclosingContainer(tree, ctx.parents, n),
            .params = params.items,
        };
    }
    var file: File = .{ .ctx = ctx, .fns = fns };
    for (fns, 0..) |fi, i| {
        const gop = try file.by_name.getOrPut(ctx.arena, fi.name);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.append(ctx.arena, @intCast(i));
    }

    // Which functions return a borrow of a parameter's container (`fn addItem(p: *Pool)
    // !*Item { return p.list.addOne(p.gpa); }`). Two rounds cover helper-of-helper.
    for (0..2) |_| for (file.fns) |*fi| {
        if (fi.returns != null) continue;
        var f = try Func.init(ctx.gpa, tree, ctx.parents, fi.node);
        defer f.deinit(ctx.gpa);
        var a: Analysis = .{ .file = &file, .fi = fi, .f = &f };
        try collectBorrows(&a, f.body);
        fi.returns = try returnedBorrow(&a, f.body);
    };

    // Summaries to a fixpoint (bounded: call chains deeper than this are rare).
    var round: usize = 0;
    while (round < 8) : (round += 1) {
        var changed = false;
        for (file.fns) |*fi| {
            var invals: std.ArrayList(Inval) = .empty;
            try collectInvals(&file, fi, tree.nodeData(fi.node).node_and_node[1], &invals);
            for (invals.items) |inv| {
                const root_end = std.mem.findScalar(u8, inv.container, '.') orelse inv.container.len;
                const root = inv.container[0..root_end];
                const pi = for (fi.params, 0..) |p, i| {
                    if (std.mem.eql(u8, p, root)) break i;
                } else continue;
                const sub = if (root_end < inv.container.len) inv.container[root_end + 1 ..] else "";
                // Recursion through `self.parent`/`self.child` would grow paths forever.
                if (std.mem.countScalar(u8, sub, '.') >= max_sub_depth) continue;
                const exists = for (fi.effects.items) |e| {
                    if (e.param == pi and std.mem.eql(u8, e.sub, sub)) break true;
                } else false;
                if (exists) continue;
                try fi.effects.append(ctx.arena, .{ .param = @intCast(pi), .sub = sub, .method = inv.what });
                changed = true;
            }
        }
        if (!changed) break;
    }

    for (file.fns) |*fi| {
        var f = try Func.init(ctx.gpa, tree, ctx.parents, fi.node);
        defer f.deinit(ctx.gpa);
        try analyze(&file, fi, &f);
    }
}

// ---------------------------------------------------------------------------
// Reallocating operations

fn collectInvals(file: *const File, fi: *const FnInfo, node: Node.Index, out: *std.ArrayList(Inval)) !void {
    const ctx = file.ctx;
    const tree = ctx.tree;
    const tag = tree.nodeTag(node);
    if (Func.isContainer(tag)) return;
    // Deferred code runs at scope exit, not where it's written.
    if (tag == .@"defer" or tag == .@"errdefer") return;
    var call_buf: [1]Node.Index = undefined;
    if (tree.fullCall(&call_buf, node)) |call| try callInvals(file, fi, node, call, out);
    var it = walk.children(tree, node);
    while (it.next()) |child| try collectInvals(file, fi, child, out);
}

fn callInvals(file: *const File, fi: *const FnInfo, node: Node.Index, call: Ast.full.Call, out: *std.ArrayList(Inval)) !void {
    const ctx = file.ctx;
    const tree = ctx.tree;
    const fn_expr = call.ast.fn_expr;
    const end = tree.lastToken(node);
    switch (tree.nodeTag(fn_expr)) {
        .field_access => {
            const d = tree.nodeData(fn_expr).node_and_token;
            const method = tree.tokenSlice(d[1]);
            const receiver = d[0];
            if ((contains(&grow_methods, method) and isFallible(ctx, node)) or contains(&free_methods, method)) {
                if (try pathText(ctx, receiver)) |p| try out.append(ctx.arena, .{
                    .node = node,
                    .tok = d[1],
                    .end = end,
                    .container = p,
                    .what = try std.fmt.allocPrint(ctx.arena, ".{s}", .{method}),
                });
            }
            const callee = file.lookup(method, fi.container) orelse return;
            if (callee.effects.items.len == 0) return;
            // `Type.f(a, b)` maps args directly; `value.f(a)` passes `value` as param 0.
            const is_static = tree.nodeTag(receiver) == .identifier and
                std.ascii.isUpper(tree.tokenSlice(tree.nodeMainToken(receiver))[0]);
            const shift: usize = if (is_static) 0 else 1;
            if (callee.params.len != call.ast.params.len + shift) return;
            for (callee.effects.items) |e| {
                const arg = if (e.param < shift) receiver else call.ast.params[e.param - shift];
                try effectInval(ctx, node, d[1], end, callee, e, arg, out);
            }
        },
        .identifier => {
            const tok = tree.nodeMainToken(fn_expr);
            const callee = file.lookup(tree.tokenSlice(tok), fi.container) orelse return;
            if (callee.params.len != call.ast.params.len) return;
            for (callee.effects.items) |e| try effectInval(ctx, node, tok, end, callee, e, call.ast.params[e.param], out);
        },
        else => {},
    }
}

fn effectInval(ctx: *Ctx, node: Node.Index, tok: TokenIndex, end: TokenIndex, callee: *const FnInfo, e: Effect, arg: Node.Index, out: *std.ArrayList(Inval)) !void {
    try out.append(ctx.arena, .{
        .node = node,
        .tok = tok,
        .end = end,
        .container = try mapArg(ctx, e, arg) orelse return,
        .what = try std.fmt.allocPrint(ctx.arena, "{s}() (via {s})", .{ callee.name, e.method }),
        .indirect = true,
    });
}

/// The call is the operand of `try`/`return` or the lhs of `catch`.
fn isFallible(ctx: *Ctx, call_node: Node.Index) bool {
    const tree = ctx.tree;
    var n = call_node;
    while (ctx.parents[@backingInt(n)].unwrap()) |p| {
        switch (tree.nodeTag(p)) {
            .grouped_expression => n = p,
            // `return list.addOne(gpa);` propagates the error union to the caller.
            .@"try", .@"return" => return true,
            .@"catch" => return tree.nodeData(p).node_and_node[0] == n,
            else => return false,
        }
    }
    return false;
}

/// `a`, `a.b.c` as text; null for anything else.
fn pathText(ctx: *Ctx, node: Node.Index) !?[]const u8 {
    const tree = ctx.tree;
    const n = Func.ungroup(tree, node);
    switch (tree.nodeTag(n)) {
        .identifier => return tree.tokenSlice(tree.nodeMainToken(n)),
        .field_access => {
            const d = tree.nodeData(n).node_and_token;
            const lhs = try pathText(ctx, d[0]) orelse return null;
            return try std.fmt.allocPrint(ctx.arena, "{s}.{s}", .{ lhs, tree.tokenSlice(d[1]) });
        },
        else => return null,
    }
}

fn returnedBorrow(a: *Analysis, node: Node.Index) !?Effect {
    const tree = a.file.ctx.tree;
    const tag = tree.nodeTag(node);
    if (Func.isContainer(tag)) return null;
    if (tag == .@"return") if (tree.nodeData(node).opt_node.unwrap()) |operand| {
        if (try borrowOf(a, operand)) |c| {
            const root_end = std.mem.findScalar(u8, c, '.') orelse c.len;
            for (a.fi.params, 0..) |p, i| if (std.mem.eql(u8, p, c[0..root_end])) {
                return .{ .param = @intCast(i), .sub = if (root_end < c.len) c[root_end + 1 ..] else "", .method = "" };
            };
        }
    };
    var it = walk.children(tree, node);
    while (it.next()) |child| if (try returnedBorrow(a, child)) |e| return e;
    return null;
}

/// `container` path for `callee`'s returned borrow at this call, if any.
fn calleeBorrow(a: *Analysis, call: Ast.full.Call) !?[]const u8 {
    const ctx = a.file.ctx;
    const tree = ctx.tree;
    const fn_expr = call.ast.fn_expr;
    switch (tree.nodeTag(fn_expr)) {
        .field_access => {
            const d = tree.nodeData(fn_expr).node_and_token;
            const callee = a.file.lookup(tree.tokenSlice(d[1]), a.fi.container) orelse return null;
            const e = callee.returns orelse return null;
            const is_static = tree.nodeTag(d[0]) == .identifier and
                std.ascii.isUpper(tree.tokenSlice(tree.nodeMainToken(d[0]))[0]);
            const shift: usize = if (is_static) 0 else 1;
            if (callee.params.len != call.ast.params.len + shift) return null;
            return mapArg(ctx, e, if (e.param < shift) d[0] else call.ast.params[e.param - shift]);
        },
        .identifier => {
            const callee = a.file.lookup(tree.tokenSlice(tree.nodeMainToken(fn_expr)), a.fi.container) orelse return null;
            const e = callee.returns orelse return null;
            if (callee.params.len != call.ast.params.len) return null;
            return mapArg(ctx, e, call.ast.params[e.param]);
        },
        else => return null,
    }
}

fn mapArg(ctx: *Ctx, e: Effect, arg: Node.Index) !?[]const u8 {
    const tree = ctx.tree;
    var n = Func.ungroup(tree, arg);
    if (tree.nodeTag(n) == .address_of) n = Func.ungroup(tree, tree.nodeData(n).node);
    const base = try pathText(ctx, n) orelse return null;
    return if (e.sub.len == 0) base else try std.fmt.allocPrint(ctx.arena, "{s}.{s}", .{ base, e.sub });
}

// ---------------------------------------------------------------------------
// Borrows

const Analysis = struct {
    file: *const File,
    fi: *const FnInfo,
    f: *Func,
    borrows: std.ArrayList(Borrow) = .empty,
    /// Identifier nodes in the body by name, each list in token order.
    idents: std.StringHashMapUnmanaged(std.ArrayList(Node.Index)) = .empty,

    fn named(a: *const Analysis, n: []const u8) []const Node.Index {
        return if (a.idents.get(n)) |l| l.items else &.{};
    }

    fn borrowNamed(a: *const Analysis, n: []const u8, at: TokenIndex) ?*const Borrow {
        var i = a.borrows.items.len;
        while (i > 0) {
            i -= 1;
            const b = &a.borrows.items[i];
            if (b.name.len != 0 and at > b.decl_end and at <= b.scope_end and std.mem.eql(u8, b.name, n)) return b;
        }
        return null;
    }
};

fn analyze(file: *const File, fi: *const FnInfo, f: *Func) !void {
    const ctx = file.ctx;
    const tree = ctx.tree;
    var a: Analysis = .{ .file = file, .fi = fi, .f = f };
    try collectBorrows(&a, f.body);
    var invals: std.ArrayList(Inval) = .empty;
    try collectInvals(file, fi, f.body, &invals);

    var aliases: std.ArrayList(Alias) = .empty;
    try collectAliases(&a, f.body, &aliases);
    try addAliasInvals(&a, aliases.items, &invals);
    try returnsFreedByDefer(&a, f.body);
    try usesAfterDeinit(&a, invals.items, aliases.items);

    if (a.borrows.items.len == 0 or invals.items.len == 0) return;

    for (a.borrows.items) |*b| {
        for (invals.items) |inv| {
            if (!std.mem.eql(u8, b.container, inv.container)) continue;
            const rule = ruleFor(b.indirect, inv);
            if (inv.tok <= b.decl_end or inv.tok > b.scope_end) continue;
            if (b.name.len != 0 and supersededBefore(&a, b, inv.tok)) continue;
            if (b.for_loop) |loop| {
                if (exitsBefore(ctx, inv.node, loop, false)) continue;
                try report(ctx, rule, inv.tok, "{s} may reallocate '{s}' while the for loop at line {d} is iterating over it", .{
                    inv.what, b.container, Func.line(tree, tree.firstToken(loop)),
                });
                continue;
            }
            if (resultLocationUse(&a, b, inv)) |use_tok| {
                try report(ctx, rule, use_tok, "'{s}' points into '{s}' (line {d}) and is the destination of this assignment, but {s} on the right-hand side may reallocate it first", .{
                    b.name, b.container, Func.line(tree, b.name_tok), inv.what,
                });
                continue;
            }
            if (try forwardUse(&a, b, inv)) |use_tok| {
                const args = .{ b.name, b.container, Func.line(tree, b.name_tok), inv.what, Func.line(tree, inv.tok) };
                if (definiteFree(inv)) {
                    try report(ctx, rule, use_tok, "'{s}' points into '{s}' (line {d}), but {s} at line {d} frees it before this use", args);
                } else {
                    try report(ctx, rule, use_tok, "'{s}' points into '{s}' (line {d}), but {s} at line {d} may reallocate it before this use", args);
                }
                continue;
            }
            if (loopBackUse(&a, b, inv)) |loop| {
                try report(ctx, rule, inv.tok, "{s} may reallocate '{s}' while '{s}' (line {d}) points into it; '{s}' is used again on the next iteration of the loop at line {d}", .{
                    inv.what, b.container, b.name, Func.line(tree, b.name_tok), b.name, Func.line(tree, tree.firstToken(loop)),
                });
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Copies, defers and deinit

/// `var copy = original;`: two values that share whatever `original` owns (a list's
/// buffer), so freeing or growing one invalidates borrows of the other. Rust calls the
/// copy a move and forbids using `original`; Zig allows it.
const Alias = struct { copy: []const u8, original: []const u8, from: TokenIndex };

fn collectAliases(a: *Analysis, node: Node.Index, out: *std.ArrayList(Alias)) !void {
    const ctx = a.file.ctx;
    const tree = ctx.tree;
    if (Func.isContainer(tree.nodeTag(node))) return;
    if (tree.fullVarDecl(node)) |v| if (v.ast.init_node.unwrap()) |init_node| {
        const i = Func.ungroup(tree, init_node);
        if (tree.nodeTag(i) == .identifier or tree.nodeTag(i) == .field_access) {
            if (try pathText(ctx, i)) |original| {
                try out.append(ctx.arena, .{
                    .copy = tree.tokenSlice(v.ast.mut_token + 1),
                    .original = original,
                    .from = tree.lastToken(node),
                });
            }
        }
    };
    var it = walk.children(tree, node);
    while (it.next()) |child| try collectAliases(a, child, out);
}

/// `path` with its root replaced through an alias active at `tok`, or null.
fn throughAlias(ctx: *Ctx, aliases: []const Alias, path: []const u8, tok: TokenIndex) !?[]const u8 {
    for (aliases) |al| {
        if (tok <= al.from) continue;
        if (try replaceRoot(ctx, path, al.copy, al.original)) |p| return p;
        if (try replaceRoot(ctx, path, al.original, al.copy)) |p| return p;
    }
    return null;
}

fn replaceRoot(ctx: *Ctx, path: []const u8, from: []const u8, to: []const u8) !?[]const u8 {
    if (std.mem.eql(u8, path, from)) return to;
    if (path.len > from.len and std.mem.startsWith(u8, path, from) and path[from.len] == '.')
        return try std.fmt.allocPrint(ctx.arena, "{s}{s}", .{ to, path[from.len..] });
    return null;
}

/// Each reallocation through one copy also reallocates (frees) what the other points to.
fn addAliasInvals(a: *Analysis, aliases: []const Alias, invals: *std.ArrayList(Inval)) !void {
    if (aliases.len == 0) return;
    const ctx = a.file.ctx;
    const n = invals.items.len;
    for (0..n) |i| {
        const inv = invals.items[i];
        if (try throughAlias(ctx, aliases, inv.container, inv.tok)) |other| {
            var copy = inv;
            copy.container = other;
            copy.what = try std.fmt.allocPrint(ctx.arena, "{s} on its copy '{s}'", .{ inv.what, inv.container });
            try invals.append(ctx.arena, copy);
        }
    }
}

/// `return v.items;` where an earlier `defer v.deinit(gpa);` in an enclosing block frees
/// `v` as the function returns (E0515's iterator example, E0713 in Rust).
fn returnsFreedByDefer(a: *Analysis, node: Node.Index) !void {
    const ctx = a.file.ctx;
    const tree = ctx.tree;
    const tag = tree.nodeTag(node);
    if (Func.isContainer(tag)) return;
    if (tag == .@"return") if (tree.nodeData(node).opt_node.unwrap()) |operand| {
        if (try borrowOf(a, operand)) |container| {
            if (try deferFreeing(a, node, container)) |d| {
                try report(ctx, ruleFor(false, d), tree.nodeMainToken(node), "returns a pointer into '{s}', but {s} at line {d} frees it as the function returns", .{
                    container, d.what, Func.line(tree, d.tok),
                });
            }
        }
    };
    var it = walk.children(tree, node);
    while (it.next()) |child| try returnsFreedByDefer(a, child);
}

/// A `defer` before `at` in an enclosing block whose code frees or reallocates
/// `container` (or something containing it).
fn deferFreeing(a: *Analysis, at: Node.Index, container: []const u8) !?Inval {
    const ctx = a.file.ctx;
    const tree = ctx.tree;
    const at_tok = tree.firstToken(at);
    var n = at;
    while (ctx.parents[@backingInt(n)].unwrap()) |p| : (n = p) {
        if (Func.isContainer(tree.nodeTag(p))) return null;
        var buf: [2]Node.Index = undefined;
        const stmts = tree.blockStatements(&buf, p) orelse continue;
        for (stmts) |s| {
            if (tree.firstToken(s) >= at_tok) break;
            if (tree.nodeTag(s) != .@"defer") continue;
            var frees: std.ArrayList(Inval) = .empty;
            try collectInvals(a.file, a.fi, tree.nodeData(s).node, &frees);
            for (frees.items) |f| {
                if (std.mem.eql(u8, f.container, container) or
                    (container.len > f.container.len and std.mem.startsWith(u8, container, f.container) and container[f.container.len] == '.'))
                    return f;
            }
        }
    }
    return null;
}

/// `x.deinit(...)` as a statement, then a later use of `x` (or a copy of it) in the same
/// block before `x` is assigned again: use after free, or a double free.
fn usesAfterDeinit(a: *Analysis, invals: []const Inval, aliases: []const Alias) !void {
    const ctx = a.file.ctx;
    const tree = ctx.tree;
    for (invals) |inv| {
        if (!std.mem.endsWith(u8, inv.what, ".deinit")) continue;
        // Only a deinit that's a statement of a block: its block bounds the search.
        const parent = ctx.parents[@backingInt(inv.node)].unwrap() orelse continue;
        var buf: [2]Node.Index = undefined;
        const stmts = tree.blockStatements(&buf, parent) orelse continue;
        const block_end = tree.lastToken(parent);
        var freed: [2][]const u8 = .{ inv.container, inv.container };
        if (try throughAlias(ctx, aliases, inv.container, inv.tok)) |other| freed[1] = other;
        _ = stmts;
        for (freed) |path| {
            if (try firstUseAfter(a, path, inv.end, block_end)) |use_tok| {
                const via = if (std.mem.eql(u8, path, inv.container)) "" else try std.fmt.allocPrint(ctx.arena, " (through its copy '{s}')", .{inv.container});
                try report(ctx, uaf_rule, use_tok, "'{s}' is used after {s} at line {d} freed it{s}", .{
                    path, inv.what, Func.line(tree, inv.tok), via,
                });
                break;
            }
        }
    }
}

/// The first use of `path` (or a field of it) after `from` up to `to`, unless `path` is
/// assigned first. Code in `defer`/`errdefer` doesn't count: it runs at scope exit.
fn firstUseAfter(a: *Analysis, path: []const u8, from: TokenIndex, to: TokenIndex) !?TokenIndex {
    const ctx = a.file.ctx;
    const tree = ctx.tree;
    const root = path[0 .. std.mem.findScalar(u8, path, '.') orelse path.len];
    for (a.named(root)) |ident| {
        const t = tree.nodeMainToken(ident);
        if (t <= from or t > to) continue;
        if (insideDefer(ctx, ident)) continue;
        // Grow the identifier to the longest path expression it starts (`x.a.b`).
        var top = ident;
        while (ctx.parents[@backingInt(top)].unwrap()) |p| {
            if (tree.nodeTag(p) != .field_access or tree.nodeData(p).node_and_token[0] != top) break;
            const grown = try pathText(ctx, p) orelse break;
            if (grown.len > path.len and !std.mem.startsWith(u8, grown, path)) break;
            top = p;
            if (grown.len >= path.len) break;
        }
        const text = try pathText(ctx, top) orelse continue;
        const covers = std.mem.eql(u8, text, path) or
            (text.len > path.len and std.mem.startsWith(u8, text, path) and text[path.len] == '.');
        if (!covers) continue;
        // `x = ...` or `x.* = ...` makes `x` valid again.
        if (assignedAt(ctx, top) and std.mem.eql(u8, text, path)) return null;
        // Only accesses through the memory `deinit` freed count: `.items`, indexing, or a
        // borrow, grow or free method. Passing `x` to `destroy` or reading a plain field
        // is fine: `deinit` frees what the value owns, not the value.
        if (std.mem.eql(u8, text, path)) {
            const last = tree.lastToken(top);
            if (tree.tokenTag(last + 1) == .l_bracket) return t;
            if (tree.tokenTag(last + 1) == .period and tree.tokenTag(last + 2) == .identifier) {
                if (ownedAccess(tree.tokenSlice(last + 2))) return t;
            }
        } else {
            const rest = text[path.len + 1 ..];
            const field = rest[0 .. std.mem.findScalar(u8, rest, '.') orelse rest.len];
            if (ownedAccess(field)) return t;
        }
    }
    return null;
}

fn ownedAccess(field: []const u8) bool {
    return std.mem.eql(u8, field, "items") or contains(&borrow_methods, field) or
        contains(&grow_methods, field) or contains(&free_methods, field);
}

/// `node` is the target of `node = ...` or `node.* = ...`.
fn assignedAt(ctx: *Ctx, node: Node.Index) bool {
    const tree = ctx.tree;
    var n = node;
    var p = ctx.parents[@backingInt(n)].unwrap() orelse return false;
    if (tree.nodeTag(p) == .deref) {
        n = p;
        p = ctx.parents[@backingInt(n)].unwrap() orelse return false;
    }
    return tree.nodeTag(p) == .assign and tree.nodeData(p).node_and_node[0] == n;
}

fn insideDefer(ctx: *Ctx, node: Node.Index) bool {
    var n = node;
    while (ctx.parents[@backingInt(n)].unwrap()) |p| : (n = p) {
        switch (ctx.tree.nodeTag(p)) {
            .@"defer", .@"errdefer" => return true,
            else => if (Func.isContainer(ctx.tree.nodeTag(p))) return false,
        }
    }
    return false;
}

fn report(ctx: *Ctx, rule: []const u8, tok: TokenIndex, comptime fmt: []const u8, args: anytype) !void {
    for (ctx.diags.items) |d| {
        if (d.tok != tok) continue;
        for (reports) |r| if (std.mem.eql(u8, d.check, r)) return;
    }
    try ctx.report(tok, rule, fmt, args);
}

fn collectBorrows(a: *Analysis, node: Node.Index) !void {
    const ctx = a.file.ctx;
    const tree = ctx.tree;
    const tag = tree.nodeTag(node);
    if (Func.isContainer(tag)) return;
    switch (tag) {
        .identifier => {
            const gop = try a.idents.getOrPut(ctx.arena, tree.tokenSlice(tree.nodeMainToken(node)));
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(ctx.arena, node);
        },
        .local_var_decl, .simple_var_decl, .aligned_var_decl => {
            const v = tree.fullVarDecl(node).?;
            if (v.ast.init_node.unwrap()) |init_node| if (try borrowOf(a, init_node)) |c| {
                const name_tok = v.ast.mut_token + 1;
                const b = a.f.resolve(tree.tokenSlice(name_tok), name_tok).?;
                try a.borrows.append(ctx.arena, .{
                    .name = b.name,
                    .name_tok = name_tok,
                    .decl_end = tree.lastToken(node),
                    .scope_end = b.scope_end,
                    .container = c,
                    .indirect = viaSummary(a, init_node),
                });
            };
        },
        .assign => {
            const d = tree.nodeData(node).node_and_node;
            if (a.f.resolveIdent(d[0])) |b| if (b.kind == .local_var) if (try borrowOf(a, d[1])) |c| {
                try a.borrows.append(ctx.arena, .{
                    .name = b.name,
                    .name_tok = tree.nodeMainToken(d[0]),
                    .decl_end = tree.lastToken(node),
                    .scope_end = b.scope_end,
                    .container = c,
                    .indirect = viaSummary(a, d[1]),
                });
            };
        },
        .if_simple, .@"if" => {
            const full = tree.fullIf(node).?;
            if (full.payload_token) |pt| try captureBorrow(a, full.ast.cond_expr, pt, full.ast.then_expr);
        },
        .while_simple, .while_cont, .@"while" => {
            const full = tree.fullWhile(node).?;
            if (full.payload_token) |pt| try captureBorrow(a, full.ast.cond_expr, pt, full.ast.then_expr);
        },
        .for_simple, .@"for" => {
            const full = tree.fullFor(node).?;
            var t = full.payload_token;
            for (full.ast.inputs) |input| {
                if (tree.tokenTag(t) == .asterisk) t += 1;
                const cap_tok = t;
                t += 1;
                if (tree.tokenTag(t) == .comma) t += 1;
                if (tree.nodeTag(input) == .for_range) continue;
                const c = try borrowOf(a, input) orelse continue;
                try a.borrows.append(ctx.arena, .{
                    .name = "",
                    .name_tok = tree.firstToken(input),
                    .decl_end = tree.lastToken(input),
                    .scope_end = tree.lastToken(full.ast.then_expr),
                    .container = c,
                    .for_loop = node,
                });
                try a.borrows.append(ctx.arena, .{
                    .name = tree.tokenSlice(cap_tok),
                    .name_tok = cap_tok,
                    .decl_end = cap_tok,
                    .scope_end = tree.lastToken(full.ast.then_expr),
                    .container = c,
                });
            }
        },
        else => {},
    }
    var it = walk.children(tree, node);
    while (it.next()) |child| try collectBorrows(a, child);
}

fn captureBorrow(a: *Analysis, cond: Node.Index, payload_tok: TokenIndex, then_expr: Node.Index) !void {
    const ctx = a.file.ctx;
    const tree = ctx.tree;
    const c = try borrowOf(a, cond) orelse return;
    const t = if (tree.tokenTag(payload_tok) == .asterisk) payload_tok + 1 else payload_tok;
    try a.borrows.append(ctx.arena, .{
        .name = tree.tokenSlice(t),
        .name_tok = t,
        .decl_end = t,
        .scope_end = tree.lastToken(then_expr),
        .container = c,
        .indirect = viaSummary(a, cond),
    });
}

/// `node` is (or unwraps to) a call whose pointer comes from a helper's returned-borrow
/// summary, or a borrow that does.
fn viaSummary(a: *Analysis, node: Node.Index) bool {
    const tree = a.file.ctx.tree;
    var n = Func.ungroup(tree, node);
    while (true) switch (tree.nodeTag(n)) {
        .@"try" => n = Func.ungroup(tree, tree.nodeData(n).node),
        .@"orelse", .@"catch" => n = Func.ungroup(tree, tree.nodeData(n).node_and_node[0]),
        .unwrap_optional => n = Func.ungroup(tree, tree.nodeData(n).node_and_token[0]),
        else => break,
    };
    if (tree.nodeTag(n) == .identifier) {
        const tok = tree.nodeMainToken(n);
        const b = a.borrowNamed(tree.tokenSlice(tok), tok) orelse return false;
        return b.indirect;
    }
    var buf: [1]Node.Index = undefined;
    const call = tree.fullCall(&buf, n) orelse return false;
    return (calleeBorrow(a, call) catch null) != null;
}

/// If `node` evaluates to a pointer, slice or iterator into a container's storage,
/// the container's path.
fn borrowOf(a: *Analysis, node: Node.Index) error{OutOfMemory}!?[]const u8 {
    const ctx = a.file.ctx;
    const tree = ctx.tree;
    const n = Func.ungroup(tree, node);
    switch (tree.nodeTag(n)) {
        .@"try" => return borrowOf(a, tree.nodeData(n).node),
        .unwrap_optional => return borrowOf(a, tree.nodeData(n).node_and_token[0]),
        .@"orelse", .@"catch" => return borrowOf(a, tree.nodeData(n).node_and_node[0]),
        .address_of => return indexedStorage(a, tree.nodeData(n).node, false),
        .slice_open, .slice, .slice_sentinel => return indexedStorage(a, tree.fullSlice(n).?.ast.sliced, true),
        .field_access => {
            const d = tree.nodeData(n).node_and_token;
            const field = tree.tokenSlice(d[1]);
            if (std.mem.eql(u8, field, "items")) return pathText(ctx, d[0]);
            if (std.mem.eql(u8, field, "value_ptr") or std.mem.eql(u8, field, "key_ptr")) return borrowOf(a, d[0]);
            return null;
        },
        .identifier => {
            const tok = tree.nodeMainToken(n);
            const b = a.borrowNamed(tree.tokenSlice(tok), tok) orelse return null;
            return b.container;
        },
        else => {
            var buf: [1]Node.Index = undefined;
            const call = tree.fullCall(&buf, n) orelse return null;
            if (try calleeBorrow(a, call)) |c| return c;
            if (tree.nodeTag(call.ast.fn_expr) != .field_access) return null;
            const d = tree.nodeData(call.ast.fn_expr).node_and_token;
            const recv = Func.ungroup(tree, d[0]);
            // Any method on a borrow (`it.next()`) stays a borrow.
            if (tree.nodeTag(recv) == .identifier) {
                const tok = tree.nodeMainToken(recv);
                if (a.borrowNamed(tree.tokenSlice(tok), tok)) |b| return b.container;
            }
            if (!contains(&borrow_methods, tree.tokenSlice(d[1]))) return null;
            return pathText(ctx, recv);
        },
    }
}

/// `&x.items[i].f`, `x.items[a..b]`, `&x.items(.f)[i]`, `&borrow[i]`, `&borrow.f`: storage
/// inside the container. Indexing a *field* of an element (`elem.label[a..]`) is not:
/// the field may be a slice/pointer to memory the container doesn't own.
fn indexedStorage(a: *Analysis, node: Node.Index, indexed_in: bool) error{OutOfMemory}!?[]const u8 {
    const ctx = a.file.ctx;
    const tree = ctx.tree;
    var n = Func.ungroup(tree, node);
    var indexed = indexed_in;
    var field = false;
    var field_after_index = false;
    while (true) {
        switch (tree.nodeTag(n)) {
            .array_access => {
                indexed = true;
                n = Func.ungroup(tree, tree.nodeData(n).node_and_node[0]);
            },
            .unwrap_optional => n = Func.ungroup(tree, tree.nodeData(n).node_and_token[0]),
            .deref => n = Func.ungroup(tree, tree.nodeData(n).node),
            .field_access => {
                const d = tree.nodeData(n).node_and_token;
                if (indexed and std.mem.eql(u8, tree.tokenSlice(d[1]), "items"))
                    return if (field_after_index) null else pathText(ctx, d[0]);
                if (indexed) field_after_index = true;
                field = true;
                n = Func.ungroup(tree, d[0]);
            },
            .identifier => {
                if (field_after_index or !(indexed or field)) return null;
                const tok = tree.nodeMainToken(n);
                const b = a.borrowNamed(tree.tokenSlice(tok), tok) orelse return null;
                return b.container;
            },
            else => {
                if (!indexed or field_after_index) return null;
                var buf: [1]Node.Index = undefined;
                const call = tree.fullCall(&buf, n) orelse return null;
                if (tree.nodeTag(call.ast.fn_expr) != .field_access) return null;
                const d = tree.nodeData(call.ast.fn_expr).node_and_token;
                if (!contains(&borrow_methods, tree.tokenSlice(d[1]))) return null;
                return pathText(ctx, d[0]);
            },
        }
    }
}

// ---------------------------------------------------------------------------
// Uses

/// A use of `b` that reads through it: an identifier node, not `b = ...`, not `b.len`.
fn isUse(tree: *const Ast, ident: Node.Index, b: *const Borrow) bool {
    const t = tree.nodeMainToken(ident);
    if (!std.mem.eql(u8, tree.tokenSlice(t), b.name)) return false;
    if (tree.tokenTag(t + 1) == .equal) return false;
    if (tree.tokenTag(t + 1) == .period and tree.tokenTag(t + 2) == .identifier and
        contains(&harmless_fields, tree.tokenSlice(t + 2))) return false;
    return true;
}

fn reassignedIn(a: *const Analysis, b: *const Borrow, from: TokenIndex, to: TokenIndex) bool {
    const tree = a.file.ctx.tree;
    for (a.named(b.name)) |id| {
        const t = tree.nodeMainToken(id);
        if (t <= from or t >= to) continue;
        if (std.mem.eql(u8, tree.tokenSlice(t), b.name) and tree.tokenTag(t + 1) == .equal) return true;
    }
    return false;
}

/// `b` was reassigned (an assignment to it completed) after it was taken and before
/// `limit`: the borrow taken at `b.decl_end` is dead by then.
/// `last = try list.addOne()` completes after the reallocation it contains.
fn supersededBefore(a: *const Analysis, b: *const Borrow, limit: TokenIndex) bool {
    const ctx = a.file.ctx;
    const tree = ctx.tree;
    for (a.named(b.name)) |id| {
        const t = tree.nodeMainToken(id);
        if (t <= b.decl_end or t >= limit or tree.tokenTag(t + 1) != .equal) continue;
        const asg = ctx.parents[@backingInt(id)].unwrap() orelse continue;
        if (tree.lastToken(asg) < limit) return true;
    }
    return false;
}

fn forwardUse(a: *Analysis, b: *const Borrow, inv: Inval) !?TokenIndex {
    const ctx = a.file.ctx;
    const tree = ctx.tree;
    for (a.named(b.name)) |id| {
        const t = tree.nodeMainToken(id);
        if (t <= inv.end or t > b.scope_end) continue;
        if (!isUse(tree, id, b)) continue;
        if (supersededBefore(a, b, t)) return null;
        const lca = try commonAncestor(ctx, inv.node, id);
        if (lca.disjoint) continue;
        if (exitsBefore(ctx, inv.node, lca.node, true)) continue;
        return t;
    }
    return null;
}

/// `b.* = .{ .x = try realloc() }` / `b.f = try realloc()`: the destination address is
/// computed before the right-hand side runs (result location semantics).
fn resultLocationUse(a: *Analysis, b: *const Borrow, inv: Inval) ?TokenIndex {
    const ctx = a.file.ctx;
    const tree = ctx.tree;
    var n = inv.node;
    while (ctx.parents[@backingInt(n)].unwrap()) |p| : (n = p) {
        switch (tree.nodeTag(p)) {
            .assign => {
                const d = tree.nodeData(p).node_and_node;
                if (d[1] != n) return null;
                for (a.named(b.name)) |id| {
                    const t = tree.nodeMainToken(id);
                    if (t >= tree.firstToken(d[0]) and t <= tree.lastToken(d[0]) and t > b.decl_end and isUse(tree, id, b)) return t;
                }
                return null;
            },
            .block, .block_semicolon, .block_two, .block_two_semicolon => return null,
            else => {},
        }
    }
    return null;
}

/// The innermost enclosing loop of `inv` that started after `b` was taken and mentions
/// `b` (so the next iteration reads it).
fn loopBackUse(a: *Analysis, b: *const Borrow, inv: Inval) ?Node.Index {
    const ctx = a.file.ctx;
    const tree = ctx.tree;
    var n = inv.node;
    while (ctx.parents[@backingInt(n)].unwrap()) |p| : (n = p) {
        if (p == a.f.body) return null;
        switch (tree.nodeTag(p)) {
            .while_simple, .while_cont, .@"while", .for_simple, .@"for" => {},
            else => continue,
        }
        const first = tree.firstToken(p);
        const last = tree.lastToken(p);
        if (first <= b.decl_end or last > b.scope_end) return null;
        if (reassignedIn(a, b, first, last)) return null;
        if (exitsBefore(ctx, inv.node, p, false)) return null;
        for (a.named(b.name)) |id| {
            const t = tree.nodeMainToken(id);
            if (t >= first and t <= last and isUse(tree, id, b)) return p;
        }
    }
    return null;
}

const Lca = struct { node: Node.Index, disjoint: bool };

/// Lowest common ancestor of `x` and `y`, and whether they sit in mutually exclusive
/// branches of an `if` or `switch` there.
fn commonAncestor(ctx: *Ctx, x: Node.Index, y: Node.Index) !Lca {
    const tree = ctx.tree;
    var chain: std.ArrayList(Node.Index) = .empty;
    var n: ?Node.Index = x;
    while (n) |c| : (n = ctx.parents[@backingInt(c)].unwrap()) try chain.append(ctx.arena, c);
    var prev_y = y;
    var cur = y;
    while (true) {
        const idx = std.mem.findScalar(Node.Index, chain.items, cur);
        if (idx) |i| {
            if (i == 0 or cur == y) return .{ .node = cur, .disjoint = false };
            const prev_x = chain.items[i - 1];
            const disjoint = switch (tree.nodeTag(cur)) {
                .if_simple, .@"if" => blk: {
                    const full = tree.fullIf(cur).?;
                    const else_expr = full.ast.else_expr.unwrap() orelse break :blk false;
                    break :blk (prev_x == full.ast.then_expr and prev_y == else_expr) or
                        (prev_y == full.ast.then_expr and prev_x == else_expr);
                },
                .@"switch", .switch_comma => prev_x != prev_y,
                else => false,
            };
            return .{ .node = cur, .disjoint = disjoint };
        }
        prev_y = cur;
        cur = ctx.parents[@backingInt(cur)].unwrap() orelse return .{ .node = cur, .disjoint = false };
    }
}

/// Does control unconditionally leave between `node` and reaching `boundary`'s level?
/// (`return`/`break`/`continue` after it in some enclosing block.)
fn exitsBefore(ctx: *Ctx, node: Node.Index, boundary: Node.Index, allow_continue: bool) bool {
    const tree = ctx.tree;
    var cur = node;
    while (ctx.parents[@backingInt(cur)].unwrap()) |p| : (cur = p) {
        if (p == boundary) return false;
        switch (tree.nodeTag(p)) {
            .@"return", .@"break" => return true,
            .@"continue" => if (allow_continue) return true,
            .block, .block_semicolon, .block_two, .block_two_semicolon => {
                var buf: [2]Node.Index = undefined;
                const stmts = tree.blockStatements(&buf, p).?;
                const i = std.mem.findScalar(Node.Index, stmts, cur) orelse continue;
                for (stmts[i + 1 ..]) |s| if (isTerminator(tree, s, allow_continue)) return true;
            },
            else => {},
        }
    }
    return false;
}

fn isTerminator(tree: *const Ast, s: Node.Index, allow_continue: bool) bool {
    return switch (tree.nodeTag(s)) {
        .@"return", .@"break", .unreachable_literal => true,
        .@"continue" => allow_continue,
        .builtin_call_two, .builtin_call_two_comma => std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(s)), "@panic"),
        else => false,
    };
}
