//! zint's hooks into the Zig compiler. The compiler calls `analyzedFunc` with each
//! function's AIR right after semantic analysis, and `finish` once all analysis is done.
//!
//! The check here is invalidation across the whole program: a pointer into memory that a
//! call may free or move (an `ArrayList` growing, a `deinit`), used after that call. No
//! table of std functions: what each function invalidates is computed from its AIR,
//! starting from the inlined `mem.Allocator.rawFree` / `rawRemap` blocks.
//!
//! Memory is named by an access path from a root (a parameter or a local `alloc`): for
//! each load on the way, the chain of fields selected before it. `&list` points into
//! `list` itself (no loads); `list.items` and `&list.items[i]` point into the block loaded
//! from field `items`. Growing the list invalidates that block and nothing else, so a
//! pointer into `self.air.instructions` survives a call that grows `self.branch_stack`.
const std = @import("std");
const Air = @import("../Air.zig");
const InternPool = @import("../InternPool.zig");
const Zcu = @import("../Zcu.zig");

const Func = struct {
    /// One process can run several compilations (`compiler_rt` is built alongside the
    /// build runner), each with its own InternPool: a function belongs to one of them.
    zcu: *Zcu,
    index: InternPool.Index,
    /// Resolved when the function is analyzed: by the time `finish` runs, the owner Nav
    /// may have been reused (the build runner's compile), so it isn't looked up again.
    path: []const u8,
    name: []const u8,
    /// 0-based line of the function's declaration; AIR `dbg_stmt` lines are relative to it.
    base_line: u32,
    air: Air,
    /// Code from the project, not std: findings are reported here.
    user: bool,
    /// Per runtime parameter: passed by value as a struct or union (its fields are part
    /// of the caller's value) rather than as a pointer or slice.
    by_value: []const bool,
    /// Memory this function may free or move, as roots relative to its parameters.
    frees: std.ArrayList(Root) = .empty,
    /// Memory its return value may point into, relative to its parameters
    /// (`absorbSentinel(slice)` returns into the slice's memory, `getPtr` into the map's).
    returns: std.ArrayList(Root) = .empty,
    /// Locations it overwrites (`self.* = .empty` in `toOwnedSlice`): memory loaded from
    /// there before the call isn't what the location holds after it.
    stores: std.ArrayList(Root) = .empty,
};

var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
var funcs: std.ArrayList(Func) = .empty;
var lock = std.atomic.Value(bool).init(false);

pub fn analyzedFunc(pt: Zcu.PerThread, func_index: InternPool.Index, air: *const Air) void {
    analyzedFuncInner(pt, func_index, air) catch |err| std.debug.panic("zint: {t}", .{err});
}

fn analyzedFuncInner(pt: Zcu.PerThread, func_index: InternPool.Index, air: *const Air) !void {
    const zcu = pt.zcu;
    // Sub-compilations (compiler_rt, ubsan_rt, libc) aren't the user's code.
    if (zcu.comp.skip_linker_dependencies) return;
    const nav = zcu.funcInfo(func_index).owner_nav;
    const file = zcu.navFileScope(nav);
    while (lock.swap(true, .acquire)) std.atomic.spinLoopHint();
    defer lock.store(false, .release);
    const arena = arena_state.allocator();
    var by_value: std.ArrayList(bool) = .empty;
    const tags = air.instructions.items(.tag);
    const datas = air.instructions.items(.data);
    for (air.getMainBody()) |inst| {
        if (tags[@backingInt(inst)] != .arg) continue;
        const ty = datas[@backingInt(inst)].arg.ty;
        try by_value.append(arena, switch (ty.zigTypeTag(zcu)) {
            .@"struct", .@"union" => true,
            else => false,
        });
    }
    var insts = air.instructions.toMultiArrayList();
    try funcs.append(arena, .{
        .zcu = zcu,
        .index = func_index,
        .path = try std.fmt.allocPrint(arena, "{f}", .{file.path.fmt(zcu.comp)}),
        .name = try arena.dupe(u8, zcu.intern_pool.getNav(nav).fqn.toSlice(&zcu.intern_pool)),
        .base_line = zcu.navSrcLine(nav),
        .air = .{ .instructions = (try insts.clone(arena)).slice(), .extra = try air.extra.clone(arena) },
        .user = file.mod != zcu.std_mod,
        .by_value = by_value.items,
    });
}

pub fn finish(zcu: *Zcu) void {
    finishInner(zcu) catch |err| std.debug.panic("zint: {t}", .{err});
}

fn finishInner(zcu: *Zcu) !void {
    const arena = arena_state.allocator();
    // Take this compilation's functions out of the shared list.
    var mine: std.ArrayList(Func) = .empty;
    {
        while (lock.swap(true, .acquire)) std.atomic.spinLoopHint();
        defer lock.store(false, .release);
        var keep: usize = 0;
        for (funcs.items) |f| {
            if (f.zcu == zcu) {
                try mine.append(arena, f);
            } else {
                funcs.items[keep] = f;
                keep += 1;
            }
        }
        funcs.shrinkRetainingCapacity(keep);
    }
    if (mine.items.len == 0) return;
    const funcs_here = &mine;
    var by_index: std.AutoHashMapUnmanaged(InternPool.Index, *Func) = .empty;
    for (funcs_here.items) |*f| try by_index.put(arena, f.index, f);

    // Each function's run state lives in a scratch arena reset after it.
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();

    // Summaries to a fixpoint. Callees are usually analyzed after their callers, so
    // going backwards converges faster.
    var passes: u32 = 0;
    while (passes < 50) : (passes += 1) {
        var changed = false;
        var i = funcs_here.items.len;
        while (i > 0) {
            i -= 1;
            defer _ = scratch.reset(.retain_capacity);
            var it: Interp = try .init(zcu, &by_index, &funcs_here.items[i], .summarize, scratch.allocator());
            try it.run();
            changed = changed or it.changed;
        }
        if (!changed) break;
    }

    var findings: std.ArrayList(Finding) = .empty;
    for (funcs_here.items) |*f| {
        if (!f.user) continue;
        defer _ = scratch.reset(.retain_capacity);
        var it: Interp = try .init(zcu, &by_index, f, .report, scratch.allocator());
        it.findings = &findings;
        try it.run();
    }
    std.mem.sort(Finding, findings.items, {}, Finding.lessThan);
    var prev: ?Finding = null;
    var printed: usize = 0;
    for (findings.items) |fd| {
        if (prev) |p| if (std.mem.eql(u8, p.path, fd.path) and p.line == fd.line and p.col == fd.col) continue;
        prev = fd;
        printed += 1;
        std.debug.print("{s}:{d}:{d}: [invalidation] {s}\n", .{ fd.path, fd.line, fd.col, fd.msg });
    }
    std.debug.print("zint: {d} functions, {d} summary passes, {d} findings\n", .{ funcs_here.items.len, passes + 1, printed });
}

const Finding = struct {
    path: []const u8,
    line: u32,
    col: u32,
    msg: []const u8,

    fn lessThan(_: void, a: Finding, b: Finding) bool {
        return switch (std.mem.order(u8, a.path, b.path)) {
            .lt => true,
            .gt => false,
            .eq => a.line < b.line or (a.line == b.line and a.col < b.col),
        };
    }
};

/// Fields selected within one piece of memory: `self.a.b` is the chain `a, b`.
const Chain = struct {
    len: u8 = 0,
    fields: [4]u16 = undefined,

    fn slice(c: *const Chain) []const u16 {
        return c.fields[0..c.len];
    }
    fn eql(a: Chain, b: Chain) bool {
        return std.mem.eql(u16, a.slice(), b.slice());
    }
    fn push(c: Chain, field: u32) Chain {
        var out = c;
        // A chain longer than this is cut short; distinct deep fields then look the same,
        // which can only add findings in rare, deeply nested cases.
        if (out.len == out.fields.len) return out;
        out.fields[out.len] = @truncate(field);
        out.len += 1;
        return out;
    }
    fn concat(a: Chain, b: Chain) Chain {
        var out = a;
        for (b.slice()) |f| out = out.push(f);
        return out;
    }
};

const max_levels = 4;

/// Summary lists stop growing here. Recursion can otherwise keep producing longer paths
/// until the fixpoint gives up; extra entries would only add findings, so they're dropped.
const max_summary = 24;

/// The pseudo-field for a slice's `len`.
const slice_len_field = std.math.maxInt(u16);

/// Where a value points: memory reached from a root by `levels` loads, each after the
/// field chain in `path`; `pending` is the field chain selected within that memory.
const Root = struct {
    kind: enum(u8) { param, alloc },
    levels: u8 = 0,
    index: u32,
    path: [max_levels]Chain = @splat(.{}),
    pending: Chain = .{},

    /// Same memory: the pending field doesn't matter, freeing memory frees all of it.
    /// This root's memory was loaded from `location` (or from inside it).
    fn loadedFrom(r: Root, location: Root) bool {
        if (r.kind != location.kind or r.index != location.index or r.levels <= location.levels) return false;
        for (r.path[0..location.levels], location.path[0..location.levels]) |x, y| if (!x.eql(y)) return false;
        const next = r.path[location.levels].slice();
        const want = location.pending.slice();
        return next.len >= want.len and std.mem.eql(u16, next[0..want.len], want);
    }

    fn sameMemory(a: Root, b: Root) bool {
        if (a.kind != b.kind or a.index != b.index or a.levels != b.levels) return false;
        for (a.path[0..a.levels], b.path[0..b.levels]) |x, y| if (!x.eql(y)) return false;
        return true;
    }
    fn eql(a: Root, b: Root) bool {
        return a.sameMemory(b) and a.pending.eql(b.pending);
    }
    fn field(r: Root, index: u32) Root {
        var out = r;
        out.pending = r.pending.push(index);
        return out;
    }
    /// A field of a value loaded from memory: it refines the last load.
    fn valueField(r: Root, index: u32) Root {
        if (r.levels == 0) return r.field(index);
        var out = r;
        out.path[r.levels - 1] = r.path[r.levels - 1].push(index);
        return out;
    }
    fn load(r: Root) ?Root {
        if (r.levels == max_levels) return null;
        var out = r;
        out.path[r.levels] = r.pending;
        out.levels += 1;
        out.pending = .{};
        return out;
    }
};

/// Composes a callee's root, relative to one of its parameters, with the caller's root
/// for the argument. For a pointer or slice parameter, the callee's first load happens
/// in the memory the argument points into; for a struct passed by value, the argument is
/// itself a loaded value, so the callee's first level refines the caller's last.
fn compose(caller: Root, callee: Root, by_value: bool) ?Root {
    var out = caller;
    var rest = callee.path[0..callee.levels];
    if (by_value) {
        if (caller.levels == 0 or rest.len == 0) return null;
        out.path[out.levels - 1] = out.path[out.levels - 1].concat(rest[0]);
        rest = rest[1..];
        if (rest.len == 0) {
            out.pending = callee.pending;
            return out;
        }
        out.pending = .{};
    } else if (rest.len == 0) {
        out.pending = caller.pending.concat(callee.pending);
        return out;
    }
    // The first callee level continues the caller's pending chain, then loads.
    for (rest, 0..) |chain, i| {
        if (out.levels == max_levels) return null;
        out.path[out.levels] = if (i == 0 and !by_value) caller.pending.concat(chain) else chain;
        out.levels += 1;
    }
    out.pending = callee.pending;
    return out;
}

/// A small set of roots. Overflow drops roots, which can only lose findings.
const Roots = struct {
    len: u8 = 0,
    items: [6]Root = undefined,

    fn slice(rs: *const Roots) []const Root {
        return rs.items[0..rs.len];
    }
    fn contains(rs: *const Roots, r: Root) bool {
        for (rs.slice()) |x| if (x.eql(r)) return true;
        return false;
    }
    fn pointsInto(rs: *const Roots, memory: Root) bool {
        for (rs.slice()) |x| if (x.sameMemory(memory)) return true;
        return false;
    }
    fn add(rs: *Roots, r: Root) void {
        if (rs.contains(r) or rs.len == rs.items.len) return;
        rs.items[rs.len] = r;
        rs.len += 1;
    }
    fn addAll(rs: *Roots, other: Roots) void {
        for (other.slice()) |r| rs.add(r);
    }
    fn map(rs: Roots, comptime f: anytype, arg: anytype) Roots {
        var out: Roots = .{};
        for (rs.slice()) |r| if (@call(.auto, f, .{r} ++ arg)) |m| out.add(m);
        return out;
    }
};

fn loadRoot(r: Root) ?Root {
    return r.load();
}
fn fieldRoot(r: Root, index: u32) ?Root {
    return r.field(index);
}
fn valueFieldRoot(r: Root, index: u32) ?Root {
    return r.valueField(index);
}

/// What made a value stale: the call (or inlined free) and where it was.
const Cause = struct {
    callee: InternPool.Index,
    line: u32,
    /// The memory that was freed or moved.
    memory: Root,
};

fn baseKey(r: Root) u64 {
    return (@as(u64, @intFromEnum(r.kind)) << 32) | r.index;
}

const Interp = struct {
    zcu: *Zcu,
    by_index: *const std.AutoHashMapUnmanaged(InternPool.Index, *Func),
    func: *Func,
    mode: enum { summarize, report },
    arena: std.mem.Allocator,
    roots: []Roots,
    /// Per instruction: the value points into memory that has since been invalidated.
    stale: []?Cause,
    /// Per `alloc`: what was last stored into it, and whether that is stale.
    contents: []Roots,
    contents_stale: []?Cause,
    names: []?[]const u8,
    /// Instructions with roots, in definition order.
    defined: std.ArrayList(u32) = .empty,
    /// Root base (parameter or alloc) -> instructions / allocs whose roots or contents
    /// use it, so a free or store only looks at values that can be affected.
    values_by_base: std.AutoHashMapUnmanaged(u64, std.ArrayList(u32)) = .empty,
    contents_by_base: std.AutoHashMapUnmanaged(u64, std.ArrayList(u32)) = .empty,
    allocs: std.ArrayList(u32) = .empty,
    arg_count: u16 = 0,
    /// The `arg` instruction of each runtime parameter, for its name.
    param_insts: std.ArrayList(u32) = .empty,
    inline_depth: u32 = 0,
    line: u32 = 0,
    col: u32 = 0,
    base_line: u32,
    changed: bool = false,
    findings: ?*std.ArrayList(Finding) = null,
    /// Undo log of state changes, so branches can be rolled back without copying.
    log: std.ArrayList(Change) = .empty,

    const Change = struct {
        kind: enum { stale, contents_stale, contents },
        index: u32,
        cause: ?Cause = null,
        roots: Roots = .{},
    };

    fn init(zcu: *Zcu, by_index: *const std.AutoHashMapUnmanaged(InternPool.Index, *Func), func: *Func, mode: @FieldType(Interp, "mode"), arena: std.mem.Allocator) !Interp {
        const n = func.air.instructions.len;
        const it: Interp = .{
            .zcu = zcu,
            .by_index = by_index,
            .func = func,
            .mode = mode,
            .arena = arena,
            .roots = try arena.alloc(Roots, n),
            .stale = try arena.alloc(?Cause, n),
            .contents = try arena.alloc(Roots, n),
            .contents_stale = try arena.alloc(?Cause, n),
            .names = try arena.alloc(?[]const u8, n),
            .base_line = func.base_line,
        };
        @memset(it.roots, .{});
        @memset(it.stale, null);
        @memset(it.contents, .{});
        @memset(it.contents_stale, null);
        @memset(it.names, null);
        return it;
    }

    fn run(it: *Interp) !void {
        try it.walk(it.func.air.getMainBody());
    }

    fn tags(it: *Interp) []const Air.Inst.Tag {
        return it.func.air.instructions.items(.tag);
    }
    fn datas(it: *Interp) []const Air.Inst.Data {
        return it.func.air.instructions.items(.data);
    }

    fn rootsOf(it: *Interp, ref: Air.Inst.Ref) Roots {
        const i = ref.toIndex() orelse return .{};
        return it.roots[@backingInt(i)];
    }
    fn staleOf(it: *Interp, ref: Air.Inst.Ref) ?Cause {
        const i = ref.toIndex() orelse return null;
        return it.stale[@backingInt(i)];
    }

    fn define(it: *Interp, inst: u32, roots: Roots, stale: ?Cause) !void {
        if (!it.canPoint(inst)) return;
        it.roots[inst] = roots;
        it.stale[inst] = stale;
        if (roots.len != 0) try it.defined.append(it.arena, inst);
        try it.indexRoots(&it.values_by_base, inst, roots);
    }

    fn indexRoots(it: *Interp, map: *std.AutoHashMapUnmanaged(u64, std.ArrayList(u32)), i: u32, roots: Roots) !void {
        for (roots.slice()) |r| {
            const gop = try map.getOrPut(it.arena, baseKey(r));
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            const list = gop.value_ptr;
            if (list.items.len != 0 and list.items[list.items.len - 1] == i) continue;
            try list.append(it.arena, i);
        }
    }

    /// Integers, floats, bools and enums can't point anywhere: `items.len` read before a
    /// growth is still a fine number after it.
    fn canPoint(it: *Interp, inst: u32) bool {
        const ty = it.func.air.typeOfIndex(@fromBackingInt(inst), &it.zcu.intern_pool);
        return switch (ty.zigTypeTag(it.zcu)) {
            .int, .comptime_int, .float, .comptime_float, .bool, .@"enum", .void, .error_set, .noreturn, .type, .enum_literal => false,
            else => true,
        };
    }

    fn setStale(it: *Interp, i: u32, c: ?Cause) !void {
        try it.log.append(it.arena, .{ .kind = .stale, .index = i, .cause = it.stale[i] });
        it.stale[i] = c;
    }
    fn setContentsStale(it: *Interp, a: u32, c: ?Cause) !void {
        try it.log.append(it.arena, .{ .kind = .contents_stale, .index = a, .cause = it.contents_stale[a] });
        it.contents_stale[a] = c;
    }
    fn setContents(it: *Interp, a: u32, r: Roots) !void {
        try it.log.append(it.arena, .{ .kind = .contents, .index = a, .roots = it.contents[a] });
        it.contents[a] = r;
        try it.indexRoots(&it.contents_by_base, a, r);
    }
    fn undo(it: *Interp, mark: usize) void {
        while (it.log.items.len > mark) {
            const ch = it.log.pop().?;
            switch (ch.kind) {
                .stale => it.stale[ch.index] = ch.cause,
                .contents_stale => it.contents_stale[ch.index] = ch.cause,
                .contents => it.contents[ch.index] = ch.roots,
            }
        }
    }

    fn walk(it: *Interp, body: []const Air.Inst.Index) error{OutOfMemory}!void {
        for (body) |inst| try it.step(inst);
    }

    /// A value is consumed: if it points into invalidated memory, that's a finding.
    fn use(it: *Interp, ref: Air.Inst.Ref) !void {
        const i = ref.toIndex() orelse return;
        const cause = it.stale[@backingInt(i)] orelse return;
        if (it.mode != .report) return;
        const zcu = it.zcu;
        const ip = &zcu.intern_pool;
        const callee_name = if (it.by_index.get(cause.callee)) |callee|
            callee.name
        else if (zcu.intern_pool.indexToKey(cause.callee) == .func)
            ip.getNav(zcu.funcInfo(cause.callee).owner_nav).fqn.toSlice(ip)
        else
            "a free";
        const persist = arena_state.allocator();
        const what = if (it.names[@backingInt(i)]) |n| try std.fmt.allocPrint(it.arena, "'{s}'", .{n}) else "this pointer";
        var memory: Roots = .{};
        memory.add(cause.memory);
        try it.findings.?.append(persist, .{
            .path = it.func.path,
            .line = it.line,
            .col = it.col,
            .msg = try std.fmt.allocPrint(persist, "{s} points into {s}, which {s}() at line {d} may free or move before this use", .{
                what, it.containerName(memory), callee_name, cause.line,
            }),
        });
    }

    fn containerName(it: *Interp, roots: Roots) []const u8 {
        for (roots.slice()) |r| switch (r.kind) {
            .alloc => {
                if (it.names[r.index]) |n| return std.fmt.allocPrint(it.arena, "memory reached from '{s}'", .{n}) catch "memory";
                // An unnamed stack slot, e.g. a spilled parameter: name what it holds.
                const inner = it.contents[r.index];
                if (inner.len != 0 and !(inner.items[0].kind == .alloc and inner.items[0].index == r.index)) return it.containerName(inner);
            },
            .param => {
                if (r.index < it.param_insts.items.len) if (it.names[it.param_insts.items[r.index]]) |n| {
                    return std.fmt.allocPrint(it.arena, "memory reached from '{s}'", .{n}) catch "memory";
                };
                return std.fmt.allocPrint(it.arena, "memory reached from parameter {d}", .{r.index}) catch "memory";
            },
        };
        return "memory";
    }

    fn invalidate(it: *Interp, memory: Root, cause_in: Cause) !void {
        var cause = cause_in;
        cause.memory = memory;
        if (it.values_by_base.get(baseKey(memory))) |list| for (list.items) |i| {
            if (it.stale[i] == null and it.roots[i].pointsInto(memory)) try it.setStale(i, cause);
        };
        if (it.contents_by_base.get(baseKey(memory))) |list| for (list.items) |a| {
            if (it.contents_stale[a] == null and it.contents[a].pointsInto(memory)) try it.setContentsStale(a, cause);
        };
        if (it.mode == .summarize and memory.kind == .param) {
            var m = memory;
            m.pending = .{};
            for (it.func.frees.items) |x| if (x.sameMemory(m)) return;
            if (it.func.frees.items.len == max_summary) return;
            try it.func.frees.append(arena_state.allocator(), m);
            it.changed = true;
        }
    }

    /// `location` now holds something else: values that point into memory loaded from it
    /// no longer refer to what a later free through that path frees.
    fn overwritten(it: *Interp, location: Root, extra: ?*Roots) !void {
        if (it.values_by_base.get(baseKey(location))) |list| for (list.items) |i| {
            it.roots[i] = detach(it.roots[i], location);
        };
        if (it.contents_by_base.get(baseKey(location))) |list| for (list.items) |a| {
            it.contents[a] = detach(it.contents[a], location);
        };
        if (extra) |e| e.* = detach(e.*, location);
        if (it.mode == .summarize and location.kind == .param) {
            for (it.func.stores.items) |x| if (x.eql(location)) return;
            if (it.func.stores.items.len == max_summary) return;
            try it.func.stores.append(arena_state.allocator(), location);
            it.changed = true;
        }
    }

    fn returned(it: *Interp, roots: Roots) !void {
        if (it.mode != .summarize or it.inline_depth != 0) return;
        for (roots.slice()) |r| {
            if (r.kind != .param) continue;
            for (it.func.returns.items) |x| {
                if (x.eql(r)) break;
            } else if (it.func.returns.items.len < max_summary) {
                try it.func.returns.append(arena_state.allocator(), r);
                it.changed = true;
            }
        }
    }

    /// Branches run from the same state; the changes of those that fall through are
    /// merged afterwards (may-analysis: stale on any path is stale after).
    fn branches(it: *Interp, bodies: []const []const Air.Inst.Index) !void {
        const mark = it.log.items.len;
        var merged: std.ArrayList(Change) = .empty;
        for (bodies) |body| {
            try it.walk(body);
            if (!it.endsNoreturn(body)) {
                for (it.log.items[mark..]) |ch| try merged.append(it.arena, switch (ch.kind) {
                    .stale => .{ .kind = .stale, .index = ch.index, .cause = it.stale[ch.index] },
                    .contents_stale => .{ .kind = .contents_stale, .index = ch.index, .cause = it.contents_stale[ch.index] },
                    .contents => .{ .kind = .contents, .index = ch.index, .roots = it.contents[ch.index] },
                });
            }
            it.undo(mark);
        }
        for (merged.items) |ch| switch (ch.kind) {
            .stale => if (it.stale[ch.index] == null and ch.cause != null) try it.setStale(ch.index, ch.cause),
            .contents_stale => if (it.contents_stale[ch.index] == null and ch.cause != null) try it.setContentsStale(ch.index, ch.cause),
            .contents => {
                var r = it.contents[ch.index];
                r.addAll(ch.roots);
                try it.setContents(ch.index, r);
            },
        };
    }

    fn endsNoreturn(it: *Interp, body: []const Air.Inst.Index) bool {
        if (body.len == 0) return false;
        return switch (it.tags()[@backingInt(body[body.len - 1])]) {
            .ret, .ret_safe, .ret_load, .unreach, .trap, .repeat, .switch_dispatch => true,
            else => false,
        };
    }

    fn step(it: *Interp, inst_index: Air.Inst.Index) !void {
        const inst = @backingInt(inst_index);
        const air = &it.func.air;
        const tag = it.tags()[inst];
        const data = it.datas()[inst];
        switch (tag) {
            .dbg_stmt => if (it.inline_depth == 0) {
                it.line = it.base_line + data.dbg_stmt.line + 1;
                it.col = data.dbg_stmt.column + 1;
            },
            .dbg_var_ptr, .dbg_var_val, .dbg_arg_inline => {
                const name: Air.NullTerminatedString = @fromBackingInt(@intCast(data.pl_op.payload));
                if (data.pl_op.operand.toIndex()) |i| if (it.names[@backingInt(i)] == null) {
                    it.names[@backingInt(i)] = name.toSlice(air.*);
                };
            },
            .arg => {
                var r: Roots = .{};
                const by_value = it.arg_count < it.func.by_value.len and it.func.by_value[it.arg_count];
                // A struct passed by value is a loaded value: give it a load level that
                // `compose` lines up with the caller's.
                r.add(if (by_value)
                    .{ .kind = .param, .index = it.arg_count, .levels = 1 }
                else
                    .{ .kind = .param, .index = it.arg_count });
                it.arg_count += 1;
                try it.param_insts.append(it.arena, inst);
                try it.define(inst, r, null);
            },
            .alloc, .ret_ptr => {
                var r: Roots = .{};
                r.add(.{ .kind = .alloc, .index = inst });
                try it.allocs.append(it.arena, inst);
                try it.define(inst, r, null);
            },
            .load => {
                const ptr = data.ty_op.operand;
                try it.use(ptr);
                const pr = it.rootsOf(ptr);
                var r = pr.map(loadRoot, .{});
                var stale: ?Cause = null;
                for (pr.slice()) |x| if (x.kind == .alloc and x.levels == 0) {
                    r.addAll(it.contents[x.index].map(selectPending, .{x.pending}));
                    if (stale == null) stale = it.contents_stale[x.index];
                };
                try it.define(inst, r, stale);
            },
            .store, .store_safe => {
                const ptr = data.bin_op.lhs;
                const val = data.bin_op.rhs;
                try it.use(ptr);
                const pr = it.rootsOf(ptr);
                const vr = it.rootsOf(val);
                for (pr.slice()) |x| try it.overwritten(x, null);
                for (pr.slice()) |x| if (x.kind == .alloc and x.levels == 0) {
                    if (pr.len == 1 and x.pending.len == 0) {
                        try it.setContents(x.index, vr);
                        try it.setContentsStale(x.index, it.staleOf(val));
                    } else {
                        var r = it.contents[x.index];
                        r.addAll(vr);
                        try it.setContents(x.index, r);
                        if (it.staleOf(val)) |c| if (it.contents_stale[x.index] == null) try it.setContentsStale(x.index, c);
                    }
                };
            },
            .struct_field_ptr_index_0, .struct_field_ptr_index_1, .struct_field_ptr_index_2, .struct_field_ptr_index_3 => {
                const o = data.ty_op.operand;
                const index: u32 = @intFromEnum(tag) - @intFromEnum(Air.Inst.Tag.struct_field_ptr_index_0);
                try it.define(inst, it.rootsOf(o).map(fieldRoot, .{index}), it.staleOf(o));
            },
            // A slice's length is its own location: writing it doesn't change the memory.
            .ptr_slice_len_ptr => {
                const o = data.ty_op.operand;
                try it.define(inst, it.rootsOf(o).map(fieldRoot, .{slice_len_field}), it.staleOf(o));
            },
            .struct_field_ptr => {
                const sf = air.extraData(Air.StructField, data.ty_pl.payload).data;
                try it.define(inst, it.rootsOf(sf.struct_operand).map(fieldRoot, .{sf.field_index}), it.staleOf(sf.struct_operand));
            },
            .agg_field_val => {
                const sf = air.extraData(Air.StructField, data.ty_pl.payload).data;
                try it.define(inst, it.rootsOf(sf.struct_operand).map(valueFieldRoot, .{sf.field_index}), it.staleOf(sf.struct_operand));
            },
            // Same memory, a different view: roots and staleness pass through.
            .bit_cast,
            .ptr_cast,
            .optional_payload,
            .optional_payload_ptr,
            .optional_payload_ptr_set,
            .errunion_payload_ptr_set,
            .wrap_optional,
            .unwrap_errunion_payload,
            .unwrap_errunion_payload_ptr,
            .wrap_errunion_payload,
            .slice_ptr,
            .ptr_slice_ptr_ptr,
            .array_to_slice,
            .addrspace_cast,
            => {
                const o = data.ty_op.operand;
                try it.define(inst, it.rootsOf(o), it.staleOf(o));
            },
            .ptr_add, .ptr_sub, .ptr_elem_ptr, .slice_elem_ptr, .slice => {
                const b = air.extraData(Air.Bin, data.ty_pl.payload).data;
                try it.use(b.rhs);
                try it.define(inst, it.rootsOf(b.lhs), it.staleOf(b.lhs));
            },
            .slice_elem_val, .ptr_elem_val => {
                try it.use(data.bin_op.lhs);
                try it.use(data.bin_op.rhs);
                try it.define(inst, it.rootsOf(data.bin_op.lhs).map(loadRoot, .{}), null);
            },
            .aggregate_init => {
                const ty_pl = data.ty_pl;
                const len: usize = @intCast(ty_pl.ty.arrayLenIp(&it.zcu.intern_pool));
                const elems: []const Air.Inst.Ref = @ptrCast(air.extra.items[ty_pl.payload..][0..len]);
                var r: Roots = .{};
                var stale: ?Cause = null;
                for (elems) |e| {
                    r.addAll(it.rootsOf(e));
                    if (stale == null) stale = it.staleOf(e);
                }
                try it.define(inst, r, stale);
            },
            .union_init => {
                const ui = air.extraData(Air.UnionInit, data.ty_pl.payload).data;
                try it.define(inst, it.rootsOf(ui.init), it.staleOf(ui.init));
            },
            .call, .call_always_tail, .call_never_tail, .call_never_inline => try it.call(inst_index),
            .dbg_inline_block => {
                const blk = air.unwrapDbgBlock(inst_index);
                try it.inlinedFree(blk);
                it.inline_depth += 1;
                defer it.inline_depth -= 1;
                try it.walk(blk.body);
            },
            .block => try it.walk(air.unwrapBlock(inst_index).body),
            .loop => try it.walk(air.unwrapBlock(inst_index).body),
            .br => {
                const op = data.br.operand;
                const target = @backingInt(data.br.block_inst);
                if (!it.canPoint(target)) return;
                it.roots[target].addAll(it.rootsOf(op));
                if (it.roots[target].len != 0) try it.defined.append(it.arena, target);
                try it.indexRoots(&it.values_by_base, target, it.roots[target]);
                if (it.stale[target] == null) if (it.staleOf(op)) |c| try it.setStale(target, c);
            },
            .cond_br => {
                const cb = air.unwrapCondBr(inst_index);
                try it.use(cb.condition);
                try it.branches(&.{ cb.then_body, cb.else_body });
            },
            .@"try", .try_cold => {
                const t = air.unwrapTry(inst_index);
                // The error path returns; its effects don't reach the code after.
                const mark = it.log.items.len;
                try it.walk(t.else_body);
                it.undo(mark);
                try it.define(inst, it.rootsOf(t.error_union), it.staleOf(t.error_union));
            },
            .try_ptr, .try_ptr_cold => {
                const t = air.unwrapTryPtr(inst_index);
                const mark = it.log.items.len;
                try it.walk(t.else_body);
                it.undo(mark);
                try it.define(inst, it.rootsOf(t.error_union_ptr), it.staleOf(t.error_union_ptr));
            },
            .switch_br, .loop_switch_br => {
                const sw = air.unwrapSwitch(inst_index);
                try it.use(sw.operand);
                var bodies: std.ArrayList([]const Air.Inst.Index) = .empty;
                var cases = sw.iterateCases();
                while (cases.next()) |case| try bodies.append(it.arena, case.body);
                try bodies.append(it.arena, cases.elseBody());
                try it.branches(bodies.items);
            },
            .ret, .ret_safe => {
                try it.use(data.un_op);
                try it.returned(it.rootsOf(data.un_op));
            },
            .ret_load => {
                try it.use(data.un_op);
                var r: Roots = .{};
                for (it.rootsOf(data.un_op).slice()) |x| if (x.kind == .alloc and x.levels == 0) r.addAll(it.contents[x.index]);
                try it.returned(r);
            },
            else => try it.genericUses(tag, data),
        }
    }

    /// `mem.Allocator.rawFree` / `rawRemap` inlined: the block's `memory` argument points
    /// to memory that is freed or may move.
    fn inlinedFree(it: *Interp, blk: Air.UnwrappedDbgInlineBlock) !void {
        const zcu = it.zcu;
        const ip = &zcu.intern_pool;
        if (ip.indexToKey(blk.func) != .func) return;
        const fqn = ip.getNav(zcu.funcInfo(blk.func).owner_nav).fqn.toSlice(ip);
        if (!std.mem.eql(u8, fqn, "mem.Allocator.rawFree") and !std.mem.eql(u8, fqn, "mem.Allocator.rawRemap")) return;
        for (blk.body) |b| {
            const i = @backingInt(b);
            if (it.tags()[i] != .dbg_arg_inline) continue;
            const pl = it.datas()[i].pl_op;
            const name: Air.NullTerminatedString = @fromBackingInt(@intCast(pl.payload));
            if (!std.mem.eql(u8, name.toSlice(it.func.air), "memory")) continue;
            const cause: Cause = .{ .callee = blk.func, .line = it.line, .memory = undefined };
            for (it.rootsOf(pl.operand).slice()) |r| try it.invalidate(r, cause);
        }
    }

    fn call(it: *Interp, inst_index: Air.Inst.Index) !void {
        const zcu = it.zcu;
        const ip = &zcu.intern_pool;
        const c = it.func.air.unwrapCall(inst_index);
        try it.use(c.callee);
        for (c.args) |a| try it.use(a);
        const callee_index = c.callee.toInterned() orelse return;
        if (ip.indexToKey(callee_index) != .func) return;
        const callee = it.by_index.get(callee_index) orelse return;
        const cause: Cause = .{ .callee = callee_index, .line = it.line, .memory = undefined };
        for (callee.frees.items) |e| {
            if (e.index >= c.args.len) continue;
            const by_value = e.index < callee.by_value.len and callee.by_value[e.index];
            for (it.rootsOf(c.args[e.index]).slice()) |r| {
                if (compose(r, e, by_value)) |m| try it.invalidate(m, cause);
            }
        }
        // The result comes after the call's effects: it's fresh.
        var result: Roots = .{};
        for (callee.returns.items) |e| {
            if (e.index >= c.args.len) continue;
            const by_value = e.index < callee.by_value.len and callee.by_value[e.index];
            for (it.rootsOf(c.args[e.index]).slice()) |r| if (compose(r, e, by_value)) |m| result.add(m);
        }
        for (callee.stores.items) |e| {
            if (e.index >= c.args.len) continue;
            const by_value = e.index < callee.by_value.len and callee.by_value[e.index];
            if (by_value) continue; // a copy: the caller's value is untouched
            // Only values from before the call: whether the result points into the old
            // or the new memory was already decided inside the callee (`toOwnedSlice`
            // stores after taking the slice, `addManyAsSlice` slices after growing).
            for (it.rootsOf(c.args[e.index]).slice()) |r| if (compose(r, e, false)) |m| try it.overwritten(m, null);
        }
        try it.define(@backingInt(inst_index), result, null);
    }

    /// Instructions that only consume operands.
    fn genericUses(it: *Interp, tag: Air.Inst.Tag, data: Air.Inst.Data) !void {
        switch (tag) {
            .add, .add_safe, .add_optimized, .add_wrap, .add_sat, .sub, .sub_safe, .sub_optimized, .sub_wrap, .sub_sat, .mul, .mul_safe, .mul_optimized, .mul_wrap, .mul_sat, .div_float, .div_float_optimized, .div_trunc, .div_trunc_optimized, .div_floor, .div_floor_optimized, .div_exact, .div_exact_optimized, .div_ceil, .div_ceil_optimized, .rem, .rem_optimized, .mod, .mod_optimized, .bit_and, .bit_or, .xor, .cmp_lt, .cmp_lt_optimized, .cmp_lte, .cmp_lte_optimized, .cmp_eq, .cmp_eq_optimized, .cmp_gte, .cmp_gte_optimized, .cmp_gt, .cmp_gt_optimized, .cmp_neq, .cmp_neq_optimized, .array_elem_val, .shl, .shl_exact, .shl_sat, .shr, .shr_exact, .atomic_store_unordered, .atomic_store_monotonic, .atomic_store_release, .atomic_store_seq_cst, .set_union_tag, .min, .max, .memset, .memset_safe, .memcpy, .memmove => {
                try it.use(data.bin_op.lhs);
                try it.use(data.bin_op.rhs);
            },
            .not, .bit_cast_safe, .int_from_ptr, .error_cast, .union_from_enum, .int_cast, .int_cast_safe, .trunc, .unwrap_errunion_err, .unwrap_errunion_err_ptr, .wrap_errunion_err, .slice_len, .get_union_tag => try it.use(data.ty_op.operand),
            .is_null, .is_non_null, .is_null_ptr, .is_non_null_ptr, .is_err, .is_non_err, .is_err_ptr, .is_non_err_ptr => try it.use(data.un_op),
            else => {},
        }
    }
};

/// A load through `alloc` with a pending field: what was stored there, narrowed to that
/// field when the stored value is itself a loaded value.
fn selectPending(r: Root, pending: Chain) ?Root {
    var out = r;
    for (pending.slice()) |f| out = out.valueField(f);
    return out;
}

fn detach(rs: Roots, location: Root) Roots {
    var out: Roots = .{};
    for (rs.slice()) |r| if (!r.loadedFrom(location)) out.add(r);
    return out;
}
