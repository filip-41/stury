package tape_test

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
