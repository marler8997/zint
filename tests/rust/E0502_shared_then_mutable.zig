//! E0502: borrowed as immutable, then borrowed again as mutable while the first is live.
//! The Rust Book's version of this error is a reference into a Vec held across `push`.
const std = @import("std");
const Allocator = std.mem.Allocator;

// ok: the error index example. Reading through `y` after mutating through `a` is fine.
fn bar(x: *i32) void {
    x.* += 1;
}
fn indexExample(a: *i32) void {
    const y = &a;
    bar(a);
    std.debug.print("{d}\n", .{y.*.*});
}

// bug: the Rust Book example: `let first = &v[0]; v.push(6); println!("{first}")`.
fn bookExample(gpa: Allocator, v: *std.ArrayList(i32)) !void {
    const first = &v.items[0];
    try v.append(gpa, 6);
    std.debug.print("{d}\n", .{first.*}); //? E0502
}

// bug: a slice of the items held across appendSlice.
fn sliceAcrossAppend(gpa: Allocator, v: *std.ArrayList(u8)) !u8 {
    const items = v.items;
    try v.appendSlice(gpa, "abc");
    return items[0]; //? E0502
}

// bug: a hash map value pointer held across an insert.
fn mapValueAcrossPut(gpa: Allocator, map: *std.AutoHashMapUnmanaged(u32, u32)) !void {
    const v = map.getPtr(1) orelse return;
    try map.put(gpa, 2, 2);
    v.* += 1; //? E0502
}

// bug: iterating a list while appending to it.
fn appendWhileIterating(gpa: Allocator, v: *std.ArrayList(u32)) !void {
    for (v.items) |x| {
        if (x > 10) try v.append(gpa, x / 2); //? E0502
    }
}

// ok: the reference is taken again after the append.
fn reborrow(gpa: Allocator, v: *std.ArrayList(i32)) !void {
    _ = &v.items[0];
    try v.append(gpa, 6);
    const first = &v.items[0];
    first.* = 1;
}
