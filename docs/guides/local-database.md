# Using `.dbsty/` as a local database and search store

> **Experimental:** The `.dbsty/` on-disk wire format is experimental and is not frozen before `stury` 1.0. Format-breaking changes remain possible across `0.7.x` and early `1.x` releases. Keep source files or Parquet exports for long-term archival, and check [STABILITY.md](../../STABILITY.md) before upgrading.

A `.dbsty/` directory is a local, crash-safe database built into `stury`. You can import CSV, NDJSON, Parquet, JSON, Arrow IPC, `.sty`, or Excel files into persistent tables, query and join them with SQL, add secondary and full-text search indexes, and export tables back out without running a separate database server.

`.dbsty/` uses single-writer, multi-reader snapshot isolation. Multiple read queries run concurrently without blocking each other or an active writer, while write operations serialize through a directory lock and a write-ahead log.

When another tool is a better fit:

- **SQLite or PostgreSQL:** Choose a traditional relational database when you need concurrent multi-writer OLTP, foreign key constraints, triggers, or row-level SQL `INSERT`/`UPDATE`/`DELETE` workflows.
- **Parquet or Arrow IPC:** Choose standalone columnar files when your primary goal is sharing datasets directly with Spark, DuckDB, Polars, BigQuery, or other external systems.

## Quick start: create, import, and query

Suppose you have two files: a `users.csv` table and an `articles.ndjson` feed.

```csv
user_id,email,name,plan
101,ada@example.com,Ada Lovelace,pro
102,grace@example.com,Grace Hopper,enterprise
103,linus@example.com,Linus Torvalds,free
```

```json
{"doc_id":1,"author_id":101,"title":"Fast columnar storage","body":"Columnar pages with bloom filters speed up selective SQL analytics."}
{"doc_id":2,"author_id":102,"title":"Writing a compiler","body":"Compilers turn high-level expressions into fast vectorized execution plans."}
{"doc_id":3,"author_id":101,"title":"Full-text search with BM25F","body":"Trigram and term postings accelerate substring and full-text search over logs."}
{"doc_id":4,"author_id":103,"title":"Local snapshots and crash recovery","body":"Write-ahead logs and atomic superblocks keep local storage durable after power loss."}
```

### 1. Initialize the database directory

Create a new `.dbsty/` directory with `stury db init`:

```sh
stury db init app.dbsty
```

```json
{
  "path": "app.dbsty",
  "status": "initialized",
  "db_uuid": "7e3bd138b43b0ae9a3eb00ae5a249309",
  "generation": 1
}
```

### 2. Import tables

Import files with `stury db import <DB_DIR> <TABLE> <FILE>`. Pass `--key` to declare the primary key column (or comma-separated columns for a composite key). If you omit `--key` when creating a new table, `stury` uses the first column.

```sh
stury db import app.dbsty users users.csv --key user_id
```

```json
{
  "path": "app.dbsty",
  "table": "users",
  "rows_imported": 3,
  "commit_seq": 1,
  "created_table": true
}
```

Import the NDJSON articles table, setting `--from ndjson` and `--threads 2`:

```sh
stury db import app.dbsty articles articles.ndjson --key doc_id --from ndjson --threads 2
```

```json
{
  "path": "app.dbsty",
  "table": "articles",
  "rows_imported": 4,
  "commit_seq": 2,
  "created_table": true
}
```

`stury db import` accepts the same format-specific read options as regular queries:

- **CSV and TSV:** `--header`, `--no-header`, `--delimiter`, `--quote`, `--all-strings`, `--comment`, `--ragged`
- **Excel and ODS:** `--sheet NAME|IDX`, `--eval-formulas`
- **Parallel reading:** `--threads N`

Re-importing into an existing table upserts rows by primary key (`"created_table": false`). Incoming columns match the existing schema by name, or by column position if you pass `--no-header`. (For instance, importing a 2-row `users_update.csv` into `users` later would advance `commit_seq` and update matching `user_id` rows in place.)

### 3. Inspect catalog metadata

Check table schemas, segment counts, and catalog state without scanning table rows using `stury db status` or `stury inspect`:

```sh
stury db status app.dbsty
```

```json
{
  "path": "app.dbsty",
  "db_uuid": "7e3bd138b43b0ae9a3eb00ae5a249309",
  "state": "read_only",
  "generation": 7,
  "checkpoint_commit_seq": 2,
  "published_commit_seq": 2,
  "active_snapshots": 0,
  "live_rows_estimate": 7,
  "live_sty_segments": 2,
  "live_sidx_segments": 0,
  "live_wal_segments": 1,
  "live_vlog_segments": 0,
  "index_allocated_pages": 6,
  "vlog_total_bytes": 0,
  "vlog_dead_bytes": 0,
  "tables": [
    {
      "table_id": 1,
      "name": "users",
      "primary_key": ["user_id"],
      "segment_count": 1,
      "row_count_estimate": 3,
      "columns": [
        { "name": "user_id", "type": "int64", "nullable": false },
        { "name": "email", "type": "utf8", "nullable": true },
        { "name": "name", "type": "utf8", "nullable": true },
        { "name": "plan", "type": "utf8", "nullable": true }
      ]
    },
    {
      "table_id": 2,
      "name": "articles",
      "primary_key": ["doc_id"],
      "segment_count": 1,
      "row_count_estimate": 4,
      "columns": [
        { "name": "doc_id", "type": "int64", "nullable": false },
        { "name": "author_id", "type": "int64", "nullable": true },
        { "name": "title", "type": "utf8", "nullable": true },
        { "name": "body", "type": "utf8", "nullable": true }
      ]
    }
  ],
  "indexes": []
}
```

`stury inspect app.dbsty` returns the same zero-scan report with `"file": "app.dbsty"` and `"format": "dbsty"` at the top so it matches the output shape of `stury inspect` on Parquet, CSV, or `.sty` files.

### 4. Query tables with SQL

Pass `app.dbsty` directly to `stury --sql`. Every table in the directory attaches automatically under one shared read snapshot, so joins across tables always read a consistent point in time:

```sh
stury --sql "SELECT a.doc_id, u.name, a.title
             FROM articles a
             JOIN users u ON a.author_id = u.user_id
             ORDER BY a.doc_id" --table app.dbsty
```

```text
┌────────┬────────────────┬────────────────────────────────────┐
│ doc_id │ name           │ title                              │
├────────┼────────────────┼────────────────────────────────────┤
│      1 │ Ada Lovelace   │ Fast columnar storage              │
│      2 │ Grace Hopper   │ Writing a compiler                 │
│      3 │ Ada Lovelace   │ Full-text search with BM25F        │
│      4 │ Linus Torvalds │ Local snapshots and crash recovery │
└────────┴────────────────┴────────────────────────────────────┘
(4 rows)
```

You can also join tables inside `.dbsty/` with standalone files using `--with`:

```sh
# discounts.csv columns: plan,discount_pct
stury --sql "SELECT u.name, u.plan, d.discount_pct
             FROM users u
             JOIN discounts d ON u.plan = d.plan
             ORDER BY u.user_id" --with discounts=discounts.csv --table app.dbsty
```

To attach a single named table from a `.dbsty/` directory inside another query, pass `--with users=app.dbsty`. Note that `--jq` does not read `.dbsty/` directories directly; use `--sql` or pipe `stury db export` into `stury --jq`.

## Adding unique, secondary, and search indexes

By default, every table has a primary key index. You can add three additional index kinds with `stury db index create`:

| Flag | Index kind | What it accelerates |
| --- | --- | --- |
| `--unique` (default) | Unique B+Tree | Fast lookups on unique columns (for example `email`); enforces uniqueness with SQL NULL-distinct semantics |
| `--secondary` | Non-unique B+Tree | Lookups and range filters on repeated values (for example `author_id` or `plan`) |
| `--search` | Full-text and trigram search | Term queries (`search(...)`) and substring/pattern predicates (`LIKE`, `ILIKE`, `contains(...)`, regex) over text and variant columns |

Create all three index types on the example database:

```sh
# Unique index (--unique is the default when no kind flag is passed)
stury db index create app.dbsty users idx_users_email --cols email --unique

# Non-unique secondary index
stury db index create app.dbsty articles idx_articles_author --cols author_id --secondary

# Multi-column full-text and trigram search index with per-column BM25F weights
stury db index create app.dbsty articles idx_articles_fts \
  --cols title,body --search --weights 2.0,1.0
```

```json
{
  "path": "app.dbsty",
  "status": "created",
  "index_id": 3,
  "table": "articles",
  "name": "idx_articles_fts",
  "kind": "search",
  "columns": ["title", "body"],
  "weights": [2, 1]
}
```

When passing `--weights` with `--search`, provide one positive number per column in `--cols` (each in `[0.03125, 4095]`, quantized in 1/16 fixed-point steps).

List all indexes in the database, or filter to a single table:

```sh
stury db index list app.dbsty
stury db index list app.dbsty articles
```

```json
{
  "path": "app.dbsty",
  "table": "articles",
  "indexes": [
    {
      "index_id": 2,
      "table_id": 2,
      "table": "articles",
      "name": "idx_articles_author",
      "kind": "secondary",
      "columns": ["author_id"]
    },
    {
      "index_id": 3,
      "table_id": 2,
      "table": "articles",
      "name": "idx_articles_fts",
      "kind": "search",
      "columns": ["title", "body"],
      "weights": [2, 1]
    }
  ]
}
```

Drop an index by name when you no longer need it:

```sh
stury db index drop app.dbsty idx_articles_author
```

```json
{
  "path": "app.dbsty",
  "name": "idx_articles_author",
  "status": "dropped"
}
```

### Running full-text and substring searches in SQL

Use `search(column, 'terms')` in a SQL `WHERE` clause to match rows containing all query terms (case-folded tokenized AND-matching). When a `--search` index covers that column, the query engine pushes the filter directly to the search index:

```sh
stury --sql "SELECT doc_id, title
             FROM articles
             WHERE search(body, 'bloom filters')
             ORDER BY doc_id" --table app.dbsty
```

```text
┌────────┬───────────────────────┐
│ doc_id │ title                 │
├────────┼───────────────────────┤
│      1 │ Fast columnar storage │
└────────┴───────────────────────┘
(1 row)
```

You can combine `search(...)` across indexed columns with `OR`/`AND`, and substring predicates (`LIKE`, `ILIKE`, `contains(...)`) also use the search index's byte-trigram postings:

```sh
stury --sql "SELECT doc_id, title
             FROM articles
             WHERE search(title, 'search') OR search(body, 'trigram')
             ORDER BY doc_id" --table app.dbsty

stury --sql "SELECT doc_id, title
             FROM articles
             WHERE body ILIKE '%vectorized%'" --table app.dbsty

stury --sql "SELECT doc_id, title
             FROM articles
             WHERE contains(body, 'superblocks')" --table app.dbsty
```

In SQL, `search(col, 'terms')` is a boolean filter predicate. For ranked BM25F scoring using your configured `--weights`, use `stury db search` on the CLI (see below) or the Rust/C APIs (`ReadTx::search` and `stury_db_search_json`).

## Exporting tables and maintaining the store

### Exporting to files or stdout

Use `stury db export <DB_DIR> <TABLE>` to dump any table to Parquet, CSV, TSV, NDJSON, JSON, Arrow IPC, Excel (`.xlsx`), `.sty`, YAML, Markdown (`--to markdown`), or an aligned terminal table (`--to table` or `--table`):

```sh
# Terminal table to stdout
stury db export app.dbsty users --to table

# Export to Parquet, CSV, Excel, or .sty files
stury db export app.dbsty articles --to parquet -o articles.parquet
stury db export app.dbsty users --to csv -o users_out.csv
stury db export app.dbsty users --to xlsx -o users.xlsx
stury db export app.dbsty users --to sty -o users.sty

# Stream NDJSON rows to stdout (useful for piping into other tools)
stury db export app.dbsty users --to ndjson
```

Pass `--threads N` to parallelize large exports, or `-e` (`--exit-status`) if a script needs exit code `4` when the exported table has zero rows.

### Point reads, search, deletes, and dropping tables

Use the dedicated single-row and search subcommands without writing SQL:

```sh
# Full-text BM25F/trigram search returning ranked hits with _score
stury db search app.dbsty articles idx_articles_fts "rust arrow" --limit 10 --require-all --to table

# Point-fetch one row by JSON-encoded primary key (scalar or array for composite PKs)
stury db get app.dbsty users 42
stury db get app.dbsty users 999 -e  # exits with code 4 when not found

# Delete one row by primary key
stury db delete app.dbsty users 42

# Drop a table
stury db drop app.dbsty temp_import
```

### Compaction

Repeated imports, upserts, and index updates create additional columnar segments, free index pages, and dead bytes in the value log. Run `stury db compact` to merge segments and reclaim disk space:

```sh
# Full compaction across all tables and retired files
stury db compact app.dbsty
```

```json
{
  "path": "app.dbsty",
  "flushed_rows": 0,
  "merged_segments": 2,
  "reclaimed_pages": 2,
  "vlog_relocated_bytes": 0,
  "unlinked_files": 3
}
```

For periodic maintenance jobs where you want to cap disk I/O per run, pass `--budget-bytes`:

```sh
stury db compact app.dbsty --budget-bytes 1048576
```

### Verification

Run `stury db verify` to check superblock slots, manifest entries, index pages, columnar `.sty` segments, `.sidx` search segments, and value-log checksums:

```sh
stury db verify app.dbsty
```

```json
{
  "path": "app.dbsty",
  "status": "ok",
  "generation": 19,
  "verified_sty_segments": 2,
  "verified_sidx_segments": 1,
  "verified_vlog_segments": 0,
  "verified_index_pages": 4,
  "free_index_pages": 4,
  "live_tables": 2
}
```

## Reading existing `.sqlite` databases vs. `.dbsty/`

`stury` can query existing SQLite 3 files directly in read-only mode (no import step required), attaching all user tables in one SQL namespace:

```sh
stury --sql 'SELECT u.name, COUNT(*) FROM orders o JOIN users u ON u.id = o.user_id GROUP BY u.name' app.sqlite
stury fmt --from sqlite --sheet users --to parquet app.sqlite -o users.parquet
```

Use `.sqlite` read support when integrating with existing application databases or migrating tables out to Parquet/ORC/Avro (note: virtual tables are unsupported, generated columns read as `NULL`, and `stury` prints a notice on stderr when a non-empty `-wal` file is present). Use `.dbsty/` when you want `stury`-managed mutable columnar storage with BM25F full-text/trigram search indexes.

## Choosing between Parquet, `.sty`, and `.dbsty/`

| Aspect | Parquet (`.parquet`) | `.sty` (single file) | `.dbsty/` (directory) |
| --- | --- | --- | --- |
| Storage shape | Single columnar file | Single columnar file | Directory of WAL, index, `.sty`, and `.sidx` segments |
| Upserts and deletes | Rewrite file | Rewrite file | Transactional upserts, deletes, and compaction |
| Secondary & search indexes | Zone maps / bloom filters only | Zone maps, bloom filters, sketches, optional lossless CST slab | Primary B+Tree, unique/secondary B+Tree, and BM25F/trigram search indexes |
| External ecosystem | Native in DuckDB, Polars, Spark, Snowflake, BigQuery | `stury` CLI, Rust, C, Python (exportable to Arrow/Parquet) | `stury` CLI, Rust, C, Python (exportable to Arrow/Parquet) |
| Wire format stability | Stable industry standard | Experimental (pre-1.0) | Experimental (pre-1.0) |
| Best fit | Data interchange and long-term archives | Fast single-file `stury` cache or lossless structured container | Local multi-table analytics, point lookups, and full-text search |

A simple rule of thumb: keep `.parquet` for files you hand to other teams or store for years, reach for `.sty` when you want a compact single-file columnar snapshot inside a `stury` pipeline, and use `.dbsty/` when you want indexed local tables you can repeatedly import into and search.

## See also

- [CLI reference](../cli.md)
- [Native storage formats (`.sty` and `.dbsty/` specification)](../native.md)
- [Querying and joining CSV, Parquet, Arrow, and spreadsheets](./tabular-and-analytics.md)
- [Using stury in Python with Polars, DuckDB, and Arrow](./python-and-arrow.md)
- [Stability policy](../../STABILITY.md)
