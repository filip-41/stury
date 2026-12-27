# Queries, joins, grouping, and windows

`sq` supports relational queries (`for`, `group`, joins, and `over (...)` window functions) directly in the language. On tabular sources (CSV, Parquet, Arrow, NDJSON, `.sty`, `.dbsty/`, spreadsheets), eligible queries run on `stury`'s parallel columnar engine. On nested JSON, YAML, or XML trees, they run on the iterative VM without changing syntax.

## `for` blocks

```sq
for pat in source [where cond] {
  [let pat[: Type] = expr]
  [where cond]
  [join | left_join | right_join | full_join | semi_join | anti_join pat in rhs on cond]
  [order by expr [asc | desc] [nulls first | nulls last], ...]
  [limit expr]
  [offset expr]
  yield expr | for ... | group ...
}
```

- `where` can go in the header (`for r in input where r.active`) and/or inside the body after `let` or `join` clauses.
- `order by` accepts multiple sort keys, `asc`/`desc`, and `nulls first` / `nulls last`.
- `order by` paired with `limit` runs as a bounded top-K pass on tabular sources instead of sorting the entire input.
- `yield` can emit an object (`yield { id: r.id, total: r.total }`) or a scalar (`yield r.id`).

## Joins

Six join keywords work inside `for` blocks:

| Keyword | Behavior |
| --- | --- |
| `join` | Inner join |
| `left_join` | Left outer join (unmatched right side is `absent`/`null`) |
| `right_join` | Right outer join (unmatched left side is `absent`/`null`) |
| `full_join` | Full outer join |
| `semi_join` | Left semi join (keep left rows that match at least one right row) |
| `anti_join` | Left anti join (keep left rows with no match) |

```sq
source users = "users.csv"

for o in input {
  left_join u in users on o.user_id == u.id
  where o.amount > 0
  order by o.amount desc
  yield { order_id: o.id, user: u?.name ?? "unknown", amount: o.amount }
}
```

## Grouping (`group`, `rollup`, `cube`, `grouping_sets`)

`group` splits an input sequence into buckets bound to `into <name>` (a `Sequence` of the rows in each group):

```sq
group r in input by dept = r.dept, role = r.role into rows {
  where count(rows) >= 5
  order by dept asc
  yield {
    dept,
    role,
    headcount: count(rows),
    avg_salary: avg(rows[*].salary)
  }
}
```

### Multi-dimensional grouping

`group` supports SQL-style `rollup`, `cube` (capped at 12 keys to prevent combinatorial blowup), and `grouping_sets`:

```sq
# Hierarchical subtotals plus a grand total
group r in input by rollup(region = r.region, country = r.country) into rows {
  yield { region, country, total: sum(rows[*].sales) }
}

# All combinations of region and tier
group r in input by cube(region = r.region, tier = r.tier) into rows {
  yield { region, tier, n: count(rows) }
}

# Explicit grouping sets
group r in input by grouping_sets((region = r.region), (tier = r.tier), ()) into rows {
  yield { region, tier, n: count(rows) }
}
```

## Window functions (`over (...)`)

Use SQL-style `over (...)` clauses inside `yield` or `let` expressions in `for` blocks:

```sq
for r in input {
  yield {
    dept: r.dept,
    emp: r.emp,
    salary: r.salary,
    rn: row_number() over (partition by r.dept order by r.salary desc),
    running_total: sum(r.salary) over (
      partition by r.dept
      order by r.hired_at asc
      rows between unbounded preceding and current row
    ),
    prev_salary: lag(r.salary, 1) over (partition by r.dept order by r.hired_at asc)
  }
}
```

### Supported window functions

- **Ranking and distribution:** `row_number()`, `rank()`, `dense_rank()`, `percent_rank()`, `cume_dist()`
- **Aggregates:** `count()`, `count(x)`, `sum(x)`, `avg(x)`, `min(x)`, `max(x)`
- **Row navigation:** `first_value(x)`, `last_value(x)`, `nth_value(x, n)`, `lag(x[, offset[, default]])`, `lead(x[, offset[, default]])`

### Window modifiers and frames

- **Null handling:** `ignore nulls` or `respect nulls`
- **Frame units:** `rows`, `range`, or `groups`
- **Frame bounds:** `unbounded preceding`, `<N> preceding`, `current row`, `<N> following`, `unbounded following` (single bound or `between <start> and <end>`)
- **Frame exclusion:** `exclude current row`, `exclude group`, `exclude ties`, `exclude no others`

On tabular sources, compatible window specs are grouped together and sliding aggregates run in `O(P log P)` using segment trees.

## Streaming multi-document `inputs`

For multi-document formats (NDJSON, RFC 7464 JSON-seq, multi-doc YAML, CBOR, MessagePack), `inputs` streams all records directly without needing `-s`:

```sq
for doc in inputs where doc.level == "ERROR" {
  yield { ts: doc.ts, msg: doc.msg }
}
```
