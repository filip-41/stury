# Schema Internals (`lib/schema/*`)

The schema stack is split into six format-neutral packages layered over `lib/schema/rules`:

1. **`lib/schema/rules`**: compiled schema IR (`Description`, including optional `Node.attributes` and `Xml_Schema_Ext`), format-neutral `Value` hashing/equality, arbitrary-precision `Decimal`, compiled `Leaf` rules, and all 19 JSON Schema string format/IDNA/URI validators.
2. **`lib/schema/check`**: compiles `Description` into an immutable thread-shareable `Plan` and validates streams or documents in one pass (including typed XML attributes, Glushkov NFA / linear-sequence XML child-element ordering, schema-guided XML scalars, and prefixed `targetNamespace` matching when active, at zero cost on JSON plans).
3. **`lib/schema/ddl`**: parses SQL `CREATE TABLE` dumps (PostgreSQL, MySQL, SQLite) into `rules.Description` + `Table_Meta`.
4. **`lib/schema/xsd`**: compiles W3C XML Schema 1.0/1.1 subset (`.xsd` `tape.Document`, failing closed on unsupported constructs) and XML DTD (`.dtd` or internal `<!DOCTYPE [...]>` subset) into `rules.Description` + `Schema_Meta`, with zero format imports and freestanding `wasm32` support.
5. **`lib/schema/schema`**: reads JSON Schema Drafts 4/6/7/2019-09/2020-12 from any `tape.Document`, writes Draft 2020-12, generates reports/samples, infers schemas, and compares descriptions (including XML attributes and child-element order) for inclusion.
6. **`lib/schema/model`**: compiles Odin types + struct tags + `Registry` into plans that load (document or stream), validate, dump (direct or document), patch, migrate, describe, and generate Odin source.

**Shared boundaries:** Zero format imports (format semantics arrive via `tape.Format` and walks), zero global mutable state (tables reside in `@(rodata)`), explicit caller allocators, and iterative explicit-stack traversals throughout.

---

## 1. `lib/schema/rules`: IR, Values, Decimals, Leaves, and Formats

### Schema IR & Branch Expansion (`description.odin`)

`Description` stores flat pools (`nodes`, `arrays`, `objects`, `texts`, `anchors`, `names`, `bases`) indexed by 32-bit `Node_Index` (`NONE = -1`). Container records sit out-of-line so scalars stay compact:

| Struct | Size (64-bit) | Contents |
|---|---|---|
| `Rules` | 160 B | Numeric bounds/`multipleOf`, `pattern`/`format`, length/item/member limits, read/write/format flags, `Markup_Node` |
| `Node` | 464 B | `Rules`, `anyOf`/`allOf`/`oneOf`, `enum`/`examples`/`const`/`default`, `cond`, refs, `array`/`object`/`attributes` indices, `kinds`, `Ref_Spellings` |
| `Array` | 64 B | `prefix`, `minContains`/`maxContains`, `contains`, `items`, `tuple`, `evaluates_contains` |
| `Member` | 184 B | `name`, `Rules`, `node`, `required`, `only_required` |

- **Refs & `branches`:** `Ref_Spellings` distinguishes `.Ref_Dynamic`, `.Ref_Recursive`, `.Dynamic_Recursive`, and `.Dynamic_Static` (statically resolved second ref in `Node.dynamic_ref`). `ref_only`/`ref_end` guard cycles (`hops == len(d.nodes)` -> `NONE`). Iterative `branches` expands static refs, `allOf`, `anyOf` (plus `oneOf`, `if`/`then`/`else`, `dynamic_targets` when `choices == true`) checking `len(forks) > rem / len(ways)` to cap `limit` without overflow or leaks on OOM.
- **Ownership:** `description_destroy` frees pools, `texts`, and top-level slices, but not nested `[]Value`/`[]Member_Value` inside `enum`/`const`/`default`/`examples` (callers borrow `Node_Ref` or back with an arena).

### Format-Neutral `Value`, Hashing, and Equality (`value.odin`)

`Value` unifies Odin scalars/slices with `Node_Ref{doc, node}`, collapsing `.String`/`.Plain`/`.Bytes` into `.String` (7 JSON Schema types).

- **Decoding & interior-subslice safety:** `number_text_ex` slices raw `NUMBER_KIND == 0` decimals zero-copy; `decode_decimal_node` sets `tk.role = .Key` for uniform `Format.decode`. `aliases_buf` detects right-aligned interior subslices inside scratch buffers so normalization never overwrites its own input and `collect_object` clones stack-aliased keys before reusing its 128 B buffer.
- **Duplicates & `.Group`:** `collect_object` honors `.Group`/`.First` (else `.Last`), resolves `Tabular_Ext` via `tape.cell_key`, and coalesces `.Group` repeats into virtual `[]Value` slices.
- **Iterative `value_hash` & `value_equal`:** Scalars run zero-alloc (`128 B` stack buffers; `NaN != NaN`, `+Inf == +Inf`). Containers use explicit stacks: `value_hash` (56 B `Frame`, order-independent additive object `hash_mix`); `value_equal` (linear `<= 8` keys, scratch map `> 8`). `hash_decimal` guarantees `value_equal => value_hash` across arbitrary exponents (`|E| < 10^36` as `i128`, wider normalized via `hash_decimal_wide`).

### Arbitrary-Precision `Decimal` (`decimal.odin`)

`Decimal` (80 B) is a zero-alloc view of `(-1)^neg * 0.<head><tail> * 10^(point ± wide)` with stripped leading/trailing zeros (canonical zero: `head == tail == wide == ""`, `neg == false`).

- **Thresholds:** Exponents up to `EXPONENT_DIGITS = 30` stay in `point: i128`; wider exponents spill to `wide` with `LOW_DIGITS = 36` (`LOW_SCALE = 1e36`). `PLAIN_ZEROS = 20` caps non-exponential output. `normalize_decimal_text` normalizes `+`, `.5`, `5.`, and digit-bounded `_`, separating `.Out_Of_Memory` from `.Invalid`.
- **Exact `decimal_multiple_of`:** Judged when `y.wide == ""` and `ny <= LONG_DIVISOR_DIGITS` (200), capping trailing 10-shift at `MULTIPLE_SHIFT = 700` (since for `Y < 10^200`, `v_2(Y) <= 664 < 700` and `v_5(Y) <= 286 < 700`):
  - `ny <= 9`: `u64` modular reduction + binary exponentiation.
  - `10 <= ny <= 19`: `u128` modular reduction + binary exponentiation.
  - `20 <= ny <= 200`: cold stack-buffered `[201]u8` decimal long division.

### Compiled `Leaf` Rules (`leaf.odin`)

`Leaf` (384 B; `Bound` 96 B) packs hot fields (`kinds`, `plain`, `formats`, `pattern`, `min_length`, `max_length`, `enum_keys`, `constant`, `fast`) into cache line 0 (`offset_of(Leaf, fast) < 64`):

- **`fast` invariant:** `multiple_of == nil && !has_enum && (!minimum.set || minimum.whole) && (!maximum.set || maximum.whole)`, enabling `i64` bound checks with zero decimal parsing.
- **Compilation & evaluation:** `merged` validates/tightens bounds; `kept_leaf` clones bound/`multipleOf` text into the plan arena (no `leaf_destroy`) and deduplicates ECMA regexes via `Programs`. `judge_string` counts Unicode scalars (`kernel.count_chars`), runs `regex.search`, and reports `.No_Memory` vs `.Bad_Format` via `format_valid_ex`. `enum_find` binary-searches length-first sorted canonical keys (`'s'`, `'n'`/`"n-"`, `"t"`, `"f"`, `"z"`) zero-alloc for strings (96 B stack buffer for numbers `<= 64` B).

### String Formats, IDNA, and URIs (`format*.odin`, `uri.odin`)

All 19 `String_Format` validators (`FORMAT_PATTERNS` in `@(rodata)` for the 7 regex-expressible ones):

- **Temporal, UUID, Pointers, IP, Regex (`format.odin`):** Zero-alloc except `.Regex` (stack `Msg_Alloc` separates cloned errors from static OOM literals). Delegates date/time to `spell.is_{date_time,full_date,full_time}`; single-pass `ipv4_valid` (`7..=15` B, no leading zeros) and `ipv6_valid` (`2..=45` B, embedded IPv4, no zone IDs).
- **Mailboxes & Hostnames (`format_name.odin`):** RFC 5321/6531 `mailbox_valid` (254 total, 64 local, ASCII `0x20..=0x7E` quoted pairs, C1 rejection); `domain_valid` (`MAX_LABEL = 63`, `MAX_NAME = 253`, reruns Bidi if any RTL rune); `xn--` A-labels verified via RFC 3492 `punycode_decode` -> `punycode_encode` round-trip (`LIMIT = 1 << 30` for wasm32) even when `idn == false`; R-LDH `??--` rejection only when `idn == true`.
- **IDNA2008 / UTS 46 (`format_idna.odin`, `tables/idna*.bin`):** Little-endian sorted run tables (`idna.bin` `[]u32`, `idna_map.bin` `[]u64`, `idna_pool.bin` `[]u32`, `MAX_MAPPED = 6`), branchless `run_at` with `< 0x80` ASCII fast paths, RFC 5892 contextual rules (`regex.in_property`), shared RFC 5893 `Bidi_State`, and label-wide `has_cjk_script` (`>= U+2E80`) for `U+30FB`.
- **URIs/IRIs/Templates (`uri.odin`):** Single 256-byte `URI_BYTE` bitmask drives RFC 3986/3987 (`IPvFuture`, `ucschar`/`iprivate`) and RFC 6570 (`op-reserve` refused); `uri_split` preserves empty `#` vs absent fragments.

---

## 2. `lib/schema/check`: Compiled Plans & Streaming Validation

- **Thread-shareable `Plan`:** Immutable records (`hook.EXPECTED_STRIDE` = 48 B) so `.Expects` walks match schema-order keys directly against the plan and call the hook only on mismatch or leaf; regexes compile lazily under the plan's mutex. Cold object blocks (hash table, bloom mask, required bits) and applicator links sit in side tables.
- **Three-stage compile:** (1) Conjoins `allOf`/`$ref` chains where mergeable (refused conjuncts stay separate arms); (2) lowers scalars to `rules.Leaf`, objects to blocks, arrays to `items`/`prefixItems`; (3) marks stream-uncheckable keywords (`uniqueItems`, container `const`/`enum`, `contains`, `unevaluated*`, `dependentSchemas`, type-disjoint combinators) as held applicators. Linear in anchors/refs/arms/members (keyword locations spell `$ref` chains); OOM returns `.No_Memory` cleanly.
- **Streaming & factoring:** Scalars judge inline; unneeded containers `.Skip` (still validating bytes). `anyOf`/`oneOf` over containers factor into one bit-circuit read once. `unevaluated*` uses static evaluation analysis (`evaluated.odin`) to avoid holding subtrees. Only unanswerable held applicators build a local `Builder` subtree. Re-reads happen only when needed: unfactored replay for `Options.arm_errors`, `.Walks_Alone` held rewalk, or `.First`/`.Last`/`.Group` duplicate-key fallback (`check_document`). `.Refuse` uses `Refusing_Checker`.
- **Error semantics:** Without a `Sink`, stops at first failure (under `.Last`, checks open containers for a later overriding repeat before confirming). With a `Sink`, collects all failures ordered by location (first in `Result.err`). OOM, budget, and walk errors terminate immediately regardless of sink.

---

## 3. `lib/schema/ddl`: SQL Tables as Schemas

- **Lexer & parser:** Offset-based tokens (inputs `> 4 GiB` refused). Skips non-DDL statements by scanning quotes/comments/parens to `;`. Parses `pg_dump`, `mysqldump`, and SQLite dumps (dialect quotes, dollar/escape strings, casts, `ANY (ARRAY[...])`, enums, `ALTER TABLE`, psql meta-commands, `COPY ... FROM stdin`; backticks enable MySQL backslash string escapes). Case-insensitive lookup (linear scan -> map); fills `Parsed` in place.
- **Compiler:** Rows compile to objects (or arrays under `as_array`). `NOT NULL` without default (unless `!default_optional`) is required; serial/identity/generated columns count as defaulted. Maps integer widths to bounds, `varchar(n)`/`char(n)` to `maxLength`, zoned vs zoneless temporals to formats/patterns. Single-column `CHECK`s fold into column nodes; multi-column `CHECK`s compile under SQL three-valued logic (pass when true or unknown); unmodellable checks increment `Table_Meta.uncompiled_checks` (or refuse under `strict_checks`). Preserves PK/unique/FK in `Table_Meta`.

---

## 4. `lib/schema/schema`: JSON Schema Documents & Analysis

- **Reader:** Explicit-stack walk over any `tape.Document` (refusing partial docs). Supports Drafts 4, 6, 7, 2019-09, and 2020-12 (`$schema`/`Options.draft`, custom `$vocabulary`). Resolves `$ref`/`$dynamicRef`/`$recursiveRef` per RFC 3986 across embedded resources, vendored JSON meta-schemas (`meta/`), and `Options.loader` via `Options.reader`. `Compiled` retains schema docs (and `compile_text` copy) because descriptions borrow values.
- **Writer, reports, inference & sampling:** Emits Draft 2020-12 schemas, Basic Output reports (computing `absoluteKeywordLocation` lazily only past `$ref`), samples (seed-deterministic, self-checked), and witnesses onto `write.Token_Tape`. `infer` summarizes instances iteratively under the format's duplicate policy (refusing partial containers or factless attribute formats).
- **Comparison (`compare*.odin`):** Budgeted coinductive inclusion proof in both directions (folding member rules on retry), searching for a verified counterexample witness when unproven. Each direction resets one arena; OOM fails the comparison (never falsely proving inclusion). Change list marks widening/narrowing/both/unknown (`oneOf` arm changes are unknown).

---

## 5. `lib/schema/model`: Odin Types as Schemas

- **Plan:** Reads format tag then `stury` tag (same backslash/flag grammar as `typed`), `model` tag, `Registry` rules, and carriers (`time.Time`, `uuid.Identifier`, `Email`, `Base64`, `Hex`, `Decimal`, `Number_Text`, `Custom`) into `rules.Leaf`s. Handles self-recursive pointers/one-armed unions; rejects mutually recursive customs and unrepresentable member offsets/counts at compile time.
- **Dual loads (exact parity):** Document load (`load.odin`, `load_loop.odin`) uses depth-bounded explicit stacks, probing union arms under budget. Streaming load (`stream.odin`, `stream_cold.odin`) is an `.Expects` hook (`hook.expected_hit`, register list cursor), picking plain or refusing hook from duplicate policy (under `.Last`, errors defer while a later repeat can overwrite). Reads facts format-agnostically (tabular cells, attributes, date kinds, Unix epoch numbers).
- **Validate, dump, describe, migrate, codegen:** `validate` judges scalars in place with depth-bounded scratch. `dump` / `dump_direct.odin` (`dump_direct_raw`, register-cached `(buf, p, limit)`, 32-frame inline stack, zero-alloc fast path when omit/redact/capture/check are inactive) serialize values directly or via `tape.Document`, skipping omitted/default members. Value ops (`copy`/`equal`/`free`) require trees (no pointer cycles). Problem reports redact secrets via shared pattern matching and escape `*` as `~2` in validator pointers. Versioned models enforce single version under `.Group`/`.Refuse`, validate source/target schemas, and step migrations linearly. `write_odin` generates Odin types + `register` (encoding non-tag rules as token-literal fragments for `register_fragment`).

---

## Key Files and Testing

- **`lib/schema/rules/`:** `description.odin`, `value.odin`, `decimal.odin`, `leaf.odin`, `format.odin`, `format_name.odin`, `format_idna.odin`, `uri.odin`, `tables/idna*.bin`.
- **`lib/schema/check/`:** `plan.odin`, `plan_emit.odin`, `conjoin.odin`, `evaluated.odin`, `arms.odin`, `factor*.odin`, `checker*.odin`, `error.odin`.
- **`lib/schema/ddl/`:** `lex.odin`, `parse*.odin`, `compile*.odin`, `error.odin`.
- **`lib/schema/schema/`:** `read.odin`, `refs.odin`, `uri.odin`, `drafts.odin`, `document.odin`, `member_names.odin`, `compile.odin`, `convert.odin`, `write.odin`, `tokens.odin`, `report.odin`, `infer.odin`, `sample.odin`, `compare*.odin`, `error.odin`, `meta/`.
- **`lib/schema/model/`:** `model.odin`, `tags.odin`, `carriers.odin`, `plan.odin`, `load*.odin`, `stream*.odin`, `validate.odin`, `dump*.odin`, `values.odin`, `defaults.odin`, `describe.odin`, `applicators.odin`, `validators*.odin`, `problem.odin`, `redact.odin`, `merge.odin`, `migrate.odin`, `variants.odin`, `before.odin`, `odin*.odin`.
- **Tests:** `lib/schema/{rules,check,ddl,schema,model}/test/` run format-free over `test/mock` with OOM sweeps, 1 MiB stack deep tests, and load-parity suites.
