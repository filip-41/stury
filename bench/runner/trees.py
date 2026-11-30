"""Materializes git revisions (or the live working tree) for A/B builds."""

from __future__ import annotations

import dataclasses
import os
import re
import secrets
import shutil
import subprocess
import tarfile
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent.parent
BENCH_ROOT = REPO_ROOT / "bench"


def _main_checkout() -> Path:
    """The checkout that owns `.git`, so every worktree shares one cache of trees and binaries."""
    r = subprocess.run(["git", "rev-parse", "--git-common-dir"], cwd=REPO_ROOT, capture_output=True, text=True)
    if r.returncode != 0:
        return REPO_ROOT
    return (REPO_ROOT / r.stdout.strip()).resolve().parent


MAIN_CHECKOUT = _main_checkout()
BUILD_ROOT = MAIN_CHECKOUT / "build" / "bench"
TREES_DIR = BUILD_ROOT / "trees"
# What a probe build reads from a revision: the library, the probes and the mock formats probes share with tests.
TREE_PATHS = ("lib", "bench", "test/mock")
LOAD_RE = re.compile(r'#load\(\s*"([^"]+)"')


def fill_loads(root: Path) -> list[str]:
    """Copies the files `lib/` `#load`s that `root` lacks from the main checkout, where they exist untracked.

    Generated tables with no generator (the IDNA tables) are not in git, so a revision or a fresh worktree builds
    with the main checkout's copy. Returns the paths copied.
    """
    copied: list[str] = []
    lib = root / "lib"
    if not lib.is_dir() or root == MAIN_CHECKOUT:
        return copied
    for src in lib.rglob("*.odin"):
        for rel in LOAD_RE.findall(src.read_text(encoding="utf-8", errors="replace")):
            want = (src.parent / rel).resolve()
            if want.exists() or not want.is_relative_to(root.resolve()):
                continue
            have = MAIN_CHECKOUT / want.relative_to(root.resolve())
            if have.is_file():
                want.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(have, want)
                copied.append(str(want.relative_to(root.resolve())))
    return copied


def prepare_worktree() -> list[str]:
    """Gives a worktree what its builds and probes read from the main checkout: the fixtures and untracked tables."""
    done: list[str] = []
    fixtures = BENCH_ROOT / "fixtures"
    main_fixtures = MAIN_CHECKOUT / "bench" / "fixtures"
    if REPO_ROOT != MAIN_CHECKOUT and not fixtures.exists() and main_fixtures.is_dir():
        fixtures.symlink_to(main_fixtures)
        done.append(f"linked bench/fixtures to {main_fixtures}")
    done.extend(f"copied {p} from the main checkout" for p in fill_loads(REPO_ROOT))
    return done


@dataclasses.dataclass(frozen=True)
class SourceTree:
    spec: str
    label: str
    path: Path
    is_worktree: bool
    rev: str | None = None  # full commit sha when the tree is a revision


def rev_of(spec: str) -> str:
    r = subprocess.run(
        ["git", "rev-parse", "--verify", f"{spec}^{{commit}}"], cwd=REPO_ROOT, capture_output=True, text=True,
    )
    if r.returncode != 0:
        raise SystemExit(f"unknown git revision {spec!r}: {r.stderr.strip()}")
    return r.stdout.strip()


def revs_in_range(spec: str) -> list[str]:
    """Expands `BASE..HEAD` to `[BASE, first, ..., HEAD]` along the first-parent line."""
    base, _, head = spec.partition("..")
    if not base or not head:
        raise SystemExit(f"--range wants BASE..HEAD, got {spec!r}")
    r = subprocess.run(
        ["git", "rev-list", "--reverse", "--first-parent", f"{rev_of(base)}..{rev_of(head)}"],
        cwd=REPO_ROOT, capture_output=True, text=True, check=True,
    )
    return [rev_of(base), *r.stdout.split()]


def subject_of(rev: str) -> str:
    r = subprocess.run(["git", "log", "-1", "--format=%s", rev], cwd=REPO_ROOT, capture_output=True, text=True)
    return r.stdout.strip()


def materialize_tree(spec: str) -> SourceTree:
    """Resolves `spec` to the live repo (`worktree` / `wt` / `.`), a local directory path, or a cached `git archive` extract."""
    if spec in ("worktree", "wt", ".", "dirty"):
        r = subprocess.run(["git", "rev-parse", "--short", "HEAD"], cwd=REPO_ROOT, capture_output=True, text=True)
        short = r.stdout.strip() if r.returncode == 0 else "wt"
        st = subprocess.run(["git", "status", "--porcelain"], cwd=REPO_ROOT, capture_output=True, text=True)
        dirty = "+" if st.returncode == 0 and st.stdout.strip() else ""
        return SourceTree(spec=spec, label=f"worktree({short}{dirty})", path=REPO_ROOT, is_worktree=True)

    cand = Path(spec)
    if cand.is_dir():
        resolved = cand.resolve()
        return SourceTree(spec=spec, label=resolved.name, path=resolved, is_worktree=False)

    full_sha = rev_of(spec)
    dest = TREES_DIR / full_sha
    marker = dest / ".extracted"
    if not marker.is_file():
        TREES_DIR.mkdir(parents=True, exist_ok=True)
        tmp_dir = TREES_DIR / f".tmp-{full_sha}-{os.getpid()}-{secrets.token_hex(4)}"
        tmp_dir.mkdir(parents=True, exist_ok=True)
        tar_path = tmp_dir / "archive.tar"
        try:
            paths = [p for p in TREE_PATHS if _rev_has(full_sha, p)]
            subprocess.run(
                ["git", "archive", "--format=tar", f"--output={tar_path}", full_sha, *paths],
                cwd=REPO_ROOT,
                check=True,
                capture_output=True,
            )
            with tarfile.open(tar_path, "r") as tf:
                if hasattr(tarfile, "data_filter"):
                    tf.extractall(tmp_dir, filter="data")
                else:
                    tf.extractall(tmp_dir)
            tar_path.unlink(missing_ok=True)
            (tmp_dir / ".extracted").write_text(full_sha + "\n", encoding="utf-8")
            try:
                os.replace(tmp_dir, dest)
            except OSError:
                # Another concurrent process won the extraction race.
                shutil.rmtree(tmp_dir, ignore_errors=True)
                if not marker.is_file():
                    raise
        except BaseException:
            shutil.rmtree(tmp_dir, ignore_errors=True)
            raise

    fill_loads(dest)
    label = full_sha[:9] if full_sha.startswith(spec) else f"{spec}({full_sha[:9]})"
    return SourceTree(spec=spec, label=label, path=dest, is_worktree=False, rev=full_sha)


def _rev_has(rev: str, path: str) -> bool:
    r = subprocess.run(["git", "cat-file", "-e", f"{rev}:{path}"], cwd=REPO_ROOT, capture_output=True)
    return r.returncode == 0
