from __future__ import annotations

import hashlib
import json
import os
import subprocess
import sys
import time
import tomllib
import urllib.error
import urllib.request
from pathlib import Path

from . import gen
from .build import find_odin
from .trees import BENCH_ROOT, BUILD_ROOT, REPO_ROOT

# Keywords whose value is one schema, a list of schemas, or a map of names to schemas.
ONE = {
    "additionalItems", "additionalProperties", "unevaluatedItems", "unevaluatedProperties",
    "propertyNames", "contains", "not", "if", "then", "else", "items", "contentSchema",
}
LIST = {"allOf", "anyOf", "oneOf", "prefixItems", "items"}
MAP = {"properties", "patternProperties", "dependentSchemas", "dependencies", "$defs", "definitions"}

ATTEMPTS = 6
CORPUS_DEPENDENT = frozenset({
    "twitter.ndjson", "twitter.yaml", "twitter.cbor", "citm.yaml", "citm.cbor",
    "schema/twitter.schema.json", "schema/citm.schema.json",
    "schema/twitter.json", "schema/citm.json",
    "model/twitter.valid.ndjson", "model/twitter.invalid.ndjson",
})


def table() -> dict:
    with open(BENCH_ROOT / "fixtures.toml", "rb") as f:
        return tomllib.load(f)


def _sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def drop_formats(schema):
    """Returns SCHEMA without its `format` keywords. Only schema positions are walked."""
    if not isinstance(schema, dict):
        return schema
    out = {}
    for k, v in schema.items():
        if k == "format" and isinstance(v, str):
            continue
        if k in LIST and isinstance(v, list):
            v = [drop_formats(s) for s in v]
        elif k in ONE and isinstance(v, dict):
            v = drop_formats(v)
        elif k in MAP and isinstance(v, dict):
            v = {n: drop_formats(s) for n, s in v.items()}
        out[k] = v
    return out


def retrieve(url: str, digest: str, fname: str, dest_dir: Path) -> None:
    """Downloads URL to dest_dir/fname unless it already exists with SHA-256 DIGEST."""
    dest = dest_dir / fname
    if dest.is_file() and _sha256_file(dest) == digest:
        return
    dest.parent.mkdir(parents=True, exist_ok=True)
    tmp = dest.with_suffix(dest.suffix + f".tmp.{os.getpid()}")
    for attempt in range(1, ATTEMPTS + 1):
        try:
            req = urllib.request.Request(url, headers={"User-Agent": "stury-bench/1.0"})
            with urllib.request.urlopen(req, timeout=120) as resp:
                h = hashlib.sha256()
                with tmp.open("wb") as out:
                    while True:
                        chunk = resp.read(1 << 16)
                        if not chunk:
                            break
                        h.update(chunk)
                        out.write(chunk)
            got = h.hexdigest()
            if got != digest:
                tmp.unlink(missing_ok=True)
                raise RuntimeError(f"SHA-256 mismatch for {url}: got {got}, expected {digest}")
            tmp.replace(dest)
            print(f"fetched {dest.relative_to(dest_dir.parent) if dest_dir.parent in dest.parents else dest}")
            return
        except urllib.error.HTTPError as e:
            tmp.unlink(missing_ok=True)
            if e.code not in (429, 503) or attempt == ATTEMPTS:
                raise RuntimeError(f"HTTP {e.code} fetching {url}") from e
            time.sleep(15 * attempt)
        except Exception:
            tmp.unlink(missing_ok=True)
            if attempt == ATTEMPTS:
                raise
            time.sleep(2 * attempt)


def fetch(group: str | None, out_dir: Path) -> None:
    """Downloads pinned files of GROUP (all groups when None), verifying every SHA-256."""
    for pin in table()["download"]:
        if group not in (None, pin["group"]):
            continue
        for name, digest in pin["files"].items():
            url = f"{pin['base']}/{name}" if name else pin["base"]
            save_name = pin.get("save", {}).get(name, name)
            retrieve(url, digest, save_name, out_dir / pin["dir"])
    if group in (None, "schemas"):
        jsb = out_dir / "jsonschema-benchmark"
        if jsb.is_dir():
            for schema in sorted(jsb.glob("*/schema.json")):
                noformat = json.dumps(drop_formats(json.loads(schema.read_bytes())), separators=(",", ":"), ensure_ascii=False)
                (schema.parent / "schema-noformat.json").write_text(noformat, encoding="utf-8")


def build_check_ir(out_dir: Path, odin_arg: str | None = None) -> int:
    """Builds `bench/tools/check_ir` and compiles `<out_dir>/check-ir/*.ir.json` for `bench/probes/check`."""
    tool_dir = BENCH_ROOT / "tools" / "check_ir"
    if not tool_dir.is_dir():
        print("skipping check-ir: bench/tools/check_ir not found", file=sys.stderr)
        return 0
    odin = find_odin(odin_arg)
    bin_path = BUILD_ROOT / "check_ir"
    bin_path.parent.mkdir(parents=True, exist_ok=True)
    cmd = [odin, "build", str(tool_dir), f"-collection:stury={REPO_ROOT / 'src'}", "-o:minimal", f"-out:{bin_path}"]
    r = subprocess.run(cmd, cwd=REPO_ROOT, capture_output=True, text=True)
    if r.returncode != 0:
        print(f"failed to build check_ir:\n{r.stderr}", file=sys.stderr)
        return 1

    ir_dir = out_dir / "check-ir"
    ir_dir.mkdir(parents=True, exist_ok=True)
    jobs: list[tuple[str, Path, bool]] = []
    for name in ("logs", "twitter", "citm", "applicator"):
        p = out_dir / "schema" / f"{name}.schema.json"
        if p.is_file():
            jobs.append((name, p, False))
    jsb = out_dir / "jsonschema-benchmark"
    if jsb.is_dir():
        for d in sorted(jsb.iterdir()):
            if not d.is_dir() or d.name == "krakend":
                continue
            src = d / "schema-noformat.json"
            if not src.is_file():
                src = d / "schema.json"
            if src.is_file():
                jobs.append((d.name, src, d.name == "draft-04"))

    for name, src, is_d07 in jobs:
        dst = ir_dir / f"{name}.ir.json"
        args = [str(bin_path), str(src), str(dst)]
        if is_d07:
            args.append("d07")
        p = subprocess.run(args, capture_output=True, text=True)
        if p.returncode != 0:
            print(f"check_ir failed for {name}: {p.stderr.strip()}", file=sys.stderr)
            return 1
    print(f"generated {len(jobs)} check-ir files under {ir_dir}")
    return 0


def materialize(
    names: list[str],
    *,
    out_dir: Path | None = None,
    group: str | None = None,
    check: bool = False,
    force: bool = False,
    generated_only: bool = False,
    downloads_only: bool = False,
    with_check_ir: bool = False,
    odin: str | None = None,
) -> int:
    target = (out_dir or (BENCH_ROOT / "fixtures")).resolve()
    target.mkdir(parents=True, exist_ok=True)

    unknown = [n for n in names if n not in gen.FIXTURES]
    if unknown:
        print("unknown fixture: " + ", ".join(unknown), file=sys.stderr)
        return 2

    if not generated_only:
        dl_group = group if group else ("corpus" if (names or check) and not downloads_only else None)
        fetch(dl_group, target)

    if downloads_only:
        return 0

    if names:
        selected = names
    elif generated_only:
        # Without downloaded corpus/twitter.json or corpus/citm_catalog.json, skip corpus-derived fixtures unless present.
        has_corpus = (target / "corpus" / "twitter.json").is_file() and (target / "corpus" / "citm_catalog.json").is_file()
        selected = [n for n in gen.FIXTURES if has_corpus or n not in CORPUS_DEPENDENT]
    else:
        selected = list(gen.FIXTURES)

    off = gen.write(selected, table()["generated"], check, out_dir=target, force=force)
    if off:
        print("not the pinned bytes: " + ", ".join(off), file=sys.stderr)
        return 1

    if with_check_ir and not check:
        return build_check_ir(target, odin_arg=odin)
    return 0
