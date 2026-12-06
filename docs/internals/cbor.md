# CBOR (`cbor`)

`cbor` implements RFC 8949 CBOR across four specs (`.Cbor`, `.Preferred`, `.Deterministic`, and `.Length_First`) on the shared `tape`/`hook` interface. It imports only layers below `lib/query`, holds no mutable global or thread state, builds freestanding on `wasm32`, and validates text strings with the shared SIMD UTF-8 kernels.

## Walk and Specs (`walk.odin`, `walk_tables.odin`, `protocol.odin`, `preferred.odin`, `tags.odin`, `strings.odin`)

`run` is an iterative loop specialized at compile time over `$S: Spec`, hook type `$H`, `$LAX` (step budgets and streaming windows), and hook capability set `$C`. Open containers and tags live in a stack array of `WALK_LEVELS` (1,024) `Level(S)` frames and spill to `w.allocator` via `hook.deepen` past that depth (`READ_STACK` = 48 KiB).

- **Initial-byte dispatch (`walk.odin`, `walk_tables.odin`):** A 256-entry `CLASS` table classifies each byte into 16 variants (`& 15`) for a range-check-free jump table. `read_head` decodes 1 to 9 byte big-endian heads using `^u64be` loads with `HEAD_LEN` and `ARG_SHIFT` tables.
- **Keys and tags (`tags.odin`, `preferred.odin`):** Map keys accept integers, text strings, and byte strings (byte-string keys decode as base64). Tag heads emit `.Tag_Number` facts before their content; tags 2 through 5 (bignums, decimal fractions, bigfloats) fold into a single `.Number` token with a `NUMBER_*` spelling.
- **Strict specs (`preferred.odin`):** `.Preferred` enforces shortest integer/length heads (`SHORTEST_FROM`), narrowest exact binary16/32/64 floats (`float_fault`), definite-length items, and minimal bignums. `.Deterministic` and `.Length_First` add canonical map key ordering (`keys_ordered` using `^u64be` word comparison) and canonical NaN (`f97e00`).
- **Indefinite strings (`strings.odin`):** Definite text strings validate ASCII/UTF-8 via `ascii_16` and `text_scan`. Under `.Cbor`, single-chunk indefinite strings take the `one_chunk` fast path without chunk-list state; multi-chunk strings validate chunks in `string_item` with resume offsets for windowed reads.

## Streaming Pieces, Parallel Builds, and Records

- **Streaming (`pieces.odin`, `lib/codec/binary/pieces.odin`):** Drives the `$LAX` walk across input windows, saving open frames, cut indefinite-string chunk offsets, and partial tag/container state without copying completed bytes.
- **Parallel (`plan.odin`, `parallel.odin`, `lib/codec/binary/parallel.odin`):** Splits long definite and indefinite root arrays and maps across `Runner` threads by scanning item boundaries in `plan.odin` and joining built segments via `build.segments_join`. Root-array typed reads parallelize through `typed.read_parallel_spine`.
- **Records (`records.odin`, `records_frame.odin`, `records_sync.odin`, `records_parallel.odin`, `lib/codec/binary/records.odin`):** Supports RFC 8742 concatenated CBOR sequences (`.Concatenated`) and container elements/members (`.Elements`/`.Members`) for `records_validate`, `records_find`, `records_scan`, and `records_skip`. Non-LAX `.Concatenated` streams reuse one `Walk` and level stack (`records_validate_concat`) and run whole-root scans into shared `Record_Block` chunks (`records_scan_whole_chunks`). When `Options.runner` is set above `tape.PARALLEL_RECORDS_FROM`, `records_parallel.odin` speculatively probes item seams across cache-line-isolated worker slots for parallel `records_validate`, `records_find`, and `records_scan`, verifying seam alignment and falling back serially on stray chunks so errors, counts, and budgets match serial runs.

## Reading, Writing, Marshaling, and Direct Model Support

- **Numbers and text (`numbers.odin`, `number_text.odin`, `text.odin`):** `number_value` decodes integers, widened floats, bignums, exact decimal fractions, and bigfloats into `spell.Number`. `number_in_place` inlines unsigned integers and binary64 for typed and streaming model loads. `number_text` formats exact decimal text up to `BIGNUM_BYTES_MAX` payload bytes and full 64-bit decimal fraction exponents.
- **Document writer (`write.odin`, `write_plain.odin`, `write_scalar.odin`, `write_sorted.odin`, `tokens.odin`):**
  - `verbatim_item` copies whole CBOR documents verbatim whenever the source spec already satisfies the target spec (`.Cbor`, same spec, or `.Preferred` from deterministic specs).
  - Unsorted, non-tabular, non-held writes without kept tags run `write_preorder_plain` (`write_plain.odin`), a flat preorder loop over `doc.nodes` with register-cached `(buf, p, limit)` that avoids `write.Tree` frame push/pop and `.Close` steps and copies preferred CBOR heads and strings directly.
  - Sorted (`write_sorted.odin`), tabular, held, or tagged documents walk through `write.Tree`, emitting `.Tag_Number` facts via `tape.fact_number`, `.Dates` spellings via `tape.date_kind`/`tape.DATE_NAMES`, and spellable `.Tag` text tags, while re-encoding folded CBOR numbers in strict specs.
  - `tokens.odin` implements streaming token-by-token indefinite CBOR writing with pending tags (`MAX_PENDING_TAGS`).
- **Typed reads and writes (`unmarshal.odin`, `marshal.odin`):** `plan_make` attaches `cbor_key` as `Plan_Options.keys` so `typed.plan_make` pre-encodes non-omittable UTF-8 struct keys (`<= 253` bytes) into `Plan.strings`. `marshal` and `marshal_to` drive `typed.marshal_direct` with `USE_PREENCODED_KEYS = true`, indefinite containers under `.Cbor`, definite counted containers under stricter specs, `Cbor_Prep` length-first struct sorting for `.Deterministic`/`.Length_First`, and stack-backed `oom_scratch` guards on buffer growth.
- **Schema check and model (`cbor.odin`, `model.odin`):** `check` (in `cbor.odin`) streams CBOR walks directly into `lib/schema/check`. `load` streams through `model.load_stream_raw` with `number_in_place`. `dump` and `dump_to` stream `.Cbor` root dumps through `model.dump_direct_raw` into a stack-first buffer with spill-to-heap and indefinite containers, delegating stricter specs, sorted keys, and non-root nodes to `model.dump`/`model.dump_stream` with `cbor.write`/`cbor.write_to`.

## Byte-Preserving Edits (`edit.odin`)

`commit` and `commit_document` delegate to `lib/codec/binary/compose.odin` and `edit.splice_document` with `walk_fragment`. Untouched subitems copy verbatim when the target spec permits; modified leaves re-encode via `cbor.write`, and `.Tag_Number` overrides encode non-negative tag heads while refusing negative tag numbers with `.Fact_No_Place` (`Format_Impossible`).

## Key Files and Testing

- **Public entry and metadata:** `api.odin`, `cbor.odin`, `format.odin`.
- **Walk and decoders:** `walk.odin`, `walk_tables.odin`, `protocol.odin`, `preferred.odin`, `tags.odin`, `strings.odin`, `text.odin`, `numbers.odin`, `number_text.odin`.
- **Streaming, parallel, records:** `pieces.odin`, `plan.odin`, `parallel.odin`, `records.odin`, `records_frame.odin`, `records_sync.odin`, `records_parallel.odin`, plus `lib/codec/binary/`.
- **Write, typed, schema, model, edit:** `write.odin`, `write_plain.odin`, `write_scalar.odin`, `write_sorted.odin`, `tokens.odin`, `unmarshal.odin`, `marshal.odin`, `model.odin`, `edit.odin`.
- **Tests and probes:** `cbor/test/` (RFC 8949 Appendix A vectors in `cbor/test/vectors/`, agreement laws, numbers, keys, pieces, records, parallel, write, marshal, typed, model, check, edit), `cbor/test/deep/` (100,000-level 1 MiB stack tests), `test/probes/wasm_cbor/` (freestanding Wasm32 runtime probe), and `bench/probes/cbor/`.
