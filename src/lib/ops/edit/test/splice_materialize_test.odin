package edit_test

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:strings"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import mt "stury:testkit/mock_tape"
import "stury:testkit/util"

@(test)
splice_flat_and_move_engine :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator

	// 1. Flat splices: unsorted input, insertion + replacement + deletion, `rewritten` & `Splice_Record` tracking.
	{
		src := transmute([]u8)string("0123456789")
		splices := [3]edit.Splice{
			{lo = 7, hi = 9, text = transmute([]u8)string("XYZ"), seq = 0, base_node = 3, flags = {.Subtree_Only, .Rewritten}},
			{lo = 2, hi = 2, text = transmute([]u8)string("++"), seq = 1, base_node = 1},
			{lo = 4, hi = 6, text = nil, seq = 2, base_node = 2, flags = {.Full_Rewalk}},
		}
		out, recs, rew, err := edit.apply_splices(src, splices[:], alloc)
		testing.expect(t, err == nil)
		defer delete(out, alloc)
		defer delete(recs, alloc)
		defer delete(rew, alloc)
		testing.expect_value(t, string(out), "01++236XYZ9")
		testing.expect_value(t, len(recs), 3)
		testing.expect(t, recs[0].dst_lo == 2 && recs[0].dst_hi == 4 && recs[0].base_node == 1)
		testing.expect(t, recs[1].dst_lo == 6 && recs[1].dst_hi == 6 && recs[1].full_rewalk)
		testing.expect(t, recs[2].dst_lo == 7 && recs[2].dst_hi == 10 && recs[2].subtree_only)
		testing.expect(t, len(rew) == 1 && rew[0].lo == 7 && rew[0].hi == 10)
	}

	// 2. Overlapping flat splices refused with `.Layout_Reflow_Needed`.
	{
		src := transmute([]u8)string("abcdef")
		bad := [2]edit.Splice{
			{lo = 1, hi = 4, text = transmute([]u8)string("X"), seq = 0},
			{lo = 3, hi = 5, text = transmute([]u8)string("Y"), seq = 1},
		}
		_, _, _, err := edit.apply_splices(src, bad[:], alloc)
		ref, is_ref := err.(edit.Refusal)
		testing.expect(t, is_ref && ref.kind == .Layout_Reflow_Needed && ref.group == .Layout_Conflict)
	}

	// 3. Reverse-order move boundary insertion (no duplicate), post-block `s.hi` insertion, and `rewritten` on move block.
	{
		src := transmute([]u8)string("AAAAAAAAAA" + "BBBBBBBBBB")
		moves := [2]edit.Move{{lo = 10, hi = 20}, {lo = 0, hi = 10}}
		splices := [3]edit.Splice{
			{lo = 0, hi = 20, seq = 0, moves = moves[:], flags = {.Rewritten}},
			{lo = 10, hi = 10, text = transmute([]u8)string("X"), seq = 1},
			{lo = 20, hi = 20, text = transmute([]u8)string("Z"), seq = 2},
		}
		out, recs, rew, err := edit.apply_splices(src, splices[:], alloc)
		testing.expect(t, err == nil)
		defer delete(out, alloc)
		defer delete(recs, alloc)
		defer delete(rew, alloc)
		testing.expect_value(t, string(out), "XBBBBBBBBBBAAAAAAAAAAZ")
		testing.expect(t, len(rew) == 1 && rew[0].lo == 0 && rew[0].hi == 21)
		testing.expect_value(t, len(recs), 2)
	}

	// 4. Nested move blocks + inner leaf replacement + written move separators.
	{
		src := transmute([]u8)string("[a,b]|[c,d]")
		inner_moves := [3]edit.Move{
			{lo = 3, hi = 4},
			{text = transmute([]u8)string(","), written = true},
			{lo = 1, hi = 2},
		}
		outer_moves := [3]edit.Move{
			{lo = 6, hi = 11},
			{text = transmute([]u8)string("|"), written = true},
			{lo = 0, hi = 5},
		}
		splices := [3]edit.Splice{
			{lo = 0, hi = 11, seq = 0, moves = outer_moves[:]},
			{lo = 1, hi = 4, seq = 1, moves = inner_moves[:]},
			{lo = 7, hi = 8, text = transmute([]u8)string("C"), seq = 2},
		}
		out, recs, rew, err := edit.apply_splices(src, splices[:], alloc)
		testing.expect(t, err == nil)
		defer delete(out, alloc)
		defer delete(recs, alloc)
		defer delete(rew, alloc)
		testing.expect_value(t, string(out), "[C,d]|[b,a]")
	}

	// 5. Inner splice straddling a move boundary is refused.
	{
		src := transmute([]u8)string("0123456789")
		moves := [2]edit.Move{{lo = 5, hi = 10}, {lo = 0, hi = 5}}
		splices := [2]edit.Splice{
			{lo = 0, hi = 10, seq = 0, moves = moves[:]},
			{lo = 4, hi = 6, text = transmute([]u8)string("X"), seq = 1},
		}
		_, _, _, err := edit.apply_splices(src, splices[:], alloc)
		ref, is_ref := err.(edit.Refusal)
		testing.expect(t, is_ref && ref.kind == .Layout_Reflow_Needed)
	}

	// 6. `validate_order` with `max(u32)`, duplicates, deleted slots, and valid permutations.
	{
		del := [3]bool{false, true, false}
		testing.expect(t, edit.validate_order({2, 3, 0}, del[:], 1, alloc) == nil)
		testing.expect(t, edit.validate_order({max(u32), 0}, del[:2], 0, alloc) != nil)
		testing.expect(t, edit.validate_order({0, 1, 2}, del[:], 0, alloc) != nil)
		testing.expect(t, edit.validate_order({0, 0}, del[:], 0, alloc) != nil)
		testing.expect(t, edit.validate_order({0}, del[:], 0, alloc) != nil)
	}

	// 7. `nil_allocator` OOM safety on both flat and move splices.
	{
		src := transmute([]u8)string("hello world")
		flat := [1]edit.Splice{{lo = 0, hi = 1, text = transmute([]u8)string("H")}}
		_, _, _, oom1 := edit.apply_splices(src, flat[:], runtime.nil_allocator())
		testing.expect(t, oom1 == .Out_Of_Memory)

		mv := [1]edit.Move{{lo = 0, hi = 5}}
		mspl := [1]edit.Splice{{lo = 0, hi = 5, moves = mv[:]}}
		_, _, _, oom2 := edit.apply_splices(src, mspl[:], runtime.nil_allocator())
		testing.expect(t, oom2 == .Out_Of_Memory)
	}
}

@(test)
splice_utilities_and_run_text_commit :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator

	// Line / whitespace / EOL / indent / quote / comment-delete / drop-range utilities.
	crlf := transmute([]u8)string("  hello\r\n\tworld\r\n")
	testing.expect_value(t, edit.detect_eol(crlf), "\r\n")
	testing.expect_value(t, edit.detect_eol(transmute([]u8)string("a\nb\n")), "\n")
	testing.expect_value(t, edit.line_start(crlf, 5), u64(0))
	testing.expect_value(t, edit.next_line(crlf, 2), u64(9))
	testing.expect_value(t, edit.line_indent(crlf, 5), "  ")
	testing.expect(t, edit.first_on_line(crlf, 2) && !edit.first_on_line(crlf, 3))
	testing.expect_value(t, edit.default_indent_unit({}), "  ")
	testing.expect_value(t, edit.default_indent_unit({indent = 4}), "    ")
	testing.expect_value(t, edit.default_indent_unit({tab = true}), "\t")

	// `comment_delete_span` full-line vs inline.
	csrc := transmute([]u8)string("  // head\nx = 1   // tail\n")
	clo, chi := edit.comment_delete_span(csrc, 2, 9, false)
	testing.expect(t, clo == 0 && chi == 10)
	ilo, ihi := edit.comment_delete_span(csrc, 18, 25, true)
	testing.expect(t, ilo == 15 && ihi == 25)

	// `drop_splices_in_range` removes splices inside `[lo, hi]`.
	sp_arr := make([dynamic]edit.Splice, 0, 4, alloc)
	defer delete(sp_arr)
	_ = edit.push_splice(&sp_arr, 2, 4, base_node = 1)
	_ = edit.push_splice(&sp_arr, 10, 10, base_node = 2)
	_ = edit.push_splice(&sp_arr, 11, 11, base_node = 3)
	edit.drop_splices_in_range(&sp_arr, 0, 10)
	testing.expect(t, len(sp_arr) == 1 && sp_arr[0].base_node == 3)

	// C1: `extract_point_splices_suffix` excludes `.End_Insert` splices (e.g. root `.Comment_Foot`).
	clear(&sp_arr)
	append(&sp_arr, edit.Splice{lo = 10, hi = 10, text = transmute([]u8)string(" // tail")})
	append(&sp_arr, edit.Splice{lo = 10, hi = 10, text = transmute([]u8)string("\n# foot\n"), flags = {.End_Insert}})
	eof_out := make([dynamic]u8, alloc)
	defer delete(eof_out)
	has_suf, suf_err := edit.extract_point_splices_suffix(&sp_arr, 10, &eof_out)
	testing.expect(t, suf_err == nil && has_suf && string(eof_out[:]) == " // tail")
	testing.expect(t, len(sp_arr) == 1 && .End_Insert in sp_arr[0].flags)

	// `run_text_commit`: clean overlay bypasses emitters; dirty overlay invokes fast_emit -> frag_check;
	// wrong root kind refused with `.Root_Shape`.
	doc, err := mj_build(transmute([]u8)string(`{"a": 1, "b": 2}`), alloc)
	testing.expect(t, err == nil)
	defer tape.destroy_document(&doc)

	ov: edit.Overlay
	testing.expect(t, edit.init(&ov, &doc, alloc) == nil)
	defer edit.destroy(&ov)

	State :: struct {
		fast_calls, struct_calls, frag_calls, val_calls: int,
	}
	st: State
	tc := edit.Text_Composer{
		target      = &MOCK_JSON_FMT,
		extra_clean = true,
		req_root    = .Object,
		root_msg    = "root must be object",
		user        = &st,
		validate    = proc(data: rawptr, src: []u8, a: runtime.Allocator) -> tape.Error {
			(^State)(data).val_calls += 1
			d, derr := mj_build(src, a)
			if derr != nil { return derr }
			tape.destroy_document(&d)
			return nil
		},
		validate_data = &st,
		fast_emit     = proc(user: rawptr, o: ^edit.Overlay, d: ^tape.Document, splices: ^[dynamic]edit.Splice, _: runtime.Allocator) -> (ok: bool, err: edit.Error) {
			(^State)(user).fast_calls += 1
			a_n, _ := tape.member(tape.Reader{doc = d}, tape.ROOT, "a")
			lo, hi, _ := edit.node_byte_span(d, a_n)
			_ = o
			edit.push_splice(splices, lo, hi, transmute([]u8)string("42"), a_n, subtree_only = true) or_return
			return true, nil
		},
		struct_emit = proc(user: rawptr, _: ^edit.Overlay, _: ^tape.Document, _: string, _: ^[dynamic]edit.Splice, _: ^tape.Facts, _: runtime.Allocator) -> edit.Error {
			(^State)(user).struct_calls += 1
			return nil
		},
		frag_check = proc(user: rawptr, _: []u8, _: []edit.Splice_Record, _: runtime.Allocator) -> (bool, edit.Error) {
			(^State)(user).frag_calls += 1
			return false, nil
		},
	}

	// Clean commit -> clones bytes directly without calling emitters or validate.
	res0, cerr0 := edit.run_text_commit(&ov, &tc, {}, alloc)
	testing.expect(t, cerr0 == nil && string(res0.bytes) == `{"a": 1, "b": 2}`)
	testing.expect(t, st.fast_calls == 0 && st.struct_calls == 0 && st.val_calls == 0)
	edit.destroy_commit_result(&res0)

	// Leaf edit -> hits `fast_emit` and `frag_check`, skipping `struct_emit` and full `validate`.
	an, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "a")
	ah, _ := edit.handle_for_base(&ov, an)
	testing.expect(t, edit.set(&ov, ah, edit.val_int(42)) == nil)
	res1, cerr1 := edit.run_text_commit(&ov, &tc, {}, alloc)
	testing.expect(t, cerr1 == nil && string(res1.bytes) == `{"a": 42, "b": 2}`)
	testing.expect(t, st.fast_calls == 1 && st.struct_calls == 0 && st.frag_calls == 1 && st.val_calls == 0)
	edit.destroy_commit_result(&res1)

	// Root replaced with `.Array` -> refused by `req_root = .Object` with `.Root_Shape`.
	rh, _ := edit.ensure_root(&ov)
	testing.expect(t, edit.set(&ov, rh, edit.val_array()) == nil)
	res2, cerr2 := edit.run_text_commit(&ov, &tc, {}, alloc)
	edit.destroy_commit_result(&res2)
	ref2, is_ref2 := cerr2.(edit.Refusal)
	testing.expect(t, is_ref2 && ref2.kind == .Root_Shape)
}

@(private = "file")
must_apply_splices :: proc(t: ^testing.T, src: []u8, splices: []edit.Splice, alloc: runtime.Allocator) -> edit.Commit_Result {
	out, recs, rew, aerr := edit.apply_splices(src, splices, alloc)
	testing.expect_value(t, aerr, nil)
	return edit.Commit_Result{bytes = out, splices = recs, rewritten = rew, allocator = alloc}
}

@(test)
splice_doc_shift_fragment_and_incremental_parity :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator

	// 1. `shift_fragment_tape`: `.Mapped_Nodes` takes copy path (never steals), preserves `SPELLING_PLACED`
	//    offsets unshifted, and preserves spelling-encoded `.Style`/`.Tag` in `present`.
	{
		b: Doc_Builder
		db_init(&b, &MOCK_JSON_FMT, alloc)
		// Wrap 1 dummy prefix node (2 bytes) + real object with a `SPELLING_PLACED` key and styled/tagged value.
		db_scalar(&b, .String, "XX")
		obj := db_open(&b, .Object)
		// `SPELLING_PLACED` key: `lo = 7` is column index, NOT a byte offset!
		append(&b.nodes, tape.Node{lo = 7, n = 0, kind = .String, role = .Key, spelling = tape.SPELLING_PLACED | tape.SPELLING_DECODE})
		val := db_scalar(&b, .String, "2026-11-29", .Value, MOCK_TAG_DATE)
		b.present += {.Style, .Tag}
		db_close(&b, obj, 1)
		_ = val

		doc := db_doc(&b)
		doc.flags += {.Mapped_Nodes, .Borrowed, .Styles, .Dates}
		// Copy doc struct so `shift_fragment_tape` destroys only the copy while `.Borrowed` keeps `b` intact.
		dcopy := doc
		ft, serr := edit.shift_fragment_tape(&dcopy, base_lo = 100, strip_nodes = 1, strip_bytes = 2, allocator = alloc)
		testing.expect(t, serr == nil)
		defer edit.destroy_fragment_tape(&ft)
		defer db_destroy(&b)

		testing.expect_value(t, len(ft.nodes), 3)
		// Placed key keeps `lo == 7` untouched!
		testing.expect_value(t, ft.nodes[1].lo, u64(7))
		// Normal value shifted from `2` -> `2 - 2 + 100 = 100`.
		testing.expect_value(t, ft.nodes[2].lo, u64(100))
		testing.expect(t, .Style in ft.present && .Tag in ft.present)
	}

	// 2. `full_doc`-only `Fragment_Tape` cleanup with zero allocator.
	{
		d, derr := mj_build(transmute([]u8)string(`[1,2]`), alloc)
		testing.expect(t, derr == nil)
		ft := edit.Fragment_Tape{full_doc = d}
		edit.destroy_fragment_tape(&ft)
		testing.expect(t, ft.full_doc == nil)
	}

	// 3. Incremental `splice_document` parity with `.Comment_Inline`, root `.Comment_Foot`, and ancestor facts.
	{
		src := transmute([]u8)string("{\n  // head a\n  \"a\": 1, // tail a\n  \"b\": [10, 20]\n  // foot\n}\n")
		doc, derr := mj_build(src, alloc)
		testing.expect(t, derr == nil)
		defer tape.destroy_document(&doc)

		a_n, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "a")
		b_n, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "b")
		b1_n, _ := tape.element(tape.Reader{doc = &doc}, b_n, 1)
		alo, ahi, _ := edit.node_byte_span(&doc, a_n)
		blo, bhi, _ := edit.node_byte_span(&doc, b1_n)

		splices := [2]edit.Splice{
			{lo = alo, hi = ahi, text = transmute([]u8)string("1234567"), seq = 0, base_node = a_n, flags = {.Subtree_Only}},
			{lo = blo, hi = bhi, text = transmute([]u8)string(`{"nested": true}`), seq = 1, base_node = b1_n, flags = {.Subtree_Only}},
		}
		res := must_apply_splices(t, src, splices[:], alloc)
		defer edit.destroy_commit_result(&res)

		spliced, serr := edit.splice_document(&doc, &res, {}, mj_walk_fragment, nil, mj_full_build, nil, alloc)
		testing.expect(t, serr == nil)
		defer tape.destroy_document(&spliced)

		fresh, ferr := mj_build(res.bytes, alloc)
		testing.expect(t, ferr == nil)
		defer tape.destroy_document(&fresh)
		docs_semantically_equal(t, &spliced, &fresh, "incremental comments + subtree grow")
	}

	// 4. `any_byte_delta` with canceling deltas (`+3` then `-3`) so middle nodes shift properly even though
	//    `running_byte_delta == 0` at the tail!
	{
		src := transmute([]u8)string(`{"a": 1, "mid": 2, "z": 1000, "tail": 9}`)
		doc, derr := mj_build(src, alloc)
		testing.expect(t, derr == nil)
		defer tape.destroy_document(&doc)

		an, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "a")
		zn, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "z")
		alo, ahi, _ := edit.node_byte_span(&doc, an)
		zlo, zhi, _ := edit.node_byte_span(&doc, zn)

		splices := [2]edit.Splice{
			{lo = alo, hi = ahi, text = transmute([]u8)string("1000"), seq = 0, base_node = an, flags = {.Subtree_Only}},
			{lo = zlo, hi = zhi, text = transmute([]u8)string("1"), seq = 1, base_node = zn, flags = {.Subtree_Only}},
		}
		res := must_apply_splices(t, src, splices[:], alloc)
		defer edit.destroy_commit_result(&res)

		spliced, serr := edit.splice_document(&doc, &res, {}, mj_walk_fragment, nil, mj_full_build, nil, alloc)
		testing.expect(t, serr == nil)
		defer tape.destroy_document(&spliced)

		fresh, ferr := mj_build(res.bytes, alloc)
		testing.expect(t, ferr == nil)
		defer tape.destroy_document(&fresh)
		docs_semantically_equal(t, &spliced, &fresh, "canceling +3/-3 byte deltas")
	}

	// 5. `Budget.depth` and `Budget.nodes` enforced in `splice_document` (both incremental and full_doc fallback).
	{
		src := transmute([]u8)string(`{"a": 1}`)
		doc, derr := mj_build(src, alloc)
		testing.expect(t, derr == nil)
		defer tape.destroy_document(&doc)

		an, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "a")
		alo, ahi, _ := edit.node_byte_span(&doc, an)
		splices := [1]edit.Splice{
			{lo = alo, hi = ahi, text = transmute([]u8)string(`[[[1]]]`), seq = 0, base_node = an, flags = {.Subtree_Only}},
		}
		res := must_apply_splices(t, src, splices[:], alloc)
		defer edit.destroy_commit_result(&res)

		// Depth 1 (root object) + 3 (`[[[1]]]`) = 4 > budget.depth(3) -> `.Depth` exceeded.
		_, err_d := edit.splice_document(&doc, &res, {budget = {depth = 3}}, mj_walk_fragment, nil, mj_full_build, nil, alloc)
		ex_d, is_d := err_d.(tape.Exceeded)
		testing.expect(t, is_d && ex_d.kind == .Depth)

		// Node budget too small -> `.Nodes` exceeded.
		_, err_n := edit.splice_document(&doc, &res, {budget = {nodes = 3}}, mj_walk_fragment, nil, mj_full_build, nil, alloc)
		ex_n, is_n := err_n.(tape.Exceeded)
		testing.expect(t, is_n && ex_n.kind == .Nodes)
	}
}

@(test)
splice_doc_own_src_ownership_and_present_bits :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator

	// 1. `own_src = true` clears `res.bytes = nil` across empty splices, incremental splice, fallback full build,
	//    and `full_doc` walker returns; error paths leave `res.bytes` intact for `destroy_commit_result`.
	{
		src := transmute([]u8)string(`{"a": 1, "b": 2}`)
		doc, derr := mj_build(src, alloc)
		testing.expect(t, derr == nil)
		defer tape.destroy_document(&doc)

		// 1a. Zero splices (`own_src = true`).
		{
			buf := make([]u8, len(src), alloc)
			copy(buf, src)
			res := edit.Commit_Result{bytes = buf, allocator = alloc}
			out_doc, serr := edit.splice_document(&doc, &res, {own_src = true}, mj_walk_fragment, nil, mj_full_build, nil, alloc)
			testing.expect(t, serr == nil && .Owns_Src in out_doc.flags && res.bytes == nil)
			edit.destroy_commit_result(&res)
			defer tape.destroy_document(&out_doc)
			docs_semantically_equal(t, &out_doc, &doc, "own_src zero splice")
		}

		a_n, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "a")
		alo, ahi, _ := edit.node_byte_span(&doc, a_n)
		splices := [1]edit.Splice{{lo = alo, hi = ahi, text = transmute([]u8)string("42"), base_node = a_n, flags = {.Subtree_Only}}}

		run_own_src :: proc(t: ^testing.T, doc: ^tape.Document, src: []u8, splices: []edit.Splice, walker: edit.Fragment_Walker, full: edit.Full_Builder, alloc: runtime.Allocator, expect_ok := true, budget := tape.Budget{}) {
			out, recs, rew, aerr := edit.apply_splices(src, splices, alloc)
			testing.expect(t, aerr == nil)
			res := edit.Commit_Result{bytes = out, splices = recs, rewritten = rew, allocator = alloc}
			d, serr := edit.splice_document(doc, &res, {own_src = true, budget = budget}, walker, nil, full, nil, alloc)
			if !expect_ok {
				testing.expect(t, serr != nil && res.bytes != nil)
				edit.destroy_commit_result(&res)
				return
			}
			testing.expect(t, serr == nil && .Owns_Src in d.flags && res.bytes == nil)
			edit.destroy_commit_result(&res)
			defer tape.destroy_document(&d)
			an, _ := tape.member(tape.Reader{doc = &d}, tape.ROOT, "a")
			testing.expect_value(t, string(tape.span_bytes(&d, d.nodes[an].lo, d.nodes[an].n)), "42")
		}
		// 1b. Incremental splice, 1c. fallback_full_build, 1d. ft.full_doc (+ node budget), 1e. error path.
		run_own_src(t, &doc, src, splices[:], mj_walk_fragment, mj_full_build, alloc)
		run_own_src(t, &doc, src, splices[:], nil, mj_full_build, alloc)
		full_walker :: proc(_: rawptr, s: []u8, _: edit.Byte_Range, _: edit.Fragment_Context, a: runtime.Allocator) -> (ft: edit.Fragment_Tape, err: tape.Error) {
			d := mj_build(s, a) or_return
			return edit.Fragment_Tape{full_doc = d}, nil
		}
		run_own_src(t, &doc, src, splices[:], full_walker, nil, alloc)
		run_own_src(t, &doc, src, splices[:], full_walker, nil, alloc, expect_ok = false, budget = {nodes = 2})
		run_own_src(t, &doc, src, splices[:], mj_walk_fragment, mj_full_build, alloc, expect_ok = false, budget = {nodes = 2})
	}

	// 2. Removing the only date clears `.Tag` in `spliced.present`, while a surviving date keeps it, and a styled
	//    document keeps `.Style` on every node.
	{
		src := transmute([]u8)string(`{"a": "2026-11-29", "b": "keep"}`)
		doc, derr := mj_build(src, alloc)
		testing.expect(t, derr == nil)
		defer tape.destroy_document(&doc)

		a_n, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "a")
		b_n, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "b")
		doc.nodes[a_n].spelling |= MOCK_TAG_DATE
		doc.present += {.Style, .Tag}
		doc.flags += {.Styles, .Dates}

		// Replace `"a"` (the sole date) with plain `99`: `.Tag` clears.
		alo, ahi, _ := edit.node_byte_span(&doc, a_n)
		sp_a := [1]edit.Splice{{lo = alo, hi = ahi, text = transmute([]u8)string("99"), base_node = a_n, flags = {.Subtree_Only}}}
		res1 := must_apply_splices(t, src, sp_a[:], alloc)
		defer edit.destroy_commit_result(&res1)

		spliced1, serr1 := edit.splice_document(&doc, &res1, {}, mj_walk_fragment, nil, mj_full_build, nil, alloc)
		testing.expect(t, serr1 == nil)
		defer tape.destroy_document(&spliced1)
		testing.expect(t, .Style in spliced1.present && .Tag not_in spliced1.present)

		// Now `"b"` is a date too: replacing `"a"` keeps `.Tag`.
		doc.nodes[b_n].spelling |= MOCK_TAG_DATE
		spliced2, serr2 := edit.splice_document(&doc, &res1, {}, mj_walk_fragment, nil, mj_full_build, nil, alloc)
		testing.expect(t, serr2 == nil)
		defer tape.destroy_document(&spliced2)
		testing.expect(t, .Style in spliced2.present && .Tag in spliced2.present)

		// Replacing `"b"` while `"a"` is untouched keeps both `.Style` and `.Tag` (even with `len(doc.facts) == 0`)!
		blo, bhi, _ := edit.node_byte_span(&doc, b_n)
		sp_b := [1]edit.Splice{{lo = blo, hi = bhi, text = transmute([]u8)string("7"), base_node = b_n, flags = {.Subtree_Only}}}
		res3 := must_apply_splices(t, src, sp_b[:], alloc)
		defer edit.destroy_commit_result(&res3)

		spliced3, serr3 := edit.splice_document(&doc, &res3, {}, mj_walk_fragment, nil, mj_full_build, nil, alloc)
		testing.expect(t, serr3 == nil)
		defer tape.destroy_document(&spliced3)
		testing.expect(t, .Style in spliced3.present && .Tag in spliced3.present)
	}
}

@(test)
materialize_subtree_coverage :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator

	// 1. `Tabular_Ext` row materialization expands synthetic header keys into explicit `.Key` nodes.
	{
		b: Doc_Builder
		db_init(&b, &MOCK_JSON_FMT, alloc)
		defer db_destroy(&b)
		rows := [2][]string{{"alice", "30", "nyc"}, {"bob", "25", "sf"}}
		db_build_table(&b, {"name", "age", "city"}, rows[:])
		doc := db_doc(&b)

		ov: edit.Overlay
		testing.expect(t, edit.init(&ov, &doc, alloc) == nil)
		defer edit.destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		mat, merr := edit.materialize_subtree(&ov, rh, tape.ROOT, {}, alloc)
		testing.expect(t, merr == nil)
		defer tape.destroy_document(&mat)

		row0, p0 := tape.element(tape.Reader{doc = &mat}, tape.ROOT, 0)
		testing.expect(t, p0 == .Found)
		city_n, pc := tape.member(tape.Reader{doc = &mat}, row0, "city")
		testing.expect(t, pc == .Found)
		testing.expect_value(t, string(tape.span_bytes(&mat, mat.nodes[city_n].lo, mat.nodes[city_n].n)), "nyc")
	}

	// 2. Floats (`1.0`, `-0.0`, `NaN`, `Infinity`, `-Infinity`), `.Style`, `.Tag` (from both `facts` and spelled dates),
	//    `root_style`, `wrap_key`, `track_handle`, `target_format` -> `.Tolerated`.
	{
		b: Doc_Builder
		db_init(&b, &MOCK_JSON_FMT, alloc)
		defer db_destroy(&b)
		root := db_open(&b, .Object)
		db_scalar(&b, .String, "d", .Key)
		db_scalar(&b, .String, "quoted", .Value, MOCK_STYLE_SINGLE)
		db_scalar(&b, .String, "day", .Key)
		db_scalar(&b, .String, "2026-11-29", .Value, MOCK_TAG_DATE)
		db_scalar(&b, .String, "f", .Key)
		db_scalar(&b, .Number, "2.5", .Value)
		db_close(&b, root, 3)
		b.present += {.Style, .Tag}
		doc := db_doc(&b)
		doc.flags += {.Styles, .Dates}

		ov: edit.Overlay
		testing.expect(t, edit.init(&ov, &doc, alloc) == nil)
		defer edit.destroy(&ov)

		fh, _ := edit.set_path(&ov, {tape.Name("f")}, edit.val_float(1.0))
		neg_zero := f64(-0.0)
		_, _ = edit.set_path(&ov, {tape.Name("nz")}, edit.val_float(neg_zero))
		_, _ = edit.set_path(&ov, {tape.Name("nan")}, edit.val_float(math.nan_f64()))
		_, _ = edit.set_path(&ov, {tape.Name("inf")}, edit.val_float(math.inf_f64(1)))
		_, _ = edit.set_path(&ov, {tape.Name("ninf")}, edit.val_float(math.inf_f64(-1)))
		testing.expect(t, edit.set_fact(&ov, fh, .Tag, {"float_tag"}) == nil)
		// C2: padded single-line comment on non-markup format must not gain a trailing space.
		testing.expect(t, edit.set_fact(&ov, fh, .Comment, {"hello"}) == nil)

		rh, _ := edit.ensure_root(&ov)
		tracked := tape.NO_NODE
		mat, merr := edit.materialize_subtree(&ov, rh, tape.ROOT, {
			wrap_key      = "wrap",
			root_style    = .Flow,
			track_handle  = fh,
			tracked_node  = &tracked,
			target_format = &MOCK_JSON_FMT,
			flags         = {.Attributes, .Include_Root_Comments, .Include_Root_Foot},
		}, alloc)
		testing.expect(t, merr == nil)
		defer tape.destroy_document(&mat)

		testing.expect(t, .Synthetic_Src in mat.flags && .Tolerated not_in mat.flags)
		testing.expect(t, tracked != tape.NO_NODE)
		testing.expect_value(t, string(tape.span_bytes(&mat, mat.nodes[tracked].lo, mat.nodes[tracked].n)), "1.0")
		f_cmts := tape.facts_of(&mat, tracked)
		has_exact_cmt := false
		for fc in f_cmts {
			if fc.kind == .Comment { has_exact_cmt = string(tape.fact_body(&mat, fc)) == " hello" }
		}
		testing.expect(t, has_exact_cmt)
		// G137-F02: tracking root while materializing a non-root member leaves `tracked_node == NO_NODE`.
		tn_sub := tape.NO_NODE
		sub_mat, smerr := edit.materialize_subtree(&ov, fh, tape.NO_NODE, {track_handle = rh, tracked_node = &tn_sub}, alloc)
		testing.expect(t, smerr == nil && tn_sub == tape.NO_NODE)
		tape.destroy_document(&sub_mat)

		wrap_v, wp := tape.member(tape.Reader{doc = &mat}, tape.ROOT, "wrap")
		testing.expect(t, wp == .Found)
		// `root_style` is the wrapped root value's style.
		testing.expect_value(t, tape.style(&mat, wrap_v), tape.Style.Flow)

		// Untouched `d` keeps its style and `day` its date, read back from `mat.facts`.
		d_n, dp := tape.member(tape.Reader{doc = &mat}, wrap_v, "d")
		testing.expect(t, dp == .Found)
		testing.expect_value(t, tape.style(&mat, d_n), tape.Style.Single)
		day_n, _ := tape.member(tape.Reader{doc = &mat}, wrap_v, "day")
		testing.expect_value(t, tape.style(&mat, day_n), tape.Style.Plain)
		has_date := false
		for f in tape.facts_of(&mat, day_n) {
			if f.kind == .Tag && string(tape.span_bytes(&mat, f.lo, f.n)) == "date-local" { has_date = true }
		}
		testing.expect(t, has_date)

		// Verify `-0.0`, `NaN`, `Infinity`, `-Infinity` spellings round-trip via `mat_number`.
		nz_n, _ := tape.member(tape.Reader{doc = &mat}, wrap_v, "nz")
		testing.expect_value(t, string(tape.span_bytes(&mat, mat.nodes[nz_n].lo, mat.nodes[nz_n].n)), "-0.0")
		nan_n, _ := tape.member(tape.Reader{doc = &mat}, wrap_v, "nan")
		testing.expect_value(t, string(tape.span_bytes(&mat, mat.nodes[nan_n].lo, mat.nodes[nan_n].n)), "NaN")
		inf_n, _ := tape.member(tape.Reader{doc = &mat}, wrap_v, "inf")
		testing.expect_value(t, string(tape.span_bytes(&mat, mat.nodes[inf_n].lo, mat.nodes[inf_n].n)), "Infinity")
		ninf_n, _ := tape.member(tape.Reader{doc = &mat}, wrap_v, "ninf")
		testing.expect_value(t, string(tape.span_bytes(&mat, mat.nodes[ninf_n].lo, mat.nodes[ninf_n].n)), "-Infinity")
	}

	// 3. Sorted `cx.counts`: nested outer container (> MAX_CHILDREN) finishes AFTER inner container (> MAX_CHILDREN),
	//    so `cx.counts` MUST be sorted ascending by `Child_Count.node` for `tape.child_count` binary search!
	{
		n_big := int(tape.MAX_CHILDREN) + 4
		doc, derr := mj_build(transmute([]u8)string(`[]`), alloc)
		testing.expect(t, derr == nil)
		defer tape.destroy_document(&doc)

		ov: edit.Overlay
		testing.expect(t, edit.init(&ov, &doc, alloc) == nil)
		defer edit.destroy(&ov)

		inner_elems := make([]edit.Handle, n_big, alloc)
		defer delete(inner_elems, alloc)
		for i in 0 ..< n_big {
			inner_elems[i], _ = edit.new_node(&ov, edit.val_int(i64(i)))
		}
		inner_arr, _ := edit.new_node(&ov, edit.val_array(inner_elems))

		outer_elems := make([]edit.Handle, n_big, alloc)
		defer delete(outer_elems, alloc)
		outer_elems[0] = inner_arr
		for i in 1 ..< n_big {
			outer_elems[i], _ = edit.new_node(&ov, edit.val_null())
		}
		rh, _ := edit.ensure_root(&ov)
		testing.expect(t, edit.set(&ov, rh, edit.val_array(outer_elems)) == nil)

		mat, merr := edit.materialize_subtree(&ov, rh, tape.ROOT, {}, alloc)
		testing.expect(t, merr == nil)
		defer tape.destroy_document(&mat)

		testing.expect_value(t, len(mat.counts), 2)
		testing.expect(t, mat.counts[0].node < mat.counts[1].node)
		testing.expect_value(t, tape.child_count(&mat, 0, mat.nodes[0]), n_big)
		testing.expect_value(t, tape.child_count(&mat, 1, mat.nodes[1]), n_big)
	}

	// 4. `.Dedup_Keys` and `.Flatten_Arrays` (including base sibling before replaced array) + `.Attributes` + C3 renamed `#text`.
	{
		dup_fmt := MOCK_JSON_FMT
		dup_fmt.facts += {.Attribute}
		dup_fmt.dups = .Group
		doc, derr := mj_build(transmute([]u8)string(`{"item":"old","#text":"a","foo":"b"}`), alloc, &dup_fmt)
		testing.expect(t, derr == nil)
		defer tape.destroy_document(&doc)

		ov: edit.Overlay
		testing.expect(t, edit.init(&ov, &doc, alloc) == nil)
		defer edit.destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		testing.expect(t, edit.rename_member(&ov, rh, "#text", "was_text") == nil)
		testing.expect(t, edit.rename_member(&ov, rh, "foo", "#text") == nil)

		// > 32 members with duplicates to hit the map-backed `dedup_effective_members` path.
		kbuf: [32]u8
		for i in 0 ..< 40 {
			k := fmt.bprintf(kbuf[:], "k%02d", i % 20)
			_, _ = edit.insert_member(&ov, rh, -1, k, edit.val_int(i64(i)))
		}
		// Add an array member to test `.Flatten_Arrays` (dropping earlier base `"item"`).
		e0, _ := edit.new_node(&ov, edit.val_string("one"))
		e1, _ := edit.new_node(&ov, edit.val_string("two"))
		ae := [2]edit.Handle{e0, e1}
		_, _ = edit.insert_member(&ov, rh, -1, "item", edit.val_array(ae[:]))
		testing.expect(t, edit.set_fact(&ov, e0, .Attribute, {"a&b\"c"}, "x") == nil)

		mat, merr := edit.materialize_subtree(&ov, rh, tape.ROOT, {
			flags = {.Dedup_Keys, .Flatten_Arrays, .Attributes},
		}, alloc)
		testing.expect(t, merr == nil)
		defer tape.destroy_document(&mat)

		// 20 deduplicated keys + `was_text` + `#text` + 2 flattened `item` entries = 24 children (base `"item"` dropped).
		testing.expect_value(t, tape.child_count(&mat, 0, mat.nodes[0]), 24)
		wt_n, wtp := tape.member(tape.Reader{doc = &mat}, tape.ROOT, "was_text")
		tx_n, txp := tape.member(tape.Reader{doc = &mat}, tape.ROOT, "#text")
		testing.expect(t, wtp == .Found && !tape.is_text_key(mat.nodes[wt_n - 1]))
		testing.expect(t, txp == .Found && tape.is_text_key(mat.nodes[tx_n - 1]))
		testing.expect(t, .Attribute in mat.present)
		// The attribute reads back with no format as the text it was set to, unescaped.
		for f in mat.facts {
			if f.kind == .Attribute {
				an, av := tape.attribute(&mat, f)
				testing.expect(t, string(tape.span_bytes(&mat, an.lo, an.n)) == "x" && string(tape.span_bytes(&mat, av.lo, av.n)) == "a&b\"c")
				testing.expect(t, av.spelling & tape.SPELLING_DECODE == 0)
			}
		}
		// Last value for `k00` must be `20` (not `0`).
		k00, kp := tape.member(tape.Reader{doc = &mat}, tape.ROOT, "k00")
		testing.expect(t, kp == .Found)
		testing.expect_value(t, string(tape.span_bytes(&mat, mat.nodes[k00].lo, mat.nodes[k00].n)), "20")
	}

	// 5. `materialize_subtree` with `nil_allocator` fails cleanly with `.Out_Of_Memory`.
	{
		doc, derr := mj_build(transmute([]u8)string(`{"a": 1}`), alloc)
		testing.expect(t, derr == nil)
		defer tape.destroy_document(&doc)
		ov: edit.Overlay
		testing.expect(t, edit.init(&ov, &doc, alloc) == nil)
		defer edit.destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		_, oom := edit.materialize_subtree(&ov, rh, tape.ROOT, {}, runtime.nil_allocator())
		testing.expect(t, oom == .Out_Of_Memory)
	}
}

// A subtree much wider than the first allocations materializes whole, whether the root is a base container, a base
// scalar or a node with no base.
@(test)
materialize_subtree_sizes_by_base_subtree :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator

	WIDE :: 300
	sb := strings.builder_make(alloc)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, `{"pad":[1,2],"wide":[`)
	for i in 0 ..< WIDE {
		if i > 0 {
			strings.write_byte(&sb, ',')
		}
		fmt.sbprintf(&sb, "%d", i)
	}
	strings.write_string(&sb, `],"s":7}`)
	doc, err := mj_build(sb.buf[:], alloc)
	testing.expect(t, err == nil)
	defer tape.destroy_document(&doc)
	r := tape.Reader{doc = &doc}

	expect_element :: proc(t: ^testing.T, mat: ^tape.Document, arr: tape.Node_Index, i: int, want: string, loc := #caller_location) {
		n, p := tape.element(tape.Reader{doc = mat}, arr, i)
		testing.expectf(t, p == .Found && string(tape.span_bytes(mat, mat.nodes[n].lo, mat.nodes[n].n)) == want, "element %d: want %q", i, want, loc = loc)
	}

	// 1. The wide base array with one element replaced.
	{
		wide, pw := tape.member(r, tape.ROOT, "wide")
		testing.expect(t, pw == .Found)
		ov: edit.Overlay
		testing.expect(t, edit.init(&ov, &doc, alloc) == nil)
		defer edit.destroy(&ov)
		wh, _ := edit.handle_for_base(&ov, wide)
		_, serr := edit.set_element(&ov, wh, 5, edit.val_int(555))
		testing.expect(t, serr == nil)
		mat, merr := edit.materialize_subtree(&ov, wh, wide, {}, alloc)
		testing.expect(t, merr == nil)
		defer tape.destroy_document(&mat)
		n, p, lerr := tape.length(tape.Reader{doc = &mat}, tape.ROOT, context.temp_allocator)
		testing.expect(t, lerr == nil && p == .Found)
		testing.expect_value(t, n, WIDE)
		expect_element(t, &mat, tape.ROOT, 4, "4")
		expect_element(t, &mat, tape.ROOT, 5, "555")
		expect_element(t, &mat, tape.ROOT, WIDE - 1, "299")
	}

	// 2. The unedited root keeps the wide member.
	{
		ov: edit.Overlay
		testing.expect(t, edit.init(&ov, &doc, alloc) == nil)
		defer edit.destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		mat, merr := edit.materialize_subtree(&ov, rh, tape.ROOT, {}, alloc)
		testing.expect(t, merr == nil)
		defer tape.destroy_document(&mat)
		wide, pw := tape.member(tape.Reader{doc = &mat}, tape.ROOT, "wide")
		testing.expect(t, pw == .Found)
		expect_element(t, &mat, wide, WIDE - 1, "299")
		s, ps := tape.member(tape.Reader{doc = &mat}, tape.ROOT, "s")
		testing.expect(t, ps == .Found && string(tape.span_bytes(&mat, mat.nodes[s].lo, mat.nodes[s].n)) == "7")
	}

	// 3. A base scalar and a node with no base.
	{
		s, ps := tape.member(r, tape.ROOT, "s")
		testing.expect(t, ps == .Found)
		ov: edit.Overlay
		testing.expect(t, edit.init(&ov, &doc, alloc) == nil)
		defer edit.destroy(&ov)
		sh, _ := edit.handle_for_base(&ov, s)
		mat, merr := edit.materialize_subtree(&ov, sh, s, {}, alloc)
		testing.expect(t, merr == nil)
		defer tape.destroy_document(&mat)
		testing.expect_value(t, len(mat.nodes), 1)
		testing.expect_value(t, string(tape.span_bytes(&mat, mat.nodes[0].lo, mat.nodes[0].n)), "7")
	}
}

@(test)
splice_doc_ext_counts_and_bounded_arena :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator

	// 1. `Markup_Ext` scopes shift across `node_delta`, while `Html_Ext` falls back to `full_build`.
	{
		src := transmute([]u8)string(`{"a": 1, "b": {"x": 2}}`)
		doc, derr := mj_build(src, alloc)
		testing.expect(t, derr == nil)
		defer tape.destroy_document(&doc)

		b_n, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "b")
		scopes := [1]tape.Markup_Scope{{node = b_n, end = b_n + tape.Node_Index(doc.nodes[b_n].n)}}
		ext, eerr := tape.ext_make({format = tape.Markup_Ext{scopes = scopes[:]}}, alloc)
		testing.expect(t, eerr == nil)
		doc.ext = ext

		a_n, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "a")
		alo, ahi, _ := edit.node_byte_span(&doc, a_n)
		// Replace scalar `1` with `[1, 2]` -> `node_delta = +2`, so `b` scope shifts by +2!
		splices := [1]edit.Splice{{lo = alo, hi = ahi, text = transmute([]u8)string("[1, 2]"), base_node = a_n, flags = {.Subtree_Only}}}
		res := must_apply_splices(t, src, splices[:], alloc)
		defer edit.destroy_commit_result(&res)

		spliced, serr := edit.splice_document(&doc, &res, {}, mj_walk_fragment, nil, mj_full_build, nil, alloc)
		testing.expect(t, serr == nil && spliced.ext != nil)
		defer tape.destroy_document(&spliced)
		mext, is_m := spliced.ext.format.(tape.Markup_Ext)
		testing.expect(t, is_m && len(mext.scopes) == 1 && mext.scopes[0].node == b_n + 2)

		// Now attach `Html_Ext` -> must trigger `full_build` fallback cleanly.
		free(doc.ext, alloc)
		hext, herr := tape.ext_make({format = tape.Html_Ext{}}, alloc)
		testing.expect(t, herr == nil)
		doc.ext = hext
		full_called := false
		fb_builder :: proc(data: rawptr, s: []u8, a: runtime.Allocator) -> (tape.Document, tape.Error) {
			(^bool)(data)^ = true
			return mj_build(s, a)
		}
		spliced2, serr2 := edit.splice_document(&doc, &res, {}, mj_walk_fragment, nil, fb_builder, &full_called, alloc)
		testing.expect(t, serr2 == nil && full_called)
		tape.destroy_document(&spliced2)

		// C2+C3: `.Heap` `sheet.archive` must be cloned `.Inline` (no alias/double-free) and freed on steal teardown.
		free(doc.ext, alloc)
		arch := make([]u8, 4, alloc)
		copy(arch, "xlsx")
		sext, sherr := tape.ext_make({sheet = {archive = arch, archive_mode = .Heap}}, alloc)
		testing.expect_value(t, sherr, nil)
		doc.ext = sext
		spliced3, serr3 := edit.splice_document(&doc, &res, {}, mj_walk_fragment, nil, mj_full_build, nil, alloc)
		testing.expect(t, serr3 == nil && spliced3.ext != nil && spliced3.ext.sheet.archive_mode == .Inline && raw_data(spliced3.ext.sheet.archive) != raw_data(arch))
		tape.destroy_document(&spliced3)
		sarch := make([]u8, 4, alloc)
		copy(sarch, "xlsm")
		sd, sderr := mj_build(transmute([]u8)string(`{"x":1}`), alloc)
		testing.expect_value(t, sderr, nil)
		sd.ext, _ = tape.ext_make({sheet = {archive = sarch, archive_mode = .Heap}}, alloc)
		ft_steal, fterr := edit.shift_fragment_tape(&sd, 0, 0, 0, alloc)
		testing.expect_value(t, fterr, nil)
		edit.destroy_fragment_tape(&ft_steal)
	}

	// 2. `full_doc` returned from `Fragment_Walker` enforces `Budget.nodes` and returns `full_doc` cleanly.
	{
		src := transmute([]u8)string(`{"a": 1}`)
		doc, derr := mj_build(src, alloc)
		testing.expect(t, derr == nil)
		defer tape.destroy_document(&doc)

		a_n, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "a")
		alo, ahi, _ := edit.node_byte_span(&doc, a_n)
		splices := [1]edit.Splice{{lo = alo, hi = ahi, text = transmute([]u8)string("2"), base_node = a_n, flags = {.Subtree_Only}}}
		out, recs, rew, aerr := edit.apply_splices(src, splices[:], alloc)
		testing.expect(t, aerr == nil)
		res := edit.Commit_Result{bytes = out, splices = recs, rewritten = rew, allocator = alloc}
		defer edit.destroy_commit_result(&res)

		full_walker :: proc(_: rawptr, s: []u8, _: edit.Byte_Range, _: edit.Fragment_Context, a: runtime.Allocator) -> (ft: edit.Fragment_Tape, err: tape.Error) {
			d := mj_build(s, a) or_return
			return edit.Fragment_Tape{full_doc = d}, nil
		}
		d_ok, e_ok := edit.splice_document(&doc, &res, {}, full_walker, nil, nil, nil, alloc)
		testing.expect(t, e_ok == nil && len(d_ok.nodes) == 3)
		tape.destroy_document(&d_ok)
	}
}

// Splices given in any order apply as they do sorted, ties at one `lo` (an insertion before a replacement, a move block
// before the splices inside it) included.
@(test)
splice_order_does_not_change_the_result :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator
	src := make([]u8, 256)
	defer delete(src)
	for i in 0 ..< len(src) {
		src[i] = u8('a' + i % 26)
	}
	insert := transmute([]u8)string("<>")
	replace := transmute([]u8)string("R")
	halves := [2]edit.Move{{lo = 128, hi = 256}, {lo = 0, hi = 128}}

	for with_block in ([2]bool{false, true}) {
		sorted := make([dynamic]edit.Splice, alloc)
		defer delete(sorted)
		if with_block {
			append(&sorted, edit.Splice{lo = 0, hi = 256, seq = 0, moves = halves[:], flags = {.Rewritten}})
		}
		for k in 0 ..< 30 {
			lo := u64(k * 8 + 2)
			append(&sorted, edit.Splice{lo = lo, hi = lo, text = insert, seq = len(sorted), base_node = tape.Node_Index(2 * k + 1)})
			append(&sorted, edit.Splice{lo = lo, hi = lo + 3, text = replace, seq = len(sorted), base_node = tape.Node_Index(2 * k + 2), flags = {.Rewritten}})
		}
		want_out, want_recs, want_rew, want_err := edit.apply_splices(src, sorted[:], alloc)
		testing.expect(t, want_err == nil)
		defer delete(want_out, alloc)
		defer delete(want_recs, alloc)
		defer delete(want_rew, alloc)

		shuffled := make([]edit.Splice, len(sorted), alloc)
		defer delete(shuffled, alloc)
		for i in 0 ..< len(sorted) {
			shuffled[(i * 37 + 11) % len(sorted)] = sorted[i]
		}
		got_out, got_recs, got_rew, got_err := edit.apply_splices(src, shuffled, alloc)
		testing.expect(t, got_err == nil)
		defer delete(got_out, alloc)
		defer delete(got_recs, alloc)
		defer delete(got_rew, alloc)
		testing.expect_value(t, string(got_out), string(want_out))
		testing.expect_value(t, len(got_recs), len(want_recs))
		for rec, i in got_recs {
			testing.expectf(t, rec == want_recs[i], "record %d: %v, want %v", i, rec, want_recs[i])
		}
		testing.expect_value(t, len(got_rew), len(want_rew))
	}

	// C1: `sort_splices` comparator must be a strict total order across mixed `NO_NODE` + real `base_node`.
	perms := [6][3]tape.Node_Index{
		{tape.NO_NODE, 5, 10}, {tape.NO_NODE, 10, 5},
		{5, tape.NO_NODE, 10}, {5, 10, tape.NO_NODE},
		{10, tape.NO_NODE, 5}, {10, 5, tape.NO_NODE},
	}
	for end_ins in ([2]bool{false, true}) {
		want := "N,10,5" if end_ins else "5,10,N"
		for pm in perms {
			sp := [3]edit.Splice{
				{lo = 1, hi = 1, seq = 0, base_node = pm[0], flags = {.End_Insert} if end_ins else {}, text = transmute([]u8)string("N" if pm[0] == tape.NO_NODE else ("5" if pm[0] == 5 else "10"))},
				{lo = 1, hi = 1, seq = 1, base_node = pm[1], flags = {.End_Insert} if end_ins else {}, text = transmute([]u8)string("N" if pm[1] == tape.NO_NODE else ("5" if pm[1] == 5 else "10"))},
				{lo = 1, hi = 1, seq = 2, base_node = pm[2], flags = {.End_Insert} if end_ins else {}, text = transmute([]u8)string("N" if pm[2] == tape.NO_NODE else ("5" if pm[2] == 5 else "10"))},
			}
			res := must_apply_splices(t, src[:2], sp[:], alloc)
			defer edit.destroy_commit_result(&res)
			got := fmt.tprintf("%s,%s,%s", string(res.bytes[res.splices[0].dst_lo:res.splices[0].dst_hi]), string(res.bytes[res.splices[1].dst_lo:res.splices[1].dst_hi]), string(res.bytes[res.splices[2].dst_lo:res.splices[2].dst_hi]))
			testing.expect_value(t, got, want)
		}
	}
}

@(private = "file")
fold_attr_name_decode :: proc "contextless" (src: []u8, tok: tape.Node, buf: []u8, ext: ^tape.Format_Ext) -> (string, bool) {
	if tok.spelling & tape.SPELLING_DECODE == 0 {
		return mt.decode_markup(src, tok, buf, ext)
	}
	n := int(tok.n)
	if len(buf) < n {
		return "", false
	}
	for b, i in src[tok.lo:][:n] {
		buf[i] = b + ('a' - 'A') if b >= 'A' && b <= 'Z' else b
	}
	return string(buf[:n]), true
}

// An attribute whose name requires decoding (`.Name_Decodes`, e.g. HTML ASCII case-folding) must go through the
// decode path during `materialize_subtree` rather than copying raw uppercase bytes verbatim and stripping the mark.
@(test)
materialize_decodes_name_decodes_attribute :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator
	fold_fmt := MOCK_JSON_FMT
	fold_fmt.facts += {.Attribute}
	fold_fmt.decode = fold_attr_name_decode
	fold_fmt.room = mt.room_markup

	src := transmute([]u8)string(`<div ID="main">hi</div>`)
	nodes := [3]tape.Node{
		{lo = 0, n = 3, kind = .Object, role = .Value, spelling = 1},
		{lo = 1, n = 3, kind = .String, role = .Key},
		{lo = 15, n = 2, kind = .String, role = .Value},
	}
	facts := [1]tape.Fact{
		{lo = 5, n = 9, node = 2, kind = .Attribute, spelling = 2, marks = {.Name_Decodes}},
	}
	doc := tape.Document{src = src, nodes = nodes[:], facts = facts[:], format = &fold_fmt, present = {.Attribute}, root_close = u64(len(src))}

	ov: edit.Overlay
	testing.expect_value(t, edit.init(&ov, &doc, alloc), nil)
	defer edit.destroy(&ov)
	rh, rerr := edit.ensure_root(&ov)
	testing.expect_value(t, rerr, nil)

	mat, merr := edit.materialize_subtree(&ov, rh, tape.ROOT, {flags = {.Attributes}}, alloc)
	testing.expect_value(t, merr, nil)
	defer tape.destroy_document(&mat)

	found := false
	for f in mat.facts {
		if f.kind == .Attribute {
			kt, vt := tape.attribute(&mat, f)
			testing.expect_value(t, f.marks, tape.Fact_Marks{})
			testing.expect_value(t, string(tape.span_bytes(&mat, kt.lo, kt.n)), "id")
			testing.expect_value(t, string(tape.span_bytes(&mat, vt.lo, vt.n)), "main")
			found = true
		}
	}
	testing.expect(t, found)
}

// `materialize_subtree` on an untouched object containing container keys (`[1, 2]` and `{"k": 3}`) must advance
// past each container key with `node_after` and emit the container key subtree cleanly before its value.
@(test)
materialize_object_with_container_keys :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator

	src := transmute([]u8)string("12valk3in4a10")
	nodes := [?]tape.Node{
		{lo = 0, n = 13, kind = .Object, role = .Value, spelling = 3},
		// Member 0: key `[1, 2]` -> value `"val"`
		{lo = 0, n = 3, kind = .Array, role = .Key, spelling = 2},
		{lo = 0, n = 1, kind = .Number, role = .Value},
		{lo = 1, n = 1, kind = .Number, role = .Value},
		{lo = 2, n = 3, kind = .String, role = .Value},
		// Member 1: key `{"k": 3}` -> value `{"in": 4}`
		{lo = 5, n = 3, kind = .Object, role = .Key, spelling = 1},
		{lo = 5, n = 1, kind = .String, role = .Key},
		{lo = 6, n = 1, kind = .Number, role = .Value},
		{lo = 7, n = 3, kind = .Object, role = .Value, spelling = 1},
		{lo = 7, n = 2, kind = .String, role = .Key},
		{lo = 9, n = 1, kind = .Number, role = .Value},
		// Member 2: scalar key `"a"` -> value `10`
		{lo = 10, n = 1, kind = .String, role = .Key},
		{lo = 11, n = 2, kind = .Number, role = .Value},
	}
	doc := tape.Document{src = src, nodes = nodes[:], format = &MOCK_JSON_FMT}

	ov: edit.Overlay
	testing.expect_value(t, edit.init(&ov, &doc, alloc), nil)
	defer edit.destroy(&ov)
	rh, rerr := edit.ensure_root(&ov)
	testing.expect_value(t, rerr, nil)

	mat, merr := edit.materialize_subtree(&ov, rh, tape.ROOT, {}, alloc)
	testing.expect_value(t, merr, nil)
	defer tape.destroy_document(&mat)

	testing.expect_value(t, len(mat.nodes), len(nodes))
	testing.expect_value(t, mat.nodes[0].n, u32(len(nodes)))
	testing.expect_value(t, tape.child_count(&mat, tape.ROOT, mat.nodes[0]), 3)
	// Member 0: container key `[1, 2]` (indices 1..3), value `"val"` (index 4)
	testing.expect(t, mat.nodes[1].kind == .Array && mat.nodes[1].role == .Key && mat.nodes[1].n == 3)
	testing.expect_value(t, string(tape.span_bytes(&mat, mat.nodes[4].lo, mat.nodes[4].n)), "val")
	// Member 1: container key `{"k": 3}` (indices 5..7), value `{"in": 4}` (indices 8..10)
	testing.expect(t, mat.nodes[5].kind == .Object && mat.nodes[5].role == .Key && mat.nodes[5].n == 3)
	testing.expect(t, mat.nodes[8].kind == .Object && mat.nodes[8].role == .Value && mat.nodes[8].n == 3)
	testing.expect_value(t, string(tape.span_bytes(&mat, mat.nodes[9].lo, mat.nodes[9].n)), "in")
	testing.expect_value(t, string(tape.span_bytes(&mat, mat.nodes[10].lo, mat.nodes[10].n)), "4")
	// Member 2: scalar key `"a"` (index 11), value `10` (index 12)
	testing.expect_value(t, string(tape.span_bytes(&mat, mat.nodes[11].lo, mat.nodes[11].n)), "a")
	testing.expect_value(t, string(tape.span_bytes(&mat, mat.nodes[12].lo, mat.nodes[12].n)), "10")
}

// `splice_document` must reject `.Cut` documents, compute `root_close` using only splices at or before `base.root_close`,
// and preserve spanless (`f.n == 0`) facts like `.Style` and `.Namespace` attached to `m.old_start`.
@(test)
splice_document_cut_root_close_and_spanless_facts :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator

	// 1. `.Cut` document is refused cleanly.
	{
		doc, derr := mj_build(transmute([]u8)string(`{"a": 1}`), alloc)
		testing.expect_value(t, derr, nil)
		defer tape.destroy_document(&doc)
		doc.flags += {.Cut}
		res := edit.Commit_Result{bytes = doc.src}
		_, serr := edit.splice_document(&doc, &res, {}, mj_walk_fragment, nil, mj_full_build, nil, alloc)
		ref, is_ref := serr.(edit.Refusal)
		testing.expect(t, is_ref && ref.kind == .Partial_Document)
	}

	// 2. Splicing bytes AFTER `base.root_close` (e.g. a trailing foot comment) must NOT shift `root_close`,
	//    while splicing BEFORE `base.root_close` DOES shift `root_close`.
	{
		src := transmute([]u8)string("{\"a\": 1, \"b\": 2} // old\n")
		doc, derr := mj_build(src, alloc)
		testing.expect_value(t, derr, nil)
		defer tape.destroy_document(&doc)
		testing.expect_value(t, doc.root_close, u64(16))

		a_n, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "a")
		b_n, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "b")
		alo, ahi, _ := edit.node_byte_span(&doc, a_n)

		// Splice 0 edits `"a"` inside root (`1` -> `1234`, delta +3).
		// Splice 1 edits trailing comment `[17, 23)` past `base.root_close = 16` (`// old` -> `// much longer foot`, delta +13).
		splices := [2]edit.Splice{
			{lo = alo, hi = ahi, text = transmute([]u8)string("1234"), seq = 0, base_node = a_n, flags = {.Subtree_Only}},
			{lo = 17, hi = 23, text = transmute([]u8)string("// much longer foot"), seq = 1, base_node = b_n, flags = {.Subtree_Only}},
		}
		res := must_apply_splices(t, src, splices[:], alloc)
		defer edit.destroy_commit_result(&res)

		// Custom fragment walker: walks normal JSON slice for splice 0, keeps original `b_n` scalar for trailing-comment splice 1.
		trailing_walk :: proc(_: rawptr, new_src: []u8, dst: edit.Byte_Range, ctx: edit.Fragment_Context, a: runtime.Allocator) -> (edit.Fragment_Tape, tape.Error) {
			if new_src[dst.lo] == '/' {
				ns := make([]tape.Node, 1, a)
				ns[0] = ctx.base.nodes[ctx.base_node]
				ns[0].lo += 3 // shifted by splice 0
				return edit.Fragment_Tape{nodes = ns, allocator = a}, nil
			}
			return mj_walk_fragment(nil, new_src, dst, ctx, a)
		}
		spliced, serr := edit.splice_document(&doc, &res, {}, trailing_walk, nil, mj_full_build, nil, alloc)
		testing.expect_value(t, serr, nil)
		defer tape.destroy_document(&spliced)
		// `root_close` must shift ONLY by +3 (16 -> 19), NOT by +3 + 13 = +16 (32)!
		testing.expect_value(t, spliced.root_close, u64(19))
	}

	// 3. Spanless facts (`f.n == 0`: `.Style` and `.Namespace`) attached to `m.old_start` must survive clean splice.
	{
		src := transmute([]u8)string(`{"a": 1, "b": 2}`)
		doc, derr := mj_build(src, alloc)
		testing.expect_value(t, derr, nil)
		defer tape.destroy_document(&doc)

		a_n, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "a")
		alo, ahi, _ := edit.node_byte_span(&doc, a_n)

		facts := make([]tape.Fact, 2, alloc)
		facts[0] = {node = a_n, lo = alo, n = 0, kind = .Namespace, spelling = u16(tape.Known_Namespace.Svg)}
		facts[1] = {node = a_n, lo = alo, n = 0, kind = .Style, value_at = u32(tape.Style.Hex)}
		doc.facts = facts
		doc.present += {.Namespace, .Style}

		splices := [1]edit.Splice{
			{lo = alo, hi = ahi, text = transmute([]u8)string("42"), seq = 0, base_node = a_n, flags = {.Subtree_Only}},
		}
		res := must_apply_splices(t, src, splices[:], alloc)
		defer edit.destroy_commit_result(&res)

		spliced, serr := edit.splice_document(&doc, &res, {}, mj_walk_fragment, nil, mj_full_build, nil, alloc)
		testing.expect_value(t, serr, nil)
		defer tape.destroy_document(&spliced)

		testing.expect(t, .Namespace in spliced.present && .Style in spliced.present)
		testing.expect_value(t, len(spliced.facts), 2)
		if len(spliced.facts) == 2 {
			testing.expect(t, spliced.facts[0].kind == .Namespace && spliced.facts[0].node == a_n && spliced.facts[0].n == 0 && spliced.facts[0].lo == alo)
			testing.expect(t, spliced.facts[1].kind == .Style && spliced.facts[1].node == a_n && spliced.facts[1].n == 0 && spliced.facts[1].lo == alo)
		}

		// 4. Nil `res` is cleanly refused with `.No_Document`.
		_, nerr := edit.splice_document(&doc, nil, {}, mj_walk_fragment, nil, mj_full_build, nil, alloc)
		nref, is_nref := nerr.(edit.Refusal)
		testing.expect(t, is_nref && nref.kind == .No_Document)

		// 5. Fragment carrying a `.Wide` `.Tag_Number` fact must fall back to `full_build`.
		wide_walker :: proc(_: rawptr, s: []u8, r: edit.Byte_Range, ctx: edit.Fragment_Context, a: runtime.Allocator) -> (ft: edit.Fragment_Tape, err: tape.Error) {
			ft = mj_walk_fragment(nil, s, r, ctx, a) or_return
			fs := make([]tape.Fact, 1, a) or_return
			fs[0] = {node = 0, lo = r.lo, n = 0, kind = .Tag_Number, value_at = 0, marks = {.Wide}}
			ft.facts = fs
			ft.present += {.Tag_Number}
			return ft, nil
		}
		full_called := false
		fb_builder :: proc(data: rawptr, s: []u8, a: runtime.Allocator) -> (tape.Document, tape.Error) {
			(^bool)(data)^ = true
			return mj_build(s, a)
		}
		wspliced, wserr := edit.splice_document(&doc, &res, {}, wide_walker, nil, fb_builder, &full_called, alloc)
		testing.expect(t, wserr == nil && full_called)
		tape.destroy_document(&wspliced)

		// 6. C4: `.Borrowed` base doc + 0 splices must deep-copy and clear `.Borrowed`.
		borrowed := doc
		borrowed.flags += {.Borrowed}
		zres := edit.Commit_Result{bytes = doc.src}
		zout, zserr := edit.splice_document(&borrowed, &zres, {}, mj_walk_fragment, nil, mj_full_build, nil, alloc)
		testing.expect(t, zserr == nil && .Borrowed not_in zout.flags && raw_data(zout.nodes) != raw_data(doc.nodes) && raw_data(zout.facts) != raw_data(doc.facts))
		tape.destroy_document(&zout)

		// 7. C5: trailing root fact (`lo >= src_hi`) must sort before fragment descendant facts (`ff.node > 0`).
		doc.facts = make([]tape.Fact, 1, alloc)
		doc.facts[0] = {node = a_n, lo = ahi, n = 0, kind = .Comment_Inline}
		delete(facts, alloc)
		child_fact_walk :: proc(_: rawptr, s: []u8, r: edit.Byte_Range, _: edit.Fragment_Context, a: runtime.Allocator) -> (ft: edit.Fragment_Tape, err: tape.Error) {
			ns := make([]tape.Node, 2, a) or_return
			ns[0] = {lo = r.lo, n = 2, kind = .Array, role = .Value, spelling = 1}
			ns[1] = {lo = r.lo, n = 1, kind = .Number, role = .Value}
			fs := make([]tape.Fact, 1, a) or_return
			fs[0] = {node = 1, lo = r.lo, n = 0, kind = .Comment}
			return edit.Fragment_Tape{nodes = ns, facts = fs, present = {.Comment}, allocator = a}, nil
		}
		cspliced, cserr := edit.splice_document(&doc, &res, {}, child_fact_walk, nil, mj_full_build, nil, alloc)
		testing.expect_value(t, cserr, nil)
		defer tape.destroy_document(&cspliced)
		testing.expect(t, len(cspliced.facts) == 2 && cspliced.facts[0].node == a_n && cspliced.facts[1].node == a_n + 1)
		testing.expect(t, len(tape.facts_of(&cspliced, a_n)) == 1 && len(tape.facts_of(&cspliced, a_n + 1)) == 1)
	}
}

@(test)
decode_token_text_tmp_retains_right_aligned_buffer :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator

	// Mock format whose `decode` writes right-aligned inside `dst` (like `cbor.integer_text` writing `buf[16:21]`).
	right_room :: proc "contextless" (src: []u8, tok: tape.Token, ext: ^tape.Format_Ext) -> int {
		_ = src; _ = tok; _ = ext
		return 64
	}
	right_decode :: proc "contextless" (src: []u8, tok: tape.Token, dst: []u8, ext: ^tape.Format_Ext) -> (string, bool) {
		_ = src; _ = tok; _ = ext
		val := "65535"
		if len(dst) < len(val) { return "", false }
		start := len(dst) - len(val)
		copy(dst[start:], val)
		return string(dst[start:]), true
	}
	fmt_right := MOCK_JSON_FMT
	fmt_right.room = right_room
	fmt_right.decode = right_decode

	src := transmute([]u8)string("x")
	nodes := [1]tape.Node{{lo = 0, n = 1, kind = .Number, role = .Key, spelling = tape.SPELLING_DECODE}}
	doc := tape.Document{src = src, nodes = nodes[:], format = &fmt_right}

	tk, err := edit.decode_node_text_tmp(&doc, 0, alloc)
	testing.expect_value(t, err, nil)
	defer edit.free_tmp_text(tk, alloc)
	testing.expect(t, tk.buf != nil)
	testing.expect_value(t, tk.text, "65535")
}

@(test)
splice_hws_full_rewalk_and_preserved_comments :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator

	// 1. `.Full_Rewalk` replacement with matching leading indentation does not overlap an
	//    insertion or move block anchored at the first non-whitespace byte of the same line.
	{
		src := transmute([]u8)string("{\n  // old\n  \"port\": 8080,\n  \"hosts\": [\"a\"]\n}\n")
		// Insert `"tls": true,\n  ` at byte 4 (start of `// old`) while replacing `[2, 11)` with `"  // new\n"`.
		flat := [3]edit.Splice{
			{lo = 4, hi = 4, text = transmute([]u8)string("\"tls\": true,\n  "), seq = 0},
			{lo = 2, hi = 11, text = transmute([]u8)string("  // new\n"), seq = 1, flags = {.Full_Rewalk}},
			{lo = 21, hi = 25, text = transmute([]u8)string("9090"), seq = 2, flags = {.Subtree_Only}},
		}
		out, recs, rew, err := edit.apply_splices(src, flat[:], alloc)
		testing.expect_value(t, err, nil)
		defer delete(out, alloc)
		defer delete(recs, alloc)
		defer delete(rew, alloc)
		testing.expect_value(t, string(out), "{\n  \"tls\": true,\n  // new\n  \"port\": 9090,\n  \"hosts\": [\"a\"]\n}\n")

		// Same comment edit inside a reordered move block starting at byte 4.
		moves := [5]edit.Move{
			{lo = 4, hi = 26},
			{text = transmute([]u8)string("\n  "), written = true},
			{text = transmute([]u8)string("\"tls\": true,"), written = true},
			{text = transmute([]u8)string("\n  "), written = true},
			{lo = 29, hi = 44},
		}
		moved := [3]edit.Splice{
			{lo = 4, hi = 44, seq = 0, moves = moves[:]},
			{lo = 2, hi = 11, text = transmute([]u8)string("  // new\n"), seq = 1, flags = {.Full_Rewalk}},
			{lo = 21, hi = 25, text = transmute([]u8)string("9090"), seq = 2, flags = {.Subtree_Only}},
		}
		mout, mrecs, mrew, merr := edit.apply_splices(src, moved[:], alloc)
		testing.expect_value(t, merr, nil)
		defer delete(mout, alloc)
		defer delete(mrecs, alloc)
		defer delete(mrew, alloc)
		testing.expect_value(t, string(mout), "{\n  // new\n  \"port\": 9090,\n  \"tls\": true,\n  \"hosts\": [\"a\"]\n}\n")
	}

	// 2. Pure-deletion `.Full_Rewalk` splices (single and multi-line) shift across matching
	//    indentation boundaries to clear sibling insertions and move boundaries; mismatched
	//    following bytes still refuse.
	{
		src := transmute([]u8)string("{\n  // c1\n  // c2\n  \"port\": 8080\n}\n")
		dels := [3]edit.Splice{
			{lo = 2, hi = 10, seq = 0, flags = {.Full_Rewalk}},
			{lo = 10, hi = 18, seq = 1, flags = {.Full_Rewalk}},
			{lo = 4, hi = 4, text = transmute([]u8)string("\"tls\": true,\n  "), seq = 2},
		}
		out, recs, rew, err := edit.apply_splices(src, dels[:], alloc)
		testing.expect_value(t, err, nil)
		defer delete(out, alloc)
		defer delete(recs, alloc)
		defer delete(rew, alloc)
		testing.expect_value(t, string(out), "{\n  \"tls\": true,\n  \"port\": 8080\n}\n")

		// Mismatched indent on next line (`"port"` at col 0) must not shift and must refuse.
		bad_src := transmute([]u8)string("{\n  // c1\n\"port\": 8080\n}\n")
		bad := [2]edit.Splice{
			{lo = 2, hi = 10, seq = 0, flags = {.Full_Rewalk}},
			{lo = 4, hi = 4, text = transmute([]u8)string("\"tls\": true,\n  "), seq = 1},
		}
		_, _, _, berr := edit.apply_splices(bad_src, bad[:], alloc)
		ref, is_ref := berr.(edit.Refusal)
		testing.expect(t, is_ref && ref.kind == .Layout_Reflow_Needed)
	}

	// 3. `run_text_commit` hides `preserved = true` `.Comment`/`.Comment_Inline` overrides on live
	//    base nodes during emission while restoring them on the overlay afterward, and keeps explicit
	//    (non-preserved) comment overrides visible.
	{
		src := transmute([]u8)string("//foo\n{\"port\":8080,\"name\":\"x\"}")
		doc, derr := mj_build(src, alloc)
		testing.expect_value(t, derr, nil)
		defer tape.destroy_document(&doc)

		// Attach a base `.Comment` fact on `port` (node 2) and `name` (node 4).
		port_n, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "port")
		name_n, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "name")
		base_facts := make([]tape.Fact, 2, alloc)
		base_facts[0] = {node = port_n, lo = 0, n = 5, kind = .Comment, spelling = tape.fact_spelling(2, 0)}
		base_facts[1] = {node = name_n, lo = 0, n = 0, kind = .Comment}
		delete(doc.facts, alloc)
		doc.facts = base_facts
		doc.present += {.Comment}

		ov: edit.Overlay
		testing.expect_value(t, edit.init(&ov, &doc, alloc), nil)
		defer edit.destroy(&ov)
		rh, _ := edit.ensure_root(&ov)

		ph, perr := edit.resolve_path(&ov, rh, {tape.Name("port")})
		testing.expect_value(t, perr, nil)
		testing.expect_value(t, edit.set(&ov, ph, edit.val_int(9090)), nil)
		testing.expect_value(t, edit.copy_doc_facts(&ov, ph, &doc, port_n, preserved = true), nil)

		nh, nerr := edit.resolve_path(&ov, rh, {tape.Name("name")})
		testing.expect_value(t, nerr, nil)
		testing.expect_value(t, edit.set(&ov, nh, edit.val_string("y")), nil)
		testing.expect_value(t, edit.copy_doc_facts(&ov, nh, &doc, name_n, preserved = true), nil)
		explicit_lines := [1]string{"explicit"}
		testing.expect_value(t, edit.set_fact(&ov, nh, .Comment, explicit_lines[:]), nil)

		Check_State :: struct {
			ph, nh:      edit.Handle,
			port_facts:  int,
			name_facts:  int,
		}
		st := Check_State{ph = ph, nh = nh, port_facts = -1, name_facts = -1}
		tc := edit.Text_Composer{
			req_root = .End,
			struct_emit = proc(user: rawptr, o: ^edit.Overlay, d: ^tape.Document, eol: string, splices: ^[dynamic]edit.Splice, dropped: ^tape.Facts, scratch: runtime.Allocator) -> edit.Error {
				_ = d; _ = eol; _ = splices; _ = dropped; _ = scratch
				cs := (^Check_State)(user)
				if pn, ok := edit.get_node(o, cs.ph); ok { cs.port_facts = len(pn.facts) }
				if nn, ok := edit.get_node(o, cs.nh); ok { cs.name_facts = len(nn.facts) }
				return nil
			},
			user = &st,
		}
		res, cerr := edit.run_text_commit(&ov, &tc, {}, alloc)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		// Preserved comment on `port` was hidden; explicit override on `name` remained visible.
		testing.expect_value(t, st.port_facts, 0)
		testing.expect_value(t, st.name_facts, 1)
		// After commit returns, the preserved unpadded comment on `port` is restored cleanly.
		pn_after, ok_after := edit.get_node(&ov, ph)
		testing.expect(t, ok_after && len(pn_after.facts) == 1 && pn_after.facts[0].preserved && !pn_after.facts[0].padded && pn_after.facts[0].values[0] == "foo")
		// Non-preserved copy also leaves unpadded comment `padded == false`.
		testing.expect_value(t, edit.copy_doc_facts(&ov, ph, &doc, port_n, skip_existing = false, preserved = false), nil)
		pn_np, ok_np := edit.get_node(&ov, ph)
		testing.expect(t, ok_np && len(pn_np.facts) == 1 && !pn_np.facts[0].preserved && !pn_np.facts[0].padded && pn_np.facts[0].values[0] == "foo")
	}
}
