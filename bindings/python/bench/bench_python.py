#!/usr/bin/env python3
"""Benchmark suite for `stury` Python bindings (`stury.Model` + Arrow PyCapsule).

Gracefully skips optional peer libraries (`pydantic`, `msgspec`, `orjson`, `jsonschema`,
`pyarrow`, `polars`, `duckdb`) that are not installed in the current interpreter.
"""

from __future__ import annotations

import argparse
import gc
import importlib
import json
import resource
import statistics
import sys
import time
from typing import Any, Callable


def _try_import(name: str) -> Any | None:
    try:
        return importlib.import_module(name)
    except ImportError:
        return None


def _rss_mib() -> float:
    usage = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
    # macOS reports bytes; Linux reports KiB.
    if sys.platform == "darwin":
        return usage / (1024 * 1024)
    return usage / 1024


def _bench(fn: Callable[[], Any], *, warmup: int, rounds: int) -> tuple[float, float]:
    for _ in range(warmup):
        fn()
    gc.collect()
    samples_ms: list[float] = []
    for _ in range(rounds):
        t0 = time.perf_counter_ns()
        fn()
        samples_ms.append((time.perf_counter_ns() - t0) / 1_000_000.0)
    samples_ms.sort()
    med = statistics.median(samples_ms)
    if len(samples_ms) >= 4:
        q = statistics.quantiles(samples_ms, n=4)
        iqr = q[2] - q[0]
    else:
        iqr = samples_ms[-1] - samples_ms[0]
    return med, iqr


def _row_payload(n: int) -> tuple[bytes, bytes, list[dict[str, Any]]]:
    rows = [
        {
            "id": i,
            "name": f"user-{i % 1000}",
            "email": f"u{i % 1000}@example.com",
            "score": float((i * 17) % 1000) / 10.0,
            "active": (i % 2) == 0,
            "tags": ["core", "prod"] if (i % 3) == 0 else ["edge"],
        }
        for i in range(n)
    ]
    arr_bytes = json.dumps(rows, separators=(",", ":")).encode("utf-8")
    ndjson_bytes = b"\n".join(json.dumps(r, separators=(",", ":")).encode("utf-8") for r in rows) + b"\n"
    return arr_bytes, ndjson_bytes, rows


def main() -> int:
    ap = argparse.ArgumentParser(description="Benchmark stury Python bindings vs peers.")
    ap.add_argument("--rows", type=int, default=100_000, help="Row count for batch workloads")
    ap.add_argument("--warmup", type=int, default=2, help="Warmup iterations")
    ap.add_argument("--rounds", type=int, default=7, help="Timed iterations")
    ap.add_argument("--json", dest="json_out", default="", help="Optional JSON output path")
    ap.add_argument(
        "--require-stury",
        action="store_true",
        help="Exit non-zero if `import stury` fails",
    )
    args = ap.parse_args()

    stury = _try_import("stury")
    if stury is None:
        msg = "stury Python module not installed; build with `maturin develop --release --manifest-path bindings/python/Cargo.toml`"
        if args.require_stury:
            print(f"error: {msg}", file=sys.stderr)
            return 1
        print(msg)
        return 0

    orjson = _try_import("orjson")
    msgspec = _try_import("msgspec")
    pydantic = _try_import("pydantic")
    jsonschema = _try_import("jsonschema")
    pa = _try_import("pyarrow")
    pl = _try_import("polars")
    duckdb = _try_import("duckdb")

    arr_bytes, ndjson_bytes, _rows = _row_payload(args.rows)
    single_bytes = json.dumps(_rows[0], separators=(",", ":")).encode("utf-8")
    schema_obj = {
        "type": "object",
        "required": ["id", "name", "email", "score", "active", "tags"],
        "properties": {
            "id": {"type": "integer", "minimum": 0},
            "name": {"type": "string", "minLength": 1},
            "email": {"type": "string"},
            "score": {"type": "number"},
            "active": {"type": "boolean"},
            "tags": {"type": "array", "items": {"type": "string"}},
        },
    }
    schema_bytes = json.dumps(schema_obj).encode("utf-8")

    results: list[dict[str, Any]] = []

    def record(workload: str, impl: str, fn: Callable[[], Any], payload_len: int) -> None:
        med, iqr = _bench(fn, warmup=args.warmup, rounds=args.rounds)
        mb_s = (payload_len / (1024 * 1024)) / (med / 1000.0) if med > 0 else 0.0
        entry = {
            "workload": workload,
            "impl": impl,
            "median_ms": round(med, 3),
            "iqr_ms": round(iqr, 3),
            "mib_per_s": round(mb_s, 1),
            "rss_mib": round(_rss_mib(), 1),
        }
        results.append(entry)
        print(f"{workload:32s} {impl:18s} {med:8.3f} ms (IQR {iqr:6.3f}) {mb_s:8.1f} MiB/s  RSS {entry['rss_mib']:.1f} MiB")

    # 1. JSON syntax-only validate vs full parse peers.
    record("json_validate_batch", "stury.validate", lambda: stury.validate(arr_bytes, format="json"), len(arr_bytes))
    record("json_validate_batch", "json.loads", lambda: json.loads(arr_bytes), len(arr_bytes))
    if orjson is not None:
        record("json_validate_batch", "orjson.loads", lambda: orjson.loads(arr_bytes), len(arr_bytes))
    if msgspec is not None:
        record("json_validate_batch", "msgspec.json", lambda: msgspec.json.decode(arr_bytes), len(arr_bytes))

    # 2. Single + batch typed model decode & dump.
    class SturyUser(stury.Model):
        id: int
        name: str
        email: str
        score: float
        active: bool
        tags: list[str]

    stury_list = stury.TypeAdapter(list[SturyUser])
    record("model_decode_single", "stury.Model", lambda: SturyUser.model_validate_json(single_bytes), len(single_bytes))
    record("model_decode_batch", "stury.TypeAdapter", lambda: stury_list.validate_json(arr_bytes), len(arr_bytes))
    stury_models = stury_list.validate_json(arr_bytes)
    record("model_dump_batch", "stury.dump_json", lambda: stury_list.dump_json(stury_models), len(arr_bytes))

    if pydantic is not None:
        class PydUser(pydantic.BaseModel):
            id: int
            name: str
            email: str
            score: float
            active: bool
            tags: list[str]

        pyd_list = pydantic.TypeAdapter(list[PydUser])
        record("model_decode_single", "pydantic", lambda: PydUser.model_validate_json(single_bytes), len(single_bytes))
        record("model_decode_batch", "pydantic", lambda: pyd_list.validate_json(arr_bytes), len(arr_bytes))
        pyd_models = pyd_list.validate_json(arr_bytes)
        record("model_dump_batch", "pydantic", lambda: pyd_list.dump_json(pyd_models), len(arr_bytes))

    if msgspec is not None:
        class MsUser(msgspec.Struct):
            id: int
            name: str
            email: str
            score: float
            active: bool
            tags: list[str]

        ms_dec = msgspec.json.Decoder(list[MsUser])
        ms_enc = msgspec.json.Encoder()
        record("model_decode_single", "msgspec", lambda: msgspec.json.decode(single_bytes, type=MsUser), len(single_bytes))
        record("model_decode_batch", "msgspec", lambda: ms_dec.decode(arr_bytes), len(arr_bytes))
        ms_models = ms_dec.decode(arr_bytes)
        record("model_dump_batch", "msgspec", lambda: ms_enc.encode(ms_models), len(arr_bytes))

    # 3. JSON Schema Draft 2020-12 batch validation.
    compiled_schema = stury.compile_schema(schema_bytes)
    record(
        "schema_validate_ndjson",
        "stury.Schema",
        lambda: compiled_schema.check(ndjson_bytes, format="ndjson"),
        len(ndjson_bytes),
    )
    if jsonschema is not None:
        val_cls = jsonschema.validators.validator_for(schema_obj)
        validator = val_cls(schema_obj)
        sample_rows = _rows[: min(len(_rows), 5_000)]
        record(
            "schema_validate_5k",
            "jsonschema",
            lambda: [validator.is_valid(r) for r in sample_rows],
            len(ndjson_bytes) * len(sample_rows) // max(len(_rows), 1),
        )

    # 4. Arrow PyCapsule export + zero-copy pointer check.
    sql = "SELECT id, score, active FROM input WHERE active = true"
    record(
        "arrow_query_ndjson",
        "stury.query_arrow",
        lambda: stury.query_arrow(ndjson_bytes, sql, lang="sql", format="ndjson").read_all(),
        len(ndjson_bytes),
    )
    if pa is not None:
        stream = stury.query_arrow(ndjson_bytes, sql, lang="sql", format="ndjson")
        tbl = pa.table(stream)
        expected_rows = (args.rows + 1) // 2
        assert tbl.num_rows == expected_rows, (
            f"arrow_query_ndjson returned {tbl.num_rows} rows, expected {expected_rows}"
        )
        buf_addr = tbl.column(0).chunk(0).buffers()[1].address
        print(f"arrow_pycapsule_check            pyarrow            rows={tbl.num_rows} col0_buf_addr=0x{buf_addr:x}")
    if pl is not None:
        record(
            "arrow_query_to_polars",
            "polars.from_arrow",
            lambda: pl.from_arrow(stury.query_arrow(ndjson_bytes, sql, lang="sql", format="ndjson")),
            len(ndjson_bytes),
        )
    if duckdb is not None:
        record(
            "arrow_query_to_duckdb",
            "duckdb.from_arrow",
            lambda: duckdb.from_arrow(stury.query_arrow(ndjson_bytes, sql, lang="sql", format="ndjson")).fetchall(),
            len(ndjson_bytes),
        )

    if args.json_out:
        with open(args.json_out, "w", encoding="utf-8") as fh:
            json.dump(results, fh, indent=2)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
