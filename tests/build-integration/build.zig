//! A project that uses zint the way a user would: `zint.addCheckOptions(exe, ...)` on a
//! compile step.
//! `zig build lint` is expected to fail with three findings, one in each analyzed file.
const std = @import("std");
const zint = @import("zint");

pub fn build(b: *std.Build) void {
    const util = b.createModule(.{ .root_source_file = b.path("util/util.zig") });
    const exe = b.addExecutable(.{
        .name = "app",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = b.graph.host,
            .imports = &.{.{ .name = "util", .module = util }},
        }),
    });
    // The planted bugs are pointers held across appends, which the opt-in `invalidation`
    // rule reports (the default rules only report code that's wrong for certain).
    const lint = zint.addCheckOptions(exe, .{ .rules = .{ .invalidation = true } });
    b.step("lint", "Run zint on app").dependOn(&lint.step);
}
