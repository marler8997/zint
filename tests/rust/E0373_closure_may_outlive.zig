//! E0373: a captured variable in a closure may not live long enough.
//! Zig has no closures; the same bug is a thread given a pointer to a stack local that
//! isn't joined before the local goes away (the index's `thread::spawn` example).
const std = @import("std");

fn add(x: *const u32, y: *const u32) void {
    std.debug.print("{d}\n", .{x.* + y.*});
}

// bug: the thread can still be running after `x` and `y` are gone. (They must be
// runtime-known: comptime-known `const`s are static.)
fn detachedThread(a: u32, b: u32) !void {
    const x: u32 = a;
    const y: u32 = b;
    const thr = try std.Thread.spawn(.{}, add, .{ &x, &y }); //? E0373
    thr.detach();
}

// ok: joined before the locals go away (Rust's `thread::scope`).
fn joinedThread(a: u32, b: u32) !void {
    const x: u32 = a;
    const y: u32 = b;
    const thr = try std.Thread.spawn(.{}, add, .{ &x, &y });
    thr.join();
}
