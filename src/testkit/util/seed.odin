package util

import "base:runtime"
import "core:log"
import "core:math/rand"
import "core:testing"
import "core:time"

// Base RNG seed for randomized tests; override with `-define:SEED=n` to reproduce a failure.
SEED: u64 : #config(SEED, 0)

// Multiplier for randomized test iteration counts; override with `-define:ROUNDS=n` for deeper sweeps.
ROUNDS: int : #config(ROUNDS, 1)

// Per-test timeout in seconds; override with `-define:TEST_TIMEOUT_SECONDS=n`.
TIMEOUT_SECONDS: int : #config(TEST_TIMEOUT_SECONDS, 600)

// Arms the per-test fail timeout. Every `@(test)` calls this first so hangs fail with the test's name.
deadline :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, time.Duration(TIMEOUT_SECONDS) * time.Second)
}

// Whether a run visits a point of a sweep too long to run in full: one point in `of` by default, every point once
// `ROUNDS >= of`, drawn from the test's seeded generator.
sampled :: proc(of: int) -> bool {
	return ROUNDS >= of || rand.int_max(of) < ROUNDS
}

// Scales a base randomized iteration count by `ROUNDS`.
rounds :: proc "contextless" (n: int) -> int {
	return n * ROUNDS
}

// Initializes a deterministic RNG in `state` from `SEED + salt` and logs the seed if `t` fails.
seeded :: proc(t: ^testing.T, state: ^rand.Default_Random_State, salt: u64 = 0) -> runtime.Random_Generator {
	state^ = rand.create(SEED + salt)
	testing.cleanup(t, report_seed, t)
	return rand.default_random_generator(state)
}

@(private = "file")
report_seed :: proc(data: rawptr) {
	if t := (^testing.T)(data); testing.failed(t) {
		log.errorf("random choices from -define:SEED=%d with -define:ROUNDS=%d", SEED, ROUNDS)
	}
}
