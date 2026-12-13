# Changelog

## Unreleased

### Breaking changes & behavior changes

- SQL DDL `Table_Meta.unique_columns` (returned by `schema_compile_ddl_with_meta`) no longer repeats the primary-key group: it now matches `Sql_Table_Ext.unique_columns` exactly (non-primary `UNIQUE` groups only, canonical column spellings, groups naming unknown columns dropped), and the primary key is carried separately in `primary_key` on both shapes.
- `diff --compat` on SQL DDL schemas now keeps the provable direction for pure key-group additions/removals: adding a second `UNIQUE`/foreign-key group (or removing one) downgrades only the contradicted direction to `Unknown` instead of both; changed/incomparable key sets still downgrade both, since keys constrain datasets rather than single rows.
- Removed the `--permissive` flag (SQL): unknown options/columns are now always strict; use `--null-missing-columns` with `--sql` to emit `null` for missing columns instead.
- Removed the unused `sql.Compile_Options.strict_from` / `Program.strict_from` switch; unknown `FROM`/`JOIN` tables always fail (matching CLI behavior), while `permissive` still controls missing columns only. Unknown `--permissive` and unknown UNPIVOT columns now point at `--null-missing-columns` with `--sql` (the UNPIVOT error also states that no input row has the column).
- Plain-JSON to XML conversion now refuses lossy mixed content (multiple `#text` runs around child elements) by default; pass `--xml-mixed allow` to accept the lossy projection.
- Same-format YAML `stury fmt` now refuses rewrites that would drop comments, tags, anchors, or aliases (including key-role anchors/tags/aliases and multi-document inputs) instead of silently discarding them; use `edit` or an explicit conversion (`--to`) to drop them. Empty/whitespace-only YAML files format normally.
- Duplicate XML attribute names are refused on output (`@x` members or fact attributes) instead of emitting invalid XML with repeated attributes.
- `@template_syntax` fact writes apply only to strings and are refused on other values; the `STURY_FACT_TEMPLATE_SYNTAX` C API constant was added to `stury.h`.
- `--dups all` is now also rejected for `check --filter` (in addition to query mode), since filtered evaluation loses duplicates.
- XML `--to xml` now binds namespace prefixes from `@xmlns:<prefix>` members, so `XML -> JSON --with-attrs -> XML` round-trips prefixed names.
- Whole HTML documents written to the full `html` target now carry a canonical `<!DOCTYPE html>` even when the source document had none (for example a quirks-mode `<p>x</p>` read as `html`), so `stury fmt --from html --to html` output passes plain `stury check`; documents that already have a doctype keep exactly one, formatting stays idempotent, and `html:fragment` writes never gain a doctype.
- The HTML writer now dematerializes `@attr` members back into attributes, including attribute-only void elements and repeated siblings grouped in arrays, so `stury fmt --from html --to html --with-attrs` round-trips (previously refused with "value cannot be spelled in target format"); void elements with content members and non-scalar attribute values are refused deliberately.
- Fixed INI lossless edits inserting a root scalar together with a new section, deleting the first section after a BOM, dotenv key reordering with duplicate keys, HCL heredoc marker collisions, and TOML `--max-nodes` bounding the initial node reservation.
- `--stream --stream-errors` (and standalone `--stream-errors`, which implies `--stream` on non-framed input) now exits `5` when error events were emitted but no valid stream event was seen (e.g. `printf 'x' | stury --stream-errors '.'`); runs with at least one valid event keep exit `0`, and empty input still exits `0`. In-band framed `--stream-errors`/`--skip-bad` behavior is unchanged.
- `diff --emit-patch` for multi-document streams (NDJSON/`--seq`, multi-document YAML, concatenated JSON) with equal document counts now emits one compact RFC 6902 array per document (one per line, paths relative to each document) instead of unapplicable `/<index>/...` paths into a synthetic array, and `edit --patch` applies such a concatenated patch sequence positionally (a single patch still applies to every document), so multi-document diff→patch round-trips work. Document-count mismatches are refused with exit `2`. `diff --emit-merge-patch` on multi-document inputs remains a single merge patch for the synthetic array and does not round-trip through `edit --merge-patch`.

### Formats

- JSONC array/object reorders keep a moved item's single-line `//` comment with that item and break the line before the next item, so the comment cannot swallow following items or the closing bracket.
- XLSX/ODS Phase 1 richness: native date/time cells now carry `.Dates`/`tape.date_kind` (1900 and 1904 epochs, typed `t="d"` and ODS `date`/`time` values, elapsed `[h]:mm:ss` durations that no longer wrap at 24h) and round-trip through XLSX serials (new writer `xl/styles.xml`), ODS date/time values, TOML, YAML, and Parquet. Hidden/veryHidden sheets and hidden rows/columns are read, exposed via `Sheet_Options.flags` (`Skip_Hidden_Sheets`/`Skip_Hidden_Rows`/`Skip_Hidden_Cols`, CLI `--skip-hidden-*`; selecting a skipped hidden sheet is refused), and counted by `sheet.inspect`. Sparse worksheet rows now carry row numbers so `--header-row N` aligns headers past banner rows (absent rows read as empty letter-keyed headers), including zero-row sheets. Multi-sheet writes refuse ambiguous `--sheet` naming, and spreadsheet writes loudly warn (`value-only`) when formulas, merges, styles, or hidden state are dropped — including same-format rewrites without `--to`, query/render token-tape writes, and `--report` runs (as a `fmt.value_only` warning). Review fixes: the streaming row reader no longer rescans the workbook per row, elapsed times below 24h zero-pad and round-trip as native times, impossible calendar dates (e.g. `2026-02-31`) stay plain strings instead of normalizing, blank hidden rows keep their hidden marking and are counted by `inspect`, cell-style accounting covers strings/bools/dates while pure date styles do not count, and an empty `--sheet` selector under `--skip-hidden-sheets` picks the first visible sheet.

### Performance

- Schema comparison now refutes provably disjoint `not`/`allOf` branches and literal-prefix mismatches, turning some previously `Unknown` verdicts into proved inclusions while keeping branch, literal, and quantifier handling conservative.
- Streaming schema checks keep only 64-bit key hashes once the inline window is full, and factored-object close loops use compiled missing masks; duplicate-key adjudication still takes the exact path.
- XML validation now runs over build seam plans on the caller's threads, with a plan-level seam-depth guard and the serial path as fallback.
- Parquet and Arrow IPC SQL aggregation now fuses decoded RowGroups/RecordBatches into the group table (column pruning, predicate row-masks, and per-dictionary partials for low-cardinality Parquet group columns): `GROUP BY` + `SUM` over a 3M-row Parquet file measured ~3× faster in default threading and ~5× with `--threads 1` against the previous per-row-document path, with identical results.
- `fmt` conversions to Parquet or Arrow from tabular inputs (including `--infer`) and NDJSON-like record inputs now stream RowGroups/RecordBatches to a regular-file stdout with bounded payload plus O(#row-groups) metadata instead of buffering the whole output table (the input is still read whole). A whole-input prescan freezes the merged schema first, so late type widening and new columns match the buffered writer; streamed Parquet columns honor prescan nullability (`REQUIRED` unless a null/absent cell was seen), rows the prescan cannot merge fall back to the buffered writer, and a row that only fails under the frozen streamed schema leaves a partial, footer-less file — see the streaming contract in `docs/cli.md`.

### Resource limits

- Query output now enforces the same amplification guard as `fmt` (`max(64 MiB, 100× input)`, with the 64 MiB floor lowered to `--max-memory` when smaller): output beyond the cap is truncated, reported as `budget exceeded`, and exits `5`; the limit grows with input bytes as streaming records are consumed. The same cap now guards `--repl` preview/final output (without committing partial stdout) and `serve` query responses, including streaming, which return `BUDGET_EXCEEDED` instead of a partial successful response.
- Piped `--sample` now streams DSV, `--seq`, and top-level JSON values record-by-record into the reservoir instead of draining stdin, with unchanged `--seed` determinism and multi-file semantics.
- `--with-attrs` materialization no longer grows buffers exponentially per attribute (fixed an out-of-memory failure on elements with roughly 19 or more attributes).
- `--schema-ref` index caps (512 files / 16 MiB / depth / `--max-memory`) are now diagnosed: successful compiles warn once, and references beyond a cap report `budget exceeded` instead of a silent miss.

## 0.4.4 (2026-12-11)

### CLI & Interactive Workflows

- Added `--repl` interactive TTY-gated pipeline mode for `jq`, `--jsonpath`, and `--sql` filters with an in-session compile cache, `:help`/`:h`, `:filter`, `:cache`, and `:quit`/`:q` commands, emitting the final successful output to stdout on clean exit.
- Extended `--follow` to tail multiple files, directories, and glob patterns with dynamic file discovery, rotation/rename-reopen, deletion draining, source-switch stderr notices, and `--stream-errors` support.
- Added `--explain-analyze` (`engine.Exec_Stats` / `engine.explain_analyze_to`) to print runtime actuals (`bytes_in`, `bytes_scanned`, `nodes_built`, `records_scanned`, `records_matched`, `rows_pruned`, `elapsed_ms`, fallback reason) to stderr and write an `"analyze"` section under `--plan-out`.
- Added bounded 8 KiB content probing (`engine.probe_content_format`) for stdin and extensionless/unknown-extension files to auto-detect binary magic and unambiguous non-JSON formats (XML, HTML, YAML, TOML) while preserving JSON behavior for valid and broken JSON (`--explain` prints `detected <fmt> (probed)`), and labelled `--infer` scalar types when paired with `--facts`.
- Extended standalone `--stream-errors` (without `--stream`) to combine with `--skip-bad`, `--follow`, `--sample`, `--quarantine`, and framed NDJSON/`--seq` inputs, emitting in-band structured `{record, at, text, problem}` envelopes on stdout (only `--stream --stream-errors` conflicts with `--skip-bad`/`--quarantine`).
- Added Windows named-pipe transport to `stury serve --socket` (`\\.\pipe\<name>`, auto-normalizing plain names/paths, protected by a current-user DACL and `PIPE_REJECT_REMOTE_CLIENTS`).
- CLI flag cleanup and simplification:
  - YAML merge keys use `--from yaml:merge` instead of `--merge-keys` (or `format = "yaml:merge"` in config rules; `--yaml-schema 1.1` still enables merge keys).
  - `diff --emit-patch` and `diff --emit-merge-patch` replace `diff --patch` and `diff --merge-patch`; schema comparison uses `stury schema diff` instead of `diff --schema`; machine-readable diff uses `--report ndjson` instead of `diff --json`.
  - `--explain-config` on `check` and `fmt` prints matched config rules (`--explain` remains query execution routing).
  - Stricter diff flag combinations are rejected with exit 2 instead of silently ignored; `-b`/`--binary`, `--plan-out`, and `--plan-file` are hidden from `--help` and completions; subcommand help is grouped like root help, `stury help <format>` topics were added, and `serve` is labelled experimental.

### Query Languages, Provenance & Streaming Safety

- Extended `--where` across all five query modes (`jq`, `--jsonpath`, `--sql`, `--xpath`, `--css`) with record-level origin fallback for computed values (`file:line:col (computed): `) and an `--explain` fallback note, and added `--path-out jq|jsonpath|xpath|css` (standalone or combined with `--where`).
- Added built-in jq variables `$DOCINDEX`, `$FILEINDEX`, and `$FILENAME`, plus `date("...")` to construct native TOML date/time literals.
- Unified XML/HTML attribute handling across query mode and `fmt`: query mode now emits the dropped-attributes note automatically when converting to non-attribute targets, and `--with-attrs` materializes attributes as `@attr` keys (with `#text` for attributed scalar elements) without drop warnings.
- Centralized the JSON non-finite output guard so query mode refuses `NaN`/`Infinity` values from JSON5/YAML/CBOR/etc. with exit 5 and the offending RFC 6901 JSON Pointer unless `--non-finite` is passed (matching `fmt --to json`).
- Hardened `--seq` RFC 7464 framing: rejects non-JSON `--to` formats with exit 2 (suggesting `--from json-seq --to FMT`) and requires non-empty input to start with ASCII RS (`0x1E`) after optional UTF-8 BOM/whitespace (exit 2 unless `--skip-bad` or `--stream-errors` is set).
- Hardened `--sample` and `--quarantine`: `--sample` validates framed and piped NDJSON records before reservoir admission so malformed records exit 5 without `--skip-bad`, reach `--quarantine` without poisoning the reservoir, and report skipped summaries with exit 5 under `--skip-bad`; `--quarantine` slices only the bad record and caps `"text"` at 64 KiB (`"truncated": true`).
- Unified CSV/TSV/DSV `--dups`, `--ragged`, and `--grow-header` behavior across `fmt`, query, `edit`, and `check`.
- Added expanded `jq` builtins and a balanced-braces embed scanner for nested cross-language embeds (`~sql`, `~jq`, `~xpath`, `~css`).
- Hardened SQL unbound parameter handling, partial-scan taint checks, static auxiliary table checking, and DDL `CHECK` constraint sampling/reporting.

### Formatting, Lossless Edits & C API

- Added `stury fmt --range L:C-L:C` (`engine.format_range`, CI diagnostic code `fmt.range`) and C ABI `stury_fmt_range` + `stury_fmt_opts_t` to format only the minimal syntax node(s) covering a 1-based half-open line:col range while leaving surrounding bytes untouched.
- Added Markdown (`.md`/`.markdown`) YAML (`---`/`...`) and TOML (`+++`) frontmatter lossless editing in `stury edit` (including `--patch` and `--merge-patch`), preserving Markdown body bytes verbatim.
- Hardened multi-document `edit` safety: enforces a 1-to-1 document invariant by default across multi-doc YAML, concatenated JSON/JSONC/JSON5, and CBOR/MessagePack streams, adds `--edit-docs N|A-B,C|all` to select 0-based targets or explicitly allow document-count changes, and flags document-count changes under `--diff`.
- Preserved native TOML date/time literals on edit and added `.@comment`/`.@head_comment`/`.@inline_comment`/`.@foot_comment` lossless comment edit parity across YAML, TOML, JSONC, JSON5, dotenv, INI, and HCL.
- Added YAML `--edit-anchors` mode, surfaced YAML `--reflow` alias unshares with `stury: note` on stderr and `# unshared ...` lines under `--diff`, and fixed in-place `.@style` edit fidelity across YAML, TOML, XML/HTML, and JSON5.

### Schemas

- Added directory-wide `$id` and `$anchor` `$ref` registry resolution across `--schema-ref` with resolution-chain error diagnostics and hardened symlink/path containment.
- Added `anyOf`/`oneOf` `best_match` closest-branch failure reporting so union validation diagnostics pinpoint the closest mismatched arm.
- Added repeatable/comma-separated `--no-format NAME[,NAME...]` (and `skip_formats` in `schema.Options`/`check.Options`) to exempt specific JSON Schema `format` assertions across `check`, `schema`, `diff`, `fmt`, and `serve`.

### Formats

- Added native `dotenv` (`.env`, `.env.*`) format support across `stury:formats/dotenv`, shared `stury:lib/codec/config`, `stury:engine`, `stury:capi` (`STURY_FORMAT_DOTENV`), `stury:stury`, and CLI (`--from dotenv|env`, `--to dotenv|env`, `fmt`, lossless byte-preserving `edit`, `check`, `diff`, `serve`), with zero-allocation streaming `validate`, partial `scan`, and single-allocation fast writing.
- Added native `ini` (`.ini`, `.cfg`) format support across `stury:formats/ini`, `stury:engine`, `stury:capi` (`STURY_FORMAT_INI`), `stury:stury`, and CLI (`--from ini|cfg`, `--to ini|cfg`, `fmt`, lossless byte-preserving `edit`, `check`, `diff`, `serve`), with single-pass direct-to-tape `build`, `[section]` merging, `#`/`;` comments, continuations, and fast unquoted/quoted writing.
- Added native `hcl` (`.hcl`, `.tf`, `.tfvars`) format support across `stury:formats/hcl`, `stury:engine`, `stury:capi` (`STURY_FORMAT_HCL`), `stury:stury`, and CLI (`--from hcl|tf|tfvars|hcl2`, `--to hcl|tf|tfvars`, `fmt`, surgical lossless block/attribute `edit`, `check`, `diff`, `serve`), with labeled block merging, repeated-block array promotion, heredocs, templates, `#`/`//`/`/* */` comments, and register-hoisted fast writing (42×–114× faster than Go `hashicorp/hcl/v2` on 2,000-resource `.tf` fixtures).

### Performance, Engine & Fixes

- Added 3-wave SIMD coarse spine parallelization for JSON5 (unquoted/single-quoted keys, mixed quotes, U+2028/U+2029 line comments, trailing commas) and unified `eval_record_batch_parallel` onto slice-partitioned worker execution, cutting `json5_logs_id` (8.0 MiB) from 36.8 ms to **4.1 ms** (`8.9×` faster `auto`, `1.8×` faster than `1T`).
- Improved HTML streaming serialization and schema/DSV/engine/render hot paths.
- Fixed columnar predicate pushdown purity, empty Arrow IPC refusal, Parquet date preservation, shell completions, C API hygiene, and Windows path handling in tests.

### Benchmarks & Reproducibility

- Added a SHA-256-pinned fixture generator and fetcher (`make bench-fixtures` / `stury-bench fixtures --check-ir` with `bench/fixtures.toml` and `bench/tools/check_ir`) so third parties can reproduce the full benchmark corpus and all 41 committed Odin probes on a fresh clone.
- Expanded `bench/peer/` to 102 full-corpus cases across 27 suites (52 self-contained synthetic cases) covering SQL, Parquet, Arrow IPC, CBOR, MessagePack, JSON5, XLSX, ODS, TSV, HCL2, INI, dotenv, XPath, JSONPath, XSD, lossless `edit`, ZSTD/Gzip streams, multi-file walking, `fmt`, `diff`, `schema infer`, and `inspect`, and added `bzip2`, `encoding`, and `xpath` Odin probes.

## 0.4.3 (2026-12-09)

### Performance & Memory

- JSON and NDJSON query execution: Darwin P-core pool sizing, pipelined chunk-scoped parallel NDJSON workers, compound `Conditional_Whole` fast-eval (`select(.a == X and .b > Y)`), native iterative `walk` and `paths`, mmap trailing zero page with progressive prefix release, parallel piped NDJSON batching, and compact `-s` NDJSON slurping.
- Streaming stdin for `stury check` and `stury fmt`: piped NDJSON, `--seq`, and plain piped JSON now stream in bounded memory (~4–12 MiB peak RSS on 190 MiB piped NDJSON vs ~212 MiB buffered), with parallel 4 MiB validation batches under `check --from ndjson` and exact cumulative line/column diagnostics.
- Reduced x86-64 AVX2 `vzeroupper` tail-call tax on short JSON tokens and eliminated `tape.Children` stack spilling.

### Parquet & Arrow Writers

- Added Zstd and Snappy Parquet page compression, Arrow IPC Zstd body compression, and compressed defaults for CLI/engine output (`--to parquet` writes Zstd + dictionary + delta + `column_orders` + DuckDB-compatible row-group `min`/`max` statistics; `--to arrow` writes LZ4_FRAME).
- Raised Parquet dictionary warmup to 4096 rows with a 1 MiB string-dictionary cap (`MAX_DICT_BYTES`) so medium-cardinality columns stay dictionary-encoded without unbounded memory on large unique strings.

### CLI, Formats & Fixes

- Hardened CLI UX, memory/depth budgets, CSV/TSV/YAML/XML/HTML/Parquet/Arrow fidelity, `--seq` framing in `fmt`, and release/packaging hygiene.
- Deduplicated shared format helpers and replaced hand-rolled utility code with Odin standard-library internals.

## 0.4.2 (2026-12-09)

### Structural Lossless Edits

- YAML sequence reorders (`reverse`, `sort_by`) and deletions (`del(.items[0])`) preserve, move, or remove attached comments cleanly.
- Key renames (`with_entries`) emit rename edits that preserve XML/HTML sibling ordering and YAML/JSONC/TOML leading and inline comments.
- Deleting or renaming anchored YAML nodes with live aliases returns an explicit reflow error by default, and unshares aliases or transfers `&anchor` under `--reflow`.
- `--patch` (RFC 6902) and `--merge-patch` (RFC 7396) process multi-document YAML streams record-by-record.
- TOML table insertions trim trailing blank-line separators so added keys neither glue onto the next `[header]` nor leave extra blank lines.

### Query Engines & Schema

- SQL: added `PERCENT_RANK()` and `CUME_DIST()` window functions, `INTERSECT [ALL|DISTINCT]` and `EXCEPT [ALL|DISTINCT]` set operations (with standard precedence, multiset semantics, and `NULL == NULL`), and clearer function-name and arity error messages.
- JSON Schema: fixed a false negative when `uniqueItems` was combined with scalar `enum` or `const` inside factored array validation.
- jq: fixed 4-digit zero-padding for sub-1000 and negative years in `%Y`, `%F`, `%G`, `todate`, and `todateiso8601` to match `jq 1.8.2`.

### CLI & Diagnostics

- `stury serve` rejects duplicate JSON request fields (`INVALID_REQUEST`).
- Decoupled `--no-ignore` from `[files].exclude` so configured project excludes remain active unless overridden.
- `--redact` scrubs overlapping diagnostic snippets (failing closed on parse errors) so redacted values do not leak into sibling errors.
- `--report problem` eliminates duplicate empty truncated records under `--max-errors`; JSON report summaries include `omitted_errors` and `"truncated": true`.

### Internals, Performance & Docs

- Simplified and fixed bugs across `stury:lib/core/tape`, `stury:lib/base/regex`, `stury:lib/base/zstd`, `stury:lib/base/bzip2`, and `stury:lib/base/encoding` (64 B zero-padding `Children`, faster x86-64 `element`, tabular CSV reads, wide-object indexing, and random offset-to-place lookups).
- Reorganized source packages under `src/`, fixed Windows manifest and build-tag test filtering, updated CLI/install/schema/benchmark documentation, and added `SECURITY.md` and `CONTRIBUTING.md`.

## 0.4.1 (2026-12-08)

### Query Engines (SQL, XPath, CSS)

- SQL analytics extensions: window functions (`OVER` with `PARTITION BY`, `ORDER BY`, `ROWS`/`RANGE` frames, `ROW_NUMBER`, `RANK`, `DENSE_RANK`, `NTILE`, `LAG`, `LEAD`, `FIRST_VALUE`, `LAST_VALUE`, `NTH_VALUE`, and windowed aggregates), `PIVOT` / `UNPIVOT`, `DESCRIBE` / `SUMMARIZE`, scalar/`IN`/`EXISTS` (including correlated) subqueries, and `WITH RECURSIVE` CTEs.
- New W3C XPath 1.0 engine (`stury:xpath`, `--xpath` and `~xpath(...)` embedded queries) with all 13 axes, reverse-axis predicates, namespace bindings, HTML case-folding, and core XPath 1.0 functions.
- `pup`-style trailing CSS display functions (`json{}`, `text{}`, `attr{name}`, `html{}`) in `stury:lib/ops/css` and `--css`.

### Formats, Inspection, Rewriting & Compression

- New `stury inspect` subcommand for schema, metadata, row-group, and sheet inspection across Parquet, Arrow, XLSX/ODS, and structured inputs.
- Nested Parquet writing (`Struct`, `List`, `Map` schema inference and validation with iterative Dremel shredding across serial and parallel RowGroup writers).
- Streaming HTML rewriter (`stury:html`, C ABI `capi/capi_rewrite.odin`) over WHATWG tokenization and single-pass CSS selectors, passing untouched tokens through verbatim.
- W3C XInclude 1.0 expansion (`xml/xinclude.odin`, `--xinclude`).
- Pure-Odin RFC 8878 Zstandard encoder (`stury:lib/base/zstd`, levels 1–9, optional dictionary and XXH64 checksum; C ABI `capi/capi_zstd.odin`), Bzip2 decoder (`stury:lib/base/bzip2`), XZ/LZMA2 decompression via Odin's `core:compress/xz`, non-UTF-8 input transcoding (`stury:lib/base/encoding`), and streaming output compression (`engine/compress.odin`: gzip, zstd, lz4).

### Packaging & Distribution

- Static Linux `musl` release binaries (`linux-amd64-musl`, `linux-arm64-musl`), `musllinux_1_2` PyPI wheels, native Linux `.deb`/`.rpm`/`.apk` packages via nFPM, multi-arch `scratch` OCI images (`Dockerfile` / `ghcr.io/filip-41/stury`), Nix `flake.nix`, `mise`/`asdf` integration, AUR/Scoop/winget manifest generators, auto-installing `pre-commit` hooks (`pyproject.toml`), and installation guide (`docs/install.md`).

### Fixes & Internals

- CLI, format, SQL, diff, and DSV execution fixes; W3C XML conformance improvements.
- Simplified `stury:lib/base/kernel` and `stury:lib/base/spell` primitives packages (fixing a 128-bit number-hash reduction edge case and tightening decimal/date/UTF-8 handling, with faster short-number and entity parsing).

## 0.4.0 (2026-12-07)

### Formats & Compression

- New `stury:arrow` package for Apache Arrow IPC file and stream formats (`--from arrow`, `--to arrow`, `.arrow`/`.ipc`/`.feather`), with column-pruned record scans and column-major tabular writes.
- New `stury:parquet` package for Apache Parquet (`--from parquet`, `--to parquet`, `.parquet`), supporting V1/V2 data pages (`DELTA_BYTE_ARRAY`, `BYTE_STREAM_SPLIT`), parallel RowGroup validate/scan/build/write, column pruning, and RowGroup filter pushdown.
- New `stury:sheet` package for Excel (`.xlsx`) and OpenDocument Spreadsheet (`.ods`) workbooks (`--from xlsx|ods`, `--sheet NAME|IDX`, `--all-sheets`).
- New YAML 1.1 dialect (`--yaml-schema 1.1`) supporting YAML 1.1 booleans, sexagesimals/octals, timestamps, and merge keys.
- New freestanding `stury:lib/base/zstd` decoder and transparent `.zst` (Zstandard) + `.gz` (gzip) decompression integrated directly into `stury:engine` across CLI, library, and C ABI.
- Streaming HTML tree builder and validator with frontier node recycling and bounded peak memory.

### Query Engines (SQL, jq, JSONPath)

- New stateless SQL query frontend (`stury:sql`, `--sql`): `SELECT`, `WHERE`, `JOIN` (`INNER`/`LEFT`/`RIGHT`/`FULL`/`CROSS`), `GROUP BY`/`HAVING`, `ORDER BY` (with bounded top-K heap), `LIMIT`/`OFFSET`, `DISTINCT`, `WITH` CTEs, `UNNEST`, `LATERAL`, quoted file URI table sources (`FROM 'data.ndjson'`), `MEDIAN` (fast `f64` introselect with exact `Big`/wide-`i64` spill and parallel map-reduce), and `UNION` / `UNION ALL` (streaming early `LIMIT` short-circuit, static `max_records` cap pushdown, parallel slab-backed aux loading, and zero-clone deduplication).
- Cross-language embedded queries (`~jq(...)`, `~jsonpath(...)`, `~css(...)`) allowing SQL, jq, JSONPath, and CSS selectors to compose in one query.
- Parallel algebraic `GROUP BY` map-reduce, parallel top-K `ORDER BY ... LIMIT`, and wave-parallel `LIMIT` execution across framed and columnar inputs.
- Native jq series and streaming builtins: `windows/1`, `windows/2`, `moving_avg/1`, `moving_avg/2`, `deltas/0`, and `deltas/1` (array fast paths + VM generator frames with sliding sums and lazy ring buffers).
- Attribute fact provenance tracking for `--where` and jq `where`.

### Schemas, Models & Edits

- New `stury:lib/schema/xsd` package for XML Schema (`.xsd`) and DTD (`.dtd` / internal `DOCTYPE`) compilation, typed XML attribute validation, and `.&attr` filter checking across `check`, `schema`, and `diff`.
- Streaming and one-shot partial input decoding in `stury:lib/schema/model` and `stury:json`.
- Lossless edit improvements: TOML dotted-key emission when reordering dotted/implicit tables, YAML head-comment preservation on multiline flow reorders, combined YAML block delete + reorder without reflow, and compatible spelling style preservation on updated values.

### Command Line, C ABI & Ecosystem

- Project configuration (`stury.toml` / `.stury.toml`) with policy cascades, `stury config`, and JSON Schema (`docs/schemas/stury.schema.json`).
- Persistent NDJSON Unix-socket server (`stury serve --socket PATH`) for low-latency repeated queries, checks, formats, and edits.
- Reservoir sampling via `--sample N` (with optional `--seed N`), using Li's Algorithm L with raw-byte SIMD newline skipping on mmap files and O(k)-memory streaming on pipes.
- Opt-in lenient JSON/JSONC non-finite numbers (`--non-finite` / `non_finite` config key) and `--no-file-refs` to disable SQL quoted file URI loads.
- CLI UX & diagnostics: `stury help [subcommand [schema_verb]]`, per-flag `--help` generated from the completion registry, `"did you mean"` typo suggestions, source diagnostic snippets, TTY hint recommending `--infer` when comparing CSV/TSV fields to numeric literals, and shell completions (`stury completions bash|zsh|fish`).
- CI/CD integrations: official GitHub Action (`action.yml`), `.pre-commit-hooks.yaml`, CI report formats (`github`, `sarif`, `gitlab`, `junit`, `json`, `problem`), check baselines (`--baseline` / `--update-baseline`), `fmt --diff`, parallel multi-file `check`/`fmt`/`--each`, SQL `--follow`, and `--slurp` with `--sql`.
- Stateless SQL compilation and evaluation exposed in the C ABI (`stury_sql_t` in `capi/stury.h`).
- Browser playground (WASM) and freestanding WASI CLI build (`build/stury.wasm`).
- SLSA build provenance attestations (`actions/attest-build-provenance`) added to `.github/workflows/release.yml`.

## 0.3.0 (2026-12-02)

### Library & Architecture

- Single tape representation (`stury:lib/core/tape`): every format builds one concrete, non-generic `Document` that
  shares readers, demand-driven partial scans (`find` and `scan`), sparse byte-preserving edit overlays
  (`stury:lib/ops/edit`), structural and fact diffs (`stury:lib/ops/diff`), CSS selection (`stury:lib/ops/css`), and
  streaming typed `unmarshal`/`marshal` (`stury:lib/ops/typed`).
- `stury:stury` facade and `stury:engine` format registry for dynamic dispatch across formats, path and content
  detection, and streaming cross-format conversion (`stury.format`, `stury.write`, `stury.commit`). Per-format packages
  (`stury:json`, `stury:dsv`, `stury:toml`, `stury:yaml`, `stury:xml`, `stury:html`, `stury:cbor`, `stury:msgpack`)
  stay individually dead-strippable.
- Additional `stury:stury` entry points: versioned model migrations (`Migration_Plan`, `migrate_document`,
  `versioned_load_document`, `check_schema_compat`), named schema validators (`x-stury-validators`,
  `Validator_Registry`), RFC 6902 JSON Patch (`patch_apply`) and RFC 7396 JSON Merge Patch (`merge_patch_apply`,
  `merge_patch_diff`), SQL DDL `Table_Meta` extraction (`schema_compile_ddl_with_meta`), overlay `rename_member` and
  `reconcile_edit_document`, query routing `explain` and plan pins, cooperative jq cancellation
  (`Jq_Run_Options.cancel`), and multi-source joins (`load_aux_sources`, `execute_with_sources`, `hash_join`).
- Exact integers past 2^53: integer arithmetic stays exact while preserving verbatim input number spellings across
  formats (non-integer decimals use IEEE 754 `f64`).
- New `stury:msgpack` package for MessagePack (`msgpack` and `msgpack:compact`), with concatenated record streams,
  demand-driven scans, typed `unmarshal`/`marshal`, streaming schema checks, and byte-preserving edits.
- New query packages `stury:jq`, `stury:jsonpath` (RFC 9535 JSONPath with normalized paths and filter expressions), and
  the shared planner and evaluator in `stury:lib/query`.
- New `stury:lib/schema/ddl` compiler (`stury.schema_compile_ddl`) turning SQL `CREATE TABLE` definitions into compiled
  schema plans, alongside `stury:lib/schema/{rules,check,model,schema}`.
- New `stury:render` package for aligned plain-text tables and GitHub-Flavored Markdown tables.
- C99/C11/C++11 ABI (`capi/stury.h`, `libstury`) with no global mutable state: 32-symbol versioned SONAME /
  `install_name` export surface (`stury_*` only), caller-owned arenas, resource budgets, multi-format validation,
  build, write, conversion, JSON Schema checks, RFC 6901 overlay edits (including `/a/-` array append), and
  callback-based jq and JSONPath evaluation, tested from C, C++, Python `ctypes`, and Clang ASan.
- Freestanding `wasm32` (SIMD128 and tail-call) support across core, format, query, and schema packages, with no global
  mutable state, no `core:os`, no `core:mem/virtual`, and no `context.temp_allocator`.
- Resource budgets (`tape.Budget`: depth, nodes, memory, steps, and entity/alias expansion) enforced across walks,
  builds, queries, and schema checks.
- Package reorganization: core packages move under `stury:lib/base/{kernel,spell,regex}`,
  `stury:lib/core/{tape,hook}`, `stury:lib/ops/{build,write,edit,diff,css,typed}`, `stury:lib/query`, and
  `stury:lib/schema/{rules,check,model,schema,ddl}`.

### Command line

- MessagePack support (`--from msgpack`, `--to msgpack`, `--to msgpack:compact`, `.msgpack` and `.mpk` auto-detection),
  plain delimited DSV (`--from plain`, `.dsv`), and transparent `.gz` gzip input decompression (files and stdin,
  including multi-member streams, bounded by `--max-memory`).
- RFC 9535 JSONPath queries via `--jsonpath` (historical alias `--path` was removed in 0.4.0).
- Multi-source joins via `--with NAME=[FORMAT:]PATH`, RFC 6901 redaction via `--redact /ptr`, source-location and
  normalized-path provenance via `--where`, and deterministic query plan pinning via `--plan-out` and `--plan-file`.
- Tabular rendering via `--to table` and `--to markdown` (alias `--to md`).
- Schema and diff additions: `check --report lines|basic|problem` (RFC 9457 Problem Details), `schema check`,
  `schema diff` (implies `--schema`), `schema odin` (historical alias `schema gen` was removed in 0.4.0), and `diff --shape`, `--patch` (RFC 6902),
  `--merge-patch` (RFC 7396), `--json`, `--facts`, `--key`, `--set`, and `--position`.
- Overlay-backed `edit` adds `--patch FILE` (RFC 6902), `--merge-patch FILE` (RFC 7396), and `--reflow` alongside
  `--diff`, `--check`, and `--in-place`, and supports XML and HTML element reordering, YAML anchored node edits when
  aliases are updated or removed, and multi-section TOML removals.
- Additional format and safety controls: `--xml-arrays auto|always|schema`, `--yaml-schema core|json|failsafe`,
  `--merge-keys`, `--alias-limit` (removed in 0.4.0; replaced by `--expansion-limit`), `--max-memory`, `--max-steps`, `--max-nodes`, `--expansion-limit`, `--skip-bad`,
  `--quarantine`, `--each`, and `--no-filename`.
- Breaking changes (pre-1.0): `--attributes` is removed in favor of `.&NAME` attribute facts; `--from toml` and `.toml`
  default to TOML 1.1 (use `toml:1.0` / `toml1.0` for TOML 1.0).

### Performance

- Faster single-pass JSON DOM builds, streaming JSON Schema validation (verdict and all-errors), model load and dump,
  typed `unmarshal`/`marshal`, and byte-preserving edits across JSON, DSV, TOML, YAML, XML, HTML, CBOR, and
  MessagePack.
- Parallel multi-threaded execution for DSV, NDJSON, JSONC, XML, and CBOR/MessagePack pipelines, and 1.5 ms `--version`
  startup (warmed).
- The v1 AVX-512 VBMI2 `vpcompressb` compact-write path from 0.2.0 is not included in 0.3.0.

## 0.2.1 (2026-11-18)

### Install

- Each release carries a Windows amd64 build, `stury-VERSION-windows-amd64.zip`.
- The command line installs from PyPI on macOS, Linux and Windows (`uv tool install stury`, `pipx install stury`, or
  `uvx stury` to run it once).
- The command line installs from a Homebrew tap on macOS and Linux (`brew install filip-41/tap/stury`), with its
  manual page.

### Command line

- On Windows the command line maps the files it reads, as on darwin and linux, and takes its process heap from the
  segment heap.

## 0.2.0 (2026-11-18)

### Library

- New format packages `toml` (TOML 1.0 and 1.1), `yaml` (YAML 1.2, core schema), `xml` (XML 1.0 with namespaces and the
  internal subset), `html` (the WHATWG tokenizer, tree builder and serializer) and `cbor` (RFC 8949, with
  preferred, deterministic and length-first specs). Each has the same `validate`, `build`, `find`, `scan`, `query`,
  `unmarshal`, `marshal` and edit calls as `json` and `dsv`, and edits keep every byte they do not target.
- Facts carry across formats: comments, YAML tags, anchors and styles, TOML datetimes and number forms, XML and HTML
  attributes and namespaces, CBOR tags and byte strings. A conversion writes a fact where the output holds it, and a
  comment keeps one place in every format.
- `core/model` loads and dumps Odin structs under a registry of rules (tags, defaults, validators, hooks, unions,
  `patch`), judged with the same error kinds as a JSON Schema. `core/schema` compiles and binds JSON Schema drafts 4, 6,
  7, 2019-09 and 2020-12, and infers, samples, compares and converts through a schema and writes a description as
  Odin types (`schema.write_odin`).
- `core/diff` tells the changes between two values, with keys, sets and facts. `core/css` matches CSS selectors
  over XML and HTML. `core/regex` is an Oniguruma and ECMA regex engine with Unicode 17 tables.
- Every call that fails returns `core.Error`, one union that `core.render` writes. A refusal names the type wanted and the
  value found, and a writer's refusal names its reason in the format's words.
- A format package takes its spec in `format`, as `json.format(src, .Json5)`, and forwards `comment`, `end_record`,
  `reorder` and `set_facts`. The edit list's setter is `write.set_node` in every format.
- `core/records` reads and writes records of every format, into documents or typed values, including CSV and TSV
  through `records.Writer` with `Write_Options.grow_header`, and reads the records under a path of keys with `.Entries`.
- A repeated key follows one `dups` field of the read's options in every format.
- A hex, octal or binary integer, or one with underscores, compares equal to its decimal.
- JSON's walk passes its state in registers between states, a compact write drops blanks with `vpcompressb` on an
  Intel CPU with AVX512-VBMI2, and a map of 1024 keys or more is written sorted by a radix sort.
- `unmarshal` of TOML, and of YAML whose members read from their tokens alone, builds no document. A TOML path read
  under `stop_early` parses only the statements its answer needs.
- A TOML or XML build walks its text once. A TOML table tree keeps its comments apart, and an HTML tree grows in chunks
  that are never copied, so both builds hold less memory.
- A typed TOML write lays out its tables in one pass and writes a bare key bare, and a typed XML write writes its
  elements with no value built in between.
- A document read from CBOR, YAML, XML or TOML is written without examining again what its read already judged: a CBOR
  string or small integer, a YAML plain or single-quoted scalar and a TOML basic string are copied as they were read.
  A TOML basic string keeps its escapes, as a JSON string does, unless `respell_strings` or `ascii` is set.
- An HTML write and an HTML edit check what they wrote by comparing the tree it reads back, with no second write.
- A query over a built document stops reading an array once the element or the first key its step picks has passed.
- `records.validate` reads a YAML stream or a CBOR sequence in pieces on threads, and a CBOR sequence's items are
  judged by the walk that frames them.
- A JSON Schema whose `anyOf`, `oneOf`, `not` or `if` arms read only member names and those members' own values is
  judged with no branch run for them, and `unevaluatedProperties` beside such arms is settled when the schema compiles.
- A buffer output starts at 1 KiB, and a compact write reserves no room for line breaks, so many small writes into one
  arena hold less memory.

### Command line

- Reads and writes TOML, YAML, XML, HTML, CBOR and JSON5 as well as JSON, JSONC, NDJSON, CSV and TSV. `--from` and `--to`
  take a spec after a colon (`toml:1.0`, `html:fragment`, `cbor:deterministic`). Without `--from`, the extension of the
  named files picks the format.
- `fmt` converts between formats and keeps comments, number spellings, tags, directives and layout where the output has
  them. It refuses with exit 5 a value its output cannot hold and says why.
- `edit` applies a jq filter to a text and keeps every byte the filter does not change, in every format. `--diff` tells
  the changes, per document for a YAML stream.
- `.@comment`, `.@comment_inline`, `.@comment_foot`, `.@style`, `.@tag`, `.@directives` and `.&NAME` read and write
  facts and attributes, and `.@(name)` and `.&[name]` take a computed name. A step that names an unknown fact is an
  error.
- `css(selector)` selects the elements of an XML or HTML input.
- `--attributes` reads each attribute of an XML or HTML element as its member `@NAME`, and writes such a member back
  as an attribute.
- `check --schema FILE` judges each input against a JSON Schema and tells every failure. `check --filter F --schema S`
  types a filter against the schema of its inputs. `--schema-draft` names the draft of a schema with no `$schema`.
- `diff` tells what differs between two inputs, two schemas (`--compat`) or a schema and data.
- `schema infer`, `schema sample` and `schema gen` (renamed to `schema odin` in 0.3.0; `gen` alias removed in 0.4.0) write a JSON Schema from inputs, values that pass a schema, and the
  Odin types a model reads its values with.
- `--stream` reads every format, and `--seq` reads JSONC and JSON5 records. `--to json5` is accepted, and `fmt`
  reads and writes JSON5 with `--check` and `--in-place`.
- A YAML integer past 64 bits, a TOML number with underscores and a JSON5 number with a sign or a lone point read and
  convert by their value and keep their spelling where the output has it.

## 0.1.1 (2026-11-05)

The `v0.1.0` tag built no artifacts, because its release workflow ran the smoke script directly and the script fails the
cases `cmd/stury/test/smoke.floor` recorded as known. This release uses the same floor. It is the library of `v0.1.0`.

The library and the command line are rebuilt on one interface for every format. It builds with Odin `dev-2026-11` or
later and targets 64-bit little-endian systems, darwin and linux on amd64 and arm64, and the command line builds on
Windows too.

- `stury:csv` becomes `stury:dsv`, which reads `Csv`, `Tsv` and `Plain` text. Every format call takes its `Spec`, and each
  package has one `Options` struct for the walk, including `tolerate`.
- What a caller uses across formats lives in `core`: documents, readers, paths, edits, `Write_Options` and errors. `json`
  and `dsv` give each format's `validate`, `build`, `find`, `scan`, `set`, `unmarshal` and `marshal`.
- Errors are values with a `kind`, and `core.render` writes any of them as `line:col: message`.
- `core/records` reads and writes records one at a time from memory or a stream, and `host.Pool` lends threads to
  `records.each`. A typed read takes an explicit plan, with no global cache.
- Comments are facts on a node, read and edited through `core`.
- `--explain` writes the filter's plan and what the run did to stderr. `--follow` answers the records of a file as it
  grows. `--from json5` reads JSON5 in filters, `fmt` and `check`. `check` validates a large root array on the pool.
- A number keeps any exponent, and `--max-depth` takes up to 1048576. `--stream` gives the events of a faulty text
  before its fault, as jq does. On macOS a pipe named as a path is read wherever a file is.

## 0.0.3 (2026-10-26)

- Each format exports `CAPABILITIES`, which names the write options its writer honours. One `Read_Opts` per format,
  and one read error type for `scan`, `find` and `build`.
- CSV decodes a stream one record at a time, lists every refused record, and answers paths as JSON does.
- A tag flag that is unknown or unspellable, an unsorted edit list and a non-finite number in `marshal` are refused
  instead of misread.
- `stury fmt` formats or transcodes files, keeping every number, string, key and comment as written, with `--check`
  and `--in-place`. `--csv`, `--tsv`, `--ndjson` and `--jsonc` are replaced by `--from` and `--to`.
- Windows reads filter arguments as UTF-8 and takes an absolute `-L` path.

## 0.0.2 (2026-10-24)

Adds the CSV and TSV codec (now `dsv`), the shared `core` package and the command line's `--from` and `--to`.

- CSV: `validate` and `records` check RFC 4180 text, `unmarshal` and `marshal` read and write lists of structs,
  `build` and `find` answer paths, and edits keep every other byte. Dialects set the delimiter, quoting, escapes and
  comment byte, and `Strictness` and `Limits` bound a read.
- `core` holds what the formats share: strictness, paths, duplicate-key policy, hooks, errors and the spelling of
  numbers.
- The command line reads and writes CSV and TSV (`--to csv`, `--grow-header`), prints CSV straight from the cells of a
  filter that only selects columns, and `stury check` takes `--from`.
- `@tsv`, `@csv` and `@sh` write a NUL as `\0`, and `@csv` and `@tsv` write NaN as an empty cell, as jq does.

## 0.0.1 (2026-10-22)

The first release. It builds with Odin `dev-2026-10` and targets 64-bit little-endian systems, darwin and linux on amd64
and arm64.

- `stury:json`: validation against RFC 8259 without allocating, path queries that read no more than they need, parsed
  documents, typed `unmarshal` and `marshal` of Odin structs, byte-preserving edits (`set`, `insert`, `remove`,
  `splice`), NDJSON and RFC 7464 records, and JSONC with its comments.
- `stury:host` lends threads to parallel validation and per-record work. The library starts no thread of its own.
- The command line runs jq 1.8.2's language with its answers and exit codes, modules, every option but `--run-tests`,
  `--seq`, `--stream`, colours and Oniguruma-syntax regular expressions on its own engine. `docs/cli.md` lists where
  stury answers differently.
- `--ndjson`, `--jsonc`, `--max-depth N` and `stury check` are new. `--jsonc` output keeps the comments of values
  taken unchanged from the input and `.@comment`, `.@comment_inline` and `.@comment_foot` read them.
- Large inputs are read and printed on several threads, and filters that recurse in tail position use constant memory.
