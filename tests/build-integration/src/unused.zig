//! Not imported by anything: zint must not analyze it.
const std = @import("std");

fn notCompiled(gpa: std.mem.Allocator, list: *std.ArrayList(u8)) !u8 {
    const items = list.items;
    try list.appendSlice(gpa, "abc");
    return items[0];
}
