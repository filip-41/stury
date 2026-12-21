package build_test

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"
import mw "stury:testkit/mock_walk"
import testkit "stury:testkit/util"

// `query` over built and partial documents, including limits, grains, `.Not_Loaded`, budgets, and `Options.scratch`.
@(test)
query_built_and_partial_documents :: proc(t: ^testing.T) {
	testkit.deadline(t)
	doc, err := mock_build_doc(`{"a":{"x":1,"y":2},"b":[10,20,30],"n":null}`)
	testing.expect_value(t, err, nil)
	defer tape.destroy(&doc)

	p0 := []tape.Step{tape.Name("a"), tape.Name("x")}
	p1 := []tape.Step{tape.Name("b"), tape.Slice{lo = -2, hi = nil}}
	p2 := []tape.Step{tape.Name("n"), tape.Name("z")}
	p3 := []tape.Step{tape.Name("b"), tape.Name("z")}
	dm, derr := tape.demand_of([][]tape.Step{p0, p1, p2, p3}, limits = {0, 1, 0, 0})
	testing.expect_value(t, derr, nil)
	defer tape.destroy(&dm)

	// Query over built document with explicit `Options.scratch`.
	qdoc, qerr := build.query({&doc, nil}, &dm, {scratch = context.allocator})
	testing.expect_value(t, qerr, nil)
	defer tape.destroy(&qdoc)
	testing.expect(t, .Borrowed in qdoc.flags)

	qr := tape.Reader{&qdoc, nil}
	a0, pr0, ok0 := tape.answer(qr, 0, 0)
	testing.expect(t, ok0 && pr0 == .Found && node_text_raw(&qdoc, a0) == "1")
	// Path 1 limited to 1 answer -> "20" (first of last two `[20, 30]`).
	a1, pr1, ok1 := tape.answer(qr, 1, 0)
	_, _, more1 := tape.answer(qr, 1, 1)
	testing.expect(t, ok1 && pr1 == .Found && node_text_raw(&qdoc, a1) == "20" && !more1)
	// Stepping into `null` -> `.Missing`.
	_, pr2, ok2 := tape.answer(qr, 2, 0)
	testing.expect(t, ok2 && pr2 == .Missing)
	// Stepping `Name` into array -> `.Wrong_Kind`.
	_, pr3, ok3 := tape.answer(qr, 3, 0)
	testing.expect(t, ok3 && pr3 == .Wrong_Kind)

	// `Budget.depth` and `Budget.steps` enforcement in `query`.
	_, err_depth := build.query({&doc, nil}, &dm, {budget = {depth = 1}})
	ex_d, is_ex_d := err_depth.(tape.Exceeded)
	testing.expect(t, is_ex_d && ex_d.kind == .Depth)

	_, err_steps := build.query({&doc, nil}, &dm, {budget = {steps = 1}})
	ex_s, is_ex_s := err_steps.(tape.Exceeded)
	testing.expect(t, is_ex_s && ex_s.kind == .Steps)

	// Query over a partial document (scanned only `.a.x`): asking `.a` with `.Whole` grain yields `.Not_Loaded`,
	// while `.Exists` grain yields `.Found`.
	scan_p := []tape.Step{tape.Name("a"), tape.Name("x")}
	dm_scan, sderr := tape.demand_of([][]tape.Step{scan_p})
	testing.expect_value(t, sderr, nil)
	defer tape.destroy(&dm_scan)

	pdoc, perr := build.read_scan(doc.src, &dm_scan, &MOCK_FMT, {}, {}, context.allocator, mock_scan_rewalk, mock_bound, mock_walk_scan)
	testing.expect_value(t, perr, nil)
	defer tape.destroy(&pdoc)

	qa := []tape.Step{tape.Name("a")}
	dm_part, pderr := tape.demand_of([][]tape.Step{qa, qa}, grains = {.Whole, .Exists})
	testing.expect_value(t, pderr, nil)
	defer tape.destroy(&dm_part)

	qp, qperr := build.query({&pdoc, nil}, &dm_part)
	testing.expect_value(t, qperr, nil)
	defer tape.destroy(&qp)
	_, w_pr, w_ok := tape.answer({&qp, nil}, 0, 0)
	_, e_pr, e_ok := tape.answer({&qp, nil}, 1, 0)
	testing.expect(t, w_ok && w_pr == .Not_Loaded)
	testing.expect(t, e_ok && e_pr == .Found)
}

// `query` with `Descend` (`.. | .a`) over a wide/deep tree spills `Query_Room` cleanly, reuses bounded scratch
// across frames, and produces all matches in exact document order with zero leaks.
@(test)
query_descend_bounded_scratch_reuse :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Build a tree with 45 nested/sibling `{"a": i, "sub": {"a": i+100}}` entries (90 total `.a` answers).
	ITEMS :: 45
	sb: strings.Builder
	strings.builder_init(&sb)
	defer strings.builder_destroy(&sb)
	strings.write_byte(&sb, '[')
	for i in 0 ..< ITEMS {
		if i > 0 {
			strings.write_byte(&sb, ',')
		}
		fmt.sbprintf(&sb, `{{"a":%d,"sub":{{"a":%d}}}}`, i, i + 100)
	}
	strings.write_byte(&sb, ']')

	doc, err := mock_build_doc(strings.to_string(sb))
	testing.expect_value(t, err, nil)
	defer tape.destroy(&doc)

	path := []tape.Step{tape.Descend{}, tape.Name("a")}
	dm, derr := tape.demand_of([][]tape.Step{path})
	testing.expect_value(t, derr, nil)
	defer tape.destroy(&dm)

	// Fixed-size arena as `Options.scratch` verifies bounded scratch reuse (live/pairs/picks unwind per frame).
	arena_buf: [16384]u8
	arena: mem.Arena
	mem.arena_init(&arena, arena_buf[:])

	qdoc, qerr := build.query({&doc, nil}, &dm, {scratch = mem.arena_allocator(&arena)})
	testing.expect_value(t, qerr, nil)
	defer tape.destroy(&qdoc)

	r := tape.Reader{&qdoc, nil}
	num_buf: [16]u8
	for i in 0 ..< ITEMS {
		n0, p0, ok0 := tape.answer(r, 0, 2 * i)
		n1, p1, ok1 := tape.answer(r, 0, 2 * i + 1)
		want0 := fmt.bprintf(num_buf[:], "%d", i)
		testing.expect(t, ok0 && p0 == .Found && node_text_raw(&qdoc, n0) == want0)
		want1 := fmt.bprintf(num_buf[:], "%d", i + 100)
		testing.expect(t, ok1 && p1 == .Found && node_text_raw(&qdoc, n1) == want1)
	}
	_, _, extra := tape.answer(r, 0, 2 * ITEMS)
	testing.expect(t, !extra)
}

// Querying a partial object with both `Slice` and `All` returns `.Wrong_Kind` once for `Slice`
// without emitting a duplicate `.Not_Loaded` when `query_open` sees `tape.children` return `.Not_Loaded`.
@(test)
query_partial_object_slice_no_dup_not_loaded :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := transmute([]u8)string(`{"a":1,"b":2}`)
	sp := []tape.Step{tape.Name("a")}
	dm_scan, sderr := tape.demand_of([][]tape.Step{sp})
	testing.expect_value(t, sderr, nil)
	defer tape.destroy(&dm_scan)

	pdoc, perr := build.read_scan(src, &dm_scan, &MOCK_FMT, {}, {}, context.allocator, mock_scan_rewalk, mock_bound, mock_walk_scan)
	testing.expect_value(t, perr, nil)
	defer tape.destroy(&pdoc)
	testing.expect(t, pdoc.nodes[0].spelling & tape.CONTAINER_PARTIAL != 0)

	p_slice := []tape.Step{tape.Slice{lo = 0, hi = 1}}
	p_all := []tape.Step{tape.All{}}
	dm_q, qderr := tape.demand_of([][]tape.Step{p_slice, p_all})
	testing.expect_value(t, qderr, nil)
	defer tape.destroy(&dm_q)

	qdoc, qerr := build.query({&pdoc, nil}, &dm_q)
	testing.expect_value(t, qerr, nil)
	defer tape.destroy(&qdoc)

	r := tape.Reader{&qdoc, nil}
	// Path 0 (`Slice` on partial object): exactly ONE `.Wrong_Kind` answer, NO duplicate `.Not_Loaded`.
	_, s_p0, s_ok0 := tape.answer(r, 0, 0)
	_, _, s_ok1 := tape.answer(r, 0, 1)
	testing.expect(t, s_ok0 && s_p0 == .Wrong_Kind)
	testing.expect(t, !s_ok1)

	// Path 1 (`All` on partial object): `.Not_Loaded`.
	_, a_p0, a_ok0 := tape.answer(r, 1, 0)
	testing.expect(t, a_ok0 && a_p0 == .Not_Loaded)
}

// `query` on a document with `format == nil` respects `opts.dups = .First` and defaults to `.Last`.
@(test)
query_nil_format_respects_dups_first :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Hand-built object document with `format == nil`: `{"a":1,"b":2}`.
	// Under `All{limit: 1}`, `.First` truncates an object to its first member ("1"),
	// while `.Default` (which resolves to `.Last` when `format == nil`) keeps every member ("1", "2").
	src := transmute([]u8)string(`{"a":1,"b":2}`)
	nodes := [?]tape.Node {
		{lo = 0, n = 5, kind = .Object, role = .Value, spelling = 2},
		{lo = 2, n = 1, kind = .String, role = .Key},
		{lo = 5, n = 1, kind = .Number, role = .Value},
		{lo = 8, n = 1, kind = .String, role = .Key},
		{lo = 11, n = 1, kind = .Number, role = .Value},
	}
	doc := tape.Document{src = src, nodes = nodes[:], format = nil}

	p_all := []tape.Step{tape.All{limit = 1}}
	dm, derr := tape.demand_of([][]tape.Step{p_all})
	testing.expect_value(t, derr, nil)
	defer tape.destroy(&dm)

	// `opts.dups = .First` limits the object `All{limit = 1}` to 1 member ("1") and records `.First`.
	qf, ef := build.query({&doc, nil}, &dm, {dups = .First})
	testing.expect_value(t, ef, nil)
	defer tape.destroy(&qf)
	testing.expect(t, qf.partial != nil && qf.partial.dups == .First)
	nf0, pf0, okf0 := tape.answer({&qf, nil}, 0, 0)
	_, _, okf1 := tape.answer({&qf, nil}, 0, 1)
	testing.expect(t, okf0 && pf0 == .Found && node_text_raw(&qf, nf0) == "1")
	testing.expect(t, !okf1)

	// `opts.dups = .Default` falls back to `.Last`, so `All{limit = 1}` keeps both object members ("1", "2").
	ql, el := build.query({&doc, nil}, &dm, {})
	testing.expect_value(t, el, nil)
	defer tape.destroy(&ql)
	testing.expect(t, ql.partial != nil && ql.partial.dups == .Last)
	nl0, pl0, okl0 := tape.answer({&ql, nil}, 0, 0)
	nl1, pl1, okl1 := tape.answer({&ql, nil}, 0, 1)
	_, _, okl2 := tape.answer({&ql, nil}, 0, 2)
	testing.expect(t, okl0 && pl0 == .Found && node_text_raw(&ql, nl0) == "1")
	testing.expect(t, okl1 && pl1 == .Found && node_text_raw(&ql, nl1) == "2")
	testing.expect(t, !okl2)
}

// `frame_init` handles short (<8) inline paths, deep (>8) heap paths with `frame_level`/`frame_free`,
// and `mem.nil_allocator()` OOM without crashing.
@(test)
frame_init_short_deep_and_nil_allocator :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Short path (<8): uses inline `room`, zero heap allocation (`f.more == nil`).
	short_path := [3]tape.Step{tape.Name("a"), tape.Index(0), tape.Name("b")}
	f_short: build.Frame(build.Frame_Level)
	testing.expect_value(t, build.frame_init(&f_short, short_path[:], mem.nil_allocator()), nil)
	defer build.frame_free(&f_short)
	testing.expect(t, f_short.more == nil)
	lv3 := build.frame_level(&f_short, len(short_path))
	lv3.passed = 7
	testing.expect_value(t, build.frame_level(&f_short, 3).passed, u64(7))

	// Deep path (>=8): allocates `f.more` cleanly and frees via `frame_free`.
	deep_path: [12]tape.Step
	for i in 0 ..< len(deep_path) {
		deep_path[i] = tape.Name("x")
	}
	f_deep: build.Frame(build.Frame_Level)
	testing.expect_value(t, build.frame_init(&f_deep, deep_path[:], context.allocator), nil)
	defer build.frame_free(&f_deep)
	testing.expect(t, f_deep.more != nil && len(f_deep.more) >= len(deep_path) + 1)
	lv12 := build.frame_level(&f_deep, len(deep_path))
	lv12.object = true
	testing.expect(t, build.frame_level(&f_deep, 12).object)

	// Deep path with `mem.nil_allocator()` returns `.Out_Of_Memory` without crashing.
	f_oom: build.Frame(build.Frame_Level)
	testing.expect_value(t, build.frame_init(&f_oom, deep_path[:], mem.nil_allocator()), runtime.Allocator_Error.Out_Of_Memory)
	testing.expect(t, f_oom.more == nil)
}

// `records_validate`, `records_next`, and `records_scan` exercise `skip_bad`, `quarantine`, `max_bytes`,
// `w.again` rewalk, and `lent_keep` with mixed small/large records.
@(test)
records_validate_next_scan_features :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Line-delimited framing helper shared by validate/next/scan tests below.
	// A line starting with '!' triggers a framing fault to exercise `records_gap` + `skip_bad`!
	test_frame :: proc(r: ^tape.Records, allocator: runtime.Allocator) -> (lo, cut: u64, ok: bool) {
		_ = allocator
		n := u64(len(r.src))
		for r.pos < n && (r.src[r.pos] == '\n' || r.src[r.pos] == '\r') {
			r.pos += 1
		}
		if r.pos >= n {
			r.at = .Done
			return 0, 0, false
		}
		lo = r.pos
		cut = lo
		for cut < n && r.src[cut] != '\n' {
			cut += 1
		}
		if r.src[lo] == '!' {
			// Signal a framing error at `lo`; `r.skip` will recover past `cut`.
			r.err = tape.Fault{at = lo, rules = &MOCK_RULES, kind = .Bad_Char}
			r.at = .Done
			return 0, 0, false
		}
		r.pos = cut + 1 if cut < n else n
		return lo, cut, true
	}

	test_skip :: proc(r: ^tape.Records) -> (tape.Bad_Record, bool) {
		if r.err == nil {
			return {}, false
		}
		lo := r.pos
		n := u64(len(r.src))
		hi := lo
		for hi < n && r.src[hi] != '\n' {
			hi += 1
		}
		bad := tape.Bad_Record{lo = lo, hi = hi, err = r.err, text = r.src[lo:hi]}
		r.pos = hi + 1 if hi < n else n
		r.err = nil
		r.at = .Open if r.pos < n else .Done
		return bad, true
	}

	val_walk :: proc(r: ^tape.Records, lo, cut: u64, alone: bool, h: ^hook.No_Hooks, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk {
		_, _, _ = alone, allocator, ctx
		return {res = mw.rewalk(r.src[:cut], lo, mw.BUILD_FACTS, h, regs, hook.no_hook, tape.read_depth(r.opts)), hi = cut, ok = true}
	}

	next_walk :: proc(r: ^tape.Records, lo, cut: u64, alone: bool, h: ^hook.No_Hooks, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk {
		_, _ = allocator, ctx
		res := mw.rewalk(r.src[:cut], lo, mw.BUILD_FACTS, h, regs, hook.no_hook, tape.read_depth(r.opts))
		needs_again := u8(res) == 0 && !alone && cut - lo >= 3 && r.src[lo + 2] == 'r'
		return {res = res, hi = cut, again = needs_again, ok = true}
	}

	scan_walk :: proc(r: ^tape.Records, lo, cut: u64, alone: bool, h: ^build.Scanner, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk {
		_, _ = allocator, ctx
		res := mw.rewalk(r.src[:cut], lo, mw.BUILD_FACTS, h, regs, build.scanner_hook, tape.read_depth(r.opts))
		needs_again := u8(res) == 0 && !alone && cut - lo >= 3 && r.src[lo + 2] == 'r'
		return {res = res, hi = cut, again = needs_again, ok = true}
	}

	// 1. `records_validate` with `skip_bad` + `quarantine`: records 0 & 3 valid, record 1 framing fault (`!bad`), record 2 walk fault (`{bad`).
	stream1 := transmute([]u8)string("{\"a\":1}\n!framing_bad\n{bad\n{\"a\":2}\n")
	q1: [dynamic]tape.Bad_Record
	defer delete(q1)
	r1 := tape.Records{src = stream1, framing = .Lines, skip_bad = true, quarantine = &q1, skip = test_skip}
	defer tape.destroy(&r1)
	out1: [4]tape.Record
	n1 := build.records_validate(&r1, out1[:], &MOCK_FMT, &MOCK_RULES, context.allocator, test_frame, val_walk)
	testing.expect_value(t, n1, 2)
	testing.expect_value(t, r1.index, u64(4))
	testing.expect_value(t, r1.err, nil)
	testing.expect_value(t, len(q1), 2)
	testing.expect_value(t, string(q1[0].text), "!framing_bad")
	testing.expect_value(t, string(q1[1].text), "{bad")

	// 2. `records_next` with `quarantine` + `skip_bad` + `again = true`: bad records go to quarantine, only valid emitted!
	stream2 := transmute([]u8)string("{\"k\":10}\n!skip_me\n{\"r\":1,\"k\":20}\n{broken\n{\"k\":30}\n")
	q2: [dynamic]tape.Bad_Record
	defer delete(q2)
	r2 := tape.Records{src = stream2, framing = .Lines, skip_bad = true, quarantine = &q2, skip = test_skip}
	defer tape.destroy(&r2)
	out2: [5]tape.Record
	n2 := build.records_next(&r2, out2[:], &MOCK_FMT, &MOCK_RULES, context.allocator, test_frame, next_walk)
	testing.expect_value(t, n2, 3)
	testing.expect_value(t, r2.index, u64(5))
	testing.expect_value(t, len(q2), 2)
	testing.expect_value(t, string(stream2[out2[0].lo:out2[0].hi]), `{"k":10}`)
	testing.expect_value(t, string(stream2[out2[1].lo:out2[1].hi]), `{"r":1,"k":20}`)
	testing.expect_value(t, string(stream2[out2[2].lo:out2[2].hi]), `{"k":30}`)

	// 3. `max_bytes` enforcement produces `record_too_long` (`Too_Wide`, `records.too_long`).
	r_wide := tape.Records{src = transmute([]u8)string("{\"k\":1}\n{\"k\":1234567890}\n"), framing = .Lines, max_bytes = 10}
	defer tape.destroy(&r_wide)
	out_w: [4]tape.Record
	nw := build.records_next(&r_wide, out_w[:], &MOCK_FMT, &MOCK_RULES, context.allocator, test_frame, next_walk)
	testing.expect_value(t, nw, 1)
	wflt, w_is_flt := r_wide.err.(tape.Fault)
	testing.expect(t, w_is_flt && wflt.kind == .Too_Wide)
	testing.expect_value(t, tape.fault_rule(wflt).code, "too_long")

	// 4. `records_scan` with `quarantine`, `skip_bad`, `again = true`, and mixed small/large records (`lent_keep`).
	sb: strings.Builder
	strings.builder_init(&sb)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, `{"k":1}`)
	strings.write_byte(&sb, '\n')
	strings.write_string(&sb, "!bad_frame\n")
	// Large record (>64 nodes) triggers `lent` growth in `records_scan` + `lent_keep`.
	strings.write_string(&sb, `{"r":0,"k":[`)
	for i in 0 ..< 85 {
		if i > 0 {
			strings.write_byte(&sb, ',')
		}
		fmt.sbprintf(&sb, "%d", i)
	}
	strings.write_string(&sb, "]}\n")
	strings.write_string(&sb, "{bad_walk\n")
	strings.write_string(&sb, `{"k":99}`)
	strings.write_byte(&sb, '\n')
	strings.write_string(&sb, `{"k":[`)
	for i in 0 ..< 70 {
		if i > 0 { strings.write_byte(&sb, ',') }
		fmt.sbprintf(&sb, "%d", i + 100)
	}
	strings.write_string(&sb, "]}\n")
	stream4 := transmute([]u8)strings.to_string(sb)

	pk := []tape.Step{tape.Name("k")}
	dm, derr := tape.demand_of([][]tape.Step{pk})
	testing.expect_value(t, derr, nil)
	defer tape.destroy(&dm)

	q4: [dynamic]tape.Bad_Record
	defer delete(q4)
	r4 := tape.Records{src = stream4, framing = .Lines, skip_bad = true, quarantine = &q4, skip = test_skip}
	defer tape.destroy(&r4)
	out4: [6]tape.Record
	docs4: [6]tape.Document
	n4 := build.records_scan(&r4, &dm, out4[:], docs4[:], &MOCK_FMT, &MOCK_RULES, {}, context.allocator, mock_scan_rewalk, mock_bound, test_frame, scan_walk)
	testing.expect_value(t, n4, 4)
	testing.expect_value(t, r4.err, nil)
	testing.expect_value(t, len(q4), 2)
	a40, p40, ok40 := tape.answer({&docs4[0], nil}, 0, 0)
	a41, p41, ok41 := tape.answer({&docs4[1], nil}, 0, 0)
	a42, p42, ok42 := tape.answer({&docs4[2], nil}, 0, 0)
	a43, p43, ok43 := tape.answer({&docs4[3], nil}, 0, 0)
	testing.expect(t, ok40 && p40 == .Found && node_text_raw(&docs4[0], a40) == "1")
	testing.expect(t, ok41 && p41 == .Found && tape.child_count(&docs4[1], a41, docs4[1].nodes[a41]) == 85)
	testing.expect(t, ok42 && p42 == .Found && node_text_raw(&docs4[2], a42) == "99")
	testing.expect(t, ok43 && p43 == .Found && tape.child_count(&docs4[3], a43, docs4[3].nodes[a43]) == 70)
}

// `query` stops early once every limited path reaches its `limit`, avoiding visiting/storing remaining matches.
@(test)
query_limit_early_stop :: proc(t: ^testing.T) {
	testkit.deadline(t)
	ITEMS :: 500
	sb: strings.Builder
	strings.builder_init(&sb)
	defer strings.builder_destroy(&sb)
	strings.write_byte(&sb, '[')
	for i in 0 ..< ITEMS {
		if i > 0 {
			strings.write_byte(&sb, ',')
		}
		fmt.sbprintf(&sb, `{{"id":%d,"sub":{{"v":%d}}}}`, i, i)
	}
	strings.write_byte(&sb, ']')

	doc, err := mock_build_doc(strings.to_string(sb))
	testing.expect_value(t, err, nil)
	defer tape.destroy(&doc)

	p_sub_v := []tape.Step{tape.All{}, tape.Name("sub"), tape.Name("v")}
	dm1, derr1 := tape.demand_of([][]tape.Step{p_sub_v}, limits = {1})
	testing.expect_value(t, derr1, nil)
	defer tape.destroy(&dm1)

	// Tight step budget (`steps = 5`) proves early stop (walking all 500 elements would open 1,001 containers!).
	q_tight, qerr1 := build.query({&doc, nil}, &dm1, {budget = {steps = 5}})
	testing.expect_value(t, qerr1, nil)
	defer tape.destroy(&q_tight)

	q_full, qerr2 := build.query({&doc, nil}, &dm1)
	testing.expect_value(t, qerr2, nil)
	defer tape.destroy(&q_full)

	a0, pr0, ok0 := tape.answer({&q_tight, nil}, 0, 0)
	_, _, extra0 := tape.answer({&q_tight, nil}, 0, 1)
	f0, fpr0, fok0 := tape.answer({&q_full, nil}, 0, 0)
	testing.expect(t, ok0 && pr0 == .Found && node_text_raw(&q_tight, a0) == "0" && !extra0)
	testing.expect(t, fok0 && fpr0 == .Found && a0 == f0)

	// Multi-path all-limited with an early `.Wrong_Kind` still stops early and stays exact.
	p_miss := []tape.Step{tape.Name("missing")}
	dm2, derr2 := tape.demand_of([][]tape.Step{p_miss, p_sub_v}, limits = {1, 1})
	testing.expect_value(t, derr2, nil)
	defer tape.destroy(&dm2)

	q2, qerr3 := build.query({&doc, nil}, &dm2, {budget = {steps = 5}})
	testing.expect_value(t, qerr3, nil)
	defer tape.destroy(&q2)
	_, m_pr, m_ok := tape.answer({&q2, nil}, 0, 0)
	v2, v2_pr, v2_ok := tape.answer({&q2, nil}, 1, 0)
	_, _, v2_extra := tape.answer({&q2, nil}, 1, 1)
	testing.expect(t, m_ok && m_pr == .Wrong_Kind)
	testing.expect(t, v2_ok && v2_pr == .Found && node_text_raw(&q2, v2) == "0" && !v2_extra)

	// Mixed limited + unlimited paths: limited path caps at 1 while unlimited path visits all 500 elements.
	p_id := []tape.Step{tape.All{}, tape.Name("id")}
	dm3, derr3 := tape.demand_of([][]tape.Step{p_sub_v, p_id}, limits = {1, 0})
	testing.expect_value(t, derr3, nil)
	defer tape.destroy(&dm3)

	q3, qerr4 := build.query({&doc, nil}, &dm3)
	testing.expect_value(t, qerr4, nil)
	defer tape.destroy(&q3)
	v3, v3_pr, v3_ok := tape.answer({&q3, nil}, 0, 0)
	_, _, v3_extra := tape.answer({&q3, nil}, 0, 1)
	last_id, last_pr, last_ok := tape.answer({&q3, nil}, 1, ITEMS - 1)
	_, _, past_id := tape.answer({&q3, nil}, 1, ITEMS)
	testing.expect(t, v3_ok && v3_pr == .Found && node_text_raw(&q3, v3) == "0" && !v3_extra)
	testing.expect(t, last_ok && last_pr == .Found && node_text_raw(&q3, last_id) == "499" && !past_id)
}

// `query` direct leaf-step fast paths (`Name`, `Index`, flat/nested `All`), single-path 8-byte buffer,
// walking-frame `all_only` cache, duplicate policies, partial/`.Held` docs, budgets, and deep prefixes.
@(test)
query_fast_paths_and_edge_cases :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Flat & nested objects/arrays exceeding `Query_Room` (>512 simple answers, >256 multi-path answers).
	{
		sb: strings.Builder
		strings.builder_init(&sb)
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, `{"logs":[`)
		for i in 0 ..< 120 {
			if i > 0 { strings.write_byte(&sb, ',') }
			if i % 5 == 0 {
				fmt.sbprintf(&sb, `{{"id":"id%d","nested":{{"v":%d}},"empty":{{}},"arr":[1,2],"n":%d}}`, i, i, i * 10)
			} else {
				fmt.sbprintf(&sb, `{{"id":"id%d","a":%d,"b":%d,"c":%d,"d":%d,"e":%d}}`, i, i, i + 1, i + 2, i + 3, i + 4)
			}
		}
		strings.write_string(&sb, `],"empty_obj":{},"empty_arr":[],"flat_arr":[10,20,30],"nest_arr":[[1,2],{},3]}`)
		doc, err := mock_build_doc(strings.to_string(sb))
		testing.expect_value(t, err, nil)
		defer tape.destroy(&doc)

		p_id := []tape.Step{tape.Name("logs"), tape.All{}, tape.Name("id")}
		dm_id, e1 := tape.demand_of([][]tape.Step{p_id})
		testing.expect_value(t, e1, nil)
		defer tape.destroy(&dm_id)

		q_id, qe1 := build.query({&doc, nil}, &dm_id)
		testing.expect_value(t, qe1, nil)
		defer tape.destroy(&q_id)
		buf: [16]u8
		for i in 0 ..< 120 {
			n, pr, ok := tape.answer({&q_id, nil}, 0, i)
			testing.expect(t, ok && pr == .Found && node_text_raw(&q_id, n) == fmt.bprintf(buf[:], "id%d", i))
		}
		_, _, extra_id := tape.answer({&q_id, nil}, 0, 120)
		testing.expect(t, !extra_id)

		p_all_all := []tape.Step{tape.Name("logs"), tape.All{}, tape.All{}}
		dm_aa, e2 := tape.demand_of([][]tape.Step{p_all_all})
		testing.expect_value(t, e2, nil)
		defer tape.destroy(&dm_aa)

		q_aa, qe2 := build.query({&doc, nil}, &dm_aa)
		testing.expect_value(t, qe2, nil)
		defer tape.destroy(&q_aa)
		// 24 nested entries * 5 members + 96 flat entries * 6 members = 696 answers.
		testing.expect_value(t, int(q_aa.partial.starts[1]), 696)
		n_first, p_first, ok_first := tape.answer({&q_aa, nil}, 0, 0)
		n_last, p_last, ok_last := tape.answer({&q_aa, nil}, 0, 695)
		testing.expect(t, ok_first && p_first == .Found && node_text_raw(&q_aa, n_first) == "id0")
		testing.expect(t, ok_last && p_last == .Found && node_text_raw(&q_aa, n_last) == "123")

		dm_multi, e3 := tape.demand_of([][]tape.Step{
			p_all_all, p_id,
			{tape.Name("empty_obj"), tape.All{}}, {tape.Name("empty_arr"), tape.All{}},
			{tape.Name("flat_arr"), tape.All{}}, {tape.Name("nest_arr"), tape.All{}},
			{tape.Name("flat_arr"), tape.Index(-1)}, {tape.Name("flat_arr"), tape.Index(-10)},
		})
		testing.expect_value(t, e3, nil)
		defer tape.destroy(&dm_multi)

		q_multi, qe3 := build.query({&doc, nil}, &dm_multi)
		testing.expect_value(t, qe3, nil)
		defer tape.destroy(&q_multi)
		rm := tape.Reader{&q_multi, nil}
		want_counts := [?]int{696, 120, 0, 0, 3, 3}
		for wc, i in want_counts {
			testing.expect_value(t, int(q_multi.partial.starts[i + 1] - q_multi.partial.starts[i]), wc)
		}
		nn, pn, okn := tape.answer(rm, 6, 0)
		testing.expect(t, okn && pn == .Found && node_text_raw(&q_multi, nn) == "30")
		_, po, oko := tape.answer(rm, 7, 0)
		testing.expect(t, oko && po == .Missing)
	}

	// 2. Duplicate policies (`.First`, `.Last`, `.Group`) on `Name` and `All`.
	{
		doc, err := mock_build_doc(`{"a":1,"a":2,"b":3}`)
		testing.expect_value(t, err, nil)
		defer tape.destroy(&doc)

		dm_a, e1 := tape.demand_of([][]tape.Step{{tape.Name("a")}})
		testing.expect_value(t, e1, nil)
		defer tape.destroy(&dm_a)
		dup_cases := [?]struct{ d: tape.Duplicates, want: []string }{
			{.First, {"1"}}, {.Last, {"2"}}, {.Group, {"1", "2"}},
		}
		for dc in dup_cases {
			qd, ed := build.query({&doc, nil}, &dm_a, {dups = dc.d})
			testing.expect_value(t, ed, nil)
			defer tape.destroy(&qd)
			for w, idx in dc.want {
				nd, pd, okd := tape.answer({&qd, nil}, 0, idx)
				testing.expect(t, okd && pd == .Found && node_text_raw(&qd, nd) == w)
			}
			_, _, more := tape.answer({&qd, nil}, 0, len(dc.want))
			testing.expect(t, !more)
		}

		// `All{}` returns all 3 members in source order under `.First`, `.Last`, and `.Group`.
		dm_all, e2 := tape.demand_of([][]tape.Step{{tape.All{}}})
		testing.expect_value(t, e2, nil)
		defer tape.destroy(&dm_all)
		for dups in ([3]tape.Duplicates{.First, .Last, .Group}) {
			qa, ea := build.query({&doc, nil}, &dm_all, {dups = dups})
			testing.expect_value(t, ea, nil)
			defer tape.destroy(&qa)
			testing.expect_value(t, int(qa.partial.starts[1]), 3)
		}
	}

	// 3. Depth, steps, and memory budgets on direct leaf steps (including empty containers).
	{
		doc, err := mock_build_doc(`{"a":{},"b":[1,2]}`)
		testing.expect_value(t, err, nil)
		defer tape.destroy(&doc)

		for steps in ([3][]tape.Step{
			{tape.Name("a"), tape.All{}},
			{tape.Name("a"), tape.Name("x")},
			{tape.Name("b"), tape.Index(0)},
		}) {
			dm, derr := tape.demand_of([][]tape.Step{steps})
			testing.expect_value(t, derr, nil)
			defer tape.destroy(&dm)

			_, ed := build.query({&doc, nil}, &dm, {budget = {depth = 1}})
			exd, okd := ed.(tape.Exceeded)
			testing.expect(t, okd && exd.kind == .Depth)

			_, es := build.query({&doc, nil}, &dm, {budget = {steps = 1}})
			exs, oks := es.(tape.Exceeded)
			testing.expect(t, oks && exs.kind == .Steps)
		}

		// Tight memory budget returns `Exceeded{.Memory}` cleanly without leaks.
		p_all := []tape.Step{tape.Name("b"), tape.All{}}
		dm_b, db_err := tape.demand_of([][]tape.Step{p_all})
		testing.expect_value(t, db_err, nil)
		defer tape.destroy(&dm_b)
		_, em := build.query({&doc, nil}, &dm_b, {budget = {memory = 16}})
		exm, okm := em.(tape.Exceeded)
		testing.expect(t, okm && exm.kind == .Memory)
	}

	// 4. Deep demand with non-deep `All{}` prefix (`[Name("a"), All{}, Descend{}, Name("x")]`) must not
	//    skip `dn.descend` on the `All{}` frame.
	{
		doc, err := mock_build_doc(`{"a":[{"x":1,"sub":{"x":2}},{"sub":{"deep":{"x":3}}}]}`)
		testing.expect_value(t, err, nil)
		defer tape.destroy(&doc)

		p_deep := []tape.Step{tape.Name("a"), tape.All{}, tape.Descend{}, tape.Name("x")}
		dm, derr := tape.demand_of([][]tape.Step{p_deep})
		testing.expect_value(t, derr, nil)
		defer tape.destroy(&dm)

		qdoc, qerr := build.query({&doc, nil}, &dm)
		testing.expect_value(t, qerr, nil)
		defer tape.destroy(&qdoc)
		r := tape.Reader{&qdoc, nil}
		n0, pr0, ok0 := tape.answer(r, 0, 0)
		n1, pr1, ok1 := tape.answer(r, 0, 1)
		n2, pr2, ok2 := tape.answer(r, 0, 2)
		_, _, ok3 := tape.answer(r, 0, 3)
		testing.expect(t, ok0 && pr0 == .Found && node_text_raw(&qdoc, n0) == "1")
		testing.expect(t, ok1 && pr1 == .Found && node_text_raw(&qdoc, n1) == "2")
		testing.expect(t, ok2 && pr2 == .Found && node_text_raw(&qdoc, n2) == "3")
		testing.expect(t, !ok3)
	}

	// 5. Partial array queried with `[All{}, Name("id")]` (`all_only` frame hitting omitted `.Not_Loaded` slot).
	{
		src := transmute([]u8)string(`[{"id":1},{"id":2},{"id":3}]`)
		p_idx := []tape.Step{tape.Index(1)}
		dm_scan, e1 := tape.demand_of([][]tape.Step{p_idx})
		testing.expect_value(t, e1, nil)
		defer tape.destroy(&dm_scan)
		pdoc, perr := build.read_scan(src, &dm_scan, &MOCK_FMT, {}, {}, context.allocator, mock_scan_rewalk, mock_bound, mock_walk_scan)
		testing.expect_value(t, perr, nil)
		defer tape.destroy(&pdoc)

		p_q := []tape.Step{tape.All{}, tape.Name("id")}
		dm_q, e2 := tape.demand_of([][]tape.Step{p_q})
		testing.expect_value(t, e2, nil)
		defer tape.destroy(&dm_q)
		qdoc, qerr := build.query({&pdoc, nil}, &dm_q)
		testing.expect_value(t, qerr, nil)
		defer tape.destroy(&qdoc)
		r := tape.Reader{&qdoc, nil}
		_, pr0, ok0 := tape.answer(r, 0, 0)
		n1, pr1, ok1 := tape.answer(r, 0, 1)
		_, pr2, ok2 := tape.answer(r, 0, 2)
		_, _, ok3 := tape.answer(r, 0, 3)
		testing.expect(t, ok0 && pr0 == .Not_Loaded)
		testing.expect(t, ok1 && pr1 == .Found && node_text_raw(&qdoc, n1) == "2")
		testing.expect(t, ok2 && pr2 == .Not_Loaded)
		testing.expect(t, !ok3)
	}

	// 6. `.Held` document queried with `All{}` and `Name` fast paths.
	{
		doc, err := mock_build_doc(`{"a":1,"b":2}`)
		testing.expect_value(t, err, nil)
		defer tape.destroy(&doc)
		held := [1]tape.Held_Span{{lo = 0, at = 0}}
		ext, eerr := tape.ext_make(tape.Doc_Ext{held = held[:]}, doc.allocator)
		testing.expect_value(t, eerr, nil)
		doc.ext = ext
		doc.flags += {.Held}

		p_all := []tape.Step{tape.All{}}
		p_b := []tape.Step{tape.Name("b")}
		dm_all, e1 := tape.demand_of([][]tape.Step{p_all})
		testing.expect_value(t, e1, nil)
		defer tape.destroy(&dm_all)
		qa, qaerr := build.query({&doc, nil}, &dm_all)
		testing.expect_value(t, qaerr, nil)
		defer tape.destroy(&qa)
		testing.expect_value(t, int(qa.partial.starts[1]), 2)

		dm_b, e2 := tape.demand_of([][]tape.Step{p_b})
		testing.expect_value(t, e2, nil)
		defer tape.destroy(&dm_b)
		qb, qberr := build.query({&doc, nil}, &dm_b)
		testing.expect_value(t, qberr, nil)
		defer tape.destroy(&qb)
		nb, pb, okb := tape.answer({&qb, nil}, 0, 0)
		testing.expect(t, okb && pb == .Found && node_text_raw(&qb, nb) == "2")
	}
}

// `query_emit_all_loop` on an object containing container keys (`[1, 2]` and `{"k": 3}`) must advance past
// each container key with its subtree size instead of `k + 1`.
@(test)
query_all_on_object_with_container_keys :: proc(t: ^testing.T) {
	testkit.deadline(t)

	src := transmute([]u8)string("12firstk3secondsthird")
	doc_nodes := [?]tape.Node{
		{lo = 0, n = 11, kind = .Object, role = .Value, spelling = 3},
		// Member 0: key `[1, 2]` (3 nodes) -> value `"first"` (at index 4)
		{lo = 0, n = 3, kind = .Array, role = .Key, spelling = 2},
		{lo = 0, n = 1, kind = .Number, role = .Value},
		{lo = 1, n = 1, kind = .Number, role = .Value},
		{lo = 2, n = 5, kind = .String, role = .Value},
		// Member 1: key `{"k": 3}` (3 nodes) -> value `"second"` (at index 8)
		{lo = 7, n = 3, kind = .Object, role = .Key, spelling = 1},
		{lo = 7, n = 1, kind = .String, role = .Key},
		{lo = 8, n = 1, kind = .Number, role = .Value},
		{lo = 9, n = 6, kind = .String, role = .Value},
		// Member 2: scalar key `"s"` -> value `"third"` (at index 11)
		{lo = 15, n = 1, kind = .String, role = .Key},
		{lo = 16, n = 5, kind = .String, role = .Value},
	}
	doc := tape.Document{src = src, nodes = doc_nodes[:], format = &MOCK_FMT}
	expect_all_values :: proc(t: ^testing.T, qdoc: ^tape.Document, path: int, label: string) {
		want := [?]string{"first", "second", "third"}
		for w, idx in want {
			n, pr, ok := tape.answer({qdoc, nil}, path, idx)
			testing.expectf(t, ok && pr == .Found && node_text_raw(qdoc, n) == w, "%s All[%d]: got %q want %q", label, idx, node_text_raw(qdoc, n), w)
		}
		_, _, extra := tape.answer({qdoc, nil}, path, len(want))
		testing.expect(t, !extra)
	}

	// 1. Single-path SIMPLE fast path (`All{}`).
	{
		dm, derr := tape.demand_of([][]tape.Step{{tape.All{}}})
		testing.expect_value(t, derr, nil)
		defer tape.destroy(&dm)
		qdoc, qerr := build.query({&doc, nil}, &dm)
		testing.expect_value(t, qerr, nil)
		defer tape.destroy(&qdoc)
		expect_all_values(t, &qdoc, 0, "simple")
	}

	// 2. Multi-path non-SIMPLE `query_emit_all_loop` (empty root path `{}` alongside `{All{}}`).
	{
		dm, derr := tape.demand_of([][]tape.Step{{}, {tape.All{}}})
		testing.expect_value(t, derr, nil)
		defer tape.destroy(&dm)
		qdoc, qerr := build.query({&doc, nil}, &dm)
		testing.expect_value(t, qerr, nil)
		defer tape.destroy(&qdoc)
		nr, pr, okr := tape.answer({&qdoc, nil}, 0, 0)
		testing.expect(t, okr && pr == .Found && nr == tape.ROOT)
		expect_all_values(t, &qdoc, 1, "multi")
	}
}

// Regression guards for `query` nil inputs, `held_path_open` under `nil_allocator`, and `can_parallel_records` bounds.
@(test)
query_nil_guards_held_path_oom_and_parallel_bounds :: proc(t: ^testing.T) {
	testkit.deadline(t)
	doc, derr := mock_build_doc(`{"a":[1,2]}`)
	testing.expect_value(t, derr, nil)
	defer tape.destroy(&doc)

	p0 := []tape.Step{tape.Name("a")}
	dm, dm_err := tape.demand_of([][]tape.Step{p0})
	testing.expect_value(t, dm_err, nil)
	defer tape.destroy(&dm)

	// 1. `query` rejects nil `r.doc` and nil `demand` cleanly without panicking.
	_, err_nil_doc := build.query({nil, nil}, &dm)
	bd1, is_bd1 := err_nil_doc.(tape.Bad_Option)
	testing.expect(t, is_bd1 && bd1.option == "doc")

	_, err_nil_dm := build.query({&doc, nil}, nil)
	bd2, is_bd2 := err_nil_dm.(tape.Bad_Option)
	testing.expect(t, is_bd2 && bd2.option == "demand")

	// 2. `held_path_open` with >4 matched targets under `nil_allocator` fails cleanly with `.Out_Of_Memory`.
	wide_doc, werr := mock_build_doc(`{"k":[1],"k":[2],"k":[3],"k":[4],"k":[5]}`)
	testing.expect_value(t, werr, nil)
	defer tape.destroy(&wide_doc)
	hp: build.Held_Path
	defer build.held_path_destroy(&hp)
	ok_wide := build.held_path_open(&hp, &wide_doc, &MOCK_RULES, .Elements, .All, []tape.Step{tape.Name("k")}, mem.nil_allocator())
	testing.expect(t, !ok_wide && hp.count == 0)
	testing.expect_value(t, hp.end_err, tape.Error(runtime.Allocator_Error.Out_Of_Memory))

	// 3. `held_path_open` exceeding 16-frame inline stack under `nil_allocator` fails cleanly with `.Out_Of_Memory`.
	sb: strings.Builder
	strings.builder_init(&sb)
	defer strings.builder_destroy(&sb)
	for _ in 0 ..< 20 {
		strings.write_string(&sb, `{"a":`)
	}
	strings.write_string(&sb, `[1]`)
	for _ in 0 ..< 20 {
		strings.write_byte(&sb, '}')
	}
	deep_doc, deep_err := mock_build_doc(strings.to_string(sb))
	testing.expect_value(t, deep_err, nil)
	defer tape.destroy(&deep_doc)
	deep_path: [20]tape.Step
	for i in 0 ..< 20 {
		deep_path[i] = tape.Name("a")
	}
	hp_deep: build.Held_Path
	defer build.held_path_destroy(&hp_deep)
	ok_deep := build.held_path_open(&hp_deep, &deep_doc, &MOCK_RULES, .Elements, .First, deep_path[:], mem.nil_allocator())
	testing.expect(t, !ok_deep)
	testing.expect_value(t, hp_deep.end_err, tape.Error(runtime.Allocator_Error.Out_Of_Memory))

	// 4. `can_parallel_records` with `r.pos > len(r.src)` returns false instead of underflowing.
	runner := tape.Runner{
		threads = 2,
		start   = proc(_: rawptr, _: int, _: proc(rawptr), _: rawptr) {},
		finish  = proc(_: rawptr) {},
	}
	rec := tape.Records{
		src  = transmute([]u8)string("short"),
		pos  = 100,
		opts = {runner = &runner},
	}
	testing.expect(t, !build.can_parallel_records(&rec, 128))

	// 5. Columnar demand guards: `ncols < 0`, `s.limit` overflow, and negative `total_rows`.
	_, _, _, nerr := build.alloc_flat_table_nodes(1, -1, {}, 1 << 20, context.allocator)
	nex, is_nex := nerr.(tape.Exceeded)
	testing.expect(t, is_nex && nex.kind == .Nodes)
	dm_lim, _ := tape.demand_of([][]tape.Step{{tape.Slice{lo = 2, hi = 10, limit = max(i32)}}})
	defer tape.destroy(&dm_lim)
	cm :: proc "contextless" (_: rawptr, _: int, _: string) -> bool { return false }
	keep1: [1]bool
	plim := build.analyze_columnar_demand(&dm_lim, 10, keep1[:], rawptr(nil), cm)
	pneg := build.analyze_columnar_demand(&dm_lim, -5, keep1[:], rawptr(nil), cm)
	testing.expect(t, plim.row_lo == 2 && plim.row_hi == 10 && pneg.row_lo == 0 && pneg.row_hi == 0)
	empty_doc: tape.Document
	testing.expect_value(t, build.finalize_pruned_row(&empty_doc, 1, nil, context.allocator), nil)

	// 6. B041 C1: `records_scan_chunks` refuses parallel slab allocation when `budget.memory != 0`.
	big := make([]u8, max(tape.PARALLEL_RECORDS_FROM, 8))
	defer delete(big)
	rs := tape.Records{src = big, opts = {runner = &runner, budget = {memory = 4096}}}
	plan_win :: proc(r: ^tape.Records, limit: int, chunks: []tape.Record_Chunk, _: rawptr) -> (int, int, int, bool) {
		chunks[0] = {lo = 0, hi = 1, count = 1, offset = 0, limit = 1}
		chunks[1] = {lo = 1, hi = 2, count = 1, offset = 1, limit = 1}
		return 2, 2, 64, true
	}
	run_sw :: proc(_: rawptr, w: ^build.Scan_Worker, _: int) { w.chunks[0].done, w.chunks[0].end_pos = 1, 1 }
	sn, sdone := build.records_scan_chunks(&rs, &MOCK_FMT, &dm, nil, '\n', 64, context.allocator, nil, nil, nil, run_sw, plan_win)
	testing.expect(t, sn == 0 && !sdone)

	// 7. B041 C2: `records_validate_chunks` preserves `c.fatal` when `out` fills at EOF.
	rv := tape.Records{src = big[:8], opts = {runner = &runner}}
	vchunks := [2]tape.Record_Chunk{{lo = 0, hi = 8, count = 1}, {lo = 8, hi = 8}}
	vout: [1]tape.Record
	run_vw :: proc(_: rawptr, w: ^build.Validate_Worker) {
		_, _ = append(&w.bads[0].entries, build.Bad_Entry{rec = {lo = 0, hi = 8}, index_after = 1, pos_after = 8})
		w.chunks[0].fatal = tape.Exceeded{kind = .Steps}
	}
	vn, vdone := build.records_validate_chunks(&rv, vout[:], vchunks[:], context.allocator, nil, run_vw)
	testing.expect(t, vn == 1 && vdone && rv.at == .Done && rv.err != nil)
}
