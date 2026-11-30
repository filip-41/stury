package bench_harness

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"

// Prevents the compiler from dead-code-eliminating a benchmark result.
black_box :: #force_no_inline proc "contextless" (v: u64) -> u64 {
	x := v
	return intrinsics.volatile_load(&x)
}

// Runs `fn` as one case. See `run_with`.
run :: proc(name: string, bytes_per_iter: int, fn: proc() -> u64) {
	fn_slot := fn
	run_with(name, bytes_per_iter, &fn_slot, call_plain)
}

// Runs `fn(data)` with calibration (or fixed `STURY_BENCH_ITERS`) and prints one line for the A/B runner:
// `BENCH\t<name>\t<iters>\t<ns_total>\t<bytes_per_iter>\t<checksum>` then `key=value` fields: `ctrl_ns` and
// `score` (the built-in control's time, and the case's time over it), `insns` and `cycles` (counted over the timed
// loop, absent where the platform gives none), `mem_peak` and `mem_allocs` (bytes and allocations through
// `context.allocator` in one tracked call). `parity`, when given, is called once and its text printed as
// `PARITY\t<name>\t<text>`, so the runner compares results across sides by value (enum names, not ordinals).
run_with :: proc(name: string, bytes_per_iter: int, data: ^$D, fn: proc(^D) -> u64, parity: proc(^D) -> string = nil) {
	if !selected(name) {
		return
	}
	// Volatile pointer slot prevents LLVM from hoisting pure `fn(data)` out of the timing loop.
	data_slot := data

	checksum := black_box(fn(intrinsics.volatile_load(&data_slot)))
	for _ in 0 ..< 3 {
		_ = black_box(fn(intrinsics.volatile_load(&data_slot)))
	}

	iters := lookup_fixed_iters(name)
	if iters <= 0 {
		target_ns := i64(max(env_int("STURY_BENCH_MIN_MS", 40), 1)) * 1_000_000
		iters = 1
		for {
			dt := timed_loop(data_slot, fn, iters)
			if dt >= target_ns || iters >= 1 << 28 {
				break
			}
			iters *= 4 if dt < target_ns / 8 else 2
		}
	}

	// The timed loop runs in slices, each after a slice of the control. The score is the median over slices of the
	// case's time over the control's, so a burst of load that hits a few slices does not move it.
	slice_iters := max(iters / SLICES, 1)
	iters = slice_iters * SLICES
	ns_total, ctrl_ns: i64
	insns, cycles: u64
	have_counters := true
	scores: [SLICES]f64
	for &score in scores {
		ctrl := control_ns()
		c0, ok0 := counters_read()
		dt := timed_loop(data_slot, fn, slice_iters)
		c1, ok1 := counters_read()
		have_counters = have_counters && ok0 && ok1
		insns += c1.instructions - c0.instructions
		cycles += c1.cycles - c0.cycles
		ns_total += dt
		ctrl_ns += ctrl
		score = f64(dt) / f64(ctrl)
	}
	slice.sort(scores[:])
	score := (scores[SLICES / 2 - 1] + scores[SLICES / 2]) / 2

	// One more call under a tracking allocator counts the case's allocations. It comes after the timed loop, and the
	// tracker is never freed, because a case may keep `context.allocator` in its data and free through it later.
	tracker := new(mem.Tracking_Allocator)
	mem.tracking_allocator_init(tracker, context.allocator)
	tracker.bad_free_callback = free_untracked
	{
		context.allocator = mem.tracking_allocator(tracker)
		_ = black_box(fn(intrinsics.volatile_load(&data_slot)))
	}
	mem_peak, mem_allocs := tracker.peak_memory_allocated, tracker.total_allocation_count

	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "BENCH\t%s\t%d\t%d\t%d\t%016x\tctrl_ns=%d\tscore=%.6f", name, iters, ns_total, bytes_per_iter, checksum, ctrl_ns, score)
	if have_counters {
		fmt.sbprintf(&b, "\tinsns=%d\tcycles=%d", insns, cycles)
	}
	fmt.sbprintf(&b, "\tmem_peak=%d\tmem_allocs=%d\n", mem_peak, mem_allocs)
	os.write_string(os.stdout, strings.to_string(b))
	if parity != nil {
		text := parity(data)
		escaped, _ := strings.replace_all(text, "\n", "\\n", context.temp_allocator)
		fmt.printf("PARITY\t%s\t%s\n", name, escaped)
	}
}

// Reports whether `STURY_BENCH_ONLY` selects any of `names`: no filter, or one of its comma-separated entries equals
// a name or matches it as a glob (`*`, `?`, `[...]`). A probe guards a case's setup with it, so `--only` builds the
// data of the selected cases alone.
selected :: proc(names: ..string) -> bool {
	only, ok := os.lookup_env("STURY_BENCH_ONLY", context.temp_allocator)
	if !ok || len(only) == 0 {
		return true
	}
	for name in names {
		rest := only
		for entry in strings.split_iterator(&rest, ",") {
			if entry == name {
				return true
			}
			if matched, _ := os.match(entry, name); matched {
				return true
			}
		}
	}
	return false
}

// Frees what the case allocated before the tracked call, which the tracker never saw.
@(private = "file")
free_untracked :: proc(t: ^mem.Tracking_Allocator, memory: rawptr, location: runtime.Source_Code_Location) {
	_, _ = t.backing.procedure(t.backing.data, .Free, 0, 0, memory, 0, location)
}

@(private = "file")
call_plain :: proc(fn: ^proc() -> u64) -> u64 {
	return fn^()
}

@(private = "file")
timed_loop :: proc(data_slot: ^$D, fn: proc(^D) -> u64, iters: int) -> i64 {
	slot := data_slot
	t0 := time.tick_now()
	acc: u64
	for _ in 0 ..< iters {
		acc = acc * 31 + fn(intrinsics.volatile_load(&slot))
	}
	_ = black_box(acc)
	return max(time.duration_nanoseconds(time.tick_since(t0)), 1)
}

CONTROL_WORDS :: 4096
CONTROL_PASSES :: 16
SLICES :: 8

// The built-in control: fixed integer and memory work whose time tracks the machine's speed at the moment, so a
// case scored over it holds at any load. Its work never depends on the probe or the tree.
@(private = "file")
control_ns :: proc() -> i64 {
	@(static) words: [CONTROL_WORDS]u64
	t0 := time.tick_now()
	_ = black_box(control_work(&words))
	return max(time.duration_nanoseconds(time.tick_since(t0)), 1)
}

@(private = "file")
control_work :: #force_no_inline proc "contextless" (words: ^[CONTROL_WORDS]u64) -> u64 {
	x := u64(0x9E37_79B9_7F4A_7C15)
	for _ in 0 ..< CONTROL_PASSES {
		for i in 0 ..< CONTROL_WORDS {
			x ~= x << 13
			x ~= x >> 7
			x ~= x << 17
			j := int(x & (CONTROL_WORDS - 1))
			words[i] += x
			x += intrinsics.volatile_load(&words[j])
		}
	}
	return x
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
