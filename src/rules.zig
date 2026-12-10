//! zint's rules, as options. Each field of `Rules` is one rule: its doc comment explains
//! what it reports, and its default says whether it's on. Use it from build.zig:
//!
//!     const zint = @import("zint");
//!     const lint = zint.addCheckOptions(exe, .{ .rules = .{ .invalidation = true } });
//!     b.step("lint", "Run zint").dependOn(&lint.step);
//!
//! On the command line a rule's name is its field name with dashes (`use-after-free`):
//! `--enable <rule>`, `--disable <rule>`, `--all`, `--explain <rule>`, and
//! `// zint-ignore <rule>: <reason>` to suppress one finding.
//!
//! Every rule has a kind (`Rules.kinds`):
//!
//! - `bug`: reports code that's wrong as written. On by default, and must never report
//!   correct code. A false positive in a `bug` rule is a zint bug: the rule gets fixed or
//!   moved out of the default set.
//! - `suspicious`: usually a bug, but the analysis can be wrong. Off by default.
//! - `restriction`: enforces a discipline a codebase chooses to adopt. A finding is a
//!   violation of that policy, not a claim of a bug. Off by default.
//!
//! zint embeds this file, so `zint --list-checks` and `zint --explain` print these docs.
const std = @import("std");

pub const Kind = enum { bug, suspicious, restriction };

pub const Rules = struct {
    /// Returns a pointer into the function's own stack frame, or gives one to a thread
    /// that isn't joined before the function returns.
    ///
    ///     fn name() []const u8 {
    ///         var buf: [16]u8 = undefined;
    ///         const s = std.fmt.bufPrint(&buf, "{d}", .{42}) catch unreachable;
    ///         return s; // `buf` is gone once `name` returns
    ///     }
    ///
    /// Also: `&param`, `&local.field`, slices of local arrays, pointers wrapped in a
    /// struct literal, through aliases (`const p = &x; return p;`), and through a
    /// same-file function that returns its pointer argument. Comptime-known `const`s
    /// are static, so `&` of them is fine and isn't reported. The compiler itself only
    /// rejects the plainest form (`return &x;`).
    ///
    /// Fix: return the value, write into a buffer the caller passes in, or allocate.
    /// For threads, `join` (or `defer t.join()`) before the locals go away.
    stack_escape: bool = true,

    /// Uses a pointer into a list or map after it was freed, or returns one that a
    /// `defer` frees on the way out.
    ///
    ///     const items = list.items;
    ///     list.deinit(gpa);
    ///     return items[0]; // freed
    ///
    ///     var v: std.ArrayList(i32) = .empty;
    ///     defer v.deinit(gpa);
    ///     return v.items; // freed as the function returns
    ///
    /// Frees are `deinit` and `clearAndFree`, including through a copy of the value
    /// (`var b = a; b.deinit(gpa); a.items[0]`) and a second `deinit` (double free).
    /// After a `deinit`, only accesses through what it freed count: `.items`, indexing,
    /// or a borrow, grow or free method. Passing the value to `destroy` or reading a
    /// plain field is fine.
    ///
    /// Fix: use the pointer before freeing, or return owned memory (`toOwnedSlice`).
    use_after_free: bool = true,

    /// Uses a pointer to an optional's payload or a tagged union's field after the value
    /// was set to null or to another field.
    ///
    ///     const rect = &shape.rect;
    ///     shape.* = .{ .circle = 1.5 };
    ///     return rect.w; // `rect` is no longer the active field
    ///
    ///     const payload = &opt.?;
    ///     opt = null;
    ///     return payload[0]; // the payload is undefined now
    ///
    /// Only reported when certain: the reassignment is a later statement of the same block
    /// as the pointer, and a literal (`null` or `undefined` for an optional, a different
    /// field for a union declared in the same file). Setting an optional to a new non-null
    /// value, or a union to the same field, updates the payload in place and is fine.
    ///
    /// Fix: take the pointer again after the assignment, or copy the payload out first.
    stale_payload: bool = true,

    /// Reads a `var` declared `= undefined` before anything could have written it.
    ///
    ///     var total: u32 = undefined;
    ///     for (items) |x| total += x; // `total` was never set
    ///
    /// Only reported when certain: the first time the variable appears after its
    /// declaration is a plain read. Anything that could write it first stops the check:
    /// an assignment to it, to a field or an element of it, taking its address (except the
    /// `_ = &x;` idiom), slicing it, or calling a method on it. A read inside a loop that
    /// also writes the variable later isn't reported.
    ///
    /// Fix: initialize it (`var total: u32 = 0;`).
    undefined_read: bool = true,

    /// Holds a pointer into a list or map across a call in the same function that may
    /// reallocate it.
    ///
    ///     const first = &list.items[0];
    ///     try list.append(gpa, 6); // may move the items
    ///     first.* = 1;
    ///
    /// Also: iterating `list.items` while appending to it, a hash map `value_ptr` or
    /// `getPtr` result held across `put`, and a pointer used again on the next loop
    /// iteration after a grow. `...AssumeCapacity` calls never reallocate and aren't
    /// reported.
    ///
    /// Suspicious, not a bug rule: a grow only moves the items if capacity runs out, so
    /// code that reserved enough capacity first is correct. Prefer the
    /// `AssumeCapacity` variants after reserving, or take the pointer again after the
    /// call. This is the main rule Rust's borrow checker enforces.
    invalidation: bool = false,

    /// Holds a pointer into a list or map across a call to a same-file helper that can
    /// grow it, or uses a pointer a helper returned across another such call.
    ///
    ///     fn addItem(pool: *Pool) !*Item {
    ///         return pool.list.addOne(pool.gpa);
    ///     }
    ///     const a = try pool.addItem();
    ///     const b = try pool.addItem(); // may move `a`
    ///     a.* = .{};
    ///
    /// Each function gets a summary of which containers it can grow; those summaries
    /// don't look at arguments, so a helper that only grows on some paths still counts.
    /// As a bug claim that would be wrong too often, so this is a restriction instead:
    /// Rust's rule, that a pointer into a container must not be held across any call
    /// that can grow it. It found all five use-after-free bugs zint has reported in the
    /// Zig compiler.
    invalidation_indirect: bool = false,

    /// Uses a pointer to a block's local after the block ends.
    ///
    ///     const s = blk: {
    ///         var buf: [16]u8 = undefined;
    ///         break :blk buf[0..n];
    ///     };
    ///     use(s); // `buf`'s block has ended
    ///
    /// Also: `outer.p = &inner;` inside a block, then reading `outer.p` after it. A
    /// `defer` that restores the slot before the block ends is respected.
    ///
    /// Suspicious: Zig doesn't yet say whether a block local's storage ends with its
    /// block or with the function, and current compilers keep it until the function
    /// returns. Declare the buffer outside the block to be safe either way.
    block_escape: bool = false,

    /// Stores stack memory, or memory a `defer` frees, into a container or field reached
    /// through a pointer parameter, so it dangles once the function returns.
    ///
    ///     fn addName(gpa: Allocator, names: *std.ArrayList([]const u8), in: []const u8) !void {
    ///         var buf: [64]u8 = undefined;
    ///         @memcpy(buf[0..in.len], in);
    ///         try names.append(gpa, buf[0..in.len]); // dangles after return
    ///     }
    ///
    /// A `defer` that names the same container (`append(&local); defer _ = list.pop();`)
    /// and ownership moves (`owner.* = tmp; tmp = .empty;`) aren't reported.
    ///
    /// Suspicious: without types zint can't tell a container that keeps the pointer from
    /// one that copies what it's given (string tables, `EnvMap.put`), and a field that
    /// dangles after return is only a bug if it's read before being set again.
    stored_escape: bool = false,

    /// An allocation leaks if a later error return is taken.
    ///
    ///     const buf = try gpa.alloc(u8, n);
    ///     try file.readAll(buf); // leaks `buf` on error
    ///     return buf;
    ///
    /// Fix: `errdefer gpa.free(buf);` right after the allocation.
    ///
    /// Suspicious: zint can't see when the allocator is an arena chosen by the caller,
    /// where a leak doesn't matter (about half the findings in the corpus).
    missing_errdefer: bool = false,

    /// `self` is given to something that keeps it after the call (a Wayland listener's
    /// data pointer, a thread's arguments), but the type's `deinit` doesn't take it back.
    ///
    ///     registry.setListener(*Globals, registryListener, self);
    ///     ...
    ///     pub fn deinit(self: *Globals) void {
    ///         self.alloc.destroy(self); // the registry still points at `self`
    ///     }
    ///
    /// Fix: destroy or unregister the holder (or `join` the thread) in `deinit`. This is
    /// the rule Rust enforces with `'static` bounds on stored callbacks.
    ///
    /// Suspicious: how the holder is reached from `self` (a field, an element of a
    /// container in `self`) is inferred from the code, with little corpus evidence so far.
    context_lifetime: bool = false,

    /// The kind of each rule. A field is on by default exactly when its kind is `bug`;
    /// that's checked at compile time.
    pub const kinds = .{
        .stack_escape = Kind.bug,
        .use_after_free = Kind.bug,
        .stale_payload = Kind.bug,
        .undefined_read = Kind.bug,
        .invalidation = Kind.suspicious,
        .invalidation_indirect = Kind.restriction,
        .block_escape = Kind.suspicious,
        .stored_escape = Kind.suspicious,
        .missing_errdefer = Kind.suspicious,
        .context_lifetime = Kind.suspicious,
    };

    comptime {
        const info = @typeInfo(Rules).@"struct";
        if (@typeInfo(@TypeOf(kinds)).@"struct".field_names.len != info.field_names.len)
            @compileError("every field of Rules needs an entry in Rules.kinds");
        for (info.field_names, info.field_attrs) |field, attrs| {
            const kind: Kind = @field(kinds, field);
            if (attrs.defaultValue(bool).? != (kind == .bug))
                @compileError("Rules." ++ field ++ ": only `bug` rules are on by default");
        }
    }
};

/// One rule, as zint uses it at runtime.
pub const Rule = struct {
    /// The command-line name: the field name with dashes.
    name: []const u8,
    kind: Kind,

    pub fn defaultOn(r: Rule) bool {
        return r.kind == .bug;
    }
};

pub const all: [@typeInfo(Rules).@"struct".field_names.len]Rule = blk: {
    const names = @typeInfo(Rules).@"struct".field_names;
    var list: [names.len]Rule = undefined;
    for (names, &list) |field, *r| r.* = .{ .name = dashed(field), .kind = @field(Rules.kinds, field) };
    break :blk list;
};

fn dashed(comptime field: []const u8) []const u8 {
    comptime {
        var buf: [field.len]u8 = undefined;
        for (field, &buf) |c, *o| o.* = if (c == '_') '-' else c;
        const final = buf;
        return &final;
    }
}

pub fn index(name: []const u8) ?usize {
    for (all, 0..) |r, i| if (std.mem.eql(u8, r.name, name)) return i;
    return null;
}

/// The doc comment of the field for `rule`, read from this file's own source.
pub fn doc(arena: std.mem.Allocator, rule: []const u8) ![]const u8 {
    const source: [:0]const u8 = @embedFile("rules.zig");
    var tree = try std.zig.Ast.parse(arena, source, .{});
    var out: std.ArrayList(u8) = .empty;
    var t: std.zig.Ast.TokenIndex = 0;
    while (t + 1 < tree.tokens.len) : (t += 1) {
        // A field `name: bool = ...` inside `Rules`, preceded by `///` lines.
        if (tree.tokenTag(t) != .identifier or tree.tokenTag(t + 1) != .colon) continue;
        if (t == 0 or tree.tokenTag(t - 1) != .doc_comment) continue;
        const field = tree.tokenSlice(t);
        if (field.len != rule.len) continue;
        for (field, rule) |a, b| {
            if ((if (a == '_') '-' else a) != b) break;
        } else {
            var first = t - 1;
            while (first > 0 and tree.tokenTag(first - 1) == .doc_comment) first -= 1;
            for (first..t) |d| {
                const line = tree.tokenSlice(@intCast(d))[3..];
                try out.appendSlice(arena, if (line.len > 0 and line[0] == ' ') line[1..] else line);
                try out.append(arena, '\n');
            }
            return out.items;
        }
    }
    return error.NoDoc;
}

/// The first sentence of `rule`'s doc comment, on one line.
pub fn summary(arena: std.mem.Allocator, rule: []const u8) ![]const u8 {
    const text = try doc(arena, rule);
    const end = if (std.mem.find(u8, text, ".\n")) |i| i + 1 else std.mem.find(u8, text, "\n\n") orelse text.len;
    const one = try arena.dupe(u8, text[0..end]);
    std.mem.replaceScalar(u8, one, '\n', ' ');
    return std.mem.trim(u8, one, " ");
}
