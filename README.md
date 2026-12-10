# zint

A static analyzer for Zig that finds memory bugs: dangling pointers, use after free, reads
of `undefined`. It covers the kinds of mistakes Rust's borrow checker rejects, using cheap
checks on the syntax tree.

It's built around one rule: **adding zint to a project must not report false positives.**
The rules that are on by default only report code that's wrong as written. Rules that can
be wrong, or that enforce a stricter discipline, are opt-in.

Requires Zig 0.17.

## Add it to a project

Add the dependency:

```
zig fetch --save git+https://github.com/marler8997/zint
```

Then add a step in `build.zig` that checks a compile step's code:

```zig
const zint = @import("zint");

b.step("lint", "Check the code with zint").dependOn(&zint.addCheck(exe).step);
```

`zig build lint` fails if zint reports anything, and prints each finding like a compiler
error. zint walks the same module graph the compiler does, so it checks exactly the files
`exe` is built from:
- relative `@import`s and named modules are followed;
- std, dependencies and generated code are skipped.

The step is cached, and reruns when any file it read changes.

To choose rules or use a baseline, use `addCheckOptions`:

```zig
const options: zint.CheckOptions = .{
    // Opt in to a rule, or turn a default one off.
    .rules = .{ .invalidation = true },
    // Accept the findings recorded here; fail only on new ones.
    .baseline = b.path("zint-baseline.txt"),
};
b.step("lint", "Check the code with zint").dependOn(&zint.addCheckOptions(exe, options).step);
b.step("lint-baseline", "Accept zint's current findings")
    .dependOn(&zint.addBaselineUpdate(exe, options, "zint-baseline.txt").step);
```

## Rules

Each rule is a field of `Rules` in [src/rules.zig](src/rules.zig). Its doc comment says what
the rule reports, with an example and how to fix it, so your editor shows it when you write
`.rules = .{ ... }`. `zint --list-checks` lists them, and `zint --explain <rule>` prints one.

Every rule has a kind:

| Kind | Default | Meaning |
|---|---|---|
| bug | on | Reports code that's wrong as written. A false positive here is a zint bug. |
| suspicious | off | Usually a bug, but the analysis can be wrong. |
| restriction | off | Enforces a discipline a codebase chooses. A finding is a policy violation, not a bug claim. |

The current rules:

| Rule | Kind | Reports |
|---|---|---|
| `stack-escape` | bug | Returns a pointer into the function's own stack frame, or gives one to a thread that isn't joined before returning |
| `use-after-free` | bug | Uses a pointer into a list or map after `deinit`/`clearAndFree`, or returns one that a `defer` frees |
| `stale-payload` | bug | Uses a pointer to an optional's payload or a union's field after the value is set to `null` or another field |
| `undefined-read` | bug | Reads a `var` declared `= undefined` before anything could have written it |
| `invalidation` | suspicious | Holds a pointer into a list or map across a call that may reallocate it |
| `invalidation-indirect` | restriction | The same, through a call to a helper that can grow the container (Rust's rule) |
| `block-escape` | suspicious | Uses a pointer to a block's local after the block ends |
| `stored-escape` | suspicious | Stores stack memory, or memory a `defer` frees, somewhere that outlives the function |
| `missing-errdefer` | suspicious | An allocation leaks if a later error return is taken |
| `context-lifetime` | suspicious | `self` is given to a listener or thread that `deinit` doesn't take back |

A compile-time check in `rules.zig` keeps the contract: only `bug` rules can be on by default.

## Suppressing a finding

Put a comment at the end of the line, or alone on the line above:

```zig
p.* = 2; // zint-ignore invalidation: capacity was reserved by the caller
```

The comment must name the rule. A comment naming no rule, or an unknown one, fails the run,
so a typo can't silently suppress nothing.

## Baseline

A baseline records findings you've accepted for now, so an existing codebase can turn on a
rule and fail only on new findings. Create it with `addBaselineUpdate` (above) or
`zint --baseline-write zint-baseline.txt`, and use it with `.baseline` or `--baseline`.

Each line is a file, a rule, and the text of the flagged source line, not its line number,
so edits elsewhere in the file don't break the match. Entries that no longer match are
reported as stale, but don't fail the run.

## Command line

```
zint [options] <path>...
zint [options] [--dep <import>=<module>]... -M<module>=<root.zig>...
```

The second form takes modules the way the compiler does, which is what `addCheck` uses. The
main options:
- `--enable` / `--disable` / `--all` / `--check <rule>` choose rules.
- `--baseline` / `--baseline-write` use or record a baseline.
- `--depfile` writes the files read, for build-system caching.

See `zint --help` for the rest.

Findings go to stderr. The exit code is:
- 0: clean;
- 1: findings, files that don't parse, or bad `zint-ignore` comments;
- 2: usage or I/O errors.

## How well it works

**Bugs found.** [BUGS.md](BUGS.md) lists every confirmed bug zint has found:
- **The Zig 0.17.0 compiler:** five use-after-free bugs, in the aro C frontend, the SPIR-V
  backend (three) and the sparc64 backend. They're reproduced in
  [zig-bugs](https://github.com/marler8997/zig-bugs).
- **ghostty:** two Wayland lifetime bugs.

The compiler bugs need the opt-in `invalidation-indirect` rule, because each one goes
through a helper function.

**Precision.** On the test corpus (Zig's compiler and std, TigerBeetle, ghostty, anyzig and
a private app; about 2,200 files and 40,000 functions), the default rules report one
finding, and it's real.

**Compared with Rust.** [tests/rust/](tests/rust/) translates the rustc borrow-checker
error examples (E0499, E0502, E0505, E0515, E0597, ...) into Zig. Each case is either:
- a memory bug in Zig too, which zint should report; or
- safe in Zig, which zint must not report. These include safe code Rust's borrow checker
  rejects (NLL problem case #3).

`python scripts/rust_scorecard.py` scores it: 24 of 25 memory bugs caught with every rule,
13 with the default rules, and 0 false positives in 24 safe cases. These cases were written
alongside zint, so treat that score as an upper bound.

**Real bug fixes.** [tests/history/](tests/history/) lists 118 memory bugs that Zig,
ghostty and TigerBeetle fixed. They were classified from each fix's diff without looking
at zint. `python scripts/history_bench.py run` runs zint on the code just before each
fix. Today it catches 10 of them (8.5%): 2 with the default rules and 8 with `--all`.
Every one it catches is within one file; it catches none of the 44 bugs that need
another file to see. That's the honest recall number, and it's what the work on zint
aims to raise.

**Limits.**
- zint reads the syntax tree, without type checking.
- Its function summaries stay within one file, apart from a small table of std functions.
- Code for Zig before 0.17 still parses: zint rewrites the removed `**` operator and
  `errdefer |err|` captures before analyzing the file.
- A dependency's `build.zig` is compiled by the project's Zig, so projects on Zig versions
  before 0.17 can't add zint yet.

## Developing

```
zig build test                      # fixtures, walker self-check, build integration test
python scripts/run.py [--all]       # run over the corpus, results in results/
python scripts/rust_scorecard.py    # score against the Rust error translations
python scripts/history_bench.py run # recall on real bug fixes from project histories
```

The fixtures live in `tests/cases/`. Each `//~ <rule>` annotation must match a finding on
that line exactly. `tests/build-integration/` is a small project that uses zint the way a
user would.
