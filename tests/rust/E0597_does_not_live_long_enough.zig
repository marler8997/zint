//! E0597: a value was dropped while it was still borrowed.
//! In Zig: the address of a block-scoped local stored somewhere that outlives the block.
const std = @import("std");

const Foo = struct { x: ?*const u32 };

// bug: the error index example. `y` goes out of scope with its address still in `x`.
// (`y` must be runtime-known: a comptime-known `const` is static.)
fn indexExample(n: u32) void {
    var x: Foo = .{ .x = null };
    {
        const y: u32 = n;
        x.x = &y;
    }
    std.debug.print("{any}\n", .{x.x.?.*}); //? E0597
}

// bug: a slice of a block-local buffer escapes the block.
fn blockBufferEscapes() []const u8 {
    var name: []const u8 = "";
    {
        var buf: [16]u8 = undefined;
        @memcpy(buf[0..3], "abc");
        name = buf[0..3];
    }
    return name; //? E0597
}

// ok: the local lives in the outer scope.
fn sameScope() u32 {
    var x: Foo = .{ .x = null };
    const y: u32 = 7;
    x.x = &y;
    return x.x.?.*;
}
