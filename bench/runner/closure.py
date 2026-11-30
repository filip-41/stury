"""What a probe's binary depends on: the `stury:lib/...` and `stury:test/mock` packages it reaches through imports, and
their files."""

from __future__ import annotations

import hashlib
import re
import subprocess
from pathlib import Path

from .trees import REPO_ROOT, SourceTree

IMPORT_RE = re.compile(r'^\s*import\s+(?:\w+\s+)?"stury:(lib/[^"]+|test/mock)"', re.MULTILINE)
SOURCE_ROOTS = ("lib", "test/mock")


class TreeFiles:
    """Lists and reads a tree's files by repo-relative path, from git objects for a rev or from disk otherwise."""

    def __init__(self, tree: SourceTree):
        self.tree = tree
        self._ids: dict[str, str] | None = None
        self._text: dict[str, str] = {}

    def ids(self) -> dict[str, str]:
        """Maps every file under `SOURCE_ROOTS` to a content id (the blob sha for a rev, a sha1 of the bytes on disk)."""
        if self._ids is None:
            if self.tree.rev:
                r = subprocess.run(
                    ["git", "ls-tree", "-r", "--full-tree", self.tree.rev, *SOURCE_ROOTS],
                    cwd=REPO_ROOT, capture_output=True, text=True, check=True,
                )
                self._ids = {}
                for line in r.stdout.splitlines():
                    meta, path = line.split("\t", 1)
                    self._ids[path] = meta.split()[2]
            else:
                root = self.tree.path
                self._ids = {
                    str(p.relative_to(root)): hashlib.sha1(p.read_bytes()).hexdigest()
                    for top in SOURCE_ROOTS for p in sorted((root / top).rglob("*")) if p.is_file()
                }
        return self._ids

    def text(self, path: str) -> str:
        if path not in self._text:
            if self.tree.rev:
                r = subprocess.run(["git", "cat-file", "blob", self.ids()[path]], cwd=REPO_ROOT, capture_output=True, check=True)
                self._text[path] = r.stdout.decode("utf-8", errors="replace")
            else:
                self._text[path] = (self.tree.path / path).read_text(encoding="utf-8", errors="replace")
        return self._text[path]


def probe_imports(probe_path: Path, is_file: bool) -> set[str]:
    """Returns the `lib/...` and `test/mock` packages a probe's sources import directly."""
    files = [probe_path] if is_file else sorted(probe_path.glob("*.odin"))
    found: set[str] = set()
    for f in files:
        found.update(IMPORT_RE.findall(f.read_text(encoding="utf-8", errors="replace")))
    return found


def _package_files(ids: dict[str, str], pkg: str) -> list[str]:
    """The files a package compiles from: its own directory's, and those of data subdirectories with no `.odin`."""
    prefix = pkg.rstrip("/") + "/"
    own: list[str] = []
    sub: dict[str, list[str]] = {}
    for path in ids:
        if not path.startswith(prefix):
            continue
        rest = path[len(prefix):]
        if "/" not in rest:
            if not rest.endswith("_test.odin"):
                own.append(path)
        else:
            sub.setdefault(rest.split("/", 1)[0], []).append(path)
    for paths in sub.values():
        if not any(p.endswith(".odin") for p in paths):
            own.extend(paths)
    return sorted(own)


def closure(files: TreeFiles, roots: set[str]) -> tuple[list[str], str]:
    """Follows imports from `roots` through the tree. Returns the packages reached and a digest of their files."""
    ids = files.ids()
    seen: set[str] = set()
    todo = sorted(roots)
    digest = hashlib.sha256()
    while todo:
        pkg = todo.pop()
        if pkg in seen:
            continue
        seen.add(pkg)
        for path in _package_files(ids, pkg):
            digest.update(f"{path}\0{ids[path]}\n".encode())
            if path.endswith(".odin"):
                todo.extend(sorted(set(IMPORT_RE.findall(files.text(path))) - seen))
    return sorted(seen), digest.hexdigest()

