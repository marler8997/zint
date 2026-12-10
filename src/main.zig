const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Ast = std.zig.Ast;
const Node = Ast.Node;

const walk = @import("walk.zig");
const Ctx = @import("Ctx.zig");
const Func = @import("Func.zig");
const modules = @import("modules.zig");
const rules = @import("rules.zig");
const baseline = @import("baseline.zig");

const checks = .{
    @import("checks/stack_escape.zig"),
    @import("checks/missing_errdefer.zig"),
    @import("checks/invalidation.zig"),
    @import("checks/context_lifetime.zig"),
    @import("checks/stale_payload.zig"),
    @import("checks/undefined_read.zig"),
};

const usage =
    \\usage: zint [options] <path>...
    \\       zint [options] [--dep <import>=<module>]... -M<module>=<root.zig>...
    \\
    \\Analyzes .zig files (directories are walked recursively), or the files reachable
    \\from module roots, with modules given like the compiler's --dep/-M flags. Module
    \\mode follows @import("file.zig") and @import("<import>") through each module's
    \\deps; std, builtin and modules that aren't given are skipped. In a build.zig, use
    \\zint's addCheck(compile_step) instead of writing these by hand.
    \\
    \\Rules are bug (on by default: they report code that's wrong as written), suspicious
    \\(opt-in: usually a bug, but can be wrong) or restriction (opt-in: enforces a policy
    \\a codebase chooses). See --list-checks, and --explain <rule> for the details.
    \\
    \\options:
    \\  --enable <rule>   also report this opt-in rule (repeatable)
    \\  --disable <rule>  don't report this rule (repeatable)
    \\  --all             report every rule
    \\  --check <rule>    only report this rule (repeatable)
    \\  --list-checks     print every rule, its kind, and whether it's on by default
    \\  --explain <rule>  print what a rule reports, with an example
    \\  --include-deps    also walk zig-pkg/, .zig-cache/, zig-out/ and dot-directories
    \\  --test            verify `//~ <check>` annotations instead of printing findings
    \\  --self-check      verify the AST walker reaches every node exactly once
    \\  --dep <import>=<module>
    \\                    the next -M module imports <module> as @import("<import>")
    \\  -M<module>=<root> a module and its root source file
    \\  --depfile <path>  write a make-style dep file listing every file analyzed
    \\  --baseline <path> don't report findings recorded in this baseline file
    \\  --baseline-write <path>
    \\                    record the current findings as a baseline (exits 0)
    \\
    \\Suppress a finding with a comment at the end of its line, or alone on the line
    \\above, naming the check:
    \\  // zint-ignore <check>[, <check>]: <reason>
    \\
    \\Exit code: 0 if clean, 1 if there are findings, files that don't parse, or
    \\zint-ignore comments naming unknown checks, 2 on usage or I/O errors.
    \\
;

const Mode = enum { analyze, @"test", self_check };

const Options = struct {
    mode: Mode = .analyze,
    include_deps: bool = false,
    /// `--check`: report only these rules.
    only: std.ArrayList([]const u8) = .empty,
    /// `--enable`: opt-in rules to report as well as the default ones.
    enable: std.ArrayList([]const u8) = .empty,
    /// `--disable`: rules not to report, default ones included.
    disable: std.ArrayList([]const u8) = .empty,
    /// `--all` (and `--test`): report every rule.
    all: bool = false,

    fn ruleEnabled(o: *const Options, rule: []const u8) bool {
        if (o.only.items.len != 0) return inList(o.only.items, rule);
        if (inList(o.disable.items, rule)) return false;
        if (o.all or inList(o.enable.items, rule)) return true;
        const i = rules.index(rule) orelse return false;
        return rules.all[i].defaultOn();
    }

    /// Run a check module if any rule it reports is enabled.
    fn moduleEnabled(o: *const Options, comptime module: type) bool {
        const reports: []const []const u8 = if (@hasDecl(module, "reports")) &module.reports else &.{module.name};
        for (reports) |r| if (o.ruleEnabled(r)) return true;
        return false;
    }

    fn inList(list: []const []const u8, s: []const u8) bool {
        for (list) |x| if (std.mem.eql(u8, x, s)) return true;
        return false;
    }
};

const Stats = struct {
    files: usize = 0,
    parse_failures: usize = 0,
    functions: usize = 0,
    findings: [rules.all.len]usize = @splat(0),
    test_failures: usize = 0,
    walker_problems: usize = 0,
    suppressed: usize = 0,
    bad_ignores: usize = 0,
    /// `--baseline`: accepted findings, and how many it covered this run.
    baseline: ?baseline.Baseline = null,
    baselined: usize = 0,
    /// `--baseline-write`: every finding's key, to record.
    baseline_out: ?std.ArrayList([]u8) = null,
    /// For data that lives for the whole run (baseline keys).
    run_arena: std.mem.Allocator = undefined,

    fn totalFindings(s: Stats) usize {
        var n: usize = 0;
        for (s.findings) |f| n += f;
        return n;
    }
};

fn fatal(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("zint: " ++ fmt ++ "\n", args);
    std.process.exit(2);
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var opts: Options = .{};
    var paths: std.ArrayList([]const u8) = .empty;
    var mods: std.ArrayList(modules.Module) = .empty;
    var mod_args: modules.ArgParser = .{};
    var depfile: ?[]const u8 = null;
    var baseline_path: ?[]const u8 = null;
    var baseline_write_path: ?[]const u8 = null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--check") or std.mem.eql(u8, a, "--enable") or std.mem.eql(u8, a, "--disable")) {
            i += 1;
            if (i == args.len) fatal("{s} requires a rule name", .{a});
            if (!isCheck(args[i])) fatal("unknown rule '{s}' (see --list-checks)", .{args[i]});
            const list = if (std.mem.eql(u8, a, "--check"))
                &opts.only
            else if (std.mem.eql(u8, a, "--enable")) &opts.enable else &opts.disable;
            try list.append(init.arena.allocator(), args[i]);
        } else if (std.mem.eql(u8, a, "--explain")) {
            i += 1;
            if (i == args.len) fatal("--explain requires a rule name", .{});
            const ri = rules.index(args[i]) orelse fatal("unknown rule '{s}' (see --list-checks)", .{args[i]});
            const r = rules.all[ri];
            std.debug.print("{s} ({t}, {s} by default)\n\n{s}", .{
                r.name, r.kind, if (r.defaultOn()) "on" else "off", try rules.doc(init.arena.allocator(), r.name),
            });
            return;
        } else if (std.mem.eql(u8, a, "--all")) {
            opts.all = true;
        } else if (std.mem.eql(u8, a, "--list-checks")) {
            for (rules.all) |r| std.debug.print("{s:<24} {s:<12} {s:<4} {s}\n", .{
                r.name, @tagName(r.kind), if (r.defaultOn()) "on" else "off", try rules.summary(init.arena.allocator(), r.name),
            });
            return;
        } else if (std.mem.eql(u8, a, "--include-deps")) {
            opts.include_deps = true;
        } else if (std.mem.eql(u8, a, "--test")) {
            opts.mode = .@"test";
            // Fixtures annotate every rule.
            opts.all = true;
        } else if (std.mem.eql(u8, a, "--self-check")) {
            opts.mode = .self_check;
        } else if (std.mem.eql(u8, a, "--dep")) {
            i += 1;
            if (i == args.len) fatal("--dep requires <import>=<module>", .{});
            mod_args.dep(init.arena.allocator(), args[i]) catch fatal("bad --dep '{s}': expected <import>=<module>", .{args[i]});
        } else if (std.mem.startsWith(u8, a, "-M")) {
            mod_args.module(init.arena.allocator(), &mods, a[2..]) catch fatal("bad '{s}': expected -M<module>=<root.zig>", .{a});
        } else if (std.mem.eql(u8, a, "--baseline") or std.mem.eql(u8, a, "--baseline-write")) {
            i += 1;
            if (i == args.len) fatal("{s} requires a path", .{a});
            if (std.mem.eql(u8, a, "--baseline")) baseline_path = args[i] else baseline_write_path = args[i];
        } else if (std.mem.eql(u8, a, "--depfile")) {
            i += 1;
            if (i == args.len) fatal("--depfile requires a path", .{});
            depfile = args[i];
        } else if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            std.debug.print("{s}", .{usage});
            return;
        } else if (std.mem.startsWith(u8, a, "-")) {
            fatal("unknown option '{s}'\n{s}", .{ a, usage });
        } else {
            try paths.append(init.arena.allocator(), a);
        }
    }
    if (paths.items.len == 0 and mods.items.len == 0) fatal("no paths or modules given\n{s}", .{usage});
    if (mod_args.pending.count() != 0) fatal("--dep must come before the -M module it belongs to", .{});
    if (depfile != null and paths.items.len != 0) fatal("--depfile only works with modules (-M), not paths", .{});

    // Findings are diagnostics, so they go to stderr like a compiler's (a failed build
    // step shows the child's stderr). Flushed after each file to stay in order with
    // parse errors, which are printed directly.
    var stderr_buf: [16 * 1024]u8 = undefined;
    var stderr_writer = Io.File.stderr().writer(io, &stderr_buf);
    const out = &stderr_writer.interface;

    var stats: Stats = .{ .run_arena = init.arena.allocator() };
    if (baseline_path) |path| stats.baseline = try baseline.Baseline.load(stats.run_arena, io, path);
    if (baseline_write_path != null) stats.baseline_out = .empty;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();

    for (paths.items) |path| {
        processPath(gpa, io, &arena_state, &opts, &stats, out, path) catch |err| switch (err) {
            error.WriteFailed => return stderr_writer.err.?,
            else => |e| return e,
        };
    }
    if (mods.items.len != 0) {
        const files = try modules.collectFiles(init.arena.allocator(), io, mods.items);
        for (files) |f| {
            processFile(gpa, io, &arena_state, &opts, &stats, out, Dir.cwd(), f.path, f.path) catch |err| switch (err) {
                error.WriteFailed => return stderr_writer.err.?,
                else => |e| return e,
            };
        }
        if (depfile) |path| try modules.writeDepFile(init.arena.allocator(), io, path, files);
    }
    out.flush() catch return stderr_writer.err.?;
    if (baseline_write_path) |path| try baseline.write(stats.run_arena, io, path, stats.baseline_out.?.items);

    std.debug.print("zint: {d} files, {d} functions, {d} parse failures", .{ stats.files, stats.functions, stats.parse_failures });
    switch (opts.mode) {
        .analyze => {
            for (rules.all, 0..) |r, ri| {
                if (opts.ruleEnabled(r.name)) std.debug.print(", {s}={d}", .{ r.name, stats.findings[ri] });
            }
            std.debug.print(", suppressed={d}", .{stats.suppressed});
            if (stats.baseline) |*b| std.debug.print(", baselined={d}, stale baseline entries={d}", .{ stats.baselined, b.stale() });
            if (baseline_write_path) |path| std.debug.print(", wrote {d} findings to {s}", .{ stats.baseline_out.?.items.len, path });
        },
        .@"test" => std.debug.print(", {d} test failures", .{stats.test_failures}),
        .self_check => std.debug.print(", {d} walker problems", .{stats.walker_problems}),
    }
    std.debug.print("\n", .{});
    const failed = switch (opts.mode) {
        // Recording a baseline accepts the current findings.
        .analyze => (baseline_write_path == null and stats.totalFindings() != 0) or stats.parse_failures != 0 or stats.bad_ignores != 0,
        .@"test" => stats.test_failures != 0 or stats.bad_ignores != 0,
        .self_check => stats.walker_problems != 0,
    };
    if (failed) std.process.exit(1);
}

fn isCheck(s: []const u8) bool {
    return rules.index(s) != null;
}

fn skipDir(name: []const u8) bool {
    return name[0] == '.' or std.mem.eql(u8, name, "zig-pkg") or
        std.mem.eql(u8, name, "zig-out") or std.mem.eql(u8, name, "zig-cache");
}

fn processPath(
    gpa: std.mem.Allocator,
    io: Io,
    arena_state: *std.heap.ArenaAllocator,
    opts: *const Options,
    stats: *Stats,
    out: *Io.Writer,
    path: []const u8,
) !void {
    if (std.mem.endsWith(u8, path, ".zig")) {
        return processFile(gpa, io, arena_state, opts, stats, out, Dir.cwd(), path, path);
    }
    var dir = Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err|
        fatal("unable to open '{s}': {t}", .{ path, err });
    defer dir.close(io);
    var walker = try dir.walkSelectively(gpa);
    defer walker.deinit();
    var full_path: std.ArrayList(u8) = .empty;
    defer full_path.deinit(gpa);
    while (try walker.next(io)) |entry| {
        switch (entry.kind) {
            .directory => if (opts.include_deps or !skipDir(entry.basename)) try walker.enter(io, entry),
            .file => if (std.mem.endsWith(u8, entry.basename, ".zig")) {
                full_path.clearRetainingCapacity();
                try full_path.print(gpa, "{s}{c}{s}", .{ path, Dir.path.sep, entry.path });
                try processFile(gpa, io, arena_state, opts, stats, out, entry.dir, entry.basename, full_path.items);
            },
            else => {},
        }
    }
}

fn processFile(
    gpa: std.mem.Allocator,
    io: Io,
    arena_state: *std.heap.ArenaAllocator,
    opts: *const Options,
    stats: *Stats,
    out: *Io.Writer,
    dir: Dir,
    sub_path: []const u8,
    display_path: []const u8,
) !void {
    defer _ = arena_state.reset(.retain_capacity);
    Ctx.file_serial += 1;
    const arena = arena_state.allocator();
    stats.files += 1;
    const source = dir.readFileAllocOptions(io, sub_path, arena, .unlimited, .of(u8), 0) catch |err|
        fatal("unable to read '{s}': {t}", .{ display_path, err });
    var tree = try Ast.parse(arena, source, .{});
    if (tree.errors.len != 0 and rewriteRemovedSyntax(source)) tree = try Ast.parse(arena, source, .{});
    if (tree.errors.len != 0) {
        stats.parse_failures += 1;
        const e = tree.errors[0];
        const loc = tree.tokenLocation(0, e.token);
        std.debug.print("{s}:{d}:{d}: parse error ({d} total, skipping file): ", .{ display_path, loc.line + 1, loc.column + 1, tree.errors.len });
        var buf: [256]u8 = undefined;
        var w = Io.Writer.fixed(&buf);
        tree.renderError(e, &w) catch {};
        std.debug.print("{s}\n", .{w.buffered()});
        return;
    }

    if (opts.mode == .self_check) {
        stats.walker_problems += try walk.selfCheck(gpa, &tree, display_path, out);
        return;
    }

    const parents = try @import("types.zig").computeParents(arena, &tree);
    var ctx: Ctx = .{ .gpa = gpa, .arena = arena, .tree = &tree, .parents = parents, .path = display_path };
    var fns: std.ArrayList(Node.Index) = .empty;
    try analyzeNode(&ctx, opts, stats, &fns, .root);
    // Whole-file checks (they build their own per-file summaries).
    inline for (checks) |c| {
        if (@hasDecl(c, "runFile") and opts.moduleEnabled(c)) try c.runFile(&ctx, fns.items);
    }

    std.mem.sort(Ctx.Diag, ctx.diags.items, {}, struct {
        fn lessThan(_: void, a: Ctx.Diag, b: Ctx.Diag) bool {
            return a.tok < b.tok;
        }
    }.lessThan);

    stats.bad_ignores += checkIgnoreComments(tree.source, display_path);
    var kept: std.ArrayList(Ctx.Diag) = .empty;
    for (ctx.diags.items) |d| {
        if (rules.index(d.check) == null) std.debug.panic("check reported unregistered rule '{s}'", .{d.check});
        if (!opts.ruleEnabled(d.check)) continue;
        if (isSuppressed(&tree, d)) {
            stats.suppressed += 1;
        } else {
            try kept.append(arena, d);
        }
    }

    switch (opts.mode) {
        .analyze => for (kept.items) |d| {
            const loc = tree.tokenLocation(0, d.tok);
            if (stats.baseline != null or stats.baseline_out != null) {
                const k = try baseline.key(stats.run_arena, display_path, d.check, tree.source[loc.line_start..loc.line_end]);
                if (stats.baseline_out) |*keys| {
                    try keys.append(stats.run_arena, k);
                    continue;
                }
                if (stats.baseline.?.take(k)) {
                    stats.baselined += 1;
                    continue;
                }
            }
            try out.print("{s}:{d}:{d}: [{s}] {s}\n", .{ display_path, loc.line + 1, loc.column + 1, d.check, d.msg });
            stats.findings[rules.index(d.check).?] += 1;
        },
        .@"test" => stats.test_failures += try verifyAnnotations(&tree, display_path, kept.items, out),
        .self_check => unreachable,
    }
    try out.flush();
}

/// Finds every fn_decl outside of test blocks and runs the enabled checks on it.
fn analyzeNode(ctx: *Ctx, opts: *const Options, stats: *Stats, fns: *std.ArrayList(Node.Index), node: Node.Index) !void {
    const tree = ctx.tree;
    switch (tree.nodeTag(node)) {
        .test_decl => return,
        .fn_decl => {
            stats.functions += 1;
            try fns.append(ctx.arena, node);
            var f = try Func.init(ctx.gpa, tree, ctx.parents, node);
            defer f.deinit(ctx.gpa);
            inline for (checks) |c| {
                if (@hasDecl(c, "run") and opts.moduleEnabled(c)) try c.run(ctx, &f);
            }
        },
        else => {},
    }
    var it = walk.children(tree, node);
    while (it.next()) |child| try analyzeNode(ctx, opts, stats, fns, child);
}

/// Each `//~ check-a check-b` comment expects exactly those findings on its line.
fn verifyAnnotations(tree: *const Ast, path: []const u8, diags: []const Ctx.Diag, out: *Io.Writer) !usize {
    var failures: usize = 0;
    var line_no: usize = 1;
    var lines = std.mem.splitScalar(u8, tree.source, '\n');
    while (lines.next()) |text| : (line_no += 1) {
        var expected_buf: [8][]const u8 = undefined;
        var expected: []const []const u8 = &.{};
        if (std.mem.find(u8, text, "//~")) |pos| {
            var n: usize = 0;
            var it = std.mem.tokenizeAny(u8, text[pos + 3 ..], " \t\r");
            while (it.next()) |name| : (n += 1) {
                if (n == expected_buf.len) fatal("{s}:{d}: too many annotations", .{ path, line_no });
                if (!isCheck(name)) fatal("{s}:{d}: unknown check '{s}' in annotation", .{ path, line_no, name });
                expected_buf[n] = name;
            }
            expected = expected_buf[0..n];
        }
        var actual_count: usize = 0;
        for (diags) |d| {
            if (Func.line(tree, d.tok) != line_no) continue;
            actual_count += 1;
            const want = for (expected) |e| {
                if (std.mem.eql(u8, e, d.check)) break true;
            } else false;
            if (!want) {
                failures += 1;
                try out.print("{s}:{d}: unexpected [{s}] {s}\n", .{ path, line_no, d.check, d.msg });
            }
        }
        for (expected) |e| {
            const got = for (diags) |d| {
                if (Func.line(tree, d.tok) == line_no and std.mem.eql(u8, e, d.check)) break true;
            } else false;
            if (!got) {
                failures += 1;
                try out.print("{s}:{d}: missing expected [{s}]\n", .{ path, line_no, e });
            }
        }
    }
    return failures;
}

const ignore_marker = "zint-ignore";

/// `d` is covered by a `// zint-ignore <check>` comment at the end of its line, or alone
/// on the line above.
fn isSuppressed(tree: *const Ast, d: Ctx.Diag) bool {
    const src = tree.source;
    const loc = tree.tokenLocation(0, d.tok);
    const line = src[loc.line_start..loc.line_end];
    if (ignoreNames(line)) |names| if (listsCheck(names, d.check)) return true;
    if (loc.line_start == 0) return false;
    const prev_end = loc.line_start - 1;
    const prev_start = if (std.mem.findScalarLast(u8, src[0..prev_end], '\n')) |nl| nl + 1 else 0;
    const prev = src[prev_start..prev_end];
    if (!std.mem.startsWith(u8, std.mem.trimStart(u8, prev, " \t"), "//")) return false;
    if (ignoreNames(prev)) |names| if (listsCheck(names, d.check)) return true;
    return false;
}

/// The check list of a `// zint-ignore <check>[, <check>]: <reason>` comment on `line`.
fn ignoreNames(line: []const u8) ?[]const u8 {
    // Not in a multiline string (`\\ ...`), and not in a doc comment that describes the
    // syntax (`///`, `//!`).
    if (std.mem.startsWith(u8, std.mem.trimStart(u8, line, " \t"), "\\\\")) return null;
    const comment = std.mem.find(u8, line, "//") orelse return null;
    const text = line[comment + 2 ..];
    if (text.len > 0 and (text[0] == '/' or text[0] == '!')) return null;
    const m = std.mem.find(u8, text, ignore_marker) orelse return null;
    const rest = text[m + ignore_marker.len ..];
    return rest[0 .. std.mem.findScalar(u8, rest, ':') orelse rest.len];
}

fn listsCheck(names: []const u8, check: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, names, " ,\t\r");
    while (it.next()) |n| if (std.mem.eql(u8, n, check)) return true;
    return false;
}

/// Reports `zint-ignore` comments that name no check or an unknown one, so a typo can't
/// silently suppress nothing. Returns how many were bad.
fn checkIgnoreComments(src: []const u8, display_path: []const u8) usize {
    var bad: usize = 0;
    var line_no: usize = 1;
    var lines = std.mem.splitScalar(u8, src, '\n');
    while (lines.next()) |line| : (line_no += 1) {
        const names = ignoreNames(line) orelse continue;
        var it = std.mem.tokenizeAny(u8, names, " ,\t\r");
        var count: usize = 0;
        while (it.next()) |n| {
            count += 1;
            if (!isCheck(n)) {
                std.debug.print("{s}:{d}: zint-ignore names unknown check '{s}' (see --list-checks)\n", .{ display_path, line_no, n });
                bad += 1;
            }
        }
        if (count == 0) {
            std.debug.print("{s}:{d}: zint-ignore must name the check(s) it suppresses\n", .{ display_path, line_no });
            bad += 1;
        }
    }
    return bad;
}

/// Code written for Zig before 0.17 uses syntax 0.17 removed, so it doesn't parse. zint
/// only needs the code's shape, so it rewrites, keeping every position the same:
/// - the `**` array-repeat operator (`[_]u8{0} ** 4`) becomes `*%`, a multiplicative
///   operator of the same length;
/// - an `errdefer |err|` capture is blanked out.
/// Only used when a file fails to parse. Returns whether anything was rewritten.
fn rewriteRemovedSyntax(source: [:0]u8) bool {
    var changed = false;
    var tokenizer: std.zig.Tokenizer = .init(source);
    var before_prev: ?std.zig.Token.Tag = null;
    var prev: ?std.zig.Token = null;
    while (true) {
        const tok = tokenizer.next();
        if (tok.tag == .eof) break;
        if (tok.tag == .keyword_errdefer) {
            const save = tokenizer.index;
            const open = tokenizer.next();
            const capture = tokenizer.next();
            const close = tokenizer.next();
            if (open.tag == .pipe and capture.tag == .identifier and close.tag == .pipe) {
                @memset(source[open.loc.start..close.loc.end], ' ');
                changed = true;
            } else tokenizer.index = save;
            before_prev = null;
            prev = null;
            continue;
        }
        // Binary `**`: spaced on both sides, after the end of an operand. `**T` (a
        // pointer to a pointer) is left alone.
        if (prev) |p| if (p.tag == .asterisk and tok.tag == .asterisk and tok.loc.start == p.loc.end and
            before_prev != null and endsOperand(before_prev.?) and
            p.loc.start > 0 and source[p.loc.start - 1] == ' ' and source[tok.loc.end] == ' ')
        {
            source[tok.loc.start] = '%';
            changed = true;
        };
        before_prev = if (prev) |p| p.tag else null;
        prev = tok;
    }
    return changed;
}

fn endsOperand(tag: std.zig.Token.Tag) bool {
    return switch (tag) {
        .r_brace, .r_paren, .r_bracket, .identifier, .number_literal, .string_literal, .char_literal => true,
        else => false,
    };
}
