#!/usr/bin/env python3
"""Release version & C ABI export consistency gate for `stury`.

Verifies that every Cargo manifest, Python package manifest, C header version macro,
Dockerfile ARG, Nix flake, man page, changelog entry, and C ABI symbol export list
agrees on the release version read from the root `Cargo.toml`.
"""

from __future__ import annotations

import argparse
import json
import pathlib
import re
import sys

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent


def read_root_version() -> str:
    cargo_toml = (REPO_ROOT / "Cargo.toml").read_text(encoding="utf-8")
    m = re.search(r'^version\s*=\s*"([^"]+)"', cargo_toml, re.M)
    if not m:
        raise SystemExit("Cargo.toml: could not find package version")
    return m.group(1)


def parse_semver(ver: str) -> tuple[str, str, str, bool]:
    m = re.match(r"^(\d+)\.(\d+)\.(\d+)(-.+)?$", ver)
    if not m:
        raise SystemExit(f"invalid semver version: {ver!r}")
    return m.group(1), m.group(2), m.group(3), m.group(4) is not None


def check_capi_symbol_parity(errs: list[str]) -> None:
    hdr_path = REPO_ROOT / "bindings/c/include/stury.h"
    def_path = REPO_ROOT / "bindings/c/stury.def"
    if not hdr_path.is_file():
        errs.append(f"missing file: {hdr_path.relative_to(REPO_ROOT)}")
        return
    if not def_path.is_file():
        errs.append(f"missing file: {def_path.relative_to(REPO_ROOT)}")
        return

    hdr_text = hdr_path.read_text(encoding="utf-8")
    # Match every `STURY_API <ret-type> stury_foo(` declaration in stury.h.
    hdr_syms = set(
        re.findall(r"\bSTURY_API\b[^;()]*?\b(stury_[a-z0-9_]+)\s*\(", hdr_text)
    )
    def_syms = {
        line.strip()
        for line in def_path.read_text(encoding="utf-8").splitlines()
        if line.strip().startswith("stury_")
    }

    missing_in_def = sorted(hdr_syms - def_syms)
    extra_in_def = sorted(def_syms - hdr_syms)
    if missing_in_def:
        errs.append(
            f"bindings/c/stury.def: missing symbols declared in stury.h: {missing_in_def}"
        )
    if extra_in_def:
        errs.append(
            f"bindings/c/stury.def: exports symbols absent from stury.h: {extra_in_def}"
        )
    if not hdr_syms:
        errs.append("bindings/c/include/stury.h: found 0 STURY_API stury_* declarations")


def check_mcp_tool_parity(errs: list[str]) -> None:
    serve_rs = REPO_ROOT / "src/cli/serve.rs"
    server_json_path = REPO_ROOT / "server.json"
    if not serve_rs.is_file() or not server_json_path.is_file():
        errs.append("missing src/cli/serve.rs or server.json")
        return
    src = serve_rs.read_text(encoding="utf-8")
    m = re.search(r'const\s+MCP_TOOLS_JSON:\s*&str\s*=\s*r#"(\{.*?\})"#;', src, re.S)
    if not m:
        errs.append("src/cli/serve.rs: could not locate MCP_TOOLS_JSON")
        return
    serve_tools = {t["name"] for t in json.loads(m.group(1)).get("tools", [])}
    if not serve_tools:
        errs.append("src/cli/serve.rs: MCP_TOOLS_JSON has no tools")
    sdoc = json.loads(server_json_path.read_text(encoding="utf-8"))
    json_tools = set(sdoc.get("capabilities", {}).get("tools", []))
    missing = sorted(serve_tools - json_tools)
    extra = sorted(json_tools - serve_tools)
    if missing:
        errs.append(f"server.json: missing MCP tool(s) from serve.rs: {missing}")
    if extra:
        errs.append(f"server.json: extra MCP tool(s) absent from serve.rs: {extra}")


def main() -> int:
    ap = argparse.ArgumentParser(description="Verify release version & C ABI consistency.")
    ap.add_argument(
        "--version",
        default="",
        help="Expected version (defaults to package.version in root Cargo.toml)",
    )
    args = ap.parse_args()

    ver = args.version.strip() or read_root_version()
    maj, minor, pat, is_pre = parse_semver(ver)
    errs: list[str] = []

    def check(rel: str, pattern: str, desc: str) -> None:
        p = REPO_ROOT / rel
        if not p.is_file():
            errs.append(f"missing file: {rel}")
            return
        if not re.search(pattern, p.read_text(encoding="utf-8"), re.M):
            errs.append(f"{rel}: expected {desc}")

    def check_absent(rel: str, pattern: str, desc: str) -> None:
        p = REPO_ROOT / rel
        if not p.is_file():
            errs.append(f"missing file: {rel}")
            return
        if re.search(pattern, p.read_text(encoding="utf-8"), re.M):
            errs.append(f"{rel}: unexpected {desc}")

    def check_all(rel: str, pattern: str, desc: str) -> None:
        p = REPO_ROOT / rel
        if not p.is_file():
            errs.append(f"missing file: {rel}")
            return
        matches = re.findall(pattern, p.read_text(encoding="utf-8"), re.M)
        if not matches:
            errs.append(f"{rel}: expected {desc}")
        else:
            stale = sorted({m for m in matches if m != ver})
            if stale:
                errs.append(f"{rel}: {desc} has stale version(s): {stale}")

    esc = re.escape(ver)
    check("Cargo.toml", rf'^version\s*=\s*"{esc}"', f'version = "{ver}"')
    check(
        "Cargo.toml",
        rf'stury-derive\s*=\s*\{{\s*version\s*=\s*"{esc}"',
        f'stury-derive version = "{ver}"',
    )
    check(
        "crates/stury-derive/Cargo.toml",
        rf'^version\s*=\s*"{esc}"',
        f'version = "{ver}"',
    )
    check("bindings/c/Cargo.toml", rf'^version\s*=\s*"{esc}"', f'version = "{ver}"')
    check(
        "bindings/python/Cargo.toml",
        rf'^version\s*=\s*"{esc}"',
        f'version = "{ver}"',
    )
    check(
        "bindings/python/pyproject.toml",
        rf'^version\s*=\s*"{esc}"',
        f'version = "{ver}"',
    )
    check(
        "bindings/wasm/Cargo.toml",
        rf'^version\s*=\s*"{esc}"',
        f'version = "{ver}"',
    )
    wasm_pkg_path = REPO_ROOT / "bindings/wasm/package.json"
    if not wasm_pkg_path.is_file():
        errs.append("missing file: bindings/wasm/package.json")
    else:
        wpkg = json.loads(wasm_pkg_path.read_text(encoding="utf-8"))
        if wpkg.get("version") != ver:
            errs.append(
                f'bindings/wasm/package.json: expected version "{ver}", got {wpkg.get("version")!r}'
            )
    server_json_path = REPO_ROOT / "server.json"
    if not server_json_path.is_file():
        errs.append("missing file: server.json")
    else:
        sdoc = json.loads(server_json_path.read_text(encoding="utf-8"))
        if sdoc.get("version") != ver:
            errs.append(
                f'server.json: expected version "{ver}", got {sdoc.get("version")!r}'
            )
        for pkg in sdoc.get("packages", []):
            if pkg.get("version") != ver:
                errs.append(
                    f'server.json: package {pkg.get("identifier")!r} expected version "{ver}", got {pkg.get("version")!r}'
                )
    check("bench/Cargo.toml", rf'^version\s*=\s*"{esc}"', f'version = "{ver}"')

    check(
        "bindings/c/include/stury.h",
        rf"#define\s+STURY_VERSION_MAJOR\s+{maj}u?\b",
        f"STURY_VERSION_MAJOR {maj}",
    )
    check(
        "bindings/c/include/stury.h",
        rf"#define\s+STURY_VERSION_MINOR\s+{minor}u?\b",
        f"STURY_VERSION_MINOR {minor}",
    )
    check(
        "bindings/c/include/stury.h",
        rf"#define\s+STURY_VERSION_PATCH\s+{pat}u?\b",
        f"STURY_VERSION_PATCH {pat}",
    )
    check(
        "bindings/c/include/stury.h",
        rf'#define\s+STURY_VERSION_STRING\s+"{esc}"',
        f'STURY_VERSION_STRING "{ver}"',
    )

    check("flake.nix", r"cargoToml\.package\.version", "reads Cargo.toml package.version")
    check_absent(
        "flake.nix",
        r'^\s*version\s*=\s*"[0-9]+\.[0-9]+\.[0-9]+"',
        "hardcoded version literal",
    )
    check_all(
        "Dockerfile",
        r"^ARG\s+VERSION=([0-9]+\.[0-9]+\.[0-9]+(?:-[A-Za-z0-9.]+)?)\s*$",
        f"ARG VERSION={ver}",
    )
    check_all(
        "Dockerfile",
        r"--build-arg\s+VERSION=([0-9]+\.[0-9]+\.[0-9]+(?:-[A-Za-z0-9.]+)?)\b",
        f"--build-arg VERSION={ver}",
    )
    check_all(
        "action.yml",
        r'\(e\.g\.\s+"([0-9]+\.[0-9]+\.[0-9]+(?:-[A-Za-z0-9.]+)?)",\s+"v[0-9]+\.[0-9]+\.[0-9]+(?:-[A-Za-z0-9.]+)?"',
        f'example version "{ver}"',
    )
    check_all(
        "action.yml",
        r'\(e\.g\.\s+"[0-9]+\.[0-9]+\.[0-9]+(?:-[A-Za-z0-9.]+)?",\s+"v([0-9]+\.[0-9]+\.[0-9]+(?:-[A-Za-z0-9.]+)?)"',
        f'example tag "v{ver}"',
    )
    schema_path = REPO_ROOT / "docs/schemas/stury.schema.json"
    if schema_path.is_file():
        try:
            schema_doc = json.loads(schema_path.read_text(encoding="utf-8"))
        except json.JSONDecodeError as exc:
            errs.append(f"docs/schemas/stury.schema.json: invalid JSON: {exc}")
        else:
            if not isinstance(schema_doc, dict) or "$schema" not in schema_doc:
                errs.append("docs/schemas/stury.schema.json: missing top-level $schema")
            if schema_doc.get("title") != "stury.toml":
                errs.append(
                    f'docs/schemas/stury.schema.json: expected title "stury.toml", got {schema_doc.get("title")!r}'
                )
    check(
        "docs/stury.1",
        rf'^\.TH\s+STURY\s+1\s+"[^"]+"\s+"stury\s+{esc}"',
        f'man header "stury {ver}"',
    )
    if not is_pre:
        check(
            "CHANGELOG.md",
            rf"^##\s+(?:\[{esc}\]|{esc})\b",
            f"changelog heading for {ver}",
        )

    check_capi_symbol_parity(errs)
    check_mcp_tool_parity(errs)

    if errs:
        for e in errs:
            print(f"release-check FAIL: {e}", file=sys.stderr)
        return 1

    print(f"release-check OK (version {ver}, C ABI symbols synced)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
