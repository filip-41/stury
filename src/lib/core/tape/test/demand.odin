package tape_test

import "base:runtime"
import "core:mem"
import "core:testing"
import "stury:lib/core/tape"
import testkit "stury:testkit/util"

@(test)
demand_cuts_deep_back_alike_and_reach :: proc(t: ^testing.T) {
	testkit.deadline(t)
	N :: tape.Name
	I :: tape.Index
	A :: tape.All
	S :: tape.Slice
	D :: tape.Descend

	when size_of(uintptr) == 8 {
		testing.expect_value(t, size_of(tape.Demand), 96)
	}
	when size_of(uintptr) == 4 {
		testing.expect_value(t, size_of(tape.Demand), 56)
	}

	// `Demand.cuts`: true iff any path's first repeating step is a limited `All` or forward-bounded `Slice`.
	Cut_Case :: struct {
		paths: [][]tape.Step,
		cuts:  bool,
	}
	cut_cases := [?]Cut_Case {
		{{{S{lo = 0, hi = 5}}}, true},
		{{{S{lo = 2, hi = 5}}}, true},
		{{{S{lo = 5, hi = 3}}}, true},
		{{{S{lo = 0, hi = nil, limit = 2}}}, true},
		{{{A{limit = 2}}}, true},
		{{{I(0), S{lo = 0, hi = 5}}}, true},
		{{{N("a"), A{limit = 2}}}, true},
		{{{A{limit = 2}, D{}}}, true},
		{{{A{}}}, false},
		{{{A{limit = -1}}}, false},
		{{{S{lo = 0, hi = nil, limit = 0}}}, false},
		{{{S{lo = -5, hi = nil, limit = 1}}}, false},
		{{{S{lo = 0, hi = -1, limit = 2}}}, false},
		{{{A{}, A{limit = 5}}}, false},
		{{{A{}, S{lo = 0, hi = 5}}}, false},
		{{{I(-1), A{limit = 2}}}, false},
		{{{D{}, A{limit = 1}}}, false},
		{{{D{}, S{lo = 0, hi = 1}}}, false},
		{{{A{}, A{limit = 5}}, {S{lo = 0, hi = 5}}}, false},
		{{{N("meta")}, {S{lo = 0, hi = 5}}}, true},
	}
	for c in cut_cases {
		d, err := tape.demand_of(c.paths)
		testing.expect_value(t, err, nil)
		testing.expectf(t, d.cuts == c.cuts, "cuts %v: got %v, want %v", c.paths, d.cuts, c.cuts)
		tape.destroy_demand(&d)
	}

	// `Demand.deep_back`: true iff any path has a from-end step (`Index < 0` or from-end `Slice`) after `Descend`.
	Deep_Case :: struct {
		paths:     [][]tape.Step,
		deep_back: bool,
	}
	deep_cases := [?]Deep_Case {
		{{{D{}, I(-1)}}, true},
		{{{D{}, N("a"), S{lo = -2, hi = nil}}}, true},
		{{{D{}, S{lo = 0, hi = -1}}}, true},
		{{{D{}, N("a")}}, false},
		{{{D{}, I(0)}}, false},
		{{{D{}, S{lo = 0, hi = 5}}}, false},
		{{{I(-1)}}, false},
		{{{I(-1), D{}}}, false},
		{{{N("a"), I(-1)}, {D{}, N("a")}}, false},
	}
	for c in deep_cases {
		d, err := tape.demand_of(c.paths)
		testing.expect_value(t, err, nil)
		testing.expectf(t, d.deep_back == c.deep_back, "deep_back %v: got %v, want %v", c.paths, d.deep_back, c.deep_back)
		tape.destroy_demand(&d)
	}

	// `demand_children_alike`: safe on nil, empty, root-only, negative/positive `All.limit`, and mixed edges.
	testing.expect(t, !tape.demand_children_alike(nil))
	Alike_Case :: struct {
		paths: [][]tape.Step,
		alike: bool,
	}
	alike_cases := [?]Alike_Case {
		{{}, false},
		{{{}}, false},
		{{{A{}}}, true},
		{{{A{limit = -1}}}, true},
		{{{A{limit = 1}}}, false},
		{{{A{}, N("a")}, {A{}, N("b")}}, true},
		{{{A{}}, {N("a")}}, false},
	}
	for c in alike_cases {
		d, err := tape.demand_of(c.paths)
		testing.expect_value(t, err, nil)
		testing.expectf(t, tape.demand_children_alike(&d) == c.alike, "alike %v: got %v, want %v", c.paths, tape.demand_children_alike(&d), c.alike)
		tape.destroy_demand(&d)
	}

	// `Demand.reach`: for limited paths, tightened to `takes_back` rather than full path length.
	Reach_Case :: struct {
		paths:  [][]tape.Step,
		limits: []int,
		reach:  u64,
	}
	reach_cases := [?]Reach_Case {
		{{{A{}, N("a"), N("b")}}, {1}, 3},
		{{{D{}, N("a"), N("b")}}, {1}, 0},
		{{{N("x"), D{}, N("a")}}, {1}, 1},
		{{{I(0), I(-1), N("a"), N("b")}}, {2}, 1},
		{{{N("a"), S{lo = 0, hi = -1}, N("b")}}, {1}, 1},
	}
	for c in reach_cases {
		d, err := tape.demand_of(c.paths, nil, c.limits)
		testing.expect_value(t, err, nil)
		testing.expectf(t, d.reach == c.reach, "reach %v: got %d, want %d", c.paths, d.reach, c.reach)
		tape.destroy_demand(&d)
	}
}

@(test)
demand_flat_names_dups_extremes_and_oom :: proc(t: ^testing.T) {
	testkit.deadline(t)
	N :: tape.Name
	I :: tape.Index
	S :: tape.Slice
	D :: tape.Descend

	// 1. `demand_flat_names_count` & `demand_flat_name`: nil, empty, root-only, single/multi, duplicate flat paths, disqualifiers.
	n, ok := tape.demand_flat_names_count(nil)
	testing.expect(t, !ok && n == 0)

	Flat_Case :: struct {
		paths:  [][]tape.Step,
		limits: []int,
		facts:  bool,
		ok:     bool,
		want_n: int,
	}
	flat_cases := [?]Flat_Case{
		{{}, nil, false, false, 0},
		{{{}}, nil, false, false, 0},
		{{{N("a")}}, nil, false, true, 1},
		{{{N("a")}, {N("b")}, {N("a")}}, nil, false, true, 2},
		{{{N("")}}, nil, false, true, 1},
		{{{N("a"), N("b")}}, nil, false, false, 0},
		{{{N("a")}, {N("a"), N("b")}}, nil, false, false, 0},
		{{{N("a")}, {I(0)}}, nil, false, false, 0},
		{{{N("a")}, {}}, nil, false, false, 0},
		{{{N("a")}}, {1}, false, false, 0},
		{{{D{}}}, nil, false, false, 0},
		{{{N("a")}}, nil, true, false, 0},
	}
	for c in flat_cases {
		d, err := tape.demand_of(c.paths, nil, c.limits, c.facts)
		testing.expect_value(t, err, nil)
		got_n, got_ok := tape.demand_flat_names_count(&d)
		testing.expectf(t, got_ok == c.ok && got_n == c.want_n, "flat %v: got (%d, %v), want (%d, %v)", c.paths, got_n, got_ok, c.want_n, c.ok)
		tape.destroy_demand(&d)
	}

	// Verify `demand_flat_name` returns merged terminating path indices in ascending order for duplicate flat paths.
	d_dup, err_dup := tape.demand_of({{N("x")}, {N("y")}, {N("x")}}, {.Exists, .Keys, .Whole})
	testing.expect_value(t, err_dup, nil)
	defer tape.destroy_demand(&d_dup)
	fn, fok := tape.demand_flat_names_count(&d_dup)
	testing.expect(t, fok && fn == 2)
	nm0, p0 := tape.demand_flat_name(&d_dup, 0)
	nm1, p1 := tape.demand_flat_name(&d_dup, 1)
	testing.expect(t, nm0 == "x" && len(p0) == 2 && p0[0] == 0 && p0[1] == 2)
	testing.expect(t, nm1 == "y" && len(p1) == 1 && p1[0] == 1)

	// 2. Empty `Name("")` and extreme `Index`/`Slice`/`limits` bounds compile and destroy cleanly.
	ext_paths := [][]tape.Step{
		{N("")},
		{I(min(int))},
		{I(max(int))},
		{S{lo = min(i32), hi = min(i32)}},
	}
	d_ext, err_ext := tape.demand_of(ext_paths, nil, {max(int), 0, 0, 0})
	testing.expect_value(t, err_ext, nil)
	testing.expect(t, d_ext.limited)
	tape.destroy_demand(&d_ext)
	tape.destroy_demand(&d_ext) // double destroy is a safe no-op

	// 3. Partial OOM: large path (>50 steps) allocates heap scratch, then final CSR allocation fails -> zero leaks.
	long_path := make([]tape.Step, 64)
	defer delete(long_path)
	for i in 0 ..< len(long_path) {
		long_path[i] = I(i)
	}
	Fail_After :: struct {
		backing: runtime.Allocator,
		allow:   int,
	}
	fail_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]u8, runtime.Allocator_Error) {
		f := (^Fail_After)(data)
		if mode == .Alloc || mode == .Alloc_Non_Zeroed {
			if f.allow == 0 {
				return nil, .Out_Of_Memory
			}
			f.allow -= 1
		}
		return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
	}
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	fa := Fail_After{backing = mem.tracking_allocator(&track), allow = 1}
	_, oom_err := tape.demand_of({long_path}, allocator = {procedure = fail_proc, data = &fa})
	testing.expect_value(t, oom_err, runtime.Allocator_Error.Out_Of_Memory)
	testing.expect_value(t, len(track.allocation_map), 0)

	// 4. `demand_of` under `nil_allocator` returns `Out_Of_Memory`, and sized frees match allocated bytes for stack and heap scratch.
	one_step := [1]tape.Step{N("a")}
	one_path := [1][]tape.Step{one_step[:]}
	_, derr := tape.demand_of(one_path[:], nil, nil, false, mem.nil_allocator())
	testing.expect_value(t, derr, runtime.Allocator_Error.Out_Of_Memory)

	Sized_Tracker :: struct {
		backing: runtime.Allocator,
		held:    int,
	}
	tracker := Sized_Tracker{backing = context.allocator}
	track_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]u8, runtime.Allocator_Error) {
		tr := (^Sized_Tracker)(data)
		res, err := tr.backing.procedure(tr.backing.data, mode, size, alignment, old_memory, old_size, loc)
		if err == nil {
			#partial switch mode {
			case .Alloc, .Alloc_Non_Zeroed:
				tr.held += len(res)
			case .Free:
				tr.held -= old_size
			}
		}
		return res, err
	}
	talloc := runtime.Allocator{track_proc, &tracker}

	d_small, err_s := tape.demand_of(one_path[:], nil, nil, false, talloc)
	testing.expect_value(t, err_s, nil)
	testing.expect(t, tracker.held > 0)
	tape.destroy_demand(&d_small)
	testing.expect_value(t, tracker.held, 0)

	deep_steps: [120]tape.Step
	for i in 0 ..< len(deep_steps) {
		deep_steps[i] = N("k")
	}
	deep_paths := [1][]tape.Step{deep_steps[:]}
	d_big, err_b := tape.demand_of(deep_paths[:], nil, nil, false, talloc)
	testing.expect_value(t, err_b, nil)
	testing.expect_value(t, len(d_big.nodes), 121)
	tape.destroy_demand(&d_big)
	testing.expect_value(t, tracker.held, 0)
}
