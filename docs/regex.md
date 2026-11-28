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

- **Two allocators on `compile`:** The first holds the finished `Regex` (usually an arena you free all at once when you're done with the pattern). The second is temporary scratch memory used while parsing and building automata, freed before `compile` returns.
- **One `Scratch` per thread:** `Scratch` holds the matcher's working buffers and is meant to be reused across searches. It is not thread-safe, so give each worker thread its own.
- **Optional automata:** `automaton = true` (the default) builds a fast one-pass DFA for yes/no matching. Pass `spans = true` when you also want fast match bounds (useful for jq `match`/`sub`/`scan`, unnecessary for JSON Schema boolean checks).

---

## Why Three Dialects?

Each standard stury implements specifies a different regex grammar, and subtle mismatches show up quickly in conformance suites:

- **`.Oniguruma`** matches jq 1.8.2 (`ONIG_SYNTAX_PERL_NT` over UTF-8). It supports jq's flags (`fold`, `extend`, `dotall`, `multiline`, `longest`, `not_empty`) as well as Oniguruma-specific features like multi-character case folds (`ß` matching `ss`), subroutine calls (`\g<...>`), callouts, absent operators (`(?~...)`), `\K`, and `\X` grapheme clusters. Syntax errors even reproduce Oniguruma's messages.
- **`.Ecma`** matches JavaScript's `RegExp` with the `u` flag, as JSON Schema requires. It takes no flags, uses ECMA's `\p{...}` property spellings (`gc`, `sc`, `scx`), evaluates look-behinds right-to-left, and enforces ECMA's rules for empty loop iterations.
- **`.I_Regexp` and `.I_Regexp_Anchored`** implement RFC 9485 for JSONPath `search()` and `match()`. I-Regexp is intentionally small and portable: `.` never matches `\r` or `\n`, `^` and `$` are ordinary literal characters, groups never capture, and only basic escapes plus Unicode general categories (`\p{L}`, `\p{Nd}`, etc.) are allowed. Rather than duplicating the compiler, stury validates the pattern strictly and translates it to Oniguruma (wrapped in `\A(?:...)\z` for the anchored variant).

---

## From Pattern to Bytecode

When you call `compile`, a pattern moves through a straightforward pipeline:

1. **Translate (I-Regexp only):** Validate against RFC 9485 and rewrite into Oniguruma syntax in scratch memory.
2. **Parse:** Turn the pattern into a syntax tree with bounded nesting depth so maliciously nested parentheses cannot blow the stack.
3. **Normalize:** Expand Oniguruma multi-character case folds, check `\g<...>` calls for infinite recursion, and verify that Oniguruma look-behinds have fixed character lengths.
4. **Emit bytecode:** Flatten the tree into a compact instruction list (`Inst`), noting whether the pattern uses advanced features like backreferences or subroutine calls.
5. **Find fast skip hints:** Look for a required literal prefix or a small set of starting bytes. For byte-set heads, precompute a `kernel.Byte_Set` SIMD lookup table so searches can jump straight to candidate positions.
6. **Build automata:** If the pattern fits within the build budgets, construct a compact one-pass DFA (and forward/backward span DFAs when `spans = true`). If an ECMA pattern has large counted repeats (`{m,n}`) that would blow up a plain DFA, build a specialized counting automaton instead.

---

## How `search` Picks an Engine

No single regex algorithm is best at everything: DFAs are blazingly fast and immune to catastrophic backtracking, but they cannot run backreferences or subroutine calls, and Oniguruma's own quirks (like its retry limit) have to be respected.

So `search` runs a **tiered fallback ladder** — always choosing the fastest engine guaranteed to give the exact same answer as a full reference match:

1. **ECMA boolean fast path:** When checking a JSON Schema pattern (`len(caps) == 0` with a DFA), `search` jumps straight into the DFA with almost no setup.
2. **SIMD prefiltering:** Whenever the search is waiting for a match to begin, literal heads scan with `strings.index` and byte-set heads scan with 64-byte SIMD (`kernel.index_set`). A neat trick keeps this UTF-8 safe: the SIMD byte set always includes all non-ASCII bytes (`0x80..0xFF`), so plain ASCII flies at memory bandwidth and any non-ASCII or malformed byte hands off cleanly to character-by-character stepping.
3. **One-pass DFAs:** Most real-world patterns are answered here without allocating a single byte during the search.
   - The compiled DFA header is kept compact (328 bytes on 64-bit) with a direct 128-entry ASCII table and binary-searched runs for non-ASCII characters.
   - Word boundaries (`\b`) and line anchors (`^`, `$`, `\Z`) are baked directly into five character classes in the transition table, and anchored ECMA patterns with leading look-aheads (`^(?=...)(?!...)`) compile into a single product DFA.
   - When `spans = true`, a forward pass finds where the first match ends and a short backward pass finds where it started. For whole-match captures (`len(caps) == 2`), that finishes the search on the spot; for sub-captures, it hands the backtracker a single exact starting position instead of scanning the whole string.
   - *A subtle Oniguruma rule:* Oniguruma aborts after 10 million backtracks, whereas a DFA would keep going and return an answer. To stay faithful to jq, Oniguruma searches only take the DFA when the pattern is proven not to hit that retry limit — either because it can run in linear time, or because the remaining input length is below a precomputed safe threshold (`safe_left`) checked in a single integer compare.
4. **ECMA counting automaton:** Patterns like `a{50,100}` are too big to unroll into a plain DFA, yet trivially linear if you track active repeat counts in bitsets. This tier handles them without exponential backtracking.
5. **Linear visited-set search:** If a pattern cannot use a DFA (for example, it needs sub-captures or complex assertions) but has no backreferences or subroutines, the matcher records every `(instruction, position)` pair it has already tried in a bitset. No state is ever explored twice, eliminating backtracking cliffs.
6. **Full backtracking VM:** Handles everything else — backreferences, conditional groups, recursive `\g<...>` calls (capped at nesting depth 20), callouts, absent operators (`(?~...)`), `\K`, `longest`/`not_empty` modes, and UAX #29 `\X` extended grapheme clusters.

---

## Memory Safety and Work Limits

Untrusted patterns and untrusted inputs are normal for both jq and JSON Schema, so safety is built into the core rather than bolted on:

- **Graceful out-of-memory handling:** During `compile` and `sample`, allocations pass through an internal `Gate` backed by a small stack spare buffer. If the caller's allocator fails mid-compile, the gate records the failure, serves tiny in-flight allocations from the spare buffer (freeing any old buffer on resize so non-arena scratch allocators never leak), and unwinds cleanly at the next check with `.Memory`.
- **Bounded scratch growth:** `Scratch` keeps its buffers warm across searches, but if a single huge search grows a buffer past 1 MiB, it frees that buffer on return instead of holding onto the memory forever.
- **Step budgets:** Callers can pass a `steps` limit to `search` to cap total backtracking retries and counting-automaton work. When the limit runs out, `search` stops and returns `.Steps`. `scratch.spent` always reports how many steps were used (0 when a DFA answered alone), making it easy for higher-level engines like jq or JSONPath to charge a shared execution budget.

---

## Unicode Tables, `in_property`, and Sample Generation

Two smaller features live alongside the matcher because they share its private data:

- **Unicode property tables & `in_property`:** The package embeds compact little-endian tables generated from Unicode 17.0, Oniguruma 6.9.10, and ECMA-262 by `tools/generators/unicode_tables.py`. Code-point ranges are packed into 32-bit entries and queried with a branchless binary search. `in_property(name, r)` exposes this lookup as a `"contextless"` procedure so other packages (such as IDNA2008 domain validation) can reuse the exact same tables instead of shipping copies.
- **Pattern sampling (`sample`):** Given an ECMA pattern and a PRNG state, `sample` generates a valid UTF-8 string that matches it. JSON Schema uses this to build examples and counterexamples. It stays in `lib/base/regex` because it walks the private parser tree directly, and Odin dead-strips it from binaries that don't call it.

---

## Testing and Benchmarks

Because regex bugs tend to hide in edge cases, invalid UTF-8, and allocation failures, the package is tested from several angles:

- **Dialect & rule tests (`lib/base/regex/test`):** Covers Oniguruma, ECMA-262, RFC 9485 I-Regexp, `in_property`, look-behind tuning, counting and visited-set parity, and `sample` round-trips.
- **Exhaustive OOM injection:** Fails every allocation site one by one (both once and permanently) across result and scratch allocators in `compile`, `search`, and `sample`, verified with memory-leak tracking enabled.
- **Cross-target & x86 tier checks:** Verified across ARM64, x86-64 (including forced `.V2` and `.V3` tiers under Rosetta to confirm zero VEX leakage), Windows, RISC-V, and freestanding WebAssembly.
- **Microbenchmarks (`bench/probes/regex`):** `stury-bench ab regex` tracks ECMA DFA hits and misses, jq span DFAs, SIMD head skipping, VM captures, backreferences, the counting automaton, Unicode classes, and DFA compilation.
