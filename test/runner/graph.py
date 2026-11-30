from __future__ import annotations

import dataclasses
import functools
import hashlib
import json
import os
import re
import subprocess
import threading
from pathlib import Path

from .targets import REPO_ROOT, SEPARATE_TREES

IMPORT_RE = re.compile(r'^\s*(?:@\([^)]*\)\s*)?import\s+(?:[A-Za-z_]\w*\s+)?"([^"]+)"', re.MULTILINE)
PKG_DECL_RE = re.compile(r"^\s*package\s+([A-Za-z_]\w*)", re.MULTILINE)
LOAD_RE = re.compile(r'#load(?:_directory|_hash)?\(\s*"([^"]+)"')
BUILD_TAG_RE = re.compile(r"^#\+build\s+(.+)$", re.MULTILINE)
COMMENT_RE = re.compile(
    r'(?P<keep>"(?:\\.|[^"\\\n])*"|`[^`]*`|\'(?:\\.|[^\'\\\n])*\')|//[^\n]*|/\*.*?\*/',
    re.DOTALL,
)
ARCHES = frozenset({"amd64", "arm64", "riscv64", "i386", "arm32", "wasm32", "wasm64p32"})
OSES = frozenset({"linux", "darwin", "windows", "freebsd", "openbsd", "netbsd", "freestanding", "wasi", "js"})

_COLD_ESTIMATES: tuple[tuple[str, float], ...] = (
    ("test:address:", 120.0),
    ("test:thread:", 120.0),
    ("x86:", 60.0),
    ("test:", 40.0),
    ("deep:", 30.0),
    ("tiers:", 25.0),
    ("wasm:", 5.0),
    ("check:bench/", 2.0),
    ("layers+deadlines", 1.0),
    ("check:", 0.5),
)


@dataclasses.dataclass(frozen=True)
class RepoPackages:
    lib: tuple[str, ...]
    test: tuple[str, ...]
    probes: tuple[str, ...]
    has_cli: bool
    all_pkgs: tuple[str, ...]


def iter_root_odin_files(root: Path = REPO_ROOT) -> list[Path]:
    """Lists root `.odin` files via `git ls-files`, automatically honoring `.gitignore` and `.git/info/exclude`."""
    r = subprocess.run(
        ["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard", "--", "*.odin"],
        cwd=root,
        capture_output=True,
    )
    if r.returncode == 0:
        files: list[Path] = []
        for raw in r.stdout.split(b"\0"):
            if not raw:
                continue
            rel = raw.decode("utf-8", errors="surrogateescape")
            parts = rel.split("/")
            if len(parts) < 2 or parts[0] in SEPARATE_TREES or any(p.startswith(".") for p in parts):
                continue
            path = root / rel
            if path.is_file():
                files.append(path)
        return sorted(files)

    # Fallback when running outside a git checkout (e.g., an exported source tarball).
    fallback_skip = SEPARATE_TREES | {"build", "lab", "tmp"}
    files = []
    for dirpath, dirnames, filenames in os.walk(root):
        rel_dir = Path(dirpath).relative_to(root)
        if rel_dir == Path("."):
            dirnames[:] = sorted(d for d in dirnames if d not in fallback_skip and not d.startswith("."))
        else:
            dirnames[:] = sorted(d for d in dirnames if not d.startswith(".") and d != "__pycache__")
        if rel_dir == Path("."):
            continue
        for fname in sorted(filenames):
            if fname.endswith(".odin"):
                files.append(Path(dirpath) / fname)
    return files


def discover_packages(root: Path = REPO_ROOT) -> RepoPackages:
    """Discovers Odin packages at root from git-visible `.odin` files, skipping separate collections."""
    pkgs = {p.parent.relative_to(root).as_posix() for p in iter_root_odin_files(root)}
    all_sorted = tuple(sorted(pkgs))
    test_pkgs = tuple(p for p in all_sorted if p.endswith("/test") or p == "test")
    probe_pkgs = tuple(p for p in all_sorted if p.startswith("test/probes/"))
    has_cli = "cli" in pkgs
    lib_pkgs = tuple(
        p for p in all_sorted
        if p not in test_pkgs and p not in probe_pkgs and p != "cli"
    )
    return RepoPackages(lib=lib_pkgs, test=test_pkgs, probes=probe_pkgs, has_cli=has_cli, all_pkgs=all_sorted)


def discover_deep_tests(pkg: str, root: Path = REPO_ROOT) -> str | None:
    """Finds `@(test)` procs containing `_in_one_mib` in `pkg`, returning a comma-joined `ODIN_TEST_NAMES` list."""
    found: list[str] = []
    for path in sorted((root / pkg).glob("*.odin")):
        stripped = _stripped_text(path)
        pm = PKG_DECL_RE.search(stripped)
        if not pm:
            continue
        pkg_name = pm.group(1)
        lines = stripped.splitlines()
        i = 0
        while i < len(lines):
            if lines[i].lstrip().startswith("@(test"):
                j = i + 1
                while j < len(lines) and lines[j].lstrip().startswith("@("):
                    j += 1
                if j < len(lines):
                    proc_name = lines[j].strip().split()[0]
                    if "_in_one_mib" in proc_name:
                        found.append(f"{pkg_name}.{proc_name}")
                i = j + 1
            else:
                i += 1
    return ",".join(found) if found else None


def strip_comments(text: str) -> str:
    """Removes comments and blank lines so pure doc/comment edits preserve content hashes."""
    kept = COMMENT_RE.sub(lambda m: m.group("keep") or "", text)
    return "\n".join(line.rstrip() for line in kept.splitlines() if line.strip())


def builds_for(text: str, arch: str, os_name: str | None = None) -> bool:
    """Reports whether a file's header `#+build` directives include `arch` (and `os_name`, if given)."""
    header = text.split("\npackage ", 1)[0]
    for line in BUILD_TAG_RE.findall(header):
        admitted = False
        for term in line.split(","):
            holds = True
            for tag in term.split():
                negated = tag.startswith("!")
                name = tag.lstrip("!")
                if name in ARCHES and (name == arch) == negated:
                    holds = False
                elif os_name is not None and name in OSES and (name == os_name) == negated:
                    holds = False
            admitted = admitted or holds
        if not admitted:
            return False
    return True


def target_arch(target: str) -> str:
    """Extracts the Odin architecture name from a target triple like `linux_amd64`."""
    for a in ("wasm64p32", "wasm32", "riscv64", "amd64", "arm64", "arm32", "i386"):
        if a in target:
            return a
    return "amd64"


def target_os(target: str) -> str:
    """Extracts the Odin OS name from a target triple like `linux_amd64` or `freestanding_wasm32`."""
    for o in ("freestanding", "windows", "darwin", "linux", "freebsd", "openbsd", "netbsd", "wasi", "js"):
        if target == o or target.startswith(o + "_"):
            return o
    return "linux"


@functools.lru_cache(maxsize=None)
def _read_text(path: Path) -> str:
    return path.read_text(encoding="utf-8")


@functools.lru_cache(maxsize=None)
def _read_bytes(path: Path) -> bytes:
    return path.read_bytes()


@functools.lru_cache(maxsize=None)
def stripped_text(path: Path) -> str:
    return strip_comments(_read_text(path))


_stripped_text = stripped_text


def runner_identity() -> str:
    """Hashes `test/runner/*.py` so runner/flag/rule changes automatically invalidate stamps."""
    h = hashlib.sha256()
    runner_dir = Path(__file__).resolve().parent
    for py in sorted(runner_dir.glob("*.py")):
        h.update(py.name.encode("utf-8"))
        h.update(b"\0")
        h.update(py.read_bytes())
        h.update(b"\0")
    return h.hexdigest()[:16]


def compiler_identity(odin_bin: str) -> str:
    r = subprocess.run([odin_bin, "version"], capture_output=True, text=True, encoding="utf-8", errors="replace", check=True)
    st = os.stat(odin_bin)
    return f"{odin_bin}|{st.st_mtime_ns}|{r.stdout.strip()}|runner={runner_identity()}"


def imports_package(root_pkg: str, wanted_pkg: str, *, root: Path = REPO_ROOT) -> bool:
    """Reports whether `root_pkg` transitively imports `stury:<wanted_pkg>`."""
    seen: set[str] = set()
    queue = [root_pkg]
    while queue:
        pkg = queue.pop()
        if pkg in seen:
            continue
        seen.add(pkg)
        if pkg == wanted_pkg:
            return True
        pkg_dir = root / pkg
        if not pkg_dir.is_dir():
            continue
        for odin_file in pkg_dir.glob("*.odin"):
            for m in IMPORT_RE.finditer(_stripped_text(odin_file)):
                imp = m.group(1)
                if imp.startswith("stury:"):
                    dst = imp[len("stury:"):]
                    if dst not in seen:
                        queue.append(dst)
    return False


THREAD_IMPORT_PREFIXES = ("core:thread", "core:sync", "stury:host")
THREAD_USE_RE = re.compile(r"\bRunner\b")


def package_uses_threads(pkg: str, *, root: Path = REPO_ROOT) -> bool:
    """Reports whether a file of `pkg` itself imports a threading package, or names a `Runner`."""
    for odin_file in sorted((root / pkg).glob("*.odin")):
        text = _stripped_text(odin_file)
        if THREAD_USE_RE.search(text):
            return True
        for m in IMPORT_RE.finditer(text):
            if m.group(1).startswith(THREAD_IMPORT_PREFIXES):
                return True
    return False


def needs_threads(root_pkg: str, *, root: Path = REPO_ROOT) -> bool:
    """Reports whether `root_pkg` or a `stury:` package in its import closure uses threads."""
    seen: set[str] = set()
    queue = [root_pkg]
    while queue:
        pkg = queue.pop()
        if pkg in seen:
            continue
        seen.add(pkg)
        pkg_dir = root / pkg
        if not pkg_dir.is_dir():
            continue
        if package_uses_threads(pkg, root=root):
            return True
        for odin_file in pkg_dir.glob("*.odin"):
            for m in IMPORT_RE.finditer(_stripped_text(odin_file)):
                if m.group(1).startswith("stury:"):
                    queue.append(m.group(1)[len("stury:"):])
    return False


def _rel_load_key(loaded: Path, root: Path) -> str:
    try:
        return f"load:{loaded.relative_to(root).as_posix()}"
    except ValueError:
        return f"load:{loaded}"


def hash_packages(
    roots: tuple[str, ...],
    arches: tuple[str, ...],
    extra: str,
    *,
    oses: tuple[str, ...] = (),
    all_files: bool = False,
    root: Path = REPO_ROOT,
) -> str:
    """Hashes transitive `stury:`/`bench:` imports, `#load` files, and `extra` config for `roots`."""
    seen_pkgs: set[str] = set()
    queue = list(roots)
    files: dict[str, bytes] = {}
    arch_set = set(arches)
    os_list: tuple[str | None, ...] = oses if oses else (None,)

    while queue:
        pkg = queue.pop()
        if pkg in seen_pkgs:
            continue
        seen_pkgs.add(pkg)
        pkg_path = root / pkg
        if pkg_path.is_file():
            odin_files = [pkg_path]
        elif pkg_path.is_dir():
            odin_files = sorted(pkg_path.glob("*.odin"))
        else:
            continue
        for odin_file in odin_files:
            raw = _read_text(odin_file)
            if not all_files and not any(builds_for(raw, a, o) for a in arch_set for o in os_list):
                continue
            rel = odin_file.relative_to(root).as_posix()
            stripped = stripped_text(odin_file)
            files[rel] = stripped.encode("utf-8")
            for m in IMPORT_RE.finditer(stripped):
                imp = m.group(1)
                if imp.startswith("stury:"):
                    dst = imp[len("stury:"):]
                elif imp.startswith("bench:"):
                    dst = "bench/" + imp[len("bench:"):]
                else:
                    continue
                if dst not in seen_pkgs:
                    queue.append(dst)
            for m in LOAD_RE.finditer(stripped):
                loaded = (odin_file.parent / m.group(1)).resolve()
                if loaded.is_file():
                    files[_rel_load_key(loaded, root)] = _read_bytes(loaded)
                elif loaded.is_dir():
                    for f in sorted(loaded.rglob("*")):
                        if f.is_file():
                            files[_rel_load_key(f, root)] = _read_bytes(f)

    h = hashlib.sha256()
    h.update(extra.encode("utf-8"))
    h.update(b"\0")
    for k in sorted(files):
        h.update(k.encode("utf-8"))
        h.update(b"\0")
        h.update(files[k])
        h.update(b"\0")
    return h.hexdigest()


class StampStore:
    """Worktree-shared pass stamps and job duration history in `<git-common-dir>/stury-stamps`."""

    def __init__(self, root: Path = REPO_ROOT) -> None:
        self.dir = self._resolve_dir(root)
        self.dir.mkdir(parents=True, exist_ok=True)
        self.timings_path = self.dir / "seconds.json"
        self.timings: dict[str, float] = self._load_timings()

    @staticmethod
    def _resolve_dir(root: Path) -> Path:
        r = subprocess.run(
            ["git", "rev-parse", "--git-common-dir"],
            cwd=root,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
        )
        if r.returncode == 0 and r.stdout.strip():
            git_dir = Path(r.stdout.strip())
            if not git_dir.is_absolute():
                git_dir = (root / git_dir).resolve()
            return git_dir / "stury-stamps"
        return root / "build" / "stamps"

    def _load_timings(self) -> dict[str, float]:
        if self.timings_path.is_file():
            try:
                data = json.loads(self.timings_path.read_text(encoding="utf-8"))
                if isinstance(data, dict):
                    return {str(k): float(v) for k, v in data.items()}
            except (OSError, ValueError):
                pass
        return {}

    def _atomic_write(self, dest: Path, text: str) -> None:
        tmp = dest.with_name(f".{dest.name}.{os.getpid()}.{threading.get_ident()}.tmp")
        try:
            tmp.write_text(text, encoding="utf-8")
            os.replace(tmp, dest)
        except OSError:
            tmp.unlink(missing_ok=True)
            raise

    def save_timings(self) -> None:
        merged = self._load_timings()
        merged.update(self.timings)
        self.timings = merged
        try:
            self._atomic_write(self.timings_path, json.dumps(merged, indent=2, sort_keys=True) + "\n")
        except OSError:
            pass

    def _stamp_file(self, name: str) -> Path:
        safe = re.sub(r"[^A-Za-z0-9_.-]+", "_", name)
        return self.dir / f"{safe}.stamp"

    def is_fresh(self, name: str, key: str) -> bool:
        p = self._stamp_file(name)
        try:
            return p.is_file() and p.read_text(encoding="utf-8").strip() == key
        except OSError:
            return False

    def mark_passed(self, name: str, key: str, seconds: float) -> None:
        try:
            self._atomic_write(self._stamp_file(name), key + "\n")
        except OSError:
            pass
        self.timings[name] = round(seconds, 3)

    def has_timing(self, name: str) -> bool:
        return name in self.timings

    def expected_seconds(self, name: str) -> float:
        if name in self.timings:
            return self.timings[name]
        for prefix, estimate in _COLD_ESTIMATES:
            if name.startswith(prefix):
                return estimate
        return 10.0

    def clear(self) -> None:
        for p in self.dir.glob("*.stamp"):
            p.unlink(missing_ok=True)
