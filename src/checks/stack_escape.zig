//! stack-escape: returning a pointer/slice into the current stack frame.
const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Ctx = @import("../Ctx.zig");
const Func = @import("../Func.zig");
const walk = @import("../walk.zig");
const types = @import("../types.zig");

pub const name = "stack-escape";
/// Pointers to a block's local used after the block: opt-in, see rules.zig.
const block_rule = "block-escape";
/// Stores of stack or defer-freed memory through a pointer parameter: opt-in, see rules.zig.
const stored_rule = "stored-escape";
pub const reports = [_][]const u8{ name, block_rule, stored_rule };

pub fn run(ctx: *Ctx, f: *Func) !void {
    if (f.returnsType()) return;
    if (comptimeOnly(f)) return;
    // Taint const locals that hold stack addresses; bindings are in source order so
    // earlier taints are visible to later initializers.
    for (f.bindings.items) |*b| {
        if (b.kind != .local_const or b.is_comptime) continue;
        const init_node = b.init_node.unwrap() orelse continue;
        if (stackSource(f, init_node) != null) b.stack_ptr = true;
    }
    try visit(ctx, f, f.body, false);
}

fn visit(ctx: *Ctx, f: *Func, node: Node.Index, in_comptime: bool) !void {
    const tree = ctx.tree;
    const tag = tree.nodeTag(node);
    if (Func.isContainer(tag)) return;
    var ct = in_comptime;
    if (tag == .@"comptime") ct = true;
    if (tag == .@"return" and !ct) {
        if (tree.nodeData(node).opt_node.unwrap()) |operand| {
            if (stackSource(f, operand)) |src| {
                try ctx.report(tree.nodeMainToken(node), name, "returns {s}, which is invalid once '{s}' returns", .{
                    try src.describe(ctx.arena, tree), f.name,
                });
            }
        }
    }
    if (!ct) {
        if (tag == .assign) {
            try blockEscapeByAssign(ctx, f, node);
            try storedThroughParam(ctx, f, node);
        }
        if (tag == .@"break") try blockEscapeByBreak(ctx, f, node);
        var buf: [1]Node.Index = undefined;
        if (tree.fullCall(&buf, node)) |call| {
            try threadGetsLocal(ctx, f, node, call);
            try storedIntoContainer(ctx, f, node, call);
        }
    }
    var it = walk.children(tree, node);
    while (it.next()) |child| try visit(ctx, f, child, ct);
}

/// `outer = &inner;` where `inner` lives in a block `outer` outlives, and `outer` is used
/// after that block ends (Rust E0597).
fn blockEscapeByAssign(ctx: *Ctx, f: *Func, node: Node.Index) !void {
    const tree = ctx.tree;
    const d = tree.nodeData(node).node_and_node;
    const src = stackSource(f, d[1]) orelse return;
    const inner = src.binding orelse return;
    const root = lvalueRoot(tree, d[0]) orelse return;
    const outer = f.resolveIdent(root) orelse return;
    if (outer.scope_end <= inner.scope_end) return;
    const use = firstUseAfter(f, outer, inner.scope_end) orelse return;
    // The use must read what was stored (`x.p` after `x.p = &inner`), not just `x`.
    if (!readsPath(tree, use, d[0])) return;
    if (disjointBranches(ctx, node, use)) return;
    if (restoredByDefer(ctx, inner, d[0])) return;
    try ctx.report(use, block_rule, "'{s}' holds the {s} '{s}' (line {d}, stored at line {d}), which went out of scope at line {d}", .{
        outer.name, src.what, inner.name, Func.line(tree, inner.name_tok), Func.line(tree, tree.nodeMainToken(node)), Func.line(tree, inner.scope_end),
    });
}

/// A `defer <path> = ...;` in the block `inner` lives in puts back what `path` held before
/// the block ends (`defer streams[i] = replaced;`).
fn restoredByDefer(ctx: *Ctx, inner: *const Func.Binding, path: Node.Index) bool {
    const tree = ctx.tree;
    var t = inner.name_tok;
    while (t <= inner.scope_end) : (t += 1) {
        if (tree.tokenTag(t) != .keyword_defer) continue;
        if (readsPath(tree, t + 1, path) and tree.tokenTag(t + 1 + (tree.lastToken(path) - tree.firstToken(path)) + 1) == .equal) return true;
    }
    return false;
}

/// The tokens at `use` start with the tokens of the lvalue `path` (`x.p`, `x.p.q`).
fn readsPath(tree: *const Ast, use: Ast.TokenIndex, path: Node.Index) bool {
    const first = tree.firstToken(path);
    const last = tree.lastToken(path);
    var i: Ast.TokenIndex = 0;
    while (first + i <= last) : (i += 1) {
        if (tree.tokenTag(use + i) != tree.tokenTag(first + i)) return false;
        if (!std.mem.eql(u8, tree.tokenSlice(use + i), tree.tokenSlice(first + i))) return false;
    }
    return true;
}

/// `at` and the token `use` are in different branches of the same `if`/`else`, so the
/// use can't run after `at`.
fn disjointBranches(ctx: *Ctx, at: Node.Index, use: Ast.TokenIndex) bool {
    const tree = ctx.tree;
    var n = at;
    while (ctx.parents[@backingInt(n)].unwrap()) |p| : (n = p) {
        if (Func.isContainer(tree.nodeTag(p))) return false;
        const full = tree.fullIf(p) orelse continue;
        const else_expr = full.ast.else_expr.unwrap() orelse continue;
        const in_then = n == full.ast.then_expr;
        const in_else = n == else_expr;
        const use_in_then = use >= tree.firstToken(full.ast.then_expr) and use <= tree.lastToken(full.ast.then_expr);
        const use_in_else = use >= tree.firstToken(else_expr) and use <= tree.lastToken(else_expr);
        if ((in_then and use_in_else) or (in_else and use_in_then)) return true;
    }
    return false;
}

/// `const p = blk: { const tmp = ...; break :blk &tmp; };` and `p` is used: the block's
/// value points at its own local (Rust E0716).
fn blockEscapeByBreak(ctx: *Ctx, f: *Func, node: Node.Index) !void {
    const tree = ctx.tree;
    const d = tree.nodeData(node).opt_token_and_opt_node;
    const label = d[0].unwrap() orelse return;
    const operand = d[1].unwrap() orelse return;
    const src = stackSource(f, operand) orelse return;
    const inner = src.binding orelse return;
    // The labeled block the break leaves, and the local it initializes.
    var n = node;
    const block = while (ctx.parents[@backingInt(n)].unwrap()) |p| : (n = p) {
        if (Func.isContainer(tree.nodeTag(p))) return;
        var bbuf: [2]Node.Index = undefined;
        if (tree.blockStatements(&bbuf, p) != null) {
            const lbrace = tree.nodeMainToken(p);
            if (lbrace >= 2 and tree.tokenTag(lbrace - 1) == .colon and
                std.mem.eql(u8, tree.tokenSlice(lbrace - 2), tree.tokenSlice(label))) break p;
        }
    } else return;
    // `inner` must be declared inside that block.
    if (inner.name_tok < tree.firstToken(block) or inner.name_tok > tree.lastToken(block)) return;
    const decl = ctx.parents[@backingInt(block)].unwrap() orelse return;
    const v = tree.fullVarDecl(decl) orelse return;
    const local = f.resolve(tree.tokenSlice(v.ast.mut_token + 1), v.ast.mut_token + 1) orelse return;
    const use = firstUseAfter(f, local, tree.lastToken(block)) orelse return;
    try ctx.report(use, block_rule, "'{s}' is the {s} '{s}' (line {d}), which went out of scope when its block ended at line {d}", .{
        local.name, src.what, inner.name, Func.line(tree, inner.name_tok), Func.line(tree, tree.lastToken(block)),
    });
}

/// The first use of `b` after token `after`, or null if it's assigned (`b = ...`) first.
fn firstUseAfter(f: *Func, b: *const Func.Binding, after: Ast.TokenIndex) ?Ast.TokenIndex {
    const tree = f.tree;
    var t = after + 1;
    while (t <= b.scope_end) : (t += 1) {
        if (tree.tokenTag(t) != .identifier or !std.mem.eql(u8, tree.tokenSlice(t), b.name)) continue;
        if (t > 0 and tree.tokenTag(t - 1) == .period) continue; // a field named like it
        const resolved = f.resolve(b.name, t) orelse continue;
        if (resolved != b) continue;
        if (tree.tokenTag(t + 1) == .equal) return null;
        return t;
    }
    return null;
}

/// `std.Thread.spawn(..., .{ &local })` with the thread not joined in this function
/// (Rust E0373): the thread can read `local` after the function returns.
fn threadGetsLocal(ctx: *Ctx, f: *Func, node: Node.Index, call: Ast.full.Call) !void {
    const tree = ctx.tree;
    if (call.ast.params.len != 3) return;
    if (tree.nodeTag(call.ast.fn_expr) != .field_access) return;
    const d = tree.nodeData(call.ast.fn_expr).node_and_token;
    if (!std.mem.eql(u8, tree.tokenSlice(d[1]), "spawn")) return;
    const recv = Func.ungroup(tree, d[0]);
    const recv_name = switch (tree.nodeTag(recv)) {
        .identifier => tree.tokenSlice(tree.nodeMainToken(recv)),
        .field_access => tree.tokenSlice(tree.nodeData(recv).node_and_token[1]),
        else => return,
    };
    if (!std.mem.eql(u8, recv_name, "Thread")) return;
    var ibuf: [2]Node.Index = undefined;
    const tuple = tree.fullArrayInit(&ibuf, call.ast.params[2]) orelse return;
    const src = for (tuple.ast.elements) |e| {
        if (stackSource(f, e)) |s| break s;
    } else return;
    // The handle: `const t = try std.Thread.spawn(...)`. Joined anywhere in the function
    // (a `defer t.join()` included) means the locals outlive the thread.
    var n = node;
    while (ctx.parents[@backingInt(n)].unwrap()) |p| : (n = p) {
        switch (tree.nodeTag(p)) {
            .@"try", .@"catch", .grouped_expression => continue,
            else => {
                if (tree.fullVarDecl(p)) |v| {
                    const handle = tree.tokenSlice(v.ast.mut_token + 1);
                    if (joins(tree, f.body, handle)) return;
                }
                break;
            },
        }
    }
    try ctx.report(tree.firstToken(node), name, "a thread gets {s} but isn't joined in '{s}', so it can use it after '{s}' returns", .{
        try src.describe(ctx.arena, tree), f.name, f.name,
    });
}

/// Methods that keep their argument in the container.
const store_methods = [_][]const u8{
    "append",               "appendAssumeCapacity", "insert",        "insertAssumeCapacity",
    "put",                  "putNoClobber",         "putAssumeCapacity", "putAssumeCapacityNoClobber",
    "fetchPut",             "fetchPutAssumeCapacity",
};

/// `list.append(gpa, x)` / `map.put(gpa, k, v)` into a container reached through a pointer
/// parameter (so it outlives this call), where `x` is stack memory or memory a `defer`
/// here frees (Rust E0521).
fn storedIntoContainer(ctx: *Ctx, f: *Func, node: Node.Index, call: Ast.full.Call) !void {
    const tree = ctx.tree;
    if (tree.nodeTag(call.ast.fn_expr) != .field_access) return;
    const d = tree.nodeData(call.ast.fn_expr).node_and_token;
    const method = tree.tokenSlice(d[1]);
    for (store_methods) |m| {
        if (std.mem.eql(u8, m, method)) break;
    } else return;
    const recv = Func.ungroup(tree, d[0]);
    if (!outlivesCall(f, recv)) return;
    if (cleanedUpByDefer(f, recv)) return;
    for (call.ast.params) |arg| {
        if (try escapingValue(ctx, f, arg)) |why| {
            try ctx.report(tree.firstToken(node), stored_rule, "stores {s} into '{s}', which outlives '{s}'", .{
                why, tree.source[tree.tokenStart(tree.firstToken(recv))..tree.tokenStart(tree.lastToken(recv) + 1)], f.name,
            });
            return;
        }
    }
}

/// `p.field = x` where `p` is a pointer parameter, and `x` is stack memory or memory a
/// `defer` here frees.
fn storedThroughParam(ctx: *Ctx, f: *Func, node: Node.Index) !void {
    const tree = ctx.tree;
    const d = tree.nodeData(node).node_and_node;
    const lhs = Func.ungroup(tree, d[0]);
    if (tree.nodeTag(lhs) != .field_access and tree.nodeTag(lhs) != .array_access and tree.nodeTag(lhs) != .deref) return;
    if (!outlivesCall(f, lhs)) return;
    if (cleanedUpByDefer(f, lhs)) return;
    const why = try escapingValue(ctx, f, d[1]) orelse return;
    try ctx.report(tree.nodeMainToken(node), stored_rule, "stores {s} into '{s}', which outlives '{s}'", .{
        why, tree.source[tree.tokenStart(tree.firstToken(lhs))..tree.tokenStart(tree.lastToken(lhs) + 1)], f.name,
    });
}

/// `node` is memory reached through a pointer parameter: `self.list`, `names`, `p.*.x`.
fn outlivesCall(f: *Func, node: Node.Index) bool {
    const tree = f.tree;
    var n = Func.ungroup(tree, node);
    while (true) {
        switch (tree.nodeTag(n)) {
            .identifier => {
                const b = f.resolveIdent(n) orelse return false;
                if (b.kind != .param) return false;
                const t = b.type_node.unwrap() orelse return false;
                return isPointerType(tree, t);
            },
            .field_access, .unwrap_optional => n = Func.ungroup(tree, tree.nodeData(n).node_and_token[0]),
            .array_access => n = Func.ungroup(tree, tree.nodeData(n).node_and_node[0]),
            .deref => n = Func.ungroup(tree, tree.nodeData(n).node),
            else => return false,
        }
    }
}

/// A `defer` in the function mentions `target` (`defer _ = list.pop();`,
/// `defer self.p = saved;`): the store is undone before the function returns.
fn cleanedUpByDefer(f: *Func, target: Node.Index) bool {
    const tree = f.tree;
    const first = tree.firstToken(target);
    const len = tree.lastToken(target) - first + 1;
    var t = tree.firstToken(f.body);
    const last = tree.lastToken(f.body);
    while (t <= last) : (t += 1) {
        if (tree.tokenTag(t) != .keyword_defer and tree.tokenTag(t) != .keyword_errdefer) continue;
        // Search the deferred statement for the target's tokens.
        var end = t + 1;
        var depth: usize = 0;
        while (end <= last) : (end += 1) {
            switch (tree.tokenTag(end)) {
                .l_brace, .l_paren, .l_bracket => depth += 1,
                .r_brace, .r_paren, .r_bracket => if (depth == 0) break else {
                    depth -= 1;
                },
                .semicolon => if (depth == 0) break,
                else => {},
            }
        }
        var s = t + 1;
        while (s + len <= end + 1) : (s += 1) {
            var match = true;
            for (0..len) |i| {
                const a: Ast.TokenIndex = s + @as(Ast.TokenIndex, @intCast(i));
                const b: Ast.TokenIndex = first + @as(Ast.TokenIndex, @intCast(i));
                if (tree.tokenTag(a) != tree.tokenTag(b) or !std.mem.eql(u8, tree.tokenSlice(a), tree.tokenSlice(b))) {
                    match = false;
                    break;
                }
            }
            if (match) return true;
        }
    }
    return false;
}

/// Why storing `node` somewhere that outlives the function leaves it dangling, or null.
fn escapingValue(ctx: *Ctx, f: *Func, node: Node.Index) !?[]const u8 {
    const tree = ctx.tree;
    if (stackSource(f, node)) |src| {
        return try src.describe(ctx.arena, tree);
    }
    // `tmp` or `tmp[a..b]` where `defer <allocator>.free(tmp)` / `defer tmp.deinit()`.
    var n = Func.ungroup(tree, node);
    if (tree.fullSlice(n)) |s| n = Func.ungroup(tree, s.ast.sliced);
    if (tree.nodeTag(n) != .identifier) return null;
    const b = f.resolveIdent(n) orelse return null;
    if (b.kind == .param) return null;
    const free_tok = deferFrees(f, b) orelse return null;
    // `self.stack = parent_stack; parent_stack = .{};`: ownership moved, so the defer
    // frees the new value, not what was stored.
    if (reassignedAfter(f, b, tree.lastToken(node))) return null;
    return try std.fmt.allocPrint(ctx.arena, "'{s}', which the defer at line {d} frees when '{s}' returns,", .{ b.name, Func.line(tree, free_tok), f.name });
}

/// `b = ...` after token `after`.
fn reassignedAfter(f: *Func, b: *const Func.Binding, after: Ast.TokenIndex) bool {
    const tree = f.tree;
    var t = after + 1;
    while (t + 1 <= b.scope_end) : (t += 1) {
        if (tree.tokenTag(t) == .identifier and std.mem.eql(u8, tree.tokenSlice(t), b.name) and
            tree.tokenTag(t + 1) == .equal and (t == 0 or tree.tokenTag(t - 1) != .period)) return true;
    }
    return false;
}

/// The `defer` that frees `b` (`defer gpa.free(b);`, `defer b.deinit(...)`), if any.
fn deferFrees(f: *Func, b: *const Func.Binding) ?Ast.TokenIndex {
    const tree = f.tree;
    var t = b.name_tok;
    while (t + 4 <= b.scope_end) : (t += 1) {
        if (tree.tokenTag(t) != .keyword_defer) continue;
        // `defer <x>.free(b)` / `defer <x>.destroy(b)`
        var u = t + 1;
        while (tree.tokenTag(u) == .identifier and tree.tokenTag(u + 1) == .period) u += 2;
        if (tree.tokenTag(u) == .identifier and tree.tokenTag(u + 1) == .l_paren and tree.tokenTag(u + 2) == .identifier and
            tree.tokenTag(u + 3) == .r_paren and std.mem.eql(u8, tree.tokenSlice(u + 2), b.name) and
            (std.mem.eql(u8, tree.tokenSlice(u), "free") or std.mem.eql(u8, tree.tokenSlice(u), "destroy"))) return t;
        // `defer b.deinit(...)`
        if (tree.tokenTag(t + 1) == .identifier and std.mem.eql(u8, tree.tokenSlice(t + 1), b.name) and
            tree.tokenTag(t + 2) == .period and std.mem.eql(u8, tree.tokenSlice(t + 3), "deinit")) return t;
    }
    return null;
}

/// `<handle>.join()` somewhere in `node`.
fn joins(tree: *const Ast, node: Node.Index, handle: []const u8) bool {
    var t = tree.firstToken(node);
    const last = tree.lastToken(node);
    while (t + 3 <= last) : (t += 1) {
        if (tree.tokenTag(t) == .identifier and std.mem.eql(u8, tree.tokenSlice(t), handle) and
            tree.tokenTag(t + 1) == .period and std.mem.eql(u8, tree.tokenSlice(t + 2), "join") and
            tree.tokenTag(t + 3) == .l_paren) return true;
    }
    return false;
}

const Source = struct {
    /// The local or parameter whose storage it is; null for a temporary (`&.{ x, y }`).
    binding: ?*Func.Binding,
    what: []const u8,
    /// Where the storage is declared (the binding's name, or the temporary's `&`).
    tok: Ast.TokenIndex,

    fn describe(src: Source, arena: std.mem.Allocator, tree: *const Ast) ![]const u8 {
        if (src.binding) |b| return std.fmt.allocPrint(arena, "the {s} '{s}' (line {d})", .{ src.what, b.name, Func.line(tree, src.tok) });
        return std.fmt.allocPrint(arena, "a pointer to a temporary (line {d})", .{Func.line(tree, src.tok)});
    }
};

/// If evaluating `node` yields a pointer into the stack frame, say which binding.
fn stackSource(f: *Func, node: Node.Index) ?Source {
    const tree = f.tree;
    const n = Func.ungroup(tree, node);
    switch (tree.nodeTag(n)) {
        .address_of => {
            const operand = Func.ungroup(tree, tree.nodeData(n).node);
            // `&.{ x, y }` / `&[_]T{ x }` with a runtime element is a temporary in this
            // frame. All comptime-known, it's promoted to static memory.
            if (isAggregateLiteral(tree.nodeTag(operand))) {
                if (literalIsRuntime(f, operand)) return .{ .binding = null, .tok = tree.nodeMainToken(n), .what = "temporary" };
                return null;
            }
            const root = lvalueRoot(tree, operand) orelse return null;
            const b = f.resolveIdent(root) orelse return null;
            if (!isRuntime(f, b)) return null;
            if (root == operand) return .{ .binding = b, .tok = b.name_tok, .what = if (b.kind == .param) "address of parameter" else "address of local" };
            // `&x.field` / `&x[i]`: only a stack address if every hop is by value.
            if (pathIsByValue(f, b, operand)) return .{ .binding = b, .tok = b.name_tok, .what = "address inside local" };
            return null;
        },
        .slice, .slice_open, .slice_sentinel => {
            const s = tree.fullSlice(n).?;
            const sliced = Func.ungroup(tree, s.ast.sliced);
            const b = f.resolveIdent(sliced) orelse return null;
            if (b.stack_ptr) return .{ .binding = b, .tok = b.name_tok, .what = "slice of stack pointer" };
            if (isRuntime(f, b) and knownArray(f, b)) return .{ .binding = b, .tok = b.name_tok, .what = "slice of local array" };
            return null;
        },
        .identifier => {
            const b = f.resolveIdent(n) orelse return null;
            if (!b.stack_ptr) return null;
            // Report the storage itself, whose scope is what matters, not the alias.
            if (b.init_node.unwrap()) |i| if (stackSource(f, i)) |src| if (src.binding != null) return src;
            return .{ .binding = b, .tok = b.name_tok, .what = "stack pointer held in" };
        },
        .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {
            const builtin = tree.tokenSlice(tree.nodeMainToken(n));
            const passthrough = [_][]const u8{ "@ptrCast", "@alignCast", "@constCast", "@volatileCast", "@as" };
            for (passthrough) |p| {
                if (!std.mem.eql(u8, builtin, p)) continue;
                var buf: [2]Node.Index = undefined;
                const params = tree.builtinCallParams(&buf, n).?;
                if (params.len == 0) return null;
                return stackSource(f, params[params.len - 1]);
            }
            return null;
        },
        // Aggregates holding a stack pointer, and branches yielding one.
        .struct_init_one,
        .struct_init_one_comma,
        .struct_init_dot_two,
        .struct_init_dot_two_comma,
        .struct_init_dot,
        .struct_init_dot_comma,
        .struct_init,
        .struct_init_comma,
        .array_init_one,
        .array_init_one_comma,
        .array_init_dot_two,
        .array_init_dot_two_comma,
        .array_init_dot,
        .array_init_dot_comma,
        .array_init,
        .array_init_comma,
        => {
            var it = walk.children(tree, n);
            var first = true;
            while (it.next()) |child| {
                // Skip the type expression of typed initializers.
                defer first = false;
                if (first and hasTypeExpr(tree.nodeTag(n))) continue;
                if (stackSource(f, child)) |src| return src;
            }
            return null;
        },
        .if_simple, .@"if" => {
            const i = tree.fullIf(n).?;
            if (stackSource(f, i.ast.then_expr)) |src| return src;
            if (i.ast.else_expr.unwrap()) |e| return stackSource(f, e);
            return null;
        },
        .@"orelse", .@"catch" => return stackSource(f, tree.nodeData(n).node_and_node[1]),
        // `bar(&tmp)` where `bar` returns its pointer parameter.
        .call_one, .call_one_comma, .call, .call_comma => {
            var buf: [1]Node.Index = undefined;
            const call = tree.fullCall(&buf, n).?;
            if (retainedStdParam(tree, call.ast.fn_expr)) |i| {
                if (i < call.ast.params.len) if (stackSource(f, call.ast.params[i])) |src| return src;
                return null;
            }
            if (tree.nodeTag(call.ast.fn_expr) != .identifier) return null;
            const i = returnedParam(tree, tree.tokenSlice(tree.nodeMainToken(call.ast.fn_expr))) orelse return null;
            if (i >= call.ast.params.len) return null;
            return stackSource(f, call.ast.params[i]);
        },
        .@"switch", .switch_comma => {
            const s = tree.fullSwitch(n).?;
            for (s.ast.cases) |case| {
                if (stackSource(f, tree.fullSwitchCase(case).?.ast.target_expr)) |src| return src;
            }
            return null;
        },
        else => return null,
    }
}

/// std functions whose result keeps a pointer argument: `Child.init(argv, gpa)` stores
/// `argv`, `FixedBufferAllocator.init(&buf)` allocates from `buf`. Matched on the last
/// two names of the callee (`std.process.Child.init`, `Child.init`); `initBuffer` alone
/// (`.initBuffer(&buf)` is ArrayList's).
const retaining_std = [_]struct { type_name: ?[]const u8, fn_name: []const u8, param: usize }{
    .{ .type_name = "Child", .fn_name = "init", .param = 0 },
    .{ .type_name = "FixedBufferAllocator", .fn_name = "init", .param = 0 },
    .{ .type_name = "Writer", .fn_name = "fixed", .param = 0 },
    .{ .type_name = "Reader", .fn_name = "fixed", .param = 0 },
    .{ .type_name = "io", .fn_name = "fixedBufferStream", .param = 0 },
    .{ .type_name = null, .fn_name = "initBuffer", .param = 0 },
};

fn retainedStdParam(tree: *const Ast, fn_expr: Node.Index) ?usize {
    const fe = Func.ungroup(tree, fn_expr);
    const fn_name, const type_name: ?[]const u8 = switch (tree.nodeTag(fe)) {
        .field_access => blk: {
            const d = tree.nodeData(fe).node_and_token;
            const recv = Func.ungroup(tree, d[0]);
            const tn: ?[]const u8 = switch (tree.nodeTag(recv)) {
                .identifier => tree.tokenSlice(tree.nodeMainToken(recv)),
                .field_access => tree.tokenSlice(tree.nodeData(recv).node_and_token[1]),
                else => null,
            };
            break :blk .{ tree.tokenSlice(d[1]), tn };
        },
        // `.initBuffer(&buf)`: a decl literal.
        .enum_literal => .{ tree.tokenSlice(tree.nodeMainToken(fe)), null },
        else => return null,
    };
    for (retaining_std) |r| {
        if (!std.mem.eql(u8, r.fn_name, fn_name)) continue;
        const want = r.type_name orelse return r.param;
        if (type_name) |t| if (std.mem.eql(u8, t, want)) return r.param;
    }
    return null;
}

/// Per file: function name -> the parameter every one of its `return`s returns as is
/// (`fn bar(x: *const i32) *const i32 { return x; }`). Functions with a name that's
/// defined more than once, or that return anything else, aren't in the map.
var returned_param_file: u64 = 0;
var returned_param: std.StringHashMapUnmanaged(?usize) = .empty;

fn returnedParam(tree: *const Ast, fn_name: []const u8) ?usize {
    if (returned_param_file != Ctx.file_serial) {
        returned_param_file = Ctx.file_serial;
        returned_param.clearRetainingCapacity();
        for (0..tree.nodes.len) |i| {
            const node: Node.Index = @fromBackingInt(@as(u32, @intCast(i)));
            if (tree.nodeTag(node) != .fn_decl) continue;
            var buf: [1]Node.Index = undefined;
            const proto = tree.fullFnProto(&buf, tree.nodeData(node).node_and_node[0]).?;
            const name_tok = proto.name_token orelse continue;
            const gop = returned_param.getOrPut(std.heap.page_allocator, tree.tokenSlice(name_tok)) catch return null;
            gop.value_ptr.* = if (gop.found_existing) null else returnsOnlyParam(tree, proto, tree.nodeData(node).node_and_node[1]);
        }
    }
    return returned_param.get(fn_name) orelse null;
}

fn returnsOnlyParam(tree: *const Ast, proto: Ast.full.FnProto, body: Node.Index) ?usize {
    var result: ?usize = null;
    var t = tree.firstToken(body);
    const last = tree.lastToken(body);
    while (t <= last) : (t += 1) {
        if (tree.tokenTag(t) != .keyword_return) continue;
        // `return <param>;` only.
        if (tree.tokenTag(t + 1) != .identifier or tree.tokenTag(t + 2) != .semicolon) return null;
        const ident = tree.tokenSlice(t + 1);
        var it = proto.iterate(tree);
        var index: usize = 0;
        const i = while (it.next()) |p| : (index += 1) {
            if (p.name_token) |nt| if (std.mem.eql(u8, tree.tokenSlice(nt), ident)) break index;
        } else return null;
        if (result) |r| if (r != i) return null;
        result = i;
    }
    return result;
}

fn hasTypeExpr(tag: Node.Tag) bool {
    return switch (tag) {
        .struct_init_one, .struct_init_one_comma, .struct_init, .struct_init_comma => true,
        .array_init_one, .array_init_one_comma, .array_init, .array_init_comma => true,
        else => false,
    };
}

/// `x`, `x.a.b`, `x[i].c` -> `x`. Stops (null) at derefs: `p.*.x` isn't on our stack.
fn lvalueRoot(tree: *const Ast, node: Node.Index) ?Node.Index {
    var n = node;
    while (true) {
        n = Func.ungroup(tree, n);
        switch (tree.nodeTag(n)) {
            .identifier => return n,
            .field_access => n = tree.nodeData(n).node_and_token[0],
            .array_access => n = tree.nodeData(n).node_and_node[0],
            else => return null,
        }
    }
}

/// An element or field value of the literal is runtime-known. The type expression
/// doesn't count (`&[_]F{}` is empty whatever `F` is).
fn literalIsRuntime(f: *Func, node: Node.Index) bool {
    const tree = f.tree;
    var buf: [2]Node.Index = undefined;
    const values = if (tree.fullStructInit(&buf, node)) |init| init.ast.fields else if (tree.fullArrayInit(&buf, node)) |init| init.ast.elements else return false;
    for (values) |v| if (exprIsRuntime(f, v)) return true;
    return false;
}

fn isAggregateLiteral(tag: Node.Tag) bool {
    return switch (tag) {
        .struct_init_one,
        .struct_init_one_comma,
        .struct_init_dot_two,
        .struct_init_dot_two_comma,
        .struct_init_dot,
        .struct_init_dot_comma,
        .struct_init,
        .struct_init_comma,
        .array_init_one,
        .array_init_one_comma,
        .array_init_dot_two,
        .array_init_dot_two_comma,
        .array_init_dot,
        .array_init_dot_comma,
        .array_init,
        .array_init_comma,
        => true,
        else => false,
    };
}

fn isRuntime(f: *Func, b: *const Func.Binding) bool {
    if (b.is_comptime) return false;
    return switch (b.kind) {
        .param => if (b.type_node.unwrap()) |t| !isIdent(f.tree, t, "type") else true,
        .local_var => true,
        .local_const => if (b.init_node.unwrap()) |i| exprIsRuntime(f, i) else false,
    };
}

/// Conservative: true only if the expression clearly depends on runtime values.
/// comptime-known consts are promoted to static memory, so `&` of them is fine.
fn exprIsRuntime(f: *Func, node: Node.Index) bool {
    const tree = f.tree;
    switch (tree.nodeTag(node)) {
        .call_one, .call_one_comma, .call, .call_comma, .@"try" => return true,
        .identifier => {
            const b = f.resolveIdent(node) orelse return false;
            return isRuntime(f, b);
        },
        .@"comptime" => return false,
        else => {},
    }
    if (Func.isContainer(tree.nodeTag(node))) return false;
    var it = walk.children(tree, node);
    while (it.next()) |child| if (exprIsRuntime(f, child)) return true;
    return false;
}

fn isIdent(tree: *const Ast, node: Node.Index, s: []const u8) bool {
    return tree.nodeTag(node) == .identifier and std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), s);
}

fn isPointerType(tree: *const Ast, node: Node.Index) bool {
    return switch (tree.nodeTag(node)) {
        .ptr_type_aligned, .ptr_type_sentinel, .ptr_type, .ptr_type_bit_range => true,
        .optional_type => isPointerType(tree, tree.nodeData(node).node),
        else => false,
    };
}

fn isArrayType(tree: *const Ast, node: Node.Index) bool {
    return switch (tree.nodeTag(node)) {
        .array_type, .array_type_sentinel => true,
        else => false,
    };
}

/// For `&x.a[i].b`: are `x`, `x.a` and `x.a[i]` all values (not pointers), so the
/// address lands inside `x`'s own storage? Unknown types answer false.
fn pathIsByValue(f: *Func, b: *const Func.Binding, operand: Node.Index) bool {
    const tree = f.tree;
    var steps_buf: [16]Node.Index = undefined;
    var len: usize = 0;
    var n = operand;
    while (true) {
        n = Func.ungroup(tree, n);
        switch (tree.nodeTag(n)) {
            .identifier => break,
            .field_access => {
                if (len == steps_buf.len) return false;
                steps_buf[len] = n;
                len += 1;
                n = tree.nodeData(n).node_and_token[0];
            },
            .array_access => {
                if (len == steps_buf.len) return false;
                steps_buf[len] = n;
                len += 1;
                n = tree.nodeData(n).node_and_node[0];
            },
            else => return false,
        }
    }
    var cur = bindingType(f, b);
    var i = len;
    while (i > 0) {
        i -= 1;
        const step = steps_buf[i];
        const last = i == 0;
        switch (tree.nodeTag(step)) {
            .field_access => {
                const c = switch (cur) {
                    .container => |c| c,
                    else => return false,
                };
                if (!last) cur = types.fieldType(tree, f.parents, c, tree.tokenSlice(tree.nodeData(step).node_and_token[1]));
            },
            .array_access => {
                const a = switch (cur) {
                    .array => |a| a,
                    else => return false,
                };
                if (!last) cur = types.arrayElem(tree, f.parents, a);
            },
            else => unreachable,
        }
    }
    return true;
}

fn bindingType(f: *Func, b: *const Func.Binding) types.Type {
    const tree = f.tree;
    if (b.type_node.unwrap()) |t| return types.resolve(tree, f.parents, t);
    const i = b.init_node.unwrap() orelse return .unknown;
    var buf: [2]Node.Index = undefined;
    if (tree.fullStructInit(&buf, i)) |si| {
        const te = si.ast.type_expr.unwrap() orelse return .unknown;
        return types.resolve(tree, f.parents, te);
    }
    if (tree.fullArrayInit(&buf, i)) |ai| {
        const te = ai.ast.type_expr.unwrap() orelse return .unknown;
        return types.resolve(tree, f.parents, te);
    }
    return .unknown;
}

/// Functions that can only run at comptime may legally return `&local` (the value is
/// interned). Signals: every parameter is comptime, or the body sets an eval branch
/// quota. `inline fn` is never exempt: inlining does not extend a local's lifetime.
fn comptimeOnly(f: *Func) bool {
    const tree = f.tree;
    var buf: [1]Node.Index = undefined;
    const proto = tree.fullFnProto(&buf, f.proto).?;
    if (proto.extern_export_inline_token) |t| if (tree.tokenTag(t) == .keyword_inline) return false;
    var params: usize = 0;
    var comptime_params: usize = 0;
    for (f.bindings.items) |b| {
        if (b.kind != .param) continue;
        params += 1;
        if (b.is_comptime) comptime_params += 1;
    }
    if (params > 0 and params == comptime_params) return true;
    var t = tree.firstToken(f.body);
    const last = tree.lastToken(f.body);
    while (t <= last) : (t += 1) {
        if (tree.tokenTag(t) == .builtin and std.mem.eql(u8, tree.tokenSlice(t), "@setEvalBranchQuota")) return true;
    }
    return false;
}

fn knownArray(f: *Func, b: *const Func.Binding) bool {
    const tree = f.tree;
    if (b.type_node.unwrap()) |t| return isArrayType(tree, t);
    const i = b.init_node.unwrap() orelse return false;
    return switch (tree.nodeTag(i)) {
        .array_init_one, .array_init_one_comma, .array_init, .array_init_comma => blk: {
            var buf: [2]Node.Index = undefined;
            const a = tree.fullArrayInit(&buf, i).?;
            const te = a.ast.type_expr.unwrap() orelse break :blk false;
            break :blk isArrayType(tree, te);
        },
        else => false,
    };
}
