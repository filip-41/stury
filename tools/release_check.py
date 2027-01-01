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

from _repo_checks import REPO_ROOT, read_def_symbols, read_header_api_symbols, read_mcp_tools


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
    for p in (hdr_path, def_path):
        if not p.is_file():
            errs.append(f"missing file: {p.relative_to(REPO_ROOT)}")
            return

    hdr_syms = read_header_api_symbols(hdr_path)
    def_syms = set(read_def_symbols(def_path))

    if missing := sorted(hdr_syms - def_syms):
        errs.append(f"bindings/c/stury.def: missing symbols declared in stury.h: {missing}")
    if extra := sorted(def_syms - hdr_syms):
        errs.append(f"bindings/c/stury.def: exports symbols absent from stury.h: {extra}")
    if not hdr_syms:
        errs.append("bindings/c/include/stury.h: found 0 STURY_API stury_* declarations")


def check_mcp_tool_parity(errs: list[str]) -> None:
    if not (REPO_ROOT / "src/cli/serve.rs").is_file() or not (REPO_ROOT / "server.json").is_file():
        errs.append("missing src/cli/serve.rs or server.json")
        return
    try:
        serve_list, json_tools = read_mcp_tools(REPO_ROOT)
    except ValueError as exc:
        errs.append(str(exc))
        return
    serve_tools = set(serve_list)
    if not serve_tools:
        errs.append("src/cli/serve.rs: MCP_TOOLS_JSON has no tools")
    if missing := sorted(serve_tools - json_tools):
        errs.append(f"server.json: missing MCP tool(s) from serve.rs: {missing}")
    if extra := sorted(json_tools - serve_tools):
        errs.append(f"server.json: extra MCP tool(s) absent from serve.rs: {extra}")


def check_third_party_notices(errs: list[str]) -> None:
    lock_path = REPO_ROOT / "Cargo.lock"
    notices_path = REPO_ROOT / "THIRD_PARTY_NOTICES.md"
    for p in (lock_path, notices_path):
        if not p.is_file():
            errs.append(f"missing file: {p.relative_to(REPO_ROOT)}")
            return
    workspace_pkgs = {"stury", "stury-derive", "stury-c"}
    lock_versions: dict[str, set[str]] = {}
    cur_name: str | None = None
    for line in lock_path.read_text(encoding="utf-8").splitlines():
        m_name = re.match(r'^name\s*=\s*"([^"]+)"', line)
        if m_name:
            cur_name = m_name.group(1)
            continue
        m_ver = re.match(r'^version\s*=\s*"([^"]+)"', line)
        if m_ver and cur_name is not None:
            if cur_name not in workspace_pkgs:
                lock_versions.setdefault(cur_name, set()).add(m_ver.group(1))
            cur_name = None
    notice_versions: dict[str, set[str]] = {}
    for m in re.finditer(
        r"^\|\s*`([^`]+)`\s*\|\s*`([^`]+)`\s*\|",
        notices_path.read_text(encoding="utf-8"),
        re.M,
    ):
        notice_versions.setdefault(m.group(1), set()).add(m.group(2))
    for crate, vers in sorted(lock_versions.items()):
        got = notice_versions.get(crate)
        if got != vers:
            errs.append(
                f"THIRD_PARTY_NOTICES.md: crate `{crate}` version mismatch (lock={sorted(vers)}, notices={sorted(got or ())})"
            )
    for crate in sorted(set(notice_versions) - set(lock_versions)):
        errs.append(f"THIRD_PARTY_NOTICES.md: stale crate `{crate}` not in Cargo.lock")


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
    for rel in (
        "Cargo.toml",
        "crates/stury-derive/Cargo.toml",
        "bindings/c/Cargo.toml",
        "bindings/python/Cargo.toml",
        "bindings/python/pyproject.toml",
        "bindings/wasm/Cargo.toml",
        "bench/Cargo.toml",
    ):
        check(rel, rf'^version\s*=\s*"{esc}"', f'version = "{ver}"')
    check(
        "Cargo.toml",
        rf'stury-derive\s*=\s*\{{\s*version\s*=\s*"{esc}"',
        f'stury-derive version = "{ver}"',
    )
    for rel in ("bindings/wasm/package.json", "server.json"):
        p = REPO_ROOT / rel
        if not p.is_file():
            errs.append(f"missing file: {rel}")
            continue
        doc = json.loads(p.read_text(encoding="utf-8"))
        if doc.get("version") != ver:
            errs.append(f'{rel}: expected version "{ver}", got {doc.get("version")!r}')
        for pkg in doc.get("packages", []):
            if pkg.get("version") != ver:
                errs.append(
                    f'{rel}: package {pkg.get("identifier")!r} expected version "{ver}", got {pkg.get("version")!r}'
                )

    for macro, pat_re, desc in (
        ("STURY_VERSION_MAJOR", rf"{maj}u?\b", f"STURY_VERSION_MAJOR {maj}"),
        ("STURY_VERSION_MINOR", rf"{minor}u?\b", f"STURY_VERSION_MINOR {minor}"),
        ("STURY_VERSION_PATCH", rf"{pat}u?\b", f"STURY_VERSION_PATCH {pat}"),
        ("STURY_VERSION_STRING", rf'"{esc}"', f'STURY_VERSION_STRING "{ver}"'),
    ):
        check("bindings/c/include/stury.h", rf"#define\s+{macro}\s+{pat_re}", desc)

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
    check_third_party_notices(errs)

    if errs:
        for e in errs:
            print(f"release-check FAIL: {e}", file=sys.stderr)
        return 1

    print(f"release-check OK (version {ver}, C ABI symbols synced)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
