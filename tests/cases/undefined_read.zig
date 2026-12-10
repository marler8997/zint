const std = @import("std");

fn readBeforeWrite() u32 {
    var x: u32 = undefined;
    _ = &x;
    return x + 1; //~ undefined-read
}

fn fieldReadBeforeWrite() u32 {
    var p: struct { a: u32, b: u32 } = undefined;
    _ = &p;
    return p.a; //~ undefined-read
}

fn accumulateIntoUndefined(items: []const u32) u32 {
    var total: u32 = undefined;
    total += items[0]; //~ undefined-read
    return total;
}

// ok: written first.
fn writtenFirst(c: bool) u32 {
    var x: u32 = undefined;
    if (c) x = 1 else x = 2;
    return x;
}

// ok: filled through a pointer.
fn filledThroughPointer() u64 {
    var x: u64 = undefined;
    fill(&x);
    return x;
}
fn fill(p: *u64) void {
    p.* = 7;
}

// ok: Air.zig/InternPool-style struct built field by field with @field.
fn builtWithField(comptime T: type, values: []const u32) T {
    var result: T = undefined;
    inline for (@typeInfo(T).@"struct".field_names, 0..) |name, i| {
        @field(result, name) = values[i];
    }
    return result;
}

// ok: Legalize.zig-style `buf.len` of an undefined array is comptime-known.
fn arrayLen() usize {
    var buf: [6]u32 = undefined;
    _ = &buf;
    const n = buf.len;
    buf[0] = 1;
    return n + buf[0];
}

// ok: Compilation.zig-style use in a defer, which runs after later writes.
fn usedInDefer() void {
    var id: u64 = undefined;
    defer cleanup(id);
    id = 42;
}
fn cleanup(id: u64) void {
    _ = id;
}

// ok: AstGen.zig-style labeled switch loop: the write happens on an earlier iteration.
const E = union(enum) { a: u32, b: u32, none };
fn labeledSwitchLoop(start: E) u32 {
    var n: u32 = 0;
    var captured: u32 = undefined;
    sw: switch (start) {
        .a => |v| {
            if (n != 0) return captured + v;
            continue :sw .{ .b = v };
        },
        .b => |v| {
            captured = v;
            n += 1;
            continue :sw .{ .a = v };
        },
        .none => return 0,
    }
}

// ok: a loop where the write comes later in the body but runs first.
fn loopCarried(items: []const u32) u32 {
    var prev: u32 = undefined;
    var sum: u32 = 0;
    for (items, 0..) |x, i| {
        if (i > 0) sum += prev;
        prev = x;
    }
    return sum;
}

// ok: a method call can take `&list` and initialize it.
const L = struct {
    n: u32,
    fn init(l: *L) void {
        l.n = 0;
    }
};
fn methodInit() u32 {
    var l: L = undefined;
    l.init();
    return l.n;
}

// ok: @sizeOf only looks at the type.
fn sizeOfUndefined() usize {
    var x: u64 = undefined;
    _ = &x;
    return @sizeOf(@TypeOf(x));
}
