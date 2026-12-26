# Coming from `jq` and `SQL`

If you already use `jq` or `SQL`, most `sq` constructs map directly to idioms you know — with explicit inputs, sharp `absent` vs `null` semantics, native sequences, analytical `over (...)` windows, and lossless CST edits.

Remember that `sq` is `stury`'s default language (`stury '...'`), while `jq` (`stury --jq '...'`) and `SQL` (`stury --sql '...'`) remain available side by side and can be mixed inline via `~jq{...}`, `~sql{...}`, and `~sq{...}`.

---

## `jq` to `sq` cheat-sheet

| Task | `jq` (`stury --jq`) | `sq` (`stury`) |
| --- | --- | --- |
| Identity (whole document / record) | `.` | `input` |
| Field access | `.foo.bar` | `input.foo.bar` |
| Suppress wrong-type access errors | `.foo.bar?` | `input?.foo?.bar` |
| Index / negative index | `.items[0]`, `.items[-1]` | `input.items[0]`, `input.items[-1]` |
| Slice | `.items[1:4]` | `input.items[1:4]` |
| Iterate array elements | `.items[]` | `input.items[*]` |
| Default / fallback value | `.port // 8080` | `input.port ?? 8080` |
| Filter single record | `select(.ok)` | `if input.ok then input` |
| Filter array elements | `.items[] \| select(.active)` | `for x in input.items where x.active { yield x }` |
| Map over array (produce array) | `map(.name \| ascii_downcase)` | `[lower(input[*].name)]` or `[for x in input { yield lower(x.name) }]` |
| Map over elements (stream) | `.tags[] \| ascii_downcase` | `lower(input.tags[*])` |
| Chain transformations | `.name \| trim \| ascii_downcase` | `lower(trim(input.name))` |
| Inline closure | `sort_by(.score)` | `for x in input { order by x.score asc; yield x }` or `let f = x -> x * 2` |
| Object construction & shorthand | `{name, team: .team}` | `{ s.name, s.team }` or `{ name: s.name, team: s.team }` |
| Omit missing key when building object | `if has("x") then {x: .x} else {} end` | `{ x: input.x }` (`absent` entries are skipped automatically) |
| Length of array / string / object | `length` | `count(arr)`, `codepoint_length(s)` / `byte_length(s)`, `count(keys(obj))` |
| Object keys / values / entries | `keys`, `[.[]]`, `to_entries` | `keys(obj)`, `values(obj)`, `members(obj)` |
| Build object from entries | `from_entries`, `with_entries(.value += 1)` | `from_members(seq)`, `from_members(for { key, value } in members(obj) { yield { key, value: value + 1 } })` |
| Test key existence | `has("k")` | `has(obj, "k")` or `present(obj.k)` |
| Group and aggregate | `group_by(.team) \| map({team: .[0].team, n: length})` | `group x in input by team = x.team into rows { yield { team, n: count(rows) } }` |
| Sort by expression | `sort_by(.score) \| reverse` | `for x in input { order by x.score desc; yield x }` |
| Unique elements | `unique` | `distinct(input)` |
| Join strings | `join(", ")` | `str_join(input, ", ")` |
| String interpolation | `"\(.id): \(.name)"` | `f"{input.id}: {input.name}"` |
| CLI parameter (`--arg env prod`) | `$env` | `args.env` |
| External file (`--with u=users.csv`) | `$u` | `sources.u` |
| In-memory document update | `.a = 1 \| del(.b)` | `input update { set input.a = 1; drop input.b }` |
| Lossless file edit | `stury edit '.a = 1 \| del(.b)'` | `stury edit --sq 'set input.a = 1; drop input.b'` |
| Aggregate framed stream (NDJSON / CSV) | `stury --jq -s 'length' file.ndjson` | `stury 'count(inputs)' file.ndjson` (`inputs` streams without `-s`) |

### Key differences from `jq`

1. **Explicit `input` instead of implicit `.`:** Every expression names what it reads (`input.user.name`), so nested `for`, `group`, `join`, and `def` scopes never shadow an implicit dot.
2. **`??` only coalesces `null` and `absent` (never `false`):** In `jq`, `false // true` evaluates to `true`. In `sq`, `false ?? true` evaluates to `false`, because `false` is a present boolean value.
3. **Strict `absent` vs `null`:** Missing keys evaluate to `absent`, not `null`. `absent == null` is `false`, `present(null)` is `true`, and `present(absent)` is `false`.
4. **Prefix calls instead of `|` / `|>` pipes:** Write `lower(trim(s))` or multi-step `let` / `for` blocks rather than piping values with `|>` (explicitly rejected in `sq` to avoid Value-vs-Sequence ambiguity; `|` is reserved for union types such as `int | string`). Passing a `Sequence` to a single-value function auto-maps element-wise (`distinct(lower(trim(input.tags[*])))`).
5. **Explicit `[*]` and Value vs Sequence separation:** Sequences are explicit (`[*]`, `for ... yield`, `inputs`, `search`, `zip`) and statically checked at compile time.
6. **Per-record streams (`inputs` without `-s`) vs tabular arrays:** On per-record streaming formats (NDJSON, RFC 7464 JSON-seq, multi-doc YAML, CBOR, MessagePack), `input` evaluates once per record while `inputs` streams all records automatically without requiring `-s`. On tabular formats (CSV, TSV, Parquet, Arrow, spreadsheets), `input` binds the whole array of row objects (so filter with `for r in input where ... { yield ... }`, or stream rows with `for r in inputs ...`).
7. **Closures, bounded recursion, and `import`:** Arrow closures (`x -> x * 2`, `(a, b) -> a + b`), recursive `def` functions, and namespaced `import "mod.sq" as m` / `import "std/stats" as stats` are built in.

---

## `SQL` to `sq` cheat-sheet

| Task | `SQL` (`stury --sql`) | `sq` (`stury`) |
| --- | --- | --- |
| Select & filter | `SELECT id, name FROM input WHERE active` | `for r in input where r.active { yield { r.id, r.name } }` |
| Computed column | `SELECT id, price * qty AS total FROM input` | `for r in input { let total = r.price * r.qty; yield { r.id, total } }` |
| Sort + paginate | `SELECT * FROM input ORDER BY score DESC NULLS LAST LIMIT 10 OFFSET 20` | `for r in input { order by r.score desc nulls last; limit 10; offset 20; yield r }` |
| Group + `HAVING` | `SELECT team, COUNT(*) AS n, SUM(cost) AS total FROM input GROUP BY team HAVING COUNT(*) > 1` | `group r in input by team = r.team into rows where count(rows) > 1 { yield { team, n: count(rows), total: sum(rows[*].cost) } }` |
| `ROLLUP` / `CUBE` / `GROUPING SETS` | `GROUP BY ROLLUP(region, country)` | `group r in inputs by rollup(region = r.region, country = r.country) into rows { ... }` |
| Window functions (`OVER`) | `ROW_NUMBER() OVER (PARTITION BY dept ORDER BY salary DESC)` | `row_number() over (partition by r.dept order by r.salary desc)` |
| Inner join | `SELECT o.id, c.name FROM orders o JOIN customers c ON o.cid = c.id` | `for o in input.orders { join c in sources.customers on o.cid == c.id; yield { o.id, customer: c.name } }` |
| Left / Right / Full outer join | `LEFT JOIN` / `RIGHT JOIN` / `FULL JOIN` | `left_join` / `right_join` / `full_join` inside `for` |
| Semi / Anti join (`EXISTS` / `NOT EXISTS`) | `WHERE [NOT] EXISTS (...)` | `semi_join` / `anti_join` inside `for` |
| Coalesce | `COALESCE(a, b, 0)` | `a ?? b ?? 0` |
| Conditional (`CASE`) | `CASE WHEN n >= 10 THEN 'big' ELSE 'small' END` | `if n >= 10 then "big" elif n >= 5 then "mid" else "small"` (or `match`) |
| Pattern matching (`LIKE` / regex) | `name LIKE 'prod-%'` / `REGEXP_MATCHES(s, '...')` | `matches(name, ~g/prod-*/)` / `matches(s, ~r/.../)` |
| Set membership | `status IN ('ok', 'warn')` | `status in ["ok", "warn"]` |
| External file source | `FROM 'owners.csv' AS o` | `source owners = "owners.csv";` (or `--with owners=owners.csv`) |
| Whole-table CSV/NDJSON scan | `stury --sql 'SELECT ... FROM _' file.csv` | `stury 'for r in inputs { ... }' file.csv` |

### Key differences from `SQL`

1. **Nested documents are first-class:** `sq` navigates nested objects, arrays, slices, XML attributes (`.&attr`), and YAML/TOML comments (`.@comment*`) directly without flattening everything into rectangular rows.
2. **Two-valued conditions instead of SQL 3-valued `UNKNOWN`:** In `sq`, `null` and `absent` are falsy in `where`, `if`, `and`, `or`, and `not`. Ordering comparisons (`< <= > >=`) against `null` return `false`, and against `absent` raise a runtime error (coalesce with `??` or test with `present()`). Non-boolean values in conditions are runtime errors.
3. **Tabular fast path with dynamic fallback:** Eligible `for` / `group` / `join` / `over (...)` / `order by` / `limit` queries over CSV, Parquet, Arrow, NDJSON, `.sty`, and `.dbsty/` lower directly to `stury`'s vectorized morsel engine — the same execution engine backing `--sql`.
4. **Built-in updates, checks, and search:** Beyond read-only querying, `sq` handles lossless `update { ... }` overlays, in-memory `doc update { ... }`, `shape` + `check { ... }` validation, inline `~peg{ ... }` grammars, and universal `search(...)`.
5. **Mix SQL and `sq` freely:** Use `~sql{ ... }` inside `sq` or `~sq{ ... }` inside `stury --sql` whenever a query benefits from both.

---

## See also

- [Getting Started with `sq`](getting-started.md)
- [Expressions, Types, Closures, Modules & Embeds](expressions.md)
- [Queries, Joins, Grouping & Windows](queries-and-joins.md)
- [Patterns and Universal Search](patterns-and-search.md)
- [Lossless Updates & Semantic Facts](update-and-facts.md)
