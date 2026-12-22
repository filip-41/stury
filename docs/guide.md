# Library guide

This guide covers using `stury` as an Odin library. Every format builds into one concrete, non-generic `tape.Document` with no global mutable state, no `context.temp_allocator` use, and explicit allocator parameters.

## Setup

Clone `stury` into your project and point a `-collection:stury=` flag at its root:

```sh
git clone https://github.com/filip-41/stury vendor/stury
odin build . -collection:stury=vendor/stury/src -o:speed
```

- **Toolchain:** Odin `dev-2026-12-bf8d7f893` (LLVM 22).
- **Targets:** 64-bit little-endian (`amd64` and `arm64` on macOS, Linux, and Windows) plus freestanding `wasm32` (with `+tail-call`). On `amd64`, AVX2 (+ BMI/PCLMULQDQ) kernels are selected at runtime over an x86-64-v2 floor.

You can import either:

- **Per-format packages** (`stury:formats/json`, `stury:formats/dsv`, `stury:formats/toml`, `stury:formats/dotenv`, `stury:formats/properties`, `stury:formats/lua`, `stury:formats/ini`, `stury:formats/hcl`, `stury:formats/yaml`, `stury:formats/xml`, `stury:formats/html`, `stury:formats/cbor`, `stury:formats/msgpack`, `stury:formats/arrow`, `stury:formats/parquet`, `stury:formats/sheet`): each re-exports the document, path, record, error, and typed types you need, and when passed a constant `Spec`, lets the linker dead-strip every other spec and format.
- **The unified facade** (`stury:stury`): dynamically dispatches across all registered formats via `stury:engine`, adding format detection, cross-format conversion (`stury.format`), diffing, schema checking, CSS selection, table/Markdown rendering, and jq/JSONPath evaluation.

## Quick start

Using a single format package (`stury:formats/json`):

```odin
package main

import "core:fmt"
import "stury:formats/json"

Person :: struct {
	name: string `json:"name"`,
	n:    i64    `json:"n"`,
}

main :: proc() {
	src := transmute([]u8)string(`{"name":"ada","n":1}`)
	if err := json.validate(src, .Json); err != nil {
		buf: [256]u8
		fmt.eprintln(json.error_message(buf[:], err, src, json.as(.Json)))
		return
	}

	person: Person
	if err := json.unmarshal(src, &person, .Json); err != nil {
		return
	}
	defer delete(person.name)

	out, werr := json.marshal(&person)
	if werr != nil {
		return
	}
	defer delete(out)
	fmt.println(string(out)) // {"name":"ada","n":1}
}
```

Using the unified facade (`stury:stury`) across formats:

```odin
package main

import "core:fmt"
import "stury:formats/json"
import "stury:stury"
import "stury:formats/toml"

main :: proc() {
	toml_src := transmute([]u8)string("[user]\nname = \"ada\"\nid = 7\n")
	json_out, _, err := stury.format(toml_src, toml.Spec.Toml_1_1, json.Spec.Json)
	if err != nil {
		return
	}
	defer delete(json_out)
	fmt.println(string(json_out)) // {"user":{"name":"ada","id":7}}
}
```

## Packages

| Package | Role |
| --- | --- |
| `stury:stury` | Unified facade over all formats: `validate`, `build`, `scan`, `write`, `format`, `unmarshal`, `marshal`, `diff`, `commit`, `check_schema`, `comments`, `attributes`, `namespace`, `css`, `jq_run`, `jsonpath_eval`, `sql_eval`, `sq_compile`, `sq_eval`, `sq_edit`, `sq_check`, `embed_registry`, and the freestanding indexed filestore (`Store`, `Mem_Store_IO`, `store_*`) |
| `stury:formats/json` | JSON (RFC 8259), JSONC, and JSON5 |
| `stury:formats/dsv` | CSV (RFC 4180), TSV, and plain delimited text |
| `stury:formats/toml` | TOML 1.0 and TOML 1.1 |
| `stury:formats/dotenv` | `.env` configuration files (`export`, single/double/backtick quotes, `#` comments, lossless edits) |
| `stury:formats/properties` | Java `.properties` files (`=`/`:`/whitespace delimiters, `\` continuations, `\uXXXX` escapes, `#`/`!` comments, lossless edits) |
| `stury:formats/lua` | Data-only Lua 5.4 config tables (`return <expr>` or bare assignments, long strings/comments, hex numbers, lossless edits) |
| `stury:formats/ini` | INI / `.cfg` configuration files (`[section]` merging, `=`/`:` separators, `#`/`;` comments, continuations, lossless edits) |
| `stury:formats/hcl` | HCL2 / Terraform (`.hcl`, `.tf`, `.tfvars`) with labeled blocks, expressions, heredocs, templates, `#`/`//`/`/* */` comments, and lossless edits |
| `stury:formats/yaml` | YAML 1.2 and YAML 1.1 (`core`, `json`, `failsafe`, `1.1` dialects; `<<` merge keys; multi-document streams) |
| `stury:formats/xml` | XML 1.0 5th Ed. with namespaces, internal DTD subsets, and CSS selectors |
| `stury:formats/html` | WHATWG HTML5 document and fragment parser/serializer with CSS selectors |
| `stury:formats/cbor` | CBOR (RFC 8949) with preferred, deterministic, and length-first specs |
| `stury:formats/msgpack` | MessagePack and compact shortest-encoding MessagePack |
| `stury:formats/arrow` | Apache Arrow IPC File (`.File`) and Stream (`.Stream`) with LZ4/Zstd compression and decompression, column pruning, parallel batches, Arrow C Data / C Stream Interface export and import, and `rules.Description` schema mapping |
| `stury:formats/parquet` | Apache Parquet with Uncompressed/Snappy/Gzip/LZ4_RAW/Zstd compression and decompression, v1/v2/dictionary/delta pages, nested Dremel assembly, row-group statistics pushdown, parallel row-group scans, and `rules.Description` schema mapping |
| `stury:formats/sheet` | Freestanding Excel (`.xlsx`) and OpenDocument Spreadsheet (`.ods`) workbooks with ZIP/DEFLATE validation, shared/inline strings, sparse columns, multi-sheet selection, and rewrite-only tabular writing |
| `stury:lib/base/zstd` | Freestanding pure-Odin RFC 8878 Zstandard codec with strict decompression-bomb bounds |
| `stury:lang/jq` | jq 1.8.2 compiler, demand analyzer, VM, relational join helpers, and `~<lang>(...)` embedding |
| `stury:lang/jsonpath` | RFC 9535 JSONPath compiler, demand analyzer, and evaluator |
| `stury:lang/sql` | Stateless read-only SQL compiler (`SELECT`/`JOIN`/`UNNEST`/`LATERAL`/`GROUP BY`/`ORDER BY`), demand analyzer, frozen shared hash joins, and `~<lang>(...)` embedding |
| `stury:lang/sq` | Stury Query (`sq`) compiler, static checker, demand planner, streaming evaluator (`for`/`group`/joins/`match`), lossless `update` overlays, declarative `check` findings, universal pattern search, and `~<lang>(...)` embedding — see [docs/native.md](native.md) |
| `stury:engine` | Format registry, path/content detection (`engine.probe_content_format`), range formatting (`engine.format_range`), Arrow C Data/Stream bridging, demand-driven execution routing, `--explain` plan serialization, and runtime actuals (`engine.Exec_Stats` / `engine.explain_analyze_to`) |
| `stury:host` | Adaptive worker thread pool (`host.Pool`) implementing `tape.Runner` and crash-safe directory `tape.Store_IO` (`host.OS_Store_IO`) |
| `stury:render` | Aligned plain-text table and GFM Markdown pipe-table renderers |
| `stury:lib/core/tape` | Concrete `Document`, `Node`, `Fact`, `Reader`, `Step`, `Demand`, `Records`, `Options`, `Error`, `Store_IO` |
| `stury:formats/bstury` | Native `.bstury` canonical binary container codec (`save_document`, `save_documents`, `load_document`, `load_document_at`, `load_documents`, `fetch_rows`, `fetch_documents`, `commit`, `peek`, `validate`, `build`, `records_open`; also re-exported on `stury:stury`) — see [docs/native.md](native.md) |
| `stury:lib/schema/schema` | JSON Schema (Drafts 4–2020-12): compile, infer, sample, compare, Basic reports |
| `stury:lib/schema/ddl` | SQL `CREATE TABLE` DDL compiler producing compiled schema plans (`stury.schema_compile_ddl`) |
| `stury:lib/schema/xsd` | W3C XML Schema 1.0/1.1 subset (XSD) and DTD compiler producing compiled schema plans (`stury.schema_compile_xsd`, `stury.schema_compile_dtd`) |
| `stury:lib/schema/model` | Typed Odin models: validation rules, defaults, carriers, load/dump, redaction, RFC 9457 problems, Odin codegen |
| `stury:lib/ops/{edit,diff,write,typed,css}` | Low-level overlay editing, structural diff/RFC 6902 patch, streaming token writers, typed read plans, CSS selectors |

### Format specs

Each format package defines a `Spec` enum, all combined in `stury.Spec` (`engine.Spec`):

| Package | `Spec` values |
| --- | --- |
| `stury:formats/json` | `.Json` (RFC 8259), `.Jsonc`, `.Json5` |
| `stury:formats/dsv` | `.Csv`, `.Tsv`, `.Plain` |
| `stury:formats/toml` | `.Toml_1_0`, `.Toml_1_1` (default) |
| `stury:formats/dotenv` | `.Dotenv` |
| `stury:formats/properties` | `.Properties` |
| `stury:formats/lua` | `.Lua` |
| `stury:formats/ini` | `.Ini` |
| `stury:formats/hcl` | `.Hcl` |
| `stury:formats/yaml` | `.Yaml_1_2`, `.Yaml_Merge` |
| `stury:formats/xml` | `.Xml` |
| `stury:formats/html` | `.Html`, `.Fragment` |
| `stury:formats/cbor` | `.Cbor`, `.Preferred`, `.Deterministic`, `.Length_First` |
| `stury:formats/msgpack` | `.Msgpack`, `.Compact` |
| `stury:formats/arrow` | `.File`, `.Stream` |
| `stury:formats/parquet` | `.Parquet` |
| `stury:formats/sheet` | `.Xlsx`, `.Ods` |
| `stury:formats/bstury` | `.Bstury` (`stury.BSTURY`) |

Format-specific options pass through `tape.Options.format` (`tape.Dsv_Options`, `tape.Xml_Options`, `tape.Yaml_Options` with `dialect` in `.Core`, `.Json`, `.Failsafe`, or `.Yaml_1_1` and optional `no_merge`, and `tape.Sheet_Options` with `sheet`, `header_row` (1-based header worksheet row, 0 = first row), `no_header`, `all_sheets`, and `flags` (`Skip_Hidden_Sheets`/`Skip_Hidden_Rows`/`Skip_Hidden_Cols`; hidden content is included by default)). XLSX/ODS date/time cells surface as native `.Dates` values (`tape.date_kind`) and round-trip to Excel serials / ODF date values on write; spreadsheet writes are value-only and report dropped formulas/merges/styles/hidden state in their `dropped` facts. Passing options belonging to another format family returns `tape.Bad_Option`. For YAML, `validate` and `walk` accept YAML 1.2 complex collection keys (`? [a, b]: c`) while `build`/`scan` require scalar keys, and recursive aliases (`&a [*a]`) are refused as `Alias_Cycle`.

Recent package-level notes (pre-1.0):

- **JSON (`stury:formats/json`):** `non_finite = true` is `json.write`-only when `!jcs`; `marshal`/`dump`/`write(..., {jcs = true})` refuse it with `Bad_Option{"options"}`. `json.load` refuses non-nil `opts.format` and enforces `opts.budget.nodes` on skipped unknown fields. `json.marshal` escapes `0x7f` as `\u007f`. `json.dump`/`dump_to` route `jcs = true` through RFC 8785 canonical output.
- **HTML (`stury:formats/html`):** `html.Handle` and `html.Edit_Value` aliases were removed; use `edit.Handle` and `edit.Edit_Value`. `html.Rewriter` handles foreign self-closing elements and all 18 HTML void elements (plus `<image>`) without counting them against `max_depth`. Streaming CSS namespace selectors (`|t`, `p|t`, `*|t`, `[|a]`, `[p|a]`, `[*|a]`) return `.Unsupported`, and `match_stream` fails closed at `65,536` steps per handler call.
- **Arrow / Parquet (`stury:formats/arrow`, `stury:formats/parquet`):** `parquet.schema_writable` returns `(ok: bool, err: runtime.Allocator_Error)`. `arrow.schema_accum_finish` and `parquet.schema_accum_finish` return `(schema, runtime.Allocator_Error)` (`schema_accum_add`/`destroy` aliases removed). `arrow.write` enforces max nesting depth `62`, rejects negative `batch_rows`, normalizes offset-bearing ISO-8601 `Timestamp` strings to UTC (naive treated as UTC), and drops `Z` on `Time64` (FlatBuffers limitation). Inferred `Time`/`Timestamp` promote to `Nanosecond`/`Nanos` when sub-microsecond digits are non-zero (degrading to `Utf8` on `i64` ns overflow). `.Group` docs materialize repeated keys as arrays in Arrow/Parquet writers.
- **Facade (`stury:stury`):** `jq_run` initializes `$ENV` to `{}` even with empty `build_config`. `merge_patch_apply` over bytes defaults `patch_spec` to JSON (RFC 7396). Cancelled SQL runs report `.Stopped`. Unused `Bstury_*` aliases (other than `Bstury_Framing` and `BSTURY`), unused `Query_Options.{preloaded_aux, embed_host, fold}` fields, and unused `Document`-pair `patch_apply`/`merge_patch_*` overloads were removed.
- **Encoding & Regex (`stury:lib/base/{encoding,regex}`):** `transcode_to_utf8` returns `had_bom: bool`; `Options.keep_bom` was removed. `regex` exports `is_unicode_category`, `Property`/`in_property`, and `\y`/`\Y` grapheme cluster boundaries; RFC 9485 I-Regexp caps `{m,n}` repeats at `100,000`, and `MAX_PARSE_DEPTH` is `128` on `wasm32`/`wasm64p32` vs `1024` on native.
- **Spreadsheets (`stury:formats/sheet`):** XLSX `lossy_extras` allowlists parts preserved by `write_xlsx` (plus `xl/vbaProject.bin`); workbooks with unpreserved parts refuse in-place rewrite. `inspect` no longer truncates headers at 128 columns. ODS reads remove the 65,536-space `<text:s>` repeat cap and rely on `budget.expansion`/`budget.memory`.

`stury.format_by_name(name)`, `stury.format_of_path(path)`, and `stury.detect_format(bytes)` look up or detect formats dynamically (`toml` and `.toml` map to `toml.Spec.Toml_1_1`, matching the `stury:formats/toml` package default, `stury:engine`, and the CLI).

## Errors

Read operations return `tape.Error`, a union of:

- `tape.Fault`: syntax or grammar failure (`at` byte offset, `kind`, format-specific `code`).
- `runtime.Allocator_Error`: allocation failure.
- `tape.Exceeded`: budget limit reached (`depth`, `nodes`, `memory`, `steps`, or `expansion`).
- `tape.Piece_Gap`: streaming piece window could not advance.
- `tape.Bad_Option`: invalid or incompatible option name.

Format any `tape.Error` into a human-readable message with `tape.error_message(buf[:], err, src, format_handle)` (re-exported by each format package, e.g. `json.error_message`). Write operations return `write.Error` (`stury.Write_Error`), and overlay edits return `edit.Error` (`stury.Edit_Error`).

## Documents and facts

`build` produces a flat `tape.Document` whose nodes slice directly into `src` (so `src` must outlive the document unless `.Owns_Src` is set). Always free a document with `stury.destroy(&doc)` or `json.destroy(&doc)` (`tape.destroy(&doc)`).

Navigate a document with `tape.Reader`, `root`, `member`, `element`, `children`/`next_child`, `node_text`, and `node_number`:

```odin
import "stury:formats/json"
import "stury:lib/core/tape"

doc, err := json.build(src, .Json)
if err != nil {
	return
}
defer json.destroy(&doc)

r := tape.Reader{doc = &doc}
if user, p := tape.member(r, tape.ROOT, "user"); p == .Found {
	if name, np := tape.member(r, user, "name"); np == .Found {
		buf: [256]u8
		if text, ok := tape.node_text(&doc, name, buf[:]); ok {
			// `text` borrows from `src` when unescaped, or from `buf` when decoded.
			_ = text
		}
	}
}
```

### Document facts

Syntax-level metadata is stored as `tape.Fact` records attached to document nodes: comments (`.Comment`, `.Comment_Inline`, `.Comment_Foot`), YAML/TOML/CBOR/MessagePack tags (`.Tag`, `.Tag_Number`), anchors and aliases (`.Anchor`, `.Alias`), XML/HTML attributes (`.Attribute`), namespaces (`.Namespace`), processing instructions, doctypes, directives, and scalar or container styles (`.Style`).

`stury:stury` exposes fact inspection across all formats:

```odin
import "stury:stury"
import "stury:formats/xml"

doc, err := stury.build(xml_src, xml.Spec.Xml)
if err != nil { return }
defer stury.destroy(&doc)

// Inspect which fact kinds are present in the document.
present := stury.doc_facts(&doc)

// Read all comments in source order (works on JSONC, JSON5, TOML, YAML, XML, HTML, dotenv, INI, HCL).
cs, _ := stury.comments(&doc)
defer delete(cs)

// Select markup elements with CSS selectors and inspect decoded attributes & namespaces.
if hits, ok := stury.css(&doc, "book.featured"); ok {
	defer stury.destroy(&hits)
	for m in hits.matches {
		attrs, _ := stury.attributes(&doc, m.value)
		defer stury.destroy(attrs)
		ns, _ := stury.namespace(&doc, m.value)
		_ = ns
	}
}
```

For XML documents, `tape.member(r, node, "{urn:ns}local")` also resolves Clark-notation expanded names directly via namespace scopes.

## Paths and scans

When you only need a subset of fields from a large document, avoid building the entire tape:

- **`scan`**: compiles one or more `[]tape.Step` paths (`Name`, `Index`, `All`, `Slice`, `Descend`) into a `tape.Demand` with per-path `tape.Grain` (`.Whole`, `.Keys`, `.Exists`) and builds a partial `tape.Document` containing only demanded subtrees while validating skipped regions on row-oriented formats. On columnar formats (`stury:formats/parquet` and `stury:formats/arrow`), a column-pruned `scan` (or projection query) skips unread column chunks without decoding or judging their contents; use `validate` or a full `build` to validate every column.

```odin
import "stury:formats/json"
import "stury:lib/core/tape"

p0 := [?]tape.Step{tape.Name("user"), tape.Name("name")}
p1 := [?]tape.Step{tape.Name("items"), tape.All{}, tape.Name("id")}
paths := [?][]tape.Step{p0[:], p1[:]}

dem, derr := tape.demand_of(paths[:])
if derr != nil { return }
defer tape.destroy(&dem)

doc, err := json.scan(src, &dem, .Json)
if err != nil { return }
defer json.destroy(&doc)

r := tape.Reader{doc = &doc}
for k := 0; ; k += 1 {
	node, pres, has := tape.answer(r, 1, k)
	if !has { break }
	if pres == .Found {
		_ = node
	}
}
```

## Lossless edits

`stury:lib/ops/edit` (forwarded through `stury:stury` and every format package's `commit`/`commit_document`) edits a built `Document` through an `Overlay` and splices only the changed regions back into the original byte slice, keeping comments, key order, number spellings, and untouched formatting intact:

```odin
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:stury"

doc, err := stury.build(src, json.Spec.Jsonc)
if err != nil { return }
defer stury.destroy(&doc)

ov: stury.Overlay
if stury.edit_init(&ov, &doc) != nil { return }
defer stury.edit_destroy(&ov)

path := [?]tape.Step{tape.Name("version")}
if _, e := stury.set_path(&ov, path[:], stury.val_string("0.5.0")); e != nil { return }

res, cerr := stury.commit(&ov)
if cerr != nil { return }
defer stury.destroy_commit_result(&res)
// `res.bytes` holds the updated JSONC bytes with untouched comments preserved.
```

For low-level container mutations (`del_path`, `set_fact`, `insert_member`, `insert_element`, etc.), import `stury:lib/ops/edit` directly.

For 3-way syntax- and schema-aware merging across any supported format (with pinpoint conflict markers, keyed arrays, multi-document YAML matching, post-merge schema checks, and freestanding `diff3` fallback), use `stury.merge` (`engine.merge_bytes` / `engine.merge_documents`) and release the result with `stury.destroy_merge(&res)`.

## Typed `unmarshal` and `marshal`

Every format package includes streaming typed `unmarshal` (reading directly into Odin structs, slices, maps, unions, enums, pointers, `bit_set`, `time.Time`, and `typed.Raw` during the walk without building a `Document`) along with `marshal` and `marshal_to`:

```odin
import "stury:formats/json"

Config :: struct {
	host: string `json:"host"`,
	port: u16    `json:"port"`,
	tags: []string `json:"tags,omitempty"`,
}

cfg: Config
err := json.unmarshal(src, &cfg, .Json)
```

- Struct tags check the format's tag key first (`json`, `toml`, `yaml`, `xml`, `csv`/`dsv`, `cbor`, `msgpack`, `arrow`, `parquet`, `sheet`), falling back to `stury:"..."`.
- When decoding or encoding many values of the same type `T`, precompile a `Plan` once with `plan, err := json.plan_make(Config)` (`defer json.plan_destroy(&plan)`) and pass it in `Unmarshal_Options{plan = &plan}` or as `plan = &plan` to `marshal` / `marshal_to`.
- Cross-format typed I/O is also available via `stury.unmarshal(src, &cfg, spec)` and `stury.marshal(&cfg, spec)`.

## Records and `host.Pool`

Framed inputs (`.Lines` for NDJSON/DSV, `.Seq` for RFC 7464, `.Concatenated` for multi-doc YAML/CBOR/MessagePack/JSON, `.Elements` and `.Members` for container slicing) iterate in batches with `records_open`, `records_validate`, `records_next`, and `records_scan`:

```odin
import "stury:host"
import "stury:formats/json"
import "stury:lib/core/tape"

pool: host.Pool
if host.pool_init(&pool) != nil { return }
defer host.pool_destroy(&pool)

r := json.records_open(ndjson_src, .Lines, .Json, {runner = &pool.runner})
defer json.destroy(&r)

recs: [64]tape.Record
for {
	n := json.records_next(&r, recs[:])
	if n == 0 { break }
	for i in 0 ..< n {
		if recs[i].err == nil {
			_ = ndjson_src[recs[i].lo:recs[i].hi]
		}
	}
}
```

Rules for `host.Pool`:

- `pool_init(&pool, workers = 0)` defaults to one worker per CPU core and spawns helper threads lazily on the first parallel call.
- Do not move `pool` in memory between `pool_init` and `pool_destroy`.
- A pool runs one parallel call at a time; pass `&pool.runner` in `Options.runner` to parallelize large single-document `validate`/`build`/`unmarshal` calls as well as record batches.

## Query frontends (`stury:lang/jq`, `stury:lang/sql`, `stury:lang/jsonpath`, and `stury:lang/sq`)

### High-level execution via `stury:stury`

`stury.jq_compile` + `stury.jq_run`, `stury.sql_compile` + `stury.sql_eval`, `stury.jsonpath_compile` + `stury.jsonpath_eval`, and `stury.sq_compile` + `stury.sq_eval`/`stury.sq_edit`/`stury.sq_check` route queries through `stury:engine` over any format spec, applying demand analysis, partial scanning, and fast paths automatically. They also wire `stury.embed_registry()` by default for cross-language `~sql(...)`/`~sql{ ... }`, `~jq(...)`/`~jq{ ... }`, `~jsonpath(...)`/`~jsonpath{ ... }`, `~xpath(...)`/`~xpath{ ... }`, `~css(...)`/`~css{ ... }`, `~sq(...)`/`~sq{ ... }`, and `~peg(...)`/`~peg{ ... }` calls:

```odin
import "core:fmt"
import "stury:formats/json"
import "stury:stury"

prog, errs := stury.jq_compile(".items[] | select(.n > 5) | .name")
defer stury.jq_destroy(prog)
if len(errs) > 0 { return }

emit :: proc(ctx: rawptr, out_json: []u8) -> bool {
	fmt.println(string(out_json))
	return true
}

res := stury.jq_run(prog, src, json.Spec.Json, emit)
defer stury.jq_run_result_destroy(&res)
```

For RFC 9535 JSONPath with optional normalized paths:

```odin
jp, cerr := stury.jsonpath_compile("$.items[?@.n > 5].name")
if cerr.kind != .None { return }
defer stury.jsonpath_destroy(jp)

emit_jp :: proc(ctx: rawptr, out_json: []u8, norm_path: string) -> bool {
	fmt.printf("%s => %s\n", norm_path, string(out_json))
	return true
}

jres := stury.jsonpath_eval(jp, src, json.Spec.Json, emit_jp, opts = {want_paths = true})
```

For stateless SQL over any format (with optional auxiliary sources for `JOIN`s):

```odin
sp, serr := stury.sql_compile("SELECT dept, SUM(amount) AS total FROM input GROUP BY dept ORDER BY total DESC")
if serr.kind != .None { return }
defer stury.sql_destroy(sp)

sres := stury.sql_eval(sp, src, json.Spec.Json, emit)
defer stury.sql_eval_result_destroy(&sres)
```

### Direct low-level execution

For zero-serialization `query.Value` evaluation, custom variables/hooks, cancellation flags, or reusing `jq.Run` / `sql.Run` / `jsonpath.Run` across inputs:

- Import `stury:lang/jq` and `stury:lib/query`: compile once into an immutable `^jq.Program` (safe to share across threads), initialize a per-thread `query.Heap` and `jq.Run` with `jq.run_init`, and call `jq.run_value`.
- Import `stury:lang/sql` and `stury:lib/query`: compile once into an immutable `^sql.Program`, optionally prebuild a lock-free `sql.Shared_Join_Cache` for parallel joins, and evaluate via `sql.eval` or reusable `sql.Run` (`sql.run_init` / `sql.run_doc` / `sql.run_finish` / `sql.run_destroy`).
- Import `stury:lang/jsonpath` and `stury:lib/query`: compile once into an immutable `^jsonpath.Program`, then call `jsonpath.eval` or reuse `jsonpath.Run` via `jsonpath.run_init` / `jsonpath.run_value` / `jsonpath.run_destroy`.
- Import `stury:lang/sq` and `stury:lib/query`: compile once into an immutable `^sq.Program` with `sq.compile`, then evaluate expressions or `update { ... }` overlays with `sq.eval` (or return `check { ... }` findings with `sq.eval_check`) over a per-thread `query.Heap`, passing `sq.Eval_Options` for `input`, `args`, `sources`, host codec hooks, and step budgets. Selector calls `css()`/`xpath()`/`jsonpath()` are not wired in `sq` programs; use the shared `~css{ ... }`/`~xpath{ ... }`/`~jsonpath{ ... }` embeds in jq or SQL instead. See [docs/native.md](native.md#sq-stury-query) for the language.
- To enable `~<lang>(...)`/`~<lang>{ ... }` in direct low-level callers without importing all frontends, construct a stack `query.Embed_Registry` containing only the providers you want (`jq.embed_provider()`, `sql.embed_provider()`, `jsonpath.embed_provider()`, `sq.embed_provider()`, `engine.css_embed_provider()`) and pass it in `Compile_Options.embed`.

## Schemas and models

### JSON Schema, SQL DDL, and XML XSD / DTD (`stury:lib/schema/schema`, `ddl`, `xsd` & `stury:stury`)

Compile a JSON Schema (Drafts 4, 6, 7, 2019-09, 2020-12), SQL DDL, W3C XSD 1.0/1.1 subset, or XML DTD once and validate any format in streaming mode (zero DOM allocation) or against a built `Document`:

```odin
import "stury:formats/cbor"
import "stury:formats/json"
import "stury:stury"
import "stury:formats/toml"

sc, serr := stury.schema_compile(schema_json)
if serr.kind != .None {
	stury.schema_error_destroy(&serr)
	return
}
defer stury.schema_destroy(sc)

r1 := stury.check_schema(json_bytes, json.Spec.Json, sc)
defer stury.destroy_check_result(&r1)

r2 := stury.check_schema(toml_bytes, toml.Spec.Toml_1_1, sc)
defer stury.destroy_check_result(&r2)

r3 := stury.check_schema(cbor_bytes, cbor.Spec.Cbor, sc)
defer stury.destroy_check_result(&r3)
```

For SQL DDL schemas, use `stury.schema_compile_ddl(ddl_bytes)`. For W3C XSD 1.0/1.1 subset and DTD schemas (including XML documents with internal `<!DOCTYPE [...]>` subsets), use `stury.schema_compile_xsd(xsd_bytes_or_doc)` and `stury.schema_compile_dtd(dtd_bytes)` (with optional `stury.Xsd_Meta`).

JSON Schema compilation (`schema.Options`) supports `$id`/`$anchor` external `$ref` resolution (including resolution-chain error diagnostics) and selective format assertion exemptions via `skip_formats: rules.String_Formats` (`stury:lib/schema/rules`). Validation (`check.Options` from `stury:lib/schema/check`) supports `skip_formats` and `best_match = true` (capped at 64 arms; larger unions emit plain `.No_Arm`) to report the closest failing branch when an `anyOf` or `oneOf` union fails to match.

Streaming `stury.check_schema(xml_bytes, xml.Spec.Xml, sc)` validates XML attributes (including typed attributes), XSD `xs:sequence` and DTD child-element order, XSD scalar types, repeated elements, and prefixed `targetNamespace` elements directly without extra flags, and accepts optional `xml_opts = {infer = true}`. Unsupported XSD constructs (`xs:assert`/`xs:assertion`, `xs:unique`/`xs:key`/`xs:keyref`, `xs:alternative`, `xs:openContent`, `substitutionGroup`, external `xs:include`/`xs:import`) fail closed with `.Unsupported`.

For schema inference (`schema.Inferred`, `schema.infer_document`, `schema.inferred`, `schema.write_schema`), sample generation (`schema.sample`, `schema.sample_each` where `Sample_Sink` returns `bool` and `false` stops early), schema comparison (`schema.compare`), and Basic output reports (`schema.write_basic_report`), import `stury:lib/schema/schema` directly.

### Typed models (`stury:lib/schema/model`)

`stury:lib/schema/model` compiles validation rules, field constraints, defaults, custom carriers, redaction rules, and RFC 9457 problem reporting onto an Odin struct type `T`:

```odin
import "stury:formats/json"
import "stury:lib/schema/model"

User :: struct {
	name:  string `stury:"minLength=1"`,
	email: string `stury:"format=email"`,
	age:   int    `stury:"minimum=0,maximum=150"`,
}

m, merr := model.compile(nil, User)
if merr != nil { return }
defer model.destroy(&m)

user: User
sink: model.Sink
defer model.destroy(&sink)
if err := model.load(&m, src, json.as(.Json), json.reads(.Json), &user, &sink); err != nil {
	// `sink.entries` holds every validation failure with JSON Pointer and byte offset.
	return
}
```

Use `model.Registry` to register naming conventions, default values, factories, extra-field policies, and typed `model.register` `after`/struct validators before calling `model.compile(&reg, T)`. `model.dump` / `model.dump_document` serialize `T` with optional `exclude_unset`, `exclude_none`, `exclude_defaults`, and `redact_paths` support. (Standalone named validator registries and `validate=`/`validator=` tags were removed.)

## Table and Markdown rendering (`stury:render`)

`stury:render` renders a `tape.Document` (or a slice of documents via `render.write_docs`) into aligned plain-text columns or GitHub-Flavored Markdown pipe tables, right-aligning numeric columns automatically:

```odin
import "core:fmt"
import "stury:formats/json"
import "stury:render"
import "stury:stury"

doc, err := stury.build(src, json.Spec.Json)
if err != nil { return }
defer stury.destroy(&doc)

tbl, terr := render.write(&doc, .Table, {sort_keys = true})
if terr == nil {
	defer delete(tbl)
	fmt.print(string(tbl))
}

md, merr := render.write(&doc, .Markdown, {compact = true})
if merr == nil {
	defer delete(md)
	fmt.print(string(md))
}
```

## Indexed multi-format store (`stury:stury`, `stury db`)

`stury:stury` provides a freestanding directory-backed filestore (`Store`) backed by an injected `tape.Store_IO` vtable (`host.os_store_io_init` on native OSes or `stury.mem_store_io_init` in memory / Wasm). It supports CRUD (`store_init`, `store_open`, `store_put`, `store_get`, `store_get_formatted`, `store_render_entry`, `store_edit`, `store_rm`, `store_mv`, `store_ls`, `store_stat`, `store_compact`), incremental directory `store_sync` / `store_export`, persistent equality hash indexes (`store_index_add` / `store_index_rm` / `store_index_ls`) accelerating catalog-backed `store_query_sql` / `store_query_sq` joins, `store_query_jq`, and store-wide UTF-8 trigram fuzzy search (`store_search`):

```odin
import "stury:host"
import "stury:stury"

os_io: host.OS_Store_IO
vt, io_err := host.os_store_io_init(&os_io, "my.stdb")
if io_err != .None { return }
defer host.os_store_io_destroy(&os_io)

store, err := stury.store_init(vt)
if err.kind != .None { stury.store_error_destroy(&err); return }
defer stury.store_close(&store)

_, _ = stury.store_put(&store, "services/auth.yaml", transmute([]u8)string("port: 8080\nstatus: timeout\n"))
_, _ = stury.store_put(&store, "users.csv", transmute([]u8)string("id,name\n1,ada\n2,bob\n"), {infer = true})
_, _ = stury.store_index_add(&store, "idx_user_id", "users", "id", unique = true)
_ = stury.store_edit(&store, "auth", ".port = 9090")

hits, serr := stury.store_search(&store, "timout", {limit = 10})
if serr.kind == .None {
	defer stury.store_destroy_search_hits(hits)
}
```

## See also

- [CLI reference](cli.md): `stury` command line reference
- [C API](capi.md): `libstury` C99/C\+\+11/Python embedding guide
- [Architecture](architecture.md): layered design and package layout
- [Benchmarks](benchmarks.md): throughput and memory measurements
