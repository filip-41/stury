# Queries, Grouping, and Joins

`sq` models iteration, filtering, sorting, pagination, grouping, and multi-source joins as braced comprehension blocks (`for` and `group`) that compose cleanly and stream lazily.

---

## `for` blocks

A `for` block iterates an array or Sequence, binds each element to a pattern, optionally gates entry with a header `where <cond>` right before `{`, runs ordered body clauses, and ends with a single terminal (`yield`, `break`, or a nested `for`/`group` block):

```sq
# Concise header `where` gates which rows enter the block
for r in input.services where r.active {
  yield r.name
}

# Multi-stage pipeline: header `where` composes with `let`, joins, and body `where`
for o in input.orders where o.paid {
  let label = f"{o.name}-{o.id}"
  left_join c in sources.customers on o.cid == c.id
  where o.total > 10 and present(c)
  order by o.total desc, o.name asc nulls last
  limit 5
  offset 1
  yield { o.id, label, customer: c.name ?? null }
}
```

### Clause ordering and syntax

- An optional header `where <cond>` immediately before `{` is semantically identical to a leading `where <cond>` inside `{ ... }` (including full scan and Parquet predicate pushdown). Bare `where <cond>` clauses inside `{ ... }` remain valid for multi-stage filtering — especially after `let` bindings or `left_join` — and compose naturally with a header `where`.
- Clauses on separate lines need no semicolons; `;` separates clauses written on a single line.
- `let`, `where`, and join clauses (`join`, `left_join`, `semi_join`, `anti_join`) may appear in any order **before** `order by`, `limit`, and `offset`.
- `where` or join clauses after `order by`, `limit`, or `offset` are compile-time errors.
- Pattern destructuring works directly in the `for` header: `for { name, replicas } in input.services { ... }`.

### `order by`

`order by` performs a stable total-order sort over one or more comma-separated sort keys:

```sq
order by o.priority desc, o.updated_at asc nulls last, o.id asc
```

- Direction defaults to `asc`; specify `desc` for descending order.
- `nulls first` and `nulls last` control placement of `null` and `absent` sort keys explicitly.
- When paired with `limit` (and optional `offset`), `sq` automatically uses a bounded top-k heap collector instead of sorting the full dataset.

### `limit` and `offset`

- `limit` and `offset` expressions evaluate **once in the enclosing scope** (they cannot reference per-row or per-group bindings) and must produce non-negative integers (never `absent`).
- **`limit` must precede `offset` in clause order** (`order by` -> `limit` -> `offset`; writing `offset` before `limit` is a compile-time error). At runtime, **`offset` is applied before `limit`**, matching SQL: `limit 5; offset 10` skips the first 10 rows and emits up to 5 rows after them.

### `yield` vs `break` vs nested terminals

| Terminal | Block category | Behavior |
| --- | --- | --- |
| `yield expr` | **Sequence** | Emits each non-`absent` result; `absent` items are omitted, and yielding a Sequence flattens it into the outer stream. |
| `break expr` | **Value** | Evaluates `expr` on each surviving row and **stops immediately** on the first non-`absent` value (triggering early-stop execution). Evaluates to `absent` if no iteration produces a non-`absent` value. Exits only its immediately enclosing `for` or `group`. |
| Nested `for` / `group` | Inherited | Propagates the nested block's category and results cleanly without extra flattening boilerplate. |

```sq
# Find the first unhealthy service and stop scanning immediately
for s in input.services where not s.healthy {
  break { s.name, reason: s.error ?? 'unknown' }
}
```

---

## `group ... into rows`

`group` partitions rows into groups and exposes each group's rows as a **Sequence** binding (`rows`) alongside any group key bindings.

### Standalone `group`

An optional header `where <cond>` right before `{` filters groups (acting like SQL `HAVING`) and composes with any `let` and `where` clauses inside the block:

```sq
group o in input.orders by region = o.region, tier = o.tier ?? 'standard' into rows where count(rows) >= 2 {
  order by sum(rows[*].total) desc
  yield {
    region,
    tier,
    orders: count(rows),
    revenue: sum(rows[*].total),
    avg_order: avg(rows[*].total) | round(2),
  }
}
```

- `by` accepts one or more comma-separated keys (`name = expr` or unnamed `expr`).
- Omit `by ...` to aggregate the entire input as a single group:

```sq
group r in inputs into rows {
  yield { n: count(rows), total: sum(rows[*].amount), p95: percentile(rows[*].amount, 0.95) }
}
```

### Nested `group` inside `for`

Use a nested `group` as the terminal of a `for` block when you want to filter, join, or compute `let` values before grouping:

```sq
for o in input.orders where o.paid {
  left_join c in sources.customers on o.cid == c.id
  group o by region = c.region ?? 'unknown' into rows where count(rows) > 1 {
    order by region asc
    yield { region, n: count(rows), revenue: sum(rows[*].total) }
  }
}
```

### Group scoping rules

- Inside a nested `group` body, enclosing `for` row variables are **out of scope** — only group keys, the `into` sequence (`rows`), and outer declarations/`let` bindings are visible.
- In a standalone `group pat in seq by ... into rows [where cond] { ... }`, `pat` is in scope only inside the `by` key expressions, not inside the header `where` or `{ ... }`.
- `rows` has static category **Sequence**, so aggregates (`count(rows)`, `sum(rows[*].amt)`) consume it directly while single-value builtins reject it at compile time (unless piped with auto-map or collected with `[rows]`).
- Group bodies support optional header `where` (immediately before `{`) as well as body `let`, `where` (both acting as SQL `HAVING`), `order by`, `limit`, `offset`, and `yield`/`break`.

---

## Joins

Join clauses appear inside `for` blocks before `order by`/`limit`/`offset`:

| Clause | Semantics | Right-side bindings |
| --- | --- | --- |
| `join pat in expr on cond` | Inner join: emits one combined row for every matching right-side row. | Always bound to matched row. |
| `left_join pat in expr on cond` | Left outer join: keeps every left row; if no right row matches, emits once with right bindings set to `absent`. | Bound to matched row or `absent` (test with `present(c)` or coalesce with `c.name ?? null`). |
| `semi_join pat in expr on cond` | Keeps left rows that have **at least one** matching right row (emitted once per left row). | In scope inside `on` only. |
| `anti_join pat in expr on cond` | Keeps left rows that have **no** matching right row. | In scope inside `on` only. |

```sq
# Enrich services with owner info, keeping only services that have no open incident
for s in input.services {
  left_join o in sources.owners on s.team == o.team
  anti_join inc in sources.incidents on inc.service == s.name and inc.open
  yield {
    service: s.name,
    team: s.team,
    owner: o.owner ?? 'unassigned',
    has_owner: present(o),
  }
}
```

### Join execution details

- `on` uses standard two-valued `sq` condition semantics (`null` and `absent` are falsy).
- Equality conjuncts (`left_key == right_key`) automatically build a shared hash index (`query.Hash_Index`) for O(N + M) evaluation, with deterministic left-then-right output order.
- Non-equi joins (such as range joins `a.ts >= b.start and a.ts < b.end`) and lateral joins (where the right source expression depends on a left binding) automatically fall back to nested-loop evaluation.
- For right or full outer joins, swap the left and right sides or use `stury --sql` (which can embed `~sq{ ... }` sources directly).

---

## External sources (`source`, `sources`, `--with`)

Combine multiple files — even in completely different formats — using `--with` on the CLI or `source` declarations in a `.sq` program:

```sh
# Bind auxiliary files on the command line
stury --sq --with owners=docs/demo/files/owners.csv \
  'for s in input.services { join o in sources.owners on s.team == o.team; yield { s.name, o.owner } }' \
  docs/demo/files/services.yaml
```

Inside a `.sq` file, you can also declare sources statically (and optionally validate them against a `shape`):

```sq
shape Owner { team: string, owner: string }

source owners: [Owner] = 'docs/demo/files/owners.csv';

for s in input.services {
  left_join o in owners on s.team == o.team
  yield { s.name, owner: o.owner ?? 'none' }
}
```

- `--with NAME=[FORMAT:]PATH` populates `sources.<NAME>` and satisfies a matching `source NAME = ...;` declaration (paths passed to `--with` always resolve against the current working directory).
- When a `sq` program is loaded via `-f /path/to/script.sq` (in query, `check`, or `edit` modes), relative `source` paths (e.g. `source owners = 'owners.csv';`) resolve relative to `/path/to/` (the `.sq` script's directory). Inline `--sq` expressions and `-f -` resolve relative `source` paths against the current working directory.
- Single-document sources bind to their document value; framed sources (CSV, TSV, NDJSON, Parquet, Arrow, spreadsheets) load as an array of row objects.
- External sources participate in demand analysis, so only referenced fields are projected when scanning large lookup files.
- Host-provided source providers use call syntax: `source events = provider(args...);`.
- CLI parameters passed via `--arg NAME VALUE` (string) and `--argjson NAME JSON` (typed JSON) are available on the prebound `args` object (`args.env ?? 'dev'`, `args.limit ?? 20`).
- When embedding `sq` inside jq or `--sql` (`~sq{ ... }`), `--sq-shadowing-keywords` (and `stury.toml` `[defaults].sq_shadowing_keywords`) applies to the embedded `sq` body, and runtime errors are prefixed with `~sq: `. When an embedded body itself contains `}` or `}#`, use hash-delimited raw braces `~sq#{ ... }#` or `~sq##{ ... }##`.

---

## Framed vs slurped execution (`input` vs `inputs`)

Stury treats data formats in two framing modes:

| Mode | Formats | Default behavior | Slurped (`-s` / `--slurp`) |
| --- | --- | --- | --- |
| **Single-document** | JSON, JSONC, JSON5, YAML (single doc), TOML, XML, HTML, HCL, INI, dotenv | Evaluates once with `input` = the document. | `inputs` = Sequence of all input documents (across concatenated docs or multiple files). |
| **Framed records** | NDJSON, `--seq` (JSON-seq), CSV, TSV, Plain DSV, Parquet, Arrow IPC, XLSX/ODS (single sheet), multi-doc YAML, CBOR/MessagePack sequences | Evaluates **once per record** with `input` = the current row/record (streaming with bounded memory). | Evaluates **once** across the entire stream with `inputs` = lazy Sequence of all records. |

### Patterns for framed streams

```sh
# 1. Per-record filter & transform (streaming, bounded memory):
#    Top-level `absent` emits nothing, so `if` without `else` filters records.
stury --sq -c 'if input.ms >= 100 then { input.url, input.ms }' docs/demo/files/access.ndjson

#    Equivalently, wrap `input` in a 1-element `for` block to use `let` and `where`:
stury --sq -c '
  for r in [input] {
    let u = parse_url(r.url)
    where u.path == "/cart"
    yield { path: u.path, ms: r.ms }
  }
' docs/demo/files/access.ndjson

# 2. Whole-stream aggregation, sorting, or grouping (pass -s and use `inputs`):
stury -s --sq -c '
  for r in inputs {
    order by r.ms desc
    limit 2
    yield r
  }
' docs/demo/files/access.ndjson
```

> **Note:** On multi-file runs without `-s`, each file is processed in order (use `--each` to prefix output lines with `FILE:`). With `-s`, `inputs` yields records from every input file in order as one Sequence. Referencing `inputs` without `-s`/`--slurp` (and without `-n`) prints a one-time warning on stderr (`'inputs' is empty without -s/--slurp`).
