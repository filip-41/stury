# stury-hub (In Development)

> **Status:** Early-stage, in-development demo. Interfaces, configuration, and UI workflows are actively evolving and not yet frozen.

`stury-hub` is a local workspace UI and Model Context Protocol (MCP) server built on top of the Stury engine via its static C ABI (`libstury.a`). It compiles into a single Rust binary with the React frontend embedded, giving both human teams and AI agents one shared, format-agnostic workspace over structured files.

## What it offers today

- **Knowledge Pool & Virtual Mounts:** Point `stury-hub` at a local folder (plus optional mounted directories) with incremental indexing, warm file caching, and `⌘K` symbol search, configured under `.stury-hub/`.
- **Workspace File Editor:** Multi-tab editor with native text view, optional paginated table/tree view, on-the-fly cross-format preview, hover inspect metadata, surgical diffed edits (including Excel/ODS formula and comment preservation), and **Save As** conversion across Stury's supported specs and write options.
- **Query Workbench:** Run stateless `SQL` (including cross-file `JOIN`s), `jq`, `JSONPath`, `XPath`, and `CSS` queries with saved queries, opt-in live preview, file previews, tabular or cross-format output rendering, copy, and workspace export.
- **Schemas:** Validate files (single or batch) against JSON Schema, infer JSON Schema / SQL DDL from any supported format, and diff schema versions.
- **MCP Server (HTTP & stdio):** Expose workspace files, queries, schema checks, and surgical edits over Streamable HTTP (`/mcp`) or stdio (`stury-hub mcp <dir>`), with per-source glob exposure rules (`allow` / `read-only` / `exclude`), schema gates, tool toggles, and a live Agent Activity stream.

## Where it is headed

- **More linked sources:** Connectors beyond local folders (Git repositories, S3/object storage, Postgres/databases, cloud spreadsheets/drives) behind a pluggable source provider interface.
- **Audit & approval over writes:** Reviewable pending-change queues, rich diff approval gates, and structured audit logs over human and agent mutations.
- **Schema enforcement & governance:** Configurable schema-on-write policies (warn, block, or require approval) and fine-grained per-source rules.
- **Full format & spreadsheet fidelity:** Bringing the full breadth of Stury CLI formats into the Hub, including deeper Excel (`.xlsx`/`.xlsm`) and `.ods` editing fidelity (formulas, styles, tables, multi-sheet workflows) and streaming support for large datasets.

## Building and running

From the repository root (requires Odin `dev-2026-12` on LLVM 22, Rust/Cargo, and Node.js/npm):

```sh
make hub                        # build and launch on docs/demo/files (http://127.0.0.1:7420)
make hub HUB_DIR=/path/to/dir   # launch on your own directory
make build-hub                  # build build/stury-hub without launching
make test-hub                   # run Rust unit and integration tests
```

Useful CLI flags on `build/stury-hub`:

```sh
./build/stury-hub <dir> --port 7420 --read-only   # read-only mode
./build/stury-hub <dir> --no-ui                   # headless API + MCP only
./build/stury-hub mcp <dir>                       # stdio MCP server for CLI/IDE agents
```

## Layout

- `src/ops/` — transport-agnostic domain operations (`read`, `query`, `schema`, `mutate` with pluggable `MutationGate`) shared by HTTP and MCP.
- `src/api/` — thin Axum HTTP routes, SSE live updates, and embedded UI serving.
- `src/sources/` — `Source` abstraction (`ObjectStamp`, `SourceCaps`) and local filesystem provider.
- `src/mcp.rs` — Streamable HTTP and stdio JSON-RPC 2.0 MCP transport.
- `src/ffi.rs` — safe Rust bindings to `libstury.a`.
- `ui/` — embedded React/TypeScript frontend (see [ui/README.md](ui/README.md)).
