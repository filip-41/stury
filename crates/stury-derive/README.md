# `stury-derive`

Zero-dependency procedural derive macros for [`stury`](https://crates.io/crates/stury) (no `syn`/`quote` build dependency):

- `#[derive(SturyDecode, SturyEncode)]`: single-pass streaming JSON codecs over `JsonCursor` / `JsonEncoder`.
- `#[derive(SturyModel)]`: cross-format `TapeDecode` / `TapeEncode` codecs over `TreeTape` (JSON, YAML, TOML, XML, HCL, INI, Dotenv, `.properties`, Lua, CBOR, MessagePack, and more).

Enable through the `stury` crate:

```toml
[dependencies]
stury = { version = "0.7", features = ["derive"] }
```

See [docs/guide.md](https://github.com/filip-41/stury/blob/main/docs/guide.md#typed-struct-codecs-derive-vs-serde) for usage examples.
