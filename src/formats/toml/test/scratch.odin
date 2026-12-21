// Tests of `Options.scratch` on TOML build, typed reads and records: the default heap scratch, the opt-out that keeps
// the tree in the caller's allocator, arena peaks, and shared `Budget.memory` enforcement in both modes.
package toml_tests

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:testkit"
import "stury:formats/toml"

@(private = "file")
Scratch_Row :: struct {
	name:  string,
	value: i64,
	tag:   string,
}

@(private = "file")
Scratch_Doc :: struct {
	rows: []Scratch_Row,
}

@(private = "file")
scratch_sample :: proc(count: int, allocator: runtime.Allocator) -> []u8 {
	b: strings.Builder
	strings.builder_init(&b, allocator)
	for i in 0 ..< count {
		fmt.sbprintf(&b, "[[rows]]\nname = \"row-%04d-payload\"\nvalue = %d\ntag = \"tag-%04d\"\n", i, i * 17, i)
	}
	return transmute([]u8)strings.to_string(b)
}

// With no `Options.scratch` set, the TOML table tree comes from the default heap, so the caller's allocator sees only
// the result. With the caller's allocator passed as `scratch`, the tree comes from it (seen by a tracking allocator,
// kept in an arena). A scratch allocator frees every block before the read returns.
@(test)
scratch_moves_toml_tree_out_of_arena :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := scratch_sample(400, context.allocator)
	defer delete(src)

	// 1. Opt-out (the caller's allocator as scratch): the tracking allocator sees the tree (peak > final live). Default:
	// it sees less, as the tree comes from the heap. Zero leaks in both.
	{
		kept: mem.Tracking_Allocator
		mem.tracking_allocator_init(&kept, context.allocator)
		defer mem.tracking_allocator_destroy(&kept)
		doc, err := toml.build(src, opts = {scratch = mem.tracking_allocator(&kept)}, allocator = mem.tracking_allocator(&kept))
		expect_nil(t, err)
		testing.expect(t, kept.peak_memory_allocated > kept.current_memory_allocated)
		tape.destroy(&doc)
		testing.expect_value(t, len(kept.allocation_map), 0)
		testing.expect_value(t, len(kept.bad_free_array), 0)

		heaped: mem.Tracking_Allocator
		mem.tracking_allocator_init(&heaped, context.allocator)
		defer mem.tracking_allocator_destroy(&heaped)
		doc2, err2 := toml.build(src, allocator = mem.tracking_allocator(&heaped))
		expect_nil(t, err2)
		testing.expectf(t, heaped.peak_memory_allocated < kept.peak_memory_allocated, "default peak %d should be under the opt-out's %d", heaped.peak_memory_allocated, kept.peak_memory_allocated)
		tape.destroy(&doc2)
		testing.expect_value(t, len(heaped.allocation_map), 0)
		testing.expect_value(t, len(heaped.bad_free_array), 0)
	}

	// 2. Arena build: a heap scratch sharply lowers arena peak against the opt-out, and frees all scratch blocks.
	arena_no_scratch: testkit.Counting_Arena
	testkit.counting_arena_init(&arena_no_scratch)
	defer testkit.counting_arena_destroy(&arena_no_scratch)
	doc_plain, err_plain := toml.build(src, opts = {scratch = testkit.counting_arena_allocator(&arena_no_scratch)}, allocator = testkit.counting_arena_allocator(&arena_no_scratch))
	expect_nil(t, err_plain)
	peak_plain := arena_no_scratch.used

	arena_with_scratch: testkit.Counting_Arena
	testkit.counting_arena_init(&arena_with_scratch)
	defer testkit.counting_arena_destroy(&arena_with_scratch)
	scratch_track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&scratch_track, context.allocator)
	defer mem.tracking_allocator_destroy(&scratch_track)
	scratch_alloc := mem.tracking_allocator(&scratch_track)

	doc_scratch, err_scratch := toml.build(src, opts = {scratch = scratch_alloc}, allocator = testkit.counting_arena_allocator(&arena_with_scratch))
	expect_nil(t, err_scratch)
	peak_scratch := arena_with_scratch.used
	testing.expect_value(t, len(doc_scratch.nodes), len(doc_plain.nodes))
	testing.expectf(t, peak_scratch * 2 < peak_plain, "expected arena peak with scratch (%d) < half of plain (%d)", peak_scratch, peak_plain)
	testing.expect(t, scratch_track.peak_memory_allocated > 0)
	testing.expect_value(t, len(scratch_track.allocation_map), 0)
	testing.expect_value(t, len(scratch_track.bad_free_array), 0)

	// 3. Typed unmarshal into an arena: a heap scratch lowers arena peak against the opt-out (borrowed & copied) with
	// zero scratch leaks.
	for borrow in ([]bool{true, false}) {
		a_plain: testkit.Counting_Arena
		testkit.counting_arena_init(&a_plain)
		defer testkit.counting_arena_destroy(&a_plain)
		out_plain: Scratch_Doc
		expect_nil(t, toml.unmarshal(src, &out_plain, read = {borrow_strings = borrow}, opts = {scratch = testkit.counting_arena_allocator(&a_plain)}, allocator = testkit.counting_arena_allocator(&a_plain)))

		a_sc: testkit.Counting_Arena
		testkit.counting_arena_init(&a_sc)
		defer testkit.counting_arena_destroy(&a_sc)
		st: mem.Tracking_Allocator
		mem.tracking_allocator_init(&st, context.allocator)
		defer mem.tracking_allocator_destroy(&st)
		out_sc: Scratch_Doc
		expect_nil(t, toml.unmarshal(src, &out_sc, read = {borrow_strings = borrow}, opts = {scratch = mem.tracking_allocator(&st)}, allocator = testkit.counting_arena_allocator(&a_sc)))
		testing.expect_value(t, len(out_sc.rows), len(out_plain.rows))
		testing.expect_value(t, out_sc.rows[399].value, i64(399 * 17))
		sc_used, plain_used := a_sc.used, a_plain.used
		testing.expectf(t, sc_used < plain_used, "typed borrow=%v: scratch arena %d should be < plain %d", borrow, sc_used, plain_used)
		testing.expect(t, st.peak_memory_allocated > 0)
		testing.expect_value(t, len(st.allocation_map), 0)
		testing.expect_value(t, len(st.bad_free_array), 0)
	}

	// 4. Records (.Members) take their held tree from `Options.scratch` and free it on destroy.
	{
		st: mem.Tracking_Allocator
		mem.tracking_allocator_init(&st, context.allocator)
		defer mem.tracking_allocator_destroy(&st)
		r := toml.records_open(src, .Members, opts = {scratch = mem.tracking_allocator(&st)})
		out: [4]tape.Record
		testing.expect_value(t, toml.records_validate(&r, out[:]), 0)
		testing.expect_value(t, r.err, nil)
		testing.expect(t, st.current_memory_allocated > 0)
		tape.destroy(&r)
		testing.expect_value(t, len(st.allocation_map), 0)
		testing.expect_value(t, len(st.bad_free_array), 0)
	}
}

// `Budget.memory` refuses past its limit both without and with `Options.scratch`, counts tree + result together, and
// never mutates a caller-owned `Memory_Budget`.
@(test)
scratch_respects_memory_budget_and_leaves_caller_budget_alone :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := scratch_sample(200, context.allocator)
	defer delete(src)
	exceeded := tape.Error(tape.Exceeded{at = tape.NO_BYTE, kind = .Memory})

	// Build, typed read and records (.Members & .Concatenated) refuse under tight budget in both modes.
	for use_scratch in ([]bool{false, true}) {
		st: mem.Tracking_Allocator
		mem.tracking_allocator_init(&st, context.allocator)
		defer mem.tracking_allocator_destroy(&st)
		sc := mem.tracking_allocator(&st) if use_scratch else runtime.Allocator{}

		doc, berr := toml.build(src, opts = {budget = {memory = 4096}, scratch = sc})
		testing.expect_value(t, berr, exceeded)
		testing.expect_value(t, len(doc.nodes), 0)

		out: Scratch_Doc
		uerr := toml.unmarshal(src, &out, opts = {budget = {memory = 4096}, scratch = sc})
		testing.expect_value(t, uerr, exceeded)

		for framing in ([]tape.Framing{.Concatenated, .Members}) {
			lim := u64(1024) if framing == .Concatenated else u64(4096)
			r := toml.records_open(src, framing, opts = {budget = {memory = lim}, scratch = sc})
			recs: [4]tape.Record
			n := toml.records_validate(&r, recs[:])
			testing.expect_value(t, n, 0)
			testing.expect_value(t, r.err, exceeded)
			tape.destroy(&r)
		}
		testing.expect_value(t, len(st.allocation_map), 0)
		testing.expect_value(t, len(st.bad_free_array), 0)
	}

	// Combined limit: measure tree peak alone and copied-strings output alone, then verify a budget that fits each
	// alone but not both together refuses `toml.unmarshal` with `.Memory`.
	tree_track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tree_track, context.allocator)
	defer mem.tracking_allocator_destroy(&tree_track)
	out_track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&out_track, context.allocator)
	defer mem.tracking_allocator_destroy(&out_track)
	sample_out: Scratch_Doc
	expect_nil(t, toml.unmarshal(src, &sample_out, opts = {scratch = mem.tracking_allocator(&tree_track)}, allocator = mem.tracking_allocator(&out_track)))
	tree_peak := u64(tree_track.peak_memory_allocated)
	out_peak := u64(out_track.peak_memory_allocated)
	for row in sample_out.rows {
		delete(row.name, mem.tracking_allocator(&out_track))
		delete(row.tag, mem.tracking_allocator(&out_track))
	}
	delete(sample_out.rows, mem.tracking_allocator(&out_track))
	testing.expect(t, tree_peak > 0 && out_peak > 0)
	between := max(tree_peak, out_peak) + min(tree_peak, out_peak) / 2
	if between < tree_peak + out_peak {
		a_comb: mem.Dynamic_Arena
		mem.dynamic_arena_init(&a_comb)
		defer mem.dynamic_arena_destroy(&a_comb)
		combined_out: Scratch_Doc
		cerr := toml.unmarshal(src, &combined_out, opts = {budget = {memory = between}, scratch = context.allocator}, allocator = mem.dynamic_arena_allocator(&a_comb))
		testing.expect_value(t, cerr, exceeded)
	}

	// Passing a caller-owned `Memory_Budget` as `allocator` never mutates its `peer` or `refused`.
	caller_m := hook.Memory_Budget{backing = context.allocator, limit = 1 << 20}
	doc2, err2 := toml.build(src, opts = {scratch = context.allocator}, allocator = hook.memory_budget(&caller_m))
	expect_nil(t, err2)
	testing.expect(t, caller_m.peer == nil && !caller_m.refused)
	tape.destroy(&doc2)
}

@(test)
nil_allocator_fails_cleanly_without_crash :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := transmute([]u8)string("a = 1\nb.c = { d = [1, 2] }\n[[rows]]\nname = \"x\"\nvalue = 42\n")
	nil_alloc := mem.nil_allocator()
	opts := toml.Options{scratch = nil_alloc}

	verr := toml.validate(src, .Toml_1_1, opts, nil_alloc)
	testing.expect(t, verr != nil)

	doc, berr := toml.build(src, .Toml_1_1, opts, nil_alloc)
	defer tape.destroy(&doc)
	testing.expect(t, berr != nil && len(doc.nodes) == 0)

	d, derr := tape.demand_of({{tape.Name("a")}})
	defer tape.destroy(&d)
	testing.expect_value(t, derr, nil)
	sdoc, serr := toml.scan(src, &d, .Toml_1_1, {}, opts, nil_alloc)
	defer tape.destroy(&sdoc)
	testing.expect(t, serr != nil)

	Row :: struct {
		name:  string,
		value: i64,
	}
	Doc :: struct {
		rows: []Row,
	}
	out: Doc
	uerr := toml.unmarshal(src, &out, .Toml_1_1, {}, opts, nil_alloc)
	testing.expect(t, uerr != nil)

	r := toml.records_open(src, .Members, .Toml_1_1, opts)
	defer tape.destroy(&r)
	recs: [4]tape.Record
	n := toml.records_validate(&r, recs[:], nil_alloc)
	testing.expect(t, n == 0 && r.err != nil)

	// Build with real allocator, then write with nil_allocator.
	good_doc, gerr := toml.build(src)
	defer tape.destroy(&good_doc)
	testing.expect_value(t, gerr, nil)
	wbytes, _, werr := toml.write(&good_doc, .Toml_1_1, {}, nil_alloc)
	testing.expect(t, werr != nil && len(wbytes) == 0)

	// C1: partial `parser_init` failure sweep on `.Members`.
	swp := testkit.sweep_failures(proc(data: rawptr, a: runtime.Allocator) {
		s := (^[]u8)(data)^
		rr := toml.records_open(s, .Members, .Toml_1_1, {scratch = a})
		defer tape.destroy(&rr)
		buf: [4]tape.Record
		_ = toml.records_validate(&rr, buf[:], a)
	}, &src)
	testing.expectf(t, swp.bad == 0 && swp.refused >= 1, "members OOM sweep: %v", swp)

	// C2/C6: peered `local` budget in `member_walk` reports `Exceeded{.Memory}` on >64-level frame growth.
	deep := transmute([]u8)strings.concatenate({"a = ", strings.repeat("[", 80, context.temp_allocator), strings.repeat("]", 80, context.temp_allocator), "\n"}, context.temp_allocator)
	defer free_all(context.temp_allocator)
	mem_hit := false
	for limit in ([]u64{1024, 2048, 3072, 4096, 6144, 8192, 12288, 16384}) {
		dr := toml.records_open(deep, .Members, .Toml_1_1, {budget = {memory = limit}})
		_ = toml.records_validate(&dr, recs[:])
		if e, ok := dr.err.(tape.Exceeded); ok && e.kind == .Memory {
			mem_hit = true
		}
		tape.destroy(&dr)
	}
	testing.expect(t, mem_hit)
}
