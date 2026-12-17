#!/usr/bin/env python3
"""Cross-tool CLI benchmark and parity runner for stury.

Modes:
  --mode synthetic  (default) Generates local synthetic fixtures under
                    build/bench-peer/fixtures/ and benchmarks stury (auto-threaded
                    and --threads 1) against installed peer CLIs.
  --mode full       Runs all cases in bench/peer/cases.toml plus large-NDJSON
                    showcase cases and full-corpus 0.4.x format/engine lanes
                    (sql, parquet, arrow, cbor, msgpack, json5, sheet, hcl,
                    ini, dotenv, xpath, jsonpath, schema) against --fixtures
                    (default: bench/fixtures).
"""

from __future__ import annotations

import argparse
import datetime
import decimal
import hashlib
import json
import math
import os
import platform
import re
import shlex
import shutil
import statistics
import subprocess
import sys
import time
import tomllib
from pathlib import Path
from typing import Any

PEER_DIR = Path(__file__).resolve().parent
REPO_ROOT = PEER_DIR.parent.parent
CASES_TOML = PEER_DIR / "cases.toml"
STRIP_AWK = PEER_DIR / "strip_jsonc.awk"

PEER_TOOLS = ("jq", "jaq", "gojq", "yq", "dasel", "qsv", "mlr", "duckdb", "xmllint", "htmlq", "xmlstarlet", "pup", "hyperfine")
PATH_FIELDS = frozenset({
    "S", "strip", "ndjson", "json", "jsonc", "json5", "wide", "csv", "csv20k", "csv_dim", "tsv",
    "yaml", "toml", "xml", "xsd", "html", "schema", "ndjson33", "parquet", "arrow", "cbor",
    "msgpack", "xlsx", "ods", "hcl", "ini", "dotenv", "ndjson_zst", "ndjson_gz",
    "bstury_json", "bstury_json_zst", "bstury_csv", "bstury_csv_zst", "bstury_yaml",
    "diff_a", "diff_b", "pq_out", "ar_out", "xlsx_out", "ods_out", "bstury_out",
})


def machine_info() -> dict[str, Any]:
    cpu = platform.processor() or platform.machine()
    if platform.system() == "Darwin":
        r = subprocess.run(["sysctl", "-n", "machdep.cpu.brand_string"], capture_output=True, text=True)
        if r.returncode == 0 and r.stdout.strip():
            cpu = r.stdout.strip()
    elif platform.system() == "Linux":
        try:
            for line in Path("/proc/cpuinfo").read_text(encoding="utf-8", errors="replace").splitlines():
                if line.lower().startswith("model name"):
                    cpu = line.split(":", 1)[1].strip()
                    break
        except OSError:
            pass
    return {
        "os": platform.system(),
        "os_release": platform.release(),
        "arch": platform.machine(),
        "cpu": cpu,
        "cores": os.cpu_count() or 1,
        "timestamp_utc": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    }


def detect_tools(stury_bin: Path) -> tuple[dict[str, str], list[str]]:
    versions: dict[str, str] = {}
    absent: list[str] = []
    r = subprocess.run([str(stury_bin), "--version"], capture_output=True, text=True)
    versions["stury"] = (r.stdout or r.stderr).strip().splitlines()[0] if r.returncode == 0 else "unknown"
    for name in PEER_TOOLS:
        if shutil.which(name) is None:
            absent.append(name)
            continue
        ver_arg = "version" if name == "dasel" else "--version"
        p = subprocess.run([name, ver_arg], capture_output=True, text=True)
        out = (p.stdout or p.stderr).strip().splitlines()
        ver = out[0] if out else "present"
        # Python's kislyuk/yq and dasel v2 use incompatible CLI flags; skip them cleanly.
        if name == "yq" and "mikefarah" not in ver.lower():
            absent.append(f"{name} (non-mikefarah)")
            continue
        if name == "dasel" and not re.search(r"\b3\.", ver):
            absent.append(f"{name} (non-v3)")
            continue
        versions[name] = ver
    return versions, absent


def _write_cached(path: Path, tag: str, content: str) -> Path:
    meta = path.with_suffix(path.suffix + ".meta")
    if path.exists() and meta.exists() and meta.read_text(encoding="utf-8").strip() == tag:
        return path
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8")
    meta.write_text(tag + "\n", encoding="utf-8")
    return path


def _write_cached_bin(path: Path, tag: str, cmd: list[str]) -> Path:
    meta = path.with_suffix(path.suffix + ".meta")
    if path.exists() and meta.exists() and meta.read_text(encoding="utf-8").strip() == tag:
        return path
    path.parent.mkdir(parents=True, exist_ok=True)
    p = subprocess.run(cmd, capture_output=True)
    if p.returncode != 0:
        raise RuntimeError(f"failed to generate {path.name}: {p.stderr.decode('utf-8', errors='replace')[:200]}")
    path.write_bytes(p.stdout)
    meta.write_text(tag + "\n", encoding="utf-8")
    return path


def _generate_config_fixtures(gen_dir: Path, tag: str, hcl_n: int, ini_n: int, env_n: int) -> dict[str, Path]:
    svc = ("api", "auth", "billing", "edge", "ingest", "search", "worker", "cache")
    reg = ("us-east", "us-west", "eu-central", "eu-north", "ap-south")
    st = (200, 200, 200, 201, 204, 304, 400, 404, 500, 502, 503)
    return {
        "hcl": _write_cached(
            gen_dir / "infra.tf",
            tag,
            'region = "us-east-1"\n'
            + "".join(
                f'\nresource "aws_instance" "node_{i:04d}" {{\n'
                f'  ami           = "ami-{(i * 2654435761) & 0xffffffff:08x}"\n'
                f'  instance_type = "t3.medium"\n'
                f'  count         = {1 + (i % 4)}\n'
                f'  monitoring    = {("true" if (i & 1) == 0 else "false")}\n'
                f'  ports         = [80, 443, {8000 + (i % 1000)}]\n'
                f'  tags = {{\n'
                f'    Name = "svc-{i:04d}"\n'
                f'    Env  = "prod"\n'
                f'  }}\n'
                f'  ebs_block_device {{\n'
                f'    device_name = "/dev/sda1"\n'
                f'    volume_size = 50\n'
                f'  }}\n'
                f'}}\n'
                for i in range(hcl_n)
            ),
        ),
        "ini": _write_cached(
            gen_dir / "services.ini",
            tag,
            "".join(
                f"[service_{i:05d}]\nid = {i}\nregion = {reg[i % 5]}\nport = {8000 + (i % 1000)}\nstatus = {st[i % 11]}\nenabled = {('true' if (i & 1) == 0 else 'false')}\n\n"
                for i in range(ini_n)
            ),
        ),
        "dotenv": _write_cached(
            gen_dir / "app.env",
            tag,
            "".join(
                f'SVC_{i:05d}_HOST="{svc[i % 8]}-{i}.{reg[i % 5]}.internal"\n'
                f"SVC_{i:05d}_PORT={8000 + (i % 1000)}\n"
                for i in range(env_n)
            ),
        ),
    }


def ensure_synthetic_fixtures(gen_dir: Path, scale: float, stury_bin: Path) -> dict[str, Path]:
    """Generate deterministic multi-format fixtures locally."""
    scale = max(0.01, scale)
    tag = f"v4-scale={scale:.4f}"
    svc = ("api", "auth", "billing", "edge", "ingest", "search", "worker", "cache")
    reg = ("us-east", "us-west", "eu-central", "eu-north", "ap-south")
    st = (200, 200, 200, 201, 204, 304, 400, 404, 500, 502, 503)

    nd_n = max(1000, int(180_000 * scale))
    js_n = max(500, int(40_000 * scale))
    wide_n = max(1000, int(200_000 * scale))
    csv_n = max(1000, int(160_000 * scale))
    ym_n = max(200, int(12_000 * scale))
    xm_n = max(300, int(25_000 * scale))
    ht_n = max(200, int(15_000 * scale))
    hcl_n = max(200, int(2_000 * scale))
    ini_n = max(200, int(12_000 * scale))
    env_n = max(500, int(16_000 * scale))

    schema_obj = {
        "$schema": "https://json-schema.org/draft/2020-12/schema",
        "type": "object",
        "required": ["id", "service", "region", "status", "latency_ms", "ok", "msg"],
        "properties": {
            "id": {"type": "integer", "minimum": 0},
            "service": {"type": "string", "minLength": 1},
            "region": {"type": "string", "minLength": 1},
            "status": {"type": "integer", "minimum": 100, "maximum": 599},
            "latency_ms": {"type": "integer", "minimum": 1},
            "ok": {"type": "boolean"},
            "msg": {"type": "string"},
        },
        "additionalProperties": False,
    }

    fx_out = {
        "ndjson": _write_cached(
            gen_dir / "logs.ndjson",
            tag,
            "".join(
                f'{{"id":{i},"service":"{svc[i % 8]}","region":"{reg[i % 5]}","status":{st[i % 11]},'
                f'"latency_ms":{(i * 37) % 997 + 1},"ok":{("true" if st[i % 11] < 500 else "false")},'
                f'"msg":"request-{i % 1024}-handled"}}\n'
                for i in range(nd_n)
            ),
        ),
        "json": _write_cached(
            gen_dir / "logs.json",
            tag,
            '{"logs":[\n'
            + ",\n".join(f'{{"id":{i},"service":"{svc[i % 8]}","status":{st[i % 11]},"msg":"ev-{i % 256}"}}' for i in range(js_n))
            + "\n]}\n",
        ),
        "wide": _write_cached(
            gen_dir / "wide.json",
            tag,
            "{" + ",".join(f'"k{i}":{i * 7 + 1}' for i in range(wide_n)) + "}\n",
        ),
        "jsonc": _write_cached(
            gen_dir / "logs.jsonc",
            tag,
            '// generated JSONC fixture\n{\n// entries\n  "logs": [\n'
            + ",\n".join(
                f'    {{\n// item {i}\n      "id": {i},\n      "service": "{svc[i % 8]}",\n      "status": {st[i % 11]},\n    }}'
                for i in range(max(200, js_n // 2))
            )
            + ",\n  ],\n}\n",
        ),
        "csv": _write_cached(
            gen_dir / "table.csv",
            tag,
            "id,service,region,status,latency_ms\n"
            + "".join(f"{i},{svc[i % 8]},{reg[i % 5]},{st[i % 11]},{(i * 37) % 997 + 1}\n" for i in range(csv_n)),
        ),
        "yaml": _write_cached(
            gen_dir / "services.yaml",
            tag,
            "services:\n"
            + "".join(
                f"  - id: {i}\n    name: {svc[i % 8]}-{i}\n    region: {reg[i % 5]}\n    port: {8000 + (i % 1000)}\n    status: {st[i % 11]}\n"
                for i in range(ym_n)
            ),
        ),
        "toml": _write_cached(
            gen_dir / "packages.toml",
            tag,
            "".join(
                f'[[package]]\nid = {i}\nname = "{svc[i % 8]}-{i}"\nregion = "{reg[i % 5]}"\nstatus = {st[i % 11]}\n\n'
                for i in range(ym_n)
            ),
        ),
        "xml": _write_cached(
            gen_dir / "records.xml",
            tag,
            "<feed>\n"
            + "".join(
                f'  <entry id="{i}" region="{reg[i % 5]}"><service>{svc[i % 8]}</service><status>{st[i % 11]}</status></entry>\n'
                for i in range(xm_n)
            )
            + "</feed>\n",
        ),
        "html": _write_cached(
            gen_dir / "table.html",
            tag,
            "<!doctype html><html><body><table><tbody>\n"
            + "".join(
                f'<tr data-id="{i}"><td class="svc">{svc[i % 8]}</td><td class="st">{st[i % 11]}</td></tr>\n'
                for i in range(ht_n)
            )
            + "</tbody></table></body></html>\n",
        ),
        "schema": _write_cached(gen_dir / "logs.schema.json", tag, json.dumps(schema_obj, indent=2) + "\n"),
        "csv_dim": _write_cached(
            gen_dir / "services_dim.csv",
            tag,
            "service,tier,owner\n"
            + "".join(f"{s},tier{1 + (i % 3)},team-{s}\n" for i, s in enumerate(svc)),
        ),
    }
    fx_out.update(_generate_config_fixtures(gen_dir, tag, hcl_n, ini_n, env_n))
    csv_path = fx_out["csv"]
    json_path = fx_out["json"]
    ndjson_path = fx_out["ndjson"]
    fx_out["tsv"] = _write_cached(
        gen_dir / "table.tsv",
        tag,
        "id\tservice\tregion\tstatus\tlatency_ms\n"
        + "".join(f"{i}\t{svc[i % 8]}\t{reg[i % 5]}\t{st[i % 11]}\t{(i * 37) % 997 + 1}\n" for i in range(csv_n)),
    )
    fx_out["json5"] = _write_cached(
        gen_dir / "logs.json5",
        tag,
        "{\n  // generated JSON5 fixture\n  logs: [\n"
        + ",\n".join(
            f"    {{ id: {i}, service: '{svc[i % 8]}', status: 0x{st[i % 11]:x}, msg: 'ev-{i % 256}' }}"
            for i in range(js_n)
        )
        + ",\n  ],\n}\n",
    )
    fx_out["xsd"] = _write_cached(
        gen_dir / "records.xsd",
        tag,
        '<?xml version="1.0" encoding="UTF-8"?>\n'
        '<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">\n'
        '  <xs:element name="feed">\n'
        '    <xs:complexType><xs:sequence>\n'
        '      <xs:element name="entry" maxOccurs="unbounded">\n'
        '        <xs:complexType>\n'
        '          <xs:sequence>\n'
        '            <xs:element name="service" type="xs:string"/>\n'
        '            <xs:element name="status" type="xs:integer"/>\n'
        '          </xs:sequence>\n'
        '          <xs:attribute name="id" type="xs:integer" use="required"/>\n'
        '          <xs:attribute name="region" type="xs:string" use="required"/>\n'
        '        </xs:complexType>\n'
        '      </xs:element>\n'
        '    </xs:sequence></xs:complexType>\n'
        '  </xs:element>\n'
        '</xs:schema>\n',
    )
    fx_out["parquet"] = _write_cached_bin(
        gen_dir / "table.parquet",
        tag,
        [str(stury_bin), "fmt", "--from", "csv", "--infer", "--to", "parquet", str(csv_path)],
    )
    fx_out["arrow"] = _write_cached_bin(
        gen_dir / "table.arrow",
        tag,
        [str(stury_bin), "fmt", "--from", "csv", "--infer", "--to", "arrow", str(csv_path)],
    )
    fx_out["cbor"] = _write_cached_bin(
        gen_dir / "logs.cbor",
        tag,
        [str(stury_bin), "fmt", "--from", "json", "--to", "cbor", str(json_path)],
    )
    fx_out["msgpack"] = _write_cached_bin(
        gen_dir / "logs.msgpack",
        tag,
        [str(stury_bin), "fmt", "--from", "json", "--to", "msgpack", str(json_path)],
    )
    fx_out["bstury_json"] = _write_cached_bin(
        gen_dir / "logs.bstury",
        tag,
        [str(stury_bin), "fmt", "--from", "json", "--to", "bstury", str(json_path)],
    )
    fx_out["bstury_json_zst"] = _write_cached_bin(
        gen_dir / "logs.zst.bstury",
        tag,
        [str(stury_bin), "fmt", "--from", "json", "--to", "bstury", "--compress", "zstd", str(json_path)],
    )
    fx_out["bstury_csv"] = _write_cached_bin(
        gen_dir / "table.bstury",
        tag,
        [str(stury_bin), "fmt", "--from", "csv", "--infer", "--to", "bstury", str(csv_path)],
    )
    fx_out["bstury_csv_zst"] = _write_cached_bin(
        gen_dir / "table.zst.bstury",
        tag,
        [str(stury_bin), "fmt", "--from", "csv", "--infer", "--to", "bstury", "--compress", "zstd", str(csv_path)],
    )
    fx_out["bstury_yaml"] = _write_cached_bin(
        gen_dir / "services.bstury",
        tag,
        [str(stury_bin), "fmt", "--from", "yaml", "--to", "bstury", str(fx_out["yaml"])],
    )
    sheet_n = max(500, min(csv_n, int(15_000 * scale)))
    fx_out["csv20k"] = _write_cached(
        gen_dir / "table_sheet.csv",
        tag,
        "id,service,region,status,latency_ms\n"
        + "".join(f"{i},{svc[i % 8]},{reg[i % 5]},{st[i % 11]},{(i * 37) % 997 + 1}\n" for i in range(sheet_n)),
    )
    fx_out["xlsx"] = _write_cached_bin(
        gen_dir / "table.xlsx",
        tag,
        [str(stury_bin), "fmt", "--from", "csv", "--infer", "--to", "xlsx", str(fx_out["csv20k"])],
    )
    fx_out["ods"] = _write_cached_bin(
        gen_dir / "table.ods",
        tag,
        [str(stury_bin), "fmt", "--from", "csv", "--infer", "--to", "ods", str(fx_out["csv20k"])],
    )
    fx_out["ndjson_zst"] = _write_cached_bin(
        gen_dir / "logs.ndjson.zst",
        tag,
        [str(stury_bin), "fmt", "--from", "ndjson", "--compress", "zst", str(ndjson_path)],
    )
    fx_out["ndjson_gz"] = _write_cached_bin(
        gen_dir / "logs.ndjson.gz",
        tag,
        [str(stury_bin), "fmt", "--from", "ndjson", "--compress", "gz", str(ndjson_path)],
    )
    diff_n = max(400, int(10_000 * scale))
    fx_out["diff_a"] = _write_cached(
        gen_dir / "diff_a.json",
        tag,
        '{"logs":['
        + ",".join(f'{{"id":{i},"service":"{svc[i % 8]}","status":{st[i % 11]}}}' for i in range(diff_n))
        + "]}\n",
    )
    fx_out["diff_b"] = _write_cached(
        gen_dir / "diff_b.json",
        tag,
        '{"logs":['
        + ",".join(
            f'{{"id":{i},"service":"{svc[(i + (1 if i % 200 == 0 else 0)) % 8]}","status":{503 if i % 250 == 0 else st[i % 11]}}}'
            for i in range(diff_n)
        )
        + "]}\n",
    )
    many_dir = gen_dir / "many_json"
    many_meta = gen_dir / "many_json.meta"
    per_file = max(40, js_n // 64)
    if not (many_dir.is_dir() and many_meta.exists() and many_meta.read_text(encoding="utf-8").strip() == tag):
        many_dir.mkdir(parents=True, exist_ok=True)
        for old in many_dir.glob("*.json"):
            old.unlink()
        for fidx in range(64):
            base_i = fidx * per_file
            body = (
                '{"logs":['
                + ",".join(
                    f'{{"id":{base_i + j},"service":"{svc[(base_i + j) % 8]}","status":{st[(base_i + j) % 11]}}}'
                    for j in range(per_file)
                )
                + "]}\n"
            )
            (many_dir / f"f{fidx:02d}.json").write_text(body, encoding="utf-8")
        many_meta.write_text(tag + "\n", encoding="utf-8")
    fx_out["many_glob"] = Path(f"{shlex.quote(str(many_dir))}/*.json")
    fx_out["pq_out"] = gen_dir / "bench_out.parquet"
    fx_out["ar_out"] = gen_dir / "bench_out.arrow"
    fx_out["xlsx_out"] = gen_dir / "bench_out.xlsx"
    fx_out["ods_out"] = gen_dir / "bench_out.ods"
    fx_out["bstury_out"] = gen_dir / "bench_out.bstury"
    return fx_out


SYNTHETIC_CASES: list[dict[str, Any]] = [
    {
        "name": "ndjson_filter_id",
        "suite": "jq",
        "tools": ["stury", "stury_1t", "jq", "jaq", "gojq"],
        "cmd": {
            "stury": "{S} --from ndjson -c 'select(.status >= 500) | .id' {ndjson}",
            "jq": "jq -c 'select(.status >= 500) | .id' {ndjson}",
            "jaq": "jaq -c 'select(.status >= 500) | .id' {ndjson}",
            "gojq": "gojq -c 'select(.status >= 500) | .id' {ndjson}",
        },
    },
    {
        "name": "ndjson_msg_raw",
        "suite": "jq",
        "raw": True,
        "tools": ["stury", "stury_1t", "jq", "jaq", "gojq"],
        "cmd": {
            "stury": "{S} --from ndjson -r '.msg' {ndjson}",
            "jq": "jq -r '.msg' {ndjson}",
            "jaq": "jaq -r '.msg' {ndjson}",
            "gojq": "gojq -r '.msg' {ndjson}",
        },
    },
    {
        "name": "ndjson_validate",
        "suite": "jq",
        "silent": True,
        "tools": ["stury", "stury_1t", "jq", "jaq", "gojq"],
        "cmd": {
            "stury": "{S} check --from ndjson {ndjson}",
            "jq": "jq empty {ndjson}",
            "jaq": "jaq empty {ndjson}",
            "gojq": "gojq empty {ndjson}",
        },
    },
    {
        "name": "ndjson_schema_check",
        "suite": "schema",
        "silent": True,
        "tools": ["stury", "stury_1t"],
        "cmd": {"stury": "{S} check --from ndjson --schema {schema} {ndjson}"},
    },
    {
        "name": "ndjson_cond_whole",
        "suite": "jq",
        "tools": ["stury", "stury_1t", "jq", "jaq", "gojq"],
        "cmd": {
            "stury": "{S} --from ndjson -c 'select(.status == 503)' {ndjson}",
            "jq": "jq -c 'select(.status == 503)' {ndjson}",
            "jaq": "jaq -c 'select(.status == 503)' {ndjson}",
            "gojq": "gojq -c 'select(.status == 503)' {ndjson}",
        },
    },
    {
        "name": "json_wide_pick",
        "suite": "jq",
        "tools": ["stury", "stury_1t", "jq", "jaq", "gojq"],
        "cmd": {
            "stury": "{S} -c '{a: .k0, b: .k500, c: .k999}' {wide}",
            "jq": "jq -c '{a: .k0, b: .k500, c: .k999}' {wide}",
            "jaq": "jaq -c '{a: .k0, b: .k500, c: .k999}' {wide}",
            "gojq": "gojq -c '{a: .k0, b: .k500, c: .k999}' {wide}",
        },
    },
    {
        "name": "json_wide_partial_sum",
        "suite": "jq",
        "tools": ["stury", "stury_1t", "jq", "jaq", "gojq"],
        "cmd": {
            "stury": "{S} -c '.k0 + .k500 + .k999' {wide}",
            "jq": "jq -c '.k0 + .k500 + .k999' {wide}",
            "jaq": "jaq -c '.k0 + .k500 + .k999' {wide}",
            "gojq": "gojq -c '.k0 + .k500 + .k999' {wide}",
        },
    },
    {
        "name": "json_logs_id",
        "suite": "jq",
        "tools": ["stury", "stury_1t", "jq", "jaq", "gojq"],
        "cmd": {
            "stury": "{S} -c '.logs[].id' {json}",
            "jq": "jq -c '.logs[].id' {json}",
            "jaq": "jaq -c '.logs[].id' {json}",
            "gojq": "gojq -c '.logs[].id' {json}",
        },
    },
    {
        "name": "jsonc_logs_id",
        "suite": "jq",
        "tools": ["stury", "stury_1t", "jq", "jaq"],
        "cmd": {
            "stury": "{S} --from jsonc -c '.logs[].id' {jsonc}",
            "jq": "awk -f {strip} {jsonc} | jq -c '.logs[].id'",
            "jaq": "awk -f {strip} {jsonc} | jaq -c '.logs[].id'",
        },
    },
    {
        "name": "csv_filter_service_raw",
        "suite": "csv",
        "raw": True,
        "tools": ["stury", "stury_1t", "mlr"],
        "cmd": {
            "stury": "{S} --from csv -r 'select(.status == \"500\") | .id' {csv}",
            "mlr": "mlr --icsv --onidx filter '$status == 500' then cut -f id {csv}",
        },
    },
    {
        "name": "csv_to_ndjson",
        "suite": "csv",
        "tools": ["stury", "stury_1t", "mlr"],
        "cmd": {
            "stury": "{S} fmt --from csv --to ndjson {csv}",
            "mlr": "mlr -S --icsv --ojsonl cat {csv}",
        },
    },
    {
        "name": "yaml_services_id",
        "suite": "yaml",
        "tools": ["stury", "stury_1t", "yq"],
        "cmd": {
            "stury": "{S} --from yaml -c '.services[].id' {yaml}",
            "yq": "yq -p yaml -o json -I0 '.services[].id' {yaml}",
        },
    },
    {
        "name": "toml_packages_id",
        "suite": "toml",
        "tools": ["stury", "stury_1t", "dasel"],
        "cmd": {
            "stury": "{S} --from toml -c '[.package[].id]' {toml}",
            "dasel": "sh -c \"dasel -i toml -o json --compact 'package.map(id)' < {toml}\"",
        },
    },
    {
        "name": "xml_entry_count",
        "suite": "xml",
        "raw": True,
        "tools": ["stury", "stury_1t", "xmllint"],
        "cmd": {
            "stury": "{S} --from xml -r '.feed.entry | length' {xml}",
            "xmllint": "xmllint --xpath 'count(/feed/entry)' {xml}",
        },
    },
    {
        "name": "html_first_service_raw",
        "suite": "html",
        "raw": True,
        "tools": ["stury", "stury_1t", "htmlq"],
        "cmd": {
            "stury": "{S} --from html -r 'first(css(\"td.svc\"))' {html}",
            "htmlq": "htmlq -t 'tr:first-child td.svc' -f {html}",
        },
    },
    # --- 0.4.x lanes: SQL, Parquet, Arrow, HCL, INI, dotenv, XPath, JSONPath ---
    {
        "name": "sql_csv_agg",
        "suite": "sql",
        "tools": ["stury", "stury_1t", "duckdb"],
        "cmd": {
            "stury": "{S} --from csv --infer --sql -c 'SELECT service, COUNT(*) AS n, SUM(latency_ms) AS total_ms FROM _ GROUP BY service ORDER BY service' {csv}",
            "duckdb": "duckdb -jsonlines -c \"SELECT service, COUNT(*) AS n, CAST(SUM(latency_ms) AS BIGINT) AS total_ms FROM read_csv('{csv}') GROUP BY service ORDER BY service\"",
        },
    },
    {
        "name": "sql_ndjson_filter",
        "suite": "sql",
        "tools": ["stury", "stury_1t", "duckdb"],
        "cmd": {
            "stury": "{S} --from ndjson --sql -c 'SELECT id, service, latency_ms FROM _ WHERE status >= 500 AND latency_ms > 500 ORDER BY id LIMIT 100' {ndjson}",
            "duckdb": "duckdb -jsonlines -c \"SELECT id, service, latency_ms FROM read_ndjson('{ndjson}') WHERE status >= 500 AND latency_ms > 500 ORDER BY id LIMIT 100\"",
        },
    },
    {
        "name": "sql_csv_join",
        "suite": "sql",
        "tools": ["stury", "stury_1t", "duckdb"],
        "cmd": {
            "stury": "{S} --from csv --infer --sql -c \"SELECT d.tier, COUNT(*) AS n FROM _ a JOIN '{csv_dim}' d ON a.service = d.service GROUP BY d.tier ORDER BY d.tier\" {csv}",
            "duckdb": "duckdb -jsonlines -c \"SELECT d.tier, COUNT(*) AS n FROM read_csv('{csv}') a JOIN read_csv('{csv_dim}') d ON a.service = d.service GROUP BY d.tier ORDER BY d.tier\"",
        },
    },
    {
        "name": "parquet_filter_id_raw",
        "suite": "parquet",
        "raw": True,
        "tools": ["stury", "stury_1t", "duckdb"],
        "cmd": {
            "stury": "{S} --from parquet -r 'select(.status >= 500) | .id' {parquet}",
            "duckdb": "duckdb -noheader -csv -c \"SELECT id FROM read_parquet('{parquet}') WHERE status >= 500\"",
        },
    },
    {
        "name": "parquet_sql_agg",
        "suite": "parquet",
        "tools": ["stury", "stury_1t", "duckdb"],
        "cmd": {
            "stury": "{S} --from parquet --sql -c 'SELECT service, COUNT(*) AS n FROM _ GROUP BY service ORDER BY service' {parquet}",
            "duckdb": "duckdb -jsonlines -c \"SELECT service, COUNT(*) AS n FROM read_parquet('{parquet}') GROUP BY service ORDER BY service\"",
        },
    },
    {
        "name": "csv_to_parquet",
        "suite": "parquet",
        "silent": True,
        "tools": ["stury", "stury_1t", "duckdb"],
        "cmd": {
            "stury": "{S} fmt --from csv --infer --to parquet {csv} > {pq_out}",
            "duckdb": "duckdb -c \"COPY (SELECT * FROM read_csv('{csv}')) TO '{pq_out}' (FORMAT PARQUET, COMPRESSION ZSTD)\"",
        },
    },
    {
        "name": "arrow_filter_id_raw",
        "suite": "arrow",
        "raw": True,
        "tools": ["stury", "stury_1t"],
        "cmd": {
            "stury": "{S} --from arrow -r 'select(.status >= 500) | .id' {arrow}",
        },
    },
    {
        "name": "csv_to_arrow",
        "suite": "arrow",
        "silent": True,
        "tools": ["stury", "stury_1t"],
        "cmd": {
            "stury": "{S} fmt --from csv --infer --to arrow {csv} > {ar_out}",
        },
    },
    {
        "name": "hcl_resource_amis_raw",
        "suite": "hcl",
        "raw": True,
        "tools": ["stury", "stury_1t", "yq"],
        "cmd": {
            "stury": "{S} --from hcl -r '.resource.aws_instance[].ami' {hcl}",
            "yq": "yq -p hcl -oy -r '.resource.aws_instance[].ami' {hcl}",
        },
    },
    {
        "name": "hcl_validate",
        "suite": "hcl",
        "silent": True,
        "tools": ["stury", "stury_1t"],
        "cmd": {
            "stury": "{S} check --from hcl {hcl}",
        },
    },
    {
        "name": "ini_section_regions_raw",
        "suite": "ini",
        "raw": True,
        "tools": ["stury", "stury_1t", "yq"],
        "cmd": {
            "stury": "{S} --from ini -r '.[].region' {ini}",
            "yq": "yq -p ini -oy -r '.[].region' {ini}",
        },
    },
    {
        "name": "ini_validate",
        "suite": "ini",
        "silent": True,
        "tools": ["stury", "stury_1t"],
        "cmd": {
            "stury": "{S} check --from ini {ini}",
        },
    },
    {
        "name": "dotenv_pick_keys",
        "suite": "dotenv",
        "tools": ["stury", "stury_1t", "yq"],
        "cmd": {
            "stury": "{S} --from dotenv -c '{\"a\": .SVC_00000_PORT, \"b\": .SVC_00250_PORT, \"c\": .SVC_00499_PORT}' {dotenv}",
            "yq": "yq -p props -o json -I0 '{\"a\": .SVC_00000_PORT, \"b\": .SVC_00250_PORT, \"c\": .SVC_00499_PORT}' {dotenv}",
        },
    },
    {
        "name": "dotenv_validate",
        "suite": "dotenv",
        "silent": True,
        "tools": ["stury", "stury_1t"],
        "cmd": {
            "stury": "{S} check --from dotenv {dotenv}",
        },
    },
    {
        "name": "xpath_entry_count_raw",
        "suite": "xpath",
        "raw": True,
        "tools": ["stury", "stury_1t", "xmllint", "xmlstarlet"],
        "cmd": {
            "stury": "{S} --from xml --xpath -r 'count(/feed/entry)' {xml}",
            "xmllint": "xmllint --xpath 'count(/feed/entry)' {xml}",
            "xmlstarlet": "xmlstarlet sel -t -v 'count(/feed/entry)' -n {xml}",
        },
    },
    {
        "name": "jsonpath_logs_id",
        "suite": "jsonpath",
        "tools": ["stury", "stury_1t"],
        "cmd": {
            "stury": "{S} --jsonpath -c '$.logs[*].id' {json}",
        },
    },
    {
        "name": "cbor_logs_id",
        "suite": "cbor",
        "tools": ["stury", "stury_1t"],
        "cmd": {"stury": "{S} --from cbor -c '.logs[].id' {cbor}"},
    },
    {
        "name": "msgpack_logs_id",
        "suite": "msgpack",
        "tools": ["stury", "stury_1t"],
        "cmd": {"stury": "{S} --from msgpack -c '.logs[].id' {msgpack}"},
    },
    {
        "name": "json5_logs_id",
        "suite": "json5",
        "tools": ["stury", "stury_1t"],
        "cmd": {"stury": "{S} --from json5 -c '.logs[].id' {json5}"},
    },
    {
        "name": "xlsx_filter_id_raw",
        "suite": "sheet",
        "raw": True,
        "tools": ["stury", "stury_1t"],
        "cmd": {"stury": "{S} --from xlsx -r 'select(.status >= 500) | .id' {xlsx}"},
    },
    {
        "name": "ods_filter_id_raw",
        "suite": "sheet",
        "raw": True,
        "tools": ["stury", "stury_1t"],
        "cmd": {"stury": "{S} --from ods -r 'select(.status >= 500) | .id' {ods}"},
    },
    {
        "name": "tsv_cols_raw",
        "suite": "tsv",
        "raw": True,
        "tools": ["stury", "stury_1t", "mlr"],
        "cmd": {
            "stury": "{S} --from tsv -r '\"\\(.id)\\t\\(.service)\"' {tsv}",
            "mlr": "mlr --tsv --headerless-csv-output cut -f id,service {tsv}",
        },
    },
    {
        "name": "edit_json_set",
        "suite": "edit",
        "tools": ["stury", "stury_1t", "jq", "jaq", "gojq"],
        "cmd": {
            "stury": "{S} edit '.logs[0].status = 503' {json}",
            "jq": "jq -c '.logs[0].status = 503' {json}",
            "jaq": "jaq -c '.logs[0].status = 503' {json}",
            "gojq": "gojq -c '.logs[0].status = 503' {json}",
        },
    },
    {
        "name": "edit_yaml_set",
        "suite": "edit",
        "verify_format": "yaml",
        "tools": ["stury", "stury_1t", "yq"],
        "cmd": {
            "stury": "{S} edit --from yaml '.services[0].status = 503' {yaml}",
            "yq": "yq '.services[0].status = 503' {yaml}",
        },
    },
    {
        "name": "edit_toml_set",
        "suite": "edit",
        "verify_format": "toml",
        "tools": ["stury", "stury_1t", "dasel"],
        "cmd": {
            "stury": "{S} edit --from toml '.package[0].status = 503' {toml}",
            "dasel": "dasel -i toml -o toml '$root.package[0].status = 503; $root' < {toml}",
        },
    },
    {
        "name": "edit_hcl_set",
        "suite": "edit",
        "verify_format": "hcl",
        "tools": ["stury", "stury_1t", "yq"],
        "cmd": {
            "stury": "{S} edit --from hcl '.resource.aws_instance.node_0000.instance_type = \"t3.large\"' {hcl}",
            "yq": "yq -p hcl -o hcl '.resource.aws_instance.node_0000.instance_type = \"t3.large\"' {hcl}",
        },
    },
    {
        "name": "xsd_validate",
        "suite": "xsd",
        "silent": True,
        "tools": ["stury", "stury_1t", "xmllint"],
        "cmd": {
            "stury": "{S} check --from xml --schema {xsd} {xml}",
            "xmllint": "xmllint --noout --schema {xsd} {xml}",
        },
    },
    {
        "name": "zst_ndjson_filter",
        "suite": "compress",
        "tools": ["stury", "stury_1t", "jq", "jaq"],
        "cmd": {
            "stury": "{S} --decompress zst --from ndjson -c 'select(.status >= 500) | .id' {ndjson_zst}",
            "jq": "zstd -dc {ndjson_zst} | jq -c 'select(.status >= 500) | .id'",
            "jaq": "zstd -dc {ndjson_zst} | jaq -c 'select(.status >= 500) | .id'",
        },
    },
    {
        "name": "gz_ndjson_filter",
        "suite": "compress",
        "tools": ["stury", "stury_1t", "jq", "jaq"],
        "cmd": {
            "stury": "{S} --decompress gz --from ndjson -c 'select(.status >= 500) | .id' {ndjson_gz}",
            "jq": "gzip -dc {ndjson_gz} | jq -c 'select(.status >= 500) | .id'",
            "jaq": "gzip -dc {ndjson_gz} | jaq -c 'select(.status >= 500) | .id'",
        },
    },
    {
        "name": "multifile_logs_id",
        "suite": "multifile",
        "tools": ["stury", "stury_1t", "jq", "jaq"],
        "cmd": {
            "stury": "{S} -c '.logs[].id' {many_glob}",
            "jq": "jq -c '.logs[].id' {many_glob}",
            "jaq": "jaq -c '.logs[].id' {many_glob}",
        },
    },
    {
        "name": "fmt_json_to_yaml",
        "suite": "fmt",
        "verify_format": "yaml",
        "tools": ["stury", "stury_1t", "yq"],
        "cmd": {
            "stury": "{S} fmt --from json --to yaml {json}",
            "yq": "yq -p json -o yaml '.' {json}",
        },
    },
    {
        "name": "fmt_json_to_toml",
        "suite": "fmt",
        "verify_format": "toml",
        "tools": ["stury", "stury_1t", "dasel"],
        "cmd": {
            "stury": "{S} fmt --from json --to toml {json}",
            "dasel": "dasel -i json -o toml < {json}",
        },
    },
    {
        "name": "fmt_csv_to_xlsx",
        "suite": "fmt",
        "silent": True,
        "tools": ["stury", "stury_1t"],
        "cmd": {"stury": "{S} fmt --from csv --infer --to xlsx {csv20k} > {xlsx_out}"},
    },
    {
        "name": "fmt_csv_to_ods",
        "suite": "fmt",
        "silent": True,
        "tools": ["stury", "stury_1t"],
        "cmd": {"stury": "{S} fmt --from csv --infer --to ods {csv20k} > {ods_out}"},
    },
    {
        "name": "diff_json",
        "suite": "ops",
        "ok_rc": [0, 1],
        "tools": ["stury", "stury_1t"],
        "cmd": {"stury": "{S} diff --emit-patch -c {diff_a} {diff_b}"},
    },
    {
        "name": "schema_infer_ndjson",
        "suite": "ops",
        "tools": ["stury", "stury_1t"],
        "cmd": {"stury": "{S} schema infer --from ndjson -c {ndjson}"},
    },
    {
        "name": "inspect_parquet",
        "suite": "ops",
        "tools": ["stury", "stury_1t"],
        "cmd": {"stury": "{S} inspect -c {parquet}"},
    },
    {
        "name": "bstury_logs_filter_id",
        "suite": "bstury",
        "tools": ["stury", "stury_1t", "jq", "jaq"],
        "cmd": {
            "stury": "{S} -c '.logs[] | select(.status >= 500) | .id' {bstury_json}",
            "jq": "jq -c '.logs[] | select(.status >= 500) | .id' {json}",
            "jaq": "jaq -c '.logs[] | select(.status >= 500) | .id' {json}",
        },
    },
    {
        "name": "bstury_logs_zst_filter_id",
        "suite": "bstury",
        "tools": ["stury", "stury_1t", "jq", "jaq"],
        "cmd": {
            "stury": "{S} -c '.logs[] | select(.status >= 500) | .id' {bstury_json_zst}",
            "jq": "jq -c '.logs[] | select(.status >= 500) | .id' {json}",
            "jaq": "jaq -c '.logs[] | select(.status >= 500) | .id' {json}",
        },
    },
    {
        "name": "bstury_table_sql_agg",
        "suite": "bstury",
        "tools": ["stury", "stury_1t", "duckdb"],
        "cmd": {
            "stury": "{S} --sql 'SELECT service, COUNT(*) AS n, SUM(latency_ms) AS t FROM _ GROUP BY service ORDER BY service' -c {bstury_csv}",
            "duckdb": "duckdb -jsonlines -c \"SELECT service, COUNT(*) AS n, CAST(SUM(latency_ms) AS BIGINT) AS t FROM read_csv('{csv}', header=true, auto_detect=true) GROUP BY service ORDER BY service\"",
        },
    },
    {
        "name": "bstury_yaml_lossless_filter",
        "suite": "bstury",
        "raw": True,
        "tools": ["stury", "stury_1t", "yq"],
        "cmd": {
            "stury": "{S} -r '.services[] | select(.status >= 500) | .name' {bstury_yaml}",
            "yq": "yq -r '.services[] | select(.status >= 500) | .name' {yaml}",
        },
    },
    {
        "name": "fmt_json_to_bstury_zst",
        "suite": "bstury",
        "silent": True,
        "tools": ["stury", "stury_1t"],
        "cmd": {"stury": "{S} fmt --from json --to bstury --compress zstd {json} > {bstury_out}"},
    },
]


def load_full_cases(fixtures_dir: Path, gen_dir: Path, stury_bin: Path) -> tuple[dict[str, Any], list[dict[str, Any]], dict[str, str]]:
    with CASES_TOML.open("rb") as f:
        spec = tomllib.load(f)
    cases = list(spec["case"])
    fields: dict[str, str] = {"strip": str(STRIP_AWK)}
    full_gen = gen_dir / "full"

    logs_json = fixtures_dir / "logs.json"
    if logs_json.exists():
        dst = gen_dir / "logs.jsonc"
        if not (dst.exists() and dst.stat().st_mtime >= logs_json.stat().st_mtime and dst.stat().st_size > 0):
            dst.parent.mkdir(parents=True, exist_ok=True)
            lines = json.dumps(json.load(logs_json.open(encoding="utf-8")), indent=2).split("\n")
            out: list[str] = []
            for i, line in enumerate(lines):
                nxt = lines[i + 1].strip() if i + 1 < len(lines) else ""
                if nxt[:1] in ("}", "]") and line.rstrip()[-1:] not in ("{", "["):
                    line += ","
                out.append(line)
                if line.rstrip()[-1:] in ("{", "["):
                    out.append("// note")
            dst.write_text("\n".join(out) + "\n", encoding="utf-8")
        fields["jsonc"] = str(dst)

        mp_tag = f"full-mp-{logs_json.stat().st_size}-{int(logs_json.stat().st_mtime)}"
        mp_path = _write_cached_bin(
            full_gen / "logs.msgpack",
            mp_tag,
            [str(stury_bin), "fmt", "--from", "json", "--to", "msgpack", str(logs_json)],
        )
        bst_json = _write_cached_bin(
            full_gen / "logs.bstury",
            mp_tag,
            [str(stury_bin), "fmt", "--from", "json", "--to", "bstury", str(logs_json)],
        )
        bst_json_zst = _write_cached_bin(
            full_gen / "logs.zst.bstury",
            mp_tag,
            [str(stury_bin), "fmt", "--from", "json", "--to", "bstury", "--compress", "zstd", str(logs_json)],
        )
        fields["msgpack"] = str(mp_path)
        fields["bstury_json"] = str(bst_json)
        fields["bstury_json_zst"] = str(bst_json_zst)
        fields["bstury_out"] = str(full_gen / "bench_out.bstury")
        cases.extend(
            [
                {
                    "name": "msgpack_logs_id",
                    "suite": "msgpack",
                    "tools": ["stury", "stury_1t"],
                    "cmd": {"stury": "{S} --from msgpack -c '.logs[].id' {msgpack}"},
                },
                {
                    "name": "bstury_logs_filter_id",
                    "suite": "bstury",
                    "tools": ["stury", "stury_1t", "jq", "jaq"],
                    "cmd": {
                        "stury": "{S} -c '.logs[] | select(.status >= 450) | .id' {bstury_json}",
                        "jq": "jq -c '.logs[] | select(.status >= 450) | .id' logs.json",
                        "jaq": "jaq -c '.logs[] | select(.status >= 450) | .id' logs.json",
                    },
                },
                {
                    "name": "bstury_logs_zst_filter_id",
                    "suite": "bstury",
                    "tools": ["stury", "stury_1t", "jq", "jaq"],
                    "cmd": {
                        "stury": "{S} -c '.logs[] | select(.status >= 450) | .id' {bstury_json_zst}",
                        "jq": "jq -c '.logs[] | select(.status >= 450) | .id' logs.json",
                        "jaq": "jaq -c '.logs[] | select(.status >= 450) | .id' logs.json",
                    },
                },
                {
                    "name": "fmt_json_to_bstury_zst",
                    "suite": "bstury",
                    "silent": True,
                    "tools": ["stury", "stury_1t"],
                    "cmd": {"stury": "{S} fmt --from json --to bstury --compress zstd logs.json > {bstury_out}"},
                },
                {
                    "name": "jsonpath_logs_id",
                    "suite": "jsonpath",
                    "tools": ["stury", "stury_1t"],
                    "cmd": {"stury": "{S} --jsonpath -c '$.logs[*].id' logs.json"},
                },
                {
                    "name": "edit_json_set",
                    "suite": "edit",
                    "tools": ["stury", "stury_1t", "jq", "jaq", "gojq"],
                    "cmd": {
                        "stury": "{S} edit '.logs[0].status = 503' logs.json",
                        "jq": "jq -c '.logs[0].status = 503' logs.json",
                        "jaq": "jaq -c '.logs[0].status = 503' logs.json",
                        "gojq": "gojq -c '.logs[0].status = 503' logs.json",
                    },
                },
                {
                    "name": "fmt_json_to_yaml",
                    "suite": "fmt",
                    "verify_format": "yaml",
                    "tools": ["stury", "stury_1t", "yq"],
                    "cmd": {
                        "stury": "{S} fmt --from json --to yaml logs.json",
                        "yq": "yq -p json -o yaml '.' logs.json",
                    },
                },
                {
                    "name": "fmt_json_to_toml",
                    "suite": "fmt",
                    "verify_format": "toml",
                    "tools": ["stury", "stury_1t", "dasel"],
                    "cmd": {
                        "stury": "{S} fmt --from json --to toml logs.json",
                        "dasel": "dasel -i json -o toml < logs.json",
                    },
                },
            ]
        )

        # Deterministic 64-file shard directory + 10k-record JSON diff pair derived from logs.json.
        many_dir = full_gen / "many_json"
        many_meta = full_gen / "many_json.meta"
        diff_a_p, diff_b_p = full_gen / "diff_a.json", full_gen / "diff_b.json"
        if not (many_dir.is_dir() and many_meta.exists() and many_meta.read_text(encoding="utf-8").strip() == mp_tag and diff_a_p.exists() and diff_b_p.exists()):
            raw_logs = json.load(logs_json.open(encoding="utf-8"))["logs"]
            many_dir.mkdir(parents=True, exist_ok=True)
            for old in many_dir.glob("*.json"):
                old.unlink()
            step = max(1, (len(raw_logs) + 63) // 64)
            for fidx in range(64):
                chunk = raw_logs[fidx * step:(fidx + 1) * step]
                if not chunk:
                    chunk = raw_logs[:1]
                (many_dir / f"f{fidx:02d}.json").write_text(json.dumps({"logs": chunk}, separators=(",", ":")) + "\n", encoding="utf-8")
            slice_a = raw_logs[:10_000]
            slice_b = [dict(r, status=503) if idx % 200 == 0 else r for idx, r in enumerate(slice_a)]
            diff_a_p.write_text(json.dumps({"logs": slice_a}, separators=(",", ":")) + "\n", encoding="utf-8")
            diff_b_p.write_text(json.dumps({"logs": slice_b}, separators=(",", ":")) + "\n", encoding="utf-8")
            many_meta.write_text(mp_tag + "\n", encoding="utf-8")
        fields["many_glob"] = f"{shlex.quote(str(many_dir))}/*.json"
        fields["diff_a"] = str(diff_a_p)
        fields["diff_b"] = str(diff_b_p)
        cases.extend(
            [
                {
                    "name": "multifile_logs_id",
                    "suite": "multifile",
                    "tools": ["stury", "stury_1t", "jq", "jaq"],
                    "cmd": {
                        "stury": "{S} -c '.logs[].id' {many_glob}",
                        "jq": "jq -c '.logs[].id' {many_glob}",
                        "jaq": "jaq -c '.logs[].id' {many_glob}",
                    },
                },
                {
                    "name": "diff_json",
                    "suite": "ops",
                    "ok_rc": [0, 1],
                    "tools": ["stury", "stury_1t"],
                    "cmd": {"stury": "{S} diff --emit-patch -c {diff_a} {diff_b}"},
                },
            ]
        )

    if (fixtures_dir / "logs.yaml").exists():
        cases.append(
            {
                "name": "edit_yaml_set",
                "suite": "edit",
                "verify_format": "yaml",
                "tools": ["stury", "stury_1t", "yq"],
                "cmd": {
                    "stury": "{S} edit --from yaml '.logs[0].status = 503' logs.yaml",
                    "yq": "yq '.logs[0].status = 503' logs.yaml",
                },
            }
        )

    if (fixtures_dir / "logs.toml").exists():
        cases.append(
            {
                "name": "edit_toml_set",
                "suite": "edit",
                "verify_format": "toml",
                "tools": ["stury", "stury_1t", "dasel"],
                "cmd": {
                    "stury": "{S} edit --from toml '.logs[0].status = 503' logs.toml",
                    "dasel": "dasel -i toml -o toml '$root.logs[0].status = 503; $root' < logs.toml",
                },
            }
        )

    if (fixtures_dir / "table.tsv").exists():
        cases.append(
            {
                "name": "tsv_cols_raw",
                "suite": "tsv",
                "raw": True,
                "tools": ["stury", "stury_1t", "mlr"],
                "cmd": {
                    "stury": "{S} --from tsv -r '\"\\(.id)\\t\\(.code)\"' table.tsv",
                    "mlr": "mlr --tsv --headerless-csv-output cut -f id,code table.tsv",
                },
            }
        )

    if (fixtures_dir / "logs.cbor").exists():
        cases.append(
            {
                "name": "cbor_logs_id",
                "suite": "cbor",
                "tools": ["stury", "stury_1t"],
                "cmd": {"stury": "{S} --from cbor -c '.logs[].id' logs.cbor"},
            }
        )

    if (fixtures_dir / "logs.json5").exists():
        cases.append(
            {
                "name": "json5_logs_id",
                "suite": "json5",
                "tools": ["stury", "stury_1t"],
                "cmd": {"stury": "{S} --from json5 -c '.logs[].id' logs.json5"},
            }
        )

    if (fixtures_dir / "logs.xml").exists():
        xsd_path = _write_cached(
            full_gen / "logs.xsd",
            "full-logs-xsd-v1",
            '<?xml version="1.0" encoding="UTF-8"?>\n'
            '<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">\n'
            '  <xs:element name="logs">\n'
            '    <xs:complexType><xs:sequence>\n'
            '      <xs:element name="log" maxOccurs="unbounded">\n'
            '        <xs:complexType><xs:sequence>\n'
            '          <xs:element name="ts" type="xs:string"/>\n'
            '          <xs:element name="level" type="xs:string"/>\n'
            '          <xs:element name="service" type="xs:string"/>\n'
            '          <xs:element name="msg" type="xs:string"/>\n'
            '          <xs:element name="status" type="xs:integer"/>\n'
            '          <xs:element name="bytes" type="xs:integer"/>\n'
            '          <xs:element name="duration_ms" type="xs:decimal"/>\n'
            '          <xs:element name="id" type="xs:string"/>\n'
            '        </xs:sequence></xs:complexType>\n'
            '      </xs:element>\n'
            '    </xs:sequence></xs:complexType>\n'
            '  </xs:element>\n'
            '</xs:schema>\n',
        )
        fields["xsd"] = str(xsd_path)
        cases.extend(
            [
                {
                    "name": "xpath_logs_count_raw",
                    "suite": "xpath",
                    "raw": True,
                    "tools": ["stury", "stury_1t", "xmllint", "xmlstarlet"],
                    "cmd": {
                        "stury": "{S} --from xml --xpath -r 'count(/logs/log)' logs.xml",
                        "xmllint": "xmllint --xpath 'count(/logs/log)' logs.xml",
                        "xmlstarlet": "xmlstarlet sel -t -v 'count(/logs/log)' -n logs.xml",
                    },
                },
                {
                    "name": "xsd_validate",
                    "suite": "xsd",
                    "silent": True,
                    "tools": ["stury", "stury_1t", "xmllint"],
                    "cmd": {
                        "stury": "{S} check --from xml --schema {xsd} logs.xml",
                        "xmllint": "xmllint --noout --schema {xsd} logs.xml",
                    },
                },
            ]
        )

    table_csv = fixtures_dir / "table.csv"
    if table_csv.exists():
        csv_tag = f"full-csv-{table_csv.stat().st_size}-{int(table_csv.stat().st_mtime)}"
        pq_path = _write_cached_bin(
            full_gen / "table.parquet",
            csv_tag,
            [str(stury_bin), "fmt", "--from", "csv", "--infer", "--to", "parquet", str(table_csv)],
        )
        ar_path = _write_cached_bin(
            full_gen / "table.arrow",
            csv_tag,
            [str(stury_bin), "fmt", "--from", "csv", "--infer", "--to", "arrow", str(table_csv)],
        )
        bst_csv = _write_cached_bin(
            full_gen / "table.bstury",
            csv_tag,
            [str(stury_bin), "fmt", "--from", "csv", "--infer", "--to", "bstury", str(table_csv)],
        )
        bst_csv_zst = _write_cached_bin(
            full_gen / "table.zst.bstury",
            csv_tag,
            [str(stury_bin), "fmt", "--from", "csv", "--infer", "--to", "bstury", "--compress", "zstd", str(table_csv)],
        )
        csv20k = _write_cached(
            full_gen / "table20k.csv",
            csv_tag,
            "".join(table_csv.open(encoding="utf-8").readlines()[:20_001]),
        )
        xlsx_path = _write_cached_bin(
            full_gen / "table20k.xlsx",
            csv_tag,
            [str(stury_bin), "fmt", "--from", "csv", "--infer", "--to", "xlsx", str(csv20k)],
        )
        ods_path = _write_cached_bin(
            full_gen / "table20k.ods",
            csv_tag,
            [str(stury_bin), "fmt", "--from", "csv", "--infer", "--to", "ods", str(csv20k)],
        )
        fields["parquet"] = str(pq_path)
        fields["arrow"] = str(ar_path)
        fields["bstury_csv"] = str(bst_csv)
        fields["bstury_csv_zst"] = str(bst_csv_zst)
        fields["csv20k"] = str(csv20k)
        fields["xlsx"] = str(xlsx_path)
        fields["ods"] = str(ods_path)
        fields["pq_out"] = str(full_gen / "bench_out.parquet")
        fields["ar_out"] = str(full_gen / "bench_out.arrow")
        fields["xlsx_out"] = str(full_gen / "bench_out.xlsx")
        fields["ods_out"] = str(full_gen / "bench_out.ods")
        cases.extend(
            [
                {
                    "name": "bstury_table_sql_agg",
                    "suite": "bstury",
                    "tools": ["stury", "stury_1t", "duckdb"],
                    "cmd": {
                        "stury": "{S} --sql 'SELECT ok, COUNT(*) AS n FROM _ GROUP BY ok ORDER BY ok' -c {bstury_csv}",
                        "duckdb": "duckdb -jsonlines -c \"SELECT ok, COUNT(*) AS n FROM read_csv('table.csv', header=true, auto_detect=true) GROUP BY ok ORDER BY ok\"",
                    },
                },
                {
                    "name": "bstury_table_zst_sql_agg",
                    "suite": "bstury",
                    "tools": ["stury", "stury_1t", "duckdb"],
                    "cmd": {
                        "stury": "{S} --sql 'SELECT ok, COUNT(*) AS n FROM _ GROUP BY ok ORDER BY ok' -c {bstury_csv_zst}",
                        "duckdb": "duckdb -jsonlines -c \"SELECT ok, COUNT(*) AS n FROM read_csv('table.csv', header=true, auto_detect=true) GROUP BY ok ORDER BY ok\"",
                    },
                },
                {
                    "name": "sql_csv_agg",
                    "suite": "sql",
                    "tools": ["stury", "stury_1t", "duckdb"],
                    "cmd": {
                        "stury": "{S} --from csv --infer --sql 'SELECT ok, COUNT(*) AS n FROM _ GROUP BY ok ORDER BY ok' -c table.csv",
                        "duckdb": "duckdb -jsonlines -c \"SELECT ok, COUNT(*) AS n FROM read_csv('table.csv', header=true, auto_detect=true) GROUP BY ok ORDER BY ok\"",
                    },
                },
                {
                    "name": "parquet_filter_id_raw",
                    "suite": "parquet",
                    "raw": True,
                    "tools": ["stury", "stury_1t", "duckdb"],
                    "cmd": {
                        "stury": "{S} --from parquet -r 'select(.qty >= 9500) | .id' {parquet}",
                        "duckdb": "duckdb -noheader -list -c \"SELECT id FROM read_parquet('{parquet}') WHERE qty >= 9500\"",
                    },
                },
                {
                    "name": "parquet_sql_agg",
                    "suite": "parquet",
                    "tools": ["stury", "stury_1t", "duckdb"],
                    "cmd": {
                        "stury": "{S} --from parquet --sql 'SELECT ok, COUNT(*) AS n FROM _ GROUP BY ok ORDER BY ok' -c {parquet}",
                        "duckdb": "duckdb -jsonlines -c \"SELECT ok, COUNT(*) AS n FROM read_parquet('{parquet}') GROUP BY ok ORDER BY ok\"",
                    },
                },
                {
                    "name": "csv_to_parquet",
                    "suite": "parquet",
                    "silent": True,
                    "tools": ["stury", "stury_1t", "duckdb"],
                    "cmd": {
                        "stury": "{S} fmt --from csv --infer --to parquet table.csv > {pq_out}",
                        "duckdb": "duckdb -c \"COPY (SELECT * FROM read_csv('table.csv', header=true, auto_detect=true)) TO '{pq_out}' (FORMAT PARQUET, COMPRESSION ZSTD)\"",
                    },
                },
                {
                    "name": "arrow_filter_id_raw",
                    "suite": "arrow",
                    "raw": True,
                    "tools": ["stury", "stury_1t"],
                    "cmd": {
                        "stury": "{S} --from arrow -r 'select(.qty >= 9500) | .id' {arrow}",
                    },
                },
                {
                    "name": "csv_to_arrow",
                    "suite": "arrow",
                    "silent": True,
                    "tools": ["stury", "stury_1t"],
                    "cmd": {
                        "stury": "{S} fmt --from csv --infer --to arrow table.csv > {ar_out}",
                    },
                },
                {
                    "name": "xlsx_filter_id_raw",
                    "suite": "sheet",
                    "raw": True,
                    "tools": ["stury", "stury_1t"],
                    "cmd": {
                        "stury": "{S} --from xlsx -r 'select(.ok == true) | .id' {xlsx}",
                    },
                },
                {
                    "name": "ods_filter_id_raw",
                    "suite": "sheet",
                    "raw": True,
                    "tools": ["stury", "stury_1t"],
                    "cmd": {
                        "stury": "{S} --from ods -r 'select(.ok == true) | .id' {ods}",
                    },
                },
                {
                    "name": "fmt_csv_to_xlsx",
                    "suite": "fmt",
                    "silent": True,
                    "tools": ["stury", "stury_1t"],
                    "cmd": {"stury": "{S} fmt --from csv --infer --to xlsx {csv20k} > {xlsx_out}"},
                },
                {
                    "name": "fmt_csv_to_ods",
                    "suite": "fmt",
                    "silent": True,
                    "tools": ["stury", "stury_1t"],
                    "cmd": {"stury": "{S} fmt --from csv --infer --to ods {csv20k} > {ods_out}"},
                },
                {
                    "name": "inspect_parquet",
                    "suite": "ops",
                    "tools": ["stury", "stury_1t"],
                    "cmd": {"stury": "{S} inspect -c {parquet}"},
                },
            ]
        )

    logs_ndjson = fixtures_dir / "logs.ndjson"
    if logs_ndjson.exists():
        nd_svc = ("auth", "cart", "checkout", "inventory", "payments", "profile", "search", "shipping")
        dim_path = _write_cached(
            full_gen / "services_dim.csv",
            "full-dim-v1",
            "service,tier,owner\n"
            + "".join(f"{s},tier{1 + (i % 3)},team-{s}\n" for i, s in enumerate(nd_svc)),
        )
        fields["csv_dim"] = str(dim_path)
        nd_tag = f"full-nd-{logs_ndjson.stat().st_size}-{int(logs_ndjson.stat().st_mtime)}"
        fields["ndjson_zst"] = str(
            _write_cached_bin(
                full_gen / "logs.ndjson.zst",
                nd_tag,
                [str(stury_bin), "fmt", "--from", "ndjson", "--compress", "zst", str(logs_ndjson)],
            )
        )
        fields["ndjson_gz"] = str(
            _write_cached_bin(
                full_gen / "logs.ndjson.gz",
                nd_tag,
                [str(stury_bin), "fmt", "--from", "ndjson", "--compress", "gz", str(logs_ndjson)],
            )
        )
        cases.extend(
            [
                {
                    "name": "sql_ndjson_filter",
                    "suite": "sql",
                    "tools": ["stury", "stury_1t", "duckdb"],
                    "cmd": {
                        "stury": "{S} --from ndjson --sql 'SELECT service, COUNT(*) AS n FROM _ WHERE status >= 450 GROUP BY service ORDER BY service' -c logs.ndjson",
                        "duckdb": "duckdb -jsonlines -c \"SELECT service, COUNT(*) AS n FROM read_json_auto('logs.ndjson') WHERE status >= 450 GROUP BY service ORDER BY service\"",
                    },
                },
                {
                    "name": "sql_ndjson_join",
                    "suite": "sql",
                    "tools": ["stury", "stury_1t", "duckdb"],
                    "cmd": {
                        "stury": "{S} --from ndjson --with dim={csv_dim} --sql 'SELECT d.tier, COUNT(*) AS n FROM _ l JOIN dim d ON l.service = d.service GROUP BY d.tier ORDER BY d.tier' -c logs.ndjson",
                        "duckdb": "duckdb -jsonlines -c \"SELECT d.tier, COUNT(*) AS n FROM read_json_auto('logs.ndjson') l JOIN read_csv('{csv_dim}', header=true, auto_detect=true) d ON l.service = d.service GROUP BY d.tier ORDER BY d.tier\"",
                    },
                },
                {
                    "name": "zst_ndjson_filter",
                    "suite": "compress",
                    "tools": ["stury", "stury_1t", "jq", "jaq"],
                    "cmd": {
                        "stury": "{S} --decompress zst --from ndjson -c 'select(.status >= 450) | .id' {ndjson_zst}",
                        "jq": "zstd -dc {ndjson_zst} | jq -c 'select(.status >= 450) | .id'",
                        "jaq": "zstd -dc {ndjson_zst} | jaq -c 'select(.status >= 450) | .id'",
                    },
                },
                {
                    "name": "gz_ndjson_filter",
                    "suite": "compress",
                    "tools": ["stury", "stury_1t", "jq", "jaq"],
                    "cmd": {
                        "stury": "{S} --decompress gz --from ndjson -c 'select(.status >= 450) | .id' {ndjson_gz}",
                        "jq": "gzip -dc {ndjson_gz} | jq -c 'select(.status >= 450) | .id'",
                        "jaq": "gzip -dc {ndjson_gz} | jaq -c 'select(.status >= 450) | .id'",
                    },
                },
                {
                    "name": "schema_infer_ndjson",
                    "suite": "ops",
                    "tools": ["stury", "stury_1t"],
                    "cmd": {"stury": "{S} schema infer --from ndjson -c logs.ndjson"},
                },
            ]
        )
        if (fixtures_dir / "schema" / "logs.schema.json").exists():
            cases.append(
                {
                    "name": "schema_logs_ndjson",
                    "suite": "schema",
                    "silent": True,
                    "tools": ["stury", "stury_1t"],
                    "cmd": {
                        "stury": "{S} check --from ndjson --schema schema/logs.schema.json logs.ndjson",
                    },
                }
            )

        nd33 = gen_dir / "logs33.ndjson"
        if not (nd33.exists() and nd33.stat().st_size == logs_ndjson.stat().st_size * 4 and nd33.stat().st_mtime >= logs_ndjson.stat().st_mtime):
            nd33.parent.mkdir(parents=True, exist_ok=True)
            nd33.write_bytes(logs_ndjson.read_bytes() * 4)
        fields["ndjson33"] = str(nd33)
        cases.extend(
            [
                {
                    "name": "showcase_ndjson_33m_raw",
                    "suite": "showcase",
                    "raw": True,
                    "tools": ["stury", "stury_1t", "jq", "jaq", "gojq", "yq"],
                    "cmd": {
                        "stury": "{S} --from ndjson -r '.msg' {ndjson33}",
                        "jq": "jq -r '.msg' {ndjson33}",
                        "jaq": "jaq -r '.msg' {ndjson33}",
                        "gojq": "gojq -r '.msg' {ndjson33}",
                        "yq": "yq -p json -o json -r '.msg' {ndjson33}",
                    },
                },
                {
                    "name": "showcase_check_ndjson_33m",
                    "suite": "showcase",
                    "silent": True,
                    "tools": ["stury", "stury_1t", "jq", "jaq", "gojq"],
                    "cmd": {
                        "stury": "{S} check --from ndjson {ndjson33}",
                        "jq": "jq empty {ndjson33}",
                        "jaq": "jaq empty {ndjson33}",
                        "gojq": "gojq empty {ndjson33}",
                    },
                },
            ]
        )

    cfg_fx = _generate_config_fixtures(full_gen, "full-cfg-v1", hcl_n=2_000, ini_n=12_000, env_n=16_000)
    for k, v in cfg_fx.items():
        fields[k] = str(v)
    cases.extend(
        [
            {
                "name": "hcl_resource_amis_raw",
                "suite": "hcl",
                "raw": True,
                "tools": ["stury", "stury_1t", "yq"],
                "cmd": {
                    "stury": "{S} --from hcl -r '.resource.aws_instance[].ami' {hcl}",
                    "yq": "yq -p hcl -r '.resource.aws_instance[].ami' {hcl}",
                },
            },
            {
                "name": "hcl_validate",
                "suite": "hcl",
                "silent": True,
                "tools": ["stury", "stury_1t"],
                "cmd": {"stury": "{S} check --from hcl {hcl}"},
            },
            {
                "name": "edit_hcl_set",
                "suite": "edit",
                "verify_format": "hcl",
                "tools": ["stury", "stury_1t", "yq"],
                "cmd": {
                    "stury": "{S} edit --from hcl '.resource.aws_instance.node_0000.instance_type = \"t3.large\"' {hcl}",
                    "yq": "yq -p hcl -o hcl '.resource.aws_instance.node_0000.instance_type = \"t3.large\"' {hcl}",
                },
            },
            {
                "name": "ini_section_regions_raw",
                "suite": "ini",
                "raw": True,
                "tools": ["stury", "stury_1t", "yq"],
                "cmd": {
                    "stury": "{S} --from ini -r '.[].region' {ini}",
                    "yq": "yq -p ini -r '.[].region' {ini}",
                },
            },
            {
                "name": "ini_validate",
                "suite": "ini",
                "silent": True,
                "tools": ["stury", "stury_1t"],
                "cmd": {"stury": "{S} check --from ini {ini}"},
            },
            {
                "name": "dotenv_pick_keys",
                "suite": "dotenv",
                "tools": ["stury", "stury_1t", "yq"],
                "cmd": {
                    "stury": "{S} --from dotenv -c '{first: .SVC_00000_PORT, mid: .SVC_00250_PORT}' {dotenv}",
                    "yq": "yq -p props -o json -I0 '{ \"first\": .SVC_00000_PORT, \"mid\": .SVC_00250_PORT }' {dotenv}",
                },
            },
            {
                "name": "dotenv_validate",
                "suite": "dotenv",
                "silent": True,
                "tools": ["stury", "stury_1t"],
                "cmd": {"stury": "{S} check --from dotenv {dotenv}"},
            },
        ]
    )
    return spec, cases, fields


def render_cmd(spec: dict[str, Any] | None, case: dict[str, Any], tool: str, fields: dict[str, str]) -> str:
    lookup = "stury" if tool == "stury_1t" else tool
    if lookup in case.get("cmd", {}):
        template = case["cmd"][lookup]
    elif spec is not None and lookup in spec.get("template", {}):
        template = spec["template"][lookup]
    else:
        raise KeyError(f"no command template for case={case['name']} tool={tool}")

    values: dict[str, Any] = {"stury": "", "yq": "", "flags": "", **case, **fields}
    if tool == "stury_1t":
        # Insert --threads 1 after any subcommand (`check`/`fmt`/`edit`/`diff`/`inspect`/`schema infer`) or right after `{S}`.
        template = re.sub(
            r"^\{S\}(\s+(?:check|fmt|edit|diff|inspect|schema\s+infer)\b)?",
            lambda m: f"{{S}}{m.group(1) or ''} --threads 1",
            template,
        )
    return re.sub(
        r"\{([A-Za-z0-9_]+)\}",
        lambda m: shlex.quote(str(values[m.group(1)])) if m.group(1) in PATH_FIELDS and m.group(1) in values else str(values.get(m.group(1), m.group(0))),
        template,
    )


def json_values(text: str) -> list[Any]:
    dec = json.JSONDecoder(parse_float=decimal.Decimal, parse_int=decimal.Decimal)
    out: list[Any] = []
    i, n = 0, len(text)
    while True:
        while i < n and text[i] in " \t\r\n":
            i += 1
        if i == n:
            return out
        v, i = dec.raw_decode(text, i)
        out.append(v)


def _canon_num(d: Any) -> Any:
    if isinstance(d, decimal.Decimal):
        if d.is_nan() or d.is_infinite():
            return {"__num__": str(d)}
        ctx = decimal.Context(prec=len(d.as_tuple().digits) + 1, Emax=decimal.MAX_EMAX, Emin=decimal.MIN_EMIN)
        return {"__num__": str(d.normalize(ctx))}
    raise TypeError(type(d))


def decode_answer(text: str, raw: bool) -> list[str]:
    if raw:
        return text.splitlines()
    return [json.dumps(v, sort_keys=True, default=_canon_num) for v in json_values(text)]


def _canon_format_bytes(stury_bin: Path, fmt: str, data: bytes) -> str:
    p = subprocess.run([str(stury_bin), "fmt", "--from", fmt, "--to", "json", "-c"], input=data, capture_output=True)
    if p.returncode != 0:
        raise RuntimeError(f"canonicalize --from {fmt} failed: {p.stderr.decode('utf-8', errors='replace')[:160]}")
    return p.stdout.decode("utf-8", errors="replace")


def compare_outputs(case: dict[str, Any], outputs: dict[str, bytes], stury_bin: Path) -> dict[str, str]:
    is_silent = case["name"].startswith("validate") or case.get("silent", False)
    raw = case["name"].endswith("_raw") or case.get("raw", False)
    verify_fmt = case.get("verify_format", "")
    unordered = case.get("unordered", False)
    base_bytes = outputs["stury"]
    base_sha = hashlib.sha256(base_bytes).hexdigest()[:12]
    base_text = base_bytes.decode("utf-8", errors="replace")

    if is_silent:
        verdicts: dict[str, str] = {"stury": "ok (empty)" if not base_text.strip() else f"UNEXPECTED OUTPUT ({len(base_bytes)} B)"}
        for tool, data in outputs.items():
            if tool == "stury":
                continue
            verdicts[tool] = "same (empty)" if not data.decode("utf-8", errors="replace").strip() and not base_text.strip() else f"DIFFERS ({len(data)} B)"
        return verdicts

    try:
        want = decode_answer(_canon_format_bytes(stury_bin, verify_fmt, base_bytes) if verify_fmt else base_text, raw)
    except Exception as exc:
        return {"stury": f"PARSE ERROR: {exc}"}
    if not want:
        return {"stury": "EMPTY (ERROR)"}

    verdicts = {"stury": f"{len(want)} answers (sha:{base_sha})"}
    for tool, data in outputs.items():
        if tool == "stury":
            continue
        if data == base_bytes:
            verdicts[tool] = "same (sha256)"
            continue
        try:
            txt = _canon_format_bytes(stury_bin, verify_fmt, data) if verify_fmt else data.decode("utf-8", errors="replace")
            got = decode_answer(txt, raw)
        except Exception as exc:
            verdicts[tool] = f"PARSE ERROR: {exc}"
            continue
        if got == want:
            verdicts[tool] = "same"
        elif unordered and sorted(got) == sorted(want):
            verdicts[tool] = "same (unordered)"
        else:
            verdicts[tool] = f"DIFFERS (len {len(got)} vs {len(want)})"
    return verdicts


def time_case(
    cname: str,
    bench_tools: list[str],
    commands: dict[str, str],
    cwd: Path,
    results_dir: Path,
    warmup: int,
    min_runs: int,
    use_hyperfine: bool,
    ok_rc: tuple[int, ...] = (0,),
) -> dict[str, dict[str, Any]]:
    if use_hyperfine:
        export_path = results_dir / f"{cname}.json"
        hf_cmd = ["hyperfine", "--warmup", str(warmup), "--min-runs", str(min_runs), "--style", "none", "--export-json", str(export_path)]
        if ok_rc != (0,):
            hf_cmd.append("--ignore-failure")
        needs_shell = any(ch in commands[t] for t in bench_tools for ch in ("|", ">", "<", "*"))
        hf_cmd.append("--shell=default" if needs_shell else "-N")
        for t in bench_tools:
            hf_cmd.extend(["-n", t, commands[t]])
        proc = subprocess.run(hf_cmd, cwd=cwd, capture_output=True, text=True)
        if proc.returncode != 0:
            raise RuntimeError(proc.stderr.strip()[:200])
        hf_data = json.loads(export_path.read_text(encoding="utf-8"))
        if hf_data.get("schema_version", 1) >= 2:
            parsed: dict[str, dict[str, Any]] = {}
            for r in hf_data["results"]:
                key = r.get("name") or r["command"]
                wall = r["summary"]["time_wall_clock"]
                times_s = [m["time_wall_clock"]["value"] for m in r.get("measurements", []) if "time_wall_clock" in m]
                parsed[key] = {
                    "median_ms": wall["median"] * 1000.0,
                    "mean_ms": wall["mean"] * 1000.0,
                    "min_ms": wall["min"] * 1000.0,
                    "times_s": times_s,
                }
            return parsed
        return {
            r["command"]: {"median_ms": r["median"] * 1000.0, "mean_ms": r["mean"] * 1000.0, "min_ms": r["min"] * 1000.0, "times_s": r["times"]}
            for r in hf_data["results"]
        }

    out: dict[str, dict[str, Any]] = {}
    for t in bench_tools:
        times: list[float] = []
        for idx in range(warmup + min_runs):
            t0 = time.perf_counter()
            p = subprocess.run(["/bin/sh", "-c", commands[t]], cwd=cwd, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
            dt = time.perf_counter() - t0
            if p.returncode not in ok_rc:
                raise RuntimeError(p.stderr.decode("utf-8", errors="replace")[:200])
            if idx >= warmup:
                times.append(dt)
        out[t] = {"median_ms": statistics.median(times) * 1000.0, "mean_ms": statistics.mean(times) * 1000.0, "min_ms": min(times) * 1000.0, "times_s": times}
    return out


def format_markdown(payload: dict[str, Any]) -> str:
    m = payload["machine"]
    lines = [
        "# Peer CLI Benchmarks",
        "",
        f"- **Machine:** {m['cpu']} ({m['cores']} cores), {m['os']} {m['os_release']} (`{m['arch']}`)",
        f"- **Timestamp (UTC):** {m['timestamp_utc']}",
        f"- **Mode:** `{payload['mode']}` (warmup={payload['warmup']}, min_runs={payload['min_runs']}, timer=`{payload['timer']}`)",
        "- **Tools:** " + ", ".join(f"`{k}` ({v})" for k, v in payload["versions"].items()),
    ]
    if payload["absent_tools"]:
        lines.append("- **Skipped (not installed):** " + ", ".join(f"`{t}`" for t in payload["absent_tools"]))
    lines.extend(["", "| Suite | Case | `stury` (auto) | `stury` (`1T`) | Peers (median ms, ratio vs `stury` auto / `1T`) |", "| :--- | :--- | ---: | ---: | :--- |"])

    geomean_ratios: dict[str, list[float]] = {}
    for cname, rec in payload["results"].items():
        med = rec["medians_ms"]
        auto_ms, t1_ms = med.get("stury"), med.get("stury_1t")
        peer_parts: list[str] = []
        for t in rec["tools"]:
            if t in ("stury", "stury_1t") or t not in med:
                continue
            p_ms = med[t]
            ratios: list[str] = []
            if auto_ms and auto_ms > 0 and p_ms > 0:
                ratios.append(f"{p_ms / auto_ms:.2f}× auto")
                geomean_ratios.setdefault(f"{t}_vs_auto", []).append(p_ms / auto_ms)
            if t1_ms and t1_ms > 0 and p_ms > 0:
                ratios.append(f"{p_ms / t1_ms:.2f}× 1T")
                geomean_ratios.setdefault(f"{t}_vs_1t", []).append(p_ms / t1_ms)
            peer_parts.append(f"`{t}` {p_ms:.2f} ms ({', '.join(ratios)})")
        lines.append(
            f"| `{rec['suite']}` | `{cname}` | "
            f"{f'**{auto_ms:.2f} ms**' if auto_ms is not None else '—'} | "
            f"{f'{t1_ms:.2f} ms' if t1_ms is not None else '—'} | {' · '.join(peer_parts) or '—'} |"
        )

    if geomean_ratios:
        lines.extend(["", "## Geometric Mean Speedups (`peer / stury`)", "", "| Comparison | Cases | Geomean | Min | Max |", "| :--- | ---: | ---: | ---: | ---: |"])
        for key in sorted(geomean_ratios):
            vals = geomean_ratios[key]
            gm = math.exp(sum(math.log(v) for v in vals) / len(vals))
            lines.append(f"| `{key}` | {len(vals)} | **{gm:.2f}×** | {min(vals):.2f}× | {max(vals):.2f}× |")
    lines.append("")
    return "\n".join(lines)


def main() -> int:
    ap = argparse.ArgumentParser(description="Cross-tool CLI benchmark and parity runner for stury.")
    ap.add_argument("--mode", choices=["synthetic", "full"], default="synthetic")
    ap.add_argument("--stury", type=Path, default=REPO_ROOT / "build" / "stury")
    ap.add_argument("--fixtures", type=Path, default=REPO_ROOT / "bench" / "fixtures")
    ap.add_argument("--out-dir", type=Path, default=REPO_ROOT / "build" / "bench-peer")
    ap.add_argument("--size-scale", type=float, default=1.0)
    ap.add_argument("--suite", default="")
    ap.add_argument("--case", default="")
    ap.add_argument("--tools", default="")
    ap.add_argument("--warmup", type=int, default=2)
    ap.add_argument("--min-runs", type=int, default=5)
    ap.add_argument("--timer", choices=["auto", "hyperfine", "python"], default="auto")
    ap.add_argument("--verify-only", action="store_true")
    ap.add_argument("--skip-verify", action="store_true")
    ap.add_argument("--json", dest="json_out", type=Path, default=None)
    ap.add_argument("--report", dest="report_out", type=Path, default=None)
    args = ap.parse_args()

    stury_bin = args.stury.resolve()
    if not stury_bin.is_file():
        print(f"error: stury binary not found at {stury_bin} (run `make build-cli` first)", file=sys.stderr)
        return 2

    versions, absent_tools = detect_tools(stury_bin)
    absent_names = {a.split(" ", 1)[0] for a in absent_tools}
    allow_tools = {t.strip() for t in args.tools.split(",") if t.strip()} if args.tools else None

    out_dir = args.out_dir.resolve()
    gen_dir, results_dir = out_dir / "fixtures", out_dir / "hyperfine"
    out_dir.mkdir(parents=True, exist_ok=True)

    spec: dict[str, Any] | None = None
    if args.mode == "synthetic":
        fx = ensure_synthetic_fixtures(gen_dir, args.size_scale, stury_bin)
        cases = SYNTHETIC_CASES
        fields = {"S": str(stury_bin), "strip": str(STRIP_AWK), **{k: str(v) for k, v in fx.items()}}
        cwd = gen_dir
    else:
        if not args.fixtures.is_dir():
            print(
                f"error: --mode full requires fixtures directory at {args.fixtures} "
                "(run `make bench-fixtures` or `uv run --frozen --project bench stury-bench fixtures` first)",
                file=sys.stderr,
            )
            return 2
        spec, cases, full_fields = load_full_cases(args.fixtures.resolve(), gen_dir, stury_bin)
        fields = {"S": str(stury_bin), **full_fields}
        cwd = args.fixtures.resolve()

    suite_f = {s.strip() for s in args.suite.split(",") if s.strip()}
    case_f = {c.strip() for c in args.case.split(",") if c.strip()}
    selected = [c for c in cases if (not suite_f or c["suite"] in suite_f) and (not case_f or c["name"] in case_f)]
    if not selected:
        print("error: no cases matched the requested filters", file=sys.stderr)
        return 2

    use_hyperfine = args.timer == "hyperfine" or (args.timer == "auto" and "hyperfine" not in absent_names)
    if not args.verify_only and use_hyperfine:
        results_dir.mkdir(parents=True, exist_ok=True)

    failures: list[str] = []
    bench_results: dict[str, Any] = {}
    verify_records: dict[str, Any] = {}

    for idx, case in enumerate(selected, 1):
        cname, suite = case["name"], case["suite"]
        case_tools = list(case["tools"])
        if "stury" in case_tools and "stury_1t" not in case_tools:
            case_tools.insert(case_tools.index("stury") + 1, "stury_1t")
        tools = [t for t in case_tools if t in ("stury", "stury_1t") or (t not in absent_names and (allow_tools is None or t in allow_tools))]
        commands = {t: render_cmd(spec, case, t, fields) for t in tools}
        # Skip peer commands piped through an uninstalled decompressor (`zstd` / `gzip`).
        for helper in ("zstd", "gzip"):
            if shutil.which(helper) is None:
                tools = [t for t in tools if t in ("stury", "stury_1t") or not commands[t].startswith(f"{helper} ")]
                commands = {t: commands[t] for t in tools}

        verdicts: dict[str, str] = {}
        ok_rc = tuple(case.get("ok_rc", (0,)))
        stury_ok, bench_tools = True, list(tools)
        if args.verify_only or not args.skip_verify:
            outputs: dict[str, bytes] = {}
            one_shot_ms: dict[str, float] = {}
            failed_tools: set[str] = set()
            for t in tools:
                t0 = time.perf_counter()
                p = subprocess.run(["/bin/sh", "-c", commands[t]], cwd=cwd, capture_output=True)
                one_shot_ms[t] = round((time.perf_counter() - t0) * 1000.0, 2)
                if p.returncode not in ok_rc:
                    failed_tools.add(t)
                    if t == "stury":
                        stury_ok = False
                    msg = f"{cname} [{t}] rc={p.returncode}: {p.stderr.decode('utf-8', errors='replace').strip()[:200]}"
                    failures.append(msg)
                    print(f"FAIL {msg}", file=sys.stderr)
                else:
                    outputs[t] = p.stdout

            if stury_ok and "stury" in outputs:
                verdicts = compare_outputs(case, outputs, stury_bin)
                bad = {t: v for t, v in verdicts.items() if t != "stury" and not v.startswith("same")}
                if verdicts.get("stury", "").startswith(("EMPTY", "UNEXPECTED", "PARSE ERROR")):
                    bad["stury"] = verdicts["stury"]
                    stury_ok = False
                if bad:
                    failed_tools.update(bad.keys())
                    msg = f"{cname} PARITY MISMATCH: {bad}"
                    failures.append(msg)
                    print(f"FAIL {msg}", file=sys.stderr)

            bench_tools = [t for t in tools if t not in failed_tools]
            verify_records[cname] = {"suite": suite, "tools": tools, "commands": commands, "one_shot_ms": one_shot_ms, "verdicts": verdicts, "ok": not failed_tools}
            if args.verify_only:
                summary = ", ".join(f"{t}={verdicts.get(t, 'err')}" for t in tools if t != "stury")
                print(f"[{idx:02d}/{len(selected):02d}] {'OK  ' if not failed_tools else 'FAIL'} {suite:8s} {cname:28s} stury={one_shot_ms.get('stury', 0):6.1f}ms | {summary}")
                continue

        if not stury_ok or "stury" not in bench_tools:
            print(f"[{idx:02d}/{len(selected):02d}] SKIP {suite:8s} {cname:28s} (stury failed parity check)")
            continue
        try:
            timed = time_case(cname, bench_tools, commands, cwd, results_dir, args.warmup, args.min_runs, use_hyperfine, ok_rc=ok_rc)
        except Exception as exc:
            msg = f"{cname} timing failed: {exc}"
            failures.append(msg)
            print(f"FAIL {msg}", file=sys.stderr)
            continue

        medians_ms = {t: timed[t]["median_ms"] for t in bench_tools if t in timed}
        bench_results[cname] = {
            "suite": suite,
            "tools": bench_tools,
            "commands": commands,
            "medians_ms": medians_ms,
            "means_ms": {t: timed[t]["mean_ms"] for t in bench_tools if t in timed},
            "mins_ms": {t: timed[t]["min_ms"] for t in bench_tools if t in timed},
            "times_s": {t: timed[t]["times_s"] for t in bench_tools if t in timed},
            "verdicts": verdicts,
        }
        base = medians_ms["stury"]
        ratios = ", ".join(f"{t}={medians_ms[t]:.1f}ms ({medians_ms[t] / base:.2f}x)" for t in bench_tools if t != "stury" and t in medians_ms and base > 0)
        print(f"[{idx:02d}/{len(selected):02d}] BENCH {suite:8s} {cname:28s} stury={base:6.2f}ms | {ratios}")

    payload = {
        "schema_version": 1,
        "mode": args.mode,
        "machine": machine_info(),
        "versions": versions,
        "absent_tools": absent_tools,
        "warmup": args.warmup,
        "min_runs": args.min_runs,
        "timer": "hyperfine" if use_hyperfine else "python",
        "verify_only": args.verify_only,
        "failures": failures,
        "verify": verify_records,
        "results": bench_results,
    }

    json_path = args.json_out or (out_dir / ("verify.json" if args.verify_only else "results.json"))
    json_path.parent.mkdir(parents=True, exist_ok=True)
    json_path.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")

    if args.verify_only:
        passed = sum(1 for r in verify_records.values() if r["ok"])
        print(f"\nVerified {passed}/{len(selected)} cases (wrote {json_path}).")
    else:
        report_path = args.report_out or (out_dir / "report.md")
        report_path.parent.mkdir(parents=True, exist_ok=True)
        report_path.write_text(format_markdown(payload), encoding="utf-8")
        print(f"\nWrote {json_path} and {report_path} ({len(bench_results)} cases, {len(failures)} failures).")
    return 0 if not failures else 1


if __name__ == "__main__":
    raise SystemExit(main())
