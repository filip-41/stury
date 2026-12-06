# Output and Byte-Preserving Edits (`lib/ops/write`, `lib/ops/edit`)

`lib/ops/write` provides format-agnostic serialization primitives: buffered and streaming `Out`, lossless scalar extraction, iterative `Tree` traversal, `.Group` array grouping, and streaming `Sequence`/`Token_Tape`. `lib/ops/edit` provides format-agnostic byte-preserving mutation: a sparse handle-addressed `Overlay`, a byte and move splice engine, incremental tape splicing, and synthetic subtree materialization. Shared binary and markup edit composers live in `lib/codec/binary` and `lib/codec/markup`.

Both packages depend only on `lib/base/{kernel,spell}` and `lib/core/{hook,tape,docbuf}` (never importing each other or any format package), hold no mutable global state, and take explicit allocators for all buffers and stacks. Human-facing tables live in `render`.

## 1. `lib/ops/write`: Buffered Output, Traversal, and Token Streams

### Options, Errors, and Drivers (`write.odin`)

- **`Options` (32 B):** `node`, `indent`, `tab` (`compact(opts)`), `sort_keys`, `ascii`, `framing` (`.None`, `.Lines`, `.Seq`), `header`/`grow_header`, and `format: tape.Format_Options`.
- **`Error`:** Union of `Refused{node, Refusal}` (`.No_Spelling`, `.Not_A_Table`, `.Row_Keys`, `.Partial`, `.Malformed`), `runtime.Allocator_Error`, `io.Error`, and `tape.Bad_Option`. `typed_error` maps `tape.Error` (unexpected read/budget variants become `Refused{0, .Malformed}`).
- **`to_buffer` and `to_sink`:** Wrap format `Write_Out` callbacks (`proc(out: ^Out, doc: ^tape.Document, spec: u8, opts: Options, alloc: runtime.Allocator) -> (tape.Facts, Error)`). `to_buffer` pre-sizes from `size_hint(doc, opts)` (capped at `max(int) / 2`); `to_sink` rejects `sink.procedure == nil` (`Bad_Option{"sink"}`) and streams through `SINK_BYTES` (64 KiB).

### Buffered `Out` (80 B, Non-Copyable After `out_start`, `fast_out.odin`)

| Mode | Trigger | Initial Size | On Full |
|---|---|---|---|
| Buffer | `sink.procedure == nil` | `max(hint, ROOM_MAX)` | Doubles via `runtime.non_zero_mem_resize` |
| Sink | `sink.procedure != nil` | `SINK_BYTES` (64 KiB) | Flushes `buf[:cursor]` to `sink`, resets `cursor = 0` |

`room(out, n)` reserves `n <= ROOM_MAX` (4096 B) inline before cold `refill`. `put` copies `<= ROOM_MAX` inline and streams larger slices via `put_long`/`flush_slice` (chunking `SINK_BYTES` directly in sink mode). `put_byte` stores inline, `line_indent` writes `\n` plus repeated 8-byte `fill` words when `n <= size - cursor - 8` (falling back to `line_indent_long`), and `drain` flushes sinks.

Two invariants govern capacity and sticky errors:

1. `out_start` guarantees at least `ROOM_MAX` bytes (`alloc_bytes` rejects nil or short returns as `.Out_Of_Memory`). If a custom allocator returns a short block `< ROOM_MAX` on resize, `grow_buf` frees it, zeroes `(buf, size)`, and latches `.Out_Of_Memory`; `put`, `put_byte`, and `line_indent` guard `refill != nil`.
2. The first error latches `out.err` and resets `cursor = 0`; later `refill` calls hand back `out.buf` as scratch so writers avoid per-byte error checks and inspect `out.err` at loop boundaries. `flush_slice` flags `.Short_Write` (`<= 0`) and `.Invalid_Write` (`> len(left)`). `out_finish` transfers `buf[:cursor]` (`nil` when empty) or drops it on error.

### Scalar Extraction (`text.odin`)

- **`text_of` / `text_of_token`:** Returns a zero-copy slice of `doc.src` when `.String`/`.Plain`, `SPELLING_DECODE == 0`, and not `.Held`; otherwise grows `Tree.scratch` (min 256 B) and decodes via `tape.node_text`. `step_key_text` unifies tabular `w.cell` and `s.key`.
- **`number_text(w, at, buf: ^[NUMBER_ROOM]u8)` (40 B stack buffer):** Four-step ladder for RFC 8259 decimal text:
  1. Zero-copy `doc.src` when `.Json_Numbers in caps`, `NUMBER_KIND == 0`, and not `.Held`.
  2. `.Binary` formats delegate via `tape.node_text` into `buf` or `w.scratch`.
  3. Direct `tape.span_bytes` verified by `is_json_number`.
  4. Cold `number_text_slow`: tries `Format.decode` (`role = .Key`), else `tape.node_number` formatted via `spell.put_{i64,u64,f64}` (non-finite or unspellable `.Wide` returns `false`).
- **`bytes_base64` and `comment_body`:** `bytes_base64` reserves `room + max_enc` upfront in `w.scratch` when decoding needs scratch so encoding cannot reallocate under the decoded bytes. `comment_body` strips `fact_lead` and `fact_tail` widths.

### Iterative Traversal (`tree.odin`, `tree_sort.odin`, `group.odin`, `group_scan.odin`)

`Tree` walks any `tape.Document` (or subtree at `opts.node`) with no native recursion.

- **Layout and stack:** Hot fields fill cache line 0 (`offset_of(Tree, facts) == 64`). Inline `Tree_Frames` (`[64]Frame`, 28 B each) avoids heap allocation up to 64 levels, spilling via `hook.grow_stack`. `tree_check_root` validates `opts.node` in `u64` bounds and refuses `.Cut` roots or any `CONTAINER_PARTIAL` node with `Refused{..., .Partial}`.
- **Specialized `tree_next(w, $FACTS, $TABLES)`:** Specializes at compile time on `doc.present & holds != {}` and `Tabular_Ext`, yielding `.Scalar`, `.Open`, `.Close`, or `.Done` steps and skipping container keys (`k.kind > .Plain`) in unsorted objects. `group.odin` and `group_scan.odin` (`Grouped_Doc`) iteratively group repeated sibling keys of `.Group` documents (XML, HTML) into synthetic `.Array` nodes when writing to non-grouping formats.
- **Sorted objects (`tree_sort.odin`):** `sort_members` pushes `Pair` slices onto shared reusable `w.pairs` (popped on close), sorting up to 64 entries on the stack via `slice.stable_sort_by` (lexicographic UTF-8 or `length_first` for canonical CBOR; `no_dups` refuses adjacent equal scalar keys). Keys decoded into `w.scratch` (`in_scratch`) copy into contiguous `w.key_buf` by `(buf_lo, buf_n)` offsets and materialize after all keys decode so buffer growth cannot dangle pointers.
- **Tabular rows and facts:** Unsorted rows stream cells via `tape.children`/`next_child` (`step.cell = true`); sorted rows materialize into `w.pairs`. `holds` and `dropped` track unpreserved facts scoped strictly to `opts.node ..< w.end` (plus spelled `.Styles`/`.Dates`). Unsorted walks advance `w.fact` monotonically; sorted walks use exponential-gallop `facts_from`. `holds_text` detects `#text` members to suppress pretty-print indentation in mixed markup.

### Streaming Tokens (`tokens.odin`, `token_tape.odin`)

- **`Sequence` (128 B, non-copyable):** Inline 64-level stack (`hook.grow_stack` spill) validating container pairing, object key/value alternation, single vs. `framed` multi-root streams, and `max_depth` (`Refused{taken, .Malformed}`). `sequence_mark` and `sequence_undo` roll back transitions on downstream OOM.
- **`tokens_of`:** Drives `Tree` into a `$token` callback, converting `.Bytes` to base64 `.String` (omitting raw-bytes tags) and emitting `.Tag`, `date_kind`, and `fact_number` tags when `tag != nil`.
- **`Token_Tape` and `Tape_Writer` (non-copyable):** Buffers tokens (`nodes`, `texts`, `counts`, 16-entry inline open stack) for layout-dependent writers (TOML, XML, HTML, YAML, `grow_header` DSV). Validates UTF-8 (`SPELLING_ASCII`) and strict RFC 8259 numbers (`Refused{.No_Spelling}`), rolls back `texts`/`nodes`/`Sequence` atomically on OOM when `$ROLLBACK`, supports reusable `framed` batches (`token_tape_reset`), and exposes a borrowed `tape.Document` under static `TOKEN_FORMAT` (`.Json_Numbers`, direct UTF-8 fast paths). `Tape_Writer` rejects non-root `opts.node` and always cleans up in `tape_writer_end`.

## 2. `lib/ops/edit`: Sparse Overlay, Splicing, and Composers

### Refusal Taxonomy (`error.odin`)

`Error` unites `Refusal{detail, at, node, kind, group}`, `tape.Fault`, `tape.Exceeded`, `tape.Bad_Option`, and `runtime.Allocator_Error`:

| `Refusal_Group` | Meaning | Under `Options.reflow = true` |
|---|---|---|
| `Format_Impossible` | Syntactically or structurally impossible in target format (`.No_Document`, `.Partial_Document`, `.Bad_Handle`, `.Bad_Path`, `.Wrong_Container`, `.Bad_Position`, `.Bad_Order`, `.Bad_Xml_Comment`, `.Bad_Name`, `.Void_Content`, `.Root_Shape`, `.Empty_Markup_Array`, `.Nested_Markup_Array`, `.Text_Markup`, `.Fact_No_Place`, `.Unspellable_Value`, `.Invalid_Result`) | Always refused |
| `Layout_Conflict` | Local splicer cannot preserve surrounding layout (`.Layout_Reflow_Needed`) | Rewrites smallest enclosing container; reports range in `Commit_Result.rewritten` |
| `Alias_Unshare` | Edit through YAML alias or merge key (`.Alias_Edit_Requires_Reflow`) | Unshares and rewrites affected range; reports `rewritten` |

### Handle-Addressed `Overlay` (`overlay.odin`, `overlay_container.odin`, `overlay_path.odin`, `overlay_value.odin`, `overlay_view.odin`)

`Overlay` mutates an immutable non-empty, non-partial `base: ^tape.Document` without copying untouched subtrees.

- **Address-stable handles:** `Edit_Node`s live in `handle_map.Dynamic_Handle_Map` backed by `core:container/xar`. Scalars up to 16 B store inline in `Edit_Node.inline_buf` (`val_inline`, relying on `xar` address stability).
- **Three node states:** `.Ancestor` (untouched path to an edited descendant), `.Replaced` (scalar, new container, or `.Base_Ref`; replacing a base container calls `prune_base_descendants` while detaching held handles with `base_ref`), and `.Container_Delta` (sparse `deleted_keys`, `inserted_members`, `renamed_members`, `deleted_indices`, `inserted_elems`, `order`).
- **Lazy parent linking:** Leaf edits defer parent indexing (`unlinked_parents = true`); structural commits call `ensure_linked` once in linear time.
- **Facts and container views:** `set_fact`, `del_fact`, and `set_tag_number` maintain `Fact_Override` entries and conservative `ov.present`. Mutations (`set_member` through `del_path`) cancel or chain renames, restore deleted base keys on re-set, keep `order` consistent, and isolate `.Base_Ref` containers. `build_effective_slots`, `effective_elements`, and `effective_members` resolve base items, tabular headers, deltas, and `order` linearly.

### Byte Splicing and Incremental Tape Splicing (`splice.odin`, `splice_doc.odin`, `splice_doc_assemble.odin`, `composer_helpers.odin`, `format_helpers.odin`)

- **`apply_splices` (`splice.odin`):** Sorts `Splice` records (`[lo, hi)`, `text`, optional `moves`, `Splice_Flags`: `.Subtree_Only`, `.Full_Rewalk`, `.Rewritten`) deterministically at equal `lo` (moves before non-moves, wider moves enclosing narrower ones, insertions `[lo, lo)` before replacements). Flat splices (`apply_flat_splices`) check non-overlap and copy in one pass. Move blocks (`apply_move_splices`) run iteratively on a heap `Frame` stack, finding inner splices via binary search, refusing straddling edits (`.Layout_Reflow_Needed`), and assigning boundary zero-length inserts at `m.hi` to any non-written move starting at `m.hi` so reverse reorders do not duplicate inserts.
- **`run_text_commit`:** Guards clean overlays and sibling targets (`commit_guard`), runs `fast_emit` (non-structural) or `ensure_linked` + `struct_emit` in a scratch arena, applies splices, and validates via `frag_check` or `validate`.
- **Incremental `splice_document` (`splice_doc.odin`, `splice_doc_assemble.odin`):** Avoids a full re-parse when every splice is a non-overlapping, non-root `.Subtree_Only` replacement on a non-`.Held`, same-format document:
  1. Computes enclosing `base_depth`, re-walks each replaced span via the format's `Fragment_Walker` (`shift_fragment_tape` strips wrapper prefixes and rebases offsets, transferring ownership when zero-strip, unmapped, and matching-allocator, and leaving `SPELLING_PLACED` unshifted), and enforces `Budget.{depth, nodes}`.
  2. `assemble_spliced_document` shifts untouched offsets whenever `any_byte_delta` holds (even if deltas cancel to 0), patches ancestor `Node.n` via `patch_ancestor_counts`, merges `facts` (dropping overwritten subtree facts) and `counts`, and shifts `Markup_Ext`/`Tabular_Ext` (falling back to `Full_Builder` on `Html_Ext`, DTD/URI fact changes, or tabular header/node-count changes).

### Synthetic Materialization and Shared Composers

- **`materialize_subtree` (`materialize.odin`, `materialize_facts.odin`):** Iteratively (`Mat_Frame` stack) builds a standalone `tape.Document` for reflowed or inserted subtrees, expanding `Tabular_Ext` rows, supporting `Materialize_Options` (`.Dedup_Keys`, `.Flatten_Arrays`, `.Attributes`, root comment/tag/attr skips, `wrap_key`, `track_handle`), preserving whole/non-finite floats and all facts, styles, dates, namespaces, and wide tags, sorting overflow `counts`, and marking `.Tolerated` when `target_format != nil` (else `MATERIALIZED_FORMAT`).
- **`lib/codec/binary` (`compose.odin`, `compose_emit.odin`):** Iterative `Binary_Frame` composer shared by CBOR and MessagePack, parameterized by `Binary_Spec` (`Binary_Flags`: `.Same_Family`, `.Strict`, `.Sorted_Maps`, `.Length_First`, `.No_Prefix_Tags`, `.Spell_Containers`). Copies untouched compatible subtrees verbatim, flags `full_rewalk` on shrunk heads, upgrades indefinite containers under `.Strict`, preserves non-string `put_base_key`, and heapsorts modified maps when `.Sorted_Maps` is set.
- **`lib/codec/markup` (`compose.odin`, `compose_delta.odin`, `compose_replace.odin`, `compose_spell.odin`):** Wraps `run_text_commit` for XML and HTML5 with `Markup_Spec` (`case_fold`, `self_closing`, `multi_root`, `is_void`, `comment_valid`). Supports `.Raw` splices, `<a/>` expansion, attribute edits (preserving quotes and expanding booleans), non-contiguous comment edits preserving PIs and DOCTYPE, tag renames, move-block reorders, and opt-in `reflow` on mixed `#text` reorders.
- **Format-owned composers:** `json`, `toml`, `dsv`, and `yaml` implement syntax-specific layout composers over `lib/ops/edit`.

## Key Files and Testing

- **`lib/ops/write/`:** `write.odin`, `fast_out.odin`, `text.odin`, `tree.odin`, `tree_sort.odin`, `group.odin`, `group_scan.odin`, `tokens.odin`, `token_tape.odin`.
- **`lib/ops/edit/`:** `error.odin`, `overlay.odin`, `overlay_container.odin`, `overlay_path.odin`, `overlay_value.odin`, `overlay_view.odin`, `splice.odin`, `splice_doc.odin`, `splice_doc_assemble.odin`, `materialize.odin`, `materialize_facts.odin`, `composer_helpers.odin`, `format_helpers.odin`.
- **`lib/codec/{binary,markup}/`:** `lib/codec/binary/compose.odin`, `lib/codec/binary/compose_emit.odin`, `lib/codec/markup/compose.odin`, `lib/codec/markup/compose_delta.odin`, `lib/codec/markup/compose_replace.odin`, `lib/codec/markup/compose_spell.odin`.
- **Tests:** `lib/ops/write/test/` (`lib/ops/write/test/out_text_test.odin`, `lib/ops/write/test/tokens_tree_test.odin`) and `lib/ops/edit/test/` (`lib/ops/edit/test/overlay_test.odin`, `lib/ops/edit/test/splice_materialize_test.odin`), running format-free mock tests with OOM sweeps and allocator failure injection.
