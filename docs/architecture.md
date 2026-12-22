# Architecture

`stury` is layered from freestanding low level primitives up through a format agnostic tape core, independent format codecs, query and schema engines, and user facing shells. Packages below `engine` never import each other across formats and hold no mutable global state; allocators, budgets, and thread pools are passed explicitly.

```text
   CLI (`src/cli`)  ·  C ABI (`src/capi`)  ·  Odin Facade (`src/stury`)
                                 │
                   Execution Engine (`src/engine`)
            ┌────────────────────┼────────────────────┐
   Query Languages          Formats (14)         Render (`src/render`)
   (`src/lang/*`)        (`src/formats/*`)       Host Pool (`src/host`)
            │                    │
            └──────────┬─────────┴──────────┘
         Query & Schema (`src/lib/query`, `src/lib/schema/*`)
                                 │
         Operations (`src/lib/ops/*`) · Codecs (`src/lib/codec/*`)
                                 │
      Core (`src/lib/core/tape`, `src/lib/core/hook`, `src/lib/core/docbuf`, `src/formats/bstury`)
                                 │
  Base (`src/lib/base/kernel`, `spell`, `sort`, `regex`, `zstd`, `encoding`)
```

## Layers

- **Base (`src/lib/base/*`):** Freestanding primitives with no OS dependencies: SIMD scanning and UTF-8 validation (`kernel`), number parsing and formatting (`spell`), compact type-erased sorting (`sort`), Oniguruma / ECMA-262 / I-Regexp regex execution (`regex`), Zstandard compression (`zstd`; bzip2 delegates to `core:compress/bzip2` in `src/engine/decompress.odin`), and character transcoding (`encoding`).
- **Core (`src/lib/core/*`):** The narrow waist of the library. `tape` defines the 16-byte `Token` tape, `Document`, lazy line and object indexes, and demand tries for selective scanning. `hook` defines the streaming walk protocol (including optional `dropped`/`alike` fields on `.Columns` hooks) and memory budgets. `docbuf` holds shared document buffers. `bstury` implements the native `.bstury` canonical binary container for document persistence and interchange across every format. (`spell.Number` `.Wide` values store the known sign in bit 63, or `0` when unknown.)
- **Operations (`src/lib/ops/*`) and Codecs (`src/lib/codec/*`):** Format neutral algorithms built over the tape and walk protocol: document building and selective scanning (`build`), serialization (`write`), lossless byte span splicing (`edit`), single pass typed unmarshaling and marshaling (`typed`), structural diffing (`diff`), and CSS selectors (`css`). Shared binary, config, and markup helpers live under `src/lib/codec/`.
- **Query and Schema (`src/lib/query`, `src/lang/*`, `src/lib/schema/*`):** Shared ref counted query values (`lib/query`), query language frontends (`jq`, `jsonpath`, `sql`, `sq`, `xpath`, plus CSS selectors in `lib/ops/css`), and schema validation/inference/compatibility checking across JSON Schema, SQL DDL, and XSD/DTD.
- **Formats (`src/formats/*`):** Sixteen independent packages (`json`, `yaml`, `toml`, `hcl`, `ini`, `dotenv`, `properties`, `lua`, `xml`, `html`, `dsv`, `cbor`, `msgpack`, `arrow`, `parquet`, `sheet`) implementing the core walk, build, write, and edit hooks. Importing a single format lets the linker dead strip the rest.
- **Engine and Shells (`src/engine`, `src/host`, `src/render`, `src/stury`, `src/capi`, `src/cli`):** Dynamic format routing, multi core execution (`host`), table and Markdown output (`render`), the Odin facade (`stury`), the C ABI (`capi`), and the CLI binary (`cli`).

## See also

- [Library guide](guide.md)
- [Native formats & languages](native.md)
- [C API](capi.md)
- [CLI reference](cli.md)
- [JSON Schema conformance](schema-conformance.md)
