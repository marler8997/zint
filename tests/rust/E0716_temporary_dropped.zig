//! E0716: a temporary value is being dropped while a borrow is still in active use.
const std = @import("std");

fn foo() i32 {
    return 22;
}
fn bar(x: *const i32) *const i32 {
    return x;
}

// bug: the error index's second example: a block returns a pointer to its own local.
fn blockReturnsLocal() i32 {
    const p = blk: {
        const tmp = foo();
        break :blk bar(&tmp);
    };
    return p.*; //? E0716
}
