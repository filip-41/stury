# Design Decisions

This document records the settled language design choices in `sq` and the rationale behind each one. Recording them explicitly keeps the grammar, diagnostics, and documentation consistent as `sq` evolves.

---

## 1. Explicit `()` required on function calls

**Decision:** Every function call — standalone or on the right side of `|` — must include explicit parentheses: `x | count()`, `s | trim() | lower()`, never `x | count` or `s | trim`.

**Rationale:**
- **Eliminates variable-vs-call ambiguity:** Bare identifiers always denote lexical variables or host bindings (`input`, `inputs`, `args`, `sources`). If `x | count` could invoke a zero-extra-argument function, shadowing `count` with a local variable would silently change meaning or require complex resolution rules.
- **Uniform syntax everywhere:** A call looks identical whether written prefix (`trim(s)`), piped (`s | trim()`), or with extra arguments (`s | replace('a', 'b')`).
- **Clear room for postfix pipe RHS:** Because bare names are never calls, postfix pipe steps (`lhs | .field`, `lhs | [0]`, `lhs | [*]`) parse cleanly without colliding with function names.

---

## 2. Explicit `,` arm terminators and `or` (not `|`) in `match`

**Decision:** `match` arms are separated by explicit `,` terminators (trailing comma optional before `}`), and multi-pattern arms combine alternatives with `or`:

```sq
match status {
  200 or 201 or 204 -> 'ok',
  400 or 422 -> 'client_error',
  _ -> 'other',
}
```

**Rationale:**
- **No collision with `|` pipe:** Using `|` for pattern alternation would conflict visually and syntactically with `sq`'s data-first pipe operator inside arm bodies and guards. `or` already expresses logical disjunction everywhere else in `sq`.
- **No whitespace fragility:** Requiring `,` between arms allows arm bodies to span multiple lines, contain chained `|` pipes, or contain nested `for`/`match` expressions without newline-sensitive heuristics.

---

## 3. Sequence auto-map on `lhs | fn(...)` and `def ... with { @accepts }`

**Decision:**
- When `lhs` has static category **Sequence** and `fn` expects a single **Value** in its first parameter, `lhs | fn(a, b)` automatically maps `fn(_, a, b)` element-wise over `lhs`, omitting any `absent` results and producing a **Sequence**. When `fn` accepts a **Sequence** in its first parameter (such as `count`, `sum`, `distinct`, `str_join`, or a `def` declared `with { @accepts: sequence }` / `with { @accepts: both }`), `lhs` is passed whole.
- On `def`, an optional `with { @accepts: value | sequence | both }` clause (reusing `sq`'s `with { @key: val }` metadata syntax with bare mode atoms — **not** strings) declares first-parameter acceptance explicitly and enables static Value/Sequence overloading:

```sq
def biggest(x)  with { @accepts: value }    = max(x);
def biggest(xs) with { @accepts: sequence } = max(xs);
def pass(x)     with { @accepts: both }     = x;
```

- **Default is always explicit `value`:** Omitting `with` is always equivalent to `with { @accepts: value }` — there is no body-based mode inference. Any unannotated `def f(x) = ...;` accepts a single Value and auto-maps element-wise under `seq | f()`.
- **Closed bare atoms, not strings:** `@accepts` takes `value`, `sequence`, or `both` without quotes because the set of modes is closed at the language level; string literals imply open-ended text and are rejected.
- **Static overloading:** Defining both `value` (explicit or default) and `sequence` overloads resolves statically at compile time from the first argument's category (`seq | f()` picks `sequence`, `val | f()` picks `value`). Mixing `both` with a `value`/`sequence` overload, or duplicating the same mode, is a compile error.

**Rationale:**
- **Sequences are always intentional:** Unlike `jq`, `sq` never turns a single array into a stream implicitly — a Sequence only exists because the author wrote `[*]`, `for ... yield`, `inputs`, `search(...)`, or `zip(...)`.
- **Zero surprise on polymorphic wrappers:** Defaulting unannotated `def`s to `value` means `def row_max(x) = max(x);` behaves predictably (`[[1, 9], [2, 3]][*] | row_max()` maps per row -> `9, 3`), while opting into `with { @accepts: sequence }` or `with { @accepts: both }` makes whole-sequence consumption explicit at the declaration site.

---

## 4. Contextual keywords and deterministic shadowing diagnostics

**Decision:**
- Clause, ordering, and update/check verb words (`order`, `limit`, `offset`, `set`, `drop`, `rename`, `insert`, `append`, `prepend`, `move`, `merge`, `assert`, `warn`, `before`, `after`, `by`, `into`, `on`, `asc`, `desc`, `nulls`) are contextual so they remain usable as field names (`.order`, `{ limit: 10 }`) and ordinary variables outside clause-head positions.
- `first` and `last` are **standard prelude builtins** (which are also accepted positionally after `nulls` in `order by ... nulls first|last`). Because they are builtins, `let first = 1;` and `let last = 2;` trigger the builtin-shadowing diagnostic under `warn`/`enforce`/`strict-enforce` rather than being silent contextual keywords.
- Host bindings (`input`, `inputs`, `args`, `sources`) can never be shadowed.
- Shadowing a prelude builtin (e.g. `let count = 5;`, `def f(count) = count;`) or contextual keyword is controlled by a 4-level policy via `--sq-shadowing-keywords <mode>` (CLI) or `sq_shadowing_keywords = "<mode>"` under `[defaults]` in `stury.toml`, with diagnostics pointing directly at the binding's identifier token:
  - `warn` (default): silent on contextual keywords, emits a deterministic warning on shadowing builtins and when a `match` arm bare identifier shadows a `let`-bound pattern or grammar literal (`~r/.../`, `~g/.../`, `~p{...}`, `~peg{...}`).
  - `disabled`: silent on all shadows and `match` pattern-binding warnings.
  - `enforce`: silent on contextual keywords, compile error (exit `3`) on shadowing builtins.
  - `strict-enforce`: compile error (exit `3`) on shadowing both builtins and contextual keywords.
- **Calling** a shadowed builtin name (`count(xs)`) is always a compile-time error in all 4 modes (including `disabled`).

**Rationale:**
- Real-world configs and datasets constantly have keys named `order`, `limit`, `offset`, `set`, `merge`, `first`, `last`, or `count`. Making clause verbs contextual — and keeping contextual keywords silent by default — avoids painful quoting or noisy warnings on everyday names.
- Emitting a warning on builtin shadowing by default (and when a bare `match` arm identifier accidentally shadows an outer pattern literal instead of matching it) — and rejecting any call to a shadowed builtin — prevents subtle bugs where an author expects a builtin or pattern but bound a local variable of the same name, while `enforce` and `strict-enforce` let teams tighten shadowing discipline in CI.

---

## 5. Option B `insert` syntax (uniform with `move` and `with`)

**Decision:** `update` blocks use value/entry-first `insert` syntax:
- Arrays: `insert <val> before|after <arr[i]>`
- Objects: `insert <key> = <val> before|after <obj.k>`

**Rationale:**
- **Reads like English and matches `move`:** `move target before anchor` and `insert value before anchor` both put *what is being placed* first and *the relative anchor* (`before|after <anchor>`) second.
- **Unambiguous object key + value:** Putting `<key> = <val>` before `before|after <obj.k>` separates the new member's key and value cleanly from the existing anchor path, avoiding confusion over whether the lvalue names the anchor or the new key.

---

## 6. Strict `absent` vs `null` third state + `??` coalescing

**Decision:** Missing members, out-of-range indices, missing facts/attributes, `first([])`, failed `try_*`, omitted `if` `else`, unmatched `break`, and unmatched `left_join` right-hand bindings produce `absent`, which is distinct from `null`. `??` coalesces both `null` and `absent`, and never coalesces `false`, `0`, or `""`. In `match` and `~p{ ... }` patterns, `_` matches only present values (never silently swallowing `absent`), while the explicit `absent` pattern matches `absent` directly (`absent -> ...`, `absent or null -> ...`, `{ host: h, tls: absent } -> h`).

**Rationale:**
- **Config files care about missing vs explicit `null`:** In JSON/YAML/TOML patches and schema checks, `{ "timeout": null }` (explicitly cleared) means something different from `{}` (unspecified / inherit default). Collapsing missing keys into `null` makes that distinction impossible to preserve cleanly in object construction (`{ k: x }` omits `absent` but keeps `null`), `update` (`set x = absent` is a no-op), and `check` (`present(x)`).
- **Safer arithmetic and interpolation:** Allowing `absent` to silently become `null` or `0` in arithmetic hides typos in field names. Failing loudly on `absent` in arithmetic/interpolation while offering concise `??` recovery catches typos immediately.

---

## 7. Optional header `where <cond>` before `{` on `for` and `group`

**Decision:** Every `for` block (expression, `update`, and `check`) and every `group` block (standalone or nested) accepts one uniform optional `where <cond>` immediately before `{`:

```sq
for r in input.items where r.active { yield r.id }
group r in input by k = r.k into rows where count(rows) > 1 { yield { k, n: count(rows) } }
update { for s in input.services where s.env == 'prod' { set s.tls = true } }
check  { for s in input.services where s.env == 'prod' { assert s.replicas >= 2 } }
```

Bare `where <cond>` clauses inside `{ ... }` remain valid and compose cleanly with a header `where` (the header `where` simply prepends a leading `.Where` clause before body clauses, preserving identical evaluation and scan/Parquet predicate pushdown). Meanwhile, `with { @... }` remains strictly reserved for metadata and annotations (`expr with { @comment: ... }`, `def f(x) with { @accepts: ... }`), never control-flow filtering.

**Rationale:**
- **One rule everywhere:** Putting `where <cond>` right before `{` on every `for` and `group` keeps simple filters concise and readable without introducing a separate keyword or special-case syntax for `HAVING`.
- **Multi-stage pipelines still read top-to-bottom:** Keeping body `where` clauses lets authors filter after `let` bindings or `left_join` clauses naturally inside `{ ... }`, while composing cleanly with a leading header `where`.
- **Clear separation of concerns:** Keeping `with { @... }` solely for metadata/annotations avoids overloading one keyword across unrelated concepts.

---

## 8. Ordered-choice PEG bytecode VM with explicit tree constructors

**Decision:** User-defined [PEG grammars](peg.md) (`~peg{ ... }` and raw `~peg#{ ... }#` / `~peg##{ ... }##`) compile once to an immutable ordered-choice bytecode program executed by an iterative VM with explicit call/choice stacks and bounded selective memoization. At compile time, `sq` statically rejects direct and mutual left recursion as well as nullable repetitions (`e*`, `e+`, `e{m,}`). Tree construction uses explicit `{ ... }` (objects), `@[ ... ]` (arrays), and `< ... >` (atomic text spans), keeping `[ ... ]` unconditionally a character class everywhere. `parse()` materializes results as native `tape.Document` values (`format: "peg"`) with real source `loc()` spans and origin propagation.

**Rationale:**
- **Predictable, bounded execution:** An iterative bytecode VM with static left-recursion and empty-loop rejection prevents stack overflows on deeply nested inputs and infinite zero-width loops, while bounded memoization and full `--max-steps` / `--max-depth` / `--max-memory` / `--max-nodes` integration keep untrusted inputs safe.
- **No syntax ambiguity:** Separating `@[ ... ]` array constructors from `[ ... ]` character classes eliminates context-sensitive parsing inside the grammar DSL, and explicit constructors avoid noisy parse trees cluttered with punctuation tokens.
- **Native tape integration:** Materializing PEG output as a standard `tape.Document` (without changing core tape node layout) lets parsed custom formats flow directly into `for`, `group`, `join`, `match`, `~p{ ... }`, `loc()`, `raw()`, `check { assert on ... }`, and `--to json/yaml/toml/csv/parquet` with no format-specific special cases.

---

## 9. Deliberate non-features

Certain features from general-purpose scripting languages are intentionally excluded from `sq`:

- **No walrus operator (`:=`):** Assignment-inside-expression syntax blurs expression evaluation order and obscures scope boundaries. `sq` uses explicit `let` clauses (including destructuring `let`) at top level, directly inside `check { ... }` blocks, and inside `for`, `group`, `update for`, and `check for` blocks.
- **Inline object types and raw hash embeds:** Type annotations accept inline object shapes (`input: { services: [Svc] };`, nested `{ env: string, tags?: { [string]: string } }`, open `{ id: int, ... }`) without needing throwaway `shape` names, and embedded `~sq` literals support repeated `#` raw delimiters (`~sq#{ ... }#`, `~sq##{ ... }##`, etc.) when the body contains `}#`.
- **No `*args` / `**kwargs` variadic parameter lists on `def`:** User-defined functions take fixed positional parameters. Optional named settings belong in a plain options object (just like `search(subject, pattern, { comments: true, max_matches: 10 })`), which stays self-documenting and statically checkable without runtime keyword-argument machinery.
- **No `return` keyword:** `sq` is expression-oriented. `def` bodies are single expressions (using `if`/`match`/`for` directly), and loops terminate explicitly with `yield` (streaming a Sequence) or `break` (early-stopping to a single Value). Keeping `yield` and `break` as the only flow terminals makes Value vs Sequence categories statically decidable everywhere.
