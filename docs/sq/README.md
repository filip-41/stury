# Stury Query (`sq`) reference

`sq` is `stury`'s language for querying structured data, writing declarative checks (`shape` and `check`), and making lossless document updates (`update { ... }` and `doc update { ... }`). Pass `--sq` on the CLI, load a `.sq` file with `-f`, or set `query_lang = "sq"` under `[defaults]` in `stury.toml` to make it your default.

How `sq` executes your query depends on the input:

- On tabular data (CSV, Parquet, Arrow, NDJSON, `.sty`, `.dbsty/`, spreadsheets), eligible `for`, `group`, `join`, `over (...)`, `order by`, and `limit` queries run directly on `stury`'s parallel columnar engine.
- On nested documents, closures, recursion, pattern matching, `~peg` grammars, `check` rules, and `update` blocks, `sq` runs on an iterative bytecode VM with step (`10_000_000`), call-depth (`256`), and memory (`64 MiB`) limits.
- In update mode, `update { ... }` checks for conflicting edits and rewrites only the changed byte spans, keeping untouched comments and formatting intact.

## Quick tour

```sq
# Querying and transforming structured data
for item in input.orders where item.total >= 100 {
  order by item.total desc
  limit 10
  yield { id: item.id, customer: item.customer, total: item.total }
}
```

```sq
# Grouping and aggregating across a stream
group r in inputs by region = r.region into rows {
  let rev = sum(rows[*].amount)
  order by rev desc
  yield { region, revenue: rev, count: count(rows) }
}
```

```sq
# Lossless document update keeping comments and formatting intact
update {
  set input.server.port = 9090
  insert tls = true after input.server.port
  drop input.server.legacy_flag
}
```

## Documentation map

### Tutorials and migration

- [Getting started with `sq`](getting-started.md): Five-minute hands-on tour across JSON, YAML, TOML, XML, CSV, and NDJSON.
- [Coming from `jq` and `SQL`](coming-from-jq-sql.md): Side-by-side cheat sheets and key differences.

### Language reference

- [Expressions, types, precedence, closures, modules, and embeds](expressions.md)
- [Queries, joins, grouping (`rollup`/`cube`/`grouping_sets`), and windows (`over`)](queries-and-joins.md)
- [Patterns and universal search (`match`, `matches`, `search`, `~r`, `~g`, `~p`, `raw`/`text`/`loc`)](patterns-and-search.md)
- [Parsing Expression Grammars (`~peg{ ... }`)](peg.md)
- [Structural shapes and declarative validation (`shape` and `check`)](shapes-and-check.md)
- [Lossless document updates (`update` / `doc update`) and semantic facts](update-and-facts.md)
- [Standard library and builtin functions](builtins.md)

## Top-level execution modes

A `.sq` file or inline expression runs in one of three modes:

1. **Query:** Evaluates an expression and prints zero, one, or many values (top-level `absent` prints nothing).
2. **Update:** An explicit `update { ... }` block, or bare update statements (`set`, `insert`, `drop`, `rename`) under `stury edit --sq`.
3. **Check:** An explicit `check { ... }` block, a shape-only file, or bare `assert`/`warn`/`for`/boolean rules under `stury check --sq`.
