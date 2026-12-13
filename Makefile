ODIN ?=
ifneq ($(ODIN),)
export ODIN
endif

UV ?= uv
RUNNER := $(UV) run --frozen --project test stury-test
BENCH := $(UV) run --frozen --project bench stury-bench
TOOLS := $(UV) run --frozen --project tools stury-tools
GEN_CHECK := $(TOOLS) gen --check

P ?=
T ?=
J ?=
FORCE ?=
LIST ?=
TEST_ARGS ?=
RUNNER_FLAGS := $(if $(J),-j $(J),) $(if $(FORCE),--force,) $(if $(LIST),--list,) $(TEST_ARGS)

.DEFAULT_GOAL := check
.PHONY: help check lint gen test-runner test-packages test test-one test-wasm test-asan test-tsan test-deep gate bench-ab bench-fixtures bench-peer fuzz-smoke build-cli build-cli-minimal build-cli-wasi build-capi-static build-hub hub test-hub playground playground-page test-capi test-gates release-check clean clean-stamps clean-all

help:
	@echo "make check [P=pkg]                fast edit loop (layers, due host tests, due cross-checks)"
	@echo "make lint [P=pkg]                 layers, multi-target vet, x86 tiers, Wasm, bench probes, tables"
	@echo "make gen                          regenerate binary lookup tables via tools/generators"
	@echo "make test [P=pkg] [T=name]        host tests, x86-64 tiers (or Rosetta), Wasm runtime"
	@echo "make test-one P=<pkg> [T=name]    run a single package or test (host only, no layers/deep)"
	@echo "make test-wasm [P=probe]          compile and execute Wasm probes under Node.js"
	@echo "make test-asan / test-tsan        sanitizer runs (supports P=<pkg> T=<name>)"
	@echo "make test-deep [P=pkg]            randomized sweeps (ROUNDS=16)"
	@echo "make gate [GATE=quick|merge|full] full merge gate (default: merge)"
	@echo "make bench-ab [PROBE=<p>...]      A/B probes (default: those the change reaches) across A (default HEAD)"
	@echo "                                  and B (default worktree), or every commit of RANGE=BASE..HEAD; TARGET=host,x86"
	@echo "make bench-fixtures [FX_ARGS=...] fetch and generate pinned bench/fixtures/ corpus (with --check-ir)"
	@echo "make bench-peer [PEER_ARGS=...]   cross-tool CLI parity and benchmark suite (bench/peer/run.py)"
	@echo "make fuzz-smoke [FUZZ_SECONDS=5]  build and run libFuzzer + ASan targets (parse, edit, query_schema)"
	@echo "make build-cli                    build optimized CLI binary at build/stury (OPT=$(OPT))"
	@echo "make build-cli-minimal            build fast-compile CLI binary at build/stury-minimal (-o:minimal)"
	@echo "make build-cli-wasi               build the CLI as a WASI Wasm module at build/stury.wasm"
	@echo "make build-capi-static            build static C ABI archive at build/capi/libstury.a"
	@echo "make build-hub                    build stury-hub (in-development workspace UI & MCP server) at build/stury-hub"
	@echo "make hub [HUB_DIR=dir]            build and launch stury-hub on HUB_DIR (default: docs/demo/files)"
	@echo "make test-hub                     run stury-hub Rust unit and integration tests"
	@echo "make playground                   build the browser playground site at build/playground (runs build-cli-wasi)"
	@echo "make playground-page              reassemble build/playground around an existing build/stury.wasm"
	@echo "make test-capi                    build libstury and run C/C++/Python/ASan C-API smoke tests"
	@echo "make test-gates                   run bounded-RSS, 100k-deep, and oracle invariant gate tests"
	@echo "make test-packages                run unit tests for release wheel and Homebrew formula packaging"
	@echo "make release-check                verify STURY_VERSION ($(STURY_VERSION)) matches code, headers, docs, and CHANGELOG"
	@echo "make clean                        remove build/cache/ (keeps build/bench/ and stamps)"
	@echo "make clean-stamps                 remove build/cache/ and clear pass stamps"
	@echo "make clean-all                    remove all of build/ (including build/bench/) and stamps"
	@echo ""
	@echo "Common knobs: ODIN=<path> J=<slots> FORCE=1 LIST=1 STURY_VERSION=<ver> OPT=<flag> TARGET_FLAGS=<flags>"

check:
	@$(RUNNER) check $(RUNNER_FLAGS) $(P)

lint:
	@$(RUNNER) lint $(RUNNER_FLAGS) $(P)
	$(if $(LIST),,@$(GEN_CHECK))

test-runner:
	@PYTHONPATH=test python3 -m unittest discover -s test/tests

gen:
	@$(TOOLS) gen

test:
	@$(RUNNER) test $(RUNNER_FLAGS) $(P) $(if $(T),-t $(T),)

test-one:
	$(if $(P),,$(error usage: make test-one P=<pkg> [T=<name>]))
	@$(RUNNER) test $(RUNNER_FLAGS) $(P) --target host --no-layers --no-deep $(if $(T),-t $(T),)

test-wasm:
	@$(RUNNER) test $(RUNNER_FLAGS) $(P) --target wasm

test-asan:
	@$(RUNNER) test $(RUNNER_FLAGS) $(P) --asan $(if $(T),-t $(T),)

test-tsan:
	@$(RUNNER) test $(RUNNER_FLAGS) $(P) --tsan $(if $(T),-t $(T),)

ROUNDS ?= 16
test-deep:
	@$(RUNNER) test $(RUNNER_FLAGS) $(P) --target host --no-layers --rounds $(ROUNDS)

GATE ?= merge
gate:
	@$(RUNNER) gate $(RUNNER_FLAGS) $(GATE)
	$(if $(LIST),,@$(GEN_CHECK))

A ?= HEAD
B ?= worktree
PROBE ?=
TARGET ?= host
bench-ab:
	@$(BENCH) ab $(if $(PROBE),$(PROBE),--affected) $(if $(RANGE),--range $(RANGE),--a $(A) --b $(B)) --target $(TARGET) $(BENCH_ARGS)

FX_ARGS ?= --check-ir
bench-fixtures:
	@$(BENCH) fixtures $(FX_ARGS)

PEER_ARGS ?=
bench-peer:
	@python3 bench/peer/run.py $(PEER_ARGS)

FUZZ_SECONDS ?= 5
fuzz-smoke:
	@python3 tools/run_fuzz.py --seconds $(FUZZ_SECONDS)

STURY_VERSION ?= 0.4.4
ifeq ($(origin STURY_GIT_HASH), undefined)
STURY_GIT_HASH := $(shell git rev-parse --short HEAD 2>/dev/null)
endif
GIT_HASH_DEFINE := $(if $(strip $(STURY_GIT_HASH)),-define:STURY_GIT_HASH='"$(strip $(STURY_GIT_HASH))"',)
OPT ?= -o:speed
TARGET_FLAGS ?=

ODIN_BIN := $(if $(ODIN),$(ODIN),odin)
UNAME_S := $(shell uname -s)

ifeq ($(UNAME_S),Darwin)
CLI_LINKER_FLAGS := -extra-linker-flags:"-Wl,-dead_strip_dylibs -Wl,-dead_strip -Wl,-no_exported_symbols"
else ifeq ($(UNAME_S),Linux)
CLI_LINKER_FLAGS := -extra-linker-flags:"-Wl,--as-needed -Wl,--gc-sections"
else
CLI_LINKER_FLAGS :=
endif

build-cli:
	@mkdir -p build
	@$(ODIN_BIN) build src/cli -collection:stury=src -out:build/stury $(OPT) $(TARGET_FLAGS) -define:STURY_VERSION=$(STURY_VERSION) $(GIT_HASH_DEFINE) -strict-style -warnings-as-errors $(CLI_LINKER_FLAGS)
ifeq ($(UNAME_S),Darwin)
	@strip -x build/stury
endif

build-cli-minimal:
	@mkdir -p build
	@$(ODIN_BIN) build src/cli -collection:stury=src -out:build/stury-minimal -o:minimal $(TARGET_FLAGS) -define:STURY_VERSION=$(STURY_VERSION) $(GIT_HASH_DEFINE) -strict-style -warnings-as-errors $(CLI_LINKER_FLAGS)

WASM_LD_DIR := $(firstword $(foreach d,/opt/homebrew/opt/lld@22/bin /opt/homebrew/opt/llvm@22/bin /usr/local/opt/lld@22/bin /usr/local/opt/llvm@22/bin /usr/lib/llvm-22/bin,$(if $(wildcard $(d)/wasm-ld),$(d),)))
WASM_ENV := $(if $(WASM_LD_DIR),PATH="$(WASM_LD_DIR):$$PATH",)

build-cli-wasi:
	@mkdir -p build
	@$(WASM_ENV) $(ODIN_BIN) build src/cli -collection:stury=src -out:build/stury.wasm -o:size -target:wasi_wasm32 -target-features:tail-call,simd128 -define:STURY_VERSION=$(STURY_VERSION) $(GIT_HASH_DEFINE) -strict-style -warnings-as-errors -extra-linker-flags:"--strip-all"

playground: build-cli-wasi
	@$(MAKE) playground-page

# Places index.html beside a content-hashed directory holding the scripts, CSS, Wasm module, and demo files
# so cached pages never mix assets across deploys.
playground-page:
	@test -f build/stury.wasm || { echo "build/stury.wasm is missing: run make build-cli-wasi"; exit 1; }
	@rm -rf build/playground
	@mkdir -p build/playground/site/files
	@cp build/stury.wasm playground/*.css playground/*.js playground/*.png build/playground/site/
	@cp -R docs/demo/files/. build/playground/site/files/
	@find build/playground/site -name '.DS_Store' -delete
	@sum=$$(python3 -c 'import hashlib, pathlib; root = pathlib.Path("build/playground/site"); h = hashlib.sha256(); [h.update(p.relative_to(root).as_posix().encode() + b"\0" + p.read_bytes() + b"\0") for p in sorted(root.rglob("*")) if p.is_file()]; print(h.hexdigest()[:12])') \
		&& mv build/playground/site build/playground/$$sum \
		&& sed \
			-e "s|href=\"playground.css\"|href=\"$$sum/playground.css\"|" \
			-e "s|src=\"playground.js\"|src=\"$$sum/playground.js\"|" \
			-e "s|href=\"icon.png\"|href=\"$$sum/icon.png\"|" \
			-e "s|href=\"icon-light.png\"|href=\"$$sum/icon-light.png\"|" \
			-e "s|srcset=\"header.png\"|srcset=\"$$sum/header.png\"|" \
			-e "s|src=\"header-light.png\"|src=\"$$sum/header-light.png\"|" \
			playground/index.html > build/playground/index.html

build-capi-static:
	@mkdir -p build/capi
	@rm -f build/capi/libstury.a
	@$(ODIN_BIN) build src/capi -collection:stury=src -build-mode:static -no-entry-point -out:build/capi/libstury.a $(OPT) $(TARGET_FLAGS) -define:STURY_VERSION=$(STURY_VERSION) -strict-style -warnings-as-errors

HUB_DIR ?= docs/demo/files
HUB_ARGS ?=

build-hub: build-capi-static
	@test -d hub/ui/node_modules || npm --prefix hub/ui ci
	@npm --prefix hub/ui run build
	@STURY_LIB_DIR="$(CURDIR)/build/capi" cargo build --release --manifest-path hub/Cargo.toml
	@mkdir -p build
	@cp hub/target/release/stury-hub build/stury-hub

hub: build-hub
	@./build/stury-hub "$(HUB_DIR)" $(HUB_ARGS)

test-hub:
	@test -f build/capi/libstury.a || $(MAKE) build-capi-static
	@test -d hub/ui/node_modules || npm --prefix hub/ui ci
	@test -f hub/ui/dist/index.html || npm --prefix hub/ui run build
	@STURY_LIB_DIR="$(CURDIR)/build/capi" cargo test --manifest-path hub/Cargo.toml

test-capi:
	@python3 tools/test_capi.py

test-gates:
	@$(ODIN_BIN) test tools/gates/test -collection:stury=src -o:minimal -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:TEST_TIMEOUT_SECONDS=120 -define:ODIN_TEST_THREADS=1 $(if $(T),-define:ODIN_TEST_NAMES=$(T),) $(TEST_ARGS)

test-packages:
	@python3 -m unittest discover -s tools -p 'test_packages.py'

release-check:
	@python3 -c 'import pathlib, re, sys; \
ver = sys.argv[1]; \
parts = ver.split("."); \
assert len(parts) == 3 and all(p.isdigit() for p in parts), f"bad STURY_VERSION: {ver!r}"; \
maj, minor, pat = parts; \
errs = []; \
check = lambda p, pat_re, desc: (errs.append(f"missing file: {p}") if not pathlib.Path(p).is_file() else (errs.append(f"{p}: expected {desc}") if not re.search(pat_re, pathlib.Path(p).read_text(encoding="utf-8"), re.M) else None)); \
check_absent = lambda p, pat_re, desc: (errs.append(f"missing file: {p}") if not pathlib.Path(p).is_file() else (errs.append(f"{p}: unexpected {desc}") if re.search(pat_re, pathlib.Path(p).read_text(encoding="utf-8"), re.M) else None)); \
check_all = lambda p, pat_re, desc: (errs.append(f"missing file: {p}") if not pathlib.Path(p).is_file() else (lambda ms: errs.append(f"{p}: expected {desc}") if not ms else (errs.append(f"{p}: {desc} has stale version(s) {sorted(set(m for m in ms if m != ver))}") if any(m != ver for m in ms) else None))(re.findall(pat_re, pathlib.Path(p).read_text(encoding="utf-8"), re.M))); \
check("src/cli/args.odin", rf"#config\(STURY_VERSION,\s*\"{re.escape(ver)}\"\)", f"STURY_VERSION default {ver}"); \
check("src/capi/capi.odin", rf"#config\(STURY_VERSION,\s*\"{re.escape(ver)}\"\)", f"STURY_VERSION default {ver}"); \
check("src/capi/stury.h", rf"#define\s+STURY_VERSION_MAJOR\s+{maj}\b", f"STURY_VERSION_MAJOR {maj}"); \
check("src/capi/stury.h", rf"#define\s+STURY_VERSION_MINOR\s+{minor}\b", f"STURY_VERSION_MINOR {minor}"); \
check("src/capi/stury.h", rf"#define\s+STURY_VERSION_PATCH\s+{pat}\b", f"STURY_VERSION_PATCH {pat}"); \
check("src/capi/stury.h", rf"#define\s+STURY_VERSION_STRING\s+\"{re.escape(ver)}\"", f"STURY_VERSION_STRING {ver}"); \
check("src/capi/test/capi.odin", rf"capi\.STURY_VERSION,\s*\"{re.escape(ver)}\"", f"capi.STURY_VERSION {ver}"); \
check("src/capi/test/capi.odin", rf"capi\.stury_version\(\)\),\s*\"{re.escape(ver)}\"", f"stury_version() {ver}"); \
check("tools/capi_smoke/c_consumer_test.c", rf"CHECK_EQ_U64\(STURY_VERSION_MAJOR,\s*{maj}\)", f"STURY_VERSION_MAJOR {maj}"); \
check("tools/capi_smoke/c_consumer_test.c", rf"CHECK_EQ_U64\(STURY_VERSION_MINOR,\s*{minor}\)", f"STURY_VERSION_MINOR {minor}"); \
check("tools/capi_smoke/c_consumer_test.c", rf"CHECK_EQ_U64\(STURY_VERSION_PATCH,\s*{pat}\)", f"STURY_VERSION_PATCH {pat}"); \
check("tools/capi_smoke/c_consumer_test.c", rf"strcmp\(STURY_VERSION_STRING,\s*\"{re.escape(ver)}\"\)", f"STURY_VERSION_STRING {ver}"); \
check("tools/capi_smoke/test_pystury.py", rf"stury_version\(\)\s*==\s*b\"{re.escape(ver)}\"", f"stury_version() == b\"{ver}\""); \
check("docs/capi.md", rf"`STURY_VERSION_STRING`\s*\(`\"{re.escape(ver)}\"`\)", f"STURY_VERSION_STRING {ver}"); \
check("docs/capi.md", rf"stury_version\(void\).*\"{re.escape(ver)}\"", f"stury_version() {ver}"); \
check("pyproject.toml", rf"^version\s*=\s*\"{re.escape(ver)}\"", f"version = {ver}"); \
[check(f"{d}/pyproject.toml", rf"^version\s*=\s*\"{re.escape(ver)}\"", f"version = {ver}") for d in ("test", "bench", "tools")]; \
[check(f"{d}/uv.lock", rf"^version\s*=\s*\"{re.escape(ver)}\"", f"locked version = {ver}") for d in ("test", "bench", "tools")]; \
check("flake.nix", r"builtins\.readFile\s+\./Makefile", "reads ./Makefile for STURY_VERSION"); \
check("flake.nix", r"STURY_VERSION", "parses STURY_VERSION from Makefile"); \
check_absent("flake.nix", r"^\s*version\s*=\s*\"[0-9]+\.[0-9]+\.[0-9]+\"", "hardcoded version literal"); \
check_all("Dockerfile", r"^ARG\s+VERSION=([0-9]+\.[0-9]+\.[0-9]+)(?![0-9.])", f"ARG VERSION={ver}"); \
check_all("Dockerfile", r"--build-arg\s+VERSION=([0-9]+\.[0-9]+\.[0-9]+)(?![0-9.])", f"--build-arg VERSION={ver}"); \
check("action.yml", rf"e\.g\.\s*\"{re.escape(ver)}\",\s*\"v{re.escape(ver)}\"", f"version example \"{ver}\", \"v{ver}\""); \
check_all("docs/install.md", r"(?:v|ver=|stury[-_])([0-9]+\.[0-9]+\.[0-9]+)(?![0-9.])", f"install version refs {ver}"); \
check("docs/stury.1", rf"^\.TH\s+STURY\s+1\s+.*\"stury[\s-]{re.escape(ver)}\"", f"manpage version stury {ver}"); \
check("CHANGELOG.md", rf"^##\s+{re.escape(ver)}\b", f"## {ver} section"); \
sys.exit("release-check FAILED:\n  " + "\n  ".join(errs)) if errs else print(f"release-check: all version references match {ver}")' "$(STURY_VERSION)"

clean:
	@$(RUNNER) clean

clean-stamps:
	@$(RUNNER) clean --stamps

clean-all:
	@$(RUNNER) clean --all
