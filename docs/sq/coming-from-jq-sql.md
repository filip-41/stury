# Coming from `jq` and `SQL`

If you already use `jq` or `SQL`, most `sq` constructs map directly to idioms you know — with a few intentional improvements around explicit inputs, missing values, sequences, and lossless edits.

---

## `jq` to `sq` cheat-sheet

| Task | `jq` | `sq` |
| --- | --- | --- |
| Identity (whole document / record) | `.` | `input` |
| Field access | `.foo.bar` | `input.foo.bar` |
| Suppress wrong-type access errors | `.foo.bar?` | `input?.foo?.bar` |
| Index / negative index | `.items[0]`, `.items[-1]` | `input.items[0]`, `input.items[-1]` |
| Slice | `.items[1:4]` | `input.items[1:4]` |
| Iterate array elements | `.items[]` | `input.items[*]` |
| Default / fallback value | `.port // 8080` | `input.port ?? 8080` |
| Filter single record | `select(.ok)` | `if input.ok then input` or `for r in [input] { where r.ok; yield r }` |
| Filter array elements | `.items[] \| select(.active)` | `for x in input.items { where x.active; yield x }` |
| Map over array (produce array) | `map(.name \| ascii_downcase)` | `[lower(input[*].name)]` or `[for x in input { yield lower(x.name) }]` |
| Map over elements (stream) | `.tags[] \| ascii_downcase` | `lower(input.tags[*])` |
| Chain function calls | `.name \| trim \| ascii_downcase` | `lower(trim(input.name))` |
| Object construction & shorthand | `{name, team: .team}` | `{ s.name, s.team }` or `{ name: s.name, team: s.team }` |
| Omit missing key when building object | `if has("x") then {x: .x} else {} end` | `{ x: input.x }` (`absent` entries are skipped automatically) |
| Length of array / string / object | `length` | `count(arr)`, `codepoint_length(s)` / `byte_length(s)`, `entry_count(obj)` |
| Object keys / values / entries | `keys`, `[.[]]`, `to_entries` | `keys(obj)`, `values(obj)`, `members(obj)` |
| Build object from entries | `from_entries`, `with_entries(.value += 1)` | `from_members(seq)`, `from_members(for {key, value} in members(obj) { yield { key, value: value + 1 } })` |
| Test key existence | `has("k")` | `has(obj, 'k')` or `present(obj.k)` |
| Group and aggregate | `group_by(.team) \| map({team: .[0].team, n: length})` | `group x in input by team = x.team into rows { yield { team, n: count(rows) } }` |
| Sort by expression | `sort_by(.score) \| reverse` | `for x in input { order by x.score desc; yield x }` |
| Unique elements | `unique` | `distinct(input)` |
| Join strings | `join(", ")` | `str_join(input, ', ')` |
| String interpolation | `"\(.id): \(.name)"` | `f"{input.id}: {input.name}"` |
| CLI parameter (`--arg env prod`) | `$env` | `args.env` |
| External file (`--with u=users.csv`) | `$u` | `sources.u` |
| Lossless in-place edit | `stury edit '.a = 1 \| del(.b)'` | `stury edit --sq 'set input.a = 1; drop input.b'` |
| Collect framed stream (NDJSON / CSV) | `stury -s 'length' file.ndjson` | `stury -s --sq 'count(inputs)' file.ndjson` |

### Key differences from `jq`

1. **Explicit `input` instead of implicit `.`:** Every expression names what it reads (`input.user.name`), so nested `for`, `group`, `join`, and `def` scopes never shadow an implicit dot.
2. **`??` only coalesces `null` and `absent` (never `false`):** In `jq`, `false // true` evaluates to `true`. In `sq`, `false ?? true` evaluates to `false`, because `false` is a present boolean value.
3. **Strict `absent` vs `null`:** Missing keys evaluate to `absent`, not `null`. `absent == null` is `false`, `present(null)` is `true`, and `present(absent)` is `false`. See [Expressions and Values](expressions.md#absent-vs-null).
4. **Prefix function calls with explicit `()`:** Write `count(xs)` and `lower(trim(s))` rather than bare names. Bare names are always variables or host bindings, never zero-arg function calls. Passing a Sequence to a single-value parameter auto-maps element-wise (`distinct(lower(trim(input.tags[*])))`).
5. **Explicit `[*]` and Value vs Sequence separation:** In `jq`, any expression can silently emit 0, 1, or N values. In `sq`, sequences are explicit (`[*]`, `for ... yield`, `inputs`, `search`, `zip`) and statically checked at compile time.
6. **Framed inputs (`input` vs `inputs`):** Just like `jq`, framed formats (NDJSON, CSV, TSV, Parquet, Arrow, spreadsheets) evaluate once per record with `input` bound to one row. Pass `-s` / `--slurp` to evaluate once across the entire stream via the `inputs` sequence.
7. **`%` on non-integers is a true remainder:** `7 % 2.5` is `2` and `7.5 % 2` is `1.5`, where `jq` truncates both operands to integers and answers `1`. Two integers stay exact and keep the dividend's sign (`-7 % 3` is `-1`).

---

## `SQL` to `sq` cheat-sheet

| Task | `SQL` (`stury --sql`) | `sq` (`stury --sq`) |
| --- | --- | --- |
| Select & filter | `SELECT id, name FROM input WHERE active` | `for r in input { where r.active; yield { r.id, r.name } }` |
| Computed column | `SELECT id, price * qty AS total FROM input` | `for r in input { let total = r.price * r.qty; yield { r.id, total } }` |
| Sort + paginate | `SELECT * FROM input ORDER BY score DESC NULLS LAST LIMIT 10 OFFSET 20` | `for r in input { order by r.score desc nulls last; limit 10; offset 20; yield r }` |
| Group + `HAVING` | `SELECT team, COUNT(*) AS n, SUM(cost) AS total FROM input GROUP BY team HAVING COUNT(*) > 1` | `group r in input by team = r.team into rows { where count(rows) > 1; yield { team, n: count(rows), total: sum(rows[*].cost) } }` |
| Whole-table aggregation | `SELECT COUNT(*) AS n, AVG(ms) AS avg_ms FROM input` | `group r in inputs into rows { yield { n: count(rows), avg_ms: avg(rows[*].ms) } }` (or `{ n: count(inputs), avg_ms: avg(inputs[*].ms) }`) |
| Inner join | `SELECT o.id, c.name FROM orders o JOIN customers c ON o.cid = c.id` | `for o in input.orders { join c in sources.customers on o.cid == c.id; yield { o.id, customer: c.name } }` |
| Left outer join | `SELECT o.id, c.name FROM orders o LEFT JOIN customers c ON o.cid = c.id` | `for o in input.orders { left_join c in sources.customers on o.cid == c.id; yield { o.id, customer: c.name ?? null } }` |
| Semi join (`EXISTS`) | `SELECT * FROM orders o WHERE EXISTS (SELECT 1 FROM paid p WHERE p.id = o.id)` | `for o in input.orders { semi_join p in sources.paid on o.id == p.id; yield o }` |
| Anti join (`NOT EXISTS`) | `SELECT * FROM orders o WHERE NOT EXISTS (SELECT 1 FROM paid p WHERE p.id = o.id)` | `for o in input.orders { anti_join p in sources.paid on o.id == p.id; yield o }` |
| Coalesce | `COALESCE(a, b, 0)` | `a ?? b ?? 0` |
| Conditional (`CASE`) | `CASE WHEN n >= 10 THEN 'big' ELSE 'small' END` | `if n >= 10 then 'big' elif n >= 5 then 'mid' else 'small'` (or `match` for patterns) |
| Pattern matching (`LIKE` / regex) | `name LIKE 'prod-%'` / `REGEXP_MATCHES(s, '...')` | `matches(name, ~g/prod-*/)` / `matches(s, ~r/.../)` |
| Set membership | `status IN ('ok', 'warn')` | `status in ['ok', 'warn']` |
| External file source | `FROM 'owners.csv' AS o` | `source owners = 'owners.csv';` (or `--with owners=owners.csv`) |
| Framed CSV/NDJSON table | `stury --sql 'SELECT ... FROM _' file.csv` (automatically table-framed) | `stury -s --sq 'for r in inputs { ... }' file.csv` (use `-s` + `inputs` for whole-file queries) |

### Key differences from `SQL`

1. **Nested documents are first-class:** `sq` navigates nested objects, arrays, slices, XML attributes, and YAML comments directly without flattening everything into rectangular rows.
2. **Two-valued conditions instead of SQL 3-valued `UNKNOWN`:** In `sq`, `null` and `absent` are falsy in `where`, `if`, `and`, `or`, and `not`. Ordering comparisons (`< <= > >=`) against `null` return `false`, and against `absent` raise a runtime error (coalesce with `??` or test with `present()`). Non-boolean values in conditions are runtime errors.
3. **Explicit `-s` for cross-row queries on CSV/NDJSON:** `stury --sql` automatically treats CSV/NDJSON as a table of rows. In `stury --sq`, framed formats stream one `input` record at a time by default; pass `-s` / `--slurp` and iterate `inputs` whenever you want cross-row `group`, `order by`, `limit`, or aggregates.
4. **Built-in updates, checks, and search:** Beyond read-only querying, `sq` also handles lossless `update { ... }` overlays, `shape` + `check { ... }` validation, and universal `search(...)`.
5. **Need window functions (`OVER (...)`), `PIVOT`, or `FULL OUTER JOIN`?** `stury --sql` remains available side by side, and you can embed `~sq{ ... }` directly inside SQL `FROM` clauses or expressions whenever you want both.
