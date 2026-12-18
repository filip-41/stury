# Expressions, Values, and Pipes

`sq` is statically checked before evaluation. Understanding its two expression categories (**Value** vs **Sequence**), its three-state missingness model (**present**, **`null`**, **`absent`**), and its data-first pipe (`|`) makes the rest of the language predictable.

---

## Value kinds and views

Every runtime **Value** has one of twelve kinds (`type(v)` returns the name in parentheses):

- `absent` (`"absent"`): missing member, out-of-range index, missing scalar fact/attribute, `first([])`/`last([])`, failed `try_*`, omitted `if ... else`, unmatched `break`, or unmatched `left_join` right-side binding.
- `null` (`"null"`)
- `bool` (`"boolean"`): `true` or `false`
- `int` / `float` (`"number"`): integer literals stay exact (`i64` / exact integers); fractional or exponent literals are IEEE 754 `f64`.
- `string` (`"string"`): UTF-8 text.
- `bytes` (`"bytes"`): native binary payloads from CBOR, MessagePack, YAML `!!binary`, Arrow, or Parquet.
- Temporal values (`"date"`, `"time"`, `"datetime"`): native calendar dates, local times, and timestamps from TOML, YAML, Parquet, XLSX/ODS, or `to_date`/`to_time`/`to_datetime`.
- `array` (`"array"`), `object` (`"object"`).
- `pattern` (`"pattern"`): opaque compiled handle from `~r/.../` (with optional compile-time fragment composition `%{frag:name[:int|float|bool]}`), `~g/.../`, or `~p{ ... }` (cannot be serialized to JSON or stored inside output containers).

Values read from input documents remain **views** carrying their source span, origin document, format, and attached facts until transformed into computed values or stripped with `plain(v)`. Accessors, `for`, `let`, `def`, `group`, `if`, `??`, `with`, `first`, `last`, `min`, `max`, and identity conversions preserve view provenance and facts.

---

## Values vs Sequences

Every expression has a static category checked at compile time: **Value** or **Sequence**.

| Produces a **Sequence** | Consumes a **Sequence** |
| --- | --- |
| Projection `arr[*]` | `for pat in seq { ... }` / `group pat in seq ...` |
| `for ... { ...; yield expr }` | `yield seq` (flattens) |
| `group ... { ...; yield expr }` | Data-first pipe `seq \| ...` (reduces or auto-maps) |
| Host binding `inputs` | Sole array literal slot `[seq]` or array spread `[a, ...seq, b]` |
| `search(subject, pat[, opts])`, `zip(a, b, ...)` | Sequence-accepting builtins (`count`, `sum`, `avg`, `min`, `max`, `first`, `last`, `collect`, `any`, `all`, `str_join`, `distinct`, `sort`, `reverse`, `flatten`, `chunk`, `union`, `intersect`, `except`, statistics) |
| `let s = seq;` (lazy sequence alias) | Polymorphic `def` parameters used in sequence positions |

Using a **Sequence** where a single **Value** is required — arithmetic operands, comparisons, object field values (`{ k: seq }`), `if`/`match` branches, `with` bases, or `limit`/`offset` — is a **compile-time error** (exit `3`). Wrap a sequence in `[seq]` or `collect(seq)` to materialize it as an array Value, or reduce it with `first(seq)`, `count(seq)`, `sum(seq)`, etc.

At the top level of a program, a **Sequence** streams each emitted value as a separate output, and a top-level `absent` emits nothing.

---

## `absent` vs `null`

`sq` keeps missing data (`absent`) distinct from an explicit `null` value. The table below summarizes how both propagate across every language construct:

| Construct | With `absent` | With `null` |
| --- | --- | --- |
| `x.field` / `x?.field` | `absent` | `absent` |
| `x[i]` / `x?[i]` (missing key / OOB) | `absent` | `absent` |
| `x ?? fallback` | evaluates `fallback` | evaluates `fallback` |
| `present(x)` | `false` | `true` |
| `is_empty(x)` | `true` | `true` |
| `x == absent` / `x == null` | `true` / `false` | `false` / `true` |
| `match x { absent -> ..., _ -> ... }` | matches `absent` arm (`_` never swallows `absent`) | matches `null` or `_` arm |
| `x < y`, `<=`, `>`, `>=` | `false` | `false` |
| `x in arr` / `v in null` | `false` | `null in arr` searches; `v in null` is `false` |
| `x same y` / `x is y` | **runtime error** | compares normally |
| Conditions (`if`, `where`, `and`, `or`, `not`) | falsy (`false`) | falsy (`false`) |
| Arithmetic (`+`, `-`, `*`, `/`, `%`, unary `-`) | **runtime error** | propagates `null` |
| Object entry `{ a: x }` | **entry omitted** (does not overwrite earlier `a`) | `{ "a": null }` |
| Array literal `[x]` | **runtime error** | `[null]` |
| String interpolation `f"{x}"` | **runtime error** | `"null"` |
| `with { @comment: x }` | **entry skipped** | clears / sets per fact rules |
| `absent with { ... }` | evaluates entries for errors, stays `absent` | annotates `null` |
| `yield x` | **omitted** from sequence | emits `null` |
| `break x` | **continues** loop | stops loop and returns `null` |
| Top-level program result | emits **nothing** | emits `null` |
| `to_int(x)` (strict conversions) | **runtime error** | **runtime error** |
| `try_int(x)` (fallible conversions) | `absent` | `absent` |
| `set target = x` (in `update`) | **no-op** | sets target to `null` |
| Ordinary scalar builtin `fn(x)` | **runtime error** | errors unless builtin accepts `null` |

> **Tip:** Conditions in `sq` are strictly two-valued: `true` is truthy, `false`/`null`/`absent` are falsy, and any other value (such as `0` or `""`) in a condition position is a runtime error. Write `n != 0` or `not is_empty(s)` explicitly.

---

## Safe accessors, indexing, and slices

Accessors must attach directly after their dot (`.field`, `?.field`, `.@fact`, `.&attr`; `a. field` is a syntax error). Any keyword is valid after `.` and in object-key positions (`.order`, `.set`, `{ drop: true }`).

- **Member access:** `obj.field` returns a view or `absent` when the key is missing or `obj` is `null`/`absent`, and errors on non-objects (e.g. numbers or arrays). `obj?.field` returns `absent` on any non-object instead of erroring.
- **Indexing:** `x[k]` reads a string key on an object or a 0-based/negative integer index on an array (`absent` when missing or out of bounds). `x?[k]` suppresses wrong-type errors and returns `absent`.
- **Slicing:** `x[lo:hi]` (and `x?[lo:hi]`) defaults `lo` to `0` and `hi` to the container length, supports negative indices from the end, clamps bounds to `[0, len]`, and yields an empty container when `lo >= hi`. Slices preserve container kind:
  - **Arrays** slice elements (`[10, 20, 30, 40][1:3]` -> `[20, 30]`).
  - **Strings** slice **UTF-8 codepoints** without splitting multi-byte sequences (`'héllo'[0:2]` -> `'hé'`).
  - **Bytes** slice raw bytes.
- **Projection:** `arr[*]` produces a lazy Sequence of elements (`null` and `absent` produce an empty sequence; non-array values error). Postfix chains on a sequence apply element-wise and skip `absent`:

```sq
# Slice the first ten users, project emails, omitting users without an email
input.users[:10][*].email
```

---

## Strings and interpolation

`sq` provides three string forms:

1. **Raw single-quoted `'...'`:** verbatim bytes with no backslash escapes; double single quotes `''` produce a literal `'`. Ideal for paths, regexes, and SQL/shell snippets (`'C:\data\file.csv'`, `'it''s ok'`).
2. **Escaped double-quoted `"..."`:** JSON string escapes (`\"`, `\\`, `\/`, `\b`, `\f`, `\n`, `\r`, `\t`, `\uXXXX` with UTF-16 surrogate pairs).
3. **Interpolated `f"..."` and `f'...'`:** embed arbitrary single-value expressions inside `{expr}`; double braces `{{` and `}}` escape literal braces. `f"..."` honors JSON escapes while `f'...'` keeps literal backslashes (`''` for `'`).

```sq
let host = 'api.example';
let port = 8443;
f"https://{host}:{port}/health"   # "https://api.example:8443/health"
f'pattern={{a}}'                  # "pattern={a}"
```

Interpolated expressions must produce scalar values (`absent`, arrays, and objects error unless converted with `to_string(...)` or coalesced with `??`).

---

## Constructors, operators, and precedence

- **Arrays:** `[1, 2, ...more, 3]`. Spread `...expr` accepts any array or Sequence. A sole sequence slot `[seq]` collects `seq` into an array.
- **Objects:** `{ key: val, 'quoted-key': val, [computed_key]: val, shorthand, obj.field, ...other_obj }`. Trailing commas are allowed. `absent` entries are omitted without overwriting an earlier key with the same name.
- **Arithmetic (`+ - * / %`, unary `-`):** `+` adds numbers, concatenates two strings, concatenates two byte values, or concatenates two arrays. `null` propagates; `absent` errors.
- **Membership (`in`, `not in`):** checks whether the left operand matches an element of the right-hand array by `==` equality.
- **Logical (`not`, `and`, `or`):** short-circuiting boolean operators.
- **Conditional:** `if cond then a else b` (or `if cond then a`, which yields `absent` when `cond` is falsy). Parenthesize `if` when used inside a larger operand expression.

### Operator precedence (highest to lowest)

| Precedence | Operators | Associativity |
| --- | --- | --- |
| Primary | literals, `[...]`, `{...}`, `(expr)`, identifiers, calls, `for`, `group`, `match` | — |
| Postfix | `.field`, `?.field`, `.@fact`, `.&attr`, `[i]`, `?[i]`, `[lo:hi]`, `?[lo:hi]`, `[*]` | left |
| Unary | `-` | right |
| Multiplicative | `*`, `/`, `%` | left |
| Additive | `+`, `-` | left |
| Coalesce | `??` | left |
| Pipe & fact annotation | `\|`, `with { ... }` | left |
| Comparisons | `==`, `!=`, `<`, `<=`, `>`, `>=`, `in`, `not in`, `same`, `is` | non-associative |
| Logical NOT | `not` | right |
| Logical AND | `and` (short-circuit) | left |
| Logical OR | `or` (short-circuit) | left |
| Conditional | `if cond then a [else b]` | right |

Because `??` binds tighter than `|` and `with { ... }` (which share the same left-associative precedence level), and both bind tighter than comparisons, pipelines and fact annotations chain naturally in either order without extra parentheses:

```sq
input.name ?? 'anon' | trim() | lower() == 'core'
input.port ?? 8080 | to_string() with { @style: 'double' }
input with { @comment: 'a' } | .@comment                    # ["a"]
input.name | trim() with { @comment: 'a' } | .@comment      # ["a"] (use first(...) for "a")
```

---

## Three-way equality: `==`, `same`, `is`

`sq` distinguishes semantic equality, lossless fidelity equality, and view identity:

| Operator | What it compares | `absent` behavior |
| --- | --- | --- |
| `==` / `!=` | Semantic/key equality, ignoring facts, source spans, and member order. Numbers compare mathematically (`1 == 1.0`). Temporal values compare by chronological instant within the same temporal kind. | `absent == absent` is `true`; `absent == null` is `false`. |
| `same` | Semantic values **plus** all attached facts and attributes, object member order, duplicate members, markup content order, and fact order (ignoring source spans and layout trivia). | **Runtime error** on `absent`. |
| `is` | View identity: `true` only when both operands are views pointing to the exact same source node, document, or overlay origin. Synthetic values always return `false`. | **Runtime error** on `absent`. |

---

## Data-first pipe (`|`)

The pipe operator `lhs | rhs` feeds the left expression left-to-right into the right step. It supports three forms:

### 1. Function call RHS (explicit `()` required)

`lhs | fn(a, b)` desugars to `fn(lhs, a, b)`. Explicit parentheses are always required — write `x | count()`, not `x | count` (see [Design Decisions](design-decisions.md#explicit--on-function-calls)):

```sq
input.title | trim() | lower() | replace(' ', '-')
```

### 2. Postfix RHS

When the right side of `|` is a postfix accessor (`.field`, `?.field`, `[i]`, `?[i]`, `[lo:hi]`, `[*]`, `.@fact`, `.&attr`), it applies directly to the piped value without requiring parentheses around the left pipeline:

```sq
input.payload | decode('json') | .items | [0] | .name
input.raw_csv | decode('csv') | [*] | .email | distinct()
```

### 3. Sequence auto-map

When the left side of `|` is a **Sequence**:

- If the right-hand function **accepts a Sequence** in its first parameter (aggregates like `count()`, `sum()`, `avg()`, `distinct()`, `sort()`, `collect()`, `str_join()`, or a `def` declared `with { @accepts: sequence }` or `with { @accepts: both }`), the entire sequence is passed once to reduce or reshape it.
- If the right-hand function **expects a single Value** in its first parameter (such as `trim()`, `lower()`, `round()`, `to_int()`, or any `def` with default `value` / explicit `with { @accepts: value }` and no `sequence` overload), `|` **automatically maps** the function element-wise over the sequence, omitting any `absent` results and producing a new Sequence!

```sq
# Element-wise auto-map, then reduce with a sequence builtin:
input.tags[*] | trim() | lower() | distinct() | str_join(', ')

# Equivalent without intermediate arrays:
input.scores[*] | round(1) | avg()
```

---

## `def` functions

Declare reusable helpers at the top of a program with `def name(params) [with { @accepts: value | sequence | both }] = expr;`:

```sq
# Default `@accepts` is always explicit `value` — auto-maps over `seq | slug()`:
def slug(s) = s | trim() | lower() | replace(' ', '-');

# Sequence-consuming helper — explicitly opts into `sequence` or `both`:
def top_n(xs, n) with { @accepts: both } = for x in xs { order by x desc; limit n; yield x };

# Composable helper calling an earlier `def` (definitions are ordered and non-recursive):
def service_url(svc) = f"https://{slug(svc.name)}.internal";

{
  slug: input.title | slug(),
  top: [input.scores[*] | top_n(3)],
  urls: [input.services[*] | service_url()],
}
```

- **Explicit default (`value`):** Omitting `with { ... }` always defaults to `@accepts: value` — there is no hidden inference. Every unannotated `def f(x) = ...;` takes a single Value and automatically maps element-wise under `seq | f()`.
- **Non-recursive and ordered:** Declarations are strictly ordered with no forward references, and `def` functions are non-recursive (a `def` cannot call itself, preventing unbounded recursion at compile time). Helpers may call earlier `def` declarations; for deep tree queries, use `search(root, ~p{ ... })` or `flatten_keys(root)`.
- **Pipe compatibility:** Because `lhs | fn(a, b)` passes `lhs` as the first argument, putting the primary data value first makes every `def` naturally pipe-friendly.

### Explicit `@accepts` modes and Value/Sequence overloading

The `@accepts` metadata entry takes a **bare mode atom** (not a string) from the closed set `value`, `sequence`, or `both`:

```sq
# Default (`value`): maps per element when piped a sequence:
def row_max(x) = max(x);
[[1, 9], [2, 3]][*] | row_max()                  # streams: 9, 3

# Explicit `sequence`: consumes a whole sequence (prefix or pipe):
def total(xs) with { @accepts: sequence } = sum(xs);
input.scores[*] | total()                        # single number

# Explicit `both`: polymorphic over a single value OR a sequence:
def pass(x) with { @accepts: both } = x;
```

- **`value` (default):** Accepts a single Value in prefix position (`row_max([1, 9])`). Under `seq | f()`, unpacks and maps element-wise (unless a `sequence` overload also exists). Passing a sequence directly in prefix position (`row_max(seq)`) is a compile-time error pointing to `|` or `@accepts: sequence`/`both`.
- **`sequence`:** Accepts a Sequence in both prefix (`total(seq)`) and pipe (`seq | total()`) positions; passing a single Value is a compile-time error.
- **`both`:** Accepts either a Value or a Sequence polymorphically; under `seq | f()`, passes the whole sequence without auto-mapping.
- **Value/Sequence overloading:** A single function name may define both a `value` overload (explicit or default) and a `sequence` overload:

```sq
def biggest(x)  with { @accepts: value }    = max(x);
def biggest(xs) with { @accepts: sequence } = max(xs);

[1, 9, 3] | biggest()        # calls `value` overload -> 9
input.scores[*] | biggest()  # calls `sequence` overload -> max across sequence
```

Overload dispatch is resolved **statically at compile time** from the first argument's Value vs Sequence category: when both overloads exist, `seq | f()` selects the `sequence` overload and `val | f()` selects the `value` overload. Mixing `both` with a `value`/`sequence` overload on the same name, or duplicating the same mode, is a compile-time error.

---

## Destructuring `let` and type annotations

`let` binds names at the top level (terminated with `;`), directly inside `check { ... }` blocks (and unwrapped `stury check --sq` rules, including interleaved between `assert`/`warn`/`for` items), and inside `for`, `group`, `update for`, and `check for` blocks:

```sq
# Simple and typed bindings (including inline object types)
let threshold: int = args.min ?? 10;
let active = for s in input.services { where s.enabled; yield s };
input: { services: [Svc], meta?: { env: string, ... } };

# Record and array destructuring
let { host, port, ...extra } = input.server;
let [first_item, second_item, ...remaining] = input.items;
let { meta: { env }, replicas } = input;

# Top-level `let` directly inside a `check` block
check {
  let max_r = 5
  for s in input.services {
    assert s.replicas <= max_r else f"{s.name} exceeds {max_r} replicas"
  }
}
```

- Typed `input: Type;`, `source s: Type = ...;`, and `let name: Type = expr;` validate semantic values without implicit string-to-number coercion (use `to_int()` / `try_int()` explicitly). Inline object types `{ field: Type, opt?: Type, ... }` reuse `shape` field syntax (optional fields `opt?: Type`, nullable types `Type?`, trailing commas, nested inline objects, and `...` for open objects) without requiring a separate `shape` declaration.
- Sequence `let` bindings (`let active = for ... yield ...;`) create a lazy sequence alias rather than materializing an array immediately.
- Destructuring `let` uses the unified pattern grammar (records, arrays, nested patterns, `...rest`, `_` wildcards) and raises a runtime error if the value does not match the pattern.
- When embedding `sq` inside `jq` or `--sql`, use `~sq("...")`, `~sq{ ... }`, `~sq#{ ... }#`, or increase the `#` count (`~sq##{ ... }##`) whenever the embedded query body itself contains `}#`.

---

## Contextual keywords and shadowing warnings

To keep field names and local variables ergonomic without sacrificing unambiguous grammar:

- **Contextual clause and verb keywords:** Words used as block clauses, ordering modifiers, or update/check verbs (`order`, `limit`, `offset`, `set`, `drop`, `rename`, `insert`, `append`, `prepend`, `move`, `merge`, `assert`, `warn`, `before`, `after`, `by`, `into`, `on`, `asc`, `desc`, `nulls`) are parsed contextually. You can freely access `.order` or `.set`, construct `{ limit: 10 }`, or bind local variables like `let limit = 25;` outside clause-head positions. Note that `first` and `last` are standard prelude builtins (which are also accepted positionally after `nulls` in `order by ... nulls first|last`), so binding `let first = 1;` or `let last = 2;` is treated as a builtin shadow rather than a silent contextual keyword.
- **Host bindings are reserved:** `input`, `inputs`, `args`, and `sources` cannot be shadowed.
- **Shadowing policy (`--sq-shadowing-keywords`):** Binding a local variable with the same name as a prelude builtin (for example `let count = input.total;`) or contextual keyword is controlled by `--sq-shadowing-keywords <mode>` (or `[defaults]` `sq_shadowing_keywords = "<mode>"` in `stury.toml`):
  - `warn` *(default)*: silent on contextual keywords, emits a deterministic warning on stderr pointing at the identifier when shadowing a builtin (and when a `match` arm bare identifier shadows a `let`-bound pattern).
  - `disabled`: silent on all shadows and `match` pattern-binding warnings.
  - `enforce`: silent on contextual keywords, compile-time error (exit `3`) when shadowing a builtin.
  - `strict-enforce`: compile-time error (exit `3`) when shadowing either a builtin or a contextual keyword.
  - **Calling** a shadowed builtin name in that scope (`count(xs)`) is always a compile-time error in all 4 modes (including `disabled`).
