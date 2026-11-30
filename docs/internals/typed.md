# Typed Plans, Unmarshaling, and Marshaling (`lib/ops/typed`)

`lib/ops/typed` compiles Odin type descriptors (`typeid` / `runtime.Type_Info`) into reusable `Plan` tables and drives both single-pass unmarshaling (filling Odin values directly during a format walk, with no intermediate `tape.Document`) and typed marshaling (emitting either streaming tokens or format-native wire bytes).

Two boundaries shape the package:

- **Zero format imports.** Within `stury:`, `lib/ops/typed` imports only `lib/base/kernel`, `lib/base/spell`, `lib/core/hook`, and `lib/core/tape` (plus `base:intrinsics`, `base:runtime`, `core:time`, `core:strconv`, and `core:sync` guarded out on single-threaded Wasm). Wire encoding, punctuation, escaping, and numeric wire spelling live exclusively in format packages.
- **Zero global mutable state.** A compiled `Plan` is immutable after `plan_make` and safe to share lock-free across any number of threads. Callers supply explicit allocators (`caller`, `Options.scratch`, `Budget.memory`) and an optional `Options.runner`. Hot token and `bit_set` paths require little-endian layout (enforced at compile time with `#panic` / `#assert`).

---

## 1. Type Plans (`plan.odin`)

`plan_make(T, tag, opts, allocator)` compiles `T` into a flat `Plan` released by `plan_destroy`. Structs compile to a block of one `Record` per member followed by an `.End` sentinel; lists, maps, bit sets, and wrappers compile to one element `Record` plus `.End`. During unmarshaling, `Regs.b` always points one record past the active value (`b[-1]` reads the value; `b[0]` is the next expected struct key).

### `Plan`, `Record` (48 B), and `Meta` (112 B)

```odin
Plan :: struct {
	records:   []Record,     // flat blocks of records terminated by .End sentinels + solo pairs
	meta:      []Meta,       // cold per-record metadata indexed by Record.meta
	slots:     []u32,        // power-of-two struct hash tables (1-based member index, 0 = empty)
	arms:      []Arm,        // union arm descriptors (classes, tag, block index)
	root:      ^Record,      // initial Regs.b (points one past records[0])
	type:      typeid,
	size:      int,
	tag:       string,       // format struct tag key
	options:   Plan_Options, // Enum_Spelling + Rename + Key_Encoder
	strings:   []u8,         // plan-owned renamed/unescaped keys + keys spelled by `Plan_Options.keys`
	allocator: runtime.Allocator,
}

Record :: struct {
	using expected: hook.Expected_Key, // offset 0; size_of(Record) == hook.EXPECTED_STRIDE (48 B)
	first:          ^Record,           // child block start
	offset:         u32,               // member byte offset inside its struct
	stride:         u32,               // element byte stride in a list (0 elsewhere)
	meta:           u32,               // index into Plan.meta
	kind:           Read_Kind,         // hot kinds up to .F64; numeric kinds contiguous
	key_size:       u8,                // pre-encoded key length in Plan.strings (0 = slow path)
	key_off:        u16,               // byte offset into Plan.strings
}
```

- **`Record` layout invariants:** Placing `expected` at offset 0 lets `.Expects` walks cast `Regs.b` directly to `^hook.Expected_Key`. `Read_Kind` groups hot scalar/container kinds first (`.End`..`.F64`) with numeric kinds contiguous (`.I8..=.I64`, `.U8..=.U64`, `.F32`, `.F64`) so range checks compile to single comparisons.
- **`Meta` (112 bytes on 64-bit):** Cold per-record metadata indexed by `Record.meta`:
  - Identity and layout: `name` (serialized key), `field` (Odin field name), `type`, `size`, `align`, `count`, `tag`, `tag_size`, `key_kind`, `lower`.
  - Runtime descriptors and tables: `enum_info`, `map_info`, `len_mask` (64-bit member key-length prefilter), `slots`/`slots_n` (open-addressed struct table in `Plan.slots`), `arms` (union arm slice in `Plan.arms`), `required` (one past last `required` member), and `solo` (out-of-order `(copy, End)` pair index in `Plan.records`).
  - **`Meta_Flags` (`bit_set[Meta_Flag; u8]`):** `.Zeroed` (list elements need zeroing — excludes types whose readers write every byte, while keeping `Raw` zeroed because container-valued `Raw` writes on close), `.Frees` (value may own allocations), `.Must` (`required`), `.Omit_Empty` (`omitempty`), `.Omit_Unset` (`omitunset`), `.Signed` (signed enum/bit-set/map-key), `.Unspelled` (struct has a member requiring key decode), and `.Has_Omit` (struct has any omittable member).

### LIFO-Safe Builder, Cycle Guards, Tags, and Pre-Encoded Keys

- **LIFO-safe `plan_make`:** Temporary build lookup tables (`blocks`, `ends`, `unions`, `spelled`, `visiting`) are `[dynamic]` arrays rather than Odin `map`s, so `plan_make` works on LIFO allocators (such as `mem.Stack`) and reports duplicate struct keys deterministically.
- **Recursive types and union cycle guards:** Container and wrapper blocks register their `typeid` before filling children (`find_block`, `find_union`), storing integer block indices in `Record.first` until `plan_finish` shrinks buffers and resolves indices to `^Record` pointers (promoting structs with `required` members from `.Struct` to `.Required`). For unions, `classes_of` tracks active pointer/union ancestors in `b.visiting` to break recursive pointer-union cycles while enforcing disjoint `Classes` (`Bool`, `Number`, `String`, `Object`, `Array`, `Bytes`) across arms.
- **Tags, renames, and enum spelling:** `tag_lookup(tag, key)` reads `key:"value"` (honoring `\` escapes), falling back from the format's `tag` to `"stury"`. `"-"` skips a field or flattened `using` struct; flags accept `required`, `omitempty`, and `omitunset`. Unnamed fields apply `Rename` (`.None`, `.Camel`, `.Pascal`, `.Kebab`, `.Screaming`, `.Snake`) via `rename_member`, and enums follow `Enum_Spelling` (`.Name` or `.Int`).
- **Pre-encoded keys:** When `Plan_Options.keys` (a `Key_Encoder`: the bytes a name takes, 0 to leave it to the format's key writer) is set, `preencode_keys` reserves space upfront in `Plan.strings`, appends the spans it spells for non-omittable members plus a 16-byte tail pad, and records `key_off`/`key_size` on each `Record`.

---

## 2. Single-Pass Unmarshaling (`read.odin`, `seen.odin`, `cold.odin`, `stores.odin`, `repeats.odin`, `refuse.odin`)

`read` drives any format's monomorphic `$walk` over an unzeroed stack-backed hook (`Text_Reader`, `Refusing_Reader`, or `Cells_Reader`), resolving `Read_Budget` / `hook.scratch` and one-shot plans (`make_temp_plan`) out of line. `Unmarshal_Options` controls `borrow_strings`, `refuse_unknown`, optional refusal `path`, and a cached `plan`. Absent fields keep the target's existing bytes; `.All` and `.Group` duplicate policies return `Bad_Option{"dups"}`.

### Zero-Call Open-Path Register Machine and Hook Variants

- **Register contract:** `Regs.b` points one past the active `Record`, `Regs.c` holds the current struct base or next list element address, and `Regs.a` holds one past the list's allocated room (`NO_LIMIT` outside lists). One compare (`s.c >= s.a`) guards every value; list growth (`grow_list`) runs only when room fills, so struct fields pay zero container-kind branches.
- **Cache-line packing and inline frames:** Hot `Reader` fields (`base`, `len`, `frames`, `sp`, `room`, `borrow`, `flags: Reader_Flags`, `plan`, `expected`) sit in Cache Line 0 (`offset_of(Text_Reader, expected) + 8 <= 64`). Open containers push 64-byte `Frame` entries (`a, b, c, seen, data, run, owner, target`) onto a stack `[FRAME_ROOM]` (64) buffer, spilling to `scratch` only when deeper.

| Hook | Protocol Capabilities | Role |
|---|---|---|
| `Text_Reader` | `{.Skips, .Expects}` | Typed-value formats (JSON, CBOR, MessagePack, TOML, YAML, XML) with stack-local `hook.Expected_Memo`. |
| `Refusing_Reader` | `{}` | `.Refuse` duplicate-key enforcement over `hook.Open_Keys` (`[OPEN_KEYS_INLINE]` stack buffer) without building a document. |
| `Cells_Reader` | `{.Skips, .Columns, .Cell_Values}` | Delimited tabular formats (CSV, TSV) with row-0 header learning and keyless fixed-width replay. |

- **`Text_Reader` open path (`reader_hook`):** Matches in-order keys inline (`key_hit` masks the token's upper word with `hook.KEY_MASK`, comparing `<= 8` bytes via one `kernel.load8`, `9..=16` bytes via head/tail loads, and `> 16` via `key_rest`), handles `.String`, `.Number` (`store_number` with `INT_LO`/`INT_HI` and `f32` double-rounding guard), `.True`/`.False`, `.Object`, `.Array`, and clean in-order struct `.End` with zero calls on the open path.
- **Cold types and scalar stores (`cold.odin`, `stores.odin`):** Rare kinds (fixed arrays, maps, enums, bit sets, `.Maybe`/`.Ptr`/`.Union` wrappers, `Raw` byte-span capture, `time.Time` from RFC 3339 or CBOR tag-1 `epoch`, and positional structs via `POSITION_BLOCK`) route through `indirect`. `store_text` borrows undecoded slices under `borrow_strings` and otherwise writes exact-sized allocations (`copy_span` / `store_string`) so `mem_free_with_size` and `Memory_Budget` always match `len(text)`; `token_text` decodes temporary scalars into a stack buffer before spilling to `h.scratch`, distinguishing `.OOM` from `.Unspellable`.
- **`Refusing_Reader`:** Feeds every token to `hook.open_keys_token(&h.keys, t)`, tracks skipped subtrees manually (`passing`, `ends`, `value`, `done`), and always returns `.Next` so the walk skips nothing. `refusing_end` runs `open_keys_finish` and reports `.Duplicate_Key` at the earliest repeat unless an earlier walk fault or `Open_Keys.refused` OOM precedes it.
- **`Cells_Reader`:** Intercepts single-row struct/map targets via `one_row`. For lists of structs, `learn_columns` maps row 0's headers into `[hook.COLUMN_BITS]Column` (up to 63 columns; disables replay on overflow or repeated struct columns), classifying each column's `Cell_Read` (`.String`, `.I64`, `.F64`, `.Number`, `.Bool`, `.Hook`). Subsequent fixed-width rows set `replay.replays` and stream cells directly through `replay_cell` (`integer_short`, `float_short`, `number_short`, `match_bool_word`, `copy_span`) with no keys.

### Out-of-Order Keys, `seen`, and Canonical `first_met`

- **Struct lookup (`member_index`):** Plain keys reject lengths absent from `m.len_mask` in one bit test, linearly scan `<= SCAN_MEMBERS` (8) members using `hook.KEY_MASK` and 8-byte loads, and otherwise probe `Plan.slots` with `tape.text_hash` (invoking `Format.key_hash`/`tape.key_names` only for decoded keys).
- **Lazy `Frame.seen` tracking:** Structs stay unmonitored (`SEEN_ON == 0`) while keys arrive in declaration order. On the first out-of-order key, `seen_start` sets `SEEN_ON` (bit 63), tracks the first `SEEN_BITS` (61) members inline in `Frame.seen` (spilling past 61 into `f.data` under `SEEN_WIDE`, bit 62; bit 61 is `SEEN_TARGET`), and `mark_run` marks the cursor prefix passed so far. Under `.First`, repeated members return `.Skip` and `s.b` moves to the member's `solo` record; under `.Last`, repeats reset the field and move `s.b` to `solo` whenever a later member was already read (`read_after`).
- **Pre-populated map deduplication (`first_met`):** When a target map already held entries at open (`f.seen == 1`), `first_met` allocates a per-frame scratch set in `f.run` keyed by decoded/canonical keys (`map[string]rawptr` cloning non-`src` decoded strings, `map[u64]struct{}` for integer/enum keys) so `.First` skips duplicates within the object and `.Last` distinguishes pre-existing entries from entries written earlier in the same object. `first_remove` retracts keys for empty delimited cells.

### Target Rollback (`repeats.odin`) and Refusal Paths (`refuse.odin`)

- **Snapshots and iterative `release`:** On reads that may overwrite (`.Last` and refusing walks), `snapshot_before` copies `target` into inline `[BEFORE_ROOM]` (128 B) or `scratch`, and `hold_pointee`/`hold_map` lazily snapshot caller-owned pointees and maps into `Reader.held` before mutating them. `reset` frees read-owned allocations via `release` (an iterative `Release_Stack` with 16 inline entries; LIFO push ordering ensures child `.Value` steps run before `.Block`/`.Cells`/`.Back`, and pointers inside `src` are never freed) and restores pre-read bytes (or zeroes fresh storage). `held_map_reset` erases read-added entries before releasing and restores pre-existing entries even on mid-release OOM.
- **Refusal and path reporting:** Type mismatches call `refuse_at`, recording the first `tape.Fault{at = token_start, rules = &RULES, kind = .Refused, detail = u8(Typed_Refusal)}`, settling open frames (`settle_open`), optionally filling `Unmarshal_Options.path` via `fill_path` (substituting Odin `m.field` when a one-shot plan spelled `m.name`), and switching registers to `DEAD_BLOCK` (`dead_regs`, `dead_action`). The walk still validates the remainder of the input so syntax faults always supersede type refusals.

---

## 3. Parallel Unmarshaling (`parallel.odin`)

Large `.Slice` and `.Dynamic` targets decode chunks concurrently via `Options.runner` while preserving exact serial semantics on errors, duplicate policies, and target rollback.

| `Alloc_Class` | Condition | Worker Allocation & Abort Rollback |
|---|---|---|
| `.Serial` | Unknown/tracking/stack/Wasm/freestanding allocator, or heap with `Budget.memory != 0` | Falls back to serial read with zero races. |
| `.Blocks` | `.Free_All` without `.Free` (`Budget.memory == 0` or `>= 2 * BLOCK_INIT`) | Per-worker doubling `Worker_Block` bump allocators under `Block_Pool.lock`; arena owns worker blocks on abort. |
| `.Direct` | `hook.is_thread_safe_heap` with `Budget.memory == 0` | Workers allocate directly from `caller`; on abort, `release` frees every worker element using unbudgeted `caller` scratch. |

- **Two parallel drivers:**
  - **`read_parallel_list`:** Direct root-list driver (DSV, CBOR, MessagePack) over `parts: []Parallel_Part` (`2..=MAX_PARALLEL_PARTS`, coupled to `tape.MAX_RECORD_CHUNKS`).
  - **`read_parallel_spine`:** Nested/non-spine driver (JSON, JSONC, JSON5). Runs a serial prefix walk with `Probe_Reader(H)` that stops on the first `.Slice`/`.Dynamic` opening with remaining tail `>= tape.PARALLEL_FROM`, splits its elements via `$split_list`, parses chunks in parallel, gathers into the exact target slice (in parallel when `need >= 256 KiB`), closes the list frame, and resumes serially through `$walk_suffix` with open parent kinds (up to `SPINE_OPENS` = 64).
- **Worker memory and isolation:** `Block_Pool` holds the mutex, backing allocator, and shared `Budget.memory` accounting. In `.Blocks` mode, each worker's `Worker_Block` (`tape.Bump_Block`) grows from `clamp(part_bytes/4, BLOCK_MIN, BLOCK_INIT)` (4 KiB..64 KiB) up to `BLOCK_MAX` (4 MiB). All read scratch and each worker's temporary top-level element list (`Reader_Flag.Worker_List`, published into 56-byte `Worker_Out`) live in `scratch` (guarded by `Locked_Scratch` unless unbudgeted thread-safe heap) and are freed before return.
- **Exact fallback:** Any worker fault, refusal, `astray` seam, or budget refusal aborts cleanly and returns `false` so the caller reruns serially. In `read_parallel_spine`, `undo_target` restores `target` from `h.before`/`h.held` via `reset` using unbudgeted `undo_scratch`.

---

## 4. Marshaling (`marshal.odin`, `marshal_direct.odin`)

Both marshalers share `Plan` semantics (`resolve_marshal_plan`, `unwrap_wrapper`, `member_omitted`, `is_empty`, `decode_map_key`, `format_time_utc`):

### Token-Sink `typed.marshal` (`marshal.odin`)

Drives an explicit `Write_Frame` stack (`INLINE_FRAMES` = 64, spilling via `hook.grow_stack`) and emits `tape.Token_Kind` events to `$token` (plus optional `tag("datetime")` before `time.Time`):

- **Bounded wrapper unwrapping:** `unwrap_wrapper` chases `.Maybe`/`.Ptr`/`.Union` chains up to `tape.DEFAULT_DEPTH` (catching cyclic pointer/union chains with `Exceeded{.Depth}`), enforcing the same depth cap on container nesting.
- **Zero-allocation scalar spelling:** Formats scalars into `[SCALAR_ROOM]` (64 B) via `spell.put_i64`/`put_u64`/`put_f32`/`put_f64`/`put_rfc3339_utc` (refusing `Raw` with `Bad_Option{"raw"}`).
- **Iterative `is_empty` (`omitempty`):** Evaluates emptiness over a 64-frame `Empty_Frame` stack, taking a packed zero-byte scan for scalar `[N]T`, preserving `-0.0` as non-empty, and ignoring struct padding and `-`-skipped fields.

### Direct Compile-Time Marshaler `typed.marshal_direct` (`marshal_direct.odin`)

Keeps `Plan`, `Record`, and `Meta` private while specializing at compile time on format callbacks (`$SLOP`, `$KEY_ORDER: Key_Order`, `$NEEDS_COUNT`, `$USE_PREENCODED_KEYS`, `$HAS_STRUCT_PREP`, plus buffer/emitter procs) and returning `Marshal_Refusal` (`.None`, `.No_Spelling`, `.Malformed`):

- **Buffer and callback contract:** `buf_state`/`sync_cursor`/`grow`/`has_err` maintain `(buf, p, limit)` with `>= SLOP` writable bytes whenever `uintptr(p) <= uintptr(limit)`. Strings try `put_string_inline` before syncing via `put_string_sync`; rare scalars (`u64`, `f32`, UTC RFC 3339 `time.Time`, integer map keys) route through `Direct_Scalar` to `$put_rare`; map keys decode to `Direct_Key` (`.Text`, `.Int`, `.Uint`).
- **Scalar-register hot loop:** Holds `(buf, p, limit)` and the active 40-byte `Direct_Frame` (`cur`) in scalar registers; cold out-of-line helpers (`direct_step_map`, `direct_drain_bits`, `direct_step_sorted`) take unpacked scalar fields so `cur` never escapes to memory. Dispatches `.String`, `.I64`, `.F64`, `.Bool` before wrapper unwrapping, reuses the struct frame across consecutive elements of struct lists without pop/push, copies pre-encoded keys via `put_fast_bytes` (single 16-byte unaligned load/store for `<= 16` B), and specializes tight loops for `[]i64`/`[]f64`/`[N]i64`/`[N]f64` (`direct_put_prim_list`) and unsorted `map[string]i64`/`map[string]string` (`direct_put_flat_string_map`).
- **Pre-sorted struct index prep (`$HAS_STRUCT_PREP`):** `plan_for_each_struct` and `struct_member_info` let formats precompute per-struct sorted member indices (`struct_order_base` indexing into `sidx`) once per call, avoiding per-instance sorting for structs.
- **Iterative zero-alloc introsort (`direct_sort_entries`):** Sorted maps (and unprepped sorted structs) append into one reusable `sorted_entries` stack sorted in place by `direct_sort_entries` — a zero-allocation, zero-recursion introsort (median-of-3 Hoare partition, insertion sort `<= 16`, `direct_heapsort` fallback past `2 * floor(log2(n))`, 64-entry stack).

---

## Key Files and Testing

- **`lib/ops/typed/`:** `plan.odin`, `read.odin`, `seen.odin`, `cold.odin`, `stores.odin`, `repeats.odin`, `refuse.odin`, `parallel.odin`, `marshal.odin`, `marshal_direct.odin`.
- **`lib/ops/typed/test/`:** `helpers.odin`, `edge_cases_test.odin`, `parallel_test.odin`, `marshal_test.odin` — cover plan compilation (including LIFO allocators and recursive union cycles), `.First`/`.Last`/`.Refuse` duplicate policies, target rollback under OOM injection, parallel list/spine rollback across `.Blocks`/`.Direct`/`.Serial`, and `marshal`/`marshal_direct` parity across sorted/unsorted containers and `omitempty`/`omitunset`.
