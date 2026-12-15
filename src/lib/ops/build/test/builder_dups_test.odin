package build_test

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"
import mw "stury:testkit/mock_walk"
import "stury:lib/ops/edit"
import "stury:lib/ops/write"
import testkit "stury:testkit/util"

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
		return {res = mw.rewalk(r.src[:cut], lo, mw.BUILD_FACTS, h, regs, build.scanner_hook, tape.read_depth(r.opts)), hi = cut, ok = true}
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

	// Large object (>32 keys, spills `inline_scratch` and exercises the table path in `repeats_in`).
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

// An object of `keys` distinct keys followed by `k<mid>` twice and then `k0`, which `repeats_in` finds through each of
// its paths by key count, under every policy: `.Refuse` names the first repeat read, `.First` and `.Last` keep one
// member of each key, `.All` and `.Default` keep every member.
@(test)
builder_dups_repeats_at_every_size :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for keys in ([?]int{2, 5, 8, 9, 16, 17, 32, 33, 64, 65, 200, 1000, 9000}) {
		sb: strings.Builder
		defer strings.builder_destroy(&sb)
		strings.write_byte(&sb, '{')
		for i in 0 ..< keys {
			fmt.sbprintf(&sb, `"k%d":%d,`, i, i)
		}
		mid := keys / 2
		first_repeat := strings.builder_len(sb)
		fmt.sbprintf(&sb, `"k%d":500,"k%d":501,"k0":502}`, mid, mid)
		text := strings.to_string(sb)

		// A text that ends inside the object still reports a repeat read before its fault.
		open_doc, open_err := mock_build_doc(text[:len(text) - 1], {dups = .Refuse})
		defer tape.destroy(&open_doc)
		open_fault, open_is_fault := open_err.(tape.Fault)
		testing.expectf(t, open_is_fault && open_fault.kind == .Duplicate_Key && open_fault.at == u64(first_repeat), "keys=%d open: %v", keys, open_err)

		for dups in ([?]tape.Duplicates{.Refuse, .First, .Last, .All, .Default}) {
			doc, err := mock_build_doc(text, {dups = dups})
			defer tape.destroy(&doc)
			if dups == .Refuse {
				fault, is_fault := err.(tape.Fault)
				testing.expectf(t, is_fault && fault.kind == .Duplicate_Key && fault.at == u64(first_repeat), "keys=%d refuse: %v", keys, err)
				continue
			}
			testing.expectf(t, err == nil, "keys=%d dups=%v: %v", keys, dups, err)
			kept := keys + 3 if dups == .All || dups == .Default else keys
			testing.expect_value(t, tape.child_count(&doc, tape.ROOT, doc.nodes[0]), kept)
			if dups == .First || dups == .Last {
				mid_v, mid_p := tape.member({&doc, nil}, tape.ROOT, fmt.tprintf("k%d", mid), .First)
				zero_v, zero_p := tape.member({&doc, nil}, tape.ROOT, "k0", .First)
				testing.expect(t, mid_p == .Found && zero_p == .Found)
				testing.expectf(t, node_text_raw(&doc, mid_v) == ("501" if dups == .Last else fmt.tprintf("%d", mid)), "keys=%d dups=%v mid=%s", keys, dups, node_text_raw(&doc, mid_v))
				testing.expectf(t, node_text_raw(&doc, zero_v) == ("502" if dups == .Last else "0"), "keys=%d dups=%v zero=%s", keys, dups, node_text_raw(&doc, zero_v))
			}
		}
	}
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

// A tag number past what its fact holds reads back from the document with no format, after a build, a clone and a scan
// that keeps facts.
@(test)
wide_tag_numbers_read_without_format :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := `{"a": #7 1, "b": #18446744073709551615 2, "c": #4294967296 [3]}`
	want := [?]spell.Number{{bits = 7, kind = .Int}, {bits = max(u64), kind = .Uint}, {bits = 1 << 32, kind = .Int}}
	numbers :: proc(t: ^testing.T, doc: ^tape.Document, want: []spell.Number) {
		doc.format = nil
		k := 0
		for f in doc.facts {
			if f.kind == .Tag_Number {
				n, ok := tape.fact_number(doc, f)
				testing.expectf(t, ok && k < len(want) && n == want[k], "tag %d: %v %v", k, n, ok)
				k += 1
			}
		}
		testing.expect_value(t, k, len(want))
	}
	doc, err := mock_build_doc(src, facts = true)
	testing.expect_value(t, err, nil)
	defer tape.destroy(&doc)
	testing.expect(t, doc.ext != nil && len(doc.ext.tag_numbers) == 2)
	clone, cerr := tape.clone_document(&doc)
	testing.expect_value(t, cerr, nil)
	defer tape.destroy(&clone)
	numbers(t, &doc, want[:])
	numbers(t, &clone, want[:])

	dm, derr := tape.demand_of([][]tape.Step{{tape.Name("b")}}, facts = true)
	testing.expect_value(t, derr, nil)
	defer tape.destroy(&dm)
	scanned, serr := build.read_scan(transmute([]u8)string(src), &dm, &MOCK_FMT, {}, {}, context.allocator, mock_scan_rewalk, mock_bound, mock_walk_scan)
	testing.expect_value(t, serr, nil)
	defer tape.destroy(&scanned)
	numbers(t, &scanned, want[1:2])
}

// A format whose decoded attribute name folds to lower case and whose decoded text drops each `\`.
@(rodata)
MOCK_MARKS_FMT := tape.Format {
	name      = "mock_marks",
	id        = tape.Format_Id(103),
	facts     = {.Attribute, .Namespace, .Tag_Number},
	dups      = .Last,
	bounds    = mock_bounds,
	decode    = proc "contextless" (src: []u8, t: tape.Node, buf: []u8, _: ^tape.Format_Ext) -> (string, bool) {
		k := 0
		for b in src[t.lo:][:t.n] {
			if k == len(buf) {
				return "", false
			}
			if t.role == .Key {
				buf[k] = b + 32 if b >= 'A' && b <= 'Z' else b
				k += 1
			} else if b != '\\' {
				buf[k] = b
				k += 1
			}
		}
		return string(buf[:k]), true
	},
	number    = mock_number,
	room      = mock_room,
	same_text = mock_same_text,
	key_hash  = mock_key_hash,
}

// What a markup read gives a builder reads back with no format hook: an attribute's value and name decode marks and
// its value's format bits, namespaces the read gives its elements, and tag numbers through every read.
@(test)
fact_seams_from_a_read :: proc(t: ^testing.T) {
	testkit.deadline(t)
	text := `{"svg": ^svg ~onClick="a\\b" ~id="x^" {"circle": #7 null}, "p:b": ^math null, "q": ~xmlns="urn:q" ^html null, "div": null}`
	src := transmute([]u8)text
	doc, err := build.read_build(src, &MOCK_MARKS_FMT, &MOCK_RULES, {}, context.allocator, mock_bound, mock_walk_build_facts, build.builder_finish_dups, reserve = false)
	testing.expect_value(t, err, nil)
	defer tape.destroy(&doc)
	testing.expect(t, doc.present >= {.Attribute, .Namespace, .Tag_Number})

	r := tape.Reader{&doc, nil}
	svg, _ := tape.member(r, tape.ROOT, "svg")
	attrs := 0
	for f in tape.facts_of(&doc, svg) {
		if f.kind != .Attribute {
			continue
		}
		name, value := tape.attribute(&doc, f)
		buf, vbuf: [16]u8
		n, nok := tape.node_text(&doc, name, buf[:])
		v, vok := tape.node_text(&doc, value, vbuf[:])
		switch attrs {
		case 0:
			testing.expect(t, f.marks == {.Decodes, .Name_Decodes} && nok && n == "onclick" && vok && v == "ab")
		case 1:
			testing.expect(t, transmute(u8)f.marks == 0x10 && value.spelling == 1 << 12 && nok && n == "id" && vok && v == "x^")
		}
		attrs += 1
	}
	testing.expect_value(t, attrs, 2)

	circle, _ := tape.member(r, svg, "circle")
	b, _ := tape.member(r, tape.ROOT, "p:b")
	q, _ := tape.member(r, tape.ROOT, "q")
	div, _ := tape.member(r, tape.ROOT, "div")
	Want :: struct {
		at:  tape.Node_Index,
		uri: string,
		p:   tape.Presence,
	}
	for w in ([]Want{{svg, tape.KNOWN_NAMESPACES[.Svg], .Found}, {circle, tape.KNOWN_NAMESPACES[.Svg], .Found}, {b, tape.KNOWN_NAMESPACES[.Mathml], .Found}, {q, tape.KNOWN_NAMESPACES[.Html], .Found}, {div, "", .Missing}}) {
		uri, p := tape.namespace(&doc, w.at)
		testing.expectf(t, uri == w.uri && p == w.p, "node %d: %q %v", w.at, uri, p)
	}
	found, pf := tape.member(r, tape.ROOT, "{http://www.w3.org/1998/Math/MathML}b")
	testing.expect(t, pf == .Found && found == b)
	for f in doc.facts {
		if f.kind == .Tag_Number {
			n, ok := tape.fact_number(&doc, f)
			testing.expect(t, ok && n.bits == 7)
		}
	}

	testing.expect_value(t, build.read_validate(src, &MOCK_MARKS_FMT, {}, context.allocator, 64, mock_walk_validate), nil)
	answer, ferr := build.read_find(src, {tape.Name("svg"), tape.Name("circle")}, &MOCK_MARKS_FMT, {}, {}, context.allocator, mock_respell, mock_find_rewalk, mock_walk_find)
	testing.expect(t, ferr == nil && answer.outcome == .Found)
	dm, derr := tape.demand_of([][]tape.Step{{tape.Name("svg")}}, facts = true)
	testing.expect_value(t, derr, nil)
	defer tape.destroy(&dm)
	scanned, serr := build.read_scan(src, &dm, &MOCK_MARKS_FMT, {}, {}, context.allocator, mock_scan_rewalk, mock_bound, mock_walk_scan)
	testing.expect_value(t, serr, nil)
	defer tape.destroy(&scanned)
	ssvg, _ := tape.member(tape.Reader{&scanned, nil}, tape.ROOT, "svg")
	suri, sp := tape.namespace(&scanned, ssvg)
	testing.expect(t, sp == .Found && suri == tape.KNOWN_NAMESPACES[.Svg])
}

// Every kind of fact a document holds goes through a build, an overlay that edits some, a materialize and a write, and
// reads back with no format at each step.
@(test)
every_fact_kind_round_trips :: proc(t: ^testing.T) {
	testkit.deadline(t)
	text := "%dir /*lead*/ {\"a\": @tag &anc #18446744073709551615 'single' //inline\n, \"b\": *ali ?pi $doc ~id=\"v\" ^svg {\"c\": #7 1 !foot! |ifoot|}}"
	EVERY :: tape.Facts{.Comment, .Comment_Inline, .Comment_Foot, .Tag, .Tag_Number, .Anchor, .Alias, .Instruction, .Instruction_Foot, .Doctype, .Directive, .Attribute, .Namespace, .Style}
	doc, err := mock_build_doc(text, facts = true)
	testing.expect_value(t, err, nil)
	defer tape.destroy(&doc)
	// What the format's read adds for the styles its nodes spell.
	doc.flags += {.Styles}
	doc.present += {.Style}
	testing.expect_value(t, doc.present, EVERY)

	r := tape.Reader{&doc, nil}
	a, _ := tape.member(r, tape.ROOT, "a")
	b, _ := tape.member(r, tape.ROOT, "b")
	c, _ := tape.member(r, b, "c")
	ov: edit.Overlay
	testing.expect_value(t, edit.init(&ov, &doc), nil)
	defer edit.destroy(&ov)
	bh, _ := edit.handle_for_base(&ov, b)
	ch, _ := edit.handle_for_base(&ov, c)
	testing.expect_value(t, edit.set_style(&ov, bh, .Flow), nil)
	testing.expect_value(t, edit.set_fact(&ov, bh, .Anchor, {"anc2"}), nil)
	testing.expect_value(t, edit.set_fact(&ov, bh, .Attribute, {"w"}, "title"), nil)
	testing.expect_value(t, edit.set_tag_number(&ov, ch, -5_000_000_000), nil)
	rh, _ := edit.ensure_root(&ov)
	mat, merr := edit.materialize_subtree(&ov, rh, tape.ROOT, {flags = {.Attributes, .Include_Root_Comments, .Include_Root_Foot}})
	testing.expect_value(t, merr, nil)
	defer tape.destroy(&mat)
	testing.expect_value(t, mat.present, EVERY)

	// Each node's facts as text, in source order, a style by its name and a namespace by its URI.
	facts_text :: proc(doc: ^tape.Document, at: tape.Node_Index) -> string {
		out: [dynamic]string
		defer delete(out)
		for f in tape.facts_of(doc, at) {
			body := string(tape.span_bytes(doc, f.lo, f.n))
			#partial switch f.kind {
			case .Tag_Number:
				n, _ := tape.fact_number(doc, f)
				body = fmt.tprint(i64(n.bits)) if n.kind == .Int else fmt.tprint(n.bits)
			case .Attribute:
				name, value := tape.attribute(doc, f)
				body = fmt.tprintf("%s=%s", tape.span_bytes(doc, name.lo, name.n), tape.span_bytes(doc, value.lo, value.n))
			case .Namespace:
				body, _ = tape.namespace(doc, at)
			case .Style:
				continue
			}
			append(&out, fmt.tprintf("%v:%s", f.kind, body))
		}
		if st := tape.style(doc, at); st != .None {
			append(&out, fmt.tprintf("Style:%s", tape.STYLE_NAMES[st]))
		}
		return strings.join(out[:], " ", context.temp_allocator)
	}
	mr := tape.Reader{&mat, nil}
	ma, _ := tape.member(mr, tape.ROOT, "a")
	mb, _ := tape.member(mr, tape.ROOT, "b")
	mc, _ := tape.member(mr, mb, "c")
	Want :: struct {
		base, mat: tape.Node_Index,
		base_text, mat_text: string,
	}
	for w in ([]Want{
		{tape.ROOT, tape.ROOT, "Directive:dir Comment:lead Style:block", "Directive:dir Comment:lead Style:block"},
		{a, ma, "Tag:tag Anchor:anc Tag_Number:18446744073709551615 Comment_Inline:inline Style:single", "Tag:tag Anchor:anc Tag_Number:18446744073709551615 Comment_Inline:inline Style:single"},
		{b, mb, "Alias:ali Instruction:pi Doctype:doc Attribute:id=v Namespace:http://www.w3.org/2000/svg Comment_Foot:foot Instruction_Foot:ifoot Style:block", "Alias:ali Instruction:pi Doctype:doc Attribute:id=v Namespace:http://www.w3.org/2000/svg Comment_Foot:foot Instruction_Foot:ifoot Anchor:anc2 Attribute:title=w Style:flow"},
		{c, mc, "Tag_Number:7 Style:plain", "Tag_Number:-5000000000 Style:plain"},
	}) {
		testing.expect_value(t, facts_text(&doc, w.base), w.base_text)
		testing.expect_value(t, facts_text(&mat, w.mat), w.mat_text)
	}

	// A write holding every kind drops none and meets each, and one holding none drops each the document holds.
	for d in ([]^tape.Document{&doc, &mat}) {
		tw: write.Tree
		frames: write.Tree_Frames
		testing.expect_value(t, write.tree_start(&tw, d, {}, EVERY, context.allocator, frames[:]), nil)
		met: tape.Facts
		for {
			s := write.tree_next(&tw, true, false)
			if s.kind == .Done {
				break
			}
			for f in s.facts {
				met += {f.kind}
			}
			met += tape.spelled_facts(d, s.node)
		}
		testing.expect_value(t, write.tree_end(&tw), tape.Facts{})
		testing.expect_value(t, met, EVERY)
		testing.expect_value(t, write.tree_start(&tw, d, {}, {}, context.allocator, frames[:]), nil)
		testing.expect_value(t, write.tree_end(&tw), EVERY)
	}
}

// Objects with more than 64 members spill `dup_table` past its inline `room` into `spill` and propagate OOM cleanly.
@(test)
builder_dups_spills_past_inline_room_and_handles_oom :: proc(t: ^testing.T) {
	testkit.deadline(t)
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	strings.write_byte(&sb, '{')
	for i in 0 ..< 79 {
		fmt.sbprintf(&sb, `"k%d":%d,`, i, i)
	}
	strings.write_string(&sb, `"k0":999}`)
	src := strings.to_string(sb)

	for tc in ([?]struct {
		dups: tape.Duplicates,
		want: string,
	}{
		{.First, "0"},
		{.Last, "999"},
	}) {
		doc, err := mock_build_doc(src, {dups = tc.dups})
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)
		val, p := tape.member({&doc, nil}, tape.ROOT, "k0")
		testing.expect_value(t, p, tape.Presence.Found)
		testing.expect_value(t, string(tape.span_bytes(&doc, doc.nodes[val].lo, doc.nodes[val].n)), tc.want)
	}

	_, rerr := mock_build_doc(src, {dups = .Refuse})
	fault, is_fault := rerr.(tape.Fault)
	testing.expect(t, is_fault && fault.kind == .Duplicate_Key)

	// Force `dup_table` spill OOM via `nil_allocator` on a caller-backed document.
	doc, err := mock_build_doc(src, {dups = .All})
	testing.expect_value(t, err, nil)
	owned_alloc := doc.allocator
	owned_nodes := doc.nodes
	doc.allocator = runtime.nil_allocator()
	oom := build.builder_dups(&doc, .Last, nil)
	testing.expect_value(t, oom, tape.Error(runtime.Allocator_Error.Out_Of_Memory))
	delete(owned_nodes, owned_alloc)
}

// Recomputing saturated object child count in `builder_dups` must count only `.Value` children, never `.Key` containers.
@(test)
builder_dups_saturated_object_with_container_keys :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Build an object with `MAX_CHILDREN + 1` members: `MAX_CHILDREN - 2` unique scalar keys, 2 container keys
	// (`[1, 2]` and `{"x": 1}`), and 1 duplicate of `"k0"` so `builder_dups(.Last)` drops 1 member and recomputes
	// the saturated child count.
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	nodes := make([dynamic]tape.Node, 0, int(tape.MAX_CHILDREN) * 2 + 16)
	defer delete(nodes)

	append(&nodes, tape.Node{lo = 0, kind = .Object, role = .Value, spelling = tape.MAX_CHILDREN})

	n_unique := int(tape.MAX_CHILDREN) - 2
	for i in 0 ..< n_unique {
		klo := u64(strings.builder_len(sb))
		fmt.sbprintf(&sb, "k%d", i)
		kn := u32(u64(strings.builder_len(sb)) - klo)
		vlo := u64(strings.builder_len(sb))
		strings.write_byte(&sb, '1')
		append(&nodes, tape.Node{lo = klo, n = kn, kind = .String, role = .Key})
		append(&nodes, tape.Node{lo = vlo, n = 1, kind = .Number, role = .Value})
	}
	// Container key 1: `[1, 2]` -> `"c1"`
	{
		lo1 := u64(strings.builder_len(sb))
		strings.write_string(&sb, "12c1")
		append(&nodes, tape.Node{lo = lo1, n = 3, kind = .Array, role = .Key, spelling = 2})
		append(&nodes, tape.Node{lo = lo1, n = 1, kind = .Number, role = .Value})
		append(&nodes, tape.Node{lo = lo1 + 1, n = 1, kind = .Number, role = .Value})
		append(&nodes, tape.Node{lo = lo1 + 2, n = 2, kind = .String, role = .Value})
	}
	// Container key 2: `{"x": 1}` -> `"c2"`
	{
		lo2 := u64(strings.builder_len(sb))
		strings.write_string(&sb, "x1c2")
		append(&nodes, tape.Node{lo = lo2, n = 3, kind = .Object, role = .Key, spelling = 1})
		append(&nodes, tape.Node{lo = lo2, n = 1, kind = .String, role = .Key})
		append(&nodes, tape.Node{lo = lo2 + 1, n = 1, kind = .Number, role = .Value})
		append(&nodes, tape.Node{lo = lo2 + 2, n = 2, kind = .String, role = .Value})
	}
	// Duplicate of `"k0"` -> `9`
	{
		dup_lo := u64(strings.builder_len(sb))
		strings.write_string(&sb, "k09")
		append(&nodes, tape.Node{lo = dup_lo, n = 2, kind = .String, role = .Key})
		append(&nodes, tape.Node{lo = dup_lo + 2, n = 1, kind = .Number, role = .Value})
	}

	nodes[0].n = u32(len(nodes))
	counts := make([]tape.Child_Count, 1)
	counts[0] = {node = 0, count = u32(n_unique + 3)}
	owned_nodes := make([]tape.Node, len(nodes))
	copy(owned_nodes, nodes[:])

	doc := tape.Document{
		src       = transmute([]u8)strings.to_string(sb),
		nodes     = owned_nodes,
		counts    = counts,
		format    = &MOCK_FMT,
		allocator = context.allocator,
	}
	defer tape.destroy_document(&doc)

	err := build.builder_dups(&doc, .Last, nil)
	testing.expect_value(t, err, nil)
	testing.expect(t, .Dropped in doc.flags)
	// After dropping the earlier `"k0"`, `n_unique + 2 == MAX_CHILDREN` members remain (never counting the 2 container keys).
	want_children := n_unique + 2
	testing.expect_value(t, tape.child_count(&doc, tape.ROOT, doc.nodes[0]), want_children)
}

// `builder_checkpoint` / `builder_splice_prefix` / `builder_splice_commit` / `builder_nth_object_lo`
// rotate a late prefix ahead of a speculative body while preserving node order, facts, inline-comment targets,
// and `h.closed`.
@(test)
builder_splice_primitives_rotate_nodes_and_facts :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := transmute([]u8)string("prevbodyprefc1c2")
	b: build.Builder
	frames: [16]u64
	build.builder_start(&b, src, &MOCK_FMT, 32, 64, frames[:], context.allocator)
	regs := build.builder_regs(&b)
	emit :: proc(b: ^build.Builder, regs: ^hook.Regs, tok: tape.Token) {
		act: hook.Action
		regs^, act = build.builder_hook_facts(b, regs^, tok)
		assert(act == .Next)
	}

	// Open root object and emit a preceding member `"prev": 1`.
	emit(&b, &regs, {lo = 0, kind = .Object, role = .Value})
	emit(&b, &regs, {lo = 0, n = 4, kind = .String, role = .Key})
	emit(&b, &regs, {lo = 0, n = 4, kind = .Plain, role = .Value})

	// Checkpoint before speculative body `"body": {"inner": null}`.
	cp := build.builder_checkpoint(&b, regs)
	emit(&b, &regs, {lo = 4, n = 4, kind = .String, role = .Key})
	emit(&b, &regs, {lo = 4, n = 4, kind = .Object, role = .Value})
	emit(&b, &regs, {lo = 5, n = 3, kind = .String, role = .Key})
	emit(&b, &regs, {lo = 5, n = 3, kind = .Object, role = .Value})
	emit(&b, &regs, {lo = 8, kind = .End, role = .Value})
	emit(&b, &regs, {lo = 8, kind = .End, role = .Value})

	// `builder_nth_object_lo` locates both speculative `.Object` nodes by 1-based rank.
	lo1, ok1 := build.builder_nth_object_lo(&b, cp.node, build.builder_cursor(&b, regs), 1)
	lo2, ok2 := build.builder_nth_object_lo(&b, cp.node, build.builder_cursor(&b, regs), 2)
	_, ok3 := build.builder_nth_object_lo(&b, cp.node, build.builder_cursor(&b, regs), 3)
	testing.expect(t, ok1 && lo1 == 4 && ok2 && lo2 == 5 && !ok3)

	// Begin prefix splice: inline comment attaches to `"prev"`'s value (`cp.inline_node`), followed by `"pref": null`
	// and a leading comment that attaches to `"body"`.
	mid := build.builder_splice_prefix(&b, regs, cp)
	emit(&b, &regs, {lo = 12, n = 2, kind = .Plain, role = .Comment_Inline})
	emit(&b, &regs, {lo = 8, n = 4, kind = .String, role = .Key})
	emit(&b, &regs, {lo = 8, n = 4, kind = .Null, role = .Value})
	emit(&b, &regs, {lo = 14, n = 2, kind = .Plain, role = .Comment})

	shift := build.builder_splice_commit(&b, regs, cp, mid)
	testing.expect_value(t, shift.lo, cp.node)
	testing.expect_value(t, shift.mid, mid.node)
	testing.expect_value(t, shift.prefix_len, tape.Node_Index(2))
	testing.expect_value(t, shift.body_len, tape.Node_Index(4))

	// Close root object and verify final document order and facts.
	emit(&b, &regs, {lo = u64(len(src)), kind = .End, role = .Value})
	doc, err := build.builder_end(&b, regs, u64(len(src)), nil)
	testing.expect_value(t, err, nil)
	defer tape.destroy(&doc)

	// Order in root must be: "prev" (1..2), "pref" (3..4), "body" (5..8).
	testing.expect_value(t, len(doc.nodes), 9)
	testing.expect_value(t, string(doc.src[doc.nodes[1].lo:][:doc.nodes[1].n]), "prev")
	testing.expect_value(t, string(doc.src[doc.nodes[3].lo:][:doc.nodes[3].n]), "pref")
	testing.expect_value(t, string(doc.src[doc.nodes[5].lo:][:doc.nodes[5].n]), "body")
	testing.expect_value(t, len(doc.facts), 2)
	testing.expect(t, doc.facts[0].kind == .Comment_Inline && doc.facts[0].node == 2)
	testing.expect(t, doc.facts[1].kind == .Comment && doc.facts[1].node == 6)
}

// Trailing `.Instruction` facts past root become `.Instruction_Foot` in `docbuf.place_comments` and must not leave a
// stale `.Instruction` bit in `doc.present`; pre-value `.Instruction` and `.Doctype` must still set their bits.
@(test)
builder_present_clears_trailing_instruction_and_tracks_doctype :: proc(t: ^testing.T) {
	testkit.deadline(t)
	emit :: proc(b: ^build.Builder, regs: ^hook.Regs, tok: tape.Token) {
		act: hook.Action
		regs^, act = build.builder_hook_facts(b, regs^, tok)
		assert(act == .Next)
	}

	// 1. Only a trailing `.Instruction` after root closes -> `doc.present` has `.Instruction_Foot`, NOT `.Instruction`.
	src1 := transmute([]u8)string("{}<?pi?>")
	b1: build.Builder
	frames1: [8]u64
	build.builder_start(&b1, src1, &MOCK_FMT, 8, 16, frames1[:], context.allocator)
	regs1 := build.builder_regs(&b1)
	emit(&b1, &regs1, {lo = 0, n = 1, kind = .Object, role = .Value})
	emit(&b1, &regs1, {lo = 1, n = 1, kind = .End, role = .Value})
	emit(&b1, &regs1, {lo = 2, n = 6, kind = .String, role = .Instruction})
	doc1, err1 := build.builder_end(&b1, regs1, 2, nil)
	testing.expect_value(t, err1, nil)
	defer tape.destroy(&doc1)
	testing.expect_value(t, len(doc1.facts), 1)
	testing.expect_value(t, doc1.facts[0].kind, tape.Fact_Kind.Instruction_Foot)
	testing.expect(t, .Instruction_Foot in doc1.present)
	testing.expect(t, .Instruction not_in doc1.present)

	// 2. Leading `.Doctype` and pre-value `.Instruction` -> both bits present, no `.Instruction_Foot`.
	src2 := transmute([]u8)string("<!DOCTYPE x><?pi?>{}")
	b2: build.Builder
	frames2: [8]u64
	build.builder_start(&b2, src2, &MOCK_FMT, 8, 16, frames2[:], context.allocator)
	regs2 := build.builder_regs(&b2)
	emit(&b2, &regs2, {lo = 0, n = 12, kind = .String, role = .Doctype})
	emit(&b2, &regs2, {lo = 12, n = 6, kind = .String, role = .Instruction})
	emit(&b2, &regs2, {lo = 18, n = 1, kind = .Object, role = .Value})
	emit(&b2, &regs2, {lo = 19, n = 1, kind = .End, role = .Value})
	doc2, err2 := build.builder_end(&b2, regs2, u64(len(src2)), nil)
	testing.expect_value(t, err2, nil)
	defer tape.destroy(&doc2)
	testing.expect(t, .Doctype in doc2.present)
	testing.expect(t, .Instruction in doc2.present)
	testing.expect(t, .Instruction_Foot not_in doc2.present)
}

// `partial_repeat` on a full node room ending in a closed container key (no value yet) must allocate a sentinel slot
// and never read out of bounds; range-stamped `dups_scan_object` must handle nested ancestor keys and >64-key spills.
@(test)
builder_dups_partial_container_key_and_range_stamp :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// 1. Full lent room (5 nodes): root object `{ "a": 1, [1]: <fault> }` where node 4 is inside container key `[1]`.
	src := transmute([]u8)string(`{"a":1,[1]:?}`)
	lent := make([]tape.Node, 5)
	defer delete(lent)
	frames: [8]u64
	b: build.Builder
	build.builder_start(&b, src, &MOCK_FMT, 5, 5, frames[:], context.allocator, lent = lent)
	regs := build.builder_regs(&b)
	toks := [?]tape.Token{
		{lo = 0, n = 1, kind = .Object, role = .Value},
		{lo = 2, n = 1, kind = .String, role = .Key},
		{lo = 5, n = 1, kind = .Number, role = .Value},
		{lo = 7, n = 1, kind = .Array, role = .Key},
		{lo = 8, n = 1, kind = .Number, role = .Value},
		{lo = 9, n = 1, kind = .End, role = .Value},
	}
	for tok in toks {
		act: hook.Action
		regs, act = build.builder_hook(&b, regs, tok)
		testing.expect_value(t, act, hook.Action.Next)
	}
	fault := tape.Fault{at = 11, rules = &MOCK_RULES, kind = .Bad_Char}
	_, err := build.builder_end(&b, regs, 0, fault, refuse = true, rules = &MOCK_RULES)
	f, is_fault := err.(tape.Fault)
	testing.expect(t, is_fault && f.kind == .Bad_Char && f.at == 11)

	// 2. Nested objects with ancestor keys before and after inner objects, plus a >64-key object spilling `room[128]`.
	sb: strings.Builder
	strings.builder_init(&sb)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, `{"pre":1,"nest":{"k0":1,"k1":2,"deep":{"k0":3,"k1":4}},"post":2,"wide":{`)
	for i in 0 ..< 80 {
		if i > 0 {
			strings.write_byte(&sb, ',')
		}
		fmt.sbprintf(&sb, `"w%02d":%d`, i, i)
	}
	strings.write_string(&sb, `,"w42":999}}`)
	text := strings.to_string(sb)

	doc_refuse, err_refuse := mock_build_doc(text)
	testing.expect_value(t, err_refuse, nil)
	err_dup := build.builder_dups(&doc_refuse, .Refuse, &MOCK_RULES)
	df, is_df := err_dup.(tape.Fault)
	testing.expect(t, is_df && df.kind == .Duplicate_Key)

	doc_last, err_last := mock_build_doc(text)
	testing.expect_value(t, err_last, nil)
	defer tape.destroy(&doc_last)
	testing.expect_value(t, build.builder_dups(&doc_last, .Last, &MOCK_RULES), nil)
	testing.expect(t, .Dropped in doc_last.flags)
}

@(test)
builder_dups_seeded_hash_semantics :: proc(t: ^testing.T) {
	testkit.deadline(t)

	sb: strings.Builder
	strings.builder_init(&sb)
	defer strings.builder_destroy(&sb)
	strings.write_byte(&sb, '{')
	for i in 0 ..< 40 {
		if i > 0 {
			strings.write_byte(&sb, ',')
		}
		fmt.sbprintf(&sb, `"k_%02d":%d`, i, i)
	}
	strings.write_string(&sb, `,"k_17":999}`)
	text := strings.to_string(sb)

	for seed in ([]u64{0xDEAD_BEEF_1122_3344, tape.random_seed()}) {
		doc_ref, err_ref := mock_build_doc(text, tape.Options{seed = seed})
		testing.expect_value(t, err_ref, nil)
		defer tape.destroy(&doc_ref)
		dup_err := build.builder_dups(&doc_ref, .Refuse, &MOCK_RULES, seed)
		df, is_df := dup_err.(tape.Fault)
		testing.expect(t, is_df && df.kind == .Duplicate_Key)

		doc_first, err_first := mock_build_doc(text, tape.Options{dups = .First, seed = seed})
		testing.expect_value(t, err_first, nil)
		defer tape.destroy(&doc_first)
		testing.expect_value(t, build.builder_dups(&doc_first, .First, &MOCK_RULES, seed), nil)
		testing.expect(t, .Dropped in doc_first.flags)
		first_n, first_p, first_aerr := tape.length(tape.Reader{doc = &doc_first}, 0, context.allocator)
		testing.expect(t, first_aerr == nil && first_p == .Found && first_n == 40)
		val_first, pres_first := tape.member(tape.Reader{doc = &doc_first}, 0, "k_17")
		testing.expect(t, pres_first == .Found && node_text_raw(&doc_first, val_first) == "17")

		doc_last, err_last := mock_build_doc(text, tape.Options{dups = .Last, seed = seed})
		testing.expect_value(t, err_last, nil)
		defer tape.destroy(&doc_last)
		testing.expect_value(t, build.builder_dups(&doc_last, .Last, &MOCK_RULES, seed), nil)
		testing.expect(t, .Dropped in doc_last.flags)
		val_node, pres := tape.member(tape.Reader{doc = &doc_last}, 0, "k_17")
		testing.expect(t, pres == .Found && node_text_raw(&doc_last, val_node) == "999")
	}
}
