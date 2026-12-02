# Typed Plans, Unmarshaling, and Marshaling (`lib/ops/typed`)

`lib/ops/typed` compiles Odin `typeid` / `runtime.Type_Info` descriptors into reusable `Plan` tables and drives single-pass unmarshaling (filling Odin values directly during a format walk without an intermediate `tape.Document`) and typed marshaling (streaming tokens or format-native wire bytes).

**Boundaries:** Zero format imports (depends only on `lib/base/{kernel,spell}`, `lib/core/{hook,tape}`, `base:*`, `core:{time,strconv,sync}`), zero global mutable state (`Plan` is immutable and lock-free shareable across threads), explicit caller allocators (`Options.scratch`, `Budget.memory`, `Options.runner`), and little-endian layout enforced at compile time (`#panic`/`#assert`).

---

## 1. Type Plans (`plan.odin`)

`plan_make(T, tag, opts, allocator)` compiles `T` into a flat `Plan` freed by `plan_destroy`. Structs compile to one `Record` per member followed by an `.End` sentinel; lists, maps, bit sets, and wrappers compile to one element `Record` + `.End`. During unmarshaling, `Regs.b` points one record past the active value (`b[-1]` reads the value; `b[0]` is the next expected struct key).

- **`Record` (48 B == `hook.EXPECTED_STRIDE`):** Embeds `hook.Expected_Key` at offset 0 so `.Expects` walks cast `Regs.b` directly to `^hook.Expected_Key`. Fields: `first: ^Record`, `offset: u32`, `stride: u32`, `meta: u32`, `kind: Read_Kind` (hot scalars up to `.F64` first; numeric kinds `.I8..=.F64` contiguous for range compares), `key_size: u8`, `key_off: u16` (into `Plan.strings`).
- **`Meta` (112 B):** Cold per-record metadata (`name`, `field`, `type`, `size`, `align`, `count`, `tag`, `tag_size`, `key_kind`, `lower`, `enum_info`, `map_info`, 64-bit `len_mask` prefilter, power-of-two `Plan.slots` slice, `Plan.arms` union slice, `required` watermark, `solo` out-of-order pair index) and `Meta_Flags` (`.Zeroed` — kept on `Raw` since container `Raw` writes on close; `.Frees`, `.Must`, `.Omit_Empty`, `.Omit_Unset`, `.Signed`, `.Unspelled`, `.Has_Omit`).
- **LIFO-safe & cycle-safe compilation:** Build tables (`blocks`, `ends`, `unions`, `spelled`, `visiting`) are `[dynamic]` arrays rather than `map`s so `plan_make` works on LIFO allocators (`mem.Stack`). Containers/wrappers register `typeid` before filling children, resolving integer `Record.first` indices to pointers in `plan_finish` (promoting required-member structs from `.Struct` to `.Required`). `classes_of` tracks active pointer/union ancestors in `b.visiting` to break recursive cycles while enforcing disjoint `Classes` (`Bool`, `Number`, `String`, `Object`, `Array`, `Bytes`) across union arms.
- **Tags, renames, pre-encoded keys:** `tag_lookup` checks format `tag` then `"stury"` (honoring `\` escapes; `"-"` skips fields/flattened `using`; flags: `required`, `omitempty`, `omitunset`). Applies `Rename` (`.None`/`.Camel`/`.Pascal`/`.Kebab`/`.Screaming`/`.Snake`) and `Enum_Spelling` (`.Name`/`.Int`). When `Plan_Options.keys` (`Key_Encoder`) is set, `preencode_keys` writes non-omittable keys + 16-byte tail pad into `Plan.strings`.

---

## 2. Single-Pass Unmarshaling (`read.odin`, `seen.odin`, `cold.odin`, `stores.odin`, `repeats.odin`, `refuse.odin`)

`read` drives monomorphic `$walk` over an unzeroed stack-backed hook. Absent fields keep existing bytes; `.All` and `.Group` duplicate policies return `Bad_Option{"dups"}`.

- **Register contract & cache layout:** `Regs.b` = one past active `Record`, `Regs.c` = struct base or next list element address, `Regs.a` = list room end (`NO_LIMIT` outside lists). One compare (`s.c >= s.a`) guards every value; `grow_list` fires only on overflow. Hot `Reader` fields sit in cache line 0 (`offset_of(Text_Reader, expected) + 8 <= 64`). Inline `[FRAME_ROOM]` (64 × 64 B `Frame`) spills to `scratch`.

| Hook | Capabilities | Role |
|---|---|---|
| `Text_Reader` | `{.Skips, .Expects}` | Value formats (JSON, CBOR, MessagePack, TOML, YAML, XML) with stack `hook.Expected_Memo`. |
| `Refusing_Reader` | `{}` | `.Refuse` duplicate enforcement via `hook.Open_Keys` (`[OPEN_KEYS_INLINE]`), manual subtree skipping, always returning `.Next`. |
| `Cells_Reader` | `{.Skips, .Columns, .Cell_Values}` | Tabular formats (CSV, TSV): row-0 header learning (`<= 63` cols) and keyless fixed-width `replay_cell` (`integer_short`/`float_short`/`number_short`/`match_bool_word`). |

- **Open path vs cold stores:** `Text_Reader.reader_hook` matches in-order keys inline (`hook.KEY_MASK` + 8-byte loads) and stores strings, numbers (`INT_LO`/`INT_HI`, `f32` double-rounding guard), bools, containers, and clean struct `.End` with zero calls. Rare types (fixed arrays, maps, enums, bit sets, `.Maybe`/`.Ptr`/`.Union`, `Raw`, `time.Time` RFC 3339 or CBOR tag-1 `epoch`, positional structs) route through `indirect`. `store_text` borrows undecoded slices under `borrow_strings` or allocates exact `len(text)` (`copy_span`) matching `Memory_Budget`.
- **Out-of-order keys, `seen`, and `first_met`:** `member_index` filters via `m.len_mask`, scans linearly `<= SCAN_MEMBERS` (8), else probes `Plan.slots` (`tape.text_hash`). Structs stay unmonitored (`SEEN_ON == 0`) while keys arrive in declaration order; on first mismatch, `seen_start` tracks 61 members inline in `Frame.seen` (bit 63 = `SEEN_ON`, bit 62 = `SEEN_WIDE` spill, bit 61 = `SEEN_TARGET`). `.First` skips repeats via `solo`; `.Last` resets and uses `solo` when `read_after`. Pre-populated maps (`f.seen == 1`) track per-object keys in scratch `first_met` sets.
- **Rollback & refusals (`repeats.odin`, `refuse.odin`):** `.Last`/refusing walks snapshot `target` into inline `[128]u8` `BEFORE_ROOM` (or `scratch`) and lazily snapshot caller pointees/maps into `Reader.held`. `reset` runs iterative `release` (16-entry inline `Release_Stack`, LIFO child-before-block order, never freeing `src` pointers) and restores pre-read bytes (even on mid-release OOM). Type mismatches call `refuse_at`, populate optional `Unmarshal_Options.path` (substituting `m.field` on one-shot plans), and switch to `DEAD_BLOCK` while continuing the walk so syntax faults supersede type refusals.

---

## 3. Parallel Unmarshaling (`parallel.odin`)

Concurrently decodes `.Slice`/`.Dynamic` targets via `Options.runner` with exact serial error/duplicate/rollback semantics:

| `Alloc_Class` | Condition | Worker Allocation & Abort Rollback |
|---|---|---|
| `.Serial` | Unknown/stack/Wasm/freestanding allocator, or heap with `Budget.memory != 0` | Serial fallback (zero races). |
| `.Blocks` | `.Free_All` without `.Free` (`memory == 0` or `>= 2 * BLOCK_INIT`) | Per-worker doubling `Worker_Block` (`4 KiB..64 KiB` -> `4 MiB`) under `Block_Pool.lock`. |
| `.Direct` | `hook.is_thread_safe_heap` with `Budget.memory == 0` | Direct `caller` allocs; abort frees worker elements via unbudgeted scratch. |

- **Two drivers:** `read_parallel_list` (root lists: DSV, CBOR, MessagePack; `2..=MAX_PARALLEL_PARTS`) and `read_parallel_spine` (JSON/JSONC/JSON5: `Probe_Reader` stops at first `.Slice`/`.Dynamic` with tail `>= tape.PARALLEL_FROM`, splits via `$split_list`, decodes in parallel, gathers in parallel when `need >= 256 KiB`, resumes serially via `$walk_suffix` up to `SPINE_OPENS = 64`). Any worker fault, refusal, `astray` seam, or budget hit restores `target` (`undo_target`) and returns `false` for serial fallback.

---

## 4. Marshaling (`marshal.odin`, `marshal_direct.odin`, `marshal_sort.odin`)

Both marshalers share `Plan` resolution, bounded wrapper unwrapping (`unwrap_wrapper` up to `tape.DEFAULT_DEPTH` to catch cycles), `member_omitted`, and iterative `is_empty` (64-frame `Empty_Frame` stack; packed zero-byte scan for scalar `[N]T`, `-0.0` non-empty, ignoring struct padding/`-` fields). Both refuse `Raw` with `Bad_Option{"raw"}`.

- **Token-sink `typed.marshal` (`marshal.odin`):** Explicit `Write_Frame` stack (64 inline, `hook.grow_stack` spill), formatting scalars into `[64]u8` `SCALAR_ROOM` via `spell.put_*` and emitting `tape.Token_Kind` events (+ `"datetime"` tag for `time.Time`).
- **Direct `typed.marshal_direct` (`marshal_direct.odin`, `marshal_sort.odin`):** Specializes at compile time on format callbacks (`$SLOP`, `$KEY_ORDER`, `$NEEDS_COUNT`, `$USE_PREENCODED_KEYS`, `$HAS_STRUCT_PREP`), keeping `(buf, p, limit)` (`>= SLOP` writable bytes when `p <= limit`) and the active 40-byte `Direct_Frame` in scalar registers while cold helpers take unpacked fields. Dispatches `.String`/`.I64`/`.F64`/`.Bool` before wrapper checks, reuses struct frames across struct-list elements, copies pre-encoded keys via `put_fast_bytes` (`<= 16` B single unaligned load/store), and specializes tight loops for `[]i64`/`[]f64`/`[N]i64`/`[N]f64` and unsorted `map[string]{i64,string}`.
- **Sorting (`marshal_sort.odin`):** `Direct_Sorted_Structs` (`$HAS_STRUCT_PREP`) precomputes sorted struct member order once per call (`DIRECT_INLINE_STRUCTS = 128`, `DIRECT_INLINE_RECS = 64`). Sorted maps use zero-allocation, zero-recursion prefix-word introsort (median-of-3 Hoare, insertion sort `<= 16`, heapsort fallback, 64-entry stack) and 8-bit LSD radix sort for string maps.

---

## Key Files and Testing

- **`lib/ops/typed/`:** `plan.odin`, `read.odin`, `seen.odin`, `cold.odin`, `stores.odin`, `repeats.odin`, `refuse.odin`, `parallel.odin`, `marshal.odin`, `marshal_direct.odin`, `marshal_sort.odin`.
- **`lib/ops/typed/test/`:** `helpers.odin`, `edge_cases_test.odin`, `parallel_test.odin`, `marshal_test.odin` (LIFO allocators, union cycles, duplicate policies, OOM rollback, parallel `.Blocks`/`.Direct`/`.Serial`, marshal parity).
