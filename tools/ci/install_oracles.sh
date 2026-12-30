#!/usr/bin/env bash
# Install pinned Linux oracle binaries (DuckDB 2.0.1, jq 1.8.2, yq 4.55.1) into $HOME/.local/bin.
# Usage: bash tools/ci/install_oracles.sh [--duckdb] [--jq] [--yq]
set -euo pipefail

want_duckdb=0
want_jq=0
want_yq=0
if [ "$#" -eq 0 ]; then
  want_duckdb=1
  want_jq=1
fi
for arg in "$@"; do
  case "$arg" in
    --duckdb) want_duckdb=1 ;;
    --jq) want_jq=1 ;;
    --yq) want_yq=1 ;;
    *) echo "unknown option: $arg" >&2; exit 2 ;;
  esac
done

case "$(uname -m)" in
  x86_64)
    linux_arch="amd64"
    duckdb_sha="b676268be4d39e4e41a904442c9796c9914e645cc085c7505f048f2c992b5eca"
    jq_sha="b1c22172dd303f3be49e935aa56aa48a8b7a46e0bc838b4997d3bb451495870f"
    yq_sha="6e92be74575f4a03255b0aff9f7fcba37071a26c955387d4f62ca21ed4e190e9"
    ;;
  aarch64)
    linux_arch="arm64"
    duckdb_sha="84e37891fcc45c887e30220f51a4914995cd8174139e87f8efd311ac83c956a7"
    jq_sha=""
    yq_sha="69d0349df0e6b6bcedc7261d4672c09169505fbbbce277e4a20dcec8ee7580e9"
    ;;
  *)
    echo "unsupported arch $(uname -m); skipping oracle install" >&2
    exit 0
    ;;
esac

mkdir -p "$HOME/.local/bin"
tmp_dir=$(mktemp -d)
trap 'rm -rf "$tmp_dir"' EXIT

if [ "$want_duckdb" = 1 ]; then
  curl -fsSL "https://github.com/duckdb/duckdb/releases/download/v2.0.1/duckdb-cli-linux-${linux_arch}.tar.gz" -o "$tmp_dir/duckdb.tar.gz"
  echo "${duckdb_sha}  $tmp_dir/duckdb.tar.gz" | sha256sum -c -
  tar -xzf "$tmp_dir/duckdb.tar.gz" -C "$HOME/.local/bin" duckdb
  chmod +x "$HOME/.local/bin/duckdb"
  "$HOME/.local/bin/duckdb" --version
fi

if [ "$want_jq" = 1 ]; then
  [ -n "$jq_sha" ] || { echo "jq pinned sha not configured for ${linux_arch}" >&2; exit 1; }
  curl -fsSL "https://github.com/jqlang/jq/releases/download/jq-1.8.2/jq-linux-${linux_arch}" -o "$HOME/.local/bin/jq"
  echo "${jq_sha}  $HOME/.local/bin/jq" | sha256sum -c -
  chmod +x "$HOME/.local/bin/jq"
  "$HOME/.local/bin/jq" --version
fi

if [ "$want_yq" = 1 ]; then
  curl -fsSL "https://github.com/mikefarah/yq/releases/download/v4.55.1/yq_linux_${linux_arch}" -o "$tmp_dir/yq"
  echo "${yq_sha}  $tmp_dir/yq" | sha256sum -c -
  chmod +x "$tmp_dir/yq"
  mv "$tmp_dir/yq" "$HOME/.local/bin/yq"
fi

if [ -n "${GITHUB_PATH:-}" ]; then
  echo "$HOME/.local/bin" >> "$GITHUB_PATH"
fi
