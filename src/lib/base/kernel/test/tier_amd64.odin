#+build amd64
package kernel_tests

import "base:intrinsics"
import "core:sync"
import "core:sys/info"
import "core:testing"
import "core:thread"
import k "stury:lib/base/kernel"
import testkit "stury:testkit/util"

// Concurrent calls to `tier()` race safely on the relaxed-atomic cache and agree across threads.
// Run standalone (`make test-one P=lib/base/kernel T=tier_concurrent_calls`) to exercise cold `cached_tier == 0`
// initialization; in full-package runs earlier kernel tests warm `cached_tier` and this exercises steady-state loads.
@(test)
tier_concurrent_calls :: proc(t: ^testing.T) {
	testkit.deadline(t)
	expect_concurrent_calls(t, proc "contextless" () -> k.Tier { return k.tier() })
}

// The tier a build without `-define:TIER` picks is the one the CPU supports, cross-checked independently against
// `core:sys/info` on OSes where `core:sys/info` probes `xgetbv` and leaf 7.
@(test)
tier_matches_the_cpu :: proc(t: ^testing.T) {
	testkit.deadline(t)
	forced :: #config(TIER, -1)
	got := k.tier()
	when forced >= 0 {
		_ = info.cpu_features
		testing.expect_value(t, got, k.Tier(forced))
	} else when ODIN_OS == .Linux || ODIN_OS == .Darwin || ODIN_OS == .Windows {
		v3 :: info.CPU_Features{.ssse3, .sse41, .sse42, .avx, .avx2, .bmi1, .bmi2, .popcnt, .pclmulqdq}
		want: k.Tier = .V3 if v3 <= info.cpu_features() else .V2
		testing.expect_value(t, got, want)
	} else {
		_ = info.cpu_features
		testing.expect(t, got == .V2 || got == .V3)
	}
	testing.expect_value(t, k.tier(), got)
}

expect_concurrent_calls :: proc(t: ^testing.T, probe: proc "contextless" () -> $T) {
	WORKERS :: 8
	CALLS :: 1024
	State :: struct {
		ready: int,
		go:    bool,
	}
	Worker :: struct {
		state: ^State,
		probe: proc "contextless" () -> T,
		got:   T,
		same:  bool,
	}
	run :: proc(w: ^Worker) {
		sync.atomic_add(&w.state.ready, 1)
		for !sync.atomic_load(&w.state.go) {
			intrinsics.cpu_relax()
		}
		first := w.probe()
		same := true
		for _ in 1 ..< CALLS {
			if w.probe() != first {
				same = false
			}
		}
		w.got = first
		w.same = same
	}
	state: State
	workers: [WORKERS]Worker
	threads: [WORKERS]^thread.Thread
	for &w, i in workers {
		w.state = &state
		w.probe = probe
		threads[i] = thread.create_and_start_with_poly_data(&w, run)
	}
	for sync.atomic_load(&state.ready) < WORKERS {
		intrinsics.cpu_relax()
	}
	sync.atomic_store(&state.go, true)
	for th in threads {
		thread.join(th)
		thread.destroy(th)
	}
	want := probe()
	for w in workers {
		testing.expect(t, w.same)
		testing.expect_value(t, w.got, want)
	}
}
