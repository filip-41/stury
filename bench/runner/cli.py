from __future__ import annotations

import argparse
import datetime
import os
import statistics
import sys
from pathlib import Path

from .asm import SymDiff, compare_disassembly
from .build import HOST_ARCH, HOST_OS, build_pair, check_committed_probes, detect_probe_package, find_odin, resolve_probe
from .measure import CaseSummary, CounterSample, measure_counters_pair, run_ab_wall, verdict
from .profile import profile_probe
from .trees import BUILD_ROOT, materialize_tree


def _fmt_bytes(n: int) -> str:
    if n >= 1 << 20:
        return f"{n / (1 << 20):.2f} MiB"
    if n >= 1 << 10:
        return f"{n / (1 << 10):.1f} KiB"
    return f"{n} B"


def _fmt_ns(ns: float) -> str:
    if ns >= 1e6:
        return f"{ns / 1e6:.2f} ms"
    if ns >= 1e3:
        return f"{ns / 1e3:.2f} us"
    return f"{ns:.1f} ns"


def _pct(a: float, b: float) -> str:
    if a == 0:
        return "n/a"
    return f"{((b / a) - 1.0) * 100.0:+.2f}%"


def _render_report(
    *,
    probe_name: str,
    label_a: str,
    label_b: str,
    target: str,
    tier: int | None,
    rounds: int,
    summaries: list[CaseSummary],
    cnt_a: CounterSample,
    cnt_b: CounterSample,
    asm_deltas: list[SymDiff],
    asm_note: str | None,
    diff_path: Path | None,
    prof_a: dict[str, float] | None,
    prof_b: dict[str, float] | None,
    prof_note: str | None,
    out_dir: Path,
) -> str:
    lines: list[str] = []
    tier_s = f" (TIER={tier})" if tier is not None else ""
    lines.append(f"# A/B Report: {probe_name}")
    lines.append(f"- A: `{label_a}`")
    lines.append(f"- B: `{label_b}`")
    lines.append(f"- Target: `{target}`{tier_s} | Rounds: `{rounds}` | Artifacts: `{out_dir}`")
    if rounds < 3:
        lines.append("- note: fewer than 3 rounds — wall verdicts stay `noise` until >= 3 agreeing rounds")
    lines.append("")

    # 1. Execution times
    lines.append("## Execution Time (interleaved; positive B vs A = B faster)")
    lines.append(f"{'case':28} {'A med':>10} {'B med':>10} {'B vs A':>8} {'range':>17} {'verdict':>8} {'parity':>8}")
    lines.append("-" * 96)
    for s in summaries:
        med_a = statistics.median(s.ns_a)
        med_b = statistics.median(s.ns_b)
        med_delta, word = verdict(s.ratios)
        lo = (min(s.ratios) - 1.0) * 100.0
        hi = (max(s.ratios) - 1.0) * 100.0
        extra = ""
        if s.bytes_per_iter > 0 and s.unit == "B":
            gb_a = s.bytes_per_iter / max(med_a, 1e-9)
            gb_b = s.bytes_per_iter / max(med_b, 1e-9)
            if max(gb_a, gb_b) >= 0.1:
                extra = f"  ({gb_a:.2f} -> {gb_b:.2f} GB/s)"
            else:
                extra = f"  ({gb_a * 1e3:.2f} -> {gb_b * 1e3:.2f} MB/s)"
        elif s.bytes_per_iter > 0 and s.unit:
            rate_a = (s.bytes_per_iter / max(med_a, 1e-9)) * 1e3
            rate_b = (s.bytes_per_iter / max(med_b, 1e-9)) * 1e3
            extra = f"  ({rate_a:.2f} -> {rate_b:.2f} M {s.unit}/s)"
        lines.append(
            f"{s.name[:28]:28} {_fmt_ns(med_a):>10} {_fmt_ns(med_b):>10} "
            f"{med_delta * 100:+7.2f}% {lo:+7.1f}..{hi:+6.1f}% {word:>8} {s.parity:>8}{extra}"
        )
    lines.append("")

    # 2. Counters & RSS
    lines.append("## Instructions, Cycles, IPC & Peak RSS (positive Δ = B uses more)")
    if target == "x86" and HOST_OS == "darwin" and HOST_ARCH == "arm64":
        lines.append("note: under Rosetta, `/usr/bin/time -l` measures translated ARM64 + JIT instructions, not native x86")
    lines.append(f"{'metric':20} {'A':>16} {'B':>16} {'Δ':>10}")
    lines.append("-" * 66)
    lines.append(f"{'peak RSS':20} {_fmt_bytes(cnt_a.peak_rss_bytes):>16} {_fmt_bytes(cnt_b.peak_rss_bytes):>16} {_pct(cnt_a.peak_rss_bytes, cnt_b.peak_rss_bytes):>10}")
    if cnt_a.instructions is not None and cnt_b.instructions is not None:
        lines.append(f"{'instructions':20} {cnt_a.instructions:>16,} {cnt_b.instructions:>16,} {_pct(cnt_a.instructions, cnt_b.instructions):>10}")
    if cnt_a.cycles is not None and cnt_b.cycles is not None:
        lines.append(f"{'cycles':20} {cnt_a.cycles:>16,} {cnt_b.cycles:>16,} {_pct(cnt_a.cycles, cnt_b.cycles):>10}")
    if cnt_a.ipc is not None and cnt_b.ipc is not None:
        lines.append(f"{'IPC':20} {cnt_a.ipc:>16.3f} {cnt_b.ipc:>16.3f} {_pct(cnt_a.ipc, cnt_b.ipc):>10}")
    if cnt_a.branch_misses is not None and cnt_b.branch_misses is not None:
        lines.append(f"{'branch misses':20} {cnt_a.branch_misses:>16,} {cnt_b.branch_misses:>16,} {_pct(cnt_a.branch_misses, cnt_b.branch_misses):>10}")
    if cnt_a.cache_misses is not None and cnt_b.cache_misses is not None:
        lines.append(f"{'cache misses':20} {cnt_a.cache_misses:>16,} {cnt_b.cache_misses:>16,} {_pct(cnt_a.cache_misses, cnt_b.cache_misses):>10}")
    lines.append("")

    # 3. Disassembly delta
    lines.append("## Disassembly Instruction Delta")
    if asm_note:
        lines.append(f"note: {asm_note}")
    else:
        changed = [d for d in asm_deltas if d.delta != 0 or d.body_changed]
        if not changed:
            lines.append(f"0 instruction differences across {len(asm_deltas)} matched symbols.")
        else:
            lines.append(f"{'symbol':54} {'A':>7} {'B':>7} {'Δ':>7} {'%':>8}")
            lines.append("-" * 87)
            for d in changed[:20]:
                tag = " (modified)" if d.delta == 0 and d.body_changed else ""
                lines.append(f"{d.name[:54]:54} {d.insns_a:>7} {d.insns_b:>7} {d.delta:>+7} {d.pct:>+7.1f}%{tag}")
            if len(changed) > 20:
                lines.append(f"... ({len(changed) - 20} more changed symbols in {diff_path})")
        if diff_path:
            lines.append(f"disassembly saved: {out_dir / 'a.asm'}, {out_dir / 'b.asm'}, {diff_path}")
    lines.append("")

    # 4. Hotspot profile
    if prof_a is not None and prof_b is not None:
        lines.append("## Hotspot Time/Cycle Breakdown (separate profiling pass)")
        if prof_note:
            lines.append(f"note: {prof_note}")
        if prof_a or prof_b:
            all_syms = sorted(set(prof_a) | set(prof_b), key=lambda k: -max(prof_a.get(k, 0.0), prof_b.get(k, 0.0)))
            lines.append(f"{'function':54} {'A %':>8} {'B %':>8} {'Δ pp':>8}")
            lines.append("-" * 82)
            for sym in all_syms[:15]:
                pa, pb = prof_a.get(sym, 0.0), prof_b.get(sym, 0.0)
                lines.append(f"{sym[:54]:54} {pa:>7.1f}% {pb:>7.1f}% {pb - pa:>+7.1f}%")
        lines.append("")

    return "\n".join(lines)


def run_ab(args: argparse.Namespace) -> int:
    for flag, val in (
        ("--rounds", args.rounds),
        ("--min-ms", args.min_ms),
        ("--counter-runs", args.counter_runs),
        ("--profile-seconds", args.profile_seconds),
    ):
        if val < 1:
            raise SystemExit(f"{flag} must be >= 1 (got {val})")

    odin = find_odin(args.odin)
    probe_path, is_file = resolve_probe(args.probe)
    probe_pkg = detect_probe_package(probe_path, is_file)
    tree_a = materialize_tree(args.a)
    tree_b = materialize_tree(args.b)

    stamp = datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
    probe_slug = probe_path.stem if is_file else probe_path.name
    out_dir = Path(args.out).resolve() if args.out else (BUILD_ROOT / "runs" / f"{stamp}-{os.getpid()}-{probe_slug}")
    out_dir.mkdir(parents=True, exist_ok=True)

    probe_a, probe_b = build_pair(
        odin=odin,
        probe_path=probe_path,
        is_file=is_file,
        tree_a=tree_a,
        tree_b=tree_b,
        out_dir=out_dir,
        target=args.target,
        tier=args.tier,
        opt=args.opt,
        extra_defines=tuple(args.define or ()),
    )

    probe_args = list(args.probe_args or ())

    summaries, iters_map, is_structured = run_ab_wall(
        probe_a,
        probe_b,
        probe_args,
        rounds=args.rounds,
        only=args.only,
        min_ms=args.min_ms,
        control=args.control,
    )

    cnt_a, cnt_b = measure_counters_pair(
        probe_a,
        probe_b,
        probe_args,
        only=args.only,
        iters_map=iters_map if is_structured else None,
        repeats=args.counter_runs,
    )

    asm_deltas: list[SymDiff] = []
    diff_path: Path | None = None
    asm_note: str | None = None
    if not args.no_asm:
        asm_deltas, diff_path, asm_note = compare_disassembly(
            probe_a.binary, probe_b.binary, out_dir, sym_regex=args.sym, probe_pkg=probe_pkg,
        )

    prof_a: dict[str, float] | None = None
    prof_b: dict[str, float] | None = None
    prof_note: str | None = None
    if args.profile:
        notes: list[str] = []
        if len(summaries) > 1 and not args.only:
            notes.append(f"multi-case probe ({len(summaries)} cases): use --only <case> for single-case hotspots")
        # Scale calibrated per-case iters so total profile duration ~= 1.3 * profile_seconds evenly across cases.
        profile_iters: dict[str, int] | None = None
        if is_structured and summaries:
            target_ns_each = (args.profile_seconds * 1.3 * 1e9) / len(summaries)
            profile_iters = {
                s.name: max(int(target_ns_each / max(statistics.median(s.ns_a), 1.0)), 1)
                for s in summaries
            }
        prof_a, note_a = profile_probe(
            probe_a, probe_args, out_dir / "profile_a.txt",
            only=args.only, seconds=args.profile_seconds, profiler=args.profiler,
            case_count=len(summaries), profile_iters=profile_iters,
        )
        prof_b, note_b = profile_probe(
            probe_b, probe_args, out_dir / "profile_b.txt",
            only=args.only, seconds=args.profile_seconds, profiler=args.profiler,
            case_count=len(summaries), profile_iters=profile_iters,
        )
        notes.extend(n for n in (note_a, note_b) if n)
        prof_note = "; ".join(notes) or None

    report = _render_report(
        probe_name=probe_slug,
        label_a=tree_a.label,
        label_b=tree_b.label,
        target=args.target,
        tier=args.tier,
        rounds=args.rounds,
        summaries=summaries,
        cnt_a=cnt_a,
        cnt_b=cnt_b,
        asm_deltas=asm_deltas,
        asm_note=asm_note,
        diff_path=diff_path,
        prof_a=prof_a,
        prof_b=prof_b,
        prof_note=prof_note,
        out_dir=out_dir,
    )
    (out_dir / "summary.md").write_text(report + "\n", encoding="utf-8")
    print(report)

    bad_parity = [s for s in summaries if s.parity != "ok"]
    if bad_parity:
        names = ", ".join(f"{s.name} ({s.parity})" for s in bad_parity)
        print(f"ERROR: parity failure: {names}", file=sys.stderr)
        return 2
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


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(prog="stury-bench", description="A/B benchmark & profiling runner for stury.")
    sub = ap.add_subparsers(dest="cmd", required=True)

    p_chk = sub.add_parser("check", help="Strict `odin check` on bench/harness and all committed bench/probes/*")
    p_chk.add_argument("--odin", help="Path to odin compiler (default: $ODIN or odin on PATH)")
    p_chk.add_argument("--target", action="append", help="Odin -target:<t> to check (repeatable; default: host)")

    p_ab = sub.add_parser("ab", help="A/B an Odin probe across two git commits or HEAD vs worktree")
    p_ab.add_argument("probe", help="Probe name under bench/probes/, directory, or ad-hoc .odin file")
    p_ab.add_argument("--a", default="HEAD", help="Baseline git rev or 'worktree' (default: HEAD)")
    p_ab.add_argument("--b", default="worktree", help="Candidate git rev or 'worktree' (default: worktree)")
    p_ab.add_argument("--odin", help="Path to odin compiler (default: $ODIN or odin on PATH)")
    p_ab.add_argument("--rounds", type=int, default=7, help="Interleaved A/B wall rounds (default: 7)")
    p_ab.add_argument("--min-ms", type=int, default=40, help="Target milliseconds per calibrated case (default: 40)")
    p_ab.add_argument("--counter-runs", type=int, default=3, help="Runs per side for insns/cycles/RSS (default: 3)")
    p_ab.add_argument("--only", help="Substring filter for harness case names")
    p_ab.add_argument("--target", choices=("host", "x86"), default="host", help="Compile/run target")
    p_ab.add_argument("--tier", type=int, help="Force x86 -define:TIER=<n>")
    p_ab.add_argument("--opt", choices=("none", "minimal", "speed"), default="speed")
    p_ab.add_argument("--define", action="append", help="Extra Odin -define:KEY=VAL (repeatable)")
    p_ab.add_argument("--control", help="Optional invariant control command for load-normalized wall ratio")
    p_ab.add_argument("--sym", help="Regex selecting symbols for disassembly comparison")
    p_ab.add_argument("--no-asm", action="store_true", help="Skip disassembly comparison")
    p_ab.add_argument("--profile", action="store_true", help="Run separate hotspot profiling pass")
    p_ab.add_argument("--profiler", choices=("auto", "sample", "xctrace", "perf"), default="auto")
    p_ab.add_argument("--profile-seconds", type=int, default=2, help="Sampling duration per side (default: 2)")
    p_ab.add_argument("--out", help="Output directory for binaries, summary.md, asm, and profiles")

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
