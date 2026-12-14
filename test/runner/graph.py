from __future__ import annotations

import dataclasses
import functools
import hashlib
import json
import os
import re
import subprocess
import threading
import time
from pathlib import Path

from .targets import HOST_ARCH, HOST_OS, REPO_ROOT, SEPARATE_TREES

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
    ("tiers:", 60.0),
    ("wasm:", 35.0),
    ("check:bench/", 2.0),
    ("layers+deadlines", 1.0),
    ("check:", 0.5),
)


COSTS_PATH = Path(__file__).resolve().parent / "costs.json"


def committed_costs() -> dict[str, float]:
    """Reads `costs.json`, the committed seconds per job that shard assignment weighs jobs by."""
    try:
        return {str(k): float(v) for k, v in json.loads(COSTS_PATH.read_text(encoding="utf-8")).items()}
    except (OSError, ValueError):
        return {}


_OPT_MOD_RE = re.compile(r"\((minimal|speed|none)(,r(\d+))?(,novet)?\)$")


def estimated_seconds(name: str, costs: dict[str, float]) -> float:
    """Gives a job's committed cost, else the estimate of its kind. Independent of local timings, so every shard agrees."""
    if name in costs:
        return costs[name]
    m = _OPT_MOD_RE.search(name)
    if m is not None:
        opt = m.group(1)
        rounds = int(m.group(3)) if m.group(3) else 1
        base_min = name[: m.start()] + "(minimal)"
        base_cost = costs.get(base_min)
        if base_cost is not None:
            scale = 4.0 if opt == "speed" else 1.0
            if rounds > 1:
                scale *= 1.5
            return base_cost * scale
        if opt == "speed":
            return 160.0
    for prefix, estimate in _COLD_ESTIMATES:
        if name.startswith(prefix):
            return estimate
    return 10.0


@dataclasses.dataclass(frozen=True)
class RepoPackages:
    lib: tuple[str, ...]
    test: tuple[str, ...]
    probes: tuple[str, ...]
    has_cli: bool
    all_pkgs: tuple[str, ...]
    fuzz: tuple[str, ...] = ()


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


def _stury_pkg_path(imp: str, root: Path) -> str:
    if (root / "src").is_dir() and not imp.startswith("src/"):
        return "src/" + imp
    return imp


def discover_packages(root: Path = REPO_ROOT) -> RepoPackages:
    """Discovers Odin packages from git-visible `.odin` files, skipping separate collections.

    A test package is `<dir>/test`, or `<dir>/test/deep`: a small package holding only the `_in_one_mib` tests of
    `<dir>/test`, so the deep-stack jobs build that package at `-o:speed` instead of the whole suite.
    """
    pkgs = {p.parent.relative_to(root).as_posix() for p in iter_root_odin_files(root)}
    all_sorted = tuple(sorted(pkgs))
    test_pkgs = tuple(p for p in all_sorted if p.endswith(("/test", "/test/deep")) or p == "test")
    probe_pkgs = tuple(p for p in all_sorted if p.startswith("test/probes/"))
    fuzz_pkgs = tuple(p for p in all_sorted if p.startswith("test/fuzz/"))
    cli_pkg = "src/cli" if "src/cli" in pkgs else "cli"
    has_cli = cli_pkg in pkgs
    lib_pkgs = tuple(
        p for p in all_sorted
        if p not in test_pkgs and p not in probe_pkgs and p not in fuzz_pkgs and p != cli_pkg
    )
    return RepoPackages(lib=lib_pkgs, test=test_pkgs, probes=probe_pkgs, has_cli=has_cli, all_pkgs=all_sorted, fuzz=fuzz_pkgs)


def discover_deep_tests(
    pkg: str,
    root: Path = REPO_ROOT,
    *,
    arch: str | None = None,
    os_name: str | None = None,
) -> str | None:
    """Finds `@(test)` procs containing `_in_one_mib` in `pkg`, returning a comma-joined `ODIN_TEST_NAMES` list."""
    found: list[str] = []
    for path in sorted((root / pkg).glob("*.odin")):
        if arch is not None and not builds_for(_read_text(path), arch, os_name):
            continue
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


def imports_package(root_pkg: str, wanted_pkg: str, *, root: Path = REPO_ROOT, target: str | None = None) -> bool:
    """Reports whether `root_pkg` transitively imports `stury:<wanted_pkg>` for `target` (default: host)."""
    arch = target_arch(target) if target else HOST_ARCH
    os_name = target_os(target) if target else HOST_OS
    wanted = _stury_pkg_path(wanted_pkg, root)
    seen: set[str] = set()
    queue = [root_pkg]
    while queue:
        pkg = queue.pop()
        if pkg in seen:
            continue
        seen.add(pkg)
        if pkg == wanted or pkg == wanted_pkg:
            return True
        pkg_dir = root / pkg
        if not pkg_dir.is_dir():
            continue
        for odin_file in pkg_dir.glob("*.odin"):
            if not builds_for(odin_file.read_text(encoding="utf-8", errors="replace"), arch, os_name):
                continue
            for m in IMPORT_RE.finditer(_stripped_text(odin_file)):
                imp = m.group(1)
                if imp.startswith("stury:"):
                    dst = _stury_pkg_path(imp[len("stury:"):], root)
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
                    queue.append(_stury_pkg_path(m.group(1)[len("stury:"):], root))
    return False


def _closure_paths(root_pkg: str, root: Path) -> tuple[set[str], set[str]]:
    """Returns the package directories of `root_pkg`'s `stury:` closure and the `#load` paths its files read, relative to `root`."""
    seen: set[str] = set()
    loaded: set[str] = set()
    queue = [root_pkg]
    while queue:
        pkg = queue.pop()
        if pkg in seen:
            continue
        seen.add(pkg)
        pkg_dir = root / pkg
        if not pkg_dir.is_dir():
            continue
        for odin_file in pkg_dir.glob("*.odin"):
            text = _stripped_text(odin_file)
            for m in IMPORT_RE.finditer(text):
                if m.group(1).startswith("stury:"):
                    queue.append(_stury_pkg_path(m.group(1)[len("stury:"):], root))
            for m in LOAD_RE.finditer(text):
                try:
                    loaded.add((odin_file.parent / m.group(1)).resolve().relative_to(root.resolve()).as_posix())
                except ValueError:
                    pass
    return seen, loaded


def affected_by(root_pkg: str, changed: tuple[str, ...], *, root: Path = REPO_ROOT) -> bool:
    """Reports whether a changed file lies in a package of `root_pkg`'s import closure or under a path it `#load`s."""
    pkgs, loaded = _closure_paths(root_pkg, root)
    for rel in changed:
        if rel.rpartition("/")[0] in pkgs or any(rel == p or rel.startswith(p + "/") for p in loaded):
            return True
    return False


def changed_files(ref: str, *, root: Path = REPO_ROOT) -> tuple[str, ...]:
    """Lists files that differ between `ref` and the working tree, plus untracked ones."""
    out: list[str] = []
    for cmd in (["diff", "--name-only", ref], ["ls-files", "--others", "--exclude-standard"]):
        r = subprocess.run(["git", *cmd], cwd=root, capture_output=True, text=True, encoding="utf-8", errors="replace")
        if r.returncode != 0:
            raise SystemExit(f"git {' '.join(cmd)} failed: {r.stderr.strip()}")
        out.extend(line for line in r.stdout.splitlines() if line)
    return tuple(sorted(set(out)))


def select_for_sanitizer(
    test_pkgs: tuple[str, ...], *, threads: bool, changed: tuple[str, ...] | None, root: Path = REPO_ROOT
) -> tuple[str, ...]:
    """Keeps the test packages that use threads (when `threads`) or are affected by `changed` (when given).

    A change under `test/runner/` affects every package, since it changes how all of them are built.
    """
    everything = changed is not None and any(c.startswith("test/runner/") for c in changed)
    keep: list[str] = []
    for pkg in test_pkgs:
        if (threads and needs_threads(pkg, root=root)) or everything:
            keep.append(pkg)
        elif changed is not None and affected_by(pkg, changed, root=root):
            keep.append(pkg)
    return tuple(keep)


def _rel_load_key(loaded: Path, root: Path) -> str:
    try:
        return f"load:{loaded.relative_to(root).as_posix()}"
    except ValueError:
        return f"load:{loaded}"


@dataclasses.dataclass(frozen=True)
class _Source:
    """What a key needs of one `.odin` file, read once per run."""

    digest: bytes
    deps: tuple[str, ...]
    loads: tuple[Path, ...]


@functools.lru_cache(maxsize=None)
def _source(path: Path) -> _Source:
    stripped = stripped_text(path)
    deps: list[str] = []
    for m in IMPORT_RE.finditer(stripped):
        imp = m.group(1)
        if imp.startswith("stury:"):
            deps.append(imp[len("stury:"):])
        elif imp.startswith("bench:"):
            deps.append("bench/" + imp[len("bench:"):])
        elif imp.startswith("fuzz:"):
            deps.append("test/fuzz/" + imp[len("fuzz:"):])
    loads = tuple((path.parent / m.group(1)).resolve() for m in LOAD_RE.finditer(stripped))
    return _Source(hashlib.sha256(stripped.encode("utf-8")).digest(), tuple(deps), loads)


@functools.lru_cache(maxsize=None)
def _admitted(path: Path, arch: str, os_name: str | None) -> bool:
    return builds_for(_read_text(path), arch, os_name)


@functools.lru_cache(maxsize=None)
def _loaded_digests(loaded: Path, root: Path) -> tuple[tuple[str, bytes], ...]:
    if loaded.is_file():
        files = [loaded]
    elif loaded.is_dir():
        files = sorted(f for f in loaded.rglob("*") if f.is_file())
    else:
        return ()
    return tuple((_rel_load_key(f, root), hashlib.sha256(_read_bytes(f)).digest()) for f in files)


@functools.lru_cache(maxsize=None)
def _closure_digests(
    roots: tuple[str, ...], arches: frozenset[str], oses: tuple[str | None, ...], all_files: bool, root: Path
) -> tuple[tuple[str, bytes], ...]:
    """Digests of the files `roots` reach through `stury:`/`bench:` imports and `#load`, sorted by key.

    Shared by every job over the same packages and target, whatever else its key mixes in.
    """
    seen_pkgs: set[str] = set()
    queue = list(roots)
    files: dict[str, bytes] = {}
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
            if not all_files and not any(_admitted(odin_file, a, o) for a in arches for o in oses):
                continue
            src = _source(odin_file)
            files[odin_file.relative_to(root).as_posix()] = src.digest
            for d in src.deps:
                resolved = d if d.startswith(("bench/", "test/")) else _stury_pkg_path(d, root)
                if resolved not in seen_pkgs:
                    queue.append(resolved)
            for loaded in src.loads:
                files.update(_loaded_digests(loaded, root))
    return tuple(sorted(files.items()))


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
    closure = _closure_digests(roots, frozenset(arches), oses if oses else (None,), all_files, root)
    h = hashlib.sha256()
    h.update(extra.encode("utf-8"))
    h.update(b"\0")
    for key, digest in closure:
        h.update(key.encode("utf-8"))
        h.update(b"\0")
        h.update(digest)
    return h.hexdigest()


STAMP_KEY_CHARS = 16
STAMP_MAX_AGE_DAYS = 30
STAMP_NAME_RE = re.compile(rf"\.[0-9a-f]{{{STAMP_KEY_CHARS}}}\.stamp$")
STAMP_KEEP_PER_JOB = 8


class StampStore:
    """Pass stamps and job duration history in `<git-common-dir>/stury-stamps`.

    A stamp is the empty file `<job>.<key>.stamp`: worktrees at different sources hold different stamps of one job
    side by side, and one at the same sources shares them.
    """

    def __init__(self, root: Path = REPO_ROOT) -> None:
        self.dir = self._resolve_dir(root)
        self.dir.mkdir(parents=True, exist_ok=True)
        self.timings_path = self.dir / "seconds.json"
        self.timings: dict[str, float] = self._load_timings()
        self.costs: dict[str, float] = committed_costs()
        self._present: set[str] = {n for n in os.listdir(self.dir) if n.endswith(".stamp")}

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

    def _stamp_name(self, name: str, key: str) -> str:
        safe = re.sub(r"[^A-Za-z0-9_.-]+", "_", name)
        return f"{safe}.{key[:STAMP_KEY_CHARS]}.stamp"

    def is_fresh(self, name: str, key: str) -> bool:
        return self._stamp_name(name, key) in self._present

    def mark_passed(self, name: str, key: str, seconds: float) -> None:
        stamp = self._stamp_name(name, key)
        try:
            (self.dir / stamp).touch()
            self._present.add(stamp)
        except OSError:
            pass
        self.timings[name] = round(seconds, 3)

    def prune(self) -> None:
        """Removes stamps that last passed over `STAMP_MAX_AGE_DAYS` ago, those past `STAMP_KEEP_PER_JOB` per job, and the keyless stamps of the old layout."""
        newest_first: list[tuple[float, str]] = []
        for stamp in list(self._present):
            try:
                newest_first.append((os.stat(self.dir / stamp).st_mtime, stamp))
            except OSError:
                self._present.discard(stamp)
        newest_first.sort(reverse=True)
        cutoff = time.time() - STAMP_MAX_AGE_DAYS * 86400
        kept: dict[str, int] = {}
        for mtime, stamp in newest_first:
            keyed = STAMP_NAME_RE.search(stamp)
            job = stamp[: keyed.start()] if keyed else stamp
            kept[job] = kept.get(job, 0) + 1
            if not keyed or mtime < cutoff or kept[job] > STAMP_KEEP_PER_JOB:
                (self.dir / stamp).unlink(missing_ok=True)
                self._present.discard(stamp)

    def has_timing(self, name: str) -> bool:
        return name in self.timings

    def expected_seconds(self, name: str) -> float:
        if name in self.timings:
            return self.timings[name]
        return estimated_seconds(name, self.costs)

    def clear(self) -> None:
        for p in self.dir.glob("*.stamp"):
            p.unlink(missing_ok=True)
        self._present.clear()
