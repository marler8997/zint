//! A baseline: findings a codebase has accepted for now, so zint only fails on new ones.
//!
//!   zint --baseline-write zint-baseline.txt ...   record the current findings
//!   zint --baseline zint-baseline.txt ...         report only findings not recorded
//!
//! One finding per line: `<path>\t<rule>\t<source line>`, with the path relative to the
//! working directory using `/`, and the flagged line's text trimmed. Keying on the line's
//! text rather than its number means edits elsewhere in the file don't break the match;
//! a line that appears more than once is counted. Entries that no longer match are
//! reported as stale, but don't fail the run: fixing a finding never breaks CI.
const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;

pub const Baseline = struct {
    /// Key -> how many findings it still covers.
    counts: std.StringHashMapUnmanaged(u32) = .empty,

    pub fn load(gpa: std.mem.Allocator, io: Io, path: []const u8) !Baseline {
        const text = Dir.cwd().readFileAlloc(io, path, gpa, .unlimited) catch |err| {
            std.debug.print("zint: unable to read baseline '{s}': {t}\n", .{ path, err });
            std.process.exit(2);
        };
        var b: Baseline = .{};
        var lines = std.mem.splitScalar(u8, text, '\n');
        var line_no: usize = 0;
        while (lines.next()) |raw| {
            line_no += 1;
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (line.len == 0 or line[0] == '#') continue;
            if (std.mem.countScalar(u8, line, '\t') < 2) {
                std.debug.print("zint: {s}:{d}: expected <path>\\t<rule>\\t<source line>\n", .{ path, line_no });
                std.process.exit(2);
            }
            const gop = try b.counts.getOrPut(gpa, line);
            gop.value_ptr.* = if (gop.found_existing) gop.value_ptr.* + 1 else 1;
        }
        return b;
    }

    /// Consumes one entry for `k`; true if the baseline covered it.
    pub fn take(b: *Baseline, k: []const u8) bool {
        const n = b.counts.getPtr(k) orelse return false;
        if (n.* == 0) return false;
        n.* -= 1;
        return true;
    }

    /// Entries that matched no finding.
    pub fn stale(b: *const Baseline) usize {
        var total: usize = 0;
        var it = b.counts.valueIterator();
        while (it.next()) |n| total += n.*;
        return total;
    }
};

/// The baseline key for a finding.
pub fn key(gpa: std.mem.Allocator, path: []const u8, rule: []const u8, source_line: []const u8) ![]u8 {
    var p = path;
    while (std.mem.startsWith(u8, p, "./") or std.mem.startsWith(u8, p, ".\\")) p = p[2..];
    const k = try std.fmt.allocPrint(gpa, "{s}\t{s}\t{s}", .{ p, rule, std.mem.trim(u8, source_line, " \t\r") });
    for (k[0..p.len]) |*c| if (c.* == '\\') {
        c.* = '/';
    };
    return k;
}

/// Writes `keys` (sorted, so the file diffs cleanly) to `path`.
pub fn write(gpa: std.mem.Allocator, io: Io, path: []const u8, keys: [][]u8) !void {
    std.mem.sort([]u8, keys, {}, struct {
        fn lessThan(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    try text.appendSlice(gpa, "# zint baseline: findings accepted for now (path, rule, source line).\n# Regenerate with --baseline-write; remove lines as findings get fixed.\n");
    for (keys) |k| {
        try text.appendSlice(gpa, k);
        try text.append(gpa, '\n');
    }
    Dir.cwd().writeFile(io, .{ .sub_path = path, .data = text.items }) catch |err| {
        std.debug.print("zint: unable to write baseline '{s}': {t}\n", .{ path, err });
        std.process.exit(2);
    };
}
