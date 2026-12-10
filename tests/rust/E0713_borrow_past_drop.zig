//! E0713: a borrow of state that outlives a value whose `Drop` runs.
//! In Zig: returning a pointer into something a `defer` frees on the way out.
const std = @import("std");
const Allocator = std.mem.Allocator;

const S = struct {
    data: std.ArrayList(u8),
    fn deinit(s: *S, gpa: Allocator) void {
        s.data.deinit(gpa);
    }
};

// bug: `defer s.deinit` frees the buffer the returned slice points into.
fn demo(gpa: Allocator, s_in: S) []u8 {
    var s = s_in;
    defer s.deinit(gpa);
    return s.data.items; //? E0713
}
