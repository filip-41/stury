# Conformance, SQL Dialect Contract, and Known Limits

This page documents `stury`'s per-format support tiers, exact SQL dialect and execution contract, upstream conformance suite coverage, and first-class interoperability paths with specialist engines (`DuckDB`, `Polars`, `Saxon`, `Pandoc`).

---

## Per-format support tiers

| Tier | Formats | Scope & caveats |
| --- | --- | --- |
| **Full** | `json`, `jsonc`, `json5`, `ndjson`, `json-seq`, `yaml`, `toml`, `csv`, `tsv`, `cbor`, `msgpack`, `ini`, `dotenv`, `properties`, `lua`, `hcl`, `logfmt` | Streaming validation/parsing, query across all languages, lossless CST edit & 3-way merge (text/config formats, including multi-document YAML streams). `clf` is read-only (use `--from clf --to json`/`parquet`). |
| **Common** | `parquet`, `arrow`, `xml`, `html`, `markdown`, `protobuf`, `textproto`, `xlsx`, `ods` | Covers standard real-world workloads; specific format boundaries listed below. |
| **Partial** | `orc`, `avro`, `sqlite` | `orc`: reads/writes primitives, structs, lists; `MAP`/`UNION` writers omitted. `avro`: OCF 1.11.1 (`null`, `deflate`, `snappy`, `zstandard`); recursive records, aliases, and `duration` logical type omitted. `sqlite`: pure-Rust read-only B-tree reader (no virtual tables, virtual generated columns read `NULL`, WAL not replayed) plus single-table `--to sqlite` writer. |
| **Experimental** | `sty`, `.dbsty/` | Native columnar container and embedded ACID/MVCC store. Exempt from the `1.0` wire-format stability freeze; treat as local cache/scratch storage rather than a long-term system of record. |

### Specific format boundaries

- **Parquet (`fmt-parquet`):** Supports `PLAIN`, `RLE_DICTIONARY`/`PLAIN_DICTIONARY`, `RLE`, `DELTA_BINARY_PACKED`, `DELTA_LENGTH_BYTE_ARRAY`, `DELTA_BYTE_ARRAY`, `BYTE_STREAM_SPLIT`, `INT96` timestamps (decoded as UTC nanoseconds), `DataPageV2`, Page Index, Split Block Bloom Filters, and `UNCOMPRESSED`, `SNAPPY`, `LZ4_RAW`, `LZ4` (legacy Hadoop framing), `LZO` (Hadoop framing), `GZIP`, and `ZSTD`. `BROTLI`, encrypted Parquet, and standard Parquet `VARIANT` logical type annotations are not yet supported.
- **XML (`fmt-xml`):** Targets XML 1.0 with namespaces, XPath 1.0, W3C XSD 1.0, internal/external DTD validation (`--dtd`), sandboxed XInclude (`--xinclude`), and lossless CST editing. Harmless non-expanding `<!DOCTYPE ...>` declarations (simple, `PUBLIC`/`SYSTEM` without network fetches, and `<!ELEMENT>`/`<!ATTLIST>`/`<!NOTATION>` subsets) are accepted and preserved; `<!ENTITY>` declarations and parameter-entity references are rejected during normal parsing with an explicit XXE/entity-expansion security error. XSLT, XQuery, XSD 1.1, and RELAX NG are out of scope (use Saxon or XMLStarlet).
- **Spreadsheets (`fmt-sheet`):** Cell-level lossless patch writeback for `.xlsx`/`.xlsm`/`.ods` (preserving untouched formulas and styles and stripping stale `calcChain.xml`). Formula evaluation covers ~30 core functions; encrypted/OLE2 `.xls` workbooks are rejected.
- **CSV / TSV (`fmt-csv`):** Single-byte delimiter, quote, and comment characters; `stury inspect` sniffs headers/types in O(1) without scanning the file body for row counts.

---

## SQL dialect & execution contract

`stury --sql` follows a **PostgreSQL-leaning strict SQL** dialect rather than DuckDB's looser coercions:

| Behavior | `stury --sql` rule |
| --- | --- |
| Integer division (`5 / 2`) | Truncates toward zero (`Int64 / Int64 -> Int64`, `-5 / 2 = -2`; overflow on `i64::MIN / -1`). Cast one operand to `DOUBLE` for float division. |
| Division / modulo by zero | `Int / 0` and `Decimal / 0` raise a runtime division-by-zero error; `Float64 / 0.0` follows IEEE 754 (`+inf`/`-inf`/`NaN`). |
| `ORDER BY ... DESC` nulls | SQL/PostgreSQL default: `ASC` places `NULLS LAST`, `DESC` places `NULLS FIRST`. Use explicit `NULLS FIRST` / `NULLS LAST` to override. |
| `CAST` rounding | `Float64 -> Int` truncates toward zero (range-checked); `Decimal -> Int` and `Utf8 -> Decimal` round half away from zero. `CAST('3.7' AS BIGINT)` is rejected. |
| String vs. number (`1 = '1'`) | Rejected at compile time by default (strict type checking; cast explicitly). |
| Temporal niladics | `CURRENT_DATE`, `CURRENT_TIMESTAMP`, `CURRENT_TIME`, and `NOW()` resolve once per statement from the injected `Clock::wall_ns()` (UTC). |
| Ordered-set & table modifiers | Supports `WITHIN GROUP (ORDER BY ...)` (`percentile_cont`, `percentile_disc`, `string_agg`, `array_agg`, `list`) and both prefix (`PIVOT tbl ON ...`) and postfix (`tbl PIVOT (... FOR col IN (...))`) `PIVOT`/`UNPIVOT`. |

### Pipelined DAG vs. materializing execution

- **Pipelined & spillable (`PipelineGraph`):** Scans, `FILTER`, `PROJECT`, `SORT`, `TOPK`, `LIMIT`, `WINDOW`, `UNNEST`, `UNION` / `UNION ALL`, `INTERSECT` / `EXCEPT`, `DISTINCT`, `DISTINCT ON`, static `PIVOT ... ON col IN (...)`, `UNPIVOT`, `HashAggregate` (including single-column, multi-column, and mixed `DISTINCT` aggregates), `HashJoin` (equi-joins, semi/anti/mark joins, and keyless `CROSS JOIN`), and `DelimJoin` decorrelated subqueries.
- **Blocking / iterative operators:** `ASOF` joins and keyless range/band joins (sort-merge), `WITH RECURSIVE` CTEs (fixpoint iteration), dynamic `PIVOT` (runtime schema discovery), `SUMMARIZE`, and impure `~jq`/`~sq` embeds.
- **`--max-memory` semantics:** Sets the operator reservation budget (`BudgetPool`) that triggers disk spilling via `TempSpillIo` for hash joins, hash aggregations, sorts, and spools. It bounds operator allocations rather than enforcing a hard OS RSS ceiling.

---

## Upstream conformance suites

| Domain | Suite | Tracking |
| --- | --- | --- |
| JSON | JSONTestSuite (`n_*`, `y_*`, `i_*`) | `tests/fixtures/JSONTestSuite/` |
| JSON5 | `json5-tests` | `tests/fixtures/json5-tests/` |
| YAML 1.2 | `yaml-test-suite` (`308/308` valid, `94/94` invalid) | `tests/fixtures/yaml-test-suite/` |
| TOML 1.0 & 1.1 | `toml-test` | `tests/fixtures/toml-test/` |
| JSON Schema | JSON-Schema-Test-Suite (Draft-04..2020-12: `4,941/4,941` required) | `tests/fixtures/JSON-Schema-Test-Suite/` |
| HTML5 | WPT `tree-construction` (`1,973` cases) + `html5lib-tests` `tokenizer` (`6,824` cases) | `tests/fixtures/wpt/`, `tests/fixtures/html5lib/` |
| Markdown | CommonMark 0.31.2 + GFM conformance vectors | `tests/it/markdown_conformance.rs` |
| CSV | RFC 4180 + `csv-spectrum` golden suite | `tests/it/csv_conformance.rs` |
| CBOR | RFC 8949 Appendix A test vectors | `tests/fixtures/cbor/` |
| `jq` | `jq 1.8.2` upstream suite + explicit divergence ledger | `tests/fixtures/jq/` |
| XML | W3C XML Conformance Test Suite (nightly fetch + local harness) | `tests/fixtures/xml-conformance/` |

---

## Interoperability with DuckDB and Polars

`stury` is designed to be a fast offline on-ramp alongside analytical engines rather than a replacement for multi-GB lakehouse OLAP or remote object storage:

```sh
# Clean, validate, and convert messy NDJSON/YAML/Excel into Parquet for DuckDB
stury fmt --quarantine bad.ndjson --to parquet events.ndjson -o events.parquet
duckdb -c "SELECT * FROM 'events.parquet' LIMIT 10"

# Stream Arrow IPC directly over stdout into DuckDB or Python/Polars (zero JSON overhead)
stury --sql 'SELECT id, region, amount FROM _ WHERE amount > 0' --to arrow:stream orders.csv \
  | python3 -c "import sys, polars as pl; df = pl.read_ipc_stream(sys.stdin.buffer); print(df.describe())"
```

In Python, `stury` implements the Arrow PyCapsule Interface (`__arrow_c_stream__`), so Polars, DuckDB, and PyArrow consume `stury` tables with zero copy and no `pyarrow` dependency.
