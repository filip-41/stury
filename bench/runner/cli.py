from __future__ import annotations

import argparse
import datetime
import os
import statistics
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from . import fixtures as fixtures_mod
from .asm import code_fingerprint, compare_disassembly
from .build import (
    BuiltProbe, build_key, build_probe, check_committed_probes, detect_probe_package, discover_committed_probes,
    find_odin, is_rosetta, resolve_probe,
)
from .measure import run_ab_wall, summarize
from .profile import profile_probe
from .report import RunResult, Step, parity_failures, slower_cases, write_run, write_summary
from .sides import Side, make_side, same_inputs
from .trees import BUILD_ROOT, prepare_worktree, revs_in_range


def _probe_names(args: argparse.Namespace) -> list[str]:
    if args.all or args.affected:
        names = [path.name if not is_file else path.stem for _, path, is_file in discover_committed_probes()]
        return names + [p for p in args.probes if p not in names] if args.probes else names
    if not args.probes:
        raise SystemExit("name a probe, or pass --all or --affected")
    return list(args.probes)


def _side_specs(args: argparse.Namespace) -> list[str]:
    if args.range:
        if args.a_rev or args.b_rev:
            raise SystemExit("--range replaces --a and --b")
        return revs_in_range(args.range)
    return [args.a_rev or "HEAD", args.b_rev or "worktree"]


def _build_side(args: argparse.Namespace, odin: str, side: Side, index: int, target: str, scratch: Path) -> BuiltProbe:
    if side.cmd:
        return BuiltProbe(side=f"s{index}", tree=None, binary=Path(side.cmd[0]), run_prefix=(), extra_args=side.cmd[1:])
    assert side.tree is not None and side.probe_path is not None
    defines = tuple(args.define or ())
    key = build_key(
        odin=odin, probe_path=side.probe_path, is_file=side.is_file, deps_digest=side.deps, target=target,
        tier=args.tier, opt=args.opt, extra_defines=defines,
    )
    return build_probe(
        odin=odin, probe_path=side.probe_path, is_file=side.is_file, side=f"s{index}", tree=side.tree,
        target=target, tier=args.tier, opt=args.opt, extra_defines=defines, key=key, scratch_dir=scratch,
    )


def _run_one(
    args: argparse.Namespace, odin_a: str, odin_b: str, probe_name: str, target: str, specs: list[str], out_dir: Path,
) -> RunResult:
    probe_path, is_file = resolve_probe(probe_name)
    probe_slug = probe_path.stem if is_file else probe_path.name
    probe_pkg = detect_probe_package(probe_path, is_file)
    counts_native = not is_rosetta(target)
    run = RunResult(
        probe=probe_slug, target=target if counts_native else "x86-rosetta", tier=args.tier, rounds=args.rounds,
        counts_native=counts_native, peer=False, overall=None, steps=[], notes=[], out_dir=out_dir,
    )
    roles = ["a"] + ["b"] * (len(specs) - 1)
    sides = [make_side(spec, probe_name, args.probe_src, role) for spec, role in zip(specs, roles)]
    ranged = bool(args.range)
    skip_missing = ranged or args.affected
    for s in sides:
        if s.missing and not skip_missing:
            raise SystemExit(f"{s.label} lacks {', '.join(s.missing)}, which the {probe_slug} probe needs")
        if s.missing:
            run.notes.append(f"`{s.label}` skipped: it lacks {', '.join(s.missing)}")
    sides = [s for s in sides if not s.missing]
    if len(sides) < 2:
        run.notes.append("not run: fewer than two sides can build the probe")
        return run
    run.peer = any(s.cmd for s in sides)
    if run.peer:
        run.notes.append("another program is a side: ratios only, no verdicts")
    if not ranged and len(sides) == 2 and sides[0].probe_digest != sides[1].probe_digest and not run.peer:
        run.notes.append(f"probe sources differ: A builds {sides[0].probe_path}, B builds {sides[1].probe_path}")
    if odin_a != odin_b and not run.peer:
        run.notes.append(f"compilers differ: A uses `{odin_a}`, B uses `{odin_b}`")

    # A range, and the probes --affected picks, skip a side that compiles the same inputs as the one before it.
    if (ranged or args.affected) and odin_a == odin_b:
        kept = [sides[0]]
        for s in sides[1:]:
            if same_inputs(kept[-1], s):
                run.notes.append(f"`{s.label}` skipped: no change to what the probe imports")
            else:
                kept.append(s)
        sides = kept
    if len(sides) < 2:
        run.notes.append("not run: no side changes what the probe imports")
        return run

    builds = pool_map(
        lambda iv: _build_side(args, odin_a if iv[0] == 0 else odin_b, iv[1], iv[0], target, out_dir),
        list(enumerate(sides)),
    )

    if ranged or args.affected:
        prints = pool_map(lambda b: code_fingerprint(b.binary, probe_pkg=probe_pkg) if b.tree else None, builds)
        kept_i = [0]
        for i in range(1, len(builds)):
            if prints[i] is not None and prints[i] == prints[kept_i[-1]]:
                run.notes.append(f"`{sides[i].label}` skipped: same code and constants as `{sides[kept_i[-1]].label}`")
            else:
                kept_i.append(i)
        sides = [sides[i] for i in kept_i]
        builds = [builds[i] for i in kept_i]
        if len(sides) < 2:
            run.notes.append("not run: every side has the same code")
            return run

    probe_args = list(args.probe_args or ())
    runs, iters_map = run_ab_wall(
        builds, probe_args, rounds=args.rounds, only=args.only, min_ms=args.min_ms, control=args.control,
    )

    def step(i: int, j: int) -> Step:
        summaries, only_a, only_b = summarize(runs[i], runs[j], iters_map, control=args.control)
        return Step(label_a=sides[i].label, label_b=sides[j].label, summaries=summaries, only_a=only_a,
                    only_b=only_b, subject=sides[j].subject)

    run.overall = step(0, len(sides) - 1)
    if len(sides) > 2:
        run.steps = [step(i - 1, i) for i in range(1, len(sides))]

    first, last = builds[0], builds[-1]
    want_asm = args.asm or bool(args.sym)
    if not want_asm:
        run.asm_note = "asm skipped (pass --asm or --sym to enable)"
    elif run.peer:
        run.asm_note = "asm skipped: a side is another program"
    else:
        run.asm_deltas, run.diff_path, note = compare_disassembly(
            first.binary, last.binary, out_dir, sym_regex=args.sym, probe_pkg=probe_pkg,
        )
        run.asm_note = f"note: {note}" if note else None

    if args.profile:
        _profile(args, run, first, last, probe_args)
    return run


def pool_map(fn, items):
    with ThreadPoolExecutor(max_workers=min(len(items), os.cpu_count() or 2) or 1) as pool:
        return list(pool.map(fn, items))


def _profile(args: argparse.Namespace, run: RunResult, first: BuiltProbe, last: BuiltProbe, probe_args: list[str]) -> None:
    summaries = run.overall.summaries if run.overall else []
    notes: list[str] = []
    if len(summaries) > 1 and not args.only:
        notes.append(f"multi-case probe ({len(summaries)} cases): use --only <case> for single-case hotspots")
    # Scale calibrated per-case iters so total profile duration ~= 1.3 * profile_seconds evenly across cases.
    profile_iters: dict[str, int] | None = None
    if summaries:
        target_ns_each = (args.profile_seconds * 1.3 * 1e9) / len(summaries)
        profile_iters = {
            s.name: max(int(target_ns_each / max(statistics.median(s.ns_a), 1.0)), 1) for s in summaries
        }
    run.prof_a, note_a = profile_probe(
        first, probe_args, run.out_dir / "profile_a.txt", only=args.only, seconds=args.profile_seconds,
        profiler=args.profiler, case_count=len(summaries), profile_iters=profile_iters,
    )
    run.prof_b, note_b = profile_probe(
        last, probe_args, run.out_dir / "profile_b.txt", only=args.only, seconds=args.profile_seconds,
        profiler=args.profiler, case_count=len(summaries), profile_iters=profile_iters,
    )
    notes.extend(n for n in (note_a, note_b) if n)
    run.prof_note = "; ".join(notes) or None


def run_ab(args: argparse.Namespace) -> int:
    for flag, val in (
        ("--rounds", args.rounds),
        ("--min-ms", args.min_ms),
        ("--profile-seconds", args.profile_seconds),
    ):
        if val < 1:
            raise SystemExit(f"{flag} must be >= 1 (got {val})")

    if args.range and (args.odin_a or args.odin_b):
        raise SystemExit("--odin-a/--odin-b cannot be combined with --range")
    odin_a = find_odin(args.odin_a or args.odin)
    odin_b = find_odin(args.odin_b or args.odin)
    for line in prepare_worktree():
        print(f"setup: {line}", file=sys.stderr)
    probes = _probe_names(args)
    targets = [t.strip() for t in args.target.split(",") if t.strip()]
    for t in targets:
        if t not in ("host", "x86"):
            raise SystemExit(f"--target takes host and x86, got {t!r}")
    specs = _side_specs(args)

    stamp = datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
    out_root = Path(args.out).resolve() if args.out else BUILD_ROOT / "runs" / f"{stamp}-{os.getpid()}"
    out_root.mkdir(parents=True, exist_ok=True)
    single = len(probes) == 1 and len(targets) == 1

    results: list[RunResult] = []
    for probe in probes:
        for target in targets:
            run_dir = out_root if single else out_root / f"{probe}-{target}"
            run = _run_one(args, odin_a, odin_b, probe, target, specs, run_dir)
            text = write_run(run)
            if single or not run.overall:
                print(text)
            results.append(run)

    if not single:
        print(write_summary(results, out_root))
        print(f"\nreports: {out_root}")

    bad = [(r, s) for r in results for s in parity_failures(r)]
    if bad:
        names = ", ".join(f"{r.probe}/{r.target}:{s.name} ({s.parity})" for r, s in bad)
        print(f"ERROR: parity failure: {names} (texts in each run's parity.diff)", file=sys.stderr)
        return 2
    slower = [f"{r.probe}/{r.target}:{n}" for r in results for n in slower_cases(r)]
    if slower:
        print(f"slower: {', '.join(slower)}", file=sys.stderr)
        return 3
    return 0


def run_check(args: argparse.Namespace) -> int:
    odin = find_odin(args.odin)
    results = check_committed_probes(odin, targets=tuple(args.target or ()))
    if not results:
        print("no committed probes found under bench/probes/")
        return 0
    failed = 0
    for name, ok, dt, output in results:
        tag = "ok  " if ok else "FAIL"
        print(f"  {tag}  {name:46} {dt:5.2f}s")
        if not ok:
            failed += 1
            if output:
                print(output, file=sys.stderr)
    if failed:
        print(f"FAILED: {failed} of {len(results)} probe checks failed", file=sys.stderr)
        return 1
    print(f"ok: {len(results)} probe checks passed")
    return 0


def run_fixtures(args: argparse.Namespace) -> int:
    return fixtures_mod.materialize(
        list(args.names or ()),
        out_dir=Path(args.out) if args.out else None,
        group=args.group,
        check=args.check,
        force=args.force,
        generated_only=args.generated_only,
        downloads_only=args.downloads_only,
        with_check_ir=args.check_ir,
        odin=args.odin,
    )


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(prog="stury-bench", description="A/B benchmark & profiling runner for stury.")
    sub = ap.add_subparsers(dest="cmd", required=True)

    p_chk = sub.add_parser("check", help="Strict `odin check` on bench/harness and all committed bench/probes/*")
    p_chk.add_argument("--odin", help="Path to odin compiler (default: $ODIN or odin on PATH)")
    p_chk.add_argument("--target", action="append", help="Odin -target:<t> to check (repeatable; default: host)")

    p_fx = sub.add_parser("fixtures", help="Generate and fetch pinned benchmark fixtures into bench/fixtures/")
    p_fx.add_argument("names", nargs="*", help="Optional generated fixture names from bench/fixtures.toml (default: all)")
    p_fx.add_argument("--out", help="Destination directory (default: bench/fixtures)")
    p_fx.add_argument("--group", choices=("corpus", "schemas", "natural"), help="Download only this fixture group")
    p_fx.add_argument("--generated-only", action="store_true", help="Skip downloads; generate offline fixtures only")
    p_fx.add_argument("--downloads-only", action="store_true", help="Only fetch pinned remote fixtures")
    p_fx.add_argument("--check", action="store_true", help="Verify generated fixture bytes match pinned SHA-256 hashes")
    p_fx.add_argument("--force", action="store_true", help="Regenerate even when existing files match pinned SHA-256")
    p_fx.add_argument("--check-ir", action="store_true", help="Also compile check-ir/*.ir.json for bench/probes/check")
    p_fx.add_argument("--odin", help="Path to odin compiler for --check-ir (default: $ODIN or odin on PATH)")

    p_ab = sub.add_parser("ab", help="A/B probes across two revisions, or every commit of a range")
    p_ab.add_argument("probes", nargs="*", help="Probe names under bench/probes/, directories, or .odin files")
    p_ab.add_argument("--all", action="store_true", help="Every probe under bench/probes/")
    p_ab.add_argument("--affected", action="store_true",
                      help="The probes whose imported library files differ between the sides, skipping same code")
    p_ab.add_argument("--a", dest="a_rev",
                      help="Baseline: git rev, 'worktree', a directory, 'v1' or 'cmd:PROGRAM ARGS' (default: HEAD)")
    p_ab.add_argument("--b", dest="b_rev", help="Candidate, as --a (default: worktree)")
    p_ab.add_argument("--range", help="BASE..HEAD: every commit, each case's move attributed to the commit that made it")
    p_ab.add_argument("--probe-src", default="current",
                      help="`current` (default: the checkout's probe for every side), `each` (each side's own), "
                           "or `a=PATH,b=PATH`")
    p_ab.add_argument("--odin", help="Path to odin compiler (default: $ODIN or odin on PATH)")
    p_ab.add_argument("--odin-a", help="Override odin compiler for side A (default: --odin)")
    p_ab.add_argument("--odin-b", help="Override odin compiler for side B (default: --odin)")
    p_ab.add_argument("--rounds", type=int, default=7, help="Interleaved wall rounds (default: 7)")
    p_ab.add_argument("--min-ms", type=int, default=40, help="Target milliseconds per calibrated case (default: 40)")
    p_ab.add_argument("--only", help="Case names, comma-separated, each exact or a glob (`build_dups_*`)")
    p_ab.add_argument("--target", default="host", help="Comma-separated targets: host, x86 (default: host)")
    p_ab.add_argument("--tier", type=int, help="Force x86 -define:TIER=<n>")
    p_ab.add_argument("--opt", choices=("none", "minimal", "speed"), default="speed")
    p_ab.add_argument("--define", action="append", help="Extra Odin -define:KEY=VAL (repeatable)")
    p_ab.add_argument("--control", default="builtin",
                      help="`builtin` (default: each case over the harness's control loop), `none`, or a command")
    p_ab.add_argument("--asm", action="store_true", help="Enable disassembly comparison (slow on large binaries)")
    p_ab.add_argument("--sym", help="Regex selecting symbols for disassembly comparison (implies --asm)")
    p_ab.add_argument("--profile", action="store_true", help="Run separate hotspot profiling pass")
    p_ab.add_argument("--profiler", choices=("auto", "sample", "xctrace", "perf"), default="auto")
    p_ab.add_argument("--profile-seconds", type=int, default=2, help="Sampling duration per side (default: 2)")
    p_ab.add_argument("--out", help="Output directory for reports, asm and profiles")

    raw_argv = list(sys.argv[1:] if argv is None else argv)
    if "--" in raw_argv:
        cut = raw_argv.index("--")
        cli_argv, extra_probe_args = raw_argv[:cut], raw_argv[cut + 1 :]
    else:
        cli_argv, extra_probe_args = raw_argv, []

    args = ap.parse_args(cli_argv)
    args.probe_args = extra_probe_args
    try:
        if args.cmd == "check":
            return run_check(args)
        if args.cmd == "fixtures":
            return run_fixtures(args)
        if args.cmd == "ab":
            return run_ab(args)
    except KeyboardInterrupt:
        print("interrupted", file=sys.stderr)
        return 130
    except RuntimeError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1
    return 1


if __name__ == "__main__":
    sys.exit(main())
