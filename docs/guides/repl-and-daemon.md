# Interactive REPL, `serve` daemon, and `lsp`

Most `stury` commands parse a file, run a single query, and exit. Three long-lived modes save time across repeated interactions:

- `stury repl` opens an interactive prompt so you can explore an unfamiliar document, switch query languages on the fly, and tweak filters until the output looks right.
- `stury serve` runs a persistent daemon over stdin/stdout or a Unix domain socket so scripts, editor plugins, and worker processes can send requests without spawning a new process or recompiling queries and schemas (and can keep a warm `.dbsty/` database open with `--db DIR`).
- `stury lsp` runs a synchronous stdio Language Server Protocol (LSP) server for editors with offline schema diagnostics, hover, document symbols, completion, code actions, and lossless CST formatting.

## Interactive exploration with `stury repl`

Start the REPL with `stury repl [FILE]` or `stury --repl [FILE]`. If you omit `FILE`, the session starts with `null` as input until you load a file with `:load`.

You can pass startup flags such as `--sq`, `--sql`, `--from`, or `--to`:

```sh
stury repl services.yaml
stury --repl --sq services.yaml
```

By default, the REPL starts in `jq` mode (or whichever language is configured under `defaults.query_lang` in `stury.toml`). Note that `--peg` is not supported inside the REPL; if you launch the REPL with `--peg`, it falls back to `jq`.

### Sample session

Here is a session exploring a YAML service inventory (`services.yaml`), switching from `jq` to `sq`, rendering a terminal table, loading a CSV file (`users.csv`), running SQL, and inferring a JSON Schema:

```text
$ stury repl services.yaml
stury REPL (jq, input: services.yaml [yaml]) - type :help for commands, :quit to exit
stury(jq)> .services | length
3
stury(jq)> :lang sq
language: sq
stury(sq)> for s in input.services where s.replicas >= 2 {
...>   yield { name: s.name, port: s.port }
...> }
{
  "name": "api",
  "port": 8080
}
{
  "name": "worker",
  "port": 9090
}
stury(sq)> :to table
output: table
stury(sq)> for s in input.services { yield { name: s.name, port: s.port, replicas: s.replicas } }
┌───────────┬──────┬──────────┐
│ name      │ port │ replicas │
├───────────┼──────┼──────────┤
│ api       │ 8080 │        3 │
│ worker    │ 9090 │        2 │
│ scheduler │ 9100 │        1 │
└───────────┴──────┴──────────┘
(3 rows)
stury(sq)> :load users.csv
loaded users.csv (ndjson, 108 bytes)
stury(sq)> :lang sql
language: sql
stury(sql)> SELECT name, role FROM _ ORDER BY id
┌───────┬────────────┐
│ name  │ role       │
├───────┼────────────┤
│ Ada   │ admin      │
│ Grace │ engineer   │
│ Linus │ maintainer │
└───────┴────────────┘
(3 rows)
stury(sql)> :to json
output: json
stury(sql)> :schema
{
  "$schema": "https://json-schema.org/draft/2020-12/schema",
  "maxProperties": 3,
  "minProperties": 3,
  "properties": {
    "id": { "maximum": 3, "minimum": 1, "type": "integer" },
    "name": { "maxLength": 5, "minLength": 3, "type": "string" },
    "role": { "maxLength": 10, "minLength": 5, "type": "string" }
  },
  "required": ["id", "name", "role"],
  "type": "object"
}
stury(sql)> :history
   1  .services | length
   2  for s in input.services where s.replicas >= 2 {   yield { name: s.name, port: s.port } }
   3  for s in input.services { yield { name: s.name, port: s.port, replicas: s.replicas } }
   4  SELECT name, role FROM _ ORDER BY id
stury(sql)> :quit
```

Notice that tabular files like CSV and Parquet normalize to NDJSON rows when loaded into the REPL (`loaded users.csv (ndjson, ...)`), so you can query them with `FROM _` in SQL or iterate over rows in `sq` and `jq`. In `:lang sql` mode, the REPL also resolves local `FROM '<glob>'` patterns and parameterized `read_*` / `read_docs(...)` table functions directly (preserving startup `--arg`/`--with` bindings and `:from` overrides).

### REPL colon commands

| Command | Aliases | Behavior |
| --- | --- | --- |
| `:lang [LANG]` | | Show the active language, or switch to `sq`, `jq`, `sql`, `jsonpath`, `xpath`, or `css` |
| `:load <FILE>` | | Load a new input file into the session |
| `:to [FORMAT]` | | Show or switch output format (`json`, `yaml`, `toml`, `csv`, `ndjson`, `table`, `markdown` / `md`, `raw`, or any writable format) |
| `:from [FORMAT\|auto]` | | Show or override input format detection for subsequent `:load` calls |
| `:schema` | | Infer a JSON Schema (Draft 2020-12) from the currently loaded document |
| `:history` | | List evaluated expressions from this session (keeps the last 512 entries; colon commands are not recorded) |
| `:clear` | | Clear the terminal screen, or discard an unfinished multi-line buffer |
| `:help` | `:?` | Print the REPL command summary |
| `:quit` | `:q`, `:exit` | Exit the REPL cleanly |

### Multi-line editing and cancellation

The prompt switches from `stury(<lang>)>` to `...>` automatically whenever parentheses `()`, brackets `[]`, braces `{}`, quotes, or `/* ... */` block comments are still open, or when a line ends with a trailing `\`. Comments (`#` in `sq`/`jq`, `--` in `sql`) and escaped quotes inside strings do not confuse continuation detection. Buffered expressions can grow up to 1 MiB.

Press `Ctrl-C` once to cancel a running query or clear a multi-line buffer without leaving the session. Press `Ctrl-C` twice in a row on an empty prompt (or type `:quit`) to exit cleanly.

## Persistent daemon with `stury serve`

When an editor extension, linter, build tool, or web worker calls `stury` hundreds of times, spawning a new process on every call adds avoidable overhead. `stury serve` stays warm in memory, holds an LRU cache of compiled queries and schemas across requests, and lets you talk to it over newline-delimited JSON.

Caching covers compiled `jq`, `sq`, `jsonpath`, `xpath`, and `css` queries as well as compiled JSON Schema, SQL DDL, and XSD schemas. SQL query plans are compiled fresh per request because they depend on the input table schema.

### Transports: `--stdio` and `--socket`

`stury serve` requires either `--stdio` or `--socket PATH` (the two flags cannot be combined):

1. **Standard I/O (`stury serve --stdio`):** Reads one JSON request per line from stdin and writes one compact JSON response per line to stdout. Works on Linux, macOS, and Windows, and fits parent processes that manage a child subprocess over pipes.
2. **Unix domain socket (`stury serve --socket /tmp/stury.sock`):** Available on Linux and macOS for sharing one warm daemon across multiple local clients or threads. On startup, `stury` binds a temporary socket with `0600` permissions (owner read/write only) and atomically renames it to `PATH`, removing stale socket files if no live process owns them and refusing to overwrite regular files or active sockets. On clean shutdown (`SIGINT` or `SIGTERM`), `stury` removes the socket file automatically.

### Wire formats: plain NDJSON and JSON-RPC 2.0

A single `stury serve` process accepts both plain NDJSON op objects and JSON-RPC 2.0 envelopes on the same connection. Detection happens per line: if a request includes `"jsonrpc"` or `"method"`, `stury` treats it as JSON-RPC 2.0; otherwise it expects `"op"`.

#### Plain NDJSON format

Send an object with `"op"` and operation fields (optional `"id"` is echoed back). Successful responses include `"ok": true` alongside result fields:

```json
{"id": 1, "op": "ping"}
{"id": 2, "op": "query", "lang": "jq", "filter": ".services | map(.name)", "path": "services.yaml"}
{"id": 3, "op": "query", "lang": "jq", "filter": ".services | map(.name)", "path": "services.yaml"}
```

Responses from `stury serve --stdio`:

```json
{"id":1,"ok":true,"version":"0.7.1","isa":"arm64-neon"}
{"id":2,"ok":true,"results":[["api","worker","scheduler"]],"cached":false}
{"id":3,"ok":true,"results":[["api","worker","scheduler"]],"cached":true}
```

Notice `"cached": true` on the second identical query. On failure, NDJSON mode returns `"ok": false` with a structured error object:

```json
{"id":1,"ok":false,"error":{"code":"COMPILE_ERROR","message":"embed error: jq: error: unexpected token in expression at <top-level>, line 1, column 3"}}
```

Error codes in NDJSON mode are `PARSE_ERROR`, `INVALID_REQUEST`, `UNKNOWN_OP`, `COMPILE_ERROR`, `RUNTIME_ERROR`, `REQUEST_TOO_LARGE`, and `REQUEST_TIMEOUT`.

#### JSON-RPC 2.0 format

Wrap parameters in `"method"` and `"params"`, with `"jsonrpc": "2.0"`:

```json
{"jsonrpc": "2.0", "id": 1, "method": "version"}
{"jsonrpc": "2.0", "id": 2, "method": "query", "params": {"lang": "sq", "filter": "for s in input.services where s.port > 9000 { yield s.name }", "path": "services.yaml"}}
{"jsonrpc": "2.0", "id": 3, "method": "schema.check", "params": {"schema_path": "schema.json", "data": {"name": "api", "port": 0}}}
{"jsonrpc": "2.0", "method": "ping"}
{"jsonrpc": "2.0", "id": 4, "method": "unknown_op"}
```

Responses:

```json
{"jsonrpc":"2.0","id":1,"result":{"version":"0.7.1","isa":"arm64-neon"}}
{"jsonrpc":"2.0","id":2,"result":{"results":["worker","scheduler"],"cached":false}}
{"jsonrpc":"2.0","id":3,"result":{"valid":false,"error_count":1,"errors":[{"instance_path":"/port","schema_path":"#node/2","rule":"minimum","message":"minimum"}],"cached":false}}
{"jsonrpc":"2.0","id":4,"error":{"code":-32601,"message":"unknown operation 'unknown_op'"}}
```

The fourth request (`"method": "ping"` without an `"id"`) is a JSON-RPC 2.0 notification, so `stury` executes it without writing a reply line. Standard JSON-RPC error codes are returned on failure: `-32700` (parse error), `-32600` (invalid request), `-32601` (method not found), `-32602` (invalid params or compile error), `-32603` (runtime error), `-32000` (server overloaded), and `-32001` (request timeout).

### Workspace-jailed file paths

Every document and schema operation accepts either inline input (`data`, `raw`, `input`, `old`/`new`, `base`/`ours`/`theirs`, `schema`) or file paths (`path`, `old_path`/`new_path`, `base_path`/`ours_path`/`theirs_path`, `schema_path`).

All file paths are jailed inside the workspace root, which defaults to the daemon's current working directory and can be pinned explicitly with `--baseline-root DIR`:

```sh
stury serve --stdio --baseline-root /path/to/repo
```

Before reading or writing any file, the daemon enforces three checks:

- Lexical `..` traversal and symlinks that resolve outside the workspace root are rejected.
- Paths containing `.ssh`, `.gnupg`, `.aws`, `.kube`, or `.git` directory components are blocked.
- Non-regular files and files exceeding 64 MiB (or `--max-memory`, if set) are rejected.

For example, attempting to read outside the workspace returns an error without revealing whether the file exists:

```json
{"id":2,"ok":false,"error":{"code":"INVALID_REQUEST","message":"path '../etc/passwd' escapes workspace root '<workspace>'"}}
```

### Supported operations

| Operation | Key parameters | What it returns |
| --- | --- | --- |
| `ping`, `version` | *(none)* | `version` and active SIMD `isa` tier |
| `stats` | *(none)* | Total `requests` count and `cache` stats (`entries`, `max`, `bytes`, `hits`, `misses`, `evictions`) |
| `query` | `filter`, `lang` (`jq`, `sq`, `sql`, `jsonpath`, `xpath`, `css`; defaults to `jq`, or `defaults.query_lang` in `stury.toml`), `data` / `raw` / `path`, `format`, `params` (JSON object for `$name` bindings), `md_view`, `sheet`, `all_sheets`, `xpath_ns`, `to`. In `sql`, workspace-jailed `FROM '<glob>'` and `read_*` / `read_docs(...)` table functions are supported directly. | `results` array (or formatted `output` string when `to` is set) and `cached` flag |
| `validate`, `check` | `data` / `path`, `format` (delegates to `schema.check` if `schema` or `schema_path` is provided) | `valid`, `format`, and optional `error` string |
| `convert`, `fmt` | `data` / `path`, `from`, `to`, `compact`, `sort_keys` | Formatted `output`, `from`, and `to` |
| `diff` | `old` / `a` / `old_path`, `new` / `b` / `new_path`, `format` / `from`, `key`, `emit_patch` | `equal`, RFC 6902 `ops` array, and optional `patch` JSON string |
| `edit` | `data` / `path`, `format`, `filter` (dot-path edit or `sq` update script) or `patch` / `merge_patch`, `sheet`, `create`, `verify`, `edit_anchors`, `dry_run`, `in_place` | `changed`, plus `output` (for inline edits), or `path`, `written`, and unified `diff` (for `dry_run` / `in_place` / spreadsheets) |
| `edit.batch` | `files` (paths or per-file edit objects), optional shared `filter`/`patch`/`merge_patch`, `verify_schema`/`verify_schema_path`, `verify_query`/`verify_lang`, `create`, `verify`, `edit_anchors`, `dry_run`, `in_place` | Atomically verifies all staged outputs before committing; returns per-file results/diffs |
| `patch` | `data` / `path`, `format`, `patch` (RFC 6902) or `merge_patch` (RFC 7396), `sheet`, `verify`, `edit_anchors`, `dry_run`, `in_place` | Same response shape as `edit` |
| `merge` | `base` / `base_path`, `ours` / `ours_path`, `theirs` / `theirs_path`, `format`, `strategy` (`strict`, `ours`, `theirs`, `conflict-markers`), `diff3`, `key`, `dry_run`, `in_place` | `clean`, `conflict_count`, `conflicts`, `changed`, plus `output` or `diff` / `written` |
| `inspect` | `data` / `raw` / `path`, `format` | `format`, `bytes`, `root_kind`, `len`, and top-level `keys` (for objects) |
| `outline` | `data` / `input` / `path`, `format`, `table`, `budget_bytes`, `budget_tokens`, `max_depth`, `sample_values`, `path_style`, `output` | Budget-bounded structural outline (`text` or `json`) |
| `schema.check` | `schema` / `schema_path`, `data` / `path`, `format`, `dialect` (`json-schema`, `sql-ddl`, `xsd`) | `valid`, `error_count`, `errors` list, and `cached` flag |
| `schema.infer` | `data` / `path`, `format`, `dialect` (`json-schema`, `sql-ddl`) | Inferred `schema` (JSON object for JSON Schema, string for SQL DDL) |
| `schema.impact` | `old_schema` / `old` / `old_path`, `new_schema` / `new` / `new_path`, `dialect` (`json-schema`, `sql-ddl`, `xsd`), `mode` (`backward`, `forward`, `full`) | `mode`, `verdict` (`compatible`, `breaking`, `review-required`), `requires_data_scan`, and `findings` with concrete `witness` values |
| `db_status` | *(requires `--db`)* | Database UUID, generation, commit seq, tables, indexes, and segment stats |
| `db_query` | *(requires `--db`)* `sql` (or `query`), optional `params` JSON object | `{columns, rows, row_count}` |
| `db_get` | *(requires `--db`)* `table`, `pk` (scalar or array; alias `key`) | `{found, row}` |
| `db_put` | *(requires `--db`)* `table`, `row` (object or array) or `rows` | `{commit_seq, written}` |
| `db_delete` | *(requires `--db`)* `table`, `pk` (scalar or array; alias `key`) | `{commit_seq}` |
| `db_search` | *(requires `--db`)* `table`, `index`, `query`, optional `limit` | `{hits, count}` |
| `db_compact` | *(requires `--db`)* optional `budget_bytes` | Compaction counters |

Note that `in_place: true` on `edit`, `patch`, or `merge` requires a workspace file path (`path` or `ours_path`) and writes back atomically when `dry_run` is false.

Here is an example previewing a lossless YAML edit (`dry_run: true`) and checking schema compatibility (`schema.impact`):

```json
{"id": 7, "op": "edit", "path": "services.yaml", "filter": ".services[0].replicas = 5", "dry_run": true}
{"id": 13, "op": "schema.impact", "old_schema": {"type":"object","properties":{"port":{"type":"integer"}}}, "new_schema": {"type":"object","required":["port"],"properties":{"port":{"type":"integer","minimum":1024}}}}
```

Responses:

```json
{"id":7,"ok":true,"changed":true,"path":"services.yaml","written":false,"diff":"--- services.yaml\n+++ services.yaml\n@@ -1,7 +1,7 @@\n services:\n   - name: api\n     port: 8080\n-    replicas: 3\n+    replicas: 5\n   - name: worker\n     port: 9090\n     replicas: 2\n"}
{"id":13,"ok":true,"mode":"backward","verdict":"breaking","requires_data_scan":true,"findings":[{"pointer":"/required/port","change_kind":"required_added","classification":"breaking","summary":"property `port` became required","witness":"{}","violated_rule":"required:port","failing_path":""},{"pointer":"/properties/port","change_kind":"constraint_tightened","classification":"breaking","summary":"property `port` (constraint_tightened) breaks Backward compatibility (rule `minimum`; witness: 1023)","witness":"1023","violated_rule":"minimum","failing_path":""}]}
```

### Operational limits and monitoring

Tune concurrency, cache size, memory ceilings, and timeouts when running `stury serve` as a background service:

| Flag | Default | Purpose |
| --- | --- | --- |
| `--max-cache N` | `128` | Maximum cached compiled queries and schemas (`0` disables caching; cache memory cap defaults to 16 MiB, or `--max-memory / 4`) |
| `--max-request-bytes N` | `4194304` (4 MiB) | Maximum single request line size in bytes (clamped to `--max-memory` if lower) |
| `--conn-timeout SECS` | None | Maximum total lifetime for a client connection |
| `--idle-timeout SECS` | `30` | Close idle connections after `SECS` seconds (`0` disables the idle timeout) |
| `--request-timeout SECS` | None | Maximum execution time per request (returns `REQUEST_TIMEOUT` / JSON-RPC `-32001`) |
| `--max-conns N` | `64` | Maximum concurrent client connections (additional clients receive JSON-RPC error `-32000`, or HTTP `503` JSON if an HTTP client connects) |
| `--max-memory BYTES` | 64 MiB file cap | Caps file reads, request size, cache memory (`BYTES / 4`), and query execution memory |
| `--baseline-root DIR` | Current directory | Root directory for workspace-jailed file paths |
| `--db DIR` | None | Keep a warm `.dbsty/` database open for `db_*` operations (`busy_timeout_ms = 5000`) |
| `--max-depth`, `--max-steps`, `--max-nodes` | Engine defaults | Safety limits forwarded to query execution and schema validation |

Example production daemon command:

```sh
stury serve \
  --socket /run/user/1000/stury.sock \
  --baseline-root /srv/configs \
  --max-cache 256 \
  --max-conns 32 \
  --idle-timeout 60 \
  --request-timeout 10 \
  --max-memory 268435456
```

Poll the `stats` operation periodically to check whether your cache size matches your workload:

```json
{"id": 14, "op": "stats"}
```

```json
{"id":14,"ok":true,"requests":14,"cache":{"entries":4,"max":128,"bytes":9840,"hits":1,"misses":4,"evictions":0}}
```

If `evictions` climbs steadily while `misses` stays high, raise `--max-cache` (or `--max-memory` if large schemas are pushing past the cache byte cap).

## Editor integration with `stury lsp`

`stury lsp` runs a lightweight synchronous Language Server Protocol server over stdio using strict `Content-Length` JSON-RPC 2.0 framing (no `--socket` or `--http`):

```sh
stury lsp --stdio
stury lsp --schema config.schema.json --from yaml
```

Capabilities include syntax and offline schema diagnostics (`--schema` supporting JSON Schema, SQL DDL, XSD, and DTD with cooperative cancellation and debounce), hover, document symbols, completion, strict-JSON quick-fix/sort-keys code actions, and lossless CST formatting. Tune memory limits with `--no-formatting`, `--max-doc-bytes N` (default `8 MiB`), `--max-docs N` (default `64`), and `--max-request-bytes N` (default `16 MiB`).

## See also

- [Using stury as an MCP server](./mcp.md) (built on the same operations with Model Context Protocol framing for AI assistants)
- [CLI reference](../cli.md)
- [Lossless config, markup, and spreadsheet editing](./lossless-editing.md)
- [Schemas: validation, inference, breaking changes, and codegen](./schemas-and-evolution.md)
- [`sq` language reference](../sq/README.md)
