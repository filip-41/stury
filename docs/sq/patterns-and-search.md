# Patterns and Universal Search

`sq` uses one unified pattern grammar across `match`, `matches()`, `~p{ ... }` pattern literals, `for`/`join` destructuring, destructuring `let`, and universal `search(...)`.

---

## Unified pattern grammar

All pattern forms compile once with the program:

| Pattern | Matches | Binds |
| --- | --- | --- |
| `_` | Any non-`absent` value | Nothing (wildcard) |
| `absent` | `absent` (missing value / omitted object key) | Nothing |
| `name` | Any non-`absent` value | `name` to the matched value (preserving view provenance) |
| `null`, `true`, `false`, `42`, `-3.5`, `'text'` | Equal literal value (`==` semantics) | Nothing |
| `[p1, p2]` | Array of exact length 2 whose items match `p1`, `p2` | Bindings from `p1`, `p2` |
| `[head, ...rest]` / `[head, ..._]` | Array of length >= 1 | `head` to element 0; `rest` to remaining slice array (or ignored with `..._`) |
| `{ a: p1, b, 'k-1': p2 }` | Object containing keys `a`, `b`, `k-1` whose values match | `b` is shorthand for `b: b`; plus subpattern bindings |
| `{ a: p1, ...rest }` | Object containing key `a` | `rest` to an object of all remaining keys (or `..._` to ignore extras) |
| `~r/pattern/flags` | String matching Oniguruma regex (anywhere unless anchored with `^`/`$`/`\A`/`\z`). Flags: `i` (case-fold), `m` (multiline `^`/`$`), `s` (`.` matches `\n`), `x` (extended whitespace/comments). Supports compile-time fragment interpolation `%{frag}`, `%{frag:name}`, and `%{frag:name:int\|float\|bool}`. | Named capture groups `(?<name>...)` and `%{frag:name[:type]}` bind directly in `match` arms! |
| `~g/pattern/` | Whole string matching glob (`*`, `?`, `[...]`) | Nothing |
| `~p{ ... }` | Structural pattern value (wrapping any pattern above) | Captures when used in `search()` or `match` |
| `~peg{ ... }` / `~peg#{ ... }#` | Whole string matching a compile-once [PEG grammar](peg.md) | Top-level named fields (`k:expr`, `k = lit`) in the entry rule bind directly in `match` arms |

> **Note:** Patterns inside `{ ... }` records check only the listed keys unless closed or matched structurally; unnamed extra keys are allowed even without `...rest`, and writing `...rest` collects those remaining members into an object binding.

---

## `match` expressions

`match` evaluates ordered arms from top to bottom and returns the body of the first arm whose pattern matches and whose optional `if` guard is truthy:

```sq
match input {
  absent -> 'missing',
  absent or null -> 'empty',
  { host: h, tls: absent } -> f"http://{h}",
  'dev' or 'staging' -> 'non-prod',
  'prod' or 'production' -> 'prod',
  { type: 'svc', replicas: n } if n >= 3 -> f"ha ({n})",
  { type: 'svc', replicas: n } -> f"single ({n})",
  ~r/^(?<year>[0-9]{4})-(?<month>[0-9]{2})/ -> f"{year}/{month}",
  ~g/err-*/ -> 'error-code',
  [head, ...rest] -> { first: head, more: count(rest) },
  _ -> 'other',
}
```

### `match` rules

- **Explicit `,` arm terminators:** Every arm is separated by `,` (a trailing comma before `}` is optional). This keeps multi-line expressions inside arm bodies completely unambiguous.
- **Explicit `absent` matching:** `_` matches only present values and never silently swallows `absent`. Match missing values or omitted record keys explicitly with `absent -> ...`, `absent or null -> ...`, or `{ host: h, tls: absent } -> h` (which matches `{ "host": "a" }` and does **not** match `{ "host": "a", "tls": false }`). If a `match` subject is `absent` and no arm matches, `sq` raises a targeted runtime error suggesting an `absent -> ...` arm or `??`.
- **Multi-pattern `or` arms:** Combine alternative patterns in a single arm with `or`:
  - `200 or 201 or 204 -> 'ok',`
  - `{ status: 'ok', value: v } or { result: v } -> v,` (every `or` alternative in an arm must bind the same set of variable names).
- **Guards (`if cond`):** Evaluated only if the arm's pattern matched, with all pattern and regex capture bindings in scope. If the guard is falsy (`false`, `null`, or `absent`), evaluation continues to the next arm.
- **Bare identifiers always bind (pattern-shadowing warning):** Writing a bare identifier arm `pat -> ...` binds a new local variable named `pat` to the matched value rather than comparing against an outer variable. If an outer `let` bound `pat` to a pattern or grammar literal (`~r/.../`, `~g/.../`, `~p{...}`, or `~peg{...}`), `sq` emits a compile-time warning (unless `--sq-shadowing-keywords=disabled`) reminding you to match via a guard (`x if matches(x, pat) -> ...`) or inline the pattern literal directly in the arm.
- **Exhaustiveness:** If no arm matches at runtime, `match` raises a runtime error unless a catch-all arm (`_` for present values, or `absent or _`) is present.

---

## `matches(subject, pattern)`

Use `matches(subject, pattern)` anywhere a boolean condition is needed (`where`, `if`, `assert`, `warn`). It accepts `~r/.../flags`, `~g/.../`, `~p{ ... }`, or [PEG grammars](peg.md) (`~peg{ ... }` / `~peg#{ ... }#`), including `~p{ absent }` and `{ key: absent }` for missing values/keys. For `~peg` grammars, `matches()` checks a whole-string match without building a parse tree:

```sq
for s in input.services {
  where matches(s.name, ~g/api-*/)
  where matches(s.image, ~r/:v[0-9]+\.[0-9]+$/)
  where matches(s, ~p{ env: 'prod', replicas: _, tls: absent })
  yield s.name
}
```

Pattern and grammar values (`~r/.../`, `~g/.../`, `~p{ ... }`, `~peg{ ... }`) can also be bound to `let` variables or passed to `def` helpers:

```sq
let prod_shape = ~p{ env: ~g/prod-*/, image: ~r/:latest$/ };
let flagged = for s in input.services { where matches(s, prod_shape); yield s.name };
[flagged]
```

---

## Composable typed regex fragments

Inside `~r/.../` literals, compile-time `let`-bound regex fragments can be spliced and optionally captured with type coercion — Grok-style, validated and expanded once at compile time with zero runtime template parsing:

| Form | Expands to | Runtime capture value |
| --- | --- | --- |
| `%{frag}` | `(?:<expanded_frag>)` (non-capturing) | None |
| `%{frag:name}` | `(?<name><expanded_frag>)` | `string` (or `null` in `captures` / `absent` in `match` if optional and unmatched) |
| `%{frag:name:int}` | `(?<name><expanded_frag>)` | `int` (strict base-10 `i64`, optional leading `+`/`-`) |
| `%{frag:name:float}` | `(?<name><expanded_frag>)` | `float` (finite IEEE 754 `f64`; `NaN`/`Inf` rejected) |
| `%{frag:name:bool}` | `(?<name><expanded_frag>)` | `bool` (`true`/`false`, case-insensitive) |

### Rules and escaping

- **Compile-time resolution:** `frag` must resolve in lexical scope (top-level or block-level `let`) to a compile-time `~r/.../` literal. Unknown names, non-regex bindings, unknown type tags, and expanded patterns over 64 KiB are compile errors.
- **Transitive composition & flags:** Fragments can reference earlier fragments (`a` → `b` → `c`), preserving any inline flags (`i`, `m`, `s`, `x`) and nested typed captures.
- **Escaping:** Write `\%{` inside `~r/.../` to match literal `%{`. Bare `%` not followed by `{` (such as `~r/100%/`) passes through unchanged.
- **Typed coercion on mismatch:** When a participating `:int`, `:float`, or `:bool` capture matches text that cannot parse as that type (or overflows `i64` / produces non-finite `f64`), the match is treated as non-matching — `match` falls through to the next arm, `matches()` returns `false`, and `search()` skips that match. Unmatched optional groups such as `(?::%{uint:port:int})?` remain `null` in `captures` (and `absent` in `match` arms).

### Examples

```sq
# Structured access-log parsing with typed captures and numeric filtering:
let ip     = ~r/\d{1,3}(?:\.\d{1,3}){3}/;
let verb   = ~r/GET|POST|PUT|DELETE/;
let path   = ~r/\/[^\s]*/;
let uint   = ~r/\d+/;
let flt    = ~r/\d+(?:\.\d+)?/;
let clf    = ~r/^%{ip:client} %{verb:method} %{path:url} %{uint:status:int} %{uint:bytes:int} %{flt:ms:float}ms$/m;

for m in search(raw(input), clf) {
  where m.captures.status >= 500
  yield {
    client: m.captures.client,
    method: m.captures.method,
    url:    m.captures.url,
    status: m.captures.status,
    bytes:  m.captures.bytes,
    us:     m.captures.ms * 1000,
    line:   m.loc.line,
  }
}

# Typed capture binding directly in match arms (non-integers fall through cleanly):
let word = ~r/\w+/;
match input {
  ~r/^%{word:n:int}$/ -> n * 2,
  _ -> 'not an integer',
}
```

---

## Universal `search(subject, pattern[, options])`

`search` returns a lazy **Sequence** of match records over any string, raw source slice, or arbitrary document tree (JSON, YAML, TOML, XML, HTML, CSV, etc.). `pattern` may be a regex (`~r/.../flags`), a glob (`~g/.../`), a structural pattern (`~p{ ... }`), a [PEG grammar](peg.md) (`~peg{ ... }` / `~peg#{ ... }#`), or a plain string (literal substring search).

### Search scopes

| Scope | Default for | Walks | Match record shape |
| --- | --- | --- | --- |
| `'text'` | `~r/.../`, `~g/.../`, `~peg{...}`, literal string | On a string: leftmost non-overlapping matches (whole string for globs). On a document tree: every string scalar leaf in document order. | `{ kind: 'text', value, node, path, offset, length, captures, loc }` (on a plain string: `node` and `path` are omitted). `offset` and `length` are UTF-8 **codepoint** units. For `~peg`, `value` is the parsed document value and `captures` mirrors its top-level keys if it is an object (else `{}`). |
| `'tree'` | `~p{ ... }` | Every node in pre-order across the document tree (including strings structurally when `{ scope: 'tree' }` is passed). | `{ kind: 'node', value, path, captures, loc }` |
| `'source'` | `search(raw(doc), ...)` or `{ scope: 'source' }` | Raw source bytes directly, with exact byte offsets and 1-based line/column `loc`. | `{ kind: 'text', value, offset, length, captures, loc }` |

### Options object

Pass an optional 3rd argument object `{ ... }`; unknown option keys or invalid types raise a runtime error:

| Option | Type | Default | Effect |
| --- | --- | --- | --- |
| `scope` | `'text' \| 'source' \| 'tree'` | inferred from pattern | Overrides which scan mode runs. |
| `max_matches` | non-negative `int` | unlimited | Stops scanning immediately after emitting `max_matches` hits. |
| `overlap` | `bool` | `false` | Advances by 1 UTF-8 codepoint after each match instead of jumping past the match end, finding overlapping hits. |
| `comments` | `bool` | `false` | In `'text'` tree scans, also scans comment facts (`.@comment`, `.@comment_inline`, `.@comment_foot`) in document order. |
| `ignore_case` | `bool` | `false` | Enables case-insensitive matching for literal strings, globs, and regexes without an `i` flag. |

Every search step debits `--max-steps` and honors cancellation. `search()` streams matches lazily over runtime sequences; passing `{ rule: '%skip' }` for a `~peg` grammar is rejected.

### Examples

```sq
# 1. Search string leaves AND comments across a YAML/JSONC/TOML document:
for m in search(input, ~r/TODO:\s*(?<owner>\w+)/, { comments: true }) {
  yield { owner: m.captures.owner, path: m.path, line: m.loc?.line }
}

# 2. Structural tree search combining glob + regex + capture bindings:
for m in search(input, ~p{ env: ~g/prod-*/, image: ~r/:(?<tag>latest|dev)$/ }) {
  yield { path: m.path, name: m.value.name, bad_tag: m.captures.tag }
}

# 3. Raw source scan with exact source line/column locations:
for m in search(raw(input), ~r/^##\s+(?<heading>.+)$/m) {
  yield { heading: m.captures.heading, line: m.loc.line, col: m.loc.column }
}

# 4. Bounded case-insensitive literal substring search:
for m in search(input, 'deprecated', { ignore_case: true, max_matches: 10 }) {
  yield { path: m.path, value: m.value }
}
```

---

## `raw()`, `text()`, and `loc()`

Three companion builtins bridge structured views, plain text, and source provenance:

- **`raw(v)`:** Returns the verbatim original source text slice for a document-backed view (e.g. raw YAML block, TOML value, or whole file for `raw(input)`). Returns `absent` for synthetic/computed values or binary formats. Passing `raw(doc)` to `search(...)` automatically scans in source mode with accurate line/column provenance.
- **`text(v)`:** Extracts plain text content:
  - For a string: returns it as-is.
  - For XML/HTML markup elements: returns concatenated character data in document order.
  - For arrays or objects: concatenates scalar text leaves joined by `\n`.
- **`loc([v])`:** Returns the source location object of view `v` (defaults to `input`), or `absent` for synthetic values without origin:

```json
{
  "offset": 42,
  "line": 4,
  "column": 11,
  "format": "yaml",
  "file": "docs/demo/files/services.yaml"
}
```

Text formats include 1-based `line` and `column` (the key is `column`, not `col`); root nodes start after leading skipped whitespace or comments (`%skip` in `~peg`, matching JSON/YAML/TOML), while `raw(root)` covers the full input span. Synthetic values without an input span (including `k = lit` constants in `~peg`) return `absent` from `loc()`. Binary formats (CBOR, MessagePack, `.bstury`) include byte `offset` and omit `line`/`column`. `file` is included when reading from a named file.
