const std = @import("std");

pub fn run(gpa: std.mem.Allocator) !void {
    var map: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer map.deinit(gpa);
    const gop = try map.getOrPut(gpa, 1);
    try map.put(gpa, 2, 2);
    gop.value_ptr.* = 1; // finding in a named module
}
