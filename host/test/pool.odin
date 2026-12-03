package host_test

import "base:intrinsics"
import "core:sync"
import "core:testing"
import "core:time"
import "stury:host"
import "stury:lib/core/tape"
import "stury:test/util"

// Runs `task(arg)` on the caller and on up to `n` of the runner's threads, as `tape.fan` does on all of them.
run :: proc(runner: ^tape.Runner, n: int, task: proc(arg: rawptr), arg: rawptr) {
	runner.start(runner.data, n, task, arg)
	task(arg)
	runner.finish(runner.data)
}

bump :: proc(arg: rawptr) {
	sync.atomic_add((^int)(arg), 1)
}

bump_twice :: proc(arg: rawptr) {
	sync.atomic_add((^int)(arg), 2)
}

// The caller's call always runs, a helper's may be taken back unstarted, none runs after `finish`, and no more run than
// the width asked for.
@(test)
started_calls_return_before_finish_and_are_no_more_than_asked :: proc(t: ^testing.T) {
	util.deadline(t)
	pool: host.Pool
	host.pool_init(&pool, 4)
	defer host.pool_destroy(&pool)
	for width in ([]int{1, pool.runner.threads}) {
		for _ in 0 ..< 1000 {
			count: int
			run(&pool.runner, width, bump, &count)
			testing.expect(t, 1 <= count && count <= width + 1)
		}
	}
}

@(test)
pool_of_one_runs_on_the_caller :: proc(t: ^testing.T) {
	util.deadline(t)
	pool: host.Pool
	host.pool_init(&pool, 1)
	defer host.pool_destroy(&pool)
	testing.expect_value(t, pool.runner.threads, 0)
	count: int
	run(&pool.runner, 0, bump, &count)
	testing.expect_value(t, count, 1)
}

// Alternating tasks share the pool cleanly.
@(test)
many_tasks_share_the_pool :: proc(t: ^testing.T) {
	util.deadline(t)
	pool: host.Pool
	host.pool_init(&pool, 3)
	defer host.pool_destroy(&pool)
	count: int
	for i in 0 ..< 400 {
		run(&pool.runner, pool.runner.threads, bump if i % 2 == 0 else bump_twice, &count)
	}
	testing.expect(t, count >= 600)
	testing.expect(t, count <= 400 * 3 * (pool.runner.threads + 1) / 2)
}

// Every call waits for a second one to start, so a pool that gives the task to no helper leaves it waiting.
meet :: proc(arg: rawptr) {
	sync.atomic_add((^int)(arg), 1)
	began := time.tick_now()
	for sync.atomic_load((^int)(arg)) < 2 && time.tick_since(began) < 5 * time.Second {
		intrinsics.cpu_relax()
	}
}

// A nil task is given to no helper, so every helper stays for the next call and for `pool_destroy`.
@(test)
nil_task_runs_nowhere :: proc(t: ^testing.T) {
	util.deadline(t)
	pool: host.Pool
	host.pool_init(&pool, 3)
	defer host.pool_destroy(&pool)
	// Fill all 4 width slots before handing a nil task so a bug in `width_of` would evict a live task.
	count: int
	for task in ([]proc(arg: rawptr){bump, bump_twice, meet, proc(arg: rawptr) {}}) {
		run(&pool.runner, pool.runner.threads, task, &count)
	}
	pool.runner.start(pool.runner.data, pool.runner.threads, nil, nil)
	time.sleep(10 * time.Millisecond)
	pool.runner.finish(pool.runner.data)
	testing.expect(t, pool.widths[0].task != nil)
	started: int
	run(&pool.runner, pool.runner.threads, meet, &started)
	testing.expect(t, started >= 2)
}

// A call ended before its helpers woke: none runs the task after `finish`, and a negative count gives out none.
@(test)
no_call_runs_after_finish :: proc(t: ^testing.T) {
	util.deadline(t)
	pool: host.Pool
	host.pool_init(&pool, 4)
	defer host.pool_destroy(&pool)
	for i in 0 ..< 200 {
		count: int
		pool.runner.start(pool.runner.data, pool.runner.threads if i % 2 == 0 else -1, bump, &count)
		pool.runner.finish(pool.runner.data)
		seen := sync.atomic_load(&count)
		time.sleep(50 * time.Microsecond)
		testing.expect_value(t, sync.atomic_load(&count), seen)
	}
}

// `workers <= 0` defaults to one worker per processor core (counting the caller).
@(test)
non_positive_workers_uses_core_count :: proc(t: ^testing.T) {
	util.deadline(t)
	want := max(host.effective_core_count() - 1, 0)
	for workers in ([]int{0, -3}) {
		pool: host.Pool
		err := host.pool_init(&pool, workers)
		defer host.pool_destroy(&pool)
		testing.expect_value(t, err, nil)
		testing.expect_value(t, pool.runner.threads, want)
		count: int
		run(&pool.runner, pool.runner.threads, bump, &count)
		testing.expect(t, count >= 1)
	}
}

// Destroying a nil, zero-initialized, never-called, or already-destroyed pool is safe and leaves it zeroed.
@(test)
destroy_zero_and_nil_pool_is_safe :: proc(t: ^testing.T) {
	util.deadline(t)
	testing.expect_value(t, host.pool_init(nil, 4), .Invalid_Argument)
	host.pool_destroy(nil)

	pool: host.Pool
	host.pool_destroy(&pool)
	testing.expect_value(t, pool.runner.threads, 0)
	testing.expect(t, !pool.spawned)

	testing.expect_value(t, host.pool_init(&pool, 3), nil)
	testing.expect_value(t, pool.settled, 0)
	host.pool_destroy(&pool)
	host.pool_destroy(&pool)
	testing.expect(t, !pool.spawned)
}

// Huge `workers` counts (including ones whose byte size would wrap `int`) fail with `.Out_Of_Memory` and leave a pool
// that runs safely on the caller alone.
@(test)
huge_workers_returns_oom_and_runs_on_caller :: proc(t: ^testing.T) {
	util.deadline(t)
	for workers in ([]int{max(int), (1 << 59) + 2}) {
		pool: host.Pool
		err := host.pool_init(&pool, workers)
		defer host.pool_destroy(&pool)
		testing.expect_value(t, err, .Out_Of_Memory)
		testing.expect_value(t, pool.runner.threads, 0)

		count: int
		run(&pool.runner, 4, bump, &count)
		testing.expect_value(t, count, 1)

		hits: [8]int
		tape.fan_each(&pool.runner, len(hits), proc(arg: rawptr, k: int) {
			sync.atomic_add(&((^[8]int)(arg))[k], 1)
		}, &hits)
		for h in hits {
			testing.expect_value(t, h, 1)
		}
	}
}

// Calls with `n <= 0` or `task == nil` do not spawn helper threads; the first real parallel call spawns them and
// keeps helpers warm (`spin == true`) on call #1.
@(test)
empty_or_nil_first_calls_do_not_spawn_threads :: proc(t: ^testing.T) {
	util.deadline(t)
	pool: host.Pool
	host.pool_init(&pool, 3)
	defer host.pool_destroy(&pool)

	count: int
	pool.runner.start(pool.runner.data, 0, bump, &count)
	pool.runner.finish(pool.runner.data)
	testing.expect(t, !pool.spawned)
	testing.expect_value(t, pool.settled, 0)
	testing.expect(t, pool.spin)

	pool.runner.start(pool.runner.data, -1, bump, &count)
	pool.runner.finish(pool.runner.data)
	testing.expect(t, !pool.spawned)
	testing.expect_value(t, pool.settled, 0)

	pool.runner.start(pool.runner.data, pool.runner.threads, nil, nil)
	pool.runner.finish(pool.runner.data)
	testing.expect(t, !pool.spawned)
	testing.expect_value(t, pool.settled, 0)

	started: int
	run(&pool.runner, pool.runner.threads, meet, &started)
	testing.expect(t, pool.spawned)
	testing.expect(t, started >= 2)
}

// `tape.fan` and `tape.fan_each` over `&pool.runner` run every item exactly once across pool sizes.
@(test)
tape_fan_and_fan_each_over_pool :: proc(t: ^testing.T) {
	util.deadline(t)
	for workers in ([]int{1, 2, 4, 8}) {
		pool: host.Pool
		testing.expect_value(t, host.pool_init(&pool, workers), nil)
		defer host.pool_destroy(&pool)

		fan_count: int
		tape.fan(&pool.runner, bump, &fan_count)
		testing.expect(t, 1 <= fan_count && fan_count <= workers)

		for n in ([]int{0, 1, 2, 7, 64}) {
			hits: [64]int
			tape.fan_each(&pool.runner, n, proc(arg: rawptr, k: int) {
				sync.atomic_add(&((^[64]int)(arg))[k], 1)
			}, &hits)
			for i in 0 ..< n {
				testing.expect_value(t, hits[i], 1)
			}
			for i in n ..< len(hits) {
				testing.expect_value(t, hits[i], 0)
			}
		}
	}
}

Adapt_State :: struct {
	entered: int,
	slow:    bool,
}

adapt_task :: proc(arg: rawptr) {
	s := (^Adapt_State)(arg)
	sync.atomic_add(&s.entered, 1)
	if s.slow {
		time.sleep(5 * time.Millisecond)
	}
}

// `adapt_width` shrinks a task's width on long tail waits (all the way to 0), ignores partial-width calls (`n < width`),
// and grows width back by 1 after 16 calm calls.
@(test)
adapt_width_shrinks_and_recovers :: proc(t: ^testing.T) {
	util.deadline(t)
	pool: host.Pool
	testing.expect_value(t, host.pool_init(&pool, 5), nil)
	defer host.pool_destroy(&pool)

	// Warm up the helper threads so spawn latency does not skew the first wait measurement.
	warm: int
	run(&pool.runner, pool.runner.threads, meet, &warm)
	for sync.atomic_load(&pool.settled) < pool.runner.threads {
		time.sleep(50 * time.Microsecond)
	}

	width_of_adapt :: proc(pool: ^host.Pool) -> int {
		for w in pool.widths {
			if w.task == adapt_task {
				return w.width
			}
		}
		return -1
	}

	// Each call hands all current width helpers a 5ms task while the caller enters `finish` as soon as a helper starts,
	// making `wait` dominate `span`. Width 4 -> 3 -> 2 -> 1 -> 0.
	run_slow :: proc(pool: ^host.Pool, n: int) {
		state := Adapt_State{slow = true}
		pool.runner.start(pool.runner.data, n, adapt_task, &state)
		began := time.tick_now()
		for sync.atomic_load(&state.entered) == 0 && time.tick_since(began) < 5 * time.Second {
			intrinsics.cpu_relax()
		}
		pool.runner.finish(pool.runner.data)
	}

	// First shrink: 4 -> 3.
	run_slow(&pool, pool.runner.threads)
	testing.expect_value(t, width_of_adapt(&pool), 3)

	// Partial-width call (`n = 1 < width = 3`) leaves width unchanged even with a long wait.
	run_slow(&pool, 1)
	testing.expect_value(t, width_of_adapt(&pool), 3)

	// Remaining shrinks: 3 -> 2 -> 1 -> 0.
	for want in ([]int{2, 1, 0}) {
		run_slow(&pool, pool.runner.threads)
		testing.expect_value(t, width_of_adapt(&pool), want)
	}

	// 15 calm calls (caller sleeps 1ms, helpers finish immediately so `wait << span / 8`) keep width at 0; the 16th
	// grows it back to 1.
	for i in 0 ..< 16 {
		state := Adapt_State{slow = false}
		pool.runner.start(pool.runner.data, pool.runner.threads, adapt_task, &state)
		time.sleep(1 * time.Millisecond)
		pool.runner.finish(pool.runner.data)
		testing.expect_value(t, width_of_adapt(&pool), 1 if i == 15 else 0)
	}
}

Barrier :: struct {
	arrived: int,
	target:  int,
}

meet_all_body :: proc(arg: rawptr) {
	b := (^Barrier)(arg)
	sync.atomic_add(&b.arrived, 1)
	began := time.tick_now()
	for sync.atomic_load(&b.arrived) < b.target && time.tick_since(began) < 5 * time.Second {
		intrinsics.cpu_relax()
	}
}

// Distinct procedure addresses so `adapt_width` on one barrier call cannot shrink the width of the next.
meet_all_warm :: proc(arg: rawptr) { meet_all_body(arg) }
meet_all_wake :: proc(arg: rawptr) { meet_all_body(arg) }
meet_all_spin :: proc(arg: rawptr) { meet_all_body(arg) }

// Sleeping helpers (> `SPIN` idle) wake across all levels of the binary wake tree (`spin == false`), and back-to-back
// calls flip `spin` back to `true`.
@(test)
sleep_wakeup_cascade_and_spin_toggle :: proc(t: ^testing.T) {
	util.deadline(t)
	pool: host.Pool
	testing.expect_value(t, host.pool_init(&pool, 8), nil)
	defer host.pool_destroy(&pool)

	// First call spawns all 7 helpers (tree depth 3: 0,1 -> 2,3,4,5 -> 6) and waits for every one of them.
	b1 := Barrier{target = 8}
	run(&pool.runner, pool.runner.threads, meet_all_warm, &b1)
	testing.expect_value(t, sync.atomic_load(&b1.arrived), 8)
	testing.expect(t, sync.atomic_load(&pool.spin))

	// Sleep past `SPIN` (200us) so every helper parks in `futex_wait`.
	time.sleep(2 * time.Millisecond)

	// Next call sets `spin == false` and must wake every sleeping helper through the binary tree.
	b2 := Barrier{target = 8}
	run(&pool.runner, pool.runner.threads, meet_all_wake, &b2)
	testing.expect_value(t, sync.atomic_load(&b2.arrived), 8)
	testing.expect(t, !sync.atomic_load(&pool.spin))

	// Immediate follow-up call restores `spin == true`.
	b3 := Barrier{target = 8}
	run(&pool.runner, pool.runner.threads, meet_all_spin, &b3)
	testing.expect_value(t, sync.atomic_load(&b3.arrived), 8)
	testing.expect(t, sync.atomic_load(&pool.spin))
}

// Destroying a pool immediately after the first call returns (while child helpers are still spawning) joins cleanly
// without races.
@(test)
destroy_immediately_after_first_spawn :: proc(t: ^testing.T) {
	util.deadline(t)
	for _ in 0 ..< 20 {
		pool: host.Pool
		testing.expect_value(t, host.pool_init(&pool, 8), nil)
		count: int
		pool.runner.start(pool.runner.data, pool.runner.threads, bump, &count)
		pool.runner.finish(pool.runner.data)
		host.pool_destroy(&pool)
	}
}

// A slow initial lazy-spawn call must not trigger `adapt_width` shrink.
@(test)
initial_spawn_does_not_shrink_width :: proc(t: ^testing.T) {
	util.deadline(t)
	pool: host.Pool
	testing.expect_value(t, host.pool_init(&pool, 5), nil)
	defer host.pool_destroy(&pool)

	state := Adapt_State{slow = true}
	pool.runner.start(pool.runner.data, pool.runner.threads, adapt_task, &state)
	began := time.tick_now()
	for sync.atomic_load(&state.entered) == 0 && time.tick_since(began) < 5 * time.Second {
		intrinsics.cpu_relax()
	}
	pool.runner.finish(pool.runner.data)
	for w in pool.widths {
		if w.task == adapt_task {
			testing.expect_value(t, w.width, pool.runner.threads)
		}
	}
}

// Exercises `IDLE <-> SLEEPING <-> HANDED` wakeups, rapid take-backs, and shutdown across repeated sleep boundaries
// with no lost wakeups or races.
@(test)
sleep_wake_race_and_takeback_stress :: proc(t: ^testing.T) {
	util.deadline(t)
	pool: host.Pool
	testing.expect_value(t, host.pool_init(&pool, 6), nil)
	defer host.pool_destroy(&pool)

	for round in 0 ..< 40 {
		// Sleep right around the 200us SPIN boundary to stress concurrent IDLE->SLEEPING vs HANDED transitions.
		switch round % 4 {
		case 0:
			time.sleep(250 * time.Microsecond)
		case 1:
			time.sleep(180 * time.Microsecond)
		case 2:
			time.sleep(50 * time.Microsecond)
		case 3:
		}
		if round % 3 == 0 {
			// Rapid start/finish take-back while helpers may be waking from SLEEPING.
			count: int
			pool.runner.start(pool.runner.data, pool.runner.threads, bump, &count)
			pool.runner.finish(pool.runner.data)
		} else {
			// Reset adaptive widths so `adapt_width` does not shrink the barrier width below 6 across stress rounds;
			// every helper must still wake cleanly after prior take-backs and sleeps.
			pool.widths = {}
			b := Barrier{target = 6}
			run(&pool.runner, pool.runner.threads, meet_all_warm, &b)
			testing.expect_value(t, sync.atomic_load(&b.arrived), 6)
		}
	}
}

@(test)
effective_core_count_is_positive :: proc(t: ^testing.T) {
	util.deadline(t)
	testing.expect(t, host.effective_core_count() >= 1)
}

@(test)
parse_cgroup_v2_cpu_max_cases :: proc(t: ^testing.T) {
	util.deadline(t)
	Case :: struct {
		input: string,
		cores: int,
		ok:    bool,
	}
	cases := [?]Case {
		// Valid finite quotas (exact, fractional < 1, fractional > 1, whitespace variants).
		{"100000 100000\n", 1, true},
		{"200000 100000\n", 2, true},
		{"50000 100000\n", 1, true},
		{"1 100000\n", 1, true},
		{"100001 100000\n", 2, true},
		{"250000 100000\n", 3, true},
		{"  400000\t100000 \r\n", 4, true},
		{"800000 200000", 4, true},
		{"+300000 100000\n", 3, true},
		// Large quota near max(i64) must not overflow ceiling division.
		{"9223372036854775807 100000\n", int((max(i64) - 1) / 100000 + 1), true},
		// Unlimited or invalid inputs.
		{"max 100000\n", 0, false},
		{"max\n", 0, false},
		{"0 100000\n", 0, false},
		{"-100000 100000\n", 0, false},
		{"200000 0\n", 0, false},
		{"200000 -100000\n", 0, false},
		{"200000\n", 0, false},
		{"", 0, false},
		{"   \t\n", 0, false},
		{"abc 100000\n", 0, false},
		{"200000 abc\n", 0, false},
		{"200000 100000 extra\n", 0, false},
		{"99999999999999999999999 100000\n", 0, false},
	}
	for c in cases {
		cores, ok := host.parse_cgroup_v2_cpu_max(c.input)
		testing.expect_value(t, ok, c.ok)
		testing.expect_value(t, cores, c.cores)
	}
}

@(test)
parse_cgroup_v1_quota_cases :: proc(t: ^testing.T) {
	util.deadline(t)
	Case :: struct {
		quota:  string,
		period: string,
		cores:  int,
		ok:     bool,
	}
	cases := [?]Case {
		{"50000\n", "100000\n", 1, true},
		{"100000\n", "100000\n", 1, true},
		{"100001\n", "100000\n", 2, true},
		{"250000\n", "100000\n", 3, true},
		{" 400000 \r\n", "\t100000\r\n", 4, true},
		{"9223372036854775807\n", "100000\n", int((max(i64) - 1) / 100000 + 1), true},
		// Unlimited (-1) and non-positive or malformed inputs.
		{"-1\n", "100000\n", 0, false},
		{"0\n", "100000\n", 0, false},
		{"-50000\n", "100000\n", 0, false},
		{"200000\n", "0\n", 0, false},
		{"200000\n", "-100000\n", 0, false},
		{"", "100000\n", 0, false},
		{"200000\n", "", 0, false},
		{"max\n", "100000\n", 0, false},
		{"200000 100000\n", "100000\n", 0, false},
	}
	for c in cases {
		cores, ok := host.parse_cgroup_v1_quota(c.quota, c.period)
		testing.expect_value(t, ok, c.ok)
		testing.expect_value(t, cores, c.cores)
	}
}

@(test)
parse_proc_cgroup_paths_cases :: proc(t: ^testing.T) {
	util.deadline(t)
	Case :: struct {
		input: string,
		v2:    string,
		v1:    string,
	}
	cases := [?]Case {
		{"", "", ""},
		{"0::/\n", "/", ""},
		{"0::/kubepods.slice/kubepods-burstable.slice/pod123\n", "/kubepods.slice/kubepods-burstable.slice/pod123", ""},
		{"4:cpu,cpuacct:/docker/abcdef\n2:memory:/docker/abcdef\n", "", "/docker/abcdef"},
		{"5:cpuacct,cpu:/pod/1\n", "", "/pod/1"},
		{"1:cpuset:/a\n2:cpuacct:/b\n3:cpu:/c\n", "", "/c"},
		{"1:cpuset:/a\n2:cpuacct:/b\n", "", ""},
		{"5:cpu,cpuacct:/docker/v1\n0::/docker/v2\n", "/docker/v2", "/docker/v1"},
		{"0::/system.slice/svc:instance\n", "/system.slice/svc:instance", ""},
		{"\r\ngarbage\r\n0:\r\n0::\r\n0::/foo\r\n7:cpu:/bar\r\n", "/foo", "/bar"},
	}
	for c in cases {
		v2, v1 := host.parse_proc_cgroup_paths(c.input)
		testing.expect_value(t, v2, c.v2)
		testing.expect_value(t, v1, c.v1)
	}
}
