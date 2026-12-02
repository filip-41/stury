"""Writes an A/B run's report (`summary.md`, `result.json`, `parity.diff`) and the summary across runs."""

from __future__ import annotations

import dataclasses
import difflib
import json
import statistics
from pathlib import Path

from .asm import SymDiff
from .measure import CaseSummary
from .verdict import Verdict


@dataclasses.dataclass
class Step:
    """One comparison of two sides: the run's A and B, or two neighbouring commits in a range."""
    label_a: str
    label_b: str
    summaries: list[CaseSummary]
    only_a: list[str]
    only_b: list[str]
    subject: str = ""  # the B commit's subject in a range


@dataclasses.dataclass
class RunResult:
    probe: str
    target: str  # "host", "x86" or "x86-rosetta"
    tier: int | None
    rounds: int
    counts_native: bool
    peer: bool  # a side is another program: report ratios, no verdicts
    overall: Step | None  # None when nothing ran (same code)
    steps: list[Step]  # neighbouring sides of a range, empty for a pair
    notes: list[str]
    out_dir: Path
    asm_deltas: list[SymDiff] = dataclasses.field(default_factory=list)
    asm_note: str | None = None
    diff_path: Path | None = None
    prof_a: dict[str, float] | None = None
    prof_b: dict[str, float] | None = None
    prof_note: str | None = None

    def verdict(self, s: CaseSummary) -> Verdict:
        v = s.judged(counts_native=self.counts_native)
        return dataclasses.replace(v, word="peer", flag="") if self.peer else v

    def moved_by(self, case: str) -> list[str]:
        """The range steps whose own verdict moved `case`, as `label (subject) word speedup`."""
        out: list[str] = []
        for st in self.steps:
            for s in st.summaries:
                if s.name == case:
                    v = self.verdict(s)
                    if v.word in ("slower", "faster"):
                        out.append(f"{st.label_b} {v.word} {v.speedup * 100:+.1f}%")
        return out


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


def _rate(s: CaseSummary, med_a: float, med_b: float) -> str:
    if s.bytes_per_iter > 0 and s.unit == "B":
        gb_a = s.bytes_per_iter / max(med_a, 1e-9)
        gb_b = s.bytes_per_iter / max(med_b, 1e-9)
        if max(gb_a, gb_b) >= 0.1:
            return f"  ({gb_a:.2f} -> {gb_b:.2f} GB/s)"
        return f"  ({gb_a * 1e3:.2f} -> {gb_b * 1e3:.2f} MB/s)"
    if s.bytes_per_iter > 0 and s.unit:
        rate_a = (s.bytes_per_iter / max(med_a, 1e-9)) * 1e3
        rate_b = (s.bytes_per_iter / max(med_b, 1e-9)) * 1e3
        return f"  ({rate_a:.2f} -> {rate_b:.2f} M {s.unit}/s)"
    return ""


def render_run(run: RunResult) -> str:
    lines: list[str] = []
    tier_s = f" (TIER={run.tier})" if run.tier is not None else ""
    lines.append(f"# A/B Report: {run.probe}")
    if run.overall:
        lines.append(f"- A: `{run.overall.label_a}`")
        lines.append(f"- B: `{run.overall.label_b}`")
    lines.append(f"- Target: `{run.target}`{tier_s} | Rounds: `{run.rounds}` | Artifacts: `{run.out_dir}`")
    if run.rounds < 3:
        lines.append("- note: fewer than 3 rounds — wall verdicts stay `noise` until >= 3 agreeing rounds")
    if not run.counts_native:
        lines.append("- x86-rosetta: wall ratios check the `.V2` floor only, and the counters make no `layout` or flag")
    for note in run.notes:
        lines.append(f"- {note}")
    lines.append("")
    if not run.overall:
        return "\n".join(lines)
    ov = run.overall
    raw = [s.name for s in ov.summaries if not s.controlled]
    if raw:
        lines.append(f"- not scored over the control (a side prints no score): {', '.join(raw)}")
        lines.append("")
    if ov.only_a or ov.only_b:
        lines.append(f"- cases only in A: {', '.join(ov.only_a) or '-'}; only in B: {', '.join(ov.only_b) or '-'}")
        lines.append("")

    lines.append("## Execution Time (interleaved, scored over the control; positive B vs A = B faster)")
    lines.append(f"{'case':28} {'A med':>10} {'B med':>10} {'B vs A':>8} {'range':>17} {'verdict':>8} {'flag':>5} {'parity':>8}")
    lines.append("-" * 102)
    for s in ov.summaries:
        med_a = statistics.median(s.ns_a)
        med_b = statistics.median(s.ns_b)
        v = run.verdict(s)
        lo = (min(s.ratios) - 1.0) * 100.0
        hi = (max(s.ratios) - 1.0) * 100.0
        lines.append(
            f"{s.name[:28]:28} {_fmt_ns(med_a):>10} {_fmt_ns(med_b):>10} "
            f"{v.speedup * 100:+7.2f}% {lo:+7.1f}..{hi:+6.1f}% {v.word:>8} {v.flag:>5} {s.parity:>8}{_rate(s, med_a, med_b)}"
        )
    lines.append("")

    if run.steps:
        lines.append("## Commits (each against the side before it)")
        for st in run.steps:
            moved = [f"{s.name} {run.verdict(s).word} {run.verdict(s).speedup * 100:+.1f}%"
                     for s in st.summaries if run.verdict(s).word in ("slower", "faster", "layout")]
            lines.append(f"- `{st.label_b}` {st.subject}: {', '.join(moved) or 'noise'}")
        lines.append("")

    lines.append("## Per Case: Instructions, Cycles per Iteration, First-Call Allocations (positive Δ = B uses more)")
    if not run.counts_native:
        lines.append("note: under Rosetta the counters count translated ARM64 instructions, not native x86")
    lines.append(f"{'case':28} {'insns A':>12} {'insns B':>12} {'Δ':>8} {'cycles Δ':>9} {'mem A':>10} {'mem B':>10} {'allocs':>11}")
    lines.append("-" * 106)
    for s in ov.summaries:
        a, b = s.cnt_a, s.cnt_b
        ins = (f"{a.insns:>12,.0f} {b.insns:>12,.0f} {_pct(a.insns, b.insns):>8}"
               if a.insns is not None and b.insns is not None else f"{'-':>12} {'-':>12} {'-':>8}")
        cyc = _pct(a.cycles, b.cycles) if a.cycles and b.cycles else "-"
        mem = (f"{_fmt_bytes(a.mem_peak):>10} {_fmt_bytes(b.mem_peak):>10} {a.mem_allocs:>5}/{b.mem_allocs:<5}"
               if a.mem_peak is not None and b.mem_peak is not None else f"{'-':>10} {'-':>10} {'-':>11}")
        lines.append(f"{s.name[:28]:28} {ins} {cyc:>9} {mem}")
    lines.append("")

    lines.append("## Disassembly Instruction Delta")
    if run.asm_note:
        lines.append(run.asm_note)
    else:
        changed = [d for d in run.asm_deltas if d.delta != 0 or d.body_changed]
        if not changed:
            lines.append(f"0 instruction differences across {len(run.asm_deltas)} matched symbols.")
        else:
            lines.append(f"{'symbol':54} {'A':>7} {'B':>7} {'Δ':>7} {'%':>8}")
            lines.append("-" * 87)
            for d in changed[:20]:
                tag = " (modified)" if d.delta == 0 and d.body_changed else ""
                lines.append(f"{d.name[:54]:54} {d.insns_a:>7} {d.insns_b:>7} {d.delta:>+7} {d.pct:>+7.1f}%{tag}")
            if len(changed) > 20:
                lines.append(f"... ({len(changed) - 20} more changed symbols in {run.diff_path})")
        if run.diff_path:
            lines.append(f"disassembly saved: {run.out_dir / 'a.asm'}, {run.out_dir / 'b.asm'}, {run.diff_path}")
    lines.append("")

    if run.prof_a is not None and run.prof_b is not None:
        pa_all, pb_all = run.prof_a, run.prof_b
        lines.append("## Hotspot Time/Cycle Breakdown (separate profiling pass)")
        if run.prof_note:
            lines.append(f"note: {run.prof_note}")
        if pa_all or pb_all:
            all_syms = sorted(set(pa_all) | set(pb_all), key=lambda k: -max(pa_all.get(k, 0.0), pb_all.get(k, 0.0)))
            lines.append(f"{'function':54} {'A %':>8} {'B %':>8} {'Δ pp':>8}")
            lines.append("-" * 82)
            for sym in all_syms[:15]:
                pa, pb = pa_all.get(sym, 0.0), pb_all.get(sym, 0.0)
                lines.append(f"{sym[:54]:54} {pa:>7.1f}% {pb:>7.1f}% {pb - pa:>+7.1f}%")
        lines.append("")
    return "\n".join(lines)


def _case_json(run: RunResult, s: CaseSummary) -> dict:
    v = run.verdict(s)
    return {
        "name": s.name, "bytes_per_iter": s.bytes_per_iter, "iters": s.iters, "parity": s.parity,
        "median_ns_a": statistics.median(s.ns_a), "median_ns_b": statistics.median(s.ns_b),
        "ratios": s.ratios, "speedup": v.speedup, "verdict": v.word, "flag": v.flag, "insns_delta": v.insns_delta,
        "counters": {"a": dataclasses.asdict(s.cnt_a), "b": dataclasses.asdict(s.cnt_b)},
    }


def run_json(run: RunResult) -> dict:
    ov = run.overall
    return {
        "probe": run.probe, "target": run.target, "tier": run.tier, "rounds": run.rounds, "notes": run.notes,
        "a": ov.label_a if ov else None, "b": ov.label_b if ov else None,
        "cases": [{**_case_json(run, s), "moved_by": run.moved_by(s.name)} for s in ov.summaries] if ov else [],
        "only_a": ov.only_a if ov else [], "only_b": ov.only_b if ov else [],
        "steps": [
            {"a": st.label_a, "b": st.label_b, "subject": st.subject, "cases": [_case_json(run, s) for s in st.summaries]}
            for st in run.steps
        ],
        "asm": None if run.asm_note else [
            {"symbol": d.name, "insns_a": d.insns_a, "insns_b": d.insns_b}
            for d in run.asm_deltas if d.delta != 0 or d.body_changed
        ],
        "asm_note": run.asm_note,
    }


def write_run(run: RunResult) -> str:
    text = render_run(run)
    run.out_dir.mkdir(parents=True, exist_ok=True)
    (run.out_dir / "summary.md").write_text(text + "\n", encoding="utf-8")
    (run.out_dir / "result.json").write_text(json.dumps(run_json(run), indent=1) + "\n", encoding="utf-8")
    bad = parity_failures(run)
    if bad:
        write_parity_diff(run.out_dir / "parity.diff", bad)
    return text


def parity_failures(run: RunResult) -> list[CaseSummary]:
    steps = ([run.overall] if run.overall else []) + run.steps
    seen: dict[str, CaseSummary] = {}
    for st in steps:
        for s in st.summaries:
            if s.parity != "ok":
                seen.setdefault(s.name, s)
    return list(seen.values())


def slower_cases(run: RunResult) -> list[str]:
    if not run.overall:
        return []
    return [s.name for s in run.overall.summaries if run.verdict(s).word == "slower"]


def write_parity_diff(path: Path, bad: list[CaseSummary]) -> None:
    lines: list[str] = []
    for s in bad:
        lines.append(f"## {s.name}: {s.parity}")
        if s.parity_a is not None or s.parity_b is not None:
            lines.extend(difflib.unified_diff(
                (s.parity_a or "").split("\\n"), (s.parity_b or "").split("\\n"), "a", "b", lineterm="",
            ))
        lines.append("")
    path.write_text("\n".join(lines) + "\n", encoding="utf-8")


def write_summary(runs: list[RunResult], out_dir: Path) -> str:
    """One table across every probe and target: each case that moved or carries a flag, then the counts."""
    lines = ["# A/B Summary", ""]
    counts: dict[str, int] = {}
    rows: list[str] = []
    not_run: list[str] = []
    for run in runs:
        if not run.overall:
            not_run.append(f"{run.probe}/{run.target} ({run.notes[-1].removeprefix('not run: ') if run.notes else '-'})")
            continue
        for s in run.overall.summaries:
            v = run.verdict(s)
            counts[v.word] = counts.get(v.word, 0) + 1
            if v.word != "noise" or v.flag or s.parity != "ok":
                ins = f"{v.insns_delta * 100:+.2f}%" if v.insns_delta is not None else "-"
                rows.append(
                    f"| {run.probe} | {run.target} | {s.name} | {v.word} | {v.speedup * 100:+.2f}% | {v.flag or '-'} "
                    f"| {ins} | {s.parity} | {'; '.join(run.moved_by(s.name)) or '-'} |"
                )
    lines.append("Verdicts: " + ", ".join(f"{n} {w}" for w, n in sorted(counts.items())))
    lines.append("")
    if rows:
        lines.append("| probe | target | case | verdict | B vs A | flag | insns Δ | parity | moved by |")
        lines.append("|---|---|---|---|---|---|---|---|---|")
        lines.extend(rows)
    else:
        lines.append("Every case is noise.")
    if not_run:
        lines.append("")
        lines.append("Not run: " + ", ".join(not_run))
    lines.append("")
    lines.append("Runs: " + ", ".join(f"`{r.out_dir.name}`" for r in runs if r.overall))
    text = "\n".join(lines)
    (out_dir / "summary.md").write_text(text + "\n", encoding="utf-8")
    (out_dir / "result.json").write_text(json.dumps({"runs": [run_json(r) for r in runs]}, indent=1) + "\n", encoding="utf-8")
    return text
