# Using stury if you know yq, jq, DuckDB, Miller, xmllint, htmlq, or taplo

Tools like `jq`, `yq`, `DuckDB`, `Miller`, `qsv`, `xmllint`, `htmlq`, and `taplo` have earned their place in shell workflows for good reason. Each one is fast, reliable, and backed by years of muscle memory.

This guide is a translation sheet for when you already know those tools and want to carry your habits into `stury`, whether to keep one binary across formats, join YAML with CSV or Parquet, or edit configs without losing comments. Because `stury` uses `jq` syntax as its default bare query language (`--jq`), most of your existing filter patterns work right away across JSON, YAML, TOML, XML, and tabular files.

## Coming from `yq`

If you reach for `yq` to query YAML, TOML, or XML, convert between formats, or update config keys in scripts, the biggest difference in `stury` is that read-only queries and formatting-preserving edits are separate subcommands: bare `stury` queries, `stury edit` updates files without disturbing comments or indentation, and `stury fmt` reformats or converts between formats.

| Task | `yq` | `stury` |
| --- | --- | --- |
| Read a YAML field (raw string) | `yq -r '.service.name' app.yaml` | `stury -r '.service.name' app.yaml` |
| Read across multi-doc YAML | `yq '.name' multi.yaml` | `stury -r '.name' multi.yaml` |
| Update a field in place, keeping comments | `yq -i '.service.replicas = 4' app.yaml` | `stury edit -i '.service.replicas = 4' app.yaml` |
| Preview an edit as a diff first | `diff <(cat app.yaml) <(yq '.service.replicas = 4' app.yaml)` | `stury edit --diff '.service.replicas = 4' app.yaml` |
| Convert YAML to JSON | `yq -o=json app.yaml` | `stury fmt --to json app.yaml` |
| Convert YAML to TOML | `yq -o=toml app.yaml` | `stury fmt --to toml app.yaml` |
| Semantic diff of two YAML files | `diff <(yq -P 'sort_keys(..)' a.yaml) <(yq -P 'sort_keys(..)' b.yaml)` | `stury diff a.yaml b.yaml` |
| 3-way structural merge | *(external merge tool)* | `stury merge --key name base.yaml ours.yaml theirs.yaml` |

For example, editing a YAML file with comments:

```yaml
# Main API config
service:
  name: api
  replicas: 2 # keep >= 2 in prod
```

```sh
stury edit '.service.replicas = 4' app.yaml
```

```yaml
# Main API config
service:
  name: api
  replicas: 4 # keep >= 2 in prod
```

Only the changed value is rewritten. Header comments, inline comments, key order, and indentation on untouched lines stay as written. For multi-doc YAML files (`---` separated), queries stream each document automatically:

```sh
stury -r '.name' multi.yaml
```

## Coming from `jq`

`stury`'s default query language is `jq` (`--jq`), covering the `jq` 1.8.2 filter language and flags (`-r`, `-c`, `-S`, `-s`, `-n`, `-e`, `-f`, `-L`, `--arg`, `--argjson`, `--rawfile`, `--slurpfile`, `--stream`). Most everyday filters run unchanged:

```sh
stury -r '.items[] | select(.active) | .name' data.json
```

And the same filter works on YAML, TOML, JSONC, CSV, Parquet, or CBOR because `stury` detects the input format automatically from file extensions or content.

### Intentional differences from `jq`

A few edge cases behave differently by design (see the full list in the [CLI reference](../cli.md#differences-from-jq-182)):

- JSON input is strict RFC 8259 by default: leading decimal zeros (`01`) and lone UTF-16 surrogates are rejected across `json`, `jsonc`, and `json5`. Pass `--from jsonc` for comments and trailing commas, or `--from json5` for `NaN`/`Infinity`, hex numbers, single-quoted strings, and unquoted keys.
- Integer arithmetic stays exact past `2^53` instead of rounding through IEEE 754 doubles (non-integer decimals still use standard IEEE 754 `f64`, with no `decNumber` arbitrary-precision decimal mode):

  ```sh
  echo '{"id":9007199254740993}' | stury '.id + 1'
  # 9007199254740994
  ```

- Regular expressions run in linear time without backtracking blowups on nested quantifiers.
- Beyond the `jq` 1.8.2 standard library, `--jq` adds stats helpers (`avg`, `median`, `quantile`, `stddev`, `frequency`), set and table helpers (`union`, `intersect`, `except`, `pivot`, `melt`), and hashing/ID builtins (`sha256`, `md5`, `uuid_v4`, `uuid_v7`).

### When `--sq` is cleaner for multi-step queries

`jq` is hard to beat for short one-liners. When a query grows into multi-step grouping, joins across files, window functions, streaming NDJSON aggregations without `-s`, or reading format metadata like YAML comments (`.@comment_inline`) and XML attributes (`.&attr`), `stury`'s `--sq` language avoids deeply nested `group_by` and `map` chains:

```sh
# Same active-item filter in sq
stury --sq -r 'for x in input.items where x.active { yield x.name }' data.json

# Group and aggregate rows from CSV or JSON
stury --sq 'group r in input by team = r.team into rows {
  yield { team, orders: count(rows), total: sum(rows[*].amount) }
}' --table sales.csv
```

If you prefer `sq` as your default inside a repository, set `query_lang = "sq"` under `[defaults]` in `stury.toml`. See [Coming from `jq` and `SQL`](../sq/coming-from-jq-sql.md) for a complete syntax cheat sheet.

## Coming from `DuckDB`, `Miller` (`mlr`), or `qsv`

`DuckDB`, `Miller`, and `qsv` are great tools for tabular data. When you want quick stateless SQL, format conversion, or cross-format joins from the same binary you already use for JSON and YAML, reach for `--sql`, `fmt`, and `inspect`.

In `stury --sql`, the primary input file (or stdin) is bound to the table name `_` (or `input`).

| Task | `DuckDB` / `Miller` / `qsv` | `stury` |
| --- | --- | --- |
| Aggregate CSV as a terminal table | `duckdb -c "SELECT team, COUNT(*), SUM(amount) FROM 'orders.csv' GROUP BY team"` | `stury --sql 'SELECT team, COUNT(*) AS orders, SUM(amount) AS total FROM _ GROUP BY team ORDER BY total DESC' --table orders.csv` |
| Join CSV with a YAML lookup file | *(convert YAML first)* | `stury --sql 'SELECT o.id, u.name, o.amount FROM _ o JOIN users u ON o.user_id = u.id ORDER BY o.id' --with users=users.yaml --table orders.csv` |
| Convert CSV to Parquet | `duckdb -c "COPY (SELECT * FROM 'orders.csv') TO 'orders.parquet'"` | `stury fmt --to parquet orders.csv -o orders.parquet` |
| Convert NDJSON to CSV | `mlr --ijson --ocsv cat events.ndjson` | `stury fmt --to csv events.ndjson` |
| Inspect Parquet metadata without scanning | `duckdb -c "DESCRIBE SELECT * FROM 'orders.parquet'"` / `qsv headers` | `stury inspect orders.parquet` |
| Render a Markdown table | `mlr --icsv --omd cat orders.csv` | `stury --sql 'SELECT * FROM _' --to markdown orders.csv` |
| Quarantine malformed rows in a CSV/NDJSON stream | `qsv fixlengths` / custom filter | `stury --quarantine bad.ndjson --max-bad-rows 10 '.' events.ndjson` |

Cross-format joins work without intermediate conversion steps. Given `orders.csv` and `users.yaml`, pass `--with users=users.yaml`:

```sh
stury --sql 'SELECT o.id, u.name, o.amount FROM _ o JOIN users u ON o.user_id = u.id ORDER BY o.id' \
  --with users=users.yaml --table orders.csv
```

```text
┌─────┬───────┬────────┐
│ id  │ name  │ amount │
├─────┼───────┼────────┤
│ 101 │ Ada   │     40 │
│ 102 │ Grace │     75 │
│ 103 │ Ada   │     60 │
│ 104 │ Ken   │     25 │
└─────┴───────┴────────┘
(4 rows)
```

`stury inspect` reads only headers and footers in O(1) time without scanning file bodies: Parquet, Arrow IPC, ORC, Avro, `.sty`, `.dbsty/`, XLSX, and ODS return format, row counts, row groups/stripes, column types, and min/max statistics, while CSV/TSV returns the sniffed delimiter, quote/header settings, and inferred column types (without scanning the file to count rows).

## Coming from `xmllint` or `xmlstarlet`

`xmllint` and `xmlstarlet` have been standard XML utilities for decades. `stury` covers XPath 1.0, XML namespaces, DTD and XSD 1.0 validation, sandboxed XInclude expansion, formatting, and lossless edits.

| Task | `xmllint` / `xmlstarlet` | `stury` |
| --- | --- | --- |
| XPath 1.0 query | `xmllint --xpath '//book[@lang="en"]/title/text()' books.xml` | `stury --xpath -r '//book[@lang="en"]/title/text()' books.xml` |
| XPath with namespace prefix | `xmlstarlet sel -N a=http://www.w3.org/2005/Atom -t -v '//a:entry/a:title' feed.xml` | `stury --xpath --xpath-ns a=http://www.w3.org/2005/Atom -r '//a:entry/a:title/text()' feed.xml` |
| Validate internal DTD (`<!DOCTYPE>`) | `xmllint --valid --noout note.xml` | `stury check --dtd note.xml` |
| Validate external DTD | `xmllint --dtdvalid note.dtd --noout note.xml` | `stury check --dtd --schema note.dtd note.xml` |
| Validate against XSD 1.0 | `xmllint --schema books.xsd --noout note.xml` | `stury check --schema books.xsd note.xml` |
| Expand `<xi:include>` before querying | `xmllint --xinclude --xpath '//section/title/text()' main.xml` | `stury --xinclude --xpath -r '//section/title/text()' main.xml` |
| Pretty-print XML | `xmllint --format note.xml` | `stury fmt note.xml` |
| Edit an element in place, keeping comments | `xmlstarlet ed -L -u '/catalog/book[1]/price' -v '45.00' books.xml` | `stury edit -i '.catalog.book[0].price = "45.00"' books.xml` |

Three quick notes when moving XPath habits over:

- `stury --xpath` emits JSON strings by default (`"Data Systems"`), so add `-r` when you want raw unquoted text like `xmllint` or `xmlstarlet`.
- XPath positions are 1-based (`book[1]`), while `stury edit` dot-paths are 0-based (`book[0]`; repeated sibling elements become arrays like `book[0]`, whereas a single child uses `.catalog.book.price`).
- `--xinclude` is sandboxed to the input file's directory by default (override with `--xinclude-base DIR`) and blocks URI schemes, symlinks escaping the sandbox, and inclusion cycles.

## Coming from `htmlq`

If you like `htmlq` for pulling links, text, or fragments out of HTML with CSS selectors, `stury --css` gives you the same selector workflow plus structured `json{}` and `table{}` extraction, and `stury rewrite --html` lets you stream-edit large HTML5 documents without loading a full DOM into memory.

| Task | `htmlq` | `stury` |
| --- | --- | --- |
| Extract element text | `htmlq -t 'h2' < page.html` | `stury --css 'h2 text{}' page.html` |
| Extract an attribute value | `htmlq -a href 'a[href]' < page.html` | `stury --css 'a[href] attr{href}' page.html` |
| Extract outer HTML | `htmlq 'a' < page.html` | `stury --css 'a html{}' page.html` |
| Extract element as structured JSON | *(post-process)* | `stury --css 'a json{}' page.html` |
| Parse an HTML `<table>` into row objects | *(post-process)* | `stury --css 'table table{}' page.html` |
| Strip tags or rewrite attributes while streaming | `htmlq --remove-nodes script < page.html` | `stury rewrite --html --remove 'script' --set-attr 'a[href^="https://"]' rel=noopener page.html` |

`stury --css` emits raw strings directly for `text{}`, `attr{name}`, and `html{}`, and JSON objects for `json{}` and `table{}`:

```sh
stury --css 'a[href] attr{href}' page.html
# https://example.com/docs
# /local

stury --css 'table table{}' page.html
# {
#   "Item": "Widget",
#   "Qty": "3"
# }
```

## Coming from `taplo`

`taplo` is a great TOML toolkit with a deep TOML-specific LSP ecosystem. `stury` ships its own lightweight stdio LSP server (`stury lsp`) covering offline schema diagnostics, hover, document symbols, completion, code actions, and lossless CST formatting across formats, and maps closely on CLI tasks:

| Task | `taplo` | `stury` |
| --- | --- | --- |
| Validate TOML (1.1 default) | `taplo check Cargo.toml` | `stury validate Cargo.toml` |
| Validate strict TOML 1.0 | `taplo check Cargo.toml` | `stury validate --from toml:1.0 Cargo.toml` |
| Format TOML to stdout | `taplo fmt -` | `stury fmt Cargo.toml` |
| Check formatting in CI | `taplo fmt --check Cargo.toml` | `stury fmt --check Cargo.toml` |
| Read a TOML value | `taplo get -f Cargo.toml package.version` | `stury -r '.package.version' Cargo.toml` |
| Edit a TOML value, keeping comments | *(manual or script)* | `stury edit -i '.package.version = "0.7.0"' Cargo.toml` |
| Validate TOML against JSON Schema | `taplo check --schema schema.json config.toml` | `stury check --schema schema.json config.toml` |

Like `yq` edits on YAML, `stury edit` on TOML keeps comments, table layouts, and untouched keys intact:

```sh
stury edit '.package.version = "0.7.0"' app.toml
```

```toml
# Service manifest
[package]
name = "billing"
version = "0.7.0" # bump on release
```

## Coming from `sqlite3`, `protoc`, `avro-tools`, `orc-tools`, or `pandoc`

| Task | Specialized tool | `stury` |
| --- | --- | --- |
| Read-only query or export from SQLite | `sqlite3 -csv app.sqlite "SELECT * FROM users"` | `stury --sql 'SELECT * FROM users' --to csv app.sqlite` |
| Join SQLite table with Parquet or CSV | *(import first)* | `stury --sql 'SELECT * FROM users u JOIN ext e ON u.id = e.id' --with ext=ext.parquet app.sqlite` |
| Decode protobuf wire bytes with `.proto` | `protoc --decode=pkg.Msg service.proto < msg.pb` | `stury fmt --from protobuf --proto service.proto --proto-message pkg.Msg --to textproto msg.pb` |
| Encode textproto to protobuf wire | `protoc --encode=pkg.Msg service.proto < msg.textproto` | `stury fmt --from textproto --proto service.proto --proto-message pkg.Msg --to protobuf msg.textproto` |
| Convert Avro OCF to JSON or inspect schema | `avro-tools tojson events.avro` / `getschema` | `stury fmt --to ndjson events.avro` / `stury inspect events.avro` |
| Inspect or query Apache ORC v0.12 | `orc-tools meta data.orc` / `data` | `stury inspect data.orc` / `stury --sql 'SELECT * FROM _ LIMIT 10' data.orc` |
| Convert Markdown to HTML or query headings | `pandoc README.md -t html` | `stury fmt --to html README.md` / `stury --css 'h2 text{}' README.md` |

## When you may still prefer a specialized tool

One multi-format binary is convenient, not a replacement for every specialized engine. You will still want dedicated tools in several situations:

- **DuckDB** when running heavy analytical queries over tens of millions of rows, wide multi-table joins, remote HTTP/S3 Parquet data lakes, or queries that rely on DuckDB extensions and full PostgreSQL-style SQL features.
- **ripgrep (`rg`)** when searching raw source code or plain-text files across directory trees by literal string or regex without parsing document structure.
- **SQLite or PostgreSQL** when an application needs concurrent multi-writer OLTP transactions, client/server connections, foreign-key constraints, or long-lived relational storage across processes.
- **Tool-specific ecosystems and specs**, such as `taplo`'s TOML-specific LSP features (schema catalog lookup), `jq`'s arbitrary-precision `decNumber` decimals, `xmllint`'s RelaxNG/Schematron validation, or `mlr`'s domain-specific tabular verbs when an existing pipeline already depends on them.

## Quick flag cheat sheet

| Goal | `stury` flag / subcommand |
| --- | --- |
| Query with `jq` *(default)* | `stury '.a.b' file` (or explicit `--jq`) |
| Query with `sq` | `stury --sq '...' file` (or `defaults.query_lang = "sq"` in `stury.toml`) |
| Query with stateless SQL | `stury --sql 'SELECT ... FROM _' file` |
| Join extra files in SQL or `sq` | `--with name=path` (or `--with name=yaml:path`) |
| Query with JSONPath / XPath / CSS | `--jsonpath`, `--xpath` (`--xpath-ns p=uri`), `--css` |
| Force input or output format | `--from FORMAT`, `--to FORMAT` |
| Pretty terminal or Markdown table | `--table` (`--to table`), `--to markdown` |
| Raw unquoted string output | `-r` / `--raw-output` |
| Compact single-line output | `-c` / `--compact-output` |
| Convert or format files | `stury fmt [--to FORMAT] [-i \| --check \| --diff]` |
| Lossless edit preserving comments | `stury edit [-i \| --diff] '.path = val' file` |
| Streaming HTML5 rewrite | `stury rewrite --html --remove SEL --set-attr SEL K=V file` |
| Semantic diff / 3-way merge | `stury diff old new`, `stury merge [--key COL] base ours theirs` |
| Syntax, DTD, XSD, or JSON Schema check | `stury validate file`, `stury check --schema S file`, `stury check --dtd file` |
| O(1) file metadata inspection | `stury inspect [--table] file` |

## See also

- [Getting started with `sq`](../sq/getting-started.md)
- [Coming from `jq` and `SQL`](../sq/coming-from-jq-sql.md)
- [Lossless config, markup, and spreadsheet editing](./lossless-editing.md)
- [3-way structural merging and Git merge driver](./merge.md)
- [Querying and rewriting HTML and XML](./html-and-xml.md)
- [Querying and joining CSV, Parquet, Arrow, and spreadsheets](./tabular-and-analytics.md)
- [CLI reference](../cli.md)
