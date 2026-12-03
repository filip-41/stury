# Regular Expression Engine (`lib/base/regex`)

`lib/base/regex` is stury's freestanding, zero-OS, zero-global-state regex engine implementing all three dialects needed by the project plus Unicode property lookup (`in_property`) and ECMA sample generation (`sample`):

- **`.Oniguruma`**: jq 1.8.2 (`ONIG_SYNTAX_PERL_NT` over UTF-8) — flags (`fold`, `extend`, `dotall`, `multiline`, `longest`, `not_empty`), multi-char case folds (`ß` <-> `ss`), `\g<...>` subroutines, callouts, `(?~...)` absent operators, `\K`, `\X` grapheme clusters, and Oniguruma-compatible syntax error messages.
- **`.Ecma`**: JSON Schema ECMA-262 `u` flag — no flags, ECMA `\p{...}` properties (`gc`, `sc`, `scx`), right-to-left look-behinds, and ECMA empty-loop rules.
- **`.I_Regexp` / `.I_Regexp_Anchored`**: RFC 9485 for JSONPath `search`/`match` — validated strictly and translated into Oniguruma (wrapped in `\A(?:...)\z` when anchored) in scratch memory.

Callers pass two allocators to `compile` (persistent `Regex` arena + temporary compile scratch) and own a per-thread reusable `Scratch` (`scratch_make`/`scratch_destroy`). `refusal` checks syntax/memory without building automata; `automaton = true` builds a boolean DFA, and `spans = true` adds forward/backward span DFAs. `Error.kind` separates `.None`, `.Syntax`, `.Steps`, `.Memory`, and `.Callout`.

---

## 1. Compilation Pipeline

1. **Translate (`iregexp.odin`):** RFC 9485 validation (depth cap `MAX_IREGEXP_DEPTH`) and rewrite to Oniguruma in scratch.
2. **Parse (`parse.odin`, `class.odin`):** Builds syntax tree with target-dependent `MAX_PARSE_DEPTH` (`1024` native, `128` on `wasm32`/`wasm64p32`; group adds 2, quantifier adds 1) and Oniguruma caps (`MAX_REPEAT` = 100,000, `MAX_BACKREF` = 1,000, `MAX_CAPTURES` = 32,767). `parse_class` normalizes `cls.ranges` in place (`merge_runs`/`sort_runs`) into sorted disjoint ranges.
3. **Normalize & analyze (`fold.odin`, `call.odin`, `look_behind.odin`):** Expands multi-char case folds, validates `\g<...>` reachability/endless recursion, marks capture rollbacks (`mark_undone`), and computes look-behind lengths (`fixed_length`) iteratively via `Small_Stack($T, 32)` (`gate.odin`) to prevent call-stack overflow on deep chains.
4. **Emit bytecode (`emit.odin`):** Emits 12-byte `Inst` instructions (capped at `MAX_BYTES`: 256 MiB 64-bit / 64 MiB 32-bit), tunes look-behinds (`tune_behind`), spills large repeats into counter loops (`COUNTED_WRITTEN_OUT`/`ECMA_WRITTEN_OUT`), precomputes 128-bit `cls.ascii` bitmaps, and records `calls_or_limits`.
5. **Skip hints (`optimize.odin`):** Extracts distance-0 literal prefixes (`literal_prefix`, expanding literal repeats up to `PREFIX_MAXLEN` = 64 KiB) or starting byte sets (`first_bytes`), precomputing a SIMD `kernel.Byte_Set` (`lead`) with all non-ASCII bytes (`0x80..0xFF`) included.
6. **Automata (`dfa_build.odin`, `counting.odin`, `visited.odin`):** Under `automaton = true` and build caps (`DFA_MAX_ITEMS` = 2,048, `DFA_MAX_SYMBOLS` = 255, `DFA_MAX_STATES` = 1,024, `DFA_MAX_TABLE` = 262,144, `DFA_MAX_WORK` = 262,144), constructs boolean (and span) DFAs in a temporary `Scratch_Arena`. Prepares `Counting` plans for ECMA `{m,n}` loops and `Visited` metadata for linear patterns.

---

## 2. Tiered `search` Execution Ladder (`search.odin`)

Every tier preserves the reference backtracker's match and capture semantics (with linear visited-set and DFA tiers resolving eligible backreference-free loops in linear time):

1. **ECMA boolean fast path:** `len(caps) == 0 && re.dfa != nil && re.ecma` jumps straight to `dfa_search`.
2. **Anchor narrowing & SIMD prefiltering (`skip.odin`):** Start/end anchors narrow candidate ranges; anchored DFAs test only the start byte. `skip_exact` probes 8 (`NEAR`) bytes inline for 1-byte needles before `kernel.index_byte`, and calls `kernel.index_bytes` for multi-byte needles. `next_head_byte` probes 8 ASCII bytes inline then runs 64-byte `kernel.index_set` over `lead` when `>= 128` (`SHORT`) bytes remain, handing non-ASCII/malformed UTF-8 bytes to `walk_head_byte` (`spell.lead_width`).
3. **One-pass DFAs (`dfa.odin`):** Compact 408 B `Dfa` header on 64-bit (`#assert(size_of(Dfa) == 408)`) with 128-entry ASCII table and binary-searched non-ASCII runs (`bounds`/`symbols`). Encodes `\b`/`\B`/`^`/`$`/`\A`/`\z`/`\Z` into five boundary classes (`EDGE`, `NEWLINE`, `WORD`, `OTHER`, `FINAL`) and up to 8 (`DFA_MAX_LOOKS`) leading ECMA look-aheads into one product DFA. With `spans = true` (no empty loops, `\K`, or leading look-aheads), `dfa_first` + backward `dfa_start` answer whole-match captures directly or pin exact start/reach bounds for sub-captures.
   - *Oniguruma retry & step-budget behavior:* In the plain backtracker (`!SET`), exceeding the retry cap (`MAX_RETRIES` = 10,000,000 per start when `steps == 0`, or the caller's total `steps` across all starts when `steps > 0`) aborts with `found = false` and `err = Error{.Steps, "retry-limit-in-match over"}` (`STEPS_OUT`) — an undecided error rather than a clean `false` non-match. Linear Oniguruma patterns (`re.linear && !re.longest && !re.not_empty`) whose visited set fits `MAX_BYTES` run with `m.budget = max(int)` when `steps == 0` (resolving without hitting `MAX_RETRIES`), so `automaton_start` lets them use the DFA too, while oversized linear patterns fall back to the plain backtracker with Oniguruma's retry limit. Non-linear Oniguruma patterns (`!re.linear`) take the DFA only when remaining input `left` is provably within the retry cap (`left <= re.dfa.safe_left` for default `MAX_RETRIES`, or `retries_bounded(re.dfa, left, retries)` under custom `steps` or `left > max(i32)`); otherwise they fall back to the backtracker so budget-exhausting inputs still report `.Steps` (`STEPS_OUT`). Under a custom `steps > 0`, linear visited-set searches also enforce `m.budget = left` and return `false` with `STEPS_OUT` on exhaustion (whereas ECMA linear searches with `steps == 0` enforce `max(SEARCH_RESUMES, SEARCH_WORK * plain * width)` and report `Error{.Steps, "search work limit over"}` / `BUDGET_OUT`).
4. **ECMA counting automaton (`counting.odin`):** Bitset-tracked repeat counts for ECMA boolean checks (`len(caps) == 0`), running ahead of backtracking for counter-loop programs and as fallback on visited-set overflow, capped at `COUNTED_BYTES` (32 MiB) and `COUNTING_WORK` (`1 << 28` set words).
5. **Linear visited-set (`visited.odin`):** Memoizes `(row, pos)` pairs in a bitset (plus ECMA look-ahead memoization) for backreference-free linear patterns, capped at `MAX_BYTES` (or `COUNTED_BYTES` for ECMA loops) and `SEARCH_RESUMES` (`1 << 25`).
6. **Backtracking VM (`match.odin`, `match_ops.odin`, `grapheme.odin`):** Full fallback for backreferences, conditionals, `\g<...>` calls (`MAX_CALL_NEST` = 20), callouts, `(?~...)`, `\K`, `longest`/`not_empty`, and UAX #29 `\X` clusters; stack capped at `MAX_STACK` (`1 << 23` 64-bit / `1 << 21` 32-bit). `.Class` tests `cls.ascii` inline for `< 0x80` and branchless-binary-searches `cls.ranges` + `cls.props` + case-fold orbits (`<= 4`) in `class_match_slow`.

---

## 3. Memory Safety, Budgets, Unicode, and Sampling

- **`Gate` & intrusive `Scratch_Arena` (`gate.odin`):** Compile/DFA/sample wrap an intrusive bump `Scratch_Arena` (`Arena_Block{next, size}` inside each block, 4–8 KiB) inside a `Gate` backed by an 8 KiB (`SPARE_BYTES`) stack buffer (`search` uses `Gate` without spare). On OOM or nil allocator procedure, `Gate` latches failure, serves tiny in-flight allocs from spare (freeing old blocks on resize), and unwinds cleanly with `.Memory`. `Gate` always wraps `Scratch_Arena` (never vice versa).
- **Warm scratch & step caps:** `Scratch` frees any buffer exceeding `KEEP_BYTES` (1 MiB) on return. Custom `steps` limits cap backtracking retries and counting-automaton work (reporting `.Steps`); `scratch.spent` exposes steps used (0 for pure DFA hits).
- **Unicode & sampling (`unicode.odin`, `unicode_tables.odin`, `sample.odin`):** Embeds Unicode 17.0 / Oniguruma 6.9.10 / ECMA-262 tables (`tools/generators/unicode_tables.py`, packed 32-bit `PROPERTY_RANGES`, branchless `in_table`), exposed `"contextless"` via `in_property(name, r)` for IDNA2008 reuse. `sample` generates valid UTF-8 strings (`<= SAMPLE_MAX` = 4 KiB) matching an ECMA pattern from a splitmix64 PRNG state.

---

## Key Files and Testing

- **`lib/base/regex/`:** `compile.odin`, `iregexp.odin`, `parse.odin`, `class.odin`, `escape.odin`, `fold.odin`, `call.odin`, `look_behind.odin`, `emit.odin`, `optimize.odin`, `program.odin`, `tree.odin`, `group.odin`, `refs.odin`, `callout.odin`, `dfa*.odin`, `counting.odin`, `visited.odin`, `skip.odin`, `search.odin`, `match*.odin`, `grapheme.odin`, `gate.odin`, `unicode*.odin`, `sample.odin`.
- **Tests & probes:** `lib/base/regex/test/` (all 3 dialects, `in_property`, DFA/counting/visited parity, invalid UTF-8, exhaustive single-site OOM and nil-allocator sweeps, cross-target `.V2`/`.V3` checks) and `bench/probes/regex/`.
