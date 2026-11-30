# Structural Diff, RFC 6902 Patch, and CSS Selectors (`lib/ops/diff`, `lib/ops/css`)

`lib/ops/diff` computes format-neutral structural diffs, fact diffs, and RFC 6901/6902 JSON Pointers and Patches across any two `tape.Document` values. `lib/ops/css` compiles and matches the static subset of Selectors Level 4 over any markup `tape.Document`.

Two boundaries shape both packages:

- **Zero format imports.** Within `stury:`, `lib/ops/diff` imports only `lib/base/spell` and `lib/core/tape`, while `lib/ops/css` imports only `lib/base/kernel`, `lib/base/spell`, and `lib/core/tape`. Format-specific decoding and duplicate rules arrive exclusively through `tape.Format`, and attributes are read from their facts by `tape.attribute`.
- **Zero global mutable state and bounded stack depth.** All buffers, compiled selectors, and result arenas use caller-supplied allocators. Document traversals are iterative so arbitrarily deep inputs cannot overflow the native call stack.

---

## 1. `lib/ops/diff`: Structural Diff and RFC 6902 Patch

### Iterative Tree Walk, Arenas, and `Scratch_Gate` (`diff.odin`)

`diff_documents(a, b, opts, allocator)` initializes a stack-local `Differ` backed by two `mem.Dynamic_Arena` instances (no virtual memory): an output arena returned in `Result.arena` (freed by `destroy_result`, and destroyed immediately if both `changes` and `unused_keys` are empty) and a private `scratch_arena` freed on return.

- **Partial-document refusal:** `diff_documents` and `diff_to_patch` check `is_partial_doc` before allocating an output arena and immediately return `{partial = true}` when either document has `.Cut in doc.flags`, has `doc.partial != nil` without `.Borrowed`, or is a `.Borrowed` partial document containing any `CONTAINER_PARTIAL` node (matching `lib/ops/css`).
- **Zero native recursion:** `walk_diff` drives a heap `[dynamic]Walk_Task` (104 B on 64-bit) stack pushing `.Compare` and `.Pop` frames while maintaining live `old` and `new` `[]tape.Step` paths.
- **Bounds (`Options`, 48 B):** Caps nesting depth (`max_depth`, defaulting to `tape.DEFAULT_DEPTH`), emitted changes (`max_changes`, latching `Result.truncated`), and per-array Myers edits (`max_edits`, defaulting to `DEFAULT_MAX_EDITS` = 4096), alongside a shared `Differ.work` budget (`MAX_WORK` = 1 << 26) enforced across Myers common-end trimming, middle-snake searches, and key-rule probing.
- **Sticky `Scratch_Gate` OOM handling:** `d.scratch` wraps `scratch_arena` behind `scratch_gate_proc`. The first `.Alloc`/`.Resize` failure or short return latches `d.scratch_gate.failed = true` and fails all later scratch requests, letting hot non-error-returning helpers (`hash_node`, `vals_equal_exact`, `scalars_equal`, map inserts) omit per-call error plumbing while outer loops check `d.scratch_gate.failed` and return `.Out_Of_Memory`.
- **Objects, key classes, `Tabular_Ext`, and `.Group` virtual arrays:** `collect_object_members` scans `a` then `b` in one pass into `d.scratch`, keying members by both semantic key `Class` and decoded text (`.String` and `.Plain` share `Class.String` for cross-format JSON/YAML matching, while `.Number`, `.Bool`, `.Null`, and `.Bytes` stay distinct so e.g. YAML `1: x` and `"1": x` never collide) and cloning only keys decoded into its 256-byte stack buffer. For `Tabular_Ext` rows (`k_node == tape.NO_NODE`), `read_member_key` decodes synthetic column headers via `tape.cell_key` as `Class.String`. Under `tape.Duplicates.Group` (XML/HTML), `member_val` wraps 2+ repeated sibling keys into a virtual array `Val{node = tape.NO_NODE, group = items}`; whole-emitted `Change` (80 B) records reference `val_first_node` (`group[0]`).

### Semantic Hashing, Equality, and Numbers (`value.odin`, `number.odin`)

Comparisons classify nodes into semantic `Class` values (`.Null`, `.Bool`, `.Number`, `.String`, `.Bytes`, `.Array`, `.Object`), keeping `.Bytes` distinct from `.String` (`hash_scalar` XOR-mixes `.Bytes` with `0x9E3779B97F4A7C15` so identical raw bytes never collide with UTF-8 strings).

- **Memoized bottom-up hashing (`value.odin`):** `hash_node` caches nonzero 64-bit hashes per node in `d.hashes[side]` over a reusable `d.hash_stack` (`Hash_Frame`, 136 B). Objects fold `mix64(kh ~ vh)` additively (order-independent); arrays fold `mix64(acc ~ vh)` sequentially (order-dependent), finalizing with `nonzero_hash(mix64(acc ~ count))`. When `a == b`, both sides share one `Doc_Index` and hash table; `vals_equal_exact` and `quiet` short-circuit identical node indices unless `has_nan` was latched while hashing.
- **Exact deep equality (`value.odin`):** `vals_equal` short-circuits unequal hashes before running `vals_equal_exact` on a reusable `d.eq_stack` (`Eq_Frame`, 240 B), checking container lengths, cached child hashes, and member/element values (including `.Group` slices). Empty `{}` and `[]` compare equal even at `depth == max_depth` without tripping `too_deep`.
- **Canonical 24-byte `Num_Val` (`number.odin`):**

```odin
Num_Val :: struct {
	using _: struct #raw_union {
		i:   i64,
		u:   u64,
		f:   f64,
		dec: string,
	},
	kind: Num_Kind, // .Int, .Uint, .Float, .Wide_Int, .Raw_Bytes
}
```

- **Inline fast path with cold wide decoding:** `node_num` reads `tape.node_number`, promoting `.Uint <= max(i64)` to `.Int` and normalizing integral floats in `[-2^63, 2^64)` via `float_num` so `-0.0 == 0.0` (both `.Int{0}`), while `NaN != NaN` is enforced directly. Only `.Float` with `|f| >= 2^63` (`node_num_float_large`) or `.Wide` (`node_num_wide`) enter cold decoding, invoking `doc.format.decode` uniformly via `decode_number_text` (`role = .Key`) across decimal, hex, and wide numbers (including leading-zero wide integers and unspellable `.Raw_Bytes`).
- **Mersenne canonical hashing:** `hash_number` guarantees `numbers_equal(a, b) => hash_number(a) == hash_number(b)`. Values in `[-2^63, 2^63 - 1]` hash via `mix64(u64(i))`. Every integer outside `i64` (`.Uint`, `.Wide_Int`, and integral `.Float`) hashes via `hash_wide_int(neg, |n| mod (2^61 - 1))` using two-fold Mersenne reduction `mod_hash_p` (`HASH_MOD = (1 << 61) - 1`): decimal strings fold `acc * 10 + digit`, while integral floats exploit `2^61 == 1 mod (2^61 - 1)` to shift their 53-bit significand by `exp % 61`. Cross-kind `.Wide_Int` vs. integral `.Float` equality compares exact decimal digits via `wide_int_equals_float`.

### Array Alignment Modes (`sequence.odin`, `match.odin`)

`push_array_tasks` selects among four array alignment modes:

| Mode | Trigger | Strategy |
|---|---|---|
| **`.Sequence`** | Default (`Arrays.Sequence`) | Linear-space iterative Myers LCS (`sequence_edits`) using `seq_middle` forward/backward snakes over a fixed `[64]Span_Task` stack. Trims common ends, checks `hx[i] == hy[j]` before `vals_equal_exact`, and pairs contiguous removed/added hunks element-by-element; exceeding `max_edits` or `Differ.work` emits a whole-array `.Changed` and sets `truncated`. |
| **`.Position`** | `Arrays.Position` | Pairs `xs[i]` with `ys[i]` by identical index up to `max(len(xs), len(ys))`. |
| **`.Set`** | `Arrays.Set` | Unordered multiset matching (`collect_matched`, `member == ""`) via hash-bucketed chains (`first[0]`, `next`); reordering equal elements emits no change. |
| **`Key_Rule`** | `match_key_rule` matches `d.new` | Chains keyed elements by decoded `rule.member` hash in `first[1]` and unkeyed elements by whole-element hash in `first[0]`, then pairs leftover unkeyed elements positionally. Index-shifted matches emit distinct `old_path` and `path`. |

After `walk_diff`, `probe_key_side` iteratively checks any unvisited `Key_Rule.at` path (`tape.Name`, `tape.Index`, `tape.All`, and `.Group` arrays) so rules inside hash-skipped equal subtrees are not falsely listed in `Result.unused_keys`.

### Fact Diffing (`facts.odin`)

When `Options.facts` is set, `init_facts` computes `active_facts = DIFF_FACT_MASK & (a.present | b.present)` across `.Comment`, `.Comment_Inline`, `.Comment_Foot`, `.Tag`, `.Tag_Number`, `.Anchor`, and `.Attribute`, so a commented document diffed against one of a format without comments reports the comments:

- **Subtree and spelled-tag gating:** `quiet` gates hash-equal subtree skipping using binary-searched `subtree_has_facts` and spelled-date checks (a document flagged `.Dates` when `.Tag in doc.present`).
- **Stack-buffered extraction:** `diff_facts` collects per-kind texts into stack `[8]string` buffers (spilling to `d.scratch` past 8): comments strip one delimiter-adjacent space (`/* x */` and `# x` normalize to `"x"`), tags format numeric tags or fall back to a spelled date's name (`tape.date_kind`), and attributes sort decoded `key=value` pairs before emitting `.Fact` changes joined by `"\n"`.

### RFC 6901/6902 Pointers and Patches (`patch.odin`)

- **Pointer helpers:** `decode_pointer` unescapes `~1` -> `/` and `~0` -> `~` (enforcing leading `'/'`), paired with `destroy_pointer_tokens`; `parse_array_index` parses `"-"`, `"0"`, or no-leading-zero unsigned decimal indices; private `encode_pointer` escapes `~` -> `~0` and `/` -> `~1`.
- **Iterative patch generation:** `diff_to_patch` (honoring `max_edits`, `max_changes`, `max_depth`) drives a `[dynamic]Patch_Task` (80 B) stack emitting 64-byte `Patch_Op` records backed by `Patch.arena` (`doc`/`node` borrow `b`, while virtual `.Group` arrays clone into `Patch_Op.nodes`).
- **Live array index invariant:** `push_patch_array` walks Myers hunks left-to-right keeping `live[0..<lo_j] == ys[0..<lo_j]`: paired elements diff in place at `lo_j + k`, excess removals emit `.Remove` repeatedly at `lo_j + paired`, and excess additions insert sequentially at `lo_j + k`, so sequential application transforms `a` into `b`.

---

## 2. `lib/ops/css`: Selector Compilation and Matching

### Selector Compiler (`compile.odin`)

`compile(text, allocator)` lowers the static Selectors Level 4 subset into flat contiguous arrays (`complexes`, `compounds`, `tests`, `text`) indexed by 8-byte `Run{lo, n}` slices (`destroy` frees all buffers):

```odin
Test :: struct {
	payload: Test_Payload, // #raw_union: match{name, value: Run} | nth{a, b: i64}
	list:    Run,          // nested complexes for :is/:where/:not/:has or :nth-child(of S)
	kind:    Test_Kind,    // .Type, .Attribute, .Is, .Not, .Has, .Root, .Empty, .Nth
	op:      Attribute_Op, // .Exists, .Equals, .Includes, .Dash, .Prefix, .Suffix, .Substring
	flags:   Test_Flags,   // bit_set[Test_Flag; u8]: .Fold (`i`), .Last, .Of_Type
} // 32 B
```

- **Grammar and desugaring:** Comma-separated lists; combinators (`Descendant`, `Child` `>`, `Next` `+`, `Subsequent` `~`); universal `*` and type selectors; `#id` (`[id=v]`) and `.class` (`[class~=v]`); all seven attribute operators with `i` (`.Fold`) / `s` flags; logical `:is`, `:where`, `:not`, and relative `:has` (nested `:has` refused); structural `:root`, `:empty`, `:nth-child` / `:nth-last-child` (`An+B`, `odd`/`even`, optional `of S`), `:nth-of-type` / `:nth-last-of-type`, plus `:first-*`, `:last-*`, and `:only-*` (emitting two `.Nth` tests).
- **Escapes, depth bounds, and faults:** `scan_escape` decodes up to 6 hex digits plus one optional whitespace (mapping `0`, surrogates, and past `U+10FFFF` to `U+FFFD`) or literal escaped bytes; strings drop escaped line ends and refuse unescaped newlines. `parse_list` and `parse_complex` enforce `MAX_NESTING` (32) and cumulative `MAX_COMPOUNDS` (256) across nested pseudo-classes, bounding matcher recursion at compile time. Errors return `tape.Fault` under `@(rodata) RULES` with `Detail` (`.Syntax`, `.Pseudo_Class`, `.Pseudo_Element`, `.Namespace`, `.Nesting`).

### Iterative Document Walk and Matcher (`select.odin`)

`select(doc, from, sel, opts, allocator)` walks markup elements below `from` (any `.Key` member where `!tape.is_text_key`) and returns `Found` (`matches`, `steps`, `steps_of`, `destroy_found`).

- **Partial-document and tabular refusal:** Sets `Found.partial = true` and returns immediately on `.Cut` documents or partial path-read documents (`.Borrowed` checks both `subtree_has_partial` and `ancestors_have_partial`). `Tabular_Ext` documents return empty without panic.
- **28-byte `Level` and open-chain `Frame` stacks:** `start` seeds ancestor frames down to `from`, and `walk_next` traverses elements iteratively with zero native recursion using `Level` (28 B) and open-chain `Frame` entries (`key`, `value`, `prev_key`, `prev_value`, `parent`, `index`, `depth`):

```odin
Child_Range :: struct {
	next, end: tape.Node_Index, // 8 B cursor over a whole non-tabular .Object's direct members
}

Level :: struct {
	children:   Child_Range,
	prev_key:   tape.Node_Index,
	prev_value: tape.Node_Index,
	frame:      i32,
	count:      u32,
	top:        u32,
} // 28 B
```

- **Combinators and `node_after`-anchored scans:** `next_element` skips subtrees via `tape.node_after(doc, value)` with no per-node allocation, while `children_from(doc, parent, after_value)` anchors forward sibling scans directly at `tape.node_after(doc, after_value)`:

| Construct | Evaluation Path |
|---|---|
| **`.Child` (`>`)** | Loops iteratively inside `match_at` without consuming a call frame (nested recursion capped by `m.match_depth < MAX_COMPOUNDS`). |
| **`.Next` (`+`)** | O(1) lookup from cached `Frame.prev_key`/`prev_value`; falls back to a parent scan only on temporary chained-`+` (`a + b + c`) frames. |
| **`:root`** | O(1) check (`at.parent < 0 && at.index == 1`) plus one `children_from` probe verifying no later root element exists. |
| **`:nth-last-*` / `~` / `:has`** | `children_from` anchors reverse-indexed `:nth-last-*` scans (stopping early past `b` when `a <= 0`) and `:has(+)`/`:has(~)` sibling walks (using `need_subtree` and `stop_after_first` to skip unneeded subtrees). Single-compound `:has(>)` checks direct children only; general `:has` reuses `m.levels`/`m.frames` via `subtree_matches`. |

- **Path caching, fast paths, and budgets:**
  - **`no_paths` and `group_index` shared-ancestor caching:** Setting `Options.no_paths = true` skips path construction entirely and appends only `Match{value}` when callers do not need `Found.steps`. Otherwise, `record` builds relative `Step{key, index}` paths via `group_index`, caching the last `Group_Run{parent, key, value, index, count}` per depth in `m.runs`. Shared ancestors hit in O(1), and subsequent same-name siblings resume from `children_from(doc, parent, run.value)`.
  - **Plain-token and substring fast paths, HTML folding:** Unescaped, unheld `.String`/`.Plain` tokens slice `doc.src` directly via `node_string_plain` without stack buffer zeroing or decode dispatch. Case-sensitive `*=` calls SIMD-accelerated `kernel.index_bytes`. `Options.fold = true` enables ASCII case-folding on element and attribute names (when `!fold`, `same_type` uses `doc.format.same_text` directly). Decoded names use 64-byte stack buffers and attribute values / `:empty` text use 256-byte stack buffers, spilling longer payloads into `m.scratch`.
  - **Step budget and cancellation:** `take_step` enforces `opts.budget.steps` (default `DEFAULT_MAX_STEPS` = 10,000,000) and polls `opts.cancel` via relaxed atomic load every 1024 steps, aborting cleanly with `tape.Exceeded{kind = .Steps}`.

---

## Key Files and Testing

- **`lib/ops/diff/`:** `diff.odin`, `match.odin`, `value.odin`, `number.odin`, `sequence.odin`, `facts.odin`, `patch.odin`.
- **`lib/ops/diff/test/`:** `helpers.odin`, `diff_test.odin` — format-free tests covering object/escape diffs, Myers LCS vs. reference DP, `.Position`/`.Set`/`Key_Rule` and `unused_keys`, `.Bytes` vs. `.String`, decimal/hex/float/wide numeric edges, deep nesting and `.Group` virtual arrays, `Tabular_Ext`, fact diffing, RFC 6901/6902 pointers/patches, and OOM sweeps.
- **`lib/ops/css/`:** `compile.odin`, `select.odin`.
- **`lib/ops/css/test/`:** `helpers.odin`, `select.odin`, `deep.odin` — format-free tests covering Selectors Level 4 features, CSS escapes, HTML case folding, subtree scoping, `group_index` paths, partial/cut/tabular guards, cumulative nesting and step/cancel bounds, OOM sweeps, and deep-document matching on a bounded POSIX thread stack.
