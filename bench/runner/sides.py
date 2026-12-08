"""The sides of an A/B run: what each one builds (tree and probe source) and what it depends on."""

from __future__ import annotations

import dataclasses
import shlex
from pathlib import Path

from .build import probe_sources, resolve_probe
from .closure import TreeFiles, closure, probe_imports
from .trees import MAIN_CHECKOUT, SourceTree, materialize_tree, subject_of

V1_TREE = MAIN_CHECKOUT / "lab" / "v1"
V1_PROBES = MAIN_CHECKOUT / "lab" / "v1-probes"


@dataclasses.dataclass
class Side:
    label: str
    tree: SourceTree | None  # None for another program
    probe_path: Path | None
    is_file: bool = False
    subject: str = ""  # the commit's subject, for a revision
    deps: str | None = None  # digest of every library file the probe reaches, None for a plain directory
    missing: list[str] = dataclasses.field(default_factory=list)  # what the side lacks to build the probe
    cmd: tuple[str, ...] | None = None  # another program that prints BENCH lines

    @property
    def probe_digest(self) -> str:
        if self.probe_path is None:
            return ""
        return "".join(f.name + f.read_text(encoding="utf-8", errors="replace") for f in probe_sources(self.probe_path, self.is_file))


def _probe_in(root: Path, name: str) -> tuple[Path, bool] | None:
    for cand, is_file in ((root / name, False), (root / f"{name}.odin", True)):
        if (cand.is_dir() and any(cand.glob("*.odin"))) or (is_file and cand.is_file()):
            return cand, is_file
    return None


def make_side(spec: str, probe_name: str, probe_src: str, role: str) -> Side:
    """Resolves one side from its spec (a rev, `worktree`, a directory, `v1`, `cmd:PROGRAM ARGS`).

    `probe_src` is `current` (the checkout's probe), `each` (the probe at the side's own tree) or
    `a=PATH,b=PATH`; `role` (`a` or `b`) picks the path for this side.
    """
    if spec.startswith("cmd:"):
        argv = tuple(shlex.split(spec[4:]))
        if not argv:
            raise SystemExit("cmd: wants a program")
        return Side(label=f"cmd:{Path(argv[0]).name}", tree=None, probe_path=None, cmd=argv)

    current_path, current_is_file = resolve_probe(probe_name)
    name = current_path.stem if current_is_file else current_path.name
    if spec == "v1":
        if not V1_TREE.is_dir():
            raise SystemExit(f"--a/--b v1 wants the v1 tree at {V1_TREE}")
        tree = materialize_tree(str(V1_TREE))
        found = _probe_in(V1_PROBES, name)
        side = Side(label="v1", tree=tree, probe_path=found[0] if found else None, is_file=found[1] if found else False)
        if not found:
            side.missing.append(f"a v1 port of the probe at {V1_PROBES / name}")
        return side

    tree = materialize_tree(spec)
    side = Side(label=tree.label, tree=tree, probe_path=current_path, is_file=current_is_file,
                subject=subject_of(tree.rev) if tree.rev else "")
    if probe_src == "each" and not tree.is_worktree:
        found = _probe_in(tree.path / "bench" / "probes", name)
        if not found:
            side.missing.append(f"bench/probes/{name}")
            return side
        side.probe_path, side.is_file = found
    elif probe_src not in ("current", "each"):
        paths = dict(part.split("=", 1) for part in probe_src.split(",") if "=" in part)
        if role in paths:
            side.probe_path, side.is_file = resolve_probe(paths[role])
    if tree.rev or tree.is_worktree:
        files = TreeFiles(tree)
        packages, side.deps = closure(files, probe_imports(side.probe_path, side.is_file))
        side.missing.extend(
            p for p in packages
            if not any(f.startswith((f"src/{p}/", f"{p}/")) for f in files.ids())
        )
    return side


def same_inputs(a: Side, b: Side) -> bool:
    """Reports whether two sides compile the same probe source against the same library files."""
    return a.deps is not None and a.deps == b.deps and a.probe_digest == b.probe_digest
