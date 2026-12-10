// Code for Zig before 0.17 uses the removed `**` array-repeat operator. zint rewrites it
// so the rest of the file is still analyzed. `**T` stays a pointer to a pointer.
const n = 4;
const zeros = [_]u8{0} ** n;
const more = [_]u8{1} ** 2 ++ [_]u8{2};

fn doublePointer(p: **u8) **u8 {
    return p;
}

fn stillChecked() *u32 {
    var x: u32 = 1;
    _ = &x;
    return &x; //~ stack-escape
}

// `errdefer |err|` (removed in 0.17): the capture is dropped, the rest is checked.
fn errdeferCapture(gpa: @import("std").mem.Allocator) !void {
    const buf = try gpa.alloc(u8, 4);
    errdefer |err| @import("std").log.err("failed: {}", .{err});
    defer gpa.free(buf);
    try mayFail();
}
fn mayFail() !void {}
