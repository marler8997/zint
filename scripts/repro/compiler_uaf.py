"""Reproducers for two Zig compiler use-after-frees found by zint's `invalidation` check.

  python scripts/repro/compiler_uaf.py [--case spirv|sparc64|all] [--zig-src C:/git/zig] [--tag 0.17.0] [--out DIR]

sparc64 (src/codegen/sparc64/CodeGen.zig airCondBr):
  `else_branch = self.branch_stack.addOneAssumeCapacity()`, then `genBody(else_body)`
  recurses into nested `airCondBr`, which `append`s to `branch_stack` and can reallocate.
  Then `else_branch.inst_table.count()` reads freed memory. A 40-deep `else if` chain is
  enough. Expected: a panic in `ensureUnusedCapacity` (integer overflow from a garbage
  count) at the `else_branch.inst_table.count()` line.

spirv:
  (src/codegen/spirv/CodeGen.zig) Lowering an array constant takes `constituents = cg.id_scratch.addManyAsSlice(n)` and
  then fills it with `constituent.* = try cg.constant(elem, ...)`. When the element is
  itself an aggregate, the recursive `constant()` call does its own
  `id_scratch.addManyAsSlice(m)`. If n + m exceeds the scratch capacity, the list
  reallocates, and the outer loop writes through (and later reads) the freed buffer.

Steps:
  1. `git archive <tag> src` from your zig checkout (read-only on the checkout).
  2. Build that compiler in Debug, without LLVM, with the SafeAllocator (`debug_gpa`)
     using `zig <tag> build-exe` and that version's own lib (about 1 minute).
  3. Compile each trigger. For spirv, a `[60][100]u32` constant for spirv64-opencl. The
     scratch already has capacity 122 at that point, so 60 + 100 overflows it.
Expected for spirv: `panic: write after free` on the old id_scratch buffer.
In both cases the release compiler stays silent in our runs: freed memory still holds the
data, and the stale pointer is read before anything reuses it.
"""
import argparse
import io
import os
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent

TRIGGER = """const N = 60;
const M = 100;
const table: [N][M]u32 = blk: {
    @setEvalBranchQuota(100_000_000);
    var t: [N][M]u32 = undefined;
    for (&t, 0..) |*row, i| {
        for (row, 0..) |*x, j| x.* = @intCast(i * M + j);
    }
    break :blk t;
};

export fn k(out: *addrspace(.global) [N][M]u32) callconv(.kernel) void {
    out.* = table;
}
"""


def sparc64_trigger() -> str:
    """A 40-deep `else if` chain: each `else` body nests another `airCondBr`."""
    body = "    if (a == 0) {\n        return 0;\n    }"
    for i in range(1, 40):
        body += f" else if (a == {i}) {{\n        return {i * 3};\n    }}"
    body += " else {\n        return 999;\n    }\n"
    return f"export fn f(a: u32) u32 {{\n{body}}}\n"


CASES = {
    "spirv": (TRIGGER, ["-target", "spirv64-opencl", "-ofmt=spirv"], "write after free"),
    "sparc64": (sparc64_trigger(), ["-target", "sparc64-linux"], "in airCondBr"),
}


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--zig-src", default="C:/git/zig", help="zig git checkout (only read)")
    ap.add_argument("--tag", default="0.17.0")
    ap.add_argument("--out", help="work dir to keep (default: temp dir)")
    ap.add_argument("--case", default="all", choices=["all", *CASES])
    args = ap.parse_args()

    work = Path(args.out) if args.out else Path(tempfile.mkdtemp(prefix="zint-compiler-uaf-"))
    work.mkdir(parents=True, exist_ok=True)
    src = work / "zig-src"
    exe = work / "zig-debug" / "zig.exe"
    if not exe.exists():
        print(f"exporting {args.tag}:src to {src}")
        blob = subprocess.run(["git", "-C", args.zig_src, "archive", args.tag, "src"], capture_output=True, check=True).stdout
        with tarfile.open(fileobj=io.BytesIO(blob)) as t:
            t.extractall(src, filter="data")
        exe.parent.mkdir(parents=True, exist_ok=True)
        print("building Debug compiler (about 1 minute)...")
        subprocess.run([
            "zig", args.tag, "build-exe", "-ODebug", "--stack", "67108864",
            "--dep", "build_options", f"-Mroot={src / 'src' / 'main.zig'}",
            f"-Mbuild_options={HERE / 'zig_0.17.0_debug_options.zig'}",
            "--name", "zig", f"-femit-bin={exe}", "--cache-dir", str(work / "cache"),
        ], check=True, cwd=work)

    lib = subprocess.run(["zig", args.tag, "env"], capture_output=True, text=True, check=True).stdout
    lib_dir = next(l.split("=", 1)[1].strip().rstrip(",").strip('"').replace("\\\\", "\\")
                   for l in lib.splitlines() if l.strip().startswith(".lib_dir"))
    env = {**os.environ, "ZIG_LIB_DIR": lib_dir}
    failures = 0
    for name, (src_text, target_args, expect) in CASES.items():
        if args.case not in ("all", name):
            continue
        (work / f"{name}.zig").write_text(src_text, newline="\n")
        cache = str(work / f"{name}-cache")
        r = subprocess.run(
            [str(exe), "build-obj", *target_args, "-fno-llvm", f"{name}.zig", "--cache-dir", cache, "--global-cache-dir", cache],
            cwd=work, capture_output=True, text=True, env=env,
        )
        reproduced = expect in r.stderr
        failures += not reproduced
        print(f"[{name}] debug {args.tag} compiler exit={r.returncode} reproduced={reproduced}")
        shown = [l for l in r.stderr.splitlines() if "panic" in l or "CodeGen.zig" in l][:4]
        for line in shown:
            print("   ", line.strip())
    print(f"work dir: {work}")
    sys.exit(1 if failures else 0)

if __name__ == "__main__":
    main()
