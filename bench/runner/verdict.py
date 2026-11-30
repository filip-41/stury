"""The A/B verdict rules of AGENTS.md, applied per case."""

from __future__ import annotations

import dataclasses
import statistics

WALL_THRESHOLD = 0.03  # a median past 3%, with every round on the same side, moves a case
INSN_FLAG = 0.005  # instructions past 0.5% inside noise reject a behaviour-preserving change
# Instructions count as equal within this. The kernel's per-process count moves about 0.1% between runs of one binary.
INSN_EQUAL = 0.002
MIN_ROUNDS = 3


@dataclasses.dataclass(frozen=True)
class Verdict:
    word: str  # "slower", "faster", "noise" or "layout"
    speedup: float  # median of B's speed over A's, minus one
    insns_delta: float | None  # B's instructions over A's, minus one
    flag: str  # "insn+", "insn-" or ""


def judge(
    ratios: list[float], insns_a: float | None, insns_b: float | None, *, counts_native: bool = True,
    insns_spread: float = 0.0,
) -> Verdict:
    """Judges one case from its per-round ratios (B's speed over A's) and its instructions per iteration.

    `counts_native` is false where the counters count something other than the measured code (Rosetta), so they
    neither make a `layout` nor raise a flag. `insns_spread` is how far one side's count moves between its own
    rounds: a case whose work varies run to run (the kernel's share, page faults) raises no flag within twice it.
    """
    speedup = statistics.median(ratios) - 1.0
    insns_delta = insns_b / insns_a - 1.0 if insns_a and insns_b is not None and counts_native else None
    word = "noise"
    if len(ratios) >= MIN_ROUNDS:
        if speedup < -WALL_THRESHOLD and all(r < 1.0 for r in ratios):
            word = "slower"
        elif speedup > WALL_THRESHOLD and all(r > 1.0 for r in ratios):
            word = "faster"
    if word != "noise" and insns_delta is not None and abs(insns_delta) <= max(INSN_EQUAL, insns_spread):
        word = "layout"
    flag = ""
    if word == "noise" and insns_delta is not None:
        bar = max(INSN_FLAG, 2 * insns_spread)
        if insns_delta > bar:
            flag = "insn+"
        elif insns_delta < -bar:
            flag = "insn-"
    return Verdict(word=word, speedup=speedup, insns_delta=insns_delta, flag=flag)
