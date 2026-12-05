# Stury Architecture & Internals

Stury is layered strictly from freestanding Layer 0 primitives up through format-neutral core/operations, independent format codecs, query frontends, the dynamic execution engine, and user shells. Every package below `engine` has zero format-to-format imports and holds no mutable global state; allocators, scratch arenas, budgets, and thread pools (`host.Pool` -> `tape.Runner`) are passed explicitly.

```
  CLI (`cli`)  ·  C ABI (`capi`)  ·  Odin Facade (`stury`)
                             │
                Execution Engine (`engine`)
               ┌─────────────┼─────────────┐
         Query Frontends  Formats (8)   Render (`render`)
        (`jq`, `jsonpath`)  │           Host Pool (`host`)
               └──────┬─────┴──────┐
         Query & Schema (`lib/query`, `lib/schema/*`)
                             │
             Operations (`lib/ops/*`)
                             │
          Core (`lib/core/tape`, `lib/core/hook`)
                             │
    Base (`lib/base/kernel`, `lib/base/spell`, `lib/base/regex`)
```

---

## Base (`lib/base/*`)

Freestanding, zero-OS, zero-global-state primitives shared by every higher layer.

- **[Layer 0 Primitives (`primitives.md`)](primitives.md)** — `lib/base/kernel` (64-byte SIMD `Block`s, x86 `.V2`/`.V3` tiering, NEON/Wasm/`NO_SIMD` fallbacks, UTF-8, `compress`) and `lib/base/spell` (SWAR number parsing, Zmij float formatting, Mersenne number hashing, JSON escapes, HTML5 entities, RFC 3339 dates, RFC 4648 base64, RFC 6901 pointers).
- **[Regular Expression Engine (`regex.md`)](regex.md)** — `lib/base/regex`: Oniguruma (jq), ECMA-262 `u` (JSON Schema), and RFC 9485 I-Regexp (JSONPath); tiered DFA/counting/visited/VM execution, Unicode 17.0 tables (`in_property`), and pattern sampling.

## Core (`lib/core/*`) & Read Pipelines (`lib/ops/build`)

- **[Tape, Hook Protocol, and Read Pipelines (`tape-and-build.md`)](tape-and-build.md)** — `lib/core/tape` (16-byte `Token`/`Node` tape, `Document`, `Format`/`Reads`, `Tabular_Ext`, `Demand` tries, lazy `Doc_Index`/`Line_Index`), `lib/core/hook` (compile-time `Protocol`, `Memory_Budget`, `Open_Keys`, piece carryover), and `lib/ops/build` (`Builder`, `Finder`, `Scanner`, `query`, streaming pieces, record framing, and parallel segmented builds).

## Operations (`lib/ops/*`)

Format-neutral algorithms operating strictly over `tape.Document` and `hook` walks.

- **[Output and Byte-Preserving Edits (`output.md`)](output.md)** — `lib/ops/write` (`Out`, scalar extraction, iterative `Tree`, `.Group` array grouping, `Sequence`/`Token_Tape`) and `lib/ops/edit` (sparse handle-addressed `Overlay`, byte/move splice engine, incremental `splice_document`, `materialize_subtree`, shared binary/markup composers).
- **[Typed Plans, Unmarshaling, and Marshaling (`typed.md`)](typed.md)** — `lib/ops/typed`: Odin `typeid` plan compiler, zero-DOM single-pass unmarshaling (`Text_Reader`, `Refusing_Reader`, `Cells_Reader`), parallel unmarshaling, and token/direct marshaling.
- **[Structural Diff, Patch, and CSS Selectors (`diff-and-css.md`)](diff-and-css.md)** — `lib/ops/diff` (iterative Myers/Position/Set/Key-Rule diff, fact diffing, RFC 6901/6902 patches) and `lib/ops/css` (Selectors Level 4 compiler and iterative markup matcher).

## Query & Schema (`lib/query`, `jq`, `jsonpath`, `lib/schema/*`)

- **[Query Values (`query.md`)](query.md)** — `lib/query`: 16-byte ref-counted `Value`s on a budgeted `Heap`, zero-copy document views, facts, overlays, paths, patches, joins, time, math, and digests.
- **[jq Language Engine (`jq.md`)](jq.md)** — `jq`: LALR frontend, module/prelude compiler, explicit-stack continuation VM, `.Native` fast paths, joins, and static backward demand/hint planning.
- **[JSONPath (`jsonpath.md`)](jsonpath.md)** — `jsonpath`: RFC 9535 parser, type checker, static demand/hint planner (`omit_absent` projections), direct fast paths, and explicit-stack VM.
- **[Schema Internals (`schema.md`)](schema.md)** — `lib/schema/rules` (IR, `Value`, arbitrary-precision `Decimal`, `Leaf`, 19 string formats/IDNA/URIs), `lib/schema/check` (streaming factored validation + XML attributes/scalars/namespaces), `lib/schema/ddl` (SQL `CREATE TABLE`), `lib/schema/xsd` (W3C XSD 1.0/1.1 & DTD), `lib/schema/schema` (Drafts 4–2020-12, inference, sampling, inclusion comparison), and `lib/schema/model` (Odin struct schemas, streaming load, direct dump, migrations, codegen).

## Formats

Each format imports only layers below `lib/query`, keeps no global state, builds freestanding on `wasm32`, and dead-strips cleanly when used directly.

- **[JSON, JSONC, and JSON5 (`json.md`)](json.md)** — tail-call state machine, member-gap predictor, SIMD string/number blocks, parallel seam builds, NDJSON/RFC 7464 records, direct marshal/model dump, and byte-preserving edits.
- **[YAML 1.2 & 1.1 (`yaml.md`)](yaml.md)** — Core/JSON/Failsafe/YAML 1.1 dialects, `.Yaml_Merge` (`<<`), 64-byte SIMD line/block masks, bounded alias expansion, parallel `---` record chunks, direct marshal/dump, and layout-preserving edits.
- **[TOML 1.0 and 1.1 (`toml.md`)](toml.md)** — `Table_Tree` parser, SIMD/SWAR strings, single-pass numbers/dates, direct `typed.marshal_direct`, and section-preserving edits.
- **[Delimited Text (`dsv.md`)](dsv.md)** — CSV, TSV, and plain delimited SIMD 64-byte scanning, `Tabular_Ext` O(1) lookup, two-phase quote-parity parallel builds/records, direct marshal, and O(edits) cell splicing.
- **[XML 1.0 (`xml.md`)](xml.md)** — XML 1.0 + Namespaces, internal DTD subsets/entities, sparse namespace scopes, speculative parallel builds, direct marshal, and markup splicing.
- **[HTML5 (`html.md`)](html.md)** — WHATWG HTML5 tokenizer and iterative tree builder, foreign SVG/MathML content, case-folded CSS wrapper, `group_pool`-backed typed unmarshaling, and verified markup splicing.
- **[CBOR (`cbor.md`)](cbor.md)** — RFC 8949 (`.Cbor`, `.Preferred`, `.Deterministic`, `.Length_First`), tags/bignums/decimals, parallel container builds, speculative parallel RFC 8742 record streams, and binary splicing.
- **[MessagePack (`msgpack.md`)](msgpack.md)** — `.Msgpack` and canonical `.Compact`, Timestamp `ext -1`, parallel container builds and record streams, direct marshal/model dump, and binary splicing.

## Engine, Facade, C ABI & CLI

- **[Execution Engine (`engine.md`)](engine.md)** — `engine`: dynamic format registry (TOML 1.1 default), content/path detection, query contract router (`.Whole`, `.Scan`, `.Records_*`, `.Projection_Direct`, `.Conditional_Whole`, `.Spine_Parallel`, `.Files_Parallel`), wave-bounded JSON/DSV parallel executors, and multi-source joins.
- **[C ABI (`capi.md`)](capi.md)** — `capi` (`capi/stury.h`): zero-global C99/C11/C++11 shared library interface, opaque arena/document/overlay/schema/query handles, ABI `#assert` layout proofs, and chunked FFI walks.
- **[Command-Line Interface (`cli.md`)](cli.md)** — `cli`: standalone `stury` binary over `engine`, `mmap` I/O, bounded `Byte_Stream` & incremental `Json_Streamer`, rendering (`render/` aligned/Markdown tables), reusable thread pool (`host/`), and subcommands (`check`, `fmt`, `edit`, `diff`, `schema`).
- **Odin Facade (`stury/`), Table Renderer (`render/`), and Thread Pool (`host/`):** `stury` re-exports unified multi-format entry points over `engine`, `jq`, and `jsonpath` (while direct format packages preserve per-spec dead-stripping); `render` formats aligned plain-text and GFM tables over `tape.Document`; `host` provides the persistent worker pool implementing `tape.Runner`.
