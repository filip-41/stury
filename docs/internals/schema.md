# Schema Internals (`lib/schema/*`)

The schema stack is split into seven format-neutral packages layered over `lib/schema/rules`:

1. **`lib/schema/rules`:** Compiled schema IR (`Description`, including optional `Node.attributes` and `Xml_Schema_Ext`), format-neutral `Value` hashing and equality, arbitrary-precision `Decimal`, compiled `Leaf` rules, and all 19 JSON Schema string format, IDNA, and URI validators.
2. **`lib/schema/check`:** Compiles `Description` into an immutable, thread-shareable `Plan` and validates streams or documents in one pass, including typed XML attributes, Glushkov NFA and linear-sequence XML child-element ordering, schema-guided XML scalars, and prefixed `targetNamespace` matching when active (with no extra work on JSON plans).
3. **`lib/schema/ddl`:** Parses SQL `CREATE TABLE` dumps (PostgreSQL, MySQL, SQLite) into `rules.Description` plus `Table_Meta`.
4. **`lib/schema/xsd`:** Compiles a W3C XML Schema 1.0/1.1 subset (`.xsd` `tape.Document`, failing closed on unsupported constructs) and XML DTD (`.dtd` or internal `<!DOCTYPE [...]>` subset) into `rules.Description` plus `Schema_Meta`, with no format imports and freestanding `wasm32` support.
5. **`lib/schema/schema`:** Reads JSON Schema Drafts 4, 6, 7, 2019-09, and 2020-12 from any `tape.Document`, writes Draft 2020-12, produces reports and samples, infers schemas, and compares descriptions (including XML attributes and child-element order) for inclusion.
6. **`lib/schema/model`:** Compiles Odin types, struct tags, and `Registry` rules into plans that load (document or stream), validate, dump (direct or document), patch, migrate, and describe models.
7. **`lib/schema/gen`:** Generates Odin struct definitions and `register` helpers from `rules.Description` (`odin.odin`, `odin_composite.odin`, `odin_emit.odin`, `odin_enum.odin`, `odin_register.odin`, `odin_settle.odin`).

None of these packages import format codecs (format details arrive via `tape.Format` and walks), none hold mutable global state (tables live in `@(rodata)`), all take explicit caller allocators, and all walk schemas and documents with explicit stacks.

## 1. `lib/schema/rules`: IR, Values, Decimals, Leaves, and Formats

### Schema IR and Branch Expansion (`description.odin`, `description_graph.odin`, `clone.odin`)

`Description` stores flat pools (`nodes`, `arrays`, `objects`, `texts`, `anchors`, `names`, `bases`) indexed by 32-bit `Node_Index` (`NONE = -1`). Container records sit out-of-line so scalars stay compact:

| Struct | Size (64-bit) | Contents |
|---|---|---|
| `Rules` | 160 B | Numeric bounds and `multipleOf`, `pattern`/`format`, length/item/member limits, read/write/format flags, `Markup_Node` |
| `Node` | 464 B | `Rules`, `anyOf`/`allOf`/`oneOf`, `enum`/`examples`/`const`/`default`, `cond`, refs, `array`/`object`/`attributes` indices, `kinds`, `Ref_Spellings` |
| `Array` | 64 B | `prefix`, `minContains`/`maxContains`, `contains`, `items`, `tuple`, `evaluates_contains` |
| `Member` | 184 B | `name`, `Rules`, `node`, `required`, `only_required` |

`Ref_Spellings` distinguishes `.Ref_Dynamic`, `.Ref_Recursive`, `.Dynamic_Recursive`, and `.Dynamic_Static` (statically resolved second ref in `Node.dynamic_ref`). `ref_only` and `ref_end` guard cycles (`hops == len(d.nodes)` -> `NONE`). Iterative `branches` (`description_graph.odin`) expands static refs, `allOf`, `anyOf` (plus `oneOf`, `if`/`then`/`else`, and `dynamic_targets` when `choices == true`), checking `len(forks) > rem / len(ways)` to cap `limit` without overflow or leaks on OOM. `description_destroy` frees pools, `texts`, and top-level slices, but not nested `[]Value`/`[]Member_Value` inside `enum`/`const`/`default`/`examples` (callers borrow `Node_Ref` or back with an arena).

### Format-Neutral `Value`, Hashing, and Equality (`value.odin`, `value_clone.odin`, `value_equal.odin`, `value_hash.odin`)

`Value` unifies Odin scalars and slices with `Node_Ref{doc, node}`, collapsing `.String`, `.Plain`, and `.Bytes` into `.String` (the 7 JSON Schema types).

- **Decoding and interior-subslice safety:** `number_text_ex` slices raw `NUMBER_KIND == 0` decimals zero-copy; `decode_decimal_node` sets `tk.role = .Key` for uniform `Format.decode`. `aliases_buf` detects right-aligned interior subslices inside scratch buffers so normalization never overwrites its own input, and `collect_object` clones stack-aliased keys before reusing its 128 B buffer.
- **Duplicates and `.Group`:** `collect_object` honors `.Group` and `.First` (otherwise `.Last`), resolves `Tabular_Ext` via `tape.cell_key`, and coalesces `.Group` repeats into virtual `[]Value` slices.
- **Iterative `value_hash` and `value_equal`:** Scalars run zero-alloc with 128 B stack buffers (`NaN != NaN`, `+Inf == +Inf`). Containers use explicit stacks: `value_hash` (56 B `Frame`, order-independent additive object `hash_mix`) and `value_equal` (linear `<= 8` keys, scratch map `> 8`). `hash_decimal` keeps `value_equal => value_hash` across arbitrary exponents (`|E| < 10^36` as `i128`, wider normalized via `hash_decimal_wide`).

### Arbitrary-Precision `Decimal` (`decimal.odin`)

`Decimal` (80 B) is a zero-alloc view of `(-1)^neg * 0.<head><tail> * 10^(point ± wide)` with stripped leading and trailing zeros (canonical zero: `head == tail == wide == ""`, `neg == false`).

Exponents up to `EXPONENT_DIGITS = 30` stay in `point: i128`; wider exponents spill to `wide` with `LOW_DIGITS = 36` (`LOW_SCALE = 1e36`). `PLAIN_ZEROS = 20` caps non-exponential output. `normalize_decimal_text` normalizes `+`, `.5`, `5.`, and digit-bounded `_`, separating `.Out_Of_Memory` from `.Invalid`.

`decimal_multiple_of` runs exactly when `y.wide == ""` and `ny <= LONG_DIVISOR_DIGITS` (200), capping trailing 10-shift at `MULTIPLE_SHIFT = 700` (for `Y < 10^200`, `v_2(Y) <= 664 < 700` and `v_5(Y) <= 286 < 700`):

- `ny <= 9`: `u64` modular reduction plus binary exponentiation.
- `10 <= ny <= 19`: `u128` modular reduction plus binary exponentiation.
- `20 <= ny <= 200`: cold stack-buffered `[201]u8` decimal long division.

### Compiled `Leaf` Rules (`leaf.odin`, `leaf_enum.odin`)

`Leaf` (384 B; `Bound` 96 B) keeps hot fields (`kinds`, `plain`, `formats`, `pattern`, `min_length`, `max_length`, `enum_keys`, `constant`, `fast`) in cache line 0 (`offset_of(Leaf, fast) < 64`). When `multiple_of == nil && !has_enum && (!minimum.set || minimum.whole) && (!maximum.set || maximum.whole)`, `fast` is set and numeric bounds run as plain `i64` checks without decimal parsing.

`merged` validates and tightens bounds; `kept_leaf` clones bound and `multipleOf` text into the plan arena and deduplicates ECMA regexes via `Programs`. `judge_string` counts Unicode scalars (`kernel.count_chars`), runs `regex.search`, and reports `.No_Memory` vs. `.Bad_Format` via `format_valid_ex`. `enum_find` (`leaf_enum.odin`) binary-searches length-first sorted canonical keys (`'s'`, `'n'`/`"n-"`, `"t"`, `"f"`, `"z"`) without allocating for strings (96 B stack buffer for numbers `<= 64` B).

### String Formats, IDNA, and URIs (`format.odin`, `format_name.odin`, `format_idna.odin`, `uri.odin`)

All 19 `String_Format` validators are included (`FORMAT_PATTERNS` in `@(rodata)` holds the 7 regex-expressible formats):

- **Temporal, UUID, pointers, IP, regex (`format.odin`):** Zero-alloc except `.Regex` (stack `Msg_Alloc` separates cloned errors from static OOM literals). Delegates date/time to `spell.is_{date_time,full_date,full_time}`, with single-pass `ipv4_valid` (`7..=15` B, no leading zeros) and `ipv6_valid` (`2..=45` B, embedded IPv4, no zone IDs).
- **Mailboxes and hostnames (`format_name.odin`):** RFC 5321/6531 `mailbox_valid` (254 total, 64 local, ASCII `0x20..=0x7E` quoted pairs, C1 rejection) and `domain_valid` (`MAX_LABEL = 63`, `MAX_NAME = 253`, reruns Bidi on any RTL rune). `xn--` A-labels are verified via RFC 3492 `punycode_decode` -> `punycode_encode` round-trip (`LIMIT = 1 << 30` for wasm32) even when `idn == false`; R-LDH `??--` rejection applies only when `idn == true`.
- **IDNA2008 / UTS 46 (`format_idna.odin`):** Backed by little-endian sorted run tables (`lib/schema/rules/tables/idna.bin` `[]u32`, `idna_map.bin` `[]u64`, `idna_pool.bin` `[]u32`, `MAX_MAPPED = 6`), branchless `run_at` with `< 0x80` ASCII fast paths, RFC 5892 contextual rules (`regex.in_property`), shared RFC 5893 `Bidi_State`, and label-wide `has_cjk_script` (`>= U+2E80`) for `U+30FB`.
- **URIs, IRIs, and templates (`uri.odin`):** One 256-byte `URI_BYTE` bitmask drives RFC 3986/3987 (`IPvFuture`, `ucschar`/`iprivate`) and RFC 6570 (`op-reserve` refused); `uri_split` distinguishes empty `#` from absent fragments.

## 2. `lib/schema/check`: Compiled Plans and Streaming Validation

- **Thread-shareable `Plan` (`plan.odin`, `plan_emit.odin`, `plan_resolve.odin`):** Immutable records (`hook.EXPECTED_STRIDE` = 48 B) let `.Expects` walks match schema-order keys directly against the plan and call the hook only on mismatch or leaf. Regexes compile lazily under the plan's mutex. Cold object blocks (hash table, bloom mask, required bits) and applicator links live in side tables.
- **Three-stage compile (`conjoin.odin`, `plan_emit.odin`, `arms_compile.odin`):** First, conjoin mergeable `allOf`/`$ref` chains (keeping refused conjuncts as separate arms). Second, lower scalars to `rules.Leaf`, objects to blocks, and arrays to `items`/`prefixItems`. Third, mark stream-uncheckable keywords (`uniqueItems`, container `const`/`enum`, `contains`, `unevaluated*`, `dependentSchemas`, type-disjoint combinators) as held applicators. Compilation is linear in anchors, refs, arms, and members, and OOM returns `.No_Memory`.
- **Streaming and factoring (`checker*.odin`, `factor*.odin`, `evaluated.odin`):** Scalars judge inline; unneeded containers `.Skip` while still validating bytes. `anyOf` and `oneOf` over containers factor into one bit-circuit read once (`factor_circuit.odin`). `unevaluated*` uses static evaluation analysis (`evaluated.odin`) to avoid holding subtrees. Only unanswerable held applicators build a local `Builder` subtree (`arms_capture.odin`). Re-reads happen only when needed: unfactored replay for `Options.arm_errors`, `.Walks_Alone` held rewalk, or `.First`/`.Last`/`.Group` duplicate-key fallback (`checker_doc.odin`). `.Refuse` uses `Refusing_Checker`. XML attribute, content-model, and namespace checks live in `checker_xml.odin` and `checker_xml_model.odin`.
- **Error reporting (`checker_errors.odin`, `error.odin`):** Without a `Sink`, validation stops at the first failure (under `.Last`, open containers are checked for a later overriding repeat before confirming). With a `Sink`, all failures are collected in location order with the first in `Result.err`. OOM, budget, and walk errors terminate immediately regardless of sink.

## 3. `lib/schema/ddl` and `lib/schema/xsd`

- **SQL DDL (`lib/schema/ddl/`):** Offset-based lexer (`lex.odin`, `lex_skip.odin`, refusing inputs `> 4 GiB`) skips non-DDL statements by scanning quotes, comments, and parens to `;`. The parser (`parse.odin`, `parse_table.odin`, `parse_type.odin`, `parse_expr.odin`) reads `pg_dump`, `mysqldump`, and SQLite dumps (dialect quotes, dollar/escape strings, casts, `ANY (ARRAY[...])`, enums, `ALTER TABLE`, psql meta-commands, `COPY ... FROM stdin`; backticks enable MySQL backslash escapes). The compiler (`compile.odin`, `compile_types.odin`, `compile_expr.odin`, `compile_fold.odin`) compiles rows to objects (or arrays under `as_array`), treats `NOT NULL` without a default (including serial/identity/generated columns) as required, maps integer widths and `varchar(n)`/`char(n)` to numeric/length bounds, compiles multi-column `CHECK`s under SQL three-valued logic, counts unmodellable checks in `Table_Meta.uncompiled_checks` (or refuses under `strict_checks`), and records PK, unique, and FK constraints in `Table_Meta`.
- **W3C XSD and DTD (`lib/schema/xsd/`):** Compiles `.xsd` documents (`xsd_parse.odin`, `xsd_parse_decls.odin`, `xsd_compile.odin`, `xsd_complex.odin`, `xsd_facets.odin`, `xsd_regex.odin`, `builtins.odin`, `content.odin`, `content_choice.odin`, `content_model.odin`) and XML DTDs (`dtd_lexer.odin`, `dtd_parse.odin`, `dtd_compile.odin`) into `rules.Description` plus `Schema_Meta` via `builder.odin`.

## 4. `lib/schema/schema`: JSON Schema Documents and Analysis

- **Reader and refs (`read.odin`, `read_keywords.odin`, `refs.odin`, `uri.odin`, `drafts.odin`, `document.odin`, `compile.odin`):** Explicit-stack walk over any `tape.Document` (refusing partial docs). Supports Drafts 4, 6, 7, 2019-09, and 2020-12 (`$schema`/`Options.draft`, custom `$vocabulary`). Resolves `$ref`, `$dynamicRef`, and `$recursiveRef` per RFC 3986 across embedded resources, vendored JSON meta-schemas (`meta/`), and `Options.loader` via `Options.reader`. `Compiled` keeps schema docs (and `compile_text` copy) alive because descriptions borrow values.
- **Writer, reports, inference, and sampling (`write.odin`, `write_defs.odin`, `tokens.odin`, `report.odin`, `infer.odin`, `infer_emit.odin`, `sample.odin`, `sample_values.odin`):** Emits Draft 2020-12 schemas, Basic Output reports (computing `absoluteKeywordLocation` lazily only past `$ref`), seed-deterministic self-checked samples, and counterexample witnesses onto `write.Token_Tape`. `infer` summarizes instances iteratively under the format's duplicate policy (refusing partial containers or factless attribute formats).
- **Inclusion comparison (`compare.odin`, `compare_object.odin`, `compare_prove.odin`, `compare_witness.odin`, `compare_changes.odin`):** Budgeted coinductive inclusion proof in both directions (folding member rules on retry), searching for a verified counterexample witness when unproven. Each direction resets one arena; OOM fails the comparison rather than falsely proving inclusion. The change list classifies diffs as widening, narrowing, both, or unknown (`oneOf` arm changes are unknown).

## 5. `lib/schema/model` and `lib/schema/gen`

- **Plan (`model.odin`, `tags.odin`, `carriers.odin`, `plan.odin`, `plan_finalize.odin`, `applicators.odin`, `validators.odin`, `validators_schema.odin`, `validators_schema_import.odin`):** Reads format tags then `stury` tags (same backslash/flag syntax as `typed`), `model` tags, `Registry` rules, and carriers (`time.Time`, `uuid.Identifier`, `Email`, `Base64`, `Hex`, `Decimal`, `Number_Text`, `Custom`) into `rules.Leaf`s. Handles self-recursive pointers and one-armed unions; rejects mutually recursive customs and unrepresentable member offsets or counts at compile time.
- **Dual loads with exact parity:** Document load (`load.odin`, `load_loop.odin`, `load_scalars.odin`, `load_union.odin`, `partial.odin`) uses depth-bounded explicit stacks and probes union arms under budget. Streaming load (`stream.odin`, `stream_cold.odin`, `partial_stream.odin`, `partial_stream_ops.odin`) is an `.Expects` hook (`hook.expected_hit`, register list cursor) that picks a plain or refusing hook from the duplicate policy (under `.Last`, errors defer while a later repeat can overwrite). Both read facts format-agnostically (tabular cells, attributes, date kinds, Unix epoch numbers).
- **Validate, dump, describe, migrate, and codegen:** `validate.odin` judges scalars in place with depth-bounded scratch. `dump.odin` and `dump_direct*.odin` (`dump_direct_raw`, register-cached `(buf, p, limit)`, 32-frame inline stack, zero-alloc fast path when omit/redact/capture/check are off) serialize values directly or via `tape.Document`, skipping omitted and default members. Value ops (`values.odin`: `copy`, `equal`, `free`) require trees with no pointer cycles. `problem.odin` and `redact.odin` redact secrets via shared pattern matching and escape `*` as `~2` in validator pointers. Versioned models (`migrate.odin`, `merge.odin`, `variants.odin`, `defaults.odin`, `describe.odin`) enforce a single version under `.Group`/`.Refuse`, check source and target schemas, and step migrations linearly. `lib/schema/gen` (`write_odin`) generates Odin types plus `register` calls, encoding non-tag rules as token-literal fragments for `register_fragment`.

## Key Files and Testing

- **`lib/schema/rules/`:** `description.odin`, `description_graph.odin`, `clone.odin`, `value.odin`, `value_clone.odin`, `value_equal.odin`, `value_hash.odin`, `decimal.odin`, `leaf.odin`, `leaf_enum.odin`, `format.odin`, `format_name.odin`, `format_idna.odin`, `uri.odin`, plus `lib/schema/rules/tables/idna.bin`, `lib/schema/rules/tables/idna_map.bin`, `lib/schema/rules/tables/idna_pool.bin`.
- **`lib/schema/check/`:** `plan.odin`, `plan_emit.odin`, `plan_resolve.odin`, `conjoin.odin`, `evaluated.odin`, `arms.odin`, `arms_capture.odin`, `arms_compile.odin`, `factor.odin`, `factor_array.odin`, `factor_circuit.odin`, `factor_compile.odin`, `factor_errors.odin`, `factor_gather.odin`, `factor_member.odin`, `factor_nested.odin`, `factor_types.odin`, `checker.odin`, `checker_doc.odin`, `checker_doc_group.odin`, `checker_errors.odin`, `checker_hook.odin`, `checker_hook_end.odin`, `checker_hook_value.odin`, `checker_scalar.odin`, `checker_stream.odin`, `checker_value.odin`, `checker_value_held.odin`, `checker_xml.odin`, `checker_xml_model.odin`, `error.odin`.
- **`lib/schema/ddl/`:** `ast.odin`, `lex.odin`, `lex_skip.odin`, `parse.odin`, `parse_table.odin`, `parse_type.odin`, `parse_expr.odin`, `compile.odin`, `compile_types.odin`, `compile_expr.odin`, `compile_fold.odin`, `error.odin`.
- **`lib/schema/xsd/`:** `builder.odin`, `builtins.odin`, `content.odin`, `content_choice.odin`, `content_model.odin`, `dtd_lexer.odin`, `dtd_parse.odin`, `dtd_compile.odin`, `xsd_ast.odin`, `xsd_parse.odin`, `xsd_parse_decls.odin`, `xsd_compile.odin`, `xsd_complex.odin`, `xsd_facets.odin`, `xsd_regex.odin`, `options.odin`, `error.odin`.
- **`lib/schema/schema/`:** `read.odin`, `read_keywords.odin`, `refs.odin`, `uri.odin`, `drafts.odin`, `document.odin`, `compile.odin`, `write.odin`, `write_defs.odin`, `tokens.odin`, `report.odin`, `infer.odin`, `infer_emit.odin`, `sample.odin`, `sample_values.odin`, `compare.odin`, `compare_object.odin`, `compare_prove.odin`, `compare_witness.odin`, `compare_changes.odin`, `error.odin`, `meta/`.
- **`lib/schema/model/`:** `model.odin`, `tags.odin`, `carriers.odin`, `plan.odin`, `plan_finalize.odin`, `load.odin`, `load_loop.odin`, `load_scalars.odin`, `load_union.odin`, `stream.odin`, `stream_cold.odin`, `partial.odin`, `partial_stream.odin`, `partial_stream_ops.odin`, `validate.odin`, `dump.odin`, `dump_direct.odin`, `dump_direct_cold.odin`, `dump_direct_loop.odin`, `dump_direct_scalars.odin`, `format_helpers.odin`, `values.odin`, `defaults.odin`, `describe.odin`, `applicators.odin`, `validators.odin`, `validators_schema.odin`, `validators_schema_import.odin`, `problem.odin`, `redact.odin`, `merge.odin`, `migrate.odin`, `variants.odin`.
- **`lib/schema/gen/`:** `odin.odin`, `odin_composite.odin`, `odin_emit.odin`, `odin_enum.odin`, `odin_register.odin`, `odin_settle.odin`.
- **Tests:** `lib/schema/{rules,check,ddl,xsd,schema,model,gen}/test/` run format-free with OOM sweeps, 1 MiB stack deep tests, and load-parity suites.
