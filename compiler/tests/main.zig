const std = @import("std");
const helper = @import("helper.zig");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    var list: std.ArrayList(u32) = .empty;
    defer list.deinit(gpa);
    try list.append(gpa, 1);
    const first = &list.items[0];
    try helper.addMore(gpa, &list);
    first.* = 2;
}
