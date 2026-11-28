package bench_harness

import "base:intrinsics"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"

// Prevents the compiler from dead-code-eliminating a benchmark result.
black_box :: #force_no_inline proc "contextless" (v: u64) -> u64 {
	x := v
	return intrinsics.volatile_load(&x)
}

// Runs `fn` with calibration (or fixed `STURY_BENCH_ITERS`), emitting one tab-separated
// `BENCH\t<name>\t<iters>\t<ns_total>\t<bytes_per_iter>\t<checksum>` line for the A/B runner.
run :: proc(name: string, bytes_per_iter: int, fn: proc() -> u64) {
	if !case_selected(name) {
		return
	}
	fixed_iters := lookup_fixed_iters(name)
	min_ms := env_int("STURY_BENCH_MIN_MS", 40)
	target_ns := i64(max(min_ms, 1)) * 1_000_000

	fn_slot := fn
	checksum := black_box(intrinsics.volatile_load(&fn_slot)())
	for _ in 0 ..< 3 {
		_ = black_box(intrinsics.volatile_load(&fn_slot)())
	}

	iters: int
	ns_total: i64
	if fixed_iters > 0 {
		iters = fixed_iters
		t0 := time.tick_now()
		acc: u64
		for _ in 0 ..< iters {
			f := intrinsics.volatile_load(&fn_slot)
			acc = acc * 31 + f()
		}
		_ = black_box(acc)
		ns_total = max(time.duration_nanoseconds(time.tick_since(t0)), 1)
	} else {
		batch := 1
		for {
			t0 := time.tick_now()
			acc: u64
			for _ in 0 ..< batch {
				f := intrinsics.volatile_load(&fn_slot)
				acc = acc * 31 + f()
			}
			_ = black_box(acc)
			dt := time.duration_nanoseconds(time.tick_since(t0))
			if dt >= target_ns || batch >= 1 << 28 {
				iters = batch
				ns_total = max(dt, 1)
				break
			}
			batch *= 4 if dt < target_ns / 8 else 2
		}
	}
	fmt.printf("BENCH\t%s\t%d\t%d\t%d\t%016x\n", name, iters, ns_total, bytes_per_iter, checksum)
}

// Runs `fn(data)` with calibration (or fixed `STURY_BENCH_ITERS`) and prints a structured result line.
run_with :: proc(name: string, bytes_per_iter: int, data: ^$D, fn: proc(^D) -> u64) {
	if !case_selected(name) {
		return
	}
	fixed_iters := lookup_fixed_iters(name)
	min_ms := env_int("STURY_BENCH_MIN_MS", 40)
	target_ns := i64(max(min_ms, 1)) * 1_000_000

	// Volatile pointer slot prevents LLVM from hoisting pure `fn(data)` out of the timing loop.
	data_slot := data
	checksum := black_box(fn(intrinsics.volatile_load(&data_slot)))
	for _ in 0 ..< 3 {
		_ = black_box(fn(intrinsics.volatile_load(&data_slot)))
	}

	iters: int
	ns_total: i64
	if fixed_iters > 0 {
		iters = fixed_iters
		t0 := time.tick_now()
		acc: u64
		for _ in 0 ..< iters {
			acc = acc * 31 + fn(intrinsics.volatile_load(&data_slot))
		}
		_ = black_box(acc)
		ns_total = max(time.duration_nanoseconds(time.tick_since(t0)), 1)
	} else {
		batch := 1
		for {
			t0 := time.tick_now()
			acc: u64
			for _ in 0 ..< batch {
				acc = acc * 31 + fn(intrinsics.volatile_load(&data_slot))
			}
			_ = black_box(acc)
			dt := time.duration_nanoseconds(time.tick_since(t0))
			if dt >= target_ns || batch >= 1 << 28 {
				iters = batch
				ns_total = max(dt, 1)
				break
			}
			batch *= 4 if dt < target_ns / 8 else 2
		}
	}
	fmt.printf("BENCH\t%s\t%d\t%d\t%d\t%016x\n", name, iters, ns_total, bytes_per_iter, checksum)
}

@(private = "file")
case_selected :: proc(name: string) -> bool {
	only, ok := os.lookup_env("STURY_BENCH_ONLY", context.temp_allocator)
	return !ok || len(only) == 0 || strings.contains(name, only)
}

// Parses either a plain integer (`STURY_BENCH_ITERS=4096`) or per-case map (`caseA=4096,caseB=65536`).
@(private = "file")
lookup_fixed_iters :: proc(name: string) -> int {
	val, ok := os.lookup_env("STURY_BENCH_ITERS", context.temp_allocator)
	if !ok || len(val) == 0 {
		return 0
	}
	if n, parsed := strconv.parse_int(val); parsed {
		return n
	}
	rest := val
	for entry in strings.split_iterator(&rest, ",") {
		eq := strings.index_byte(entry, '=')
		if eq <= 0 {
			continue
		}
		if entry[:eq] == name {
			if n, parsed := strconv.parse_int(entry[eq + 1:]); parsed {
				return n
			}
		}
	}
	return 0
}

@(private = "file")
env_int :: proc(key: string, fallback: int) -> int {
	val, ok := os.lookup_env(key, context.temp_allocator)
	if !ok || len(val) == 0 {
		return fallback
	}
	n, parsed := strconv.parse_int(val)
	return n if parsed else fallback
}
