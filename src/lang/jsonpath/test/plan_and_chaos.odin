package jsonpath_tests

import "core:fmt"
import "core:testing"
import "stury:formats/json"
import "stury:lang/jsonpath"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:testkit"

@(private = "file")
has_path :: proc(s: ^query.Source_Demand, want_steps: []tape.Step, want_grain := tape.Grain.Whole) -> bool {
	for p in s.paths {
		if p.grain == want_grain && tape.steps_equal(p.steps, want_steps) {
			return true
		}
	}
	return false
}

@(test)
plan_demands_and_hints :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Static single path -> Partial demand + Hint 2 Projection (Single).
	{
		prog, err := jsonpath.compile(`$.a.b[0].c`)
		testing.expect_value(t, err.kind, query.Compile_Error_Kind.None)
		defer jsonpath.destroy_program(prog)

		s := &prog.plan.main
		testing.expect_value(t, s.mode, query.Demand_Mode.Partial)
		testing.expect(t, has_path(s, {tape.Name("a"), tape.Name("b"), tape.Index(0), tape.Name("c")}, .Whole))
		testing.expect_value(t, prog.plan.hints.projection.shape, query.Projection_Shape.Single)
		testing.expect_value(t, len(prog.plan.hints.projection.fields), 1)
	}

	// 2. Multi-selector static projection -> Partial + Hint 2 Projection (Stream).
	{
		prog, err := jsonpath.compile(`$.user['id', 'name']`)
		testing.expect_value(t, err.kind, query.Compile_Error_Kind.None)
		defer jsonpath.destroy_program(prog)

		s := &prog.plan.main
		testing.expect_value(t, s.mode, query.Demand_Mode.Partial)
		testing.expect(t, has_path(s, {tape.Name("user"), tape.Name("id")}, .Whole))
		testing.expect(t, has_path(s, {tape.Name("user"), tape.Name("name")}, .Whole))
		testing.expect_value(t, prog.plan.hints.projection.shape, query.Projection_Shape.Stream)
		testing.expect_value(t, len(prog.plan.hints.projection.fields), 2)
	}

	// 3. Filter demand: `$.items[?@.status >= 500].id`.
	{
		prog, err := jsonpath.compile(`$.items[?@.status >= 500].id`)
		testing.expect_value(t, err.kind, query.Compile_Error_Kind.None)
		defer jsonpath.destroy_program(prog)

		s := &prog.plan.main
		testing.expect_value(t, s.mode, query.Demand_Mode.Partial)
		testing.expect(t, has_path(s, {tape.Name("items"), tape.All{}, tape.Name("status")}, .Exists))
		testing.expect(t, has_path(s, {tape.Name("items"), tape.All{}, tape.Name("id")}, .Whole))
	}

	// 4. Wildcard demand: `$[*].id`.
	{
		prog, err := jsonpath.compile(`$[*].id`)
		testing.expect_value(t, err.kind, query.Compile_Error_Kind.None)
		defer jsonpath.destroy_program(prog)

		s := &prog.plan.main
		testing.expect_value(t, s.mode, query.Demand_Mode.Partial)
		testing.expect(t, has_path(s, {tape.All{}, tape.Name("id")}, .Whole))
	}

	// 5. Filter referencing root `$` contributes to root demand.
	{
		prog, err := jsonpath.compile(`$.items[?@.price <= $.max_price].name`)
		testing.expect_value(t, err.kind, query.Compile_Error_Kind.None)
		defer jsonpath.destroy_program(prog)

		s := &prog.plan.main
		testing.expect_value(t, s.mode, query.Demand_Mode.Partial)
		testing.expect(t, has_path(s, {tape.Name("items"), tape.All{}, tape.Name("price")}, .Whole))
		testing.expect(t, has_path(s, {tape.Name("items"), tape.All{}, tape.Name("name")}, .Whole))
		testing.expect(t, has_path(s, {tape.Name("max_price")}, .Whole))
	}

	// 6. Terminal element filters (`$.items[?@.status == "err"]`, `$[?400 <= @.code]`):
	// Not root-level `hints.conditional` (`Conditional_Whole` in `lib/query/plan.odin` is rooted at `.`,
	// whereas JSONPath `[?pred]` always filters container elements).
	{
		prog, err := jsonpath.compile(`$.items[?@.status == "err"]`)
		testing.expect_value(t, err.kind, query.Compile_Error_Kind.None)
		defer jsonpath.destroy_program(prog)

		s := &prog.plan.main
		testing.expect_value(t, s.mode, query.Demand_Mode.Partial)
		testing.expect(t, has_path(s, {tape.Name("items"), tape.All{}}, .Whole))
		testing.expect(t, !prog.plan.hints.conditional.active)
		testing.expect_value(t, prog.plan.hints.projection.shape, query.Projection_Shape.None)
	}
	{
		prog, err := jsonpath.compile(`$[?400 <= @.code]`)
		testing.expect_value(t, err.kind, query.Compile_Error_Kind.None)
		defer jsonpath.destroy_program(prog)

		testing.expect(t, !prog.plan.hints.conditional.active)
	}

	// 7. Root `$` and `$..id` demand Whole; `$.sub..id` narrows to Partial (`$.sub` whole)!
	{
		prog, err := jsonpath.compile(`$`)
		testing.expect_value(t, err.kind, query.Compile_Error_Kind.None)
		defer jsonpath.destroy_program(prog)
		testing.expect_value(t, prog.plan.main.mode, query.Demand_Mode.Whole)
	}
	{
		prog, err := jsonpath.compile(`$..id`)
		testing.expect_value(t, err.kind, query.Compile_Error_Kind.None)
		defer jsonpath.destroy_program(prog)
		testing.expect_value(t, prog.plan.main.mode, query.Demand_Mode.Whole)
	}
	{
		prog, err := jsonpath.compile(`$.sub..id`)
		testing.expect_value(t, err.kind, query.Compile_Error_Kind.None)
		defer jsonpath.destroy_program(prog)
		s := &prog.plan.main
		testing.expect_value(t, s.mode, query.Demand_Mode.Partial)
		testing.expect(t, has_path(s, {tape.Name("sub")}, .Whole))
	}
	// 8. Static reverse slice `$[4::-1]` keeps unbounded lower/upper bounds (`lo = 0, hi = nil`).
	{
		prog, err := jsonpath.compile(`$[4::-1]`)
		testing.expect_value(t, err.kind, query.Compile_Error_Kind.None)
		defer jsonpath.destroy_program(prog)
		paths, perr := jsonpath.static_paths(prog, context.allocator)
		defer query.destroy_demand_paths(paths, context.allocator)
		testing.expect(t, perr == nil && len(paths) == 1)
		testing.expect(t, tape.steps_equal(paths[0].steps, {tape.Slice{lo = 0, hi = nil}}))
	}
}

@(private = "file")
Snapshot :: struct {
	end:     query.Run_End,
	col:     Collected,
	tainted: bool,
}

@(private = "file")
run_doc_snapshot :: proc(t: ^testing.T, prog: ^jsonpath.Program, doc: tape.Document, want_paths: bool) -> Snapshot {
	col, end, tainted := eval_doc(t, prog, doc, {want_paths = want_paths})
	return {end = end, col = col, tainted = tainted}
}

@(private = "file")
snapshots_equal :: proc(a, b: Snapshot) -> bool {
	if a.end != b.end || len(a.col.vals) != len(b.col.vals) || len(a.col.paths) != len(b.col.paths) {
		return false
	}
	for i in 0 ..< len(a.col.vals) {
		if a.col.vals[i] != b.col.vals[i] || a.col.paths[i] != b.col.paths[i] {
			return false
		}
	}
	return true
}

// Query Contract Proof 1: Real demand (`json.scan` with `prog.plan.main.demand`) vs forced whole (`json.build`)
// produces 100% identical outputs AND normalized paths with ZERO `.Tainted` guard hits!
@(test)
real_demand_matches_whole_with_zero_taints :: proc(t: ^testing.T) {
	testkit.deadline(t)

	inputs := [?]string{
		`{"id":7,"limit":25,"status":"ok","meta":{"tags":["a","b","c"],"nested":{"deep":99,"drop":[1,2,3]}},"items":[{"id":1,"ok":false,"val":10,"tags":["x"],"extra":{"big":[1,2,3]}},{"id":2,"ok":true,"val":20,"tags":["y","z"],"extra":"skip"},{"id":3,"ok":true,"val":30,"tags":[]},{"id":4,"ok":null,"val":25,"a":[1,2],"b":[1,2]}]}`,
		`{"id":0,"limit":5,"items":[],"meta":{}}`,
		`[10, 20, 30, 40, 50]`,
		`{"items":"not-an-array","meta":42}`,
		`null`,
	}

	queries := [?]string{
		`$.id`,
		`$.meta.nested.deep`,
		`$['id', 'status']`,
		`$.items[*].id`,
		`$.items[0, -1].id`,
		`$.items[1:3].val`,
		`$.items[::-1].id`,
		`$.items[0:2:0].id`,
		`$.items[?@.ok].id`,
		`$.items[?!@.ok].id`,
		`$.items[?@.val >= 20].id`,
		`$.items[?@.val <= $.limit].id`,
		`$.items[?@.a == @.b].id`,
		`$.items[?@.a <= @.b].id`,
		`$.items[?length(@.tags) > 0].id`,
		`$.items[?count(@.tags[*]) == 2].id`,
		`$.items[?value(@.tags[*]) == "x"].id`,
		`$.items[?match(@.extra, "sk.*")].id`,
		`$.items[?search(@.extra, "ki")].id`,
		`$.items[?@.ok == true]`,
		`$.meta..deep`,
		`$..id`,
		`$[1:4]`,
		`$[-2]`,
		`$`,
	}

	wdocs: [len(inputs)]tape.Document
	for isrc, ii in inputs {
		werr: tape.Error
		wdocs[ii], werr = json.build(transmute([]u8)isrc, .Json)
		testing.expect(t, werr == nil)
	}
	defer for &d in wdocs {
		tape.destroy(&d)
	}

	checked, partials, taints, mismatches := 0, 0, 0, 0
	for qsrc in queries {
		prog, cerr := jsonpath.compile(qsrc)
		testing.expectf(t, cerr.kind == .None, "compile %q failed: %s", qsrc, cerr.message)
		defer jsonpath.destroy_program(prog)

		mode := prog.plan.main.mode
		if mode == .Whole {
			continue
		}
		for isrc, ii in inputs {
			raw := transmute([]u8)isrc
			for want_paths in ([?]bool{false, true}) {
				whole := run_doc_snapshot(t, prog, wdocs[ii], want_paths)
				defer destroy_collected(&whole.col)

				for stop_early in ([?]bool{false, true}) {
					pdoc: tape.Document
					perr: tape.Error
					if mode == .None {
						testing.expect(t, json.validate(raw, .Json) == nil)
						empty_d, _ := tape.demand_of(nil)
						pdoc, perr = json.scan(raw, &empty_d, .Json, {stop_early = stop_early})
						tape.destroy_demand(&empty_d)
					} else {
						partials += 1
						pdoc, perr = json.scan(raw, &prog.plan.main.demand, .Json, {stop_early = stop_early})
					}
					testing.expect(t, perr == nil)
					defer tape.destroy(&pdoc)

					scan_snap := run_doc_snapshot(t, prog, pdoc, want_paths)
					defer destroy_collected(&scan_snap.col)

					checked += 1
					if scan_snap.end == .Tainted || scan_snap.tainted {
						taints += 1
						if taints <= 10 {
							fmt.eprintfln("TAINT q=%s want_paths=%v stop_early=%v input=%s", qsrc, want_paths, stop_early, isrc)
						}
					} else if !snapshots_equal(whole, scan_snap) {
						mismatches += 1
						if mismatches <= 10 {
							fmt.eprintfln("MISMATCH q=%s want_paths=%v stop_early=%v\n  whole: %v\n  scan:  %v", qsrc, want_paths, stop_early, whole, scan_snap)
						}
					}
				}
			}
		}
	}

	testing.expect(t, checked > 300)
	testing.expect(t, partials > 200)
	testing.expect_value(t, taints, 0)
	testing.expect_value(t, mismatches, 0)
}

// Query Contract Proof 2: Chaos-demand — deliberately under-kept partial documents MUST either abort
// uncatchably with `.Tainted` (with any pre-taint outputs being an exact prefix of whole) OR match whole 100%!
@(test)
chaos_demand_never_gives_wrong_answer :: proc(t: ^testing.T) {
	testkit.deadline(t)

	input_src := `{
		"a": {"x": 1, "y": [10, 20, 30]},
		"b": [{"k": "v1", "n": 1, "sub": {"p": 1}}, {"k": "v2", "n": 2, "sub": {"p": 2}}, {"k": "v3", "n": 3}],
		"c": "hello",
		"d": 42
	}`
	raw := transmute([]u8)input_src

	Chaos_Spec :: struct {
		paths:  [][]tape.Step,
		grains: []tape.Grain,
		limits: []int,
	}
	chaos_specs := [?]Chaos_Spec{
		{paths = {}},
		{paths = {{}}, grains = {.Exists}},
		{paths = {{}}, grains = {.Keys}},
		{paths = {{tape.Name("c")}}, grains = {.Whole}},
		{paths = {{tape.Name("a")}, {tape.Name("d")}}, grains = {.Whole, .Whole}},
		{paths = {{tape.Name("a")}, {tape.Name("b")}}, grains = {.Exists, .Keys}},
		{paths = {{tape.Name("a"), tape.Name("x")}, {tape.Name("b"), tape.Index(0), tape.Name("k")}}, grains = {.Whole, .Whole}},
		{paths = {{tape.Name("b"), tape.All{}, tape.Name("k")}}, grains = {.Whole}, limits = {1}},
		{paths = {{tape.Name("b"), tape.All{}, tape.Name("k")}, {tape.Name("b"), tape.All{}, tape.Name("n")}}, grains = {.Whole, .Whole}},
		{paths = {{tape.Name("zzz")}}, grains = {.Whole}},
	}

	queries := [?]string{
		`$`,
		`$.a`,
		`$.a.x`,
		`$.a.y[1]`,
		`$.a.y[-1]`,
		`$.a.y[0:2]`,
		`$.b[*].k`,
		`$.b[*].n`,
		`$.b[?@.n >= 2]`,
		`$.b[?@.n >= 2].k`,
		`$.b[?@.missing == @.sub]`,
		`$.b[?@.sub == @.sub].k`,
		`$.b[?length(@.sub) == 1].k`,
		`$.b[?count(@.sub[*]) == 1].k`,
		`$.b[?match(@.k, "v.*")].n`,
		`$.c`,
		`$.d`,
		`$..p`,
		`$[*]`,
	}

	wdoc, werr := json.build(raw, .Json)
	testing.expect(t, werr == nil)
	defer tape.destroy(&wdoc)

	taint_count, match_count := 0, 0
	for qsrc in queries {
		prog, cerr := jsonpath.compile(qsrc)
		testing.expectf(t, cerr.kind == .None, "compile %q failed", qsrc)
		defer jsonpath.destroy_program(prog)

		for want_paths in ([?]bool{false, true}) {
			whole := run_doc_snapshot(t, prog, wdoc, want_paths)
			defer destroy_collected(&whole.col)

			for spec, si in chaos_specs {
				d, derr := tape.demand_of(spec.paths, spec.grains, spec.limits, false)
				testing.expect(t, derr == nil)
				pdoc, perr := json.scan(raw, &d, .Json)
				tape.destroy_demand(&d)
				testing.expect(t, perr == nil)
				defer tape.destroy(&pdoc)

				res := run_doc_snapshot(t, prog, pdoc, want_paths)
				defer destroy_collected(&res.col)

				if res.end == .Tainted {
					taint_count += 1
					testing.expectf(t, len(res.col.vals) <= len(whole.col.vals), "chaos[%d] %q emitted %d > whole %d", si, qsrc, len(res.col.vals), len(whole.col.vals))
					for k in 0 ..< min(len(res.col.vals), len(whole.col.vals)) {
						testing.expectf(t, res.col.vals[k] == whole.col.vals[k] && res.col.paths[k] == whole.col.paths[k],
							"chaos[%d] %q emitted wrong pre-taint output[%d]: got (%s, %s), whole (%s, %s)",
							si, qsrc, k, res.col.vals[k], res.col.paths[k], whole.col.vals[k], whole.col.paths[k])
					}
				} else {
					match_count += 1
					testing.expectf(t, snapshots_equal(whole, res),
						"CHAOS VIOLATION spec=%d q=%q want_paths=%v:\n  whole: %v\n  chaos: %v", si, qsrc, want_paths, whole, res)
				}
			}
		}
	}

	testing.expect(t, taint_count > 50)
	testing.expect(t, match_count > 10)
}

@(test)
split_hints_and_run_each_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `plan.hints.split` emission & root-ref suppression.
	{
		Split_Case :: struct {
			qsrc:     string,
			kind:     query.Split_Kind,
			prefix:   []tape.Step,
			has_each: bool,
			mode:     query.Demand_Mode,
		}
		for tc in ([?]Split_Case{
			{`$[*]`, .Stream, nil, false, .Whole},
			{`$.items[*]`, .Stream, {tape.Name("items")}, false, .Whole},
			{`$.items[*].name`, .Stream, {tape.Name("items")}, true, .Partial},
			{`$.items[?@.price > 10]`, .Stream, {tape.Name("items")}, true, .Whole},
			{`$.items[?@.price > 10].name`, .Stream, {tape.Name("items")}, true, .Partial},
			{`$.items[?match(@.name, "^a")].id`, .Stream, {tape.Name("items")}, true, .Partial},
			{`$.items[*].tags[*].id`, .Stream, {tape.Name("items")}, true, .Partial},
			{`$.items[*]..id`, .Stream, {tape.Name("items")}, true, .Whole},
			// Root `$` reference anywhere in filter or trailing segments suppresses split.
			{`$.items[?@.price <= $.max_price].name`, .None, nil, false, .None},
			{`$.items[*][?@.val == $.limit]`, .None, nil, false, .None},
			{`$.items[?@.tags[?$.flag == true]].id`, .None, nil, false, .None},
			// Non-wildcard/filter split selector (slice, multi-selector, descendant) stays `.None`.
			{`$.items[0:3].name`, .None, nil, false, .None},
			{`$.items[0, 1].name`, .None, nil, false, .None},
			{`$..items[*]`, .None, nil, false, .None},
		}) {
			prog, cerr := jsonpath.compile(tc.qsrc)
			testing.expectf(t, cerr.kind == .None, "compile %q: %s", tc.qsrc, cerr.message)
			defer jsonpath.destroy_program(prog)

			sp := &prog.plan.hints.split
			testing.expectf(t, sp.kind == tc.kind, "%s: split.kind=%v want=%v", tc.qsrc, sp.kind, tc.kind)
			if tc.kind == .Stream {
				testing.expectf(t, tape.steps_equal(sp.prefix, tc.prefix), "%s: prefix mismatch", tc.qsrc)
				testing.expectf(t, sp.has_each == tc.has_each, "%s: has_each=%v want=%v", tc.qsrc, sp.has_each, tc.has_each)
				testing.expectf(t, sp.each_demand.mode == tc.mode, "%s: each_demand.mode=%v want=%v", tc.qsrc, sp.each_demand.mode, tc.mode)
			}
		}
	}

	// 2. `run_each` exact parity against `run_value` across simple/complex filters, wildcards,
	//    nested descendants, VM step budget, partial scanned `each_demand`, and scalar/empty elements.
	items_json := `[
		{"id":1,"name":"alpha","price":5,"tags":[{"id":10,"k":"x"},{"id":11,"k":"y"}],"deep":{"id":101}},
		{"id":2,"name":"apricot","price":25,"tags":[{"id":20,"k":"z"}],"deep":{"nested":{"id":202}}},
		{"id":3,"name":"berry","price":15,"tags":[],"extra":"drop"},
		{"id":4,"name":"avocado","price":10,"tags":[{"id":40,"k":"x"}]},
		{},
		42,
		null,
		"str"
	]`
	wrapped_json := fmt.tprintf(`{{"items":%s,"other":999}}`, items_json)

	elems_doc, eerr := json.build(transmute([]u8)items_json, .Json)
	testing.expect(t, eerr == nil)
	defer tape.destroy(&elems_doc)

	wrapped_doc, werr := json.build(transmute([]u8)wrapped_json, .Json)
	testing.expect(t, werr == nil)
	defer tape.destroy(&wrapped_doc)

	for qsrc in ([?]string{
		`$[*]`,
		`$[*].name`,
		`$[?@.price > 10]`,
		`$[?@.price > 10].name`,
		`$[?match(@.name, "^a")].id`,
		`$[?count(@.tags[?@.k == "x"]) > 0].id`,
		`$[*].tags[*].id`,
		`$[*]..id`,
		`$.items[*]`,
		`$.items[*].name`,
		`$.items[?@.price > 10]`,
		`$.items[?@.price > 10].name`,
		`$.items[?match(@.name, "^a")].id`,
		`$.items[?count(@.tags[?@.k == "x"]) > 0].id`,
		`$.items[*].tags[*].id`,
		`$.items[*]..id`,
	}) {
		prog, cerr := jsonpath.compile(qsrc)
		testing.expectf(t, cerr.kind == .None, "compile %q: %s", qsrc, cerr.message)
		defer jsonpath.destroy_program(prog)
		testing.expect_value(t, prog.plan.hints.split.kind, query.Split_Kind.Stream)

		is_wrapped := len(prog.plan.hints.split.prefix) > 0
		root_doc := wrapped_doc if is_wrapped else elems_doc
		want_col, want_end, want_taint := eval_doc(t, prog, root_doc)
		defer destroy_collected(&want_col)
		testing.expect_value(t, want_end, query.Run_End.Done)
		testing.expect(t, !want_taint)

		// Compare both fast-path `run_each` (`steps = 0`) and VM-path `run_each` (`steps = 100000`)
		// on whole element documents AND partial-scanned element documents (`each_demand`).
		for mode in 0 ..< 3 {
			opts := jsonpath.Eval_Options{budget = {steps = 100000 if mode == 1 else 0}}
			use_scan := mode == 2 && prog.plan.hints.split.each_demand.mode == .Partial

			h: query.Heap
			query.heap_init(&h, context.allocator)
			defer query.heap_destroy(&h)
			run: jsonpath.Run
			jsonpath.run_init(&run, prog, &h, opts)
			defer jsonpath.run_destroy(&run)

			got_col := collected_init(&h)
			defer destroy_collected(&got_col)

			recs := json.records_open(transmute([]u8)items_json, .Elements, .Json)
			defer tape.destroy_records(&recs)
			dem: tape.Demand
			dem_owned := false
			if !use_scan {
				paths := [1][]tape.Step{{}}
				grains := [1]tape.Grain{.Whole}
				dem, _ = tape.demand_of(paths[:], grains[:])
				dem_owned = true
			} else {
				dem = prog.plan.hints.split.each_demand.demand
			}
			defer if dem_owned {
				tape.destroy_demand(&dem)
			}

			out_r: [16]tape.Record
			out_d: [16]tape.Document
			for {
				n := json.records_scan(&recs, &dem, out_r[:], out_d[:])
				if n == 0 {
					break
				}
				for i in 0 ..< n {
					testing.expect(t, out_r[i].err == nil)
					ev, est := query.document_value(&h, out_d[i], owned = false)
					testing.expect_value(t, est, query.Status.Ok)
					end := jsonpath.run_each(&run, ev, collect_cb, &got_col)
					query.release(&h, ev)
					testing.expectf(t, end == .Done && !h.tainted, "%s mode=%d elem=%d: end=%v tainted=%v", qsrc, mode, i, end, h.tainted)
				}
			}
			testing.expectf(t, len(got_col.vals) == len(want_col.vals), "%s mode=%d: got %d vals want %d", qsrc, mode, len(got_col.vals), len(want_col.vals))
			for i in 0 ..< min(len(got_col.vals), len(want_col.vals)) {
				testing.expectf(t, got_col.vals[i] == want_col.vals[i], "%s mode=%d [%d]: got=%s want=%s", qsrc, mode, i, got_col.vals[i], want_col.vals[i])
			}
		}
	}
}
