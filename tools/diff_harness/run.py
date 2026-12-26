#!/usr/bin/env python3
"""CLI entry point for stury's external differential and metamorphic harnesses."""

from __future__ import annotations

import argparse
import importlib.util
import os
import subprocess
import sys

_ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
if __package__ in (None, ""):
    sys.path.insert(0, _ROOT)


def _maybe_reexec_venv() -> None:
    if os.environ.get("STURY_DIFF_REEXEC") == "1":
        return
    if all(importlib.util.find_spec(m) is not None for m in ("yaml", "cbor2", "tomli_w")):
        return
    cands = [os.path.join(_ROOT, "bench", ".venv", "bin", "python")]
    try:
        r = subprocess.run(["git", "rev-parse", "--git-common-dir"], cwd=_ROOT, capture_output=True, text=True, timeout=5)
        if r.returncode == 0:
            common = r.stdout.strip()
            common = common if os.path.isabs(common) else os.path.normpath(os.path.join(_ROOT, common))
            cands.append(os.path.join(os.path.dirname(common), "bench", ".venv", "bin", "python"))
    except Exception:
        pass
    for py in cands:
        if os.path.isfile(py) and os.access(py, os.X_OK) and os.path.realpath(py) != os.path.realpath(sys.executable):
            os.environ["STURY_DIFF_REEXEC"] = "1"
            os.execv(py, [py, os.path.abspath(__file__), *sys.argv[1:]])


_maybe_reexec_venv()

from tools.diff_harness.common import (
    DEFAULT_REPRO_DIR,
    Env,
    ReproRecorder,
    SuiteResult,
    print_summary,
    resolve_stury_bin,
)
from tools.diff_harness.jq_diff import run_jq_suite
from tools.diff_harness.parsers_diff import run_parsers_suite
from tools.diff_harness.sql_diff import run_sql_suite
from tools.diff_harness.xml_diff import run_xml_suite

ALL_SUITES = ("jq", "sql", "xml", "parsers")

_SUITE_RUNNERS = {
    "jq": run_jq_suite,
    "sql": run_sql_suite,
    "xml": run_xml_suite,
    "parsers": run_parsers_suite,
}


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    ap = argparse.ArgumentParser(
        prog="diff_harness",
        description="External differential and metamorphic test harnesses for stury.",
    )
    ap.add_argument("--suites", default=",".join(ALL_SUITES), help=f"Comma-separated suites ({','.join(ALL_SUITES)})")
    ap.add_argument("--cases", type=int, default=200, help="Base case budget per suite (default: 200)")
    ap.add_argument("--seed", type=int, default=42, help="RNG seed (default: 42)")
    ap.add_argument("--bin", dest="bin_path", default=None, help="Path to stury CLI binary (defaults to target/release/stury else target/debug/stury)")
    ap.add_argument("--extended", action="store_true", help="Run extended depth/volume checks")
    ap.add_argument("--require-all", action="store_true", help="Exit 2 if any external tool/library capability is missing")
    ap.add_argument("--repro-dir", default=DEFAULT_REPRO_DIR, help="Directory to write failure repro artifacts")
    ap.add_argument("--show-failures", type=int, default=5, help="Max failures displayed per suite")
    return ap.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    if args.cases < 0:
        print("error: --cases must be non-negative", file=sys.stderr)
        return 2

    suites = [s.strip() for s in args.suites.split(",") if s.strip()]
    unknown = [s for s in suites if s not in _SUITE_RUNNERS]
    if not suites or unknown:
        print(f"error: unknown suite(s): {unknown or '(empty)'} (valid: {', '.join(ALL_SUITES)})", file=sys.stderr)
        return 2

    try:
        stury_bin = resolve_stury_bin(args.bin_path)
    except FileNotFoundError as e:
        print(f"error: {e}", file=sys.stderr)
        return 2

    env = Env(stury_bin)
    env.print_capabilities()
    if args.require_all:
        missing = env.missing_capabilities()
        if missing:
            names = ", ".join(c.name for c in missing)
            print(f"\nerror: --require-all failed; missing capabilities: {names}", file=sys.stderr)
            return 2

    repro = ReproRecorder(args.repro_dir, args.seed, stury_bin)
    print(f"\nRunning suites={','.join(suites)} cases={args.cases} seed={args.seed} extended={args.extended}")
    results: list[SuiteResult] = [
        _SUITE_RUNNERS[s](env, args.cases, args.seed, args.extended, repro)
        for s in suites
    ]

    print_summary(results, show_failures=args.show_failures)
    return 1 if any(r.failed > 0 for r in results) else 0


if __name__ == "__main__":
    sys.exit(main())
