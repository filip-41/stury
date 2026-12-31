# Patterns and universal search

`sq` shares one pattern grammar across `match`, `matches()`, `~p{ ... }` literals, `for`/`join` destructuring, destructuring `let`, and `search(...)`.

---

## Pattern grammar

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
| `~r/pattern/flags` | String matching regular expression (anywhere unless anchored with `^`/`$`/`\A`/`\z`). Flags: `i` (case-fold), `m` (multiline `^`/`$`), `s` (`.` matches `\n`), `x` (extended whitespace/comments). Supports compile-time fragment interpolation `%{frag}`, `%{frag:name}`, and `%{frag:name:int\|float\|bool}`. | Named capture groups `(?<name>...)` and `%{frag:name[:type]}` bind directly in `match` arms |
| `~g/pattern/` / `~g{...}` / `~g#{...}#` | Whole string matching glob (`*`, `?`; raw forms allow `/` and leading `*`) | Nothing |
| `~p{ ... }` | Structural pattern value (wrapping any pattern above) | Captures when used in `search()` or `match` |
| `~peg{ ... }` / `~peg#{ ... }#` | Whole string matching a compile-once [PEG grammar](peg.md) | Top-level named fields (`k: e`, `k = lit`, `(?<k>...)`) in the entry rule bind directly in `match` arms |

> **Note:** Patterns inside `{ ... }` records check only the listed keys; extra keys are allowed even without `...rest`, and writing `...rest` collects those remaining members into an object binding.

---

## `match` expressions

`match` evaluates ordered arms from top to bottom and returns the body of the first arm whose pattern matches and whose optional `if` guard is truthy:

```sq
match input {
  absent -> "missing",
  absent or null -> "empty",
  { host: h, tls: absent } -> f"http://{h}",
  "dev" or "staging" -> "non-prod",
  "prod" or "production" -> "prod",
  { type: "svc", replicas: n } if n >= 3 -> f"ha ({n})",
  { type: "svc", replicas: n } -> f"single ({n})",
  ~r/^(?<year>[0-9]{4})-(?<month>[0-9]{2})/ -> f"{year}/{month}",
  ~g/err-*/ -> "error-code",
  [head, ...rest] -> { first: head, more: count(rest) },
  _ -> "other",
}
```

### `match` rules

- **Explicit `,` arm terminators:** Arms are separated by `,` (a trailing comma before `}` is optional), keeping multi-line arm bodies unambiguous.
- **Explicit `absent` matching:** `_` matches only present values and never silently swallows `absent`. Match missing values or omitted record keys explicitly with `absent -> ...`, `absent or null -> ...`, or `{ host: h, tls: absent } -> h` (which matches `{"host": "a"}` and does **not** match `{"host": "a", "tls": false}`).
- **Multi-pattern `or` arms:** Combine alternative patterns in a single arm with `or`:
  - `200 or 201 or 204 -> "ok",`
  - `{ status: "ok", value: v } or { result: v } -> v,` (every `or` alternative in an arm must bind the same set of variable names).
- **Guards (`if cond`):** Evaluated only if the arm's pattern matched, with all pattern and capture bindings in scope. If the guard is falsy (`false`, `null`, or `absent`), evaluation continues to the next arm.
- **Bare identifiers always bind:** Writing a bare identifier arm `pat -> ...` binds a new local variable named `pat` rather than comparing against an outer variable. To match against a `let`-bound pattern or grammar variable `pat`, use a guard (`x if matches(x, pat) -> ...`) or inline the pattern literal directly in the arm.
- **Exhaustiveness:** If no arm matches at runtime, `match` raises a runtime error (`no matching arm for absent` or `no matching arm in match expression`) unless a catch-all arm is present.

---

## `matches(subject, pattern)`

Use `matches(subject, pattern)` anywhere a boolean condition is needed (`where`, `if`, `assert`, `warn`). It accepts `~r/.../flags`, `~g/.../`, `~p{ ... }`, or [PEG grammars](peg.md) (`~peg{ ... }` / `~peg#{ ... }#`), including `~p{ absent }` and `~p{ key: absent }` for missing values/keys:

```sq
for s in input.services {
  where matches(s.name, ~g/api*/)
  where matches(s.team, ~r/^(core|data)$/)
  where matches(s, ~p{ team: "core", replicas: _ })
  yield s.name
}
```

Pattern and grammar values (`~r/.../`, `~g/.../`, `~p{ ... }`, `~peg{ ... }`) can also be bound to `let` variables or passed to `def` helpers:

```sq
let core_shape = ~p{ team: "core", replicas: _ };
[for s in input.services where matches(s, core_shape) { yield s.name }]
```

---

## Composable typed regex fragments

Inside `~r/.../` literals, compile-time `let`-bound regex fragments can be spliced and optionally captured with type coercion. Fragments expand once at compile time with no runtime template parsing:

| Form | Expands to | Runtime capture value |
| --- | --- | --- |
| `%{frag}` | `(?:<expanded_frag>)` (non-capturing) | None |
| `%{frag:name}` | `(?<name><expanded_frag>)` | `string` (or `null` in `captures` / `absent` in `match` if optional and unmatched) |
| `%{frag:name:int}` | `(?<name><expanded_frag>)` | `int` (strict base-10 signed 64-bit integer) |
| `%{frag:name:float}` | `(?<name><expanded_frag>)` | `float` (finite IEEE 754 float; `NaN`/`Inf` rejected) |
| `%{frag:name:bool}` | `(?<name><expanded_frag>)` | `bool` (`true`/`false`, case-insensitive) |

### Rules and escaping

- **Compile-time resolution:** `frag` must resolve in lexical scope (`let` binding) to a compile-time `~r/.../` literal. Unknown names, non-regex bindings, and unknown type tags are compile errors.
- **Transitive composition:** Fragments can reference earlier fragments (`a` → `b` → `c`), preserving flags and nested typed captures.
- **Escaping:** Write `\%{` inside `~r/.../` to match literal `%{`. Bare `%` not followed by `{` (such as `~r/100%/`) passes through unchanged.
- **Typed coercion on mismatch:** When a `:int`, `:float`, or `:bool` capture matches text that cannot parse as that type (or overflows a 64-bit integer / produces a non-finite float), the match fails cleanly. `match` falls through to the next arm, `matches()` returns `false`, and `search()` skips that hit.

### Examples

```sq
# Structured access-log parsing with typed captures and numeric filtering:
let ip     = ~r/\d{1,3}(?:\.\d{1,3}){3}/;
let verb   = ~r/GET|POST|PUT|DELETE/;
let path   = ~r/\/[^\s]*/;
let uint   = ~r/\d+/;
let flt    = ~r/\d+(?:\.\d+)?/;
let clf    = ~r/^%{ip:client} %{verb:method} %{path:url} %{uint:status:int} %{uint:bytes:int} %{flt:ms:float}ms$/m;

for m in search(input, clf) {
  where m.captures.status >= 500
  yield {
    client: m.captures.client,
    method: m.captures.method,
    url:    m.captures.url,
    status: m.captures.status,
    bytes:  m.captures.bytes,
    us:     m.captures.ms * 1000,
  }
}

# Typed capture binding directly in match arms (non-integers fall through cleanly):
let word = ~r/\w+/;
match input {
  ~r/^%{word:n:int}$/ -> n * 2,
  _ -> "not an integer",
}
```

---

## Universal `search(subject, pattern[, options])`

`search` returns a **Sequence** of match records over any string, `raw(doc)` slice, or arbitrary document tree (JSON, YAML, TOML, XML, HTML, CSV, etc.). `pattern` may be a regex (`~r/.../flags`), a glob (`~g/.../`), a structural pattern (`~p{ ... }`), a [PEG grammar](peg.md) (`~peg{ ... }` / `~peg#{ ... }#`), or a plain string (literal substring search).

### Match record shapes

| Pattern kind | Walks | Match record shape |
| --- | --- | --- |
| `~r/.../`, `~g/.../`, `~peg{...}`, literal string | Every string value (and/or key / comment per options) in pre-order across the document, or directly across a plain string. | `{ kind: "text", value, path, offset, length, captures }` (`path` is an array of keys/indices, `[]` for plain strings; `offset` and `length` are UTF-8 **codepoint** units; for `~peg`, `value` is the parsed value and `captures` mirrors `value` when it is an object, else `{}`). |
| `~p{ ... }` | Every node (and/or key per `scope`) in pre-order across the document tree. | `{ kind: "node", value, path, captures }` |

### Options object

Pass an optional 3rd argument object `{ ... }`; unknown option keys or invalid types raise a runtime error:

| Option | Type | Default | Effect |
| --- | --- | --- | --- |
| `scope` | `'values' \| 'keys' \| 'all'` | `'values'` | Controls whether search scans values only, object keys only, or both keys and values. |
| `max_matches` | non-negative `int` | unlimited | Stops scanning as soon as `max_matches` hits have been collected. |
| `overlap` | `bool` | `false` | Advances by 1 UTF-8 codepoint after each match instead of jumping past the match end, finding overlapping hits. |
| `comments` | `bool` | `false` | Also scans attached comment facts (`.@comment`) in document order during text searches. |
| `ignore_case` | `bool` | `false` | Enables ASCII case-insensitive matching for literal strings and globs, and adds the `i` flag for regexes. |
| `rule` | `string` | *(entry rule)* | Selects a specific entry rule when `pattern` is a `~peg{ ... }` grammar. |

Every search step honors `--max-steps`, `--max-memory`, and cancellation.

### Examples

```sq
# 1. Search string values across a YAML document:
for m in search(input, "core", { scope: "values" }) {
  yield { path: m.path, value: m.value }
}

# 2. Search object keys across a nested document:
for m in search(input, "team", { scope: "keys" }) {
  yield m.path
}

# 3. Structural tree search combining glob + regex + capture bindings:
for m in search(input, ~p{ team: "core", name: ~r/^(?<svc>api|web)$/ }) {
  yield { path: m.path, svc: m.captures.svc }
}

# 4. Search raw document source text with a multiline regex:
for m in search(raw(input), ~r/^#\s*(?<note>.+)$/m) {
  yield { note: m.captures.note, offset: m.offset }
}

# 5. Bounded case-insensitive literal substring search:
for m in search(input, "deprecated", { ignore_case: true, max_matches: 10 }) {
  yield { path: m.path, value: m.value }
}
```

---

## `raw()`, `text()`, and `loc()`

Three companion builtins bridge structured views, plain text, and source provenance:

- **`raw(v)`:** Returns the verbatim original source text slice for a document-backed node (for `raw(input)`, the entire source document bytes). Returns `absent` when no source bytes are attached. Passing `raw(input)` to `search(...)` scans the raw document text directly.
- **`text(v)`:** Extracts plain text content:
  - For a string: returns it as-is.
  - For XML/HTML markup elements: returns concatenated character data in document order.
  - For arrays or objects: concatenates scalar text leaves.
- **`loc([v])`:** Returns the source location object of tree-backed view `v` (defaults to `input`), or `null` for synthetic values without tree provenance:

```json
{
  "offset": 42,
  "length": 4,
  "line": 3,
  "column": 8,
  "format": "toml",
  "file": "playground/files/server.toml"
}
```

`line` and `column` are 1-based (the key is `column`, not `col`); `offset` and `length` are byte offsets. `file` is included when reading from a named file.

---

## See also

- [Parsing Expression Grammars (`~peg{ ... }`)](peg.md): PEG grammar cookbook and reference
- [Expressions, types, precedence, closures, modules, and embeds](expressions.md): `sq` syntax, precedence, and `~lang{...}` embeds
- [Standard library and builtin functions](builtins.md): `regex_match`, `regex_capture`, `regex_replace`, `matches`, `search`, `parse`, `raw`, `text`, and `loc`
