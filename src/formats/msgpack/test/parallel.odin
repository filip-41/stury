package msgpack_tests

import "core:math/rand"
import "core:mem"
import "core:mem/virtual"
import "core:testing"
import "stury:host"
import "stury:lib/core/tape"
import "stury:formats/msgpack"
import "stury:testkit"

// Multi-threaded runner tests for `validate`, `build`, and parallel root-array `unmarshal`.

@(test)
memory_budget_builds_on_the_runner :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	items := make([dynamic]u8, context.temp_allocator)
	put_array_head(&items, 80)
	for k in 0 ..< 40 {
		append(&items, 0x82, 0xa1, 'a', u8(k % 20), 0xa1, 'a', 0x01)
		append(&items, 0xd6, 0xff, 0x00, 0x01, 0x02, 0x03)
	}
	for opts in ([]msgpack.Options{{budget = {memory = 1 << 20}}, {budget = {memory = 1 << 20}, dups = .First}, {budget = {memory = 1 << 20}, dups = .All}}) {
		calls := 0
		runner := testkit.counting_runner(3, &calls)
		wide := opts
		wide.runner = &runner
		doc, err := msgpack.build(items[:], .Msgpack, wide)
		defer msgpack.destroy(&doc)
		testing.expectf(t, err == nil && calls > 0, "%v: %v, %d runner calls", opts.dups, err, calls)
	}
}

@(private = "file")
THREADS :: [?]int{1, 2, 3, 17, 70}

@(private = "file")
THREAD_OPTIONS := [?]msgpack.Options{{}, {dups = .First}, {dups = .Refuse}, {budget = {depth = 3}}, {budget = {nodes = 12}}, {budget = {steps = 4}}, {tolerate = {.Invalid_Utf8}}}

@(private = "file")
MEMORY_OPTIONS := [?]msgpack.Options{{budget = {memory = 1 << 20}}, {budget = {memory = 1 << 20}, dups = .First}, {budget = {memory = 64}}}

@(test)
builds_on_threads_agree :: proc(t: ^testing.T) {
	testkit.deadline(t)
	state: rand.Default_Random_State
	context.random_generator = testkit.seeded(t, &state, 0x99b1)
	defer free_all(context.temp_allocator)
	texts := make([dynamic][]u8, context.temp_allocator)
	for h in PIECE_HEX {
		append(&texts, testkit.hex(h))
	}
	{
		context.allocator = context.temp_allocator
		for _ in 0 ..< testkit.rounds(25) {
			src := random_item()
			append(&texts, src, testkit.mutate(src))
		}
	}
	for text in texts {
		for spec in msgpack.Spec {
			for opts in THREAD_OPTIONS {
				want, werr := msgpack.build(text, spec, opts)
				defer msgpack.destroy(&want)
				for threads in THREADS {
					r := testkit.serial_runner(threads)
					if !testkit.threads_agree_against(t, msgpack.reads(spec), msgpack.as(spec), text, opts, &r, want, werr, "text") {
						return
					}
				}
			}
			for opts in MEMORY_OPTIONS {
				free := opts
				free.budget.memory = 0
				want, werr := msgpack.build(text, spec, free)
				defer msgpack.destroy(&want)
				for threads in THREADS {
					r := testkit.serial_runner(threads)
					if !testkit.threads_fit_against(t, msgpack.reads(spec), msgpack.as(spec), text, opts, &r, want, werr, "memory") {
						return
					}
				}
			}
		}
	}
}

@(test)
builds_on_long_texts_and_pools_agree :: proc(t: ^testing.T) {
	testkit.deadline(t)
	state: rand.Default_Random_State
	context.random_generator = testkit.seeded(t, &state, 0x99b2)
	defer free_all(context.temp_allocator)
	for kind in 0 ..< 4 {
		src := long_text(kind, testkit.rounds(800))
		defer delete(src)
		for spec in msgpack.Spec {
			want, werr := msgpack.build(src, spec)
			defer msgpack.destroy(&want)
			for threads in ([]int{2, 3, 5}) {
				r := testkit.serial_runner(threads)
				if !testkit.threads_agree_against(t, msgpack.reads(spec), msgpack.as(spec), src, {}, &r, want, werr, "long text") {
					return
				}
			}
		}
	}

	// Parallel root array unmarshal on a real OS thread pool vs serial unmarshal.
	Row :: struct {
		id:   i64,
		name: string,
	}
	rows := make([]Row, 400, context.temp_allocator)
	for &row, i in rows {
		row = {i64(i), "row"}
	}
	encoded, merr := msgpack.marshal(&rows, .Compact, allocator = context.temp_allocator)
	testing.expect_value(t, merr, nil)

	pool: host.Pool
	host.pool_init(&pool, 4)
	defer host.pool_destroy(&pool)

	serial_out: []Row
	testing.expect_value(t, msgpack.unmarshal(encoded, &serial_out, .Compact, allocator = context.temp_allocator), nil)

	par_out: []Row
	testing.expect_value(t, msgpack.unmarshal(encoded, &par_out, .Compact, opts = {runner = &pool.runner}, allocator = context.temp_allocator), nil)
	testing.expect_value(t, len(par_out), len(serial_out))
	for i in 0 ..< len(serial_out) {
		testing.expect(t, par_out[i].id == serial_out[i].id && par_out[i].name == serial_out[i].name)
	}

	// Large array above parallel threshold: parallel typed unmarshal on an arena must complete without falling back to serial.
	big_rows := make([]Row, 30_000, context.temp_allocator)
	for &row, i in big_rows {
		row = {i64(i), "row-item"}
	}
	big_encoded, bmerr := msgpack.marshal(&big_rows, .Compact, allocator = context.temp_allocator)
	testing.expect_value(t, bmerr, nil)
	testing.expect(t, len(big_encoded) >= 1 << 19)

	va_one, va_par: virtual.Arena
	_ = virtual.arena_init_growing(&va_one)
	_ = virtual.arena_init_growing(&va_par)
	defer virtual.arena_destroy(&va_one)
	defer virtual.arena_destroy(&va_par)
	u_serial, u_par: []Row
	testing.expect_value(t, msgpack.unmarshal(big_encoded, &u_serial, .Compact, {borrow_strings = false}, {}, virtual.arena_allocator(&va_one)), nil)
	u_calls := 0
	u_runner := testkit.counting_runner(4, &u_calls)
	testing.expect_value(t, msgpack.unmarshal(big_encoded, &u_par, .Compact, {borrow_strings = false}, {runner = &u_runner}, virtual.arena_allocator(&va_par)), nil)
	testing.expect_value(t, len(u_par), len(big_rows))
	par_used, one_used := virtual.arena_total_used(&va_par), virtual.arena_total_used(&va_one)
	testing.expectf(t, u_calls >= 2 && par_used > 0 && par_used * 10 < one_used * 18,
		"msgpack parallel typed fell back to serial: calls=%d par_used=%d one_used=%d",
		u_calls, par_used, one_used)

	// Verify pool parallel build agrees on multi-megabyte array.
	big := make([dynamic]u8)
	defer delete(big)
	count := u32(80_000)
	put_array_head(&big, count)
	for i in u32(0) ..< count {
		append(&big, u8(i & 0x7f))
	}
	doc, berr := msgpack.build(big[:], .Compact, {runner = &pool.runner})
	defer msgpack.destroy(&doc)
	testing.expect_value(t, berr, nil)
	testing.expect_value(t, len(doc.nodes), int(count) + 1)

	// Measure memory does not double by falling back when parallel plan succeeds.
	track_one, track_par: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track_one, context.allocator)
	defer mem.tracking_allocator_destroy(&track_one)
	d1, e1 := msgpack.build(big[:], .Compact, {}, mem.tracking_allocator(&track_one))
	msgpack.destroy(&d1)
	testing.expect_value(t, e1, nil)

	mem.tracking_allocator_init(&track_par, context.allocator)
	defer mem.tracking_allocator_destroy(&track_par)
	r := testkit.serial_runner(3)
	dp, ep := msgpack.build(big[:], .Compact, {runner = &r}, mem.tracking_allocator(&track_par))
	msgpack.destroy(&dp)
	testing.expect_value(t, ep, nil)
	testing.expect(t, track_par.total_memory_allocated > 0 && track_par.total_memory_allocated * 10 < track_one.total_memory_allocated * 18)

	// Single-pass parallel `validate` agrees with serial across valid, straddling-map, compact, depth-budget,
	// tolerated invalid UTF-8, and fault-mutated >256 KiB payloads.
	par_buf := make([dynamic]u8, context.temp_allocator)
	N_OBJS :: 12_000
	append(&par_buf, 0x81, 0xa4, 'l', 'o', 'g', 's', 0xdc, u8(N_OBJS >> 8), u8(N_OBJS & 0xff))
	for i in 0 ..< N_OBJS {
		append(&par_buf, 0x83, 0xa2, 'i', 'd', 0xcd, u8(i >> 8), u8(i & 0xff))
		append(&par_buf, 0xa3, 'm', 's', 'g', 0xac, 'h', 'e', 'l', 'l', 'o', '-', 0xc3, 0xa9, '-', '0', '1', '2')
		append(&par_buf, 0xa2, 't', 's', 0xd6, 0xff, 0x65, 0x53, 0xf1, u8(i & 0xff))
	}
	testing.expect(t, len(par_buf) > 256 * 1024)
	for spec in msgpack.Spec {
		serial_err := msgpack.validate(par_buf[:], spec)
		par_err := msgpack.validate(par_buf[:], spec, {runner = &pool.runner})
		testing.expect_value(t, par_err, serial_err)
		// Depth limit exceeded (needs depth 3: root map -> logs array -> entry map) must match serial.
		testing.expect_value(t, msgpack.validate(par_buf[:], spec, {budget = {depth = 2}, runner = &pool.runner}), msgpack.validate(par_buf[:], spec, {budget = {depth = 2}}))
	}
	// Mutate mid-payload UTF-8 byte -> rejected in strict mode, accepted with `.Invalid_Utf8` tolerance.
	bad_utf8 := make([]u8, len(par_buf), context.temp_allocator)
	copy(bad_utf8, par_buf[:])
	mid := len(bad_utf8) / 2
	for k := mid; k < len(bad_utf8) - 2; k += 1 {
		if bad_utf8[k] == 0xc3 && bad_utf8[k + 1] == 0xa9 {
			bad_utf8[k] = 0xff
			break
		}
	}
	testing.expect_value(t, msgpack.validate(bad_utf8, .Msgpack, {runner = &pool.runner}), msgpack.validate(bad_utf8, .Msgpack))
	testing.expect_value(t, msgpack.validate(bad_utf8, .Msgpack, {tolerate = {.Invalid_Utf8}, runner = &pool.runner}), nil)

	// Concatenated multi-item stream with small `limit = 64` batches must agree between serial and 4-thread pool.
	stream := make([dynamic]u8, context.temp_allocator)
	N_STREAM :: 10_000
	for i in 0 ..< N_STREAM {
		append(&stream, 0x82, 0xa2, 'i', 'd', 0xcd, u8(i >> 8), u8(i & 0xff), 0xa4, 'n', 'a', 'm', 'e', 0xa6, 'i', 't', 'e', 'm', '0', '1')
	}
	r_ser := msgpack.records_open(stream[:], .Concatenated, .Msgpack)
	defer tape.destroy_records(&r_ser)
	r_par := msgpack.records_open(stream[:], .Concatenated, .Msgpack, {runner = &pool.runner})
	defer tape.destroy_records(&r_par)
	o_ser, o_par: [64]msgpack.Record
	a_ser, a_par: [64]msgpack.Span_Answer
	total_ser, total_par := 0, 0
	for {
		ns := msgpack.records_find(&r_ser, nil, o_ser[:], a_ser[:])
		np := msgpack.records_find(&r_par, nil, o_par[:], a_par[:])
		testing.expect_value(t, np, ns)
		if ns == 0 { break }
		for k in 0 ..< ns {
			testing.expect(t, o_par[k] == o_ser[k] && a_par[k] == a_ser[k])
		}
		total_ser += ns
		total_par += np
	}
	testing.expect_value(t, r_ser.err, nil)
	testing.expect_value(t, r_par.err, nil)
	testing.expect_value(t, total_ser, N_STREAM)
	testing.expect_value(t, total_par, N_STREAM)
}
