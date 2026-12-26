# Stury Query (`sq`) Reference

`sq` is `stury`'s default query, declarative validation (`shape` + `check`), and lossless document-update (`update { ... }` / `doc update { ... }`) language.

Every `sq` program runs on `stury`'s unified execution engine:

- **Vectorized relational fast path:** Eligible `for` / `group` / `join` / `over (...)` / `order by` / `limit` queries over tabular sources (CSV, Parquet, Arrow, NDJSON, `.sty`, `.dbsty/`, spreadsheets) execute directly on `stury`'s parallel columnar morsel engine.
- **Iterative bytecode VM:** Dynamic tree expressions, closures, bounded recursion, pattern matching, `~peg` grammars, `check` rules, and `update` intent collection execute iteratively with explicit step (`10_000_000`), call-depth (`256`), and memory (`64 MiB`) budgets.
- **Lossless CST updates:** `update { ... }` and `doc update { ... }` collect snapshot intents, check for conflicting writes, and splice only the modified byte spans so untouched formatting and comments stay byte-for-byte intact.

## Quick Tour

```sq
# Querying and transforming structured data
for item in input.orders where item.total >= 100 {
  order by item.total desc
  limit 10
  yield { id: item.id, customer: item.customer, total: item.total }
}
```

```sq
# Grouping and analytical windows
group r in inputs by region = r.region into rows {
  let rev = sum(rows[*].amount)
  order by rev desc
  yield { region, revenue: rev, count: count(rows) }
}
```

```sq
# Lossless document update preserving comments & formatting
update {
  set input.server.port = 9090
  insert tls = true after input.server.port
  drop input.server.legacy_flag
}
```

## Documentation Guide

### Tutorials & Migration

- [Getting Started with `sq`](getting-started.md) — 5-minute hands-on tour across JSON, YAML, TOML, XML, CSV, and NDJSON
- [Coming from `jq` and `SQL`](coming-from-jq-sql.md) — side-by-side cheat-sheets and semantic differences

### Language Reference

- [Expressions, Types, Operator Precedence, Closures, Modules & Embeds](expressions.md)
- [Queries, Joins, Grouping (`rollup`/`cube`/`grouping_sets`) & Windows (`over`)](queries-and-joins.md)
- [Patterns and Universal Search (`match`, `matches`, `search`, `~r`, `~g`, `~p`, `raw`/`text`/`loc`)](patterns-and-search.md)
- [Parsing Expression Grammars (`~peg{ ... }`)](peg.md)
- [Structural Shapes & Declarative Validation (`shape` & `check`)](shapes-and-check.md)
- [Lossless Document Updates (`update` / `doc update`) & Semantic Facts](update-and-facts.md)
- [Standard Library & Builtin Functions](builtins.md)

## Top-Level Execution Modes

A `.sq` file or inline expression runs in one of three modes:

1. **Query:** Evaluates an expression and emits zero, one, or many values (top-level `absent` emits nothing).
2. **Update:** Explicit `update { ... }` block, or unwrapped update verbs (`set`, `insert`, `drop`, `rename`) under `stury edit --sq`.
3. **Check:** Explicit `check { ... }` block or shape-only program, or unwrapped `assert`/`warn`/`for`/boolean rules under `stury check --sq`.
