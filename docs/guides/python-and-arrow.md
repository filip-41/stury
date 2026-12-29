# Using stury in Python with Polars, DuckDB, and Arrow

The `stury` Python package exposes `stury`'s multi-format parsers, query languages, lossless config editor, schema validator, and embedded `.dbsty/` database directly in Python. Columnar query results move between `stury`, Polars, DuckDB, PyArrow, and Pandas over the Apache Arrow PyCapsule Interface without copying buffers and without requiring `pyarrow` as a dependency.

## Installation

Install prebuilt wheels with `uv` or `pip` (Python 3.9+):

```sh
uv pip install stury
# or:
pip install stury
```

To build from a local source checkout instead:

```sh
pip install "maturin>=1.7,<2.0"
maturin develop --release --manifest-path bindings/python/Cargo.toml
```

### Zero `pyarrow` runtime dependency and free-threaded Python

`stury` has no runtime dependencies (`dependencies = []`). Its `RecordBatch`, `Table`, and `RecordBatchStream` classes implement the Apache Arrow PyCapsule methods (`__arrow_c_stream__`, `__arrow_c_array__`, and `__arrow_c_schema__`) directly in Rust.

Because Polars, DuckDB, PyArrow, and Pandas consume those capsules directly from memory, you can pass a `stury` stream into Polars or DuckDB without installing `pyarrow`.

The extension module is built for both standard CPython (3.9+ `abi3` wheels) and free-threaded CPython (`3.14t`, with `gil_used = false`). Long-running Rust calls release the GIL so worker threads scale across cores, and poll Python signals every 50 ms so `Ctrl-C` interrupts queries cleanly with `KeyboardInterrupt`.

## Querying data: Python objects vs zero-copy Arrow streams

Use `stury.query()` when you want Python lists, dicts, or JSON bytes, and `stury.query_arrow()` (or `stury.query(..., as_arrow=True)`) when feeding a columnar engine like Polars or DuckDB.

### `stury.query()`

```python
import stury

# sq (default language for stury.query)
stury.query(
    b'{"user": "ada", "active": true}',
    'if input.active then input.user else "guest"',
    lang="sq",
)
# ['ada']

# jq
stury.query(b'{"items": [1, 2, 3]}', ".items | map(. * 10)", lang="jq")
# [[10, 20, 30]]

# SQL over CSV
csv_bytes = b"team,pts\na,10\nb,25\na,15\n"
stury.query(
    csv_bytes,
    "SELECT team, SUM(pts) AS total FROM input GROUP BY team ORDER BY team",
    lang="sql",
    format="csv",
)
# [{'team': 'a', 'total': 25}, {'team': 'b', 'total': 25}]

# Compact UTF-8 JSON bytes instead of Python objects
stury.query(b'{"x": 42}', ".x", lang="jq", as_json=True)
# b'[42]'
```

`stury.query(data, expr, lang="sq", format=None, *, as_arrow=False, as_json=False)` accepts `bytes`, `bytearray`, `memoryview`, or `str` for `data`, auto-detects the input format when `format=None`, and supports every query language (`sq`, `jq`, `sql`, `jsonpath`, `xpath`, `css`, `peg`). Passing both `as_arrow=True` and `as_json=True` raises `ValueError`.

### `stury.query_arrow()` with Polars, DuckDB, PyArrow, and Pandas

`stury.query_arrow(data, expr, lang="sql", format=None)` defaults to `lang="sql"` and returns a `RecordBatchStream`. Hand that stream directly to any Arrow PyCapsule consumer:

```python
import duckdb
import polars as pl
import pyarrow as pa
import stury

csv_bytes = b"k,v,label\n1,10.5,alpha\n2,20.25,beta\n3,30.0,gamma\n"
sql = "SELECT k, v, label FROM input WHERE k >= 2 ORDER BY k"

# Polars (no pyarrow required)
pl_df = pl.DataFrame(stury.query_arrow(csv_bytes, sql, format="csv"))
# Also works with pl.from_arrow(stream)

# DuckDB (no pyarrow required)
ddb_rel = duckdb.from_arrow(stury.query_arrow(csv_bytes, sql, format="csv"))
rows = ddb_rel.fetchall()
# [(2, 20.25, 'beta'), (3, 30.0, 'gamma')]

# PyArrow and Pandas
pa_tbl = pa.table(stury.query_arrow(csv_bytes, sql, format="csv"))
pd_df = pa_tbl.to_pandas()
```

### Lazy batch iteration and cancellation

Each `RecordBatchStream` is a single-use stream that yields `RecordBatch` chunks lazily so large queries do not need to buffer every row up front. Use it as a context manager, iterate batch by batch, or stop early with `.cancel()`:

```python
import stury

csv_bytes = b"k,v,label\n1,10.5,alpha\n2,20.25,beta\n3,30.0,gamma\n"

with stury.query_arrow(csv_bytes, "SELECT k, v, label FROM input", format="csv") as stream:
    for batch in stream:
        print(batch.num_rows, batch.column_names)
        print(batch.to_pydict())
        if batch.num_rows > 0:
            stream.cancel()
            assert stream.is_cancelled
            break
```

Call `stream.read_all()` if you want to materialize every batch into a `stury.Table` (`num_rows`, `num_columns`, `num_batches`, `column_names`, `to_batches()`, `to_pydict()`, `to_pylist()`). Note that once a consumer calls `__arrow_c_stream__()` (such as `pl.DataFrame(stream)` or `pa.table(stream)`), ownership transfers to that capsule, and exiting a `with` block afterward leaves the exported capsule intact.

### Reading Avro, ORC, SQLite, and logfmt straight into Polars or DuckDB

`stury.query_arrow()` supports the same formats as the CLI, so you can stream Avro OCF, Apache ORC v0.12, SQLite 3 tables, and structured `logfmt`/CLF logs directly into Polars or DuckDB over Arrow PyCapsule with zero intermediate files:

```python
import duckdb
import polars as pl
import stury

# Avro / ORC / logfmt -> Polars DataFrame
avro_df = pl.DataFrame(stury.query_arrow(open("events.avro", "rb").read(), "SELECT * FROM _", format="avro"))
orc_df  = pl.DataFrame(stury.query_arrow(open("sales.orc", "rb").read(), "SELECT region, SUM(amount) FROM _ GROUP BY region", format="orc"))
log_df  = pl.DataFrame(stury.query_arrow(b"level=info status=200 ms=12\n", "SELECT level, status, ms FROM _", format="logfmt"))

# SQLite table (first user table) -> DuckDB relation
rel = duckdb.from_arrow(
    stury.query_arrow(open("app.sqlite", "rb").read(), "SELECT * FROM _ WHERE active = 1", format="sqlite")
)
```

## Importing Arrow data into `stury` (`from_arrow`)

Going the other direction is just as direct. `stury.from_arrow(obj)` imports any Python object that implements `__arrow_c_stream__` or `__arrow_c_array__` (Polars `DataFrame`, DuckDB relations, PyArrow `Table` or `RecordBatch`, and Pandas DataFrames with Arrow stream support) into a `stury.Table`.

Once imported, you can serialize straight to Parquet, CSV, NDJSON, `.sty`, `.xlsx`, JSON, or other writable formats via `.to_bytes(...)`, or run SQL, `sq`, or `jq` queries against the table:

```python
import duckdb
import pandas as pd
import polars as pl
import pyarrow as pa
import stury

# Polars -> stury -> SQL query -> Polars
pl_in = pl.DataFrame({
    "dept": ["eng", "eng", "sales", "sales"],
    "salary": [150, 200, 120, 130],
})
st_tbl = stury.from_arrow(pl_in)

agg_df = pl.DataFrame(
    st_tbl.query_arrow(
        "SELECT dept, SUM(salary) AS total FROM input GROUP BY dept ORDER BY dept"
    )
)

# Or return Python dicts directly
rows = st_tbl.query("SELECT dept, COUNT(*) AS n FROM input GROUP BY dept")

# Serialize to Parquet, CSV, NDJSON, .sty, or Excel bytes
parquet_bytes = st_tbl.to_bytes("parquet")
csv_bytes = st_tbl.to_bytes("csv")
ndjson_bytes = st_tbl.to_bytes("ndjson")
sty_bytes = st_tbl.to_bytes("sty")
xlsx_bytes = st_tbl.to_bytes("xlsx")

# DuckDB relation -> stury
ddb_rel = duckdb.sql("SELECT 1 AS a, 'hello' AS b UNION ALL SELECT 2, 'world'")
st_from_ddb = stury.from_arrow(ddb_rel)
assert st_from_ddb.to_pylist() == [{"a": 1, "b": "hello"}, {"a": 2, "b": "world"}]

# Pandas -> stury (direct when __arrow_c_stream__ is present, otherwise via PyArrow)
pd_df = pd.DataFrame({"x": [10, 20, 30], "y": ["p", "q", "r"]})
arrow_src = pd_df if hasattr(pd_df, "__arrow_c_stream__") else pa.Table.from_pandas(pd_df, preserve_index=False)
st_from_pd = stury.from_arrow(arrow_src)
```

`to_bytes(format, *, compact=False, sort_keys=False, ascii=False, tab=False, refuse_facts=False)` is available on both `Table` and `RecordBatch`. Unlike top-level `stury.query()` (which defaults to `lang="sq"`), `Table.query(expr, lang="sql")`, `Table.query_arrow(expr, lang="sql")`, and `RecordBatch.query_arrow(expr, lang="sql")` all default to `lang="sql"`.

`from_arrow()` handles Arrow types across round trips: signed integers (`int32`, `int64`, widening narrower widths), unsigned integers (`uint64`, widening narrower widths), floats (`float64`, widening `float32`), booleans, UTF-8 strings and `StringView`, dates (`Date32`), naive and UTC timestamps, `Decimal128`, nested structs and lists, dictionary-encoded columns, and Parquet `VARIANT` extension columns (`arrow.parquet.variant`).

## Lossless config editing from Python

Open a lossless edit session with `stury.open_edit(data, format=None)` to modify any CST-backed format (JSON, JSONC, JSON5, YAML, TOML, XML, HTML5, HCL2, INI, `.env`, `.properties`, Lua, or Textproto) while keeping comments, key order, and untouched formatting intact. Paths use RFC 6901 JSON Pointers (`""` for the document root, `"/a/b"` for nested keys):

```python
import stury

doc = """// leading comment must survive
{
  "name": "stury", // inline comment
  "version": 1,
  "tags": ["fast", "zero-copy"],
  "drop_me": true
}
"""

with stury.open_edit(doc, format="jsonc") as sess:
    sess.set("/version", 2)
    sess.delete("/drop_me")
    sess.insert("/tags", "arrow")                # append to array
    sess.insert("/tags", "rust", index=0)        # insert at index 0
    sess.insert("", True, key="free_threaded")   # add object key at root
    updated = sess.commit().decode("utf-8")
```

Key method options on `EditSession`:

- `sess.set(ptr, value, *, raw_json=False)`: Replaces an existing value. Pass `raw_json=True` to parse `value` as raw JSON bytes or text instead of converting a Python object.
- `sess.insert(ptr, value, *, key=None, index=None, raw_json=False)`: Inserts an object key when `key=` is given, or inserts an array item (`index=0` inserts first, `index=-1` or `None` appends last, `index=n` inserts at position `n`).
- `sess.delete(ptr)`: Deletes a key or array item along with its owned comments.
- `sess.commit(target_format=None, *, reflow=False, edit_anchors=False, verify=False) -> bytes`: Applies pending edits and returns the updated document bytes. Set `edit_anchors=True` to unshare YAML anchors/aliases during edits, or `verify=True` to check post-edit parse validity.

## Format detection, validation, conversion, diffing, and schemas

Five top-level helpers handle everyday format and schema tasks:

```python
import json
import stury

# 1. Detect format, compression, encoding, and confidence
info = stury.sniff(b"name,score\nalice,10\nbob,20\n")
assert info.format == "csv"
assert info.compression == "none"
# info.encoding, info.confidence, info.to_dict()

# 2. Strict syntax validation (raises SturySyntaxError on invalid input)
stury.validate("a = 1\nb = 'hello'\n", format="toml")

# 3. Convert between formats
yaml_bytes = stury.convert(b'{"z": 1, "a": [2, 3]}', to="yaml", from_format="json")
json_bytes = stury.convert(yaml_bytes, to="json", from_format="yaml", compact=True, sort_keys=True)

# 4. Semantic structural diff (list of RFC 6902 dicts, or JSON string with emit_patch=True)
ops = stury.diff(b'{"a": 1, "b": 2}', b'{"a": 1, "b": 3, "c": 4}', format="json")
patch_str = stury.diff(b'{"a": 1}', b'a: 2\n', format="json", new_format="yaml", emit_patch=True)

# 5. Compile once, validate across threads, or infer a JSON Schema
schema_src = json.dumps({
    "$schema": "https://json-schema.org/draft/2020-12/schema",
    "type": "object",
    "required": ["id", "name"],
    "properties": {
        "id": {"type": "integer", "minimum": 1},
        "name": {"type": "string"},
    },
})
schema = stury.compile_schema(schema_src, format="json")  # also supports "ddl" and "xsd" (auto-detected if omitted)

res = schema.check(b'{"id": 0, "name": 123}')
if not res:
    print(res.valid, res.errors)  # [{'path': ..., 'schema_path': ..., 'message': ...}]

# Or raise SturySchemaError directly on failure:
schema.check(b'{"id": 7, "name": "ada"}', raise_on_error=True)

# Infer JSON Schema Draft 2020-12 from sample data:
inferred_json = stury.infer_schema(b'[{"id": 1, "name": "a"}, {"id": 2, "name": "b"}]', format="json")
```

Compiled `Schema` objects are immutable and safe to share across threads.

## Embedded `.dbsty/` database from Python

> **Experimental:** The `.dbsty/` on-disk format is experimental before `stury` 1.0 (see [Using `.dbsty/` as a local database](./local-database.md) and [STABILITY.md](../../STABILITY.md)).

Open or create a `.dbsty/` directory with `stury.open_db(path, *, create=True, read_only=False)`. The returned `Database` handle is thread-safe and supports concurrent snapshot reads alongside an exclusive writer:

```python
import duckdb
import polars as pl
import stury

with stury.open_db("metrics.dbsty", create=True) as db:
    # Exclusive write transaction (commits on clean exit, aborts on exception)
    with db.write() as w:
        w.create_table(
            "users",
            [
                {"name": "id", "type": "int64", "pk": True},
                {"name": "name", "type": "utf8"},
                {"name": "score", "type": "float64", "nullable": True},
            ],
        )
        w.put("users", {"id": 1, "name": "alice", "score": 98.5})
        w.put("users", {"id": 2, "name": "bob", "score": 82.0})
        w.put("users", [3, "carol", None])  # sequences work too

    print(db.tables())  # ['users']

    # Non-blocking write check: raises SturyBusyError if another WriteTx is active
    w1 = db.write()
    try:
        try:
            db.try_write()
        except stury.SturyBusyError:
            pass
        w1.delete("users", 3)
        commit_seq = w1.commit()
    finally:
        w1.abort()

    # Snapshot reads (isolated from concurrent writes)
    with db.read() as r:
        alice = r.get("users", 1)   # {'id': 1, 'name': 'alice', 'score': 98.5}
        all_rows = r.scan("users")

    # SQL queries -> Python dicts or zero-copy Arrow streams
    dicts = db.query("SELECT id, name FROM users ORDER BY id")
    pl_df = pl.DataFrame(db.query_arrow("SELECT name, score FROM users WHERE score > 90"))
    total = duckdb.from_arrow(db.query_arrow("SELECT SUM(score) AS s FROM users")).fetchall()
```

Supported column type names in `create_table()` include `bool`, `int32`, `int64`, `uint64`, `float64`, `utf8`, `binary`, `date`, `timestamp`, `decimal` (or `decimal(p,s)`), and `variant`. If no column sets `"pk": True`, the first column becomes the non-nullable primary key automatically.

## Exception hierarchy

All `stury`-specific exceptions inherit from `stury.SturyError`:

| Exception | Parent | When it is raised |
| --- | --- | --- |
| `SturyError` | `Exception` | Base class for all `stury` errors, unsupported formats, closed handles, or invalid arguments from Rust |
| `SturySyntaxError` | `SturyError` | Input syntax errors in `validate`, `convert`, `query`, `open_edit`, or malformed `raw_json` values |
| `SturyQueryError` | `SturyError` | Query compilation or runtime execution failures |
| `SturySchemaError` | `SturyError` | Schema compilation errors or failed `Schema.check(..., raise_on_error=True)` |
| `SturyBusyError` | `SturyError` | `.dbsty/` database lock held by another process, or active writer when calling `db.try_write()` |
| `SturyIoError` | `SturyError` | Filesystem/I/O failures or a poisoned `.dbsty/` writer after a failed sync |

Python-level argument mismatches (such as passing both `as_arrow=True` and `as_json=True` to `query()`, passing `index < -1` to `EditSession.insert()`, or passing a non-Arrow object to `from_arrow()`) raise standard Python `ValueError` or `TypeError`. Interrupting a blocking call with `Ctrl-C` raises `KeyboardInterrupt`.

## See also

- [Installing stury](../install.md)
- [Using `.dbsty/` as a local database and search store](./local-database.md)
- [Lossless config, markup, and spreadsheet editing](./lossless-editing.md)
- [Querying and joining CSV, Parquet, Arrow, and spreadsheets](./tabular-and-analytics.md)
- [Schemas: validation, inference, breaking changes, and codegen](./schemas-and-evolution.md)
- [CLI reference](../cli.md)
