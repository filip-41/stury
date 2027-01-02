# Rust library guide

This guide covers embedding `stury` in Rust applications: the top-level `stury::*` API, lossless editing, semantic diff and merge, `QueryEngine`, typed struct codecs (`derive` and opt-in `serde`), `SchemaDoc`, and the experimental `.dbsty/` store.

## Adding `stury` to `Cargo.toml`

Default features enable `std`, all built-in formats, lossless editing and diffing (text/config/markup formats including HTML5, Markdown, and Textproto, plus Excel/ODS writeback), streaming `HtmlRewriter`, all query languages, the schema engine, compression (`.gz`, `.zst` via `io-zstd-c` by default or pure-Rust `io-zstd` under `--no-default-features`, `.lz4`, `.bz2`, `.xz`), and `.dbsty/`:

```toml
[dependencies]
stury = "0.7"
```

For smaller binaries, `no_std + alloc`, or WebAssembly targets, disable default features and turn on only what you use:

```toml
[dependencies]
# JSON + lossless editing only (no_std + alloc compatible):
stury = { version = "0.7", default-features = false, features = ["fmt-json", "cst"] }

# Typed JSON structs with zero-syn derive macros:
stury = { version = "0.7", default-features = false, features = ["std", "derive"] }

# Opt-in serde bridge (serde is not in default features):
stury = { version = "0.7", default-features = false, features = ["std", "fmt-json", "serde"] }
```

See [Architecture](architecture.md#feature-matrix-no_std--alloc-and-webassembly) for the full feature table.

## Top-level API (`stury::*`)

Every top-level function returns `Result<_, stury::Error>`. Specific error types (`EditError`, `DiffError`, `QueryError`, `SchemaError`, `StyError`, `DbError`, `TxError`, `BridgeError`) convert into `stury::Error` with `?` and keep the original error in `core::error::Error::source()`.

### Format detection and validation

```rust
use stury::{FormatId, ReadOptions, sniff, validate, validate_with_options};

let input = br#"{"service": "api", "port": 8080}"#;

// Detect format, compression, and text encoding without consuming the slice
let detected = sniff(input);
assert_eq!(detected.format, Some(FormatId::Json));

// Strict RFC 8259 validation without building a DOM
validate(input, FormatId::Json)?;

// Enforce structural limits
let opts = ReadOptions {
    max_depth: Some(64),
    max_nodes: Some(100_000),
    ..ReadOptions::default()
};
validate_with_options(input, FormatId::Json, &opts)?;
# Ok::<(), stury::Error>(())
```

### Converting, formatting, and streaming (`ByteRead` / `ByteWrite`)

```rust
use stury::{FactsPolicy, FormatId, WriteOptions, convert, format};

let json = br#"{"name":"ada","score":42}"#;

// Convert JSON -> TOML -> CBOR -> compact sorted JSON
let toml = convert(json, FormatId::Json, FormatId::Toml, &WriteOptions::default())?;
let cbor = convert(&toml, FormatId::Toml, FormatId::Cbor, &WriteOptions::default())?;
let back = convert(
    &cbor,
    FormatId::Cbor,
    FormatId::Json,
    &WriteOptions {
        compact: true,
        sort_keys: true,
        ..WriteOptions::default()
    },
)?;
assert_eq!(back, b"{\"name\":\"ada\",\"score\":42}\n");

// Refuse silent loss of format-native metadata (such as YAML comments -> JSON)
let strict = WriteOptions {
    facts_policy: FactsPolicy::Refuse,
    ..WriteOptions::default()
};
assert!(convert(b"# comment\na: 1\n", FormatId::Yaml, FormatId::Json, &strict).is_err());

// Format within a format (keeps comments in JSONC/JSON5)
let pretty = format(br#"{"b":2,"a":1}"#, FormatId::Json, &WriteOptions::default())?;
# let _ = pretty;
# Ok::<(), stury::Error>(())
```

For large or streaming inputs (including `no_std + alloc` custom transports), use `validate_stream`, `format_stream`, and `convert_stream` over `ByteRead` / `ByteWrite` (plus `validate_stream_with_options`, `convert_stream_with_read_options`, and the `std::io` wrappers `validate_reader`, `format_io`, and `convert_io`).

Two extra JSON helpers live under `stury::formats::json`:

- `stury::formats::json::jcs`: RFC 8785 Canonical JSON (`write_jcs_tape`, `write_jcs_tape_with_options`, `validate_jcs`, `validate_jcs_with_options`, `format_jcs_f64`).
- `stury::formats::json::partial::PartialJsonParser`: incremental parser for chunked JSON streams (such as streamed model responses or partial network payloads).

Multi-document formats (`Ndjson`, `Rfc7464`, `Yaml`, `Cbor`, `MsgPack`) convert directly into multi-document or tabular targets (`Parquet`, `ArrowIpc`, `Sty`, `Csv`, `Xlsx`), or wrap into a JSON array when targeting single-document `Json`.

## Lossless editing (`stury::edit`)

`stury::edit` parses UTF-8, UTF-8 BOM, and UTF-16 LE/BE documents into a `CstTree` and rewrites only the changed spans. Untouched comments, key order, quote styles, whitespace, and line endings stay intact:

```rust
use stury::{EditOptions, EditStep, EditTarget, FormatId, InsertSpec, Position, ValueSpec, edit};

let src = b"// production config\n{\n  \"port\": 8080,\n  \"workers\": 4\n}\n";
let mut sess = edit(src, FormatId::Jsonc)?;

sess.set(EditTarget::Path(&[EditStep::Key("port")]), ValueSpec::Int(9090))?;
sess.insert(
    EditTarget::Path(&[]),
    Position::Last,
    InsertSpec::Member {
        key: "tls".into(),
        value: ValueSpec::Bool(true),
    },
)?;

let res = sess.commit(EditOptions::default())?;
let text = core::str::from_utf8(&res.bytes).unwrap();
assert!(text.contains("// production config"));
assert!(text.contains("\"port\": 9090"));
assert!(text.contains("\"tls\": true"));
# Ok::<(), stury::Error>(())
```

For UTF-16 or BOM inputs, call `res.render_original_encoding()` to write bytes back in the original encoding and BOM.

### HTML5 editing and streaming rewrites

- **`HtmlEditor`** (`stury::formats::html::edit::HtmlEditor`): lossless CST editor for HTML5 that keeps untouched markup, comments, attribute order, and whitespace intact.
- **`HtmlRewriter`** (`stury::ops::html_rewrite::HtmlRewriter`): constant-memory streaming HTML5 rewriter driven by CSS selectors (`remove`, `remove_and_keep_content`, `set_attribute`, `remove_attribute`, `set_inner_content`, `replace`, `before`, `after`, `prepend`, `append`, `set_tag_name`). Exposed on the CLI as `stury rewrite --html` and in C as `stury_html_rewriter_*`.

## Semantic diff, patch, and 3-way merge

```rust
use stury::{
    DiffOptions, EditOptions, FormatId, MergeOptions, MergeResult, diff, diff_formats, merge, patch,
};

// Same-format or cross-format semantic diff (returns RFC 6902 DiffOps)
let d = diff_formats(
    br#"{"a":1,"b":"hi"}"#,
    FormatId::Json,
    b"a: 1\nb: bye\n",
    FormatId::Yaml,
    &DiffOptions::default(),
)?;
assert_eq!(d.len(), 1);
let rfc6902_json = d.to_json_patch()?;

// Apply RFC 6902 ops losslessly onto a CST-backed document
let patched = patch(br#"{"a":1,"b":"hi"}"#, FormatId::Json, &d.ops, EditOptions::default())?;

// 3-way semantic merge keeping comments intact
let base   = b"// cfg\n{\n  \"a\": 1,\n  \"b\": 2\n}\n";
let ours   = b"// cfg\n{\n  \"a\": 10,\n  \"b\": 2\n}\n";
let theirs = b"// cfg\n{\n  \"a\": 1,\n  \"b\": 20\n}\n";
match merge(base, ours, theirs, FormatId::Jsonc, &MergeOptions::default())? {
    MergeResult::Clean(bytes) => {
        assert!(core::str::from_utf8(&bytes).unwrap().contains("// cfg"));
    }
    MergeResult::Conflicts { conflicts, .. } => {
        eprintln!("{} merge conflict(s)", conflicts.len());
    }
}
# let _ = (rfc6902_json, patched);
# Ok::<(), stury::Error>(())
```

## Querying with `QueryEngine`

`QueryEngine` runs `sq`, SQL, `jq`, JSONPath, XPath, CSS, and `~peg` queries over any `TableSource` (`CsvTableSource`, `ParquetTableSource`, `ArrowTableSource`, `NdjsonTableSource`, `StyTableSource`, `SheetTableSource`, `BatchTableSource`, `UnionTableSource`, `FileMetaTableSource`, `DocTableSource`, or `.dbsty/` tables) or structured `ScalarValue`s.

### SQL over tabular formats

```rust
use std::sync::Arc;
use stury::model::columnar::ScalarValue;
use stury::ops::query::{CsvTableSource, QueryEngine};

let csv = CsvTableSource::from_bytes(b"team,pts\na,10\nb,25\na,15\n".to_vec())?;
let res = QueryEngine::new()
    .with_primary(Arc::new(csv))
    .query_sql_serial("SELECT team, MAX(pts) FROM _ GROUP BY team ORDER BY team")?;

assert_eq!(
    res.rows(),
    vec![
        vec![ScalarValue::Utf8("a".into()), ScalarValue::Int64(15)],
        vec![ScalarValue::Utf8("b".into()), ScalarValue::Int64(25)],
    ]
);
# Ok::<(), stury::ops::query::QueryError>(())
```

For multi-core execution, pass a `stury::host::ThreadPoolExecutor` and a `CancelToken` (`NeverCancel` or `AtomicCancelToken`) to `query_sql` or `SqRunOptions::with_executor`.

### `sq` and `jq` queries

```rust
use stury::model::columnar::ScalarValue;
use stury::ops::query::{QueryEngine, SqRunOptions};

// sq over a structured ScalarValue
let doc = ScalarValue::Struct(vec![
    ("user".into(), ScalarValue::Utf8("ada".into())),
    ("active".into(), ScalarValue::Bool(true)),
]);
let sq_out = QueryEngine::new().query_sq_value(
    r#"if input.active then input.user else "guest""#,
    doc,
    &SqRunOptions::default(),
)?;
assert_eq!(sq_out.values, vec![ScalarValue::Utf8("ada".into())]);

// jq 1.8.2 filter over JSON bytes
let jq_out = QueryEngine::new()
    .query_jq_json(".items | map(. * 2)", br#"{"items":[1,2,3]}"#)?;
assert!(jq_out.error.is_none());
# Ok::<(), stury::Error>(())
```

## Typed struct codecs (`derive` vs `serde`)

Choose between three options depending on your constraints:

- **`#[derive(SturyDecode, SturyEncode)]`** (`features = ["derive"]`): fastest option for JSON. Decodes and encodes in one pass over `JsonCursor` / `JsonEncoder` with no intermediate DOM and no `syn`/`quote` build dependency.
- **`#[derive(SturyModel)]`** (plus `TapeDecode` / `TapeEncode`, `features = ["derive"]`): decodes and encodes Rust structs and enums across every tree format (`TreeTape`: YAML, TOML, XML, HCL, CBOR, MessagePack, INI, Dotenv, `.properties`, Lua, JSON/JSONC/JSON5).
- **`stury::serde_bridge`** (`features = ["serde", "fmt-json"]`): works with existing `#[derive(serde::Deserialize, serde::Serialize)]` types (`from_json_slice`, `to_json_vec`, `from_tape`, `TapeDeserializer`) without building a `serde_json::Value` tree. `serde` is never pulled in unless you opt into this feature.

```rust
use stury::{SturyDecode, SturyEncode, SturyModel, from_json_slice, to_json_vec};

#[derive(Debug, PartialEq, SturyDecode, SturyEncode, SturyModel)]
struct User<'a> {
    id: u64,
    name: &'a str,
    #[stury(default)]
    active: bool,
}

let raw = br#"{"id":7,"name":"ada"}"#;
let user: User<'_> = from_json_slice(raw)?;
assert_eq!(user, User { id: 7, name: "ada", active: false });

let encoded = to_json_vec(&user);
assert_eq!(encoded, br#"{"id":7,"name":"ada","active":false}"#);
# Ok::<(), stury::model::ParseError>(())
```

## Schema validation (`SchemaDoc`)

Compile JSON Schema (Draft-04, Draft-06, Draft-07, Draft 2019-09, Draft 2020-12), SQL DDL, W3C XSD 1.0, XML DTD (`stury::ops::schema::{load_dtd_schema, parse_dtd, validate_xml_internal_dtd, extract_internal_dtd_subset}`), or `.sty` metadata into a read-only `SchemaDoc`:

```rust
use stury::{
    EmptyResolver, SchemaLoadOptions, ValidateOptions, ValidateScratch,
    load_json_schema, validate_json_bytes,
};

let schema_src = br#"{
    "$schema": "https://json-schema.org/draft/2020-12/schema",
    "type": "object",
    "required": ["id", "email"],
    "properties": {
        "id": { "type": "integer", "minimum": 1 },
        "email": { "type": "string", "format": "email" }
    }
}"#;

let doc = load_json_schema(schema_src, &SchemaLoadOptions::default(), &EmptyResolver)?;
let mut scratch = ValidateScratch::new();
let report = validate_json_bytes(
    &doc,
    br#"{"id": 42, "email": "ada@example.org"}"#,
    &ValidateOptions::default(),
    &mut scratch,
);
assert!(report.valid);
# Ok::<(), stury::Error>(())
```

External `$ref`, `xs:include`, and `xs:import` lookups are offline by default (`EmptyResolver`). Supply a `MapResolver` or custom `SchemaResolver` to map local URIs. See [Schema engine and conformance](schema-conformance.md) for inference, breaking-change analysis, migration planning, and codegen.

## Embedded `.dbsty/` database (`DbEngine`)

> **Experimental:** The `.dbsty/` wire format is not frozen prior to `1.0.0`. See [STABILITY.md](../STABILITY.md).

Open or create a single-writer ACID/MVCC `.dbsty/` directory database by passing an explicit `StoreVfs` (such as `OsStoreVfs` under `std`):

```rust
use std::path::PathBuf;
use std::sync::Arc;
use stury::host::OsStoreVfs;
use stury::model::columnar::{LogicalType, ScalarValue};
use stury::ops::query::QueryEngine;
use stury::ops::store::{ColumnSpec, DbEngine, DbOptions, attach_db_tables};

let dir = PathBuf::from("/tmp/example.dbsty");
std::fs::create_dir_all(&dir).expect("create db directory");
let vfs = Arc::new(OsStoreVfs::new(dir));
let db = DbEngine::open(vfs, DbOptions::read_write())?;

let mut wtx = db.begin_write()?;
wtx.create_table(
    "users",
    vec![
        ColumnSpec { name: "id".into(), logical_type: LogicalType::Int64, nullable: false },
        ColumnSpec { name: "name".into(), logical_type: LogicalType::Utf8, nullable: false },
    ],
    vec![0],
)?;
wtx.put("users", vec![ScalarValue::Int64(1), ScalarValue::Utf8("ada".into())])?;
wtx.commit()?;

// Query directly with SQL over MVCC snapshots
let engine = attach_db_tables(QueryEngine::new(), Arc::clone(&db))?;
let res = engine.query_sql_serial("SELECT id, name FROM users WHERE id = 1")?;
assert_eq!(res.rows().len(), 1);
db.close()?;
# Ok::<(), stury::Error>(())
```

See [Native storage formats](native.md) for `.sty` options, `.dbsty/` durability and compaction, secondary B+Tree indexes, and `.sidx` full-text search.

## See also

- [Task-oriented CLI guides](guides/README.md)
- [Architecture](architecture.md)
- [C API reference](capi.md)
- [Native storage formats](native.md)
- [Schema engine and conformance](schema-conformance.md)
- [Stury Query (`sq`) reference](sq/README.md)
