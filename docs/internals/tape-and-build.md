# Tape, Hook Protocol, and Read Pipelines (`lib/core/tape`, `lib/core/hook`, `lib/ops/build`)

Stury's reading pipeline is split across three format-neutral packages that form one end-to-end flow:

1. **`lib/core/tape`** defines the 16-byte preorder value tape (`Token`/`Node`), the immutable `Document`, format descriptors (`Format`/`Reads`), path demands (`Step`/`Demand`), lazy indexing (`Doc_Index`, `Line_Index`), and framed record/streaming headers (`Records`, `Pieces`).
2. **`lib/core/hook`** defines the compile-time `Protocol` connecting format walks to consumers, plus memory-budget allocators, walk container stacks, streaming piece carryover (`Piece_State`), and packed walk errors (`Walk_Result`).
3. **`lib/ops/build`** turns any format's single-pass token walk into validation, full document builds (`Builder`), document-free single-path lookups (`Finder`), multi-path partial documents (`Scanner`), post-build queries (`query`), piece-wise streaming reads, framed record batches, and multi-threaded builds.

Two structural rules apply across all three packages:

- **Zero format imports.** None of these packages imports any format (`json`, `dsv`, `yaml`, `toml`, `xml`, `html`, `cbor`, `msgpack`). Formats import `tape`, `hook`, and `build`, publish a static rodata `Format` descriptor and a separate `Reads` dispatch table (so programs inspecting built documents do not link unused parsers), and parameterize their walks on a hook type verified at compile time by `hook.check`.
- **Zero global mutable state.** There is no global format registry, thread pool, or mutable singleton. Callers supply explicit `runtime.Allocator` values (plus optional `Options.scratch`), an optional `^Runner` thread pool (`fan`/`fan_each`), `^Pieces` streaming state, and `^Doc_Index` reader indexes. A built `Document` is immutable and safe to share lock-free across threads; mutable helpers (`Reader` with a non-nil `Doc_Index`, `Pieces`, `Records`) are caller-owned per thread. (The only static atomics are read-once OS page-size caches in `tape`'s virtual-memory reservation files.)

`tape` depends only on `base:*`, `lib/base/kernel`, `lib/base/spell`, and build-tagged OS virtual-memory bindings (zero OS imports on WebAssembly and freestanding targets). `hook` adds `core:sync` for `Locked_Allocator` (compiled out on single-threaded Wasm).

---

## 1. Value Tape, `Document`, `Format`, and `Tabular_Ext`

`Document` is 120 B on 64-bit targets. `partial` (path-scan results) and `counts` stay fields of it rather than moving to a separate result or side table, which keeps one document type for full builds and path scans.

### The 16-Byte `Token` / `Node` Layout

Walks stream `Token` events to hooks in source order, and `Document` stores them flat in preorder as `Node` (`Node :: Token`):

```odin
Token :: struct {
	lo:       u64,  // payload byte offset in source (or 1-based index when SPELLING_PLACED)
	n:        u32,  // scalar payload byte length; container subtree node count in a Document
	kind:     Kind, // Null..Plain < Array < Object < End
	role:     Role, // Value < Key < Comment..Attribute
	spelling: u16,  // kind-dependent flags, digit counts, or container child count + style
}
```

Nodes are addressed by `Node_Index :: distinct u32` (`ROOT = 0`, `NO_NODE = max(u32)`); builds refuse inputs that would reach `NO_NODE` nodes.

- **`Kind` ordering:** `Null`, `False`, `True`, `Number`, `Bytes`, `String`, `Plain`, `Array`, `Object`, `End`. `kind > .Plain` tests for containers, and `u8(kind) - u8(Kind.String) <= 1` tests for `.String`/`.Plain`. `.End` closes the innermost open container during a walk and is never stored in a `Document`.
- **`Role` ordering:** `Value`, `Key`, followed by all metadata fact roles (`Comment`, `Comment_Inline`, `Comment_Foot`, `Tag`, `Anchor`, `Alias`, `Instruction`, `Instruction_Foot`, `Doctype`, `Directive`, `Attribute`) in the exact order of `Fact_Kind`, so `fact_kind(role)` is `role - Role.Comment`.
- **Little-endian fast word loads:** Because `n`, `kind`, `role`, and `spelling` occupy bytes 8..15, `plain_key_hdr` (and wrapper `plain_key_len` in `token.odin`) loads that 64-bit header word at once on little-endian targets to verify unescaped `.String`/`.Plain` keys and extract `(key_n, key_kind, ok)` (used by `Doc_Index` key indexing and small-object duplicate checks); `key_word(n)` packs the upper word of an unescaped `.String`/`.Key` token for `.Expects` matching.

| Category | `lo` | `n` | `spelling` |
|---|---|---|---|
| **Scalars (`.String`, `.Plain`, `.Bytes`) & Keys** | Payload start offset (or 1-based column when `SPELLING_PLACED`) | Raw payload byte length (`0` when `SPELLING_PLACED`) | Bits 0–10 (`SPELLING_SHARED`): `SPELLING_DECODE` (0), `SPELLING_QUOTED` (1), `SPELLING_LAX` (2, tolerated rule may expand past `n`), `SPELLING_PLACED` (3, synthetic positional key), `SPELLING_ASCII` (4, advisory pure ASCII), `SPELLING_CREDIT_EXACT` (5) + 5-bit `SPELLING_CREDIT` (6–10, escape-length credit up to 31 saved bytes for `.Credits`, stripped via `without_credit` before storing). Bits 11–15 are format-defined; bit 11 is `SPELLING_TEXT_KEY` (`"#text"`). |
| **Numbers (`.Number`)** | Payload start offset | Raw byte length | Bits 0–3: `NUMBER_KIND` (`0` = plain decimal); bits 4–8: integer digits (sat. 31); bits 9–13: fraction digits (sat. 31); bit 14: `NUMBER_EXP`; bit 15: `NUMBER_POINT` (trailing `.`). Because bit 0 overlaps `SPELLING_DECODE`, `text_decodes` checks `kind != .Number` first (number values read raw bytes unless `.Binary in format.caps`; number keys always decode). |
| **Containers (`.Array`, `.Object`)** | Opening byte offset | Total subtree node count (`next sibling = i + Node_Index(n)`; `nodes[0].n == len(nodes)`) | Bits 0–12 (`MAX_CHILDREN = 0x1FFF`, 8191): direct child count, saturated at `MAX_CHILDREN` with exact overflow counts sorted by node in `Document.counts`. Bits 13–14 (`CONTAINER_STYLE = 0x6000`): format style (emitted on open and `.End`). Bit 15 (`CONTAINER_PARTIAL = 0x8000`): partial container retaining only a subset of children. |
| **Objects & Keys** | Key payload offset | Key payload byte length | Whole non-tabular objects store alternating `(.Key, value)` pairs. When every value is 1 node, `node.n == 1 + 2 * count`, enabling fixed-stride `±2` key scans. |
| **Metadata Facts** | Span start offset | Span byte length | Stored out-of-line in `Document.facts` (`[]Fact`, sorted by `node` then source order, queried via `facts_of`). `Fact.spelling` packs opening `lead` (low byte) and closing `tail` (high byte). An `.Attribute` spans its name, a gap and its value, with `spelling` the name's length; `tape.attribute` splits `(name, value)` with no format, reading the gap (white space, `=`, white space, a quote) from the span, and `marks` says whether the value decodes. A `.Tag_Number` (a CBOR tag, a MessagePack extension type) spans its head and holds its number in `value_at`, or one past what that holds in `Doc_Ext.tag_numbers` at `value_at` (`.Wide`, filled by the build), read by `fact_number` with no format; `.Tag` is tag text. `.Style` is a closed `tape.Style` read by `tape.style`: a document flagged `.Styles` keeps it in each node's spelling (a scalar's text style in bits 11..13, a number's base or text style in `NUMBER_KIND`, a container's in `CONTAINER_STYLE`), any other as a spanless `.Style` fact with the style in `value_at`. A document flagged `.Dates` keeps a string value's `tape.Date_Kind` in its spelling, read by `tape.date_kind` as `.Tag` text. A walk gives an attribute's value and name decode marks in its token's `kind` byte (`tape.attribute_token`). A document holding `.Namespace` reads `{uri}local` names through the `xmlns` attributes around an element and the spanless `.Namespace` facts (a `tape.Known_Namespace`) a read gives elements by its own rule, a fact before an attribute of the same element (`tape.namespace`). |
| **Tabular Rows** | Row start offset | `1 + cells` (scalar `.Value` nodes only) | `.Object` nodes without per-row `.Key` nodes; header keys live once in `Tabular_Ext.keys`. |

For streaming output and marshaling, `tape` also defines `Token_Kind` (`Object`, `Array`, `Key`, `String`, `Number`, `True`, `False`, `Null`, `Close`).

### `Document`, Ownership, and Format Descriptors

```odin
Document :: struct {
	src:        []u8,           // borrowed unless .Owns_Src is set
	nodes:      []Node,         // flat preorder tape (nodes[0].n == len(nodes))
	format:     ^Format,
	partial:    ^Partial,       // path-scan metadata; nil for full builds
	ext:        ^Doc_Ext,       // optional format side tables, held spans, origin; nil when unused
	present:    Facts,          // bitset of Fact_Kind present in facts
	flags:      Doc_Flags,
	facts:      []Fact,         // sorted by node, then source order
	counts:     []Child_Count,  // sorted by node; only for containers saturated at MAX_CHILDREN
	root_close: u64,            // byte offset past root closing delimiter
	allocator:  runtime.Allocator,
}
```

Undecoded scalars are zero-copy views into `doc.src` (`node_text`, `span_bytes`). Decoded text uses a caller scratch buffer sized by `text_room` so `node_text` never allocates (`node_text_read` allocates for standalone tokens and loads format state via `Format.text_ext`, such as an XML DTD, when needed).

`Doc_Flags` controls ownership and provenance:

- **`.Owns_Src`:** `Document` owns `src` (freed by `destroy_document`, copied by `clone_document`).
- **`.Held`:** Streaming builds pack only token payload spans into `Document.src` so caller windows can be freed; tokens retain whole-stream offsets remapped via binary search over `Doc_Ext.held` (`[]Held_Span`, sorted by `lo`).
- **`.Borrowed`:** Query results borrow `src`, `nodes`, `facts`, `counts`, and `ext` from a longer-lived `Document`, owning only `partial`.
- **`.Mapped_Nodes`:** `nodes` was reserved directly from OS virtual memory so builders grow in place without copying — Unix `mmap` (`MAP_PRIVATE | MAP_ANON`, plus `MAP_NORESERVE` on Linux) with zero-syscall `nodes_commit` and `munmap` tail trimming; Windows `VirtualAlloc` (`MEM_RESERVE`/`PAGE_NOACCESS`) with 2 MiB stepped `MEM_COMMIT` (`COMMIT_STEP`), `MEM_DECOMMIT` trimming, and `MEM_RELEASE`; unavailable on Wasm/freestanding (falls back to `runtime.Allocator`).
- **`.Stopped`, `.Tolerated`, `.Cut`, `.Dropped`:** Record early stop (trailing bytes unvalidated), activated grammar tolerance (`Options.tolerate`), window cut inside root (open containers closed, truncated scalar/valueless key dropped), and members dropped by duplicate-key policy.

Both `Partial` (`partial_block`) and `Doc_Ext` (`ext_make`) pack header and nested slices into a single contiguous allocation freed in one call. Internal exact-size allocations across `Partial`, `Doc_Ext`, `Demand`, `Doc_Index`, and text decode buffers go through `alloc_exact` (and `alloc_slice`), which treat nil or short allocator returns as `.Out_Of_Memory` and free any short block before failing. `Doc_Ext` (`ext_make` copies one from a template) holds `held`, `tag_numbers`, `origin` (`Origin{byte, line, col}` anchoring framed records inside a larger source), and `format: Format_Ext` (`Tabular_Ext`, `Markup_Ext`, or `Html_Ext`).

**`Format`, `Caps`, `Reads`, and `Options`:** Each format spec publishes one static rodata `Format` with a contiguous `Format_Id` (`FORMAT_ID_JSON`..`FORMAT_ID_MSGPACK`), default duplicate policy `dups`, refused `Tolerances`, decoding/inspection callbacks (`bounds`, `decode`, `room`, `text_ext`, `number`, `same_text`, `key_hash`, `close_end`; binary formats share `stream_text.odin`), and `Caps`:

- **`.Rewalk`:** Any value can be re-walked standalone from its opening byte (enabling from-end replay; omitted by context-dependent formats like YAML blocks, HTML insertion modes, and TOML tables).
- **`.Names_Ahead`:** Key names are known before values (e.g. tabular header), letting `validate` and path reads enforce `.Refuse` without building a document.
- **`.Binary`:** Binary wire format — numbers decode to decimal strings via `decode`, errors format as 0-based `byte N:`, and `node_place` reports `line = 0, col = 0`.
- **`.Json_Numbers`:** Plain unflagged `.Number` tokens (`spelling & NUMBER_KIND == 0`) are already valid RFC 8259 decimal.

`Reads` (`validate`, `build`, `find`, `scan`, `records`, built by `format_reads`) is a separate static dispatch table for dynamically chosen formats. `Options` (`budget`, `dups`, `tolerate`, `pieces`, `runner`, `format: Format_Options`, `scratch`, atomic `cancel: ^u32`) is shared across all entry points. `Duplicates` supports `.Default` (format's `dups`), `.First`, `.Last`, `.All` (build-only; path reads map to `.Last`), `.Refuse` (fails on second occurrence; `validate`/path reads need `.Names_Ahead`), and `.Group` (keeps and yields all occurrences in document order). Key equality (`same_keys`) compares both `Kind` and decoded text (so YAML `1` and `"1"` differ), whereas `Name` lookup (`key_names`) matches decoded text across scalar kinds.

### `Tabular_Ext` (DSV Row Storage and `O(1)` Lookup)

Delimited formats (CSV, TSV) with headers store header tokens once in `Tabular_Ext` (`tables`, `keys`, power-of-two open-addressing `slots` holding 1-based column indices, `dups`, and effective `Dsv_Options`):

- **Row indexing:** When `table.width != 0` (uniform rows), `element` jumps to row `i` in `O(1)` at `first_row + i * (width + 1)`.
- **Cell layout:** Each row is an `.Object` whose children are consecutive scalar `.Value` nodes (`at + 1 + col`). Short rows omit trailing columns; dropped duplicate-header columns remain stored and are skipped by readers (`column_dropped`, `cell_dropped`).
- **`O(1)` `member` and `named`:** `member` dispatches tabular rows to `row_member_ext` without calling the DSV package. When `slots_len != 0` and either `unique_keys` is true or the policy is not `.Last`, it hashes `name` with `text_hash`, probes `slots` in `O(1)` for `col`, verifies `col < row_cells`, and returns `at + 1 + col` (small unslotted tables and `.Last` with duplicates scan linearly). `named` finds the first matching column via `row_member(..., .First)`; when `unique_keys` is true, it points the `Children` cursor directly at that node (`c.next = found`, `c.once = true`) so `next_cell` yields once in `O(1)`. Callers obtain the header token via `cell_key`.

### Compiled `Demand` Tries, `Doc_Index`, and `Line_Index`

- **`Step` and `Demand`:** A path is `[]Step` (`Name`, `Index` with negative from-end, `All{limit}`, `Slice{lo, hi, limit}`, `Descend{}`). Single-path `find` returns a 24-byte `Span_Answer`. Multi-path `scan` and `query` compile `[][]Step` (with per-path `Grain` `.Whole`/`.Keys`/`.Exists` and limits) via `demand_of` into a single-block preorder CSR trie (built in a 3.5 KiB stack buffer before spilling). Each 88-byte `Demand_Node` splits across cache lines: line 0 holds edge/end slices, `descend`/`last`, flags, and 64-bit `Name` bitset prefilters (`lengths`, `heads`, `tails`); line 1 holds array-only fields (`neg`, `fills`, 64-bit `places` mask for indices `< 64`). `Descend` nodes receive a self-looping `All{}` edge. Per-path metadata and `path_settles`/`path_final` tell streaming walks the exact container depth where answers settle for `stop_early`. On partial documents, navigation returns `.Not_Loaded` when omitted data prevents a verdict, `.Missing` for `NO_NODE`/null/absent, and `.Wrong_Kind` for other scalar kinds.
- **Lazy `Doc_Index`:** `Reader{doc, index}` pairs an immutable `Document` with an optional non-thread-safe `Doc_Index` (OOM degrades cleanly to linear walks):
  - Open-addressing container table (`<= 50%` load) fronted by a 1-slot MRU cache; each 64-byte `Index_Entry` owns its own child allocation so `Children` cursors stay valid when `entries` grows.
  - Objects with `> SMALL_OBJECT` (8) members build one combined allocation of power-of-two `Key_Slot`s and source-order `Distinct_Member{key, first, last}`; unescaped keys hash with `text_hash` and compare via `raw_key_eq_short` (`<= 16` bytes) without `Format` calls (falling back to linear scan when `clash` detects different `Kind`s sharing decoded text). Objects `<= 8` check duplicates inline via a 64-bit first-byte-and-length mask cached in `examined`/`repeats` bitsets.
  - Wide arrays (`i >= INDEX_ELEMENTS = 16`) cache `elements` (or `kept` for partial arrays); linear `nth_child` and iteration prefetch `NTH_AHEAD = 64` nodes ahead. `children` classifies whole containers into `Child_Fast` modes (`.Array`, `.Object`, `.Object_Flat` when `node.n == 1 + 2 * count`, vs `.Slow`) so `next_child` runs inline without duplicate checks.
- **Lazy `Line_Index` (`node_place` / `offset_place`):** Embedded in `Doc_Index` (64 bytes). Computes 0-based byte and 1-based line / UTF-8 scalar column (adjusted by `Doc_Ext.origin` and opening quotes/tags/aliases). Sequential and same-line queries advance a monotonic cursor using a backward fused SIMD `\n` + UTF-8 continuation scan (`scan_tail`) with zero allocations; out-of-order jumps lazily build 512-byte (`LINE_BLOCK`) cumulative `\n` checkpoints and scan at most half a block from the nearer end.

---

## 2. Compile-Time Hook Protocol, Budgets, and Errors (`lib/core/hook`)

### `Protocol`, `Regs`, `Action`, and `Capabilities`

Every format walk is generic over its hook type `H`, which declares a zero-size `protocol: hook.Protocol(CAPS, LEVELS, ROOMS, KEEPS)`. `hook.check(H)` validates at compile time that descriptor types (`Levels`, `Rooms`, `Keeps`, or `Unused`) match capability bits, implications hold (`.Keeps => .Skips`, `.Columns => .Skips`, `.Unkeyed => .Rooms`, `.Cell_Values => .Columns`, `.Number_Blocks => !.Skips`), required hook fields exist (`walk`, `expected`, `dropped`/`alike`/`replay`), and inner `.Keeps` hooks check recursively. Walks gate optional behavior behind `when` branches so unused logic compiles away. Pure validation uses `No_Hooks` (`.Number_Blocks` only).

Each token callback threads `Regs{a, b, c: u64}` by value and returns `(Regs, Action)`:

- **`Action`:** `.Next`, `.Skip` (validate container or key's value without emitting inner tokens), `.Rest` (validate container and rest of input hooklessly), `.Keep` (delegate subtree to `Keeps.Whole`, delivering `.End` to outer hook), `.Keep_Stubs` (delegate object members to `Keeps.Stubs`, keeping nested containers as single stubs), `.Stop` (halt immediately), `.Grow` (grow a `.Rooms` buffer and retry).
- **`Capability` flags:**
  - `.Skips`, `.Unspelled` (plain decimal `.Number` spelling may be left 0), `.Number_Blocks` (batched numeric arrays), `.Walk` (callback re-entry via `walk`), `.Credits` (escape-length credits on keys), `.Windows` (streaming pieces and step counting).
  - `.Levels` (`Levels(Held, Grow)`): walk container stack synchronized with hook via `levels_held`/`levels_grow`.
  - `.Rooms` (`Rooms(End, Grow)`): hook writes nodes at `Regs.a < End`; walk calls `rooms_grow` on overflow. `.Unkeyed` omits key nodes (tabular rows).
  - `.Keeps` (`Keeps(Inner, Of, Whole, Stubs)`): inner subtree capture via `keeps_give`/`keeps_inner`.
  - `.Columns` / `.Cell_Values`: positional walks learn skipped columns on row 0 (`COLUMN_BITS = 63` plus bit 63 overflow) and replay subsequent rows via `Replay`.
  - `.Expects`: `Regs.b` points into a stride-48 `Expected_Key{word, head, tail}` table (`NO_EXPECTED_KEY` if escaping is needed); `KEY_MASK` selects a `tape.Token`'s second-word `n`, `kind`, `role`, and `SPELLING_DECODE` bits to match expected keys inline and memoize repeated positions in `Expected_Memo` (`[256][2]u64`).

### Budgets, Allocator Wrappers, `Open_Keys`, and Level Stacks

- **`Memory_Budget`, `Read_Budget`, and non-double-wrapping `scratch`:** `memory_budget` enforces `Budget.memory` against live `held` bytes. `scratch_backing(opts, fallback)` resolves `opts.scratch`, the runtime default heap, or `fallback` on freestanding targets. Two budgets link via `peer` (summed up to two hops without cycling) so retained output (`Read_Budget.main`) and transient buffers (`Read_Budget.scratch`) share one cap without letting arena callers retain scratch. Under `Budget.memory`, `hook.scratch` avoids double-wrapping or disconnected third budgets on nested walks by reusing a symmetric peer or already-peered scratch budget whose backing matches and `limit <= opts.budget.memory`, otherwise wrapping `local` peered with `allocator`. `Memory_Budget.refused` separates budget refusals (`tape.Exceeded{NO_BYTE, .Memory}` via `memory_budget_error`) from genuine backing OOM.
- **`Locked_Allocator` & guards:** Wraps non-thread-safe allocators in a `sync.Mutex` for parallel workers (skipped when nil, already locked, `is_thread_safe_heap`, or single-threaded Wasm). `took` rejects nil pointers for non-empty allocations; `same_backing` recognizes identical allocators or symmetric `Memory_Budget` pairs for safe buffer transfer.
- **Streaming `.Refuse` duplicate detector (`Open_Keys`, `open_keys.odin`):** Stack-backed duplicate-key tracker shared by `.Refuse` reads without building a document. Collects open-object keys into caller-supplied inline storage (`[OPEN_KEYS_INLINE]` = 64 24-byte `Open_Key` entries, spilling via `grow_stack`), judges each object on close pairwise for `<= OPEN_KEYS_PAIRED` (12) plain keys or via a stack-backed 128-slot (`OPEN_KEYS_SLOTS_INLINE`) open-addressed hash table spilling to `allocator`, and checks still-open objects via `open_keys_finish` on faults or early stops. An allocation failure (`refused != nil`) takes precedence over `repeat` (initialized to `NO_REPEAT`) so an earlier missed duplicate is never masked.
- **Walk stacks and inline+spill buffers:** Walks start on a small stack level frame and spill to `w.allocator` via `deepen` (doubling up to `w.limit`, returning `WALK_TOO_DEEP` or `WALK_NO_MEMORY`, growing `.Levels` hooks, and refreshing `w.rooms`). `levels_scope`/`levels_leave` rebase a walk onto a suffix of its stack for nested sub-walks; `probe_stack($BYTES)` touches stack pages top-down (`16 KiB` on macOS arm64, `4 KiB` elsewhere; no-op on Wasm). `grow_stack`/`free_stack` provide the same inline-plus-heap-spill pattern for arbitrary typed buffers (leaving pointers unchanged on failure).

### Error Reporting Contracts

- **Packed `hook.Walk_Result` (`u64`):** Packs byte offset `at` (bits 16..63), format-specific 1-based `detail` (bits 8..15), and an 8-bit status (bits 0..7): `0` (ok), a `tape.Fault_Kind`, or non-fault sentinels `WALK_EXPANSION` (`0xFA`), `WALK_MORE` (`0xFB`), `WALK_STEPS` (`0xFC`), `WALK_NO_MEMORY` (`0xFD`), `WALK_STOPPED` (`0xFE`), `WALK_TOO_DEEP` (`0xFF`). `steps_result` upgrades `WALK_STOPPED` to `WALK_STEPS` when steps reached 0; `walk_error(r, rules)` unpacks into `(at, tape.Error, stopped)`.
- **Public `tape.Error`:** Union of `Fault{at, rules, kind, detail}`, `runtime.Allocator_Error`, `Exceeded`, `Piece_Gap`, and `Bad_Option`. `rules` maps 1-based `detail` to `Rule{code, message}` (`detail == 0` falls back to `KIND_RULES[kind]`).
- **Allocation-free formatting:** `error_message` writes into a caller buffer with 1-based `line:col: ` (byte column after `\n`) or 0-based `byte N: ` for `.Binary` formats and appends offending bytes/codepoints for `control_char`/`invalid_utf8`. `error_snippet` renders a bounded two-line UTF-8-aware caret snippet (4-space tab expansion, `...` windowing, `ok = false` on empty/binary/non-UTF-8 lines).

---

## 3. Single-Pass Drivers (`lib/ops/build`)

Whole-input entry points (`read_validate`, `read_build`, `read_scan`, `read_find`) are `#force_inline` wrappers parameterized on `$walk` and `$bound` so each format spec stays monomorphic. `read_build` and `read_scan` back `Builder` and `Scanner` in uninitialized `[size_of(T) / size_of(u64)]u64` stack arrays to avoid zero-initializing large hook structs initialized field by field.

| Operation | Hook / Driver | Declared Capabilities | Output |
|---|---|---|---|
| `read_validate` | `hook.No_Hooks` | `.Number_Blocks` | `tape.Error` (no allocations when `len(src) <= frame_levels`) |
| `read_build` | `Builder` (`Rows_Builder`) | `.Levels`, `.Rooms`, `.Number_Blocks` (`+ .Unkeyed`) | Full `tape.Document` |
| `read_find` | `Finder` | `.Skips`, `.Unspelled`, `.Walk`, `.Credits` | `tape.Span_Answer` (first answer to one path, no document) |
| `read_scan` | `Scanner` | `.Skips`, `.Levels`, `.Keeps`, `.Walk`, `.Credits`, `.Columns` | Partial `tape.Document` (answers read via `tape.answer`) |
| `query` | `Query` over `tape.Reader` | *(no walk)* | `.Borrowed` `tape.Document` with per-path answers |
| `records_*` | `No_Hooks` / `Finder` / `Scanner` | Same as above | Batches of `tape.Record` (+ answers or `tape.Document`) |

### `Builder` Internals

`Builder` (384 bytes on 64-bit, with hot fields `stack`, `end`, `closed`, `err`, `flags`, `doc.nodes` packed into Cache Line 0) records tokens flat in document order:

- **Register convention & emission (`builder_step`):** `Regs.a` is the write pointer (`uintptr`) into `doc.nodes`; `Regs.b` holds `open_index << 32 | child_count` (`NO_NODE << 32` at root); `Regs.c` is open depth. Each 16-byte token writes as `[2]u64`. Scalars advance `s.a` by 16 and add `u64(t.role == .Value)` to `s.b`. Container open pushes `s.b + 1` to `stack[s.c]` and sets `s.b = u64(open_index) << 32`. Container `.End` patches `nodes[open].n` and `spelling` (`CONTAINER_STYLE | min(count, MAX_CHILDREN)`) and pops `s.b`.
- **Saturated counts:** Containers reaching `MAX_CHILDREN` append `{open, count}` to `h.counts` (starting in a 64-entry stack `COUNTS_STACK`, spilling to `scratch`). `builder_reserve_counts` pre-reserves `wide_room(room)` entries ahead of node writes so hot `.End` needs no bounds check or allocation; `builder_end` sorts `counts` by node index.
- **Five hook variants:** `builder_hook` (plain values/keys), `builder_hook_facts` (records metadata facts via `builder_fact`; `builder_place_facts` attaches waiting comments/instructions/doctypes to the value after a key or root foot and stably sorts out-of-order facts), `builder_hook_kept` (`Scanner` `.Keep`, storing facts only when `.Keep_Facts`), `builder_hook_rows` (`Rows_Builder` with `.Unkeyed`, dropping tabular `.Key` tokens), and `builder_hook_stubs` (`Scanner` `.Keep_Stubs`, writing depth-`h.stubs` containers as `CONTAINER_PARTIAL` stubs and skipping descendants).
- **Open-container stack:** `read_build`/`read_scan` supply a stack buffer `[FRAME_DEPTH]u64` (`1024` levels, `.Borrowed`). Deeper inputs trigger `builder_deepen`; if `stack` shares an unbudgeted non-freeing arena with `doc.nodes`, `doc.nodes` grows first so the new stack does not block in-place node resizing.
- **Pre-sizing, virtual reservation, and Darwin heap invariants:** Initial capacity starts at `len(src) / bytes_per_node` (`16` default; `SCAN_NODES = 64` for scans), clamped to `most = tape.node_most(bound(src, depth), opts)`. On fill, `builder_grow` requests `max(2 * have, have * (1 + 1.25 * rest / at))` capped by `most` (with `alloc_backoff` halving down to `have + 1` on OOM). When `reserve = true`, no `Memory_Budget` is active, and the allocator is the OS heap (`is_thread_safe_heap`):
  - **Darwin (`HEAP_KEEPS_PAGES`):** Up to `DARWIN_HEAP_MAX_NODES` (`16 << 20`, 256 MiB), allocates one block sized to `min(most_cap, max(room, len(src)/2 + 1024))` because `libmalloc` demand-pages large allocations via `vm_allocate` and caches constant-size blocks; `builder_trim` keeps unbudgeted Darwin heap rooms whole. Bounds above 256 MiB fall through to OS virtual reservation.
  - **OS virtual reservation (Unix/Windows 64-bit, or Darwin > 256 MiB):** For `most >= OS_RESERVE_MIN_NODES` (`65_536`, 1 MiB), reserves `most` via `tape.nodes_reserve`, commits in place on growth (`nodes_commit`), and trims the page-aligned tail on `builder_end` (`nodes_trim_tail`, `.Mapped_Nodes`).
  - **Trimming:** Non-Darwin heaps and custom allocators trim under any active `Memory_Budget` (`unused > 0`), or when more than half the room and `> ROOM_SLACK` (1024 bytes) are unused. Lent rooms (`.Lent`, used by `records_scan`) are never trimmed or freed by `Builder`.
- **Duplicate-key resolution (`builder_dups`, `segments_dups`):** Enforces `.Refuse`, `.First`, and `.Last` on non-`.Held` documents. Keys hash into a 32-entry stack buffer before spilling; objects with `<= FEW_KEYS` (16) keys compare pairwise, larger ones sort by `(hash, object, node)` and check `same_keys` within equal-hash runs. Under `.Refuse`, if the walk hit a syntax fault, `builder_end_error` calls `partial_repeat` to close open containers in the prefix and check for an earlier duplicate key so the earliest fault in the text wins. `.First`/`.Last` mark dropped key nodes in an atomic `u64` bitset and compact nodes, enclosing `.n`/counts, and `facts` in one pass (trimming `.Mapped_Nodes` only after fallible allocations succeed). On parallel segmented documents, `segments_dups` scans intra-segment objects locally and scatters cross-seam object keys into 128 (`DUP_BUCKETS`) node-ordered hash buckets probed in parallel.
- **Budget enforcement:** `Budget.depth` by the walk (and iteratively in `query`); `Budget.nodes` via `most` (`h.full` -> `Exceeded{.Nodes}`); `Budget.memory` via `Read_Budget` (`builder_affords`/`builder_fit` account for `Node` + `Child_Count` and cap initial/growth sizes at half remaining budget so companion allocations fit); `Budget.steps` on container opens (reconciled in text order across parallel segments in `parts_build`).

### Path Execution: `Finder`, `Scanner`, `stop_early`, and `query`

All path consumers share `step_match.odin` (`step_enters`, jq-compatible null/wrong-kind rules in `path_refused`/`paths_fail`, `.First`-only object `All` limit truncation in `all_takes`, replacement/buffering/replay predicates).

- **`Finder` (`find.odin`, `find_ring.odin`):** Follows one `[]Step` to its first answer without building a document (trailing `Descend` is stripped; `Descend` followed by more steps returns `Bad_Option{"path"}`).
  - Cache Line 0 packs `key_text`, `key`, `key_head`/`key_tail` (first/last 8 bytes), `count_at`, and single-byte flags precomputed per container transition by `finder_focus`. `finder_hook` / `finder_key_skip_hook` reject unmatched raw keys inline (length + `u64` head/tail or `raw_key_eq_short`), reject escaped keys with exact `.Credits` (`finder_escaped_mismatch`), skip unmatched members directly at `.Key`, and skip off-path/post-target containers via `.Skip`/`.Rest`.
  - A 4096-byte stack `Find_Room` holds up to 64 levels and 64 ring entries for negative `Index` and from-end `Slice` steps. Under `.Rewalk` when a from-end step precedes `Name`, the first `FIND_WALK_IN` (8) elements evaluate inline and subsequent elements store only byte spans, re-walking only chosen elements at close.
  - Declares `.Unspelled` so walks skip spelling plain decimal numbers; `finder_result` calls `respell` once if the winning answer is an unspelled `.Number`.
- **`Scanner` (`scan*.odin`):** Embeds a 64-byte-aligned `Builder` and keeps only the nodes, facts, and metadata needed to answer a compiled `Demand` (refusing `demand.deep_back` with `Bad_Option{"path"}`, handled by `query`).
  - Transient lists and `marks`/`made`/`done` start in a stack `Scan_Room`, spilling to `h.scratch`. Each open container on active paths pushes a 64-byte `Scan_Frame` tagged with a monotonic generation `gen` (`marks` store `gen << 32 | answer_idx` so open frames need no per-edge clearing; `scan_wrap_opens` remaps on `u32` wrap).
  - `scan_open` precomputes 64-bit `lengths`/`heads`/`tails` bitmasks (`scan_key_unmatched`) and specializes single-`Name`, multi-`Name`, and leaf-only frames (`scan_leaf`). Uniform array elements cache their child `Scan_Frame` in `elements[d]` and reopen via `scan_reopen`.
  - Terminal containers delegate to `Builder` via `.Keep` (`.Whole`), `.Keep_Stubs` (`.Keys` objects), or a single `CONTAINER_PARTIAL` stub with `.Skip` (`.Exists`).
  - From-end array rings use `.Replays` (buffer tokens and replay chosen elements at close under `.Rewalk`) or `.Drops` (`Scan_Ring` of list watermarks; `scan_drop`/`scan_shed` compact nodes, `kept`, `missing`, `counts`, `facts`, and answers in place as elements age out).
  - `.Columns` fixed-record replay (`scan_record.odin`): on positional tabular walks (`replay.fixed && alike`, `<= 63` columns, no facts/limits), `scan_learn_record` snapshots row 0's node template and answers; later rows push no `Scan_Frame` and emit no per-cell tokens — the walk fills `replay.cells`, `scan_record_close` stamps the node block, and `scan_lists` expands answers/missing names by multiplying offsets.
  - `scan_finish.odin` compacts surviving facts when `Demand.facts` is set and packs live answers (sorted by `pos`, enforcing per-path limits), `kept`, and `missing` into one `tape.Partial` block (with a fast path for single-answer scans).
- **`stop_early` correctness invariant:** *A skipping walk refuses everything `validate` refuses, and `stop_early` judges every byte it reads.*
  - When `stop_early == false`, settling (`h.replacers == 0` in `Finder`, `h.pending == 0` under `.Settles` in `Scanner`) never returns `.Stop`: it enters `read_rest`, returning `.Rest` on the next container so the walk validates the remainder hooklessly. (`Scanner` disables `.Settles` when `Demand.facts` is set because trailing comments may still attach.)
  - When `stop_early == true`, settling returns `.Stop` immediately (`Scanner` flags `.Stopped` and closes remaining frames as partial with unknown counts), while every byte read up to the stop point — including `.Skip`ped containers — was already validated.
  - In `records_find`/`records_scan`, `stop_early` is enabled only on delimited framings (`.Lines`, `.Seq`); `.Elements`, `.Members`, and `.Concatenated` must walk each record to locate the next.
- **Post-build `query` (`query.odin`):** Evaluates a `Demand` over any full or partial `Document` via `tape.Reader` using an explicit `Query_Frame` stack (stack `Query_Room`, zero recursion). Honors `opts.dups`, budgets, and `Options.scratch`, checks partial completeness against each path's `Grain` (emitting `.Not_Loaded` when omitted subtrees prevent answering), and returns a `.Borrowed` `Document`.

---

## 4. Piece-Wise Streaming

Piece-wise streaming operates over caller-supplied sliding windows using `Options.pieces: ^tape.Pieces`. Each format embeds `hook.Piece_State` at offset 0 of its private piece struct.

### Window Contract and Cross-Window State

1. Before each call, the caller sets `p.from` (whole-stream byte offset of `src[0]`) and `p.last` (true on final window). `tape.piece_window` verifies `from <= keep` and `to >= at` (returning `Piece_Gap` or `Exceeded{.Memory}` on overflow), and `tape.piece_src` rebases `src` via `uintptr` subtraction so the walk indexes by whole-stream offsets.
2. On the first window, `read_*_pieces` allocates the hook block (`Build_Piece`, `Find_Piece`, or `Scan_Piece`) from `p.allocator`, registers `s.hook_free`, and pairs two persistent cross-window `Memory_Budget`s (`s.lists` for internal buffers and `Pieces.text`, `s.blocks` for per-window outputs) under one `Budget.memory` cap.
3. On `WALK_MORE`, `p.more = true`, `p.at` is one past the last consumed byte, `p.keep` is the earliest byte the next window must retain, and `p.open` holds the path to the open value — `hook.piece_path` decodes and copies any uncached open object key names out of the expiring window into `s.names` (reusing cached prefixes and compacting oversized buffers as paths unwind). On completion or error, the hook block is freed and `p.more` is cleared.

### Byte Retention, `so_far` Snapshots, and Binary Carryover

- **`build`:** Document nodes reference raw input offsets, so `p.keep` stays pinned to `0`.
- **`find`:** Closed answers are copied into `p.text` (`find_piece_copy`); while an answer, ring candidate, or potentially `.Wrong_Kind` container remains open, `p.keep = min(p.keep, finder_holds(&f))` pins only the earliest live byte.
- **`scan` (`hold.odin`):** At each window end, `scanner_hold` copies the authored spans (including `Format.bounds` head/tail) of every kept scalar/key, fact, pending `h.key`, and tabular header `h.head` from `h.hold_from` onward into `h.bytes`/`h.held` in text order so earlier windows can be freed (`scanner_end` tags the document `.Held` + `.Owns_Src`). Out-of-order formats (`h.scattered`, e.g. reopened TOML tables) use `hold_whole` (one contiguous span from `hold_from`). Under `.Drops`, `hold_drop` compacts `h.bytes`/`h.held` in place when `len(h.bytes) > 2 * h.held_live + HOLD_SLACK` (`4096` bytes) and shrinks past 4× slack.
- **Incremental `so_far` snapshots:** When `p.so_far` is true on an incomplete `build`/`scan` window, `builder_so_far`/`scanner_so_far` clone current nodes, drop any trailing key with no value yet, close open containers at `p.at` (flagging `.Cut`, plus `CONTAINER_PARTIAL` for scans), and charge the snapshot to a temporary peered `Memory_Budget` without mutating `s.blocks.held`.
- **Binary piece carryover (`binary_pieces.odin`):** `Binary_Piece` (shared by CBOR and MessagePack) saves/restores active and outer walk frames into 8-byte-aligned `u64` arrays (`binary_piece_cut`, `binary_piece_nest`, `binary_piece_load_frames`). When a definite-length container claims more items than fit in the current window, `binary_count_short` records `[2]u64{header_offset, required_end}` in `s.claims`; `binary_piece_read` prunes satisfied claims as `to` advances, defers completion on non-final windows while claims remain, and raises `count_too_large` `.Truncated` on the final window — matching whole-text validation byte for byte.

---

## 5. Record Framing and Parallel Pipelines

### `Records` Framing, Recovery, and Serial Batches

Every format's record stream embeds `tape.Records` at offset 0 (dispatched via `records_validate`, `records_find`, `records_scan`, `records_skip`, `records_window`, `destroy_records`):

- **Framing modes (`Framing`):** `.Lines` (NDJSON; skips blank lines, recovers at next line), `.Seq` (RFC 7464 ASCII RS `0x1E`; recovers at next RS), `.Elements` / `.Members` (array elements or object members at root or `Records.path`, populating `Record.key` under `.Members`; stops on first fault), and `.Concatenated` (back-to-back top-level values; recovers only via `skip_bad`/`records_skip`).
- **Path-framed records (`framing.odin`):** `Frame($L)` extracts `.Elements`/`.Members` at arbitrary `Name` + non-negative `Index` paths via four format callbacks (`open`, `child`, `pass`, `tail`) and a 5-stage machine (`Open`, `Child`, `Pass`, `Records`, `Tail`), keeping up to `FRAME_ROOM` (8) levels inline. Under `.Last`, a duplicate key encountered *after* a record was emitted ends the stream with `Fault{.Duplicate_Key}` since emitted records cannot be retracted. In piece streams, straddling off-path containers step child-by-child (`frame_pass_cut`) so the next window re-reads only the straddling child.
- **Bounds, recovery, and batch memory (`records.odin`):** `max_bytes` enforces per-record size limits (`RECORDS_RULES` `.Too_Wide`) pre-walk, post-walk, and across unread streaming windows. With `skip_bad` or `quarantine`, `records_gap` invokes `records_skip` and routes faulting records into `r.quarantine` (leaving `find`/`scan` outputs valid-only, while `records_validate` reports only faults). If `w.again` is set, the loop resets hooks/budgets and re-walks the record standalone. `records_scan` allocates batch documents inside `Records.block` (`Record_Block` / `Bump_Block`, a fast bump allocator with in-place last-allocation resize, SIMD zeroing up to 256 bytes, and 64 KiB `RECORD_CHUNK` coalescing across batches); without a `Memory_Budget`, one lent node room (`SCAN_NODES`) is reused via `scanner_restart` and copied into `r.block` per completed record. In streaming records, `records_window` validates/rebases each window and `records_window_end` updates `Pieces` to retain any cut record from `r.pos`.

### Parallel Text Records, Segmented Document Builds, and Binary Pipelines

All parallel fanout goes through `Options.runner: ^tape.Runner` (`tape.fan_each` / `tape.fan`, running inline on the calling thread when `runner == nil`). Shared caller or scratch allocators are wrapped locally on the stack in `hook.Locked_Allocator` (respecting `hook.same_backing` so two handles to one backing never acquire separate mutexes).

- **Parallel text records (`records_parallel.odin`):** For independent-record framings (`.Lines`, `.Seq`, DSV rows), `cut_delim_chunks` splits into up to `MAX_RECORD_CHUNKS` (128) chunks using `kernel.index_byte` past `PARALLEL_RECORDS_FROM`. `records_find_chunks`/`records_scan_chunks` require at least `PARALLEL_MIN_RECORDS` (64) output slots and 2 chunks, using `plan_bounded_chunks` (sampling up to 16 records or running average, up to 3 retries) so small batches never scan the whole input. `records_scan_chunks` carves disjoint 64-byte-aligned per-worker `Record_Block` slabs from one calling-thread slab and adopts any overflow chunks into `r.block.outgrown` (pre-reserving capacity so OOM never frees live documents). `records_validate_chunks` merges per-chunk `Bad_Entry` lists in source order so a full `out` leaves `r.pos`/`r.index` exact. Any `chunk.astray` (e.g. newline inside a quoted CSV cell) falls back cleanly to serial execution.
- **Parallel segmented document builds (`parts.odin`, `segments.odin`):** Formats that find structural seams inside one document emit `[]Part` (byte ranges, open container kinds, max depth, node/fact upper bounds) and call `parts_validate` or `parts_build`. `parts_build` allocates one shared `room: []Node` (plus per-seam scratch and `before` nodes for leading inline comments), one shared `facts: []Fact`, and `frames` slices up front, wiring every worker `Segment` to `refuse_blocks` for zero-allocation worker walks. `segments_join` compacts under-filled segments downward, verifies matching container depths/kinds across seams, patches cross-seam `.n`/child counts, places facts per segment in parallel, trims rooms past 25% slack, and runs `segments_dups`. Any `astray` seam, plan overflow, allocator refusal, or `.Refuse` syntax fault returns `built = false` for transparent single-threaded fallback.
- **Binary parallel and record pipelines (`binary_parallel.odin`, `binary_records.odin`):** CBOR and MessagePack share two-phase seam planning (`binary_plan_chunks`: probes up to `BINARY_WARM_TRIES` = 8 headers within `BINARY_GUESS_BYTES` = 4096 for `BINARY_WARM_BYTES` = 256 bytes each to synchronize on an item boundary, runs parallel relative passes, then reconciles one absolute pass into `Binary_Seam`/`Part` entries; `binary_seam_cut` returns `max(u64)` when `plan == nil` or all parts are placed so `run_abs` can also unwind seams without recording new parts) driving `binary_validate_parallel`, `binary_build_parallel` (falling back when `Budget.steps != 0`), and `binary_depth1_parts` (parallel root-array unmarshaling). `binary_records.odin` provides shared `Binary_Member_Key`, `binary_record_frame` (fast-pathing `.Concatenated` and delegating `.Elements`/`.Members` to `frame_path`), and `binary_record_walk` (hookless re-walk on `WALK_STOPPED` to find the next item boundary).

---

## Key Files and Testing

- **`lib/core/tape/`:** `token.odin`, `document.odin`, `fact.odin`, `format.odin`, `error.odin`, `path.odin`, `demand.odin`, `step.odin`, `read.odin`, `navigate.odin`, `children.odin`, `tabular.odin`, `doc_index.odin`, `place.odin`, `records.odin`, `stream_text.odin`, `reserve_{unix,windows,other}.odin`.
- **`lib/core/hook/`:** `hook.odin`, `budget.odin`, `levels.odin`, `open_keys.odin`, `pieces.odin`, `stack.odin`.
- **`lib/ops/build/`:** `read.odin`, `builder.odin`, `dups*.odin`, `step_match.odin`, `find*.odin`, `scan*.odin`, `query.odin`, `piece_reads.odin`, `hold.odin`, `framing.odin`, `records*.odin`, `parts.odin`, `segments.odin`, `binary_*.odin`.
- **Unit tests:** `lib/core/tape/test/`, `lib/core/hook/test/`, and `lib/ops/build/test/` exercise every subsystem against mock walks and custom/OOM-injecting/leak-tracking allocators without depending on any concrete format package.
