from __future__ import annotations

import os
import re
import shutil
import signal
import subprocess
import time
from pathlib import Path

from .build import BuiltProbe, HOST_OS
from .measure import SCRUB_ENV_KEYS, format_iters_env

# macOS `sample` bottom summary line: "        symbol_name  (in binary)        771"
SAMPLE_TOP_RE = re.compile(r"^\s+(.+?)\s+(\d+)\s*$")
PERF_LINE_RE = re.compile(r"^\s*([0-9.]+)%\s+\S+\s+\S+\s+\[.\]\s+(.+)$")


def _clean_profile_env(
    *,
    only: str | None,
    min_ms: int,
    iters_map: dict[str, int] | None,
) -> dict[str, str]:
    env = dict(os.environ)
    for k in SCRUB_ENV_KEYS:
        env.pop(k, None)
    if only:
        env["STURY_BENCH_ONLY"] = only
    if iters_map:
        env["STURY_BENCH_ITERS"] = format_iters_env(iters_map)
    else:
        env["STURY_BENCH_MIN_MS"] = str(max(min_ms, 500))
    return env


def _kill_proc(proc: subprocess.Popen[bytes]) -> None:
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


def profile_probe(
    probe: BuiltProbe,
    probe_args: list[str],
    out_file: Path,
    *,
    only: str | None = None,
    seconds: int = 2,
    profiler: str = "auto",
    case_count: int = 1,
    profile_iters: dict[str, int] | None = None,
) -> tuple[dict[str, float], str | None]:
    """Runs a dedicated profiling pass and returns `{symbol: pct_of_samples}` + optional note."""
    per_case_ms = max(int((seconds * 1000 * 1.3) / max(case_count, 1)), 250)
    env = _clean_profile_env(only=only, min_ms=per_case_ms, iters_map=profile_iters)
    cmd = [*probe.run_prefix, str(probe.binary), *probe_args]

    if HOST_OS == "darwin":
        if profiler == "xctrace":
            return _profile_xctrace(cmd, env, out_file, timeout=max(30, seconds * 4 + 15))
        return _profile_darwin_sample(cmd, env, out_file, seconds=seconds)
    if HOST_OS == "linux":
        return _profile_linux_perf(cmd, env, out_file, timeout=max(30, seconds * 4 + 15))
    return {}, f"profiling is not supported on {HOST_OS}"


def _profile_darwin_sample(
    cmd: list[str],
    env: dict[str, str],
    out_file: Path,
    *,
    seconds: int,
) -> tuple[dict[str, float], str | None]:
    if not shutil.which("sample"):
        return {}, "macOS `sample` tool not found"

    proc = subprocess.Popen(
        cmd,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        env=env,
        start_new_session=True,
    )
    try:
        time.sleep(0.03)
        if proc.poll() is not None:
            return {}, "probe exited too quickly for `sample` (increase --profile-seconds or use bench:harness)"
        sr = subprocess.run(
            ["sample", str(proc.pid), str(max(1, seconds)), "1", "-file", str(out_file)],
            capture_output=True,
            text=True,
            timeout=max(15, seconds + 10),
        )
    finally:
        # Stop the probe immediately once sampling completes or on Ctrl-C.
        if proc.poll() is None:
            _kill_proc(proc)
        else:
            proc.wait()

    if sr.returncode != 0 or not out_file.is_file():
        return {}, f"`sample` failed: {(sr.stdout + sr.stderr).strip()}"
    return _parse_darwin_sample(out_file.read_text(encoding="utf-8", errors="replace")), None


def _parse_darwin_sample(text: str) -> dict[str, float]:
    counts: dict[str, int] = {}
    in_top = False
    for line in text.splitlines():
        if line.startswith("Sort by top of stack"):
            in_top = True
            continue
        if in_top:
            if not line.strip():
                if counts:
                    break
                continue
            if m := SAMPLE_TOP_RE.match(line):
                sym = m.group(1).strip()
                n = int(m.group(2))
                sym = re.sub(r"\s+\(in [^)]+\).*$", "", sym)
                sym = re.sub(r"\s+\+\s+\d+.*$", "", sym)
                counts[sym] = counts.get(sym, 0) + n
    total = sum(counts.values())
    if total == 0:
        return {}
    return {k: (v / total) * 100.0 for k, v in sorted(counts.items(), key=lambda kv: -kv[1])}


def _profile_xctrace(
    cmd: list[str],
    env: dict[str, str],
    out_file: Path,
    *,
    timeout: int,
) -> tuple[dict[str, float], str | None]:
    if not shutil.which("xctrace"):
        return {}, "`xctrace` not found (install Xcode Command Line Tools)"
    trace = out_file.with_suffix(".trace")
    if trace.exists():
        shutil.rmtree(trace)
    r = subprocess.run(
        ["xctrace", "record", "--template", "Time Profiler", "--output", str(trace), "--launch", "--", *cmd],
        env=env,
        capture_output=True,
        text=True,
        timeout=timeout,
    )
    if r.returncode != 0:
        return {}, f"`xctrace` failed: {(r.stdout + r.stderr).strip()}"
    return {}, f"trace saved to {trace} (open in Instruments for interactive cycle/time flamegraph)"


def _profile_linux_perf(
    cmd: list[str],
    env: dict[str, str],
    out_file: Path,
    *,
    timeout: int,
) -> tuple[dict[str, float], str | None]:
    if not shutil.which("perf"):
        return {}, "`perf` not found"
    data = out_file.with_suffix(".perf.data")
    rec = subprocess.run(
        ["perf", "record", "-F", "999", "-g", "-o", str(data), "--", *cmd],
        env=env,
        capture_output=True,
        text=True,
        timeout=timeout,
    )
    if rec.returncode != 0:
        return {}, f"`perf record` failed: {(rec.stdout + rec.stderr).strip()}"
    rep = subprocess.run(
        ["perf", "report", "-i", str(data), "--stdio", "-g", "none", "--no-children", "--percent-limit", "0.5"],
        capture_output=True,
        text=True,
        timeout=30,
    )
    if rep.returncode != 0:
        return {}, f"`perf report` failed: {(rep.stdout + rep.stderr).strip()}"
    out_file.write_text(rep.stdout, encoding="utf-8")
    pcts: dict[str, float] = {}
    for line in rep.stdout.splitlines():
        if m := PERF_LINE_RE.match(line):
            pcts[m.group(2).strip()] = float(m.group(1))
    return pcts, None
