# Tape, Hook Protocol, and Read Pipelines (`lib/core/tape`, `lib/core/hook`, `lib/core/docbuf`, `lib/ops/build`)

Stury's reading pipeline is split across four format-neutral packages (plus shared binary streaming/parallel helpers in `lib/codec/binary`):

1. **`lib/core/tape`:** 16-byte preorder value tape (`Token`/`Node`), immutable `Document` (120 B), format descriptors (`Format`/`Reads`), compiled path tries (`Step`/`Demand`), lazy indexing (`Doc_Index`, `Line_Index`), and framed record/streaming headers (`Records`, `Pieces`).
2. **`lib/core/hook`:** Compile-time `Protocol` connecting walks to consumers, memory-budget allocators, walk container stacks, streaming piece carryover (`Piece_State`), open-key duplicate checks (`Open_Keys`), and packed walk errors (`Walk_Result`).
3. **`lib/core/docbuf`:** Shared `Document` and `Doc_Ext` assembly buffer (`docbuf.odin`, `facts.odin`, `remap.odin`) used by build, write, and edit paths.
4. **`lib/ops/build`:** Monomorphic drivers turning any format walk into validation (`No_Hooks`), full builds (`Builder`), document-free single-path lookup (`Finder`), multi-path partial documents (`Scanner`), post-build `query`, piece-wise streaming, framed record batches, and multi-threaded builds.

None of these packages import any format package. Formats import `tape`, `hook`, and `build`, publish static rodata `Format` and separate `Reads` tables (so unused parsers dead-strip), and validate hook types at compile time with `hook.check`. Aside from read-once OS page-size atomics in `reserve_unix.odin` / `reserve_windows.odin`, there is no global mutable state. Built `Document`s are immutable and safe to share lock-free across threads; cursors and indexes are per-thread. `tape` and `docbuf` have no OS imports on Wasm/freestanding; `hook` adds `core:sync` for `Locked_Allocator`, compiled out on single-threaded Wasm.

## 1. Value Tape, `Document`, `Format`, and Indexing (`lib/core/tape`)

### 16-Byte `Token` / `Node` Layout

```odin
Token :: struct {
	lo:       u64,  // payload byte offset (or 1-based column when SPELLING_PLACED)
	n:        u32,  // scalar payload byte length; container subtree node count in Document
	kind:     Kind, // Null..Plain < Array < Object < End (End is never stored)
	role:     Role, // Value < Key < Comment..Attribute (fact_kind(role) == role - .Comment)
	spelling: u16,  // kind-dependent flags, digit counts, or child count + container style
}
```

`Node_Index` is `distinct u32` (`ROOT = 0`, `NO_NODE = max(u32)`), and builds refuse inputs reaching `NO_NODE`. `kind > .Plain` tests containers; `u8(kind) - u8(.String) <= 1` tests `.String` or `.Plain`. Because `n`, `kind`, `role`, and `spelling` sit in bytes 8..15, `plain_key_hdr` and `plain_key_len` load that 64-bit word at once to verify unescaped `.String`/`.Plain` keys, and `key_word(n)` packs the upper word for `.Expects` matching.

| Category | `lo` / `n` | `spelling` / Storage |
|---|---|---|
| **Scalars and keys** | Payload offset / length (`lo` = 1-based col, `n = 0` when `SPELLING_PLACED`) | Bits 0..4 (`SPELLING_SHARED`): `DECODE` (0), `QUOTED` (1), `LAX` (2, tolerated rule may expand past `n`), `PLACED` (3), `ASCII` (4, advisory). Bits 5..10 free reserve (transient `.Credits` escape credits live on `h.credit`, never in `Token.spelling`). Bits 11..15 format-defined (`SPELLING_TEXT_KEY` = bit 11, `"#text"`). |
| **Numbers** | Payload offset / length | Bits 0..3: `NUMBER_KIND` (`0` = plain decimal); bits 4..8: int digits (sat. 31); bits 9..13: frac digits (sat. 31); bit 14: `NUMBER_EXP`; bit 15: `NUMBER_POINT`. `text_decodes` checks `kind != .Number` first because bit 0 overlaps `SPELLING_DECODE` (number keys always decode). |
| **Containers** | Open byte offset / subtree node count (`next sibling = i + n`; `nodes[0].n == len(nodes)`) | Bits 0..12 (`MAX_CHILDREN = 0x1FFF`, 8191): direct child count (overflows sorted by node in `Document.counts`). Bits 13..14: `CONTAINER_STYLE`. Bit 15: `CONTAINER_PARTIAL`. Flat whole objects satisfy `node.n == 1 + 2 * count` (`±2` stride). |
| **Facts** | Span offset / length | Out-of-line `Document.facts` (sorted by `node`, then source order). `Fact.spelling` packs `lead` (low byte) + `tail` (high byte). `.Attribute` spans `name<gap>value` (`spelling` = name len; `tape.attribute` splits without format; token `kind` carries decode marks via `attribute_token`). `.Tag_Number` stores inline in `value_at` or `.Wide` in `Doc_Ext.tag_numbers` (`fact_number`). `.Style` lives in node `spelling` when `.Styles in flags`, else spanless fact (`tape.style`). `.Dates` stores `Date_Kind` in string `spelling` (`tape.date_kind`). `.Namespace` resolves `{uri}local` via `xmlns` + spanless `.Namespace` facts (`tape.namespace`). |
| **Tabular rows** | Row offset / `1 + cells` | `.Object` without per-row `.Key` nodes; header keys live once in `Tabular_Ext.keys`. |

Streaming writers also share `Token_Kind` (`Object`, `Array`, `Key`, `String`, `Number`, `True`, `False`, `Null`, `Close`).

### `Document`, Ownership, and Format Descriptors

`Document` (120 B) holds `src`, `nodes`, `format`, `partial`, `ext`, `present`, `flags`, `facts`, `counts`, `root_close`, and `allocator`. Keeping `partial` and `counts` inline gives full builds and path scans one document type.

Undecoded scalars slice `doc.src` directly (`node_text`, `span_bytes`). Decoded text writes into caller scratch sized by `text_room`; `node_text_read` loads format state via `Format.text_ext` (such as an XML DTD) when needed.

- **`Doc_Flags`:** `.Owns_Src` (freed on destroy, copied on clone); `.Held` (streaming payload-only `src`, remapped via binary search on `Doc_Ext.held`); `.Borrowed` (borrows tape from a parent `Document`, owns only `partial`); `.Mapped_Nodes` (OS VM reservation: Unix `mmap`/`MAP_NORESERVE` + zero-syscall `nodes_commit` + `munmap` tail trim in `reserve_unix.odin`; Windows `VirtualAlloc` `MEM_RESERVE` + 2 MiB `COMMIT_STEP` + `MEM_DECOMMIT`/`MEM_RELEASE` in `reserve_windows.odin`; allocator fallback in `reserve_other.odin`); `.Stopped`, `.Tolerated`, `.Cut`, `.Dropped`.
- **Single-block extensions:** `Partial` (`partial_block`) and `Doc_Ext` (`ext_make`: `held`, `tag_numbers`, `origin`, `Tabular_Ext`/`Markup_Ext`/`Html_Ext`) pack header and slices into one allocation via `alloc_exact` (rejecting nil or short returns as `.Out_Of_Memory`).
- **`Format` and `Reads`:** Static rodata `Format` publishes contiguous `Format_Id`, default `dups`, refused `Tolerances`, decoding callbacks (`bounds`, `decode`, `room`, `text_ext`, `number`, `same_text`, `key_hash`, `close_end`; binary formats share `stream_text.odin`), and `Caps`: `.Rewalk` (standalone sub-value rewalk), `.Names_Ahead` (tabular headers allow `.Refuse` without building), `.Binary` (decimal decode, `byte N:` errors, `0:0` place), `.Json_Numbers` (`NUMBER_KIND == 0` is valid RFC 8259), `.Walks_Alone`, `.Fold_Css`. `Reads` (`format_reads`) holds dynamic-dispatch pointers. `Duplicates` supports `.Default`, `.First`, `.Last`, `.All` (build-only; paths use `.Last`), `.Refuse`, and `.Group`. `same_keys` (`keys.odin`) compares `Kind` plus decoded text; `key_names` matches decoded text across kinds.

### `Tabular_Ext`, `Demand` Tries, `Doc_Index`, and `Line_Index`

- **`Tabular_Ext` (`tabular.odin`):** Stores header `keys`, power-of-two `slots` (1-based column indices), `dups`, and `Dsv_Options`. Uniform tables (`width != 0`) index row `i` in O(1) at `first_row + i * (width + 1)`. Cells sit at `at + 1 + col`; `row_member_ext` probes `slots` in O(1) when slotted and `unique_keys || dups != .Last`, and `named` points `Children` directly at the unique column (`c.once = true`).
- **`Demand` (`demand.odin`):** `demand_of` compiles `[][]Step` (`Name`, `Index`, `All`, `Slice`, `Descend` plus `Grain` `.Whole`/`.Keys`/`.Exists` and limits) into a single-block preorder CSR trie using a 3.5 KiB stack build buffer. Each 88-byte `Demand_Node` keeps edges, flags, and 64-bit `Name` bitset prefilters (`lengths`, `heads`, `tails`) on cache line 0 and array masks (`neg`, `fills`, `places` for `< 64`) on line 1. `path_settles` and `path_final` guide `stop_early`. Partial misses return `.Not_Loaded`, absent or null returns `.Missing`, and other scalars return `.Wrong_Kind`.
- **Lazy `Doc_Index` (`doc_index.odin`):** Paired with `Document` in `Reader` (not thread-safe; OOM degrades to linear scans). Uses an open-addressed container table (`<= 50%` load) plus a 1-slot MRU cache; each 64-byte `Index_Entry` owns its child slice so cursors survive table growth. Objects above `SMALL_OBJECT` (8) build one combined `Key_Slot` + `Distinct_Member` block (`text_hash` plus `raw_key_eq_short <= 16` B); `<= 8` checks duplicates inline via a 64-bit bitmask cached in `examined`/`repeats`. Arrays of at least `INDEX_ELEMENTS` (16) cache `elements`, and linear walks prefetch `NTH_AHEAD` (64) nodes ahead. `children` classifies whole containers into `Child_Fast` (`.Array`, `.Object`, `.Object_Flat` when `n == 1 + 2*count`, `.Slow`).
- **Lazy `Line_Index` (`place.odin`):** 64 B inside `Doc_Index`. Computes 0-based byte and 1-based line / UTF-8 scalar column (with `origin`). Monotonic queries advance via a backward fused SIMD `\n` + continuation scan (`scan_tail`, zero allocations); random jumps lazily build 512-byte (`LINE_BLOCK`) checkpoints and scan at most half a block.

## 2. Compile-Time Hook Protocol, Budgets, and Errors (`lib/core/hook`)

### `Protocol`, `Regs`, `Action`, and `Capabilities` (`hook.odin`)

Every walk is generic over hook type `H` declaring zero-size `protocol: hook.Protocol(CAPS, LEVELS, ROOMS, KEEPS)`, checked at compile time by `hook.check(H)` (enforcing capability implications: `.Keeps => .Skips`, `.Columns => .Skips`, `.Unkeyed => .Rooms`, `.Cell_Values => .Columns`, `.Number_Blocks => !.Skips`, required fields, and recursive inner `.Keeps` checks). Callbacks thread `Regs{a, b, c: u64}` by value and return `(Regs, Action)`:

- **`Action`:** `.Next`, `.Skip` (validate container/value without emitting inner tokens), `.Rest` (validate remainder hooklessly), `.Keep` (delegate subtree to `Keeps.Whole`), `.Keep_Stubs` (delegate object members, stubbing nested containers), `.Stop`, `.Grow` (grow `.Rooms` and retry).
- **`Capability`:** `.Skips`, `.Unspelled` (skip decimal spelling), `.Number_Blocks`, `.Walk` (re-entrant `walk`), `.Credits` (escape-length credits), `.Windows` (pieces/steps), `.Levels` (`levels_held`/`levels_grow`), `.Rooms` (`Regs.a < End`, `rooms_grow`) plus `.Unkeyed`, `.Keeps`, `.Columns`/`.Cell_Values` (row-0 learning up to `COLUMN_BITS = 63` plus `Replay`), and `.Expects` (stride-48 `Expected_Key{word, head, tail}`, `KEY_MASK`, `[256][2]u64` `Expected_Memo`).

### Budgets, `Open_Keys`, Stacks, and Errors

- **`Memory_Budget` and `Read_Budget` (`budget.odin`):** Tracks live `held` bytes against `Budget.memory`. Two budgets link via `peer` (summed up to 2 hops) so retained output (`main`) and transient `scratch` share one cap without retaining scratch in caller arenas. `hook.scratch` avoids double-wrapping nested walks by reusing matching peered budgets with `limit <= budget.memory`. `refused` distinguishes `Exceeded{.Memory}` from backing OOM.
- **`Locked_Allocator` (`budget.odin`):** Wraps non-thread-safe allocators in `sync.Mutex` (skipped on nil, already locked, `is_thread_safe_heap`, or Wasm). `same_backing` detects identical or symmetric-peer budgets so they are never double-locked.
- **`Open_Keys` (`open_keys.odin`):** Streaming `.Refuse` duplicate detector. Collects keys in `[OPEN_KEYS_INLINE]` (64 x 24 B, spilling via `grow_stack`), checks `<= OPEN_KEYS_PAIRED` (12) plain keys pairwise or via a 128-slot inline open-addressed hash table, and runs `open_keys_finish` on faults or early stops. Allocation failure (`refused != nil`) overrides `repeat` (`NO_REPEAT`) so missed duplicates are never masked.
- **Stacks and probes (`levels.odin`):** Walks spill stack level frames via `deepen` (`WALK_TOO_DEEP`/`WALK_NO_MEMORY`). `probe_stack($BYTES)` touches stack pages top-down (16 KiB Darwin arm64, 4 KiB elsewhere, no-op on Wasm). `grow_stack` and `free_stack` manage inline-plus-spill typed buffers without clobbering existing storage on failure.
- **`Walk_Result` (`u64`) and `tape.Error`:** Packs `at` (bits 16..63), 1-based `detail` (bits 8..15), and 8-bit status (`0`, `Fault_Kind`, or sentinels `WALK_EXPANSION = 0xFA` .. `WALK_TOO_DEEP = 0xFF`). `steps_result` upgrades `WALK_STOPPED` to `WALK_STEPS` at 0 steps. `error_message` and `error_snippet` format diagnostics without allocating.

## 3. Single-Pass Drivers (`lib/ops/build`)

Whole-input drivers (`read_validate`, `read_build`, `read_scan`, `read_find` in `read.odin`) are `#force_inline` monomorphic wrappers. `read_build` and `read_scan` place `Builder` and `Scanner` in uninitialized `[size_of(T)/8]u64` stack buffers so large structs are not zeroed on entry.

| Operation | Hook / Driver | Capabilities | Output |
|---|---|---|---|
| `read_validate` | `hook.No_Hooks` | `.Number_Blocks` | `tape.Error` (zero allocs when depth fits stack) |
| `read_build` | `Builder` (`Rows_Builder`) | `.Levels`, `.Rooms`, `.Number_Blocks` (`+ .Unkeyed`) | Full `tape.Document` |
| `read_find` | `Finder` | `.Skips`, `.Unspelled`, `.Walk`, `.Credits` | `tape.Span_Answer` (no document) |
| `read_scan` | `Scanner` | `.Skips`, `.Levels`, `.Keeps`, `.Walk`, `.Credits`, `.Columns` | Partial `tape.Document` (`tape.answer`) |
| `query` | `Query` over `tape.Reader` | *(no walk)* | `.Borrowed` `tape.Document` |

### `Builder` Internals (`builder.odin`, `builder_finish.odin`, `dups.odin`, `dups_parallel.odin`)

`Builder` (384 B; hot fields in cache line 0) writes tokens flat via `Regs{a = write_ptr, b = open_idx << 32 | child_count, c = depth}` using `[2]u64` stores.

- **Saturated counts:** Containers hitting `MAX_CHILDREN` spill `{open, count}` from stack `COUNTS_STACK` (64) to `scratch`. `builder_reserve_counts` pre-reserves `wide_room(room)` ahead of writes so `.End` never allocates, and `builder_end` sorts `counts`.
- **Five hook variants:** `builder_hook`, `builder_hook_facts` (attaches waiting comments/PIs/doctypes and stably sorts), `builder_hook_kept`, `builder_hook_rows` (`.Unkeyed`), and `builder_hook_stubs` (`CONTAINER_PARTIAL` at depth `h.stubs`).
- **Stack and sizing rules:** `[FRAME_DEPTH]` (1024) inline stack spills via `builder_deepen` (growing `doc.nodes` first when sharing a non-freeing arena). Initial room is `len(src) / bytes_per_node` (16 default; `SCAN_NODES = 64`), capped by `most = node_most(bound, opts)`. Growth requests `max(2*have, have*(1 + 1.25*rest/at))` with `alloc_backoff` halving down to `have + 1`. Under unbudgeted OS heap (`reserve = true`), Darwin (`HEAP_KEEPS_PAGES`) allocates one `libmalloc` block up to `DARWIN_HEAP_MAX_NODES` (256 MiB) (`min(most, max(room, len(src)/2 + 1024))`) because `vm_allocate` demand-pages and caches constant sizes; above 256 MiB (and above `OS_RESERVE_MIN_NODES`, 1 MiB, on other platforms) it uses `nodes_reserve` + in-place `nodes_commit` + `nodes_trim_tail` (`.Mapped_Nodes`). Trimming runs under any `Memory_Budget` (`unused > 0`), or past 50% unused and `> ROOM_SLACK` (1024 B). Lent rooms (`.Lent`) are never trimmed or freed.
- **Duplicates (`dups.odin`, `dups_parallel.odin`):** `dups_scan_object` probes each multi-member object in an open-addressed `Dup_Slot` hash table (`>= 2x` members, min 8 slots) backed by a stack `[128]Dup_Slot` room (zero heap allocs for `<= 32` keys) with a reusable spill slice for larger objects; plain keys hash directly via `tape.text_hash` (`dup_key_hash`). Under `.Refuse` on syntax fault, `partial_repeat` checks the valid prefix so the earliest fault wins. `.First` and `.Last` mark dropped keys in an atomic `u64` bitset and compact nodes, facts, and counts in one pass (`drop_members`). Parallel `segments_dups` checks whole-segment objects locally per worker and resolves seam-crossing keys via `repeats_in` (inline `[16]Hashed_Key` stack buffer for `<= 16` keys, or 128 `DUP_BUCKETS` node-ordered hash buckets probed in parallel without sorting).
- **Budgets:** `depth` in walk and `query`; `nodes` via `most`; `memory` via `Read_Budget` (capping growth at half remaining budget for companion slices); `steps` on container opens.

### `Finder`, `Scanner`, `stop_early`, and `query`

All three share `step_match.odin` (jq null/wrong-kind rules, `.First`-only object `All` truncation):

- **`Finder` (`find.odin`, `find_ring.odin`):** Cache line 0 holds precomputed `key_text`/`key_head`/`key_tail`/flags (`finder_focus`) to reject unmatched raw keys inline and escaped keys via `.Credits`. Stack `Find_Room` (4 KiB) holds 64 levels plus 64 ring entries for negative `Index`/`Slice` (`.Rewalk` evaluates `FIND_WALK_IN = 8` inline and buffers spans past that). Declares `.Unspelled`; `respell` runs once on a winning number.
- **`Scanner` (`scan.odin`, `scan_frame.odin`, `scan_hook.odin`, `scan_record.odin`, `scan_ring.odin`, `scan_finish.odin`):** Embeds 64-byte-aligned `Builder` and refuses `demand.deep_back` (handled by `query`). Stack `Scan_Room` spills to `scratch`. Each 64-byte `Scan_Frame` uses monotonic generation `gen` (`marks` = `gen << 32 | idx`, avoiding per-edge clearing). `scan_open` precomputes 64-bit name prefilters and caches uniform array element frames in `elements[d]`. Terminal containers use `.Keep` (`.Whole`), `.Keep_Stubs` (`.Keys`), or `.Skip` stub (`.Exists`). Negative rings use `.Replays` (`.Rewalk`) or `.Drops` (`scan_drop`/`scan_shed` compact in place). Positional tabular fixed-record replay (`scan_record.odin`, `<= 63` cols) snapshots row 0 and stamps later rows without frames. `scan_finish` packs answers, kept spans, and missing flags into one `tape.Partial`.
- **`stop_early` invariant:** A skipping walk refuses everything `validate` refuses, and `stop_early` judges every byte it reads. When `stop_early == false`, settling enters `read_rest` (`.Rest`) to validate trailing bytes hooklessly (`Scanner` disables `.Settles` when `Demand.facts` is set). When `stop_early == true`, settling returns `.Stop` after validating every prior byte including `.Skip`ped containers. In records, `stop_early` applies only to delimited framings (`.Lines`, `.Seq`).
- **`query` (`query.odin`, `query_step.odin`):** Explicit `Query_Frame` stack over `tape.Reader`, checking partial completeness against `Grain` and returning a `.Borrowed` `Document`.

## 4. Piece-Wise Streaming

Callers supply sliding windows via `Options.pieces: ^tape.Pieces` (formats embed `hook.Piece_State` at offset 0; `lib/core/hook/pieces.odin` and `lib/ops/build/piece_reads.odin`):

1. The caller sets `p.from` and `p.last`; `piece_window` checks `from <= keep` and `to >= at` (`Piece_Gap`/`Exceeded{.Memory}`); `piece_src` rebases `src` via `uintptr` subtraction to whole-stream offsets.
2. The first window allocates `Build_Piece`/`Find_Piece`/`Scan_Piece` from `p.allocator`, pairing cross-window `s.lists` and `s.blocks` `Memory_Budget`s under one cap.
3. On `WALK_MORE`, `p.at` is one past consumed bytes, `p.keep` is the earliest retained byte, and `hook.piece_path` copies uncached open key names into `s.names`.

`build` pins `p.keep = 0`. `find` copies closed answers to `p.text` and pins only live open/ring spans. `scan` (`hold.odin`, `held_path.odin`) copies kept spans into `h.bytes`/`h.held` (`.Held | .Owns_Src`, `hold_whole` for out-of-order formats like TOML, `hold_drop` compacting past `2 * live + 4096`). `so_far` snapshots clone current nodes on incomplete windows, drop valueless trailing keys, and close open containers (`.Cut`), charged to a temporary peered budget.

Shared binary carryover lives in `lib/codec/binary/pieces.odin` (CBOR and MessagePack): it saves and restores frames in `u64` arrays and tracks unsatisfied definite-length claims (`s.claims`) across windows, raising `count_too_large` `.Truncated` on the final window so windowed validation matches whole-text validation.

## 5. Record Framing and Parallel Pipelines

- **Serial `Records` (`records.odin`, `records_lines.odin`, `framing.odin`):** Embeds `tape.Records` at offset 0. Supports `.Lines` (NDJSON), `.Seq` (RFC 7464 `0x1E`), `.Elements`/`.Members` (via 5-stage `Frame($L)` with 8 inline levels; under `.Last`, a duplicate key after emitting a record faults `.Duplicate_Key`), and `.Concatenated`. Enforces `max_bytes` (`RECORDS_RULES` `.Too_Wide`), routes bad records to `quarantine` on `skip_bad`, and allocates `records_scan` batches inside `Record_Block` (`tape.Bump_Block` in `lib/core/tape/bump.odin`, 64 KiB coalescing, reusing one lent `SCAN_NODES` room when unbudgeted).
- **Parallel text records (`records_parallel.odin`):** Splits `.Lines`, `.Seq`, and DSV into up to `MAX_RECORD_CHUNKS` (128) chunks past `PARALLEL_RECORDS_FROM` via `kernel.index_byte`. `records_find_chunks` and `records_scan_chunks` require at least `PARALLEL_MIN_RECORDS` (64) output slots and use `plan_bounded_chunks` so small batches do not scan whole inputs. `records_scan_chunks` carves 64-byte-aligned worker slabs from one calling-thread slab and adopts overflows into `r.block.outgrown`. Any `astray` chunk (for example a quoted CSV newline) falls back serially.
- **Parallel segmented builds (`parts.odin`, `segments.odin`, `splice.odin`):** Formats emit `[]Part` seams; `parts_build` pre-allocates one shared `room: []Node` plus `facts: []Fact` and wires worker `Segment`s to `refuse_blocks` for zero-alloc walks. `segments_join` compacts downward, verifies seam depths and kinds, patches cross-seam `.n` and counts, places facts in parallel, trims past 25% slack, and runs `segments_dups`. Any `astray`, overflow, OOM, or refusal falls back serially.
- **Binary parallel and records (`lib/codec/binary/parallel.odin`, `lib/codec/binary/records.odin`):** CBOR and MessagePack share two-phase seam planning (`binary_plan_chunks`: up to 8 probes of 256 B within 4 KiB to sync item boundaries, parallel relative pass, single absolute reconcile) driving `binary_validate_parallel`, `binary_build_parallel`, and `binary_depth1_parts`.

## Key Files and Testing

- **`lib/core/tape/`:** `token.odin`, `document.odin`, `fact.odin`, `namespace.odin`, `format.odin`, `error.odin`, `path.odin`, `demand.odin`, `step.odin`, `read.odin`, `navigate.odin`, `children.odin`, `keys.odin`, `tabular.odin`, `doc_index.odin`, `place.odin`, `records.odin`, `bump.odin`, `stream_text.odin`, `reserve_unix.odin`, `reserve_windows.odin`, `reserve_other.odin`.
- **`lib/core/hook/`:** `hook.odin`, `budget.odin`, `levels.odin`, `open_keys.odin`, `pieces.odin`.
- **`lib/core/docbuf/`:** `docbuf.odin`, `facts.odin`, `remap.odin`.
- **`lib/ops/build/`:** `read.odin`, `builder.odin`, `builder_finish.odin`, `dups.odin`, `dups_parallel.odin`, `step_match.odin`, `find.odin`, `find_ring.odin`, `scan.odin`, `scan_frame.odin`, `scan_hook.odin`, `scan_record.odin`, `scan_ring.odin`, `scan_finish.odin`, `query.odin`, `query_step.odin`, `piece_reads.odin`, `hold.odin`, `held_path.odin`, `framing.odin`, `records.odin`, `records_lines.odin`, `records_parallel.odin`, `parts.odin`, `segments.odin`, `splice.odin`.
- **`lib/codec/binary/`:** `pieces.odin`, `parallel.odin`, `records.odin`.
- **Tests:** `lib/core/tape/test/`, `lib/core/hook/test/`, and `lib/ops/build/test/` (format-free mock walks, OOM injection, leak tracking).
