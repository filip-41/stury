package write_test

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import testkit "stury:testkit/util"

// ---------------------------------------------------------------------------
// `Sequence` tests
// ---------------------------------------------------------------------------

@(test)
sequence_valid_malformed_spill_and_range :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Unframed empty vs single root vs second root refusal.
	s: write.Sequence
	write.sequence_start(&s, false, 0, context.allocator)
	defer write.sequence_drop(&s)
	testing.expect(t, !write.sequence_done(&s))

	// Out-of-range `Token_Kind` refuses cleanly without mutating `s`.
	_, err := write.sequence_take(&s, write.Token_Kind(99))
	testing.expect_value(t, err, write.Error(write.Refused{0, .Malformed}))
	testing.expect_value(t, s.taken, 0)

	// Malformed `.Close` and `.Key` at depth 0.
	_, err = write.sequence_take(&s, .Close)
	testing.expect_value(t, err, write.Error(write.Refused{0, .Malformed}))
	_, err = write.sequence_take(&s, .Key)
	testing.expect_value(t, err, write.Error(write.Refused{0, .Malformed}))

	// Valid object: {"k": [true, false, null], "e": {}}.
	p: write.Place
	p, err = write.sequence_take(&s, .Object)
	testing.expect(t, err == nil && p.depth == 0)
	// Value without `.Key` in object -> `.Malformed`.
	_, err = write.sequence_take(&s, .Null)
	testing.expect_value(t, err, write.Error(write.Refused{1, .Malformed}))

	p, err = write.sequence_take(&s, .Key)
	testing.expect(t, err == nil && p.object && p.first && p.depth == 1)
	// Second `.Key` or `.Close` while waiting for value -> `.Malformed`.
	_, err = write.sequence_take(&s, .Key)
	testing.expect_value(t, err, write.Error(write.Refused{2, .Malformed}))
	_, err = write.sequence_take(&s, .Close)
	testing.expect_value(t, err, write.Error(write.Refused{2, .Malformed}))

	p, err = write.sequence_take(&s, .Array)
	testing.expect(t, err == nil && p.object && p.value && p.depth == 1)
	// `.Key` inside array -> `.Malformed`.
	_, err = write.sequence_take(&s, .Key)
	testing.expect_value(t, err, write.Error(write.Refused{3, .Malformed}))

	p, err = write.sequence_take(&s, .True)
	testing.expect(t, err == nil && !p.object && p.first && p.depth == 2)
	p, err = write.sequence_take(&s, .False)
	testing.expect(t, err == nil && !p.first && p.depth == 2)
	p, err = write.sequence_take(&s, .Null)
	testing.expect(t, err == nil && !p.first)
	p, err = write.sequence_take(&s, .Close)
	testing.expect(t, err == nil && !p.object && !p.empty && p.depth == 1)

	p, err = write.sequence_take(&s, .Key)
	testing.expect(t, err == nil && p.object && !p.first)
	p, err = write.sequence_take(&s, .Object)
	testing.expect(t, err == nil && p.value)
	p, err = write.sequence_take(&s, .Close)
	testing.expect(t, err == nil && p.object && p.empty && p.depth == 1)

	p, err = write.sequence_take(&s, .Close)
	testing.expect(t, err == nil && p.object && !p.empty && p.depth == 0)
	testing.expect(t, write.sequence_done(&s))

	// Second root in unframed sequence is refused.
	_, err = write.sequence_take(&s, .Number)
	testing.expect_value(t, err, write.Error(write.Refused{tape.Node_Index(s.taken), .Malformed}))

	// 2. Framed sequence allows 0 or multiple roots, and spills past inline 64 levels.
	sf: write.Sequence
	write.sequence_start(&sf, true, 128, context.allocator)
	defer write.sequence_drop(&sf)
	testing.expect(t, write.sequence_done(&sf))
	for depth in 0 ..< 72 {
		_, err = write.sequence_take(&sf, .Array)
		testing.expectf(t, err == nil, "open depth %d failed: %v", depth, err)
	}
	testing.expect(t, sf.held > 64)
	testing.expect(t, !write.sequence_done(&sf))
	for depth := 71; depth >= 0; depth -= 1 {
		p, err = write.sequence_take(&sf, .Close)
		testing.expect(t, err == nil && p.depth == depth && p.empty == (depth == 71))
	}
	testing.expect(t, write.sequence_done(&sf))
	// Second root succeeds in framed mode.
	_, err = write.sequence_take(&sf, .String)
	testing.expect_value(t, err, nil)

	// 3. `max_depth` limit and OOM on stack growth past 64 leave sequence intact.
	sm: write.Sequence
	write.sequence_start(&sm, false, 3, context.allocator)
	defer write.sequence_drop(&sm)
	for _ in 0 ..< 3 {
		_, err = write.sequence_take(&sm, .Array)
		testing.expect_value(t, err, nil)
	}
	_, err = write.sequence_take(&sm, .Array)
	testing.expect_value(t, err, write.Error(write.Refused{3, .Malformed}))
	testing.expect_value(t, sm.depth, 3)

	soom: write.Sequence
	write.sequence_start(&soom, false, 128, mem.nil_allocator())
	defer write.sequence_drop(&soom)
	for _ in 0 ..< 64 {
		_, err = write.sequence_take(&soom, .Array)
		testing.expect_value(t, err, nil)
	}
	_, err = write.sequence_take(&soom, .Array)
	testing.expect_value(t, err, write.Error(runtime.Allocator_Error.Out_Of_Memory))
	testing.expect_value(t, soom.depth, 64)
}

// ---------------------------------------------------------------------------
// `Token_Tape` & `Tape_Writer` tests
// ---------------------------------------------------------------------------

@(test)
token_tape_inline_spill_utf8_reset_and_oom :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Zero allocator refused at `token_tape_start`; `mem.nil_allocator()` refused on framed start or first unframed take.
	tt_zero: write.Token_Tape
	testing.expect_value(t, write.token_tape_start(&tt_zero, false, 0, runtime.Allocator{}), runtime.Allocator_Error.Out_Of_Memory)
	testing.expect_value(t, write.token_tape_start(&tt_zero, true, 0, mem.nil_allocator()), runtime.Allocator_Error.Out_Of_Memory)
	testing.expect_value(t, write.token_tape_start(&tt_zero, false, 0, mem.nil_allocator()), nil)
	testing.expect_value(t, write.token_tape_take(&tt_zero, .Null, ""), write.Error(runtime.Allocator_Error.Out_Of_Memory))
	write.token_tape_drop(&tt_zero)

	// Empty string on a fresh `Token_Tape` (where `t.texts` is unallocated) must not call memcpy(NULL, src, 0).
	tt_empty: write.Token_Tape
	testing.expect_value(t, write.token_tape_start(&tt_empty, false, 0, context.allocator), nil)
	testing.expect_value(t, write.token_tape_take(&tt_empty, .String, ""), nil)
	write.token_tape_drop(&tt_empty)

	// 1. Inline `[16]` and spill `>16` open containers + ASCII vs UTF-8 validation + number spelling.
	tt: write.Token_Tape
	testing.expect_value(t, write.token_tape_start(&tt, false, 0, context.allocator), nil)
	defer write.token_tape_drop(&tt)

	// Nest 22 arrays (>16 inline open containers).
	for _ in 0 ..< 22 {
		testing.expect_value(t, write.token_tape_take(&tt, .Array, ""), nil)
	}
	testing.expect(t, tt.open_held > 16)

	// Open an object inside the deepest array to test ASCII vs non-ASCII UTF-8 strings across 16/8/1 boundaries.
	testing.expect_value(t, write.token_tape_take(&tt, .Object, ""), nil)
	testing.expect_value(t, write.token_tape_take(&tt, .Key, "ascii_key_long_1234567890"), nil)
	testing.expect_value(t, write.token_tape_take(&tt, .String, "pure_ascii"), nil)
	// Non-ASCII valid UTF-8 at offset 0, offset 10 (>8), offset 18 (>16).
	testing.expect_value(t, write.token_tape_take(&tt, .Key, "é_offset0"), nil)
	testing.expect_value(t, write.token_tape_take(&tt, .String, "0123456789é"), nil)
	testing.expect_value(t, write.token_tape_take(&tt, .Key, "0123456789abcdef_日本語"), nil)
	testing.expect_value(t, write.token_tape_take(&tt, .Number, "-123.45e+6"), nil)

	// Invalid UTF-8 & invalid numbers refused cleanly without corrupting tape state.
	b_utf8_1 := [?]u8{0x80}
	b_utf8_10 := [?]u8{'a', 'b', 'c', 'd', 'e', 'f', 'g', 'h', 'i', 0xFF}
	b_utf8_18 := [?]u8{'0', '1', '2', '3', '4', '5', '6', '7', '8', '9', 'a', 'b', 'c', 'd', 'e', 'f', 'g', 0xC3}
	bad_utf8_1 := string(b_utf8_1[:])
	bad_utf8_10 := string(b_utf8_10[:])
	bad_utf8_18 := string(b_utf8_18[:])
	for bad in ([]string{bad_utf8_1, bad_utf8_10, bad_utf8_18}) {
		taken_before := tt.seq.taken
		testing.expect_value(t, write.token_tape_take(&tt, .Key, bad), write.Error(write.Refused{tape.Node_Index(taken_before), .No_Spelling}))
		testing.expect_value(t, tt.seq.taken, taken_before)
	}
	testing.expect_value(t, write.token_tape_take(&tt, .Key, "num_check"), nil)
	for bad_num in ([]string{"", "01", "+1", ".5", "NaN"}) {
		taken_before := tt.seq.taken
		testing.expect_value(t, write.token_tape_take(&tt, .Number, bad_num), write.Error(write.Refused{tape.Node_Index(taken_before), .No_Spelling}))
		testing.expect_value(t, tt.seq.taken, taken_before)
	}
	testing.expect_value(t, write.token_tape_take(&tt, .Number, "42"), nil)

	// Close object and all 22 arrays.
	testing.expect_value(t, write.token_tape_take(&tt, .Close, ""), nil)
	for _ in 0 ..< 22 {
		testing.expect_value(t, write.token_tape_take(&tt, .Close, ""), nil)
	}
	testing.expect(t, write.token_tape_done(&tt))

	doc, derr := write.token_tape_document(&tt)
	testing.expect_value(t, derr, nil)
	// Verify `SPELLING_ASCII` on ASCII keys/strings and cleared on UTF-8 keys/strings.
	obj_idx := tape.Node_Index(22)
	testing.expect_value(t, doc.nodes[obj_idx].kind, tape.Kind.Object)
	testing.expect(t, doc.nodes[obj_idx + 1].spelling & tape.SPELLING_ASCII != 0)
	testing.expect(t, doc.nodes[obj_idx + 2].spelling & tape.SPELLING_ASCII != 0)
	testing.expect(t, doc.nodes[obj_idx + 3].spelling & tape.SPELLING_ASCII == 0)
	testing.expect(t, doc.nodes[obj_idx + 4].spelling & tape.SPELLING_ASCII == 0)
	testing.expect(t, doc.nodes[obj_idx + 5].spelling & tape.SPELLING_ASCII == 0)
	// Verify `tape.number_form` on `-123.45e+6`.
	nf, nf_ok := tape.number_form(&doc, obj_idx + 6)
	testing.expect(t, nf_ok && nf.int_digits == 3 && nf.frac_digits == 2 && nf.exponent)

	// 2. Framed `Token_Tape` with `token_tape_reset` + `counts` overflow (`>= MAX_CHILDREN`).
	ft: write.Token_Tape
	testing.expect_value(t, write.token_tape_start(&ft, true, 0, context.allocator), nil)
	defer write.token_tape_drop(&ft)
	testing.expect(t, write.token_tape_done(&ft))
	testing.expect_value(t, write.token_tape_take(&ft, .Number, "1"), nil)
	testing.expect_value(t, write.token_tape_take(&ft, .String, "two"), nil)
	fdoc1, ferr1 := write.token_tape_document(&ft)
	testing.expect_value(t, ferr1, nil)
	testing.expect_value(t, tape.child_count(&fdoc1, tape.ROOT, fdoc1.nodes[0]), 2)

	write.token_tape_reset(&ft)
	testing.expect(t, write.token_tape_done(&ft))
	testing.expect_value(t, ft.seq.taken, 0)
	// Push 8200 elements (> `tape.MAX_CHILDREN` = 8191) into root framed array to exercise `t.counts`.
	for _ in 0 ..< 8200 {
		testing.expect_value(t, write.token_tape_take(&ft, .Null, ""), nil)
	}
	fdoc2, ferr2 := write.token_tape_document(&ft)
	testing.expect_value(t, ferr2, nil)
	testing.expect_value(t, tape.child_count(&fdoc2, tape.ROOT, fdoc2.nodes[0]), 8200)

	// 3. OOM sweep on `Token_Tape` verifies transactional rollback & zero leaks.
	sweep := testkit.sweep_failures(proc(_: rawptr, a: runtime.Allocator) {
		lt: write.Token_Tape
		if write.token_tape_start(&lt, false, 0, a) != nil {
			return
		}
		defer write.token_tape_drop(&lt)
		for _ in 0 ..< 20 {
			if write.token_tape_take(&lt, .Array, "") != nil {
				return
			}
		}
		if write.token_tape_take(&lt, .String, "payload_1234567890") != nil {
			return
		}
		for _ in 0 ..< 20 {
			if write.token_tape_take(&lt, .Close, "") != nil {
				return
			}
		}
		_, _ = write.token_tape_document(&lt)
	}, nil)
	testing.expect(t, sweep.refused >= 2)
	testing.expect_value(t, sweep.bad, 0)
}

@(test)
tape_writer_buffer_sink_and_errors :: proc(t: ^testing.T) {
	testkit.deadline(t)

	echo_write :: proc(out: ^write.Out, doc: ^tape.Document, spec: u8, opts: write.Options, a: runtime.Allocator) -> (tape.Facts, write.Error) {
		_, _, _ = spec, opts, a
		write.put(out, doc.src)
		return {}, nil
	}

	// Non-root `opts.node` returns `Bad_Option{"node"}`.
	tw: write.Tape_Writer
	testing.expect_value(t, write.tape_writer_start(&tw, 0, {node = 1}, {}, context.allocator, echo_write), write.Error(tape.Bad_Option{"node"}))

	// Incomplete sequence at `tape_writer_end` returns `.Malformed` and frees cleanly.
	testing.expect_value(t, write.tape_writer_start(&tw, 0, {}, {}, context.allocator, echo_write), nil)
	testing.expect_value(t, write.token_tape_take(&tw.tokens, .Object, ""), nil)
	_, err := write.tape_writer_end(&tw)
	testing.expect_value(t, err, write.Error(write.Refused{1, .Malformed}))

	// `tape_writer_drop` frees cleanly without running `write_out`.
	testing.expect_value(t, write.tape_writer_start(&tw, 0, {}, {}, context.allocator, echo_write), nil)
	testing.expect_value(t, write.token_tape_take(&tw.tokens, .String, "dropped"), nil)
	write.tape_writer_drop(&tw)

	// Buffer mode success.
	testing.expect_value(t, write.tape_writer_start(&tw, 0, {}, {}, context.allocator, echo_write), nil)
	testing.expect_value(t, write.token_tape_take(&tw.tokens, .Object, ""), nil)
	testing.expect_value(t, write.token_tape_take(&tw.tokens, .Key, "hi"), nil)
	testing.expect_value(t, write.token_tape_take(&tw.tokens, .String, "there"), nil)
	testing.expect_value(t, write.token_tape_take(&tw.tokens, .Close, ""), nil)
	res, rerr := write.tape_writer_end(&tw)
	testing.expect_value(t, rerr, nil)
	defer delete(res)
	testing.expect_value(t, string(res), "hithere")

	// Sink mode success.
	sink: Buf_Sink
	buf_sink_init(&sink)
	defer buf_sink_destroy(&sink)
	testing.expect_value(t, write.tape_writer_start(&tw, 0, {}, buf_sink_writer(&sink), context.allocator, echo_write), nil)
	testing.expect_value(t, write.token_tape_take(&tw.tokens, .String, "streamed"), nil)
	sres, serr := write.tape_writer_end(&tw)
	testing.expect_value(t, serr, nil)
	testing.expect(t, sres == nil)
	testing.expect_value(t, string(sink.data[:]), "streamed")
}

// ---------------------------------------------------------------------------
// `tokens_of` tests
// ---------------------------------------------------------------------------

@(test)
tokens_of_objects_arrays_tabular_and_tags :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Log_Writer :: struct {
		events: [dynamic]string,
		stop_at: int,
	}
	on_tok :: proc(lw: ^Log_Writer, kind: write.Token_Kind, text: string) -> write.Error {
		if lw.stop_at > 0 && len(lw.events) >= lw.stop_at {
			return write.Refused{0, .No_Spelling}
		}
		append(&lw.events, fmt.aprintf("%v:%s", kind, text))
		return nil
	}
	clear_log :: proc(lw: ^Log_Writer) {
		for s in lw.events {
			delete(s)
		}
		clear(&lw.events)
	}

	lw: Log_Writer
	defer {
		clear_log(&lw)
		delete(lw.events)
	}

	// 1. Objects, arrays, and all scalar kinds (including bytes -> base64).
	b: Doc_Builder
	db_init(&b, &MOCK_TEXT_FMT)
	b.flags += {.Dates}
	defer db_destroy(&b)
	root := db_open(&b, .Object)
	db_scalar(&b, .String, "arr", .Key)
	arr := db_open(&b, .Array)
	n_null := db_scalar(&b, .Null, "null")
	n_true := db_scalar(&b, .True, "true")
	n_false := db_scalar(&b, .False, "false")
	n_num := db_scalar(&b, .Number, "42")
	n_dt := db_scalar(&b, .String, "2026-11-29", .Value, SPELLING_DATETIME)
	n_bytes := db_bytes(&b, transmute([]u8)string("hi"))
	db_close(&b, arr, 6)
	db_close(&b, root, 1)
	_ = n_null
	_ = n_true
	_ = n_false
	_ = n_num
	_ = n_dt
	_ = n_bytes
	doc := db_doc(&b)

	testing.expect_value(t, write.tokens_of(&doc, tape.ROOT, &lw, on_tok, context.allocator), nil)
	want1 := [?]string{
		"Object:", "Key:arr", "Array:",
		"Null:", "True:", "False:",
		"Number:42",
		"String:2026-11-29",
		"String:aGk=",
		"Close:", "Close:",
	}
	testing.expect_value(t, len(lw.events), len(want1))
	for w_ev, i in want1 {
		testing.expect_value(t, lw.events[i], w_ev)
	}

	// Callback error stops `tokens_of` immediately.
	clear_log(&lw)
	lw.stop_at = 3
	testing.expect_value(t, write.tokens_of(&doc, tape.ROOT, &lw, on_tok, context.allocator), write.Error(write.Refused{0, .No_Spelling}))
	testing.expect_value(t, len(lw.events), 3)
	lw.stop_at = 0

	// 2. Tabular document (`TABLES == true` path).
	tb: Doc_Builder
	db_init(&tb)
	defer db_destroy(&tb)
	db_build_table(&tb, {"name", "age"}, {{"ann", "30"}, {"bob", "40"}})
	tdoc := db_doc(&tb)

	clear_log(&lw)
	testing.expect_value(t, write.tokens_of(&tdoc, tape.ROOT, &lw, on_tok, context.allocator), nil)
	want_tab := [?]string{
		"Array:",
		"Object:", "Key:name", "String:ann", "Key:age", "String:30", "Close:",
		"Object:", "Key:name", "String:bob", "Key:age", "String:40", "Close:",
		"Close:",
	}
	testing.expect_value(t, len(lw.events), len(want_tab))
	for w_ev, i in want_tab {
		testing.expect_value(t, lw.events[i], w_ev)
	}
}

// ---------------------------------------------------------------------------
// `Tree` tests
// ---------------------------------------------------------------------------

@(test)
tree_frames_spill_parent_open_count_and_is_last :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Deeply nested arrays (70 levels > `FRAME_ROOM` = 64) tested with BOTH caller `Tree_Frames` and `nil` frames fallback.
	b: Doc_Builder
	db_init(&b)
	defer db_destroy(&b)
	DEPTH :: 70
	opens: [DEPTH]tape.Node_Index
	for i in 0 ..< DEPTH {
		opens[i] = db_open(&b, .Array)
	}
	leaf := db_scalar(&b, .Number, "7")
	for i := DEPTH - 1; i >= 0; i -= 1 {
		db_close(&b, opens[i], 1)
	}
	doc := db_doc(&b)

	for use_caller_frames in ([]bool{true, false}) {
		w: write.Tree
		frames: write.Tree_Frames
		fslice := frames[:] if use_caller_frames else nil
		testing.expect_value(t, write.tree_start(&w, &doc, {}, {}, context.allocator, fslice), nil)
		defer write.tree_end(&w)

		testing.expect_value(t, write.tree_parent(&w), tape.ROOT)
		seen_opens, seen_closes, seen_scalars := 0, 0, 0
		for {
			s := write.tree_next(&w, false, false)
			if s.kind == .Done {
				break
			}
			#partial switch s.kind {
			case .Open:
				seen_opens += 1
				testing.expect_value(t, write.tree_parent(&w), s.node)
				testing.expect_value(t, write.tree_open_count(&w, s.node, doc.nodes[s.node]), 1)
				testing.expect_value(t, write.tree_is_last(&w, s), s.depth >= 1)
			case .Scalar:
				seen_scalars += 1
				testing.expect_value(t, s.node, leaf)
				testing.expect_value(t, write.tree_parent(&w), opens[DEPTH - 1])
				testing.expect(t, write.tree_is_last(&w, s))
			case .Close:
				seen_closes += 1
				testing.expect(t, !write.tree_is_last(&w, s))
			}
		}
		testing.expect_value(t, w.err, nil)
		testing.expect_value(t, seen_opens, DEPTH)
		testing.expect_value(t, seen_scalars, 1)
		testing.expect_value(t, seen_closes, DEPTH)
		testing.expect(t, w.held > len(frames))
	}

	// 2. `tree_is_last` on multi-child unsorted & sorted objects and arrays, and top-level scalar (always false).
	b2: Doc_Builder
	db_init(&b2)
	defer db_destroy(&b2)
	o := db_open(&b2, .Object)
	db_scalar(&b2, .String, "b", .Key)
	db_scalar(&b2, .Number, "1")
	db_scalar(&b2, .String, "a", .Key)
	sub := db_open(&b2, .Array)
	db_scalar(&b2, .Number, "10")
	db_scalar(&b2, .Number, "20")
	db_close(&b2, sub, 2)
	db_close(&b2, o, 2)
	doc2 := db_doc(&b2)

	for sorted in ([]bool{false, true}) {
		w: write.Tree
		frames: write.Tree_Frames
		testing.expect_value(t, write.tree_start(&w, &doc2, {sort_keys = sorted}, {}, context.allocator, frames[:]), nil)
		defer write.tree_end(&w)

		s0 := write.tree_next(&w, false, false) // Open root object
		testing.expect(t, s0.kind == .Open && !write.tree_is_last(&w, s0))
		testing.expect_value(t, write.tree_open_count(&w, s0.node, doc2.nodes[s0.node]), 2)

		if !sorted {
			// First child: "b": 1 (not last), second child: "a": [10, 20] (last).
			s1 := write.tree_next(&w, false, false)
			testing.expect(t, s1.kind == .Scalar && !write.tree_is_last(&w, s1))
			s2 := write.tree_next(&w, false, false)
			testing.expect(t, s2.kind == .Open && write.tree_is_last(&w, s2))
			s3 := write.tree_next(&w, false, false)
			testing.expect(t, s3.kind == .Scalar && !write.tree_is_last(&w, s3))
			s4 := write.tree_next(&w, false, false)
			testing.expect(t, s4.kind == .Scalar && write.tree_is_last(&w, s4))
		} else {
			// Sorted: first child "a": [10, 20] (not last), second child "b": 1 (last).
			s1 := write.tree_next(&w, false, false)
			testing.expect(t, s1.kind == .Open && !write.tree_is_last(&w, s1))
			s2 := write.tree_next(&w, false, false)
			testing.expect(t, s2.kind == .Scalar && !write.tree_is_last(&w, s2))
			s3 := write.tree_next(&w, false, false)
			testing.expect(t, s3.kind == .Scalar && write.tree_is_last(&w, s3))
			s4 := write.tree_next(&w, false, false) // Close array
			testing.expect_value(t, s4.kind, write.Step_Kind.Close)
			s5 := write.tree_next(&w, false, false) // Scalar "b": 1 (last)
			testing.expect(t, s5.kind == .Scalar && write.tree_is_last(&w, s5))
		}
	}

	// 3. `tree_open_count` and `tree_is_last` inside a tabular row (unique & duplicate headers).
	tb: Doc_Builder
	db_init(&tb)
	defer db_destroy(&tb)
	db_build_table(&tb, {"x", "y", "x"}, {{"1", "2", "3"}}, dups = .Last, unique_keys = false)
	tdoc := db_doc(&tb)

	tw: write.Tree
	tframes: write.Tree_Frames
	testing.expect_value(t, write.tree_start(&tw, &tdoc, {}, {}, context.allocator, tframes[:]), nil)
	defer write.tree_end(&tw)
	testing.expect(t, write.tree_tables(&tw))

	sr := write.tree_next(&tw, false, true) // Open root array
	testing.expect(t, sr.kind == .Open)
	srow := write.tree_next(&tw, false, true) // Open row object
	testing.expect(t, srow.kind == .Open)
	// Row has 3 cells, header has dup "x" under `.Last`, so `tree_open_count` yields 2 kept cells.
	testing.expect_value(t, write.tree_open_count(&tw, srow.node, tdoc.nodes[srow.node]), 2)
	sc := write.tree_next(&tw, false, true) // First cell inside streaming row -> `tree_is_last` is always false
	testing.expect(t, sc.kind == .Scalar && sc.cell && !write.tree_is_last(&tw, sc))
}

@(private = "file")
collect_tree_scalars :: proc(t: ^testing.T, doc: ^tape.Document, opts: write.Options, length_first := false, no_dups := false, want_keys := false, loc := #caller_location) -> [dynamic]string {
	w: write.Tree
	frames: write.Tree_Frames
	testing.expect_value(t, write.tree_start(&w, doc, opts, {}, context.allocator, frames[:]), nil, loc = loc)
	w.length_first, w.no_dups = length_first, no_dups
	defer write.tree_end(&w)
	got := make([dynamic]string)
	for {
		s := write.tree_next(&w, false, false)
		if s.kind == .Done {
			break
		}
		if s.kind == .Scalar {
			v, ok := write.text_of(&w, s.key if want_keys else s.node)
			testing.expect(t, ok, loc = loc)
			append(&got, v)
		}
	}
	testing.expect_value(t, w.err, nil, loc = loc)
	return got
}

// Names that share their first eight bytes, differ only by a trailing zero byte, repeat, or are shorter than eight bytes
// sort bytewise with equal names in document order, in the insertion sort and past it.
@(test)
tree_sorts_names_by_prefix_then_whole_name :: proc(t: ^testing.T) {
	testkit.deadline(t)
	names := [?]string{"abcdefgh2", "abcdefgh", "a", "abcdefgh1", "ab", "abc\x00", "abc", "abcdefgh"}
	want := [?]string{"2", "4", "6", "5", "1", "7", "3", "0"}
	for members in ([?]int{len(names), 300}) {
		b: Doc_Builder
		db_init(&b)
		defer db_destroy(&b)
		root := db_open(&b, .Object)
		for i in 0 ..< members {
			// Past `names` the keys sort after every one of them.
			key := names[i] if i < len(names) else fmt.tprintf("z%03d", i)
			db_scalar(&b, .String, key, .Key)
			db_scalar(&b, .Number, fmt.tprintf("%d", i))
		}
		db_close(&b, root, members)
		doc := db_doc(&b)

		got := collect_tree_scalars(t, &doc, {sort_keys = true})
		defer delete(got)
		testing.expect_value(t, len(got), members)
		for wv, i in want {
			testing.expect_value(t, got[i], wv)
		}
	}
}

@(test)
tree_sort_members_tail_scratch_pin_and_modes :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Pin `in_scratch` UAF/overwrite fix using synthetic tail-sliced scratch decode (`MOCK_TAIL_FMT`)!
	// Keys decode by reversing into the TAIL of `w.scratch` and poisoning bytes before it with `'!'`.
	// One key is >300 bytes so `scratch_grow` reallocates and frees the old `w.scratch` mid-`sort_members`.
	b: Doc_Builder
	db_init(&b, &MOCK_TAIL_FMT)
	defer db_destroy(&b)
	root := db_open(&b, .Object)

	// Raw strings whose reversals sort as: "aaa" < "bbb" < "ccc..." (300 chars) < "mmm" < "zzz".
	long_raw_bytes := make([]u8, 300)
	defer delete(long_raw_bytes)
	for i in 0 ..< len(long_raw_bytes) {
		long_raw_bytes[i] = 'c'
	}
	long_raw := string(long_raw_bytes)

	raw_keys := [?]string{"zzz", "mmm", long_raw, "aaa", "bbb"}
	vals := [?]string{"5", "4", "3", "1", "2"}
	for rk, i in raw_keys {
		db_scalar(&b, .String, rk, .Key, tape.SPELLING_DECODE)
		db_scalar(&b, .Number, vals[i])
	}
	db_close(&b, root, len(raw_keys))
	doc := db_doc(&b)

	got_vals := collect_tree_scalars(t, &doc, {sort_keys = true})
	defer delete(got_vals)
	want_vals := [?]string{"1", "2", "3", "4", "5"}
	testing.expect_value(t, len(got_vals), len(want_vals))
	for wv, i in want_vals {
		testing.expect_value(t, got_vals[i], wv)
	}

	// 2. `length_first` (CBOR canonical ordering) and `no_dups` refusal + >64 members heap spill + container keys.
	b2: Doc_Builder
	db_init(&b2)
	defer db_destroy(&b2)
	o2 := db_open(&b2, .Object)
	// Add 70 members (> 64 inline `Sort_Entry` stack buffer) with varying lengths.
	for i := 69; i >= 0; i -= 1 {
		kbuf, vbuf: [16]u8
		db_scalar(&b2, .String, fmt.bprintf(kbuf[:], "k%d", i), .Key)
		db_scalar(&b2, .Number, fmt.bprintf(vbuf[:], "%d", i))
	}
	db_close(&b2, o2, 70)
	doc2 := db_doc(&b2)

	got_keys := collect_tree_scalars(t, &doc2, {sort_keys = true}, length_first = true, no_dups = true, want_keys = true)
	defer delete(got_keys)
	testing.expect_value(t, len(got_keys), 70)
	for i in 1 ..< len(got_keys) {
		prev_k, k := got_keys[i - 1], got_keys[i]
		testing.expect(t, len(prev_k) < len(k) || (len(prev_k) == len(k) && prev_k < k))
	}

	// `no_dups` refuses repeated scalar keys while safely skipping container keys.
	b3: Doc_Builder
	db_init(&b3)
	defer db_destroy(&b3)
	o3 := db_open(&b3, .Object)
	ck := db_open(&b3, .Array, .Key)
	db_scalar(&b3, .Number, "1")
	db_close(&b3, ck, 1)
	db_scalar(&b3, .String, "cval")
	db_scalar(&b3, .String, "dup", .Key)
	db_scalar(&b3, .Number, "1")
	kdup := db_scalar(&b3, .String, "dup", .Key)
	db_scalar(&b3, .Number, "2")
	db_close(&b3, o3, 3)
	doc3 := db_doc(&b3)

	w3: write.Tree
	frames3: write.Tree_Frames
	testing.expect_value(t, write.tree_start(&w3, &doc3, {sort_keys = true}, {}, context.allocator, frames3[:]), nil)
	w3.no_dups = true
	defer write.tree_end(&w3)
	s3 := write.tree_next(&w3, false, false)
	testing.expect_value(t, s3.kind, write.Step_Kind.Done)
	testing.expect_value(t, w3.err, write.Error(write.Refused{kdup, .No_Spelling}))
}

@(test)
tree_holds_text_and_check_root_cut_ordering :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `holds_text` on regular objects (`markup = false` plain & decoded, `markup = true`), container-key objects, and OOM.
	b: Doc_Builder
	db_init(&b)
	defer db_destroy(&b)
	root := db_open(&b, .Array)

	// Obj 0: plain `#text` after a container key `[1]` (verifies `node_after` skips container key + value).
	o0 := db_open(&b, .Object)
	ck := db_open(&b, .Array, .Key)
	db_scalar(&b, .Number, "1")
	db_close(&b, ck, 1)
	db_scalar(&b, .String, "v0")
	db_scalar(&b, .String, "#text", .Key)
	db_scalar(&b, .String, "hello")
	db_close(&b, o0, 2)

	// Obj 1: decoded `#text` via mock escape `~#text`.
	o1 := db_open(&b, .Object)
	db_scalar(&b, .String, "~#text", .Key, tape.SPELLING_DECODE)
	db_scalar(&b, .String, "hello")
	db_close(&b, o1, 1)

	// Obj 2: markup synthetic `SPELLING_TEXT_KEY`.
	o2 := db_open(&b, .Object)
	db_scalar(&b, .String, "", .Key, tape.SPELLING_DECODE | tape.SPELLING_TEXT_KEY)
	db_scalar(&b, .String, "hello")
	db_close(&b, o2, 1)

	// Obj 3: no `#text`.
	o3 := db_open(&b, .Object)
	db_scalar(&b, .String, "other", .Key)
	db_scalar(&b, .String, "v")
	db_close(&b, o3, 1)

	db_close(&b, root, 4)
	doc := db_doc(&b)

	w: write.Tree
	testing.expect_value(t, write.tree_start(&w, &doc, {}, {}, context.allocator), nil)
	defer write.tree_end(&w)
	testing.expect(t, write.holds_text(&w, o0, false))
	testing.expect(t, !write.holds_text(&w, o0, true))
	testing.expect(t, write.holds_text(&w, o1, false))
	testing.expect(t, write.holds_text(&w, o2, true))
	testing.expect(t, !write.holds_text(&w, o3, false))
	testing.expect(t, !write.holds_text(&w, o3, true))

	// OOM while decoding key in `holds_text` sets `w.err` and returns false.
	w_oom: write.Tree
	testing.expect_value(t, write.tree_start(&w_oom, &doc, {}, {}, mem.nil_allocator()), nil)
	defer write.tree_end(&w_oom)
	testing.expect(t, !write.holds_text(&w_oom, o1, false))
	testing.expect_value(t, w_oom.err, write.Error(runtime.Allocator_Error.Out_Of_Memory))

	// 2. `holds_text` on tabular rows: `#text` within `cells` vs beyond ragged `cells`, and decoded `#text` header.
	tb: Doc_Builder
	db_init(&tb)
	defer db_destroy(&tb)
	db_build_table(&tb, {"id", "#text"}, {{"1", "body"}, {"2"}})
	tdoc := db_doc(&tb)
	tw: write.Tree
	testing.expect_value(t, write.tree_start(&tw, &tdoc, {}, {}, context.allocator), nil)
	defer write.tree_end(&tw)
	row0 := tape.Node_Index(1)
	row1 := tape.node_after(&tdoc, row0)
	testing.expect(t, write.holds_text(&tw, row0, false))
	testing.expect(t, !write.holds_text(&tw, row1, false)) // ragged row lacks 2nd cell

	// 3. `tree_check_root` `.Cut` ordering (exercised via `tree_start`).
	// Empty doc + `.Cut` at `ROOT` -> `Refused{ROOT, .Partial}` (NOT `Bad_Option`).
	empty_cut := tape.Document{flags = {.Cut}, format = &MOCK_TEXT_FMT}
	wc: write.Tree
	testing.expect_value(t, write.tree_start(&wc, &empty_cut, {node = tape.ROOT}, {}, context.allocator), write.Error(write.Refused{tape.ROOT, .Partial}))
	// Empty doc + `.Cut` at `node != ROOT` -> `Bad_Option{"node"}`.
	testing.expect_value(t, write.tree_start(&wc, &empty_cut, {node = 1}, {}, context.allocator), write.Error(tape.Bad_Option{"node"}))
	// Empty doc without `.Cut` -> `Bad_Option{"node"}`.
	empty_plain := tape.Document{format = &MOCK_TEXT_FMT}
	testing.expect_value(t, write.tree_start(&wc, &empty_plain, {node = tape.ROOT}, {}, context.allocator), write.Error(tape.Bad_Option{"node"}))

	// Non-empty doc with `.Cut`: container ending at root's end -> `.Partial`; earlier complete child -> succeeds; `.Key` or out-of-range -> `Bad_Option`.
	bc: Doc_Builder
	db_init(&bc)
	defer db_destroy(&bc)
	bc.flags = {.Cut}
	cr := db_open(&bc, .Array)
	c_early := db_open(&bc, .Object)
	ckey := db_scalar(&bc, .String, "k", .Key)
	cval := db_scalar(&bc, .Number, "1")
	db_close(&bc, c_early, 1)
	c_tail := db_open(&bc, .Array)
	db_scalar(&bc, .Number, "2")
	db_close(&bc, c_tail, 1)
	db_close(&bc, cr, 2)
	cdoc := db_doc(&bc)

	testing.expect_value(t, write.tree_start(&wc, &cdoc, {node = cr}, {}, context.allocator), write.Error(write.Refused{cr, .Partial}))
	testing.expect_value(t, write.tree_start(&wc, &cdoc, {node = c_tail}, {}, context.allocator), write.Error(write.Refused{c_tail, .Partial}))
	testing.expect_value(t, write.tree_start(&wc, &cdoc, {node = ckey}, {}, context.allocator), write.Error(tape.Bad_Option{"node"}))
	testing.expect_value(t, write.tree_start(&wc, &cdoc, {node = tape.Node_Index(len(cdoc.nodes))}, {}, context.allocator), write.Error(tape.Bad_Option{"node"}))
	// Earlier complete container & scalar succeed even on a `.Cut` document.
	testing.expect_value(t, write.tree_start(&wc, &cdoc, {node = c_early}, {}, context.allocator), nil)
	write.tree_end(&wc)
	testing.expect_value(t, write.tree_start(&wc, &cdoc, {node = cval}, {}, context.allocator), nil)
	write.tree_end(&wc)
}

@(test)
tree_facts_and_dropped_subtree :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Subtree walk drops only facts inside the subtree (both span facts and spelled dates), and drops key facts on `tree_end`.
	b: Doc_Builder
	db_init(&b, &MOCK_TEXT_FMT)
	b.flags += {.Dates}
	defer db_destroy(&b)
	root := db_open(&b, .Array)
	sub := db_open(&b, .Object)
	k1 := db_scalar(&b, .String, "a", .Key)
	v1 := db_scalar(&b, .String, "2026-11-29", .Value, SPELLING_DATETIME)
	db_close(&b, sub, 1)
	other := db_scalar(&b, .Number, "9")
	db_close(&b, root, 2)
	db_fact(&b, k1, .Comment, "# on key", tape.fact_spelling(1, 0))
	db_fact(&b, v1, .Comment_Inline, "# on val", tape.fact_spelling(1, 0))
	db_fact(&b, other, .Comment_Foot, "# outside subtree", tape.fact_spelling(1, 0))
	b.present += {.Tag} // the date `v1` spells
	doc := db_doc(&b)

	w: write.Tree
	frames: write.Tree_Frames
	// Target holds `.Comment` and `.Comment_Inline` (not `.Tag`, not `.Comment_Foot`).
	testing.expect_value(t, write.tree_start(&w, &doc, {node = sub}, {.Comment, .Comment_Inline}, context.allocator, frames[:]), nil)
	testing.expect(t, write.tree_facts(&w))
	val_facts := 0
	for {
		s := write.tree_next(&w, true, false)
		if s.kind == .Done {
			break
		}
		if s.node == v1 {
			val_facts = len(s.facts)
		}
	}
	dropped := write.tree_end(&w)
	testing.expect_value(t, val_facts, 1)
	// `.Tag` dropped as `v1` spells it, `.Comment` dropped as it sat on key `k1`, `.Comment_Foot` outside the subtree not dropped.
	testing.expect(t, .Tag in dropped)
	testing.expect(t, .Comment in dropped)
	testing.expect(t, .Comment_Foot not_in dropped)

	// Regression: under `sort_keys = true`, when the last-visited value node owns the last fact in `doc.facts`,
	// `w.fact == len(w.facts)` at `tree_end`, which previously skipped scanning `.Key` facts as dropped.
	sb: Doc_Builder
	db_init(&sb)
	defer db_destroy(&sb)
	sroot := db_open(&sb, .Object)
	ska := db_scalar(&sb, .String, "a", .Key)
	db_scalar(&sb, .Number, "1")
	db_scalar(&sb, .String, "b", .Key)
	svb := db_scalar(&sb, .Number, "2")
	db_close(&sb, sroot, 2)
	db_fact(&sb, ska, .Comment, "# key comment", tape.fact_spelling(1, 0))
	db_fact(&sb, svb, .Comment_Inline, "# last val comment", tape.fact_spelling(1, 0))
	sdoc := db_doc(&sb)
	sw: write.Tree
	testing.expect_value(t, write.tree_start(&sw, &sdoc, {sort_keys = true}, tape.COMMENTS, context.allocator, frames[:]), nil)
	for write.tree_next(&sw, true, false).kind != .Done {}
	testing.expect_value(t, sw.fact, len(sdoc.facts))
	sdropped := write.tree_end(&sw)
	testing.expect(t, .Comment in sdropped && .Comment_Inline not_in sdropped)
}

@(private = "file")
push_attribute :: proc(tt: ^write.Token_Tape, name, value: string) -> write.Error {
	lo := u64(len(tt.texts))
	for part in ([4]string{name, `="`, value, `"`}) {
		append(&tt.texts, part) or_return
	}
	f, ok := tape.attribute_fact(tape.Node_Index(len(tt.nodes)), lo, u32(len(name)), u64(len(tt.texts)))
	if !ok {
		return tape.Bad_Option{"fact"}
	}
	append(&tt.facts, f) or_return
	tt.present += {.Attribute}
	return nil
}

// A token tape holds the facts given before a token on that token's node, and its document reads each back with no
// format of its own: a comment, a tag text, a tag number and an attribute, which a write for a target that holds
// comments alone drops.
@(test)
token_tape_holds_facts :: proc(t: ^testing.T) {
	testkit.deadline(t)
	tt: write.Token_Tape
	testing.expect_value(t, write.token_tape_start(&tt, false, 0, context.allocator), nil)
	defer write.token_tape_drop(&tt)
	testing.expect_value(t, push_attribute(&tt, "id", "r<1>"), nil)
	testing.expect_value(t, write.token_tape_take(&tt, .Object, ""), nil)
	testing.expect_value(t, write.token_tape_fact(&tt, .Comment, "the name"), nil)
	testing.expect_value(t, write.token_tape_take(&tt, .Key, "name"), nil)
	testing.expect_value(t, write.token_tape_fact(&tt, .Tag, "!str"), nil)
	testing.expect_value(t, write.token_tape_fact(&tt, .Tag_Number, "-1"), nil)
	testing.expect_value(t, write.token_tape_take(&tt, .String, "v"), nil)
	testing.expect_value(t, write.token_tape_fact(&tt, .Style, "flow"), write.Error(tape.Bad_Option{"fact"}))
	testing.expect_value(t, write.token_tape_fact(&tt, .Tag_Number, "1.5"), write.Error(tape.Bad_Option{"fact"}))
	testing.expect_value(t, write.token_tape_fact(&tt, .Tag_Number, "18446744073709551615"), nil)
	testing.expect_value(t, write.token_tape_take(&tt, .Key, "wide"), nil)
	testing.expect_value(t, write.token_tape_take(&tt, .Null, ""), nil)
	testing.expect_value(t, write.token_tape_take(&tt, .Close, ""), nil)
	testing.expect_value(t, write.token_tape_fact(&tt, .Comment, "trailing"), nil)
	doc, err := write.token_tape_document(&tt)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, doc.present, tape.Facts{.Attribute, .Comment, .Tag, .Tag_Number})
	testing.expect(t, doc.format.facts >= {.Formula, .Merge, .Link})
	testing.expect_value(t, len(doc.facts), 5)
	// Also verify trailing-only fact drops both `facts` and its kind from `present`.
	tt2: write.Token_Tape
	testing.expect_value(t, write.token_tape_start(&tt2, false, 0, context.allocator), nil)
	defer write.token_tape_drop(&tt2)
	testing.expect_value(t, write.token_tape_take(&tt2, .Null, ""), nil)
	testing.expect_value(t, write.token_tape_fact(&tt2, .Tag, "!trail"), nil)
	d2, e2 := write.token_tape_document(&tt2)
	testing.expect(t, e2 == nil && len(d2.facts) == 0 && d2.present == {})
	wide, wide_ok := tape.fact_number(&doc, doc.facts[4])
	testing.expect(t, wide_ok && .Wide in doc.facts[4].marks && wide == {bits = max(u64), kind = .Uint})
	k, v := tape.attribute(&doc, doc.facts[0])
	testing.expect(t, doc.facts[0].node == tape.ROOT && string(doc.src[k.lo:][:k.n]) == "id" && string(doc.src[v.lo:][:v.n]) == "r<1>")
	testing.expect(t, doc.facts[1].node == 1 && string(doc.src[doc.facts[1].lo:][:doc.facts[1].n]) == "the name")
	num, ok := tape.fact_number(&doc, doc.facts[3])
	testing.expect(t, ok && doc.facts[3].node == 2 && i64(num.bits) == -1)

	w: write.Tree
	testing.expect_value(t, write.tree_start(&w, &doc, {}, tape.COMMENTS, context.allocator), nil)
	dropped := write.tree_end(&w)
	testing.expect(t, dropped >= tape.Facts{.Attribute, .Tag, .Tag_Number})
}

@(test)
token_tape_release_hands_the_buffers_to_an_owning_document :: proc(t: ^testing.T) {
	testkit.deadline(t)
	tt: write.Token_Tape
	testing.expect_value(t, write.token_tape_start(&tt, false, 0, context.allocator), nil)
	testing.expect_value(t, write.token_tape_take(&tt, .Object, ""), nil)
	testing.expect_value(t, write.token_tape_fact(&tt, .Tag_Number, "18446744073709551615"), nil)
	testing.expect_value(t, write.token_tape_take(&tt, .Key, "wide"), nil)
	testing.expect_value(t, write.token_tape_take(&tt, .String, "v"), nil)
	testing.expect_value(t, write.token_tape_take(&tt, .Close, ""), nil)
	doc, err := write.token_tape_release(&tt)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, len(tt.nodes), 0)
	testing.expect_value(t, len(doc.nodes), 3)
	num, ok := tape.fact_number(&doc, doc.facts[0])
	testing.expect(t, ok && num == {bits = max(u64), kind = .Uint})
	tape.destroy_document(&doc)
}

@(test)
to_buffer_groups_repeated_keys_for_group_formats :: proc(t: ^testing.T) {
	testkit.deadline(t)

	group_fmt := MOCK_TEXT_FMT
	group_fmt.dups = .Group
	group_fmt.facts = tape.COMMENTS + {.Attribute}

	// Build `{ "a": "1", "b": "2", "a": "3" }` with a comment on "b" and an attribute on root.
	src := transmute([]u8)string(`a1b2a3c1k="v"`)
	nodes := [?]tape.Node{
		{kind = .Object, role = .Value, n = 7, spelling = 3},
		{lo = 0, n = 1, kind = .String, role = .Key},
		{lo = 1, n = 1, kind = .String, role = .Value},
		{lo = 2, n = 1, kind = .String, role = .Key},
		{lo = 3, n = 1, kind = .String, role = .Value},
		{lo = 4, n = 1, kind = .String, role = .Key},
		{lo = 5, n = 1, kind = .String, role = .Value},
	}
	facts := [?]tape.Fact{
		{node = 0, lo = 8, n = 5, kind = .Attribute},
		{node = 4, lo = 6, n = 2, kind = .Comment},
	}
	doc := tape.Document{
		src     = src,
		nodes   = nodes[:],
		facts   = facts[:],
		format  = &group_fmt,
		present = {.Attribute, .Comment},
	}

	dump_writer :: proc(out: ^write.Out, d: ^tape.Document, _: u8, opts: write.Options, alloc: runtime.Allocator) -> (dropped: tape.Facts, err: write.Error) {
		w: write.Tree
		frames: write.Tree_Frames = ---
		write.tree_start(&w, d, opts, {.Comment}, alloc, frames[:]) or_return
		for {
			s := write.tree_next(&w, true, false)
			if s.kind == .Done { break }
			if s.kind == .Close {
				write.put_byte(out, ']' if w.nodes[s.node].kind == .Array else '}')
				continue
			}
			if !s.first { write.put_byte(out, ',') }
			if s.key != tape.NO_NODE {
				k, _ := write.text_of(&w, s.key)
				write.put(out, transmute([]u8)k)
				write.put_byte(out, ':')
			}
			for f in s.facts {
				if f.kind == .Comment {
					write.put_byte(out, '#')
				}
			}
			if s.kind == .Open {
				write.put_byte(out, '[' if w.nodes[s.node].kind == .Array else '{')
			} else {
				v, _ := write.text_of(&w, s.node)
				write.put(out, transmute([]u8)v)
			}
		}
		return write.tree_end(&w), w.err
	}

	// Default (`preserve_groups = false`): repeated `"a"` grouped into `[1,3]`, comment preserved on `"b"`, `.Attribute` reported dropped.
	grouped_txt, dropped, err := write.to_buffer(&doc, 0, {}, context.allocator, dump_writer)
	defer delete(grouped_txt)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, string(grouped_txt), `{a:[1,3],b:#2}`)
	testing.expect_value(t, dropped, tape.Facts{.Attribute})

	// `to_buffer_raw`: keeps raw repeated members in document order.
	raw_txt, raw_dropped, raw_err := write.to_buffer_raw(&doc, 0, {}, context.allocator, dump_writer)
	defer delete(raw_txt)
	testing.expect_value(t, raw_err, nil)
	testing.expect_value(t, string(raw_txt), `{a:1,b:#2,a:3}`)
	testing.expect_value(t, raw_dropped, tape.Facts{.Attribute})

	// Refusal remaps `Refused.node` back to the caller's original `doc` node index.
	refuse_b :: proc(_: ^write.Out, d: ^tape.Document, _: u8, _: write.Options, _: runtime.Allocator) -> (tape.Facts, write.Error) {
		for n, i in d.nodes {
			if n.role == .Value && n.kind == .String && string(d.src[n.lo:][:n.n]) == "2" {
				return {}, write.Refused{tape.Node_Index(i), .No_Spelling}
			}
		}
		return {}, nil
	}
	_, _, rerr := write.to_buffer(&doc, 0, {}, context.allocator, refuse_b)
	testing.expect_value(t, rerr, write.Error(write.Refused{4, .No_Spelling}))

	// OOM during grouping cleans up cleanly with zero leaks.
	_, _, oom_err := write.to_buffer(&doc, 0, {}, runtime.nil_allocator(), dump_writer)
	testing.expect_value(t, oom_err, write.Error(runtime.Allocator_Error.Out_Of_Memory))
}

@(test)
token_tape_fact_range_oom_and_wide_tag_guard :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Out-of-range `Fact_Kind` rejected cleanly with `Bad_Option{"fact"}`.
	tt: write.Token_Tape
	testing.expect_value(t, write.token_tape_start(&tt, false, 0, context.allocator), nil)
	defer write.token_tape_drop(&tt)
	testing.expect_value(t, write.token_tape_fact(&tt, tape.Fact_Kind(99), "bad"), write.Error(tape.Bad_Option{"fact"}))
	testing.expect_value(t, len(tt.texts), 0)
	testing.expect_value(t, len(tt.facts), 0)

	// 2. OOM on `facts` growth rolls back `t.texts` cleanly and leaves `t.present` unchanged.
	fail := testkit.Failing{backing = context.allocator, fail_at = 1}
	fa := testkit.failing_allocator(&fail)
	tt2: write.Token_Tape
	testing.expect_value(t, write.token_tape_start(&tt2, false, 0, fa), nil)
	defer write.token_tape_drop(&tt2)
	// Alloc #0 grows `t.texts`, alloc #1 fails on `t.facts` -> rolls back `t.texts` len to 0.
	testing.expect_value(t, write.token_tape_fact(&tt2, .Comment, "rolled-back"), write.Error(runtime.Allocator_Error.Out_Of_Memory))
	testing.expect_value(t, len(tt2.texts), 0)
	testing.expect_value(t, len(tt2.facts), 0)
	testing.expect_value(t, tt2.present, tape.Facts{})

	// 3. Framed `token_tape_start` with short nil-slice allocator returns `.Out_Of_Memory` cleanly.
	sa := testkit.Short_Resize_Alloc{backing = context.allocator, mode = .Nil_Slice, sticky = true, include_resize = true}
	tt3: write.Token_Tape
	testing.expect_value(t, write.token_tape_start(&tt3, true, 0, testkit.short_resize_allocator(&sa)), runtime.Allocator_Error.Out_Of_Memory)
}

@(test)
group_members_scalar_root_and_short_allocator :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Scalar root in `group_members` succeeds cleanly (previously read `doc.nodes` OOB via `gb_push_container`).
	b: Doc_Builder
	db_init(&b)
	defer db_destroy(&b)
	n := db_scalar(&b, .String, "hello_long_scalar_payload")
	db_fact(&b, n, .Comment, "# root comment", tape.fact_spelling(1, 0))
	doc := db_doc(&b)

	res, err := write.group_members(&doc, {root = tape.ROOT, track_new_to_old = true}, context.allocator, context.allocator)
	testing.expect_value(t, err, nil)
	defer {
		delete(res.nodes)
		delete(res.facts)
		delete(res.counts)
		delete(res.new_to_old)
		free(res.ext)
	}
	testing.expect_value(t, len(res.nodes), 1)
	testing.expect_value(t, res.nodes[0].kind, tape.Kind.String)
	testing.expect_value(t, len(res.facts), 1)
	testing.expect_value(t, res.facts[0].node, tape.ROOT)
	testing.expect_value(t, len(res.new_to_old), 1)
	testing.expect_value(t, res.new_to_old[0], tape.ROOT)

	// 2. Short nil-slice scratch allocator fails cleanly with `.Out_Of_Memory`.
	sa := testkit.Short_Resize_Alloc{backing = context.allocator, mode = .Nil_Slice, sticky = true, include_resize = true}
	_, serr := write.group_members(&doc, {root = tape.ROOT}, context.allocator, testkit.short_resize_allocator(&sa))
	testing.expect_value(t, serr, tape.Error(runtime.Allocator_Error.Out_Of_Memory))

	// 3. G141-F01: empty doc and out-of-range root return `Bad_Option{"node"}`.
	empty_doc := tape.Document{}
	_, eerr := write.group_members(&empty_doc, {}, context.allocator, context.allocator)
	testing.expect_value(t, eerr, tape.Error(tape.Bad_Option{"node"}))
	_, oerr := write.group_members(&doc, {root = 99}, context.allocator, context.allocator)
	testing.expect_value(t, oerr, tape.Error(tape.Bad_Option{"node"}))

	// 4. G147-F01: `Tabular_Ext` + `.Group` refused by `group_members`, emitted normally by `to_buffer`.
	tab_fmt := MOCK_TEXT_FMT
	tab_fmt.dups = .Group
	tb: Doc_Builder
	db_init(&tb, &tab_fmt)
	defer db_destroy(&tb)
	db_build_table(&tb, {"a", "b", "c"}, {{"1", "2", "1"}})
	tdoc := db_doc(&tb)
	_, terr := write.group_members(&tdoc, {}, context.allocator, context.allocator)
	testing.expect_value(t, terr, tape.Error(tape.Bad_Option{"document"}))
	noop_out :: proc(_: ^write.Out, _: ^tape.Document, _: u8, _: write.Options, _: runtime.Allocator) -> (tape.Facts, write.Error) { return {}, nil }
	tout, _, twerr := write.to_buffer(&tdoc, 0, {}, context.allocator, noop_out)
	defer delete(tout)
	testing.expect_value(t, twerr, nil)
}

@(test)
columnar_infer_oom_and_sort_edges :: proc(t: ^testing.T) {
	testkit.deadline(t)
	cfg := write.Columnar_Infer_Config{elem_name = "item", max_depth = 8, list_depth_step = 1, depth_refusal = .No_Spelling, nested = .Stop}

	// R1-C1: OOM at `child_map` reserve on 18th+ unique column rolls back `dst.children` (no duplicate column).
	b19: Doc_Builder
	db_init(&b19)
	defer db_destroy(&b19)
	o19 := db_open(&b19, .Object)
	for i in 0 ..< 19 {
		kbuf: [8]u8
		db_scalar(&b19, .String, fmt.bprintf(kbuf[:], "c%02d", i), .Key)
		db_scalar(&b19, .Number, "1")
	}
	db_close(&b19, o19, 19)
	d19 := db_doc(&b19)
	for fail_at in 0 ..< 80 {
		f := testkit.Failing{backing = context.allocator, fail_at = fail_at}
		fa := testkit.failing_allocator(&f)
		acc: write.Columnar_Accum
		write.columnar_accum_init(&acc, cfg, false, fa)
		ok, err := write.columnar_accum_add(&acc, &d19)
		if !ok && err == .Out_Of_Memory {
			// Verify no duplicate column names exist in `acc.root.children`.
			for i in 0 ..< len(acc.root.children) {
				for j in i + 1 ..< len(acc.root.children) {
					testing.expect(t, acc.root.children[i].name != acc.root.children[j].name)
				}
			}
		}
		write.columnar_accum_destroy(&acc)
		if ok { break }
	}

	// R1-C2: `columnar_node_date_kind` propagates `.Out_Of_Memory` on `SPELLING_DECODE` date string.
	bd: Doc_Builder
	db_init(&bd, &MOCK_TEXT_FMT)
	bd.flags += {.Dates}
	defer db_destroy(&bd)
	dn := db_scalar(&bd, .String, "2026-01-01~t", .Value, SPELLING_DATETIME | tape.SPELLING_DECODE)
	ddoc := db_doc(&bd)
	dscratch: [dynamic]u8
	dscratch.allocator = mem.nil_allocator()
	defer delete(dscratch)
	_, derr := write.columnar_node_date_kind(&ddoc, dn, &dscratch)
	testing.expect_value(t, derr, runtime.Allocator_Error.Out_Of_Memory)

	// R1-C3: `columnar_accum_add` returns `(false, .Out_Of_Memory)` under failing allocator.
	aacc: write.Columnar_Accum
	write.columnar_accum_init(&aacc, cfg, false, mem.nil_allocator())
	defer write.columnar_accum_destroy(&aacc)
	aok, aerr := write.columnar_accum_add(&aacc, &d19)
	testing.expect(t, !aok && aerr == .Out_Of_Memory)

	// G131-F01: DSV doc with mixed `"x"` and `5` widens column to `.Utf8` (`date_kind == .None`).
	dsv_fmt := MOCK_TEXT_FMT
	dsv_fmt.caps += {.Dsv_Text_Coerce}
	db_dsv: Doc_Builder
	db_init(&db_dsv, &dsv_fmt)
	defer db_destroy(&db_dsv)
	arr := db_open(&db_dsv, .Array)
	r0 := db_open(&db_dsv, .Object); db_scalar(&db_dsv, .String, "b", .Key); db_scalar(&db_dsv, .String, "x"); db_close(&db_dsv, r0, 1)
	r1 := db_open(&db_dsv, .Object); db_scalar(&db_dsv, .String, "b", .Key); db_scalar(&db_dsv, .Number, "5"); db_close(&db_dsv, r1, 1)
	db_close(&db_dsv, arr, 2)
	dsv_doc := db_doc(&db_dsv)
	dacc: write.Columnar_Accum
	write.columnar_accum_init(&dacc, cfg, false, context.allocator)
	defer write.columnar_accum_destroy(&dacc)
	dok, derr2 := write.columnar_accum_add(&dacc, &dsv_doc)
	testing.expect(t, dok && derr2 == nil && len(dacc.root.children) == 1 && dacc.root.children[0].kind == .Utf8 && dacc.root.children[0].date_kind == .None)

	// R1-C5: `columnar_sort_tree` clears `child_map` on a 19-child node.
	sacc: write.Columnar_Accum
	write.columnar_accum_init(&sacc, cfg, false, context.allocator)
	defer write.columnar_accum_destroy(&sacc)
	sok, serr2 := write.columnar_accum_add(&sacc, &d19)
	testing.expect(t, sok && serr2 == nil && len(sacc.root.child_map) > 0)
	work: [dynamic]^write.Columnar_Node
	defer delete(work)
	testing.expect_value(t, write.columnar_sort_tree(&sacc.root, &work), nil)
	testing.expect_value(t, len(sacc.root.child_map), 0)
}

@(test)
utf16_key_sort_matches_rfc8785 :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// RFC 8785 §3.2.3 order: U+0080 < U+D7FF < U+10000 (surrogate 0xD800) < U+10FFFF (0xDBFF) < U+E000 < U+F000 < U+FFFF.
	keys_sorted := [?]string{
		"",
		"a",
		"a\x00",
		"abcdefgh",
		"abcdefg\U00010000",
		"a\U00010000",
		"b",
		"\u0080",
		"\uD7FF",
		"\U00010000",
		"\U0001F600",
		"\U0001F601",
		"\U0010FFFF",
		"\uE000",
		"\uF000",
		"\uFFFF",
	}
	for i in 0 ..< len(keys_sorted) {
		for j in 0 ..< len(keys_sorted) {
			testing.expectf(
				t,
				write.name_less_utf16(keys_sorted[i], keys_sorted[j]) == (i < j),
				"name_less_utf16(%q, %q) != (%v < %v)",
				keys_sorted[i], keys_sorted[j], i, j,
			)
		}
	}

	// Verify `tree_start` with `{jcs = true}` sorts object keys in UTF-16 order (astral before E000..FFFF).
	want := [?]string{"a", "\uD7FF", "\U00010000", "\U0001F600", "\U0001F601", "\U0010FFFF", "\uE000", "\uF000"}
	b: Doc_Builder
	db_init(&b)
	defer db_destroy(&b)
	obj := db_open(&b, .Object)
	for i := len(want) - 1; i >= 0; i -= 1 {
		db_scalar(&b, .String, want[i], .Key)
		db_scalar(&b, .String, want[i])
	}
	db_close(&b, obj, len(want))
	doc := db_doc(&b)

	got := collect_tree_scalars(t, &doc, {jcs = true}, want_keys = true)
	defer delete(got)
	testing.expect_value(t, len(got), len(want))
	for k, idx in want {
		testing.expect_value(t, got[idx], k)
	}

	// `jcs = true` enables `no_dups` and refuses duplicate keys.
	frames: write.Tree_Frames
	b2: Doc_Builder
	db_init(&b2)
	defer db_destroy(&b2)
	obj2 := db_open(&b2, .Object)
	db_scalar(&b2, .String, "dup", .Key)
	db_scalar(&b2, .Number, "1")
	db_scalar(&b2, .String, "dup", .Key)
	db_scalar(&b2, .Number, "2")
	db_close(&b2, obj2, 2)
	doc2 := db_doc(&b2)
	w2: write.Tree
	testing.expect_value(t, write.tree_start(&w2, &doc2, {jcs = true}, {}, context.allocator, frames[:]), nil)
	defer write.tree_end(&w2)
	for write.tree_next(&w2, false, false).kind != .Done {}
	_, refused := w2.err.(write.Refused)
	testing.expect(t, refused)
}
