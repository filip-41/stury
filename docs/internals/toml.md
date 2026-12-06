# TOML 1.0 and 1.1 (`toml`)

`toml` implements TOML 1.0 (`.Toml_1_0`) and TOML 1.1 (`.Toml_1_1`, adding `\e`/`\xHH` escapes, optional seconds in times, and multiline/trailing-comma inline tables) on the shared `tape`/`hook` interface (`engine`, `stury`, and `capi` default `"toml"` and `.toml` to `.Toml_1_1`). It imports only layers below `lib/query`, holds no mutable global or thread state, builds freestanding on `wasm32` (with `tail-call`), and provides SWAR fallbacks when `kernel.NO_SIMD` is set.

## Parsing and Table Tree

Files: `parse.odin`, `parse_value.odin`, `tree.odin`, `tree_insert.odin`, `strings.odin`, `numbers.odin`, `datetime.odin`.

Because TOML allows a table's members to appear across disjoint headers (`[a.b]` before `[a]`) and dotted keys, `Parser` reads statements into an explicit `Table_Tree` before emitting tokens in document order (the order each table and key is first named).

- **`tree.odin` and `tree_insert.odin`:** Flat `Table_Node` array rooted at node 0 with an explicit depth limit (`max_depth`) and sibling lists per table. Tables with up to `INDEXED_AFTER` (16) children scan linearly; wider tables spill into one shared open-addressed hash table (`Table_Tree.index`) keyed by `(parent, name)`. Comments live out-of-line in `Table_Tree.comments` and `Table_Tree.notes` (`Table_Node.notes == 0` for uncommented nodes).
- **`parse.odin` and `parse_value.odin`:** Explicit container stack (`Parser.stack`) parses arbitrarily nested arrays and inline tables without call-stack recursion. `key_value` and `next_member` take a direct single-key fast path when `=` immediately follows the first key segment, falling back to `key_path_rest` only for dotted keys.
- **`strings.odin`:** SIMD 16-byte `plain_run` (with an 8-byte little-endian SWAR fallback under `kernel.NO_SIMD`) scans single-line basic/literal strings and comments. String and key quote styles pack into `tape.TEXT_STYLE` via `tape.text_style_bits` (`.Double`, `.Single`, `.Multiline_Double`, `.Multiline_Single`), and `bounds` returns delimiter byte counts including the trimmed newline after multiline opening quotes.
- **`numbers.odin`:** Single-pass decimal fast path in `scan_number` validates common base-10 integers (`<= 18` digits) and floats without scanning twice or using 128-bit arithmetic. Prefixed integers (`0x`, `0o`, `0b`), underscores, leading `+`, `inf`/`nan`, 19+ digit integers, and faults fall back to `scan_number_slow`. `Number_Spelling` aligns with `tape.NUMBER_HEX` (2), `tape.NUMBER_OCTAL` (3), and `tape.NUMBER_BINARY` (4), and `CAPS` advertises `.Json_Numbers` for plain decimals.
- **`datetime.odin`:** Inline `datetime_starts` fast-rejects non-dates on the leading digit and `-`/`:` separator before `scan_datetime` validates RFC 3339 / TOML dates, local dates and times, and offsets, packing `tape.Date_Kind` into `Token.spelling` via `tape.date_bits`.

## Walk, Streaming Pieces, and Records (`walk.odin`, `walk_run.odin`, `pieces.odin`, `records.odin`)

- **`walk.odin` and `walk_run.odin`:** Specialized over hook type `$H`, `$LAX` (step budgets and streaming pieces), and hook capabilities `$C`. Non-skipping hooks (`build.Builder`, `hook.No_Hooks`) parse the whole text upfront; skipping hooks (`build.Finder`, `build.Scanner` without facts) parse statement-by-statement and track `Frame.sealed` so `stop_early` answers without parsing trailing statements. In `run`, uncommented nodes (`m.notes == 0`) skip comment lookups, and non-string scalars skip quote-tail computation. `spelled_into` sets `.Styles` and `.Dates` on built documents and checks `v.spelling & tape.TEXT_STYLE == tape.STYLE_DATED` for `.Tag` presence.
- **`pieces.odin`:** Frames complete statements incrementally across windows (`statement_ends`), copying key names into `Table_Tree.names` so earlier windows can be dropped once their tokens have been emitted.
- **`records.odin`:** Supports `.Concatenated` (whole text as one record), `.Members` (table children), and `.Elements` (array children under a path), returning `tape.Bad_Option` for unsupported framings or out-of-range specs.

## Writing, Typed I/O, Schema Check, and Models

Files: `write.odin`, `write_scalars.odin`, `write_strings.odin`, `write_inline.odin`, `write_fast.odin`, `typed.odin`, `marshal.odin`, `marshal_prep.odin`, `model.odin`.

- **`write.odin`, `write_scalars.odin`, `write_strings.odin`, `write_inline.odin`, `write_fast.odin`:** Emits a table's inline key-value members before its subtables and arrays of tables using explicit `Table_Frame`, `Dotted_Frame`, and `Inline_Frame` stacks (no call-stack recursion even for 10,000+ deep dotted keys). Leaf tables with no pending subtables skip pushing a `Table_Frame`; popping a frame reclaims `Writing.pending`, `Writing.path`, and `Writing.via`. Style decisions read `tape.style(doc, at)` directly. Date-time emission checks both `tape.date_kind(doc, at)` (spelled `.Dates` docs) and explicit `.Tag` facts matching `tape.DATE_NAMES` (materialized reflow and cross-format docs), upgrading TOML 1.1 no-seconds times with `:00` when targeting `.Toml_1_0`. `spell_basic_out` centralizes SIMD/SWAR basic-string escaping for both `write` and `edit`. `Writer` (in `write.odin`) buffers tokens via `write.Tape_Writer` so keys and subtables lay out in valid TOML section order at `writer_end`.
- **`marshal.odin` and `marshal_prep.odin`:** `marshal` and `marshal_to` stream structs of scalars, inline scalar arrays, sub-structs, and non-empty arrays-of-tables directly into `write.Out` via `typed.marshal_direct` with pre-encoded `\n<name> = ` keys (`toml_key`) and single-pass SIMD/SWAR string emission (`toml_put_string_inline`), falling back to `Writer` for maps, unions, pointers, empty AoT slices, or indented output.
- **`typed.odin` and `model.odin`:** `#force_inline` spec switches preserve per-spec dead-stripping. `unmarshal` (`typed.odin`) enables `optional_seconds` for `.Toml_1_1` and decodes offset date-times into `time.Time`. `check`, `load`, and `dump` (`model.odin`) stream directly without an intermediate `tape.Document`.

## Byte-Preserving Edits

Files: `edit.odin`, `edit_compose.odin`, `edit_inline.odin`, `edit_sections.odin`, `edit_table.odin`, `edit_table_emit.odin`.

`commit` and `commit_document` splice minimal byte replacements into the source while keeping untouched sections, comments, quoting styles, and number spellings, and splice changed fragments incrementally via `walk_fragment` (`v=` wrapper).

- **`edit.odin`:** Public entry points (`edit_init`, `edit_destroy`, `commit`, `commit_document`, `walk_fragment`), spec and target validation (`Bad_Option`), budget forwarding, and `toml_spell_value` / `toml_spell_document` reusing `toml.write` and `spell_basic_out`.
- **`edit_compose.odin`:** `Section_Cx` orchestration, fast scalar replacement, fragment validation, fact and comment splicing, and `.Style` overrides via `tape.Style`.
- **`edit_inline.odin` and `edit_sections.odin`:** Section header scanning (`[a.b]`, `[[aot]]` with escaped-key normalization), multiline inline container layout detection, and inline array/table delta splicing.
- **`edit_table.odin` and `edit_table_emit.odin`:** Table, dotted-key, implicit super-table, and array-of-tables (`[[aot]]`) member collection, header and segment renaming, two-pass scoping-safe reorders, deletions, and insertions, reading base children through `edit.base_reader(cx.ov)`.

## Key Files and Testing

- **Public entry and metadata:** `api.odin`, `toml.odin`, `format.odin`, `faults.odin`.
- **Parser and walk:** `parse.odin`, `parse_value.odin`, `tree.odin`, `tree_insert.odin`, `strings.odin`, `numbers.odin`, `datetime.odin`, `walk.odin`, `walk_run.odin`, `pieces.odin`, `records.odin`.
- **Write, typed, schema, model, edit:** `write.odin`, `write_scalars.odin`, `write_strings.odin`, `write_inline.odin`, `write_fast.odin`, `typed.odin`, `marshal.odin`, `marshal_prep.odin`, `model.odin`, `edit.odin`, `edit_compose.odin`, `edit_inline.odin`, `edit_sections.odin`, `edit_table.odin`, `edit_table_emit.odin`.
- **Tests and probes:** `toml/test/` (full `toml-test` 1.0/1.1 conformance suite in `toml/test/conformance/`, agreement laws, pieces, reads, write, edit, typed, marshal, check), `toml/test/deep/` (100,000-level 1 MiB stack tests), `test/probes/wasm_toml/` (freestanding Wasm32 runtime probe), and `bench/probes/toml/`.
