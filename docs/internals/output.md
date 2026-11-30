# Output and Byte-Preserving Edits (`lib/ops/write`, `lib/ops/edit`)

`lib/ops/write` and `lib/ops/edit` form the output layer of stury: `write` provides format-agnostic serialization primitives (buffered and streaming byte output, lossless scalar extraction, iterative document traversal, and streaming token buffering), while `edit` provides format-agnostic byte-preserving document mutation (a sparse handle-addressed overlay, a byte-level splice engine, incremental tape splicing, synthetic materialization, and shared binary/markup composers).

Both packages sit on top of `lib/base/kernel`, `lib/base/spell`, `lib/core/hook`, and `lib/core/tape` (as independent `lib/ops` consumers that never import each other or any format package). Neither holds global mutable state, and both take explicit allocators for every buffer and dynamic stack. Format-specific serializers call into `write` through `to_buffer`, `to_sink`, and `Tape_Writer`; format-specific edit composers call into `edit` through `run_text_commit`, `commit_binary`, `commit_markup`, `apply_splices`, `materialize_subtree`, and `splice_document`. Tabular and human-facing presentation lives in `render`.

---

## `lib/ops/write`: Package Role and Entry Points

All serializers share one option record, one error union, and two top-level drivers in `write.odin`:

- **`Options` (32 bytes on 64-bit):** Controls target subtree (`node`), indentation (`indent`, `tab`, tested with `compact(opts)`), key ordering (`sort_keys`), ASCII escaping (`ascii`), record framing (`framing: Record_Framing` — `.None`, `.Lines` for NDJSON, `.Seq` for RFC 7464), delimited header behavior (`header`, `grow_header`), and format-specific options (`format: tape.Format_Options`).
- **`Error` and `typed_error`:** Union of `Refused` (`node` plus `Refusal`: `.No_Spelling`, `.Not_A_Table`, `.Row_Keys`, `.Partial`, `.Malformed`), `runtime.Allocator_Error`, `io.Error`, and `tape.Bad_Option`. `typed_error(err: tape.Error) -> Error` converts errors from `typed.marshal*`, passing through `runtime.Allocator_Error` and `tape.Bad_Option` and mapping unexpected read/budget variants (`Fault`, `Exceeded`, `Piece_Gap`) to `Refused{0, .Malformed}`.
- **`to_buffer` and `to_sink`:** Wrap any format's document-writing procedure matching package-private `Write_Out`:

```odin
@(private)
Write_Out :: #type proc(
	out: ^Out,
	doc: ^tape.Document,
	spec: u8,
	opts: Options,
	allocator: runtime.Allocator,
) -> (tape.Facts, Error)
```

`to_buffer` starts an `Out` sized from `size_hint(doc, opts)` and returns caller-owned bytes (or `nil, {}, err` on failure). `to_sink` validates that `sink.procedure != nil` (else `tape.Bad_Option{"sink"}`) and streams through a fixed buffer. On an `io.Error`, a prefix of the output may already have been written to the sink.

---

## Buffered Output (`Out`)

`Out` (`write.odin`, 80 bytes on 64-bit) unifies growable in-memory output and buffered `io.Writer` streaming behind one hot-path interface. Because `out_start` allocates `buf` and `out_finish` / `out_drop` own its lifetime, an `Out` must not be copied after `out_start`.

| Mode | Trigger | Initial Allocation | On Full Buffer |
|---|---|---|---|
| Buffer mode | `sink.procedure == nil` | `max(hint, ROOM_MAX)` | Doubles via `runtime.non_zero_mem_resize` (`grow_buf`) |
| Sink mode | `sink.procedure != nil` | `SINK_BYTES` (64 KiB) | Flushes `buf[:cursor]` to `sink`, resets `cursor = 0` |

`size_hint` estimates buffer-mode capacity from the target subtree's source span (falling back to `min(src, nodes * 16)` when `.Held in doc.flags`) plus `ROOM_MAX` and bounded indentation headroom (`nodes * (3 + 8 * unit)`), capped at `max(int) / 2`.

### Inline Fast Paths and Cold Slow Paths

Every common write operation is `#force_inline` and falls back to a `@(cold) #force_no_inline` helper only on refill or large payloads:

- **`room(out, n)`:** Reserves at least `n` contiguous writable bytes (`n <= ROOM_MAX`, where `ROOM_MAX == 4096`) at `out.buf[out.cursor:]`, calling `refill` only when `out.size - out.cursor < n`.
- **`put(out, b)`:** For `len(b) <= ROOM_MAX`, reserves space with `room` and copies with `intrinsics.mem_copy_non_overlapping`. Larger slices go through `put_long`, which copies or grows once in buffer mode; in sink mode it flushes any buffered prefix, streams full `SINK_BYTES` chunks directly from `b` via `flush_slice`, and buffers only the trailing `< SINK_BYTES` tail.
- **`put_byte(out, c)`:** Stores one byte when `cursor < size`, calling `refill(out, 1)` otherwise.
- **`line_indent(out, width, fill, level)`:** Writes `'\n'` followed by `level * width` bytes of the repeated-byte word `fill` using unaligned 8-byte stores whenever `0 <= n <= out.size - cursor - 8` (keeping the final 8-byte store within `out.buf[:out.size]`). Deeper indents fall back to `line_indent_long`, writing in chunks of `ROOM_MAX - 8` bytes.
- **`drain(out)`:** Flushes buffered bytes immediately in sink mode (`cursor > 0 && err == nil`) and is a no-op in buffer mode.

### Capacity and Sticky-Error Invariants

Two invariants keep format writers free of per-byte error checks:

1. **Guaranteed `ROOM_MAX` backing buffer (with nil-buffer safety):** `out_start` always allocates at least `ROOM_MAX` bytes (rejecting nil or short allocator returns via `alloc_bytes` as `.Out_Of_Memory`). On resize failure, `grow_buf` normally preserves the existing `>= ROOM_MAX` buffer for scratch reuse; if a custom allocator returns a short block smaller than `ROOM_MAX` (having replaced/freed old `out.buf`), `grow_buf` frees that short block and sets `out.buf, out.size = nil, 0` while latching `.Out_Of_Memory`. `put`, `put_byte`, and `line_indent` guard `refill(...) != nil` so they degrade cleanly to no-ops if a short-returning resize drops the buffer.
2. **Sticky `err` with scratch reuse:** The first allocator or sink failure latches into `out.err` and resets `out.cursor = 0`. Subsequent `refill` calls see `out.err != nil`, reset `out.cursor = 0`, and return `out.buf` as scratch storage. Writers can emit a full token or container step without branching on `out.err` after each `room` / `put` / `put_byte`, checking `out.err` only at safe loop boundaries.

In sink mode, `flush_slice` loops `io.write` until the slice drains, recording `.Short_Write` if a sink makes no progress (`wrote <= 0`) and `.Invalid_Write` if it reports writing past `len(left)`. `out_finish` drains the sink, zeroes `out`, and in buffer mode transfers ownership of `out.buf[:out.cursor]` (returning `nil, nil` when empty; backing capacity may exceed `len(text)`). On any error, `out_finish` frees the buffer via `out_drop` and returns `nil, err`.

---

## Scalar Formatting (`text.odin`)

`text.odin` turns `tape.Document` scalar nodes and comment facts into clean byte slices without format-specific knowledge, preferring lossless zero-copy slices into `doc.src` whenever the source representation is already canonical.

### Decoded Text (`text_of`, `text_of_token`, `step_key_text`)

- **Lossless fast path:** `text_of_token` checks `u8(t.kind) - u8(.String) <= 1` (covering `.String` and `.Plain`), `t.spelling & tape.SPELLING_DECODE == 0`, and `.Held not_in doc.flags`. When all hold, it returns `string(doc.src[t.lo:][:t.n])` directly with no copy or allocation.
- **Cold decode path:** Escaped, multiline, held, or format-encoded scalars call `text_of_token_slow`, which queries `tape.text_room(doc, t)`, grows `Tree.scratch` (minimum 256 bytes, doubling on growth) if needed, and decodes via `tape.node_text(doc, t, w.scratch)`. Non-scalar kinds return `"", false`.
- **`step_key_text(w, s, fallback)`:** Uniformly resolves a walk step's key text — reading `w.cell` when `s.cell` is true (tabular rows), otherwise `s.key` (or `fallback`).

### Numbers (`number_text`, `is_json_number`)

`number_text(w, at, buf: ^[NUMBER_ROOM]u8)` produces an RFC 8259 decimal spelling using a 40-byte caller stack buffer (`NUMBER_ROOM`, enough for any `i64`, `u64`, or shortest `f64`), spilling to `w.scratch` only when a format decoder needs more room. It follows a four-step ladder:

1. **`.Json_Numbers` fast path:** When `doc.format != nil`, `.Json_Numbers in doc.format.caps`, `t.spelling & tape.NUMBER_KIND == 0`, and `.Held not_in doc.flags`, the source bytes are already valid RFC 8259 decimal and are sliced directly from `doc.src`.
2. **`.Binary` formats:** When `.Binary in doc.format.caps`, `number_text_binary` queries `tape.text_room`, selects `buf[:]` or `w.scratch`, and delegates to `tape.node_text`.
3. **Direct span validation:** For other text formats, `tape.span_bytes(doc, t.lo, t.n)` is checked with `is_json_number` (backed by `tape.number_scan`). Already-valid decimal spans pass through verbatim.
4. **Re-encoding fallback (`number_text_slow`):** First queries `doc.format.decode` (with `role = .Key` so `tape.node_text` dispatches to `Format.decode`) for an exact decimal spelling, accepting it if `is_json_number` passes. Otherwise it decodes `tape.node_number(doc, at)` and formats `.Int`, `.Uint`, or finite `.Float` via `spell.put_i64`, `spell.put_u64`, and `spell.put_f64`. Non-finite floats and `.Wide` numbers without an exact decimal spelling return `"", false`.

### Byte Strings and Comments (`bytes_base64`, `comment_body`)

- **`bytes_base64(w, at)`:** Encodes a byte-string node into standard base64 backed by `w.scratch` (valid until the next scratch use). When decoding the raw bytes also needs scratch space (`tape.text_room(doc, t) > 0`), `bytes_base64` reserves `room + max_enc` up front so decoding into `w.scratch[:room]` and encoding into `w.scratch[room : room + enc_len]` cannot reallocate under the decoded payload. When `room == 0`, it reads the direct view and encodes straight into `w.scratch[:enc_len]`.
- **`comment_body(doc, f)`:** Strips delimiter widths stored in `tape.fact_lead(f.spelling)` and `tape.fact_tail(f.spelling)` from a comment fact's span and returns `(body, line)` where `line` is `close == 0`.

---

## Document Traversal (`tree.odin`)

`Tree` is a non-recursive preorder walker over any `tape.Document` (or subtree rooted at `opts.node`). It replaces recursion with an explicit `Frame` stack so arbitrarily deep inputs cannot overflow the call stack.

### Layout, Root Validation, and Stack Growth

- **Cache-line packing:** Hot fields touched on every `tree_next` step (`nodes`, `frames`, `i`, `end`, `depth`, `held`, `doc`, `sort_keys`, `length_first`, `no_dups`, `in_row`, `frames_inline`, `holds`, `dropped`) occupy the first 64 bytes of `Tree` (`offset_of(Tree, facts) == 64`).
- **Inline stack with heap spill:** Callers pass a stack-allocated `Tree_Frames` (`[FRAME_ROOM]Frame`, 64 frames, 28 bytes each) to `tree_start`. Nesting up to 64 levels performs zero heap allocations. Past `w.held`, `grow_frames` spills and doubles the stack via `hook.grow_stack` (or allocates an initial `FRAME_ROOM` array if no inline slice was supplied). `tree_end` frees any heap-grown stack via `hook.free_stack`.
- **Root and partial-container checks:** `tree_check_root` validates `opts.node` using `u64` bounds (avoiding `NO_NODE` wrap on 32-bit targets), requires `.Value` role unless `allow_key` is set, and refuses empty or container roots truncated by `.Cut in doc.flags` with `Refused{node, .Partial}`. During traversal, any container carrying `tape.CONTAINER_PARTIAL` halts the walk immediately with `Refused{at, .Partial}`.

### Specialized Walk Loop (`tree_next`)

`tree_next(w, $FACTS, $TABLES)` is `#force_inline` and compile-time specialized on two booleans queried once after `tree_start`:

- `tree_facts(w)` (`w.doc.present & w.holds != {}`) — disables all fact-cursor work when the document carries no facts the target format can preserve.
- `tree_tables(w)` (`w.doc.ext.format.(tape.Tabular_Ext)`) — disables all tabular row checks for non-tabular documents.

Each call yields a `Step` with `kind` in `{.Scalar, .Open, .Close, .Done}`, plus `node`, `key`, `depth`, `first` (first child, or empty container on `.Close`), `cell`, and `facts`. In unsorted objects, container keys (`k.kind > .Plain`, such as YAML or CBOR complex keys) have their subtrees skipped via `at = key_at + Node_Index(k.n)` so `tree_next` steps directly to the associated value.

Writers can inspect structural position without re-walking the tape using `tree_parent(w)`, `tree_open_count(w, at, node)` (accounting for sorted pair slices and tabular rows), and `tree_is_last(w, step)` (returning `false` at root or inside a streaming tabular row).

### Member Key Sorting (`sort_members`)

When `w.sort_keys` is enabled, opening an object runs `sort_members`:

1. **Nested pair stack:** All members of the object are appended as `Pair{cell, key, value}` entries onto `w.pairs` starting at `f.pairs_lo`. When the object closes, `resize(&w.pairs, int(f.pairs_lo))` pops its slice cleanly, allowing nested sorted objects to share one reusable dynamic array.
2. **Inline sort entries:** Up to 64 members sort inside a stack-allocated `[64]Sort_Entry`; larger objects allocate a temporary slice freed on return.
3. **Contiguous `key_buf` for scratch-decoded keys:** Each key is decoded via `text_of` or `text_of_token`. Keys referencing stable document storage (`!in_scratch(w, s)`) store `name = s` with `buf_lo = -1`. Keys residing anywhere inside `w.scratch` (checked with `in_scratch`, including tail subslices past byte 0) are appended to the reusable contiguous `w.key_buf` and record `(buf_lo, buf_n)` offsets so subsequent appends cannot leave dangling pointers if `w.key_buf` reallocates. Once all keys are decoded, a single pass materializes `e.name = string(w.key_buf[e.buf_lo:][:e.buf_n])`.
4. **Ordering and duplicate checks:** `slice.stable_sort_by` sorts either lexicographically by UTF-8 bytes or length-first then lexicographically when `w.length_first` is set (for canonical CBOR). When `w.no_dups` is set, adjacent equal scalar keys halt the walk with `Refused{..., .No_Spelling}`.

### Tabular Row Expansion

Tabular documents (`tape.Tabular_Ext`, such as CSV/TSV) store column headers once instead of repeating key nodes per row. When `$TABLES` is true and `tree_next` opens an object:

- **Unsorted walk:** `open_row` calls `tape.children(w.reader, at, w.allocator, .Group)`. If the object is a tabular row (`p == .Found && c.keys_n != 0`), `w.in_row` is set and subsequent `tree_next` calls stream cells with `tape.next_child`, placing each cell's synthetic column key token in `w.cell` and setting `step.cell = true`.
- **Sorted walk:** `sort_members` materializes the row's `(cell, key, value)` pairs into `w.pairs`, so sorted iteration emits tabular cells through the exact same pair loop.

### Facts, Styles, and Markup Handling

`Tree` tracks format metadata attached via `tape.Fact` (comments, tags, styles, and markup metadata) through two bitsets: `holds` (fact kinds the target format can represent) and `dropped` (fact kinds present in the written subtree that were not emitted):

- **Subtree scoping:** For `opts.node == tape.ROOT`, `w.dropped` starts at `doc.present - holds`. For a non-root subtree, `tree_start` scans only facts within `opts.node ..< w.end` (plus `tape.spelled_facts` for the kinds a `.Styles` or `.Dates` document spells in its nodes) so facts outside the subtree are never reported dropped.
- **Cursor advance vs. exponential search:** In unsorted walks, `node_facts` advances `w.fact` monotonically, folding any skipped held facts into `w.dropped`. Under `sort_keys`, visits are non-monotonic, so `node_facts` locates each node's slice with `facts_from` (an exponential-gallop binary search starting from `w.fact`). On `tree_end`, any remaining unvisited held facts — or held facts attached to `.Key` nodes when `sort_keys` is active — are added to `w.dropped`.
- **Markup `#text` detection (`holds_text`):** Checks whether an object (or tabular row via `tape.row_table_keys`) contains a `#text` member (`tape.is_text_key` when `markup` is true, or decoded key text matching `tape.TEXT_KEY` otherwise), letting markup pretty-printers suppress indentation whitespace around mixed text content.

---

## Streaming Tokens (`tokens.odin` and `token_tape.odin`)

Two layers support streaming token production and consumption: a lightweight grammar state machine (`Sequence`) and a whole-document token buffer (`Token_Tape` / `Tape_Writer`).

### Grammar Tracker (`Sequence`) and Document Driver (`tokens_of`)

`Sequence` (`tokens.odin`, 128 bytes on 64-bit) validates a stream of `Token_Kind` values and reports each token's structural `Place` (`depth`, `first`, `object`, `value`, `root`, `empty`):

- **Inline level stack:** Stores up to `TOKEN_LEVELS` (64) container flags (`.Object`, `.Filled`, `.Key`) inline and spills/frees via `hook.grow_stack` / `hook.free_stack`. Because `levels` points into `inline`, `Sequence` must not be copied after `sequence_start`.
- **Strict validation:** `sequence_take` enforces container pairing, alternating `.Key`/value pairs inside objects, single-root vs. `framed` multi-root streams, and `max_depth` (defaulting to `tape.DEFAULT_DEPTH` when `<= 0`). Invalid transitions leave `Sequence` unchanged and return `Refused{taken, .Malformed}`. `sequence_done` checks `depth == 0 && (has_root || framed)`.
- **Rollback support:** Private `Sequence_Mark`, `sequence_mark`, and cold `sequence_undo` snapshot `(depth, top, has_root)` so callers can advance `Sequence` and cleanly undo the transition if a downstream allocation fails.

`tokens_of(doc, node, w, $token, allocator, tag = nil)` drives a `Tree` over `doc` and pushes each node to the caller's `$token` callback, specialized on `$TABLES`:

- `.Number` nodes pass through `number_text` using a stack `NUMBER_ROOM` buffer.
- `.Bytes` nodes pass through `bytes_base64` and emit as `.String`; raw-bytes tags (such as CBOR tag 24 or MessagePack ext) are intentionally omitted because the token is emitted as base64 text rather than raw bytes.
- When `tag != nil` and the document holds `.Tag` or `.Tag_Number`, `node_tags` emits the date a node spells (`tape.date_kind`, named by `tape.DATE_NAMES`, e.g. a MessagePack timestamp or a TOML date-time) in place of its facts, and otherwise each `.Tag` span and each `.Tag_Number` number (`tape.fact_number`) in document order. A `Token_Tape` holds every spanned fact kind (`token_tape_fact`, `token_tape_attribute`) on the next token it takes.

### Buffered Token Tape (`Token_Tape`) and `Tape_Writer`

Formats whose layout requires inspecting a complete tree before emitting bytes (TOML, XML, HTML, YAML, and `grow_header` delimited output) buffer streaming tokens into a `Token_Tape` (`token_tape.odin`) and hand the resulting `tape.Document` to their normal `Write_Out`:

- **Storage and inline stack:** Buffers nodes in `nodes: [dynamic]tape.Node`, scalar payloads in `texts: [dynamic]u8`, overflow child counts (`>= tape.MAX_CHILDREN`) in `counts: [dynamic]tape.Child_Count`, and open container indices/counts in an inline 16-entry `open_inline` stack (spilled via `hook.grow_stack`, freed via `hook.free_stack`). Like `Sequence`, `Token_Tape` is self-referential and must not be copied after `token_tape_start`.
- **Framed mode and reuse:** When `framed` is true, `token_tape_start` seeds a synthetic root `.Array` at node 0 so any number of streamed root values become array elements. `token_tape_reset` clears the buffers back to that synthetic root while retaining backing capacity for subsequent batches.
- **Validated ingestion (`token_tape_take_under` / `token_tape_take`):**
  1. Validates `text`: `.Key` and `.String` must be valid UTF-8 via `kernel.utf8_valid_fast` (setting `tape.SPELLING_ASCII` for pure ASCII); `.Number` must pass `scan_json_number(b, true)`. Bad text returns `Refused{taken, .No_Spelling}`.
  2. Advances `seq` via `sequence_take`, optionally recording a `sequence_mark` when `$ROLLBACK` is true.
  3. If `skip_root && place.root`, returns immediately without pushing into the tape (allowing callers that manage an outer root wrapper to share grammar tracking).
  4. Appends the payload and node via `token_tape_push` and patches container span/child count on `.Close`. On any OOM, it truncates `t.texts` and `t.nodes` back to their prior lengths and — when `$ROLLBACK` is true — calls `sequence_undo(seq, mark)`, leaving both `Sequence` and `Token_Tape` unchanged.
- **`TOKEN_FORMAT` and borrowed documents:** `token_tape_document` finalizes the synthetic framed root (if any), sorts `t.counts` by node index when `len > 1`, and returns a borrowed `tape.Document` pointing at `t.texts`, `t.nodes`, `t.counts`, and the static `TOKEN_FORMAT` (`name = "tokens"`, `caps = {.Json_Numbers}`, `dups = .Last`, `spell.number_strict`, direct slice `same_text`, and `tape.text_hash`). Because strings are already decoded UTF-8 and numbers are already strict RFC 8259 decimal, downstream writers hit the lossless fast paths on both.
- **`Tape_Writer`:** Wraps a `Token_Tape`, `Write_Out`, `Options`, `io.Writer`, `allocator`, and `spec`. `tape_writer_start` rejects non-root `opts.node` (`Bad_Option{"node"}`); `tape_writer_end` verifies `token_tape_done`, borrows the document via `token_tape_document`, dispatches to `to_sink` or `to_buffer`, and always cleans up via `defer tape_writer_drop(w)`.

---

## `lib/ops/edit`: Sparse Overlay and Refusal Model

`lib/ops/edit` mutates any built `tape.Document` without copying untargeted subtrees and commits edits while preserving untargeted source bytes verbatim.

### Error and Refusal Taxonomy (`error.odin`)

Every overlay mutation and commit returns `Error` — a union of `Refusal`, `tape.Fault`, `tape.Exceeded`, `tape.Bad_Option`, and `runtime.Allocator_Error`. Structured `Refusal` values carry `(detail, at, node, kind, group)` and belong to three `Refusal_Group` categories:

| Group | Meaning | Behavior under `Options.reflow = true` |
|---|---|---|
| `Format_Impossible` | Structurally or syntactically impossible in the target format (`.No_Document`, `.Partial_Document`, `.Bad_Handle`, `.Bad_Path`, `.Wrong_Container`, `.Bad_Position`, `.Bad_Order`, `.Bad_Xml_Comment`, `.Bad_Name`, `.Void_Content`, `.Root_Shape`, `.Empty_Markup_Array`, `.Nested_Markup_Array`, `.Text_Markup`, `.Fact_No_Place`, `.Unspellable_Value`, `.Invalid_Result`) | Always refused |
| `Layout_Conflict` | Local splicer cannot preserve the surrounding layout byte-locally (`.Layout_Reflow_Needed`, e.g., duplicate keys or reordering `#text` runs) | Rewrites only the smallest enclosing container and reports its output range in `Commit_Result.rewritten` |
| `Alias_Unshare` | Edits through YAML aliases or merge keys (`.Alias_Edit_Requires_Reflow`) | Unshares and rewrites the affected range, reporting it in `Commit_Result.rewritten` |

`Options` carries `budget`, optional sibling `target` format, fallback indentation (`indent`, `tab`), `reflow`, and `own_src` (which transfers `Commit_Result.bytes` ownership onto the `tape.Document` returned by `splice_document`).

### Handle-Addressed `Overlay` and `Container_Delta` (`overlay.odin`, `overlay_container.odin`)

`Overlay` layers sparse edits over an immutable `base: ^tape.Document` (refusing nil, empty, or partial documents):

- **Address-stable generational handles:** `Edit_Node`s live in a `handle_map.Dynamic_Handle_Map(Edit_Node, Handle)` backed by `core:container/xar`. Handles remain stable across growth and successive edits; `get_node_by_idx` exposes raw slot lookup for compact query handles (with the caller invariant that freed slots are never reused across live references). Short scalar payloads (`<= 16` bytes of `.String`, `.Number_Text`, `.Raw`, or `.Bytes`) store directly inside `Edit_Node.inline_buf` (`val_inline = true`), avoiding heap allocations; this self-referential slice relies on `xar`'s address stability.
- **Three node states without ancestor copying:**
  - `.Ancestor`: untouched base node on the path to an edited descendant (`members` and `delta` stay empty).
  - `.Replaced`: replaced scalar, new `.Array`/`.Object`, or `.Base_Ref` referencing another base subtree. Replacing a base container prunes descendant entries from `by_base` (`prune_base_descendants`) while detaching them with `base_ref` so held query handles stay readable.
  - `.Container_Delta`: sparse structural mutations on a base (or `.Base_Ref`) container via heap-allocated `Container_Delta` (`deleted_keys`, `inserted_members`, `renamed_members`, `deleted_indices`, `inserted_elems`, `order`).
- **Lazy parent linking:** `handle_for_base` without an explicit parent marks `ov.unlinked_parents = true` so simple leaf edits avoid building a parent index. Structural commits and materialization call `ensure_linked`, which builds `ov.parents` once in a single linear pass and links ancestor chains up to `ov.root`.
- **Fact overrides and `present` cache:** `set_fact` / `del_fact` store per-node `Fact_Override` entries (keyed by `kind`, plus `attr` for `.Attribute`, with a `.Tag_Number`'s `number` set by `set_tag_number`) and maintain `ov.present` as a conservative superset of `base.present` plus active overrides.
- **Effective container views and mutations:** `set_member`, `insert_member`, `del_member`, `rename_member`, `set_element`, `insert_element`, `del_element`, `reorder`, `set_path`, and `del_path` maintain delta invariants (restoring a deleted base key on `set_member` rather than duplicating inserts, chaining/canceling renames, keeping `order` consistent on insert/delete, validating concrete `Name`/`Index` steps upfront in `set_path`/`del_path`, and mutating `.Base_Ref` containers without aliasing `ov.by_base`). `build_effective_slots`, `effective_elements`, and `effective_members` resolve base items, tabular `cell_key` headers, renames, deletions, positional/append inserts, and explicit `order` permutations into one linear view.

---

## Byte-Level Splice Engine and Incremental Tape Splicing

### Byte Splicing and Text Commit Driver (`splice.odin`)

Format composers emit byte-level `Splice` records (`[lo, hi)` in `base.src`, replacement `text`, optional `moves: []Move`, `base_node`, and `Splice_Flags`: `.Subtree_Only`, `.Full_Rewalk`, `.Rewritten`):

- **`apply_splices`:** Sorts splices in place with a deterministic tie-breaker at equal `lo` (move blocks before non-move splices; wider move blocks before narrower ones so nested move blocks enclose their children; shorter non-move insertions `[lo, lo)` before `[lo, hi)` replacements). When no splice carries `moves`, `apply_flat_splices` validates non-overlap, computes the exact output size, and copies in a single pass.
- **Iterative move blocks (`apply_move_splices`):** Handles reordered containers and nested move blocks using an explicit heap `Frame` stack (zero native recursion). Inner splices are located by binary search (`lower_bound_splice_lo`) and straddling edits are refused with `.Layout_Reflow_Needed`. A zero-length inner insertion at a move boundary `m.hi` is assigned to any other non-written move starting at `m.hi`, preventing duplicate emission when adjacent slices are reordered in reverse. Sibling insertions at the outer move block's `s.hi` stay outside the block.
- **Shared text commit driver (`Text_Composer`, `run_text_commit`):** Enforces `commit_guard` (fast-cloning clean overlays and validating sibling-spec targets when `target != doc.format`), checks `req_root`, allocates a temporary scratch arena for composer work, runs `fast_emit` when `!ov.has_structural` or links and runs `struct_emit`, applies splices, and runs either fragment validation (`frag_check`) or full validation (`validate`).
- **Shared utilities:** `validate_order` checks reorder permutations against surviving base items and inserts without integer overflow; `line_start`, `next_line`, `skip_hws`, `trim_left_hws`, `first_on_line`, `line_indent`, `detect_eol`, `default_indent_unit`, `node_byte_span`, `comment_delete_span`, `drop_splices_in_range`, and `append_quoted_escaped` eliminate cold text-splicing duplication across composers.

### Incremental Tape Splicing (`splice_doc.odin`)

When callers want an updated `tape.Document` alongside committed bytes (`commit_document`), `splice_document` avoids a full re-parse whenever every `Splice_Record` is a non-overlapping `.Subtree_Only` value replacement (`!full_rewalk`, non-root, non-`.Held`, same target format):

1. **Fragment re-walking and budget enforcement:** `compute_splice_base_depths` computes the enclosing container depth above each spliced node; each range is re-walked by the format's `Fragment_Walker` (`walk_fragment`), which uses `shift_fragment_tape` to strip synthetic wrapper prefixes and rebase offsets into the new buffer (transferring buffer ownership directly when `strip_nodes == 0`, `strip_bytes == 0`, matching allocator, and neither `.Mapped_Nodes` nor `.Borrowed`; otherwise copying and leaving `SPELLING_PLACED` synthetic column keys unshifted while preserving spelling-encoded `.Style`/`.Tag` bits in `present`). Combined depth (`base_depth + frag_max_depth`) and node count are checked against `Options.budget` (`tape.Exceeded`).
2. **Tape assembly (`assemble_spliced_document`):** Copies untouched node spans, shifts byte offsets using `any_byte_delta` (so canceling length deltas like `+k` followed by `-k` still shift intermediate spans accurately) while leaving `SPELLING_PLACED` keys untouched, patches enclosing ancestor `Node.n` spans via `patch_ancestor_counts`, merges `facts` (preserving ancestor/sibling facts before and after each replaced range while dropping overwritten subtree facts so deleted tags leave no ghost facts) and `counts`, and shifts `Doc_Ext` (`Markup_Ext` scopes and `Tabular_Ext` table indices, falling back to `Full_Builder` on `Html_Ext`, DTD/URI fact changes, or tabular header/node-count changes).

---

## Synthetic Materialization (`materialize.odin`)

`materialize_subtree` converts any `(Overlay, Handle, base_node)` subtree into a standalone `tape.Document` iteratively (explicit `Mat_Frame` stack, zero recursion) so composers can hand reflowed or newly inserted subtrees to a format's standard writer:

- **Untouched and mutated subtrees:** Walks untouched base containers directly from `base.nodes` (expanding `Tabular_Ext` rows via `tape.children` so column headers become explicit `.Key` nodes) and mutated containers via `effective_elements` / `effective_members`.
- **Optional transforms (`Materialize_Options`):** Supports `wrap_key`, `root_style`, `track_handle`/`tracked_node`, `.Dedup_Keys` (last-wins, linear for small objects and map-backed past the inline threshold), `.Flatten_Arrays` (for markup repeated elements), `.Attributes` / `.Skip_Root_Attributes`, `.Skip_Root_Tags`, and `.Include_Root_Comments` / `.Include_Root_Foot`.
- **Lossless scalars and metadata:** Preserves whole floats (`1.0`, `-0.0`) and non-finite floats (`NaN`, `Infinity`, `-Infinity`), materializes each node's `tape.style` as a `.Style` fact holding the style in `value_at`, `.Tag` text from `Document.facts` and a spelled date's name, anchors, aliases, instructions, document types and directives as their text, `.Namespace` facts as they are, `.Tag_Number` as its number (a wide one in its `Doc_Ext.tag_numbers`), and attributes with their decoded values as written (no escaping), sorts overflow `Child_Count` entries ascending by node index so `tape.child_count` binary search holds, and marks `.Tolerated` when a caller supplies `target_format` so format writers escape decoded UTF-8 instead of raw-copying it. When `target_format == nil`, it attaches static `MATERIALIZED_FORMAT`.

---

## Shared vs. Format-Owned Composers

Two multi-format composer engines live in `lib/ops/edit` because their wire/syntax families share one structural algorithm parameterized by a callback table:

- **Binary family (`compose_binary.odin`, used by CBOR and MessagePack):** `commit_binary` takes a `Binary_Spec` (`head_len`, `is_indefinite`/`put_indefinite`/`put_break`, `put_head`, `put_key`, `put_base_key`, `emit_tags`, `spell_value`, `validate`, and `Binary_Flags`: `.Same_Family`, `.Strict`, `.Sorted_Maps`, `.Length_First`, `.No_Prefix_Tags`, `.Spell_Containers`). It runs iteratively on a `Binary_Frame` stack, copies untouched compatible subtrees verbatim, emits tags, detects container head length changes (`head_len`) so shrunk non-minimal heads force `full_rewalk`, upgrades indefinite containers under `.Strict`, preserves non-string base keys via `put_base_key`, and sorts modified maps in place with heapsort (`sort_encoded_pairs`) when `.Sorted_Maps` is set.
- **Markup family (`compose_markup.odin`, used by XML and HTML5):** `commit_markup` wraps `run_text_commit` with a `Markup_Spec` (`element`, `is_name`, `is_void`, `comment_valid`, `spell_content`, `spell_attr_val`, `validate`, `self_closing`, `case_fold`, `multi_root`). It supports fast-path `.Raw` leaf splices, element text/object/array replacement (expanding self-closing `<a/>` tags and attaching `.Comment_Foot`), attribute insert/delete/update (preserving quotes, expanding boolean attributes, quoting unquoted values only when needed, and matching names with `case_fold` for HTML5), non-contiguous comment replacement (preserving intervening PIs/DOCTYPE and enforcing XML `--` rules unless overridden by `comment_valid`), tag renames, child slot edits and move-block reorders, and opt-in `reflow` when reordering elements mixed with `#text`.

Formats with distinct syntax and layout rules — `json` (JSON/JSONC/JSON5 flow/multiline punctuation and duplicate-key reflow), `toml` (tables, dotted keys, inline tables, arrays of tables), `dsv` (header columns and CSV/TSV cell quoting), and `yaml` (block/flow indentation, anchors, aliases, merge keys) — own their composers in their respective format packages and call into `lib/ops/edit`'s overlay, splice, materialization, and incremental tape-splicing primitives.

---

## Testing

The package test suites live in `lib/ops/write/test/` and `lib/ops/edit/test/` (both strictly format-free, using self-contained mock formats and parsers):

- **`lib/ops/write/test/out_text_test.odin`:** Exercises `Out` buffer and sink modes, `put`/`put_byte`/`put_long`/`drain`/`line_indent`, nil/short/OOM allocator safety and sticky-error scratch reuse, `text_of_token`/`step_key_text`, direct and decoded `bytes_base64` with OOM, `number_text` across `.Json_Numbers`/`.Binary`/re-encoded/wide/non-finite inputs, `is_json_number`, and `comment_body`.
- **`lib/ops/write/test/tokens_tree_test.odin`:** Exercises `Sequence` grammar rules, stack spilling past 64 levels, and out-of-range kinds; `Token_Tape` inline spill, UTF-8/number validation, framed reset, and OOM rollback; `Tape_Writer` buffer/sink/error handling; `tokens_of` with objects, arrays, tabular rows, and binary/text tags; `Tree` frame spilling, `tree_parent`/`tree_open_count`/`tree_is_last`, `sort_members` (including tail-scratch `in_scratch` pinning, `length_first`, and `no_dups`), `holds_text`, `tree_check_root` cut ordering, and subtree/key fact drop accounting.
- **`lib/ops/edit/test/overlay_test.odin`:** Exercises overlay init/refusal/nil guards, handle stability, inline vs. heap byte storage, fact overrides and `present` cache, lazy linking and `prune_base_descendants`, `move_node_payload`, `clone_overlay`, chained container deltas, renames, `.Base_Ref` isolation, `reorder`, `set_path`/`del_path` validation, escaped and tabular keys, and allocator-failure sweeps.
- **`lib/ops/edit/test/splice_materialize_test.odin`:** Exercises flat and move splice engines (including reverse-order boundary insertions, nested moves, `rewritten`, `validate_order`, and `nil_allocator` OOM), `run_text_commit`, `shift_fragment_tape` (`.Mapped_Nodes`, `SPELLING_PLACED`, spelling-encoded facts), `splice_document` (comments, canceling byte deltas, `Markup_Ext`/`Html_Ext`, depth/node budgets, `full_doc`, bounded caller arena), and `materialize_subtree` (sorted overflow `Child_Count`, `Tabular_Ext`, float edge cases, `.Style`/`.Tag`, `.Dedup_Keys`, `.Flatten_Arrays`, `.Attributes`).
- **`lib/ops/edit/test/composers_test.odin`:** Exercises `commit_binary` (verbatim copies, shrunk heads, deleted tags, `.Strict` upgrades, `.Sorted_Maps`/`.Length_First`, integer `put_base_key`, indefinite containers, OOM sweeps) and `commit_markup` (XML and HTML5 attributes, `comment_valid`, `case_fold`, non-contiguous comments with PIs, `<a/>` expansion, `#text` reflow, void/array refusals, tag renames, OOM sweeps).
