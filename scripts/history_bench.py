"""Recall benchmark: would zint have reported memory bugs that real projects fixed?

  python scripts/history_bench.py mine <project> [--limit N]
  python scripts/history_bench.py run [project...] [--no-build] [-v]

`mine` lists candidate fix commits (by message) that touch .zig files, newest first, for
classifying by hand. Classified cases go in tests/history/<project>.json:

  {
    "commit": "dbc0a15080",          # the fix commit; zint runs on its parent
    "file": "lib/std/Build/Step/Compile.zig",
    "lines": [812, "830-833"],       # parent-side lines a finding should land on
    "bug": "stack-escape",           # zint rule that should catch it, or a short label
                                     # for a kind zint has no rule for (e.g. "leak")
    "scope": "function",             # function | file | cross-file: what the analysis
                                     # must see to know it's a bug
    "notes": "..."
  }

`run` extracts each file at the fix's parent and at the fix with `git show` (no checkout,
the working tree is untouched), runs zint on both, and reports:
- hit (default): a default rule reported on a bug line (the finding's line, or a line
  its message cites);
- hit (--all): only an opt-in rule did;
- miss, or parse failure (old syntax the 0.17 parser rejects);
- after: findings left on the fixed file's changed lines, a hint of a false positive or
  an incomplete fix.

Needs full history: a shallow corpus clone is unshallowed first.
"""
import argparse
import json
import re
import shutil
import subprocess
import sys
import tempfile
from collections import Counter
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import corpus  # noqa: E402

ROOT = corpus.ROOT
CASES = ROOT / "tests" / "history"
EXE = ROOT / "zig-out" / "bin" / ("zint.exe" if sys.platform == "win32" else "zint")

FIX_RE = (
    r"use.after.free|\bUAF\b|dangling|invalidat|stale (pointer|slice|reference)|"
    r"pointer to (the )?stack|stack (pointer|memory|address)|reallocat|errdefer|"
    r"uninitiali[sz]ed|undefined (memory|value|read)|\bleak"
)
FINDING_RE = re.compile(r"^(?P<path>.*?):(?P<line>\d+):(?P<col>\d+): \[(?P<rule>[a-z-]+)\] (?P<msg>.*)$")


def git(repo: Path, *args: str, check: bool = True) -> subprocess.CompletedProcess:
    r = subprocess.run(["git", *args], cwd=repo, capture_output=True)
    if check and r.returncode != 0:
        sys.exit(f"history_bench: git {' '.join(args)} in {repo} failed:\n{r.stderr.decode(errors='replace')}")
    return r


def full_history(p: corpus.Project) -> None:
    corpus.ensure(p, update=False)
    if git(p.checkout, "rev-parse", "--is-shallow-repository").stdout.strip() == b"true":
        print(f"{p.name}: unshallowing clone...", file=sys.stderr)
        git(p.checkout, "fetch", "--unshallow", "-q")


def mine(p: corpus.Project, limit: int) -> None:
    full_history(p)
    out = git(p.checkout, "log", "--no-merges", "-i", "-E", f"--grep={FIX_RE}",
              "--format=%h %ad %s", "--date=short", "--", "*.zig").stdout.decode()
    lines = out.splitlines()
    for l in lines[:limit]:
        print(l)
    print(f"# {len(lines)} candidates in {p.name}", file=sys.stderr)


def default_rules() -> set[str]:
    r = subprocess.run([str(EXE), "--list-checks"], capture_output=True, text=True, check=True)
    # Lines look like `  name  kind  default  summary`; keep the names whose default is on.
    rules = set()
    for l in (r.stdout + r.stderr).splitlines():
        parts = l.split()
        if len(parts) >= 3 and parts[2] == "on":
            rules.add(parts[0])
    if not rules:
        sys.exit(f"history_bench: couldn't read default rules from zint --list-checks:\n{r.stdout}")
    return rules


def parse_lines(spec: list) -> set[int]:
    out: set[int] = set()
    for s in spec:
        if isinstance(s, int):
            out.add(s)
        else:
            a, b = s.split("-")
            out.update(range(int(a), int(b) + 1))
    return out


def changed_lines(repo: Path, commit: str, path: str) -> tuple[set[int], set[int]]:
    """Line numbers the fix removed (parent side) and added (fix side) in `path`."""
    diff = git(repo, "diff", "-U0", f"{commit}^", commit, "--", path).stdout.decode(errors="replace")
    old: set[int] = set()
    new: set[int] = set()
    for m in re.finditer(r"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@", diff, re.M):
        o, oc, n, nc = int(m[1]), int(m[2] or 1), int(m[3]), int(m[4] or 1)
        old.update(range(o, o + oc))
        new.update(range(n, n + nc))
    return old, new


def zint(path: Path) -> tuple[list[dict], bool]:
    """Findings for one file (with --all), and whether it parsed."""
    r = subprocess.run([str(EXE), "--all", path.name], cwd=path.parent, capture_output=True, text=True)
    if r.returncode not in (0, 1):
        sys.exit(f"history_bench: zint exited {r.returncode} on {path}\n{r.stderr}")
    findings = [m.groupdict() for l in r.stderr.splitlines() if (m := FINDING_RE.match(l))]
    parsed = "parse error" not in r.stderr
    return findings, parsed


def cited_lines(f: dict) -> set[int]:
    """The finding's line and the lines its message cites (`(line 60)`, `at line 12`):
    zint anchors a multi-line return on `return` and cites the line of the storage."""
    return {int(f["line"])} | {int(n) for n in re.findall(r"\bline (\d+)", f["msg"])}


def show(repo: Path, rev: str, path: str, dest: Path) -> bool:
    r = git(repo, "show", f"{rev}:{path}", check=False)
    if r.returncode != 0:
        return False
    dest.parent.mkdir(parents=True, exist_ok=True)
    dest.write_bytes(r.stdout)
    return True


def run_case(p: corpus.Project, case: dict, defaults: set[str], tmp: Path) -> dict:
    repo = p.checkout
    commit = case["commit"]
    name = Path(case["file"]).name
    before = tmp / commit / "before" / name
    after = tmp / commit / "after" / name
    if not show(repo, f"{commit}^", case["file"], before):
        sys.exit(f"history_bench: {p.name} {commit}: {case['file']} not in the parent commit")
    show(repo, commit, case["file"], after)
    bug_lines = parse_lines(case["lines"])
    old_changed, new_changed = changed_lines(repo, commit, case["file"])

    findings, parsed = zint(before)
    on_bug = [f for f in findings if cited_lines(f) & bug_lines]
    if not parsed:
        outcome = "parse failure"
    elif any(f["rule"] in defaults for f in on_bug):
        outcome = "hit (default)"
    elif on_bug:
        outcome = "hit (--all)"
    else:
        outcome = "miss"
    left = []
    if after.exists():
        after_findings, _ = zint(after)
        left = [f for f in after_findings if int(f["line"]) in new_changed]
    return {"case": case, "outcome": outcome, "on_bug": on_bug, "left": left,
            "near": [f for f in findings if int(f["line"]) in old_changed and f not in on_bug]}


def main() -> None:
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    m = sub.add_parser("mine")
    m.add_argument("project")
    m.add_argument("--limit", type=int, default=200)
    r = sub.add_parser("run")
    r.add_argument("projects", nargs="*")
    r.add_argument("--no-build", action="store_true")
    r.add_argument("-v", "--verbose", action="store_true")
    r.add_argument("--cases", type=Path, default=CASES, help="directory of <project>.json case files")
    args = ap.parse_args()

    if args.cmd == "mine":
        mine(corpus.select([args.project])[0], args.limit)
        return

    if not args.no_build:
        subprocess.run(["zig", "build", "-Doptimize=ReleaseSafe"], cwd=ROOT, check=True)
    defaults = default_rules()
    files = sorted(args.cases.glob("*.json"))
    if args.projects:
        files = [f for f in files if f.stem in args.projects]
    if not files:
        sys.exit(f"history_bench: no case files in {args.cases}")

    totals: Counter = Counter()
    by_bug: dict[str, Counter] = {}
    by_scope: dict[str, Counter] = {}
    tmp = Path(tempfile.mkdtemp(prefix="zint-history-"))
    try:
        for cf in files:
            p = corpus.select([cf.stem])[0]
            full_history(p)
            for case in json.loads(cf.read_text()):
                res = run_case(p, case, defaults, tmp / cf.stem)
                o = res["outcome"]
                totals[o] += 1
                by_bug.setdefault(case["bug"], Counter())[o] += 1
                by_scope.setdefault(case["scope"], Counter())[o] += 1
                print(f"{o:14} {cf.stem:12} {case['commit'][:10]} {case['bug']:18} {case['scope']:10} {case['file']}")
                if args.verbose or o.startswith("hit"):
                    for f in res["on_bug"]:
                        print(f"    line {f['line']}: [{f['rule']}] {f['msg']}")
                if args.verbose:
                    for f in res["near"]:
                        print(f"    (changed line {f['line']}: [{f['rule']}] {f['msg']})")
                for f in res["left"]:
                    print(f"    after the fix, line {f['line']}: [{f['rule']}] {f['msg']}")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)

    outcomes = ["hit (default)", "hit (--all)", "miss", "parse failure"]

    def row(label: str, c: Counter) -> str:
        return f"{label:20} " + " ".join(f"{c[o]:>14}" for o in outcomes) + f" {sum(c.values()):>6}"

    print()
    print(f"{'':20} " + " ".join(f"{o:>14}" for o in outcomes) + f" {'total':>6}")
    for k in sorted(by_bug):
        print(row(k, by_bug[k]))
    print()
    for k in sorted(by_scope):
        print(row(f"scope: {k}", by_scope[k]))
    print()
    print(row("all", totals))


if __name__ == "__main__":
    main()
