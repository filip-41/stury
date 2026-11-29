"""Interleaved A/B timing, parity checking, live RSS guard, and hardware instruction/cycle counters."""

from __future__ import annotations

import dataclasses
import os
import re
import shlex
import shutil
import signal
import statistics
import subprocess
import tempfile
import time
from typing import Mapping

from .build import BuiltProbe, HOST_OS

DEFAULT_MAX_RSS_MB = 1024  # 1 GiB safety guardrail (override with STURY_BENCH_MAX_RSS_MB)
THRESHOLD = 0.03
SCRUB_ENV_KEYS = ("STURY_BENCH_ITERS", "STURY_BENCH_MIN_MS", "STURY_BENCH_ONLY")


@dataclasses.dataclass(frozen=True)
class CaseSample:
    name: str
    iters: int
    ns_total: int
    bytes_per_iter: int
    checksum: str
    unit: str = "B"

    @property
    def ns_per_iter(self) -> float:
        return self.ns_total / max(self.iters, 1)


@dataclasses.dataclass(frozen=True)
class CounterSample:
    wall_s: float
    peak_rss_bytes: int
    instructions: int | None
    cycles: int | None
    branches: int | None = None
    branch_misses: int | None = None
    cache_misses: int | None = None

    @property
    def ipc(self) -> float | None:
        if self.instructions is not None and self.cycles and self.cycles > 0:
            return self.instructions / self.cycles
        return None


@dataclasses.dataclass
class CaseSummary:
    name: str
    bytes_per_iter: int
    iters: int
    parity: str  # "ok", "MISMATCH", "NON-DET"
    ns_a: list[float]
    ns_b: list[float]
    ratios: list[float]  # B_speed / A_speed (>1 means B faster)
    unit: str = "B"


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


def parse_bench_lines(stdout: str) -> list[CaseSample]:
    out: list[CaseSample] = []
    seen: set[str] = set()
    for line in stdout.splitlines():
        if not line.startswith("BENCH\t"):
            continue
        parts = line.split("\t")
        if len(parts) not in (6, 7):
            continue
        name = parts[1]
        if name in seen:
            raise RuntimeError(f"probe emitted duplicate case name: {name!r}")
        seen.add(name)
        unit = parts[6].strip() if len(parts) == 7 else "B"
        out.append(CaseSample(
            name=name,
            iters=int(parts[2]),
            ns_total=int(parts[3]),
            bytes_per_iter=int(parts[4]),
            checksum=parts[5],
            unit=unit,
        ))
    return out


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
    probe_a: BuiltProbe,
    probe_b: BuiltProbe,
    probe_args: list[str],
    *,
    rounds: int,
    only: str | None = None,
    min_ms: int = 40,
    control: str | None = None,
) -> tuple[list[CaseSummary], dict[str, int], bool]:
    """Calibrates once, warms up cold binaries, then runs interleaved A/B rounds.

    Returns `(summaries, fixed_iters_map, is_structured)`.
    """
    cal_env: dict[str, str] = {"STURY_BENCH_MIN_MS": str(min_ms)}
    if only:
        cal_env["STURY_BENCH_ONLY"] = only

    cmd_a = [*probe_a.run_prefix, str(probe_a.binary), *probe_args]
    cmd_b = [*probe_b.run_prefix, str(probe_b.binary), *probe_args]
    ctrl_cmd = shlex.split(control) if control else None

    # 1. Calibrate on A (also warms up binary A) and warm up B & control to discard cold AMFI/dyld overhead.
    out_a0, _, _ = _run_once(cmd_a, env=cal_env)
    cal_samples = parse_bench_lines(out_a0)
    structured = len(cal_samples) > 0
    if only and not structured:
        raise RuntimeError(f"--only {only!r} matched no cases (0 BENCH lines emitted)")

    iters_map: dict[str, int] = {s.name: max(s.iters, 1) for s in cal_samples}
    run_env: dict[str, str] = {}
    if only:
        run_env["STURY_BENCH_ONLY"] = only
    if structured:
        run_env["STURY_BENCH_ITERS"] = format_iters_env(iters_map)

    _run_once(cmd_b, env=run_env if structured else cal_env)
    if ctrl_cmd:
        _time_control(ctrl_cmd)

    per_case_a: dict[str, list[CaseSample]] = {}
    per_case_b: dict[str, list[CaseSample]] = {}
    ctrl_a: list[float] = []
    ctrl_b: list[float] = []
    case_order: list[str] = [s.name for s in cal_samples] if structured else ["process"]

    for r in range(rounds):
        order = ("a", "b") if r % 2 == 0 else ("b", "a")
        for side in order:
            cmd = cmd_a if side == "a" else cmd_b
            stdout, _, elapsed = _run_once(cmd, env=run_env)
            ctrl_dt = _time_control(ctrl_cmd) if ctrl_cmd else 1.0
            (ctrl_a if side == "a" else ctrl_b).append(ctrl_dt)

            if structured:
                samples = parse_bench_lines(stdout)
                if [s.name for s in samples] != case_order:
                    raise RuntimeError(
                        f"side {side.upper()} round {r} emitted cases {[s.name for s in samples]}, expected {case_order}"
                    )
            else:
                samples = [CaseSample(name="process", iters=1, ns_total=int(elapsed * 1e9), bytes_per_iter=0, checksum="-")]

            for s in samples:
                (per_case_a if side == "a" else per_case_b).setdefault(s.name, []).append(s)

    summaries: list[CaseSummary] = []
    for name in case_order:
        sa = per_case_a[name]
        sb = per_case_b[name]
        ns_a = [s.ns_per_iter for s in sa]
        ns_b = [s.ns_per_iter for s in sb]
        ratios = [
            (ctrl_b[i] / max(ns_b[i], 1e-9)) / (ctrl_a[i] / max(ns_a[i], 1e-9))
            for i in range(len(sa))
        ]
        chk_a = {s.checksum for s in sa}
        chk_b = {s.checksum for s in sb}
        if len(chk_a) > 1 or len(chk_b) > 1:
            parity = "NON-DET"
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
            unit=sa[0].unit,
        ))
    return summaries, iters_map, structured


def verdict(ratios: list[float]) -> tuple[float, str]:
    med = statistics.median(ratios) - 1.0
    if len(ratios) >= 3:
        if med < -THRESHOLD and all(r < 1.0 for r in ratios):
            return med, "slower"
        if med > THRESHOLD and all(r > 1.0 for r in ratios):
            return med, "faster"
    return med, "noise"


def measure_counters_pair(
    probe_a: BuiltProbe,
    probe_b: BuiltProbe,
    probe_args: list[str],
    *,
    only: str | None = None,
    iters_map: dict[str, int] | None = None,
    repeats: int = 3,
) -> tuple[CounterSample, CounterSample]:
    """Interleaves hardware counter + RSS runs for A and B using identical per-case iteration counts."""
    env: dict[str, str] = {}
    if only:
        env["STURY_BENCH_ONLY"] = only
    if iters_map:
        env["STURY_BENCH_ITERS"] = format_iters_env(iters_map)

    cmd_a = [*probe_a.run_prefix, str(probe_a.binary), *probe_args]
    cmd_b = [*probe_b.run_prefix, str(probe_b.binary), *probe_args]
    samples_a: list[CounterSample] = []
    samples_b: list[CounterSample] = []
    cap = rss_cap_bytes()

    for r in range(max(1, repeats)):
        order = ("a", "b") if r % 2 == 0 else ("b", "a")
        for side in order:
            cmd = cmd_a if side == "a" else cmd_b
            s = _measure_one_counter(cmd, env)
            if s.peak_rss_bytes > cap:
                raise RuntimeError(f"side {side.upper()} peak RSS exceeded cap ({s.peak_rss_bytes >> 20} MiB > {cap >> 20} MiB)")
            (samples_a if side == "a" else samples_b).append(s)

    # On Linux, measure peak RSS once per side via `/usr/bin/time -v` outside the perf loop.
    if HOST_OS == "linux":
        rss_a = _linux_peak_rss(cmd_a, env)
        rss_b = _linux_peak_rss(cmd_b, env)
        samples_a = [dataclasses.replace(s, peak_rss_bytes=rss_a) for s in samples_a]
        samples_b = [dataclasses.replace(s, peak_rss_bytes=rss_b) for s in samples_b]

    return _aggregate_counters(samples_a), _aggregate_counters(samples_b)


def _aggregate_counters(samples: list[CounterSample]) -> CounterSample:
    insns = [s.instructions for s in samples if s.instructions is not None]
    cycs = [s.cycles for s in samples if s.cycles is not None]
    br = [s.branches for s in samples if s.branches is not None]
    bm = [s.branch_misses for s in samples if s.branch_misses is not None]
    cm = [s.cache_misses for s in samples if s.cache_misses is not None]
    return CounterSample(
        wall_s=statistics.median(s.wall_s for s in samples),
        peak_rss_bytes=max(s.peak_rss_bytes for s in samples),
        instructions=int(statistics.median(insns)) if insns else None,
        cycles=int(statistics.median(cycs)) if cycs else None,
        branches=int(statistics.median(br)) if br else None,
        branch_misses=int(statistics.median(bm)) if bm else None,
        cache_misses=int(statistics.median(cm)) if cm else None,
    )


def _measure_one_counter(cmd: list[str], env: dict[str, str]) -> CounterSample:
    if HOST_OS == "darwin":
        _, err, dt = _run_once(["/usr/bin/time", "-l", *cmd], env=env)
        return CounterSample(
            wall_s=dt,
            peak_rss_bytes=_parse_int(err, r"(\d+)\s+maximum resident set size") or 0,
            instructions=_parse_int(err, r"(\d+)\s+instructions retired"),
            cycles=_parse_int(err, r"(\d+)\s+cycles elapsed"),
        )
    if HOST_OS == "linux" and shutil.which("perf"):
        events = "instructions,cycles,branches,branch-misses,cache-misses"
        _, err, dt = _run_once(["perf", "stat", "-x,", "-e", events, *cmd], env=env)
        return CounterSample(
            wall_s=dt,
            peak_rss_bytes=0,
            instructions=_parse_int(err, r"^(\d+),[^,]*,[^,]*instructions\b"),
            cycles=_parse_int(err, r"^(\d+),[^,]*,[^,]*cycles\b"),
            branches=_parse_int(err, r"^(\d+),[^,]*,[^,]*branches\b"),
            branch_misses=_parse_int(err, r"^(\d+),[^,]*,[^,]*branch-misses\b"),
            cache_misses=_parse_int(err, r"^(\d+),[^,]*,[^,]*cache-misses\b"),
        )
    _, _, dt = _run_once(cmd, env=env)
    return CounterSample(wall_s=dt, peak_rss_bytes=0, instructions=None, cycles=None)


def _linux_peak_rss(cmd: list[str], env: dict[str, str]) -> int:
    if os.path.exists("/usr/bin/time"):
        _, terr, _ = _run_once(["/usr/bin/time", "-v", *cmd], env=env)
        if kb := _parse_int(terr, r"Maximum resident set size \(kbytes\):\s*(\d+)"):
            return kb * 1024
    return 0


def _parse_int(text: str, pattern: str) -> int | None:
    if m := re.search(pattern, text, re.MULTILINE):
        return int(m.group(1))
    return None
