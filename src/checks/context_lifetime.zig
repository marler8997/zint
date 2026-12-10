//! context-lifetime: `self` handed to something that keeps it after the call returns
//! (a listener's data pointer, a thread's arguments) must be taken back in the type's
//! `deinit`. Otherwise the listener can fire, or the thread can keep running, after
//! `self` is freed. This is the check Rust gets from `'static` bounds on stored callbacks
//! and `thread::spawn`.
//!
//!   const registry = try display.getRegistry();
//!   registry.setListener(*Globals, registryListener, self); // `registry` keeps `self`
//!   ...
//!   pub fn deinit(self: *Globals) void {
//!       self.alloc.destroy(self); // `registry` is never destroyed
//!   }
//!
//! Only types with a `deinit` in the same container are checked.
const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const TokenIndex = Ast.TokenIndex;
const Ctx = @import("../Ctx.zig");
const Func = @import("../Func.zig");
const types = @import("../types.zig");
const walk = @import("../walk.zig");

pub const name = "context-lifetime";

/// Methods that take a listener back: destroying the object it's registered on, or
/// removing the listener.
const listener_teardown = [_][]const u8{ "destroy", "deinit", "release", "removeListener", "remove", "disconnect" };
const thread_teardown = [_][]const u8{"join"};

const Kind = enum { listener, thread };

const Registration = struct {
    kind: Kind,
    /// The pointer handed over: the function's `self` parameter, or a local from
    /// `alloc.create(...)` in an `init`.
    context: []const u8,
    call: Node.Index,
    /// The object that keeps `self`: the listener's receiver, or the spawned thread.
    holder: []const u8,
    owner: Owner,
};

/// How the holder is reachable from `self`, so `deinit` can take it back.
const Owner = union(enum) {
    /// `self.<path>`
    field: []const u8,
    /// An element of a container in `self` (`const v = self.get(tag)`), which `deinit`
    /// can only take back in a loop.
    element,
    /// A local thread joined in the same function: scoped, nothing for `deinit` to do.
    scoped,
    /// Not stored anywhere `deinit` can reach.
    unreachable_from_self,
};

const FnRef = struct { node: Node.Index, name: []const u8, container: ?Node.Index, self_name: ?[]const u8 };

pub fn runFile(ctx: *Ctx, fn_nodes: []const Node.Index) !void {
    const tree = ctx.tree;
    const fns = try ctx.arena.alloc(FnRef, fn_nodes.len);
    for (fn_nodes, fns) |n, *r| {
        var buf: [1]Node.Index = undefined;
        const proto = tree.fullFnProto(&buf, tree.nodeData(n).node_and_node[0]).?;
        r.* = .{
            .node = n,
            .name = if (proto.name_token) |t| tree.tokenSlice(t) else "",
            .container = types.enclosingContainer(tree, ctx.parents, n),
            .self_name = pointerSelf(tree, proto),
        };
    }
    for (fns) |r| {
        if (std.mem.eql(u8, r.name, "deinit")) continue;
        const deinit = findFn(fns, r.container, "deinit") orelse continue;
        var regs: std.ArrayList(Registration) = .empty;
        try collect(ctx, r, tree.nodeData(r.node).node_and_node[1], &regs);
        for (regs.items) |reg| try checkRegistration(ctx, fns, deinit, reg);
    }
}

/// The first parameter's name if its type is a pointer (`self: *Self`).
fn pointerSelf(tree: *const Ast, proto: Ast.full.FnProto) ?[]const u8 {
    var it = proto.iterate(tree);
    const p = it.next() orelse return null;
    const name_tok = p.name_token orelse return null;
    const ty = p.type_expr orelse return null;
    switch (tree.nodeTag(ty)) {
        .ptr_type_aligned, .ptr_type_sentinel, .ptr_type, .ptr_type_bit_range => {},
        else => return null,
    }
    return tree.tokenSlice(name_tok);
}

fn findFn(fns: []const FnRef, container: ?Node.Index, fn_name: []const u8) ?FnRef {
    for (fns) |r| {
        if (r.container != container) continue;
        if (std.mem.eql(u8, r.name, fn_name)) return r;
    }
    return null;
}

fn collect(ctx: *Ctx, r: FnRef, node: Node.Index, regs: *std.ArrayList(Registration)) !void {
    const tree = ctx.tree;
    const tag = tree.nodeTag(node);
    if (Func.isContainer(tag)) return;
    var buf: [1]Node.Index = undefined;
    if (tree.fullCall(&buf, node)) |call| {
        if (try registration(ctx, r, node, call)) |reg| try regs.append(ctx.arena, reg);
    }
    var it = walk.children(tree, node);
    while (it.next()) |child| try collect(ctx, r, child, regs);
}

/// `arg` names the object being handed over: `r`'s pointer `self` parameter, or a local
/// initialized from `<allocator>.create(...)`.
fn contextName(ctx: *Ctx, r: FnRef, arg: Node.Index) ?[]const u8 {
    const tree = ctx.tree;
    const n = Func.ungroup(tree, arg);
    if (tree.nodeTag(n) != .identifier) return null;
    const ident = tree.tokenSlice(tree.nodeMainToken(n));
    if (r.self_name) |self_name| if (std.mem.eql(u8, ident, self_name)) return ident;
    const init = localInit(tree, tree.nodeData(r.node).node_and_node[1], ident) orelse return null;
    var i = Func.ungroup(tree, init);
    while (true) switch (tree.nodeTag(i)) {
        .@"try" => i = Func.ungroup(tree, tree.nodeData(i).node),
        .@"catch" => i = Func.ungroup(tree, tree.nodeData(i).node_and_node[0]),
        else => break,
    };
    var buf: [1]Node.Index = undefined;
    const call = tree.fullCall(&buf, i) orelse return null;
    if (tree.nodeTag(call.ast.fn_expr) != .field_access) return null;
    const method = tree.tokenSlice(tree.nodeData(call.ast.fn_expr).node_and_token[1]);
    return if (std.mem.eql(u8, method, "create")) ident else null;
}

fn registration(ctx: *Ctx, r: FnRef, node: Node.Index, call: Ast.full.Call) !?Registration {
    const tree = ctx.tree;
    const fn_expr = call.ast.fn_expr;
    const args = call.ast.params;
    if (tree.nodeTag(fn_expr) != .field_access) return null;
    const d = tree.nodeData(fn_expr).node_and_token;
    const method = tree.tokenSlice(d[1]);

    // `<receiver>.setListener(T, handler, self)`
    if (std.mem.eql(u8, method, "setListener") and args.len >= 1) {
        const self_name = contextName(ctx, r, args[args.len - 1]) orelse return null;
        const holder = try pathText(ctx, d[0]) orelse "(receiver)";
        return .{ .kind = .listener, .context = self_name, .call = node, .holder = holder, .owner = try listenerOwner(ctx, r, self_name, d[0]) };
    }

    // `std.Thread.spawn(config, function, .{ ..., self, ... })`
    if (std.mem.eql(u8, method, "spawn") and args.len == 3) {
        const callee = try pathText(ctx, fn_expr) orelse return null;
        if (!std.mem.endsWith(u8, callee, "Thread.spawn")) return null;
        var ibuf: [2]Node.Index = undefined;
        const tuple = tree.fullArrayInit(&ibuf, args[2]) orelse return null;
        for (tuple.ast.elements) |e| if (contextName(ctx, r, e)) |self_name| {
            return try threadRegistration(ctx, r, self_name, node);
        };
    }
    return null;
}

fn listenerOwner(ctx: *Ctx, r: FnRef, self_name: []const u8, receiver: Node.Index) !Owner {
    const tree = ctx.tree;
    const recv = Func.ungroup(tree, receiver);
    if (try pathText(ctx, recv)) |p| {
        if (fieldOf(p, self_name)) |field| return .{ .field = field };
    }
    if (tree.nodeTag(recv) != .identifier) return .unreachable_from_self;
    const local = tree.tokenSlice(tree.nodeMainToken(recv));
    const body = tree.nodeData(r.node).node_and_node[1];
    if (try storedInto(ctx, body, local, self_name)) |field| return .{ .field = field };
    // `const v = self.get(tag) orelse return;`: an element of a container in `self`.
    if (localInit(tree, body, local)) |init| {
        if (rootedAt(ctx, init, self_name)) return .element;
    }
    return .unreachable_from_self;
}

fn threadRegistration(ctx: *Ctx, r: FnRef, self_name: []const u8, call: Node.Index) !Registration {
    const tree = ctx.tree;
    const body = tree.nodeData(r.node).node_and_node[1];
    var reg: Registration = .{ .kind = .thread, .context = self_name, .call = call, .holder = "the thread", .owner = .unreachable_from_self };
    // Walk up through `try` / `catch` to the statement that keeps the thread handle.
    var n = call;
    while (ctx.parents[@intFromEnum(n)].unwrap()) |p| : (n = p) {
        switch (tree.nodeTag(p)) {
            .@"try", .@"catch", .grouped_expression => continue,
            .assign => {
                const lhs = tree.nodeData(p).node_and_node[0];
                if (try pathText(ctx, lhs)) |path| {
                    reg.holder = path;
                    if (fieldOf(path, self_name)) |field| {
                        reg.owner = .{ .field = field };
                    } else {
                        // `new_thread.thread = spawn(...)` where `new_thread` is
                        // `&self.threads.allocated[i]`: an element of a container in `self`.
                        const root = path[0 .. std.mem.findScalar(u8, path, '.') orelse path.len];
                        if (localInit(tree, body, root)) |init| {
                            if (rootedAt(ctx, init, self_name)) reg.owner = .element;
                        }
                    }
                }
            },
            .simple_var_decl, .local_var_decl, .aligned_var_decl => {
                const name_tok = tree.nodeMainToken(p) + 1;
                const local = tree.tokenSlice(name_tok);
                reg.holder = local;
                if (try storedInto(ctx, body, local, self_name)) |field| {
                    reg.owner = .{ .field = field };
                } else if (try hasTeardown(ctx, body, local, &thread_teardown)) {
                    reg.owner = .scoped;
                }
            },
            else => {},
        }
        break;
    }
    return reg;
}

fn checkRegistration(ctx: *Ctx, fns: []const FnRef, deinit: FnRef, reg: Registration) !void {
    const tree = ctx.tree;
    const self_name = reg.context;
    const teardown: []const []const u8 = switch (reg.kind) {
        .listener => &listener_teardown,
        .thread => &thread_teardown,
    };
    const what = switch (reg.kind) {
        .listener => "a listener on",
        .thread => "",
    };
    const tok = tree.firstToken(reg.call);
    const deinit_line = Func.line(tree, tree.firstToken(deinit.node));
    switch (reg.owner) {
        .scoped => {},
        .field => |field| {
            if (try deinitTakesBack(ctx, fns, deinit, field, teardown)) return;
            switch (reg.kind) {
                .listener => try ctx.report(tok, name, "'{s}' is the data of {s} '{s}', but deinit (line {d}) never destroys '{s}.{s}', so a later event would use freed '{s}'", .{ self_name, what, reg.holder, deinit_line, self_name, field, self_name }),
                .thread => try ctx.report(tok, name, "a thread is spawned with '{s}', but deinit (line {d}) never joins '{s}.{s}', so the thread can outlive '{s}'", .{ self_name, deinit_line, self_name, field, self_name }),
            }
        },
        .element => {
            const deinit_body = tree.nodeData(deinit.node).node_and_node[1];
            if (try loopTeardown(ctx, deinit_body, teardown)) return;
            switch (reg.kind) {
                .listener => try ctx.report(tok, name, "'{s}' is the data of {s} '{s}', which comes from a container in '{s}', but deinit (line {d}) never destroys those elements, so a later event would use freed '{s}'", .{ self_name, what, reg.holder, self_name, deinit_line, self_name }),
                .thread => try ctx.report(tok, name, "a thread is spawned with '{s}' into '{s}', an element of a container in '{s}', but deinit (line {d}) never joins those threads, so a thread can outlive '{s}'", .{ self_name, reg.holder, self_name, deinit_line, self_name }),
            }
        },
        .unreachable_from_self => switch (reg.kind) {
            .listener => try ctx.report(tok, name, "'{s}' is the data of {s} '{s}', which isn't stored in '{s}', so deinit (line {d}) can't destroy it and a later event would use freed '{s}'", .{ self_name, what, reg.holder, self_name, deinit_line, self_name }),
            .thread => try ctx.report(tok, name, "a thread is spawned with '{s}' but its handle '{s}' isn't stored in '{s}' or joined here, so deinit (line {d}) can't join it and the thread can outlive '{s}'", .{ self_name, reg.holder, self_name, deinit_line, self_name }),
        },
    }
}

/// `deinit`, or a method of the same type that it calls on its `self`, takes back
/// `self.<field>` with one of `teardown`.
fn deinitTakesBack(ctx: *Ctx, fns: []const FnRef, deinit: FnRef, field: []const u8, teardown: []const []const u8) !bool {
    const tree = ctx.tree;
    const dself = deinit.self_name orelse return false;
    const target = try std.fmt.allocPrint(ctx.arena, "{s}.{s}", .{ dself, field });
    const body = tree.nodeData(deinit.node).node_and_node[1];
    if (try hasTeardown(ctx, body, target, teardown)) return true;
    // One level of helpers: `self.stopThread()`.
    var calls: std.ArrayList([]const u8) = .empty;
    try selfCalls(ctx, body, dself, &calls);
    for (calls.items) |m| {
        const helper = findFn(fns, deinit.container, m) orelse continue;
        const hself = helper.self_name orelse continue;
        const htarget = try std.fmt.allocPrint(ctx.arena, "{s}.{s}", .{ hself, field });
        if (try hasTeardown(ctx, tree.nodeData(helper.node).node_and_node[1], htarget, teardown)) return true;
    }
    return false;
}

/// A call `<target>.<teardown>()` in `node`, where `<target>` may also be reached through
/// `.?` or an `if (<target>) |capture|` payload.
fn hasTeardown(ctx: *Ctx, node: Node.Index, target: []const u8, teardown: []const []const u8) !bool {
    const tree = ctx.tree;
    const tag = tree.nodeTag(node);
    if (Func.isContainer(tag)) return false;
    var buf: [1]Node.Index = undefined;
    if (tree.fullCall(&buf, node)) |call| {
        const fn_expr = call.ast.fn_expr;
        if (tree.nodeTag(fn_expr) == .field_access) {
            const d = tree.nodeData(fn_expr).node_and_token;
            if (isOneOf(tree.tokenSlice(d[1]), teardown)) {
                if (try pathText(ctx, d[0])) |recv| {
                    if (std.mem.eql(u8, recv, target)) return true;
                    if (captureOf(ctx, node, recv)) |src| if (std.mem.eql(u8, src, target)) return true;
                }
            }
        }
    }
    var it = walk.children(tree, node);
    while (it.next()) |child| if (try hasTeardown(ctx, child, target, teardown)) return true;
    return false;
}

/// If `name` is the payload of an enclosing `if (<cond>) |name|`, the path of `<cond>`.
fn captureOf(ctx: *Ctx, at: Node.Index, capture: []const u8) ?[]const u8 {
    const tree = ctx.tree;
    var n = at;
    while (ctx.parents[@intFromEnum(n)].unwrap()) |p| : (n = p) {
        const full = tree.fullIf(p) orelse continue;
        const payload = full.payload_token orelse continue;
        const t = if (tree.tokenTag(payload) == .asterisk) payload + 1 else payload;
        if (!std.mem.eql(u8, tree.tokenSlice(t), capture)) continue;
        return pathText(ctx, full.ast.cond_expr) catch null;
    }
    return null;
}

/// A call with a method in `teardown` inside a `while`/`for` loop.
fn loopTeardown(ctx: *Ctx, node: Node.Index, teardown: []const []const u8) !bool {
    const tree = ctx.tree;
    const tag = tree.nodeTag(node);
    if (Func.isContainer(tag)) return false;
    if (tree.fullWhile(node) != null or tree.fullFor(node) != null) {
        if (try anyTeardown(ctx, node, teardown)) return true;
    }
    var it = walk.children(tree, node);
    while (it.next()) |child| if (try loopTeardown(ctx, child, teardown)) return true;
    return false;
}

fn anyTeardown(ctx: *Ctx, node: Node.Index, teardown: []const []const u8) !bool {
    const tree = ctx.tree;
    var buf: [1]Node.Index = undefined;
    if (tree.fullCall(&buf, node)) |call| {
        const fn_expr = call.ast.fn_expr;
        if (tree.nodeTag(fn_expr) == .field_access and isOneOf(tree.tokenSlice(tree.nodeData(fn_expr).node_and_token[1]), teardown)) return true;
    }
    var it = walk.children(tree, node);
    while (it.next()) |child| if (try anyTeardown(ctx, child, teardown)) return true;
    return false;
}

/// Methods called on `self_name` (`self.stop()`) in `node`.
fn selfCalls(ctx: *Ctx, node: Node.Index, self_name: []const u8, out: *std.ArrayList([]const u8)) !void {
    const tree = ctx.tree;
    if (Func.isContainer(tree.nodeTag(node))) return;
    var buf: [1]Node.Index = undefined;
    if (tree.fullCall(&buf, node)) |call| {
        const fn_expr = call.ast.fn_expr;
        if (tree.nodeTag(fn_expr) == .field_access) {
            const d = tree.nodeData(fn_expr).node_and_token;
            if (isIdent(tree, d[0], self_name)) try out.append(ctx.arena, tree.tokenSlice(d[1]));
        }
    }
    var it = walk.children(tree, node);
    while (it.next()) |child| try selfCalls(ctx, child, self_name, out);
}

/// `<self>.<field> = <local>` somewhere in `node`, or `.<field> = <local>` in a struct
/// literal (an `init` returning `.{ ..., .thread = thread }`): returns `<field>`.
fn storedInto(ctx: *Ctx, node: Node.Index, local: []const u8, self_name: []const u8) !?[]const u8 {
    const tree = ctx.tree;
    if (Func.isContainer(tree.nodeTag(node))) return null;
    if (tree.nodeTag(node) == .assign) {
        const d = tree.nodeData(node).node_and_node;
        if (isIdent(tree, d[1], local) or breaksWith(tree, d[1], local)) {
            if (try pathText(ctx, d[0])) |p| if (fieldOf(p, self_name)) |field| return field;
        }
    }
    var sbuf: [2]Node.Index = undefined;
    if (tree.fullStructInit(&sbuf, node)) |init| {
        for (init.ast.fields) |field_init| {
            if (!isIdent(tree, field_init, local)) continue;
            // `.name = value`: the name is two tokens before the value.
            return tree.tokenSlice(tree.firstToken(field_init) - 2);
        }
    }
    var it = walk.children(tree, node);
    while (it.next()) |child| if (try storedInto(ctx, child, local, self_name)) |f| return f;
    return null;
}

/// `node` contains `break :label <local>`, so its value can be `local`
/// (`self.x = if (c) blk: { ...; break :blk local; } else null`).
fn breaksWith(tree: *const Ast, node: Node.Index, local: []const u8) bool {
    if (Func.isContainer(tree.nodeTag(node))) return false;
    if (tree.nodeTag(node) == .@"break") {
        if (tree.nodeData(node).opt_token_and_opt_node[1].unwrap()) |operand| {
            if (isIdent(tree, operand, local)) return true;
        }
    }
    var it = walk.children(tree, node);
    while (it.next()) |child| if (breaksWith(tree, child, local)) return true;
    return false;
}

/// The initializer of local `name` declared in `node`.
fn localInit(tree: *const Ast, node: Node.Index, local: []const u8) ?Node.Index {
    if (Func.isContainer(tree.nodeTag(node))) return null;
    if (tree.fullVarDecl(node)) |v| {
        if (std.mem.eql(u8, tree.tokenSlice(v.ast.mut_token + 1), local)) return v.ast.init_node.unwrap();
    }
    var it = walk.children(tree, node);
    while (it.next()) |child| if (localInit(tree, child, local)) |i| return i;
    return null;
}

/// `node` is an expression rooted at `self_name` (`self.get(tag) orelse return`).
fn rootedAt(ctx: *Ctx, node: Node.Index, self_name: []const u8) bool {
    const tree = ctx.tree;
    var n = Func.ungroup(tree, node);
    while (true) {
        switch (tree.nodeTag(n)) {
            .identifier => return std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(n)), self_name),
            .@"orelse", .@"catch" => n = tree.nodeData(n).node_and_node[0],
            .@"try" => n = tree.nodeData(n).node,
            .field_access => n = tree.nodeData(n).node_and_token[0],
            .unwrap_optional => n = tree.nodeData(n).node_and_token[0],
            .address_of => n = tree.nodeData(n).node,
            .array_access => n = tree.nodeData(n).node_and_node[0],
            .call_one, .call_one_comma, .call, .call_comma => {
                var buf: [1]Node.Index = undefined;
                n = tree.fullCall(&buf, n).?.ast.fn_expr;
            },
            else => return false,
        }
        n = Func.ungroup(tree, n);
    }
}

fn fieldOf(path: []const u8, self_name: []const u8) ?[]const u8 {
    if (path.len > self_name.len + 1 and std.mem.startsWith(u8, path, self_name) and path[self_name.len] == '.') {
        return path[self_name.len + 1 ..];
    }
    return null;
}

fn isIdent(tree: *const Ast, node: Node.Index, ident: []const u8) bool {
    const n = Func.ungroup(tree, node);
    return tree.nodeTag(n) == .identifier and std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(n)), ident);
}

fn isOneOf(s: []const u8, list: []const []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, s, x)) return true;
    return false;
}

/// `a.b.c` for identifiers and field accesses, looking through `.?`.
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
        .unwrap_optional => return pathText(ctx, tree.nodeData(n).node_and_token[0]),
        else => return null,
    }
}
