#!/usr/bin/env python3
"""Builds coverage-guided (LLVM O1/O2 -> SanitizerCoverage -> ASan/TSan) stury fuzz targets and runs libFuzzer.

Pipeline for Odin packages (`test/fuzz/harness/` and `src/capi/`):
  1. `odin build ... -build-mode:llvm-ir -no-entry-point -use-separate-modules` emits un-ASan'd LLVM IR
     (with `-define:STURY_ASAN=true` for ASan builds so SIMD over-reads and `preserve/none` bridges stay safe).
  2. Parallel, SHA-256-cached `opt` runs `default<O1/O2>,sancov-module,asan` (stury allowlisted modules) or
     `default<O1/O2>,asan` (stdlib/harness modules), piping bitcode directly into `llc` (no `.bc` temp files).
     Running optimization BEFORE `sancov` and `sancov` BEFORE `asan` eliminates stack-local ASan checks,
     ASan shadow-byte edge counters, and `(0, 0)` TORC pollution.
  3. `llvm-ar rcs` packs a static archive; `clang -fsanitize=fuzzer,...` links `test/fuzz/driver.c` with dead-stripping.

Usage:
  python3 tools/run_fuzz.py --targets json --seconds 10
  python3 tools/run_fuzz.py --targets all --replay
  python3 tools/run_fuzz.py --targets json --repro build/fuzz/artifacts/json-crash-xxx
"""

from __future__ import annotations

import argparse
import concurrent.futures
import dataclasses
import hashlib
import os
import pathlib
import platform
import re
import shutil
import subprocess
import sys
import tempfile

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import test_capi  # noqa: E402

FUZZ_DIR = test_capi.REPO_ROOT / "test" / "fuzz"
HARNESS_DIR = FUZZ_DIR / "harness"
DRIVER_C = FUZZ_DIR / "driver.c"
CORPUS_DIR = FUZZ_DIR / "corpus"
REGRESSIONS_DIR = FUZZ_DIR / "regressions"
DICTS_DIR = FUZZ_DIR / "dicts"
BUILD_FUZZ_DIR = test_capi.REPO_ROOT / "build" / "fuzz"

DEFAULT_TIMEOUT = 10
LLVM_VERS = ("22", "21", "20", "19", "18")


@dataclasses.dataclass(frozen=True)
class TargetSpec:
    name: str
    group: str  # harness subpackage under test/fuzz/harness/<group>, or "capi"
    suite: str  # domain suite: codecs, formats, ops, query, schema, runtime
    dict_name: str | None = None
    max_len: int = 16384
    min_cov: int = 50


# Per-group SanitizerCoverage package allowlists for groups that import a broad umbrella
# (e.g. `engine` or `cli`) solely for a narrow subsystem. Matched against the Odin module's
# base package name (exact match or `<prefix>_*`). None = all stury `src/` packages.
GROUP_SANCOV_ALLOW: dict[str, tuple[str, ...]] = {
    "compress": ("zstd", "engine", "compress"),
    "cli_config": ("cli", "toml", "json"),
}

_STURY_PKGS_CACHE: frozenset[str] | None = None
_PKG_DECL_RE = re.compile(r"^\s*package\s+([A-Za-z_][A-Za-z0-9_]*)\b", re.M)


def _discover_stury_packages() -> frozenset[str]:
    """Discovers Odin package names under `src/` so stdlib and `fuzz_*` harnesses are never sancov-instrumented."""
    global _STURY_PKGS_CACHE
    if _STURY_PKGS_CACHE is not None:
        return _STURY_PKGS_CACHE
    pkgs: set[str] = set()
    for p in test_capi.SRC_ROOT.rglob("*.odin"):
        if "test" in p.relative_to(test_capi.SRC_ROOT).parts:
            continue
        try:
            head = p.read_text(encoding="utf-8", errors="ignore")[:512]
        except OSError:
            continue
        m = _PKG_DECL_RE.search(head)
        if m:
            pkgs.add(m.group(1))
    _STURY_PKGS_CACHE = frozenset(pkgs)
    return _STURY_PKGS_CACHE


def _should_sancov_module(ll_stem: str, group: str) -> bool:
    base = ll_stem.split("-", 1)[0].split("$", 1)[0]
    if base.startswith("fuzz_") or base == "fuzz":
        return False
    group_allow = GROUP_SANCOV_ALLOW.get(group)
    if group_allow is not None:
        return any(base == pref or base.startswith(f"{pref}_") for pref in group_allow)
    return base in _discover_stury_packages()


TARGETS: dict[str, TargetSpec] = {
    # Codecs: binary, compression, transcoding, columnar, and spreadsheet formats.
    "zstd": TargetSpec("zstd", "zstd", "codecs", dict_name="zstd", max_len=16384, min_cov=100),
    "encoding": TargetSpec("encoding", "zstd", "codecs", dict_name="encoding", max_len=16384, min_cov=60),
    "compress": TargetSpec("compress", "compress", "codecs", dict_name="compress", max_len=32768, min_cov=100),
    "parquet": TargetSpec("parquet", "columnar", "codecs", dict_name="parquet", max_len=65536, min_cov=120),
    "arrow": TargetSpec("arrow", "columnar", "codecs", dict_name="arrow", max_len=65536, min_cov=120),
    "sheet": TargetSpec("sheet", "sheet", "codecs", dict_name="sheet", max_len=65536, min_cov=120),
    "bstury": TargetSpec("bstury", "bstury", "codecs", dict_name="bstury", max_len=65536, min_cov=100),
    "store": TargetSpec("store", "store", "codecs", max_len=65536, min_cov=80),
    # Formats: per-family text, markup, and binary codecs.
    "json": TargetSpec("json", "text", "formats", dict_name="json", max_len=16384, min_cov=120),
    "toml": TargetSpec("toml", "text", "formats", dict_name="toml", max_len=16384, min_cov=120),
    "dsv": TargetSpec("dsv", "text", "formats", dict_name="dsv", max_len=16384, min_cov=100),
    "hcl": TargetSpec("hcl", "text", "formats", dict_name="hcl", max_len=16384, min_cov=100),
    "ini": TargetSpec("ini", "text", "formats", dict_name="ini", max_len=16384, min_cov=80),
    "dotenv": TargetSpec("dotenv", "text", "formats", dict_name="dotenv", max_len=16384, min_cov=80),
    "properties": TargetSpec("properties", "text", "formats", dict_name="properties", max_len=16384, min_cov=80),
    "lua": TargetSpec("lua", "text", "formats", dict_name="lua", max_len=16384, min_cov=100),
    "yaml": TargetSpec("yaml", "markup", "formats", dict_name="yaml", max_len=16384, min_cov=120),
    "xml": TargetSpec("xml", "markup", "formats", dict_name="xml", max_len=16384, min_cov=120),
    "html": TargetSpec("html", "markup", "formats", dict_name="html", max_len=16384, min_cov=120),
    "cbor": TargetSpec("cbor", "binary", "formats", dict_name="cbor", max_len=16384, min_cov=100),
    "msgpack": TargetSpec("msgpack", "binary", "formats", dict_name="msgpack", max_len=16384, min_cov=100),
    # Ops: lossless overlay edits, diff/patch, 3-way merge, range formatting, and streaming HTML rewriter.
    "edit": TargetSpec("edit", "edit", "ops", dict_name="json", max_len=32768, min_cov=120),
    "diff_patch": TargetSpec("diff_patch", "diff", "ops", dict_name="json", max_len=16384, min_cov=120),
    "merge": TargetSpec("merge", "merge", "ops", dict_name="json", max_len=16384, min_cov=80),
    "fmt_range": TargetSpec("fmt_range", "edit", "ops", dict_name="json", max_len=16384, min_cov=120),
    "html_rewrite": TargetSpec("html_rewrite", "html_rw", "ops", dict_name="html", max_len=16384, min_cov=120),
    # Query: regex/PEG engines and all 6 query languages (+ cross-language embeds).
    "regex": TargetSpec("regex", "regex", "query", dict_name="regex", max_len=4096, min_cov=120),
    "peg": TargetSpec("peg", "peg", "query", dict_name="peg", max_len=6144, min_cov=100),
    "jq": TargetSpec("jq", "query", "query", dict_name="jq", max_len=16384, min_cov=120),
    "sql": TargetSpec("sql", "query", "query", dict_name="sql", max_len=16384, min_cov=120),
    "sq": TargetSpec("sq", "query", "query", dict_name="sq", max_len=16384, min_cov=120),
    "jsonpath": TargetSpec("jsonpath", "jsonpath", "query", dict_name="jsonpath", max_len=16384, min_cov=100),
    "xpath": TargetSpec("xpath", "markup_query", "query", dict_name="xpath", max_len=16384, min_cov=100),
    "css": TargetSpec("css", "markup_query", "query", dict_name="css", max_len=16384, min_cov=100),
    # Schema: JSON Schema, DDL/XSD/DTD, infer/sample/compat, and typed models.
    "schema_json": TargetSpec("schema_json", "schema", "schema", dict_name="schema", max_len=16384, min_cov=120),
    "schema_ops": TargetSpec("schema_ops", "schema", "schema", dict_name="schema", max_len=16384, min_cov=120),
    "schema_ddl_xsd": TargetSpec("schema_ddl_xsd", "schema", "schema", dict_name="schema_ddl_xsd", max_len=16384, min_cov=100),
    "typed_model": TargetSpec("typed_model", "typed", "schema", dict_name="json", max_len=16384, min_cov=100),
    # Runtime: engine execution (partial scan, 1T-vs-4T parallel, streaming), CLI, and hostile C ABI.
    "partial_scan": TargetSpec("partial_scan", "engine", "runtime", dict_name="json", max_len=16384, min_cov=120),
    "parallel": TargetSpec("parallel", "engine", "runtime", dict_name="json", max_len=32768, min_cov=120),
    "streaming": TargetSpec("streaming", "engine", "runtime", dict_name="json", max_len=16384, min_cov=120),
    "serve": TargetSpec("serve", "cli", "runtime", dict_name="serve", max_len=16384, min_cov=120),
    "cli_stream": TargetSpec("cli_stream", "cli", "runtime", dict_name="json", max_len=16384, min_cov=80),
    "cli_config": TargetSpec("cli_config", "cli_config", "runtime", dict_name="cli_config", max_len=8192, min_cov=80),
    "capi_hostile": TargetSpec("capi_hostile", "capi", "runtime", dict_name="json", max_len=16384, min_cov=120),
}

SANCOV_OPTS = (
    "--sanitizer-coverage-level=3",
    "--sanitizer-coverage-inline-8bit-counters",
    "--sanitizer-coverage-pc-table",
    "--sanitizer-coverage-trace-compares",
)

LLC_BASE_FLAGS: tuple[str, ...] = (
    "-filetype=obj",
    "-relocation-model=pic",
    "--frame-pointer=non-leaf",
    "-function-sections",
    "-data-sections",
    *(("-mcpu=x86-64-v2",) if platform.machine().lower() in ("x86_64", "amd64") else ()),
)

COV_RE = re.compile(r"\bcov:\s*(\d+)\b")
VER_SUFFIX_RE = re.compile(r"(-\d+)$")
# Match LLVM `define` header before trailing section/partition/comdat/align/gc/personality/metadata clauses
# so `sanitize_address` lands in the function-attribute position on ELF, Mach-O, and COFF.
_DEFINE_RE = re.compile(
    r"^(define\b[^\n]*?)"
    r"((?:\s+(?:section\s+\"[^\"]*\"|partition\s+\"[^\"]*\"|comdat(?:\([^)]*\))?|align\s+\d+|gc\s+\"[^\"]*\"|personality\s+\S+\s+\S+|![A-Za-z_][A-Za-z0-9_.-]*\s+![0-9]+))*)"
    r"\s*\{$",
    re.M,
)
# Functions marked `@(no_sanitize_address)` in src/ (hook/levels.odin:probe_stack,
# formats/json/walk.odin:call_state, formats/xml/walk.odin:call_state) or compiler
# startup/cleanup hooks must NOT receive `sanitize_address`.
_NO_ASAN_FN_RE = re.compile(r"probe_stack|::call_state|@\"__\$|@asan\.|@__asan")


def _exe_names(names: tuple[str, ...]) -> tuple[str, ...]:
    if os.name == "nt":
        return tuple(n if n.endswith(".exe") else f"{n}.exe" for n in names)
    return names


def _pick_tool(directory: pathlib.Path, names: tuple[str, ...]) -> pathlib.Path | None:
    for name in _exe_names(names):
        p = directory / name
        if p.is_file() and os.access(p, os.X_OK):
            return p
    return None


def _version_matched_names(base: str, suffix: str) -> tuple[str, ...]:
    vers = tuple(f"{base}-{v}" for v in LLVM_VERS)
    return (f"{base}{suffix}", base, *vers) if suffix else (base, *vers)


def _tool_version_sig(tool_path: str) -> str:
    r = subprocess.run([tool_path, "--version"], capture_output=True, text=True)
    first = (r.stdout or r.stderr or "").splitlines()[:2]
    return "|".join(line.strip() for line in first)


def find_llvm_toolchain() -> tuple[str, str, str, str, str | None, str]:
    """Finds a matching LLVM toolchain (clang with libFuzzer, opt, llc, llvm-ar) and its version sig."""
    candidates: list[pathlib.Path] = []
    if os.environ.get("FUZZ_CC"):
        cc_env = shutil.which(os.environ["FUZZ_CC"]) or os.environ["FUZZ_CC"]
        candidates.append(pathlib.Path(cc_env))

    bin_dirs: list[pathlib.Path] = []
    if os.environ.get("SAN_LLVM"):
        bin_dirs.append(pathlib.Path(os.environ["SAN_LLVM"]))
    if platform.system() == "Darwin":
        for prefix in ("/opt/homebrew/opt", "/usr/local/opt"):
            for ver in (*(f"llvm@{v}" for v in LLVM_VERS[:3]), "llvm"):
                bin_dirs.append(pathlib.Path(f"{prefix}/{ver}/bin"))
    else:
        for ver in LLVM_VERS:
            bin_dirs.append(pathlib.Path(f"/usr/lib/llvm-{ver}/bin"))

    clang_names = (*(f"clang-{v}" for v in LLVM_VERS), "clang")
    for d in bin_dirs:
        if d.is_dir():
            for name in _exe_names(clang_names):
                p = d / name
                if p.is_file() and os.access(p, os.X_OK):
                    candidates.append(p)

    for name in clang_names:
        found = shutil.which(name)
        if found:
            candidates.append(pathlib.Path(found))

    seen: set[pathlib.Path] = set()
    with tempfile.TemporaryDirectory(prefix="stury-fuzz-probe-") as tmp_str:
        probe_out = pathlib.Path(tmp_str) / "probe"
        for cc in candidates:
            if not (cc.is_file() and os.access(cc, os.X_OK)):
                continue
            resolved = cc.resolve()
            if resolved in seen:
                continue
            seen.add(resolved)
            probe = subprocess.run(
                [str(cc), "-x", "c", "-", "-fsanitize=fuzzer,address", "-o", str(probe_out)],
                input="int LLVMFuzzerTestOneInput(const unsigned char *d, unsigned long n) { (void)d; (void)n; return 0; }\n",
                text=True,
                capture_output=True,
            )
            if probe.returncode != 0:
                continue
            m = VER_SUFFIX_RE.search(cc.stem)
            suffix = m.group(1) if m else ""
            d = cc.parent
            opt = _pick_tool(d, _version_matched_names("opt", suffix))
            llc = _pick_tool(d, _version_matched_names("llc", suffix))
            ar = _pick_tool(d, _version_matched_names("llvm-ar", suffix)) or _pick_tool(d, ("ar",)) or shutil.which("ar")
            if not (opt and llc and ar):
                continue
            extra_dir = None if str(d) in ("/usr/bin", "/bin") else str(d)
            ver_sig = f"{_tool_version_sig(str(opt))}|{_tool_version_sig(str(llc))}"
            return str(cc), str(opt), str(llc), str(ar), extra_dir, ver_sig
    raise SystemExit(
        "no matching LLVM toolchain (clang+libFuzzer, opt, llc, llvm-ar) found; "
        "install LLVM (`brew install llvm@22` on macOS or `apt install clang-22 llvm-22` on Linux) or set SAN_LLVM / FUZZ_CC"
    )


def _merge_sanitizer_env(env: dict[str, str], key: str, defaults: list[str]) -> None:
    """Prepends default sanitizer options so caller-supplied options remain last-wins."""
    existing = env.get(key, "").strip()
    parts = [d for d in defaults if d]
    if existing:
        parts.append(existing)
    if parts:
        env[key] = ":".join(parts)


def _inject_sanitize_address(ir_bytes: bytes) -> bytes:
    """Adds LLVM `sanitize_address` to IR function definitions, skipping `@(no_sanitize_address)` bridges."""
    text = ir_bytes.decode("utf-8", errors="surrogateescape")

    def repl(m: re.Match[str]) -> str:
        hdr = m.group(1)
        meta = m.group(2) or ""
        if "sanitize_address" in hdr or _NO_ASAN_FN_RE.search(hdr):
            return m.group(0)
        return f"{hdr} sanitize_address{meta} {{"

    return _DEFINE_RE.sub(repl, text).encode("utf-8", errors="surrogateescape")


def _source_tree_sig(odin: str, label: str, opt_level: str, sanitize: str, sancov: bool, tool_sig: str, extra_defines: tuple[str, ...]) -> str:
    """Computes a fast stat-based fingerprint of all Odin sources so unchanged runs skip IR emission."""
    h = hashlib.sha256()
    odin_st = pathlib.Path(odin).stat()
    h.update(f"v3|{label}|{opt_level}|{sanitize}|{sancov}|{tool_sig}|{'|'.join(extra_defines)}|{odin_st.st_mtime_ns}:{odin_st.st_size}".encode())
    h.update(pathlib.Path(__file__).read_bytes())
    roots = [test_capi.SRC_ROOT]
    if label != "capi":
        roots.extend([HARNESS_DIR / "common", HARNESS_DIR / "fmtcheck", HARNESS_DIR / label])
    for root in roots:
        if not root.is_dir():
            continue
        is_src = root == test_capi.SRC_ROOT
        for p in sorted(root.rglob("*.odin")):
            if is_src and "test" in p.relative_to(test_capi.SRC_ROOT).parts:
                continue
            st = p.stat()
            h.update(f"\n{p.relative_to(test_capi.REPO_ROOT)}:{st.st_mtime_ns}:{st.st_size}".encode())
    if label == "capi" and test_capi.HEADER_PATH.is_file():
        hst = test_capi.HEADER_PATH.stat()
        h.update(f"\n{test_capi.HEADER_PATH.relative_to(test_capi.REPO_ROOT)}:{hst.st_mtime_ns}:{hst.st_size}".encode())
    return h.hexdigest()


def _compile_ir_module(
    ll_path: pathlib.Path,
    cache_dir: pathlib.Path,
    opt_bin: str,
    llc_bin: str,
    opt_level: str,
    sanitize: str,
    sancov: bool,
    tool_sig: str,
    env: dict[str, str],
) -> tuple[pathlib.Path, bool]:
    """Optimizes, instruments (sancov -> asan), and compiles one Odin `.ll` module to `.o` (cached, piped)."""
    raw = ll_path.read_bytes()
    h = hashlib.sha256()
    h.update(raw)
    opt_pass = "default<O2>" if opt_level == "speed" else "default<O1>"
    is_asan = sanitize in ("address", "address,undefined")
    if is_asan:
        passes = f"{opt_pass},sancov-module,asan" if sancov else f"{opt_pass},asan"
    else:
        passes = "sancov-module" if sancov else ""
    llc_opt = "-O2" if opt_level == "speed" else "-O1"
    sancov_sig = " ".join(SANCOV_OPTS) if sancov else "none"
    h.update(f"|passes={passes}|sancov={sancov_sig}|llc={llc_opt}|llc_flags={' '.join(LLC_BASE_FLAGS)}|tools={tool_sig}|v4".encode())
    digest = h.hexdigest()[:24]
    obj_path = cache_dir / f"{ll_path.stem}-{digest}.o"
    if obj_path.is_file() and obj_path.stat().st_size > 0:
        return obj_path, True

    # Evict stale versions of THIS exact stem (regex avoids matching hyphenated sibling stems like `foo-bar-*`).
    evict_re = re.compile(rf"^{re.escape(ll_path.stem)}-[0-9a-f]{{24}}\.o$")
    for old in cache_dir.iterdir():
        if old != obj_path and evict_re.match(old.name):
            old.unlink(missing_ok=True)

    tmp_obj = cache_dir / f".tmp-{os.getpid()}-{ll_path.stem}-{digest}.o"
    try:
        if passes:
            ir_in = _inject_sanitize_address(raw) if is_asan else raw
            opt_cmd = [opt_bin, f"-passes={passes}", *(SANCOV_OPTS if sancov else ()), "-o", "-"]
            llc_cmd = [llc_bin, *LLC_BASE_FLAGS, llc_opt, "-o", str(tmp_obj)]
            p_opt = subprocess.Popen(opt_cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
            p_llc = subprocess.Popen(llc_cmd, stdin=p_opt.stdout, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
            assert p_opt.stdout is not None and p_opt.stdin is not None
            p_opt.stdout.close()
            try:
                p_opt.stdin.write(ir_in)
            except BrokenPipeError:
                pass
            p_opt.stdin.close()
            _, llc_err = p_llc.communicate()
            opt_err = p_opt.stderr.read() if p_opt.stderr else b""
            p_opt.wait()
            if p_opt.returncode != 0:
                raise RuntimeError(f"opt failed on {ll_path.name}:\n{opt_err.decode(errors='replace')}")
            if p_llc.returncode != 0:
                raise RuntimeError(f"llc failed on {ll_path.name}:\n{llc_err.decode(errors='replace')}")
        else:
            r = subprocess.run(
                [llc_bin, *LLC_BASE_FLAGS, llc_opt, str(ll_path), "-o", str(tmp_obj)],
                env=env,
                capture_output=True,
                text=True,
            )
            if r.returncode != 0:
                raise RuntimeError(f"llc failed on {ll_path.name}:\n{r.stderr}")
        os.replace(tmp_obj, obj_path)
        return obj_path, False
    finally:
        if tmp_obj.exists():
            tmp_obj.unlink()


def build_odin_archive(
    *,
    label: str,
    import_paths: list[tuple[str, str]],
    archive_path: pathlib.Path,
    ir_dir: pathlib.Path,
    cache_dir: pathlib.Path,
    odin: str,
    opt_bin: str,
    llc_bin: str,
    ar_bin: str,
    opt_level: str,
    sanitize: str,
    sancov: bool,
    tool_sig: str,
    jobs: int,
    env: dict[str, str],
    extra_defines: tuple[str, ...] = (),
) -> pathlib.Path:
    """Builds imported Odin packages into a static archive with O1/O2 -> SanitizerCoverage -> ASan."""
    src_sig_path = archive_path.with_suffix(".srcsig")
    src_sig = _source_tree_sig(odin, label, opt_level, sanitize, sancov, tool_sig, extra_defines)
    if archive_path.is_file() and src_sig_path.is_file() and src_sig_path.read_text(encoding="utf-8").strip() == src_sig:
        print(f"== reusing up-to-date archive {archive_path.name}")
        return archive_path

    if ir_dir.exists():
        shutil.rmtree(ir_dir)
    ir_dir.mkdir(parents=True, exist_ok=True)
    cache_dir.mkdir(parents=True, exist_ok=True)

    root_dir = archive_path.parent / f"root-{label}"
    root_dir.mkdir(parents=True, exist_ok=True)
    lines = ["package fuzz_root", ""]
    for alias, path_expr in import_paths:
        lines.append(f'import {alias} "{path_expr}"')
    lines.extend(["", "@(export)", 'stury_fuzz_root_anchor :: proc "c" () {}', ""])
    (root_dir / "root.odin").write_text("\n".join(lines), encoding="utf-8")

    # Under ASan, omit `-sanitize:address` from Odin and run LLVM `default<O1/O2>,sancov-module,asan`
    # ourselves so stack locals are SSA-promoted and ASan shadow checks are never sancov-instrumented.
    defines = list(extra_defines)
    odin_san_flags: list[str] = []
    if sanitize in ("address", "address,undefined"):
        defines.append("STURY_ASAN=true")
    else:
        odin_san_flags.append(f"-sanitize:{sanitize}")

    odin_cmd = [
        odin,
        "build",
        str(root_dir),
        "-build-mode:llvm-ir",
        "-no-entry-point",
        "-use-separate-modules",
        f"-collection:stury={test_capi.SRC_ROOT}",
        f"-collection:fuzz={FUZZ_DIR}",
        "-o:minimal",
        "-debug",
        *odin_san_flags,
        *[f"-define:{d}" for d in defines],
        f"-out:{ir_dir}",
    ]
    eff_tool_sig = f"{tool_sig}|{'|'.join(defines)}" if defines else tool_sig
    test_capi.run(odin_cmd, env=env, label=f"emit LLVM IR for {label} ({opt_level}/{sanitize})")

    ll_files = sorted(ir_dir.glob("*.ll"))
    if not ll_files:
        raise SystemExit(f"FAILED: Odin produced no .ll modules in {ir_dir}")

    objs: list[pathlib.Path] = []
    hits = 0
    sancov_count = 0
    with concurrent.futures.ThreadPoolExecutor(max_workers=max(1, jobs)) as pool:
        futs = []
        for ll in ll_files:
            use_sancov = sancov and _should_sancov_module(ll.stem, label)
            if use_sancov:
                sancov_count += 1
            futs.append(
                pool.submit(_compile_ir_module, ll, cache_dir, opt_bin, llc_bin, opt_level, sanitize, use_sancov, eff_tool_sig, env)
            )
        for fut in concurrent.futures.as_completed(futs):
            obj, cached = fut.result()
            objs.append(obj)
            if cached:
                hits += 1

    # Remove IR text immediately after compilation to save disk space.
    shutil.rmtree(ir_dir, ignore_errors=True)

    objs.sort(key=lambda p: p.name)
    mode_tag = f"sancov({sancov_count}/{len(objs)})" if sancov else "obj"
    print(f"== compiled {len(objs)} IR modules ({mode_tag}: {hits} cached, {len(objs) - hits} built)")

    manifest_sig = hashlib.sha256("\n".join(o.name for o in objs).encode()).hexdigest()
    sig_path = archive_path.with_suffix(".sig")
    if archive_path.is_file() and sig_path.is_file() and sig_path.read_text(encoding="utf-8").strip() == manifest_sig:
        src_sig_path.write_text(src_sig, encoding="utf-8")
        print(f"== reusing up-to-date archive {archive_path.name}")
        return archive_path

    if archive_path.exists():
        archive_path.unlink()
    test_capi.run([ar_bin, "rcs", str(archive_path), *[str(o) for o in objs]], env=env, label=f"archive {archive_path.name}")
    sig_path.write_text(manifest_sig, encoding="utf-8")
    src_sig_path.write_text(src_sig, encoding="utf-8")
    return archive_path


def resolve_targets(raw: str) -> list[TargetSpec]:
    items = [t.strip() for t in raw.split(",") if t.strip()]
    suites = sorted({t.suite for t in TARGETS.values()})
    groups = {t.group for t in TARGETS.values()}
    out: list[TargetSpec] = []
    seen: set[str] = set()
    for item in items:
        if item == "all":
            matched = list(TARGETS.values())
        elif item in TARGETS:
            matched = [TARGETS[item]]
        elif item in suites:
            matched = [t for t in TARGETS.values() if t.suite == item]
        elif item in groups:
            matched = [t for t in TARGETS.values() if t.group == item]
        else:
            raise SystemExit(
                f"unknown fuzz target/suite {item!r}; choose from {', '.join(TARGETS)} or all/{'/'.join(suites)}"
            )
        for spec in matched:
            if spec.name not in seen:
                seen.add(spec.name)
                out.append(spec)
    return out


def compile_driver(
    spec: TargetSpec,
    archive_path: pathlib.Path,
    bin_path: pathlib.Path,
    cc: str,
    sanitize: str,
    env: dict[str, str],
) -> None:
    is_capi = spec.group == "capi"
    c_sources = [DRIVER_C, FUZZ_DIR / f"fuzz_{spec.name}.c"] if is_capi else [DRIVER_C]
    entry_sym = f"stury_fuzz_{spec.name}"
    dead_strip = ["-Wl,-dead_strip"] if platform.system() == "Darwin" else ["-Wl,--gc-sections"]
    deps = [archive_path, pathlib.Path(__file__), *c_sources]
    if is_capi:
        deps.append(test_capi.HEADER_PATH)
    bin_sig = f"{cc}|{sanitize}|{entry_sym}|{' '.join(dead_strip)}"
    sig_path = bin_path.with_suffix(".binsig")
    if bin_path.is_file() and sig_path.is_file() and sig_path.read_text(encoding="utf-8").strip() == bin_sig:
        bin_mtime = bin_path.stat().st_mtime_ns
        if all(d.is_file() and d.stat().st_mtime_ns <= bin_mtime for d in deps):
            print(f"== reusing up-to-date binary {bin_path.name}")
            return

    cmd = [
        cc,
        "-std=c11",
        "-Wall",
        "-Wextra",
        "-Werror",
        "-g",
        "-O2",
        f"-fsanitize=fuzzer,{sanitize}",
        *(("-fno-sanitize-recover=all",) if "undefined" in sanitize else ()),
        f"-DFUZZ_ENTRY={entry_sym}",
    ]
    if is_capi:
        cmd.extend(["-I", str(test_capi.HEADER_PATH.parent)])
    cmd.extend([
        *[str(s) for s in c_sources],
        str(archive_path),
        *dead_strip,
        *test_capi.static_link_libs(),
        "-o",
        str(bin_path),
    ])
    test_capi.run(cmd, env=env, label=f"link fuzz_{spec.name}")
    sig_path.write_text(bin_sig, encoding="utf-8")


def run_libfuzzer(
    spec: TargetSpec,
    bin_path: pathlib.Path,
    *,
    seconds: int,
    runs: int,
    fork_jobs: int,
    max_len_override: int,
    artifacts_dir: pathlib.Path,
    replay: bool,
    merge: bool,
    repro: pathlib.Path | None,
    min_cov_override: int | None,
    check_cov: bool,
    env: dict[str, str],
) -> None:
    if repro is not None:
        test_capi.run([str(bin_path), str(repro)], env=env, label=f"repro fuzz_{spec.name} on {repro.name}")
        return

    seed_dir = CORPUS_DIR / spec.name
    seed_dir.mkdir(parents=True, exist_ok=True)
    reg_dir = REGRESSIONS_DIR / spec.name
    work_dir = BUILD_FUZZ_DIR / "work-corpus" / spec.name
    work_dir.mkdir(parents=True, exist_ok=True)

    cmd = [str(bin_path)]
    if merge:
        merged_dir = BUILD_FUZZ_DIR / "merged-corpus" / spec.name
        if merged_dir.exists():
            shutil.rmtree(merged_dir)
        merged_dir.mkdir(parents=True, exist_ok=True)
        cmd.extend(["-set_cover_merge=1", str(merged_dir), str(seed_dir), str(work_dir)])
        if reg_dir.is_dir():
            cmd.append(str(reg_dir))
        test_capi.run(cmd, env=env, label=f"merge corpus for fuzz_{spec.name}")
        print(f"== merged corpus written to {merged_dir}")
        return

    if replay:
        # Pass individual files (never tracked directories) + -artifact_prefix so replay never mutates
        # test/fuzz/corpus/ or drops crash files into CWD.
        files = sorted(p for p in seed_dir.iterdir() if p.is_file() and not p.name.startswith("."))
        if reg_dir.is_dir():
            files.extend(sorted(p for p in reg_dir.iterdir() if p.is_file() and not p.name.startswith(".")))
        if not files:
            print(f"== no corpus/regression files for fuzz_{spec.name}; skipping replay")
            return
        cmd.extend([
            f"-artifact_prefix={artifacts_dir}/{spec.name}-",
            f"-timeout={DEFAULT_TIMEOUT}",
            "-rss_limit_mb=2048",
            *[str(p) for p in files],
        ])
        test_capi.run(cmd, env=env, label=f"replay {len(files)} inputs for fuzz_{spec.name}")
        return

    max_len = max_len_override if max_len_override > 0 else spec.max_len
    cmd.extend([str(work_dir), str(seed_dir)])
    if reg_dir.is_dir():
        cmd.append(str(reg_dir))
    if spec.dict_name:
        dict_path = DICTS_DIR / f"{spec.dict_name}.dict"
        if dict_path.is_file():
            cmd.append(f"-dict={dict_path}")
    cmd.extend([
        f"-artifact_prefix={artifacts_dir}/{spec.name}-",
        f"-max_len={max_len}",
        f"-timeout={DEFAULT_TIMEOUT}",
        "-rss_limit_mb=2048",
        "-use_value_profile=1",
        "-print_final_stats=1",
        f"-runs={runs}" if runs >= 0 else f"-max_total_time={seconds}",
    ])
    if fork_jobs > 1:
        cmd.append(f"-fork={fork_jobs}")

    span = f"{runs} runs" if runs >= 0 else f"{seconds}s"
    print(f"== run fuzz_{spec.name} ({span}, max_len={max_len})")
    max_cov = 0
    proc = subprocess.Popen(cmd, env=env, stderr=subprocess.PIPE, text=True, errors="replace")
    assert proc.stderr is not None
    for line in proc.stderr:
        sys.stderr.write(line)
        for m in COV_RE.finditer(line):
            v = int(m.group(1))
            if v > max_cov:
                max_cov = v
    rc = proc.wait()
    if rc != 0:
        raise SystemExit(f"FAILED ({rc}): fuzz_{spec.name}")

    if check_cov and fork_jobs <= 1:
        req = min_cov_override if min_cov_override is not None else spec.min_cov
        print(f"== fuzz_{spec.name} peak edge coverage: cov={max_cov} (threshold={req})")
        if max_cov < req:
            raise SystemExit(
                f"FAILED: fuzz_{spec.name} achieved only cov={max_cov} (< {req}); "
                "SanitizerCoverage instrumentation may be missing or broken"
            )


def main() -> int:
    ap = argparse.ArgumentParser(description="Build and run coverage-guided stury libFuzzer targets.")
    ap.add_argument("--odin", default=test_capi.default_odin(), help="Path to odin compiler")
    ap.add_argument("--targets", default="json,parquet,edit,regex,schema_json,partial_scan", help="Comma-separated targets, suites (codecs/formats/ops/query/schema/runtime), or all")
    ap.add_argument("--seconds", type=int, default=5, help="Max fuzzing seconds per target (default: 5)")
    ap.add_argument("--runs", type=int, default=-1, help="Fixed libFuzzer -runs=N override")
    ap.add_argument("--jobs", type=int, default=min(8, os.cpu_count() or 4), help="Parallel IR compile workers")
    ap.add_argument("--fork", type=int, default=1, help="libFuzzer -fork=N worker processes per target")
    ap.add_argument("--max-len", type=int, default=0, help="Override per-target -max_len")
    ap.add_argument("--opt", choices=("minimal", "speed"), default="minimal", help="LLVM opt level (minimal=O1, speed=O2)")
    ap.add_argument("--sanitize", choices=("address", "address,undefined", "thread"), default="address", help="Sanitizer mode")
    ap.add_argument("--no-sancov", action="store_true", help="Disable LLVM SanitizerCoverage IR instrumentation")
    ap.add_argument("--replay", action="store_true", help="Deterministic -runs=0 replay of corpus and regressions")
    ap.add_argument("--merge", action="store_true", help="Minimize work-corpus into merged-corpus")
    ap.add_argument("--repro", type=pathlib.Path, default=None, help="Replay a single crash artifact")
    ap.add_argument("--min-cov", type=int, default=None, help="Override minimum peak cov: assertion")
    ap.add_argument("--build-only", action="store_true", help="Build archives and fuzz binaries without running")
    ap.add_argument("--artifacts-dir", type=pathlib.Path, default=BUILD_FUZZ_DIR / "artifacts", help="Crash output dir")
    args = ap.parse_args()

    selected = resolve_targets(args.targets)
    if args.repro is not None and len(selected) != 1:
        raise SystemExit("--repro requires exactly one target")
    if args.fork > 1 and args.runs >= 0:
        raise SystemExit("--fork > 1 cannot be combined with --runs (libFuzzer -fork ignores -runs); use --seconds")

    odin = shutil.which(args.odin) or args.odin
    if not (pathlib.Path(odin).is_file() and os.access(odin, os.X_OK)):
        raise SystemExit(f"odin compiler not found: {args.odin!r} (set ODIN=/path/to/odin)")

    cc, opt_bin, llc_bin, ar_bin, extra_bin_dir, tool_sig = find_llvm_toolchain()
    print(f"== LLVM toolchain: clang={cc}, opt={opt_bin}, llc={llc_bin}")

    BUILD_FUZZ_DIR.mkdir(parents=True, exist_ok=True)
    args.artifacts_dir.mkdir(parents=True, exist_ok=True)

    env = os.environ.copy()
    if extra_bin_dir:
        env["PATH"] = f"{extra_bin_dir}{os.pathsep}{env.get('PATH', '')}"

    is_asan = args.sanitize in ("address", "address,undefined")
    if not args.build_only:
        if is_asan:
            with tempfile.TemporaryDirectory(dir=BUILD_FUZZ_DIR, prefix="lsan-") as probe_tmp:
                lsan_flag = "1" if test_capi.probe_lsan_supported(cc, env, pathlib.Path(probe_tmp)) else "0"
            _merge_sanitizer_env(env, "ASAN_OPTIONS", [
                f"detect_leaks={lsan_flag}",
                "abort_on_error=1",
                "allocator_may_return_null=1",
            ])
            if lsan_flag == "1":
                supp_path = BUILD_FUZZ_DIR / "lsan.supp"
                supp_path.write_text("leak:fuzzer::StartRssThread\n", encoding="utf-8")
                if "suppressions=" not in env.get("LSAN_OPTIONS", ""):
                    _merge_sanitizer_env(env, "LSAN_OPTIONS", [f"suppressions={supp_path}"])
            if "undefined" in args.sanitize:
                _merge_sanitizer_env(env, "UBSAN_OPTIONS", [
                    "print_stacktrace=1",
                    "halt_on_error=1",
                    "abort_on_error=1",
                ])
        else:
            _merge_sanitizer_env(env, "TSAN_OPTIONS", ["halt_on_error=1", "abort_on_error=1"])

    if args.sanitize == "thread" and not args.no_sancov:
        print("== note: disabling SanitizerCoverage under --sanitize thread (use --replay for TSan verification)")
    sancov = not args.no_sancov and is_asan
    san_slug = args.sanitize.replace(",", "-")
    mode_dir = BUILD_FUZZ_DIR / f"{args.opt}-{san_slug}-{'sancov' if sancov else 'nosancov'}"
    mode_dir.mkdir(parents=True, exist_ok=True)

    needed_groups: list[str] = []
    for t in selected:
        if t.group not in needed_groups:
            needed_groups.append(t.group)

    archives: dict[str, pathlib.Path] = {}
    for group in needed_groups:
        imp = "stury:capi" if group == "capi" else f"fuzz:harness/{group}"
        defines = ("BUILD_PARALLEL_FROM=4096",) if group == "engine" else ()
        archives[group] = build_odin_archive(
            label=group,
            import_paths=[("_", imp)],
            archive_path=mode_dir / f"libstury_fuzz_{group}.a",
            ir_dir=mode_dir / f"ir-{group}",
            cache_dir=mode_dir / f"objs-{group}",
            odin=odin,
            opt_bin=opt_bin,
            llc_bin=llc_bin,
            ar_bin=ar_bin,
            opt_level=args.opt,
            sanitize=args.sanitize,
            sancov=sancov,
            tool_sig=tool_sig,
            jobs=args.jobs,
            env=env,
            extra_defines=defines,
        )

    for spec in selected:
        archive = archives[spec.group]
        bin_path = mode_dir / f"fuzz_{spec.name}"
        compile_driver(spec, archive, bin_path, cc, args.sanitize, env)
        if args.build_only:
            continue
        run_libfuzzer(
            spec,
            bin_path,
            seconds=args.seconds,
            runs=args.runs,
            fork_jobs=args.fork,
            max_len_override=args.max_len,
            artifacts_dir=args.artifacts_dir,
            replay=args.replay,
            merge=args.merge,
            repro=args.repro,
            min_cov_override=args.min_cov,
            check_cov=sancov and not args.replay and not args.merge and args.repro is None,
            env=env,
        )

    print("== fuzz build completed" if args.build_only else "== fuzz run completed with 0 failures")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
