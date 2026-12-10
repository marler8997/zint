"""Which `//~` fixture cases does the Zig compiler itself already reject?

  python scripts/compiler_compare.py [tests/cases/stack_escape.zig] [--zig-version 0.17.1]

Copies the fixture to a temp dir, makes every function `pub` and referenced (so Sema
analyzes it), compiles with `zig test`, and prints a table of zint-vs-compiler per line.
"""
import argparse
import re
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
FN_RE = re.compile(r"^(\s*)(pub\s+)?((?:inline\s+)?fn\s+)(\w+)", re.M)


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("fixture", nargs="?", default=str(ROOT / "tests/cases/stack_escape.zig"))
    ap.add_argument("--zig-version", default="0.17.1")
    args = ap.parse_args()
    src = Path(args.fixture).read_text()

    # Reference every top-level and nested fn. Generic types are instantiated with u8.
    names = [m.group(4) for m in FN_RE.finditer(src) if m.group(1) == ""]
    patched = FN_RE.sub(lambda m: f"{m.group(1)}pub {m.group(3)}{m.group(4)}", src)
    refs = []
    for n in names:
        if re.search(rf"fn {n}\(comptime \w+: type\) type", src):
            refs.append(f"    std.testing.refAllDecls({n}(u8));")
        else:
            refs.append(f"    _ = &{n};")
    # Structs declared as `const X = struct {` get their decls referenced too.
    for m in re.finditer(r"^const (\w+) = struct \{", src, re.M):
        refs.append(f"    std.testing.refAllDecls({m.group(1)});")
    patched += "\ntest {\n    @setEvalBranchQuota(100000);\n" + "\n".join(refs) + "\n}\n"

    with tempfile.TemporaryDirectory() as d:
        f = Path(d) / "case.zig"
        f.write_text(patched)
        r = subprocess.run(["zig", args.zig_version, "test", "case.zig"], cwd=d, capture_output=True, text=True)
    errors = {}
    for line in r.stderr.splitlines():
        m = re.match(r"^case\.zig:(\d+):\d+: error: (.*)$", line)
        if m:
            errors.setdefault(int(m.group(1)), m.group(2))

    expected = {}
    for i, line in enumerate(src.splitlines(), 1):
        if "//~" in line:
            expected[i] = line.split("//~")[1].strip()
    lines = sorted(set(expected) | set(errors))
    caught = 0
    print(f"{'line':>5}  {'zint':20} compiler")
    for ln in lines:
        z = expected.get(ln, "-")
        c = errors.get(ln, "-")
        if ln in expected and ln in errors:
            caught += 1
        print(f"{ln:>5}  {z:20} {c}")
    print(f"\ncompiler rejects {caught}/{len(expected)} annotated cases; "
          f"{len(set(errors) - set(expected))} compiler errors on unannotated lines")
    if any(e for ln, e in errors.items() if ln not in expected):
        sys.exit(1)


if __name__ == "__main__":
    main()
