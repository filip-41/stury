package build_test

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"
import mt "stury:testkit/mock_tape"
import testkit "stury:testkit/util"

// `read_scan` single/multi-path queries, `.Whole`/`.Keys`/`.Exists` grains, answer limits, `stop_early`, and `nil_allocator` OOM.
@(test)
scan_single_and_multi_path :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := transmute([]u8)string(`{"a":{"x":1,"y":2},"b":[10,20,30],"c":true}`)
	p0 := []tape.Step{tape.Name("a"), tape.Name("y")}
	p1 := []tape.Step{tape.Name("b"), tape.All{}}
	p2 := []tape.Step{tape.Name("a")}
	p3 := []tape.Step{tape.Name("missing")}

	dm, derr := tape.demand_of(
		[][]tape.Step{p0, p1, p2, p3},
		grains = {.Whole, .Whole, .Keys, .Exists},
		limits = {0, 2, 0, 0},
	)
	testing.expect_value(t, derr, nil)
	defer tape.destroy(&dm)

	doc, err := build.read_scan(src, &dm, &MOCK_FMT, {}, {}, context.allocator, mock_scan_rewalk, mock_bound, mock_walk_scan)
	testing.expect_value(t, err, nil)
	defer tape.destroy(&doc)

	r := tape.Reader{&doc, nil}
	// Path 0: `.a.y` -> "2"
	n0, pres0, ok0 := tape.answer(r, 0, 0)
	testing.expect(t, ok0 && pres0 == .Found && node_text_raw(&doc, n0) == "2")
	_, _, more0 := tape.answer(r, 0, 1)
	testing.expect(t, !more0)

	// Path 1: `.b[]` limited to 2 answers -> "10", "20"
	n10, pres10, ok10 := tape.answer(r, 1, 0)
	n11, pres11, ok11 := tape.answer(r, 1, 1)
	_, _, more1 := tape.answer(r, 1, 2)
	testing.expect(t, ok10 && pres10 == .Found && node_text_raw(&doc, n10) == "10")
	testing.expect(t, ok11 && pres11 == .Found && node_text_raw(&doc, n11) == "20")
	testing.expect(t, !more1)

	// Path 2: `.a` with `.Keys` grain -> Found object with keys "x" and "y"
	n2, pres2, ok2 := tape.answer(r, 2, 0)
	testing.expect(t, ok2 && pres2 == .Found && doc.nodes[n2].kind == .Object)

	// Path 3: `.missing` -> `.Missing`
	_, pres3, ok3 := tape.answer(r, 3, 0)
	testing.expect(t, ok3 && pres3 == .Missing)

	// `stop_early` under `.First` stops early and marks `.Stopped` on a single-path scan.
	sp := []tape.Step{tape.Name("a"), tape.Name("x")}
	dm_stop, serr := tape.demand_of([][]tape.Step{sp})
	testing.expect_value(t, serr, nil)
	defer tape.destroy(&dm_stop)

	doc_stop, err_stop := build.read_scan(src, &dm_stop, &MOCK_FMT, {stop_early = true}, {dups = .First}, context.allocator, mock_scan_rewalk, mock_bound, mock_walk_scan)
	testing.expect_value(t, err_stop, nil)
	defer tape.destroy(&doc_stop)
	testing.expect(t, .Stopped in doc_stop.flags)
	ns, ps, oks := tape.answer({&doc_stop, nil}, 0, 0)
	testing.expect(t, oks && ps == .Found && node_text_raw(&doc_stop, ns) == "1")

	// `nil_allocator` OOM without crash.
	doc_oom, err_oom := build.read_scan(src, &dm_stop, &MOCK_FMT, {}, {}, mem.nil_allocator(), mock_scan_rewalk, mock_bound, mock_walk_scan)
	defer tape.destroy(&doc_oom)
	testing.expect_value(t, err_oom, tape.Error(runtime.Allocator_Error.Out_Of_Memory))
}

// `{Descend{}, All{limit: 1}}` over `[0, [10, 20]]` must not let `scan_cut` settle the path after
// element 1 of the outer array and drop `10` from the inner array.
@(test)
scan_descend_limited_all_regression :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := transmute([]u8)string(`[0,[10,20]]`)
	path := []tape.Step{tape.Descend{}, tape.All{limit = 1}}
	dm, derr := tape.demand_of([][]tape.Step{path})
	testing.expect_value(t, derr, nil)
	defer tape.destroy(&dm)

	for stop_early in ([2]bool{false, true}) {
		doc, err := build.read_scan(src, &dm, &MOCK_FMT, {stop_early = stop_early}, {}, context.allocator, mock_scan_rewalk, mock_bound, mock_walk_scan)
		testing.expect_value(t, err, nil)
		defer tape.destroy(&doc)

		r := tape.Reader{&doc, nil}
		a0, p0, ok0 := tape.answer(r, 0, 0)
		a1, p1, ok1 := tape.answer(r, 0, 1)
		_, _, ok2 := tape.answer(r, 0, 2)
		testing.expectf(t, ok0 && p0 == .Found && node_text_raw(&doc, a0) == "0", "stop_early=%v answer 0", stop_early)
		testing.expectf(t, ok1 && p1 == .Found && node_text_raw(&doc, a1) == "10", "stop_early=%v answer 1 (must not drop 10)", stop_early)
		testing.expectf(t, !ok2, "stop_early=%v must have exactly 2 answers", stop_early)
	}
}

// Bounded positive `Slice{0, 2}` vs from-end `Slice{-2, -1}` across both `.Rewalk` (replay) and non-`.Rewalk` (drop ring) formats.
@(test)
scan_slices_positive_and_from_end :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := transmute([]u8)string(`[10,20,30,40,50]`)

	// Positive bounded `Slice{0, 2}` -> 10, 20.
	p_pos := []tape.Step{tape.Slice{lo = 0, hi = 2}}
	dm_pos, e1 := tape.demand_of([][]tape.Step{p_pos})
	testing.expect_value(t, e1, nil)
	defer tape.destroy(&dm_pos)

	doc_pos, err_pos := build.read_scan(src, &dm_pos, &MOCK_FMT, {stop_early = true}, {}, context.allocator, mock_scan_rewalk, mock_bound, mock_walk_scan)
	testing.expect_value(t, err_pos, nil)
	defer tape.destroy(&doc_pos)
	r_pos := tape.Reader{&doc_pos, nil}
	v0, pr0, ok0 := tape.answer(r_pos, 0, 0)
	v1, pr1, ok1 := tape.answer(r_pos, 0, 1)
	_, _, ok2 := tape.answer(r_pos, 0, 2)
	testing.expect(t, ok0 && pr0 == .Found && node_text_raw(&doc_pos, v0) == "10")
	testing.expect(t, ok1 && pr1 == .Found && node_text_raw(&doc_pos, v1) == "20")
	testing.expect(t, !ok2)

	// From-end `Slice{-2, -1}` -> 40, tested on both `.Rewalk` (replay) and non-`.Rewalk` (ring drop).
	p_neg := []tape.Step{tape.Slice{lo = -2, hi = -1}}
	dm_neg, e2 := tape.demand_of([][]tape.Step{p_neg})
	testing.expect_value(t, e2, nil)
	defer tape.destroy(&dm_neg)

	for c in ([2]struct{ fm: ^tape.Format, rw: proc "contextless" (h: ^build.Scanner, s: ^hook.Regs, lo: u64) -> hook.Walk_Result }{{&MOCK_FMT, mock_scan_rewalk}, {&MOCK_NO_REWALK_FMT, nil}}) {
		d, e := build.read_scan(src, &dm_neg, c.fm, {}, {}, context.allocator, c.rw, mock_bound, mock_walk_scan)
		testing.expect_value(t, e, nil)
		defer tape.destroy(&d)
		nd, pd, okd := tape.answer({&d, nil}, 0, 0)
		_, _, more := tape.answer({&d, nil}, 0, 1)
		testing.expect(t, okd && pd == .Found && node_text_raw(&d, nd) == "40" && !more)
	}

	// C1: scalar leaf `Index(k)` with `k >= 64` must not emit elements 64..k-1 under default `read = {}`.
	base71 :: "[0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31,32,33,34,35,36,37,38,39,40,41,42,43,44,45,46,47,48,49,50,51,52,53,54,55,56,57,58,59,60,61,62,63,64,65,66,67,68,69,70]"
	for tc in ([3]struct{ cut: int, idx: i64, want: string }{{185, 65, ""}, {188, 65, "65"}, {len(base71) - 1, 70, "70"}}) {
		b: [len(base71)]u8
		copy(b[:], base71)
		b[tc.cut] = ']'
		dm_k, ke := tape.demand_of([][]tape.Step{{tape.Index(tc.idx)}})
		testing.expect_value(t, ke, nil)
		defer tape.destroy(&dm_k)
		dk, de := build.read_scan(b[:tc.cut + 1], &dm_k, &MOCK_FMT, {}, {}, context.allocator, mock_scan_rewalk, mock_bound, mock_walk_scan)
		testing.expect_value(t, de, nil)
		defer tape.destroy(&dk)
		nk, pk, okk := tape.answer({&dk, nil}, 0, 0)
		_, _, extrak := tape.answer({&dk, nil}, 0, 1)
		testing.expect(t, okk && !extrak && (pk == .Missing if tc.want == "" else pk == .Found && node_text_raw(&dk, nk) == tc.want))
	}
}

// `read_scan` rejects nil demand (`Bad_Option{"demand"}`), `deep_back` (`Bad_Option{"path"}`), and invalid dups.
@(test)
scan_refused_checks :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := transmute([]u8)string(`{"a":1}`)
	_, err0 := build.read_scan(src, nil, &MOCK_FMT, {}, {}, context.allocator, nil, mock_bound, mock_walk_scan)
	testing.expect_value(t, err0, tape.Error(tape.Bad_Option{"demand"}))

	p_deep_idx := []tape.Step{tape.Descend{}, tape.Index(-1)}
	dm_idx, e1 := tape.demand_of([][]tape.Step{p_deep_idx})
	testing.expect_value(t, e1, nil)
	defer tape.destroy(&dm_idx)
	testing.expect(t, dm_idx.deep_back)
	_, err_idx := build.read_scan(src, &dm_idx, &MOCK_FMT, {}, {}, context.allocator, nil, mock_bound, mock_walk_scan)
	testing.expect_value(t, err_idx, tape.Error(tape.Bad_Option{"path"}))

	p_deep_sl := []tape.Step{tape.Descend{}, tape.Slice{lo = 0, hi = -1}}
	dm_sl, e2 := tape.demand_of([][]tape.Step{p_deep_sl})
	testing.expect_value(t, e2, nil)
	defer tape.destroy(&dm_sl)
	testing.expect(t, dm_sl.deep_back)
	_, err_sl := build.read_scan(src, &dm_sl, &MOCK_FMT, {}, {}, context.allocator, nil, mock_bound, mock_walk_scan)
	testing.expect_value(t, err_sl, tape.Error(tape.Bad_Option{"path"}))

	p_ok := []tape.Step{tape.Name("a")}
	dm_ok, e3 := tape.demand_of([][]tape.Step{p_ok})
	testing.expect_value(t, e3, nil)
	defer tape.destroy(&dm_ok)
	doc_ok, err_ok := build.read_scan(src, &dm_ok, &MOCK_FMT, {}, {}, context.allocator, nil, mock_bound, mock_walk_scan)
	defer tape.destroy(&doc_ok)
	testing.expect_value(t, err_ok, nil)
	_, err_all := build.read_scan(src, &dm_ok, &MOCK_FMT, {}, {dups = .All}, context.allocator, nil, mock_bound, mock_walk_scan)
	testing.expect_value(t, err_all, tape.Error(tape.Bad_Option{"dups"}))
	_, err_ref := build.read_scan(src, &dm_ok, &MOCK_FMT, {}, {dups = .Refuse}, context.allocator, nil, mock_bound, mock_walk_scan)
	testing.expect_value(t, err_ref, tape.Error(tape.Bad_Option{"dups"}))
	doc_na, err_na := build.read_scan(src, &dm_ok, &MOCK_NAMES_AHEAD_FMT, {}, {dups = .Refuse}, context.allocator, nil, mock_bound, mock_walk_scan)
	defer tape.destroy(&doc_na)
	testing.expect_value(t, err_na, nil)
}

// `scanner_columns_hook` learns row 0 of a fixed-column table and replays subsequent rows via both the fast
// `Replay.cells` path and the room-growth token fallback, preserving every answer and missing column name.
@(test)
scan_columns_hook_replay :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Table: header `a,b,c`, 30 rows so row 0 learns, rows 1..N replay fast in `SCAN_NODES`,
	// and later rows force room growth (`scan_record_grows` + `scan_record_token`).
	ROWS :: 30
	sb: strings.Builder
	strings.builder_init(&sb)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, "a,b,c\n")
	for r in 0 ..< ROWS {
		fmt.sbprintf(&sb, "a%d,b%d,c%d\n", r, r, r)
	}
	src := transmute([]u8)strings.to_string(sb)

	p0 := []tape.Step{tape.All{}, tape.Name("b")}
	p1 := []tape.Step{tape.All{}, tape.Name("missing")}
	dm, derr := tape.demand_of([][]tape.Step{p0, p1})
	testing.expect_value(t, derr, nil)
	defer tape.destroy(&dm)

	columns_walk :: proc "contextless" (s_bytes: []u8, opts: tape.Options, h: ^build.Scanner, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		_, _, _ = opts, allocator, ctx
		// Header keys: "a" at [0..1), "b" at [2..3), "c" at [4..5).
		keys := [3]tape.Token {
			{lo = 0, n = 1, kind = .Plain, role = .Key},
			{lo = 2, n = 1, kind = .Plain, role = .Key},
			{lo = 4, n = 1, kind = .Plain, role = .Key},
		}
		cells_buf: [3]tape.Token
		h.replay.fixed = true
		h.replay.cells = cells_buf[:]
		defer h.replay.cells = nil

		act: hook.Action
		regs^, act = build.scanner_columns_hook(h, regs^, {lo = 0, n = 1, kind = .Array, role = .Value})
		if act == .Stop {
			return 0, nil, false
		}
		kept_mask: u64 = 0
		dropped_per_row: u64 = 0
		pos := u64(6) // right past "a,b,c\n"
		row_idx := 0
		for pos < u64(len(s_bytes)) {
			row_lo := pos
			// Parse 3 comma-separated cells on this line.
			vals: [3]tape.Token
			for col in 0 ..< 3 {
				c_lo := pos
				for pos < u64(len(s_bytes)) && s_bytes[pos] != ',' && s_bytes[pos] != '\n' {
					pos += 1
				}
				vals[col] = {lo = c_lo, n = u32(pos - c_lo), kind = .Plain, role = .Value}
				if pos < u64(len(s_bytes)) {
					pos += 1
				}
			}
			regs^, act = build.scanner_columns_hook(h, regs^, {lo = row_lo, n = 1, kind = .Object, role = .Value})
			if act == .Stop {
				return row_lo, nil, false
			}
			if row_idx == 0 {
				for col in 0 ..< 3 {
					regs^, act = build.scanner_columns_hook(h, regs^, keys[col])
					if act == .Skip {
						dropped_per_row += 1
						continue
					}
					kept_mask |= u64(1) << u64(col)
					regs^, act = build.scanner_columns_hook(h, regs^, vals[col])
					if act == .Stop {
						return vals[col].lo, nil, false
					}
				}
			} else if h.replay.replays {
				given := 0
				for col in 0 ..< 3 {
					if kept_mask & (u64(1) << u64(col)) != 0 {
						h.replay.cells[given] = vals[col]
						given += 1
					}
				}
				h.replay.given = given
			} else {
				// Room-growth fallback: deliver kept columns as tokens and tally dropped columns.
				h.dropped = dropped_per_row
				for col in 0 ..< 3 {
					if kept_mask & (u64(1) << u64(col)) == 0 {
						continue
					}
					regs^, act = build.scanner_columns_hook(h, regs^, keys[col])
					if act == .Stop {
						return keys[col].lo, nil, false
					}
					regs^, act = build.scanner_columns_hook(h, regs^, vals[col])
					if act == .Stop {
						return vals[col].lo, nil, false
					}
				}
			}
			regs^, act = build.scanner_columns_hook(h, regs^, {lo = pos, n = 0, kind = .End, role = .Value})
			if act == .Stop {
				return pos, nil, false
			}
			row_idx += 1
		}
		regs^, _ = build.scanner_columns_hook(h, regs^, {lo = u64(len(s_bytes)), n = 0, kind = .End, role = .Value})
		return u64(len(s_bytes)), nil, false
	}

	doc, err := build.read_scan(src, &dm, &MOCK_NO_REWALK_FMT, {}, {}, context.allocator, nil, mock_bound, columns_walk)
	testing.expect_value(t, err, nil)
	defer tape.destroy(&doc)

	r := tape.Reader{&doc, nil}
	buf: [16]u8
	for row in 0 ..< ROWS {
		node, pres, ok := tape.answer(r, 0, row)
		testing.expect(t, ok && pres == .Found)
		want := fmt.bprintf(buf[:], "b%d", row)
		testing.expect_value(t, node_text_raw(&doc, node), want)

		_, mpres, mok := tape.answer(r, 1, row)
		testing.expect(t, mok && mpres == .Missing)
	}
	_, _, extra := tape.answer(r, 0, ROWS)
	testing.expect(t, !extra)
}

// Dropped facts in `read_scan` (from unkept values and from negative-index ring drops) are freed cleanly and
// `doc.present` reflects only surviving facts.
@(test)
scan_dropped_facts_freed_cleanly :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Case 1: All facts live on unkept keys (`"drop"`), kept key (`"keep"`) has no facts -> `doc.facts` freed cleanly.
	src1 := transmute([]u8)string(`{"drop": /*c1*/ @tag1 1 //inl1
, "keep": 2}`)
	p1 := []tape.Step{tape.Name("keep")}
	dm1, e1 := tape.demand_of([][]tape.Step{p1}, facts = true)
	testing.expect_value(t, e1, nil)
	defer tape.destroy(&dm1)

	doc1, err1 := build.read_scan(src1, &dm1, &MOCK_FMT, {}, {}, context.allocator, mock_scan_rewalk, mock_bound, mock_walk_scan)
	testing.expect_value(t, err1, nil)
	defer tape.destroy(&doc1)
	testing.expect_value(t, len(doc1.facts), 0)
	testing.expect_value(t, doc1.present, tape.Facts{})

	// Case 2: Non-rewalk negative index `Index(-1)` drops earlier elements' facts via `scan_drop`,
	// leaving `doc.facts` empty when only dropped elements had facts, and preserving kept element's facts otherwise.
	src2 := transmute([]u8)string(`[@t0 /*c0*/ 10, @t1 20, 30]`)
	p2 := []tape.Step{tape.Index(-1)}
	dm2, e2 := tape.demand_of([][]tape.Step{p2}, facts = true)
	testing.expect_value(t, e2, nil)
	defer tape.destroy(&dm2)

	doc2, err2 := build.read_scan(src2, &dm2, &MOCK_NO_REWALK_FMT, {}, {}, context.allocator, nil, mock_bound, mock_walk_scan)
	testing.expect_value(t, err2, nil)
	defer tape.destroy(&doc2)
	a2, pr2, ok2 := tape.answer({&doc2, nil}, 0, 0)
	testing.expect(t, ok2 && pr2 == .Found && node_text_raw(&doc2, a2) == "30")
	testing.expect_value(t, len(doc2.facts), 0)
	testing.expect_value(t, doc2.present, tape.Facts{})

	// Case 3: Dropped element has `.Tag`, kept final element has `.Anchor` -> only `.Anchor` survives.
	src3 := transmute([]u8)string(`[@t0 10, &kept_anchor 20]`)
	doc3, err3 := build.read_scan(src3, &dm2, &MOCK_NO_REWALK_FMT, {}, {}, context.allocator, nil, mock_bound, mock_walk_scan)
	testing.expect_value(t, err3, nil)
	defer tape.destroy(&doc3)
	a3, pr3, ok3 := tape.answer({&doc3, nil}, 0, 0)
	testing.expect(t, ok3 && pr3 == .Found && node_text_raw(&doc3, a3) == "20")
	testing.expect_value(t, len(doc3.facts), 1)
	testing.expect(t, .Anchor in doc3.present)
	testing.expect(t, .Tag not_in doc3.present)
}

// 1-byte DSV `","` produces 2 empty cells (`len(src) + 1 == 2`); `Index(-2)` and `Slice{-2, -1}`
// keep 2 ring entries and return cell 0 (`.Found` at `[0, 0)`), not `.Missing`.
@(test)
scan_dsv_1byte_2cell_regression :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := transmute([]u8)string(",")

	// Minimal 1-byte DSV walk emitting `[ "", "" ]` with cells at `[0, 0)` and `[1, 1)`.
	dsv_scan_walk :: proc "contextless" (s: []u8, opts: tape.Options, h: ^build.Scanner, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		_, _, _, _ = s, opts, allocator, ctx
		toks := [4]tape.Token {
			{lo = 0, n = 1, kind = .Array, role = .Value},
			{lo = 0, n = 0, kind = .String, role = .Value},
			{lo = 1, n = 0, kind = .String, role = .Value},
			{lo = 1, n = 0, kind = .End, role = .Value},
		}
		for tok in toks {
			act: hook.Action
			regs^, act = build.scanner_hook(h, regs^, tok)
			if act == .Stop {
				return tok.lo, nil, false
			}
		}
		return 1, nil, false
	}
	dsv_scan_rewalk :: proc "contextless" (h: ^build.Scanner, regs: ^hook.Regs, lo: u64) -> hook.Walk_Result {
		regs^, _ = build.scanner_hook(h, regs^, {lo = lo, n = 0, kind = .String, role = .Value})
		return hook.walk_result(lo, 0)
	}

	// `read_scan` with `Index(-2)` and `Slice{-2, -1}`.
	p_idx := []tape.Step{tape.Index(-2)}
	p_sl := []tape.Step{tape.Slice{lo = -2, hi = -1}}
	dm, derr := tape.demand_of([][]tape.Step{p_idx, p_sl})
	testing.expect_value(t, derr, nil)
	defer tape.destroy(&dm)

	doc, serr := build.read_scan(src, &dm, &MOCK_FMT, {}, {}, context.allocator, dsv_scan_rewalk, mock_bound, dsv_scan_walk)
	testing.expect_value(t, serr, nil)
	defer tape.destroy(&doc)
	r := tape.Reader{&doc, nil}
	n0, pr0, ok0 := tape.answer(r, 0, 0)
	n1, pr1, ok1 := tape.answer(r, 1, 0)
	testing.expect(t, ok0 && pr0 == .Found && doc.nodes[n0].lo == 0 && doc.nodes[n0].n == 0)
	testing.expect(t, ok1 && pr1 == .Found && doc.nodes[n1].lo == 0 && doc.nodes[n1].n == 0)
}

// `.All_One` object fast path and `has_dead`/`unordered` `scan_lists` fast path across flat/nested/empty containers,
// long/escaped keys, duplicate policies, duplicate paths, limits, budgets, and room growth.
@(test)
scan_all_one_edge_cases :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Flat `.logs[][]` across 40 objects (exceeds `Scan_Room` 16 answers, exercises `.All_One`, `scan_leaf`,
	//    `scan_reopen`, `scan_grow_to`, and single-pass `scan_lists`).
	{
		sb: strings.Builder
		strings.builder_init(&sb)
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, `{"logs":[`)
		for i in 0 ..< 40 {
			if i > 0 {
				strings.write_byte(&sb, ',')
			}
			fmt.sbprintf(&sb, `{{"k1":%d,"very_long_key_exceeding_16_bytes":%d,"a_b":"s%d"}}`, i, i + 100, i)
		}
		strings.write_string(&sb, `]}`)
		src := transmute([]u8)strings.to_string(sb)

		p := []tape.Step{tape.Name("logs"), tape.All{}, tape.All{}}
		dm, derr := tape.demand_of([][]tape.Step{p})
		testing.expect_value(t, derr, nil)
		defer tape.destroy(&dm)

		doc, err := build.read_scan(src, &dm, &MOCK_FMT, {}, {}, context.allocator, mock_scan_rewalk, mock_bound, mock_walk_scan)
		testing.expect_value(t, err, nil)
		defer tape.destroy(&doc)

		r := tape.Reader{&doc, nil}
		buf: [16]u8
		for i in 0 ..< 40 {
			n0, pr0, ok0 := tape.answer(r, 0, 3 * i)
			n1, pr1, ok1 := tape.answer(r, 0, 3 * i + 1)
			n2, pr2, ok2 := tape.answer(r, 0, 3 * i + 2)
			testing.expect(t, ok0 && pr0 == .Found && node_text_raw(&doc, n0) == fmt.bprintf(buf[:], "%d", i))
			testing.expect(t, ok1 && pr1 == .Found && node_text_raw(&doc, n1) == fmt.bprintf(buf[:], "%d", i + 100))
			testing.expect(t, ok2 && pr2 == .Found && node_text_raw(&doc, n2) == fmt.bprintf(buf[:], "s%d", i))
		}
		_, _, extra := tape.answer(r, 0, 120)
		testing.expect(t, !extra)
	}

	// 2. `.All_One` with nested container values, empty objects/arrays, and child-frame reopening (`.[].x`).
	{
		src := transmute([]u8)string(`{"a":{"x":1,"y":2},"b":{"x":3},"c":[10,20],"d":{},"e":42}`)
		p_all := []tape.Step{tape.All{}}
		dm_all, e1 := tape.demand_of([][]tape.Step{p_all})
		testing.expect_value(t, e1, nil)
		defer tape.destroy(&dm_all)

		doc_all, err_all := build.read_scan(src, &dm_all, &MOCK_FMT, {}, {}, context.allocator, mock_scan_rewalk, mock_bound, mock_walk_scan)
		testing.expect_value(t, err_all, nil)
		defer tape.destroy(&doc_all)

		r := tape.Reader{&doc_all, nil}
		kinds := [5]tape.Kind{.Object, .Object, .Array, .Object, .Number}
		for want, i in kinds {
			n, pr, ok := tape.answer(r, 0, i)
			testing.expectf(t, ok && pr == .Found && doc_all.nodes[n].kind == want, "idx=%d kind=%v want=%v", i, doc_all.nodes[n].kind, want)
		}
		_, _, extra := tape.answer(r, 0, 5)
		testing.expect(t, !extra)

		// `.[].x`: `.All_One` object whose children are objects (reopens via `scan_keep_element`), array (`.Wrong_Kind`),
		// empty object (`.Missing`), and scalar (`.Wrong_Kind`).
		p_x := []tape.Step{tape.All{}, tape.Name("x")}
		dm_x, e2 := tape.demand_of([][]tape.Step{p_x})
		testing.expect_value(t, e2, nil)
		defer tape.destroy(&dm_x)

		doc_x, err_x := build.read_scan(src, &dm_x, &MOCK_FMT, {}, {}, context.allocator, mock_scan_rewalk, mock_bound, mock_walk_scan)
		testing.expect_value(t, err_x, nil)
		defer tape.destroy(&doc_x)

		rx := tape.Reader{&doc_x, nil}
		nx0, px0, okx0 := tape.answer(rx, 0, 0)
		nx1, px1, okx1 := tape.answer(rx, 0, 1)
		_, px2, okx2 := tape.answer(rx, 0, 2)
		_, px3, okx3 := tape.answer(rx, 0, 3)
		_, px4, okx4 := tape.answer(rx, 0, 4)
		_, _, extra_x := tape.answer(rx, 0, 5)
		testing.expect(t, okx0 && px0 == .Found && node_text_raw(&doc_x, nx0) == "1")
		testing.expect(t, okx1 && px1 == .Found && node_text_raw(&doc_x, nx1) == "3")
		testing.expect(t, okx2 && px2 == .Wrong_Kind)
		testing.expect(t, okx3 && px3 == .Missing)
		testing.expect(t, okx4 && px4 == .Wrong_Kind)
		testing.expect(t, !extra_x)
	}

	// 3. Duplicate keys under `.All_One` (`.First`, `.Last`, `.Group`) and duplicate paths (`n_ends == 2`).
	{
		src := transmute([]u8)string(`{"a":1,"a":2,"b":3}`)
		p := []tape.Step{tape.All{}}
		dm, derr := tape.demand_of([][]tape.Step{p})
		testing.expect_value(t, derr, nil)
		defer tape.destroy(&dm)

		for dups in ([3]tape.Duplicates{.First, .Last, .Group}) {
			doc, err := build.read_scan(src, &dm, &MOCK_FMT, {}, {dups = dups}, context.allocator, mock_scan_rewalk, mock_bound, mock_walk_scan)
			testing.expect_value(t, err, nil)
			defer tape.destroy(&doc)
			r := tape.Reader{&doc, nil}
			n0, pr0, ok0 := tape.answer(r, 0, 0)
			n1, pr1, ok1 := tape.answer(r, 0, 1)
			n2, pr2, ok2 := tape.answer(r, 0, 2)
			_, _, ok3 := tape.answer(r, 0, 3)
			testing.expect(t, ok0 && pr0 == .Found && node_text_raw(&doc, n0) == "1")
			testing.expect(t, ok1 && pr1 == .Found && node_text_raw(&doc, n1) == "2")
			testing.expect(t, ok2 && pr2 == .Found && node_text_raw(&doc, n2) == "3")
			testing.expect(t, !ok3)
		}

		// Duplicate identical paths (`n_ends == 2` on `.All_One` leaf).
		dm2, derr2 := tape.demand_of([][]tape.Step{p, p})
		testing.expect_value(t, derr2, nil)
		defer tape.destroy(&dm2)
		doc2, err2 := build.read_scan(src, &dm2, &MOCK_FMT, {}, {}, context.allocator, mock_scan_rewalk, mock_bound, mock_walk_scan)
		testing.expect_value(t, err2, nil)
		defer tape.destroy(&doc2)
		for pi in 0 ..< 2 {
			r := tape.Reader{&doc2, nil}
			n0, pr0, ok0 := tape.answer(r, pi, 0)
			n2, pr2, ok2 := tape.answer(r, pi, 2)
			_, _, ok3 := tape.answer(r, pi, 3)
			testing.expect(t, ok0 && pr0 == .Found && node_text_raw(&doc2, n0) == "1")
			testing.expect(t, ok2 && pr2 == .Found && node_text_raw(&doc2, n2) == "3")
			testing.expect(t, !ok3)
		}
	}

	// 4. `.All_One` with path limit (`limits = {2}`),
	//    and `has_dead` on single-path `.Last` duplicate replacement.
	{
		src := transmute([]u8)string(`{"a":1,"b":2,"c":3}`)
		p := []tape.Step{tape.All{}}
		dm_lim, e1 := tape.demand_of([][]tape.Step{p}, limits = {2})
		testing.expect_value(t, e1, nil)
		defer tape.destroy(&dm_lim)

		doc_lim, err_lim := build.read_scan(src, &dm_lim, &MOCK_FMT, {stop_early = true}, {}, context.allocator, mock_scan_rewalk, mock_bound, mock_walk_scan)
		testing.expect_value(t, err_lim, nil)
		defer tape.destroy(&doc_lim)
		r := tape.Reader{&doc_lim, nil}
		n0, pr0, ok0 := tape.answer(r, 0, 0)
		n1, pr1, ok1 := tape.answer(r, 0, 1)
		_, _, ok2 := tape.answer(r, 0, 2)
		testing.expect(t, ok0 && pr0 == .Found && node_text_raw(&doc_lim, n0) == "1")
		testing.expect(t, ok1 && pr1 == .Found && node_text_raw(&doc_lim, n1) == "2")
		testing.expect(t, !ok2)

		// Single-path `.Last` duplicate replacement (`scan_kill` sets `has_dead`).
		src_dup := transmute([]u8)string(`{"a":1,"a":2,"a":3}`)
		p_a := []tape.Step{tape.Name("a")}
		dm_a, e2 := tape.demand_of([][]tape.Step{p_a})
		testing.expect_value(t, e2, nil)
		defer tape.destroy(&dm_a)
		doc_a, err_a := build.read_scan(src_dup, &dm_a, &MOCK_FMT, {}, {dups = .Last}, context.allocator, mock_scan_rewalk, mock_bound, mock_walk_scan)
		testing.expect_value(t, err_a, nil)
		defer tape.destroy(&doc_a)
		na0, pa0, oka0 := tape.answer({&doc_a, nil}, 0, 0)
		_, _, oka1 := tape.answer({&doc_a, nil}, 0, 1)
		testing.expect(t, oka0 && pa0 == .Found && node_text_raw(&doc_a, na0) == "3" && !oka1)

		// `All` with `nil_allocator` OOM returns cleanly.
		doc_oom, err_oom := build.read_scan(src, &dm_lim, &MOCK_FMT, {}, {}, mem.nil_allocator(), mock_scan_rewalk, mock_bound, mock_walk_scan)
		defer tape.destroy(&doc_oom)
		testing.expect_value(t, err_oom, tape.Error(runtime.Allocator_Error.Out_Of_Memory))
	}
}

@(private = "file")
credit_same_text_calls: int

@(private = "file")
counting_same_text_json :: proc "contextless" (src: []u8, t: tape.Token, other: []u8, o: tape.Token) -> bool {
	credit_same_text_calls += 1
	return mt.same_text_json(src, t, other, o)
}

// Transient `h.credit` rejects wrong-length escaped keys without decoding or touching `Token.spelling`, and clears
// cleanly so a subsequent uncredited escaped key (`h.credit == 0`) still falls back to `Format.same_text`.
@(test)
transient_hook_credit_scan :: proc(t: ^testing.T) {
	testkit.deadline(t)
	credit_fmt := MOCK_FMT
	credit_fmt.decode = mt.decode_json
	credit_fmt.room = mt.room_json
	credit_fmt.same_text = counting_same_text_json
	credit_fmt.key_hash = mt.key_hash_json

	// Raw escaped keys: `a\nb` (4 raw -> 3 decoded, credit 1) and `ab\ncd` (6 raw -> 5 decoded, credit 0 / uncredited).
	src := transmute([]u8)string(`{"a\nb":1,"ab\ncd":2}`)

	scan_walk :: proc "contextless" (s: []u8, _: tape.Options, h: ^build.Scanner, regs: ^hook.Regs, _: runtime.Allocator, _: ^runtime.Context) -> (u64, tape.Error, bool) {
		st := regs^
		st, _ = build.scanner_hook(h, st, {lo = 0, n = 1, kind = .Object, role = .Value})
		h.credit = 1
		st, _ = build.scanner_hook(h, st, {lo = 2, n = 4, kind = .String, role = .Key, spelling = tape.SPELLING_DECODE | tape.SPELLING_QUOTED})
		h.credit = 0
		st, _ = build.scanner_hook(h, st, {lo = 8, n = 1, kind = .Number, role = .Value})
		st, _ = build.scanner_hook(h, st, {lo = 11, n = 6, kind = .String, role = .Key, spelling = tape.SPELLING_DECODE | tape.SPELLING_QUOTED})
		st, _ = build.scanner_hook(h, st, {lo = 19, n = 1, kind = .Number, role = .Value})
		st, _ = build.scanner_hook(h, st, {lo = u64(len(s) - 1), n = 1, kind = .End, role = .Value})
		regs^ = st
		return u64(len(s)), nil, false
	}

	// `scan`: rejects credited wrong-length key without decoding and stores clean `Token.spelling` (bits 0..4 only).
	credit_same_text_calls = 0
	dm_uncred, duerr := tape.demand_of([][]tape.Step{{tape.Name("ab\ncd")}})
	testing.expect_value(t, duerr, nil)
	defer tape.destroy(&dm_uncred)
	doc_u, suerr := build.read_scan(src, &dm_uncred, &credit_fmt, {}, {}, context.allocator, nil, mock_bound, scan_walk)
	testing.expect_value(t, suerr, nil)
	defer tape.destroy(&doc_u)
	testing.expect_value(t, credit_same_text_calls, 1)

	dm, derr := tape.demand_of([][]tape.Step{{tape.Name("a\nb")}, {tape.Name("ab\ncd")}})
	testing.expect_value(t, derr, nil)
	defer tape.destroy(&dm)
	doc, serr := build.read_scan(src, &dm, &credit_fmt, {}, {}, context.allocator, nil, mock_bound, scan_walk)
	testing.expect_value(t, serr, nil)
	defer tape.destroy(&doc)
	for node in doc.nodes {
		if node.role == .Key {
			testing.expect_value(t, node.spelling &~ tape.SPELLING_SHARED, u16(0))
		}
	}
	n0, p0, ok0 := tape.answer({&doc, nil}, 0, 0)
	n1, p1, ok1 := tape.answer({&doc, nil}, 1, 0)
	testing.expect(t, ok0 && p0 == .Found && node_text_raw(&doc, n0) == "1")
	testing.expect(t, ok1 && p1 == .Found && node_text_raw(&doc, n1) == "2")
}
