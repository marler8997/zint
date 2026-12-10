"""Score zint against Rust borrow-checker errors translated to Zig (tests/rust/).

  python scripts/rust_scorecard.py [--no-build] [--verbose]

Each top-level `fn` in tests/rust/*.zig is one case. A function containing a
`//? E0xxx` marker is a **bug** case: the same mistake is a memory bug in Zig, and zint
should report something inside that function. Any other function is an **ok** case:
Rust rejects it but it's safe in Zig, so a finding there is a false positive.
"""
import argparse
import re
import subprocess
import sys
from dataclasses import dataclass, field
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CASES = ROOT / "tests" / "rust"
EXE = ROOT / "zig-out" / "bin" / ("zint.exe" if sys.platform == "win32" else "zint")

FN_RE = re.compile(r"^(?:pub )?fn (\w+)\(")
MARK_RE = re.compile(r"//\? (E\d{4})")
FINDING_RE = re.compile(r"^(.*\.zig):(\d+):\d+: \[([a-z-]+)\] (.*)$")


@dataclass
class Case:
    file: str
    name: str
    start: int
    end: int
    code: str | None = None  # set for bug cases
    findings: list[str] = field(default_factory=list)


def load_cases(path: Path) -> list[Case]:
    lines = path.read_text(encoding="utf-8").splitlines()
    cases: list[Case] = []
    for i, line in enumerate(lines, 1):
        m = FN_RE.match(line)
        if m:
            if cases:
                cases[-1].end = i - 1
            cases.append(Case(path.name, m.group(1), i, len(lines)))
        mark = MARK_RE.search(line)
        if mark:
            if not cases:
                sys.exit(f"{path.name}:{i}: marker outside any function")
            cases[-1].code = mark.group(1)
    # Helpers (no marker, nothing that Rust would reject) still count as ok cases; keep
    # them, since a finding in a helper is a false positive too.
    return cases


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--no-build", action="store_true")
    ap.add_argument("--verbose", action="store_true", help="list every case, not just misses and false positives")
    args = ap.parse_args()
    if not args.no_build:
        subprocess.run(["zig", "build", "-Doptimize=ReleaseSafe"], cwd=ROOT, check=True)

    files = sorted(CASES.glob("*.zig"))
    cases = {f.name: load_cases(f) for f in files}
    # Rules that are on by default (`zint --list-checks`: name kind on|off summary).
    listing = subprocess.run([str(EXE), "--list-checks"], capture_output=True, text=True).stderr
    default_rules = {l.split()[0] for l in listing.splitlines() if l.split()[2:3] == ["on"]}
    r = subprocess.run([str(EXE), "--all", *map(str, files)], cwd=ROOT, capture_output=True, text=True)
    if r.returncode not in (0, 1):
        sys.exit(f"zint exited {r.returncode}\n{r.stderr}")
    for line in r.stderr.splitlines():
        m = FINDING_RE.match(line)
        if not m:
            continue
        name, lineno = Path(m.group(1)).name, int(m.group(2))
        for c in cases.get(name, []):
            if c.start <= lineno <= c.end:
                c.findings.append(f"line {lineno} [{m.group(3)}]")
                break

    print(f"{'error':8} {'bug cases':>9} {'caught':>6} {'default':>7} {'ok cases':>8} {'false pos':>9}")
    totals = [0, 0, 0, 0, 0]
    problems: list[str] = []
    for f in files:
        code = f.name.split("_")[0] if f.name.startswith("E0") else "NLL"
        bugs = [c for c in cases[f.name] if c.code]
        oks = [c for c in cases[f.name] if not c.code]
        caught = [c for c in bugs if c.findings]
        by_default = [c for c in bugs if any(fd.split("[")[1].rstrip("]") in default_rules for fd in c.findings)]
        fps = [c for c in oks if c.findings]
        print(f"{code:8} {len(bugs):9} {len(caught):6} {len(by_default):7} {len(oks):8} {len(fps):9}")
        for i, n in enumerate((len(bugs), len(caught), len(by_default), len(oks), len(fps))):
            totals[i] += n
        for c in bugs:
            if not c.findings:
                problems.append(f"  missed     {c.file}:{c.start} {c.name}")
            elif args.verbose:
                problems.append(f"  caught     {c.file}:{c.start} {c.name}: {', '.join(c.findings)}")
        for c in fps:
            problems.append(f"  false pos  {c.file}:{c.start} {c.name}: {', '.join(c.findings)}")
    print(f"{'total':8} {totals[0]:9} {totals[1]:6} {totals[2]:7} {totals[3]:8} {totals[4]:9}")
    print(f"\ncaught {totals[1]}/{totals[0]} memory bugs with every rule, {totals[2]} with the default rules "
          f"({', '.join(sorted(default_rules))}); {totals[4]} false positives in {totals[3]} safe cases")
    if problems:
        print()
        print("\n".join(problems))


if __name__ == "__main__":
    main()
