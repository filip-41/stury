# Regular Expression Engine (`lib/base/regex`)

`lib/base/regex` is stury's built-in regular expression engine. Rather than pulling in C libraries like Oniguruma or PCRE2, stury ships one freestanding Odin engine that speaks every regex dialect the project needs:

- **jq** (`test`, `match`, `sub`, `scan`, and friends) — Oniguruma syntax.
- **JSON Schema** (`pattern` and `patternProperties`) — ECMA-262 with the `u` flag.
- **JSONPath** (`search` and `match`) — RFC 9485 I-Regexp.
- **IDNA2008 format checks** — direct Unicode property lookups (`in_property`).

Like the rest of `lib/base`, the package has no OS dependencies, no global mutable state, and no hidden allocations. You pass in the allocators, you own the reusable scratch buffer, and if a pattern runs out of memory or hits a step limit, you get a clean `Error` back — never a crash or leak.

---

## Using the Engine

Compiling a pattern and searching a string takes two allocators and a reusable `Scratch`:

```odin
arena: mem.Dynamic_Arena
mem.dynamic_arena_init(&arena)
defer mem.dynamic_arena_destroy(&arena)

re, err := regex.compile(`[0-9]{4}-[0-9]{2}-[0-9]{2}`, .Oniguruma, {}, mem.dynamic_arena_allocator(&arena), context.allocator, spans = true)
if err.kind != .None {
	// err.kind is .Syntax or .Memory; err.message carries the explanation.
}

scratch, _ := regex.scratch_make(context.allocator)
defer regex.scratch_destroy(&scratch)

caps: [2]int
found, serr := regex.search(&re, input, 0, caps[:], &scratch)
```

A few conventions shape the API:

- **Two allocators on `compile`:** The first holds the finished `Regex` (usually an arena you free all at once when you're done with the pattern). The second is temporary scratch memory used while translating I-Regexp and building automata, freed before `compile` returns.
- **Validation and metadata helpers:** `refusal` checks a pattern for syntax or memory errors without building an automaton (building in a temporary scratch arena and cloning only the error message into the result allocator). `group_names(&re)` returns each capture group's name by index, with index `0` as the whole match.
- **One `Scratch` per thread:** `Scratch` holds the matcher's working buffers and is meant to be reused across searches. It is not thread-safe, so give each worker thread its own; `search` requires a `Scratch` initialized by `scratch_make`.
- **Optional automata:** `automaton = true` (the default) builds a one-pass DFA for yes/no matching. Pass `spans = true` when you also want fast match bounds (useful for jq `match`/`sub`/`scan`, unnecessary for JSON Schema boolean checks).
- **Error kinds:** `Error.kind` distinguishes `.None`, `.Syntax`, `.Steps`, `.Memory`, and `.Callout`, with Oniguruma-compatible messages in `Error.message`.

---

## Why Three Dialects?

Each standard stury implements specifies a different regex grammar, and subtle mismatches show up quickly in conformance suites:

- **`.Oniguruma`** matches jq 1.8.2 (`ONIG_SYNTAX_PERL_NT` over UTF-8). It supports jq's flags (`fold`, `extend`, `dotall`, `multiline`, `longest`, `not_empty`) as well as Oniguruma-specific features like multi-character case folds (`ß` matching `ss`), subroutine calls (`\g<...>`), callouts, absent operators (`(?~...)`), `\K`, and `\X` grapheme clusters. Syntax errors even reproduce Oniguruma's messages.
- **`.Ecma`** matches JavaScript's `RegExp` with the `u` flag, as JSON Schema requires. It takes no flags, uses ECMA's `\p{...}` property spellings (`gc`, `sc`, `scx`), evaluates look-behinds right-to-left, and enforces ECMA's rules for empty loop iterations.
- **`.I_Regexp` and `.I_Regexp_Anchored`** implement RFC 9485 for JSONPath `search()` and `match()`. I-Regexp is intentionally small and portable: `.` never matches `\r` or `\n`, `^` and `$` are ordinary literal characters, groups never capture, and only basic escapes plus Unicode general categories (`\p{L}`, `\p{Nd}`, etc.) are allowed. Rather than duplicating the compiler, stury validates the pattern strictly and translates it to Oniguruma (wrapped in `\A(?:...)\z` for the anchored variant).

---

## From Pattern to Bytecode

When you call `compile`, a pattern moves through a straightforward pipeline:

1. **Translate (I-Regexp only):** Validate against RFC 9485 (capping group nesting at `MAX_IREGEXP_DEPTH`, derived from `MAX_PARSE_DEPTH`) and rewrite into Oniguruma syntax in scratch memory (`iregexp.odin`).
2. **Parse:** Turn the pattern into a syntax tree (`parse.odin`) with target-dependent bounded nesting depth `MAX_PARSE_DEPTH` (`1024` on native targets, clamped to `128` on `wasm32`/`wasm64p32` where native call stacks are smaller), along with Oniguruma's caps (`MAX_REPEAT` = 100,000, `MAX_BACKREF` = 1,000, `MAX_CAPTURES` = 32,767). Each group adds 2 to the depth count and each quantifier on an atom adds 1. `parse_class` (`class.odin`) normalizes each bracket class's `cls.ranges` in place via `merge_runs` (backed by `sort_runs` — insertion sort `<= 32` or bottom-up ascending run merge) so ranges are sorted and non-overlapping.
3. **Normalize and analyze:** Expand Oniguruma multi-character case folds (`fold.odin`), check `\g<...>` subroutine calls for reachability and endless recursion (`call.odin`), and mark capture rollback behavior (`mark_undone`). Call analysis (`reach`, `find_recursion`, `recursion_of`, `can_be_empty`) and look-behind length measurement (`fixed_length` in `look_behind.odin`) run iteratively over `Small_Stack($T, $N)` (`gate.odin`, 32-frame inline buffers spilling to a reusable or owned `[dynamic]T` via `gate_append`) rather than recursing on the Odin call stack, preventing stack overflow on deep `.Call` and `.Backref` chains.
4. **Emit bytecode:** Flatten the tree into compact 12-byte instructions (`Inst`, `emit.odin`), tuning Oniguruma look-behinds (`tune_behind` and iterative `fixed_length`), spilling large counted repeats into counter loops (`COUNTED_WRITTEN_OUT` / `ECMA_WRITTEN_OUT`), emitting subroutine bodies, precomputing each class's 128-bit `cls.ascii` bitmap, and recording whether the pattern uses calls or absent-operator limits (`calls_or_limits`). Program size is capped at `MAX_BYTES` (256 MiB on 64-bit, 64 MiB on 32-bit).
5. **Find fast skip hints:** Run Oniguruma's compile-time search optimizer (`optimize.odin`) and extract distance-0 literal prefixes (`literal_prefix`, expanding counted literal repeats up to `PREFIX_MAXLEN` = 64 KiB) or starting byte sets (`first_bytes`, also in `optimize.odin`, collecting bytes across literals/fold orbits, non-dotall `.`, `.Class` ASCII bitmaps with non-ASCII fallback when `!ascii_only || folds_out_of_ascii`, `\R`, positive look-aheads, and concatenations/alternations). For byte-set heads and forward-search windows, precompute a `kernel.Byte_Set` SIMD lookup table (`lead`) with all non-ASCII bytes (`0x80..0xFF`) set.
6. **Build automata:** If `automaton = true` and the pattern fits the build caps (`DFA_MAX_ITEMS` = 2,048, `DFA_MAX_SYMBOLS` = 255, `DFA_MAX_STATES` = 1,024, `DFA_MAX_TABLE` = 262,144 entries, `DFA_MAX_WORK` = 262,144 steps), construct a compact one-pass DFA (and forward/backward span DFAs when `spans = true`) inside a temporary `Scratch_Arena` freed before `compile` returns (`dfa_build.odin`). For ECMA patterns with counted repeats (`{m,n}`), prepare a `Counting` plan (`counting.odin`), and for eligible linear patterns prepare `Visited` metadata (`visited.odin`).

---

## How `search` Picks an Engine

No single regex algorithm is best at everything: DFAs are immune to catastrophic backtracking, but they cannot run backreferences or subroutine calls, and Oniguruma's own quirks (like its retry limit) have to be respected.

So `search` runs a **tiered fallback ladder** (`search.odin`) — always choosing the fastest engine guaranteed to give the exact same answer as a full reference match:

1. **ECMA boolean fast path:** When checking a JSON Schema pattern (`len(caps) == 0 && re.dfa != nil && re.ecma`), `search` jumps straight into `dfa_search` with minimal setup.
2. **Anchor narrowing and SIMD prefiltering (`skip.odin`):** Start and end anchors (`\A`, `\z`, `\Z`) narrow the candidate start range (`search_starts`, `end_bounds`), and anchored DFAs (`Dfa.anchored`) test only the lead byte at the start position without scanning forward. Whenever a search is waiting for a match to begin:
   - **Literal prefixes and exact windows (`skip_exact`):** Single-byte needles probe the first 8 (`NEAR`) bytes inline before invoking `kernel.index_byte` so dense single-byte prefixes avoid SIMD setup overhead; multi-byte needles dispatch directly to `kernel.index_bytes`.
   - **Byte-set heads and windows (`next_head_byte`):** When at least 128 (`SHORT`) bytes remain, the scan probes the first 8 (`NEAR`) ASCII bytes inline before scanning with 64-byte SIMD (`kernel.index_set`) over `lead`. Because `lead` always includes all non-ASCII bytes (`0x80..0xFF`), plain ASCII scans in SIMD chunks and any non-ASCII or malformed UTF-8 byte hands off cleanly to `walk_head_byte` stepping by `spell.lead_width`. Shorter tails walk directly.
3. **One-pass DFAs (`dfa.odin`):** Most real-world patterns are answered here without allocating during the search.
   - The compiled `Dfa` header is kept compact (328 bytes on 64-bit) with a direct 128-entry ASCII symbol table and binary-searched runs (`bounds`/`symbols`) for non-ASCII characters.
   - Word boundaries (`\b`, `\B`) and line/end anchors (`^`, `$`, `\A`, `\z`, `\Z`) are encoded directly into five boundary classes (`EDGE`, `NEWLINE`, `WORD`, `OTHER`, `FINAL`) in the transition table, and anchored ECMA patterns with up to 8 (`DFA_MAX_LOOKS`) leading look-aheads (`^(?=...)(?!...)`) compile into a single product DFA.
   - When `spans = true` (and the pattern has no empty-matching loops, `\K`, or leading look-aheads), a forward pass (`dfa_first`) finds where the first match ends and a short backward pass (`dfa_start`) finds where it started. For whole-match captures (`len(caps) == 2`), that finishes the search on the spot; for sub-captures, it hands the backtracker a single exact starting position and reach bound instead of scanning the whole string.
   - *Oniguruma's retry limit:* Oniguruma aborts after 10 million backtracks (`MAX_RETRIES`), whereas a DFA would keep going and return an answer. To stay faithful to jq, Oniguruma searches take the DFA only when either the pattern is linear and its visited set fits within `MAX_BYTES`, or the remaining input length is within a precomputed safe threshold (`safe_left`, checked in a single integer compare under the default limit, or via `retries_bounded` under a custom `steps` budget).
4. **ECMA counting automaton (`counting.odin`):** Patterns like `a{50,100}` are too big to unroll into a plain DFA, yet linear when tracking active repeat counts in bitsets. For ECMA boolean searches (`len(caps) == 0`), this tier runs ahead of the backtracker for counter-loop programs and as a fallback when a non-loop counted pattern exceeds the backtracker's visited-set memory or work budget, capped at `COUNTED_BYTES` (32 MiB) and `COUNTING_WORK` (`1 << 28` set words when no `steps` limit is passed).
5. **Linear visited-set search (`visited.odin`):** If a pattern cannot use a DFA (for example, it needs sub-captures or complex assertions) but is eligible for linear execution (no backreferences, and under jq no look-arounds, calls, counters, callouts, or empty checks), the matcher records every visited `(row, position)` pair in a bitset (plus look-ahead match memoization under ECMA) so no state is explored twice. Memory is bounded by `MAX_BYTES` (or `COUNTED_BYTES` = 32 MiB under ECMA counter loops), and ECMA work is bounded by `SEARCH_WORK` / `SEARCH_RESUMES` (`1 << 25`) resumes when no `steps` limit is supplied.
6. **Full backtracking VM (`match.odin`, `match_ops.odin`):** Handles everything else — backreferences, conditional groups, recursive `\g<...>` calls (capped at `MAX_CALL_NEST` = 20), callouts, absent operators (`(?~...)`), `\K`, `longest`/`not_empty` modes, and UAX #29 `\X` extended grapheme clusters (`grapheme.odin`), with a capped match stack (`MAX_STACK`: `1 << 23` entries on 64-bit, `1 << 21` on 32-bit). In `step`, `.Class` takes an inline ASCII fast path (`c < 0x80` tests `cls.ascii` directly via `has_bit` without UTF-8 decoding); non-ASCII runes decode and call `class_match_slow`, which locates candidate ranges in normalized `cls.ranges` via a branchless binary search before testing `cls.props` and case-fold orbits (`fold_next`, length `<= 4`), while lone continuation bytes match only negated bracket classes (unless `word_type`).

---

## Memory Safety and Work Limits

Untrusted patterns and untrusted inputs are normal for both jq and JSON Schema, so safety is built into the core rather than bolted on:

- **Graceful OOM handling, `gate_*` helpers, and `Small_Stack` (`gate.odin`):** Allocations during `compile`, `build_dfa`, and `sample` pass through an internal `Gate` backed by an 8 KiB (`SPARE_BYTES`) stack spare buffer (`search` uses a `Gate` without a spare buffer). If the caller's allocator fails — or has a nil `procedure` — the gate latches failure, serves tiny in-flight allocations from the spare buffer (freeing any old backing buffer on resize so non-arena allocators never leak), and unwinds cleanly at the next check with `.Memory`. Compile-time phases use `gate_ok`, `gate_new`, `gate_make`, `gate_clone`, and `gate_append` to allocate through `context.allocator` and check `!gate_failed` in one step; iterative tree analyses use `Small_Stack($T, $N)` (`stack_init`/`stack_destroy`/`stack_push`/`stack_top`/`stack_at`/`stack_pop`) to stay inline up to `N` frames and spill via `gate_append`. Entry points (`scratch_make`, `refusal`, `sample`, `build_dfa`, and `Scratch_Arena`) also explicitly guard against nil allocator procedures and return `.Memory` without crashing.
- **Intrusive `Scratch_Arena` (`gate.odin`):** Temporary scratch memory in `build_dfa` (8 KiB blocks), `refusal` (4 KiB blocks), and `sample` (4 KiB blocks) runs on a bump arena whose `Arena_Block` headers (`next`, `size`) are intrusive to each backing block. Growing the arena never allocates a side tracking array, and a backing OOM never leaks prior blocks or corrupts the bump cursor. `Gate` always wraps `Scratch_Arena` (never `Gate` inside `Scratch_Arena`) so `gate_failed` observes every backing failure and `spare` serves individual allocations.
- **Bounded scratch growth and fixed memory caps:** `Scratch` keeps its buffers warm across searches, but if any buffer grows past `KEEP_BYTES` (1 MiB), it is freed on return instead of retained. Compiled programs and linear visited sets are capped at `MAX_BYTES` (256 MiB on 64-bit, 64 MiB on 32-bit), counted ECMA structures at `COUNTED_BYTES` (32 MiB), and the backtracking stack at `MAX_STACK`.
- **Step budgets:** Callers can pass a `steps` limit to `search` to cap total backtracking retries and counting-automaton set-word work (0 uses the engine's built-in limits: `MAX_RETRIES`, `SEARCH_RESUMES`, `COUNTING_WORK`). When the limit runs out, `search` stops and returns `.Steps`. `scratch.spent` always reports how many steps were used (0 when a DFA answered alone), making it easy for higher-level engines like jq or JSONPath to charge a shared execution budget.

---

## Unicode Tables, `in_property`, and Sample Generation

Two smaller features live alongside the matcher because they share its private data:

- **Unicode property tables & `in_property`:** The package embeds compact little-endian tables generated from Unicode 17.0, Oniguruma 6.9.10, and ECMA-262 by `tools/generators/unicode_tables.py`. Code-point ranges are packed into 32-bit entries (`PROPERTY_RANGES`) and queried by `#force_inline` `in_table` (handling derived `TABLE_CLASS_WORD` and `TABLE_GCB_EXTEND` adjustments) with a branchless binary search. `in_property(name, r)` exposes this lookup as a `"contextless"` procedure so other packages (such as IDNA2008 domain validation) can reuse the exact same tables instead of shipping copies.
- **Pattern sampling (`sample`):** Given an ECMA pattern and a splitmix64 PRNG state (`^u64`), `sample` generates a valid UTF-8 candidate string (capped at `SAMPLE_MAX` = 4 KiB) that matches it, using a `Scratch_Arena` wrapped in a `Gate` for the temporary parse tree. JSON Schema uses this to build examples and counterexamples. It stays in `lib/base/regex` because it walks the private parser tree directly, and Odin dead-strips it from binaries that don't call it.

---

## Testing and Probes

Because regex bugs tend to hide in edge cases, invalid UTF-8, and allocation failures, the package is tested from several angles:

- **Dialect & rule tests (`lib/base/regex/test`):** Covers Oniguruma, ECMA-262, RFC 9485 I-Regexp, `in_property`, look-behind tuning, deep `.Call`/look-behind chains, DFA and prefilter parity (including invalid UTF-8 and exact-prefix boundary cases), counting and visited-set parity, step budgets, and `sample` round-trips.
- **Exhaustive OOM injection & zero-allocator checks:** Fails every allocation site one by one (both once and permanently) across result and scratch allocators in `compile`, `search`, and `sample`, verifies nil-allocator guards return `.Memory` without crashing, and runs with memory-leak tracking enabled.
- **Cross-target & x86 tier checks:** Verified across ARM64, x86-64 (including forced `.V2` and `.V3` tiers under Rosetta to confirm zero VEX leakage), Windows, RISC-V, and freestanding WebAssembly.
- **Probes (`bench/probes/regex`):** `stury-bench ab regex` tracks ECMA DFA hits and misses, jq span DFAs, SIMD head skipping, VM captures, backreferences, the counting automaton, Unicode classes, and DFA compilation.
