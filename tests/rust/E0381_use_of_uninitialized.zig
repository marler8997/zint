//! E0381: an uninitialized variable was used.
//! Zig makes this explicit (`= undefined`), but reading it before writing is still a bug.
const std = @import("std");

// bug: the error index example.
fn indexExample() i32 {
    var x: i32 = undefined;
    _ = &x;
    const y = x; //? E0381
    return y;
}

// bug: only one branch initializes it.
fn oneBranch(c: bool) u32 {
    var x: u32 = undefined;
    if (c) x = 1;
    return x; //? E0381
}

// ok: written on every path before the read.
fn everyPath(c: bool) u32 {
    var x: u32 = undefined;
    if (c) x = 1 else x = 2;
    return x;
}
