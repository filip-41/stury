# Native stury formats and languages

This document specifies stury's native formats and languages. It currently covers **`.bstury`**, stury's canonical lossless binary container format, and is structured to house future native text representations (`.stury`) and query languages alongside it.

---

## `.bstury` binary container format

`.bstury` is a self-contained, canonical binary container for one or more `stury` documents. It is designed for three goals simultaneously:

1. **Lossless cross-format fidelity:** Any document built from any of stury's 14 supported formats (JSON, JSONC, JSON5, YAML, TOML, XML, HTML, CSV/TSV/DSV, CBOR, MessagePack, Arrow, Parquet, XLSX/ODS, HCL, INI, Dotenv) round-trips through `.bstury` without dropping values, numbers, dates, raw byte strings, comments, tags, anchors/aliases, namespaces, quotes/styles, tabular column metadata, or spreadsheet workbook metadata and archives.
2. **Compact on disk:** Adaptive stream layouts choose between a compact prefix-encoded tree bytecode (with string/key dictionary deduplication and packed binary numbers) and a columnar tabular layout for uniform flat tables, with optional per-stream Zstandard compression (`--compress zstd`).
3. **Fast to read and query:** Loading reconstructs `tape.Document` directly with minimal allocations and optional zero-copy borrowing of string/byte/number slices from the container buffer. Multi-document containers carry an O(1) random-access directory so individual documents can be loaded without scanning preceding blocks.

`.bstury` is self-contained: all strings, keys, binary payloads, facts, and metadata live inside the container, so the original source file can change or be deleted after saving.

### Wire layout

Every integer on the wire is little-endian. Document blocks and stream payloads are 8-byte aligned so borrowed reads observe aligned slices.

```text
┌────────────────────────────────────────────────────────────────┐
│ File Header (24 bytes)                                         │
│   magic[8]           = "BSTURY\r\n"                            │
│   version (u16)      = 1                                       │
│   flags (u16)        = container flags (zstd, multi-doc, ...)  │
│   origin_format (u8) = original tape.Format_Id (or 0)          │
│   origin_framing(u8) = original framing (Single/Lines/Seq/...) │
│   reserved (u16)     = 0                                       │
│   doc_count (u32)    = number of documents (>= 1)              │
│   header_crc (u32)   = CRC-32C over header + directory         │
├────────────────────────────────────────────────────────────────┤
│ Document Directory (doc_count × 16 bytes, padded to 8 bytes)   │
│   entry[i] = { offset: u64, length: u64 }                      │
├────────────────────────────────────────────────────────────────┤
│ Document Block 0 .. doc_count - 1 (each 8-byte aligned)        │
│   Doc Header (flags, dups, node_count, fact_count,             │
│               arena_bytes, origin_format, stream_count, CRC)   │
│   Stream Table (kind, codec, raw_len, stored_len, offset)      │
│   Streams:                                                     │
│     • Tree mode:    Dict, Strings, Bytes, Nums, Tree,          │
│                     [Tabular_Meta]                             │
│     • Tabular mode: Tabular (columnar schemas + typed columns) │
│     • Shared:       [Facts], [Markup_Ns], [Sheet], [Source]    │
└────────────────────────────────────────────────────────────────┘
```

#### Adaptive tree vs. columnar tabular encoding

- **General tree mode** encodes the document's node tape as compact opcodes with inline small integers, a deduplicated key/string dictionary (`Dict`), contiguous string/byte/number pools (`Strings`, `Bytes`, `Nums`), and an optional `Tabular_Meta` stream when tabular hints exist on non-uniform trees.
- **Columnar tabular mode** activates automatically when a document is a uniform array of flat objects (such as inferred or plain CSV/TSV, Arrow, Parquet, or tabular spreadsheets). Columns are stored homogeneously (`All_Null`, `Bool`, `I64`, `U64`, `F64`, `Dict_Str`, `Plain_Str`, `Mixed`) with bitmap validity masks, avoiding per-row key repetition and enabling vectorized decoding back into the `tape.Document` node array.

#### Integrity and compression

- **CRC-32C (Castagnoli):** The file header + directory and each document block are protected by CRC-32C (hardware-accelerated on ARM64 and x86-64). Trusted local reads can opt into `skip_crc = true` through the Odin API.
- **Adaptive per-stream Zstandard (`--compress zstd`):** Each stream is compressed independently with stury's freestanding Zstandard codec and stored compressed only when it shrinks the stream. Already-compressed payloads (such as embedded XLSX/ODS ZIP archives) are automatically stored verbatim (`no_compress`) to avoid wasted CPU and size inflation.

### Lossless fidelity and provenance

`.bstury` preserves the full `tape.Document` data model:

- **Values and spellings:** Exact `i64`/`u64`/`f64` binary numbers as well as arbitrary-precision/raw decimal spellings (`NUM_STYLE_TEXT`), native `.Dates` (`date-local`, `time-local`, `datetime-local`, `datetime-offset`), native `.Bytes` (CBOR/MessagePack/Arrow/Parquet), and container/scalar styles (quotes, flow vs. block, heredocs).
- **Facts:** Every `tape.Fact_Kind` is preserved in document order — comments (leading, inline, footer), tags and numeric tags (YAML tags, CBOR tags, MessagePack `ext` types), anchors and aliases, XML/HTML attributes, namespaces, processing instructions, doctypes, directives, HCL template syntax, and spreadsheet formulas, links, styles, merges, hidden flags, tables, defined names, and auto-filters.
- **Format provenance:** Each container records its `origin_format_id` and `origin_framing`. Running `stury fmt file.bstury` without `--to` restores the original format (including RFC 7464 `0x1E` framing and multi-document YAML `---` separators), or falls back to JSON if the document was synthesized by a query.
- **Optional raw source:** Library callers can set `preserve_source = true` to embed the verbatim source bytes inside the `Source` stream alongside the decoded representation.

### Security and resource limits

Every `.bstury` load validates all offsets, alignments, stream bounds, varints, string spans, node counts, container nesting, and CRC-32C checksums before trusting decoded slices. Untrusted inputs are bounded by `bstury.Load_Limits` (mapped automatically from CLI `--max-memory`, `--max-nodes`, and `--max-depth` flags):

- `max_file_bytes`: caps total container size.
- `max_docs`: caps document count in the directory.
- `max_nodes` / `max_facts`: caps decoded tape nodes and facts across the container (preventing tiny all-null columnar streams from expanding unboundedly).
- `max_depth`: caps container nesting depth.
- `max_arena_bytes` / `max_decompressed_bytes`: caps reconstructed arena size and total Zstandard decompression output.

---

## CLI usage

`.bstury` is a first-class format across every `stury` verb. It is auto-detected from the `.bstury` file extension and from the `BSTURY\r\n` magic header on stdin (no `--from bstury` flag required).

```sh
# Pack any format losslessly into .bstury (optionally with internal per-stream zstd)
stury fmt data.json -o data.bstury
stury fmt data.json -o data.bstury --compress zstd
stury fmt --from csv --infer table.csv -o table.bstury --compress zstd
stury fmt --from ndjson events.ndjson -o events.bstury

# Restore the original format (or convert to any other format)
stury fmt data.bstury                      # restores origin format (JSON)
stury fmt data.bstury --to yaml            # convert directly to YAML

# Query with jq, SQL, JSONPath, XPath, or CSS — and write query results to .bstury
stury '.logs[] | select(.status >= 500) | .id' logs.bstury
stury --sql 'SELECT service, COUNT(*) AS n FROM _ GROUP BY service' table.bstury
stury --jsonpath '$.logs[*].id' logs.bstury
stury 'select(.ok)' events.bstury -o ok.bstury --compress zstd

# Pipe directly via stdin magic sniffing
cat logs.bstury | stury '.logs | length'

# Validate, schema-check, edit, diff, inspect, and infer schemas
stury check logs.bstury
stury check --schema events.schema.json events.bstury
stury edit -i '.version = 2' config.bstury
stury diff old.bstury new.bstury
stury inspect table.bstury
stury schema infer events.bstury
```

Like other binary formats, writing raw `.bstury` bytes directly to a TTY is refused with exit code `2`; redirect stdout or pass `-o file.bstury`. With `--to bstury`, `--compress zstd` activates internal per-stream Zstandard compression inside the container rather than wrapping the outer stream.

---

## Odin and C API

### Odin library (`stury:stury` / `stury:lib/core/bstury`)

`.bstury` works through both the universal `stury` spec operations (`stury.BSTURY` / `bstury.Spec.Bstury`) and the direct container APIs re-exported on `stury:stury`:

```odin
package main

import "stury:formats/json"
import "stury:stury"

main :: proc() {
	src := transmute([]u8)string(`{"user":"alice","scores":[10,20,30]}`)
	doc, err := stury.build(src, json.Spec.Json)
	if err != nil { return }
	defer stury.destroy(&doc)

	// Save with internal per-stream zstd compression.
	blob, serr := stury.save_bstury(&doc, {compression = .Zstd})
	if serr.kind != .None { return }
	defer delete(blob)

	// Zero-copy borrow load (keep `blob` alive while using `loaded`).
	loaded, lerr := stury.load_bstury(blob, {borrow = true})
	if lerr.kind != .None { return }
	defer stury.destroy_bstury(&loaded)

	// Or use universal operations with `stury.BSTURY`.
	_ = stury.validate(blob, stury.BSTURY)
}
```

For multi-document containers, use `stury.save_bstury_documents`, `stury.peek_bstury`, `stury.load_bstury_at(blob, index, ...)` for O(1) random access, or `stury.load_bstury_all`.

### C API (`libstury`)

`src/capi/stury.h` exposes `STURY_FORMAT_BSTURY` (`27`). All standard C API entry points — `stury_format_by_name("bstury", 6)`, `stury_format_of_path("snap.bstury", 11)`, `stury_format_detect`, `stury_validate`, `stury_build`, `stury_write`, `stury_overlay_commit`, `stury_diff`, `stury_inspect`, `stury_schema_check`, and `stury_query_eval` — support `STURY_FORMAT_BSTURY` directly.

---

## Benchmarks

Reproducible benchmarks for `.bstury` live in:

- **Odin A/B probe (`bench/probes/bstury/main.odin`):** Measures save/load (owned, borrow, borrow+nocrc, zstd), container validation, O(1) multi-document random access, `records_scan`, and end-to-end jq queries comparing `.bstury` against JSON and inferred CSV with exact parity checksums. Run via `make bench-ab PROBE=bstury`.
- **Cross-tool CLI peer suite (`bench/peer/run.py --suite bstury`):** Measures `.bstury` compactness and end-to-end CLI query speed (jq and SQL) against source JSON, CSV, and YAML across `stury`, `jq`, `jaq`, `duckdb`, and `yq` with automated output parity checks.

---

## See also

- [CLI reference](cli.md)
- [Library guide](guide.md)
- [C API](capi.md)
- [Architecture](architecture.md)
- [Benchmarks README](../bench/README.md)
