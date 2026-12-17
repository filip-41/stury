package engine_tests

import "core:strings"
import "core:testing"
import "stury:engine"
import "stury:formats/dsv"
import "stury:formats/json"
import "stury:testkit"

@(private = "file")
Captured_Span :: struct {
	text:       string,
	had_delim:  bool,
	start_line: i64,
	start_col:  i64,
}

@(private = "file")
destroy_captured :: proc(items: ^[dynamic]Captured_Span) {
	for it in items {
		delete(it.text)
	}
	delete(items^)
}

// Drives `engine.next_record_span` over `src` fed in fixed `chunk_size`-byte refills.
@(private = "file")
run_spans_chunked :: proc(
	t: ^testing.T,
	src: []u8,
	chunk_size: int,
	kind: engine.Stream_Frame_Kind,
	spec: engine.Spec,
	opts: engine.Frame_Options,
	max_buf_seen: ^int = nil,
) -> [dynamic]Captured_Span {
	out := make([dynamic]Captured_Span)
	buf := make([dynamic]u8)
	defer delete(buf)

	st: engine.Record_Framer
	pos := 0
	iters := 0
	for {
		iters += 1
		testing.expect(t, iters <= len(src) * 4 + 64, "span framing loop must make progress")
		if iters > len(src) * 4 + 64 {
			break
		}
		eof := pos >= len(src)
		fr := engine.next_record_span(buf[:], eof, kind, spec, opts, &st)
		if max_buf_seen != nil && len(buf) > max_buf_seen^ {
			max_buf_seen^ = len(buf)
		}
		switch fr.status {
		case .Ready:
			testing.expect(t, fr.lo >= 0 && fr.lo <= fr.hi && fr.hi <= len(buf), "valid span bounds")
			testing.expect(t, fr.consume > 0 && fr.consume <= len(buf), "positive consume on Ready")
			append(&out, Captured_Span{
				text       = strings.clone(string(buf[fr.lo:fr.hi])),
				had_delim  = fr.had_delim,
				start_line = fr.start_line,
				start_col  = fr.start_col,
			})
			remove_range(&buf, 0, fr.consume)
		case .Need_More:
			testing.expect(t, !eof, "Need_More must not be returned at EOF")
			testing.expect(t, fr.consume >= 0 && fr.consume <= len(buf), "valid consume on Need_More")
			if fr.consume > 0 {
				remove_range(&buf, 0, fr.consume)
			}
			n := min(chunk_size, len(src) - pos)
			if n > 0 {
				append(&buf, ..src[pos:pos + n])
				pos += n
			}
		case .Eof:
			testing.expect(t, eof, "Eof must only be returned at EOF")
			if fr.consume > 0 {
				remove_range(&buf, 0, fr.consume)
			}
			testing.expect_value(t, len(buf), 0)
			return out
		}
	}
	return out
}

// Drives `engine.next_record_batch` over `src` fed in fixed `chunk_size`-byte refills.
@(private = "file")
run_batches_chunked :: proc(
	t: ^testing.T,
	src: []u8,
	chunk_size: int,
	target: int,
	kind: engine.Stream_Frame_Kind,
	spec: engine.Spec,
	opts: engine.Frame_Options,
	max_buf_seen: ^int = nil,
) -> [dynamic]Captured_Span {
	out := make([dynamic]Captured_Span)
	buf := make([dynamic]u8)
	defer delete(buf)

	st: engine.Record_Framer
	pos := 0
	iters := 0
	for {
		iters += 1
		testing.expect(t, iters <= len(src) * 4 + 64, "batch framing loop must make progress")
		if iters > len(src) * 4 + 64 {
			break
		}
		eof := pos >= len(src)
		fr := engine.next_record_batch(buf[:], eof, target, kind, spec, opts, &st)
		if max_buf_seen != nil && len(buf) > max_buf_seen^ {
			max_buf_seen^ = len(buf)
		}
		switch fr.status {
		case .Ready:
			testing.expect(t, fr.lo >= 0 && fr.lo <= fr.hi && fr.hi == fr.consume && fr.consume > 0 && fr.consume <= len(buf), "valid batch bounds")
			if kind != .Json_Values {
				testing.expect_value(t, fr.lo, 0)
			}
			append(&out, Captured_Span{
				text       = strings.clone(string(buf[fr.lo:fr.hi])),
				had_delim  = fr.had_delim,
				start_line = fr.start_line,
				start_col  = fr.start_col,
			})
			remove_range(&buf, 0, fr.consume)
		case .Need_More:
			testing.expect(t, !eof, "Need_More must not be returned at EOF")
			testing.expect(t, fr.consume >= 0 && fr.consume <= len(buf), "valid consume on Need_More")
			if fr.consume > 0 {
				remove_range(&buf, 0, fr.consume)
			}
			n := min(chunk_size, len(src) - pos)
			if n > 0 {
				append(&buf, ..src[pos:pos + n])
				pos += n
			}
		case .Eof:
			testing.expect(t, eof, "Eof must only be returned at EOF")
			if fr.consume > 0 {
				remove_range(&buf, 0, fr.consume)
			}
			testing.expect_value(t, len(buf), 0)
			return out
		}
	}
	return out
}

@(test)
stream_frame_kind_matrix :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Case :: struct {
		id:      engine.Format_Id,
		fr:      engine.Framing,
		is_pipe: bool,
		want:    engine.Stream_Frame_Kind,
	}
	cases := [?]Case{
		// Strict JSON
		{.Json, .Single, true, .Json_Values},
		{.Json, .Single, false, .None},
		{.Json, .Lines, true, .Lines},
		{.Json, .Lines, false, .Lines},
		{.Json, .Seq, true, .Seq},
		{.Json, .Seq, false, .Seq},
		{.Json, .Concatenated, true, .None},
		{.Json, .Elements, true, .None},
		{.Json, .Members, true, .None},
		// JSONC / JSON5
		{.Jsonc, .Single, true, .None},
		{.Jsonc, .Lines, true, .Lines},
		{.Jsonc, .Lines, false, .Lines},
		{.Jsonc, .Seq, true, .Seq},
		{.Json5, .Single, true, .None},
		{.Json5, .Lines, false, .Lines},
		{.Json5, .Seq, false, .Seq},
		// CSV / TSV / Plain
		{.Csv, .Lines, true, .Dsv_Lines},
		{.Csv, .Single, true, .Dsv_Lines},
		{.Csv, .Lines, false, .None},
		{.Csv, .Single, false, .None},
		{.Csv, .Seq, true, .None},
		{.Tsv, .Lines, true, .Dsv_Lines},
		{.Tsv, .Single, true, .Dsv_Lines},
		{.Tsv, .Lines, false, .None},
		{.Plain, .Lines, true, .Dsv_Lines},
		{.Plain, .Single, true, .Dsv_Lines},
		{.Plain, .Lines, false, .None},
		// Non-stream-framed formats
		{.Parquet, .Elements, true, .None},
		{.Parquet, .Single, true, .None},
		{.Arrow, .Elements, true, .None},
		{.Yaml, .Single, true, .None},
		{.Yaml, .Concatenated, true, .None},
		{.Toml_1_1, .Single, true, .None},
		{.Xml, .Single, true, .None},
		{.Cbor, .Concatenated, true, .None},
		{.Msgpack, .Concatenated, true, .None},
	}
	for tc in cases {
		e, ok := engine.entry_of_id(tc.id)
		testing.expect(t, ok, "entry_of_id")
		got := engine.stream_frame_kind(e, tc.fr, tc.is_pipe)
		testing.expectf(t, got == tc.want, "id=%v fr=%v pipe=%v: got %v want %v", tc.id, tc.fr, tc.is_pipe, got, tc.want)
	}
}

@(test)
stream_frame_lines_span_and_batch :: proc(t: ^testing.T) {
	testkit.deadline(t)

	chunks := [?]int{1, 2, 7, 64, 4096}
	// LF, CRLF, empty lines, oversized line, EOF without trailing LF (and trailing CR without LF).
	input := "{\"a\":1}\n{\"b\":2}\r\n\n\r\n" +
		"{\"long\":\"0123456789abcdef0123456789abcdef0123456789abcdef\"}\n" +
		"{\"tail\":true}\r"
	Want :: struct {
		text:      string,
		had_delim: bool,
		line:      i64,
	}
	wants := [?]Want{
		{`{"a":1}`, true, 0},
		{`{"b":2}`, true, 1},
		{"", true, 2},
		{"", true, 3},
		{`{"long":"0123456789abcdef0123456789abcdef0123456789abcdef"}`, true, 4},
		{"{\"tail\":true}\r", false, 5},
	}

	for cs in chunks {
		got := run_spans_chunked(t, transmute([]u8)input, cs, .Lines, json.Spec.Json, {})
		defer destroy_captured(&got)
		testing.expect_value(t, len(got), len(wants))
		for w, i in wants {
			if i >= len(got) { break }
			testing.expectf(t, got[i].text == w.text, "cs=%d i=%d got=%q want=%q", cs, i, got[i].text, w.text)
			testing.expectf(t, got[i].had_delim == w.had_delim, "cs=%d i=%d had_delim", cs, i)
			testing.expectf(t, got[i].start_line == w.line, "cs=%d i=%d start_line=%d want=%d", cs, i, got[i].start_line, w.line)
		}
	}

	// Empty input -> immediate Eof.
	empty := run_spans_chunked(t, nil, 7, .Lines, json.Spec.Json, {})
	defer destroy_captured(&empty)
	testing.expect_value(t, len(empty), 0)

	// Batching across small targets (forcing oversized-line forward scan) and chunk sizes.
	targets := [?]int{1, 8, 24, 128}
	for cs in chunks {
		for tgt in targets {
			batches := run_batches_chunked(t, transmute([]u8)input, cs, tgt, .Lines, json.Spec.Json, {})
			defer destroy_captured(&batches)
			sb := strings.builder_make()
			defer strings.builder_destroy(&sb)
			for b, idx in batches {
				strings.write_string(&sb, b.text)
				if idx + 1 < len(batches) {
					testing.expectf(t, len(b.text) > 0 && b.text[len(b.text) - 1] == '\n', "cs=%d tgt=%d batch %d must end with LF: %q", cs, tgt, idx, b.text)
				}
			}
			testing.expect_value(t, strings.to_string(sb), input)
		}
	}
}

@(test)
stream_frame_seq_span_and_batch :: proc(t: ^testing.T) {
	testkit.deadline(t)

	chunks := [?]int{1, 2, 7, 64, 4096}

	// Leading RS, duplicate RS runs, trailing RS at EOF, and leading non-RS bytes.
	{
		input := "\x1e{\"a\":1}\n\x1e\x1e\x1e{\"b\":2}\n\x1e\x1e"
		for cs in chunks {
			got := run_spans_chunked(t, transmute([]u8)input, cs, .Seq, json.Spec.Json, {})
			defer destroy_captured(&got)
			testing.expect_value(t, len(got), 2)
			if len(got) == 2 {
				testing.expect_value(t, got[0].text, "{\"a\":1}\n")
				testing.expect_value(t, got[0].had_delim, true)
				testing.expect_value(t, got[1].text, "{\"b\":2}\n")
				testing.expect_value(t, got[1].had_delim, true)
			}
		}
	}

	// Non-RS prefix followed by RS-framed record.
	{
		input := "bad\n\x1e{\"ok\":true}\n"
		for cs in chunks {
			got := run_spans_chunked(t, transmute([]u8)input, cs, .Seq, json.Spec.Json, {})
			defer destroy_captured(&got)
			testing.expect_value(t, len(got), 2)
			if len(got) == 2 {
				testing.expect_value(t, got[0].text, "bad\n")
				testing.expect_value(t, got[0].had_delim, false)
				testing.expect_value(t, got[1].text, "{\"ok\":true}\n")
				testing.expect_value(t, got[1].had_delim, true)
			}
		}
	}

	// RS flood across 64 KiB refill boundary: redundant 0x1e bytes are consumed on Need_More
	// while preserving one 0x1e so `had_delim` stays true.
	{
		flood := make([dynamic]u8, 0, 70000)
		defer delete(flood)
		for _ in 0 ..< 66000 {
			append(&flood, 0x1e)
		}
		append(&flood, `{"ok":1}`)
		max_seen := 0
		got := run_spans_chunked(t, flood[:], 4096, .Seq, json.Spec.Json, {}, &max_seen)
		defer destroy_captured(&got)
		testing.expect_value(t, len(got), 1)
		if len(got) == 1 {
			testing.expect_value(t, got[0].text, `{"ok":1}`)
			testing.expect_value(t, got[0].had_delim, true)
		}
		testing.expectf(t, max_seen <= 4097 + 16, "RS flood should stay bounded, saw %d", max_seen)
	}

	// Batching: never splits at index 0; every non-first batch begins with 0x1e; concatenates identically.
	{
		input := "\x1e{\"a\":1}\n\x1e{\"long\":\"0123456789abcdef0123456789\"}\n\x1e{\"c\":3}\n"
		targets := [?]int{1, 4, 16, 64}
		for cs in chunks {
			for tgt in targets {
				batches := run_batches_chunked(t, transmute([]u8)input, cs, tgt, .Seq, json.Spec.Json, {})
				defer destroy_captured(&batches)
				sb := strings.builder_make()
				defer strings.builder_destroy(&sb)
				for b, idx in batches {
					strings.write_string(&sb, b.text)
					if idx > 0 {
						testing.expectf(t, len(b.text) > 0 && b.text[0] == 0x1e, "cs=%d tgt=%d batch %d must start with 0x1e: %q", cs, tgt, idx, b.text)
					}
				}
				testing.expect_value(t, strings.to_string(sb), input)
			}
		}
	}
}

@(test)
stream_frame_json_values_span_and_batch :: proc(t: ^testing.T) {
	testkit.deadline(t)

	chunks := [?]int{1, 2, 7, 64, 4096}

	// Line/column tracking across whitespace, primitives, containers, strings, and invalid tokens.
	{
		input := "1 2 xyz\n  [1] bad"
		Want :: struct {
			text:      string,
			line, col: i64,
		}
		wants := [?]Want{
			{"1", 0, 0},
			{"2", 0, 2},
			{"xyz", 0, 4},
			{"[1]", 1, 2},
			{"bad", 1, 6},
		}
		for cs in chunks {
			got := run_spans_chunked(t, transmute([]u8)input, cs, .Json_Values, json.Spec.Json, {})
			defer destroy_captured(&got)
			testing.expect_value(t, len(got), len(wants))
			for w, i in wants {
				if i >= len(got) { break }
				testing.expectf(t, got[i].text == w.text, "cs=%d i=%d got=%q want=%q", cs, i, got[i].text, w.text)
				testing.expectf(t, got[i].start_line == w.line && got[i].start_col == w.col, "cs=%d i=%d pos=(%d,%d) want=(%d,%d)", cs, i, got[i].start_line, got[i].start_col, w.line, w.col)
				testing.expect(t, got[i].had_delim, "Json_Values had_delim")
			}
		}
	}

	// Nested containers, escaped quotes/backslashes, primitives terminated by `{`/`[`/`"`/whitespace,
	// stray structural bytes, and truncated EOF value.
	{
		input := "  {\"a\":[1,\"x\\\"\\\\}\"]}\n\"hi\\\\\\\"\"\t123{\"b\":2}true[3]null\"s\"}\n{\"trunc\":"
		wants := [?]string{
			`{"a":[1,"x\"\\}"]}`,
			`"hi\\\""`,
			"123",
			`{"b":2}`,
			"true",
			"[3]",
			"null",
			`"s"`,
			"}",
			`{"trunc":`,
		}
		for cs in chunks {
			got := run_spans_chunked(t, transmute([]u8)input, cs, .Json_Values, json.Spec.Json, {})
			defer destroy_captured(&got)
			testing.expect_value(t, len(got), len(wants))
			for w, i in wants {
				if i >= len(got) { break }
				testing.expectf(t, got[i].text == w, "cs=%d i=%d got=%q want=%q", cs, i, got[i].text, w)
			}
		}
	}

	// Whitespace flood must be consumed on Need_More so memory stays bounded.
	{
		flood := make([dynamic]u8, 0, 20000)
		defer delete(flood)
		for i in 0 ..< 16384 {
			append(&flood, '\n' if (i % 64 == 63) else ' ')
		}
		append(&flood, `{"after":true}`)
		for _ in 0 ..< 1024 {
			append(&flood, ' ')
		}
		max_seen := 0
		got := run_spans_chunked(t, flood[:], 64, .Json_Values, json.Spec.Json, {}, &max_seen)
		defer destroy_captured(&got)
		testing.expect_value(t, len(got), 1)
		if len(got) == 1 {
			testing.expect_value(t, got[0].text, `{"after":true}`)
			testing.expect_value(t, got[0].start_line, i64(256))
			testing.expect_value(t, got[0].start_col, i64(0))
		}
		testing.expectf(t, max_seen <= 128, "whitespace flood should stay bounded, saw %d", max_seen)
	}

	// Batching `.Json_Values`: re-splitting every batch with `next_record_span` yields the exact
	// same sequence of values across all chunk sizes and targets.
	{
		input := "  123 {\"a\":[1,\"x\\\"y\"]}\n\"hello\"\ttrue[4,5]null  "
		expected := [?]string{"123", `{"a":[1,"x\"y"]}`, `"hello"`, "true", "[4,5]", "null"}
		targets := [?]int{1, 5, 16, 64}
		for cs in chunks {
			for tgt in targets {
				batches := run_batches_chunked(t, transmute([]u8)input, cs, tgt, .Json_Values, json.Spec.Json, {})
				defer destroy_captured(&batches)
				all := make([dynamic]string)
				defer {
					for s in all { delete(s) }
					delete(all)
				}
				for b in batches {
					sub := run_spans_chunked(t, transmute([]u8)b.text, 4096, .Json_Values, json.Spec.Json, {})
					defer destroy_captured(&sub)
					for item in sub {
						append(&all, strings.clone(item.text))
					}
				}
				testing.expectf(t, len(all) == len(expected), "cs=%d tgt=%d count=%d want=%d", cs, tgt, len(all), len(expected))
				for w, i in expected {
					if i >= len(all) { break }
					testing.expectf(t, all[i] == w, "cs=%d tgt=%d i=%d got=%q want=%q", cs, tgt, i, all[i], w)
				}
			}
		}
	}

	// Leading whitespace `"  \n"` before `.Json_Values` batch: `buf[fr.lo]` and `fr.start_line`/`fr.start_col`
	// must agree across both EOF single-shot and non-EOF multi-batch paths.
	{
		st: engine.Record_Framer
		src := transmute([]u8)string("  \n123")
		fr := engine.next_record_batch(src, true, 64, .Json_Values, json.Spec.Json, {}, &st)
		testing.expect_value(t, fr.status, engine.Frame_Status.Ready)
		testing.expect_value(t, fr.lo, 3)
		testing.expect_value(t, string(src[fr.lo:fr.hi]), "123")
		testing.expect_value(t, fr.start_line, i64(1))
		testing.expect_value(t, fr.start_col, i64(0))

		for cs in chunks {
			for tgt in ([?]int{1, 6, 16}) {
				batches := run_batches_chunked(t, transmute([]u8)string("  \n123 456\n  {\"a\":1}"), cs, tgt, .Json_Values, json.Spec.Json, {})
				defer destroy_captured(&batches)
				testing.expect(t, len(batches) >= 1, "expected at least one batch")
				if len(batches) >= 1 {
					testing.expect(t, strings.has_prefix(batches[0].text, "123"), batches[0].text)
					testing.expectf(t, batches[0].start_line == 1 && batches[0].start_col == 0, "cs=%d tgt=%d pos=(%d,%d)", cs, tgt, batches[0].start_line, batches[0].start_col)
				}
			}
		}
	}
}

@(test)
stream_frame_dsv_csv_and_tsv :: proc(t: ^testing.T) {
	testkit.deadline(t)

	chunks := [?]int{1, 2, 7, 64, 4096}

	// CSV: multiline quoted fields, `""\n` inside quotes AND `"""\n` ending a quoted field,
	// `#` comment lines with stray quotes, `#` inside quoted continuation, CRLF, and EOF without LF.
	{
		input := "a,b\r\n" +
			"# comment with \"odd quote\n" +
			"\"line1\n#not a comment\",x\n" +
			"\"a\"\"\nb\",y\n" +
			"\"end\"\"\"\n" +
			"\"tail\",z"
		wants := [?]string{
			"a,b\r\n",
			"# comment with \"odd quote\n",
			"\"line1\n#not a comment\",x\n",
			"\"a\"\"\nb\",y\n",
			"\"end\"\"\"\n",
			"\"tail\",z",
		}
		want_lines := [?]i64{0, 1, 2, 4, 6, 7}

		for lazy in ([?]bool{false, true}) {
			opts := engine.Frame_Options{comment = '#', lazy_quotes = lazy}
			for cs in chunks {
				got := run_spans_chunked(t, transmute([]u8)input, cs, .Dsv_Lines, dsv.Spec.Csv, opts)
				defer destroy_captured(&got)
				testing.expectf(t, len(got) == len(wants), "lazy=%v cs=%d len=%d want=%d", lazy, cs, len(got), len(wants))
				for w, i in wants {
					if i >= len(got) { break }
					testing.expectf(t, got[i].text == w, "lazy=%v cs=%d i=%d got=%q want=%q", lazy, cs, i, got[i].text, w)
					testing.expectf(t, got[i].start_line == want_lines[i], "lazy=%v cs=%d i=%d line=%d want=%d", lazy, cs, i, got[i].start_line, want_lines[i])
					testing.expect(t, got[i].had_delim, "Dsv_Lines had_delim")
				}
			}

			// CSV batching must only cut on clean unquoted row boundaries across all targets & chunk sizes.
			for cs in chunks {
				for tgt in ([?]int{1, 5, 16, 64}) {
					batches := run_batches_chunked(t, transmute([]u8)input, cs, tgt, .Dsv_Lines, dsv.Spec.Csv, opts)
					defer destroy_captured(&batches)
					sb := strings.builder_make()
					defer strings.builder_destroy(&sb)
					rows := make([dynamic]string)
					defer {
						for s in rows { delete(s) }
						delete(rows)
					}
					for b in batches {
						strings.write_string(&sb, b.text)
						sub := run_spans_chunked(t, transmute([]u8)b.text, 4096, .Dsv_Lines, dsv.Spec.Csv, opts)
						defer destroy_captured(&sub)
						for r in sub {
							append(&rows, strings.clone(r.text))
						}
					}
					testing.expect_value(t, strings.to_string(sb), input)
					testing.expectf(t, len(rows) == len(wants), "batch lazy=%v cs=%d tgt=%d rows=%d want=%d", lazy, cs, tgt, len(rows), len(wants))
					for w, i in wants {
						if i >= len(rows) { break }
						testing.expectf(t, rows[i] == w, "batch lazy=%v cs=%d tgt=%d i=%d got=%q want=%q", lazy, cs, tgt, i, rows[i], w)
					}
				}
			}
		}
	}

	// CSV with bare mid-field quote (`lazy_quotes = true`) and custom `;` delimiter.
	{
		input := "a;b\n5\" pipe;\"q;1\nq2\"\nnext;row\n"
		wants := [?]string{"a;b\n", "5\" pipe;\"q;1\nq2\"\n", "next;row\n"}
		opts := engine.Frame_Options{delim = ';', lazy_quotes = true}
		for cs in chunks {
			got := run_spans_chunked(t, transmute([]u8)input, cs, .Dsv_Lines, dsv.Spec.Csv, opts)
			defer destroy_captured(&got)
			testing.expect_value(t, len(got), len(wants))
			for w, i in wants {
				if i >= len(got) { break }
				testing.expectf(t, got[i].text == w, "cs=%d i=%d got=%q want=%q", cs, i, got[i].text, w)
			}
		}
	}

	// TSV and Plain: quotes are literal text, so every `\n` ends a row (fast SIMD path).
	{
		input := "k\tv\n\"unclosed\t1\nnext\t2\nlast"
		wants := [?]string{"k\tv\n", "\"unclosed\t1\n", "next\t2\n", "last"}
		for sp in ([?]dsv.Spec{.Tsv, .Plain}) {
			for cs in chunks {
				got := run_spans_chunked(t, transmute([]u8)input, cs, .Dsv_Lines, sp, {})
				defer destroy_captured(&got)
				testing.expect_value(t, len(got), len(wants))
				for w, i in wants {
					if i >= len(got) { break }
					testing.expectf(t, got[i].text == w, "spec=%v cs=%d i=%d got=%q want=%q", sp, cs, i, got[i].text, w)
				}
				batches := run_batches_chunked(t, transmute([]u8)input, cs, 8, .Dsv_Lines, sp, {})
				defer destroy_captured(&batches)
				sb := strings.builder_make()
				defer strings.builder_destroy(&sb)
				for b, idx in batches {
					strings.write_string(&sb, b.text)
					if idx + 1 < len(batches) {
						testing.expect(t, len(b.text) > 0 && b.text[len(b.text) - 1] == '\n', "TSV/Plain batch ends at LF")
					}
				}
				testing.expect_value(t, strings.to_string(sb), input)
			}
		}
	}
}
