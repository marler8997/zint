const std = @import("std");
const helper = @import("helper.zig");
const util = @import("util");

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    var list: std.ArrayList(u32) = .empty;
    defer list.deinit(gpa.allocator());
    try list.append(gpa.allocator(), 1);
    const first = &list.items[0];
    try list.append(gpa.allocator(), 2);
    first.* = 3; // finding in the root file
    try helper.run(gpa.allocator());
    try util.run(gpa.allocator());
}
