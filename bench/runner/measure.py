"""Interleaved A/B timing, parity checking, a live RSS guard, and the per-case counters the harness reports."""

from __future__ import annotations

import dataclasses
import os
import re
import shlex
import signal
import statistics
import subprocess
import tempfile
import time
from typing import Mapping

from .build import BuiltProbe, HOST_OS
from .verdict import Verdict, judge

DEFAULT_MAX_RSS_MB = 1024  # 1 GiB safety guardrail (override with STURY_BENCH_MAX_RSS_MB)
SCRUB_ENV_KEYS = ("STURY_BENCH_ITERS", "STURY_BENCH_MIN_MS", "STURY_BENCH_ONLY")


@dataclasses.dataclass(frozen=True)
class CaseSample:
    name: str
    iters: int
    ns_total: int
    bytes_per_iter: int
    checksum: str
    unit: str = "B"
    insns: int | None = None  # over the timed loop
    cycles: int | None = None
    mem_peak: int | None = None  # bytes through `context.allocator` in the first call
    mem_allocs: int | None = None
    ctrl_ns: int | None = None  # the built-in control, timed before each slice of the case's loop
    score: float | None = None  # median over slices of the case's time over the control's

    @property
    def ns_per_iter(self) -> float:
        return self.ns_total / max(self.iters, 1)


@dataclasses.dataclass(frozen=True)
class SideCounters:
    """One side's per-case counters: medians per iteration over the rounds, and one tracked call's allocations."""
    insns: float | None
    cycles: float | None
    mem_peak: int | None
    mem_allocs: int | None
    insns_spread: float = 0.0  # (max - min) / median of the instructions over the rounds

    @staticmethod
    def of(samples: list[CaseSample]) -> "SideCounters":
        def per_iter(vals: list[int | None]) -> list[float]:
            return [v / max(s.iters, 1) for v, s in zip(vals, samples) if v is not None]

        insns = per_iter([s.insns for s in samples])
        cycles = per_iter([s.cycles for s in samples])
        med_insns = statistics.median(insns) if insns else None
        return SideCounters(
            insns=med_insns,
            insns_spread=(max(insns) - min(insns)) / med_insns if med_insns else 0.0,
            cycles=statistics.median(cycles) if cycles else None,
            mem_peak=samples[0].mem_peak,
            mem_allocs=samples[0].mem_allocs,
        )


@dataclasses.dataclass
class SideRun:
    """One side's samples over the rounds: per case, one sample per round, and each case's parity texts."""
    cases: list[str] = dataclasses.field(default_factory=list)
    samples: dict[str, list[CaseSample]] = dataclasses.field(default_factory=dict)
    parity: dict[str, set[str]] = dataclasses.field(default_factory=dict)
    ctrl: list[float] = dataclasses.field(default_factory=list)  # an external control's seconds, per round


@dataclasses.dataclass
class CaseSummary:
    name: str
    bytes_per_iter: int
    iters: int
    parity: str  # "ok", "MISMATCH", "NON-DET"
    ns_a: list[float]
    ns_b: list[float]
    ratios: list[float]  # B_speed / A_speed (>1 means B faster)
    cnt_a: SideCounters
    cnt_b: SideCounters
    unit: str = "B"
    parity_a: str | None = None
    parity_b: str | None = None
    controlled: bool = True  # False when a side prints no control score (another program, an old harness)

    def judged(self, *, counts_native: bool) -> Verdict:
        return judge(
            self.ratios, self.cnt_a.insns, self.cnt_b.insns, counts_native=counts_native,
            insns_spread=max(self.cnt_a.insns_spread, self.cnt_b.insns_spread),
        )


def rss_cap_bytes() -> int:
    raw = os.environ.get("STURY_BENCH_MAX_RSS_MB")
    if raw:
        try:
            mb = int(raw)
            if mb > 0:
                return mb << 20
        except ValueError:
            pass
    return DEFAULT_MAX_RSS_MB << 20


def format_iters_env(iters_map: dict[str, int]) -> str:
    return ",".join(f"{k}={v}" for k, v in iters_map.items())


def parse_parity_lines(stdout: str) -> dict[str, str]:
    """Reads the `PARITY\t<name>\t<text>` lines a probe prints for cases with a parity proc."""
    out: dict[str, str] = {}
    for line in stdout.splitlines():
        if line.startswith("PARITY\t"):
            _, name, text = (line.split("\t", 2) + [""])[:3]
            out[name] = text
    return out


def parse_bench_lines(stdout: str) -> list[CaseSample]:
    out: list[CaseSample] = []
    seen: set[str] = set()
    for line in stdout.splitlines():
        if not line.startswith("BENCH\t"):
            continue
        parts = line.split("\t")
        if len(parts) < 6:
            continue
        name = parts[1]
        if name in seen:
            raise RuntimeError(f"probe emitted duplicate case name: {name!r}")
        seen.add(name)
        # Past the six positional fields come `key=value` fields; a bare seventh field is a unit.
        fields: dict[str, str] = {}
        for extra in parts[6:]:
            key, eq, val = extra.strip().partition("=")
            fields[key if eq else "unit"] = val if eq else key
        out.append(CaseSample(
            name=name,
            iters=int(parts[2]),
            ns_total=int(parts[3]),
            bytes_per_iter=int(parts[4]),
            checksum=parts[5],
            unit=fields.get("unit", "B"),
            insns=_opt_int(fields.get("insns")),
            cycles=_opt_int(fields.get("cycles")),
            mem_peak=_opt_int(fields.get("mem_peak")),
            mem_allocs=_opt_int(fields.get("mem_allocs")),
            ctrl_ns=_opt_int(fields.get("ctrl_ns")),
            score=float(fields["score"]) if fields.get("score") else None,
        ))
    return out


def _opt_int(raw: str | None) -> int | None:
    return int(raw) if raw not in (None, "") else None


def _clean_env(overrides: Mapping[str, str] | None = None) -> dict[str, str]:
    env = dict(os.environ)
    for k in SCRUB_ENV_KEYS:
        env.pop(k, None)
    if overrides:
        env.update(overrides)
    return env


def _linux_proc_rss_bytes(pid: int) -> int:
    try:
        with open(f"/proc/{pid}/status", encoding="utf-8") as f:
            txt = f.read()
        if m := re.search(r"^VmRSS:\s*(\d+)\s+kB", txt, re.MULTILINE):
            return int(m.group(1)) * 1024
    except OSError:
        pass
    return 0


def _poll_rss_bytes(pgid: int) -> int:
    """Returns summed RSS bytes across the spawned process group so wrappers (`/usr/bin/time`, `perf`) cannot evade the cap."""
    if HOST_OS == "linux":
        total = 0
        try:
            for entry in os.listdir("/proc"):
                if not entry.isdigit():
                    continue
                try:
                    with open(f"/proc/{entry}/stat", encoding="utf-8") as f:
                        stat = f.read()
                    rparen = stat.rfind(")")
                    if rparen < 0:
                        continue
                    fields = stat[rparen + 2 :].split()
                    if len(fields) >= 3 and int(fields[2]) == pgid:
                        total += _linux_proc_rss_bytes(int(entry))
                except (OSError, ValueError):
                    continue
        except OSError:
            return _linux_proc_rss_bytes(pgid)
        return total
    elif HOST_OS == "darwin":
        r = subprocess.run(["ps", "-axo", "pgid=,rss="], capture_output=True, text=True)
        if r.returncode == 0:
            want = str(pgid)
            total_kb = 0
            for line in r.stdout.splitlines():
                parts = line.split()
                if len(parts) == 2 and parts[0] == want and parts[1].isdigit():
                    total_kb += int(parts[1])
            return total_kb * 1024
    return 0


def _kill_proc_group(proc: subprocess.Popen[str]) -> None:
    try:
        if os.name != "nt":
            os.killpg(proc.pid, signal.SIGKILL)
        else:
            proc.kill()
    except OSError:
        pass
    try:
        proc.wait(timeout=5)
    except subprocess.TimeoutExpired:
        pass


def _run_once(
    cmd: list[str],
    *,
    env: Mapping[str, str] | None = None,
    timeout: float = 120.0,
) -> tuple[str, str, float]:
    full_env = _clean_env(env)
    cap = rss_cap_bytes()
    with tempfile.TemporaryFile("w+", encoding="utf-8") as out_f, tempfile.TemporaryFile("w+", encoding="utf-8") as err_f:
        t0 = time.perf_counter()
        proc = subprocess.Popen(
            cmd,
            stdin=subprocess.DEVNULL,
            stdout=out_f,
            stderr=err_f,
            text=True,
            env=full_env,
            start_new_session=(os.name != "nt"),
        )
        next_rss_poll = t0 + 0.05
        try:
            while proc.poll() is None:
                now = time.perf_counter()
                if now - t0 > timeout:
                    _kill_proc_group(proc)
                    raise RuntimeError(f"command timed out after {timeout:.0f}s: {' '.join(cmd)}")
                if now >= next_rss_poll:
                    rss = _poll_rss_bytes(proc.pid)
                    if rss > cap:
                        _kill_proc_group(proc)
                        raise RuntimeError(f"command exceeded RSS cap ({rss >> 20} MiB > {cap >> 20} MiB): {' '.join(cmd)}")
                    next_rss_poll = now + 0.08
                time.sleep(0.005)
        except BaseException:
            if proc.poll() is None:
                _kill_proc_group(proc)
            raise
        elapsed = time.perf_counter() - t0
        out_f.seek(0)
        err_f.seek(0)
        stdout = out_f.read()
        stderr = err_f.read()
    if proc.returncode != 0:
        raise RuntimeError(f"command failed ({proc.returncode}): {' '.join(cmd)}\n{stdout}{stderr}")
    return stdout, stderr, elapsed


def _time_control(control_cmd: list[str]) -> float:
    _, _, dt = _run_once(control_cmd)
    return max(dt, 1e-9)


def run_ab_wall(
    probes: list[BuiltProbe],
    probe_args: list[str],
    *,
    rounds: int,
    only: str | None = None,
    min_ms: int = 40,
    control: str = "builtin",
) -> tuple[list[SideRun], dict[str, int]]:
    """Calibrates each side once (which also warms it up), then runs every side once per round, rotating the order.

    `control` is `builtin` (each case scored over the harness's control, timed in the same process around the
    case), `none`, or a command timed after each probe run. Returns each side's run and the iterations used.
    """
    only_env: dict[str, str] = {"STURY_BENCH_ONLY": only} if only else {}
    cmds = [[*p.run_prefix, str(p.binary), *p.extra_args, *probe_args] for p in probes]
    ctrl_cmd = shlex.split(control) if control not in ("builtin", "none") else None

    iters_map: dict[str, int] = {}
    emitted: list[bool] = []
    for cmd in cmds:
        out, _, _ = _run_once(cmd, env={**only_env, "STURY_BENCH_MIN_MS": str(min_ms)})
        cal = parse_bench_lines(out)
        emitted.append(bool(cal))
        for s in cal:
            iters_map.setdefault(s.name, max(s.iters, 1))
    structured = all(emitted)
    if any(emitted) and not structured:
        silent = [" ".join(cmds[i]) for i, e in enumerate(emitted) if not e]
        raise RuntimeError(f"no cases from {', '.join(silent)} while the other sides print cases (check --only)")
    if only and not iters_map:
        raise RuntimeError(f"--only {only!r} matched no cases (0 BENCH lines emitted)")
    run_env = {**only_env, "STURY_BENCH_ITERS": format_iters_env(iters_map)} if structured else only_env
    if ctrl_cmd:
        _time_control(ctrl_cmd)

    runs = [SideRun() for _ in probes]
    for r in range(rounds):
        for i in [(k + r) % len(probes) for k in range(len(probes))]:
            stdout, _, elapsed = _run_once(cmds[i], env=run_env)
            runs[i].ctrl.append(_time_control(ctrl_cmd) if ctrl_cmd else 1.0)
            if structured:
                for name, text in parse_parity_lines(stdout).items():
                    runs[i].parity.setdefault(name, set()).add(text)
                samples = parse_bench_lines(stdout)
            else:
                samples = [CaseSample(name="process", iters=1, ns_total=int(elapsed * 1e9), bytes_per_iter=0, checksum="-")]
            names = [s.name for s in samples]
            if runs[i].cases and names != runs[i].cases:
                raise RuntimeError(f"side {i} round {r} emitted cases {names}, expected {runs[i].cases}")
            runs[i].cases = names
            for s in samples:
                runs[i].samples.setdefault(s.name, []).append(s)
    return runs, iters_map


def summarize(
    a: SideRun, b: SideRun, iters_map: dict[str, int], *, control: str,
) -> tuple[list[CaseSummary], list[str], list[str]]:
    """Compares two sides over the cases both ran. Returns the summaries and the cases only A or only B has."""
    shared = [n for n in a.cases if n in b.samples]
    summaries: list[CaseSummary] = []
    for name in shared:
        sa = a.samples[name]
        sb = b.samples[name]
        ns_a = [s.ns_per_iter for s in sa]
        ns_b = [s.ns_per_iter for s in sb]
        controlled = control == "builtin" and all(s.score is not None for s in sa + sb)
        if controlled:
            # Speed is the inverse of the score (time over the control's).
            score_a = [1.0 / max(s.score, 1e-12) for s in sa]
            score_b = [1.0 / max(s.score, 1e-12) for s in sb]
        else:
            score_a = [c / max(n, 1e-9) for c, n in zip(a.ctrl, ns_a)]
            score_b = [c / max(n, 1e-9) for c, n in zip(b.ctrl, ns_b)]
        ratios = [y / x for x, y in zip(score_a, score_b)]
        chk_a = {s.checksum for s in sa}
        chk_b = {s.checksum for s in sb}
        txt_a = a.parity.get(name, set())
        txt_b = b.parity.get(name, set())
        if len(chk_a) > 1 or len(chk_b) > 1 or len(txt_a) > 1 or len(txt_b) > 1:
            parity = "NON-DET"
        elif txt_a and txt_b:
            # A parity text compares results by value, so a checksum moved only by a renumbered enum is no mismatch.
            parity = "ok" if txt_a == txt_b else "MISMATCH"
        elif chk_a != chk_b:
            parity = "MISMATCH"
        else:
            parity = "ok"
        summaries.append(CaseSummary(
            name=name,
            bytes_per_iter=sa[0].bytes_per_iter,
            iters=iters_map.get(name, 1),
            parity=parity,
            ns_a=ns_a,
            ns_b=ns_b,
            ratios=ratios,
            cnt_a=SideCounters.of(sa),
            cnt_b=SideCounters.of(sb),
            unit=sa[0].unit,
            parity_a=next(iter(txt_a), None),
            parity_b=next(iter(txt_b), None),
            controlled=controlled or control not in ("builtin", "none"),
        ))
    only_a = [n for n in a.cases if n not in b.samples]
    only_b = [n for n in b.cases if n not in a.samples]
    return summaries, only_a, only_b
