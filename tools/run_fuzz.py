#!/usr/bin/env python3
"""Builds ASan-instrumented libstury and runs libFuzzer targets under fuzz/.

Usage:
  python3 tools/run_fuzz.py --seconds 5
  python3 tools/run_fuzz.py --targets parse,edit --seconds 30 --artifacts-dir build/fuzz/crashes
"""

from __future__ import annotations

import argparse
import os
import pathlib
import platform
import shutil
import subprocess
import sys
import tempfile

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import test_capi  # noqa: E402

FUZZ_DIR = test_capi.REPO_ROOT / "test" / "fuzz"
BUILD_FUZZ_DIR = test_capi.REPO_ROOT / "build" / "fuzz"

TARGETS = {
    "parse": (FUZZ_DIR / "fuzz_parse.c", FUZZ_DIR / "corpus" / "parse"),
    "edit": (FUZZ_DIR / "fuzz_edit.c", FUZZ_DIR / "corpus" / "edit"),
    "query_schema": (FUZZ_DIR / "fuzz_query_schema.c", FUZZ_DIR / "corpus" / "query_schema"),
    "xpath": (FUZZ_DIR / "fuzz_xpath.c", FUZZ_DIR / "corpus" / "xpath"),
    "sql": (FUZZ_DIR / "fuzz_sql.c", FUZZ_DIR / "corpus" / "sql"),
    "css": (FUZZ_DIR / "fuzz_css.c", FUZZ_DIR / "corpus" / "css"),
}


def find_libfuzzer_clang() -> tuple[str | None, str | None]:
    """Finds an LLVM Clang with -fsanitize=fuzzer,address (Apple Clang omits libFuzzer)."""
    candidates: list[str] = []
    if os.environ.get("FUZZ_CC"):
        candidates.append(os.environ["FUZZ_CC"])
    if os.environ.get("SAN_LLVM"):
        candidates.append(str(pathlib.Path(os.environ["SAN_LLVM"]) / "clang"))
    if platform.system() == "Darwin":
        for prefix in ("/opt/homebrew/opt", "/usr/local/opt"):
            for ver in ("llvm@22", "llvm@21", "llvm@20", "llvm"):
                candidates.append(f"{prefix}/{ver}/bin/clang")
    else:
        for ver in ("22", "21", "20", "19", "18"):
            candidates.append(f"/usr/lib/llvm-{ver}/bin/clang")
    for name in ("clang-22", "clang-21", "clang-20", "clang-19", "clang-18", "clang"):
        found = shutil.which(name)
        if found:
            candidates.append(found)

    seen: set[str] = set()
    with tempfile.TemporaryDirectory(prefix="stury-fuzz-probe-") as tmp_str:
        probe_out = pathlib.Path(tmp_str) / "probe"
        for cc in candidates:
            if not cc or cc in seen or not (pathlib.Path(cc).is_file() and os.access(cc, os.X_OK)):
                continue
            seen.add(cc)
            probe = subprocess.run(
                [cc, "-x", "c", "-", "-fsanitize=fuzzer,address", "-o", str(probe_out)],
                input="int LLVMFuzzerTestOneInput(const unsigned char *d, unsigned long n) { (void)d; (void)n; return 0; }\n",
                text=True,
                capture_output=True,
            )
            if probe.returncode == 0:
                bin_dir = str(pathlib.Path(cc).resolve().parent)
                # Never prepend system /usr/bin ahead of versioned LLVM toolchains on PATH.
                extra_dir = None if bin_dir in ("/usr/bin", "/bin") else bin_dir
                return cc, extra_dir
    return None, None


def main() -> int:
    ap = argparse.ArgumentParser(description="Build and run stury libFuzzer targets.")
    ap.add_argument("--odin", default=test_capi.default_odin(), help="Path to odin compiler")
    ap.add_argument("--targets", default="parse,edit,query_schema", help="Comma-separated targets (parse,edit,query_schema)")
    ap.add_argument("--seconds", type=int, default=5, help="Max fuzzing seconds per target (default: 5)")
    ap.add_argument("--runs", type=int, default=-1, help="Optional fixed libFuzzer -runs=N override")
    ap.add_argument("--build-only", action="store_true", help="Build libstury and fuzz targets without executing")
    ap.add_argument("--artifacts-dir", type=pathlib.Path, default=BUILD_FUZZ_DIR / "artifacts", help="Crash artifact directory")
    args = ap.parse_args()

    selected = [t.strip() for t in args.targets.split(",") if t.strip()]
    for t in selected:
        if t not in TARGETS:
            raise SystemExit(f"unknown fuzz target {t!r}; choose from {', '.join(TARGETS)}")

    odin = shutil.which(args.odin) or args.odin
    if not (pathlib.Path(odin).is_file() and os.access(odin, os.X_OK)):
        raise SystemExit(f"odin compiler not found: {args.odin!r} (set ODIN=/path/to/odin)")

    fuzz_cc, fuzz_bin_dir = find_libfuzzer_clang()
    if not fuzz_cc:
        raise SystemExit(
            "no clang with libFuzzer (-fsanitize=fuzzer,address) found; "
            "install LLVM clang (`brew install llvm@22` on macOS or `apt install clang-22` on Linux) or set FUZZ_CC"
        )
    print(f"== using libFuzzer compiler: {fuzz_cc}")

    BUILD_FUZZ_DIR.mkdir(parents=True, exist_ok=True)
    args.artifacts_dir.mkdir(parents=True, exist_ok=True)

    env = os.environ.copy()
    if fuzz_bin_dir:
        env["PATH"] = f"{fuzz_bin_dir}:{env.get('PATH', '')}"

    with tempfile.TemporaryDirectory(dir=BUILD_FUZZ_DIR, prefix="lsan-") as probe_tmp:
        lsan_flag = "1" if test_capi.probe_lsan_supported(fuzz_cc, env, pathlib.Path(probe_tmp)) else "0"
    env.setdefault("ASAN_OPTIONS", f"detect_leaks={lsan_flag}:abort_on_error=1:allocator_may_return_null=1")

    soname_file, link_file, soname_id = test_capi.shared_names()
    lib_path = BUILD_FUZZ_DIR / soname_file
    link_path = BUILD_FUZZ_DIR / link_file
    link_flags = test_capi.shared_linker_flags(BUILD_FUZZ_DIR, soname_id, hide_internal=False)

    test_capi.run(
        [
            odin,
            "build",
            str(test_capi.CAPI_DIR),
            "-build-mode:shared",
            "-no-entry-point",
            f"-collection:stury={test_capi.SRC_ROOT}",
            "-o:minimal",
            "-debug",
            "-sanitize:address",
            *link_flags,
            f"-out:{lib_path}",
        ],
        env=env,
        label="build libstury (shared + ASan)",
    )
    if link_path != lib_path:
        if link_path.exists() or link_path.is_symlink():
            link_path.unlink()
        link_path.symlink_to(lib_path.name)

    for name in selected:
        src_c, corpus_dir = TARGETS[name]
        bin_path = BUILD_FUZZ_DIR / f"fuzz_{name}"
        test_capi.run(
            [
                fuzz_cc,
                "-std=c11",
                "-Wall",
                "-Wextra",
                "-Werror",
                "-g",
                "-O1",
                "-fsanitize=fuzzer,address",
                str(src_c),
                str(link_path),
                *test_capi.pthread_flags(),
                *test_capi.rpath_flags(BUILD_FUZZ_DIR),
                "-o",
                str(bin_path),
            ],
            env=env,
            label=f"compile fuzz_{name} (libFuzzer + ASan)",
        )
        if args.build_only:
            continue

        work_corpus = BUILD_FUZZ_DIR / "work-corpus" / name
        work_corpus.mkdir(parents=True, exist_ok=True)
        cmd = [
            str(bin_path),
            str(work_corpus),
            str(corpus_dir),
            f"-artifact_prefix={args.artifacts_dir}/{name}-",
            "-max_len=8192",
            "-timeout=10",
            "-rss_limit_mb=2048",
            "-print_final_stats=1",
            f"-runs={args.runs}" if args.runs >= 0 else f"-max_total_time={args.seconds}",
        ]
        span = f"{args.runs} runs" if args.runs >= 0 else f"{args.seconds}s"
        test_capi.run(cmd, env=env, label=f"run fuzz_{name} ({span})")

    print("== fuzz build completed" if args.build_only else "== fuzz run completed with 0 crashes")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
