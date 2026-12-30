#!/usr/bin/env bash
set -euo pipefail
if [ ! -x build/tools/binaryen/bin/wasm-opt ]; then
  mkdir -p build/tools/binaryen
  curl -fsSL "https://github.com/WebAssembly/binaryen/releases/download/version_123/binaryen-version_123-x86_64-linux.tar.gz" -o build/tools/binaryen.tar.gz
  echo "e959f2170af4c20c552e9de3a0253704d6a9d2766e8fdb88e4d6ac4bae9388fe  build/tools/binaryen.tar.gz" | sha256sum -c -
  tar -xzf build/tools/binaryen.tar.gz --strip-components=1 -C build/tools/binaryen
  rm -f build/tools/binaryen.tar.gz
fi
echo "$PWD/build/tools/binaryen/bin" >> "$GITHUB_PATH"
