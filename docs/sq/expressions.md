# Expressions and Values

`sq` is statically checked before evaluation. Understanding its two expression categories (**Value** vs **Sequence**), its three-state missingness model (**present**, **`null`**, **`absent`**), and how function calls handle sequences makes the rest of the language predictable.

---

## Value kinds and views

Every runtime **Value** has one of twelve kinds (`type(v)` returns the name in parentheses):

- `absent` (`"absent"`): missing member, out-of-range index, missing scalar fact/attribute, `first([])`/`last([])`, failed `try_*`, omitted `if ... else`, or unmatched `left_join` right-side binding.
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
| `group ... { ...; yield expr }` | Prefix calls `fn(seq)` (consumes whole for `seq` params, auto-maps for value params) |
| Host binding `inputs` | Sole array literal slot `[seq]` or array spread `[a, ...seq, b]` |
| `search(subject, pat[, opts])`, `zip(a, b, ...)` | Sequence-accepting builtins (`count`, `sum`, `avg`, `min`, `max`, `first`, `last`, `collect`, `any`, `all`, `str_join`, `distinct`, `sort`, `reverse`, `flatten`, `chunk`, `from_members`, `union`, `intersect`, `except`, statistics) |
| `let s = seq` (lazy sequence alias) | `def` parameters declared `xs: seq` |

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
| `x < y`, `<=`, `>`, `>=` | **runtime error** | `false` |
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
| Top-level program result | emits **nothing** | emits `null` |
| `to_int(x)` (strict conversions) | **runtime error** | **runtime error** |
| `try_int(x)` (fallible conversions) | `absent` | `absent` |
| `set target = x` (in `update`) | **no-op** | sets target to `null` |
| Ordinary scalar builtin `fn(x)` | **runtime error** | errors unless builtin accepts `null` |

> **Tip:** Conditions in `sq` are strictly two-valued: `true` is truthy, `false`/`null`/`absent` are falsy, and any other value (such as `0` or `""`) in a condition position is a runtime error. Write `n != 0` or `not is_empty(s)` explicitly.

An ordering comparison with `absent` on either side raises instead of yielding `false`, so `where s.replcas > 0` fails loudly rather than filtering every row; write `(s.replicas ?? 0) > 0` or `present(s.replicas) and s.replicas > 0` when the field is optional.

> **Note:** A bare condition still reads `absent` as falsy, so a misspelled field in `where s.enabled`, `if x.flag`, or an `and`/`or`/`not` operand is silent, while ordering comparisons, arithmetic, interpolation, and array literals raise. Declare a closed `input:` shape to catch such typos at compile time.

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
- **Conditional:** `if cond then a [elif cond2 then b ...] [else c]` (omitting `else` yields `absent` when all conditions are falsy). Parenthesize `if` when used inside a larger operand expression.

### Operator precedence (highest to lowest)

| Precedence | Operators | Associativity |
| --- | --- | --- |
| Primary | literals, `[...]`, `{...}`, `(expr)`, identifiers, calls, `for`, `group`, `match` | — |
| Postfix | `.field`, `?.field`, `.@fact`, `.&attr`, `[i]`, `?[i]`, `[lo:hi]`, `?[lo:hi]`, `[*]` | left |
| Unary | `-` | right |
| Multiplicative | `*`, `/`, `%` | left |
| Additive | `+`, `-` | left |
| Coalesce | `??` | left |
| Fact annotation | `with { ... }` | left |
| Comparisons | `==`, `!=`, `<`, `<=`, `>`, `>=`, `in`, `not in`, `same`, `is` | non-associative |
| Logical NOT | `not` | right |
| Logical AND | `and` (short-circuit) | left |
| Logical OR | `or` (short-circuit) | left |
| Conditional | `if cond then a [elif cond2 then b ...] [else c]` | right |

Because `??` and arithmetic bind tighter than `with { ... }`, and `with { ... }` binds tighter than comparisons, fact annotations attach cleanly to expressions before comparisons:

```sq
lower(trim(input.name ?? 'anon')) == 'core'
to_string(input.port ?? 8080) with { @style: 'double' }
(input with { @comment: 'a' }).@comment                    # ["a"]
(trim(input.name) with { @comment: 'a' }).@comment         # ["a"] (use first(...) for "a")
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

## Function calls and sequence auto-mapping

Every function call uses prefix syntax with explicit parentheses: `fn(a, b)`.

When a **Sequence** expression is passed as an argument to a builtin or `def` call:

- If that parameter **accepts a Sequence** (aggregates and sequence builtins like `count`, `sum`, `avg`, `distinct`, `sort`, `collect`, `str_join`, `union`, `zip`, or a `def` parameter declared `xs: seq`), the entire sequence is consumed whole.
- If that parameter expects a **single Value** (such as `trim`, `lower`, `replace`, `round`, `try_int`, or an untyped / value-typed `def` parameter), the call **automatically maps** element-wise over that sequence argument, omitting any `absent` results, flattening any sequence returned by the callee, and producing a new **Sequence**.
- Auto-mapping works in **any** single-value parameter position (`lower(input.tags[*])`, `replace(input.tags[*], ' ', '-')`, `round(input.scores[*], 1)`). Passing a Sequence to **more than one** single-value parameter in the same call is a compile-time error — use `zip(...)` or a `for` block instead.

```sq
# Element-wise auto-map, then reduce with a sequence builtin:
str_join(distinct(lower(trim(input.tags[*]))), ', ')

# Equivalent without intermediate arrays:
avg(round(input.scores[*], 1))
sum(try_int(input.items[*].qty))
```

---

## `def` functions

Declare reusable helpers at the top of a program with `def name(p1[: T1], p2[: T2], ...)[: R] = expr`:

```sq
def slug(s: string) = replace(lower(trim(s)), ' ', '-')

# A `seq` parameter takes a whole Sequence (or an array's elements):
def top_n(xs: seq, n: int) = for x in xs { order by x desc; limit n; yield x }

# Composable helper calling an earlier `def` (definitions are ordered and non-recursive):
def service_url(svc: { name: string, ... }) = f"https://{slug(svc.name)}.internal"

{
  slug: slug(input.title),
  top: [top_n(input.scores[*], 3)],
  urls: [service_url(input.services[*])],
}
```

- **Parameter annotations:** each parameter may carry `: seq` or a value type using the same grammar as `let x: T` (scalars, named shapes, inline object types, `[T]`, `{ [K]: V }`, `T?`, `any`).
  - **Untyped `x`:** takes a single Value; passing a Sequence auto-maps `f` element-wise over that argument.
  - **Value-typed `x: T`:** checked at every call against `T` with the same validation as a typed `let` (including per element when auto-mapped over a Sequence); a mismatch raises `parameter 'x' of 'f' validation failed at <path>: ...` (inside `check`, it is reported as a finding). Field reads on closed shapes are also checked at compile time inside the `def` body.
  - **`xs: seq`:** takes a Sequence, or an array value whose elements become the sequence. Any other single value is an error: at compile time for a non-array literal, otherwise at run time (`single value passed to sequence parameter 'xs' of 'f'`). Inside the body, `xs` is a Sequence (`for x in xs`, `count(xs)`, `xs.name`, `[xs]`). Any parameter may be `seq`.
- **Optional return type `: R`:** checks the returned value against `R` at runtime; mismatches fail with `return value of '<name>'`.
- **Arity errors:** calling a function or builtin with the wrong number of arguments reports exact expected vs got counts (e.g. `function 'f' expects 2 arguments, got 1` or `function 'decode' expects 2 arguments, got 3`).
- **Non-recursive and ordered:** Declarations are strictly ordered with no forward references, and `def` functions are non-recursive (a `def` cannot call itself, preventing unbounded recursion at compile time). Helpers may call earlier `def` declarations; for deep tree queries, use `search(root, ~p{ ... })` or `flatten_keys(root)`.

### Overloading on the first parameter

One name may have two definitions whose first parameters differ in kind: one Value parameter (untyped or value-typed) and one `seq` parameter.

```sq
def biggest(x) = max(x)
def biggest(xs: seq) = max(xs);

[biggest([1, 9, 3]), biggest(input.scores[*])]    # value overload on the array, seq overload on the sequence
```

Dispatch is resolved **statically at compile time** from the first argument's category: a Sequence argument selects the `seq` overload (consuming the sequence whole rather than auto-mapping), and a Value selects the value overload (a Value argument falls back to a sole `seq` overload, which takes arrays). If only a value overload exists, passing a Sequence auto-maps element-wise. Two definitions whose first parameters are of the same kind are a compile-time error.

---

## Destructuring `let` and type annotations

`let` binds names at the top level, directly inside `check { ... }` blocks (and unwrapped `stury check --sq` rules, including interleaved between `assert`/`warn`/`for` items), and inside `for`, `group`, `update for`, and `check for` blocks:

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

- Statements end at `;` or a newline, at the top level and inside blocks alike: a newline ends a statement wherever the expression cannot continue, so a line starting with an operator or `.field` continues the previous one, while `[`, `(`, or `{` at the start of a new line begins a new statement. Two statements on one line need `;` between them; a `shape` declaration also ends at its closing `}`.
- Typed `input: Type`, `source s: Type = ...`, `let name: Type = expr`, and `def f(p: Type)` validate semantic values without implicit string-to-number coercion (use `to_int()` / `try_int()` explicitly). Inline object types `{ field: Type, opt?: Type, ... }` reuse `shape` field syntax (optional fields `opt?: Type`, nullable types `Type?`, trailing commas, nested inline objects, and `...` for open objects) without requiring a separate `shape` declaration.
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
