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
.PHONY: help check lint gen test-runner test-packages test test-one test-wasm test-asan test-tsan test-deep gate bench-ab bench-fixtures bench-peer fuzz-smoke fuzz-replay diff-smoke diff-extended build-cli build-cli-minimal build-cli-wasi build-capi-static build-capi-shared playground playground-page test-capi test-gates release-check clean clean-stamps clean-all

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
	@echo "make fuzz-smoke [FUZZ_SECONDS=5]  run coverage-guided libFuzzer + ASan smoke sweep (FUZZ_TARGETS=...)"
	@echo "make fuzz-replay [FUZZ_TARGETS=all] deterministic ASan replay of all fuzz corpora and regressions"
	@echo "make diff-smoke                   run external differential & metamorphic harnesses (--cases 200 --seed 42)"
	@echo "make diff-extended                run extended external differential harnesses (--cases 2000 --extended)"
	@echo "make build-cli                    build optimized CLI binary at build/stury (OPT=$(OPT))"
	@echo "make build-cli-minimal            build fast-compile CLI binary at build/stury-minimal (-o:minimal)"
	@echo "make build-cli-wasi               build the CLI as a WASI Wasm module at build/stury.wasm"
	@echo "make build-capi-static            build static C ABI archive at build/capi/libstury.a"
	@echo "make build-capi-shared            build shared C ABI library under build/capi/"
	@echo "make playground                   build the browser playground site at build/playground (runs build-cli-wasi)"
	@echo "make playground-page              reassemble build/playground around an existing build/stury.wasm"
	@echo "make test-capi                    build libstury and run C/C++/Python/ASan C-API smoke tests"
	@echo "make test-gates                   run bounded-RSS, 100k-deep, and oracle invariant gate tests"
	@echo "make test-runner                  run pytest unit tests for the test runner"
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
FUZZ_TARGETS ?=
fuzz-smoke:
	@python3 tools/run_fuzz.py --seconds $(FUZZ_SECONDS) $(if $(FUZZ_TARGETS),--targets $(FUZZ_TARGETS),)

fuzz-replay:
	@python3 tools/run_fuzz.py --replay --targets $(if $(FUZZ_TARGETS),$(FUZZ_TARGETS),all)

DIFF_BIN ?= $(firstword $(wildcard build/stury-minimal build/stury))
diff-smoke:
	@$(if $(DIFF_BIN),,$(MAKE) build-cli-minimal &&) python3 tools/diff_harness/run.py --cases 200 --seed 42 $(if $(DIFF_BIN),--bin $(DIFF_BIN),)

diff-extended:
	@$(if $(DIFF_BIN),,$(MAKE) build-cli-minimal &&) python3 tools/diff_harness/run.py --cases 2000 --extended $(if $(DIFF_BIN),--bin $(DIFF_BIN),)

STURY_VERSION ?= 0.5.1
ifeq ($(origin STURY_GIT_HASH), undefined)
STURY_GIT_HASH := $(shell git rev-parse --short HEAD 2>/dev/null)
endif
GIT_HASH_DEFINE := $(if $(strip $(STURY_GIT_HASH)),-define:STURY_GIT_HASH='"$(strip $(STURY_GIT_HASH))"',)
OPT ?= -o:speed
TARGET_FLAGS ?=

ODIN_BIN := $(if $(ODIN),$(ODIN),odin)
UNAME_S := $(shell uname -s)
comma := ,
STURY_MAJOR := $(word 1,$(subst ., ,$(STURY_VERSION)))
REQUIRE_WASM_OPT ?= 0
ODIN_REL_FLAGS := -source-code-locations:none -strict-style -warnings-as-errors

CLI_LINKER_FLAGS :=
CLI_RELEASE_LINKER_FLAGS = $(CLI_LINKER_FLAGS)
ifeq ($(UNAME_S),Darwin)
CLI_LINKER_FLAGS := -extra-linker-flags:"-Wl,-dead_strip_dylibs -Wl,-dead_strip -Wl,-no_exported_symbols"
CAPI_SHARED_PRE :=
CAPI_SHARED_OUT := build/capi/libstury.$(STURY_MAJOR).dylib
CAPI_SHARED_FLAGS := -extra-linker-flags:"-Wl,-dead_strip -Wl,-dead_strip_dylibs -Wl,-exported_symbol,_stury_* -Wl,-install_name,@rpath/libstury.$(STURY_MAJOR).dylib"
define CAPI_SHARED_POST
	@strip -x $(CAPI_SHARED_OUT)
	@ln -sf libstury.$(STURY_MAJOR).dylib build/capi/libstury.dylib
endef
else ifeq ($(UNAME_S),Linux)
HAS_LLD = $(shell command -v ld.lld >/dev/null 2>&1 && echo 1)
HAS_RELR = $(shell getconf GNU_LIBC_VERSION 2>/dev/null | awk '{split($$2,v,"."); print (v[1]>2 || (v[1]==2 && v[2]>=36)) ? 1 : 0}')
LLD_OPT = $(if $(HAS_LLD),-linker:lld,)
LLD_EXTRA = $(if $(HAS_LLD),-Wl$(comma)--icf=safe$(if $(filter 1,$(HAS_RELR)), -Wl$(comma)--pack-dyn-relocs=relr,),)
CLI_LINKER_FLAGS := -extra-linker-flags:"-Wl,--as-needed -Wl,--gc-sections"
CLI_RELEASE_LINKER_FLAGS = $(LLD_OPT) -extra-linker-flags:"-Wl,--as-needed -Wl,--gc-sections -s $(LLD_EXTRA)"
CAPI_SHARED_PRE = @printf '{\n  global:\n    stury_*;\n  local:\n    *;\n};\n' > build/capi/libstury.map
CAPI_SHARED_OUT := build/capi/libstury.so.$(STURY_MAJOR)
CAPI_SHARED_FLAGS = $(LLD_OPT) -extra-linker-flags:"-Wl,--version-script=build/capi/libstury.map -Wl,-soname,libstury.so.$(STURY_MAJOR) -Wl,--gc-sections -Wl,--as-needed -s $(LLD_EXTRA)"
define CAPI_SHARED_POST
	@ln -sf libstury.so.$(STURY_MAJOR) build/capi/libstury.so
endef
else
CAPI_SHARED_PRE :=
CAPI_SHARED_OUT := build/capi/stury.dll
CAPI_SHARED_FLAGS := -extra-linker-flags:"/OPT:REF,ICF /DEF:src/capi/stury.def"
CAPI_SHARED_POST :=
endif

build-cli:
	@mkdir -p build
	@$(ODIN_BIN) build src/cli -collection:stury=src -out:build/stury $(OPT) $(TARGET_FLAGS) $(ODIN_REL_FLAGS) -define:STURY_VERSION=$(STURY_VERSION) $(GIT_HASH_DEFINE) $(CLI_RELEASE_LINKER_FLAGS)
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
	@$(WASM_ENV) $(ODIN_BIN) build src/cli -collection:stury=src -out:build/stury.wasm -o:size $(ODIN_REL_FLAGS) -target:wasi_wasm32 -target-features:tail-call,simd128 -define:STURY_VERSION=$(STURY_VERSION) $(GIT_HASH_DEFINE) -extra-linker-flags:"--strip-all"
	@if command -v wasm-opt >/dev/null 2>&1; then \
		wasm-opt -Os --converge --skip-pass=memory-packing --duplicate-function-elimination --merge-similar-functions --dce --strip-debug --strip-producers --enable-simd --enable-tail-call --enable-bulk-memory --enable-mutable-globals --enable-sign-ext --enable-nontrapping-float-to-int --enable-multivalue --enable-reference-types build/stury.wasm -o build/stury.wasm.opt && mv build/stury.wasm.opt build/stury.wasm; \
	elif [ "$(REQUIRE_WASM_OPT)" = "1" ] || [ "$(REQUIRE_WASM_OPT)" = "true" ]; then \
		echo "error: wasm-opt is required (REQUIRE_WASM_OPT=$(REQUIRE_WASM_OPT))" >&2; exit 1; \
	else \
		echo "note: wasm-opt not found; skipping Wasm post-link optimization"; \
	fi
	@printf '%s\n' \
		'import pathlib, sys' \
		'b = pathlib.Path(sys.argv[1]).read_bytes()' \
		'assert b[:8] == b"\x00asm\x01\x00\x00\x00", "bad wasm magic"' \
		'def uleb(p):' \
		'    v = s = 0' \
		'    while True:' \
		'        c = b[p]; p += 1; v |= (c & 0x7f) << s' \
		'        if not (c & 0x80): return v, p' \
		'        s += 7' \
		'i, segs = 8, 0' \
		'while i < len(b):' \
		'    sid = b[i]; slen, i = uleb(i + 1)' \
		'    if sid == 11: segs, _ = uleb(i); break' \
		'    i += slen' \
		'assert segs < 1000, f"stury.wasm has {segs} data segments (>= 1000)"' \
		'print(f"stury.wasm: {segs} data segment(s) (< 1000), {len(b)} bytes")' \
		| python3 - build/stury.wasm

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
	@$(ODIN_BIN) build src/capi -collection:stury=src -build-mode:static -no-entry-point -out:build/capi/libstury.a $(OPT) $(TARGET_FLAGS) $(ODIN_REL_FLAGS) -define:STURY_VERSION=$(STURY_VERSION)

build-capi-shared:
	@mkdir -p build/capi
	$(CAPI_SHARED_PRE)
	@$(ODIN_BIN) build src/capi -build-mode:shared -no-entry-point -collection:stury=src $(OPT) $(TARGET_FLAGS) $(ODIN_REL_FLAGS) -define:STURY_VERSION=$(STURY_VERSION) $(CAPI_SHARED_FLAGS) -out:$(CAPI_SHARED_OUT)
	$(CAPI_SHARED_POST)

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
check("src/engine/ops.odin", rf"#config\(STURY_VERSION,\s*\"{re.escape(ver)}\"\)", f"STURY_VERSION default {ver}"); \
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
check_all(".pre-commit-hooks.yaml", r"\"stury==([0-9]+\.[0-9]+\.[0-9]+)\"", f"pre-commit wheel pin {ver}"); \
check("docs/stury.1", rf"^\.TH\s+STURY\s+1\s+.*\"stury[\s-]{re.escape(ver)}\"", f"manpage version stury {ver}"); \
check("CHANGELOG.md", rf"^##\s+{re.escape(ver)}\b", f"## {ver} section"); \
sys.exit("release-check FAILED:\n  " + "\n  ".join(errs)) if errs else print(f"release-check: all version references match {ver}")' "$(STURY_VERSION)"

clean:
	@$(RUNNER) clean

clean-stamps:
	@$(RUNNER) clean --stamps

clean-all:
	@$(RUNNER) clean --all
