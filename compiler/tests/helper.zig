const std = @import("std");

pub fn addMore(gpa: std.mem.Allocator, list: *std.ArrayList(u32)) !void {
    try list.append(gpa, 42);
}
