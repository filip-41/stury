package host_test

import "base:intrinsics"
import "core:os"
import "core:sync"
import "core:testing"
import "core:time"
import "stury:host"
import "stury:lib/core/tape"
import "stury:testkit/util"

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

// Increments `arrived` and spins until `target` participants have arrived (or 5s timeout).
barrier_arrive :: proc(arrived: ^int, target: int) {
	sync.atomic_add(arrived, 1)
	began := time.tick_now()
	for sync.atomic_load(arrived) < target && time.tick_since(began) < 5 * time.Second {
		intrinsics.cpu_relax()
	}
}

expect_fan_each_hits :: proc(t: ^testing.T, runner: ^tape.Runner, n: int) {
	hits: [64]int
	tape.fan_each(runner, n, proc(arg: rawptr, k: int) {
		sync.atomic_add(&((^[64]int)(arg))[k], 1)
	}, &hits)
	for i in 0 ..< n {
		testing.expect_value(t, hits[i], 1)
	}
	for i in n ..< len(hits) {
		testing.expect_value(t, hits[i], 0)
	}
}

// A nil task is given to no helper, so every helper stays for the next call and for `pool_destroy`.
@(test)
nil_task_runs_nowhere :: proc(t: ^testing.T) {
	util.deadline(t)
	pool: host.Pool
	host.pool_init(&pool, 3)
	defer host.pool_destroy(&pool)
	b1 := Barrier{target = 3}
	run(&pool.runner, pool.runner.threads, meet_all_body, &b1)
	testing.expect_value(t, sync.atomic_load(&b1.arrived), 3)

	pool.runner.start(pool.runner.data, pool.runner.threads, nil, nil)
	time.sleep(10 * time.Millisecond)
	pool.runner.finish(pool.runner.data)

	b2 := Barrier{target = 3}
	run(&pool.runner, pool.runner.threads, meet_all_body, &b2)
	testing.expect_value(t, sync.atomic_load(&b2.arrived), 3)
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
	testing.expect(t, !pool.spawned)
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

		expect_fan_each_hits(t, &pool.runner, 8)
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
	testing.expect(t, pool.spin)

	pool.runner.start(pool.runner.data, -1, bump, &count)
	pool.runner.finish(pool.runner.data)
	testing.expect(t, !pool.spawned)

	pool.runner.start(pool.runner.data, pool.runner.threads, nil, nil)
	pool.runner.finish(pool.runner.data)
	testing.expect(t, !pool.spawned)

	b := Barrier{target = 3}
	run(&pool.runner, pool.runner.threads, meet_all_body, &b)
	testing.expect(t, pool.spawned)
	testing.expect_value(t, sync.atomic_load(&b.arrived), 3)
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
			expect_fan_each_hits(t, &pool.runner, n)
		}
	}
}

Barrier :: struct {
	arrived: int,
	target:  int,
}

meet_all_body :: proc(arg: rawptr) {
	b := (^Barrier)(arg)
	barrier_arrive(&b.arrived, b.target)
}

// Sleeping helpers (> `SPIN` idle) wake cleanly when `spin == false`, and back-to-back calls flip `spin` back to `true`.
@(test)
sleep_wakeup_cascade_and_spin_toggle :: proc(t: ^testing.T) {
	util.deadline(t)
	pool: host.Pool
	testing.expect_value(t, host.pool_init(&pool, 8), nil)
	defer host.pool_destroy(&pool)

	// First call spawns all 7 helpers and waits for every one of them.
	b1 := Barrier{target = 8}
	run(&pool.runner, pool.runner.threads, meet_all_body, &b1)
	testing.expect_value(t, sync.atomic_load(&b1.arrived), 8)
	testing.expect(t, sync.atomic_load(&pool.spin))

	// Sleep past `SPIN` (200us) so every helper parks in `futex_wait`.
	time.sleep(2 * time.Millisecond)

	// Next call sets `spin == false` and must wake every sleeping helper.
	b2 := Barrier{target = 8}
	run(&pool.runner, pool.runner.threads, meet_all_body, &b2)
	testing.expect_value(t, sync.atomic_load(&b2.arrived), 8)
	testing.expect(t, !sync.atomic_load(&pool.spin))

	// Immediate back-to-back follow-up calls restore `spin == true`.
	// Retry in a tight loop so occasional OS/ASan scheduling jitter (> 200us) on loaded runners does not flake.
	restored := false
	for _ in 0 ..< 20 {
		b3 := Barrier{target = 8}
		run(&pool.runner, pool.runner.threads, meet_all_body, &b3)
		testing.expect_value(t, sync.atomic_load(&b3.arrived), 8)
		if sync.atomic_load(&pool.spin) {
			restored = true
			break
		}
	}
	testing.expect(t, restored, "expected back-to-back calls to restore pool.spin == true")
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
			b := Barrier{target = 6}
			run(&pool.runner, pool.runner.threads, meet_all_body, &b)
			testing.expect_value(t, sync.atomic_load(&b.arrived), 6)
		}
	}
}

Temp_Check :: struct {
	caller_id: int,
	arrived:   int,
	helper_p:  rawptr,
}

temp_check_task :: proc(arg: rawptr) {
	c := (^Temp_Check)(arg)
	if sync.current_thread_id() != c.caller_id {
		buf := make([]u8, 64, context.temp_allocator)
		buf[0] = 0x5A
		c.helper_p = raw_data(buf)
	}
	barrier_arrive(&c.arrived, 2)
}

// Helper threads clear `context.temp_allocator` after each task so temp allocations never accumulate across calls.
@(test)
helper_temp_allocator_is_freed_after_task :: proc(t: ^testing.T) {
	util.deadline(t)
	pool: host.Pool
	testing.expect_value(t, host.pool_init(&pool, 2), nil)
	defer host.pool_destroy(&pool)

	cid := sync.current_thread_id()
	first_p: rawptr
	for round in 0 ..< 8 {
		c := Temp_Check{caller_id = cid}
		run(&pool.runner, pool.runner.threads, temp_check_task, &c)
		testing.expect_value(t, sync.atomic_load(&c.arrived), 2)
		testing.expect(t, c.helper_p != nil)
		if round == 0 {
			first_p = c.helper_p
		} else {
			testing.expect_value(t, c.helper_p, first_p)
		}
	}
}

@(test)
effective_core_count_within_host_bounds :: proc(t: ^testing.T) {
	util.deadline(t)
	cores := host.effective_core_count()
	raw := max(os.get_processor_core_count(), 1)
	testing.expect(t, cores >= 1 && cores <= raw)
}
