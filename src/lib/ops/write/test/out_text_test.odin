package write_test

import "base:runtime"
import "core:io"
import "core:mem"
import "core:strings"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import testkit "stury:testkit/util"

// ---------------------------------------------------------------------------
// `Out` tests
// ---------------------------------------------------------------------------

@(test)
out_buffer_sink_and_drivers :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// `compact` helper.
	testing.expect(t, write.compact({}))
	testing.expect(t, !write.compact({indent = 2}))
	testing.expect(t, !write.compact({tab = true}))
	testing.expect(t, !write.compact({indent = 4, tab = true}))

	// Empty buffer output returns `nil, nil` and frees cleanly.
	out: write.Out
	testing.expect_value(t, write.out_start(&out, context.allocator, {}, 0), nil)
	empty_text, empty_err := write.out_finish(&out)
	testing.expect_value(t, empty_err, nil)
	testing.expect(t, empty_text == nil)

	// `out_drop` releases buffer without returning bytes.
	testing.expect_value(t, write.out_start(&out, context.allocator, {}, 128), nil)
	write.put(&out, transmute([]u8)string("discarded"))
	write.out_drop(&out)
	testing.expect(t, out.buf == nil && out.size == 0 && out.cursor == 0)

	// `to_buffer` and `to_sink` drivers, including subtree `opts.node`, large indent hint, and error teardown.
	b: Doc_Builder
	db_init(&b)
	defer db_destroy(&b)
	root := db_open(&b, .Array)
	inner := db_open(&b, .Object)
	db_scalar(&b, .String, "k", .Key)
	db_scalar(&b, .String, "hello")
	db_close(&b, inner, 1)
	db_close(&b, root, 1)
	doc := db_doc(&b)

	mock_emit :: proc(o: ^write.Out, d: ^tape.Document, spec: u8, opts: write.Options, a: runtime.Allocator) -> (tape.Facts, write.Error) {
		_, _, _ = d, opts, a
		if spec == 1 {
			write.put(o, transmute([]u8)string("partial-before-err"))
			return {.Comment}, write.Refused{tape.ROOT, .No_Spelling}
		}
		write.put(o, transmute([]u8)string("ok-payload"))
		return {.Comment}, nil
	}

	// Normal buffer write (also exercises `size_hint` with subtree `node` and capped `indent = 255` / `tab = true`).
	buf_text, dropped, err := write.to_buffer(&doc, 0, {node = inner, indent = 255}, context.allocator, mock_emit)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, dropped, tape.Facts{.Comment})
	testing.expect_value(t, string(buf_text), "ok-payload")
	delete(buf_text)

	// `write_out` refusal clears returned text and `dropped`.
	bad_text, bad_drop, bad_err := write.to_buffer(&doc, 1, {}, context.allocator, mock_emit)
	testing.expect(t, bad_text == nil)
	testing.expect_value(t, bad_drop, tape.Facts{})
	testing.expect_value(t, bad_err, write.Error(write.Refused{tape.ROOT, .No_Spelling}))

	// `to_sink` with nil sink returns `Bad_Option{"sink"}`.
	nil_drop, nil_err := write.to_sink({}, &doc, 0, {}, context.allocator, mock_emit)
	testing.expect_value(t, nil_drop, tape.Facts{})
	testing.expect_value(t, nil_err, write.Error(tape.Bad_Option{"sink"}))

	// `to_sink` success.
	sink: Buf_Sink
	buf_sink_init(&sink)
	defer buf_sink_destroy(&sink)
	sdrop, serr := write.to_sink(buf_sink_writer(&sink), &doc, 0, {}, context.allocator, mock_emit)
	testing.expect_value(t, serr, nil)
	testing.expect_value(t, sdrop, tape.Facts{.Comment})
	testing.expect_value(t, string(sink.data[:]), "ok-payload")

	// `to_sink` failing on flush in `out_finish` clears `dropped` and propagates `io.Error`.
	fail_sink: Buf_Sink
	buf_sink_init(&fail_sink)
	defer buf_sink_destroy(&fail_sink)
	fail_sink.fail_after = 3
	fail_sink.fail_err = .Unexpected_EOF
	fdrop, ferr := write.to_sink(buf_sink_writer(&fail_sink), &doc, 0, {}, context.allocator, mock_emit)
	testing.expect_value(t, ferr, write.Error(io.Error.Unexpected_EOF))
	testing.expect_value(t, fdrop, tape.Facts{})
	testing.expect_value(t, string(fail_sink.data[:]), "ok-")
}

@(test)
out_put_put_byte_put_long_and_drain :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Prepare payloads crossing `ROOM_MAX` (4 KiB) and `SINK_BYTES` (64 KiB).
	make_pat :: proc(n: int, base: u8, mod: int) -> []u8 {
		buf := make([]u8, n)
		for i in 0 ..< n { buf[i] = base + u8(i % mod) }
		return buf
	}
	p5k := make_pat(5 * 1024 + 17, 'a', 26)
	defer delete(p5k)
	p70k := make_pat(70 * 1024 + 33, 'A', 26)
	defer delete(p70k)
	p140k := make_pat(140 * 1024 + 9, '0', 10)
	defer delete(p140k)

	// 1. Buffer output: `put_byte`, `put`, `drain` (no-op on buffer), `put_long` (>4 KiB and >64 KiB).
	out: write.Out
	testing.expect_value(t, write.out_start(&out, context.allocator, {}, 0), nil)
	write.put_byte(&out, '<')
	write.put(&out, transmute([]u8)string("head:"))
	// `drain` on buffer output leaves cursor intact.
	saved_cursor := out.cursor
	write.drain(&out)
	testing.expect_value(t, out.cursor, saved_cursor)
	write.put(&out, p5k)
	write.put(&out, p70k)
	// Fill bytes to trigger `put_byte` refill path by writing until buffer boundary.
	for out.cursor < out.size {
		write.put_byte(&out, '.')
	}
	write.put_byte(&out, '>')
	buf_res, berr := write.out_finish(&out)
	testing.expect_value(t, berr, nil)
	defer delete(buf_res)
	testing.expect(t, strings.has_prefix(string(buf_res), "<head:"))
	testing.expect_value(t, string(buf_res[6 : 6 + len(p5k)]), string(p5k))
	testing.expect_value(t, string(buf_res[6 + len(p5k) : 6 + len(p5k) + len(p70k)]), string(p70k))
	testing.expect_value(t, buf_res[len(buf_res) - 1], u8('>'))

	// 2. Sink output: partial chunked writes, `drain`, `put_long` >4 KiB (buffered), >64 KiB and >128 KiB (streamed directly).
	sink: Buf_Sink
	buf_sink_init(&sink)
	defer buf_sink_destroy(&sink)
	sink.max_chunk = 1021 // exercises multi-iteration `flush_slice` loop

	sout: write.Out
	testing.expect_value(t, write.out_start(&sout, context.allocator, buf_sink_writer(&sink), 0), nil)
	write.put_byte(&sout, '[')
	write.drain(&sout)
	testing.expect_value(t, sout.cursor, 0)
	testing.expect_value(t, string(sink.data[:]), "[")
	// `drain` when cursor == 0 is a no-op.
	writes_before := sink.writes
	write.drain(&sout)
	testing.expect_value(t, sink.writes, writes_before)

	write.put(&sout, p5k)   // >4 KiB, fits in 64 KiB sink buffer
	write.put(&sout, p70k)  // flushes buffered p5k, streams 64 KiB chunk, buffers remainder
	write.put(&sout, p140k) // flushes remainder, streams two 64 KiB chunks, buffers remainder
	write.put_byte(&sout, ']')
	sres, serr := write.out_finish(&sout)
	testing.expect_value(t, serr, nil)
	testing.expect(t, sres == nil)

	expected_len := 1 + len(p5k) + len(p70k) + len(p140k) + 1
	testing.expect_value(t, len(sink.data), expected_len)
	testing.expect_value(t, sink.data[0], u8('['))
	testing.expect_value(t, string(sink.data[1 : 1 + len(p5k)]), string(p5k))
	testing.expect_value(t, string(sink.data[1 + len(p5k) : 1 + len(p5k) + len(p70k)]), string(p70k))
	testing.expect_value(t, string(sink.data[1 + len(p5k) + len(p70k) : expected_len - 1]), string(p140k))
	testing.expect_value(t, sink.data[expected_len - 1], u8(']'))

	// 3. Sink `.Short_Write` and `.Invalid_Write` errors + `put_long` short-circuit on existing `out.err`.
	for kind in ([]bool{false, true}) {
		bad_sink: Buf_Sink
		buf_sink_init(&bad_sink)
		defer buf_sink_destroy(&bad_sink)
		if !kind {
			bad_sink.short_write = true
		} else {
			bad_sink.invalid_write = true
		}
		bo: write.Out
		testing.expect_value(t, write.out_start(&bo, context.allocator, buf_sink_writer(&bad_sink), 0), nil)
		write.put(&bo, transmute([]u8)string("abc"))
		write.drain(&bo)
		expected_err: write.Error = io.Error.Short_Write if !kind else io.Error.Invalid_Write
		testing.expect_value(t, bo.err, expected_err)
		// Subsequent `put_long` and `drain` short-circuit without calling the sink again.
		w_cnt := bad_sink.writes
		write.put(&bo, p70k)
		write.drain(&bo)
		testing.expect_value(t, bad_sink.writes, w_cnt)
		_, finish_err := write.out_finish(&bo)
		testing.expect_value(t, finish_err, expected_err)
	}
}

@(test)
out_line_indent_and_guards :: proc(t: ^testing.T) {
	testkit.deadline(t)

	SPACE_FILL :: u64(0x2020_2020_2020_2020)
	TAB_FILL :: u64(0x0909_0909_0909_0909)

	// Fast path, zero indent, negative level guard, and long (>ROOM_MAX) indent path.
	out: write.Out
	testing.expect_value(t, write.out_start(&out, context.allocator, {}, 0), nil)

	write.line_indent(&out, 2, SPACE_FILL, 0)  // "\n"
	write.line_indent(&out, 2, SPACE_FILL, 3)  // "\n      " (6 spaces)
	write.line_indent(&out, 1, TAB_FILL, 9)    // "\n\t\t\t\t\t\t\t\t\t" (9 tabs, >8 bytes)
	write.line_indent(&out, 4, SPACE_FILL, -3) // negative level -> n = -12 -> emits only "\n"
	write.line_indent(&out, 2, SPACE_FILL, 2500) // n = 5000 > ROOM_MAX -> `line_indent_long`

	res, err := write.out_finish(&out)
	testing.expect_value(t, err, nil)
	defer delete(res)

	pos := 0
	testing.expect_value(t, string(res[pos:pos + 1]), "\n")
	pos += 1
	testing.expect_value(t, string(res[pos:pos + 7]), "\n      ")
	pos += 7
	testing.expect_value(t, string(res[pos:pos + 10]), "\n\t\t\t\t\t\t\t\t\t")
	pos += 10
	testing.expect_value(t, string(res[pos:pos + 1]), "\n")
	pos += 1
	testing.expect_value(t, res[pos], u8('\n'))
	pos += 1
	testing.expect_value(t, len(res) - pos, 5000)
	for b in res[pos:] {
		testing.expect_value(t, b, u8(' '))
	}

	// Error short-circuit inside `line_indent_long`: once sink fails on flush, loop stops immediately.
	sink: Buf_Sink
	buf_sink_init(&sink)
	defer buf_sink_destroy(&sink)
	sink.fail_after = 0
	sink.fail_err = .EOF

	sout: write.Out
	testing.expect_value(t, write.out_start(&sout, context.allocator, buf_sink_writer(&sink), 0), nil)
	// Request huge indent > SINK_BYTES so the first flush errors and `line_indent_long` breaks on `out.err != nil`.
	write.line_indent(&sout, 1, SPACE_FILL, write.SINK_BYTES * 4)
	testing.expect_value(t, sout.err, write.Error(io.Error.EOF))
	testing.expect_value(t, sink.writes, 1)
	_, serr := write.out_finish(&sout)
	testing.expect_value(t, serr, write.Error(io.Error.EOF))
}

@(test)
out_oom_nil_and_short_allocator_safety :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `mem.nil_allocator()` fails `out_start` cleanly with `.Out_Of_Memory`.
	out: write.Out
	testing.expect_value(t, write.out_start(&out, mem.nil_allocator(), {}, 0), runtime.Allocator_Error.Out_Of_Memory)
	testing.expect(t, out.buf == nil)

	// 2. Short-return custom allocator on `out_start` (both nil-slice and short-tiny) returns `.Out_Of_Memory` with zero leaks.
	for mode in ([]testkit.Short_Mode{.Nil_Slice, .Half_Capped}) {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		sa := testkit.Short_Resize_Alloc{backing = mem.tracking_allocator(&track), mode = mode, sticky = true, include_resize = true}
		o: write.Out
		testing.expect_value(t, write.out_start(&o, testkit.short_resize_allocator(&sa), {}, 0), runtime.Allocator_Error.Out_Of_Memory)
		testing.expect_value(t, len(track.allocation_map), 0)
		testing.expect_value(t, len(track.bad_free_array), 0)
	}

	// 3. Short-return custom allocator on `grow_buf` (all 3 modes: nil-slice, < ROOM_MAX, >= ROOM_MAX) has zero leaks / bad frees.
	payload := make([]u8, 6000)
	defer delete(payload)
	for mode in ([]testkit.Short_Mode{.Nil_Slice, .Half_Capped, .Capped}) {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		sa := testkit.Short_Resize_Alloc{
			backing        = mem.tracking_allocator(&track),
			short_at       = 1,
			mode           = mode,
			cap_bytes      = write.ROOM_MAX if mode == .Capped else 64,
			sticky         = true,
			include_resize = true,
		}
		o: write.Out
		testing.expect_value(t, write.out_start(&o, testkit.short_resize_allocator(&sa), {}, 0), nil)
		write.put(&o, payload) // triggers `grow_buf`
		testing.expect_value(t, o.err, write.Error(runtime.Allocator_Error.Out_Of_Memory))
		if mode == .Half_Capped {
			testing.expect(t, o.buf == nil && o.size == 0 && o.cursor == 0)
		}
		// After error (including `buf == nil && size == 0` after a moving short resize), all `Out` ops stay safe.
		write.put_byte(&o, 'x')
		write.put(&o, nil)
		write.put(&o, transmute([]u8)string("small"))
		write.put(&o, payload)
		write.line_indent(&o, 2, 0x2020_2020_2020_2020, 3)
		write.drain(&o)
		res, finish_err := write.out_finish(&o)
		testing.expect(t, res == nil)
		testing.expect_value(t, finish_err, write.Error(runtime.Allocator_Error.Out_Of_Memory))
		testing.expect_value(t, len(track.allocation_map), 0)
		testing.expect_value(t, len(track.bad_free_array), 0)
	}

	// 4. Exhaustive OOM sweep over multi-growth buffer writes.
	sweep := testkit.sweep_failures(proc(data: rawptr, a: runtime.Allocator) {
		p := (^[]u8)(data)^
		o: write.Out
		if write.out_start(&o, a, {}, 0) != nil {
			return
		}
		write.put(&o, p)
		write.put(&o, p)
		write.line_indent(&o, 2, 0x2020_2020_2020_2020, 2500)
		if text, err := write.out_finish(&o); err == nil {
			delete(text, a)
		}
	}, &payload)
	testing.expect(t, sweep.refused >= 2)
	testing.expect_value(t, sweep.bad, 0)
}

// ---------------------------------------------------------------------------
// `text` tests
// ---------------------------------------------------------------------------

@(test)
text_of_token_and_step_key_text :: proc(t: ^testing.T) {
	testkit.deadline(t)

	b: Doc_Builder
	db_init(&b)
	defer db_destroy(&b)
	root := db_open(&b, .Object)
	k_plain := db_scalar(&b, .String, "alpha", .Key)
	v_escaped := db_scalar(&b, .String, "hi~nthere~t!", .Value, tape.SPELLING_DECODE)
	k_bad := db_scalar(&b, .String, "bad", .Key, tape.SPELLING_DECODE | UNSPELLABLE)
	v_arr := db_open(&b, .Array)
	db_close(&b, v_arr, 0)
	db_close(&b, root, 2)
	doc := db_doc(&b)

	w: write.Tree
	testing.expect_value(t, write.tree_start(&w, &doc, {}, {}, context.allocator), nil)
	defer write.tree_end(&w)

	// Fast path unescaped string.
	s, ok := write.text_of(&w, k_plain)
	testing.expect(t, ok && s == "alpha")

	// Slow path decoded string.
	s, ok = write.text_of(&w, v_escaped)
	testing.expect(t, ok && s == "hi\nthere\t!")

	// `room < 0` returns false without error.
	_, ok = write.text_of(&w, k_bad)
	testing.expect(t, !ok && w.err == nil)

	// Container node has no text.
	_, ok = write.text_of(&w, v_arr)
	testing.expect(t, !ok && w.err == nil)

	// `step_key_text`: cell path, `s.key`, fallback, and both `NO_NODE`.
	w.cell = doc.nodes[k_plain]
	s, ok = write.step_key_text(&w, {cell = true, key = tape.NO_NODE})
	testing.expect(t, ok && s == "alpha")
	s, ok = write.step_key_text(&w, {key = k_plain})
	testing.expect(t, ok && s == "alpha")
	s, ok = write.step_key_text(&w, {key = tape.NO_NODE}, fallback = v_escaped)
	testing.expect(t, ok && s == "hi\nthere\t!")
	_, ok = write.step_key_text(&w, {key = tape.NO_NODE})
	testing.expect(t, !ok)

	// OOM while growing scratch sets `w.err`.
	w_oom: write.Tree
	testing.expect_value(t, write.tree_start(&w_oom, &doc, {}, {}, mem.nil_allocator()), nil)
	defer write.tree_end(&w_oom)
	_, ok = write.text_of(&w_oom, v_escaped)
	testing.expect(t, !ok)
	testing.expect_value(t, w_oom.err, write.Error(runtime.Allocator_Error.Out_Of_Memory))
}

@(test)
text_bytes_base64_direct_decoded_and_oom :: proc(t: ^testing.T) {
	testkit.deadline(t)

	b: Doc_Builder
	db_init(&b)
	defer db_destroy(&b)
	root := db_open(&b, .Array)
	n_empty := db_bytes(&b, nil)
	n_direct := db_bytes(&b, transmute([]u8)string("hello")) // "aGVsbG8="
	n_bin := db_bytes(&b, []u8{0x00, 0xFF, 0x01})            // "AP8B"
	// Decoded payload: `mock_text_decode` XORs each byte with 0x55.
	xor_hello := [5]u8{'h' ~ 0x55, 'e' ~ 0x55, 'l' ~ 0x55, 'l' ~ 0x55, 'o' ~ 0x55}
	n_decoded := db_bytes(&b, xor_hello[:], .Value, tape.SPELLING_DECODE)
	// Large decoded payload (>256B) to force `scratch_grow` on decode+encode combined reservation.
	big_enc := make([]u8, 300)
	defer delete(big_enc)
	for i in 0 ..< len(big_enc) {
		big_enc[i] = u8('A') ~ 0x55
	}
	n_big := db_bytes(&b, big_enc, .Value, tape.SPELLING_DECODE)
	n_unspell := db_bytes(&b, []u8{1, 2}, .Value, tape.SPELLING_DECODE | UNSPELLABLE)
	n_arr := db_open(&b, .Array)
	db_close(&b, n_arr, 0)
	db_close(&b, root, 7)
	doc := db_doc(&b)

	// Tracking allocator verifies zero heap leak.
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	{
		w: write.Tree
		testing.expect_value(t, write.tree_start(&w, &doc, {}, {}, mem.tracking_allocator(&track)), nil)
		defer write.tree_end(&w)

		s, ok := write.bytes_base64(&w, n_empty)
		testing.expect(t, ok && s == "")

		s, ok = write.bytes_base64(&w, n_direct)
		testing.expect(t, ok && s == "aGVsbG8=")

		s, ok = write.bytes_base64(&w, n_bin)
		testing.expect(t, ok && s == "AP8B")

		s, ok = write.bytes_base64(&w, n_decoded)
		testing.expect(t, ok && s == "aGVsbG8=")

		s, ok = write.bytes_base64(&w, n_big)
		testing.expect(t, ok && len(s) == 400 && strings.has_prefix(s, "QUFBQUFB"))

		_, ok = write.bytes_base64(&w, n_unspell)
		testing.expect(t, !ok && w.err == nil)

		_, ok = write.bytes_base64(&w, n_arr)
		testing.expect(t, !ok && w.err == nil)
	}
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)

	// Nil allocator: empty succeeds without allocation; non-empty direct & decoded fail with `.Out_Of_Memory`.
	w_nil: write.Tree
	testing.expect_value(t, write.tree_start(&w_nil, &doc, {}, {}, mem.nil_allocator()), nil)
	defer write.tree_end(&w_nil)

	s_empty, ok_empty := write.bytes_base64(&w_nil, n_empty)
	testing.expect(t, ok_empty && s_empty == "" && w_nil.err == nil)

	_, ok_dir := write.bytes_base64(&w_nil, n_direct)
	testing.expect(t, !ok_dir && w_nil.err == write.Error(runtime.Allocator_Error.Out_Of_Memory))

	w_nil.err = nil
	_, ok_dec := write.bytes_base64(&w_nil, n_decoded)
	testing.expect(t, !ok_dec && w_nil.err == write.Error(runtime.Allocator_Error.Out_Of_Memory))
}

@(test)
text_number_text_and_is_json_number :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// `is_json_number` boundary cases.
	valid_nums := [?]string{"0", "-0", "42", "-123", "0.5", "-0.001", "1e10", "1E+10", "1.25e-3"}
	for s in valid_nums {
		testing.expectf(t, tape.is_json_number(transmute([]u8)s), "expected valid json number: %q", s)
	}
	invalid_nums := [?]string{"", "+", "-", "+1", "01", "-01", ".5", "5.", "1.", "1e", "1e+", "1e-", "0x10", "NaN", "Infinity", " 1", "1 ", "1a", "+-1", "-+1"}
	for s in invalid_nums {
		testing.expectf(t, !tape.is_json_number(transmute([]u8)s), "expected invalid json number: %q", s)
	}

	// Text format: RFC 8259, fallback `node_number`, and refusals (non-numbers, non-finite, wide).
	Text_Case :: struct {
		raw:  string,
		want: string,
		ok:   bool,
	}
	cases := [?]Text_Case {
		// Strict RFC 8259
		{"0", "0", true},
		{"-42.5e-2", "-42.5e-2", true},
		// Non-binary fallback via `tape.node_number`
		{"oct_10", "8", true},
		{"u64_max", "18446744073709551615", true},
		{"f64_whole", "2.0", true},
		{"f64_frac", "1.25", true},
		// Refusals: non-numbers, non-finite, wide
		{"abc", "", false},
		{"", "", false},
		{"0x", "", false},
		{".e1", "", false},
		{"1.2.3", "", false},
		{"NaN", "", false},
		{"Infinity", "", false},
		{"wide_num", "", false},
	}

	b: Doc_Builder
	db_init(&b)
	defer db_destroy(&b)
	root := db_open(&b, .Array)
	idxs := make([]tape.Node_Index, len(cases))
	defer delete(idxs)
	for c, i in cases {
		idxs[i] = db_scalar(&b, .Number, c.raw)
	}
	db_close(&b, root, len(cases))
	doc := db_doc(&b)

	w: write.Tree
	testing.expect_value(t, write.tree_start(&w, &doc, {}, {}, context.allocator), nil)
	defer write.tree_end(&w)

	for c, i in cases {
		buf: [write.NUMBER_ROOM]u8
		got, ok := write.number_text(&w, idxs[i], &buf)
		testing.expectf(t, ok == c.ok && got == c.want, "number_text(%q): got (%q, %v), want (%q, %v)", c.raw, got, ok, c.want, c.ok)
	}

	// `.Json_Numbers` fast path (unflagged) and `Format.decode` slow path (flagged).
	json_num_fmt := tape.Format {
		name   = "mock_json_nums",
		caps   = {.Json_Numbers},
		dups   = .Last,
		room   = proc "contextless" (src: []u8, n: tape.Node, _: ^tape.Format_Ext) -> int {
			return 2 if string(src[n.lo:][:n.n]) == "hex_1f" else 0
		},
		decode = proc "contextless" (src: []u8, n: tape.Node, buf: []u8, _: ^tape.Format_Ext) -> (string, bool) {
			if string(src[n.lo:][:n.n]) == "hex_1f" && len(buf) >= 2 {
				buf[0], buf[1] = '3', '1'
				return string(buf[:2]), true
			}
			return "", false
		},
		number = mock_text_number,
	}
	jb: Doc_Builder
	db_init(&jb, &json_num_fmt)
	defer db_destroy(&jb)
	jroot := db_open(&jb, .Array)
	jplain := db_scalar(&jb, .Number, "123.45", .Value, 0)
	jdec := db_scalar(&jb, .Number, "hex_1f", .Value, 2)
	jbad := db_scalar(&jb, .Number, "NaN", .Value, 6)
	db_close(&jb, jroot, 3)
	jdoc := db_doc(&jb)

	jw: write.Tree
	testing.expect_value(t, write.tree_start(&jw, &jdoc, {}, {}, context.allocator), nil)
	defer write.tree_end(&jw)
	jbuf: [write.NUMBER_ROOM]u8
	js, jok := write.number_text(&jw, jplain, &jbuf)
	testing.expect(t, jok && js == "123.45")
	js, jok = write.number_text(&jw, jdec, &jbuf)
	testing.expect(t, jok && js == "31")
	_, jok = write.number_text(&jw, jbad, &jbuf)
	testing.expect(t, !jok)

	// Binary format `.Int`, `.Uint`, `.Float`, and unspellable (`room <= 0`).
	bb: Doc_Builder
	db_init(&bb, &MOCK_BIN_FMT)
	defer db_destroy(&bb)
	broot := db_open(&bb, .Array)
	bi := db_scalar(&bb, .Number, "I-9007199254740993")
	bu := db_scalar(&bb, .Number, "U18446744073709551615")
	bf := db_scalar(&bb, .Number, "F3.5")
	bnan := db_scalar(&bb, .Number, "N")
	bwide := db_scalar(&bb, .Number, "W")
	db_close(&bb, broot, 5)
	bdoc := db_doc(&bb)

	bw: write.Tree
	testing.expect_value(t, write.tree_start(&bw, &bdoc, {}, {}, context.allocator), nil)
	defer write.tree_end(&bw)

	buf: [write.NUMBER_ROOM]u8
	s, ok := write.number_text(&bw, bi, &buf)
	testing.expect(t, ok && s == "-9007199254740993")
	s, ok = write.number_text(&bw, bu, &buf)
	testing.expect(t, ok && s == "18446744073709551615")
	s, ok = write.number_text(&bw, bf, &buf)
	testing.expect(t, ok && s == "3.5")
	_, ok = write.number_text(&bw, bnan, &buf)
	testing.expect(t, !ok)
	_, ok = write.number_text(&bw, bwide, &buf)
	testing.expect(t, !ok)
}

@(test)
text_comment_body :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// `comment_body` with `fact_lead` / `fact_tail`.
	b: Doc_Builder
	db_init(&b)
	defer db_destroy(&b)
	n := db_scalar(&b, .Null, "null")
	db_fact(&b, n, .Comment, "# hash line", tape.fact_spelling(1, 0))
	db_fact(&b, n, .Comment_Inline, "// slash line", tape.fact_spelling(2, 0))
	db_fact(&b, n, .Comment, "/* block */", tape.fact_spelling(2, 2))
	db_fact(&b, n, .Comment, "<!-- xml -->", tape.fact_spelling(4, 3))
	db_fact(&b, n, .Comment, "xy", tape.fact_spelling(4, 4)) // degenerate markers > span length
	doc := db_doc(&b)

	body, is_line := write.comment_body(&doc, doc.facts[0])
	testing.expect(t, is_line && string(body) == " hash line")
	body, is_line = write.comment_body(&doc, doc.facts[1])
	testing.expect(t, is_line && string(body) == " slash line")
	body, is_line = write.comment_body(&doc, doc.facts[2])
	testing.expect(t, !is_line && string(body) == " block ")
	body, is_line = write.comment_body(&doc, doc.facts[3])
	testing.expect(t, !is_line && string(body) == " xml ")
	body, is_line = write.comment_body(&doc, doc.facts[4])
	testing.expect(t, !is_line && len(body) == 0)
}

@(test)
typed_error_mapping :: proc(t: ^testing.T) {
	testkit.deadline(t)

	testing.expect_value(t, write.typed_error(nil), nil)
	testing.expect_value(t, write.typed_error(runtime.Allocator_Error.Out_Of_Memory), write.Error(runtime.Allocator_Error.Out_Of_Memory))
	testing.expect_value(t, write.typed_error(runtime.Allocator_Error.Mode_Not_Implemented), write.Error(runtime.Allocator_Error.Mode_Not_Implemented))
	testing.expect_value(t, write.typed_error(tape.Bad_Option{"time"}), write.Error(tape.Bad_Option{"time"}))
	testing.expect_value(t, write.typed_error(tape.Fault{at = 3, kind = .Bad_Char}), write.Error(write.Refused{0, .Malformed}))
	testing.expect_value(t, write.typed_error(tape.Exceeded{at = 0, kind = .Depth}), write.Error(write.Refused{0, .Malformed}))
	testing.expect_value(t, write.typed_error(tape.Piece_Gap{keep = 1, at = 2, from = 3, to = 4}), write.Error(write.Refused{0, .Malformed}))
}

// `group_doc_subtree` (via `write.to_buffer` on `.Group` documents with repeated sibling keys) must remap
// `Markup_Ext.scopes`/`uris` and `Html_Ext.ends` to the grouped node/fact indices rather than aliasing `doc.ext`,
// and release its owned `Doc_Ext` cleanly on both success and OOM.
@(test)
group_doc_subtree_remaps_markup_and_html_ext :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `Markup_Ext` with shifted scopes, reordered non-adjacent sibling scopes, and decoded `Markup_Ext.uris`.
	// Layout mirrors:
	//   <root>
	//     <x>1</x><x>2</x><x>3</x>
	//     <box xmlns:p="urn:outer~n1">
	//       <p:item>a</p:item>
	//       <p:mid xmlns:p="urn:inner">m</p:mid>
	//       <p:item>b</p:item>
	//     </box>
	//   </root>
	{
		group_fmt := MOCK_TEXT_FMT
		group_fmt.dups = .Group
		group_fmt.facts = {.Attribute, .Namespace}

		b: Doc_Builder
		db_init(&b, &group_fmt)
		defer db_destroy(&b)

		doc_root := db_open(&b, .Object)
		db_scalar(&b, .String, "root", .Key)
		root_el := db_open(&b, .Object)
		// 3 repeated `<x>` siblings (6 nodes -> grouped into 5 nodes: key, Array, 1, 2, 3), shifting `<box>` down by 1!
		db_scalar(&b, .String, "x", .Key); db_scalar(&b, .String, "1")
		db_scalar(&b, .String, "x", .Key); db_scalar(&b, .String, "2")
		db_scalar(&b, .String, "x", .Key); db_scalar(&b, .String, "3")
		db_scalar(&b, .String, "box", .Key)
		box_el := db_open(&b, .Object)
		// Fact 0: decoded `xmlns:p="urn:outer~n1"` on `box_el` (value decoded via `Markup_Ext.uris` -> `"urn:outer\n1"`).
		db_fact(&b, box_el, .Attribute, `xmlns:p="urn:outer~n1"`, 7)
		b.facts[len(b.facts) - 1].marks = {.Decodes}
		db_scalar(&b, .String, "p:item", .Key)
		db_scalar(&b, .String, "a")
		db_scalar(&b, .String, "p:mid", .Key)
		mid_el := db_scalar(&b, .String, "m")
		// Fact 1: `xmlns:p="urn:inner"` on `mid_el` (will reorder AFTER both grouped `<p:item>` elements!).
		db_fact(&b, mid_el, .Attribute, `xmlns:p="urn:inner"`, 7)
		db_scalar(&b, .String, "p:item", .Key)
		db_scalar(&b, .String, "b")
		db_close(&b, box_el, 3)
		db_close(&b, root_el, 4)
		db_close(&b, doc_root, 1)

		doc := db_doc(&b)
		doc.present = {.Attribute, .Namespace}
		uri_bytes := transmute([]u8)string("urn:outer\n1")
		scopes := [2]tape.Markup_Scope{
			{node = box_el, end = tape.node_after(&doc, box_el), parent = tape.NO_SCOPE},
			{node = mid_el, end = tape.node_after(&doc, mid_el), parent = 0},
		}
		uris := [1]tape.Markup_Uri{
			{fact = 0, lo = 0, n = u32(len(uri_bytes))},
		}
		ext, eerr := tape.ext_make(tape.Doc_Ext{
			format = tape.Markup_Ext{
				scopes   = scopes[:],
				uris     = uris[:],
				uri_text = uri_bytes,
				whole    = true,
			},
		}, context.allocator)
		testing.expect_value(t, eerr, nil)
		defer free(ext, context.allocator)
		doc.ext = ext

		inspect_ns :: proc(out: ^write.Out, d: ^tape.Document, _: u8, _: write.Options, _: runtime.Allocator) -> (tape.Facts, write.Error) {
			r := tape.Reader{doc = d}
			root_v, _ := tape.member(r, tape.ROOT, "root")
			box_v, _ := tape.member(r, root_v, "box")
			items_arr, _ := tape.member(r, box_v, "p:item")
			item0, _ := tape.element(r, items_arr, 0)
			item1, _ := tape.element(r, items_arr, 1)
			mid_v, _ := tape.member(r, box_v, "p:mid")

			u0, p0 := tape.namespace(d, item0)
			u1, p1 := tape.namespace(d, item1)
			um, pm := tape.namespace(d, mid_v)
			if p0 != .Found || p1 != .Found || pm != .Found {
				return {}, write.Refused{0, .Malformed}
			}
			// Verify `Markup_Ext.scopes` has exact remapped nodes, sorted ascending, with valid parent links.
			m, ok := d.ext.format.(tape.Markup_Ext)
			if !ok || !m.whole || len(m.scopes) != 2 || m.scopes[0].node != box_v || m.scopes[0].parent != tape.NO_SCOPE ||
				m.scopes[1].node != mid_v || m.scopes[1].parent != 0 {
				return {}, write.Refused{0, .Malformed}
			}
			write.put(out, transmute([]u8)u0)
			write.put_byte(out, '|')
			write.put(out, transmute([]u8)u1)
			write.put_byte(out, '|')
			write.put(out, transmute([]u8)um)
			return {}, nil
		}

		got, dropped, err := write.to_buffer(&doc, 0, {}, context.allocator, inspect_ns)
		testing.expect_value(t, err, nil)
		testing.expect_value(t, dropped, tape.Facts{})
		defer delete(got)
		testing.expect_value(t, string(got), "urn:outer\n1|urn:outer\n1|urn:inner")

		// Original `doc.ext` scopes must remain completely untouched.
		orig_m := doc.ext.format.(tape.Markup_Ext)
		testing.expect_value(t, orig_m.scopes[0].node, box_el)
		testing.expect_value(t, orig_m.scopes[1].node, mid_el)

		// Progressive OOM sweep across `to_buffer` (including `remap_grouped_ext`) must never leak.
		Sweep :: struct { d: ^tape.Document, fn: proc(out: ^write.Out, doc: ^tape.Document, spec: u8, opts: write.Options, allocator: runtime.Allocator) -> (tape.Facts, write.Error) }
		sw_ctx := Sweep{&doc, inspect_ns}
		sw := testkit.sweep_failures(proc(data: rawptr, a: runtime.Allocator) {
			s := (^Sweep)(data)
			if oom_out, _, oom_err := write.to_buffer(s.d, 0, {}, a, s.fn); oom_err == nil {
				delete(oom_out, a)
			}
		}, &sw_ctx)
		testing.expect_value(t, sw.bad, 0)

		// Clipping an enclosing ancestor scope (`root_el`) sets `whole = false` and reports `.Not_Loaded`, not `.Missing`.
		enc_scopes := [1]tape.Markup_Scope{{node = root_el, end = tape.node_after(&doc, root_el), parent = tape.NO_SCOPE}}
		enc_ext, enc_err := tape.ext_make({format = tape.Markup_Ext{scopes = enc_scopes[:], whole = true}}, context.allocator)
		testing.expect_value(t, enc_err, nil)
		defer free(enc_ext, context.allocator)
		doc.ext = enc_ext
		inspect_clipped :: proc(out: ^write.Out, d: ^tape.Document, _: u8, _: write.Options, _: runtime.Allocator) -> (tape.Facts, write.Error) {
			r := tape.Reader{doc = d}
			items_arr, _ := tape.member(r, tape.ROOT, "p:item")
			item0, _ := tape.element(r, items_arr, 0)
			m, ok := d.ext.format.(tape.Markup_Ext)
			u, p := tape.namespace(d, item0)
			return {}, nil if ok && !m.whole && u == "" && p == .Not_Loaded else write.Refused{0, .Malformed}
		}
		sub_out, _, sub_err := write.to_buffer(&doc, 0, {node = box_el}, context.allocator, inspect_clipped)
		testing.expect_value(t, sub_err, nil)
		delete(sub_out)
	}

	// 2. `Html_Ext.ends` remapping when repeated sibling elements shift later container node indices.
	{
		html_fmt := MOCK_TEXT_FMT
		html_fmt.dups = .Group

		b: Doc_Builder
		db_init(&b, &html_fmt)
		defer db_destroy(&b)

		doc_root := db_open(&b, .Object)
		db_scalar(&b, .String, "x", .Key); db_scalar(&b, .String, "1")
		db_scalar(&b, .String, "x", .Key); db_scalar(&b, .String, "2")
		db_scalar(&b, .String, "x", .Key); db_scalar(&b, .String, "3")
		db_scalar(&b, .String, "div", .Key)
		div_el := db_open(&b, .Object)
		db_scalar(&b, .String, "p", .Key); db_scalar(&b, .String, "hi")
		db_close(&b, div_el, 1)
		db_close(&b, doc_root, 4)

		doc := db_doc(&b)
		ends := [2]tape.Html_End{
			{node = doc_root, end = 999},
			{node = div_el, end = 555},
		}
		ext, eerr := tape.ext_make(tape.Doc_Ext{format = tape.Html_Ext{ends = ends[:], infer = true}}, context.allocator)
		testing.expect_value(t, eerr, nil)
		defer free(ext, context.allocator)
		doc.ext = ext

		inspect_html :: proc(out: ^write.Out, d: ^tape.Document, _: u8, _: write.Options, _: runtime.Allocator) -> (tape.Facts, write.Error) {
			div_v, p := tape.member(tape.Reader{doc = d}, tape.ROOT, "div")
			if p != .Found {
				return {}, write.Refused{0, .Malformed}
			}
			he, ok := d.ext.format.(tape.Html_Ext)
			if !ok || !he.infer || len(he.ends) != 2 ||
				he.ends[0].node != tape.ROOT || he.ends[0].end != 999 ||
				he.ends[1].node != div_v || he.ends[1].end != 555 {
				return {}, write.Refused{0, .Malformed}
			}
			write.put(out, transmute([]u8)string("ok"))
			return {}, nil
		}

		got, _, err := write.to_buffer(&doc, 0, {}, context.allocator, inspect_html)
		testing.expect_value(t, err, nil)
		defer delete(got)
		testing.expect_value(t, string(got), "ok")
		testing.expect_value(t, doc.ext.format.(tape.Html_Ext).ends[1].node, div_el)
	}
}

@(test)
fast_out_stack_oom_sticky_err_grow_and_inline_buf :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `fast_start` with `stack_buf` defaults `oom_scratch` to `stack_buf` so OOM never returns a nil write pointer.
	{
		stack_buf: [write.ROOM_MAX]u8
		f: write.Fast_Out
		_, serr := write.fast_start(&f, nil, mem.nil_allocator(), {}, stack_buf = stack_buf[:])
		testing.expect_value(t, serr, nil)
		defer write.fast_drop(&f)
		testing.expect(t, f.oom_scratch == &stack_buf[0])

		buf, p, limit := write.fast_buf_state(&f, 64)
		testing.expect(t, buf == &stack_buf[0] && p == &stack_buf[0] && limit == &stack_buf[len(stack_buf) - 64])
		nb, np, nl := write.fast_grow(&f, buf, buf[len(stack_buf) - 8:], 64, 64)
		testing.expect(t, write.fast_has_err(&f))
		testing.expect(t, nb == &stack_buf[0] && np == &stack_buf[0] && nl == &stack_buf[0])
		_, ferr := write.fast_finish(&f)
		testing.expect_value(t, ferr, write.Error(runtime.Allocator_Error.Out_Of_Memory))
		testing.expect(t, f.oom_scratch == nil)
	}

	// 2. Sticky error preservation in `fast_spill_to_heap`: a failed spill followed by a smaller spill must NOT wipe `f.out.err`.
	{
		fail := testkit.Failing{backing = context.allocator, fail_at = 0}
		fa := testkit.failing_allocator(&fail)
		stack_buf: [128]u8
		f: write.Fast_Out
		_, serr := write.fast_start(&f, nil, fa, {}, stack_buf = stack_buf[:])
		testing.expect_value(t, serr, nil)
		defer write.fast_drop(&f)
		f.out.cursor = 64
		// First spill fails on alloc #0 -> sets sticky `.Out_Of_Memory`, keeps `on_stack = true`, resets cursor = 0.
		testing.expect(t, !write.fast_spill_to_heap(&f, 8192))
		testing.expect_value(t, f.out.err, write.Error(runtime.Allocator_Error.Out_Of_Memory))
		// `out.size < slop` returns `(oom, oom, oom)` instead of `out.buf`.
		b_small, p_small, l_small := write.fast_buf_state(&f, 256)
		testing.expect(t, b_small == &stack_buf[0] && p_small == &stack_buf[0] && l_small == &stack_buf[0])
		// Second spill (when allocator would now succeed on alloc #1!) must refuse and keep `f.out.err` intact.
		testing.expect(t, !write.fast_spill_to_heap(&f, 1))
		testing.expect_value(t, f.out.err, write.Error(runtime.Allocator_Error.Out_Of_Memory))
		testing.expect(t, f.on_stack)
		_, ferr := write.fast_finish(&f)
		testing.expect_value(t, ferr, write.Error(runtime.Allocator_Error.Out_Of_Memory))
		// `fast_resync_room` spills when `on_stack` and `slop > len(stack_buf)`.
		f2: write.Fast_Out
		_, serr2 := write.fast_start(&f2, nil, context.allocator, {}, stack_buf = stack_buf[:])
		testing.expect_value(t, serr2, nil)
		defer write.fast_drop(&f2)
		_, rp, rl, _ := write.fast_resync_room(&f2, 256)
		testing.expect(t, !f2.on_stack && uintptr(rp) <= uintptr(rl) && f2.out.size >= 256)
	}

	// 2b. `fast_finish` with an explicit error drops heap/stack storage and clears `oom_scratch`.
	{
		oom: [64]u8
		f: write.Fast_Out
		_, serr := write.fast_start(&f, &oom[0], context.allocator, {})
		testing.expect_value(t, serr, nil)
		txt, ferr := write.fast_finish(&f, write.Error(tape.Bad_Option{"test"}))
		testing.expect(t, txt == nil && f.oom_scratch == nil && f.out.buf == nil)
		testing.expect_value(t, ferr, write.Error(tape.Bad_Option{"test"}))
	}

	// 3. `fast_grow` with `need > ROOM_MAX` (both buffer and sink mode) and `need < slop`.
	{
		oom: [64]u8
		f: write.Fast_Out
		_, serr := write.fast_start(&f, &oom[0], context.allocator, {})
		testing.expect_value(t, serr, nil)
		defer write.fast_drop(&f)
		buf, p, _ := write.fast_buf_state(&f, 64)
		// `need > ROOM_MAX` in buffer mode grows directly without hitting `ROOM_MAX` assert.
		nb, np, nl := write.fast_grow(&f, buf, p, write.ROOM_MAX + 512, 64)
		testing.expect(t, !write.fast_has_err(&f))
		testing.expect(t, uintptr(np) <= uintptr(nl) && f.out.size >= write.ROOM_MAX + 512)
		// `need < slop` still ensures `slop` bytes ahead of `p` (`p <= limit`).
		nb, np, nl = write.fast_grow(&f, nb, nb[f.out.size - 16:], 8, 64)
		testing.expect(t, !write.fast_has_err(&f))
		testing.expect(t, uintptr(np) <= uintptr(nl))
		write.fast_sync_cursor(&f, nb, np)
	}
	{
		sink: Buf_Sink
		buf_sink_init(&sink)
		defer buf_sink_destroy(&sink)
		oom: [64]u8
		f: write.Fast_Out
		_, serr := write.fast_start(&f, &oom[0], context.allocator, buf_sink_writer(&sink))
		testing.expect_value(t, serr, nil)
		defer write.fast_drop(&f)
		buf, p, _ := write.fast_buf_state(&f, 64)
		p[0], p[1] = 'o', 'k'
		// Request `> ROOM_MAX` and `<= SINK_BYTES` when buffer nearly full -> flushes sink cleanly.
		nb, np, nl := write.fast_grow(&f, buf, buf[write.SINK_BYTES - 16:], write.ROOM_MAX + 256, 64)
		testing.expect(t, !write.fast_has_err(&f))
		testing.expect(t, uintptr(np) <= uintptr(nl) && np == nb)
		testing.expect_value(t, len(sink.data), write.SINK_BYTES - 16)
		// Request `> SINK_BYTES` in sink mode fails cleanly with `.Out_Of_Memory`.
		_, _, _ = write.fast_grow(&f, nb, np, write.SINK_BYTES + 1, 64)
		testing.expect_value(t, f.out.err, write.Error(runtime.Allocator_Error.Out_Of_Memory))
	}

	// 4. `fast_buf_grow` returns `(oom, oom, oom)` when resize fails while retaining old `out.buf`.
	{
		fail := testkit.Failing{backing = context.allocator, fail_at = 1}
		fa := testkit.failing_allocator(&fail)
		oom: [64]u8
		f: write.Fast_Out
		_, serr := write.fast_start(&f, &oom[0], fa, {})
		testing.expect_value(t, serr, nil)
		defer write.fast_drop(&f)
		gb, gp, gl := write.fast_buf_grow(&f.out, &oom[0], f.out.buf, f.out.buf[f.out.size - 1:], 64)
		testing.expect(t, f.out.buf != nil && f.out.err != nil && gb == &oom[0] && gp == &oom[0] && gl == &oom[0])
	}
}

@(test)
check_options_rejects_invalid_framing :: proc(t: ^testing.T) {
	testkit.deadline(t)
	testing.expect_value(t, write.check_options(0, 0, {framing = write.Record_Framing(99)}, {.Framing}), write.Error(tape.Bad_Option{"framing"}))
	testing.expect_value(t, write.check_options(0, 0, {framing = .Lines, indent = 2}, {.Framing, .Indent}), write.Error(tape.Bad_Option{"framing"}))
	testing.expect_value(t, write.check_options(0, 0, {framing = .Lines}, {.Framing}), nil)
}

@(private = "file")
expect_collect_table_rows :: proc(t: ^testing.T, build_doc: proc(b: ^Doc_Builder) -> write.Error, loc := #caller_location) {
	b: Doc_Builder
	db_init(&b)
	defer db_destroy(&b)
	want_err := build_doc(&b)
	doc := db_doc(&b)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	rows, err := write.collect_table_rows(&doc, tape.ROOT, mem.tracking_allocator(&track))
	testing.expect_value(t, err, want_err, loc = loc)
	if want_err != nil {
		testing.expect(t, rows == nil, loc = loc)
	} else {
		testing.expect_value(t, len(rows), 1, loc = loc)
		testing.expect_value(t, rows[0], tape.ROOT, loc = loc)
		delete(rows)
	}
	testing.expect_value(t, len(track.allocation_map), 0, loc = loc)
	testing.expect_value(t, len(track.bad_free_array), 0, loc = loc)
}

@(test)
collect_table_rows_no_leak_and_partial_object_refused :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Non-table scalar root returns `.Not_A_Table` with zero leaks.
	expect_collect_table_rows(t, proc(b: ^Doc_Builder) -> write.Error {
		db_scalar(b, .Number, "42")
		return write.Refused{tape.ROOT, .Not_A_Table}
	})
	// 2. Array with a non-object element returns `.Not_A_Table` pointing at that element with zero leaks.
	expect_collect_table_rows(t, proc(b: ^Doc_Builder) -> write.Error {
		arr := db_open(b, .Array)
		o := db_open(b, .Object)
		db_close(b, o, 0)
		bad_elem := db_scalar(b, .Number, "1")
		db_close(b, arr, 2)
		return write.Refused{bad_elem, .Not_A_Table}
	})
	// 3. Partial array root with unloaded elements returns `.Partial` with zero leaks.
	expect_collect_table_rows(t, proc(b: ^Doc_Builder) -> write.Error {
		arr := db_open(b, .Array, extra_spelling = tape.CONTAINER_PARTIAL)
		db_close(b, arr, 1)
		return write.Refused{tape.ROOT, .Partial}
	})
	// 4. Partial single-object root returns `.Partial` with zero leaks.
	expect_collect_table_rows(t, proc(b: ^Doc_Builder) -> write.Error {
		obj := db_open(b, .Object, extra_spelling = tape.CONTAINER_PARTIAL)
		db_close(b, obj, 0)
		return write.Refused{tape.ROOT, .Partial}
	})
	// 5. Valid single-object root returns `[ROOT]` and frees cleanly.
	expect_collect_table_rows(t, proc(b: ^Doc_Builder) -> write.Error {
		obj := db_open(b, .Object)
		db_scalar(b, .String, "k", .Key)
		db_scalar(b, .Number, "1")
		db_close(b, obj, 1)
		return nil
	})
	// 6. Short-returning resize in `collect_table_rows` returns `.Out_Of_Memory` without OOB/leak.
	b: Doc_Builder
	db_init(&b)
	defer db_destroy(&b)
	arr := db_open(&b, .Array)
	for _ in 0 ..< 2 {
		o := db_open(&b, .Object)
		db_close(&b, o, 0)
	}
	db_close(&b, arr, 2)
	doc := db_doc(&b)
	sa := testkit.Short_Resize_Alloc{backing = context.allocator, mode = .One_Short, short_at = 1, sticky = true, include_resize = true}
	rows, rerr := write.collect_table_rows(&doc, tape.ROOT, testkit.short_resize_allocator(&sa), hint = 1)
	testing.expect(t, rows == nil && rerr == write.Error(runtime.Allocator_Error.Out_Of_Memory))
}
