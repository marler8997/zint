const std = @import("std");
const Allocator = std.mem.Allocator;

fn sameLine(gpa: Allocator, list: *std.ArrayList(u32)) !void {
    const p = &list.items[0];
    try list.append(gpa, 1);
    p.* = 2; // zint-ignore invalidation: capacity reserved by the caller
}

fn lineAbove(gpa: Allocator, list: *std.ArrayList(u32)) !void {
    const p = &list.items[0];
    try list.append(gpa, 1);
    // zint-ignore invalidation, missing-errdefer: capacity reserved by the caller
    p.* = 2;
}

fn otherCheckNamed(gpa: Allocator, list: *std.ArrayList(u32)) !void {
    const p = &list.items[0];
    try list.append(gpa, 1);
    p.* = 2; //~ invalidation
    // zint-ignore stack-escape: doesn't cover the invalidation finding below
}

fn notDirectlyAbove(gpa: Allocator, list: *std.ArrayList(u32)) !void {
    const p = &list.items[0];
    // zint-ignore invalidation: too far from the finding to count
    try list.append(gpa, 1);
    p.* = 2; //~ invalidation
}
