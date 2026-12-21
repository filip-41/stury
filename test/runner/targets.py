"""Declarative compile targets, toolchain lookup, and standard Odin flags."""

from __future__ import annotations

import dataclasses
import os
import platform
import shutil
import subprocess
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent.parent
SRC_ROOT = REPO_ROOT / "src"
BUILD_DIR = REPO_ROOT / "build"
CACHE_DIR = BUILD_DIR / "cache"

# Tracked top-level Odin trees outside the root `stury:` library/test collection.
# Ignored/local directories (`build/`, `lab/`, `tmp/`, `.venv/`, etc.) are skipped via `git ls-files --exclude-standard`.
SEPARATE_TREES = frozenset({"bench"})

VET_FLAGS: tuple[str, ...] = (
    "-vet-unused-variables",
    "-vet-shadowing",
    "-vet-using-stmt",
    "-vet-cast",
    "-vet-semicolon",
    "-vet-tabs",
    "-vet-unused-imports",
    "-strict-style",
)

LINT_FLAGS: tuple[str, ...] = (
    f"-collection:stury={SRC_ROOT}",
    *VET_FLAGS,
    "-warnings-as-errors",
    "-terse-errors",
    "-max-error-count:500",
)

# `odin check` runs in a pool of jobs, so each gets two threads: one per core, the default, overcommits a small machine.
CHECK_THREADS = "-thread-count:2"
# `odin build` / `odin test` also run in parallel; capping threads prevents `J * cpu_count` oversubscription.
BUILD_THREADS = "-thread-count:4"

CROSS_TARGETS: tuple[str, ...] = (
    "linux_amd64",
    "linux_arm64",
    "windows_amd64",
    "linux_riscv64",
)

# Targets checked for Layer 0 freestanding packages (`lib/base/*`).
FREESTANDING_TARGETS: tuple[str, ...] = (
    "freestanding_amd64_sysv",
    "freestanding_wasm32",
    "wasi_wasm32",
)

# Slots a heavy single-module `-o:speed` test-package build takes: each peaks at several GiB of RAM.
DEEP_SPEED_SLOTS = 4
# Slots a medium single-module `-o:speed` build (Wasm probes, separate-module speed tiers) takes to avoid LLVM thrash.
SPEED_SLOTS = 2

# Packages whose x86-64 builds undergo static `tier_check` and multi-tier execution.
@dataclasses.dataclass(frozen=True)
class TierSpec:
    pkg: str
    require: str = "kernel::scan_v3:"
    separate_speed: bool = False
    inlined_skips: tuple[str, ...] = ()
    run_x86_tests: bool = True
    x86_test_names: tuple[str, ...] = ()


# Regex tests of the search prefilter, which is what calls `kernel.index_set`, `index_byte` and `index_bytes`. Tests that
# reach a kernel only incidentally (the automaton and counter tests spend their time elsewhere) run on the host alone.
REGEX_TIER_TESTS: tuple[str, ...] = tuple(f"regex_tests.{n}" for n in (
    "test_invalid_utf8_gives_one_answer_by_every_path",
    "test_ecma_set_prefilter_keeps_the_answers",
    "test_ecma_visited_set_keeps_the_matches",
    "test_exact_prefix_skip_boundaries",
    "test_window_map_prefilter_uses_lead_skip",
    "test_head_skip_steps_over_the_bytes_a_lead_byte_claims",
))

# The tests of `dsv/test` that read texts of every shape through the delimited pass. The others do not reach the pass
# instances, and a run under Rosetta takes the whole package six times.
DSV_TIER_TESTS: tuple[str, ...] = tuple(f"dsv_tests.{n}" for n in (
    "walk_tokens",
    "walked_tokens_span_what_their_kind_says",
    "builds_read_as_tables",
    "scans_agree_with_builds",
    "scans_answer_paths_as_a_build_does",
    "pieces_agree_with_whole_reads",
    "pieces_carry_each_state_across_a_window",
    "parts_build_what_one_thread_builds",
    "records_answer_as_their_own_text",
    "validates_in_two_windows_as_the_whole_text",
    "validates_count_steps_as_builds_do",
    "scans_take_the_columns_of_wide_records_as_builds_do",
    "scans_replay_records_as_they_read_them",
    "records_unclosed_quote_isolation_and_tsv_backslash",
))

# CBOR tests that exercise x86 SIMD kernels (`kernel.utf8_valid`, `index_byte`, and 16-byte SIMD copy/ASCII paths
# in `tokens`, `write_plain`, `marshal`, `records_sync`, and parallel reads).
CBOR_TIER_TESTS: tuple[str, ...] = tuple(f"cbor_tests.{n}" for n in (
    "ill_formed_text_is_refused_or_flagged",
    "reads_agree_on_generated_items",
    "reads_agree_on_the_appendix",
    "records_at_a_path_agree_with_the_build",
    "pieces_agree_with_whole_reads",
    "pieces_agree_on_generated_items",
    "records_in_pieces_agree_with_whole_records",
    "builds_on_threads_agree",
    "builds_on_long_texts_agree",
    "parallel_cbor_validate_and_typed",
    "appendix_a_items_write_and_read_back",
    "cbor_marshal_specs_roundtrip_and_order",
    "unmarshal_agrees_with_the_build",
))

# XML tests that exercise `xml::span_v3`, block framing, `kernel.skip_ws`/`index_byte`, and SIMD write/marshal paths.
XML_TIER_TESTS: tuple[str, ...] = tuple(f"xml_tests.{n}" for n in (
    "ill_formed_text_is_refused_or_flagged",
    "well_formed_texts_are_accepted",
    "ill_formed_texts_are_refused_at_their_byte",
    "walk_tokens_and_controls",
    "units_frame_in_blocks_as_byte_by_byte",
    "reads_agree_on_generated_documents",
    "xml_walks_keep_the_hook_protocol",
    "pieces_agree_with_whole_reads",
    "pieces_agree_on_generated_documents",
    "parts_build_what_one_thread_builds",
    "parts_build_the_piece_texts",
    "xml_texts_write_as_themselves",
    "suite_documents_write_and_read_back",
    "a_value_marshals_to_its_element",
))

TIER_SPECS: dict[str, TierSpec] = {
    "src/lib/base/kernel/test": TierSpec("src/lib/base/kernel/test"),
    "src/lib/base/regex/test": TierSpec("src/lib/base/regex/test", require="::set_v3", separate_speed=True, x86_test_names=REGEX_TIER_TESTS),
    "src/formats/dsv/test": TierSpec(
        "src/formats/dsv/test",
        require="dsv::pass_default_v3:",
        separate_speed=True,
        inlined_skips=(
            'dsv::line_end_v3:proc"contextless"(src:[]u8,start:int,S:$$1,',
            'dsv::line_end_v3:proc"contextless"(src:[]u8,start:int,S:$$2,',
        ),
        x86_test_names=DSV_TIER_TESTS,
    ),
    "src/formats/cbor/test": TierSpec("src/formats/cbor/test", separate_speed=True, x86_test_names=CBOR_TIER_TESTS),
    "src/formats/xml/test": TierSpec("src/formats/xml/test", require="xml::span_v3:", separate_speed=True, x86_test_names=XML_TIER_TESTS),
    "src/formats/json/test": TierSpec("src/formats/json/test", require="json::string_span_v3:", run_x86_tests=False),
    "src/formats/html/test": TierSpec("src/formats/html/test", require="::stop_at_v3", separate_speed=True, run_x86_tests=False),
    "src/formats/yaml/test": TierSpec("src/formats/yaml/test", require="yaml::classify_block_v3", run_x86_tests=False),
    "src/engine/test": TierSpec(
        "src/engine/test",
        require="::spine_quote_run_v3",
        separate_speed=True,
        # Under `-use-separate-modules`, polymorphic `json` wrappers split across CUs cannot inline into `kernel` or
        # `json` helpers (`src/formats/json/test` checks all `json::*_v3` procs in single-module `-o:speed`).
        inlined_skips=(
            "json::count_lines_records_v3:",
            "json::st_colon_v3:",
            "json::st_string_v3:",
            "json::st_string_escaped_v3:",
            "json::st_string_escaped_utf8_v3:",
            "json::st_skip_string_v3:",
            "json::st_skip_string_escaped_v3:",
            "json::st_skip_string_escaped_utf8_v3:",
            "json::number_blocks_run_v3:",
            "json::lex_on_v3:",
            "json::lex_pair_v3:",
            "json::scan_depth0_seam_v3:",
        ),
        run_x86_tests=False,
    ),
}

HOST_OS = platform.system().lower()
_MACHINE = platform.machine().lower()
HOST_ARCH = (
    "amd64" if _MACHINE in ("x86_64", "amd64")
    else "arm64" if _MACHINE in ("aarch64", "arm64")
    else "riscv64" if _MACHINE == "riscv64"
    else _MACHINE
)
EXE_SUFFIX = ".exe" if os.name == "nt" else ""


def find_odin(override: str | None = None) -> str:
    cand = override or os.environ.get("ODIN") or "odin"
    resolved = shutil.which(cand)
    if resolved:
        return resolved
    if Path(cand).is_file():
        return str(Path(cand).resolve())
    raise SystemExit(f"odin compiler not found: {cand!r} (set ODIN=/path/to/odin)")


def find_llvm_tool(name: str, env_var: str) -> str | None:
    if val := os.environ.get(env_var):
        return val
    if resolved := shutil.which(name):
        return resolved
    for prefix in (
        "/opt/homebrew/opt/llvm@22/bin",
        "/opt/homebrew/opt/lld@22/bin",
        "/usr/local/opt/llvm@22/bin",
        "/usr/local/opt/lld@22/bin",
        "/usr/lib/llvm-22/bin",
    ):
        cand = Path(prefix) / name
        if cand.is_file():
            return str(cand)
    return None


def find_node() -> str | None:
    return os.environ.get("NODE") or shutil.which("node")


def has_rosetta() -> bool:
    if HOST_OS != "darwin" or HOST_ARCH != "arm64":
        return False
    r = subprocess.run(["arch", "-x86_64", "/usr/bin/true"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return r.returncode == 0


def sanitizer_env() -> dict[str, str]:
    env = dict(os.environ)
    env["ASAN_OPTIONS"] = "detect_leaks=0"
    env["TSAN_OPTIONS"] = "atexit_sleep_ms=0"
    if HOST_OS == "darwin":
        san_llvm = os.environ.get("SAN_LLVM", "/opt/homebrew/opt/llvm@22/bin")
        if Path(san_llvm).is_dir():
            env["PATH"] = f"{san_llvm}{os.pathsep}{env.get('PATH', '')}"
    return env


def test_defines(
    *,
    timeout_seconds: int = 120,
    parallel_from_zero: bool = False,
    rounds: int | None = None,
    seed: int | None = None,
    tier: int | None = None,
    threads: int | None = None,
    names: str | None = None,
) -> list[str]:
    flags = [
        f"-collection:stury={SRC_ROOT}",
        "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
        f"-define:TEST_TIMEOUT_SECONDS={timeout_seconds}",
    ]
    if parallel_from_zero:
        flags.append("-define:BUILD_PARALLEL_FROM=0")
    if rounds is not None:
        flags.append(f"-define:ROUNDS={rounds}")
    if seed is not None:
        flags.append(f"-define:SEED={seed}")
    if tier is not None:
        flags.append(f"-define:TIER={tier}")
    if threads is not None:
        flags.append(f"-define:ODIN_TEST_THREADS={threads}")
    if names:
        flags.append(f"-define:ODIN_TEST_NAMES={names}")
    return flags
