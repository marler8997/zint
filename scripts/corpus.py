"""Corpus definition and fetching.

Each project is either a local checkout (used as-is, its commit is recorded) or a git
URL cloned into corpus/<name> (gitignored). Run directly to fetch/update and print the
pinned commits:  python scripts/corpus.py [--update]
"""
import argparse
import subprocess
import sys
from dataclasses import dataclass, field
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CORPUS_DIR = ROOT / "corpus"


@dataclass
class Project:
    name: str
    # Either a local path or a git URL to clone into corpus/<name>.
    local: Path | None = None
    url: str | None = None
    # Subdirectories to analyze (relative to the checkout). Empty means the whole repo.
    paths: list[str] = field(default_factory=list)

    @property
    def checkout(self) -> Path:
        if self.local is not None:
            return self.local
        return CORPUS_DIR / self.name

    def analyze_paths(self) -> list[Path]:
        if not self.paths:
            return [self.checkout]
        return [self.checkout / p for p in self.paths]


PROJECTS = [
    Project("zig", local=Path("C:/git/zig"), paths=["src", "lib/std", "lib/compiler"]),
    Project("tigerbeetle", url="https://github.com/tigerbeetle/tigerbeetle", paths=["src"]),
    Project("ghostty", local=Path("C:/git/ghostty"), paths=["src", "pkg", "example"]),
    Project("anyzig", local=Path("C:/git/anyzig"), paths=["src"]),
    Project(
        "tupleapp",
        local=Path("C:/git/tupleapp"),
        paths=["linux", "windows", "agent", "shared", "tools", "tuple2"],
    ),
]


def git(*args: str, cwd: Path) -> str:
    return subprocess.run(
        ["git", *args], cwd=cwd, check=True, capture_output=True, text=True
    ).stdout.strip()


def ensure(project: Project, update: bool) -> None:
    co = project.checkout
    if project.url is None:
        if not co.is_dir():
            sys.exit(f"corpus: local checkout for '{project.name}' not found at {co}")
        return
    if not co.is_dir():
        CORPUS_DIR.mkdir(exist_ok=True)
        print(f"corpus: cloning {project.url} -> {co}", file=sys.stderr)
        subprocess.run(["git", "clone", "--depth", "1", project.url, str(co)], check=True)
    elif update:
        subprocess.run(["git", "pull", "--ff-only"], cwd=co, check=True)


def commit(project: Project) -> str:
    return git("rev-parse", "--short=12", "HEAD", cwd=project.checkout)


def select(names: list[str]) -> list[Project]:
    if not names:
        return PROJECTS
    by_name = {p.name: p for p in PROJECTS}
    unknown = [n for n in names if n not in by_name]
    if unknown:
        sys.exit(f"corpus: unknown project(s) {unknown}; known: {list(by_name)}")
    return [by_name[n] for n in names]


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("projects", nargs="*")
    ap.add_argument("--update", action="store_true", help="git pull cloned projects")
    args = ap.parse_args()
    for p in select(args.projects):
        ensure(p, args.update)
        print(f"{p.name:12} {commit(p)}  {p.checkout}")


if __name__ == "__main__":
    main()
