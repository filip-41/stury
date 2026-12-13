# stury-hub UI (In Development)

> **Status:** Early-stage, in-development frontend for [`stury-hub`](../README.md). Layouts, components, and interactions are actively evolving.

This package contains the web interface for `stury-hub`, built with React, TypeScript, Vite, and Tailwind CSS. At build time, `dist/` is compiled and embedded directly into the `stury-hub` Rust binary (`rust-embed`), so the Hub ships as a single self-contained executable with no separate frontend server required.

## What it covers today

- **Knowledge Pool:** Workspace dashboard, source management (mount, sync, pause/resume), per-source configuration with glob exposure rules, and an indexed file catalog.
- **Workspace Files:** VS Code-style multi-tab viewer with native code view (virtualized for large files), paginated table/tree view, on-the-fly cross-format preview, hover inspect metadata, diffed edits, and Save As conversion with selectable Stury specs and format options.
- **Query Workbench:** Inline language switcher (`SQL`, `jq`, `JSONPath`, `XPath`, `CSS`), persisted saved queries, side file preview, opt-in live preview, and tabular or cross-format output with copy and workspace export.
- **Schemas:** Single/batch validation, schema inference with save-to-workspace, and structural schema diffing.
- **MCP:** Gateway setup & tool toggles alongside a live SSE Agent Activity feed.
- **Responsive layout:** Desktop 3-column workbench and mobile drawer + bottom navigation bar.

## Planned evolution

- Pluggable connector setup and settings views (Git, S3, databases, cloud spreadsheets) via `src/connectors/registry.ts`.
- Write approval queue and audit review flows reusing the standalone `DiffViewer` primitive.
- Policy controls for schema-on-write enforcement and richer spreadsheet editing (formula bar, formatting/comment inspection, multi-sheet workflows).

## Development

Build the embedded bundle (used by `make build-hub`):

```sh
npm --prefix hub/ui ci
npm --prefix hub/ui run build
```

For hot-reloading UI development against a running `stury-hub` backend on `127.0.0.1:7420`:

```sh
npm --prefix hub/ui run dev
```

## Structure

- `src/state/` — domain contexts (`HubContext`, `EditorContext`, `ActivityContext`, `ToastContext`).
- `src/shell/` — responsive navigation chrome, section registry, and lazy-loaded section canvas.
- `src/components/ui/` — shared primitives (`Modal`, virtualized `CodeViewer`, `DiffViewer`, `FormatOptionsBar`, `BinaryOutputCard`, `RelativeTime`, `ConfirmButton`).
- `src/components/{pool,schema}/` & `src/components/` — feature views (`FileEditorView`, `QueryView`, `ConvertView`, `McpView`, `DataView`, `DiffDrawer`, `QuickCommandModal`).
- `src/connectors/` — source connector descriptor registry.
