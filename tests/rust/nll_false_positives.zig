//! Safe code that Rust's borrow checker (NLL) rejects, or used to; Polonius accepts these.
//! A Zig analyzer should accept them too.
const std = @import("std");
const Allocator = std.mem.Allocator;

// ok: NLL problem case #3: return a borrow on one path, mutate on the other.
fn getOrInsert(gpa: Allocator, map: *std.AutoHashMapUnmanaged(u32, u32), key: u32) !*u32 {
    if (map.getPtr(key)) |v| return v;
    try map.put(gpa, key, 0);
    return map.getPtr(key).?;
}

// ok: the value is copied out before the mutation.
fn copiedOut(gpa: Allocator, list: *std.ArrayList(u32)) !void {
    const first = list.items[0];
    try list.append(gpa, first);
}

// ok: reading the length in the arguments (a two-phase borrow in Rust).
fn lenInArgs(gpa: Allocator, list: *std.ArrayList(usize)) !void {
    try list.append(gpa, list.items.len);
}

// ok: a loop that takes the pointer again after each append.
fn regrowEachIteration(gpa: Allocator, list: *std.ArrayList(u32), n: usize) !void {
    for (0..n) |_| {
        try list.append(gpa, 0);
        const last = &list.items[list.items.len - 1];
        last.* = 1;
    }
}

// ok: disjoint fields of the same struct, where one grows (Rust rejects this when the
// accesses go through methods on the struct).
const Two = struct { a: std.ArrayList(u32), b: std.ArrayList(u32) };
fn disjointFields(gpa: Allocator, t: *Two) !void {
    const first_b = &t.b.items[0];
    try t.a.append(gpa, first_b.*);
    first_b.* = 0;
}
