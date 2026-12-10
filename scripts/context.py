"""Print findings with surrounding source for triage.

  python scripts/context.py <project> [--check NAME] [--grep TEXT] [-B N] [-A N]
"""
import argparse
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import corpus  # noqa: E402

LINE_RE = re.compile(r"^(.*?):(\d+):(\d+): \[([\w-]+)\] (.*)$")


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("project")
    ap.add_argument("--check")
    ap.add_argument("--grep")
    ap.add_argument("-B", type=int, default=6)
    ap.add_argument("-A", type=int, default=3)
    args = ap.parse_args()
    (p,) = corpus.select([args.project])
    results = corpus.ROOT / "results" / f"{p.name}.txt"
    for line in results.read_text().splitlines():
        if line.startswith("#"):
            continue
        m = LINE_RE.match(line)
        if not m:
            sys.exit(f"context: unparseable result line: {line!r}")
        path, ln, _col, check, msg = m.groups()
        if args.check and check != args.check:
            continue
        if args.grep and args.grep not in line:
            continue
        ln = int(ln)
        src = (p.checkout / path).read_text(encoding="utf-8", errors="replace").splitlines()
        print(f"==== {path}:{ln} [{check}] {msg}")
        for i in range(max(1, ln - args.B), min(len(src), ln + args.A) + 1):
            print(f"{'>' if i == ln else ' '}{i:6} {src[i - 1]}")


if __name__ == "__main__":
    main()
