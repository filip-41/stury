# Structural Diff, RFC 6902 Patch, and CSS Selectors (`lib/ops/diff`, `lib/ops/css`)

`lib/ops/diff` computes format-neutral structural diffs, fact diffs, and RFC 6901/6902 JSON Pointers and Patches across any two `tape.Document`s. `lib/ops/css` compiles and matches the static subset of Selectors Level 4 over any markup `tape.Document`.

Neither package imports any format package (`diff` imports `lib/base/spell` and `lib/core/tape`; `css` adds `lib/base/kernel`). Both hold no mutable global state, take explicit caller allocators, and walk documents iteratively with explicit stacks.

## 1. `lib/ops/diff`: Structural Diff and RFC 6902 Patch

### Iterative Walk, Arenas, and `Scratch_Gate` (`diff.odin`)

`diff_documents(a, b, opts, allocator)` uses two `mem.Dynamic_Arena`s (no VM): an output arena stored in `Result.arena` (freed immediately when empty) and a temporary `scratch_arena`.

- **Guards and bounds:** Rejects `.Cut`, non-`.Borrowed` partial, or `.Borrowed` `CONTAINER_PARTIAL` documents upfront (`{partial = true}`). `walk_diff` uses an explicit `[dynamic]Walk_Task` (104 B) stack. `Options` (48 B) bounds `max_depth` (`tape.DEFAULT_DEPTH`), `max_changes` (`Result.truncated`), `max_edits` (`DEFAULT_MAX_EDITS` = 4096), and shared `Differ.work` (`MAX_WORK` = `1 << 26`).
- **Sticky `Scratch_Gate`:** Wraps `scratch_arena`. The first allocation or resize failure latches `failed = true` so hot helpers avoid per-call error plumbing while outer loops return `.Out_Of_Memory`.
- **Objects, keys, `Tabular_Ext`, `.Group`:** `collect_object_members` keys members by `(Class, decoded text)`: `.String` and `.Plain` share `Class.String` while `.Number`, `.Bool`, `.Null`, and `.Bytes` stay distinct (so YAML `1` and `"1"` do not collide). `Tabular_Ext` rows resolve headers via `tape.cell_key`. Under `.Group` (XML, HTML), two or more repeated keys wrap into a virtual array `Val{node = NO_NODE, group = items}`.

### Semantic Hashing, Equality, and Numbers (`value.odin`, `hash.odin`, `number.odin`)

- **Bottom-up memoized hashing (`hash.odin`, `value.odin`):** `hash_node` caches nonzero 64-bit hashes per node (`Hash_Frame`, 136 B; `.Bytes` is XOR-mixed with `0x9E3779B97F4A7C15` so it stays distinct from `.String`). Objects fold `mix64(kh ~ vh)` additively; arrays fold sequentially. When `a == b`, both sides share one `Doc_Index` and hash table, short-circuiting equal node indices unless `has_nan` was latched. `vals_equal` short-circuits unequal hashes before iterative `vals_equal_exact` (`Eq_Frame`, 240 B; empty containers match at `max_depth`).
- **Canonical 24-byte `Num_Val` (`number.odin`):** `.Int` (`i64`), `.Uint`, `.Float`, `.Wide_Int`, `.Raw_Bytes`. Promotes `.Uint <= max(i64)` and integral floats in `[-2^63, 2^64)` (`-0.0 == 0.0`, `NaN != NaN`); only `|f| >= 2^63` or `.Wide` enter cold `decode_number_text` (`role = .Key`).
- **Mersenne canonical hashing:** `[-2^63, 2^63 - 1]` hashes via `mix64(u64(i))`. Wider integers (`.Uint`, `.Wide_Int`, integral `.Float`) hash via `hash_wide_int(neg, |n| mod (2^61 - 1))` using `spell.residue` (`2^61 == 1 mod (2^61 - 1)` shifts 53-bit float significands by `exp % 61`), keeping `numbers_equal => hash_number`.

### Array Modes, Facts, and Patches (`sequence.odin`, `match.odin`, `facts.odin`, `patch.odin`)

| Array Mode | Trigger | Strategy |
|---|---|---|
| `.Sequence` | Default | Linear-space iterative Myers LCS (`[64]Span_Task` stack, common-end trim, hash pre-check, pairs contiguous hunks; exceeding `max_edits` or `work` emits whole-array `.Changed` plus `truncated`). |
| `.Position` | `Arrays.Position` | Pairs `xs[i]` with `ys[i]` up to `max(len)`. |
| `.Set` | `Arrays.Set` | Unordered multiset hash-bucket matching (`first[0]`, `next`). |
| `Key_Rule` | `match_key_rule` | Matches keyed elements by `rule.member` hash (`first[1]`), unkeyed by element hash (`first[0]`), then positionally. Post-walk `probe_key_side` checks hash-skipped subtrees so `Result.unused_keys` stays exact. |

- **Fact diffing (`facts.odin`):** When `Options.facts` is set, gates `active_facts` across `DIFF_FACT_MASK & (a.present | b.present)` (comments, tags, tag numbers, anchors, attributes). `quiet` checks binary-searched `subtree_has_facts` plus `.Dates`. Strips one delimiter-adjacent space on comments and sorts decoded `key=value` attributes before emitting `.Fact` changes.
- **RFC 6901/6902 (`patch.odin`):** `decode_pointer` and `encode_pointer` (`~1` <-> `/`, `~0` <-> `~`), plus `parse_array_index`. Iterative `diff_to_patch` (`Patch_Task` 80 B, `Patch_Op` 64 B) maintains `live[0..<lo_j] == ys[0..<lo_j]` across Myers hunks (in-place diff at `lo_j + k`, removals at `lo_j + paired`, inserts at `lo_j + k`).

## 2. `lib/ops/css`: Selector Compilation and Matching

### Compiler (`ir.odin`, `lex.odin`, `compile.odin`)

Lowers static Selectors Level 4 into flat contiguous arrays (`complexes`, `compounds`, `tests`, `text`) indexed by 8-byte `Run{lo, n}`, with 32-byte `Test` entries (`payload: match{name, value} | nth{a, b}`, `list: Run`, `kind`, `op`, `flags: {.Fold, .Last, .Of_Type}`).

- **Supported subset:** Comma lists, combinators (descendant, `>`, `+`, `~`), `*` and type selectors, `#id` (`[id=v]`), `.class` (`[class~=v]`), all 7 attribute operators with `i`/`s`, `:is`, `:where`, `:not`, `:has` (nested `:has` refused), `:root`, `:empty`, `:nth-child`, `:nth-last-child`, `:nth-of-type`, `:nth-last-of-type` (`An+B`, `odd`/`even`, `of S`), and `:first-*`/`:last-*`/`:only-*`.
- **Bounds and escapes:** `scan_escape` decodes up to 6 hex digits plus optional whitespace (`0`, surrogates, and `> U+10FFFF` map to `U+FFFD`). Compilation enforces `MAX_NESTING` (32) and cumulative `MAX_COMPOUNDS` (256), bounding matcher depth at compile time.

### Iterative Matcher (`select.odin`, `match.odin`, `attr.odin`, `nth.odin`)

`select(doc, from, sel, opts, allocator)` walks markup elements (`!tape.is_text_key`) below `from`, returning `Found` (`matches`, `steps`, `steps_of`). Refuses `.Cut` and partial docs (`Found.partial = true`); `Tabular_Ext` returns empty.

- **Iterative state:** 28-byte `Level` (`Child_Range{next, end}`, `prev_key`, `prev_value`, `frame`, `count`, `top`) plus an open-chain `Frame` stack. `next_element` skips subtrees via `tape.node_after`; `children_from(doc, parent, after_value)` anchors sibling scans directly at `node_after`.
- **Combinators and pseudo-classes (`match.odin`, `nth.odin`):** `.Child` (`>`) loops iteratively in `match_at` (capped by `MAX_COMPOUNDS`); `.Next` (`+`) reads cached `Frame.prev_key` and `Frame.prev_value` in O(1); `:root` checks `parent < 0 && index == 1` plus one `children_from` probe; `:nth-last-*`, `~`, and `:has` anchor via `children_from`, stopping early past `b` when `a <= 0` and skipping unneeded subtrees via `need_subtree` and `stop_after_first`.
- **Fast paths and budgets (`attr.odin`, `select.odin`):** `Options.no_paths = true` skips path building; otherwise `group_index` caches `Group_Run` per depth in `m.runs` for O(1) shared-ancestor hits. Plain unheld tokens slice `doc.src` directly (`node_string_plain`); case-sensitive `*=` uses `kernel.index_bytes`; `Options.fold = true` enables ASCII folding for HTML5. `take_step` enforces `opts.budget.steps` (default 10,000,000) and polls atomic `opts.cancel` every 1,024 steps (`Exceeded{.Steps}`).

## Key Files and Testing

- **`lib/ops/diff/`:** `diff.odin`, `match.odin`, `value.odin`, `hash.odin`, `number.odin`, `sequence.odin`, `facts.odin`, `patch.odin`; tests in `lib/ops/diff/test/`.
- **`lib/ops/css/`:** `ir.odin`, `lex.odin`, `compile.odin`, `select.odin`, `match.odin`, `attr.odin`, `nth.odin`; tests in `lib/ops/css/test/` (including deep-document bounded-stack tests).
