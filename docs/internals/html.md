# HTML5 (`html`)

`html` implements the WHATWG HTML5 tokenizer, tree builder, document model, CSS selector wrapper, writer, typed
marshaler/unmarshaler, streaming schema check, and byte-preserving editor on the shared `tape`/`hook` interface. It
imports only layers below `lib/query`, keeps no global or thread state, builds for freestanding `wasm32` (with
`tail-call`), and provides SWAR fallbacks whenever `kernel.NO_SIMD` is set.

## Input Sniffing & Tokenization (`input.odin`, `encodings.odin`, `tokenize.odin`, `tokenize_ops.odin`, `tier_amd64.odin`, `tier_other.odin`, `states.odin`, `states_markup.odin`, `refs.odin`)

- **`input.odin` & `encodings.odin`:** Implements WHATWG section 13.2.3 encoding prescan over the first 1,024 bytes
  (BOM check followed by `<meta charset>` / `<meta http-equiv="content-type">`) and mid-parse `<meta>` encoding
  switches. Non-UTF-8 encodings are accepted when every byte reads identically as UTF-8, and fault with
  `Detail.Encoding` otherwise.
- **`tokenize.odin`, `tokenize_ops.odin`, `tier_amd64.odin`, `tier_other.odin`:** Tail-call state machine
  (`#must_tail`) covering all WHATWG section 13.2.5 states without native stack recursion. `stop_at` probes 16 bytes
  inline (`stop_mask16`) for short text runs and attributes, then dispatches long runs to a 64-byte bulk scan
  (`stop_at_v3` with AVX2 on x86-64 `.V3` or `stop_at_bulk` on the floor tier), with a scalar nibble-table loop under
  `kernel.NO_SIMD`. Attributes stay inline up to `ATTRS_INLINE` (16) and spill to the caller's allocator only for wider
  tags, deduplicating via an open-addressed hash table past 16 attributes. `tokenize_chunk` supports pausing and
  resuming at safe UTF-8, character-reference, and markup boundaries for streaming pieces.
- **`states.odin`, `states_markup.odin`, `refs.odin`:** Split into text/tag/attribute states (`states.odin`) and
  comment/DOCTYPE/CDATA/PI/character-reference states (`states_markup.odin`). `refs.odin` resolves named, decimal,
  and hexadecimal character references via a packed rodata table and decodes spans lazily on read (`decode`).

## Tree Construction (`tree.odin`, `tree_ops.odin`, `modes.odin`, `modes_body.odin`, `foreign.odin`, `tags.odin`, `option_select.odin`)

- **`tree.odin` & `tree_ops.odin`:** Implements WHATWG section 13.2.6 tree construction using an explicit chunked
  node arena (`Node_Chunks`, doubling chunk sizes from `1 << CHUNK_SHIFT`) of 64-byte `Tree_Node` records (`hi_len`
  and `name_off` relative to `lo`) so pointers remain stable and allocation never copies existing nodes. Each node
  maintains a `.Has_Elem` flag in `Node_Flags` on `link`/`unlink` so emitters and step counters check for element
  children in constant time. Tracks the stack of open elements (`stack`, `open_tags` bitset, `tag_counts`), active
  formatting elements (`active`), template insertion modes (`templates`), foster parenting, and the adoption agency
  algorithm without recursion.
- **`modes.odin` & `modes_body.odin`:** Insertion-mode dispatcher (`on_token`, `in_mode`) and mode handlers split into
  initial/head modes (`modes.odin`) and body/text/table/frameset/template modes (`modes_body.odin`).
- **`foreign.odin` & `tags.odin`:** Foreign content rules (WHATWG section 13.2.6.5) for SVG and MathML namespaces,
  HTML/MathML text integration points, and case-adjusted foreign element and attribute names backed by perfect-hashed
  rodata tables (`TAG_SLOTS`, `FOREIGN_SLOTS`).
- **`option_select.odin`:** Handles `<option>` / `<selectedcontent>` subtree cloning using an explicit heap stack.

## Streaming Emitter, Reclamation & Format Services (`emit_stream.odin`, `emit_splice.odin`, `tree_reclaim.odin`, `emit_hook.odin`, `format.odin`, `html.odin`, `specs.odin`, `pieces.odin`, `records.odin`)

- **`emit_stream.odin` & `emit_hook.odin`:** Unified streaming and EOF emitter (`Stream_Driver`, `stream_tree_walk`,
  `stream_emit_eof`) that streams finalized subtrees directly into any `hook` consumer (`Builder`, `Finder`, `Scanner`,
  `Checker`, `No_Hooks`, or user `walk` hook) as soon as elements clear WHATWG finality barriers (open elements,
  `frameset_ok`, active formatting elements, open `<select>`, `<head>` reopening, and open `<table>` foster parenting)
  while honoring `.Rooms`, `.Levels`, `.Skips`, `.Keeps`, `.Unspelled`, `stop_early`, and step budgets. Elements with
  `.Has_Elem` emit `.Object`; leaf elements emit `.Null` when empty or `.Plain` (or inferred `.True`/`.False`/`.Number`
  under `Xml_Options{infer = true}`), taking a direct single-piece path (`emit_single_text`) when a leaf holds one
  contiguous text span. Adjacent text nodes between elements merge under a synthetic `#text` key
  (`tape.SPELLING_TEXT_KEY`), recording multi-piece spans in `tape.Html_Ext`. Shared token-level emission helpers
  (`Emitter`, `text_value`, `key_of`, `attribute_token_of`) live alongside `emit_hook.odin`.
- **`emit_splice.odin`:** Isolates all `lib/ops/build` coupling for streaming emission: outermost open-table
  foster-parenting splice (`Foster_Hold`, `foster_hold_begin`, `foster_splice`, backed by `ops_build` checkpoint and
  tail-rotate primitives, including exact step-budget resolution when `budget.steps != 0`) and late merged
  `<html>`/`<body>` attribute tracking (`Late_Attrs`, `splice_late_facts`).
- **`tree_reclaim.odin`:** Streaming frontier reclamation (`reclaim_slot`, `reclaim_single_text`, `reclaim_children`,
  `stream_release_attrs`), dead-attribute compaction (`tree_truncate_attrs`), and O(depth) streaming validation
  (`Validate_State`, `validate_tree_stream`) enforcing both parse errors and `budget.steps` across whole-text and
  incremental piece reads.
- **Attributes & Sparse Namespaces:** Attributes emit via `tape.attribute_token`, carrying `.Decodes`, `.Name_Decodes`,
  and foreign case-adjustment bits in `tape.FACT_MARKS_FORMAT` (read back uniformly by `tape.attribute`). `.Namespace`
  facts (`tape.Known_Namespace`) are emitted sparsely: only at root elements, namespace transitions (HTML/SVG/MathML),
  elements with prefixed names (`:`), or elements carrying an `xmlns` attribute (so `tape.namespace` always resolves
  the HTML5 namespace ahead of any `xmlns` attribute).
- **`format.odin`:** Implements `tape.Format` decoding (`text_decoded`, `decode_room_node`, `same_text`, `key_hash`,
  `close_end`, `html_text_ext`) and `tape.Html_Ext` sealing via `tape.ext_make`. Non-key `.String` tokens (attribute
  values from `tape.attribute`) decode with `Mode.Value`; `.Key` tokens fold ASCII uppercase, resolve foreign/implied
  names, and replace NUL or ill-formed UTF-8 with U+FFFD.
- **`pieces.odin` & `records.odin`:** `pieces.odin` feeds incremental windows into `tokenize_chunk`, wiring
  `validate_pieces` to `Validate_State` so both consumed raw bytes and finalized tree nodes/attributes stay O(depth)
  across windows. `records.odin` implements `.Concatenated` and `.Members` record streams, replaying held document
  members with full fact marks preserved.

## CSS, Writing, Typed I/O, Schema Check & Byte-Preserving Edits (`css.odin`, `write.odin`, `token_writer.odin`, `marshal.odin`, `unmarshal.odin`, `check.odin`, `edit.odin`, `edit_verify.odin`)

- **`css.odin`:** Wraps `lib/ops/css` with `{fold = true}` for ASCII case-insensitive HTML element and attribute
  matching.
- **`write.odin`, `token_writer.odin`, `marshal.odin`:** Iterative HTML5 serializer (`write` / `write_to`) with inline
  open-tag frame names (`Write_Frame.name_buf`) and direct `tape.node_after` read-back tree comparison
  (`same_tree_iter`) so output is guaranteed to parse back identically. `HELD_HTML` retains comments, doctypes,
  attributes, namespaces, and processing instructions.
- **`unmarshal.odin`, `check.odin`:** Iterative zero-recursion unmarshaler backed by cached per-struct field plans
  (`Struct_Plan`, open-addressed hash table past 8 fields, bitmask `,required` checks, shared flat `group_pool` using
  exponential `reserve_grow` sizing and LIFO truncation/reclaim on frame exit and rollback so large tables stay linear
  in memory, and direct scalar/slice filling) supporting structs (mapping attributes, child elements, and `#text`),
  slices, dynamic/fixed arrays, maps, pointers, unions, `typed.Raw`, and `time.Time` (RFC 3339 strings and Unix epoch
  numbers). `check.odin` streams directly into `schema_check.Checker`.
- **`edit.odin` & `edit_verify.odin`:** Byte-preserving edits via `edit.commit_markup` and `edit.splice_document`,
  handling implied/constructed-node refusals, read-on text trimming/cuts, and iterative reread verification.

## Key Files and Testing

- **Public entry & metadata:** `api.odin`, `html.odin`, `specs.odin`, `format.odin`, `model.odin`, `faults.odin`,
  `internal.odin`.
- **Tokenizer & sniffing:** `input.odin`, `encodings.odin`, `tokenize.odin`, `tokenize_ops.odin`, `tier_amd64.odin`,
  `tier_other.odin`, `states.odin`, `states_markup.odin`, `refs.odin`.
- **Tree construction, streaming emitter & reclamation:** `tree.odin`, `tree_ops.odin`, `tree_reclaim.odin`,
  `modes.odin`, `modes_body.odin`, `foreign.odin`, `tags.odin`, `option_select.odin`, `emit_stream.odin`,
  `emit_splice.odin`, `emit_hook.odin`, `pieces.odin`, `records.odin`.
- **CSS, write, typed, check, edit:** `css.odin`, `write.odin`, `token_writer.odin`, `marshal.odin`, `unmarshal.odin`,
  `check.odin`, `edit.odin`, `edit_verify.odin`.
- **Tests & probes:** `html/test/` (full html5lib & WPT tokenizer/tree-construction/encoding conformance suites in
  `html/test/conformance/`, document/walk/laws/pieces/records/css/check/write/marshal/edit tests),
  `html/test/deep/` (100,000-level 1 MiB stack tests), `test/probes/wasm_html/` (freestanding Wasm32 runtime probe),
  and `bench/probes/html/`.
