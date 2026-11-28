ODIN ?=
UV ?= uv
RUNNER := $(UV) run --project test stury-test $(if $(ODIN),--odin $(ODIN),)
BENCH := $(UV) run --project bench stury-bench
TOOLS := $(UV) run --project tools stury-tools

.DEFAULT_GOAL := check
.PHONY: help check lint gen test test-one test-wasm test-asan test-tsan test-deep gate bench-ab clean

help:
	@echo "make check                     fast edit loop (layers, due host tests, due cross-checks)"
	@echo "make lint                      layers, multi-target strict vet, x86 tier isolation, Wasm, tables"
	@echo "make gen                       regenerate binary lookup tables via tools/generators"
	@echo "make test                      host tests, x86-64 tiers (or Rosetta), Wasm runtime"
	@echo "make test-one P=<pkg> T=<name> run a single test or package"
	@echo "make test-wasm                 compile and execute Wasm probes under Node.js"
	@echo "make test-asan / test-tsan     sanitizer runs"
	@echo "make test-deep                 randomized sweeps (ROUNDS=16)"
	@echo "make gate                      full merge gate (GATE=quick|merge|full)"
	@echo "make bench-ab PROBE=<p>        A/B probe across A (default HEAD) vs B (default worktree)"
	@echo "make clean                     remove build/ cache (use 'stury-test clean --stamps' for stamps)"

check:
	@$(RUNNER) check

lint:
	@$(RUNNER) lint
	@$(BENCH) check $(if $(ODIN),--odin $(ODIN),)
	@$(TOOLS) gen --check

gen:
	@$(TOOLS) gen

test:
	@$(RUNNER) test

test-one:
	@$(RUNNER) test $(P) --target host $(if $(T),-t $(T),)

test-wasm:
	@$(RUNNER) test --target wasm

test-asan:
	@$(RUNNER) test --asan

test-tsan:
	@$(RUNNER) test --tsan

ROUNDS ?= 16
test-deep:
	@$(RUNNER) test --target host --rounds $(ROUNDS)

GATE ?= merge
gate:
	@$(RUNNER) gate $(GATE)

A ?= HEAD
B ?= worktree
PROBE ?= kernel_scan
bench-ab:
	@$(BENCH) ab $(PROBE) --a $(A) --b $(B) $(if $(ODIN),--odin $(ODIN),) $(BENCH_ARGS)

clean:
	@$(RUNNER) clean
