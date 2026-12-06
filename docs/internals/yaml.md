# YAML 1.2 and 1.1 (`yaml`)

`yaml` implements YAML 1.2 (`.Yaml_1_2`) and YAML 1.2 with `<<` mapping merge keys (`.Yaml_Merge`) on the shared `tape`/`hook` interface. Scalar resolution is selectable via `tape.Yaml_Options`: Core (`.Core`), practical JSON (`.Json`), Failsafe (`.Failsafe`), and YAML 1.1 (`.Yaml_1_1`, with YAML 1.1 booleans, legacy octal, binary, numeric underscores, `.Dates` timestamps, and automatic `<<` merge keys). It imports only layers below `lib/query`, holds no mutable global or thread state, builds freestanding on `wasm32` (with `tail-call`), and falls back to scalar paths when `kernel.NO_SIMD` is set.

## Parsing, Lexing, and Resolution

Files: `parser.odin`, `block.odin`, `flow.odin`, `scalar.odin`, `number.odin`, `lines.odin`, `runs.odin`, `props.odin`, `resolve.odin`, `decode.odin`, `decode_keys.odin`, `emit.odin`, `merge.odin`, `keys.odin`.

`Parser` runs an iterative state machine over stack-first block (`Parser.blocks`, `INLINE_BLOCKS = 16`) and flow (`Parser.flows`, `INLINE_FLOWS = 8`) stacks that spill via `hook.grow_stack` into `Parser.scratch`. Deeply nested block and flow collections stay off the native call stack while typical documents avoid heap allocation.

- **`runs.odin` and `lines.odin`:** Classifies 64-byte blocks with `lib/base/kernel` into line-break, space, tab, colon, hash, flow-indicator, quote/escape, and non-ASCII/control bitmasks (`Masks`), cached on `Parser.masks`. On `amd64` with SIMD enabled, `classify_block` and `breaks_and_colons` dispatch between `.V2` (SSE4.2) and `.V3` (AVX2) via `kernel.tier()`. `scan_plain_line`, `quote_end`, `line_end`, and `skip_spaces` consume these masks directly.
- **`block.odin` and `flow.odin`:** Explicit `Block` and `Flow` stacks parse block sequences (`-`), mappings (`k: v`, `?`, `:`), compact nested collections, and flow `[...]`/`{...}` collections (including single-pair implicit mappings). `map_entry_line` and `parse_inline_entry` share `map_entry_after_colon` so plain `key: value`, `- key: value`, and single-line `- scalar` entries emit directly without staging through `Parser.stage`.
- **`scalar.odin`, `number.odin`, `decode.odin`, `decode_keys.odin`:** Plain, single-quoted, double-quoted, and literal/folded block (`|`, `>`) lexers set `tape.SPELLING_DECODE`, `tape.SPELLING_QUOTED`, `tape.SPELLING_LAX`, and `tape.SPELLING_ASCII` so unescaped single-line scalars read zero-copy. `decode.odin` and `decode_keys.odin` stream decoded scalar text, `!!binary` base64 payloads, and canonical key text (`same_text`, `key_hash`) without heap allocations.
- **`format.odin` and `resolve.odin`:** Scalar text styles pack into `tape.TEXT_STYLE` (`bits 11..13`) via `tape.text_style_bits` (`.Plain`, `.Single`, `.Double`, `.Literal`, `.Folded`). Explicit block scalar indentation (`1..127`; `0` = auto-detected) packs into `BLOCK_INDENT_MASK` (`bits 6..10` and `14..15`), clear of `tape.SPELLING_SHARED` (bits `0..4`) and `tape.TEXT_STYLE`. `Number_Spelling` aligns `Hex` (`2 == tape.NUMBER_HEX`), `Octal` (`3 == tape.NUMBER_OCTAL`), and `Binary` (`4 == tape.NUMBER_BINARY`), keeps unquoted forms below `tape.NUMBER_TEXT` (`8`), and places quoted/block tagged numbers at `8..15` (`& tape.NUMBER_TEXT != 0`) so `tape.style` reads their style directly. `CAPS` advertises `.Json_Numbers` for `Number_Spelling.Plain` (`0`). Built and scanned documents set `doc.flags += {.Styles}` and `doc.present += {.Style}` (plus `.Dates` on `.Yaml_1_1` documents with plain timestamps, and `.Tag` when `!!timestamp` or other tags appear).
- **`props.odin`, `merge.odin`, `keys.odin`:** Handles `%YAML` and `%TAG` directives, node tags and anchors, bounded alias expansion (`Budget.expansion`) via `Parser.log`, and `.Yaml_Merge` `<<` merge keys using `Key_Table` to suppress overridden keys.

## Walk, Streaming Pieces, and Records (`walk.odin`, `pieces.odin`, `records.odin`, `records_parallel.odin`)

- **`walk.odin`:** Drives `hook.Protocol` hooks (`Rooms`, `Levels`, `Skips`, `Keeps`, `Budget.{depth, steps, expansion, memory}`) through `Walk_Hook`, muting skipped values (`skip_mode`) and supporting whole-stream `validate` plus single-document `build`, `find`, `scan`, `walk`, and `walk_next`.
- **`pieces.odin`:** Streams piece windows (`Options.pieces`), probing candidate column-0 `...` and `---` document boundaries and releasing sealed documents so multi-document validation runs in bounded memory.
- **`records.odin` and `records_parallel.odin`:** Supports `.Concatenated` (multi-document streams with `yaml_records_skip` error recovery), `.Elements`, and `.Members`, refusing `.Lines`/`.Seq` and out-of-range specs with `tape.Bad_Option`. When `Options.runner` is set on a `.Concatenated` stream without `pieces`, `records_parallel.odin` cuts chunks on safe column-0 `\n---` boundaries (never splitting directives from their `---`) and dispatches `validate`, `find`, and `scan` through `build.records_*_chunks`, marking any chunk with faults or boundary/count drift `astray` for serial fallback.

## Writing, Typed I/O, Schema Check, and Models

Files: `write.odin`, `write_scalars.odin`, `write_leaf.odin`, `write_props.odin`, `unmarshal.odin`, `marshal.odin`, `marshal_fast.odin`, `yaml.odin`, `model.odin`.

- **`write.odin`, `write_scalars.odin`, `write_leaf.odin`, `write_props.odin`:** Emits block YAML (when `opts.indent > 0`) or compact flow YAML iteratively using a stack-first `Put_Open` frame stack (`OPEN_INLINE = 64`), and also provides the streaming token `Writer`. Checks `len(doc.facts) > 0` for comment/property presence, binary-searches `doc.facts` in `holds_inner_fact`, reads styles via `tape.style` and dates via `tape.date_kind`, and preserves safe plain, single, double, literal, folded, hex, octal, and binary spellings.
- **`marshal.odin` and `marshal_fast.odin`:** `marshal` and `marshal_to` emit Core, JSON, and YAML 1.1 dialect YAML directly into the output buffer via `typed.marshal_direct` in both block and compact flow styles, using pre-encoded `<name>: ` struct keys (`yaml_key`) and single-pass inline scalar formatting (`yaml_put_string_inline`), falling back to `Writer` for `.Failsafe` or non-root `opts.node`.
- **`model.odin`:** `load` streams tokens directly over `walk_text` through `model.load_stream_raw` without an intermediate `tape.Document`. `dump` and `dump_to` write directly through `model.dump_direct_raw` into a stack-first buffer (`DUMP_STACK_BYTES`) sharing `Fast_Yaml` helpers from `marshal_fast.odin`, falling back to `model.dump` for `sort_keys`, non-root `node`, or `.Failsafe`.
- **`unmarshal.odin` and `yaml.odin`:** `unmarshal` and `check` (in `yaml.odin`) stream directly over `walk_text` with no intermediate `tape.Document`. Struct tags match `yaml` before `stury`.

## Byte-Preserving Edits

Files: `edit.odin`, `edit_layout.odin`, `edit_compose.odin`, `edit_scalars.odin`, `edit_block.odin`, `edit_flow.odin`, `edit_anchors.odin`, `edit_frozen.odin`.

`commit`, `commit_as`, `commit_document`, `commit_document_as`, and `walk_fragment` splice minimal byte replacements into YAML sources while keeping indentation, comments, quoting styles, anchors, aliases, and merge keys.

- **`edit.odin`:** Public entry points (`edit_init`, `edit_destroy`, `commit`, `commit_document`, `walk_fragment`), spec and target validation (`Bad_Option`), budget forwarding, reflow fallback, and fact overrides (comments, tags, anchors, aliases, and `edit.set_style` via `tape.Style`).
- **`edit_layout.odin` and `edit_frozen.odin`:** Merge-key map/alias analysis (`collect_merge_info`), node span geometry (`build_geometry`), frozen anchor/alias marking (`mark_frozen`), member item collection, and line/indentation utilities.
- **`edit_compose.odin` and `edit_scalars.odin`:** Overlay walk (`compose_walk`), direct scalar replacement and zero-alloc inline scalar classification (`is_simple_yaml_scalar`, `is_valid_simple_core_scalar`), scalar style preservation, key formatting, placement (`place`, `place_value`), and anchor source extraction.
- **`edit_block.odin` and `edit_anchors.odin`:** Block container delta application (`apply_container_delta`), anchor reorder migration (`plan_anchor_reorder`), anchor unsharing (`unshare_anchor`), `.Yaml_Merge` mapping updates (`apply_merge_mapping`), and block reorder/regroup splicing.
- **`edit_flow.odin`:** Flow container delta splicing (`regroup_flow`), inline formatting (`flow_text`, `pair_text`), comma and comment scanning, and subtree reflow (`emit_yaml_reflow`).

## Key Files and Testing

- **Public entry and metadata:** `api.odin`, `yaml.odin`, `format.odin`, `faults.odin`.
- **Parser and walk:** `parser.odin`, `block.odin`, `flow.odin`, `scalar.odin`, `number.odin`, `lines.odin`, `runs.odin`, `props.odin`, `resolve.odin`, `decode.odin`, `decode_keys.odin`, `emit.odin`, `merge.odin`, `keys.odin`, `walk.odin`, `pieces.odin`, `records.odin`, `records_parallel.odin`.
- **Write, typed, schema, model, edit:** `write.odin`, `write_scalars.odin`, `write_leaf.odin`, `write_props.odin`, `unmarshal.odin`, `marshal.odin`, `marshal_fast.odin`, `model.odin`, `edit.odin`, `edit_layout.odin`, `edit_compose.odin`, `edit_scalars.odin`, `edit_block.odin`, `edit_flow.odin`, `edit_anchors.odin`, `edit_frozen.odin`.
- **Tests and probes:** `yaml/test/` (full `yaml-test-suite` fixtures in `yaml/test/suite/`, agreement laws, dialects, events, grammar, records, model, write, edit, check), `yaml/test/deep/` (100,000-level flow and 12,000-level block 1 MiB stack tests), `test/probes/wasm_yaml/` (freestanding Wasm32 runtime probe), and `bench/probes/yaml/`.
