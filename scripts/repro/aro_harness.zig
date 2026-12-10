//! Parses one C file with aro using the Debug-mode general purpose allocator
//! (`std.process.Init.gpa`), which unmaps large freed buffers, so stale-pointer
//! writes into a reallocated buffer fault instead of silently succeeding.
const std = @import("std");
const aro = @import("aro");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) {
        std.debug.print("usage: aro_harness <file.c>\n", .{});
        std.process.exit(2);
    }
    var stderr_buf: [1024]u8 = undefined;
    var stderr = std.Io.File.stderr().writer(io, &stderr_buf);
    var diagnostics: aro.Diagnostics = .{ .output = .{ .to_writer = .{ .mode = .no_color, .writer = &stderr.interface } } };
    defer diagnostics.deinit();
    var comp = try aro.Compilation.init(.{
        .gpa = gpa,
        .arena = init.arena.allocator(),
        .io = io,
        .diagnostics = &diagnostics,
        .environ_map = init.environ_map,
    });
    defer comp.deinit();
    const source = try comp.addSourceFromPath(args[1]);
    const builtin_macros = try comp.generateBuiltinMacros(.no_system_defines);
    var pp = try aro.Preprocessor.init(&comp, .{ .base_file = source.id });
    defer pp.deinit();
    try pp.preprocessSources(.{ .main = source, .builtin = builtin_macros });
    var tree = try pp.parse();
    defer tree.deinit();
    try stderr.interface.flush();
    std.debug.print("parsed OK: {d} nodes, {d} errors\n", .{ tree.nodes.len, diagnostics.errors });
}
