# YAML 1.2 (`yaml`)

`yaml` implements YAML 1.2 (`.Yaml_1_2`) and YAML 1.2 with `<<` mapping merge keys (`.Yaml_Merge`) on the shared
`tape`/`hook` interface, with selectable Core (`.Core`), practical JSON (`.Json`), Failsafe (`.Failsafe`), and
YAML 1.1 (`.Yaml_1_1`, with YAML 1.1 booleans, legacy octal, binary, numeric underscores, `.Dates` timestamps, and
automatic `<<` merge keys) scalar-resolution dialects via `tape.Yaml_Options`. It imports only layers below `lib/query`, keeps no global or thread state,
builds for freestanding `wasm32` (with `tail-call`), and provides scalar fallbacks whenever `kernel.NO_SIMD` is set.

## Parsing, Lexing, and Resolution (`parser.odin`, `block.odin`, `flow.odin`, `scalar.odin`, `lines.odin`, `runs.odin`, `props.odin`, `resolve.odin`, `merge.odin`, `keys.odin`)

`Parser` drives an iterative state machine over stack-first block (`Parser.blocks`, `INLINE_BLOCKS = 16`) and flow
(`Parser.flows`, `INLINE_FLOWS = 8`) stacks that spill via `hook.grow_stack` into `Parser.scratch`, so deeply nested
block sequences/mappings and flow collections never grow the native call stack while common documents avoid heap
allocation.

- **`runs.odin` & `lines.odin`:** Classifies 64-byte blocks via `stury:lib/base/kernel` into line-break, space, tab,
  colon, hash, flow-indicator, quote/escape, and non-ASCII/control bitmasks (`Masks`), cached on `Parser.masks`.
  On `amd64` with SIMD enabled, `classify_block` and `breaks_and_colons` dispatch between `.V2` (SSE4.2) and `.V3`
  (AVX2) via `kernel.tier()`. `scan_plain_line`, `quote_end`, `line_end`, and `skip_spaces` consume those masks directly.
- **`block.odin` & `flow.odin`:** Explicit `Block` and `Flow` stacks parse block sequences (`-`), mappings (`k: v`, `?`,
  `:`), compact nested collections, and flow `[...]`/`{...}` collections (including single-pair implicit mappings).
  `map_entry_line` and `parse_inline_entry` share `map_entry_after_colon` to handle plain `key: value`, `- key: value`,
  and single-line `- scalar` entries directly without staging tokens through `Parser.stage`.
- **`scalar.odin` & `decode.odin`:** Plain, single-quoted, double-quoted, and literal/folded block (`|`, `>`) lexers
  compute `tape.SPELLING_DECODE`, `tape.SPELLING_QUOTED`, `tape.SPELLING_LAX`, and `tape.SPELLING_ASCII` precisely so
  unescaped single-line scalars read zero-copy. `decode.odin` streams decoded scalar text, `!!binary` base64 payloads,
  and canonical key text (`same_text` / `key_hash`) with zero heap allocations.
- **`format.odin` & `resolve.odin`:** Scalar text styles pack directly into `tape.TEXT_STYLE` (`bits 11..13`) via
  `tape.text_style_bits` (`.Plain`, `.Single`, `.Double`, `.Literal`, `.Folded`). Explicit block scalar indentation
  (`1..127`; `0` = auto-detected) packs into `BLOCK_INDENT_MASK` (`bits 6..10` + `14..15`), staying clear of
  `tape.SPELLING_SHARED` (bits `0..4`) and `tape.TEXT_STYLE`. `Number_Spelling` aligns `Hex` (`2 == tape.NUMBER_HEX`),
  `Octal` (`3 == tape.NUMBER_OCTAL`), `Binary` (`4 == tape.NUMBER_BINARY`), keeps unquoted forms below `tape.NUMBER_TEXT`
  (`8`), and places quoted/block tagged numbers at `8..15` (`& tape.NUMBER_TEXT != 0`) so `tape.style` reads their text
  style directly. `CAPS` advertises `.Json_Numbers` for `Number_Spelling.Plain` (`0`). Built and scanned documents set
  `doc.flags += {.Styles}` and `doc.present += {.Style}` (plus `.Dates` on `.Yaml_1_1` documents carrying plain timestamps,
  and `.Tag` when `!!timestamp` or other tags are present).
- **`props.odin`, `merge.odin`, `keys.odin`:** Handles `%YAML`/`%TAG` directives, node tags/anchors, bounded alias
  expansion (`Budget.expansion`) via `Parser.log`, and `.Yaml_Merge` `<<` merge keys using `Key_Table` to suppress
  overridden keys.

## Walk, Streaming Pieces, and Records (`walk.odin`, `pieces.odin`, `records.odin`, `records_parallel.odin`)

- **`walk.odin`:** Drives `hook.Protocol` hooks (`Rooms`, `Levels`, `Skips`, `Keeps`, `Budget.{depth, steps, expansion,
  memory}`) through `Walk_Hook`, muting skipped values (`skip_mode`) and supporting both whole-stream `validate` and
  single-document `build`/`find`/`scan`/`walk`/`walk_next`.
- **`pieces.odin`:** Streams piece windows (`Options.pieces`), probing candidate column-0 `...`/`---` document
  boundaries and releasing sealed documents so multi-document validation keeps bounded memory.
- **`records.odin` & `records_parallel.odin`:** Supports `.Concatenated` (multi-document streams with `yaml_records_skip`
  error recovery), `.Elements`, and `.Members`, refusing `.Lines`/`.Seq` and out-of-range specs with `tape.Bad_Option`.
  When `Options.runner` is set on a `.Concatenated` stream without `pieces`, `records_parallel.odin` cuts chunks on safe
  column-0 `\n---` boundaries (never splitting directives from their `---`) and dispatches `validate`, `find`, and
  `scan` through `build.records_*_chunks`, marking any chunk with faults or boundary/count drift `astray` for exact
  serial fallback.

## Writing, Typed I/O, Schema Check, and Models (`write.odin`, `write_scalars.odin`, `token_writer.odin`, `unmarshal.odin`, `marshal.odin`, `marshal_fast.odin`, `check.odin`, `model.odin`)

- **`write.odin` & `write_scalars.odin`:** Emits block YAML (when `opts.indent > 0`) or compact flow YAML iteratively
  using a stack-first `Put_Open` frame stack (`OPEN_INLINE = 64`). Checks `len(doc.facts) > 0` for comment/property
  presence, binary-searches `doc.facts` in `holds_inner_fact`, reads styles via `tape.style` and dates via
  `tape.date_kind`, and preserves safe plain/single/double/literal/folded/hex/octal/binary spellings.
- **`marshal.odin` & `marshal_fast.odin`:** `marshal` and `marshal_to` emit Core, JSON, and YAML 1.1 dialect YAML directly
  into the output buffer via `typed.marshal_direct` in both block and compact flow styles, using pre-encoded `<name>: `
  struct keys (`yaml_key`) and single-pass inline scalar formatting (`yaml_put_string_inline`), falling back to
  `token_writer.odin` for `.Failsafe` or non-root `opts.node`.
- **`model.odin`:** `load` streams tokens directly over `walk_text` through `model.load_stream_raw` with no intermediate
  `tape.Document`. `dump` and `dump_to` emit directly through `model.dump_direct_raw` into a stack-first buffer
  (`DUMP_STACK_BYTES`) sharing `Fast_Yaml` helpers from `marshal_fast.odin`, falling back to `model.dump` for
  `sort_keys`, non-root `node`, or `.Failsafe`.
- **`token_writer.odin`, `unmarshal.odin`, `check.odin`:** `unmarshal` and `check` stream directly over `walk_text` with
  zero intermediate `tape.Document`. Struct tags match `yaml` before `stury`.

## Byte-Preserving Edits (`edit.odin`, `edit_layout.odin`, `edit_compose.odin`, `edit_scalars.odin`, `edit_block.odin`, `edit_flow.odin`)

`commit`, `commit_as`, `commit_document`, `commit_document_as`, and `walk_fragment` splice minimal byte replacements
into YAML sources while preserving indentation, comments, quoting styles, anchors, aliases, and merge keys.

- **`edit.odin`:** Public entry points (`edit_init`, `edit_destroy`, `commit`, `commit_document`, `walk_fragment`),
  spec/target validation (`Bad_Option`), budget forwarding, reflow fallback, and fact overrides (comments, tags, anchors,
  aliases, and `edit.set_style` via `tape.Style`).
- **`edit_layout.odin`:** Merge-key map/alias analysis (`collect_merge_info`), node span geometry (`build_geometry`),
  frozen anchor/alias marking (`mark_frozen`), member item collection, and line/indentation utilities.
- **`edit_compose.odin` & `edit_scalars.odin`:** Overlay walk (`compose_walk`), direct scalar replacement and zero-alloc
  inline scalar classification (`is_simple_yaml_scalar`, `is_valid_simple_core_scalar`), scalar style preservation,
  key formatting, placement (`place` / `place_value`), and anchor source extraction.
- **`edit_block.odin`:** Block container delta application (`apply_container_delta`), anchor reorder migration
  (`plan_anchor_reorder`), anchor unsharing (`unshare_anchor`), `.Yaml_Merge` mapping updates (`apply_merge_mapping`),
  and block reorder/regroup splicing.
- **`edit_flow.odin`:** Flow container delta splicing (`regroup_flow`), inline formatting (`flow_text`, `pair_text`),
  comma/comment scanning, and subtree reflow (`emit_yaml_reflow`).

## Key Files and Testing

- **Public entry & metadata:** `api.odin`, `yaml.odin`, `specs.odin`, `format.odin`, `faults.odin`.
- **Parser & walk:** `parser.odin`, `block.odin`, `flow.odin`, `scalar.odin`, `lines.odin`, `runs.odin`, `props.odin`,
  `resolve.odin`, `decode.odin`, `merge.odin`, `keys.odin`, `walk.odin`, `pieces.odin`, `records.odin`,
  `records_parallel.odin`.
- **Write, typed, schema, model, edit:** `write.odin`, `write_scalars.odin`, `token_writer.odin`, `unmarshal.odin`,
  `marshal.odin`, `marshal_fast.odin`, `check.odin`, `model.odin`, `edit.odin`, `edit_layout.odin`, `edit_compose.odin`,
  `edit_scalars.odin`, `edit_block.odin`, `edit_flow.odin`.
- **Tests & probes:** `yaml/test/` (full `yaml-test-suite` fixtures in `yaml/test/suite/`, agreement laws, dialects,
  events, grammar, records, model, write, edit, check), `yaml/test/deep/` (100,000-level flow and 12,000-level block
  1 MiB stack tests), `test/probes/wasm_yaml/` (freestanding Wasm32 runtime probe), and `bench/probes/yaml/`.
