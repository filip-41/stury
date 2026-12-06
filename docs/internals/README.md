# Stury Architecture and Internals

Stury is layered from freestanding Layer 0 primitives up through format-neutral core and operations packages, independent format codecs, query frontends, the dynamic execution engine, and user shells. Every package below `engine` has no format-to-format imports and holds no mutable global state. Allocators, scratch arenas, budgets, and thread pools (`host.Pool` implementing `tape.Runner`) are passed explicitly.

```
   CLI (`cli`)  ·  C ABI (`capi`)  ·  Odin Facade (`stury`)
                              │
                 Execution Engine (`engine`)
            ┌─────────────────┼─────────────────┐
     Query Frontends      Formats (11)       Render (`render`)
   (`jq`, `jsonpath`,     `json`, `yaml`,    Host Pool (`host`)
        `sql`)            `toml`, `dsv`,
            │             `xml`, `html`,
            │             `cbor`, `msgpack`,
            │             `arrow`, `parquet`,
            │             `sheet`
            └────────┬────────┴────────┐
         Query & Schema (`lib/query`, `lib/schema/*`)
                              │
         Operations (`lib/ops/*`) · Codecs (`lib/codec/*`)
                              │
      Core (`lib/core/tape`, `lib/core/hook`, `lib/core/docbuf`)
                              │
  Base (`lib/base/kernel`, `lib/base/spell`, `lib/base/regex`, `lib/base/zstd`)
```

## Base (`lib/base/*`)

Freestanding primitives with no OS dependencies and no mutable global state, shared by every higher layer.

- [Layer 0 Primitives (`primitives.md`)](primitives.md): `lib/base/kernel` provides 64-byte SIMD `Block` operations, x86 `.V2`/`.V3` tiering, NEON/Wasm/`NO_SIMD` fallbacks, UTF-8 validation, and lane compaction. `lib/base/spell` provides SWAR number parsing, Zmij float formatting, Mersenne number hashing, JSON escapes, HTML5 entities, RFC 3339 dates, RFC 4648 base64, and RFC 6901 pointers.
- [Regular Expression Engine (`regex.md`)](regex.md): `lib/base/regex` implements Oniguruma (jq), ECMA-262 `u` (JSON Schema), and RFC 9485 I-Regexp (JSONPath), with tiered DFA, counting automaton, visited-set, and backtracking VM execution, Unicode 17.0 property tables (`in_property`), and pattern sampling.
- **Zstandard (`lib/base/zstd`):** Freestanding RFC 8878 Zstandard decoder (`zstd.odin`, `block.odin`, `fse.odin`, `huffman.odin`, `xxhash64.odin`) with multi-frame streaming, skippable frames, XXH64 checksums, and window/output/ratio caps, shared by `engine` decompression and `parquet`.

## Core (`lib/core/*`), Shared Codecs (`lib/codec/*`), and Read Pipelines (`lib/ops/build`)

- [Tape, Hook Protocol, and Read Pipelines (`tape-and-build.md`)](tape-and-build.md): `lib/core/tape` defines the 16-byte `Token`/`Node` tape, `Document`, `Format`/`Reads`, `Tabular_Ext`, `Demand` tries, and lazy `Doc_Index`/`Line_Index`. `lib/core/hook` defines the compile-time `Protocol`, `Memory_Budget`, `Open_Keys`, and streaming piece carryover. `lib/core/docbuf` holds shared `Document` and `Doc_Ext` assembly buffers used across build, write, and edit paths. `lib/ops/build` provides `Builder`, `Finder`, `Scanner`, `query`, streaming pieces, record framing, and parallel segmented builds.
- **Shared Codec Helpers (`lib/codec/binary`, `lib/codec/markup`):** `lib/codec/binary` shares binary streaming carryover, parallel seam planning, record framing, and binary overlay composition across CBOR and MessagePack. `lib/codec/markup` shares markup overlay composition and iterative typed unmarshaling across XML and HTML5.

## Operations (`lib/ops/*`)

Format-neutral algorithms operating over `tape.Document` and `hook` walks.

- [Output and Byte-Preserving Edits (`output.md`)](output.md): `lib/ops/write` (`Out`, scalar extraction, iterative `Tree`, `.Group` array grouping, `Sequence`/`Token_Tape`) and `lib/ops/edit` (sparse handle-addressed `Overlay`, byte and move splicing, incremental `splice_document`, and `materialize_subtree`).
- [Typed Plans, Unmarshaling, and Marshaling (`typed.md`)](typed.md): `lib/ops/typed` compiles Odin `typeid` plans for single-pass unmarshaling (`Text_Reader`, `Refusing_Reader`, `Cells_Reader`), parallel unmarshaling, and token or direct marshaling.
- [Structural Diff, Patch, and CSS Selectors (`diff-and-css.md`)](diff-and-css.md): `lib/ops/diff` (iterative Myers, position, set, and key-rule diffs, fact diffing, RFC 6901/6902 patches) and `lib/ops/css` (Selectors Level 4 compiler and iterative markup matcher).

## Query and Schema (`lib/query`, `jq`, `jsonpath`, `sql`, `lib/schema/*`)

- [Query Values (`query.md`)](query.md): `lib/query` provides 16-byte ref-counted `Value`s on a budgeted `Heap`, zero-copy document views, facts, overlays, paths, patches, and joins.
- [jq Language Engine (`jq.md`)](jq.md): `jq` implements the LALR frontend, module and prelude compiler, explicit-stack continuation VM, `.Native` fast paths, joins, standard library builtins, and static backward demand and hint planning.
- [JSONPath (`jsonpath.md`)](jsonpath.md): `jsonpath` implements the RFC 9535 parser, type checker, static demand and hint planner (`omit_absent` projections), direct fast paths, and explicit-stack VM.
- **Stateless SQL (`sql`):** Lexer, parser, resolver, planner, and evaluator (`lex.odin`, `parse*.odin`, `resolve*.odin`, `plan*.odin`, `eval*.odin`, `expr*.odin`, `funcs*.odin`, `group*.odin`, `join*.odin`) for read-only `SELECT` queries, joins, grouping, aggregations, and static engine hints over any format.
- [Schema Internals (`schema.md`)](schema.md): `lib/schema/rules` (IR, `Value`, arbitrary-precision `Decimal`, `Leaf`, 19 string formats, IDNA, URIs), `lib/schema/check` (streaming factored validation plus XML attributes, scalars, and namespaces), `lib/schema/ddl` (SQL `CREATE TABLE`), `lib/schema/xsd` (W3C XSD 1.0/1.1 and DTD), `lib/schema/schema` (Drafts 4 through 2020-12, inference, sampling, inclusion comparison), `lib/schema/model` (Odin struct schemas, streaming load, direct dump, migrations), and `lib/schema/gen` (Odin source generation).

## Formats

Each format imports only layers below `lib/query`, holds no mutable global state, builds freestanding on `wasm32`, and dead-strips cleanly when used directly.

- [JSON, JSONC, and JSON5 (`json.md`)](json.md): tail-call state machine, member-gap predictor, SIMD string and number blocks, parallel seam builds, NDJSON and RFC 7464 records, direct marshal and model dump, and byte-preserving edits.
- [YAML 1.2 and 1.1 (`yaml.md`)](yaml.md): Core, JSON, Failsafe, and YAML 1.1 dialects, `.Yaml_Merge` (`<<`), 64-byte SIMD line and block masks, bounded alias expansion, parallel `---` record chunks, direct marshal and dump, and layout-preserving edits.
- [TOML 1.0 and 1.1 (`toml.md`)](toml.md): `Table_Tree` parser, SIMD/SWAR strings, single-pass numbers and dates, direct `typed.marshal_direct`, and section-preserving edits.
- [Delimited Text (`dsv.md`)](dsv.md): CSV, TSV, and plain delimited 64-byte SIMD scanning, `Tabular_Ext` O(1) lookup, two-phase quote-parity parallel builds and records, direct marshal, and O(edits) cell splicing.
- [XML 1.0 (`xml.md`)](xml.md): XML 1.0 + Namespaces, internal DTD subsets and entities, sparse namespace scopes, speculative parallel builds, direct marshal, and markup splicing.
- [HTML5 (`html.md`)](html.md): WHATWG HTML5 tokenizer and iterative tree builder, foreign SVG/MathML content, case-folded CSS wrapper, `lib/codec/markup` typed unmarshaling, and verified markup splicing.
- [CBOR (`cbor.md`)](cbor.md): RFC 8949 (`.Cbor`, `.Preferred`, `.Deterministic`, `.Length_First`), tags, bignums, decimals, parallel container builds, speculative parallel RFC 8742 record streams, and binary splicing.
- [MessagePack (`msgpack.md`)](msgpack.md): `.Msgpack` and canonical `.Compact`, Timestamp `ext -1`, parallel container builds and record streams, direct marshal and model dump, and binary splicing.
- **Apache Arrow IPC (`arrow`):** File (`.File`, Feather v2) and streaming (`.Stream`) FlatBuffers metadata decoding, column scanning, parallel builds, record streams, schema inference, and columnar writing.
- **Apache Parquet (`parquet`):** Thrift footer and page decoding, Snappy/Gzip/Zstd decompression (`lib/base/zstd`), statistics-guided row-group pruning, flat and nested parallel builds, record streams, and chunked writing.
- **Spreadsheets (`sheet`):** ZIP archive and XML workbook readers and writers for Excel (`.Xlsx`) and OpenDocument Spreadsheet (`.Ods`), tabular tape builds, record iteration, and typed I/O.

## Engine, Facade, C ABI, and CLI

- [Execution Engine (`engine.md`)](engine.md): `engine` owns the 11-format registry (TOML 1.1 default), compression and format detection, the query contract router (`.Whole`, `.Scan`, `.Records_*`, `.Projection_Direct`, `.Conditional_Whole`, `.Spine_Parallel`, `.Files_Parallel`), wave-bounded JSON and DSV parallel executors, and multi-source joins.
- [C ABI (`capi.md`)](capi.md): `capi` (`capi/stury.h`) exposes a zero-global C99/C11/C++11 shared library with opaque arena, document, overlay, schema, jq, JSONPath, and SQL handles, backed by compile-time ABI `#assert` layout checks.
- [Command-Line Interface (`cli.md`)](cli.md): `cli` is the standalone `stury` binary over `engine`, with `mmap` I/O, bounded `Byte_Stream` and incremental `Json_Streamer`, table and Markdown rendering (`render/`), reusable worker pool (`host/`), project configuration, CI reports, shell completions, subcommands (`check`, `fmt`, `edit`, `diff`, `schema`, `config`, `completions`), and the persistent NDJSON server (`stury serve`).
- **Odin Facade (`stury/`), Table Renderer (`render/`), and Thread Pool (`host/`):** `stury` re-exports multi-format entry points and reusable sessions over `engine`, `jq`, `jsonpath`, and `sql` (direct format packages remain independent for dead-stripping). `render` formats aligned plain-text and GFM tables over `tape.Document`. `host` provides the persistent worker pool implementing `tape.Runner`.
