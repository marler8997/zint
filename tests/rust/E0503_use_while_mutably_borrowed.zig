//! E0503: a value was used after it was mutably borrowed.
//! Reading a value while a `*T` to it exists is legal and safe in Zig.
const std = @import("std");

// ok: the error index example.
fn indexExample() void {
    var value: i32 = 3;
    const borrow = &value;
    const sum = value + 1;
    borrow.* += sum;
}
