const std = @import("std");
const Allocator = std.mem.Allocator;

const Pair = struct { a: []u8, b: []u8 };

fn leakOnSecondAlloc(gpa: Allocator) !Pair {
    const a = try gpa.alloc(u8, 10); //~ missing-errdefer
    const b = try gpa.alloc(u8, 10);
    return .{ .a = a, .b = b };
}

fn ok(gpa: Allocator) !Pair {
    const a = try gpa.alloc(u8, 10);
    errdefer gpa.free(a);
    const b = try gpa.alloc(u8, 10);
    return .{ .a = a, .b = b };
}

fn errdeferTooLate(gpa: Allocator) !Pair {
    const a = try gpa.alloc(u8, 10); //~ missing-errdefer
    const b = try gpa.alloc(u8, 10);
    errdefer gpa.free(a);
    return .{ .a = a, .b = b };
}

fn deferIsFine(gpa: Allocator, w: *std.Io.Writer) !void {
    const s = try std.fmt.allocPrint(gpa, "{d}", .{1});
    defer gpa.free(s);
    try w.writeAll(s);
}

fn dupeThenWrite(gpa: Allocator, w: *std.Io.Writer, in: []const u8) ![]u8 {
    const s = try gpa.dupe(u8, in); //~ missing-errdefer
    s[0] = 'x';
    try w.writeAll("hi");
    return s;
}

fn createLeak(gpa: Allocator) !*Pair {
    const p = try gpa.create(Pair); //~ missing-errdefer
    p.* = .{ .a = try gpa.alloc(u8, 1), .b = &.{} };
    return p;
}

fn returnErrorLeak(gpa: Allocator, n: usize) ![]u8 {
    const buf = try gpa.alloc(u8, n); //~ missing-errdefer
    if (n > 100) return error.TooBig;
    return buf;
}

fn manualCleanup(gpa: Allocator, n: usize) ![]u8 {
    const buf = try gpa.alloc(u8, n);
    if (n > 100) {
        gpa.free(buf);
        return error.TooBig;
    }
    return buf;
}

fn catchReturnLeak(gpa: Allocator, w: *std.Io.Writer) ![]u8 {
    const buf = try gpa.alloc(u8, 4); //~ missing-errdefer
    w.writeAll("x") catch |err| return err;
    return buf;
}

fn movedIntoStruct(gpa: Allocator, self: *Pair) !void {
    const buf = try gpa.alloc(u8, 4);
    self.a = buf; // ownership now with self: stay quiet
    self.b = try gpa.alloc(u8, 4);
}

fn arenaIsFine(arena: Allocator) !Pair {
    const a = try arena.alloc(u8, 10);
    const b = try arena.alloc(u8, 10);
    return .{ .a = a, .b = b };
}

fn arenaLocalIsFine(gpa: Allocator) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();
    const a = try allocator.alloc(u8, 10);
    _ = try allocator.alloc(u8, a.len);
}

pub fn main() !void {
    const gpa = std.heap.page_allocator;
    const a = try gpa.alloc(u8, 10);
    _ = try gpa.alloc(u8, a.len); // main is skipped
}

test {
    const a = try std.testing.allocator.alloc(u8, 10);
    _ = try std.testing.allocator.alloc(u8, a.len); // tests are skipped
}

// ---- regressions from the corpus ----

const CodeGen = struct {
    fn alloc(cg: *CodeGen, ty: u32, init: ?u32) !u32 {
        _ = cg;
        _ = init;
        return ty;
    }
    fn store(cg: *CodeGen, id: u32) !void {
        _ = cg;
        _ = id;
    }
    // zig src/codegen/spirv: `cg.alloc` allocates an IR id, not memory.
    fn lower(cg: *CodeGen) !u32 {
        const tmp_id = try cg.alloc(1, null);
        try cg.store(tmp_id);
        return tmp_id;
    }
};

// zig lib/std/heap.zig test helpers: failed assertions aren't interesting leaks.
fn testHelper(allocator: Allocator) !void {
    const slice = try allocator.alloc(u8, 100);
    try std.testing.expect(slice.len == 100);
    allocator.free(slice);
}

// ghostty build scripts: `b.allocator` is arena-backed.
fn buildStep(b: *std.Build, libs: []const []const u8, extra: []const []const u8) !void {
    const a = try std.mem.join(b.allocator, " ", libs);
    _ = try std.mem.join(b.allocator, " ", extra);
    _ = a;
}

// zig src/link/MachO/Object.zig: errdefer one line too late.
fn readSection(allocator: Allocator, r: *std.Io.Reader, size: usize) ![]u8 {
    const data = try allocator.alloc(u8, size); //~ missing-errdefer
    try r.readSliceAll(data);
    errdefer allocator.free(data);
    if (data.len == 0) return error.InputOutput;
    return data;
}

// ghostty src/apprt/gtk/winproto/wayland/Globals.zig shape: non-OOM error leaks `self`.
fn initGlobals(alloc: Allocator, ok_: bool) !*Pair {
    const self = try alloc.create(Pair); //~ missing-errdefer
    self.* = .{ .a = &.{}, .b = &.{} };
    if (!ok_) return error.RoundtripFailed;
    return self;
}

// A struct initializer evaluates fields in order: the first slice leaks if a later
// field's `try` fails.
const Output = struct { out: []u8, err: []u8, code: u8 };
fn initializerLeak(gpa: std.mem.Allocator, out: *std.ArrayList(u8), err: *std.ArrayList(u8)) !Output {
    return .{
        .out = try out.toOwnedSlice(gpa), //~ missing-errdefer
        .err = try err.toOwnedSlice(gpa),
        .code = 0,
    };
}

// ok: the only `try` after the allocation is... none.
fn initializerLastAlloc(gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !Output {
    return .{
        .out = &.{},
        .err = try out.toOwnedSlice(gpa),
        .code = 0,
    };
}

// ok: an arena doesn't need individual frees.
fn initializerArena(arena: std.mem.Allocator, out: *std.ArrayList(u8), err: *std.ArrayList(u8)) !Output {
    return .{
        .out = try out.toOwnedSlice(arena),
        .err = try err.toOwnedSlice(arena),
        .code = 0,
    };
}
