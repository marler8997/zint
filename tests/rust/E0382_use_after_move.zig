//! E0382: a variable was used after its contents were moved elsewhere.
//! Zig copies, so using the original is legal. It's a memory bug when both copies own
//! the same allocation and one frees it.
const std = @import("std");
const Allocator = std.mem.Allocator;

// ok: the error index example. `y` is a copy.
const MyStruct = struct { s: u32 };
fn indexExample() u32 {
    var x: MyStruct = .{ .s = 5 };
    const y = x;
    x.s = 6;
    return x.s + y.s;
}

// bug: the copy frees the buffer, then the original is used.
fn copyFreesThenOriginalUsed(gpa: Allocator) !u8 {
    var a: std.ArrayList(u8) = .empty;
    try a.appendSlice(gpa, "abc");
    var b = a;
    b.deinit(gpa);
    return a.items[0]; //? E0382
}

// bug: both copies are freed.
fn doubleFree(gpa: Allocator) !void {
    var a: std.ArrayList(u8) = .empty;
    try a.appendSlice(gpa, "abc");
    var b = a;
    b.deinit(gpa);
    a.deinit(gpa); //? E0382
}
