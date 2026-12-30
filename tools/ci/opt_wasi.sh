#!/usr/bin/env bash
# Build and wasm-opt optimize the wasm32-wasip1 + SIMD128 stury CLI binary.
# Usage: bash tools/ci/opt_wasi.sh <output_wasm_path>
set -euo pipefail

out="${1:?usage: opt_wasi.sh <output_wasm_path>}"
mkdir -p "$(dirname "$out")"

CARGO_TARGET_WASM32_WASIP1_RUSTFLAGS="-C target-feature=+simd128" \
  cargo build --locked --target wasm32-wasip1 --bin stury --profile release-wasm

raw="target/wasm32-wasip1/release-wasm/stury.wasm"
wasm-opt -Oz \
  --skip-pass=memory-packing \
  --enable-simd \
  --enable-bulk-memory \
  --enable-nontrapping-float-to-int \
  --enable-sign-ext \
  --enable-mutable-globals \
  "$raw" \
  -o "$out"
ls -lh "$raw" "$out"
