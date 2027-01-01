#!/usr/bin/env python3
"""Generate a deterministic CycloneDX 1.5 JSON SBOM from Cargo.lock and THIRD_PARTY_NOTICES.md."""

from __future__ import annotations

import argparse
import json
import pathlib
import re
import sys

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
WORKSPACE_PKGS = {"stury", "stury-derive", "stury-c"}


def parse_lock_packages(lock_text: str) -> list[dict[str, str]]:
    pkgs: list[dict[str, str]] = []
    cur: dict[str, str] = {}
    for line in lock_text.splitlines():
        if line.strip() == "[[package]]":
            if cur:
                pkgs.append(cur)
            cur = {}
            continue
        m = re.match(r'^([a-z_]+)\s*=\s*"([^"]+)"', line)
        if m:
            cur[m.group(1)] = m.group(2)
    if cur:
        pkgs.append(cur)
    return pkgs


def parse_notice_licenses(notices_text: str) -> dict[str, str]:
    out: dict[str, str] = {}
    for m in re.finditer(
        r"^\|\s*`([^`]+)`\s*\|\s*`[^`]+`\s*\|\s*`([^`]+)`\s*\|",
        notices_text,
        re.M,
    ):
        out[m.group(1)] = m.group(2)
    return out


def main() -> int:
    ap = argparse.ArgumentParser(description="Generate CycloneDX 1.5 SBOM for stury.")
    ap.add_argument("--version", required=True, help="Release version (without leading v)")
    ap.add_argument("--out", required=True, help="Output CycloneDX JSON path")
    args = ap.parse_args()

    ver = args.version.lstrip("v")
    pkgs = parse_lock_packages((REPO_ROOT / "Cargo.lock").read_text(encoding="utf-8"))
    licenses = parse_notice_licenses(
        (REPO_ROOT / "THIRD_PARTY_NOTICES.md").read_text(encoding="utf-8")
    )

    components = []
    for p in sorted(pkgs, key=lambda x: (x.get("name", ""), x.get("version", ""))):
        name = p.get("name", "")
        version = p.get("version", "")
        if not name or not version or name in WORKSPACE_PKGS:
            continue
        comp: dict[str, object] = {
            "type": "library",
            "bom-ref": f"pkg:cargo/{name}@{version}",
            "name": name,
            "version": version,
            "purl": f"pkg:cargo/{name}@{version}",
        }
        if lic := licenses.get(name):
            comp["licenses"] = [{"expression": lic}]
        if checksum := p.get("checksum"):
            comp["hashes"] = [{"alg": "SHA-256", "content": checksum}]
        components.append(comp)

    sbom = {
        "bomFormat": "CycloneDX",
        "specVersion": "1.5",
        "version": 1,
        "metadata": {
            "component": {
                "type": "application",
                "bom-ref": f"pkg:cargo/stury@{ver}",
                "name": "stury",
                "version": ver,
                "purl": f"pkg:cargo/stury@{ver}",
                "licenses": [{"license": {"id": "MIT"}}],
            }
        },
        "components": components,
    }
    out_path = pathlib.Path(args.out)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(json.dumps(sbom, indent=2) + "\n", encoding="utf-8")
    print(f"wrote SBOM {out_path} ({len(components)} components)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
