const std = @import("std");

pub fn run(gpa: std.mem.Allocator) !void {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(gpa);
    try list.append(gpa, 1);
    const items = list.items;
    try list.appendSlice(gpa, "more");
    std.debug.print("{d}\n", .{items[0]}); // finding in a file imported by path
}
