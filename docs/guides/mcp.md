# Using stury as an MCP server

When an AI coding assistant edits a YAML, TOML, JSONC, XML, or HCL file directly as text, small mistakes happen easily: broken indentation, stripped comments, reordered keys, or invalid syntax that only shows up in CI. Running `stury` as a Model Context Protocol (MCP) server gives your agent structured tools to query, validate, diff, merge, inspect, and edit files while keeping comments and untouched formatting intact.

Start the server over stdio and point it at your repository root:

```sh
stury mcp --baseline-root /path/to/repo
```

`stury mcp` and `stury --mcp` are identical.

## Client setup

Pass `--baseline-root` with an absolute path in global configs like Claude Desktop or `~/.cursor/mcp.json`, because GUI clients often launch servers from `/` or your home directory. In a project-scoped `.mcp.json` that runs with the working directory set to the repo root, `--baseline-root .` also works.

If your client cannot find `stury` on its default `PATH`, replace `stury` with the absolute binary path (for example `/opt/homebrew/bin/stury` or `$HOME/.cargo/bin/stury`).

### Claude Code

Register the server for the current project with the CLI:

```sh
claude mcp add stury -- stury mcp --baseline-root /path/to/repo
```

Or check a `.mcp.json` file into your project root so teammates get the same setup:

```json
{
  "mcpServers": {
    "stury": {
      "command": "stury",
      "args": ["mcp", "--baseline-root", "."]
    }
  }
}
```

### Claude Desktop

Add `stury` to your `claude_desktop_config.json` (on macOS: `~/Library/Application Support/Claude/claude_desktop_config.json`; on Windows: `%APPDATA%\Claude\claude_desktop_config.json`):

```json
{
  "mcpServers": {
    "stury": {
      "command": "/usr/local/bin/stury",
      "args": ["mcp", "--baseline-root", "/Users/you/projects/my-repo"]
    }
  }
}
```

### Cursor

Add a `.cursor/mcp.json` file in your workspace (or `~/.cursor/mcp.json` globally):

```json
{
  "mcpServers": {
    "stury": {
      "command": "stury",
      "args": ["mcp", "--baseline-root", "/Users/you/projects/my-repo"]
    }
  }
}
```

### Other stdio MCP clients

Any MCP client that speaks JSON-RPC 2.0 over stdio can launch `stury mcp` directly. You can include resource caps alongside `--baseline-root`:

```sh
stury mcp --baseline-root /path/to/repo --max-cache 256 --max-request-bytes 8388608 --max-memory 134217728
```

## Transport and protocol details

`stury mcp` runs over standard input and standard output by default, or over opt-in loopback-only Streamable HTTP (`stury mcp --http 127.0.0.1:PORT`, serving `POST /mcp` with strict `Origin` checks). `--socket` is not supported for MCP; see the [REPL, `serve`, and `lsp` guide](./repl-and-daemon.md) if you need a Unix socket server.

Over stdio, the server auto-detects newline-delimited JSON-RPC 2.0 and LSP-style `Content-Length: N\r\n\r\n` framing per message, replying in whichever framing the client sent. It negotiates MCP protocol versions `2025-11-25`, `2025-06-18`, `2025-03-26`, and `2024-11-05` (negotiating to `2025-11-25` on unknown or newer versions) and implements `initialize`, `notifications/initialized` (plus any other `notifications/*`, with no reply), `ping`, `tools/list`, `tools/call`, `resources/list`, `resources/templates/list`, `resources/read`, `prompts/list`, and `prompts/get`.

You can test the server directly from your shell by piping newline-delimited JSON-RPC messages:

```sh
printf '%s\n' \
  '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"cli-test","version":"1.0"}}}' \
  '{"jsonrpc":"2.0","method":"notifications/initialized"}' \
  '{"jsonrpc":"2.0","id":2,"method":"ping"}' \
  '{"jsonrpc":"2.0","id":3,"method":"tools/list"}' \
  | stury mcp --baseline-root .
```

The first two replies look like this (followed by the full tool list for `id: 3`):

```json
{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-03-26","capabilities":{"tools":{},"resources":{},"prompts":{}},"serverInfo":{"name":"stury","version":"0.7.1"}}}
{"jsonrpc":"2.0","id":2,"result":{}}
```

### Response and error shape

Every successful `tools/call` reply returns a single MCP text content item whose `text` field holds a compact JSON string, with `"isError": false`:

```json
{
  "jsonrpc": "2.0",
  "id": 10,
  "result": {
    "content": [
      {
        "type": "text",
        "text": "{\"format\":\"yaml\",\"bytes\":133,\"root_kind\":\"object\",\"len\":1,\"keys\":[\"service\"]}"
      }
    ],
    "isError": false
  }
}
```

Errors fall into two categories:

- **Invalid parameters or blocked paths** (missing required field, unknown tool name, workspace escape, or blocked directory) return a JSON-RPC error object with code `-32602`:

  ```json
  {"jsonrpc":"2.0","id":40,"error":{"code":-32602,"message":"path '../etc/passwd' escapes workspace root '<workspace>'"}}
  ```

- **Query compile or runtime errors** (syntax error in a filter, parse error in a file, failed edit) return a normal `result` with `"isError": true` and the diagnostic text in `content[0].text`.

## Available tools

`stury mcp` exposes workspace-jailed tools for reading, outlining, editing, batch-editing, patching, merging, and schema analysis. Every tool that reads a document accepts either inline content (`data` or `raw`) or a workspace-jailed file path (`path`, `old_path`, `new_path`, `schema_path`, `base_path`, `ours_path`, `theirs_path`). When a file path is provided and no explicit format is given, `stury` detects the format from the filename extension or content.

### Reading, querying, and inspecting

| Tool | Required args | Optional args | What it returns |
| --- | --- | --- | --- |
| `stury_inspect` | `data` or `path` | `format` | `format`, `bytes`, `root_kind`, plus `len` and `keys` for containers |
| `stury_outline` | `data`, `input`, or `path` | `format`, `table`, `budget_bytes`, `budget_tokens`, `max_depth`, `sample_values`, `path_style` (`jq`, `sq`, `json-pointer`), `output` (`text`, `json`) | Budget-bounded structural outline with exact copyable paths across tree, stream, and columnar formats |
| `stury_query` | `filter` | `lang`, `data`, `raw`, `path`, `format`, `params`, `md_view`, `sheet`, `all_sheets`, `xpath_ns`, `to` | `results` array (or formatted `output` string if `to` is set) and `cached` |
| `stury_validate` | `data` or `path` | `format` | `valid`, `format`, and `error` when invalid |
| `stury_convert` | `to`, plus `data` or `path` | `from`, `compact`, `sort_keys` | `output`, `from`, `to` |
| `stury_diff` | `old`/`old_path` and `new`/`new_path` | `format`, `key`, `emit_patch` | `equal`, `ops` array, and `patch` string when `emit_patch: true` |

`stury_query` accepts `lang` values `jq`, `sq`, `sql`, `jsonpath`, `xpath`, or `css`. If `lang` is omitted, it defaults to `jq` (or `defaults.query_lang` from `stury.toml`, when `stury` finds it from the server's current working directory or via `--config FILE`). Pass `params` (a JSON object mapping parameter names to values) to bind `$name` in `sql` and `args.<name>` in `sq`, and `xpath_ns` (an object mapping prefix strings to namespace URIs) to bind XML namespaces for `xpath` or `css` queries. In `sql`, queries can also read workspace-jailed files directly via `FROM '<glob>'` and `read_*` / `read_docs(...)` table functions (bounded by `--max-memory` / cumulative file caps) without passing `path`. Compiled non-SQL queries without custom per-request options are cached in memory across calls.

Examples of `tools/call` arguments:

```json
{
  "name": "stury_inspect",
  "arguments": {
    "path": "config/app.yaml"
  }
}
```

```json
{
  "name": "stury_query",
  "arguments": {
    "path": "config/app.yaml",
    "filter": ".service.replicas",
    "lang": "jq"
  }
}
```

```json
{
  "name": "stury_validate",
  "arguments": {
    "path": "config/app.yaml"
  }
}
```

```json
{
  "name": "stury_convert",
  "arguments": {
    "path": "config/app.yaml",
    "to": "toml",
    "sort_keys": false
  }
}
```

```json
{
  "name": "stury_diff",
  "arguments": {
    "old_path": "config/app.yaml",
    "new_path": "config/app_v2.yaml",
    "key": "name",
    "emit_patch": true
  }
}
```

### Editing, patching, and merging

| Tool | Input args | Edit / merge args | Output control |
| --- | --- | --- | --- |
| `stury_edit` | `data` or `path`, `format` | `filter`, `patch`, `merge_patch`, `sheet`, `create`, `verify`, `edit_anchors` | `in_place`, `dry_run` |
| `stury_edit_batch` | `files` (paths or per-file edit objects), `format` | `filter`, `patch`, `merge_patch`, `sheet`, `verify_schema`, `verify_schema_path`, `dialect`, `verify_query`, `verify_lang`, `create`, `verify`, `edit_anchors` | `in_place`, `dry_run` |
| `stury_merge` | `base`/`base_path`, `ours`/`ours_path`, `theirs`/`theirs_path`, `format` | `strategy`, `diff3`, `key` | `in_place`, `dry_run` |

Format coverage:

- `stury_edit` and `stury_edit_batch` preserve comments and untouched formatting across YAML, TOML, JSON, JSONC, JSON5, HCL, XML, HTML, INI, Dotenv, Properties, Lua, Textproto, XLSX, and ODS. On XLSX and ODS workbooks, pass `sheet` (worksheet name or 0-based index) with `filter` or `patch` (`merge_patch` is not supported on spreadsheets).
- `stury_edit_batch` stages every file in memory, validates each staged output against optional `verify_schema`/`verify_schema_path` and `verify_query` (`verify_lang` defaults to `jq`), and commits via atomic rename only if every file passes.
- `stury_merge` performs lossless 3-way merges across text config and markup formats (JSON, JSONC, JSON5, YAML, TOML, HCL, XML, INI, Dotenv, Properties, Lua, Textproto). Valid `strategy` values are `strict` (default), `ours`, `theirs`, and `conflict-markers`.

Examples of `tools/call` arguments:

```json
{
  "name": "stury_edit",
  "arguments": {
    "path": "config/app.yaml",
    "patch": [
      { "op": "add", "path": "/service/ports/-", "value": 9090 }
    ],
    "dry_run": true
  }
}
```

```json
{
  "name": "stury_merge",
  "arguments": {
    "base_path": "deploy/base.yaml",
    "ours_path": "deploy/ours.yaml",
    "theirs_path": "deploy/theirs.yaml",
    "key": "name",
    "strategy": "conflict-markers",
    "diff3": true,
    "dry_run": true
  }
}
```

For `stury_merge`, `in_place: true` writes the merged output back to `ours_path`. When `strategy` is `strict` and conflicts occur, `stury_merge` leaves `ours_path` untouched (`"written": false`) and returns the conflict list (`path` and `kind`). When `strategy` is `conflict-markers` and `in_place: true`, it writes the file with conflict markers into `ours_path`.

### Schema tools

| Tool | Required args | Optional args | What it returns |
| --- | --- | --- | --- |
| `stury_schema_check` | `schema`/`schema_path` and `data`/`path` | `format`, `dialect` | `valid`, `error_count`, `errors[]`, `cached` |
| `stury_schema_infer` | `data` or `path` | `format`, `dialect` | `schema` (JSON object for `json-schema`, string for `sql-ddl`) |
| `stury_schema_impact` | `old_schema`/`old_path` and `new_schema`/`new_path` | `dialect`, `mode` | `mode`, `verdict`, `requires_data_scan`, `findings[]` (with `witness`, `violated_rule`, `failing_path` on breaking changes) |

Supported `dialect` values are `json-schema` (default), `sql-ddl`, and `xsd` (`stury_schema_infer` supports `json-schema` and `sql-ddl`). Unlike `stury check --schema` on the CLI, `stury_schema_check` and `stury_schema_impact` do not infer `dialect` from `.xsd` or `.sql` file extensions, so pass `"dialect": "xsd"` or `"dialect": "sql-ddl"` explicitly when checking non-JSON schemas. Valid `mode` values for `stury_schema_impact` are `backward` (default), `forward`, and `full`. Parsed schemas are cached across `stury_schema_check` and `stury_schema_impact` calls.

Examples of `tools/call` arguments:

```json
{
  "name": "stury_schema_infer",
  "arguments": {
    "path": "samples/events.ndjson",
    "dialect": "json-schema"
  }
}
```

```json
{
  "name": "stury_schema_check",
  "arguments": {
    "schema_path": "schemas/service.schema.json",
    "path": "config/app.yaml",
    "dialect": "json-schema"
  }
}
```

```json
{
  "name": "stury_schema_impact",
  "arguments": {
    "old_path": "schemas/v1.schema.json",
    "new_path": "schemas/v2.schema.json",
    "dialect": "json-schema",
    "mode": "backward"
  }
}
```

## Safe editing workflow with `dry_run` and `verify`

A reliable pattern for agents editing repository configs is a two-step preview-then-write flow. Consider this `config/app.yaml`:

```yaml
# Production web service config
service:
  name: api-gateway
  replicas: 2 # bump during peak traffic
  ports:
    - 8080
    - 8443
```

1. **Preview the change with `dry_run: true`.** Nothing is written to disk, and the response contains a unified diff instead of the full file:

   ```json
   {
     "jsonrpc": "2.0",
     "id": 20,
     "method": "tools/call",
     "params": {
       "name": "stury_edit",
       "arguments": {
         "path": "config/app.yaml",
         "filter": ".service.replicas = 5",
         "dry_run": true
       }
     }
   }
   ```

   Parsed JSON payload inside `result.content[0].text`:

   ```json
   {
     "changed": true,
     "path": "config/app.yaml",
     "written": false,
     "diff": "--- config/app.yaml\n+++ config/app.yaml\n@@ -1,7 +1,7 @@\n # Production web service config\n service:\n   name: api-gateway\n-  replicas: 2 # bump during peak traffic\n+  replicas: 5 # bump during peak traffic\n   ports:\n     - 8080\n     - 8443\n"
   }
   ```

   Both the header comment and the inline comment on `replicas` remain untouched.

2. **Apply atomically with `in_place: true` and `verify: true`.** `verify: true` re-parses the edited output before committing, and `in_place: true` writes via an atomic temp-file rename:

   ```json
   {
     "jsonrpc": "2.0",
     "id": 21,
     "method": "tools/call",
     "params": {
       "name": "stury_edit",
       "arguments": {
         "path": "config/app.yaml",
         "filter": ".service.replicas = 5",
         "in_place": true,
         "verify": true
       }
     }
   }
   ```

   Parsed payload in the reply:

   ```json
   {
     "changed": true,
     "path": "config/app.yaml",
     "written": true,
     "diff": "--- config/app.yaml\n+++ config/app.yaml\n@@ -1,7 +1,7 @@\n # Production web service config\n service:\n   name: api-gateway\n-  replicas: 2 # bump during peak traffic\n+  replicas: 5 # bump during peak traffic\n   ports:\n     - 8080\n     - 8443\n"
   }
   ```

When `in_place` is `false` and `dry_run` is `false`, `stury_edit` returns the full edited text in `output` (except for binary `.xlsx`/`.ods` workbooks, which return a text summary `diff` instead).

## Workspace security and limits

Because MCP clients pass tool arguments generated by a language model, `stury mcp` confines every file path (`path`, `old_path`, `new_path`, `schema_path`, `base_path`, `ours_path`, and `theirs_path`) to `--baseline-root` (default: current working directory):

- Relative segments (`..`) are normalized lexically before touching the disk, so paths like `../etc/passwd` fail immediately without revealing whether files outside the workspace exist.
- After lexical checks, target paths are canonicalized and checked against the canonicalized workspace root again, blocking symlinks that point outside the repo.
- Any path containing `.ssh`, `.gnupg`, `.aws`, `.kube`, or `.git` (case-insensitive, before or after symlink resolution) is rejected.
- Only regular files can be opened; directories, sockets, and device files are rejected.

Server flags for memory, payload, and execution bounds:

| Flag | Default | Purpose |
| --- | --- | --- |
| `--baseline-root DIR` | Current working directory | Workspace root jail for all file path arguments |
| `--max-request-bytes N` | `4194304` (4 MiB) | Maximum single JSON-RPC message size (also capped by `--max-memory`) |
| `--max-cache N` | `128` | Max cached compiled queries and parsed schemas (`0` disables; byte cap defaults to 16 MiB or `max_memory / 4`) |
| `--max-memory BYTES` | `67108864` (64 MiB for file reads) | Caps file reads, request size, cache size, and `sq` execution memory |
| `--max-depth N` | Format/engine default | Maximum nesting depth for parsing, schemas, merges, and queries |
| `--max-steps N` | Engine default | Maximum evaluation steps for `sq` edits and schema checks |
| `--max-nodes N` | Engine default | Maximum nodes loaded when parsing schemas |

## Troubleshooting

**`path '...' escapes workspace root '...'`**
The server was started from a directory that does not contain the target file, or the agent passed a path outside `--baseline-root`. Set `--baseline-root` explicitly in your MCP client config to the absolute path of your repository.

**`path '...' references a blocked sensitive directory`**
Paths under `.git`, `.ssh`, `.gnupg`, `.aws`, or `.kube` are always blocked by the server, even when inside `--baseline-root`. If you need to inspect a file from one of those locations manually, run the `stury` CLI directly in your terminal instead of over MCP.

**Client fails to spawn `stury` (`ENOENT` / command not found)**
Desktop clients such as Claude Desktop often start with a minimal `PATH` that omits Homebrew or Cargo directories. Run `which stury` in your terminal and put that full path into the `"command"` field of your client config.

**`'in_place' requires a workspace 'path' parameter`**
`in_place: true` only works when reading from a workspace file (`path` for `stury_edit`, `ours_path` for `stury_merge`), not when passing inline `data` or `ours` text.

**`Request exceeds --max-request-bytes`**
Pass a workspace `path` parameter so `stury` reads the file directly from disk (up to 64 MiB by default) rather than sending large document contents inline inside a JSON-RPC request. If you genuinely need larger inline payloads, pass `--max-request-bytes N`.

**YAML edit fails on an anchor or alias**
By default, `stury_edit` refuses to silently unshare YAML anchors or aliases (`&anchor` / `*alias`). Pass `"edit_anchors": true` in the tool arguments if unsharing is intentional.

**`stury_query` runs `jq` syntax when you wrote `sq`**
`stury_query` defaults to `jq` unless `stury.toml` sets `query_lang = "sq"` under `[defaults]`. Remember that `stury` discovers `stury.toml` from its current working directory, not from `--baseline-root`, so GUI clients launched outside the repo need `--config /path/to/repo/stury.toml` in `"args"` (or pass `"lang": "sq"` explicitly in the tool call).

## See also

- [Lossless config, markup, and spreadsheet editing](./lossless-editing.md)
- [3-way structural merging and Git merge driver](./merge.md)
- [Schemas: validation, inference, breaking changes, and codegen](./schemas-and-evolution.md)
- [Interactive REPL and persistent `serve` daemon](./repl-and-daemon.md)
- [CLI reference](../cli.md#stury-mcp--stury---mcp)
