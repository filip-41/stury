# stury guides

These guides walk through common tasks end to end, with runnable commands and copy-paste setups. If you want a complete flag or language lookup instead, check the [CLI reference](../cli.md) or the [`sq` reference](../sq/README.md).

## Getting started and moving over from other tools

- [Using stury if you know yq, jq, DuckDB, Miller, xmllint, htmlq, or taplo](coming-from-other-tools.md): Side-by-side translations for everyday commands across YAML, JSON, CSV, Parquet, XML, HTML, and TOML, plus honest notes on where each tool fits best.
- [Getting started with `sq`](../sq/getting-started.md): Five-minute walkthrough of `stury`'s `sq` query, validation, and lossless update language.
- [Coming from `jq` and `SQL`](../sq/coming-from-jq-sql.md): Cheat sheets for translating `jq` filters and SQL queries into `sq`.

## Editing and merging files safely

- [Lossless config, markup, and spreadsheet editing](lossless-editing.md): Update YAML, TOML, JSONC, XML, HTML, HCL, INI, `.env`, `.properties`, Lua, Textproto, and Excel/ODS files while keeping comments, indentation, key order, and untouched formulas intact.
- [3-way structural merging and Git merge driver](merge.md): How `stury merge` combines config and data files semantically, handles keyed arrays like Kubernetes lists, and sets up Git via `--install-git`.
- [Querying and rewriting HTML and XML](html-and-xml.md): Extract content with CSS selectors and XPath, handle XML namespaces, validate DTD/XSD, and stream-rewrite large HTML5 pages with constant memory.

## Schemas and CI pipelines

- [Validating configs and enforcing rules in CI](ci-and-validation.md): Set up `stury.toml`, track existing issues with baselines, and emit SARIF, GitHub Actions, GitLab, or JUnit reports.
- [Schemas: validation, inference, breaking changes, and codegen](schemas-and-evolution.md): Infer schemas from sample data, catch breaking changes with verified counterexamples, plan migrations, and generate Rust, TypeScript, Python, or SQL types.

## Logs, streams, and tabular analytics

- [Parsing, tailing, and triaging logs](logs-and-streams.md): Native `logfmt`/CLF, NDJSON, compressed logs, `~peg` grammars, `--quarantine` for malformed rows, live `--follow` tailing, and `--every`/`--window` aggregation.
- [Querying and joining CSV, Parquet, Arrow, SQLite, Avro, ORC, and spreadsheets](tabular-and-analytics.md): Run stateless SQL across formats, join YAML or JSON with CSV/Parquet/SQLite, inspect headers without scanning, and work with `.xlsx` and `.ods` workbooks.
- [Using `.dbsty/` as a local database and search store](local-database.md): Import tables, query with SQL, add secondary and full-text BM25F search indexes, use `db search`/`get`/`delete`/`drop`, and know when `.dbsty/` fits versus Parquet or SQLite. *(Experimental)*
- [Anonymizing, synthesizing, and outlining data](anonymize-and-synth.md): Keyed deterministic pseudonymization (`stury anonymize`), privacy-aware synthetic data generation (`stury synth`), and budget-bounded structural outlines (`stury outline`).

## Integrations and automation

- [Using stury as an MCP server](mcp.md): Wire `stury mcp` into Claude Code, Claude Desktop, Cursor, or any MCP client, with workspace-jailed file paths, `stury_edit_batch`, `stury_outline`, and safe `dry_run` / `in_place` editing.
- [Using stury with AI Agents](../agent-skill.md): Recommended inspect/outline, read-only query, preview-diff, and schema-verify workflow for coding agents.
- [Interactive REPL, `serve` daemon, and `lsp`](repl-and-daemon.md): Explore unfamiliar files interactively with `stury repl`, keep compiled queries or `.dbsty/` warm with `stury serve`, or run offline editor diagnostics with `stury lsp`.
- [Using stury in Python with Polars, DuckDB, and Arrow](python-and-arrow.md): Zero-copy Arrow PyCapsule interop without requiring `pyarrow`, plus lossless config editing, schema checks, and `.dbsty/` from Python.
