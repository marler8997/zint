const std = @import("std");

const Point = struct { x: i32, y: i32 };
const Holder = struct { p: *const i32 };

fn retLocalAddr() *i32 {
    var x: i32 = 5;
    x += 1;
    return &x; //~ stack-escape
}

fn retParamAddr(p: Point) *const Point {
    return &p; //~ stack-escape
}

fn retParamField(p: Point) *const i32 {
    return &p.x; //~ stack-escape
}

fn retPtrParamField(p: *const Point) *const i32 {
    return &p.x; // fine: p points at caller memory
}

fn retArraySlice(n: usize) []const u8 {
    var buf: [64]u8 = undefined;
    @memset(buf[0..n], 'a');
    return buf[0..n]; //~ stack-escape
}

fn retArrayInitSlice() []u8 {
    var buf = [_]u8{ 1, 2, 3 };
    return buf[0..]; //~ stack-escape
}

fn retViaAlias(n: usize) []const u8 {
    var buf: [64]u8 = undefined;
    const s = buf[0..n];
    return s; //~ stack-escape
}

fn retViaPtrAlias() *const [4]u8 {
    var buf: [4]u8 = .{ 1, 2, 3, 4 };
    buf[0] = 9;
    const p = &buf;
    return p; //~ stack-escape
}

fn retInStruct() Holder {
    var x: i32 = 1;
    x += 1;
    return .{ .p = &x }; //~ stack-escape
}

fn retThroughCast() *anyopaque {
    var x: u32 = 1;
    x += 1;
    return @ptrCast(&x); //~ stack-escape
}

fn retConditional(c: bool, other: *i32) *i32 {
    var x: i32 = 1;
    x += 1;
    return if (c) &x else other; //~ stack-escape
}

fn retRuntimeConst(v: i32) *const i32 {
    const x = v + 1;
    return &x; //~ stack-escape
}

// comptime-known consts are static: these are fine.
fn retComptimeConst() *const i32 {
    const x: i32 = 42;
    return &x;
}

fn retComptimeTable() []const u8 {
    const table = [_]u8{ 1, 2, 3 };
    return &table;
}

fn retComptimeBlock(comptime n: usize) []const u8 {
    comptime var buf: [n]u8 = undefined;
    comptime {
        for (&buf) |*b| b.* = 'x';
    }
    const final = buf;
    return &final;
}

fn retSliceParam(s: []const u8) []const u8 {
    return s[1..]; // fine: slice of caller memory
}

fn retUnknownTypeField(gpa: std.mem.Allocator) !*u8 {
    var list = try makeList(gpa);
    return &list.items[0]; // unknown type of `list`: stay quiet
}

fn makeList(gpa: std.mem.Allocator) !std.ArrayList(u8) {
    _ = gpa;
    return .empty;
}

fn Generic(comptime T: type) type {
    return struct {
        v: T,
        fn get(self: @This()) *const T {
            return &self.v; //~ stack-escape
        }
    };
}

test {
    _ = Generic(u8);
}

// ---- regressions from the corpus (zig std, ghostty, tigerbeetle) ----

fn List(comptime T: type) type {
    return struct {
        const Self = @This();
        const Slice = []T;
        items: Slice,
        // std.ArrayList.lastPtr: `items` is a slice alias, so this points at the heap.
        fn lastPtr(self: Self) ?*T {
            if (self.items.len == 0) return null;
            return &self.items[self.items.len - 1];
        }
    };
}

const WipNav = struct { w: u32 };
const Adapter = struct {
    nav: *WipNav,
    inline_arr: [4]u32,
    // zig src/link/Dwarf.zig: path goes through a pointer field.
    fn writer(ctx: @This()) *u32 {
        return &ctx.nav.w;
    }
    fn inlineElem(ctx: @This()) *const u32 {
        return &ctx.inline_arr[0]; //~ stack-escape
    }
};

const Outer = struct { inner: Point };
fn nestedByValue(o: Outer) *const i32 {
    return &o.inner.x; //~ stack-escape
}

// ghostty src/extra/fish.zig: all-comptime params, only evaluated at comptime.
fn comptimeOnlyDescription(comptime help: []const u8) []const u8 {
    var out: [help.len]u8 = undefined;
    @memcpy(&out, help);
    return out[0..];
}

// ghostty src/terminal/x11_color.zig: comptime-only via eval branch quota.
fn entriesArray() []const u8 {
    @setEvalBranchQuota(1_000_000);
    var result: [3]u8 = undefined;
    result[0] = 1;
    const final = result;
    return &final;
}

// tupleapp windows/sketch.zig: `inline` does not extend the local's lifetime.
pub inline fn alloca(comptime size: usize) *[size]u8 {
    var buffer: [size]u8 = undefined;
    return &buffer; //~ stack-escape
}

test {
    _ = List(u8);
}

// ---- threads ----

fn readTwo(x: *const u32, y: *const u32) void {
    _ = x.* + y.*;
}

fn threadDetached(a: u32, b: u32) !void {
    const x = a;
    const y = b;
    const t = try std.Thread.spawn(.{}, readTwo, .{ &x, &y }); //~ stack-escape
    t.detach();
}

fn threadJoined(a: u32, b: u32) !void {
    const x = a;
    const y = b;
    const t = try std.Thread.spawn(.{}, readTwo, .{ &x, &y });
    t.join();
}

fn threadJoinedByDefer(a: u32, b: u32) !void {
    const x = a;
    const y = b;
    const t = try std.Thread.spawn(.{}, readTwo, .{ &x, &y });
    defer t.join();
}

// ---- block-escape (opt-in) ----

const Holder = struct { p: ?*const u32 = null, other: u32 = 0 };

fn storedThenReadAfterBlock(n: u32) u32 {
    var h: Holder = .{};
    {
        const y = n;
        h.p = &y;
    }
    return h.p.?.*; //~ block-escape
}

fn breakSliceOfBlockBuffer(src: []const u8) u8 {
    const s = blk: {
        var buf: [16]u8 = undefined;
        @memcpy(buf[0..src.len], src);
        break :blk buf[0..src.len];
    };
    return s[0]; //~ block-escape
}

// std.Thread.setName-style storage that's outside the block: fine.
fn bufferOutsideBlock(src: []const u8) u8 {
    var buf: [16]u8 = undefined;
    const s = blk: {
        const copy = buf[0..src.len];
        @memcpy(copy, src);
        break :blk copy;
    };
    return s[0];
}

// Objdump/archive.zig-style: another field of the holder is used, not the stored one.
fn otherFieldUsed(n: u32) u32 {
    var h: Holder = .{};
    {
        const y = n;
        h.p = &y;
        h.p = null;
    }
    return h.other;
}

// TigerBeetle zig_zag_merge.zig-style: a defer restores the slot before the block ends.
fn restoredByDefer(slots: []*const u32, n: u32) u32 {
    {
        const y = n;
        const saved = slots[0];
        defer slots[0] = saved;
        slots[0] = &y;
    }
    return slots[0].*;
}

// ghostty open.zig-style: the use is in the other branch of the if.
fn otherBranch(c: bool, n: u32) u32 {
    var h: Holder = .{};
    if (c) {
        const y = n;
        h.p = &y;
        return 0;
    } else {
        return if (h.p) |p| p.* else 1;
    }
}

// ---- stored-escape (opt-in) ----

fn storeStackSlice(gpa: std.mem.Allocator, names: *std.ArrayList([]const u8), input: []const u8) !void {
    var buf: [64]u8 = undefined;
    @memcpy(buf[0..input.len], input);
    try names.append(gpa, buf[0..input.len]); //~ stored-escape
}

fn storeDeferFreed(gpa: std.mem.Allocator, map: *std.StringHashMapUnmanaged(u32), key: []const u8) !void {
    const tmp = try gpa.dupe(u8, key);
    defer gpa.free(tmp);
    try map.put(gpa, tmp, 1); //~ stored-escape
}

const Ctx2 = struct { cur: ?*const u32 = null };

fn storeAddressInParam(c: *Ctx2, n: u32) void {
    const local = n;
    c.cur = &local; //~ stored-escape
}

// Scoped push: the defer pops it before returning.
fn scopedPush(gpa: std.mem.Allocator, stack: *std.ArrayList(*const u32), n: u32) !void {
    const local = n;
    try stack.append(gpa, &local);
    defer _ = stack.pop();
}

// sparc64 CodeGen-style: ownership moves out, and the local is reset before its defer.
fn ownershipMoved(gpa: std.mem.Allocator, owner: *std.ArrayList(u8)) !void {
    var tmp: std.ArrayList(u8) = .empty;
    defer tmp.deinit(gpa);
    try tmp.append(gpa, 1);
    owner.* = tmp;
    tmp = .empty;
}

// Stored into a local container: nothing outlives the function.
fn localContainer(gpa: std.mem.Allocator, input: []const u8) !usize {
    var buf: [64]u8 = undefined;
    @memcpy(buf[0..input.len], input);
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(gpa);
    try names.append(gpa, buf[0..input.len]);
    return names.items.len;
}

// ghostty e9edd21bed: an argv array literal with a runtime element is a temporary in
// this frame.
const Cmd = struct { argv: []const []const u8 };
fn openCommand(url: []const u8) Cmd {
    return .{ .argv = &.{ "xdg-open", url } }; //~ stack-escape
}

fn returnTempSlice(a: u32, b: u32) []const u32 {
    return &[_]u32{ a, b }; //~ stack-escape
}

fn tempHeldInConst(url: []const u8) Cmd {
    const argv = &[_][]const u8{ "open", url };
    return .{ .argv = argv }; //~ stack-escape
}

// ok: every element is comptime-known, so the array is static.
fn staticArgv() Cmd {
    return .{ .argv = &.{ "xdg-open", "--help" } };
}

// ok: a comptime-known const element.
const default_url = "https://example.com";
fn staticArgvConst() Cmd {
    return .{ .argv = &.{ "xdg-open", default_url } };
}

// ok: the temporary is only used during the call.
fn tempPassedToCall(url: []const u8) usize {
    return countArgs(&.{ "xdg-open", url });
}
fn countArgs(argv: []const []const u8) usize {
    return argv.len;
}

// ok: an empty array literal, whatever its element type.
fn emptyItems(comptime T: type, n: usize) []T {
    const F = Elem(T);
    if (n == 0) return &[_]F{};
    unreachable;
}
fn Elem(comptime T: type) type {
    return T;
}

// ghostty e9edd21bed: Child.init keeps argv, so the returned Child points into this frame.
const OpenCommand = struct { child: std.process.Child };
fn openChild(gpa: std.mem.Allocator, url: []const u8) OpenCommand {
    return .{ .child = std.process.Child.init(&.{ "xdg-open", url }, gpa) }; //~ stack-escape
}

fn returnFba() std.heap.FixedBufferAllocator {
    var buf: [64]u8 = undefined;
    return std.heap.FixedBufferAllocator.init(&buf); //~ stack-escape
}

fn returnFixedList() std.ArrayList(u8) {
    var buf: [64]u8 = undefined;
    return .initBuffer(&buf); //~ stack-escape
}

// ok: the buffer is the caller's.
fn fbaOverParam(buf: []u8) std.heap.FixedBufferAllocator {
    return std.heap.FixedBufferAllocator.init(buf);
}

// ok: a static argv.
fn openChildStatic(gpa: std.mem.Allocator) OpenCommand {
    return .{ .child = std.process.Child.init(&.{ "xdg-open", "--help" }, gpa) };
}
