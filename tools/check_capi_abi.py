#!/usr/bin/env python3
"""Linux C ABI hygiene checker for `src/capi/stury.h`.

Compiles a minimal C header ABI probe shared object from `stury.h` (keeping opaque
`stury_*_t` handles incomplete so internal Odin DWARF layouts never cause false
positives) and validates all public POD struct layouts, field offsets, enums, and
function/callback signatures with `abigail-tools` (`abidw`, `abilint`, `abidiff`),
failing on any `abidiff` exit code != 0.
"""

from __future__ import annotations

import argparse
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import test_capi  # noqa: E402

HEADER_PROBE_C = r"""
#define STURY_BUILD_DLL 1
#include "stury.h"

STURY_API const stury_err_t *stury_abi_probe_err(const stury_err_t *p) { return p; }
STURY_API const stury_budget_t *stury_abi_probe_budget(const stury_budget_t *p) { return p; }
STURY_API const stury_write_opts_t *stury_abi_probe_write_opts(const stury_write_opts_t *p) { return p; }
STURY_API const stury_html_rewriter_opts_t *stury_abi_probe_html_opts(const stury_html_rewriter_opts_t *p) { return p; }
STURY_API const stury_build_opts_t *stury_abi_probe_build_opts(const stury_build_opts_t *p) { return p; }
STURY_API const stury_eval_opts_t *stury_abi_probe_eval_opts(const stury_eval_opts_t *p) { return p; }
STURY_API stury_emit_fn stury_abi_probe_emit(stury_emit_fn fn) { return fn; }
STURY_API stury_query_lang_t stury_abi_probe_query_lang(stury_query_lang_t lang) { return lang; }
STURY_API stury_source_resolve_fn stury_abi_probe_resolve(stury_source_resolve_fn fn) { return fn; }
STURY_API const struct ArrowSchema *stury_abi_probe_arrow_schema(const struct ArrowSchema *p) { return p; }
STURY_API const struct ArrowArray *stury_abi_probe_arrow_array(const struct ArrowArray *p) { return p; }
STURY_API const struct ArrowArrayStream *stury_abi_probe_arrow_stream(const struct ArrowArrayStream *p) { return p; }
STURY_API stury_arrow_flags_t stury_abi_probe_arrow_flags(stury_arrow_flags_t f) { return f; }
STURY_API stury_partial_status_t stury_abi_probe_partial_status(stury_partial_status_t s) { return s; }
STURY_API const stury_partial_state_t *stury_abi_probe_partial_state(const stury_partial_state_t *p) { return p; }
STURY_API stury_store_io_err_t stury_abi_probe_store_io_err(stury_store_io_err_t e) { return e; }
STURY_API stury_store_keep_raw_t stury_abi_probe_store_keep_raw(stury_store_keep_raw_t m) { return m; }
STURY_API stury_store_search_flags_t stury_abi_probe_store_search_flags(stury_store_search_flags_t f) { return f; }
STURY_API const stury_store_stat_t *stury_abi_probe_store_stat(const stury_store_stat_t *p) { return p; }
STURY_API stury_store_alloc_fn stury_abi_probe_store_alloc_fn(stury_store_alloc_fn fn) { return fn; }
STURY_API stury_store_dir_emit_fn stury_abi_probe_store_dir_emit_fn(stury_store_dir_emit_fn fn) { return fn; }
STURY_API const stury_store_io_t *stury_abi_probe_store_io(const stury_store_io_t *p) { return p; }
"""


def build_header_abi_xml(
    repo: pathlib.Path,
    out_dir: pathlib.Path,
    cc: str,
    abidw: str,
    abilint: str | None,
) -> pathlib.Path:
    out_dir.mkdir(parents=True, exist_ok=True)
    capi_dir = repo / "src" / "capi"
    probe_c = out_dir / "header_probe.c"
    probe_so = out_dir / "libstury_header_probe.so"
    probe_xml = out_dir / "header_probe.abi.xml"
    probe_c.write_text(HEADER_PROBE_C, encoding="utf-8")
    test_capi.run(
        [cc, "-shared", "-fPIC", "-std=c11", "-Wall", "-Wextra", "-Werror", "-g", "-O0", "-I", str(capi_dir), str(probe_c), "-o", str(probe_so)],
        label=f"build {probe_so.name} (+DWARF) from {repo.name}",
    )
    test_capi.run([abidw, "--out-file", str(probe_xml), str(probe_so)], label=f"abidw {probe_so.name}")
    if abilint:
        test_capi.run([abilint, str(probe_xml)], label=f"abilint {probe_xml.name}")
    return probe_xml


def main() -> int:
    ap = argparse.ArgumentParser(description="Verify Linux C ABI struct layouts and signatures via libabigail.")
    ap.add_argument("--base-ref", default=os.environ.get("STURY_ABI_BASE_REF", ""), help="Optional git ref to diff stury.h ABI against")
    args = ap.parse_args()

    cc = shutil.which("clang") or shutil.which("cc")
    if not cc:
        raise SystemExit("C compiler (clang or cc) not found")
    abidw = shutil.which("abidw")
    abidiff = shutil.which("abidiff")
    abilint = shutil.which("abilint")
    if not abidw or not abidiff:
        print("== note: abigail-tools (abidw/abidiff) not installed; skipping DWARF ABI check")
        return 0

    test_capi.BUILD_CAPI_DIR.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=test_capi.BUILD_CAPI_DIR, prefix="abi-") as tmp_str:
        tmp = pathlib.Path(tmp_str)
        head_xml = build_header_abi_xml(test_capi.REPO_ROOT, tmp / "head", cc, abidw, abilint)
        test_capi.run([abidiff, str(head_xml), str(head_xml)], label="abidiff self-check (stury.h)")

        base_ref = args.base_ref.strip()
        if base_ref:
            wt_dir = tmp / "base-wt"
            test_capi.run(["git", "-C", str(test_capi.REPO_ROOT), "worktree", "add", "--detach", str(wt_dir), base_ref], label=f"checkout ABI baseline {base_ref}")
            try:
                base_xml = build_header_abi_xml(wt_dir, tmp / "base", cc, abidw, abilint)
            finally:
                subprocess.run(["git", "-C", str(test_capi.REPO_ROOT), "worktree", "remove", "--force", str(wt_dir)], check=False)
            test_capi.run([abidiff, str(base_xml), str(head_xml)], label=f"abidiff stury.h ({base_ref} vs HEAD)")

    print("check_capi_abi: PASSED")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
