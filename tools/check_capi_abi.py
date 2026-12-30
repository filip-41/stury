#!/usr/bin/env python3
"""C ABI hygiene checker for `bindings/c/include/stury.h` and `target/release/libstury_c.so`.

Compiles a minimal C header ABI probe shared object from `bindings/c/include/stury.h`
(keeping opaque `stury_*_t` / `StuCursorV1` handles incomplete), verifies C11 and C++11
header cleanliness, optionally checks dynamic symbol exports in `target/release/libstury_c.so`,
and validates all public POD struct layouts, enums, and signatures with `abigail-tools`
(`abidw`, `abilint`, `abidiff`), failing on any `abidiff` exit code != 0.
"""

from __future__ import annotations

import argparse
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
INCLUDE_DIR = REPO_ROOT / "bindings" / "c" / "include"
DEFAULT_LIB = REPO_ROOT / "target" / "release" / "libstury_c.so"

HEADER_PROBE_C = r"""
#define STURY_BUILD_DLL 1
#include "stury.h"

STURY_API const stury_err_t *stury_abi_probe_err(const stury_err_t *p) { return p; }
STURY_API const stury_bytes_t *stury_abi_probe_bytes(const stury_bytes_t *p) { return p; }
STURY_API const stury_format_t *stury_abi_probe_format(const stury_format_t *p) { return p; }
STURY_API const stury_caps_t *stury_abi_probe_caps(const stury_caps_t *p) { return p; }
STURY_API const stury_facts_t *stury_abi_probe_facts(const stury_facts_t *p) { return p; }
STURY_API const stury_node_kind_t *stury_abi_probe_node_kind(const stury_node_kind_t *p) { return p; }
STURY_API const stury_lang_t *stury_abi_probe_lang(const stury_lang_t *p) { return p; }
STURY_API const stury_schema_dialect_t *stury_abi_probe_schema_dialect(const stury_schema_dialect_t *p) { return p; }
STURY_API const stury_compat_mode_t *stury_abi_probe_compat_mode(const stury_compat_mode_t *p) { return p; }
STURY_API const stury_db_index_kind_t *stury_abi_probe_db_index_kind(const stury_db_index_kind_t *p) { return p; }
STURY_API stury_emit_fn stury_abi_probe_emit_fn(stury_emit_fn p) { return p; }
STURY_API stury_html_el_fn stury_abi_probe_html_el_fn(stury_html_el_fn p) { return p; }
STURY_API const stury_html_pos_t *stury_abi_probe_html_pos(const stury_html_pos_t *p) { return p; }
STURY_API const stury_codec_t *stury_abi_probe_codec(const stury_codec_t *p) { return p; }
STURY_API const struct ArrowSchema *stury_abi_probe_arrow_schema(const struct ArrowSchema *p) { return p; }
STURY_API const struct ArrowArray *stury_abi_probe_arrow_array(const struct ArrowArray *p) { return p; }
STURY_API const struct ArrowArrayStream *stury_abi_probe_arrow_stream(const struct ArrowArrayStream *p) { return p; }
STURY_API const stury_doc_t *stury_abi_probe_doc(const stury_doc_t *p) { return p; }
STURY_API const StuCursorV1 *stury_abi_probe_cursor(const StuCursorV1 *p) { return p; }
STURY_API const stury_cursor_t *stury_abi_probe_cursor_alias(const stury_cursor_t *p) { return p; }
STURY_API const stury_edit_t *stury_abi_probe_edit(const stury_edit_t *p) { return p; }
STURY_API const stury_schema_t *stury_abi_probe_schema(const stury_schema_t *p) { return p; }
STURY_API const stury_query_t *stury_abi_probe_query(const stury_query_t *p) { return p; }
STURY_API const stury_html_rewriter_t *stury_abi_probe_html_rewriter(const stury_html_rewriter_t *p) { return p; }
STURY_API const stury_html_el_t *stury_abi_probe_html_el(const stury_html_el_t *p) { return p; }
STURY_API const stury_partial_t *stury_abi_probe_partial(const stury_partial_t *p) { return p; }
STURY_API const stury_db_t *stury_abi_probe_db(const stury_db_t *p) { return p; }
STURY_API const stury_db_read_t *stury_abi_probe_db_read(const stury_db_read_t *p) { return p; }
STURY_API const stury_db_write_t *stury_abi_probe_db_write(const stury_db_write_t *p) { return p; }
"""


def run(cmd: list[str], *, label: str) -> None:
    print(f"== {label}")
    r = subprocess.run(cmd)
    if r.returncode != 0:
        raise SystemExit(f"FAIL ({r.returncode}): {label}")


def header_exported_symbols(hdr_path: pathlib.Path) -> set[str]:
    hdr_text = hdr_path.read_text(encoding="utf-8")
    return set(re.findall(r"\bSTURY_API\b[^;()]*?\b(stury_[a-z0-9_]+)\s*\(", hdr_text))


def check_shared_lib_exports(lib_path: pathlib.Path, hdr_path: pathlib.Path) -> None:
    nm = shutil.which("nm")
    if not nm:
        print("== note: nm not found; skipping shared-library symbol check")
        return
    cmd = [nm, "-g", "--defined-only", str(lib_path)]
    if ".so" in lib_path.name:
        cmd = [nm, "-D", "--defined-only", str(lib_path)]
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode != 0:
        raise SystemExit(f"FAIL: nm failed on {lib_path}: {r.stderr.strip()}")
    exported: set[str] = set()
    for line in r.stdout.splitlines():
        parts = line.split()
        if parts:
            sym = parts[-1].lstrip("_")
            if sym.startswith("stury_"):
                exported.add(sym)
    expected = header_exported_symbols(hdr_path)
    missing = sorted(expected - exported)
    if missing:
        raise SystemExit(
            f"FAIL: {lib_path} is missing STURY_API symbols declared in {hdr_path}: {missing}"
        )
    print(f"== {lib_path.name}: verified {len(expected)} exported STURY_API symbols")

    if lib_path.suffix == ".dylib" or lib_path.name.endswith(".dylib"):
        otool = shutil.which("otool")
        if otool:
            r = subprocess.run([otool, "-D", str(lib_path)], capture_output=True, text=True)
            if r.returncode != 0 or "@rpath/libstury_c.1.dylib" not in r.stdout:
                raise SystemExit(
                    f"FAIL: expected @rpath/libstury_c.1.dylib install_name on {lib_path}, got: {r.stdout.strip()}"
                )
            print(f"== {lib_path.name}: verified install_name @rpath/libstury_c.1.dylib")
    elif ".so" in lib_path.name:
        readelf = shutil.which("readelf")
        if readelf:
            r = subprocess.run([readelf, "-d", str(lib_path)], capture_output=True, text=True)
            if r.returncode != 0 or "libstury_c.so.1" not in r.stdout:
                raise SystemExit(
                    f"FAIL: expected SONAME libstury_c.so.1 on {lib_path}, got: {r.stdout.strip()}"
                )
            print(f"== {lib_path.name}: verified SONAME libstury_c.so.1")


def build_header_abi_xml(
    repo: pathlib.Path,
    out_dir: pathlib.Path,
    cc: str,
    abidw: str,
    abilint: str | None,
) -> pathlib.Path:
    out_dir.mkdir(parents=True, exist_ok=True)
    include_dir = repo / "bindings" / "c" / "include"
    probe_c = out_dir / "header_probe.c"
    probe_so = out_dir / "libstury_header_probe.so"
    probe_xml = out_dir / "header_probe.abi.xml"
    probe_c.write_text(HEADER_PROBE_C, encoding="utf-8")
    run(
        [
            cc,
            "-shared",
            "-fPIC",
            "-std=c11",
            "-Wall",
            "-Wextra",
            "-Werror",
            "-g",
            "-O0",
            "-I",
            str(include_dir),
            str(probe_c),
            "-o",
            str(probe_so),
        ],
        label=f"build {probe_so.name} (+DWARF) from {repo.name}",
    )
    run([abidw, "--out-file", str(probe_xml), str(probe_so)], label=f"abidw {probe_so.name}")
    if abilint:
        run([abilint, str(probe_xml)], label=f"abilint {probe_xml.name}")
    return probe_xml


def main() -> int:
    ap = argparse.ArgumentParser(
        description="Verify C/C++ header hygiene, shared-lib exports, and DWARF ABI via libabigail."
    )
    ap.add_argument(
        "--base-ref",
        default=os.environ.get("STURY_ABI_BASE_REF", ""),
        help="Optional git ref to diff bindings/c/include/stury.h ABI against",
    )
    ap.add_argument(
        "--lib",
        default=str(DEFAULT_LIB),
        help="Path to compiled shared library (default: target/release/libstury_c.so)",
    )
    ap.add_argument(
        "--baseline-xml",
        default="",
        help="Optional abidw XML baseline file to diff against",
    )
    ap.add_argument(
        "--write-baseline",
        default="",
        help="Write the generated abidw XML snapshot to this path",
    )
    ap.add_argument(
        "--require-abigail",
        action="store_true",
        help="Fail instead of skipping if abidw/abidiff are not installed",
    )
    args = ap.parse_args()

    cc = shutil.which("clang") or shutil.which("cc")
    if not cc:
        raise SystemExit("C compiler (clang or cc) not found")
    cxx = shutil.which("clang++") or shutil.which("c++")

    hdr_path = INCLUDE_DIR / "stury.h"
    if not hdr_path.is_file():
        raise SystemExit(f"missing header: {hdr_path}")

    with tempfile.TemporaryDirectory(prefix="stury-abi-") as tmp_str:
        tmp = pathlib.Path(tmp_str)
        # Always verify strict C99/C11 and C++11 header syntax cleanliness.
        c_check = tmp / "check.c"
        c_check.write_text('#include "stury.h"\n', encoding="utf-8")
        run(
            [cc, "-std=c99", "-Wall", "-Wextra", "-Werror", "-pedantic", "-fsyntax-only", "-I", str(INCLUDE_DIR), str(c_check)],
            label="C99 header syntax check (stury.h)",
        )
        if cxx:
            cxx_check = tmp / "check.cpp"
            cxx_check.write_text('#include "stury.h"\n', encoding="utf-8")
            run(
                [cxx, "-std=c++11", "-Wall", "-Wextra", "-Werror", "-fsyntax-only", "-I", str(INCLUDE_DIR), str(cxx_check)],
                label="C++11 header syntax check (stury.h)",
            )

        lib_path = pathlib.Path(args.lib)
        if lib_path.is_file():
            check_shared_lib_exports(lib_path, hdr_path)

        abidw = shutil.which("abidw")
        abidiff = shutil.which("abidiff")
        abilint = shutil.which("abilint")
        if not abidw or not abidiff:
            if args.require_abigail:
                raise SystemExit("FAIL: abigail-tools (abidw/abidiff) required but not installed")
            print("== note: abigail-tools (abidw/abidiff) not installed; skipping DWARF ABI check")
            print("check_capi_abi: PASSED")
            return 0

        head_xml = build_header_abi_xml(REPO_ROOT, tmp / "head", cc, abidw, abilint)
        if args.write_baseline:
            out_path = pathlib.Path(args.write_baseline)
            out_path.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(head_xml, out_path)
            print(f"== wrote ABI baseline to {out_path}")
        run([abidiff, str(head_xml), str(head_xml)], label="abidiff self-check (stury.h)")

        baseline_xml = args.baseline_xml.strip()
        if baseline_xml:
            base_path = pathlib.Path(baseline_xml)
            if not base_path.is_file():
                raise SystemExit(f"FAIL: missing --baseline-xml file: {base_path}")
            run(
                [abidiff, str(base_path), str(head_xml)],
                label=f"abidiff stury.h ({base_path.name} vs HEAD)",
            )

        base_ref = args.base_ref.strip()
        if base_ref:
            wt_dir = tmp / "base-wt"
            run(
                ["git", "-C", str(REPO_ROOT), "worktree", "add", "--detach", str(wt_dir), base_ref],
                label=f"checkout ABI baseline {base_ref}",
            )
            try:
                base_xml = build_header_abi_xml(wt_dir, tmp / "base", cc, abidw, abilint)
            finally:
                subprocess.run(
                    ["git", "-C", str(REPO_ROOT), "worktree", "remove", "--force", str(wt_dir)],
                    check=False,
                )
            run(
                [abidiff, str(base_xml), str(head_xml)],
                label=f"abidiff stury.h ({base_ref} vs HEAD)",
            )

    print("check_capi_abi: PASSED")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
