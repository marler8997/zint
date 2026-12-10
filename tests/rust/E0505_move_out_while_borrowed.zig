//! E0505: a value was moved out while it was still borrowed.
//! Zig copies instead of moving, so the index example is legal. The memory bug is when
//! the "move" transfers ownership and the new owner frees what the borrow points into.
const std = @import("std");
const Allocator = std.mem.Allocator;

// ok: the error index example. `eat` gets a copy; the reference stays valid.
const Value = struct { n: u32 };
fn borrow(val: *const Value) u32 {
    return val.n;
}
fn eat(val: Value) u32 {
    return val.n;
}
fn indexExample() u32 {
    const x: Value = .{ .n = 1 };
    const ref = &x;
    _ = eat(x);
    return borrow(ref);
}

// bug: the owner is consumed (freed) while a slice of it is still used.
fn consumedThenUsed(gpa: Allocator) !u8 {
    var list: std.ArrayList(u8) = .empty;
    try list.appendSlice(gpa, "abc");
    const items = list.items;
    list.deinit(gpa);
    return items[0]; //? E0505
}

// bug: ownership moves to a copy, the copy frees it, then the old borrow is used.
fn movedToCopyThenFreed(gpa: Allocator) !u8 {
    var list: std.ArrayList(u8) = .empty;
    try list.appendSlice(gpa, "abc");
    const items = list.items;
    var owner = list;
    owner.deinit(gpa);
    return items[0]; //? E0505
}

// bug: toOwnedSlice moves the buffer out, and can reallocate (shrink) it on the way.
fn toOwnedSliceThenUsed(gpa: Allocator) !u8 {
    var list: std.ArrayList(u8) = .empty;
    try list.ensureTotalCapacity(gpa, 64);
    list.appendSliceAssumeCapacity("abc");
    const first = &list.items[0];
    const owned = try list.toOwnedSlice(gpa);
    defer gpa.free(owned);
    return first.*; //? E0505
}
