const std = @import("std");
const helper = @import("helper.zig");

// bug: append in the same function.
fn direct(gpa: std.mem.Allocator, list: *std.ArrayList(u32)) !u32 {
    const first = &list.items[0];
    try list.append(gpa, 1);
    return first.*; // bug
}

// bug: through a helper in another file.
fn crossFile(gpa: std.mem.Allocator, list: *std.ArrayList(u32)) !void {
    const first = &list.items[0];
    try helper.addMore(gpa, list);
    first.* = 2; // bug
}

// bug: a slice held across growth.
fn sliceHeld(gpa: std.mem.Allocator, list: *std.ArrayList(u32)) !u32 {
    const items = list.items;
    try list.appendSlice(gpa, &.{ 1, 2, 3 });
    return items[0]; // bug
}

// bug: use after deinit.
fn afterDeinit(gpa: std.mem.Allocator) !u32 {
    var list: std.ArrayList(u32) = .empty;
    try list.append(gpa, 1);
    const first = &list.items[0];
    list.deinit(gpa);
    return first.*; // bug
}

// bug: hash map getPtr then put.
fn mapPut(gpa: std.mem.Allocator, map: *std.AutoHashMapUnmanaged(u32, u32)) !u32 {
    const gop = try map.getOrPut(gpa, 1);
    try map.put(gpa, 2, 2);
    return gop.value_ptr.*; // bug
}

// ok: taken again after the append.
fn retaken(gpa: std.mem.Allocator, list: *std.ArrayList(u32)) !u32 {
    try list.append(gpa, 1);
    const first = &list.items[0];
    return first.*;
}

// ok: capacity reserved first, appendAssumeCapacity never reallocates.
fn reserved(gpa: std.mem.Allocator, list: *std.ArrayList(u32)) !u32 {
    try list.ensureUnusedCapacity(gpa, 1);
    const first = &list.items[0];
    list.appendAssumeCapacity(7);
    return first.*;
}

// ok: a pointer to the list itself, not its items.
fn listPointer(gpa: std.mem.Allocator, list: *std.ArrayList(u32)) !usize {
    const l = list;
    try list.append(gpa, 1);
    return l.items.len;
}

// ok: the call that grows is on an error path that returns.
fn errorPath(gpa: std.mem.Allocator, list: *std.ArrayList(u32), bad: bool) !u32 {
    const first = &list.items[0];
    if (bad) {
        try list.append(gpa, 1);
        return error.Bad;
    }
    return first.*;
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    var list: std.ArrayList(u32) = .empty;
    defer list.deinit(gpa);
    try list.append(gpa, 1);
    var map: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer map.deinit(gpa);
    _ = try direct(gpa, &list);
    try crossFile(gpa, &list);
    _ = try sliceHeld(gpa, &list);
    _ = try afterDeinit(gpa);
    _ = try mapPut(gpa, &map);
    _ = try retaken(gpa, &list);
    _ = try reserved(gpa, &list);
    _ = try listPointer(gpa, &list);
    _ = try errorPath(gpa, &list, false);
}
