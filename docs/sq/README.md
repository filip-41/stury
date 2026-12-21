# `sq` (Stury Query)

`sq` is stury's native, expression-oriented language for querying, transforming, losslessly editing, and validating structured data across every format stury supports — JSON, JSONC, JSON5, YAML, TOML, XML, HTML, CSV/TSV/DSV, CBOR, MessagePack, Arrow IPC, Parquet, XLSX/ODS, HCL, INI, dotenv, and `.bstury`.

A single `sq` program consists of ordered declarations (`shape`, `input: Shape`, `source`, `let`, `def`) followed by one top-level body:

- **An expression** — computes values or streams a lazy sequence of outputs (`stury --sq`).
- **A snapshot `update { ... }` block** — applies surgical, comment- and layout-preserving edits (`stury edit --sq`).
- **A declarative `check { ... }` block** — evaluates `assert` and `warn` rules with source provenance (`stury check --sq`).

Every program is statically checked before evaluation: expressions have a compile-time **Value** or **Sequence** category, patterns and `shape` contracts compile once up front, field reads on closed shapes are checked against their declared fields, and queries lower into stury's shared planner and streaming routes.

## Documentation guide

| Article | What it covers |
| --- | --- |
| [Getting Started](getting-started.md) | 5-minute hands-on tour with runnable `stury --sq` examples across JSON, YAML, TOML, XML, CSV, and NDJSON. |
| [Coming from jq & SQL](coming-from-jq-sql.md) | Side-by-side cheat-sheet translating everyday `jq` and `SQL` idioms into `sq`. |
| [Expressions and Values](expressions.md) | Values vs Sequences, `absent` vs `null`, safe accessors, strings, slices, three-way equality, sequence auto-mapping on calls, `def` functions, destructuring `let`, and contextual keywords / shadowing rules. |
| [Queries, Grouping, and Joins](queries-and-joins.md) | `for` blocks, `group ... into rows`, `join`/`left_join`/`semi_join`/`anti_join`, `source` / `--with`, and framed vs slurped execution (`input` vs `inputs`). |
| [Patterns and Universal Search](patterns-and-search.md) | Unified pattern grammar (`match` with `or`-patterns and guards, `matches()`, `~p{...}`, `~r/.../` with typed regex fragments `%{frag:name:int\|float\|bool}`, `~g/.../`, `~peg{...}`), universal `search()`, `raw()`, `text()`, and `loc()`. |
| [Parsing Expression Grammars (`~peg`)](peg.md) | Inline `~peg{ ... }` / `~peg#{ ... }#` grammars for custom configs, diffs, and logs — rules, `%skip`, tree builders, typed coercions, `parse()` / `try_parse()` / `search()` / `match`, limits, and cookbook. |
| [Lossless Updates and Metadata Facts](update-and-facts.md) | Snapshot `update { ... }` blocks, all 8 verbs (`set`, `drop`, `rename`, `insert`, `move`, `append`, `prepend`, `merge`), conflict checking, metadata facts (`.@comment`, `.&attr`, `with { ... }`), and cross-format portability. |
| [Shapes and Declarative Checks](shapes-and-check.md) | `shape` declarations, `input: Shape`, `source x: Shape`, rich native schema diagnostics, `check { assert / warn / for / on <view>: }`, and `stury check --sq`. |
| [Builtins Reference](builtins.md) | Complete organized reference of all `sq` builtins — aggregates, sequences, strings, regex, math, statistics, dates/durations, encodings/digests/addresses, reshaping, facts/provenance, and codecs. |
| [Design Decisions](design-decisions.md) | Settled language choices, their rationale, and deliberate non-features. |
| [Syntax & Keyword Reference](reference.md) | Concise grammar summary, hard/contextual keywords, operators, and diagnostics. |

## Quick CLI reference

```sh
# Query any format inline or from a .sq file (extension selects sq)
stury --sq 'for s in input.services { where (try_int(s.replicas) ?? 0) >= 2; yield { s.name, s.team } }' docs/demo/files/services.yaml
stury -f query.sq data.json

# Pass parameters (--arg / --argjson) and external sources (--with)
stury --sq --arg team core --with owners=docs/demo/files/owners.csv \
  'for s in input.services { where s.team == args.team; join o in sources.owners on s.team == o.team; yield { s.name, o.owner } }' \
  docs/demo/files/services.yaml

# Preview or apply a lossless snapshot update (update { ... } optional under edit --sq)
stury edit --sq --diff 'set input.server.port = 9090' docs/demo/files/server.toml
stury edit --sq -i 'update { set input.server.port = 9090 }' config.toml

# Run declarative checks (check { ... } optional under check --sq; lines on stderr, JSON with --report json)
stury check --sq 'assert input.server.port > 0 else "port must be positive"' docs/demo/files/server.toml
stury check --sq -f rules.sq --report json config.yaml

# Configure keyword/builtin shadowing policy (disabled | warn | enforce | strict-enforce)
stury --sq --sq-shadowing-keywords enforce -f query.sq data.json

# Embed sq inside jq or SQL
stury -c '.services | ~sq{ for s in input { where s.team == "core"; yield s.name } }' docs/demo/files/services.yaml
stury --sql "SELECT * FROM ~sq{ input.services[*] } WHERE team = 'core'" docs/demo/files/services.yaml
```

## See also

- [Native formats & language specification](../native.md) — `.bstury` binary container and `sq` overview
- [CLI reference](../cli.md) — global flags, formats, `stury.toml`, and exit codes
- [Man page](../stury.1) — `man ./docs/stury.1`
