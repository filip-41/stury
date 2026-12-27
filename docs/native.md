# Native storage formats (`.sty` and `.dbsty/`)

> **Status: Experimental.** Both `.sty` (`STYF v1.0`) and `.dbsty/` (v1.0) are exempt from the initial `1.0.0` wire-format freeze (see [STABILITY.md](../STABILITY.md)). Keep Parquet, Arrow IPC, or plain text/JSON as your interchange format when sharing files with external tools.

`stury` ships two native binary storage formats, both written in `no_std + alloc` Rust with `#![forbid(unsafe_code)]`. Both validate headers, bounds, and checksums before allocating so corrupted or hostile files return errors instead of panicking.

- **`.sty` (`STYF v1.0`):** A single-file columnar container (`src/formats/sty`) for fast local scans, selective stripe pruning, and compact storage of semi-structured data. You can convert back to Parquet or Arrow in one command (`stury fmt --to parquet`).
- **`.dbsty/` (v1.0):** A single-writer local directory database (`src/ops/store`) built on top of immutable `.sty` segments. It adds ACID transactions, MVCC snapshot reads, B+Tree indexes, and full-text/trigram search. For a hands-on CLI walkthrough, see [Using `.dbsty/` as a local database](guides/local-database.md).

**When to choose something else:** Use Parquet or Arrow IPC when external tools (Spark, DuckDB, Polars, Snowflake) need to read the file directly. Use SQLite or PostgreSQL when multiple writers need concurrent OLTP transactions.

---

## Part 1: `.sty` single-file columnar container (`STYF v1.0`)

### File layout and alignment

Every `.sty` file is little-endian (`ENDIAN_TAG_LE = 0x01`) and aligns data pages to a power-of-two boundary (`DEFAULT_PAGE_ALIGN_EXP = 6`, i.e., 64 bytes; valid range `6..=12`, up to 4 KiB). Headers, pages, footers, trailers, and CST slabs carry masked Castagnoli CRC32C checksums. Non-zero reserved bytes are rejected with `StyError::InvalidReservedBytes`.

```text
┌────────────────────────────────────────────────────────────────┐
│ 64 B  StyHeader  (magic "STYF", v1.0, page_align_exp, flags,   │
│                   64-bit capability mask, masked CRC32C)       │
├────────────────────────────────────────────────────────────────┤
│ 64-byte aligned Page Frames ("STYP", 64 B header + payload)    │
│   Data / Dict / VarMeta / CstSlab / VariantShredded /          │
│   Sbbf / Sketch pages across deterministic parallel stripes    │
├────────────────────────────────────────────────────────────────┤
│ 8-byte aligned Footer ("STFD", 192 B header + 10 sections)     │
│   Optionally LZ4 or Zstd compressed (cap bit 3)                │
├────────────────────────────────────────────────────────────────┤
│ 64 B  StyTrailer (footer offset/len, CRC32C, magic "FYTS")     │
└────────────────────────────────────────────────────────────────┘
```

The minimum valid file size is `64 + 192 + 64 = 320` bytes. Before decoding any payload, the reader verifies that all stripe, page, and footer byte intervals are strictly monotonic and non-overlapping.

### Capability flags and forward compatibility

The 64-bit capability mask splits into two halves:

- **Bits `0..31` (required reader features):** If a reader encounters an unknown bit here, it fails cleanly with `StyError::UnsupportedCapability`.
  - Bit `0`: `HAS_SHREDDED_VARIANT`
  - Bit `1`: `HAS_ALP_FLOAT`
  - Bit `2`: `HAS_CST`
  - Bit `3`: `HAS_COMPRESSED_FOOTER`
- **Bits `32..63` (optional hints):** Older `1.x` readers can skip these safely.
  - Bit `32`: `HAS_SBBF_FILTERS`
  - Bit `33`: `HAS_SKETCHES`
  - Bit `34`: `HAS_AUX_STY_CST_SLAB`

Header flags (`header_flags`) record build properties: `DETERMINISTIC_BUILD` (`1 << 0`), `SORTED_BY_PK` (`1 << 1`), and `IMMUTABLE_DBSTY_SEGMENT` (`1 << 2`).

### 10-section `STFD` footer directory

| Section | Contents |
| --- | --- |
| `0: STRING_POOL` | Deduplicated byte/UTF-8 pool referenced by `u32` IDs across schema and shred metadata |
| `1: SCHEMA_COLS` | Physical and `WireLogicalType` (`Null`, `Bool`, `Int32/64/128`, `UInt64`, `Float64`, `Decimal128`, `Date32`, `Time64`, `Timestamp64`, `Duration`, `Utf8`, `Binary`, `Dict`, `Variant`, `Struct`, `List`, `Cst`) plus `ColumnRole` |
| `2: VARIANT_SHRED` | 24-byte `StyVariantShredNode` descriptors mapping shredded paths to typed and residual columns |
| `3: STRIPES` | Stripe row counts and column-chunk index ranges |
| `4: COL_CHUNKS` | Per-stripe, per-column chunk descriptors and dictionary page links |
| `5: PAGE_INDEX` | Monotonic disjoint `(offset, len)` page descriptors for selective `ReadAt` fetches |
| `6: ZONE_MAPS` | Typed min/max/null-count zone maps per stripe and page (`HAS_PAGE_ZONE_MAPS`) |
| `7: SKETCHES` | Serialized `UltraLogLog` (`ULL_P`) and quantile sketches |
| `8: SBBF_DIR` | Split Block Bloom Filter (`Sbbf256`) entries for high-cardinality equality pruning |
| `9: AUX_SLABS` | Auxiliary file-level slabs such as `"sty.cst"` (`STYC`) |

### Two-stage encoding cascades (`MAX_CASCADE = 2`)

Each data page applies at most one Stage-0 typed encoding followed by at most one Stage-1 general-purpose block compressor (`cascade_depth == (s0 != Plain) + (s1 != None)`).

**Stage 0 (`Stage0Codec`):**

| ID | Name | Best suited for |
| ---: | --- | --- |
| `0` | `Plain` | Raw fixed-width or variable-length bytes |
| `1` | `BitPackFoR` | Integers clustered in a narrow range (Frame-of-Reference + 32-element bit-packing) |
| `2` | `DeltaBitPackFoR` | Monotonic IDs and timestamps (delta + FoR + bit-packing) |
| `3` | `Alp` | Floating-point values with clean decimal exponents (Adaptive Lossless Floating-Point) |
| `4` | `AlpRd` | High-entropy `f64` values (dictionary front bits + residual tail) |
| `5` | `Dictionary` | Low-cardinality values (per-column `PageKind::Dict`, capped at `1_048_576` distinct values) |
| `6` | `RunEnd` | Sorted columns or long repeated runs |
| `7` | `Constant` | Pages where every non-null row holds the same value |
| `8` | `VariantShredded` | `SVS1`-framed shredded Apache Parquet VARIANT subtrees |

**Stage 1 (`BlockCodec`):** `0: None`, `1: Snappy`, `2: Lz4Raw`, `3: Zstd`, `4: Gzip`. Footers and CST slabs permit `None`, `Lz4Raw`, or `Zstd`.

### Automatic Parquet VARIANT v1 shredding

Semi-structured `LogicalType::Variant` columns are sampled during writes (`ShredConfig`: `sample_rows = 256`, `min_key_presence_pct = 50`, `min_type_purity_pct = 70`, `max_object_fields = 64`, `max_depth = 8`). Fields that appear consistently with a single type are pulled out into regular typed columns:

- **Typed leaf columns (`ShredPrimType`):** `Bool`, `Int8/16/32/64`, `Float32/64`, `Decimal4/8/16`, `Date32`, `Timestamp64`, `Utf8`, and `Binary`. Each gets normal Stage-0/Stage-1 encoding and typed zone maps.
- **Residual variant column:** Holds remaining mixed-type or rare fields. If every row is covered by shredded columns, the residual column is omitted (`SHRED_FLAG_RESIDUAL_ALL_NULL`).
- **Predicate pushdown:** `StyVariantPredicate` pushes path filters directly onto shredded typed columns, consulting zone maps and `Sbbf256` Bloom filters while preserving 4-state semantics (missing, null, typed, residual). Path segments escape `\` and `.` so literal dots inside keys never collide with nested paths.

### Optional CST / trivia slab (`STYC`)

When you want to keep source formatting, comments, or original UTF-8/UTF-16/BOM bytes inside a `.sty` file, an optional 64-byte-aligned `"sty.cst"` section (`CST_SLAB_MAGIC = "STYC"`, v1, 64-byte header, max 128 MiB uncompressed) stores fixed-width arrays for trees (`16 B`), nodes (`20 B`), tokens (`24 B`), children (`4 B`), trivia pieces (`12 B`), and source UTF-8 bytes. On load, a linear non-recursive verifier checks DAG structure, span monotonicity, and source coverage before exposing a `CstTree`.

### Reader memory and decompression limits

`StyReader` checks hard caps before allocating:

- `MAX_FOOTER_UNCOMPRESSED_BYTES = 64 MiB`
- `MAX_PAGE_UNCOMPRESSED_BYTES = 32 MiB`
- `MAX_CST_SLAB_UNCOMPRESSED_BYTES = 128 MiB`
- `MAX_SCHEMA_COLUMNS = 16_384`, `MAX_PAGES_PER_FILE = 1_048_576`
- Decompression ratio guard: `uncompressed <= max(stored * 256, 64 KiB)`

---

## Part 2: `.dbsty/` embedded ACID/MVCC directory database (v1.0)

`.dbsty/` is a crash-safe, single-writer, multi-reader local database stored as a flat directory of files accessed through `host::StoreVfs` (`OsStoreVfs` under `std`, or a deterministic fault-injecting VFS in tests and `no_std`). Every filename matches `^[A-Za-z0-9._-]{1,32}$`.

### Directory layout

| File pattern | Magic / size | Role |
| --- | --- | --- |
| `LOCK` | `DBSTYLK1` (`64 B`) | Advisory exclusive writer lock (`db_uuid`, holder nonce, generation, epoch) |
| `CURRENT` | `DBSTYSB1` (`8 KiB` = 2 × `4 KiB` slots) | Ping-pong superblock storing active `CommitSeq`, manifest ID, WAL ID, and 5 CoW B+Tree root `(PageId, CRC32C)` pairs |
| `MANIFEST-{id:016x}.mnf` | `MNFE` (32 KiB blocks) | Catalog snapshot and delta log (tables, indexes, `.sty`/`VLOG`/`.sidx` segments, delete bitmaps, retired files) |
| `WAL-{id:016x}.wal` | `WBTX` (32 KiB recyclable blocks) | Fragmented (`Full`/`First`/`Middle`/`Last`/`CheckpointBarrier`) CRC32C-checked write-ahead log with optional raw LZ4 batch compression |
| `VLOG-{id:016x}.vlg` | Value log segments | Stores large row payloads (`> vlog_threshold_bytes`, default `1 KiB`) outside the B+Tree; rolls over at `256 MiB` |
| `INDEX-{id:016x}.idx` | `DBPG` (`16 KiB` default, `4..16 KiB`) | Copy-on-Write slotted B+Tree with 4 domains (`Catalog`, `Pk`, `SecIdx`, `PendingFree`), fence-key prefix compression, 4-byte key prefix hints, and parental masked CRC32C |
| `SEG-{id:016x}.sty` | `STYF v1.0` (`IMMUTABLE_DBSTY_SEGMENT`) | Flushed immutable columnar `.sty` table segments organized into levels (`l0_compaction_trigger = 4`) |
| `SRCH-{id:016x}.sidx` | `STYS` v1 (`64 B` header + trailer) | Immutable full-text BM25F and byte-trigram search segments tied to `.sty` segments |

### Transactions, concurrency, and durability

- **MVCC snapshot reads (`ReadTx`):** `DbEngine::begin_read` pins a reader to a `CommitSeq`. Readers run concurrently without blocking each other or the writer.
- **Single writer (`WriteTx` / `OptimisticTx`):** One writer is active at a time, coordinated by `LOCK` and an in-process guard (`begin_write` blocks; `try_begin_write` returns immediately with a busy error if a write is in progress).
- **Durability modes (`Durability`):**
  - `Durability::Immediate` (default): calls `sync_data()` on the VLog and WAL before returning from commit.
  - `Durability::Buffered`: appends to the WAL without a per-commit fsync (synced on checkpoint or close).
- **I/O poisoning (`EngineState::IoPoisoned`):** If any `sync_data` or `sync_dir` call fails, the engine stops accepting further writes until reopened and recovered.

### Indexes and `.sidx` full-text search

The catalog supports three `IndexKind` values (`IndexDef`):

1. **`IndexKind::Unique` (`1`):** Unique CoW B+Tree secondary index (SQL NULL-distinct semantics) using order-preserving `ByteComparable` keys.
2. **`IndexKind::Secondary` (`2`):** Non-unique CoW B+Tree secondary index for point and range lookups.
3. **`IndexKind::Search` (`3`):** Immutable `.sidx` (`STYS` v1) full-text and substring search index over `Utf8` and `Variant` columns. It combines term postings, byte-trigram postings (for regex and `LIKE`/`contains` pruning), optional Split Block Bloom Filters (`MODE_HAS_SBBF`), and configurable per-column BM25F weights (`col_weights`, `x16` fixed-point).

Unflushed writes live in an in-memory `MemSearchDelta` that merges with on-disk `.sidx` segments under snapshot isolation. Attaching a database to `QueryEngine` via `attach_db_tables` (`DbTableSource`) pushes predicates and text search directly to B+Tree indexes, `.sty` zone maps, and `.sidx`.

### Crash recovery and simulation testing

When `DbEngine::open` runs, it:

1. Checks both `4 KiB` slots of `CURRENT` and selects the highest valid generation with an intact CRC32C.
2. Replays `MANIFEST-*.mnf` to rebuild `CatalogState` and check live segments.
3. Replays `WAL-*.wal` forward from the last checkpoint barrier up to the first torn or corrupt tail frame so every committed batch stays atomic.
4. Cleans up orphaned temporary files and frees MVCC `PendingFree` pages once no snapshot still holds them.

Crash recovery, torn writes, fsync reordering, compaction, and concurrent-reader isolation are tested with a seeded VOPR Deterministic Simulation Test suite in `tests/dbsty_dst/`:

```sh
cargo test --test dbsty_dst
```

## See also

- [Using `.dbsty/` as a local database (CLI guide)](guides/local-database.md)
- [Architecture](architecture.md)
- [Rust library guide](guide.md)
- [C API reference](capi.md)
- [Stability policy](../STABILITY.md)
