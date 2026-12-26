# stury for Python

Free-threaded (`abi3-py39`, `cp313t`, `cp314t`) PyO3 bindings for the [`stury`](https://github.com/filip-41/stury) multi-format data engine, lossless CST editor, schema compiler, embedded `.dbsty/` ACID/MVCC database, and zero-copy Apache Arrow PyCapsule interface.

- **Zero runtime dependencies** — Apache Arrow interop uses the [Arrow PyCapsule Interface](https://arrow.apache.org/docs/format/CDataInterface/PyCapsuleInterface.html) (`__arrow_c_stream__`, `__arrow_c_array__`, `__arrow_c_schema__`) directly, working seamlessly with PyArrow, Polars, DuckDB, and Pandas without requiring `pyarrow` at import time.
- **20+ formats** — JSON, JSONC, JSON5, NDJSON, YAML, TOML, XML, HTML, CSV/TSV, Parquet, Arrow IPC, CBOR, MessagePack, INI, `.env`, HCL2, `.properties`, Lua, XLSX, ODS, and `.sty`.
- **7 query languages** — `sq`, `jq`, `sql`, `jsonpath`, `xpath`, `css`, `peg`.

## Installation

```sh
pip install stury
```

Or build from source in a virtual environment with `maturin`:

```sh
pip install "maturin>=1.7,<2.0"
maturin develop --release --manifest-path bindings/python/Cargo.toml
```

## Quick Start

### Querying Across Formats & Languages

```python
import stury

# sq (default), jq, SQL, JSONPath, XPath, CSS, PEG
stury.query(b'{"items": [1, 2, 3]}', ".items | map(. * 10)", lang="jq")
# [[10, 20, 30]]

csv = b"team,pts\na,10\nb,25\na,15\n"
stury.query(
    csv,
    "SELECT team, SUM(pts) AS total FROM input GROUP BY team ORDER BY team",
    lang="sql",
    format="csv",
)
# [{"team": "a", "total": 25}, {"team": "b", "total": 25}]
```

### Zero-Copy Arrow PyCapsule Interop (PyArrow, Polars, DuckDB)

```python
import duckdb
import polars as pl
import pyarrow as pa
import stury

csv = b"k,v,label\n1,10.5,alpha\n2,20.25,beta\n3,30.0,gamma\n"
sql = "SELECT k, v, label FROM input WHERE k >= 2 ORDER BY k"

# Export directly to PyArrow, Polars, or DuckDB with zero copies
pa_table = pa.table(stury.query_arrow(csv, sql, lang="sql", format="csv"))
pl_df = pl.DataFrame(stury.query_arrow(csv, sql, lang="sql", format="csv"))
ddb_rows = duckdb.from_arrow(stury.query_arrow(csv, sql, lang="sql", format="csv")).fetchall()

# Import any Arrow PyCapsule producer (PyArrow, Polars, DuckDB, Pandas) into stury
st_tbl = stury.from_arrow(pl_df)
parquet_bytes = st_tbl.to_bytes("parquet")
```

### Lossless CST Editing

```python
import stury

doc = """// header comment
{
  "name": "stury", // inline comment
  "version": 1
}
"""
with stury.open_edit(doc, format="jsonc") as sess:
    sess.set("/version", 2)
    sess.insert("", True, key="zero_copy")
    updated = sess.commit().decode("utf-8")
```

### Schema Validation & Embedded `.dbsty/` Database

```python
import stury

schema = stury.compile_schema('{"type":"object","required":["id"]}', format="json")
assert schema.check(b'{"id": 1}').valid

with stury.open_db("metrics.dbsty", create=True) as db:
    with db.write() as w:
        w.create_table("users", [
            {"name": "id", "type": "int64", "pk": True},
            {"name": "name", "type": "utf8"},
        ])
        w.put("users", {"id": 1, "name": "alice"})

    # Zero-copy Arrow SQL query over MVCC snapshot
    stream = db.query_arrow("SELECT id, name FROM users ORDER BY id")
    print(stream.read_all().to_pydict())
```

## Running Tests

```sh
pytest -v bindings/python/tests/test_stury.py
```

## License

MIT — see [LICENSE](https://github.com/filip-41/stury/blob/main/LICENSE).
