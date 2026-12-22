# Native stury formats and languages

This document specifies stury's native formats and languages. It covers **`.bstury`**, stury's canonical lossless binary container format, **`.stdb/` (`stury db`)**, stury's directory-backed indexed multi-format filestore, and **`sq` (Stury Query)**, stury's query language over every supported format.

---

## `.bstury` binary container format

`.bstury` is a self-contained, canonical binary container for one or more `stury` documents. It is designed for three goals simultaneously:

1. **Lossless cross-format fidelity:** Any document built from any of stury's 16 source format families (JSON, JSONC, JSON5, YAML, TOML, XML, HTML, CSV/TSV/DSV, CBOR, MessagePack, Arrow, Parquet, XLSX/ODS, HCL, INI, Dotenv, Properties, Lua — 29 format variants) round-trips through `.bstury` without dropping values, numbers, dates, raw byte strings, comments, tags, anchors/aliases, namespaces, quotes/styles, tabular column metadata, or spreadsheet workbook metadata and archives.
2. **Compact on disk:** Adaptive stream layouts choose between a compact prefix-encoded tree bytecode (with string/key dictionary deduplication and packed binary numbers) and a columnar tabular layout for uniform flat tables, with optional per-stream Zstandard compression (`--compress zstd`).
3. **Fast to read and query:** Loading reconstructs `tape.Document` directly with minimal allocations and optional zero-copy borrowing of string/byte/number slices from the container buffer. Multi-document containers carry an O(1) random-access directory so individual documents can be loaded without scanning preceding blocks.

`.bstury` is self-contained: all strings, keys, binary payloads, facts, and metadata live inside the container, so the original source file can change or be deleted after saving.

### Wire layout

Every integer on the wire is little-endian. Document blocks and stream payloads are 8-byte aligned so borrowed reads observe aligned slices.

```text
┌────────────────────────────────────────────────────────────────┐
│ File Header (64 bytes)                                         │
│   magic[8]           = "BSTURY\r\n"                            │
│   version (u16)      = 2                                       │
│   flags (u16)        = bit 0: FILE_FLAG_BODY_ZSTD              │
│   doc_count (u32)    = number of documents (>= 1)              │
│   file_size (u64)    = total container size in bytes           │
│   origin_format (u16)= original tape.Format_Id (or 0)          │
│   origin_framing (u8)= original framing (Single/Lines/Seq/...) │
│   codec (u8)         = 0 (None) or 1 (Zstd used by any stream) │
│   header_crc (u32)   = IEEE CRC-32 over file[:64] with [28:32] │
│                        zeroed                                  │
│   reserved[32..64)   = 0                                       │
├────────────────────────────────────────────────────────────────┤
│ Document Directory (doc_count × 16 bytes, padded to 8 bytes)   │
│   entry[i] = { offset: u64, length: u64 }                      │
├────────────────────────────────────────────────────────────────┤
│ Document Block 0 .. doc_count - 1 (each 8-byte aligned)        │
│   Doc Header (64 bytes):                                       │
│     crc (u32), doc_flags (u32), node_count (u32),              │
│     fact_count (u32), count_overflow (u32),                    │
│     origin_format (u16), doc_dups (u8), stream_count (u8),     │
│     arena_bytes (u64), reserved (u8), framing (u8),            │
│     reserved[34..64) = 0                                       │
│   Stream Table (stream_count × 24 bytes, padded to 8 bytes):   │
│     kind (u8), codec (u8), reserved (u16 + u32 = 0),           │
│     raw_len (u64), stored_len (u64)                            │
│   Streams (sequential 8-byte-aligned payloads, no offset field):│
│     • Tree mode:    Dict, Strings, Bytes, Nums, Tree,          │
│                     [Tabular_Meta]                             │
│     • Tabular mode: Tabular (columnar schemas + typed columns) │
│     • Shared:       [Facts], [Markup_Ns], [Sheet], [Origin]    │
└────────────────────────────────────────────────────────────────┘
```

#### Adaptive tree vs. columnar tabular encoding

- **General tree mode** encodes the document's node tape as compact opcodes with inline small integers, a deduplicated key/string dictionary (`Dict`), contiguous string/byte/number pools (`Strings`, `Bytes`, `Nums`), and an optional `Tabular_Meta` stream when tabular hints exist on non-uniform trees.
- **Columnar tabular mode** activates automatically when a document is a uniform array of flat objects (such as inferred or plain CSV/TSV, Arrow, Parquet, or tabular spreadsheets). Columns are stored homogeneously (`All_Null`, `Bool`, `I32`, `I64`, `U64`, `F32`, `F64`, `Dict_Str`, `Str`, `Bytes`, `Mixed`) with bitmap validity masks, avoiding per-row key repetition and enabling vectorized decoding back into the `tape.Document` node array.

#### Integrity and compression

- **CRC-32 (IEEE):** The 64-byte file header (`header_crc` over `file[:64]` with `file[28:32]` zeroed, excluding the directory) and each document block (`crc` over `blk[4:]`) are protected by IEEE CRC-32 via `core:hash.crc32` (hardware-accelerated on ARM64 and x86-64). Trusted local reads can opt into `skip_crc = true` through the Odin API.
- **Body / per-stream Zstandard (`--compress zstd`):** When `FILE_FLAG_BODY_ZSTD` (bit 0 of `file[10:12]`, requiring `codec == 1`) is set, the container body at `file[64:]` is `[raw_body_len:u64][zstd_frame]` covering the directory and all document blocks. Otherwise, each stream is compressed independently with stury's freestanding Zstandard codec and stored compressed only when it shrinks the stream. Already-compressed payloads (such as embedded XLSX/ODS ZIP archives) are automatically stored verbatim (`no_compress`) to avoid wasted CPU and size inflation.

### Lossless fidelity and provenance

`.bstury` preserves the full `tape.Document` data model:

- **Values and spellings:** Exact `i64`/`u64`/`f64` binary numbers as well as arbitrary-precision/raw decimal spellings (`NUM_TEXT` when `exact_numbers = true`, or automatically for wide decimals and binary-format numbers with `BINARY_NUM_TEXT`), native `.Dates` (`date-local`, `time-local`, `datetime-local`, `datetime-offset`), native `.Bytes` (CBOR/MessagePack/Arrow/Parquet), and container/scalar styles (when `preserve_styles = true`).
- **Facts and HTML metadata:** Every `tape.Fact_Kind` is preserved in document order — comments (leading, inline, footer), tags and numeric tags (YAML tags, CBOR tags, MessagePack `ext` types), anchors and aliases, XML/HTML attributes (including format-specific `Fact.marks` bits 4–7 via `tape.FACT_MARKS_FORMAT`), namespaces, processing instructions, doctypes, directives, HCL template syntax, and spreadsheet formulas, links, styles, merges, hidden flags, tables, defined names, and auto-filters. HTML document flags persist as `DOC_FLAG_HTML_EXT | DOC_FLAG_HTML_INFER | DOC_FLAG_HTML_SCRIPTING` in `doc_flags`. `Save_Options{}` defaults to compact output unless `preserve_styles`, `preserve_archive`, or `exact_numbers` are enabled.
- **Format provenance:** Each container records its `origin_format_id` and `origin_framing`. Running `stury fmt file.bstury` without `--to` restores the original format (including RFC 7464 `0x1E` framing and multi-document YAML `---` separators), or falls back to JSON if the document was synthesized by a query. Raw source bytes are not embedded (semantic + fact round-trip only).

### Security and resource limits

Every `.bstury` load validates all offsets, alignments, stream bounds, varints, string spans, node counts, container nesting, and CRC-32 checksums before trusting decoded slices. Untrusted inputs are bounded by `bstury.Load_Limits` (mapped automatically from CLI `--max-memory`, `--max-nodes`, and `--max-depth` flags):

- `max_file_bytes`: caps total container size.
- `max_docs`: caps document count in the directory.
- `max_nodes` / `max_facts`: caps decoded tape nodes and facts across the container (preventing tiny all-null columnar streams from expanding unboundedly).
- `max_depth`: caps container nesting depth.
- `max_arena_bytes` / `max_decompressed_bytes`: caps reconstructed arena size and total decoded stream payload bytes (both uncompressed and Zstandard-compressed streams).
- `max_cols` / `max_dict_entries`: caps columnar table column count and dictionary entry count.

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

### Odin library (`stury:stury` / `stury:formats/bstury`)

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

## `.stdb/` (`stury db`) directory-backed indexed filestore

A `stury db` store is a self-contained directory (conventionally `*.stdb/`) holding immutable `.bstury` document blobs, optional compressed raw text sidecars, persistent equality hash and UTF-8 trigram index segments, a CRC-protected binary manifest, and an advisory lock file. All binary formats are little-endian and freestanding (`wasm32`-clean via the injected `tape.Store_IO` interface; OS durability is provided by `host.OS_Store_IO`).

### Directory layout and atomic commit protocol

```text
my.stdb/
├── LOCK                               # Advisory OS lock (flock / LockFileEx), never unlinked
├── manifest.stdb                      # Atomic CRC-32 binary catalog & generation snapshot
├── blobs/
│   ├── <file_id>.<gen>.bstury         # Immutable .bstury container (Single_Doc / Tabular_Rows / Framed_Docs)
│   └── <file_id>.<gen>.raw.zst        # Optional Zstd-compressed original text sidecar
└── indexes/
    └── <idx_id>.<seg_gen>.idx         # Immutable hash (STDBHIDX) or trigram (STDBTRIG) segment
```

- **Concurrency & locking (`LOCK`):** Created once during `store_init` and never unlinked (`remove("LOCK")` is refused case-insensitively with `.Permission`). Readers acquire a shared lock (`flock(LOCK_SH)` on Unix; `LockFileEx(0)` on Windows — opening read-only first so read-only store directories remain queryable). Writers acquire an exclusive lock (`LOCK_EX` / `LOCKFILE_EXCLUSIVE_LOCK`) before creating blobs/segments or swapping `manifest.stdb`.
- **Atomic commit protocol:** Every mutating operation (`put`, `edit`, `rm`, `mv`, `sync`, `export`, `index add|rm`, `compact`) writes all new immutable blobs (`blobs/<file_id>.<gen>.bstury`, optional `.raw.zst`), index segments (`indexes/<idx_id>.<seg_gen>.idx`), and finally `manifest.stdb` via `write_atomic`: write to a unique `.stdb-<rand>.tmp` sibling, `fsync` file, atomic rename (`rename` on POSIX; `MoveFileExW(MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)` on Windows), and `fsync` parent directory (POSIX-only).
- **Crash recovery & `compact` garbage collection:** Because `manifest.stdb` is swapped last and existing blobs/segments are never overwritten in place, any crash before the manifest rename leaves the prior manifest generation 100% consistent. Unreferenced blobs, superseded index segments, and stale `*.tmp` files (in the store root, `blobs/`, and `indexes/`) are reclaimed by `stury db compact` (which also coalesces every index's base + delta segments into a single clean base segment).
- **Raw text sidecars (`.raw.zst`) and `origin_compression`:** Under the default `Auto` policy (`raw_cap_bytes = 16 MiB` = `16,777,216` bytes), text files up to `raw_cap_bytes` store a Zstd-compressed `.raw.zst` sidecar (`has_raw = true`) so `db get` returns exact original bytes and `db edit` applies surgical span edits preserving comments and formatting. Binary formats (CBOR, MessagePack, Arrow, Parquet, XLSX/ODS, `.bstury`) and text files above `raw_cap_bytes` omit `.raw.zst` (spreadsheets preserve their embedded ZIP archive inside `.bstury` instead). Compressed inputs (`.gz`, `.zst`, `.lz4`, `.bz2`, `.xz`, `.zlib`) decompress on ingest and record `origin_compression`; `db export` re-compresses `.gz`, `.zst`, and `.lz4` entries and pre-flight rejects read-only codecs (`.bz2`, `.xz`, `.zlib`) before writing any file.

### Manifest wire format (`manifest.stdb`, `STDBMAN\x00` v1)

Minimum valid size is 56 bytes (52-byte header + 4-byte trailer). Every string is encoded as `[len:u32le][utf8_bytes]`.

```text
┌────────────────────────────────────────────────────────────────┐
│ Header (52 bytes)                                              │
│   magic[8]           = "STDBMAN\x00"                           │
│   version (u16)      = 1                                       │
│   reserved (u16)     = 0                                       │
│   manifest_gen (u64) = monotonic commit counter                │
│   next_file_id (u32) = strictly > max(entry.file_id)           │
│   next_idx_id (u32)  = strictly > max(index.idx_id)            │
│   next_seg_gen (u64) = strictly > max(base_seg_gen, delta.seg) │
│   raw_cap_bytes (u64)= auto raw sidecar cap (default 16 MiB)   │
│   file_count (u32)   = number of file entries (cap 4,194,304)  │
│   index_count (u32)  = number of index entries (cap 65,536)    │
├────────────────────────────────────────────────────────────────┤
│ File Entries (file_count × variable length)                    │
│   file_id (u32), generation (u64), synced_gen (u64),           │
│   exported_gen (u64), path (str), alias (str),                 │
│   origin_format (u16), origin_framing (u8),                    │
│   origin_compression (u8),                                     │
│   record_mode (u8: 0=Single_Doc, 1=Tabular_Rows, 2=Framed_Docs)│
│   has_raw (u8: 0|1), root_kind (u8: tape.Kind), reserved (u8=0)│
│   row_count (u64), byte_size (u64), bstury_size (u64),         │
│   tag_count (u32, cap 4,096) + tags[] (str),                   │
│   source_path (str), source_mtime (i64), source_size (u64),    │
│   source_hash (u64),                                           │
│   col_count (u32, cap 262,144) + columns[] (str)               │
├────────────────────────────────────────────────────────────────┤
│ Index Entries (index_count × variable length)                  │
│   idx_id (u32), kind (u8: 0=Hash, 1=Trigram), unique (u8: 0|1),│
│   key_mode (u8), reserved (u8=0),                              │
│   file_id (u32: non-zero for Hash; 0 for store-wide Trigram),  │
│   name (str), path_expr (str), seed (u64), base_seg_gen (u64), │
│   delta_count (u32, cap 65,536) + delta_segs[]:                │
│     { seg_gen (u64), file_id (u32), file_gen (u64),            │
│       tombstone (u8: 0|1) }   (21 bytes each)                  │
├────────────────────────────────────────────────────────────────┤
│ Trailer (4 bytes)                                              │
│   crc32 (u32)        = IEEE CRC-32 over buf[0 .. len-4)        │
└────────────────────────────────────────────────────────────────┘
```

**Manifest validation invariants:**
- Enforced on both encode and decode: version `1`, valid UTF-8 on every string (`path`, `alias`, `tags`, `source_path`, `columns`, `name`, `path_expr`), enum bounds and count caps, non-zero `file_id`/`idx_id`, non-empty index `name`, strict store paths (max 4,096 bytes: relative POSIX `/`-separated, no leading/trailing `/`, no `//`, no `.` or `..` segments, no `\`, no NUL or control characters, no Windows drive prefixes (`C:`), no Windows reserved device names (`CON`, `PRN`, `AUX`, `NUL`, `COM0`–`COM9`, `LPT0`–`LPT9`), no trailing space or dot on any segment, and no `< > " | ? * :`), and valid aliases (non-control UTF-8 without `/` or `\`, max 4,096 bytes).
- Additionally enforced on decode: exact magic, zero reserved fields, matching IEEE CRC-32, zero trailing bytes, strict uniqueness of `file_id`, `path`, non-empty `alias`, `idx_id`, and index `name`, monotonicity (`next_file_id > max(file_id)`, `next_idx_id > max(idx_id)`, `next_seg_gen > max(seg_gen)`, all `!= 0`), and index target rules (`.Hash` requires `file_id != 0`; `.Trigram` requires `file_id == 0`).

### Equality hash index segment format (`STDBHIDX` v1)

Stored at `indexes/<idx_id>.<seg_gen>.idx` to accelerate SQL and `sq` equi-joins with batched O(1) lookups without loading the entire build-side file.

```text
┌────────────────────────────────────────────────────────────────┐
│ Header (40 bytes)                                              │
│   magic[8]           = "STDBHIDX"                              │
│   version (u16)      = 1                                       │
│   flags (u16)        = bit 0: STORE_HASH_FLAG_HAS_TEMPORAL     │
│   seed (u64)         = non-zero 64-bit hash seed               │
│   key_mode (u8)      = query.Key_Mode bitmask                  │
│                        (canonical: Temporal|Distinct_Absent|   │
│                         Nan_Equal)                             │
│   unique (u8)        = 0 | 1                                   │
│   reserved (u16)     = 0                                       │
│   bucket_count (u32) = 0 when empty, else power of 2 >= entries│
│                        (<= 50% load factor, cap 2^26)          │
│   entry_count (u32)  = distinct keys (cap 2^25)                │
│   posting_count (u32)= total (file_id, record_ref) (cap 2^26)  │
│   key_arena_bytes(u32)= byte size of canonical keys (cap 512M) │
├────────────────────────────────────────────────────────────────┤
│ Bucket Table  (bucket_count × 4 bytes, linear probing)         │
│   slot = 0 (empty) | entry_idx + 1                             │
├────────────────────────────────────────────────────────────────┤
│ Entry Table   (entry_count × 24 bytes)                         │
│   { hash (u64), key_off (u32), key_len (u32),                  │
│     post_off (u32), post_len (u32) }                           │
├────────────────────────────────────────────────────────────────┤
│ Posting Table (posting_count × 8 bytes, sorted ascending)      │
│   { file_id (u32), record_ref (u32) }                          │
├────────────────────────────────────────────────────────────────┤
│ Key Arena     (key_arena_bytes bytes of canonical scalar keys) │
├────────────────────────────────────────────────────────────────┤
│ Trailer       (4 bytes): IEEE CRC-32 over all preceding bytes  │
└────────────────────────────────────────────────────────────────┘
```

#### Canonical scalar key encoding (`Store_Key_Tag`)

Keys are stored verbatim in canonical typed form alongside their 64-bit hash so every probe verifies exact equality under the querying dialect's `Key_Mode` and resolves hash collisions cleanly:

| Tag | Name | Payload |
| --- | --- | --- |
| `0` | `Absent` | *(none)* |
| `1` | `Null` | *(none)* |
| `2` | `False` | *(none)* |
| `3` | `True` | *(none)* |
| `4` | `Int64` | `i64le` (all exact integers fitting in `i64`, including integral floats) |
| `5` | `NaN` | *(none)* |
| `6` | `BigInt` | `neg (u8: 0\|1)` + canonical base-10 ASCII digits |
| `7` | `F64` | `u64le` IEEE-754 bits (non-`NaN`, `-0.0` normalized to `Int64(0)`, excludes all finite integral floats — large finite integral floats are encoded as `BigInt`) |
| `8` | `Str_Plain` | UTF-8 bytes |
| `9` | `Str_Temporal` | `Date_Kind (u8)` + `sec (i64le)` + `nsec (u32le)` |
| `10` | `Str_Temp_Raw` | `Date_Kind (u8)` + raw UTF-8 bytes (unparseable temporal fallback) |
| `11` | `Bytes` | raw byte slice |

#### Layered base + delta maintenance

Each index tracks one `base_seg_gen` plus up to **16** chronological `delta_segs`. Updating or deleting an indexed file appends a tombstone (`tombstone = true`) masking prior `(file_id, file_gen)` postings and (on update) a new delta segment for the updated file generation. Probes merge results across base + live deltas while filtering against active `(file_id, file_gen)` pairs. Whenever `len(delta_segs) > 16` (or on `db compact`), the base segment and all live deltas merge into a single fresh base segment.

### Trigram fuzzy search index segment format (`STDBTRIG` v1)

Every store maintains a built-in store-wide index (`name = "_trigram"`, `kind = Trigram`, `file_id = 0`) storing inverted UTF-8 rune trigrams across every key and string value in the store.

```text
┌────────────────────────────────────────────────────────────────┐
│ Header (24 bytes)                                              │
│   magic[8]           = "STDBTRIG"                              │
│   version (u16)      = 1                                       │
│   reserved (u16)     = 0                                       │
│   entry_count (u32)  = distinct trigrams (cap 2^24)            │
│   total_postings(u32)= total postings across entries (cap 2^26)│
│   postings_bytes(u32)= byte length of postings stream (cap512M)│
├────────────────────────────────────────────────────────────────┤
│ Sorted Trigram Table (entry_count × 16 bytes, ascending gram)  │
│   gram (u64)         = (r0 << 42) | (r1 << 21) | r2  (bit63=0) │
│   post_byte_off (u32)= byte offset into postings stream        │
│   post_count (u32)   = postings for this trigram (>= 1)        │
├────────────────────────────────────────────────────────────────┤
│ Delta + ULEB128 Postings Stream (postings_bytes bytes)         │
│   For each trigram, post_count strictly ascending entries:     │
│     delta_file_id    (canonical ULEB128 u32, <= 5 bytes)       │
│     delta_record_ref (canonical ULEB128 u32; relative if df==0)│
│     flags (u8)       = bit 0: Key, bit 1: Value (non-zero)     │
├────────────────────────────────────────────────────────────────┤
│ Trailer (4 bytes): IEEE CRC-32 over all preceding bytes        │
└────────────────────────────────────────────────────────────────┘
```

- **Trigram extraction:** Each string is folded via `unicode.to_lower`, capped to a **512-byte** UTF-8 rune-aligned prefix, and decomposed into 63-bit packed Unicode scalar triples (`r <= 0x10FFFF`, surrogates rejected). Duplicate trigrams within the same `(file_id, record_ref)` merge into one posting by OR-ing `flags`.
- **Candidate selection & short-query fallback:** Queries with `>= 3` runes (and no separator-delimited token shorter than 3 runes) probe the layered trigram index first and cap candidate records at `top_k = max(limit * 8, 256)` (with `limit` defaulting to 20, clamped to `10,000`) before opening any `.bstury` blobs. Queries with `< 3` runes, multi-token queries containing a `< 3`-rune token, or `<= 6`-rune queries returning zero trigram hits use a bounded direct scan (default cap `100,000` records, bounded by `budget.steps`/`budget.memory`); longer absent queries (`> 6` runes) open zero blobs. Hits sort deterministically by `(score DESC, path ASC, record_ref ASC, field_path ASC, matched_kind ASC)`.

---

## `sq` (Stury Query)

> For the full language guide, tutorials, jq/SQL cheat-sheet, complete builtins reference, and settled design rationale, see the [**`sq` documentation suite**](sq/README.md).

`sq` is stury's expression-oriented query language for every supported format. A program consists of ordered declarations followed by one body: an expression, a top-level `update { ... }` block, or a top-level `check { ... }` block. The value of the final expression is the query output. Sequences stream as multiple outputs, and a top-level `absent` emits nothing.

`sq` is statically checked before evaluation: there are no closures, no recursion, and no dynamic runtime `eval` (`def` helpers are strictly ordered, non-recursive, and may be overloaded across value and `seq` first parameters). Every expression has a static category, **Value** or **Sequence**. A sequence may flow through `for`/`group` sources, `yield`, prefix calls (passing whole to `seq` parameters or auto-mapping over a single value parameter), `let`, a sole array slot `[seq]`, array spread `...seq`, and sequence-consuming builtins; using a sequence in a single-value position (scalar argument, operator operand, object field value, `if`/`match` branch, `with` base, `limit`/`offset`) is a compile-time error. `sq` lowers into stury's shared query planner and engine routes.

### Lexical structure

- Whitespace separates tokens; `#` starts a line comment.
- Identifiers are ASCII `[A-Za-z_][A-Za-z0-9_]*`. Clause, ordering, and verb keywords (`order`, `limit`, `offset`, `set`, `drop`, `rename`, `insert`, `append`, `prepend`, `move`, `merge`, `assert`, `warn`, `before`, `after`, `by`, `into`, `on`, `asc`, `desc`, `nulls`, `first`, `last`) are contextual so they remain usable as field names (`.order`, `{ drop: true }`) and ordinary variables outside clause-head positions. After `.` and in object-key or shape-field positions, any identifier or keyword is accepted.
- `"..."` strings use JSON escapes (`\"`, `\\`, `\/`, `\b`, `\f`, `\n`, `\r`, `\t`, `\uXXXX`). `'...'` strings are raw verbatim bytes with no backslash escapes; `''` produces a literal `'`.
- Interpolated `f"..."` and `f'...'` strings contain `{expr}` slots; `{{` and `}}` escape literal braces. Interpolated expressions must produce scalar values (`absent`, arrays, and objects error unless converted or coalesced with `??`).
- Numbers are unsigned JSON numbers with unary `-` for signs; integer literals stay exact and fractional or exponent literals are IEEE `f64`.
- Static pattern literals: `~r/pattern/flags` (Oniguruma regex; flags `i`, `m`, `s`, `x`; matches anywhere unless anchored), `~g/pattern/` (glob over the whole string), and `~p{ ... }` (structural pattern). Patterns compile once with the program.
- Statements (top-level declarations, the clauses of `{ ... }` blocks, and unwrapped `check`/`edit` statements) end at `;` or a newline. Continuation tokens (`+`, `-`, `*`, `/`, `%`, `??`, `with`, comparisons, `in`, `not`, `and`, `or`, `.`, `?.`, `.@`, `.&`) continue the current expression across newlines, while a `[`, `(`, or `{` at the start of a new line begins a new statement. `;` separates statements written on one line and is optional between statements on separate lines; a `shape` declaration also ends at its closing `}`. Trailing commas are allowed in lists and blocks.
- Accessors are adjacent to the dot: `.field`, `?.field`, `.@fact`, `.&attr`, `.&"attr"`. `a. field` is a syntax error.

### Host bindings and declarations

`input`, `inputs`, `args`, and `sources` are prebound host identifiers and cannot be shadowed.

| Binding | Value |
| --- | --- |
| `input` | Primary input document. On framed inputs (NDJSON, CSV/TSV/DSV, Parquet, Arrow, record-framed streams), `input` binds one record per evaluation (use `for r in [input]` to filter/project per record, or `-s`/`--slurp` with `inputs` to operate across the whole stream). |
| `inputs` | Sequence of input documents in multi-file slurp mode. |
| `args` | Object of named host parameters (`--arg env=prod`, `--argjson min=100` → `args.env`, `args.min ?? 0`). |
| `sources` | Object of named external sources (`--with customers=customers.csv` → `sources.customers`). |

Declarations are ordered (no forward references and no self-recursion in `def` helpers):

```text
shape Customer { id: string, name: string }

shape Service {
  name: string,
  team: string,
  replicas: int,
  note?: string?,
  labels: { [string]: string },
  ...
}

input: [Service];

source customers: [Customer] = 'customers.csv';

let paid = for o in input { where o.paid; yield o };
def label(o) = f"{o.id}: {lower(o.name)}";

for o in paid {
  yield { o.id, label: label(o), customer: customers[0].name }
}
```

- **`input: Type`** optionally declares and validates the primary input type.
- **`let pat[: Type] = expr;`** binds a lexical value, destructured pattern (`let { host, port } = input.server;`, `let [head, ...rest] = xs;`), or a lazy sequence alias. A typed `let` validates semantic values without string-to-number coercion; use `to_*` or `try_*`.
- **`def name(p1[: T1], ...)[: R] = expr`** defines a reusable, non-recursive helper (declarations are ordered and cannot call themselves). An optional `: R` return type annotation validates the returned value at runtime (`return value of '<name>'`). A parameter annotation is `seq` or a value type with the `let` type grammar. An untyped or value-typed parameter takes a single Value; passing a Sequence to one single-value parameter auto-maps element-wise (e.g. `def row_max(x) = max(x); [row_max([[1,9],[2,3]][*])]` -> `[9, 3]`), while passing a Sequence to two or more single-value parameters in the same call is a compile error. A value type is checked at each call like a typed `let` (`parameter 'x' of 'f' validation failed ...`) and propagates closed-shape field checks inside the body. A `p: seq` parameter, in any position, takes a Sequence or an array's elements whole (any other single value is an error: at compile time for a literal, else at run time). A function name may have one value overload and one `seq` overload (`def biggest(x) = max(x); def biggest(xs: seq) = max(xs)`), resolved statically at compile time from the first argument's category; two overloads with the same first-parameter kind are a compile error. Host bindings (`input`, `inputs`, `args`, `sources`) cannot be shadowed. Shadowing a prelude builtin emits a deterministic warning by default while contextual keywords are silent (and calling a shadowed builtin name in that scope is always a compile-time error); configure `--sq-shadowing-keywords <disabled|warn|enforce|strict-enforce>` (or `[defaults]` `sq_shadowing_keywords` in `stury.toml`) to silence or enforce shadowing rules.
- **`source name[: Type] = 'path';`** binds a host-provided source by name, optionally typed; `source name = provider(args...)` is accepted for host-provided source providers. External sources also participate in demand analysis and joins.
- **`shape Name { ... }`** is a closed structural contract unless a trailing `...` opens it. Fields are required by default; `field?: T` marks the field optional and `T?` marks the value nullable. Types are `bool`, `int` (exact integer), `float` and `number` (any JSON number), `string`, `bytes`, `date`, `time`, `datetime`, `any`, arrays `[T]`, maps `{ [K]: V }`, and named shapes. Shapes lower directly to stury's native schema engine, validating inputs up front with rich diagnostics (RFC 6901 field path, expected/actual types, and source `loc`).
- **`source` and `--with`:** sources declared statically and sources passed through `--with` both resolve through `sources.<name>` and `source` declarations.

### Values, views, and facts

- **Kinds:** `absent`, `null`, `bool`, `int` (exact), `float` (`f64`), `string`, `bytes`, temporal (`date`, `time`, `datetime`), `array`, `object`, and `pattern` (an opaque compiled pattern handle; not serializable to JSON).
- **`absent` is missing-only and distinct from `null`.** Missing members, indices, facts, and attributes; `first([])` and `last([])`; failed `try_*` conversions; and omitted `if` `else` branches produce `absent`.
  - `absent` is skipped in object entries (it never overwrites an earlier key), `with` entries, and `yield`.
  - `absent` is an error in array literal slots, arithmetic, ordering comparisons (`< <= > >=`), ordinary single-value function arguments (except `try_*` and `present`), `limit`/`offset`, `same`, `is`, and interpolation slots.
  - `absent` is false in conditions (`where`, `if`, `and`, `or`, `not`, `in`, `not in`).
  - `==`, `!=`, `??`, and `present(x)` test or recover it. `??` coalesces both `null` and `absent` and preserves views and facts. `present(x)` is `false` only for `absent`; `present(null)` is `true`.
- **Views:** values read from documents stay views carrying origin, source span, format, and facts until they become computed values or are stripped with `plain(x)`. Access, `for`/`let`/`def`/`group`/`if`/`??`/`with`/`first`/`last`/`min`/`max`, and conversions preserve view origin and facts.
- **Equality:**
  - `==` and `!=` compare by key/semantic equality, ignoring facts and origin: `absent == absent` is true, `absent == null` is false, numbers compare mathematically, objects compare by unique-key membership, and temporal values compare by canonical chronological instant within the same temporal kind.
  - `same` compares semantic values plus all attached facts and attributes, member order, duplicate members, content order, and fact order, ignoring source spans and layout trivia. It distinguishes `int` from `float` and raw numeric spellings on text-spelled formats (`1.0` vs `1.00`); binary/built floats have no raw span. It errors on `absent`.
  - `is` is true only when both operands are views of the same source node, document, or overlay origin; synthetic values return false. It errors on `absent`.
- **Conditions** are strictly two-valued: `null` and `absent` are false, and non-boolean values in condition positions are runtime errors.
- **Facts and attributes:**
  - Read facts with `.@name`: `.@comment`, `.@comment_inline`, `.@comment_foot`, `.@tag`, `.@tag_number`, `.@anchor`, `.@alias`, `.@style`, `.@template_syntax`, `.@name`, `.@namespace`, `.@content`, `.@attrs`, `.@formula`, `.@link`, `.@doctype`, `.@pi`, `.@directives`, and `.@merge`. Read markup attributes with `.&name` or `.&"name"`. `facts(x)`, `fact(x, name)`, and `attr(x, name)` read them dynamically.
  - Repeated fact kinds (comments, `@directives`, `@pi`) return arrays, empty when absent; scalar facts and attributes return their value or `absent` when missing.
- **Write annotation `expr with { @kind: value, &attr: value }`** returns a derived view for document-backed inputs or a lightweight synthetic fact carrier for computed values, without mutating the source. It is left-associative, below `??` and arithmetic and above comparisons.
  - An `absent` entry value is skipped.
  - For repeated fact kinds, a string sets one item, a non-empty array sets items in order, and `[]` clears that fact kind.
  - `absent with { ... }` evaluates its entries for errors and remains `absent`.

### Expressions, access, and precedence

- **Constructors:** arrays `[...]` with `...seq` spread, objects `{ key: value, shorthand, ['computed']: value, ...obj }`, `null`, booleans, numbers, and strings.
- **Paths:** `base.field` returns a view or `absent` on missing, `null`, or `absent`; `base?.field` returns `absent` on any non-object. `base[index]` reads an object string key or an array 0-based/negative index (`absent` out of range; `?[index]` suppresses wrong-type errors).
- **Slices:** `base[lo:hi]` defaults `lo` to `0` and `hi` to length, accepts negative bounds from the end, clamps to `[0, len]`, and yields an empty container when `lo >= hi`. Slices preserve container kind: arrays slice elements, bytes slice bytes, and strings slice UTF-8 codepoints without splitting multi-byte sequences.
- **Projection:** `base[*]` produces a lazy Sequence of elements (`null`/`absent` produce an empty sequence; non-array inputs error). Postfix operations on a sequence (`.field`, `?.field`, `.@fact`, `.&attr`, `[i]`, `?[i]`, `[lo:hi]`) apply element-wise and omit `absent` results, so `input.users[:10][*].email` slices the first ten users and projects `.email`.
- **Prefix calls and sequence auto-mapping:** Function calls use prefix syntax with explicit `()` (`count(xs)`, `lower(trim(s))`). Passing a Sequence to a sequence-accepting parameter (`count(input.prices[*])`, `sum(input.prices[*])`, `def f(xs: seq)`) passes the sequence whole; passing a Sequence to one single-value parameter automatically maps element-wise and omits `absent` (`distinct(lower(trim(input.tags[*])))`, `replace(input.tags[*], ' ', '-')`). Passing a Sequence to more than one single-value parameter in one call is a compile error.
- **Operators:** unary `-`; multiplicative `* / %`; additive `+ -` (`+` adds numbers, concatenates two strings, or concatenates two arrays; `null` propagates and `absent` errors); left-associative coalesce `??`; fact annotation `with { ... }`; non-associative comparisons `== != < <= > >= in not in same is`; `not`; short-circuit `and`; short-circuit `or`; and conditional `if cond then a [elif cond2 then b ...] [else c]` (omitted `else` yields `absent`).
- **Precedence, highest to lowest:**

| Level | Operators |
| --- | --- |
| Primary | literals, `[...]`, `{...}`, `(expr)`, identifiers, calls, `for`, `group`, `match` |
| Postfix (left-associative) | `.field`, `?.field`, `.@fact`, `.&attr`, `[index]`, `?[index]`, `[lo:hi]`, `?[lo:hi]`, `[*]` |
| Unary | `-` |
| Multiplicative | `*`, `/`, `%` |
| Additive | `+`, `-` |
| Coalesce | `??` (left-associative) |
| Fact annotation | `with { ... }` (left-associative) |
| Comparisons | `==`, `!=`, `<`, `<=`, `>`, `>=`, `in`, `not in`, `same`, `is` (non-associative) |
| Logical NOT | `not` |
| Logical AND | `and` (short-circuit) |
| Logical OR | `or` (short-circuit) |
| Conditional | `if cond then a [elif cond2 then b ...] [else c]` |

Because `??` and arithmetic bind tighter than `with`, which binds tighter than comparisons, `to_string(x.port ?? 8080) with { @style: 'double' }` annotates the string result and `trim(s.name) with { @comment: 'a' } == 'core'` needs no parentheses.

### Braced scope blocks

- **`for pat in seq [where cond] { ... }`** iterates a sequence or array, binding `pat` for the block. An optional header `where <cond>` immediately before `{` gates entry identically to a leading body `where` (including full scan/Parquet predicate pushdown) and composes with body clauses. Clauses before the terminal are `let`, `where`, join clauses (`join`, `left_join`, `semi_join`, `anti_join`), `order by` (items support `asc`/`desc` and `nulls first`/`nulls last`), `limit`, and `offset`. `let`, `where`, and joins may interleave before `order by` → `limit` → `offset` → terminal; `where` or joins after `order by`/`limit`/`offset` are compile errors.
  - `yield expr` makes the block a Sequence; `absent` items are omitted and yielded sequences flatten.
  - `first(for ... yield ...)` takes the first non-`absent` result as a single Value and stops the loop there (`absent` when none survives).
  - `limit` and `offset` evaluate once in the enclosing scope (they cannot reference row or group bindings). Offset is applied before limit.
  - A nested `for` or `group` may be the terminal of another block, propagating its result and sequence category.

```text
for o in input.orders {
  where o.paid and o.total > 10
  let label = o.name + '-' + o.id
  left_join c in sources.customers on o.cid == c.id
  order by o.total desc, o.name asc nulls last
  limit 5
  offset 1
  yield { o.id, label, customer: c.name ?? null }
}
```

- **`group ... into rows [where cond] { ... }`** groups rows into a Sequence array `rows` with key bindings. It may be nested inside a `for` (`group elem by k = expr, ... into rows [where cond] { ... }`) or standalone (`group pat in seq [by k = expr, ...] into rows [where cond] { ... }`). Group bodies support an optional header `where` immediately before `{` as well as body `let`, `where`, `order by`, `limit`, `offset`, and a `yield` terminal.
  - Inside a nested group body, enclosing `for` row variables are out of scope; only the group keys, `rows`, and outer declarations/`let` bindings remain visible. In a standalone group, the pattern is in scope only in `by` expressions.
  - `rows` is a Sequence: aggregates and sequence builtins consume it whole, scalar calls auto-map element-wise, and value-only operators (like `+`) reject it.

```text
for o in input.orders {
  where o.paid
  group o by k = o.region into rows {
    order by k
    yield { region: k, n: count(rows), amount: sum(rows[*].amt) }
  }
}

group o in input.orders by k = o.region into rows {
  yield { region: k, n: count(rows) }
}
```

- **Joins** are clauses `join pat in expr on cond`, `left_join`, `semi_join`, and `anti_join` inside a `for` block. `on` uses condition semantics; equality conjuncts use the shared hash join, and non-equi or lateral joins fall back to nested loops. Output order is deterministic left-then-right. `left_join` binds unmatched right-side identifiers to `absent` (test with `present(c)`). Use `~sql(...)` or swap sides for right or full outer joins.
- **`match expr { ... }`** evaluates ordered pattern arms `pattern [or pattern ...] [if cond] -> expr,` separated by explicit `,` terminators (trailing comma optional before `}`), and returns the first arm whose pattern matches and whose guard is truthy. Multi-pattern arms combine alternatives with `or`; every alternative in an `or` arm must bind the same variables. No matching arm is a runtime error unless a wildcard `_` catch-all is present. Patterns share one grammar across `match`, `matches(subject, pattern)`, `~p{ ... }`, `for`/`join`, and destructuring `let`: identifier binding, `_` wildcard, literal values, arrays `[p1, ...rest]`, records `{ k: p, shorthand, ...rest }`, `~r/.../flags` (named captures `(?<name>...)` bind in the arm), and `~g/.../`.

```text
match input {
  null -> 'none',
  'dev' or 'staging' -> 'non-prod',
  { type: 'svc', value: v } if v > 0 -> v,
  ~r/(?<year>[0-9]{4})-(?<month>[0-9]{2})/ -> f"{year}-{month}",
  [head, ...rest] -> head,
  _ -> 'other',
}
```

### Lossless `update { ... }`

A top-level `update { ... }` block is a snapshot-edit program. Every `for`, `where`, `let`, lvalue, and right-hand side evaluates against the original `input` snapshot; the block produces an overlay that the host commits back into the source bytes, preserving untouched formatting, comments, and spellings. `stury edit --sq` applies it losslessly across every editable format.

The eight verbs are:

| Verb | Form | Effect |
| --- | --- | --- |
| `set` | `set lvalue = expr` | Set a value, fact (`.@name`), or attribute (`.&name`); `set x = absent` is a no-op. |
| `drop` | `drop lvalue` | Remove a member, element, fact, or attribute; dropping a missing target is a no-op. |
| `rename` | `rename member_lvalue -> name` | Rename an object member (`name` may be an identifier or string). |
| `insert` | `insert <val> before\|after <arr[i]>` <br> `insert <key> = <val> before\|after <obj.k>` | Insert a new array element or object `key = val` member before or after an existing anchor. |
| `append` | `append lvalue = expr` | Append to an array. |
| `prepend` | `prepend lvalue = expr` | Prepend to an array. |
| `move` | `move <target> before\|after <anchor>` | Move an existing array element or object member relative to a sibling anchor. |
| `merge` | `merge lvalue = expr` | Merge an object into an object target. |

```text
update {
  for s in input.services where s.replicas > 1 {
    set s.replicas = 3
    set s.replicas.@style = 'plain'
  }
  set input.title = 'api'
  drop input.temp
  rename input.old -> new_name
  insert 'z' before input.tags[0]
  insert region = 'eu-west' after input.title
  append input.tags = 'x'
  prepend input.tags = 'y'
  move input.items[1] before input.items[0]
  move input.debug after input.title
  merge input.labels = { env: 'prod' }
}
```

- **Snapshot semantics and conflicts:** conflicts error before commit instead of partially applying. Examples include setting the same target twice, mutating a child under a replaced parent, renaming onto an existing member, dropping and re-inserting the same anchor, or assigning the same fact twice. Because all reads use the snapshot, `set input.a = input.b; set input.b = input.a` swaps cleanly. Multiple inserts at the same anchor preserve authored order.
- **Facets:** a value change composes with its own fact and attribute facets (`set s.replicas = 3; set s.replicas.@style = 'plain'`). A view on the right-hand side contributes only its semantic value; facts travel only through explicit `with { ... }` annotations or `copy_facts(value, from)`.
- **Repeated facts and no-ops:** `set x.@comment = []` clears comments, matching `with { @comment: [] }`. `set x = absent` and `drop` on missing targets are no-ops.
- **Root rules:** mutating the root document value itself (`set input = ...`, `drop input`, ...) is refused. Root facts and attributes (`set input.@comment = 'doc'`) and root `merge` (`merge input = { ... }`) are allowed.

### Declarative `check { ... }`

A top-level `check { ... }` block validates `input` and emits structured findings instead of values. It supports `assert` and `warn` rules, each optionally targeting a view with `on <view>:` and supplying a message with `else <expr>`, plus nested `for pat in seq [where cond] { where/let; items }` loops.

```text
check {
  assert input.port > 0 else 'bad port'
  warn on input.name: present(input.name)
  for s in input.services where present(s.name) {
    let n = s.replicas
    assert present(n) and n >= 1 else f"bad {s.name}"
    warn on s: (s.replicas ?? 0) > 0
    for p in s.ports {
      assert p > 0 and p < 65536
    }
  }
}
```

- `assert` failures are `error` findings; `warn` failures are `warning` findings. When `else` is omitted or produces `null`/`absent`, the finding uses the fallback message (`assertion failed` or `warning`); non-string messages error.
- Provenance comes from `on <view>` when supplied, otherwise from the innermost enclosing `for` binding, otherwise `input`. Findings carry severity, message, and a `loc` object with offset, length, 1-based line and column, source format, and file where available.
- Under plain evaluation each finding emits `{ severity, message, loc }`; `stury check --sq` (inline or `-f rules.sq`, with optional `--max-errors N`) prints text findings to stderr by default or emits a JSON array of findings to stdout with `--report json`. The library API `sq.eval_check` returns structured `sq.Check_Finding` records.

### Universal pattern search

`search`, `raw`, and `text` build on stury's native regex engine and structural pattern matcher across any text or document tree:

- **`search(subject, pattern[, options])`** returns a Sequence of match records. `pattern` may be a regex `~r/.../flags`, a glob `~g/.../`, a structural pattern `~p{ ... }`, or a literal string (substring search).
  - **Text matches (default for regex, glob, and literal patterns):** on a plain string, finds leftmost non-overlapping matches (omitting `path` on hits; globs test the whole string). On a document tree, walks string scalar leaves in document order and yields `{ kind: 'text', value, node, path, offset, length, captures, loc }`. Offsets and lengths are codepoint units on string leaves. `comments: true` also scans comment facts in document order.
  - **Tree matches (default for `~p{ ... }`):** walks every node in pre-order (including strings structurally when `scope: 'tree'`) and yields `{ kind: 'node', value, path, captures, loc }` for every node matching the pattern.
  - **Source matches (`scope: 'source'`, or `search(raw(doc), ...)`):** scans raw source text directly with exact source byte offsets and 1-based line/column `loc`, yielding `{ kind: 'text', value, offset, length, captures, loc }`.
  - **Options:** `{ scope?: 'text' | 'source' | 'tree', max_matches?: int, overlap?: bool, comments?: bool, ignore_case?: bool }`; unknown keys, invalid values, and `{ rule: '%skip' }` error. `max_matches` stops early, and every match step debits the step budget and honors cancellation.
- **`raw(v)`** returns the original source text slice for a document-backed view, or `absent` for synthetic or binary values.
- **`text(v)`** returns the concatenated plain text content of a view: a string as-is, markup character data in document order, or array/object scalar text joined by `\n`.

```text
# Search any format with a regex and named captures:
for m in search(input, ~r/TODO:\s*(?<owner>\w+)/) {
  yield { owner: m.captures.owner, path: m.path, at: m.loc }
}

# Raw source search with exact line/column locations:
for m in search(raw(input), ~r/^##\s+(?<heading>.+)$/m) {
  yield { heading: m.captures.heading, line: m.loc.line }
}

# Structural tree search combining shape, glob, and regex:
for m in search(input, ~p{ env: ~g/prod-*/, image: ~r/:latest$/ }) {
  yield { path: m.path, svc: m.value.name }
}
```

### Builtins

Builtins live once in the shared query library and use canonical `snake_case` names; the same operations are available to jq under jq names. Builtins are pure value-level operations unless noted:

- **Strings and text:** `trim`, `ltrim`, `rtrim`, `lower`, `upper`, `split`, `str_join`, `replace`, `starts_with`, `ends_with`, `substr`, `clean_whitespace`, `pad_left`, `pad_right`, `to_snake`, `to_camel`, `to_kebab`, `to_pascal`, `graphemes`, `grapheme_length`, `grapheme_slice`, `byte_length`, `codepoint_length`.
- **Containers and sets:** `keys`, `values`, `members`, `from_members`, `has`, `type`, `present`, `entry_count`, `is_empty`, `nullif`, `distinct`, `sort`, `reverse`, `flatten`, `chunk`, `union`, `intersect`, `except`, `deep_merge`, `flatten_keys`, `unflatten_keys`, `rename_keys`, `prune_nulls`, `zip`.
- **Conversions:** `to_string`, `to_int`, `to_float`, `to_number`, `to_bool`, `to_date`, `to_time`, `to_datetime`, `to_bytes`, `try_int`, `try_float`, `try_number`, `try_bool`, `try_date`, `try_time`, `try_datetime`, `try_string`, `try_bytes`.
- **Aggregates and statistics:** `count`, `sum`, `avg`, `min`, `max`, `first`, `last`, `collect`, `any`, `all`, `percentile`, `median`, `variance`, `stddev`, `sample_variance`, `sample_stddev`, `iqr`, `mad`, `mode`, `corr`, `cov`, `linreg`, `zscore`, `minmax_scale`, `frequency`, `histogram`, `ewma`, `summary`.
- **Regex and patterns:** `matches`, `regex_match`, `regex_capture`, `regex_replace`, `regex_replace_all`, plus `search`, `raw`, and `text`.
- **Facts and provenance:** `facts`, `fact`, `attr`, `copy_facts`, `loc`, `source_format`, `plain`.
- **Math:** `abs`, `floor`, `ceil`, `round`, `trunc`, `sqrt`, `pow`, `clamp`, `log`, `log10`, `log2`, `exp`, `sin`, `cos`, `tan`.
- **Hashing, encoding, time, and network helpers:** `md5`, `sha1`, `sha256`, `sha512`, `crc32`, `hmac_sha256`, `hmac_sha512`, `hex_encode`, `hex_decode`, `base64_encode`, `base64_decode`, `base64url_encode`, `base64url_decode`, `uri_encode`, `uri_decode`, `html_escape`, `to_rfc3339`, `from_rfc3339`, `date_trunc`, `date_part`, `parse_duration`, `format_duration`, `parse_url`, `parse_query_string`, `parse_logfmt`, `numfmt`, `ip_valid`, `ip_class`, `ip_canonical`, `ip_in_cidr`, `infer_type`.
- **Host-injected codecs:** `decode`, `try_decode`, and `encode` take at most 2 arguments and dispatch to the host codec hooks. Selector calls `css`, `xpath`, and `jsonpath` are not wired in `sq` programs (they error without a host selector provider); use the shared `~css{ ... }` / `~xpath{ ... }` / `~jsonpath{ ... }` embeds (and their quoted `~css("...")` / `~xpath("...")` / `~jsonpath("...")` forms) from jq or SQL instead.
- **Note on IP helpers:** `ip_class` unmaps `::ffff:a.b.c.d` to IPv4, whereas `ip_in_cidr` treats IPv4-mapped IPv6 addresses as IPv6 (they do not match IPv4 CIDRs).

### CLI usage

`sq` is exposed through the `stury` binary:

```sh
# Evaluate a query expression
stury --sq 'for s in input.services { where s.enabled; yield { s.name, replicas: s.replicas } }' services.yaml

# Read a query from a .sq file (extension selects sq)
stury -f query.sq data.json
stury --sq -f query.sq data.json

# Apply a lossless update block through edit
stury edit --sq 'update { set input.version = 2; drop input.deprecated }' config.jsonc
stury edit --sq -f update.sq config.yaml

# Run declarative checks (text findings on stderr by default, JSON array with --report json)
stury check --sq 'check { assert input.server.port > 0 else "bad port" }' server.toml
stury check --sq -f checks.sq --report json --max-errors 10 config.yaml

# Configure builtin/keyword shadowing policy (disabled | warn | enforce | strict-enforce)
stury --sq --sq-shadowing-keywords enforce -f query.sq data.json

# Embed sq inside jq or SQL with quoted or raw-brace forms
stury -c '.services | ~sq("for s in input { where s.enabled; yield s.name }")' services.yaml
stury --sql "SELECT * FROM ~sq{ input.services[*] } WHERE replicas >= 2" services.yaml
```

- `--arg NAME VALUE` and `--argjson NAME JSON` populate `args`; `--with NAME=[FORMAT:]PATH` populates `sources`.
- `--sq-shadowing-keywords <disabled|warn|enforce|strict-enforce>` (or `sq_shadowing_keywords` under `[defaults]` in `stury.toml`) configures `sq` builtin/keyword shadowing diagnostics (default `warn`: silent on contextual keywords, warning on builtins; `enforce`/`strict-enforce` exit `3`).
- `--sq` is mutually exclusive with `--jsonpath`, `--sql`, `--xpath`, `--css`, and `check --filter`; use standalone `stury check --sq [-f rules.sq] [--max-errors N] [file...]` rules for declarative validation.
- `~sq("...")` and `~sq{ ... }` run inside jq and SQL (raw-brace form accepts unmatched quotes/braces inside strings with balanced scanning, and `~sq#{ ... }#` is available as a raw hash-delimited form). Demand analysis propagates paths across `sq` embeds. Embedded `~sq{ ... }` and `~peg{ ... }` programs are self-contained and do not support filesystem `include`.
- Cross-language embeds `~css{ ... }`, `~xpath{ ... }`, `~jsonpath{ ... }`, and `~peg{ ... }` (or quoted `~css("...")`, `~xpath("...")`, `~jsonpath("...")`, `~peg("...")`) run inside jq and SQL; `sq` programs do not wire `css()`, `xpath()`, or `jsonpath()` calls, and use `~peg{ ... }` directly as first-class grammar values.

---

## Benchmarks

Reproducible benchmarks for `.bstury` live in:

- **Odin A/B probe (`bench/probes/bstury/main.odin`):** Measures save/load (owned, borrow, borrow+nocrc, zstd), container validation, O(1) multi-document random access, `records_scan`, and end-to-end jq queries comparing `.bstury` against JSON and inferred CSV with exact parity checksums. Run via `make bench-ab PROBE=bstury`.
- **Cross-tool CLI peer suite (`bench/peer/run.py --suite bstury`):** Measures `.bstury` compactness and end-to-end CLI query speed (jq and SQL) against source JSON, CSV, and YAML across `stury`, `jq`, `jaq`, `duckdb`, and `yq` with automated output parity checks.

---

## See also

- [`sq` (Stury Query) documentation suite](sq/README.md)
- [CLI reference](cli.md)
- [Library guide](guide.md)
- [C API](capi.md)
- [Architecture](architecture.md)
- [Benchmarks README](../bench/README.md)
