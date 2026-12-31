#!/usr/bin/env bash
# Write portable SHA-256 sidecars (<file>.sha256) or a combined checksum file (--out <file>).
# Usage:
#   bash tools/ci/write_sha256.sh <file>...
#   bash tools/ci/write_sha256.sh --out <sums_file> <file>...
set -euo pipefail

hash_cmd=(shasum -a 256)
command -v sha256sum >/dev/null 2>&1 && hash_cmd=(sha256sum)

out=""
if [ "${1:-}" = "--out" ]; then
  out="${2:?missing output path}"
  shift 2
  rm -f "$out"
fi

for f in "$@"; do
  [ -f "$f" ] || continue
  line=$(cd "$(dirname "$f")" && "${hash_cmd[@]}" "$(basename "$f")")
  if [ -n "$out" ]; then printf '%s\n' "$line" >> "$out"; else printf '%s\n' "$line" > "${f}.sha256"; fi
done
