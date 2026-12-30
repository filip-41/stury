#!/usr/bin/env bash
# Build and smoke-test the C99/C++11 stury-c ABI (static + optional shared).
# Usage: bash tools/ci/smoke_capi.sh [--static-only] [--target-dir DIR]
set -euo pipefail

static_only=0
target_dir="${CARGO_TARGET_DIR:-target}"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --static-only) static_only=1; shift ;;
    --target-dir) target_dir="$2"; shift 2 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

rel_dir="$(cd "$target_dir" 2>/dev/null && pwd || printf '%s' "$target_dir")/release"
mkdir -p "$rel_dir"
rel_dir="$(cd "$rel_dir" && pwd)"

if [ "$static_only" = 1 ]; then
  cargo test -p stury-c --release
  cargo build -p stury-c --release --lib
else
  printf '#include "stury.h"\n' | c++ -std=c++11 -Wall -Wextra -Werror -fsyntax-only -Ibindings/c/include -x c++ -
  cargo test -p stury-c
  cargo build -p stury-c --release
fi

tmp_dir=$(mktemp -d)
trap 'rm -rf "$tmp_dir"' EXIT

cc -std=c99 -Wall -Wextra -Werror -pedantic \
  -Ibindings/c/include bindings/c/tests/smoke.c \
  "${rel_dir}/libstury_c.a" -lpthread -ldl -lm \
  -o "${rel_dir}/stury_c_smoke_static"
"${rel_dir}/stury_c_smoke_static" "${tmp_dir}/db_static"

if [ "$static_only" = 0 ]; then
  if [ "$(uname -s)" = "Darwin" ]; then
    cp "${rel_dir}/libstury_c.dylib" "${rel_dir}/libstury_c.1.dylib"
  else
    cp "${rel_dir}/libstury_c.so" "${rel_dir}/libstury_c.so.1"
    ln -sf libstury_c.so.1 "${rel_dir}/libstury_c.so"
  fi
  cc -std=c99 -Wall -Wextra -Werror -pedantic \
    -Ibindings/c/include bindings/c/tests/smoke.c \
    -L"${rel_dir}" -lstury_c "-Wl,-rpath,${rel_dir}" \
    -o "${rel_dir}/stury_c_smoke_shared"
  "${rel_dir}/stury_c_smoke_shared" "${tmp_dir}/db_shared"
fi
