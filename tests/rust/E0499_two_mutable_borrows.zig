//! E0499: a variable was borrowed as mutable more than once.
//! Two `*T` to the same place are legal in Zig. It only becomes a memory bug when one
//! of them reallocates what the other points into.
const std = @import("std");
const Allocator = std.mem.Allocator;

// ok: the error index example. Two pointers, nothing reallocates.
fn twoPointers() void {
    var i: i32 = 0;
    const x = &i;
    const a = &i;
    a.* += 1;
    x.* += 1;
}

// ok: two pointers to different elements (Rust rejects `&mut v[0]` with `&mut v[1]`).
fn splitElements(list: *std.ArrayList(u32)) void {
    const first = &list.items[0];
    const second = &list.items[1];
    first.* += second.*;
}

// bug: the second mutable use reallocates what the first points into.
fn secondUseReallocates(gpa: Allocator, list: *std.ArrayList(u32)) !void {
    const first = &list.items[0];
    try list.append(gpa, 7);
    first.* = 1; //? E0499
}
