.DEFAULT_GOAL := check
.PHONY: check gate fmt test test-packages test-capi lint wasm msrv miri asan fuzz-smoke release-check check-docs clean

HOST_TARGET := $(shell rustc -vV | sed -n 's/^host: //p')
HOST_TARGET_ENV := $(shell echo $(HOST_TARGET) | tr 'a-z-' 'A-Z_')
TARGET_DIR := $(abspath $(or $(CARGO_TARGET_DIR),target))
SHLIB_SONAME_FILE := $(if $(filter Darwin,$(shell uname -s)),libstury_c.1.dylib,libstury_c.so.1)
NO_STD_ALL := cst,fmt-json,fmt-csv,fmt-parquet,fmt-orc,fmt-arrow,fmt-avro,fmt-sty,dbsty,fmt-sheet,fmt-yaml,fmt-xml,fmt-html,fmt-markdown,fmt-config,fmt-binary,fmt-logfmt,fmt-protobuf,fmt-sqlite,query-nav,query-peg,query-core,schema,io-gzip,io-zstd
NO_STD_TEST := $(NO_STD_ALL)
ASAN_TESTS := --lib --test it --test dbsty_dst

check: fmt
	@if command -v cargo-nextest >/dev/null 2>&1; then cargo nextest run --workspace; else cargo test --workspace; fi
	cargo clippy --workspace --all-targets -- -D warnings

gate: fmt test lint wasm msrv release-check

release-check:
	python3 tools/release_check.py

test-packages:
	python3 -m unittest discover -s tools -p 'test_*.py'
	python3 tools/generators/html_entities.py --check

test-capi:
	bash tools/ci/smoke_capi.sh --target-dir "$(TARGET_DIR)"
	python3 tools/check_capi_abi.py --lib $(TARGET_DIR)/release/$(SHLIB_SONAME_FILE)

check-docs:
	cargo build --bin stury
	python3 tools/check_cli_docs.py --bin $(TARGET_DIR)/debug/stury

msrv:
	@if rustup toolchain list | grep -q '^1\.89\.0'; then \
		CARGO_TARGET_DIR=target/msrv cargo +1.89.0 check --workspace --all-targets && \
		CARGO_TARGET_DIR=target/msrv cargo +1.89.0 check --workspace --all-features --all-targets && \
		CARGO_TARGET_DIR=target/msrv cargo +1.89.0 check --workspace --features derive,serde && \
		CARGO_TARGET_DIR=target/msrv cargo +1.89.0 check --all-targets --no-default-features --features std && \
		for f in "" schema $(NO_STD_ALL); do \
			CARGO_TARGET_DIR=target/msrv cargo +1.89.0 check --lib --no-default-features $${f:+--features $$f} || exit 1; \
		done; \
	fi

fmt:
	cargo fmt --all -- --check
	@for m in fuzz bench bindings/python bindings/wasm; do cargo fmt --manifest-path $$m/Cargo.toml -- --check || exit 1; done

test:
	cargo test --workspace
	cargo test --features derive,serde --test it -- derive_conformance
	cargo test --lib --no-default-features --features serde,fmt-json
	cargo test --lib --no-default-features --features $(NO_STD_TEST)
	cargo test --lib --no-default-features

lint:
	cargo clippy --workspace --all-targets -- -D warnings
	cargo clippy --workspace --all-features --all-targets -- -D warnings
	cargo clippy --all-targets --no-default-features --features std -- -D warnings
	@for f in "" fmt-json fmt-config,fmt-html,cst fmt-binary,fmt-arrow,fmt-sheet fmt-sty dbsty cst,fmt-json,fmt-yaml,fmt-xml,query-nav query-core schema-validate schema derive serde,fmt-json; do \
		cargo clippy --lib --no-default-features $${f:+--features $$f} -- -D warnings || exit 1; \
	done
	@if cargo tree -e normal | grep -iq serde; then echo "error: serde must stay opt-in (not in default features)" >&2; exit 1; fi
	RUSTDOCFLAGS="-D warnings" cargo doc --no-deps --workspace --all-features
	cargo clippy --manifest-path fuzz/Cargo.toml -- -D warnings
	cargo clippy --manifest-path bindings/python/Cargo.toml -- -D warnings

wasm:
	@for f in "" fmt-json fmt-sheet fmt-binary,fmt-arrow,fmt-sheet fmt-sty dbsty schema-validate schema derive,serde $(NO_STD_ALL); do \
		cargo check --lib --no-default-features $${f:+--features $$f} --target wasm32-unknown-unknown || exit 1; \
	done
	CARGO_TARGET_WASM32_UNKNOWN_UNKNOWN_RUSTFLAGS="-C target-feature=+simd128" cargo check --lib --no-default-features --features $(NO_STD_ALL) --target wasm32-unknown-unknown
	cargo check --target wasm32-wasip1
	cargo check --target wasm32-wasip1 --no-default-features --features $(NO_STD_ALL)
	cargo clippy --lib --target wasm32-unknown-unknown -- -D warnings
	cargo clippy --manifest-path bindings/wasm/Cargo.toml --target wasm32-unknown-unknown --all-features -- -D warnings
	@if command -v wasmtime >/dev/null 2>&1; then \
		CARGO_TARGET_WASM32_WASIP1_RUNNER=wasmtime cargo test --lib --target wasm32-wasip1 && \
		CARGO_TARGET_WASM32_WASIP1_RUSTFLAGS="-C target-feature=+simd128" CARGO_TARGET_WASM32_WASIP1_RUNNER=wasmtime cargo test --lib --target wasm32-wasip1; \
	fi

miri:
	@for flags in "" "-Zmiri-strict-provenance -Zmiri-tree-borrows"; do \
		MIRIFLAGS="$$flags" cargo +nightly miri test --lib --no-default-features --features std,$(NO_STD_ALL),serde && \
		MIRIFLAGS="$$flags" cargo +nightly miri test --lib --no-default-features --features cst,fmt-json,fmt-yaml,fmt-xml || exit 1; \
	done

asan:
	env CARGO_TARGET_$(HOST_TARGET_ENV)_RUSTFLAGS="-Zsanitizer=address" cargo +nightly test $(ASAN_TESTS) -Zbuild-std --target $(HOST_TARGET)

fuzz-smoke:
	@TAB="$$(printf '\t')"; while IFS="$$TAB" read -r shard target dict _ci_len maxlen; do \
		case "$$shard" in ''|'#'*) continue ;; esac; \
		dflag=""; if [ "$$dict" != "-" ] && [ -f "fuzz/dicts/$$dict.dict" ]; then dflag="-dict=fuzz/dicts/$$dict.dict"; fi; \
		cargo +nightly fuzz run $$target -- $$dflag -max_total_time=15 -max_len=$$maxlen || exit 1; \
	done < tools/fuzz_targets.tsv

clean:
	cargo clean
