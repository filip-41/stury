# Expressions, types, precedence, closures, modules, and embeds

## Comments, identifiers, and keywords

- Line comments start with `#`.
- **Hard keywords** (reserved in expression position, permitted after `.` and as object/shape keys):
  `absent`, `and`, `def`, `elif`, `else`, `false`, `for`, `group`, `if`, `in`, `input`, `is`, `let`, `match`, `not`, `null`, `or`, `same`, `then`, `true`, `where`, `with`, `yield`.
- **Contextual keywords** (clause heads, declarations, update/check/window verbs):
  `order`, `limit`, `offset`, `by`, `into`, `on`, `before`, `after`, `join`, `left_join`, `right_join`, `full_join`, `semi_join`, `anti_join`, `shape`, `source`, `import`, `include`, `as`, `update`, `check`, `nulls`, `asc`, `desc`, `from`, `to`, `set`, `drop`, `rename`, `insert`, `append`, `prepend`, `move`, `merge`, `assert`, `warn`, `over`, `partition`, `rows`, `range`, `groups`, `between`, `unbounded`, `preceding`, `following`, `current`, `row`, `exclude`, `ties`, `no`, `others`, `ignore`, `respect`, `rollup`, `cube`, `grouping_sets`.

Predefined root bindings in scope:

- `input`: Current input document or record (`Value`).
- `inputs`: Streamed sequence of all input items (`Sequence`, without requiring `-s`).
- `args`: Caller-supplied arguments object (`--arg`, `--argjson`).
- `sources`: Bound named external sources (`--with` or `source` declarations).

## Literals and data construction

- **Scalars:** `null`, `absent`, `true`, `false`, integers (`42`, `-7`, arbitrary-precision `BigInt`), floats (`3.14`, `1e-5`), double-quoted JSON-escaped strings (`"hi"`), single-quoted raw strings (`'hi'`, escape `'` as `''`), and interpolated format strings (`f"hello {user.name}"`, `f'id={id}'`, escape braces as `{{`/`}}`).
- **Arrays & spreads:** `[1, 2, ...more]`
- **Objects, computed keys, shorthands & spreads:** `{ a: 1, b, [dyn_key]: 2, ...base }` (`absent` field values are omitted automatically).

## `absent` vs `null`

Missing keys and unmatched optional navigations evaluate to **`absent`**, which is distinct from **`null`**:

- `absent == null` is `false`; `present(null)` is `true`; `present(absent)` is `false`.
- `??` coalesces both `null` and `absent`, and never coalesces `false` (`false ?? true` is `false`).
- Conditions (`if`, `where`, `and`, `or`, `not`) accept booleans, `null`, and `absent` (`null` and `absent` are falsy; non-boolean scalars/containers raise a runtime error).
- Ordering comparisons (`<`, `<=`, `>`, `>=`) against `null` return `false`, and against `absent` raise a runtime error (coalesce with `??` or guard with `present()`).

## Navigation, optional chaining, and operators

- **Field & index access:** `x.name`, `x?.name` (returns `absent` if missing/null/wrong type), `x[0]`, `x?[0]`, slices `x[1:4]`, `x?[1:]`, and project-all `x[*]`.
- **Semantic facts & markup attributes:** `x.@comment`, `x.&href`, and `x with { @comment: "note", &id: "1" }` (see [Update & Facts](update-and-facts.md)).
- **Arithmetic:** `+`, `-`, `*`, `/`, `%`, unary `-`.
- **Comparison & membership:** `==`, `!=`, `<`, `<=`, `>`, `>=`, `in`, `not in`, `same` (fact-sensitive equality), `is` (type/pattern test). Plain `==` / `!=` compares semantic values only and never forces loading format facts.
- **Logic & coalescing:** `not`, `and`, `or`, `??` (coalesces `null` and `absent`).
- **Conditionals:** `if cond then a elif cond2 then b else c` (`else` optional; yields `absent` when omitted and no branch matches).
- **Composition without `|>`:** `sq` rejects the `|>` pipe operator to avoid Value-vs-Sequence ambiguity. Compose steps with nested calls (`lower(trim(s))`), `let` bindings, or `for` blocks. Single-bar `|` is used inside type expressions for union types (`int | string`, see [Shapes and check](shapes-and-check.md)).

## Operator precedence (highest to lowest)

| Level | Operators / Forms | Associativity |
| --- | --- | --- |
| Primary | literals, `[...]`, `{...}`, `(expr)`, identifiers, calls, `for`, `group`, `match`, `~lang{...}` | — |
| Postfix | `.field`, `?.field`, `.@fact`, `.&attr`, `[i]`, `?[i]`, `[lo:hi]`, `?[lo:hi]`, `[*]`, `doc update { ... }` | Left |
| Unary negation | `-x` | Right |
| Multiplicative | `*`, `/`, `%` | Left |
| Additive | `+`, `-` | Left |
| Coalesce | `??` | Left |
| Fact annotation | `with { @fact: val, &attr: val }` | Left |
| Comparisons | `==`, `!=`, `<`, `<=`, `>`, `>=`, `in`, `not in`, `same`, `is` | Non-associative |
| Logical NOT | `not` | Right |
| Logical AND | `and` (short-circuit) | Left |
| Logical OR | `or` (short-circuit) | Left |
| Closure / Conditional | `x -> body`, `(a, b) -> body`, `if cond then a [elif ... then ...] [else b]` | Right |

- **Type-expression union (`|`):** Inside `shape` and type annotations (e.g. `int | string | null`), `|` forms a union type.
- **Arrow (`->`):** Used for anonymous closures (`x -> expr`, `(a, b) -> expr`), `match` arms (`pat -> expr`), and `update` renames (`rename target -> new_key`).
- **Line endings & separators:** `;` is optional between statements on separate lines and required between statements on one line. A `[`, `(`, or `{` at the start of a new line starts a new statement rather than indexing or calling the previous line.

## Functions (`def`), recursion, and closures

Define named functions (optionally typed) with `def`, including bounded recursion (bounded by `max_call_depth = 256` and `max_steps = 10_000_000`):

```sq
def fact(n: int): int =
  if n <= 1 then 1 else n * fact(n - 1)

fact(6)
```

Arrow closures use `param -> body` or `(a, b) -> body`:

```sq
let double = x -> x * 2
let add = (a, b) -> a + b
add(double(3), 4)
```

Local bindings use `let pat[: Type] = expr` with destructuring patterns (object, array, rest `...rest`, wildcard `_`).

## Pattern matching and pattern literals (`match`, `~r`, `~g`, `~p`, `~peg`)

`match` supports literals, `absent`, wildcards `_`, bindings, array and object destructuring with `...rest`, `or` alternation (`p1 or p2`), optional `if` guards, and pattern literals (see [Patterns and universal search](patterns-and-search.md) and [Parsing Expression Grammars](peg.md)):

- `~r/pattern/flags`: Regular expression (with named captures `(?<name>...)` and compile-time typed fragments `%{frag:name[:type]}`).
- `~g/glob/`: Glob pattern.
- `~p{...}`: Structural pattern literal.
- `~peg{...}`: Cut-bounded Parsing Expression Grammar (`PEG`) literal for parsing log lines and semi-structured text.

```sq
match input.event {
  { kind: "error", code, msg } if code >= 500 -> f"fatal {code}: {msg}",
  { kind: "error", msg } -> f"err: {msg}",
  _ -> "ok"
}
```

## Modules (`import`, `include`, `std/*`)

- **Namespaced import:** `import "helpers.sq" as h` (calls `h.fn(...)`).
- **Standard library modules:** `import "std/encode" as enc`, `import "std/crypto" as crypto`, `import "std/stats" as stats`, `import "std/net" as net` (see [Builtins](builtins.md)).
- **Flat include:** `include "shared.sq"`.
- Module imports validate relative paths against directory traversal, detect cycles, and cap nesting at 64 levels. Rust library callers supply a custom module loader (`ModuleLoader`) so imports never read arbitrary paths silently.

## Cross-language embeds (`~lang{...}`)

All 7 query languages (`sq`, `jq`, `sql`, `jsonpath`, `xpath`, `css`, `peg`) can embed any of the others inline using `~lang[(target)][:mode][#...]{...}[#...]`:

- Supported tags: `~sq{...}`, `~jq{...}`, `~sql{...}`, `~jsonpath{...}`, `~xpath{...}`, `~css{...}`, `~peg{...}`.
- Optional `(target)` overrides the subject (defaults to `input` in `sq`, current value/node in `jq`/`jsonpath`/`xpath`, or per-row expression in `sql`).
- Optional raw hash delimiters (`~jq#{ .a | "{" }#`) allow unbalanced braces inside the embedded query.
- Optional `:mode` (`:scalar`, `:table`, `:text`) selects how results are bridged (`~sql` defaults to `:table`; all others default to `:scalar`).

```sq
let names = ~jsonpath(input){$.items[*].name}
let links = ~css(input.html){a.external}
let parsed = ~jq(input){.records | map({id, score})}
```
