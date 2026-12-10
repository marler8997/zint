"""Reproducer for the aro (Zig's C frontend) K&R parameter use-after-free found by zint.

  python scripts/repro/aro_knr.py [--zig-version 0.17.0]

zint finding (lib/compiler/aro/aro/Parser.zig, `invalidation` check):
  `new_params` is a slice from `p.param_buf.addManyAsSlice(...)`. While parsing the K&R
  parameter declarations, `p.declarator(...)` parses a function-pointer parameter's own
  parameter list, which `append`s to the same `param_buf`, so it may reallocate.
  The loop then reads/writes `new_param` through the stale slice.

Builds a small Debug harness (aro + DebugAllocator) against the selected Zig's own
lib/compiler/aro, then parses generated C files. Expected on an affected Zig:
  - knr_64.c   -> DebugAllocator panic "write after free"
  - knr_2000.c -> segfault at Parser.zig `if (new_param.name == .empty)`
"""
import argparse
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent


def knr_source(n_params: int, n_inner: int) -> str:
    names = [f"p{i}" for i in range(n_params)]
    return (
        f"int f({', '.join(names)})\n"
        f"int (*p0)({','.join(['int'] * n_inner)});\n"
        f"int {', '.join(names[1:])};\n"
        "{ return p1; }\n"
    )


CASES = {
    "knr_control.c": knr_source(8, 1),  # inner list too small to grow param_buf
    "knr_64.c": knr_source(8, 64),
    "knr_2000.c": knr_source(2000, 20000),
}


def zig_lib(zig_version: str) -> Path:
    r = subprocess.run(["zig", zig_version, "env"], capture_output=True, text=True, check=True)
    for line in r.stdout.splitlines():
        line = line.strip()
        if line.startswith(".lib_dir"):
            # `.lib_dir = "C:\\path\\lib",` (zon string with escaped backslashes)
            value = line.split("=", 1)[1].strip().rstrip(",").strip('"')
            return Path(value.replace("\\\\", "\\"))
    sys.exit(f"could not find lib_dir in `zig {zig_version} env` output:\n{r.stdout}")


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--zig-version", default="0.17.0")
    args = ap.parse_args()
    aro = zig_lib(args.zig_version) / "compiler" / "aro"
    print(f"aro sources: {aro}")

    with tempfile.TemporaryDirectory() as d:
        work = Path(d)
        exe = work / "aro_harness.exe"
        cmd = [
            "zig", args.zig_version, "build-exe", "-ODebug",
            "--dep", "aro", f"-Mroot={HERE / 'aro_harness.zig'}",
            "--dep", "aro", "--dep", "build_options", "--dep", "system_defaults", "--dep", "assembly_backend",
            f"-Maro={aro / 'aro.zig'}",
            f"-Mbuild_options={HERE / 'stubs_build_options.zig'}",
            f"-Msystem_defaults={HERE / 'stubs_system_defaults.zig'}",
            "--dep", "aro", f"-Massembly_backend={aro / 'assembly_backend.zig'}",
            "--name", "aro_harness", f"-femit-bin={exe}",
        ]
        print("building harness...")
        subprocess.run(cmd, check=True, cwd=work)
        for name, src in CASES.items():
            (work / name).write_text(src, newline="\n")
            r = subprocess.run([str(exe), name], cwd=work, capture_output=True, text=True)
            lines = [l for l in r.stderr.splitlines() if "warning:" not in l and l.strip() and not l.startswith("int ")]
            # DebugAllocator reports the stale write when it next checks that slot, which
            # can be after parsing finished, so prefer a crash line over "parsed OK".
            key = next((l for l in lines if "panic" in l or "Segmentation" in l), None) or \
                next((l for l in lines if "parsed OK" in l), "?")
            print(f"{name:16} exit={r.returncode:<11} {key}")
            for l in lines:
                if "Parser.zig:" in l:
                    print(f"{'':16} first Parser frame: {l.strip()}")
                    break


if __name__ == "__main__":
    main()
