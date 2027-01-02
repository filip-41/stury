# Querying and joining CSV, Parquet, Arrow, SQLite, Avro, ORC, and spreadsheets

When you need to aggregate a CSV export, join a YAML config with an owners sheet, inspect a Parquet or ORC file's columns without scanning it, query an existing SQLite database, or pull clean rows out of an Excel workbook, you usually do not want to spin up a database server or write a throwaway Python script. `stury` runs stateless SQL and `sq` queries directly over CSV, TSV, NDJSON, Parquet, ORC, Avro OCF, Arrow IPC, SQLite 3, `.sty`, YAML, JSON, `.xlsx`, and `.ods` files.

Dedicated tools still have their place: DuckDB is hard to beat for heavy analytical SQL over remote data lakes and rich SQL extensions, while `mlr` (Miller) and `qsv` are great CSV-focused toolkits. `stury` fits best when your work crosses between config formats, logs, spreadsheets, and columnar files in one CLI.

Here is a quick grouped query over [`playground/files/cities.csv`](../../playground/files/cities.csv):

```sh
stury --sql '
SELECT country, COUNT(*) AS cities, SUM(population) AS total_pop
FROM _
GROUP BY country
ORDER BY total_pop DESC
' --table playground/files/cities.csv
```

```text
┌─────────┬────────┬───────────┐
│ country │ cities │ total_pop │
├─────────┼────────┼───────────┤
│ NO      │      2 │    995000 │
│ SE      │      1 │    984000 │
└─────────┴────────┴───────────┘
(2 rows)
```

## Running stateless SQL across formats

Pass `--sql` to run a query against any tabular input (CSV, TSV, NDJSON, Parquet, ORC, Avro OCF, Arrow, SQLite 3, `.sty`, Excel, ODS, or flat JSON/YAML arrays). The primary input is bound as both `_` and `input`, so you do not have to repeat the filename inside your SQL.

For terminal reading and docs, three formatting flags pair well with `--sql`:

- `--table` (shorthand for `--to table`) prints an aligned box table, right-aligning numbers and dimming `null`. It samples the first 256 rows for column widths and streams the rest in constant memory.
- `--to markdown` prints a GitHub-flavored Markdown pipe table with no ANSI colors or row-count footer.
- `--max-width N` caps total line width on both `--table` and `--to markdown`, truncating wide cells with an ellipsis.

```sh
stury --sql 'SELECT city, country, population FROM input ORDER BY population DESC' \
  --to markdown playground/files/cities.csv
```

```markdown
| city      | country | population |
| --------- | ------- | ---------- |
| Stockholm | SE      |     984000 |
| Oslo      | NO      |     709000 |
| Bergen    | NO      |     286000 |
```

```sh
stury --sql 'SELECT city, country, population FROM _' \
  --table --max-width 28 playground/files/cities.csv
```

```text
┌────────┬────────┬────────┐
│ city   │ count… │ popul… │
├────────┼────────┼────────┤
│ Oslo   │ NO     │ 709000 │
│ Stock… │ SE     │ 984000 │
│ Bergen │ NO     │ 286000 │
└────────┴────────┴────────┘
(3 rows)
```

Note that `--table` is a shorthand for `--to table` and cannot be combined with another `--to` flag.

### Quick profiling with `SUMMARIZE`

To profile every column of an unfamiliar file in one pass (types, min/max, approximate unique count, average, row count, and null percentage), run `SUMMARIZE _`:

```sh
stury --sql 'SUMMARIZE _' --table playground/files/cities.csv
```

```text
┌─────────────┬─────────────┬────────┬───────────┬───────────────┬─────────────┬───────┬─────────────────┐
│ column_name │ column_type │ min    │ max       │ approx_unique │ avg         │ count │ null_percentage │
├─────────────┼─────────────┼────────┼───────────┼───────────────┼─────────────┼───────┼─────────────────┤
│ city        │ VARCHAR     │ Bergen │ Stockholm │             3 │ null        │     3 │               0 │
│ country     │ VARCHAR     │ NO     │ SE        │             2 │ null        │     3 │               0 │
│ population  │ BIGINT      │ 286000 │ 984000    │             3 │ 659666.6667 │     3 │               0 │
└─────────────┴─────────────┴────────┴───────────┴───────────────┴─────────────┴───────┴─────────────────┘
(3 rows)
```

### Subtotals with `ROLLUP` and `CUBE`

`GROUP BY` supports `ROLLUP(...)`, `CUBE(...)`, and `GROUPING SETS(...)` for subtotals and grand totals without writing `UNION ALL` queries by hand:

```sh
stury --sql '
SELECT country, city, SUM(population) AS pop
FROM _
GROUP BY ROLLUP(country, city)
ORDER BY country, city
' --table playground/files/cities.csv
```

```text
┌─────────┬───────────┬─────────┐
│ country │ city      │ pop     │
├─────────┼───────────┼─────────┤
│ NO      │ Bergen    │  286000 │
│ NO      │ Oslo      │  709000 │
│ NO      │ null      │  995000 │
│ SE      │ Stockholm │  984000 │
│ SE      │ null      │  984000 │
│ null    │ null      │ 1979000 │
└─────────┴───────────┴─────────┘
(6 rows)
```

Swap `ROLLUP(country, city)` for `CUBE(country, city)` when you also want subtotals across every combination of columns (such as per-city totals across countries). `CUBE` is capped at 12 columns (4,096 grouping sets) to prevent accidental combinatorial blowup.

### Window functions with `OVER (...)`

Standard window functions (`ROW_NUMBER()`, `RANK()`, `DENSE_RANK()`, `SUM()`, `AVG()`, `MIN()`, `MAX()`, `LAG()`, `LEAD()`, `FIRST_VALUE()`, `LAST_VALUE()`) work with `PARTITION BY`, `ORDER BY`, and frame clauses:

```sh
stury --sql '
SELECT city, country, population,
       ROW_NUMBER() OVER (PARTITION BY country ORDER BY population DESC) AS rank_in_country,
       SUM(population) OVER (PARTITION BY country) AS country_total
FROM _
ORDER BY country, rank_in_country
' --table playground/files/cities.csv
```

```text
┌───────────┬─────────┬────────────┬─────────────────┬───────────────┐
│ city      │ country │ population │ rank_in_country │ country_total │
├───────────┼─────────┼────────────┼─────────────────┼───────────────┤
│ Oslo      │ NO      │     709000 │               1 │        995000 │
│ Bergen    │ NO      │     286000 │               2 │        995000 │
│ Stockholm │ SE      │     984000 │               1 │        984000 │
└───────────┴─────────┴────────────┴─────────────────┴───────────────┘
(3 rows)
```

### Approximate sketches for large datasets

When exact distinct counts or exact percentiles would take too much memory, use `APPROX_COUNT_DISTINCT(col)` and `APPROX_QUANTILE(col, q)` (with `q` in `0.0` to `1.0`):

```sh
stury --sql '
SELECT COUNT(*) AS reqs,
       APPROX_COUNT_DISTINCT(ip) AS uniq_ips,
       APPROX_QUANTILE(ms, 0.50) AS p50_ms,
       APPROX_QUANTILE(ms, 0.90) AS p90_ms
FROM _
' --table latencies.ndjson
```

```text
┌──────┬──────────┬────────┬────────┐
│ reqs │ uniq_ips │ p50_ms │ p90_ms │
├──────┼──────────┼────────┼────────┤
│   10 │        5 │     50 │     90 │
└──────┴──────────┴────────┴────────┘
(1 row)
```

## Cross-format joins and multi-file unions

Use `--with name=[format:]path` (repeatable) to attach extra files as named tables or sources. Format auto-detection works from the file extension, or you can prefix the path with an explicit format such as `csv:` or `parquet:`.

### Joining JSON or YAML with CSV or Parquet in SQL

Flat JSON arrays, YAML sequences of mappings, and NDJSON files map directly to SQL tables. For example, joining a JSON lookup array (`[{"code":"NO","name":"Norway"}, ...]`) against a Parquet file:

```sh
stury --sql --with cities=parquet:cities.parquet --table '
SELECT c.city, k.name AS country, c.population
FROM cities AS c
LEFT JOIN _ AS k ON c.country = k.code
ORDER BY c.population DESC
' country_names.json
```

```text
┌───────────┬─────────┬────────────┐
│ city      │ country │ population │
├───────────┼─────────┼────────────┤
│ Stockholm │ Sweden  │     984000 │
│ Oslo      │ Norway  │     709000 │
│ Bergen    │ Norway  │     286000 │
└───────────┴─────────┴────────────┘
(3 rows)
```

### Joining nested YAML with CSV in `--sq`

Config files often wrap their list under a top-level key, like `services:` in [`playground/files/services.yaml`](../../playground/files/services.yaml). Reaching straight into `input.services` and joining it against [`playground/files/owners.csv`](../../playground/files/owners.csv) is cleanest in `--sq`, where `--with` bindings appear under `sources`:

```sh
stury --sq --with owners=playground/files/owners.csv --table '
for s in input.services {
  left_join o in sources.owners on s.team == o.team
  yield {
    name:     s.name,
    team:     s.team,
    owner:    o?.owner ?? "unassigned",
    replicas: to_int(s.replicas),
  }
}
' playground/files/services.yaml
```

```text
┌────────┬──────┬───────┬──────────┐
│ name   │ team │ owner │ replicas │
├────────┼──────┼───────┼──────────┤
│ api    │ core │ ada   │        3 │
│ web    │ core │ ada   │        2 │
│ worker │ data │ grace │        4 │
└────────┴──────┴───────┴──────────┘
(3 rows)
```

Notice how `to_int(s.replicas)` also normalizes the quoted `"4"` on `worker` into a real integer.

### Unioning multiple files, hidden `_file` / `_format` columns, brace globs & `read_*` table functions

Every file-backed SQL relation (positional files, `--with NAME=FILE`, `FROM '<glob>'`, and `read_*` table functions) attaches two virtual provenance columns: `_file` (the input path, or `<stdin>`) and `_format` (the detected format name, such as `csv`, `yaml`, or `parquet`). In row mode both are **hidden** by default so `SELECT *`, `NATURAL JOIN`, `DESCRIBE`, `SUMMARIZE`, `PIVOT`, and `UNPIVOT` stay clean, while remaining directly selectable by name (`SELECT _file, _format, * FROM _`). In `read_docs(...)` (document mode), both `_file` and `_format` are **visible** by default. Pass `--with-filename` (or `filename = true`) to promote `_file` into `SELECT *`, `format_col = true` in a table function to promote `_format`, and `--null-missing-columns` (or `union_by_name = true`) when newer files introduce extra columns that older files lack:

```sh
stury --sql --with-filename --null-missing-columns --table '
SELECT _file, city, country, population, metro_pop
FROM _
ORDER BY city
' q1.csv q2.csv
```

```text
┌────────┬───────────┬─────────┬────────────┬───────────┐
│ _file  │ city      │ country │ population │ metro_pop │
├────────┼───────────┼─────────┼────────────┼───────────┤
│ q1.csv │ Oslo      │ NO      │     709000 │ null      │
│ q2.csv │ Stockholm │ SE      │     984000 │   2400000 │
└────────┴───────────┴─────────┴────────────┴───────────┘
(2 rows)
```

`FROM '<glob>'` supports all readable formats as well as bounded `{a,b,c}` brace alternation (up to 64 expanded patterns, max nesting depth 4) and Hive partition discovery. For per-source options or explicit file lists (`['a.csv', 'b.csv']`), call any of the 33 parameterized table functions (`read_file`, `read_docs`, `read_csv`, `read_tsv`, `read_parquet`, `read_yaml`, `read_toml`, `read_json`, `read_ndjson`, `read_markdown`, `read_sheet`, `read_xlsx`, `read_ods`, `read_sqlite`, `read_protobuf`, etc.) with `key = val` or `key => val` options and `$param` bindings:

| Option | Applies to | Description |
| --- | --- | --- |
| `filename` / `format_col` | All `read_*` | Promote `_file` / `_format` into `SELECT *` (both `true` by default on `read_docs`). |
| `union_by_name` / `hive_partitioning` | All `read_*` | Union heterogeneous schemas by name (`false` default) / attach Hive `k=v/` partitions (`true` default). |
| `compression` | All `read_*` | `auto` (default), `none`, `gzip`, `zstd`, `lz4`, `bzip2`, or `xz`. |
| `mode` | All `read_*` | `'rows'` (default) or `'doc'` (`read_docs` is fixed to `'doc'`). |
| `format` | `read_file`, `read_docs` | Explicit format name (overrides per-file extension/content sniffing). |
| `delimiter`, `quote`, `header`, `all_strings`, `comment`, `ragged` | `read_csv`, `read_tsv`, `read_file` | CSV/TSV parsing controls (`header` also applies to spreadsheets; `all_strings` also applies to `read_markdown`). |
| `sheet`, `all_sheets`, `eval_formulas` | `read_sheet`, `read_xlsx`, `read_ods`, `read_file` | Worksheet selection, multi-sheet union (`_sheet`), and formula evaluation (`sheet`/`all_sheets` also apply to `read_markdown`, and `sheet` also aliases `table` on `read_sqlite`). |
| `view` / `table` | `read_markdown`, `read_sqlite` | Markdown relational view (`sections`, `tables`, `code`, `links`, `tasks`, `frontmatter`, `chunks`) or SQLite table name. |
| `proto`, `message` | `read_protobuf`, `read_file` | `.proto` schema path and root message name (both required together; omit both for schemaless wire decoding). |
| `multi_doc`, `yaml_schema`, `expand_env` | `read_yaml`, `read_cbor`, `read_msgpack`, `read_dotenv` | Multi-doc streaming (`true` default), YAML schema dialect, and `.env` `$VAR` expansion. |

```sh
# Explicit file list with per-source CSV options
stury --sql --table "
SELECT _file, city, population
FROM read_csv(['q1.csv', 'q2.csv'], delimiter = ',', union_by_name = true)
ORDER BY population DESC
"

# Cross-format join with per-source options
stury --sql --table "
SELECT y.service, s.budget, m.owner
FROM read_yaml('services/*.{yaml,yml}') y
JOIN read_sheet('budgets.xlsx', sheet = 'Q2', eval_formulas = true) s ON y.service = s.service
JOIN read_markdown('owners.md', view = 'tables') m ON y.service = m.service
"

# Uniform document mode across heterogeneous config/log formats: (_file, _format, _doc_index, doc Variant)
stury --sql --table "
SELECT _file, _format, doc->>'service' AS service
FROM read_docs('configs/**/*.{yaml,toml,json,log}')
WHERE _file LIKE 'configs/prod/%'
"
```

## CSV and TSV options

By default, `stury` sniffs the delimiter, quote byte, header presence, and column types on CSV and TSV files. When an export uses non-standard conventions (semicolons, comment banners, leading zeros in ZIP codes, or uneven trailing columns), override the sniffer with explicit flags:

| Flag | Purpose |
| --- | --- |
| `--header` / `--no-header` | Force a header row on or off (unnamed columns become `column0`, `column1`, ...). |
| `--delimiter CHAR` | Set input delimiter (single ASCII byte, or `tab` / `\t`). |
| `--quote CHAR` | Set quote character (default `"`). |
| `--all-strings` | Disable type inference so values like `"0042"` keep leading zeros. |
| `--comment CHAR` | Ignore lines starting with `CHAR` (for example, `#`). |
| `--ragged` | Pad short rows with `null` and trim extra columns instead of raising a parse error. |

For example, given `messy.csv`:

```text
# exported from legacy billing
0042;'Oslo, NO';709000
0099;'Bergen';286000;extra_note
```

Converting it to clean JSON:

```sh
stury fmt --no-header --delimiter ';' --quote "'" --comment '#' \
  --all-strings --ragged --to json messy.csv
```

```json
[
  {
    "column0": "0042",
    "column1": "Oslo, NO",
    "column2": "709000"
  },
  {
    "column0": "0099",
    "column1": "Bergen",
    "column2": "286000"
  }
]
```

When writing CSV or TSV output, three flags control formatting independently of the input settings:

- `--out-delimiter CHAR` changes the output separator (for example, `,` to `;` or `\t`).
- `--out-no-header` omits the header row on CSV, TSV, sheet, or table output.
- `--crlf` writes Windows `\r\n` line endings instead of `\n`.

```sh
stury fmt --to csv --out-delimiter ';' --out-no-header --crlf playground/files/cities.csv
```

```text
Oslo;NO;709000
Stockholm;SE;984000
Bergen;NO;286000
```

## Working with Excel (`.xlsx`/`.xlsm`) and OpenDocument (`.ods`) workbooks

Spreadsheets from finance and ops teams almost always have a title banner above the real header row, merged cells in the first column, hidden scratch tabs, and formulas with stale cached values. `stury` reads `.xlsx`, `.xlsm`, and `.ods` files directly (legacy binary `.xls` files must be converted to `.xlsx` or `.csv` first).

### Reading real-world workbooks

Start by listing the tabs and checking which ones are hidden with `stury inspect`:

```sh
stury inspect report.xlsx
```

```json
{
  "file": "report.xlsx",
  "format": "xlsx",
  "compression": "none",
  "bytes": 2106,
  "encoding": "binary",
  "confidence": "definite",
  "score": 100,
  "date_1904": false,
  "sheet_count": 2,
  "sheets": [
    {
      "index": 0,
      "name": "Summary",
      "hidden": false
    },
    {
      "index": 1,
      "name": "Scratch",
      "hidden": true
    }
  ]
}
```

Then combine the sheet-reading flags you need:

| Flag | Effect |
| --- | --- |
| `--sheet NAME_OR_INDEX` | Select a worksheet by name (`Summary`) or 0-based index (`0`). |
| `--all-sheets` | Export every sheet as `{ "SheetName": [...] }` with `fmt`, `--jq`, or `--sq` (cannot be combined with `--sheet`). |
| `--header-row N` | Use 0-based row `N` as column headers, skipping banner rows `0..N-1`. |
| `--eval-formulas` | Re-evaluate formulas instead of trusting cached XML values. |
| `--values-only` | Read cached and literal values only, skipping formula evaluation and stripping formula strings. |
| `--fill-merged` | Copy the top-left cell value into every cell of a merged range instead of leaving `null`. |
| `--skip-hidden-sheets` | Omit hidden worksheets when using `--all-sheets`. |
| `--skip-hidden-rows` | Drop rows marked hidden in the worksheet. |
| `--skip-hidden-cols` | Drop columns marked hidden in the worksheet. |

Here is a query over `report.xlsx` where row 0 is a title banner (`Q1 Report`), row 1 is the real header, `A3:A4` is merged (`Nordics`), column D and row 5 are hidden, and `total` holds formulas (`=B3*25`) whose cached values are `0`:

```sh
stury --sheet Summary --header-row 1 --fill-merged --eval-formulas \
  --skip-hidden-rows --skip-hidden-cols --table \
  --sql 'SELECT * FROM _' report.xlsx
```

```text
┌─────────┬───────┬───────┐
│ region  │ units │ total │
├─────────┼───────┼───────┤
│ Nordics │    10 │   250 │
│ Nordics │     4 │   100 │
└─────────┴───────┴───────┘
(2 rows)
```

Exporting all visible tabs of a workbook to JSON at once:

```sh
stury fmt --all-sheets --header-row 1 --skip-hidden-sheets --to json report.xlsx
```

### Writing clean `.xlsx` files

When generating spreadsheets for teammates from CSV, Parquet, NDJSON, or query output, pass `--to xlsx` with `-o FILE` (binary formats refuse to write straight to an interactive terminal unless you pass `-o`, redirect stdout, or add `--force`):

```sh
stury fmt --to xlsx \
  --out-sheet Cities \
  --xlsx-auto-width \
  --xlsx-autofilter \
  --xlsx-freeze-header \
  --xlsx-shared-strings \
  -o cities.xlsx playground/files/cities.csv
```

Those five flags name the worksheet (`--out-sheet`), size columns to fit their values (`--xlsx-auto-width`), attach an Excel auto-filter to the header row (`--xlsx-autofilter`), freeze the top row (`--xlsx-freeze-header`), and store repeated strings in a shared string table (`--xlsx-shared-strings`).

## Zero-scan inspection, keyed diffs, and format conversions

### Zero-scan inspection with `stury inspect`

`stury inspect` reads only file headers, footers, and schemas without scanning data rows. It works on Parquet, Arrow IPC (both file and stream framing), `.sty`, `.dbsty/` directories, `.xlsx`/`.ods`, and CSV/TSV files.

Pass `--table` for a quick overview across files, or omit it for full JSON details (including Parquet row-group codecs, null counts, and min/max statistics):

```sh
stury inspect cities.parquet
```

```json
{
  "file": "cities.parquet",
  "format": "parquet",
  "compression": "none",
  "bytes": 618,
  "encoding": "binary",
  "confidence": "definite",
  "score": 100,
  "rows": 3,
  "row_groups": 1,
  "columns": [
    { "name": "city", "type": "utf8", "nullable": true },
    { "name": "country", "type": "utf8", "nullable": true },
    { "name": "population", "type": "int64", "nullable": true }
  ],
  "row_group_details": [
    {
      "index": 0,
      "rows": 3,
      "compressed_bytes": 197,
      "columns": [
        { "name": "city", "codec": "snappy", "compressed_bytes": 75, "null_count": 0, "min": "Bergen", "max": "Stockholm" },
        { "name": "country", "codec": "snappy", "compressed_bytes": 55, "null_count": 0, "min": "NO", "max": "SE" },
        { "name": "population", "codec": "snappy", "compressed_bytes": 67, "null_count": 0, "min": 286000, "max": 984000 }
      ]
    }
  ]
}
```

```sh
# Compare metadata across files of the same format in a terminal table
stury inspect --table q1.parquet q2.parquet

# Or project common summary fields across self-describing container/workbook formats
# (CSV/TSV reports sniffed columns and delimiter without scanning rows, so `rows` is omitted)
stury inspect cities.parquet cities.arrow cities.sty cities.xlsx \
  | stury -s --table 'map({file, format, bytes, rows})'
```

### Keyed tabular diffs with `stury diff --key`

Line-based `diff` breaks down on CSV and Parquet files as soon as rows are reordered or stored in binary format. Pass `--key COL` (or a comma-separated composite key like `--key region,id`) to match rows by primary key across CSV, TSV, Parquet, Arrow, `.sty`, `.xlsx`, or `.ods`:

```sh
stury diff --key id --table old_cities.csv new_cities.csv
```

```text
┌────────────┬────────┬─────────────────┐
│ status     │ row    │ changed_columns │
├────────────┼────────┼─────────────────┤
│ + added    │      2 │                 │
│ - removed  │      2 │                 │
│ ~ modified │ 0 -> 0 │ population      │
└────────────┴────────┴─────────────────┘
(3 rows)
```

For plain-text diff lines plus a one-line summary footer, use `--stat` instead of `--table` (or `--to json` for scripts):

```sh
stury diff --key id --stat old_cities.csv new_cities.csv
```

```text
+ row 2
- row 2
~ row 0 -> 0: changed [population]
+1 added, -1 removed, ~1 modified, 1 unchanged
```

`stury diff` exits with `0` when the tables match and `1` when differences are found, which fits directly into CI checks.

### Converting between CSV, NDJSON, Parquet, ORC, Avro, Arrow IPC, and `.sty`

Use `stury fmt --to FORMAT` for single-file conversions between any tabular or columnar format:

```sh
stury fmt --to parquet      -o cities.parquet playground/files/cities.csv
stury fmt --to orc          -o cities.orc     playground/files/cities.csv
stury fmt --to avro         -o cities.avro    playground/files/cities.csv
stury fmt --to arrow        -o cities.arrow   playground/files/cities.csv
stury fmt --to arrow:stream -o cities.arrows  playground/files/cities.csv
stury fmt --to sty          -o cities.sty     playground/files/cities.csv
stury fmt --to ndjson       -o cities.ndjson  playground/files/cities.csv
```

Use `--to arrow` for random-access Arrow IPC files (`ARROW1` magic and footer) and `--to arrow:stream` when piping streaming Arrow IPC batches into another tool.

`fmt --to parquet|orc|avro|arrow|xlsx|ods|sty` takes a single input file. To combine several CSV or NDJSON files into one columnar file, run `--sql 'SELECT * FROM _'` instead:

```sh
stury --sql --null-missing-columns --to parquet -o all_cities.parquet \
  'SELECT * FROM _' q1.csv q2.csv
```

### Querying SQLite, Avro OCF, and Apache ORC

In addition to CSV, Parquet, and Arrow IPC, `stury` reads **SQLite 3** (`.sqlite`, `.sqlite3`, `.db`), **Apache Avro 1.11.1 OCF** (`.avro`), and **Apache ORC v0.12** (`.orc`) directly:

```sh
# Zero-import multi-table SQL join over an existing SQLite database
stury --sql '
SELECT u.name, COUNT(*) AS orders
FROM orders AS o
JOIN users AS u ON u.id = o.user_id
GROUP BY u.name
ORDER BY orders DESC
' --table app.sqlite

# Inspect and query Avro OCF (null, deflate, snappy, zstandard codecs)
stury inspect events.avro
stury --sql 'SELECT level, COUNT(*) FROM _ GROUP BY level' events.avro

# Query Apache ORC v0.12 with stripe zone-map pruning and predicate pushdown
stury inspect warehouse.orc
stury --sql 'SELECT region, SUM(amount) FROM _ WHERE year = 2026 GROUP BY region' warehouse.orc

# Convert any tabular source to Avro or ORC
stury fmt --to avro events.ndjson -o events.avro
stury fmt --to orc events.ndjson -o events.orc
```

Notes and current limits:

- **SQLite:** pure-Rust read-only B-tree reader (`--sheet TABLE` selects one table; virtual tables are unsupported and generated columns read as `NULL`). If a non-empty `-wal` sibling file is present, `stury` prints a notice to stderr because uncommitted WAL frames are not replayed (suppressed automatically in `serve` and `mcp` modes).
- **Avro OCF:** recursive records, schema aliases, and the `duration` logical type are not yet supported.
- **ORC v0.12:** stripe zone-map pruning and predicate pushdown are active; `MAP`/`UNION` writers and row-index/Bloom pruning are not yet implemented.

## See also

- [CLI reference](../cli.md) for all SQL, CSV, spreadsheet, and output flags
- [Queries, joins, grouping, and windows in `sq`](../sq/queries-and-joins.md) for `for`, `group`, `rollup`, `cube`, and `over (...)` in `sq`
- [Parsing, tailing, and triaging logs](./logs-and-streams.md) for streaming NDJSON, compression, and `--quarantine`
- [Using `.dbsty/` as a local database and search store](./local-database.md) for persistent indexed tables and full-text search
- [Using stury in Python with Polars, DuckDB, and Arrow](./python-and-arrow.md) for zero-copy Arrow interop from Python
- [Using stury if you know yq, jq, DuckDB, Miller, xmllint, htmlq, or taplo](./coming-from-other-tools.md) for side-by-side command translations
