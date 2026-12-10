//! Module mode: analyze exactly the files a compilation uses, found the way the compiler
//! finds them. Modules are given like the compiler's own flags:
//!
//!   zint --dep util=m1 -Mm0=src/main.zig -Mm1=lib/util.zig
//!
//! `--dep <import>=<module>` options apply to the next `-M<name>=<root>`. Starting at
//! each root, a file's `@import("x.zig")` resolves relative to that file, and
//! `@import("name")` through its module's deps. `std`, `builtin`, `root` and modules
//! that weren't given are skipped: they aren't the project's code.
const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Ast = std.zig.Ast;

pub const Module = struct {
    name: []const u8,
    root: []const u8,
    /// import name -> module name
    deps: std.array_hash_map.String([]const u8) = .empty,
};

/// Parses `--dep` and `-M` arguments in order into `modules`.
pub const ArgParser = struct {
    pending: std.array_hash_map.String([]const u8) = .empty,

    /// `--dep <import>=<module>`. `--dep name` means `name=name`, as for the compiler.
    pub fn dep(p: *ArgParser, arena: std.mem.Allocator, arg: []const u8) !void {
        const eq = std.mem.findScalar(u8, arg, '=');
        const import = if (eq) |i| arg[0..i] else arg;
        const target = if (eq) |i| arg[i + 1 ..] else arg;
        if (import.len == 0 or target.len == 0) return error.BadDep;
        try p.pending.put(arena, import, target);
    }

    /// `-M<name>=<root>`: the argument after `-M`.
    pub fn module(p: *ArgParser, arena: std.mem.Allocator, list: *std.ArrayList(Module), arg: []const u8) !void {
        const eq = std.mem.findScalar(u8, arg, '=') orelse return error.BadModule;
        if (eq == 0 or eq + 1 == arg.len) return error.BadModule;
        try list.append(arena, .{ .name = arg[0..eq], .root = arg[eq + 1 ..], .deps = p.pending });
        p.pending = .empty;
    }
};

pub const File = struct { path: []const u8, module: usize };

/// Every `.zig` file reachable from the module roots, each once, roots first.
pub fn collectFiles(arena: std.mem.Allocator, io: Io, modules: []const Module) ![]File {
    var files: std.ArrayList(File) = .empty;
    var seen: std.array_hash_map.String(void) = .empty;
    for (modules, 0..) |m, mi| {
        // A module's root can be any file (ghostty makes `.ttf` fonts modules, so
        // `@import` yields their bytes); only Zig source is analyzed.
        if (!std.mem.endsWith(u8, m.root, ".zig")) continue;
        const root = try Dir.path.resolve(arena, &.{m.root});
        if ((try seen.getOrPut(arena, root)).found_existing) continue;
        try files.append(arena, .{ .path = root, .module = mi });
    }
    var next: usize = 0;
    while (next < files.items.len) : (next += 1) {
        const file = files.items[next];
        const source = Dir.cwd().readFileAllocOptions(io, file.path, arena, .unlimited, .of(u8), 0) catch |err| {
            std.debug.print("zint: unable to read '{s}': {t}\n", .{ file.path, err });
            std.process.exit(2);
        };
        // A file that doesn't parse is reported when it's analyzed; its imports are
        // still found from the tokens.
        var tokens: std.zig.Tokenizer = .init(source);
        // `@import ( "name" )`: the last two tokens before the string, and whether the
        // builtin was `@import`.
        var prev: [2]std.zig.Token.Tag = .{ .invalid, .invalid };
        var builtin_is_import = false;
        while (true) {
            const t = tokens.next();
            if (t.tag == .eof) break;
            defer {
                prev[0] = prev[1];
                prev[1] = t.tag;
            }
            if (t.tag == .builtin) {
                builtin_is_import = std.mem.eql(u8, source[t.loc.start..t.loc.end], "@import");
                continue;
            }
            if (t.tag != .string_literal or prev[1] != .l_paren or prev[0] != .builtin or !builtin_is_import) continue;
            const name = std.zig.string_literal.parseAlloc(arena, source[t.loc.start..t.loc.end]) catch continue;
            const target: File = if (std.mem.endsWith(u8, name, ".zig")) .{
                .path = try Dir.path.resolve(arena, &.{ Dir.path.dirname(file.path) orelse ".", name }),
                .module = file.module,
            } else blk: {
                const mod_name = modules[file.module].deps.get(name) orelse continue;
                const mi = for (modules, 0..) |m, i| {
                    if (std.mem.eql(u8, m.name, mod_name)) break i;
                } else continue;
                if (!std.mem.endsWith(u8, modules[mi].root, ".zig")) continue;
                break :blk .{ .path = try Dir.path.resolve(arena, &.{modules[mi].root}), .module = mi };
            };
            if ((try seen.getOrPut(arena, target.path)).found_existing) continue;
            try files.append(arena, target);
        }
    }
    return files.items;
}

/// A make-style dep file (`zint: a.zig b.zig`) listing every file read, with absolute
/// paths, so a build system reruns zint when any of them changes.
pub fn writeDepFile(arena: std.mem.Allocator, io: Io, path: []const u8, files: []const File) !void {
    const cwd = try std.process.currentPathAlloc(io, arena);
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(arena, "zint:");
    for (files) |f| {
        const abs = try Dir.path.resolve(arena, &.{ cwd, f.path });
        try text.appendSlice(arena, " \\\n ");
        for (abs) |c| {
            if (c == ' ') try text.append(arena, '\\');
            try text.append(arena, c);
        }
    }
    try text.append(arena, '\n');
    Dir.cwd().writeFile(io, .{ .sub_path = path, .data = text.items }) catch |err| {
        std.debug.print("zint: unable to write dep file '{s}': {t}\n", .{ path, err });
        std.process.exit(2);
    };
}
