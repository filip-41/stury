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
.PHONY: help check lint gen test-runner test test-one test-wasm test-asan test-tsan test-deep gate bench-ab build-cli build-cli-minimal test-capi test-gates clean clean-stamps clean-all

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
	@echo "make build-cli                    build optimized CLI binary at build/stury (-o:speed)"
	@echo "make build-cli-minimal            build fast-compile CLI binary at build/stury-minimal (-o:minimal)"
	@echo "make test-capi                    build libstury and run C/C++/Python/ASan C-API smoke tests"
	@echo "make test-gates                   run bounded-RSS, 100k-deep, and oracle invariant gate tests"
	@echo "make clean                        remove build/cache/ (keeps build/bench/ and stamps)"
	@echo "make clean-stamps                 remove build/cache/ and clear pass stamps"
	@echo "make clean-all                    remove all of build/ (including build/bench/) and stamps"
	@echo ""
	@echo "Common knobs: ODIN=<path> J=<slots> FORCE=1 LIST=1 TEST_ARGS=<flags> BENCH_ARGS=<flags>"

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
	@$(ODIN_BIN) build cli -collection:stury=. -out:build/stury -o:speed -strict-style -warnings-as-errors $(CLI_LINKER_FLAGS)
ifeq ($(UNAME_S),Darwin)
	@strip -x build/stury
endif

build-cli-minimal:
	@mkdir -p build
	@$(ODIN_BIN) build cli -collection:stury=. -out:build/stury-minimal -o:minimal -strict-style -warnings-as-errors $(CLI_LINKER_FLAGS)

test-capi:
	@python3 tools/test_capi.py

test-gates:
	@$(RUNNER) test $(RUNNER_FLAGS) tools/gates/test --target host --no-layers --no-deep

clean:
	@$(RUNNER) clean

clean-stamps:
	@$(RUNNER) clean --stamps

clean-all:
	@$(RUNNER) clean --all
