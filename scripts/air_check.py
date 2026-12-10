#!/usr/bin/env python3
"""Run zint's whole-program AIR analysis on a project's `zig build` compilations.

The analysis lives in a patched Zig compiler (compiler/hooks.patch + compiler/zint.zig).
That compiler is built without LLVM, and 0.17.1's self-hosted backend can't link
programs on every target (on Windows its compiler_rt.lib is rejected by the linker), so it
can't run `zig build` itself: the build runner has to be built by a stock compiler. Instead:

  1. stock `zig build --verbose` with a fresh local cache, so every compile step runs and
     its full command line (the module graph, options, generated files) is printed;
  2. each `build-exe` / `build-lib` / `build-obj` / `test` command is replayed with the
     patched compiler and `-fno-emit-bin`: semantic analysis only, which is all zint needs.

Usage:
  air_check.py <project-dir> [zig build args...] [--zig ZIG] [--zint-zig PATH] [-v]

Findings print as `path:line:col: [invalidation] message`, paths relative to the project.
Exit status 1 if there are findings, 2 if a step couldn't be analyzed.
"""

import argparse
import os
import re
import shutil
import subprocess
import sys
import tempfile

DEFAULT_ZINT_ZIG = r"C:\git\zig-zint\out\bin\zig.exe"
COMPILE_CMDS = {"build-exe", "build-lib", "build-obj", "test"}
TOKEN_RE = re.compile(r'"((?:[^"\\]|\\.)*)"|(\S+)')
ESCAPES = {"\\": "\\", '"': '"', "n": "\n", "t": "\t", "r": "\r", "'": "'"}


def unescape(s):
    out = []
    i = 0
    while i < len(s):
        c = s[i]
        if c == "\\" and i + 1 < len(s):
            e = s[i + 1]
            if e not in ESCAPES:
                sys.exit(f"air_check: unknown escape \\{e} in {s!r}")
            out.append(ESCAPES[e])
            i += 2
        else:
            out.append(c)
            i += 1
    return "".join(out)


def tokenize(cmdline):
    """Split a command line printed by std.zig.allocPrintCmd (Zig string-literal quoting)."""
    return [unescape(m.group(1)) if m.group(1) is not None else m.group(2) for m in TOKEN_RE.finditer(cmdline)]


def compile_commands(log):
    for line in log.splitlines():
        if not line.startswith("info(verbose): "):
            continue
        argv = tokenize(line[len("info(verbose): "):])
        if len(argv) < 2 or argv[1] not in COMPILE_CMDS:
            continue
        # The build runner's own configure step: build.zig, not the project's code.
        if "--name" in argv and argv[argv.index("--name") + 1] == "configurer":
            continue
        yield argv


def replay_argv(argv, zint_zig, cache_dir):
    out = [zint_zig, argv[1]]
    args = iter(argv[2:])
    for a in args:
        if a == "--listen=-" or a.startswith("-femit-bin") or a.startswith("-femit-implib"):
            continue
        if a == "--cache-dir":
            next(args)
            out += ["--cache-dir", cache_dir]
            continue
        out.append(a)
    out.append("-fno-emit-bin")
    return out


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("project")
    ap.add_argument("--zig", default="zig", help="stock zig used for the build runner")
    ap.add_argument("--zint-zig", default=os.environ.get("ZINT_ZIG", DEFAULT_ZINT_ZIG))
    ap.add_argument("-v", "--verbose", action="store_true")
    opts, build_args = ap.parse_known_args()
    if not os.path.isfile(opts.zint_zig):
        sys.exit(f"air_check: patched compiler not found: {opts.zint_zig}")

    work = tempfile.mkdtemp(prefix="zint-air-")
    try:
        env = dict(os.environ, ZIG_LOCAL_CACHE_DIR=os.path.join(work, "stock"))
        cmd = [opts.zig, "build", "--verbose", *build_args]
        if opts.verbose:
            print("air_check:", " ".join(cmd), file=sys.stderr)
        p = subprocess.run(cmd, cwd=opts.project, env=env, capture_output=True, text=True, encoding="utf-8", errors="replace")
        if p.returncode != 0:
            sys.stderr.write(p.stdout + p.stderr)
            sys.exit(f"air_check: `{' '.join(cmd)}` failed in {opts.project}")
        cmds = list(compile_commands(p.stdout + p.stderr))
        if not cmds:
            sys.stderr.write(p.stdout + p.stderr)
            sys.exit("air_check: no compile steps ran (nothing to analyze)")

        findings = set()
        failed = 0
        for n, argv in enumerate(cmds):
            name = argv[argv.index("--name") + 1] if "--name" in argv else f"step{n}"
            r = replay_argv(argv, opts.zint_zig, os.path.join(work, f"zint{n}"))
            q = subprocess.run(r, cwd=opts.project, capture_output=True, text=True, encoding="utf-8", errors="replace")
            summary = ""
            for line in q.stderr.splitlines():
                if "[invalidation]" in line:
                    findings.add(line)
                elif line.startswith("zint: "):
                    summary = line
            if opts.verbose or q.returncode != 0:
                print(f"air_check: {argv[1]} {name}: {summary or '(no zint summary)'}", file=sys.stderr)
            if q.returncode != 0:
                failed += 1
                sys.stderr.write(q.stderr)
                print(f"air_check: replay of {name} failed (exit {q.returncode}):\n  {subprocess.list2cmdline(r)}", file=sys.stderr)

        for f in sorted(findings):
            print(f)
        print(f"air_check: {len(cmds)} compile steps, {len(findings)} findings", file=sys.stderr)
        sys.exit(2 if failed else 1 if findings else 0)
    finally:
        shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    main()
