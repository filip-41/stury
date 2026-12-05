from __future__ import annotations

import re
from pathlib import Path

from .graph import IMPORT_RE, iter_root_odin_files, stripped_text
from .targets import REPO_ROOT

LAYERS = ["lib/base", "lib/core", "lib/ops", "lib/schema", "lib/query"]
CODECS = frozenset({"lib/codec/binary", "lib/codec/markup"})
FORMATS = frozenset({"arrow", "cbor", "dsv", "html", "json", "msgpack", "parquet", "toml", "xml", "yaml"})
FORMAT_CODECS = {
    "cbor": "lib/codec/binary",
    "msgpack": "lib/codec/binary",
    "xml": "lib/codec/markup",
    "html": "lib/codec/markup",
}
QUERY_FRONTENDS = {"jq", "jsonpath", "sql"}
RENDER = "render"
RENDER_ALLOWED_LIB = {"lib/core/tape", "lib/ops/write"}
TOP_EDGES = {
    "stury": {"engine", "jq", "jsonpath", "sql"},
    "engine": {RENDER},
    "cli": {"engine", "host", "jq", "jsonpath", "sql"},
    "capi": {"stury", "engine"},
}
CLI_ALLOWED_LIB = {
    "lib/base/zstd",
    "lib/core/tape",
    "lib/query",
    "lib/schema/schema",
    "lib/schema/ddl",
    "lib/schema/xsd",
    "lib/schema/model",
}
HOST = "host"
STDLIB_CLEAN_TOP = frozenset({"stury", "render", "jq", "jsonpath", "sql", "engine", "capi"})
TEMP_ALLOC_RE = re.compile(r"\bcontext\.temp_allocator\b")
DEADLINE_RE = re.compile(r"\b(?:testkit|util)\.deadline\(t\)")


def _layer(rel: str) -> int:
    for i, prefix in enumerate(LAYERS):
        if rel == prefix or rel.startswith(prefix + "/"):
            return i
    return len(LAYERS)


def _is_test(rel: str) -> bool:
    parts = rel.split("/")
    return "test" in parts or parts[0] == "testkit"


def is_format(rel: str) -> bool:
    return rel in FORMATS


def is_codec(rel: str) -> bool:
    return rel in CODECS


def _bans_os_and_temp(src: str) -> bool:
    if _is_test(src) or src == "test" or src.startswith("test/"):
        return False
    return src.startswith("lib/") or is_format(src) or src in STDLIB_CLEAN_TOP


def _allowed(src: str, dst: str) -> bool:
    # Keep `test/util` strictly zero-dep on library packages so Layer 0 tests stay tiny and fast.
    if src == "test/util" or src.startswith("test/util/"):
        return dst == "test/util" or dst.startswith("test/util/")
    if _is_test(src):
        return True
    if dst == "test" or dst.startswith("test/") or dst == "testkit" or dst.startswith("testkit/"):
        return False
    s, d = _layer(src), _layer(dst)
    if s < len(LAYERS):
        if s == 0:
            return d == 0
        # Keep Layer 1 (`lib/core/*`) acyclic: `tape` depends only on `lib/base/*`; `hook` and `docbuf` may add `tape`.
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
            if not target.startswith("stury:"):
                bad.append(f"{rel_file}: {target} resolves outside the stury collection")
                continue
            dst = target[len("stury:"):]
            if not _allowed(src, dst):
                bad.append(f"{rel_file}: {src} may not import {dst}")
        if check_stdlib and TEMP_ALLOC_RE.search(stripped):
            bad.append(f"{rel_file}: {src} may not use context.temp_allocator")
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
