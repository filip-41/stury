# `sq` Syntax & Keyword Reference

A compact lookup for `sq` keywords, grammar forms, operators, and common diagnostics. For tutorials and full details, see the [documentation guide](README.md).

## Keywords

### Hard keywords

Always reserved in expression positions (usable as field names after `.`, or in object-key and shape-field positions):

`absent`, `and`, `def`, `elif`, `else`, `false`, `for`, `group`, `if`, `in`, `input`, `is`, `let`, `match`, `not`, `null`, `or`, `same`, `then`, `true`, `where`, `with`, `yield`

### Contextual keywords

Reserved only in clause-head, declaration, or verb positions; usable elsewhere as ordinary names (configured via `--sq-shadowing-keywords`):

- **Clauses & declarations:** `order`, `limit`, `offset`, `by`, `into`, `on`, `before`, `after`, `join`, `left_join`, `semi_join`, `anti_join`, `shape`, `source`, `include`, `update`, `check`, `nulls`, `asc`, `desc`, `from`, `to`
- **Update verbs (`update { ... }`):** `set`, `drop`, `rename`, `insert`, `append`, `prepend`, `move`, `merge`
- **Check verbs (`check { ... }`):** `assert`, `warn`

### Prebound host identifiers

`input`, `inputs`, `args`, `sources` (cannot be shadowed).

## Program structure

```text
program := decl* (expr | update_block | check_block)

decl    := include "path" [;]
         | shape Name { field[?]: Type[,] ..., [...] }
         | input: Type [;]
         | source name[: Type] = 'path' | provider(args...) [;]
         | let pat[: Type] = expr [;]
         | def name(p1[: seq | T1], ...)[: R] = expr [;]
```

- `include "path"` splices declarations from another `.sq` file (library-only: `def`, `shape`, `let`, `source`, and nested `include`; `input:`, body expressions, `update`, and `check` are rejected). Files are searched relative to the including file (CWD for inline scripts) then `-L` / `stury.toml` library dirs, auto-appending `.sq` if missing. Repeated includes are deduplicated by canonical path; cycles, depth > 16, > 64 unique includes, `--no-file-refs`, and self-contained `~sq{...}` embeds are rejected.
- Declarations are strictly ordered (no forward references, no recursion in `def`).
- `def` accepts an optional `: R` return type annotation validated at runtime (`return value of '<name>'`).
- Calling a function or builtin with the wrong number of arguments reports exact expected vs got counts (e.g. `function 'decode' expects 2 arguments, got 3`).

## Expressions & control flow

- **Literals:** `null`, `true`, `false`, `absent`, numbers (exact integers; fractional/exponent IEEE `f64`), `"..."` (JSON escapes), `'...'` (raw verbatim bytes, `''` for `'`), `f"..."`/`f'...'` interpolation (`{{`/`}}` escape braces).
- **Patterns:** `~r/pattern/flags` (`i`, `m`, `s`, `x`), `~g/pattern/`, `~p{ ... }`, `~peg{ ... }` / `~peg#{ ... }#`.
- **Conditional:** `if cond then a [elif cond2 then b ...] [else c]` (omitted `else` yields `absent`).
- **Query blocks:** `for pat in seq [where cond] { (let | where | join ...)* [order by ...] [limit n] [offset m] (yield expr | for ... | group ...) }`
- **Grouping:** `group [pat in seq] [by k = expr, ...] into rows [where cond] { (let | where)* [order by ...] [limit n] [offset m] yield expr }`
- **Pattern match:** `match expr { pat [or pat ...] [if cond] -> expr, ... }`
- **Facts & attributes:** `.@comment`, `.@comment_inline`, `.@comment_foot`, `.@tag`, `.@tag_number`, `.@anchor`, `.@alias`, `.@style`, `.@template_syntax`, `.@name`, `.@namespace`, `.@content`, `.@attrs`, `.@formula`, `.@link`, `.@doctype`, `.@pi`, `.@directives`, `.@merge`; markup attributes `.&attr` / `.&"attr"`; functional annotation `expr with { @kind: val, &attr: val }`.

## Operator precedence (highest to lowest)

| Level | Operators |
| --- | --- |
| Primary | literals, `[...]`, `{...}`, `(expr)`, identifiers, calls, `for`, `group`, `match` |
| Postfix | `.field`, `?.field`, `.@fact`, `.&attr`, `[i]`, `?[i]`, `[lo:hi]`, `?[lo:hi]`, `[*]` |
| Unary | `-` |
| Multiplicative | `*`, `/`, `%` |
| Additive | `+`, `-` |
| Coalesce | `??` (left) |
| Fact annotation | `with { ... }` (left) |
| Comparisons | `==`, `!=`, `<`, `<=`, `>`, `>=`, `in`, `not in`, `same`, `is` (non-associative) |
| Logical NOT | `not` |
| Logical AND | `and` (short-circuit) |
| Logical OR | `or` (short-circuit) |
| Conditional | `if ... then ... [elif ... then ...] [else ...]` (right) |

## Gotchas & key contracts

- **Unshaped field typos:** Without a declared `shape`, `{ nmae: input.nmae }` evaluates `input.nmae` to `absent`, omits the entry, and yields `{}` with exit `0`. Declare a closed `shape` on `input` (or `source`/`let`/`def`) to catch typos at compile time.
- **`limit` / `offset`:** Clause order is `order by` → `limit` → `offset`; runtime applies `offset` before `limit`. `order by ... limit N` uses a bounded top-K heap for any `N`.
- **`decode` / `try_decode` / `encode`:** Exactly 2 arguments (`(data, format)` / `(value, format)`).
- **`search()`:** Plain strings omit `path` on hits; `{ scope: 'tree' }` traverses strings structurally; `{ rule: '%skip' }` is rejected for `~peg`.
- **`update` bounds:** Rejects targets outside `input`, absent `inputs` without `--slurp`, out-of-bounds negative array indices, edits inside dropped nodes (including missing children), and rename/append collisions with intermediate object prefixes.
- **Line endings / separators:** `;` is optional between statements on separate lines and required between statements on one line. A `[`, `(`, or `{` at the start of a new line starts a new statement.
