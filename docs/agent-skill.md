# Using stury with AI Agents

`stury` provides deterministic, offline-by-default structured data inspection, querying, validation, diffing, 3-way merging, and comment-preserving edits via both CLI and MCP (`stury mcp`).

## Recommended workflow

1. **Inspect or outline first:** Run `stury inspect <file>` (`stury_inspect`) to detect format, size, root kind, and top-level keys without scanning huge binary files, or `stury outline <file>` (`stury_outline`) for a budget-bounded structural summary with copyable `jq`, `sq`, or JSON Pointer paths.
2. **Query read-only:** Pick the best query language (`stury help languages` or resource `stury://languages`):
   - `--jq` (default): concise extraction, exact 64-bit integers, `jq 1.8.2` semantics.
   - `--sq`: readable pipelines, joins (`--with`), declarative `check --sq`, and `edit --sq`.
   - `--sql`: vectorized aggregation/grouping over CSV, NDJSON, Parquet, Arrow, or `.dbsty/`.
   - `--jsonpath`, `--xpath`, `--css`, `--peg`: targeted navigation and text extraction.
3. **Preview edits before writing:** Use `--diff` (CLI) or `"dry_run": true, "verify": true` (MCP `stury_edit` / `stury_edit_batch` / `stury_patch` / `stury_merge`) to inspect the minimal unified diff before passing `-i/--in-place` or `"in_place": true`. For multi-file edits with invariants, use `stury edit --atomic --verify-schema/--verify-query` (CLI) or `stury_edit_batch` (MCP) so all files are verified before any rename commits.
4. **Validate schemas & evolution:** Use `stury check --schema <schema> <file>` (`stury_schema_check`) for validation and `stury schema impact <old> <new>` (`stury_schema_impact`) for verified breaking-change counterexamples.

## Safety guarantees

- Offline by default: no network fetches, no XXE, no external schema resolution unless opted in.
- MCP path jailing: all tool `path` parameters and `file://` resources are confined to `--baseline-root` (default: cwd) and block `.ssh`, `.gnupg`, `.aws`, `.kube`, and `.git`.
- Loopback-only HTTP: `stury mcp --http <ADDR>` refuses non-loopback bind addresses and non-loopback `Origin` headers.
- Predictable exit codes: `0` success, `1` falsy (`-e`) / diff / conflict / validation finding / dirty `--check`, `2` usage or config error, `3` compile error, `4` no output (`-e`), `5` runtime/parse/limit error (`halt_error(N)` exits with `N` matching `jq 1.8.2`).
