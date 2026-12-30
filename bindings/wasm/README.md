# `@stury/wasm`

Zero-WASI WebAssembly bindings for `stury` (`no_std + alloc`, `wasm32-unknown-unknown`, no `SharedArrayBuffer` / COOP / COEP).

## Install

```sh
npm install @stury/wasm
```

## Entrypoints

- `@stury/wasm`: core text/config/markup/binary formats (`json`, `csv`, `yaml`, `xml`, `html`, `markdown`, `logfmt`, `toml`, `hcl`, `ini`, `dotenv`, `properties`, `lua`, `cbor`, `msgpack`, `protobuf`, `textproto`), `query-core` (`jq`, `sq`, `sql`), lossless CST `diff`/`merge`, `outline`, and `schema`.
- `@stury/wasm/all`: adds columnar, database, and spreadsheet formats (`parquet`, `orc`, `avro`, `arrow`, `sqlite`, `sty`, `xlsx`, `ods`).

## Usage

```js
import { init, query, convert, outline, schema } from "@stury/wasm";

await init();
const out = query(".items | map(. * 2)", '{"items":[1,2,3]}');
const yaml = convert('{"host":"localhost","port":8080}', "yaml");
const summary = outline('{"users":[{"id":1,"name":"ada"}]}', { budgetBytes: 512 });
const inferred = schema.infer('{"id":1,"name":"ada"}');
```

## Build & Optimize

```sh
CARGO_TARGET_WASM32_UNKNOWN_UNKNOWN_RUSTFLAGS="-C target-feature=+simd128" npm run build:core
CARGO_TARGET_WASM32_UNKNOWN_UNKNOWN_RUSTFLAGS="-C target-feature=+simd128" npm run build:all
wasm-opt -Oz --skip-pass=memory-packing pkg/stury_wasm_bg.wasm -o pkg/stury_wasm_bg.wasm
```

Always pass `--skip-pass=memory-packing` to `wasm-opt`.

## Error Handling & Poisoned-Instance Recovery

All errors throw `SturyError` with `code` in:
`"usage" | "parse" | "compile" | "schema" | "limit" | "conflict" | "runtime" | "unsupported"`.

The compiled `WebAssembly.Module` is retained after `init()`. If a `WebAssembly.RuntimeError` trap occurs, the instance is marked poisoned and `instanceEpoch` is incremented so stale `CompiledQuery` / `CompiledSchema` handles deterministically throw instead of accessing another instance's linear memory. Call `await init()` to instantiate cleanly.
