from __future__ import annotations

import dataclasses
import os
import platform
import re
import shutil
import subprocess
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from .trees import BENCH_ROOT, REPO_ROOT, SourceTree

VET_FLAGS: tuple[str, ...] = (
    "-vet-unused-variables",
    "-vet-shadowing",
    "-vet-using-stmt",
    "-vet-cast",
    "-vet-semicolon",
    "-vet-tabs",
    "-vet-unused-imports",
    "-strict-style",
    "-warnings-as-errors",
    "-terse-errors",
)

HOST_OS = platform.system().lower()
_MACHINE = platform.machine().lower()
HOST_ARCH = (
    "amd64" if _MACHINE in ("x86_64", "amd64")
    else "arm64" if _MACHINE in ("aarch64", "arm64")
    else "riscv64" if _MACHINE == "riscv64"
    else _MACHINE
)
EXE_SUFFIX = ".exe" if os.name == "nt" else ""
PKG_DECL_RE = re.compile(r"^\s*package\s+([A-Za-z_]\w*)", re.MULTILINE)


@dataclasses.dataclass(frozen=True)
class BuiltProbe:
    side: str
    tree: SourceTree
    binary: Path
    run_prefix: tuple[str, ...]


def find_odin(override: str | None = None) -> str:
    cand = override or os.environ.get("ODIN") or "odin"
    if resolved := shutil.which(cand):
        return resolved
    if Path(cand).is_file():
        return str(Path(cand).resolve())
    raise SystemExit(f"odin compiler not found: {cand!r} (set ODIN=/path/to/odin)")


def find_llvm_tool(name: str, env_var: str) -> str | None:
    if val := os.environ.get(env_var):
        return val
    if resolved := shutil.which(name):
        return resolved
    for prefix in (
        "/opt/homebrew/opt/llvm@22/bin",
        "/opt/homebrew/opt/llvm/bin",
        "/usr/local/opt/llvm@22/bin",
        "/usr/local/opt/llvm/bin",
        "/usr/lib/llvm-22/bin",
    ):
        cand = Path(prefix) / name
        if cand.is_file():
            return str(cand)
    return None


def resolve_probe(probe_arg: str) -> tuple[Path, bool]:
    """Resolves a probe name (`kernel_scan`), directory, or single `.odin` file. Returns `(path, is_file)`."""
    p = Path(probe_arg)
    if p.is_file():
        return p.resolve(), True
    if p.is_dir():
        return p.resolve(), False
    named = BENCH_ROOT / "probes" / probe_arg
    if named.is_dir():
        return named.resolve(), False
    if named.with_suffix(".odin").is_file():
        return named.with_suffix(".odin").resolve(), True
    raise SystemExit(f"probe not found: {probe_arg!r} (pass a .odin file, dir, or name under bench/probes/)")


def detect_probe_package(probe_path: Path, is_file: bool) -> str | None:
    """Reads the `package <name>` declaration from a probe so disassembly includes ad-hoc probe symbols."""
    files = [probe_path] if is_file else sorted(probe_path.glob("*.odin"))
    for f in files:
        try:
            if m := PKG_DECL_RE.search(f.read_text(encoding="utf-8", errors="replace")):
                return m.group(1)
        except OSError:
            pass
    return None


def build_probe(
    *,
    odin: str,
    probe_path: Path,
    is_file: bool,
    side: str,
    tree: SourceTree,
    out_dir: Path,
    target: str,
    tier: int | None,
    opt: str,
    extra_defines: tuple[str, ...],
) -> BuiltProbe:
    out_dir.mkdir(parents=True, exist_ok=True)
    bin_path = out_dir / f"probe_{side}{EXE_SUFFIX}"

    odin_target: str | None = None
    run_prefix: tuple[str, ...] = ()
    if target == "x86":
        if HOST_ARCH == "amd64":
            odin_target = None
        elif HOST_OS == "darwin":
            r = subprocess.run(["arch", "-x86_64", "/usr/bin/true"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            if r.returncode != 0:
                raise SystemExit("--target x86 on arm64 macOS requires Rosetta")
            odin_target = "darwin_amd64"
            run_prefix = ("arch", "-x86_64")
        else:
            raise SystemExit(f"--target x86 is unsupported on host {HOST_OS}/{HOST_ARCH}")

    cmd = [
        odin,
        "build",
        str(probe_path),
        f"-o:{opt}",
        "-debug",
        f"-collection:stury={tree.path}",
        f"-collection:bench={BENCH_ROOT}",
        f"-out:{bin_path}",
    ]
    if is_file:
        cmd.append("-file")
    if odin_target:
        cmd.append(f"-target:{odin_target}")
    if tier is not None:
        cmd.append(f"-define:TIER={tier}")
    for d in extra_defines:
        cmd.append(f"-define:{d}")

    r = subprocess.run(cmd, cwd=REPO_ROOT, capture_output=True, text=True)
    if r.returncode != 0:
        raise SystemExit(f"build failed for {side} ({tree.label}):\n{r.stdout}{r.stderr}")
    return BuiltProbe(side=side, tree=tree, binary=bin_path, run_prefix=run_prefix)


def build_pair(
    *,
    odin: str,
    probe_path: Path,
    is_file: bool,
    tree_a: SourceTree,
    tree_b: SourceTree,
    out_dir: Path,
    target: str,
    tier: int | None,
    opt: str,
    extra_defines: tuple[str, ...],
) -> tuple[BuiltProbe, BuiltProbe]:
    def _one(args: tuple[str, SourceTree]) -> BuiltProbe:
        s, tr = args
        return build_probe(
            odin=odin, probe_path=probe_path, is_file=is_file, side=s, tree=tr,
            out_dir=out_dir, target=target, tier=tier, opt=opt, extra_defines=extra_defines,
        )

    with ThreadPoolExecutor(max_workers=2) as pool:
        a, b = list(pool.map(_one, [("a", tree_a), ("b", tree_b)]))
    return a, b


def discover_committed_probes() -> list[tuple[str, Path, bool]]:
    """Returns `(label, path, is_file)` for every committed probe under `bench/probes/`."""
    probes_dir = BENCH_ROOT / "probes"
    if not probes_dir.is_dir():
        return []
    found: list[tuple[str, Path, bool]] = []
    for entry in sorted(probes_dir.iterdir()):
        if entry.name.startswith("."):
            continue
        if entry.is_dir() and any(entry.glob("*.odin")):
            found.append((f"bench/probes/{entry.name}", entry, False))
        elif entry.is_file() and entry.suffix == ".odin":
            found.append((f"bench/probes/{entry.name}", entry, True))
    return found


def check_committed_probes(
    odin: str,
    *,
    targets: tuple[str, ...] = (),
) -> list[tuple[str, bool, float, str]]:
    """Strict `odin check` for `bench/harness` and every committed probe under `bench/probes/`."""
    jobs: list[tuple[str, list[str]]] = []
    target_list: tuple[str | None, ...] = targets if targets else (None,)

    def _base_cmd(path: Path, *, is_file: bool, no_entry: bool, target: str | None) -> list[str]:
        cmd = [
            odin,
            "check",
            str(path),
            f"-collection:stury={REPO_ROOT}",
            f"-collection:bench={BENCH_ROOT}",
            *VET_FLAGS,
        ]
        if is_file:
            cmd.append("-file")
        if no_entry:
            cmd.append("-no-entry-point")
        if target:
            cmd.append(f"-target:{target}")
        return cmd

    harness_dir = BENCH_ROOT / "harness"
    for t in target_list:
        suffix = f"({t})" if t else ""
        if harness_dir.is_dir() and any(harness_dir.glob("*.odin")):
            jobs.append((f"check:bench/harness{suffix}", _base_cmd(harness_dir, is_file=False, no_entry=True, target=t)))
        for label, path, is_file in discover_committed_probes():
            jobs.append((f"check:{label}{suffix}", _base_cmd(path, is_file=is_file, no_entry=False, target=t)))

    def _run(job: tuple[str, list[str]]) -> tuple[str, bool, float, str]:
        name, cmd = job
        t0 = time.monotonic()
        r = subprocess.run(cmd, cwd=REPO_ROOT, capture_output=True, text=True)
        return name, r.returncode == 0, time.monotonic() - t0, (r.stdout + r.stderr).strip()

    workers = min(max(os.cpu_count() or 2, 1), max(len(jobs), 1))
    with ThreadPoolExecutor(max_workers=workers) as pool:
        return list(pool.map(_run, jobs))
