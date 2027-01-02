# stury for Python

Free-threaded (`abi3-py311`, `cp314t`) PyO3 bindings for [`stury`](https://github.com/filip-41/stury): multi-format querying, lossless config editing, schema validation, experimental `.dbsty/` storage, and zero-copy Apache Arrow PyCapsule interop.

- **No runtime dependencies:** Arrow interop implements the [Arrow PyCapsule Interface](https://arrow.apache.org/docs/format/CDataInterface/PyCapsuleInterface.html) (`__arrow_c_stream__`, `__arrow_c_array__`, `__arrow_c_schema__`), so `stury` works directly with PyArrow, Polars, DuckDB, and Pandas without requiring `pyarrow` to be installed.
- **Multi-format support:** JSON, JSONC, JSON5, NDJSON, RFC 7464 JSON-seq, `logfmt`/CLF, YAML, TOML, XML, HTML5, Markdown, CSV/TSV, Parquet, Apache ORC, Avro OCF, Arrow IPC, SQLite 3 (read-only), CBOR, MessagePack, Protobuf/Textproto, INI, `.env`, HCL2, `.properties`, Lua, XLSX, ODS, and experimental `.sty`.
- **Composable query languages:** `sq` (default in Python; the CLI defaults to `jq`), `jq`, `sql`, `jsonpath`, `xpath`, `css`, and `peg`, with inline `~lang{...}` embeds.
- **Additional APIs:** `stury.Model` and `stury.TypeAdapter` typed codecs, `stury.HtmlRewriter` streaming HTML5 rewriter, `stury.merge` 3-way CST merge, `stury.outline`, `stury.inspect`, `stury.compress`/`stury.decompress`, and `stury.PartialJsonParser`.

For a longer walkthrough covering Arrow streams, editing, schemas, and `.dbsty/`, see [Using stury in Python](https://github.com/filip-41/stury/blob/main/docs/guides/python-and-arrow.md).

## Installation

```sh
pip install stury
# or:
uv pip install stury
```

To build from source in a virtual environment with `maturin`:

```sh
pip install "maturin>=1.7,<2.0"
maturin develop --release --manifest-path bindings/python/Cargo.toml
```

## Quick start

### Querying across formats and languages

```python
import stury

# sq (default), jq, SQL, JSONPath, XPath, CSS, PEG
stury.query(b'{"items": [1, 2, 3]}', ".items | map(. * 10)", lang="jq")
# [[10, 20, 30]]

csv = b"team,pts\na,10\nb,25\na,15\n"
stury.query(
    csv,
    "SELECT team, SUM(pts) AS total FROM _ GROUP BY team ORDER BY team",
    lang="sql",
    format="csv",
)
# [{"team": "a", "total": 25}, {"team": "b", "total": 25}]
```

### Zero-copy Arrow PyCapsule interop

```python
import duckdb
import polars as pl
import pyarrow as pa
import stury

csv = b"k,v,label\n1,10.5,alpha\n2,20.25,beta\n3,30.0,gamma\n"
sql = "SELECT k, v, label FROM _ WHERE k >= 2 ORDER BY k"

# Export directly to PyArrow, Polars, or DuckDB without copying buffers
pa_table = pa.table(stury.query_arrow(csv, sql, lang="sql", format="csv"))
pl_df = pl.DataFrame(stury.query_arrow(csv, sql, lang="sql", format="csv"))
ddb_rows = duckdb.from_arrow(stury.query_arrow(csv, sql, lang="sql", format="csv")).fetchall()

# Import any Arrow PyCapsule producer (PyArrow, Polars, DuckDB, Pandas) into stury
st_tbl = stury.from_arrow(pl_df)
parquet_bytes = st_tbl.to_bytes("parquet")
```

### Lossless config editing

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

### Schema validation and `.dbsty/` storage

```python
import stury

schema = stury.compile_schema('{"type":"object","required":["id"]}', format="json-schema")
assert schema.check(b'{"id": 1}').valid

with stury.open_db("metrics.dbsty", create=True) as db:
    with db.write() as w:
        w.create_table("users", [
            {"name": "id", "type": "int64", "pk": True},
            {"name": "name", "type": "utf8"},
        ])
        w.put("users", {"id": 1, "name": "alice"})

    # Zero-copy Arrow SQL query over an MVCC snapshot
    stream = db.query_arrow("SELECT id, name FROM users ORDER BY id")
    print(stream.read_all().to_pydict())
```

## Running tests

```sh
pytest -v bindings/python/tests/
```

## License

MIT. See [LICENSE](https://github.com/filip-41/stury/blob/main/LICENSE).
