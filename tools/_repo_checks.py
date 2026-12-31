"""Shared repository inspection helpers for release, C ABI, and CLI docs checks."""

from __future__ import annotations

import json
import pathlib
import re

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent


def read_header_api_symbols(hdr_path: pathlib.Path | None = None) -> set[str]:
    """Return every `STURY_API ... stury_*(` function symbol declared in `stury.h`."""
    p = hdr_path or (REPO_ROOT / "bindings/c/include/stury.h")
    return set(
        re.findall(
            r"\bSTURY_API\b[^;()]*?\b(stury_[a-z0-9_]+)\s*\(",
            p.read_text(encoding="utf-8"),
        )
    )


def read_def_symbols(def_path: pathlib.Path | None = None) -> list[str]:
    """Return every exported `stury_*` symbol listed in `bindings/c/stury.def`."""
    p = def_path or (REPO_ROOT / "bindings/c/stury.def")
    return [
        line.strip()
        for line in p.read_text(encoding="utf-8").splitlines()
        if line.strip().startswith("stury_")
    ]


def read_mcp_tools(repo_root: pathlib.Path = REPO_ROOT) -> tuple[list[str], set[str]]:
    """Return `(serve_rs_tools, server_json_tools)` from `src/cli/serve.rs` and `server.json`."""
    src = (repo_root / "src/cli/serve.rs").read_text(encoding="utf-8")
    m = re.search(r'const\s+MCP_TOOLS_JSON:\s*&str\s*=\s*r#"(\{.*?\})"#;', src, re.S)
    if not m:
        raise ValueError("src/cli/serve.rs: could not locate MCP_TOOLS_JSON")
    serve_tools = [t["name"] for t in json.loads(m.group(1)).get("tools", [])]
    sdoc = json.loads((repo_root / "server.json").read_text(encoding="utf-8"))
    json_tools = set(sdoc.get("capabilities", {}).get("tools", []))
    return serve_tools, json_tools
