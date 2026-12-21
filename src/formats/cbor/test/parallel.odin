package cbor_tests

import "base:runtime"
import "core:math/rand"
import "core:mem"
import "core:testing"
import "stury:formats/cbor"
import "stury:lib/core/tape"
import "stury:host"
import "stury:testkit"

// The build of a CBOR text on the threads of a runner.

// A build under `Budget.memory` runs on the runner's threads whatever the text holds: a tag, a repeated key under a
// policy past `.Default`, or neither.
@(test)
memory_budget_builds_on_the_runner :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	items := make([dynamic]u8, context.temp_allocator)
	append(&items, 0x9f)
	for k in 0 ..< 40 {
		append(&items, 0xa2, 0x61, 'a', u8(k % 20), 0x61, 'a', 0x01)
		append(&items, 0xc1, 0x1a, 0x00, 0x01, 0x02, 0x03)
	}
	append(&items, 0xff)
	testkit.parallel_expect_memory_budget_dispatches(t, cbor.reads(.Cbor), cbor.as(.Cbor), items[:], {
		{budget = {memory = 1 << 20}},
		{budget = {memory = 1 << 20}, dups = .First},
		{budget = {memory = 1 << 20}, dups = .All},
	})
}

// A text cut at every byte, with floats and simple values at the cuts, builds on many threads as on one: a chunk that
// ends inside the head of an item reads no byte past the text.
@(test)
builds_on_threads_agree_on_every_prefix :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	// The second ends in a simple value cut after its head, as a chunk of a text this short does.
	for text in ([]string {
			"a4 61 61 fb 3ff0000000000000 61 62 fa 3fc00000 61 63 f9 3c00 61 64 f8 20 a1 61 65 82 fb 3ff8000000000000 f8 21",
			"85 a0 82 d9d9f7 a3 40 1a00016053 60 6178 4263 62 a5 2a 198b4b 3835 198dd2 38b8 d9d9f7 82 c4 82 21 196ab3 1933 f8",
		}) {
		whole := testkit.hex(text)
		for n in 0 ..= len(whole) {
			for spec in cbor.Spec {
				r := testkit.serial_runner(17)
				if ok, _ := testkit.threads_agree(t, cbor.reads(spec), cbor.as(spec), whole[:n], {}, &r, "prefix"); !ok {
					return
				}
			}
		}
	}
}

// The thread counts of the thread law.
@(private = "file")
THREADS :: [?]int{1, 2, 3, 17, 70}

// The options a build on threads is checked under: the defaults, each repeated-key policy, budgets of depth, nodes,
// steps and memory, and a tolerance.
@(private = "file")
THREAD_OPTIONS := [?]cbor.Options{{}, {dups = .First}, {dups = .Refuse}, {budget = {depth = 3}}, {budget = {nodes = 12}}, {budget = {steps = 4}}, {tolerate = {.Invalid_Utf8}}}

// The options a build on threads is checked under a memory budget: the document of one thread or a refusal of the
// budget.
@(private = "file")
MEMORY_OPTIONS := [?]cbor.Options{{budget = {memory = 1 << 20}}, {budget = {memory = 1 << 20}, dups = .First}, {budget = {memory = 64}}}

// A build with a runner of every thread count of the law is the build on one thread, node for node, and refuses a
// text with the same error, over the texts read in pieces and random items and their mutations of every spec.
@(test)
builds_on_threads_agree :: proc(t: ^testing.T) {
	testkit.deadline(t)
	state: rand.Default_Random_State
	context.random_generator = testkit.seeded(t, &state, 0xcb1)
	defer free_all(context.temp_allocator)
	texts := make([dynamic][]u8, context.temp_allocator)
	for h in PIECE_HEX {
		append(&texts, testkit.hex(h))
	}
	{
		context.allocator = context.temp_allocator
		for _ in 0 ..< testkit.rounds(30) {
			src := random_item()
			append(&texts, src, testkit.mutate(src))
		}
	}
	threads := THREADS
	topts := THREAD_OPTIONS
	mopts := MEMORY_OPTIONS
	for spec in cbor.Spec {
		if !testkit.parallel_contract_suite(t, {cbor.reads(spec), cbor.as(spec), texts[:], threads[:], topts[:], mopts[:]}) {
			return
		}
	}
}

// A long text built on runners of every thread count of the law, in chunks that start inside every kind of container
// and of string, is the build on one thread and refuses a mutated text with its error.
@(test)
builds_on_long_texts_agree :: proc(t: ^testing.T) {
	testkit.deadline(t)
	state: rand.Default_Random_State
	context.random_generator = testkit.seeded(t, &state, 0xcb4)
	defer free_all(context.temp_allocator)
	texts := make([dynamic][]u8, context.temp_allocator)
	{
		context.allocator = context.temp_allocator
		for kind in 0 ..< 8 {
			src := long_text(kind, testkit.rounds(1500)) if kind < 5 else sorted_text(kind - 5, testkit.rounds(1500))
			append(&texts, src)
			for _ in 0 ..< 3 {
				append(&texts, testkit.mutate(src))
			}
		}
	}
	for text in texts {
		for spec in cbor.Spec {
			if ok, _, _ := testkit.parallel_threads_matrix(t, cbor.reads(spec), cbor.as(spec), text, {}, {2, 3, 5}, "long text"); !ok {
				return
			}
		}
	}
}

// A valid long text built on a runner is built in parts and not again on one thread, as the plan of a text it misreads
// has it: the blocks the build takes stay near those of a build on one thread, where a build made twice takes about
// twice as many.
@(test)
builds_on_a_runner_do_not_fall_back :: proc(t: ^testing.T) {
	testkit.deadline(t)
	state: rand.Default_Random_State
	context.random_generator = testkit.seeded(t, &state, 0xcb5)
	defer free_all(context.temp_allocator)
	texts := make([dynamic][]u8, context.temp_allocator)
	{
		context.allocator = context.temp_allocator
		for kind in 0 ..< 5 {
			append(&texts, long_text(kind, testkit.rounds(6000)))
		}
		for kind in 0 ..< 3 {
			append(&texts, sorted_text(kind, testkit.rounds(6000)))
		}
	}
	for text, k in texts {
		spec := cbor.Spec.Cbor if k < 5 else .Length_First if k == 7 else .Deterministic
		testkit.parallel_expect_no_fallback_alloc(t, cbor.reads(spec), cbor.as(spec), text)
	}
}

// The bytes of the long text of `builds_on_pools_agree`, enough for parts on every thread count of the law.
@(private = "file")
POOL_TEXT :: 1 << 20

// A long indefinite array of the texts read in pieces and of random items each spec reads, built on pools of every
// thread count of the law, is the build on one thread, under the defaults and a repeated-key policy, and under a memory
// budget the document of one thread or a refusal.
@(test)
builds_on_pools_agree :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	state: rand.Default_Random_State
	context.random_generator = testkit.seeded(t, &state, 0xcb3)
	b := make([dynamic]u8)
	defer delete(b)
	append(&b, 0x9f)
	for k := 0; len(b) < POOL_TEXT; k += 1 {
		append(&b, ..testkit.hex(PIECE_HEX[k % 5]))
		item := random_item()
		if cbor.validate(item) == nil {
			append(&b, ..item)
		}
		delete(item)
		free_all(context.temp_allocator)
	}
	append(&b, 0xff)
	options := [?]cbor.Options{{}, {dups = .First}}
	pools: [len(THREADS)]host.Pool
	for threads, i in THREADS {
		host.pool_init(&pools[i], threads)
	}
	defer for &pool in pools {
		host.pool_destroy(&pool)
	}
	for spec in cbor.Spec {
		for opts, oi in options {
			want, werr := cbor.build(b[:], spec, opts)
			defer tape.destroy(&want)
			for &pool in pools {
				if !testkit.threads_agree_against(t, cbor.reads(spec), cbor.as(spec), b[:], opts, &pool.runner, want, werr, "long") {
					return
				}
				if oi == 0 {
					for memory in ([]u64{1 << 30, u64(len(b))}) {
						if !testkit.threads_fit_against(t, cbor.reads(spec), cbor.as(spec), b[:], {budget = {memory = memory}}, &pool.runner, want, werr, "long memory") {
							return
						}
					}
				}
			}
		}
	}
}

@(private = "file")
Cbor_Item :: struct {
	id:   i64    `cbor:"id"`,
	name: string `cbor:"name"`,
	ok:   bool   `cbor:"ok"`,
}

@(private = "file")
make_large_cbor_array :: proc(count: int, allocator := context.allocator) -> []u8 {
	// Marshal an array of `count` structs (~600 KiB for 18000 items) so it exceeds `PARALLEL_FROM`.
	items := make([]Cbor_Item, count, context.temp_allocator)
	for &it, i in items {
		it = {id = i64(i), name = "item-payload-value-0123456789", ok = i % 2 == 0}
	}
	out, err := cbor.marshal(&items, .Cbor, allocator = allocator)
	assert(err == nil)
	return out
}

@(test)
parallel_cbor_validate_and_typed :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := make_large_cbor_array(14000)
	defer delete(src)

	// Reuse one set of thread pools across all parallel validate, fault, and typed checks.
	WORKERS :: [?]int{1, 2, 4, 18}
	workers := WORKERS
	pools: [len(WORKERS)]host.Pool
	for w, i in workers {
		_ = host.pool_init(&pools[i], w)
	}
	defer for &p in pools {
		host.pool_destroy(&p)
	}

	// Parallel validate across specs and thread counts
	for spec in cbor.Spec {
		want := cbor.validate(src, spec)
		for &pool, i in pools {
			got := cbor.validate(src, spec, {runner = &pool.runner})
			testing.expectf(t, got == want, "%v w=%d validate: got=%v want=%v", spec, workers[i], got, want)
		}
	}

	// Faulty CBOR validate matches serial
	bad := make([]u8, len(src))
	defer delete(bad)
	copy(bad, src)
	bad[len(bad) / 2] = 0xff // unexpected break
	want_bad := cbor.validate(bad, .Cbor)
	pool := &pools[2]
	got_bad := cbor.validate(bad, .Cbor, {runner = &pool.runner})
	testing.expectf(t, got_bad == want_bad && want_bad != nil, "cbor bad validate: got=%v want=%v", got_bad, want_bad)

	// Parallel typed unmarshal (arena, heap, tracking)
	va_ref: mem.Dynamic_Arena
	mem.dynamic_arena_init(&va_ref)
	defer mem.dynamic_arena_destroy(&va_ref)
	want_items: []Cbor_Item
	testing.expect(t, cbor.unmarshal(src, &want_items, .Cbor, allocator = mem.dynamic_arena_allocator(&va_ref)) == nil)
	testing.expectf(t, len(want_items) == 14000, "cbor want len=%d", len(want_items))

	for &p, i in pools {
		for borrow in ([]bool{false, true}) {
			va: mem.Dynamic_Arena
			mem.dynamic_arena_init(&va)
			defer mem.dynamic_arena_destroy(&va)
			got: []Cbor_Item
			err := cbor.unmarshal(src, &got, .Cbor, {borrow_strings = borrow}, {runner = &p.runner}, mem.dynamic_arena_allocator(&va))
			testing.expectf(t, err == nil && len(got) == len(want_items), "cbor w=%d borrow=%v err=%v len=%d", workers[i], borrow, err, len(got))
			for j in 0 ..< min(len(got), len(want_items)) {
				if got[j] != want_items[j] {
					testing.expectf(t, false, "cbor w=%d item[%d]: %v vs %v", workers[i], j, got[j], want_items[j])
					break
				}
			}
		}
	}

	// Heap (`.Direct`) + Tracking_Allocator
	heap := runtime.heap_allocator()
	hgot: []Cbor_Item
	testing.expect(t, cbor.unmarshal(src, &hgot, .Cbor, {borrow_strings = false}, {runner = &pool.runner}, heap) == nil)
	for it in hgot {
		delete(it.name, heap)
	}
	delete(hgot, heap)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, heap)
	defer mem.tracking_allocator_destroy(&track)
	ta := mem.tracking_allocator(&track)
	tgot: []Cbor_Item
	testing.expect(t, cbor.unmarshal(src, &tgot, .Cbor, {borrow_strings = false}, {runner = &pool.runner}, ta) == nil)
	for it in tgot {
		delete(it.name, ta)
	}
	delete(tgot, ta)
	testing.expectf(t, len(track.allocation_map) == 0 && len(track.bad_free_array) == 0, "cbor tracking leaks=%d", len(track.allocation_map))

	// Parallel typed unmarshal on an arena must complete on the runner without aborting and falling back to serial.
	va_one, va_par: testkit.Counting_Arena
	testkit.counting_arena_init(&va_one)
	testkit.counting_arena_init(&va_par)
	defer testkit.counting_arena_destroy(&va_one)
	defer testkit.counting_arena_destroy(&va_par)
	sgot, pgot: []Cbor_Item
	testing.expect(t, cbor.unmarshal(src, &sgot, .Cbor, {borrow_strings = false}, {}, testkit.counting_arena_allocator(&va_one)) == nil)
	u_calls := 0
	u_runner := testkit.counting_runner(4, &u_calls)
	testing.expect(t, cbor.unmarshal(src, &pgot, .Cbor, {borrow_strings = false}, {runner = &u_runner}, testkit.counting_arena_allocator(&va_par)) == nil)
	testing.expect_value(t, len(pgot), len(sgot))
	par_used, one_used := va_par.used, va_one.used
	testing.expectf(t, u_calls >= 2 && par_used > 0 && par_used * 10 < one_used * 18,
		"cbor parallel typed fell back to serial: calls=%d par_used=%d one_used=%d", u_calls, par_used, one_used)

	// M7: Budget.memory respected by `cbor.unmarshal` parallel plan_parts and matches serial behavior.
	for lim in ([]u64{1024, 64 << 10, 64 << 20}) {
		va_s, va_p: mem.Dynamic_Arena
		mem.dynamic_arena_init(&va_s)
		mem.dynamic_arena_init(&va_p)
		defer mem.dynamic_arena_destroy(&va_s)
		defer mem.dynamic_arena_destroy(&va_p)
		s_got, p_got: []Cbor_Item
		serr := cbor.unmarshal(src, &s_got, .Cbor, {}, {budget = {memory = lim}}, mem.dynamic_arena_allocator(&va_s))
		perr := cbor.unmarshal(src, &p_got, .Cbor, {}, {budget = {memory = lim}, runner = &pool.runner}, mem.dynamic_arena_allocator(&va_p))
		testing.expectf(t, perr == serr, "cbor budget %d: perr=%v serr=%v", lim, perr, serr)
	}

	// Strict `.Preferred` parallel unmarshal rejects indefinite (0x9f) and overlong definite (0x9b) root arrays.
	{
		indef := make([dynamic]u8, context.allocator)
		defer delete(indef)
		append(&indef, 0x9f)
		append(&indef, ..src[3:]) // strip 3-byte `99 36 b0` head (14000 items)
		append(&indef, 0xff)
		va1, va2: mem.Dynamic_Arena
		mem.dynamic_arena_init(&va1); defer mem.dynamic_arena_destroy(&va1)
		mem.dynamic_arena_init(&va2); defer mem.dynamic_arena_destroy(&va2)
		s1, p1: []Cbor_Item
		se1 := cbor.unmarshal(indef[:], &s1, .Preferred, {}, {}, mem.dynamic_arena_allocator(&va1))
		pe1 := cbor.unmarshal(indef[:], &p1, .Preferred, {}, {runner = &pool.runner}, mem.dynamic_arena_allocator(&va2))
		testing.expectf(t, se1 != nil && pe1 == se1, "preferred indef root: pe=%v se=%v", pe1, se1)

		overlong := make([dynamic]u8, context.allocator)
		defer delete(overlong)
		append(&overlong, 0x9b, 0, 0, 0, 0, 0, 0, 0x36, 0xb0) // 14000 encoded in 8 bytes instead of 2
		append(&overlong, ..src[3:])
		va3, va4: mem.Dynamic_Arena
		mem.dynamic_arena_init(&va3); defer mem.dynamic_arena_destroy(&va3)
		mem.dynamic_arena_init(&va4); defer mem.dynamic_arena_destroy(&va4)
		s2, p2: []Cbor_Item
		se2 := cbor.unmarshal(overlong[:], &s2, .Preferred, {}, {}, mem.dynamic_arena_allocator(&va3))
		pe2 := cbor.unmarshal(overlong[:], &p2, .Preferred, {}, {runner = &pool.runner}, mem.dynamic_arena_allocator(&va4))
		testing.expectf(t, se2 != nil && pe2 == se2, "preferred overlong root: pe=%v se=%v", pe2, se2)
	}
}
