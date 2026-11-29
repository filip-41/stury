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

## Key Files and Testing

- **`lib/schema/rules/`:** `description.odin`, `value.odin`, `decimal.odin`, `leaf.odin`, `format.odin`, `format_name.odin`, `format_idna.odin`, `uri.odin`, plus `tables/idna.bin`, `tables/idna_map.bin`, and `tables/idna_pool.bin`.
- **`lib/schema/rules/test/`:** `helpers.odin` (format-free mock formats covering `.Last`/`.Group`/`.First`, interior-subslice decoders, binary/wide/undecodable numbers, and synthetic tabular/document builders) and `rules_test.odin` — format-free root tests covering schema IR helpers and `branches` OOM/limit sweeps, `Value` decoding/hashing/equality across wide decimals and `.Group`/`.First` policies, `Decimal` normalization/comparison/formatting/`multiple_of` paths, `Leaf` merging/compilation/judging/enum lookup and OOM sweeps, all 19 string formats (including `.Regex` OOM sweeps), Punycode, IDNA contextual/Bidi/CJK rules, and RFC 3986/3987/6570 URI/IRI/template validation.
