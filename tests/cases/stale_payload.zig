const std = @import("std");

const Shape = union(enum) {
    circle: f32,
    rect: struct { w: u32, h: u32 },
    none,
};

fn unionOtherField(s: *Shape) u32 {
    const rect = &s.rect;
    s.* = .{ .circle = 1.5 };
    return rect.w; //~ stale-payload
}

fn unionVoidField(s: *Shape) u32 {
    const rect = &s.rect;
    s.* = .none;
    return rect.h; //~ stale-payload
}

fn optionalNull(opt: *?[4]u8) u8 {
    const payload = &opt.*.?;
    opt.* = null;
    return payload[0]; //~ stale-payload
}

fn localOptional(n: u8) u8 {
    var opt: ?[4]u8 = .{ n, 0, 0, 0 };
    const payload = &opt.?;
    opt = undefined;
    return payload[0]; //~ stale-payload
}

// ok: the same field again updates the payload in place.
fn unionSameField(s: *Shape) u32 {
    const rect = &s.rect;
    s.* = .{ .rect = .{ .w = 1, .h = 2 } };
    return rect.w;
}

// ok: a new non-null value updates the optional's payload in place.
fn optionalNewValue(opt: *?[4]u8) u8 {
    const payload = &opt.*.?;
    opt.* = .{ 1, 2, 3, 4 };
    return payload[0];
}

// ok: the pointer is taken again after the assignment.
fn takenAgain(s: *Shape) f32 {
    _ = &s.rect;
    s.* = .{ .circle = 1.5 };
    const c = &s.circle;
    return c.*;
}

// ok: the new value isn't a literal, so the active field is unknown; stay quiet.
fn unknownNewValue(s: *Shape, other: Shape) u32 {
    const rect = &s.rect;
    s.* = other;
    return rect.w;
}

// ok: reassigned in a branch, used after; not certain, so not reported.
fn branchReassign(s: *Shape, c: bool) u32 {
    const rect = &s.rect;
    if (c) s.* = .none;
    return rect.w;
}

// ok: a struct, not a union.
const Pair = struct { a: u32, b: u32 };
fn structField(p: *Pair) u32 {
    const a = &p.a;
    p.* = .{ .b = 2, .a = 3 };
    return a.*;
}
