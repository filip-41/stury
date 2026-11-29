package build_test

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"
import testkit "stury:test/util"

// Direct `builder_start`/`builder_regs`/`builder_hook`/`builder_hook_facts`/`builder_end` lifecycle,
// verifying node tree structure, `root_close`, and fact attachment + `doc.present`.
@(test)
builder_lifecycle_and_facts :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// 1. Plain `builder_hook` with manual tokens for `{"a":[1,2]}`.
	src1 := transmute([]u8)string(`{"a":[1,2]}`)
	frames1: [8]u64
	b1: build.Builder
	build.builder_start(&b1, src1, &MOCK_FMT, 4, 64, frames1[:], context.allocator)
	testing.expect_value(t, b1.err, nil)
	regs1 := build.builder_regs(&b1)
	tokens1 := [?]tape.Token {
		{lo = 0, n = 1, kind = .Object, role = .Value},
		{lo = 2, n = 1, kind = .String, role = .Key, spelling = tape.SPELLING_QUOTED},
		{lo = 5, n = 1, kind = .Array, role = .Value},
		{lo = 6, n = 1, kind = .Number, role = .Value},
		{lo = 8, n = 1, kind = .Number, role = .Value},
		{lo = 9, n = 1, kind = .End, role = .Value},
		{lo = 10, n = 1, kind = .End, role = .Value},
	}
	for tok in tokens1 {
		if tok.kind != .End && uintptr(regs1.a) >= hook.rooms_end(&b1) {
			testing.expect(t, hook.rooms_grow(&b1, &regs1, tok.lo))
		}
		act: hook.Action
		regs1, act = build.builder_hook(&b1, regs1, tok)
		testing.expect_value(t, act, hook.Action.Next)
	}
	doc1, err1 := build.builder_end(&b1, regs1, u64(len(src1)), nil)
	testing.expect_value(t, err1, nil)
	defer tape.destroy(&doc1)
	testing.expect_value(t, len(doc1.nodes), 5)
	testing.expect_value(t, doc1.root_close, u64(len(src1)))
	testing.expect_value(t, doc1.nodes[0].kind, tape.Kind.Object)
	testing.expect_value(t, doc1.nodes[0].n, u32(5))
	testing.expect_value(t, doc1.nodes[2].kind, tape.Kind.Array)
	testing.expect_value(t, doc1.nodes[2].n, u32(3))
	testing.expect_value(t, node_text_raw(&doc1, 3), "1")
	testing.expect_value(t, node_text_raw(&doc1, 4), "2")

	// 2. `builder_hook_facts` with directive, leading comment, tag, inline comment, and foot comment.
	text2 := "%dir /*head*/ {\"k\": @tag 42 //inl\n !foot!}"
	src2 := transmute([]u8)text2
	frames2: [8]u64
	b2: build.Builder
	build.builder_start(&b2, src2, &MOCK_FMT, 4, 64, frames2[:], context.allocator)
	testing.expect_value(t, b2.err, nil)
	regs2 := build.builder_regs(&b2)
	root_close2, werr2, _ := mock_walk_build_facts(src2, {}, &b2, &regs2, context.allocator, &b2.ctx)
	doc2, err2 := build.builder_end(&b2, regs2, root_close2, werr2)
	testing.expect_value(t, err2, nil)
	defer tape.destroy(&doc2)
	testing.expect_value(t, len(doc2.nodes), 3)
	testing.expect_value(t, len(doc2.facts), 5)
	testing.expect(t, .Directive in doc2.present)
	testing.expect(t, .Comment in doc2.present)
	testing.expect(t, .Tag in doc2.present)
	testing.expect(t, .Comment_Inline in doc2.present)
	testing.expect(t, .Comment_Foot in doc2.present)
	// Verify facts are sorted by node and attached to expected nodes.
	for i in 1 ..< len(doc2.facts) {
		testing.expect(t, doc2.facts[i].node >= doc2.facts[i - 1].node)
	}
}

// `.Lent` node room is preserved (not freed by `builder_end`) on both success and failure, and survives
// `builder_again` across repeated `records_scan` records.
@(test)
builder_lent_room_preserved :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Direct `builder_start(..., lent = lent)` success & error paths keep caller ownership of `lent`.
	lent, merr := make([]tape.Node, 16)
	testing.expect_value(t, merr, nil)
	defer delete(lent)

	src := transmute([]u8)string(`[1,2,3]`)
	frames: [8]u64
	b: build.Builder
	build.builder_start(&b, src, &MOCK_FMT, 4, 16, frames[:], context.allocator, lent = lent)
	testing.expect_value(t, b.err, nil)
	regs := build.builder_regs(&b)
	rc, werr, _ := mock_walk_build(src, {}, &b, &regs, context.allocator, &b.ctx)
	doc, err := build.builder_end(&b, regs, rc, werr)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, len(doc.nodes), 4)
	testing.expect(t, raw_data(doc.nodes) == raw_data(lent))
	// Clear `doc.nodes` before destroy because `lent` is caller-owned.
	doc.nodes = nil
	tape.destroy(&doc)

	// Error teardown with `.Lent` must NOT free `lent`.
	bad_src := transmute([]u8)string(`[1,`)
	b_err: build.Builder
	build.builder_start(&b_err, bad_src, &MOCK_FMT, 4, 16, frames[:], context.allocator, lent = lent)
	testing.expect_value(t, b_err.err, nil)
	regs_err := build.builder_regs(&b_err)
	rc_err, werr_err, _ := mock_walk_build(bad_src, {}, &b_err, &regs_err, context.allocator, &b_err.ctx)
	_, end_err := build.builder_end(&b_err, regs_err, rc_err, werr_err)
	testing.expect(t, end_err != nil)
	// `lent` is still live and writable (verified further by `defer delete(lent)` under bad-memory checks).
	lent[0] = {}

	// Exercise `builder_again` preserving `.Lent` across `records_scan` (small -> large -> small -> large).
	// Record 2 and 4 exceed `SCAN_NODES` (64), growing `lent` inside `Record_Block`; Record 3 shrinks `doc.nodes`
	// and `scanner_restart` calls `builder_again` with the preserved `lent` capacity.
	sb: strings.Builder
	strings.builder_init(&sb)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, `{"k":1}`)
	strings.write_byte(&sb, '\n')
	strings.write_string(&sb, `{"k":[`)
	for i in 0 ..< 80 {
		if i > 0 {
			strings.write_byte(&sb, ',')
		}
		fmt.sbprintf(&sb, "%d", i)
	}
	strings.write_string(&sb, "]}\n")
	strings.write_string(&sb, `{"k":2}`)
	strings.write_byte(&sb, '\n')
	strings.write_string(&sb, `{"k":[`)
	for i in 0 ..< 70 {
		if i > 0 {
			strings.write_byte(&sb, ',')
		}
		fmt.sbprintf(&sb, "%d", i + 100)
	}
	strings.write_string(&sb, "]}\n")

	lines_src := transmute([]u8)strings.to_string(sb)
	p0 := []tape.Step{tape.Name("k")}
	dm, derr := tape.demand_of([][]tape.Step{p0})
	testing.expect_value(t, derr, nil)
	defer tape.destroy(&dm)

	rec := tape.Records{src = lines_src, framing = .Lines}
	defer tape.destroy(&rec)

	line_frame :: proc(r: ^tape.Records, allocator: runtime.Allocator) -> (lo, cut: u64, ok: bool) {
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
		r.pos = cut + 1 if cut < n else n
		return lo, cut, true
	}
	line_scan_walk :: proc(r: ^tape.Records, lo, cut: u64, alone: bool, h: ^build.Scanner, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk {
		_, _, _ = alone, allocator, ctx
		p := Mock_Parser(build.Scanner) {
			src        = r.src,
			pos        = lo,
			end        = cut,
			h          = h,
			regs       = regs,
			max_depth  = tape.read_depth(r.opts),
			steps_left = max(u64),
		}
		if !mock_parse_value(&p, build.scanner_hook) {
			return {res = p.res, hi = cut, ok = true}
		}
		return {res = hook.walk_result(p.pos, 0), hi = cut, ok = true}
	}

	out: [4]tape.Record
	docs: [4]tape.Document
	got := build.records_scan(&rec, &dm, out[:], docs[:], &MOCK_FMT, &MOCK_RULES, {}, context.allocator, mock_scan_rewalk, mock_bound, line_frame, line_scan_walk)
	testing.expect_value(t, got, 4)
	testing.expect_value(t, rec.err, nil)
	for i in 0 ..< 4 {
		testing.expect_value(t, out[i].err, nil)
		rd := tape.Reader{&docs[i], nil}
		ans, pres, ok := tape.answer(rd, 0, 0)
		testing.expect(t, ok && pres == .Found)
		if i == 0 {
			testing.expect_value(t, node_text_raw(&docs[i], ans), "1")
		} else if i == 1 {
			testing.expect_value(t, docs[i].nodes[ans].kind, tape.Kind.Array)
			testing.expect_value(t, tape.child_count(&docs[i], ans, docs[i].nodes[ans]), 80)
		} else if i == 2 {
			testing.expect_value(t, node_text_raw(&docs[i], ans), "2")
		} else {
			testing.expect_value(t, docs[i].nodes[ans].kind, tape.Kind.Array)
			testing.expect_value(t, tape.child_count(&docs[i], ans, docs[i].nodes[ans]), 70)
		}
	}
}

// `Budget.nodes` and `Budget.memory` refuse oversized builds cleanly with `Exceeded` and zero leaks.
@(test)
builder_budgets_nodes_and_memory :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// `[1,2,3,4,5]` needs 6 nodes (1 array + 5 numbers). Budget of 4 nodes must fail at `4` (offset 7).
	doc_n, err_n := mock_build_doc(`[1,2,3,4,5]`, {budget = {nodes = 4}})
	defer tape.destroy(&doc_n)
	ex_n, is_ex_n := err_n.(tape.Exceeded)
	testing.expect(t, is_ex_n)
	testing.expect_value(t, ex_n.kind, tape.Budget_Kind.Nodes)
	testing.expect_value(t, ex_n.at, u64(7))

	// Exact node budget (6 nodes) succeeds.
	doc_ok, err_ok := mock_build_doc(`[1,2,3,4,5]`, {budget = {nodes = 6}})
	defer tape.destroy(&doc_ok)
	testing.expect_value(t, err_ok, nil)
	testing.expect_value(t, len(doc_ok.nodes), 6)

	// Tight `Budget.memory` (48 bytes = 3 nodes * 16 bytes) fails with `Exceeded{.Memory}` on a 6-node array.
	doc_m, err_m := mock_build_doc(`[1,2,3,4,5]`, {budget = {memory = 48}})
	defer tape.destroy(&doc_m)
	ex_m, is_ex_m := err_m.(tape.Exceeded)
	testing.expect(t, is_ex_m)
	testing.expect_value(t, ex_m.kind, tape.Budget_Kind.Memory)
	testing.expect_value(t, ex_m.at, tape.NO_BYTE)
}

// `mem.nil_allocator()` produces `.Out_Of_Memory` without crashing in `builder_start` and `read_build`.
@(test)
builder_nil_allocator_oom :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := transmute([]u8)string(`{"a":1,"b":2}`)
	frames: [8]u64
	b: build.Builder
	build.builder_start(&b, src, &MOCK_FMT, 4, 32, frames[:], mem.nil_allocator())
	testing.expect_value(t, b.err, runtime.Allocator_Error.Out_Of_Memory)

	// Zero-value allocator (`procedure == nil`) also returns `.Out_Of_Memory` cleanly.
	b_zero: build.Builder
	build.builder_start(&b_zero, src, &MOCK_FMT, 4, 32, frames[:], {})
	testing.expect_value(t, b_zero.err, runtime.Allocator_Error.Out_Of_Memory)

	// `read_build` with `mem.nil_allocator()`.
	doc, err := mock_build_doc(`{"a":1,"b":2}`, allocator = mem.nil_allocator())
	defer tape.destroy(&doc)
	testing.expect_value(t, err, tape.Error(runtime.Allocator_Error.Out_Of_Memory))
}

// `builder_dups` enforces `.Refuse`, `.First`, `.Last` across both small (<=16 keys) and large (>32 keys) objects.
@(test)
builder_dups_policies :: proc(t: ^testing.T) {
	testkit.deadline(t)
	input := `{"a":1,"b":2,"a":3}`

	// `.Refuse` reports `.Duplicate_Key` at the opening quote of the second `"a"` (offset 13).
	doc_ref, err_ref := mock_build_doc(input, {dups = .Refuse})
	defer tape.destroy(&doc_ref)
	flt, is_flt := err_ref.(tape.Fault)
	testing.expect(t, is_flt)
	testing.expect_value(t, flt.kind, tape.Fault_Kind.Duplicate_Key)
	testing.expect_value(t, flt.at, u64(13))

	// `.First` keeps `"a":1` and drops `"a":3`.
	doc_first, err_first := mock_build_doc(input, {dups = .First})
	testing.expect_value(t, err_first, nil)
	defer tape.destroy(&doc_first)
	testing.expect(t, .Dropped in doc_first.flags)
	testing.expect_value(t, tape.child_count(&doc_first, tape.ROOT, doc_first.nodes[0]), 2)
	v_first, p_first := tape.member({&doc_first, nil}, tape.ROOT, "a", .Last)
	testing.expect(t, p_first == .Found && node_text_raw(&doc_first, v_first) == "1")

	// `.Last` keeps `"a":3` and drops `"a":1`.
	doc_last, err_last := mock_build_doc(input, {dups = .Last})
	testing.expect_value(t, err_last, nil)
	defer tape.destroy(&doc_last)
	testing.expect(t, .Dropped in doc_last.flags)
	testing.expect_value(t, tape.child_count(&doc_last, tape.ROOT, doc_last.nodes[0]), 2)
	v_last, p_last := tape.member({&doc_last, nil}, tape.ROOT, "a", .First)
	testing.expect(t, p_last == .Found && node_text_raw(&doc_last, v_last) == "3")

	// Large object (>32 keys, spills `inline_scratch` and exercises sorted path in `repeats_in`).
	sb: strings.Builder
	strings.builder_init(&sb)
	defer strings.builder_destroy(&sb)
	strings.write_byte(&sb, '{')
	for i in 0 ..< 40 {
		if i > 0 {
			strings.write_byte(&sb, ',')
		}
		fmt.sbprintf(&sb, `"k%d":%d`, i, i)
	}
	strings.write_string(&sb, `,"k5":999}`)
	big := strings.to_string(sb)

	big_ref, big_ref_err := mock_build_doc(big, {dups = .Refuse})
	defer tape.destroy(&big_ref)
	big_flt, big_is_flt := big_ref_err.(tape.Fault)
	testing.expect(t, big_is_flt && big_flt.kind == .Duplicate_Key)

	big_first, big_first_err := mock_build_doc(big, {dups = .First})
	testing.expect_value(t, big_first_err, nil)
	defer tape.destroy(&big_first)
	testing.expect_value(t, tape.child_count(&big_first, tape.ROOT, big_first.nodes[0]), 40)
	v5f, p5f := tape.member({&big_first, nil}, tape.ROOT, "k5", .Last)
	testing.expect(t, p5f == .Found && node_text_raw(&big_first, v5f) == "5")

	big_last, big_last_err := mock_build_doc(big, {dups = .Last})
	testing.expect_value(t, big_last_err, nil)
	defer tape.destroy(&big_last)
	testing.expect_value(t, tape.child_count(&big_last, tape.ROOT, big_last.nodes[0]), 40)
	v5l, p5l := tape.member({&big_last, nil}, tape.ROOT, "k5", .First)
	testing.expect(t, p5l == .Found && node_text_raw(&big_last, v5l) == "999")
}

// Dropping a duplicate member in `builder_dups` removes its facts and clears any fact kind no longer present in `doc.present`.
@(test)
builder_dups_clears_dropped_fact_present :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// First `"a"` has `.Tag`, second `"a"` has `.Anchor`, `"b"` has `.Comment`.
	input := `{"a": @only_first 1, "b": /*kept*/ 2, "a": &only_last 3}`

	// Under `.Last`, first `"a"` (holding `.Tag`) is dropped -> `.Tag` must be cleared from `doc.present`,
	// while `.Comment` and `.Anchor` remain.
	doc_last, err_last := mock_build_doc(input, {dups = .Last}, facts = true)
	testing.expect_value(t, err_last, nil)
	defer tape.destroy(&doc_last)
	testing.expect(t, .Tag not_in doc_last.present)
	testing.expect(t, .Comment in doc_last.present)
	testing.expect(t, .Anchor in doc_last.present)
	testing.expect_value(t, len(doc_last.facts), 2)

	// Under `.First`, second `"a"` (holding `.Anchor`) is dropped -> `.Anchor` must be cleared from `doc.present`,
	// while `.Tag` and `.Comment` remain.
	doc_first, err_first := mock_build_doc(input, {dups = .First}, facts = true)
	testing.expect_value(t, err_first, nil)
	defer tape.destroy(&doc_first)
	testing.expect(t, .Anchor not_in doc_first.present)
	testing.expect(t, .Tag in doc_first.present)
	testing.expect(t, .Comment in doc_first.present)
	testing.expect_value(t, len(doc_first.facts), 2)
}

// `segments_dups` with empty `segs` cleanly delegates to `builder_dups` for `.Refuse`, `.First`, and `.Last`.
@(test)
segments_dups_empty_segs :: proc(t: ^testing.T) {
	testkit.deadline(t)
	input := `{"x":10,"x":20}`

	// Build with `.All` so duplicates survive into the document, then run `segments_dups` with empty `segs`.
	doc_ref, err_a := mock_build_doc(input, {dups = .All})
	testing.expect_value(t, err_a, nil)
	err_ref := build.segments_dups(&doc_ref, nil, .Refuse, &MOCK_RULES, nil)
	flt, is_flt := err_ref.(tape.Fault)
	testing.expect(t, is_flt && flt.kind == .Duplicate_Key)
	// `segments_dups` destroys `doc_ref` on error.
	testing.expect(t, doc_ref.nodes == nil)

	doc_first, err_b := mock_build_doc(input, {dups = .All})
	testing.expect_value(t, err_b, nil)
	defer tape.destroy(&doc_first)
	testing.expect_value(t, build.segments_dups(&doc_first, []build.Segment{}, .First, &MOCK_RULES, nil), nil)
	v_f, p_f := tape.member({&doc_first, nil}, tape.ROOT, "x", .Last)
	testing.expect(t, p_f == .Found && node_text_raw(&doc_first, v_f) == "10")

	doc_last, err_c := mock_build_doc(input, {dups = .All})
	testing.expect_value(t, err_c, nil)
	defer tape.destroy(&doc_last)
	testing.expect_value(t, build.segments_dups(&doc_last, nil, .Last, &MOCK_RULES, nil), nil)
	v_l, p_l := tape.member({&doc_last, nil}, tape.ROOT, "x", .First)
	testing.expect(t, p_l == .Found && node_text_raw(&doc_last, v_l) == "20")
}

// `read_validate` accepts valid input, reports faults, and checks `validate_dups` against `.Names_Ahead`.
@(test)
read_validate_basic_and_options :: proc(t: ^testing.T) {
	testkit.deadline(t)
	ok_src := transmute([]u8)string(`{"a":[1,true,null]}`)
	testing.expect_value(t, build.read_validate(ok_src, &MOCK_FMT, {}, context.allocator, 64, mock_walk_validate), nil)
	testing.expect_value(t, build.read_validate(ok_src, &MOCK_FMT, {}, context.allocator, -1, mock_walk_validate), nil)

	bad_src := transmute([]u8)string(`{"a":}`)
	err_bad := build.read_validate(bad_src, &MOCK_FMT, {}, context.allocator, 64, mock_walk_validate)
	flt, is_flt := err_bad.(tape.Fault)
	testing.expect(t, is_flt && flt.kind == .Bad_Char && flt.at == 5)

	testing.expect_value(t, build.read_validate(ok_src, &MOCK_FMT, {dups = .Refuse}, context.allocator, 64, mock_walk_validate), tape.Error(tape.Bad_Option{"dups"}))
	testing.expect_value(t, build.read_validate(ok_src, &MOCK_NAMES_AHEAD_FMT, {dups = .Refuse}, context.allocator, 64, mock_walk_validate), nil)
}
