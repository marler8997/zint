//! E0521: borrowed data escapes outside of a closure: a borrowed `el` stored into a list
//! that outlives it. In Zig: storing a slice of a buffer that's reused or freed into a
//! longer-lived container without copying it. A common real Zig bug.
const std = @import("std");
const Allocator = std.mem.Allocator;

// bug: every stored name points into `buf`, which is overwritten on each iteration.
fn storeSlicesOfReusedBuffer(gpa: Allocator, names: *std.ArrayList([]const u8), inputs: []const []const u8) !void {
    var buf: [64]u8 = undefined;
    for (inputs) |input| {
        const name = buf[0..input.len];
        @memcpy(name, input);
        try names.append(gpa, name); //? E0521
    }
}

// bug: a temporary allocation stored as a key, then freed.
fn storeThenFree(gpa: Allocator, map: *std.StringHashMapUnmanaged(u32), key: []const u8) !void {
    const tmp = try std.ascii.allocLowerString(gpa, key);
    defer gpa.free(tmp);
    try map.put(gpa, tmp, 1); //? E0521
}

// ok: the stored slice is a copy the container owns.
fn storeCopy(gpa: Allocator, names: *std.ArrayList([]const u8), input: []const u8) !void {
    try names.append(gpa, try gpa.dupe(u8, input));
}
