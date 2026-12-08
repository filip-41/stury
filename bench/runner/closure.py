"""What a probe's binary depends on: the `stury:...` root packages it reaches through imports, and their files."""

from __future__ import annotations

import hashlib
import os
import re
import subprocess
from pathlib import Path

from .trees import REPO_ROOT, SourceTree, disk_source_roots, rev_tree_paths

IMPORT_RE = re.compile(r'^\s*(?:@\([^)]*\)\s*)?import\s+(?:[A-Za-z_]\w*\s+)?"stury:([^"]+)"', re.MULTILINE)


class TreeFiles:
    """Lists and reads a tree's files by repo-relative path, from git objects for a rev or from disk otherwise."""

    def __init__(self, tree: SourceTree):
        self.tree = tree
        self._ids: dict[str, str] | None = None
        self._text: dict[str, str] = {}

    def ids(self) -> dict[str, str]:
        """Maps every file under the tree's `stury:` source roots to a content id (blob sha or sha1 of bytes)."""
        if self._ids is None:
            if self.tree.rev:
                roots = rev_tree_paths(self.tree.rev, include_bench=False)
                self._ids = {}
                if roots:
                    r = subprocess.run(
                        ["git", "ls-tree", "-r", "-z", "--full-tree", self.tree.rev, *roots],
                        cwd=REPO_ROOT, capture_output=True, text=True, check=True,
                    )
                    for entry in r.stdout.split("\0"):
                        if not entry:
                            continue
                        meta, path = entry.split("\t", 1)
                        self._ids[path] = meta.split()[2]
            else:
                root = self.tree.path
                self._ids = {}
                for top in disk_source_roots(root):
                    for dirpath, dirnames, filenames in os.walk(root / top):
                        dirnames[:] = sorted(
                            d for d in dirnames
                            if not d.startswith(".") and d != "__pycache__" and not d.endswith(".dSYM")
                        )
                        dp = Path(dirpath)
                        for fname in sorted(filenames):
                            if fname.startswith("."):
                                continue
                            p = dp / fname
                            if p.is_file():
                                self._ids[p.relative_to(root).as_posix()] = hashlib.sha1(p.read_bytes()).hexdigest()
        return self._ids

    def text(self, path: str) -> str:
        if path not in self._text:
            if self.tree.rev:
                r = subprocess.run(["git", "cat-file", "blob", self.ids()[path]], cwd=REPO_ROOT, capture_output=True, check=True)
                self._text[path] = r.stdout.decode("utf-8", errors="replace")
            else:
                self._text[path] = (self.tree.path / path).read_text(encoding="utf-8", errors="replace")
        return self._text[path]


def _stury_imports(text: str) -> set[str]:
    return {m.strip("/") for m in IMPORT_RE.findall(text) if m.strip("/")}


def probe_imports(probe_path: Path, is_file: bool) -> set[str]:
    """Returns the `stury:` packages a probe's sources import directly."""
    files = [probe_path] if is_file else sorted(probe_path.glob("*.odin"))
    found: set[str] = set()
    for f in files:
        found.update(_stury_imports(f.read_text(encoding="utf-8", errors="replace")))
    return found


def _package_files(ids: dict[str, str], pkg: str) -> list[str]:
    """The files a package compiles from: its own directory's, and those of data subdirectories with no `.odin`."""
    clean = pkg.rstrip("/")
    prefixes = (f"src/{clean}/", f"{clean}/")
    prefix = next((pf for pf in prefixes if any(p.startswith(pf) for p in ids)), prefixes[0])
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
                todo.extend(sorted(_stury_imports(files.text(path)) - seen))
    return sorted(seen), digest.hexdigest()

