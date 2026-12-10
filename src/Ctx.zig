//! Per-file analysis context shared by all checks.
const Ctx = @This();

const std = @import("std");
const Ast = std.zig.Ast;

gpa: std.mem.Allocator,
/// Reset after each file; holds diagnostic messages.
arena: std.mem.Allocator,
tree: *const Ast,
parents: []const Ast.Node.OptionalIndex,
path: []const u8,
diags: std.ArrayList(Diag) = .empty,

/// Incremented for each file analyzed, so per-file caches can tell files apart (trees
/// and their arenas are reused, so their addresses can't).
pub var file_serial: u64 = 0;

pub const Diag = struct {
    tok: Ast.TokenIndex,
    check: []const u8,
    msg: []const u8,
};

pub fn report(ctx: *Ctx, tok: Ast.TokenIndex, check: []const u8, comptime fmt: []const u8, args: anytype) !void {
    try ctx.diags.append(ctx.arena, .{
        .tok = tok,
        .check = check,
        .msg = try std.fmt.allocPrint(ctx.arena, fmt, args),
    });
}
