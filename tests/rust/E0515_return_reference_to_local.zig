//! E0515: a reference to a local variable was returned.
//! Zig rejects the plainest form (`return &x;`) itself; the rest compile.
const std = @import("std");
const Allocator = std.mem.Allocator;

// bug: the error index example, through an alias so the compiler doesn't catch it. The
// value must be runtime-known: a comptime-known `const` is static, and `&x` is fine.
fn getDanglingReference(n: i32) *const i32 {
    const x: i32 = n + 1;
    const p = &x;
    return p; //? E0515
}

// bug: a slice of a local array.
fn sliceOfLocal() []const u8 {
    var buf: [8]u8 = undefined;
    @memcpy(buf[0..2], "hi");
    return buf[0..2]; //? E0515
}

// bug: the index's iterator example: a view into a local list that's freed on return.
fn danglingItems(gpa: Allocator) ![]const i32 {
    var v: std.ArrayList(i32) = .empty;
    defer v.deinit(gpa);
    try v.appendSlice(gpa, &.{ 1, 2, 3 });
    return v.items; //? E0515
}

// bug: the address of a by-value parameter.
fn addressOfParam(x: u32) *const u32 {
    return &x; //? E0515
}

// ok: the caller owns the memory.
fn ownedItems(gpa: Allocator) ![]i32 {
    var v: std.ArrayList(i32) = .empty;
    errdefer v.deinit(gpa);
    try v.appendSlice(gpa, &.{ 1, 2, 3 });
    return v.toOwnedSlice(gpa);
}
