from __future__ import annotations

import re
from pathlib import Path

from .graph import IMPORT_RE, iter_root_odin_files, stripped_text
from .targets import REPO_ROOT

LAYERS = ["lib/base", "lib/core", "lib/ops", "lib/schema", "lib/query"]
CODECS = frozenset({"lib/codec/binary", "lib/codec/config", "lib/codec/markup"})
FORMATS = frozenset({
    "formats/arrow",
    "formats/bstury",
    "formats/cbor",
    "formats/dotenv",
    "formats/dsv",
    "formats/hcl",
    "formats/html",
    "formats/ini",
    "formats/json",
    "formats/lua",
    "formats/msgpack",
    "formats/parquet",
    "formats/properties",
    "formats/sheet",
    "formats/toml",
    "formats/xml",
    "formats/yaml",
})
FORMAT_CODECS = {
    "formats/cbor": "lib/codec/binary",
    "formats/msgpack": "lib/codec/binary",
    "formats/xml": "lib/codec/markup",
    "formats/html": "lib/codec/markup",
    "formats/dotenv": "lib/codec/config",
    "formats/ini": "lib/codec/config",
    "formats/lua": "lib/codec/config",
    "formats/properties": "lib/codec/config",
    "formats/hcl": "lib/codec/config",
    "formats/toml": "lib/codec/config",
    "formats/yaml": "lib/codec/config",
}
QUERY_FRONTENDS = {"lang/jq", "lang/jsonpath", "lang/sql", "lang/xpath", "lang/sq"}
RENDER = "render"
RENDER_ALLOWED_LIB = {"lib/base/kernel", "lib/base/sort", "lib/base/spell", "lib/core/tape", "lib/ops/write"}
TOP_EDGES = {
    "stury": {"engine", "lang/jq", "lang/jsonpath", "lang/sql", "lang/xpath", "lang/sq"},
    "engine": {RENDER},
    "cli": {"stury", "engine", "host", "lang/jq"},
    "capi": {"stury", "engine"},
}
CLI_ALLOWED_LIB = {
    "lib/base/sort",
    "lib/base/spell",
    "lib/core/tape",
    "lib/codec/markup",
    "lib/query",
    "lib/schema/rules",
    "lib/schema/schema",
    "lib/schema/ddl",
    "lib/schema/xsd",
    "lib/schema/gen",
    "lib/schema/model",
}
HOST = "host"
STDLIB_CLEAN_TOP = frozenset({"stury", "render", "lang/jq", "lang/jsonpath", "lang/sql", "lang/xpath", "lang/sq", "engine", "capi"})
TEMP_ALLOC_RE = re.compile(r"\bcontext\.temp_allocator\b")
DEADLINE_RE = re.compile(r"\b(?:testkit|util)\.deadline\(t\)")
TOP_VAR_RE = re.compile(r"^([A-Za-z_][A-Za-z0-9_]*)\s*:(?!:)")
RODATA_ATTR_RE = re.compile(r"@\([^)]*\brodata\b")
ROUTE_FMT_ID_RE = re.compile(r"\bentry\.(?:id|family)\b")
ROUTE_LANG_RE = re.compile(r"\b(?:jq|jsonpath|sql|xpath|sq)\b", re.IGNORECASE)
ALLOWED_LIBRARY_GLOBALS = frozenset({
    ("lib/base/kernel/tier_amd64.odin", "cached_tier"),
    ("lib/core/tape/document.odin", "cached_page_size"),
})


def _pkg_key(rel: str) -> str:
    return rel[4:] if rel.startswith("src/") else rel


def _layer(rel: str) -> int:
    rel = _pkg_key(rel)
    for i, prefix in enumerate(LAYERS):
        if rel == prefix or rel.startswith(prefix + "/"):
            return i
    return len(LAYERS)


def _is_test(rel: str) -> bool:
    parts = _pkg_key(rel).split("/")
    return "test" in parts or parts[0] == "testkit"


def is_format(rel: str) -> bool:
    return _pkg_key(rel) in FORMATS


def is_codec(rel: str) -> bool:
    return _pkg_key(rel) in CODECS


def _bans_os_and_temp(src: str) -> bool:
    src = _pkg_key(src)
    if _is_test(src) or src == "test" or src.startswith("test/"):
        return False
    return src.startswith("lib/") or is_format(src) or src in STDLIB_CLEAN_TOP


def _allowed(src: str, dst: str) -> bool:
    src = _pkg_key(src)
    dst = _pkg_key(dst)
    # Keep `testkit/util` strictly zero-dep on library packages so Layer 0 tests stay tiny and fast.
    if src == "testkit/util" or src.startswith("testkit/util/"):
        return dst == "testkit/util" or dst.startswith("testkit/util/")
    if _is_test(src):
        return True
    if dst == "test" or dst.startswith("test/") or dst == "testkit" or dst.startswith("testkit/"):
        return False
    s, d = _layer(src), _layer(dst)
    if s < len(LAYERS):
        if s == 0:
            return d == 0
        # Keep Layer 1 (`lib/core/*`) acyclic: `tape` depends only on `lib/base/*`; `hook`/`docbuf` add `tape`.
        if src == "lib/core/tape":
            return d == 0
        if src in ("lib/core/hook", "lib/core/docbuf"):
            return d == 0 or dst == "lib/core/tape"
        # `lib/ops/*` packages are independent consumers of core; never depend on sibling ops.
        return d < s or (d == s and LAYERS[s] != "lib/ops")
    if is_codec(src):
        # Codec-family libraries sit above `lib/ops/*` and below formats (and below `lib/query`), never sibling codecs.
        return d < len(LAYERS) - 1
    if src in QUERY_FRONTENDS:
        return d < len(LAYERS)
    if src == RENDER:
        return dst in RENDER_ALLOWED_LIB
    if src == "cli":
        return dst in TOP_EDGES["cli"] or dst in CLI_ALLOWED_LIB
    if src == "engine":
        return d < len(LAYERS) or dst in TOP_EDGES["engine"] or is_format(dst)
    if src in TOP_EDGES:
        return d < len(LAYERS) or dst in TOP_EDGES[src]
    if is_format(src):
        # Formats may only import layers below `lib/query`, plus their own codec-family package (if any).
        return d < len(LAYERS) - 1 or dst == FORMAT_CODECS.get(src)
    if src == HOST:
        return d < len(LAYERS) - 1
    return False


def _check_mutable_globals(rel_file: str, stripped: str) -> list[str]:
    """Rejects non-@(rodata) package-level mutable variables in library/format code outside the read-once atomic cache allowlist."""
    bad: list[str] = []
    brace = 0
    paren = 0
    bracket = 0
    saw_rodata = False
    for line in stripped.splitlines():
        s = line.strip()
        if brace == 0 and paren == 0 and bracket == 0:
            if s.startswith("@("):
                if RODATA_ATTR_RE.search(s):
                    saw_rodata = True
            elif not s or s.startswith("#"):
                pass
            elif not line[0].isspace():
                m = TOP_VAR_RE.match(line)
                if m and m.group(1) not in ("package", "import", "when", "foreign", "case", "default"):
                    name = m.group(1)
                    if not saw_rodata and (_pkg_key(rel_file), name) not in ALLOWED_LIBRARY_GLOBALS:
                        bad.append(f"{rel_file}: mutable package-level global '{name}' is forbidden in library code (use :: constant or @(rodata))")
                saw_rodata = False
        brace += line.count("{") - line.count("}")
        paren += line.count("(") - line.count(")")
        bracket += line.count("[") - line.count("]")
        if brace < 0:
            brace = 0
        if paren < 0:
            paren = 0
        if bracket < 0:
            bracket = 0
    return bad


def check_layers(root: Path = REPO_ROOT) -> list[str]:
    """Returns a list of layer-violation messages (empty on pass)."""
    bad: list[str] = []
    for path in iter_root_odin_files(root):
        rel_file = path.relative_to(root).as_posix()
        src = path.parent.relative_to(root).as_posix()
        stripped = stripped_text(path)
        check_stdlib = _bans_os_and_temp(src)
        for m in IMPORT_RE.finditer(stripped):
            target = m.group(1)
            if target.startswith(("core:", "base:", "vendor:")):
                if check_stdlib and (target == "core:os" or target.startswith("core:os/")):
                    bad.append(f"{rel_file}: {src} may not import {target}")
                continue
            if target.startswith("fuzz:") and src.startswith("test/fuzz"):
                continue
            if not target.startswith("stury:"):
                bad.append(f"{rel_file}: {target} resolves outside the stury collection")
                continue
            dst = target[len("stury:"):]
            if not _allowed(src, dst):
                bad.append(f"{rel_file}: {src} may not import {dst}")
        if check_stdlib and TEMP_ALLOC_RE.search(stripped):
            bad.append(f"{rel_file}: {src} may not use context.temp_allocator")
        if check_stdlib:
            bad.extend(_check_mutable_globals(rel_file, stripped))
        if rel_file == "src/engine/route.odin" or (rel_file.startswith("src/engine/exec") and rel_file.endswith(".odin")):
            if m := ROUTE_FMT_ID_RE.search(stripped):
                bad.append(f"{rel_file}: engine routing/exec must branch on format capabilities, not '{m.group(0)}'")
        if rel_file == "src/engine/route.odin":
            if m := ROUTE_LANG_RE.search(stripped):
                bad.append(f"{rel_file}: route.odin must stay frontend-agnostic (found '{m.group(0)}')")
    return bad


def check_test_deadlines(test_pkgs: tuple[str, ...], root: Path = REPO_ROOT) -> list[str]:
    """Verifies every `@(test)` procedure begins with `<util|testkit>.deadline(t)`."""
    bad: list[str] = []
    for pkg in test_pkgs:
        for path in sorted((root / pkg).glob("*.odin")):
            stripped = stripped_text(path)
            lines = stripped.splitlines()
            i = 0
            while i < len(lines):
                if lines[i].lstrip().startswith("@(test"):
                    # Advance past stacked attributes and multi-line proc signatures to the opening `{`.
                    j = i + 1
                    name = "<unknown>"
                    while j < len(lines) and lines[j].lstrip().startswith("@("):
                        j += 1
                    if j < len(lines):
                        name = lines[j].strip().split()[0]
                    while j < len(lines) and "{" not in lines[j]:
                        j += 1
                    if j < len(lines):
                        after_brace = lines[j].split("{", 1)[1].strip()
                        first_stmt = after_brace if after_brace else (lines[j + 1].strip() if j + 1 < len(lines) else "")
                        if not DEADLINE_RE.search(first_stmt):
                            rel = path.relative_to(root).as_posix()
                            bad.append(f"{rel}: {name} does not start with deadline(t)")
                    i = j + 1
                else:
                    i += 1
    return bad
