"""Build zint and run it over the corpus.

  python scripts/run.py [project...] [--check NAME]... [--all] [--no-build]

Writes results/<project>.txt (one finding per line, paths relative to the checkout)
and prints a summary table. results/ is gitignored; the triage notes go in DESIGN.md.
"""
import argparse
import re
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import corpus  # noqa: E402

ROOT = corpus.ROOT
RESULTS = ROOT / "results"
EXE = ROOT / "zig-out" / "bin" / ("zint.exe" if sys.platform == "win32" else "zint")


def build() -> None:
    subprocess.run(["zig", "build", "-Doptimize=ReleaseSafe"], cwd=ROOT, check=True)


def run_project(p: corpus.Project, checks: list[str], all_rules: bool) -> tuple[list[str], str, float]:
    cmd = [str(EXE)]
    if all_rules:
        cmd.append("--all")
    for c in checks:
        cmd += ["--check", c]
    paths = p.analyze_paths()
    missing = [str(x) for x in paths if not x.exists()]
    if missing:
        sys.exit(f"run: {p.name}: missing paths {missing}")
    # Run from the checkout so reported paths are relative to it.
    cmd += [str(x.relative_to(p.checkout)) for x in paths]
    start = time.monotonic()
    r = subprocess.run(cmd, cwd=p.checkout, capture_output=True, text=True)
    elapsed = time.monotonic() - start
    # 0: clean, 1: findings (or unparseable files), anything else: zint itself failed.
    if r.returncode not in (0, 1):
        sys.exit(f"run: {p.name}: zint exited {r.returncode}\n{r.stderr}")
    # Everything is on stderr: findings are `path:line:col: [check] message`.
    lines = r.stderr.splitlines()
    findings = [l for l in lines if re.search(r":\d+:\d+: \[[a-z-]+\] ", l)]
    return findings, r.stderr.strip(), elapsed


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("projects", nargs="*")
    ap.add_argument("--check", action="append", default=[])
    ap.add_argument("--no-build", action="store_true")
    ap.add_argument("--all", action="store_true", help="report opt-in rules too (zint --all)")
    args = ap.parse_args()

    if not args.no_build:
        build()
    RESULTS.mkdir(exist_ok=True)
    for p in corpus.select(args.projects):
        corpus.ensure(p, update=False)
        findings, stderr, elapsed = run_project(p, args.check, args.all)
        header = f"# {p.name} @ {corpus.commit(p)}\n"
        (RESULTS / f"{p.name}.txt").write_text(header + "".join(f + "\n" for f in findings))
        summary = stderr.splitlines()[-1] if stderr else ""
        parse_errors = [l for l in stderr.splitlines() if "parse error" in l]
        print(f"{p.name:12} {elapsed:6.2f}s  {summary}")
        for l in parse_errors[:5]:
            print(f"    {l}")
        if len(parse_errors) > 5:
            print(f"    ... {len(parse_errors) - 5} more parse errors")


if __name__ == "__main__":
    main()
