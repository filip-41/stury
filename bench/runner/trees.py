"""Materializes git revisions (or the live working tree) for A/B builds."""

from __future__ import annotations

import dataclasses
import os
import secrets
import shutil
import subprocess
import tarfile
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent.parent
BENCH_ROOT = REPO_ROOT / "bench"
BUILD_ROOT = REPO_ROOT / "build" / "bench"
TREES_DIR = BUILD_ROOT / "trees"


@dataclasses.dataclass(frozen=True)
class SourceTree:
    spec: str
    label: str
    path: Path
    is_worktree: bool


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

    r = subprocess.run(
        ["git", "rev-parse", "--verify", f"{spec}^{{commit}}"],
        cwd=REPO_ROOT,
        capture_output=True,
        text=True,
    )
    if r.returncode != 0:
        raise SystemExit(f"unknown git revision {spec!r}: {r.stderr.strip()}")
    full_sha = r.stdout.strip()
    short_sha = full_sha[:9]

    dest = TREES_DIR / full_sha
    marker = dest / ".extracted"
    if not marker.is_file():
        TREES_DIR.mkdir(parents=True, exist_ok=True)
        tmp_dir = TREES_DIR / f".tmp-{full_sha}-{os.getpid()}-{secrets.token_hex(4)}"
        tmp_dir.mkdir(parents=True, exist_ok=True)
        tar_path = tmp_dir / "archive.tar"
        try:
            subprocess.run(
                ["git", "archive", "--format=tar", f"--output={tar_path}", full_sha],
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

    label = short_sha if full_sha.startswith(spec) else f"{spec}({short_sha})"
    return SourceTree(spec=spec, label=label, path=dest, is_worktree=False)
