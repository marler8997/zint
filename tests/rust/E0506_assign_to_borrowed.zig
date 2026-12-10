//! E0506: an attempt was made to assign to a borrowed value.
//! Assigning to a variable that a pointer refers to is legal in Zig: the pointer sees the
//! new value. It's a memory bug when the assignment changes what the pointer's memory
//! means: a union's active field, or an optional becoming null.
const std = @import("std");

// ok: the error index example. `fancy_ref` sees the new value.
const FancyNum = struct { num: u8 };
fn indexExample() u8 {
    var fancy_num: FancyNum = .{ .num = 5 };
    const fancy_ref = &fancy_num;
    fancy_num = .{ .num = 6 };
    return fancy_num.num + fancy_ref.num;
}

const Shape = union(enum) {
    circle: f32,
    rect: struct { w: u32, h: u32 },
};

// bug: a pointer into one union field, then the union is reassigned to another field.
fn unionFieldReassigned(s: *Shape) u32 {
    const rect = &s.rect;
    s.* = .{ .circle = 1.5 };
    return rect.w; //? E0506
}

// bug: a pointer to an optional's payload, then the optional is set to null.
fn optionalPayloadCleared(opt: *?[4]u8) u8 {
    const payload = &opt.*.?;
    opt.* = null;
    return payload[0]; //? E0506
}
