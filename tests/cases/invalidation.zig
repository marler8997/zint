const std = @import("std");
const Allocator = std.mem.Allocator;

const Item = struct { a: u32, b: u32 };

fn ptrThenAppend(gpa: Allocator, list: *std.ArrayList(Item)) !void {
    const p = &list.items[0];
    try list.append(gpa, .{ .a = 1, .b = 2 });
    p.a = 3; //~ invalidation
}

fn sliceThenAppend(gpa: Allocator, list: *std.ArrayList(u8)) !u8 {
    const items = list.items;
    try list.appendSlice(gpa, "abc");
    return items[0]; //~ invalidation
}

fn lenIsFine(gpa: Allocator, list: *std.ArrayList(u8)) !usize {
    const items = list.items;
    try list.appendSlice(gpa, "abc");
    return items.len; // only the length: stale but not a memory error
}

fn getOrPutThenPut(gpa: Allocator, map: *std.StringHashMapUnmanaged(u32)) !void {
    const gop = try map.getOrPut(gpa, "a");
    if (!gop.found_existing) {
        try map.put(gpa, "b", 2);
        gop.value_ptr.* = 1; //~ invalidation
    }
}

fn getPtrCapture(gpa: Allocator, map: *std.AutoHashMapUnmanaged(u32, u32)) !void {
    if (map.getPtr(1)) |v| {
        try map.put(gpa, 2, 2);
        v.* += 1; //~ invalidation
    }
}

fn reborrowIsFine(gpa: Allocator, list: *std.ArrayList(Item)) !void {
    var p = &list.items[0];
    try list.append(gpa, .{ .a = 1, .b = 2 });
    p = &list.items[0];
    p.a = 3;
}

fn assumeCapacityIsFine(gpa: Allocator, list: *std.ArrayList(Item)) !void {
    try list.ensureUnusedCapacity(gpa, 2);
    const p = list.addOneAssumeCapacity();
    list.appendAssumeCapacity(.{ .a = 1, .b = 2 });
    p.a = 3;
}

fn branchesAreFine(gpa: Allocator, list: *std.ArrayList(Item), c: bool) !void {
    const p = &list.items[0];
    if (c) {
        try list.append(gpa, .{ .a = 1, .b = 2 });
    } else {
        p.a = 3;
    }
}

fn earlyReturnIsFine(gpa: Allocator, list: *std.ArrayList(Item), c: bool) !void {
    const p = &list.items[0];
    if (c) {
        try list.append(gpa, .{ .a = 1, .b = 2 });
        return;
    }
    p.a = 3;
}

fn conditionalAppend(gpa: Allocator, list: *std.ArrayList(Item), c: bool) !void {
    const p = &list.items[0];
    if (c) try list.append(gpa, .{ .a = 1, .b = 2 });
    p.a = 3; //~ invalidation
}

fn deferIsFine(gpa: Allocator) !u8 {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(gpa);
    try list.append(gpa, 1);
    const items = list.items;
    return items[0];
}

fn useAfterDeinit(gpa: Allocator) !u8 {
    var list: std.ArrayList(u8) = .empty;
    try list.append(gpa, 1);
    const items = list.items;
    list.deinit(gpa);
    return items[0]; //~ use-after-free
}

fn appendWhileIterating(gpa: Allocator, list: *std.ArrayList(u32)) !void {
    for (list.items) |x| {
        if (x > 10) try list.append(gpa, x / 2); //~ invalidation
    }
}

fn appendThenBreakIsFine(gpa: Allocator, list: *std.ArrayList(u32)) !void {
    for (list.items) |x| {
        if (x > 10) {
            try list.append(gpa, x / 2);
            break;
        }
    }
}

fn putWhileIterating(gpa: Allocator, map: *std.AutoHashMapUnmanaged(u32, u32)) !void {
    var it = map.iterator();
    while (it.next()) |e| {
        try map.put(gpa, e.key_ptr.* + 1, 0); //~ invalidation
    }
}

fn loopBack(gpa: Allocator, list: *std.ArrayList(u32), n: usize) !void {
    const first = &list.items[0];
    var i: usize = 0;
    while (i < n) : (i += 1) {
        first.* += 1;
        try list.append(gpa, 0); //~ invalidation
    }
}

fn fixedCapacityIsFine(buf: *Bounded) void {
    const p = &buf.items[0];
    buf.append(1); // not fallible: fixed-capacity container, no reallocation
    p.* = 2;
}

const Bounded = struct {
    items: [8]u32,
    len: usize,
    fn append(b: *Bounded, x: u32) void {
        b.items[b.len] = x;
        b.len += 1;
    }
};

// ---- through same-file helpers (summaries) ----

const Pool = struct {
    gpa: Allocator,
    map: std.StringHashMapUnmanaged(u32),
    list: std.ArrayList(Item),

    fn intern(pool: *Pool, s: []const u8) !u32 {
        const gop = try pool.map.getOrPut(pool.gpa, s);
        if (!gop.found_existing) gop.value_ptr.* = pool.map.count();
        return gop.value_ptr.*;
    }

    fn internTwice(pool: *Pool, s: []const u8) !u32 {
        _ = try pool.intern(s);
        return pool.intern(s);
    }

    fn addItem(pool: *Pool) !*Item {
        return pool.list.addOne(pool.gpa);
    }

    fn recursive(pool: *Pool, key: []const u8) !void {
        const gop = try pool.map.getOrPut(pool.gpa, key);
        if (gop.found_existing) return;
        gop.value_ptr.* = try pool.internTwice("child"); //~ invalidation-indirect
    }

    fn twoItems(pool: *Pool) !void {
        const a = try pool.addItem();
        const b = try pool.addItem();
        a.* = .{ .a = 1, .b = 1 }; //~ invalidation-indirect
        b.* = .{ .a = 2, .b = 2 };
    }

    fn differentContainerIsFine(pool: *Pool) !void {
        const gop = try pool.map.getOrPut(pool.gpa, "k");
        _ = try pool.addItem();
        gop.value_ptr.* = 1;
    }
};

fn freeHelper(gpa: Allocator, list: *std.ArrayList(Item)) !void {
    try list.append(gpa, .{ .a = 0, .b = 0 });
}

fn viaFreeFunction(gpa: Allocator, list: *std.ArrayList(Item)) !void {
    const p = &list.items[0];
    try freeHelper(gpa, list);
    p.b = 1; //~ invalidation-indirect
}

// ---- regressions from the corpus ----

const Edge = struct { label: []const u8, node: u32 };

// zig src/link/MachO/dyld_info/Trie.zig: slicing a slice *field* of an element points
// at the label bytes, not into `edges`.
fn sliceOfElementField(gpa: Allocator, edges: *std.ArrayList(Edge), i: usize) !void {
    const edge = &edges.items[i];
    const to_label = edge.label[1..];
    try edges.append(gpa, .{ .label = "", .node = 0 });
    edges.items[0].label = to_label;
}

fn addrOfElementField(gpa: Allocator, edges: *std.ArrayList(Edge), i: usize) !void {
    const edge = &edges.items[i];
    const node = &edge.node;
    try edges.append(gpa, .{ .label = "", .node = 0 });
    node.* = 1; //~ invalidation
}

// zig src/link/Elf/synthetic_sections.zig: the reallocating call's result replaces the
// borrow, so the old pointer is never used again.
fn reassignedFromRealloc(gpa: Allocator, list: *std.ArrayList(Item)) !void {
    var last = try list.addOne(gpa);
    last.a = 1;
    last = try list.addOne(gpa);
    last.b = 2;
}

// zig src/Air/Liveness.zig: iterator variable reused for another map before the loop.
fn iteratorReused(gpa: Allocator, a: *std.AutoHashMapUnmanaged(u32, void), b: *std.AutoHashMapUnmanaged(u32, void)) !void {
    var it = a.keyIterator();
    while (it.next()) |k| _ = k;
    it = b.keyIterator();
    while (it.next()) |k| try a.put(gpa, k.*, {});
}
