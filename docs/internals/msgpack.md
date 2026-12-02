# MessagePack (`msgpack`)

`msgpack` implements the MessagePack binary serialization specification (`.Msgpack`) and a canonical shortest-encoding
profile (`.Compact`) on the shared `tape`/`hook` interface. It imports only layers below `lib/query`, keeps no global
or thread state, and builds for freestanding `wasm32` (with `tail-call`).

## Walk and Specs (`walk.odin`, `compact.odin`, `faults.odin`, `format.odin`)

The walk is an iterative, zero-recursion loop specialized at compile time over `$S: Spec` (`.Msgpack`, `.Compact`),
hook type `$H`, `$LAX` (step budgets and streaming pieces), hook capabilities `$C`, and `$on`. `WALK_LEVELS` (1,024)
open-container frames live on the stack and spill to `w.allocator` via `hook.deepen`; each `Level` packs remaining
child/key slots in bits `0..55` and `FLAG_OBJECT` in bit `62`.

- **Byte classification (`walk.odin`):** A 256-entry `CLASS` table maps every MessagePack lead byte to its token
  class (`Fixint`, `Fixmap`, `Fixarray`, `Fixstr`, `Nil`, `Reserved` `0xc1`, `False`, `True`, `Bin_N`, `Ext_N`,
  `Float`, `Uint_N`, `Int_N`, `Fixext`, `Str_N`, `Container_N`), argument width, and `KEY_OK` bit.
- **UTF-8 and map keys:** `str` items validate UTF-8 via `spell.ascii_16` / `spell.text_scan` unless `.Invalid_Utf8` is
  tolerated (in which case `SPELLING_LAX` marks the token so `text.odin` replaces invalid sequences with U+FFFD).
  Only integer (`Fixint`, `Uint_N`, `Int_N`), string (`Fixstr`, `Str_N`), and binary (`Bin_N`) map keys are accepted
  (`KEY_OK` in `CLASS`); `nil`, booleans, floats, `ext`/`fixext` (including timestamps), and array/map containers are
  rejected with `.Bad_Char` (`.Bad_Key`), while reserved byte `0xc1` fails with `.Reserved_Type`. Accepted non-string
  keys are normalized on demand through `text.odin` (decimal digits for integers, base64 for binary keys).
- **Canonical `.Compact` checks (`compact.odin`):** Enforces shortest integer/string/bin/ext/array/map headers,
  shortest float32 when lossless (`double_fits_single`), and shortest timestamp representation (`ext -1` 32/64/96-bit).
- **Timestamps and `ext` (`walk.odin`, `spelling.odin`, `msgpack.odin`):**
  - Every `ext` header emits a `.Tag_Number` fact carrying the signed `i8` type via `tape.tag_number_marks`.
  - General `ext` payloads emit `.Bytes` with `spelling = STR_EXT` (`1 << 14`).
  - Timestamp `ext -1` payloads validate 4/8/12-byte lengths and `nsec < 1_000_000_000`, emit `.String` with
    `SPELLING_DECODE | SPELLING_LAX | tape.date_bits(.Datetime)` (omitting `STR_EXT` so `tape.date_kind` reads
    `.Datetime`), and `mark_dates` sets `.Dates` on returned documents (plus `.Tag` in `doc.present` when any
    timestamp fact is present).
  - `bounds(src, t)` inspects only `t.kind` and `t.spelling` (never dereferencing `src`), returning `(0, 0)` for
    non-string/bytes or timestamp nodes and `(head_of_spelling(t.spelling), 0)` for plain `str`/`bin`/`ext` spans so
    container headers never overlap fact spans.

## Streaming Pieces, Parallel Builds, and Records

- **Streaming pieces (`pieces.odin`, `piece_reads.odin`, `protocol.odin`):** Feeds arbitrary `io.Reader` chunks
  through a growing sliding window so items split across chunk boundaries are parsed without materializing the full
  input stream.
- **Parallel builds & unmarshal (`plan.odin`, `parallel.odin`):** Because MessagePack containers are definite-length,
  `plan.odin` scans top-level containers to partition large arrays/maps into independent byte slices, builds segments
  in parallel across `opts.runner` threads, and joins them via `build.segments_join`. `unmarshal_parallel` splits
  top-level arrays through `typed.read_parallel_spine`.
- **Records (`records.odin`, `records_parallel.odin`):** Supports `.Concatenated` streams of back-to-back MessagePack
  items and `.Elements` / `.Members` iteration over a root container, with `records_validate`, `records_build`,
  `records_find`, `records_scan`, and `records_skip`. Above `tape.PARALLEL_RECORDS_FROM`, `records_parallel.odin`
  speculatively probes item boundaries across `Options.runner` workers and falls back serially on any `astray` chunk.

## Reading, Writing, Direct Marshaling, and Model

- **Numbers and text (`numbers.odin`, `number_text.odin`, `text.odin`):** `number_in_place` decodes fixints,
  big-endian `int`/`uint` widths, and IEEE binary32/binary64 floats directly from wire bytes. `number_text.odin`
  formats integer/float number tokens and Timestamp `ext -1` payloads on demand using `spell.put_i64`, `spell.put_u64`,
  `spell.float64_text`, and `timestamp_text`. `text.odin` implements `text_decoded`, `same_text`, and `key_hash` for
  strings (including tolerated UTF-8), base64-encoded `.Bytes` keys, decimal integer keys, and timestamps.
- **Document & token writers (`write.odin`, `token_writer.odin`):**
  - `write` / `write_to` copy untouched MessagePack documents verbatim when `.Compact` compatibility and flags allow,
    and otherwise walk `write.Tree` emitting canonical shortest headers, converting foreign `date_kind(.Datetime)` /
    `"datetime"` / `"!!timestamp"` / numeric tag `0`/`1` values into Timestamp `ext -1`, and tracking dropped facts.
  - `Writer` (`token_writer.odin`) buffers tokens (plus `bytes`, `ext`, `timestamp`, `tag`, `put`) to compute exact
    definite-length container counts before flushing to `write.Out`.
- **Direct typed marshal (`marshal.odin`, `unmarshal.odin`):**
  - `plan_make` defaults `Plan_Options.keys = msgpack_key`, pre-encoding valid UTF-8 struct keys up to 248 bytes as
    `fixstr`/`str 8` + bytes inside `Plan.strings`.
  - `marshal` / `marshal_to` drive `typed.marshal_direct` with `NEEDS_COUNT = true`, `USE_PREENCODED_KEYS = true`,
    `HAS_STRUCT_PREP = false`, and `MP_SLOP = 512`, emitting wire bytes directly into `write.Out` with an OOM scratch
    fallback (`oom_scratch`), SIMD/SWAR single-pass inline ASCII copy (`MP_INLINE_STR_MAX = 192`), and `put_rare` for
    `u64`, `f32`, `time.Time` (`ext -1`), and integer map keys.
- **Schema & model (`check.odin`, `model.odin`):** `check` validates a stream directly against a compiled schema
  (`schema_check.check_stream`). `load` streams tokens directly into a compiled `model.Model` via
  `model.load_stream_raw` with zero intermediate `tape.Document`. Without `sort_keys` and at `tape.ROOT`, `dump` /
  `dump_to` write canonical shortest MessagePack directly into the output buffer via `dump_raw` /
  `model.dump_direct_raw`; `sort_keys` and non-root nodes delegate to `model.dump` / `model.dump_stream` with
  `msgpack.write` / `msgpack.write_to`.

## Byte-Preserving Edits (`edit.odin`)

`commit` and `commit_document` splice minimal byte replacements into untouched MessagePack spans while recomputing
definite-length headers only along modified ancestor containers. Supports `.Tag_Number` (`ext` type `-128..127`) and
`.Tag` (`"datetime"` / `"!!timestamp"`) overrides, foreign decoded `.Bytes` sources, duplicate-key checks, and both
`.Msgpack` and `.Compact` target specs.

## Key Files and Testing

- **Public entry & metadata:** `api.odin`, `msgpack.odin`, `format.odin`, `spelling.odin`, `faults.odin`.
- **Walk & wire codecs:** `walk.odin`, `compact.odin`, `numbers.odin`, `number_text.odin`, `text.odin`.
- **Streaming, parallel, records:** `pieces.odin`, `piece_reads.odin`, `protocol.odin`, `plan.odin`, `parallel.odin`,
  `records.odin`, `records_parallel.odin`.
- **Write, typed, schema, edit:** `write.odin`, `token_writer.odin`, `marshal.odin`, `unmarshal.odin`, `check.odin`,
  `model.odin`, `edit.odin`.
- **Tests & probes:** `msgpack/test/` (agreement laws, wire/compact rules, UTF-8, keys, pieces, parallel, records,
  write, marshal, model, check, edit), `msgpack/test/deep/` (100,000-level 1 MiB stack tests),
  `test/probes/wasm_msgpack/` (freestanding Wasm32 runtime probe), and `bench/probes/msgpack/`.
