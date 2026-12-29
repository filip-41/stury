# `stury-c`

Versioned C99/C11/C++11 ABI (`STURY_ABI_VERSION == 1`) and zero-copy Apache Arrow C Data/Stream bindings for [`stury`](https://github.com/filip-41/stury).

- Header: [`include/stury.h`](include/stury.h)
- Windows export list: [`stury.def`](stury.def)
- Smoke test: [`tests/smoke.c`](tests/smoke.c)
- Full API reference: [`docs/capi.md`](../../docs/capi.md)

## Build & test

```sh
cargo build -p stury-c --release
make test-capi
```

Outputs `libstury_c.a` and `libstury_c.so` (Linux) / `libstury_c.dylib` (macOS) / `stury_c.dll` (Windows) in `target/release/`.
