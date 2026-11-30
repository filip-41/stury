# Schema Internals (`lib/schema/*`)

`lib/schema/rules` is the foundation package of the schema stack. It defines the compiled schema IR, format-neutral values with canonical hashing and equality, arbitrary-precision decimal arithmetic, compiled scalar/container leaf rules, and all JSON Schema string format, IDNA, and URI validators. Higher schema packages (`check`, `ddl`, `schema`, `model`) layer on top of `lib/schema/rules` without duplicating scalar or format logic.

Three architectural boundaries govern `lib/schema/rules`:

- **Zero format imports.** Within `stury:`, the package imports only `lib/base/kernel`, `lib/base/regex`, `lib/base/spell`, and `lib/core/tape`. Format-specific decoding, numeric parsing, and duplicate-key policies arrive exclusively through `tape.Document.format`.
- **Zero global mutable state.** Lookup tables (`FORMAT_PATTERNS`, `ATEXT`, `URI_BYTE`, and the little-endian Unicode 12.0 IDNA binary tables loaded via `#load`) reside in `@(rodata)`. Every dynamic allocation uses a caller-supplied `allocator` or `scratch` parameter.
- **Iterative traversals.** Branch expansion (`branches`), deep value hashing (`value_hash`), and deep value equality (`value_equal`) drive explicit heap work stacks rather than native recursion, so arbitrarily deep schemas and documents cannot overflow the call stack.

---

## 1. `lib/schema/rules`: IR, Values, Decimals, Leaves, and Formats

### Schema IR and Branch Expansion (`description.odin`)

`Description` stores a compiled schema as flat dynamic pools (`nodes`, `arrays`, `objects`, `texts`, `anchors`, `names`, `bases`) addressed by 32-bit `Node_Index` (`NONE = -1`). Container sub-records (`Array`, `Object`) live out of line so scalar nodes avoid their footprint:

| Struct | Size (64-bit) | Key Contents |
|---|---|---|
| `Rules` | 160 B | Numeric bounds/multiple/pattern/format strings, `min_*`/`max_*` limits, format/read/write flags, `Markup_Node` |
| `Node` | 456 B | `Rules`, `any_of`/`all_of`/`one_of`, `enum_of`/`examples`/`const_of`/`default_of`, `cond`, refs, `array`/`object` indices, `kinds`, `Ref_Spellings` |
| `Array` | 64 B | `prefix`, `min_contains`/`max_contains`, `contains`, `items`, `tuple`, `evaluates_contains` |
| `Member` | 184 B | `name`, `Rules`, `node`, `required`, `only_required` |

- **Reference spellings (`Ref_Spellings`):** `Ref_Spelling` tracks `.Ref_Dynamic`, `.Ref_Recursive`, `.Dynamic_Recursive`, and `.Dynamic_Static` (`ref_keyword`, `dynamic_keyword`). `.Dynamic_Static` marks a statically resolved second reference carried in `Node.dynamic_ref` alongside `Node.ref` rather than a dynamically scoped anchor lookup. `ref_only` and `ref_end` chase pure-reference chains while guarding against cycles (`hops == len(d.nodes)` returns `NONE`); `node_children` enumerates in-place or full child links; `kinds_of` intersects `Kinds` while treating `.Number` as admitting `.Integer`.
- **Iterative `branches` expansion:** Expands a seed node set into conjunctive branches over static refs, `.Dynamic_Static`, `allOf`, and `anyOf` (plus `oneOf`, `if`/`then`/`else`, and `dynamic_targets` anchor fan-out when `choices == true`) using a work stack (`work`) and double-buffered fork arrays (`forks`, `next_forks`). Before multiplying forks by `ways`, it checks `rem := limit - len(work) - len(done)` and `len(forks) > rem / len(ways)` to enforce `limit` without integer overflow, returning `(nil, false)` with zero leaks on limit overflow or OOM.
- **Ownership contract:** `Description.texts` owns interned strings and `Description.allocator` owns top-level slices. `description_destroy` frees pools, `texts`, and top-level node/array/object slices, but does not recursively free nested `[]Value`/`[]Member_Value` inside `enum_of`, `const_of`, `default_of`, or `examples` — callers store borrowed `Node_Ref`/scalars or back them with an arena.

### Format-Neutral `Value`, Hashing, and Equality (`value.odin`)

`Value` unifies programmatic Odin values (`Null`, `bool`, `i64`, `u64`, `f64`, `Number_Text`, `string`, `[]Value`, `[]Member_Value`) with borrowed `Node_Ref{doc, node}` tape references. `value_kind` collapses `.String`, `.Plain`, and `.Bytes` into `.String` to match JSON Schema's 7-type model.

- **Number and text decoding:** `number_text_ex` takes a zero-copy fast path for `Node_Ref` tokens with `t.spelling & tape.NUMBER_KIND == 0` when `valid_decimal_text` holds. Non-plain numbers inspect `tape.node_number` (`.Int`/`.Uint` format directly; finite `.Float` tries exact text decode before falling back to `format_f64_num`; `.Wide` decodes directly). `decode_decimal_node` sets `tk.role = .Key` so `tape.node_text` dispatches uniformly to `Format.decode`, falling back to `normalize_decimal_text_ex`.
- **Interior-subslice safety (`aliases_buf`):** Formats that write right-aligned text into a scratch buffer can return an interior subslice `p in [buf, buf + len(buf))`. `aliases_buf` detects any overlap so `decode_decimal_node` passes `nil` instead of overwriting its own input during normalization, `read_token_text_alloc` frees unused allocations when a decoder returns a direct `doc.src` slice, `own_decoded_bytes` shifts and shrinks heap returns cleanly, and `collect_object` clones stack-aliased keys before reusing its 128-byte buffer.
- **Duplicate policy and `.Group` virtual arrays:** In `collect_object`, `dups = .Default` honors each `Node_Ref` document's `format.dups` when `.Group` or `.First` (otherwise `.Last`), resolving `Tabular_Ext` synthetic keys via `tape.cell_key`. Under `.Group`, repeated sibling keys coalesce into virtual `[]Value` slices (`Flat_Member.group`).
- **Iterative `value_hash` and `value_equal`:** Scalars hit zero-allocation fast paths (`hash_scalar`, `equal_scalar`) using 128-byte stack buffers, propagating OOM distinctly via `Read_Status` and `Number_Status` while treating non-finite floats as `NaN != NaN`, `+Inf == +Inf`, and unparseable raw spans by byte equality. Containers use explicit work stacks:
  - `value_hash` pushes packed 56-byte `Frame` entries (`#raw_union` over `val`/`elems`/`members`, `acc`, `key_h`, `idx`, `kind`, `owned`), mixing arrays sequentially and folding object `hash_mix(key_h, val_h)` additively (order-independent).
  - `value_equal` pushes `Pair` entries that transfer `.Group` backing slices out of `Flat_Member` into `Pair` (kept alive in `cur_ga`/`cur_gb` until children are queued) and matches object members linearly for `<= 8` keys or via a scratch map above 8.
- **Canonical wide-decimal hashing (`hash_decimal`):** Guarantees `value_equal(a, b) => value_hash(a) == value_hash(b)` across arbitrary exponents. Effective exponents `E = point ± wide` with `|E| < LOW_SCALE` (`10^36`) hash as `i128`; wider exponents normalize `(high, low + delta)` with carry/borrow in `hash_decimal_wide` and hash the canonical signed base-10 digit string.

### Arbitrary-Precision `Decimal` (`decimal.odin`)

`Decimal` is a packed 80-byte zero-allocation view over canonical decimal text representing `(-1)^neg * 0.<head><tail> * 10^(point ± wide)` with leading and trailing zeros stripped (canonical zero has `head == ""`, `tail == ""`, `neg == false`, `wide == ""`):

```odin
Decimal :: struct {
	point:            i128,   // exact point shift when `wide == ""`, else local shift
	head, tail, wide: string, // zero-copy slices into source text
	neg, wide_neg:    bool,
} // 80 B
```

- **Thresholds and normalization:** `EXPONENT_DIGITS = 30` keeps ordinary exponents inside `point: i128`; wider exponents spill into `wide`, where `LOW_DIGITS = 36` (`LOW_SCALE = 1e36`) keeps `|low_a - low_b - k ± LOW_SCALE| << max(i128)` during wide comparisons. `PLAIN_ZEROS = 20` bounds non-exponential output in `write_decimal`. `normalize_decimal_text` converts leading `+`, leading `.` (requiring a following digit), single trailing `.`, and `_` strictly between two ASCII digits into strict decimal text validated by `valid_decimal_text`, separating `.Out_Of_Memory` from `.Invalid`.
- **Comparison and integer extraction:** `decimal_compare` orders sign, zero, exponent (`point_order`), and significant digits (`digits_order`). `point_order` compares `x.point + k - y.point` inline when both `wide == ""` and calls cold `point_order_wide` (`sum_order`, `split_low`, `next_digits`) otherwise. `decimal_i64` extracts exact integers in `[min(i64), max(i64)]` (including `min(i64)`), and `integral` tests whether a `Decimal` has no fractional part.
- **Exact divisibility (`decimal_multiple_of`):** Checks `divisor_judged(y)` (`y.wide == ""` and `ny <= LONG_DIVISOR_DIGITS` = 200) and caps the trailing power-of-10 shift at `MULTIPLE_SHIFT = 700` (for any stripped `Y < 10^200`, `v_2(Y) <= 664 < 700` and `v_5(Y) <= 286 < 700`, so `Y | X * 10^S` iff `Y | X * 10^700` for all `S >= 700`):

| Divisor digits (`ny`) | Arithmetic Path |
|---|---|
| `ny <= 9` (`MULTIPLE_DIGITS_U64`) | `u64` modular reduction + binary exponentiation (`(10^9 - 1)^2 < max(u64)`) |
| `10 <= ny <= 19` (`MULTIPLE_DIGITS`) | `u128` modular reduction + binary exponentiation (`(10^19 - 1)^2 < max(u128)`) |
| `20 <= ny <= 200` (`LONG_DIVISOR_DIGITS`) | Cold stack-buffered decimal long division (`long_multiple_of`, `[201]u8` arrays) |

### Compiled `Leaf` Rules (`leaf.odin`)

`Leaf` (384 B; `Bound` 96 B) places hot scalar and string fields inside Cache Line 0 (`offset_of(Leaf, fast) < 64`, `enum_keys` ending within byte 64):

```odin
Bound :: struct {
	set, exclusive, whole: bool,
	int:                   i64,
	exact:                 Decimal,
} // 96 B

Leaf :: struct {
	kinds, plain:              Kinds,
	integer_spelled, has_enum: bool,
	formats:                   bit_set[String_Format; u32],
	pattern:                   ^regex.Regex,
	min_length, max_length:    u64,
	enum_keys:                 []string,       // ends <= byte 64
	constant, fast:            bool,           // Cache Line 0 ends here
	min_items, max_items:      u64,
	min_members, max_members:  u64,
	minimum, maximum:          Bound,
	multiple_of:               Maybe(Decimal),
} // 384 B
```

- **`fast` invariant:** `multiple_of == nil && !has_enum && (!minimum.set || minimum.whole) && (!maximum.set || maximum.whole)`, enabling `i64` bound checks with no decimal formatting or parsing.
- **Merging and compilation (`merged`, `leaf_of`, `kept_leaf`):** `merged` validates decimal bounds, rejects conflicting `multipleOf`/`pattern`/asserted `format`/`markup`, and tightens numeric and length/item/member limits. `kept_leaf` clones bound and positive judged `multipleOf` strings into the caller's plan arena (backing interior `Decimal` slices; there is no `leaf_destroy`) and compiles ECMA-262 regexes through a shared `Programs` map (`program_of`). `leaf_of` refuses container `const`/`enum` operands, intersects `const` against `enum` when both are present, frees partial allocations on OOM, and narrows `plain` to admitted scalar kinds.
- **Evaluation (`judge_number`, `judge_string`, `judge_count`, `enum_has`):**
  - `judge_number` checks `Bound.int` whenever `small` and `Bound.whole` hold, parsing `decimal_of(text)` only for non-`i64` bounds or `multiple_of`.
  - `judge_string` counts Unicode scalar values via `kernel.count_chars`, runs `regex.search` (mapping regex errors to `.Pattern_Undecided`), and checks asserted `formats` via `format_valid_ex` so allocator failure reports `.No_Memory` rather than `.Bad_Format`.
  - `enum_has` / `enum_find` binary-search `enum_keys` sorted length-first then lexicographically (`key_order`) over canonical wire keys (`'s' + text`, `'n'`/`"n-"` + digits + `'e'` + point, `"t"`, `"f"`, `"z"`). `enum_find_string` performs zero-copy string lookup with no allocation; numeric lookups use a 96-byte stack buffer for inputs `<= 64` bytes before spilling to `scratch`.

### String Formats, IDNA, and URIs (`format.odin`, `format_name.odin`, `format_idna.odin`, `uri.odin`)

`format_of` and `format_valid` implement all 19 JSON Schema `String_Format` values (`date-time`, `date`, `time`, `duration`, `email`, `idn-email`, `hostname`, `idn-hostname`, `ipv4`, `ipv6`, `uri`, `uri-reference`, `iri`, `iri-reference`, `uri-template`, `uuid`, `json-pointer`, `relative-json-pointer`, `regex`). `@(rodata) FORMAT_PATTERNS` provides ECMA-262 regexes for the 7 regex-expressible formats (`date`, `duration`, `ipv6`, `ipv4`, `uuid`, `json-pointer`, `relative-json-pointer`).

| Family | Files & Formats | Implementation & Invariants |
|---|---|---|
| **Temporal, UUID, Pointers, Regex** | `format.odin` (`date-time`, `date`, `time`, `duration`, `uuid`, `json-pointer`, `relative-json-pointer`, `regex`) | Zero-alloc except `.Regex`. Date/time delegate to `spell.is_date_time`/`is_full_date`/`is_full_time`; `duration_valid` requires contiguous RFC 3339 Appendix A units; `uuid_valid`, `pointer_valid`, and `relative_pointer_valid` run single-pass. `.Regex` wraps `regex.refusal` with stack-local `Msg_Alloc` so cloned messages are freed, static OOM literals are never freed, and `.Memory` reports `oom = true`. |
| **IPv4 & IPv6** | `format.odin` (`ipv4`, `ipv6`) | Single-pass length-guarded `ipv4_valid` (`7..=15` bytes, no leading zeros) and `ipv6_valid` (`2..=45` bytes, embedded IPv4 tail supported, no zone IDs). |
| **Mailboxes, Hostnames & Punycode** | `format_name.odin` (`email`, `idn-email`, `hostname`, `idn-hostname`) | `mailbox_valid` enforces RFC 5321/6531 (254-octet total cap, 64-octet local part, `ATEXT` table, strictly ASCII `0x20..=0x7E` `quoted-pairSMTP`, IDN C1 control rejection, IPv4/`IPv6:` literals). `domain_valid` enforces `MAX_LABEL = 63` / `MAX_NAME = 253` and reruns with Bidi enabled if any label has an RTL rune. `label_valid` takes a plain-ASCII fast path, validates `xn--` A-labels via RFC 3492 `punycode_decode` -> `punycode_encode` round-trip (`LIMIT = 1 << 30` for wasm32 safety) even when `idn == false`, and restricts non-`xn--` `??--` R-LDH rejection to `idn == true`. |
| **IDNA2008 / UTS 46 Tables & Rules** | `format_idna.odin` (`tables/idna*.bin`) | Little-endian sorted run tables (`idna.bin` `[]u32`: `start << 10 \| derived \| joining << 2 \| bidi << 5 \| virama << 9`; `idna_map.bin` `[]u64`: `start << 40 \| kind << 32 \| payload`; `idna_pool.bin` `[]u32`, `MAX_MAPPED = 6`), queried by branchless `run_at` with inline `< 0x80` ASCII fast paths in `properties_of` and `map_code_point`. `ulabel_valid` checks leading marks, derived properties, RFC 5892 contextual rules (`joins_across`, Greek/Hebrew via `regex.in_property`), and shared RFC 5893 `Bidi_State` in one pass, deferring `U+30FB` to a single label-wide `has_cjk_script` check (`>= U+2E80`). `bidi_valid` shares `Bidi_State` for ASCII labels in Bidi domains. |
| **URIs, IRIs & URI Templates** | `uri.odin` (`uri`, `uri-reference`, `iri`, `iri-reference`, `uri-template`) | One 256-byte `URI_BYTE` bitmask table (`UB_BASE`..`UB_OP`) drives RFC 3986/3987 `uri_valid` (including `authority_valid` with `IPvFuture` and `ucschar`/`iprivate` checks) and RFC 6570 `template_valid` (refusing `op-reserve` operators). `uri_split` splits Appendix B components without character validation, recording `has_scheme`, `has_authority`, `has_query`, and `has_fragment` so empty `#` fragments stay distinct from absent ones. |

---

## 2. `lib/schema/check`: Compiled Plans and the Streaming Check

`check` turns a `rules.Description` into a `Plan` and judges instances against it during the walk, without building a document unless a keyword needs one. It imports no format: decoding, numbers and duplicate keys come through `tape.Document.format` and the walk, and its tests run over the shared mock format in `test/mock`.

### The plan

`compile` gives a `Plan` that any number of threads can share: its records and tables are immutable after compile, while compiled regex automata build lazily on first match under the plan's mutex using the plan's allocator. Its records are exactly `hook.EXPECTED_STRIDE` (48) bytes, so an `.Expects` walk matches member keys in schema order against the plan directly and calls the hook only on a mismatch or a leaf. Hot flags sit in the record. Object blocks (member hash table, bloom mask over the names, required members) and applicator links sit in cold side tables that only the records that need them reach.

Compiling goes in three steps:

- `allOf` and `$ref` chains are conjoined into one node where the conjuncts merge, so a deep chain costs one verdict rather than one per level. A conjunct that cannot merge marks every closure holding it as refused, and compile then keeps the arms apart.
- Each node becomes records: scalar rules compile to a `rules.Leaf`, objects to blocks, and arrays to `items`/`prefixItems` links.
- What the stream cannot judge on the fly becomes a held applicator: `uniqueItems`, container `const`/`enum`, `contains`, the unevaluated keywords, `dependentSchemas`, and the combinators whose arms disagree on a value's type.

Compile is linear in anchors, ref chains, `oneOf` arms, unevaluated chains and merged members. Each site's keyword location spells every `$ref` it passes, so many members over one long chain grow with members times chain length. Every allocation is checked: a refused one ends the compile with `.No_Memory`, never with a partial plan or `.Unsupported`.

### Judging a stream

The checker is a walk hook. Scalars are judged against their leaf as the walk reads them, members are found through the block's table, and a container that needs nothing below it is skipped by the walk, which still judges its bytes.

A held applicator captures the value it covers through a `build.Builder` and judges it when the value closes, so only that value becomes a document. `anyOf`/`oneOf` over objects and arrays is factored: the arms compile into one circuit of parts with one bit each, the value is read once, and the arms' verdicts are read off the bits at the close. `unevaluatedProperties` and `unevaluatedItems` are answered from a static analysis of what each node evaluates when it passes, so most of them need no held value.

A check may read its input more than once, and only when the first read cannot answer. The first read is factored. When a factored circuit fails under a sink with `Options.arm_errors` and cannot replay its arms' failures, the check reads again with factoring off, so each arm reports its own. A held value is judged again from its own bytes when its format has `.Walks_Alone`, else the whole input is read again. When duplicate keys under `.First` change what a held value sees, it reads again judging duplicates. Under `.Last` or `.Group`, a held value with duplicates falls back to `check_document` over a built document. `.Refuse` duplicates use `Refusing_Checker`, which tracks open keys. `check_document` walks a built document with an explicit stack and gives the same answers as the stream.

### Errors

Without a `Sink`, a check stops at its first failure and `Result.err` names it, with its strings in the result's own arena. Under `.Last` a later repeat of a key in a container still open could replace the failing value, so the check walks those containers once more looking only for repeated keys, and reads again in full when it finds one. With a sink, the check collects every failure, orders the entries by location, and `Result.err` is the first entry, living in the sink's arena. A failed `oneOf` or `anyOf` is one entry at its keyword and a failed `not` one entry at `not`, beside every failure outside them and the errors of the branch an `if` picks. `Options.arm_errors` adds the errors of each failed arm, which costs a second read of the failed value. A repeated key under `.Refuse` is named at the root. A stream check under `.Last` whose later repeat of a key needs a document refuses with `.Unsupported` when no builder was given. A failure to allocate, a spent budget and a walk error end the check whatever the sink, with `Result.err.walk_err` holding the walk's error. Held judging and error paths are bounded like the walk: values nested past the sub-checker limit are refused, not overflowed.

---

## 3. `lib/schema/ddl`: SQL Tables as Schemas

`ddl` reads SQL `CREATE TABLE` statements and compiles one table into the `rules.Description` of its rows, which `check.compile` turns into a plan like any other description. It imports no format and no OS: a row is judged by `check` like any other instance, and its tests run over `test/mock`.

### Reading

The lexer keeps tokens as offsets into the input, so an identifier, number or string is a view until a node needs its text. Inputs past 4 GiB are refused. The parser reads the statements a schema needs and skips the rest by their bytes: a skipped statement is searched only for the quotes, comments and parentheses that could hide its `;`. It reads what database dumps write, as `pg_dump`, `mysqldump` and the SQLite shell spell it: quoted names in each dialect's quotes, dollar-quoted and escape strings, casts, `ANY (ARRAY[...])` as `IN`, enum types, `ALTER TABLE` constraints, defaults and `NOT NULL`, psql meta-commands, and `COPY ... FROM stdin` rows. Once a backticked name shows a MySQL text, its strings take backslash escapes, as MySQL reads them. Columns and enum types are found by name in any case: a table looks its columns up by a scan until it has enough of them for a map, and enum types are kept in a map by name and by `schema.name`. The parse fills a caller's `Parsed` in place, as its maps hold the arena's allocator.

### Compiling

A row is an object with a member per column, or an array of them with `as_array`. A column is required when it is `NOT NULL` and has no default, unless `default_optional` is off. Serial, identity and generated columns have a default, and a nullable column also takes `null`. Types map to kinds and rules: integer widths to their bounds, lengths to `maxLength`, fixed-width text to its maximum only (a database pads a shorter value), zoned dates and times to their formats and zoneless ones to patterns. A `CHECK` on one column folds into that column's node where its rules merge, and compiles as a node of its own otherwise. A table check over several columns compiles under SQL's three-valued logic: a check passes when it is true or unknown, so an unknown arm passes where a false one fails, and `IN` with a listed `NULL` is modelled only where it stands alone. A check the compile cannot model is counted in `Table_Meta.uncompiled_checks`, or refused under `strict_checks`. The primary key, unique groups and foreign keys are kept in a `Table_Meta` the caller asks for, and with `as_array` a key whose columns are all required makes rows unique by it. Compile is linear in columns, checks and enum types.

---

## 4. `lib/schema/schema`: JSON Schema Documents and Descriptions

`schema` reads JSON Schema documents into `rules.Description`s and works on descriptions: it compiles them with `check`, writes them back as Draft 2020-12 schemas, converts older drafts, infers a description from instances, draws samples, compares two descriptions, and makes a check's Basic Output report. It reads and writes no text itself: a schema arrives as a `tape.Document` of any format, and what the package makes is a `tape.Document` that the caller's format spells.

### Reading

The read walks the schema document with an explicit frame stack, so nesting depth costs heap, not native stack. Each keyword is resolved once to a known keyword of the schema's draft, and member keys are read in place. Drafts 4, 6, 7, 2019-09 and 2020-12 are read by their `$schema` or by `Options.draft`, and a custom meta-schema's `$vocabulary` turns vocabularies on and off. `$ref`, `$dynamicRef` and `$recursiveRef` are resolved by RFC 3986 against each resource's base, through anchors and JSON Pointers, into documents the schema embeds, the vendored meta-schemas, or what `Options.loader` gives. Schema text, from `compile_text` or from a loader's bytes, is read through `Options.reader`, a `tape.Format` and its `tape.Reads`. The vendored meta-schemas are JSON text, read through `Options.meta`, or `Options.reader` when unset. A partial document is refused, and a failed read keeps the format's error. A description holds values that point into the schema documents, so a `Compiled` keeps them, and a copy of the text under `compile_text`, as long as it lives.

### Writing and reports

A written schema, a converted schema, a report, a sample and a comparison's witness are made as tokens on a `write.Token_Tape`, whose buffers the document then takes over. Text a document holds is valid UTF-8, so only text from the caller is checked. The writer refuses what 2020-12 cannot say and names the keyword. A report entry below a `$ref` gets its `absoluteKeywordLocation` in the target, found by following the keyword path through the schema document, so only entries that pass a `$ref` pay for it.

### Inference and samples

Inference reads instance documents with a reused work stack and summarizes each location's kinds, ranges, members and lengths. Repeated names group by the format's own duplicate policy, attributes are read only when the document holds them, and a partial container, or a scan of a format with attributes that kept no facts, is refused. Samples are drawn by seed, so the same seed gives the same documents, and each is checked against the compiled description before it is given.

### Comparison

A comparison proves inclusion each way by a budgeted coinductive search over the two descriptions, with the rules a member carries folded into its node when the first pass cannot decide, and when it cannot prove one, searches for a witness that one side takes and the other refuses, confirmed by checking it against both. Each direction works in one arena reset after it, so memory follows one direction's search, not the whole comparison. A refused allocation fails the comparison, since a proof over a list cut short could prove an inclusion that does not hold. The change list walks both descriptions keyword by keyword and marks each change as widening, narrowing, both or unknown. A change inside a `oneOf` arm is unknown.

---

## 5. `lib/schema/model`: Odin Types as Schemas

`model` compiles an Odin type, with rules from its struct tags and a `Registry`, into a plan that loads, validates, dumps, patches and migrates values of that type, and describes the type as a `rules.Description`. It imports no format: a load reads a `tape.Document` or a format's walk, a dump writes a `tape.Document` or tokens that a format's writer spells, and its tests run over `test/mock`.

### The plan

A member's wire name and flags come from the format's tag key, then the shared `stury` key, read with the same grammar `typed` reads: a backslash makes the byte after it part of the name, and an unknown flag is refused. Rules come from the `model` tag, from the registry's type and field rules, and from carriers (`time.Time`, `uuid.Identifier`, `Email`, `Base64`, `Hex`, `Decimal`, `Number_Text` and `Custom` carriers), and compile to `rules.Leaf`s. A type that holds itself through pointers and one-armed unions compiles. A walk of held types stops where the chain meets a type again, and customs that carry each other are refused. A member offset or count the stream records cannot hold is refused at compile.

### Loading

There are two loads, with the same answers. The document load walks a `tape.Document` with an explicit frame stack. Its scratch follows depth: members, key text and met fields live on stacks cut back as the load leaves an object, and arrays are read through a cursor. Union arms are probed on the load's own stack, charged to its budget, and each value keeps the arm it chose. The streaming load is an `.Expects` hook on a format's walk. Member keys are matched in plan order through `hook.expected_hit`, and list elements are stored through a cursor in the hook's register, calling out only to grow. `load_stream` picks the refusing or plain hook from the resolved duplicate policy. Under `.Last` a failure does not end the walk while a later repeat of the key could replace the failed value. A load reads the facts the document holds, not its format: a tabular document's cells as text, attributes when the document holds them, a date by its date kind, and a number into a time as seconds since the Unix epoch.

### Validating, dumping and describing

`validate` walks a value in memory against its plan. It judges scalars in place, with no frame each, and frees each value's scratch once it is judged, so memory follows depth. A dump writes a value as a document or tokens. It skips omitted members, and compares defaults to scalars and strings directly. The value walk under copy, equality and free keeps its memory to the depth of a value. Every value op takes a tree: a pointer cycle is not supported. `schema` describes the type as what its load takes. A list of bytes is base64 text, an integer map key is spelled canonically, and a time is a string or a number.

### Errors and reports

Without a sink, a load stops at its first failure. With one, it collects every failure in walk order, up to `max_errors`. A problem report spells the entries as tokens, with secret members redacted through the same pattern matcher a dump uses. Pointers to members are written by `tape.pointer_of`, with `~2` for a member named `*` in validator bindings.

### Migrations and generated code

A versioned model reads a document's version under the load's duplicate policy, refusing a repeated version under `.Group` or `.Refuse`, and refuses partial documents. It runs each step from that version to the target, and validates the source and target against their registered schemas. The plan is validated once per change, in one linear pass. `write_odin` writes Odin types and a `register` proc from a description. Rules a tag cannot hold become a fragment registered as a token literal, which `register_fragment` rebuilds as a schema document. An allocation that fails while writing gives `.Out_Of_Memory`.

---

## Key Files and Testing

- **`lib/schema/rules/`:** `description.odin`, `value.odin`, `decimal.odin`, `leaf.odin`, `format.odin`, `format_name.odin`, `format_idna.odin`, `uri.odin`, plus `tables/idna.bin`, `tables/idna_map.bin`, and `tables/idna_pool.bin`.
- **`lib/schema/rules/test/`:** `helpers.odin` (format-free mock formats covering `.Last`/`.Group`/`.First`, interior-subslice decoders, binary/wide/undecodable numbers, and synthetic tabular/document builders) and `rules_test.odin` — format-free root tests covering schema IR helpers and `branches` OOM/limit sweeps, `Value` decoding/hashing/equality across wide decimals and `.Group`/`.First` policies, `Decimal` normalization/comparison/formatting/`multiple_of` paths, `Leaf` merging/compilation/judging/enum lookup and OOM sweeps, all 19 string formats (including `.Regex` OOM sweeps), Punycode, IDNA contextual/Bidi/CJK rules, and RFC 3986/3987/6570 URI/IRI/template validation.
- **`lib/schema/check/`:** `plan.odin` and `plan_emit.odin` (plan, compile, and emission), `conjoin.odin`, `evaluated.odin` (what a node evaluates), `arms.odin` (held applicators), `factor.odin`, `factor_compile.odin`, `factor_errors.odin`, and `factor_array.odin` (factored circuits), `checker.odin`, `checker_hook.odin`, `checker_stream.odin`, `checker_doc.odin`, and `checker_errors.odin` (the hook, `check_stream`, `check_document`, and errors), `error.odin`. Tests in `lib/schema/check/test/` run over `test/mock`, including allocation-failure sweeps of compile and check, compile-scale shapes and deep schemas under deadlines.
- **`lib/schema/ddl/`:** `lex.odin` (tokens and the raw statement skip), `parse.odin`, `parse_table.odin`, and `parse_expr.odin` (statements, tables, and expressions into `Parsed`), `compile.odin` and `compile_expr.odin` (a table and its checks into a description and plan, and `Table_Meta`), `error.odin`. Tests in `lib/schema/ddl/test/` run over `test/mock`, including the spellings of database dumps, allocation-failure sweeps, input past 4 GiB and compile scale.
- **`lib/schema/schema/`:** `read.odin`, `refs.odin`, `uri.odin`, `drafts.odin`, `document.odin` (reading), `member_names.odin`, `compile.odin`, `convert.odin`, `write.odin`, `tokens.odin`, `report.odin`, `infer.odin`, `sample.odin`, the `compare*.odin` files, `error.odin`, and the vendored meta-schemas in `meta/`. Tests in `lib/schema/schema/test/` run over `test/mock`, including deep schemas and documents on a 1 MiB thread stack and comparisons under refused allocations.
- **`lib/schema/model/`:** `model.odin` (registry and models), `tags.odin`, `carriers.odin`, `plan.odin`, `load.odin` and `load_loop.odin` (the document load), `stream.odin` and `stream_cold.odin` (the streaming load), `validate.odin`, `dump.odin`, `values.odin`, `defaults.odin`, `describe.odin`, `applicators.odin` (schema fragments judged on load), `validators.odin`, `validators_schema.odin`, `problem.odin`, `redact.odin`, `merge.odin`, `migrate.odin`, `variants.odin`, `before.odin`, and `odin.odin`, `odin_emit.odin`, and `odin_register.odin` (the Odin type generator). Tests in `lib/schema/model/test/` run over `test/mock`, with both loads compared on the same inputs, allocation-failure sweeps of the generator, and scratch held to depth under budgets.
