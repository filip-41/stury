package dsv_tests

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:math"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "stury:formats/dsv"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import "stury:testkit"

// Delimited text writers: marshal, token/record writer, header/batch streaming, and writer laws.

@(private = "file")
Row :: struct {
	id:   int,
	name: string `csv:"who"`,
}

@(test)
rows_marshal_under_one_header :: proc(t: ^testing.T) {
	testkit.deadline(t)
	rows := []Row{{1, "a,b"}, {2, "c"}}
	text, err := dsv.marshal(&rows)
	defer delete(text)
	testing.expectf(t, err == nil && string(text) == "id,who\n1,\"a,b\"\n2,c\n", "%v\n%s", err, text)
	tsv, terr := dsv.marshal(&rows, .Tsv)
	defer delete(tsv)
	testing.expectf(t, terr == nil && string(tsv) == "id\twho\n1\ta,b\n2\tc\n", "%v\n%s", terr, tsv)
}

@(test)
marshal_lines_error_aborts_without_leak_or_flush :: proc(t: ^testing.T) {
	testkit.deadline(t)
	Bad :: struct {
		x: f64,
	}
	bad := Bad{x = math.nan_f64()}
	text, err := dsv.marshal(&bad, .Csv, {framing = .Lines})
	testing.expect(t, err != nil)
	testing.expect(t, text == nil)

	sb: strings.Builder
	strings.builder_init(&sb)
	defer strings.builder_destroy(&sb)
	serr := dsv.marshal_to(strings.to_writer(&sb), &bad, .Csv, {framing = .Lines})
	testing.expect(t, serr != nil)
	testing.expect_value(t, strings.builder_len(sb), 0)
}

@(test)
tokens_write_the_table_of_a_document :: proc(t: ^testing.T) {
	testkit.deadline(t)
	w: dsv.Writer
	testing.expect(t, dsv.writer_start(&w, .Csv, {grow_header = true}) == nil)
	for step in ([?]struct {
		kind: write.Token_Kind,
		text: string,
	}{{.Array, ""}, {.Object, ""}, {.Key, "a"}, {.Number, "1"}, {.Key, "b"}, {.String, "x,y"}, {.Close, ""}, {.Object, ""}, {.Key, "b"}, {.Null, ""}, {.Key, "c"}, {.True, ""}, {.Close, ""}, {.Close, ""}}) {
		testing.expect(t, dsv.token(&w, step.kind, step.text) == nil)
	}
	text, err := dsv.writer_end(&w)
	defer delete(text)
	testing.expectf(t, err == nil && string(text) == "a,b,c\n1,\"x,y\",\n,,true\n", "%v\n%s", err, text)
}

@(test)
records_write_rows_under_one_header :: proc(t: ^testing.T) {
	testkit.deadline(t)
	w: dsv.Writer
	testing.expect(t, dsv.writer_start(&w, .Tsv, {framing = .Lines, grow_header = true}) == nil)
	for src in ([?]string{`{"a":1,"b":"x"}`, `{"a":2,"b":"y\tz"}`, `{"b":"w","c":3}`}) {
		doc, err := json.build(transmute([]u8)src)
		defer json.destroy(&doc)
		testing.expect(t, err == nil && dsv.put(&w, &doc) == nil)
	}
	text, err := dsv.writer_end(&w)
	defer delete(text)
	testing.expectf(t, err == nil && string(text) == "a\tb\tc\n1\tx\t\n2\ty\\tz\t\n\tw\t3\n", "%v\n%s", err, text)
}

@(test)
a_malformed_sequence_is_refused :: proc(t: ^testing.T) {
	testkit.deadline(t)
	w: dsv.Writer
	testing.expect(t, dsv.writer_start(&w) == nil)
	testing.expect(t, dsv.token(&w, .Close) != nil)
	testing.expect(t, dsv.token(&w, .Array) == nil)
	_, err := dsv.writer_end(&w)
	refused, ok := err.(write.Refused)
	testing.expect(t, ok && refused.why == .Malformed)
}

@(test)
rows_are_written_under_the_first_rows_keys :: proc(t: ^testing.T) {
	testkit.deadline(t)
	w: dsv.Writer
	testing.expect(t, dsv.writer_start(&w, .Csv, {framing = .Lines}) == nil)
	for src in ([?]string{`{"a":1,"b":"x"}`, `{"b":"y"}`, `{"b":"w","a":3}`, `{"a":1,"c":2}`}) {
		doc, err := json.build(transmute([]u8)src)
		defer json.destroy(&doc)
		testing.expect(t, err == nil && dsv.put(&w, &doc) == nil)
	}
	// A key the header lacks has no column, which the end of the writer refuses.
	text, err := dsv.writer_end(&w)
	defer delete(text)
	refused, ok := err.(dsv.Refused)
	testing.expectf(t, ok && refused.why == .Row_Keys && refused.node == 13, "%v %q", err, text)
}

@(test)
a_header_given_heads_the_rows :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for header, k in ([?][]string{{"b", "a"}, {"a", "b"}}) {
		w: dsv.Writer
		testing.expect(t, dsv.writer_start(&w, .Csv, {header = header}) == nil)
		for step in ([?]struct {
			kind: dsv.Token_Kind,
			text: string,
		}{{.Array, ""}, {.Object, ""}, {.Key, "a"}, {.Number, "1"}, {.Key, "b"}, {.String, "x"}, {.Close, ""}, {.Object, ""}, {.Key, "a"}, {.Number, "2"}, {.Close, ""}, {.Close, ""}}) {
			testing.expect(t, dsv.token(&w, step.kind, step.text) == nil)
		}
		text, err := dsv.writer_end(&w)
		defer delete(text)
		want := [?]string{"b,a\nx,1\n,2\n", "a,b\n1,x\n2,\n"}
		testing.expectf(t, err == nil && string(text) == want[k], "%d: %v %q", k, err, text)
	}
	// A header with no row is the header's line.
	w: dsv.Writer
	testing.expect(t, dsv.writer_start(&w, .Csv, {header = {"a", "b"}}) == nil)
	testing.expect(t, dsv.token(&w, .Array) == nil && dsv.token(&w, .Close) == nil)
	text, err := dsv.writer_end(&w)
	defer delete(text)
	testing.expectf(t, err == nil && string(text) == "a,b\n", "%v %q", err, text)
	testing.expect(t, dsv.writer_start(&w, .Csv, {header = {"a", "a"}}) == dsv.Bad_Option{"header"})
	testing.expect(t, dsv.writer_start(&w, .Csv, {grow_header = true, header = {"a"}}) == dsv.Bad_Option{"header"})
}

@(test)
lines_framing_handles_array_rows_and_empty_streams :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Empty `.Lines` stream with no header yields empty text (not Malformed).
	w: dsv.Writer
	testing.expect(t, dsv.writer_start(&w, .Csv, {framing = .Lines}) == nil)
	empty, eerr := dsv.writer_end(&w)
	defer delete(empty)
	testing.expectf(t, eerr == nil && len(empty) == 0, "empty lines: %v %q", eerr, empty)

	// Empty `.Lines` stream with explicit header yields just the header line.
	testing.expect(t, dsv.writer_start(&w, .Csv, {framing = .Lines, header = {"x", "y"}}) == nil)
	hdr_only, herr := dsv.writer_end(&w)
	defer delete(hdr_only)
	testing.expectf(t, herr == nil && string(hdr_only) == "x,y\n", "header lines: %v %q", herr, hdr_only)

	// `.Lines` with array rows (`no_header = true`) must NOT strip the first array as `rows_root`.
	testing.expect(t, dsv.writer_start(&w, .Csv, {framing = .Lines, format = dsv.Dsv_Options{no_header = true}}) == nil)
	for row in ([?]string{`[1,"a,b"]`, `[2,"c"]`}) {
		doc, derr := json.build(transmute([]u8)row)
		defer json.destroy(&doc)
		testing.expect(t, derr == nil && dsv.put(&w, &doc) == nil)
	}
	rows_out, rerr := dsv.writer_end(&w)
	defer delete(rows_out)
	testing.expectf(t, rerr == nil && string(rows_out) == "1,\"a,b\"\n2,c\n", "array lines: %v %q", rerr, rows_out)

	// Unsupported options on `dsv.write` are refused with `Bad_Option`.
	doc, _ := dsv.build(transmute([]u8)string("a\n1\n"))
	defer dsv.destroy(&doc)
	for bad in ([?]dsv.Write_Options{{indent = 2}, {tab = true}, {ascii = true}, {framing = .Lines}, {header = {"a"}}}) {
		_, _, err := dsv.write(&doc, .Csv, bad)
		_, is_bad := err.(dsv.Bad_Option)
		testing.expectf(t, is_bad, "expected Bad_Option for %v, got %v", bad, err)
	}
}

@(test)
rows_in_many_batches_are_the_table_of_the_document :: proc(t: ^testing.T) {
	testkit.deadline(t)
	text := strings.builder_make()
	defer strings.builder_destroy(&text)
	strings.write_string(&text, "[")
	for i in 0 ..< 100000 {
		if i > 0 {
			strings.write_string(&text, ",")
		}
		if i % 7 == 3 {
			fmt.sbprintf(&text, `{{"id":%d,"name":"n, %d"}}`, i, i)
		} else {
			fmt.sbprintf(&text, `{{"id":%d,"name":"n%d","tag":"t%d"}}`, i, i, i % 5)
		}
	}
	strings.write_string(&text, "]")
	doc, err := json.build(transmute([]u8)strings.to_string(text))
	defer json.destroy(&doc)
	testing.expect(t, err == nil)
	want, _, werr := dsv.write(&doc, .Csv)
	defer delete(want)
	testing.expect(t, werr == nil)
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	allocator := mem.tracking_allocator(&track)
	w: dsv.Writer
	testing.expect(t, dsv.writer_start(&w, .Csv, {}, {}, allocator) == nil)
	testing.expect(t, dsv.put(&w, &doc) == nil)
	got, gerr := dsv.writer_end(&w)
	testing.expectf(t, gerr == nil && string(got) == string(want), "%v", gerr)
	delete(got, allocator)
	// A sink holds no more than a batch of the rows, whichever their count.
	sink := strings.builder_make()
	defer strings.builder_destroy(&sink)
	track.peak_memory_allocated = 0
	testing.expect(t, dsv.writer_start(&w, .Csv, {}, strings.to_writer(&sink), allocator) == nil)
	testing.expect(t, dsv.put(&w, &doc) == nil)
	_, gerr = dsv.writer_end(&w)
	testing.expectf(t, gerr == nil && strings.to_string(sink) == string(want), "%v", gerr)
	testing.expectf(t, int(track.peak_memory_allocated) < len(want) / 4, "peak %d of %d bytes", track.peak_memory_allocated, len(want))
}

@(private = "file")
FIXTURES :: #directory + "../../../../bench/fixtures/"

@(private = "file")
SAMPLES := [?]string{
	"id,name\n1,x\n2,\"y,z\"\n",
	"a,b,c\n1,,3\n\"\",\"q\"\"r\",\"two\nlines\"\n",
	"\xEF\xBB\xBFid\n1\n",
	"a\n\n1\n",
	"x,y\n\"1\",2\n",
}

@(test)
samples_and_fixtures_write_and_read_back :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	texts := make([dynamic]string, context.temp_allocator)
	names := make([dynamic]string, context.temp_allocator)
	for s, i in SAMPLES {
		append(&texts, s)
		append(&names, fmt.tprintf("sample %d", i))
	}
	for name in ([?]string{"table.csv", "wide.csv", "table.tsv"}) {
		src, err := os.read_entire_file_from_path(strings.concatenate({FIXTURES, name}, context.temp_allocator), context.temp_allocator)
		if err == nil {
			append(&texts, string(src))
			append(&names, name)
		}
	}
	for text, i in texts {
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		for from in ([?]dsv.Spec{.Csv, .Tsv}) {
			doc, err := dsv.build(transmute([]u8)text, from, allocator = context.temp_allocator)
			if err != nil {
				continue
			}
			for to in ([?]dsv.Spec{.Csv, .Tsv}) {
				out, _, werr := dsv.write(&doc, to, allocator = context.temp_allocator)
				if werr != nil {
					continue
				}
				back, berr := dsv.build(out, to, allocator = context.temp_allocator)
				if berr != nil {
					testing.expectf(t, false, "%s from %v to %v: %v", names[i], from, to, berr)
					continue
				}
				testkit.values_agree(t, &doc, tape.ROOT, &back, tape.ROOT, {}, names[i])
			}
		}
	}
}

// The texts v1 writes of `[{"a":1,"b":"x,y"},{"a":2.5,"b":"q\"r"},{"a":true,"b":null}]` as `--to csv` and `--to tsv`, and
// of `[["a","b,c"],[1,null],[2.5,"q\"z"]]`, which has no keys to name a header.
@(test)
the_texts_are_v1s :: proc(t: ^testing.T) {
	testkit.deadline(t)
	objects, _ := json.build(transmute([]u8)string(`[{"a":1,"b":"x,y"},{"a":2.5,"b":"q\"r"},{"a":true,"b":null}]`))
	defer json.destroy(&objects)
	cells, _ := json.build(transmute([]u8)string(`[["a","b,c"],[1,null],[2.5,"q\"z"]]`))
	defer json.destroy(&cells)
	csv, _, _ := dsv.write(&objects, .Csv)
	defer delete(csv)
	testing.expectf(t, string(csv) == "a,b\n1,\"x,y\"\n2.5,\"q\"\"r\"\ntrue,\n", "%q", csv)
	tsv, _, _ := dsv.write(&objects, .Tsv)
	defer delete(tsv)
	testing.expectf(t, string(tsv) == "a\tb\n1\tx,y\n2.5\tq\"r\ntrue\t\n", "%q", tsv)
	rows, _, err := dsv.write(&cells, .Csv, {format = tape.Dsv_Options{no_header = true}})
	defer delete(rows)
	testing.expectf(t, err == nil && string(rows) == "a,\"b,c\"\n1,\n2.5,\"q\"\"z\"\n", "%v %q", err, rows)
	// The rows written as they come are the same text.
	w: dsv.Writer
	testing.expect(t, dsv.writer_start(&w, .Csv, {framing = .Lines}) == nil)
	for src in ([?]string{`{"a":1,"b":"x,y"}`, `{"a":2.5,"b":"q\"r"}`, `{"a":true,"b":null}`}) {
		doc, _ := json.build(transmute([]u8)src)
		defer json.destroy(&doc)
		testing.expect(t, dsv.put(&w, &doc) == nil)
	}
	streamed, serr := dsv.writer_end(&w)
	defer delete(streamed)
	testing.expectf(t, serr == nil && string(streamed) == string(csv), "%v %q", serr, streamed)
}

// Rows written into a sink that takes a few bytes at a time, across the batches the writer ends, are the text a buffer
// holds, whatever the size of a piece.
@(test)
rows_written_in_pieces_are_the_same_text :: proc(t: ^testing.T) {
	testkit.deadline(t)
	text := strings.builder_make()
	defer strings.builder_destroy(&text)
	for i in 0 ..< 3000 {
		fmt.sbprintf(&text, "%d,\"n, %d\",\n", i, i)
	}
	src := strings.concatenate({"id,name,note\n", strings.to_string(text)})
	defer delete(src)
	doc, err := dsv.build(transmute([]u8)src)
	defer dsv.destroy(&doc)
	testing.expect(t, err == nil)
	want, _, _ := dsv.write(&doc, .Tsv)
	defer delete(want)
	for limit in ([?]int{1, 5, 4097}) {
		c: testkit.Chunked
		defer testkit.chunked_destroy(&c)
		w: dsv.Writer
		testing.expect(t, dsv.writer_start(&w, .Tsv, {}, testkit.chunked_sink(&c, limit)) == nil)
		testing.expect(t, dsv.put(&w, &doc) == nil)
		_, werr := dsv.writer_end(&w)
		testing.expectf(t, werr == nil && string(c.taken[:]) == string(want), "pieces of %d: %v", limit, werr)
	}
}

@(test)
bare_quote_csv_writes_valid_quoted_csv :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := "a,b\nfoo\"bar,2\n"
	doc, err := dsv.build(transmute([]u8)src, .Csv, {tolerate = {.Bare_Quote}})
	defer dsv.destroy(&doc)
	testing.expect_value(t, err, nil)
	out, _, werr := dsv.write(&doc, .Csv)
	defer delete(out)
	testing.expectf(t, werr == nil && string(out) == "a,b\n\"foo\"\"bar\",2\n", "%v %q", werr, out)
	testing.expect_value(t, dsv.validate(out, .Csv), nil)
	back, berr := dsv.build(out, .Csv)
	defer dsv.destroy(&back)
	testing.expect_value(t, berr, nil)
	testkit.values_agree(t, &doc, tape.ROOT, &back, tape.ROOT, {}, "bare_quote")
}

@(test)
sorted_typed_first_cell_matching_comment_is_refused :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := "b,a\n2,10\n"
	d := dsv.Dsv_Options{infer = true, comment = '1'}
	doc, err := dsv.build(transmute([]u8)src, .Csv, {format = d})
	defer dsv.destroy(&doc)
	testing.expect_value(t, err, nil)
	out, _, werr := dsv.write(&doc, .Csv, {sort_keys = true})
	defer delete(out)
	r, refused := werr.(write.Refused)
	testing.expectf(t, refused && r.why == .No_Spelling, "expected No_Spelling refusal, got %v (%q)", werr, out)
}

@(test)
grow_header_lines_refusal_node_matches_streaming :: proc(t: ^testing.T) {
	testkit.deadline(t)
	run :: proc(grow: bool) -> write.Error {
		w: dsv.Writer
		if err := dsv.writer_start(&w, .Csv, {framing = .Lines, grow_header = grow}); err != nil {
			return err
		}
		for src in ([?]string{`{"a":1}`, `{"a":[2]}`}) {
			doc, _ := json.build(transmute([]u8)src)
			defer json.destroy(&doc)
			if err := dsv.put(&w, &doc); err != nil {
				dsv.writer_drop(&w)
				return err
			}
		}
		out, err := dsv.writer_end(&w)
		delete(out)
		return err
	}
	stream_err := run(false)
	grow_err := run(true)
	r_stream, ok_s := stream_err.(write.Refused)
	r_grow, ok_g := grow_err.(write.Refused)
	testing.expectf(t, ok_s && ok_g && r_stream == r_grow, "stream=%v grow=%v", stream_err, grow_err)
}

@(test)
stream_batch_boundary_scalars_to_cells_refuses_not_a_table :: proc(t: ^testing.T) {
	testkit.deadline(t)
	sink := strings.builder_make()
	defer strings.builder_destroy(&sink)
	w: dsv.Writer
	testing.expect_value(t, dsv.writer_start(&w, .Csv, {framing = .Lines}, strings.to_writer(&sink)), nil)
	// Exceed BATCH_NODES (8192) with scalar rows so batch 1 flushes with shape `.Scalars`.
	for _ in 0 ..< 8200 {
		testing.expect_value(t, dsv.token(&w, .Number, "1"), nil)
	}
	testing.expect_value(t, dsv.token(&w, .Array), nil)
	testing.expect_value(t, dsv.token(&w, .Number, "1"), nil)
	testing.expect_value(t, dsv.token(&w, .Number, "2"), nil)
	testing.expect_value(t, dsv.token(&w, .Close), nil)
	_, err := dsv.writer_end(&w)
	r, refused := err.(write.Refused)
	testing.expectf(t, refused && r.why == .Not_A_Table, "expected Refused{.Not_A_Table}, got %v", err)
}

@(test)
invalid_utf8_explicit_header_is_bad_option :: proc(t: ^testing.T) {
	testkit.deadline(t)
	w: dsv.Writer
	raw := [2]u8{'a', 0xFF}
	bad := string(raw[:])
	testing.expect_value(t, dsv.writer_start(&w, .Csv, {header = {"ok", bad}}), dsv.Write_Error(tape.Bad_Option{"header"}))
	testing.expect_value(t, dsv.writer_start(&w, .Csv, {header = {"ok", bad}, sort_keys = true}), dsv.Write_Error(tape.Bad_Option{"header"}))
}

@(test)
sort_keys_reports_dropped_comment_on_last_row_value :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := "[{\"b\": 1, \"a\":\n// val\n2}]"
	doc, err := json.build(transmute([]u8)src, .Jsonc)
	defer json.destroy(&doc)
	testing.expect_value(t, err, nil)
	out, dropped, werr := dsv.write(&doc, .Csv, {sort_keys = true, format = dsv.Dsv_Options{comment = '#'}})
	defer delete(out)
	testing.expectf(t, werr == nil && string(out) == "a,b\n2,1\n" && dropped == {.Comment}, "out=%q dropped=%v err=%v", out, dropped, werr)
}

@(test)
direct_marshal_options_and_edge_cases :: proc(t: ^testing.T) {
	testkit.deadline(t)
	Kind :: enum { Alpha, Beta }
	Rec :: struct {
		z_text: string,
		a_num:  i64,
		flag:   bool,
		opt:    Maybe(i32),
		kind:   Kind,
		skip:   int `csv:"-"`,
	}
	rows := []Rec{
		{z_text = "hi, \"world\"\nline", a_num = -42, flag = true, opt = 7, kind = .Alpha, skip = 999},
		{z_text = "", a_num = 0, flag = false, opt = nil, kind = .Beta, skip = 888},
		{z_text = "true", a_num = 123, flag = true, opt = -1, kind = .Alpha, skip = 777},
	}

	// Default CSV with zero `temp_allocator` allocations.
	temp_tracker: mem.Tracking_Allocator
	mem.tracking_allocator_init(&temp_tracker, context.temp_allocator)
	defer mem.tracking_allocator_destroy(&temp_tracker)
	saved_temp := context.temp_allocator
	context.temp_allocator = mem.tracking_allocator(&temp_tracker)
	defer context.temp_allocator = saved_temp

	csv_out, cerr := dsv.marshal(&rows, .Csv)
	defer delete(csv_out)
	testing.expect_value(t, cerr, nil)
	testing.expect_value(t, string(csv_out), "z_text,a_num,flag,opt,kind\n\"hi, \"\"world\"\"\nline\",-42,true,7,Alpha\n\"\",0,false,,Beta\ntrue,123,true,-1,Alpha\n")
	testing.expect_value(t, len(temp_tracker.allocation_map), 0)

	// `sort_keys` + `crlf` + `infer` (quotes `"true"` so it stays string under `infer`).
	sorted_out, serr := dsv.marshal(&rows, .Csv, {sort_keys = true, format = dsv.Dsv_Options{crlf = true, infer = true}})
	defer delete(sorted_out)
	testing.expect_value(t, serr, nil)
	testing.expect_value(t, string(sorted_out), "a_num,flag,kind,opt,z_text\r\n-42,true,Alpha,7,\"hi, \"\"world\"\"\nline\"\r\n0,false,Beta,,\"\"\r\n123,true,Alpha,-1,\"true\"\r\n")

	// `no_header` + `.Tsv` escaping.
	tsv_rows := []Rec{{z_text = "a\tb\\c\nd", a_num = 1, flag = true, opt = nil, kind = .Beta}}
	tsv_out, terr := dsv.marshal(&tsv_rows, .Tsv, {format = dsv.Dsv_Options{no_header = true}})
	defer delete(tsv_out)
	testing.expect_value(t, terr, nil)
	testing.expect_value(t, string(tsv_out), "a\\tb\\\\c\\nd\t1\ttrue\t\tBeta\n")

	// Empty slice writes empty output (no header).
	empty: []Rec
	empty_out, eerr := dsv.marshal(&empty, .Csv)
	defer delete(empty_out)
	testing.expect_value(t, eerr, nil)
	testing.expect_value(t, len(empty_out), 0)

	// Single struct marshals one row with header.
	one := tsv_rows[0]
	one_out, oerr := dsv.marshal(&one, .Tsv)
	defer delete(one_out)
	testing.expect_value(t, oerr, nil)
	testing.expect_value(t, string(one_out), "z_text\ta_num\tflag\topt\tkind\na\\tb\\\\c\\nd\t1\ttrue\t\tBeta\n")

	// Invalid UTF-8 and TSV empty string are refused with `.No_Spelling`.
	bad_utf8_bytes := [2]u8{'x', 0xFF}
	bad_utf8 := []Rec{{z_text = string(bad_utf8_bytes[:]), a_num = 1}}
	_, uerr := dsv.marshal(&bad_utf8, .Csv)
	_, uref := uerr.(write.Refused)
	testing.expectf(t, uref, "expected Refused for invalid UTF-8, got %v", uerr)

	_, t_empty_err := dsv.marshal(&rows, .Tsv)
	_, tref := t_empty_err.(write.Refused)
	testing.expectf(t, tref, "expected Refused for empty string in TSV, got %v", t_empty_err)

	// OOM sweep across direct marshal (unsorted and sorted).
	Oom_Ctx :: struct {
		rows: []Rec,
		sort: bool,
	}
	run_oom :: proc(data: rawptr, a: runtime.Allocator) {
		cx := (^Oom_Ctx)(data)
		out, _ := dsv.marshal(&cx.rows, .Csv, {sort_keys = cx.sort}, allocator = a)
		delete(out, a)
	}
	for sort in ([]bool{false, true}) {
		cx := Oom_Ctx{rows = rows, sort = sort}
		s := testkit.sweep_failures(run_oom, &cx, 200)
		testing.expectf(t, s.bad == 0 && s.refused > 0, "sort=%v: bad=%d refused=%d", sort, s.bad, s.refused)
	}
}

@(test)
array_rows_write_without_no_header_and_variable_width :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Fixed-width and variable-width array rows write to CSV and TSV without requiring `no_header`.
	{
		doc, derr := json.build(transmute([]u8)string(`[[1,"a,b"],[2,"c"]]`))
		defer json.destroy(&doc)
		testing.expect_value(t, derr, nil)

		csv_out, _, cerr := dsv.write(&doc, .Csv)
		defer delete(csv_out)
		testing.expect_value(t, cerr, nil)
		testing.expect_value(t, string(csv_out), "1,\"a,b\"\n2,c\n")

		tsv_out, _, terr := dsv.write(&doc, .Tsv)
		defer delete(tsv_out)
		testing.expect_value(t, terr, nil)
		testing.expect_value(t, string(tsv_out), "1\ta,b\n2\tc\n")
	}
	{
		doc, derr := json.build(transmute([]u8)string(`[[null,null],[1]]`))
		defer json.destroy(&doc)
		testing.expect_value(t, derr, nil)

		csv_out, _, cerr := dsv.write(&doc, .Csv)
		defer delete(csv_out)
		testing.expect_value(t, cerr, nil)
		testing.expect_value(t, string(csv_out), ",\n1\n")

		tsv_out, _, terr := dsv.write(&doc, .Tsv)
		defer delete(tsv_out)
		testing.expect_value(t, terr, nil)
		testing.expect_value(t, string(tsv_out), "\t\n1\n")
	}

	// Streaming `.Lines` writer accepts variable-width array rows without `no_header`.
	{
		w: dsv.Writer
		testing.expect_value(t, dsv.writer_start(&w, .Csv, {framing = .Lines}), nil)
		for row in ([?]string{`[1,"x"]`, `[2]`, `[null,null]`}) {
			doc, derr := json.build(transmute([]u8)row)
			defer json.destroy(&doc)
			testing.expect(t, derr == nil && dsv.put(&w, &doc) == nil)
		}
		out, werr := dsv.writer_end(&w)
		defer delete(out)
		testing.expect_value(t, werr, nil)
		testing.expect_value(t, string(out), "1,x\n2\n,\n")
	}

	// Empty array row, lone-null array row, nested container, and mixed object/array rows remain refused.
	for bad_case in ([?]struct {
		src: string,
		why: write.Refusal,
	}{
		{`[[]]`, .No_Spelling},
		{`[[null]]`, .No_Spelling},
		{`[[[1]]]`, .Not_A_Table},
		{`[[1,2],{"a":1}]`, .Not_A_Table},
		{`[{"a":1},[1]]`, .Not_A_Table},
	}) {
		doc, derr := json.build(transmute([]u8)bad_case.src)
		defer json.destroy(&doc)
		testing.expect_value(t, derr, nil)
		out, _, werr := dsv.write(&doc, .Csv)
		defer delete(out)
		ref, ok := werr.(write.Refused)
		testing.expectf(t, ok && ref.why == bad_case.why, "%s: got %v want %v", bad_case.src, werr, bad_case.why)
	}
}

@(test)
infer_write_requotes_typed_looking_strings :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := `[{"a":"1","b":"true","c":"-0","d":"1e2","e":"false","f":"ok"}]`
	doc, derr := json.build(transmute([]u8)src)
	defer json.destroy(&doc)
	testing.expect_value(t, derr, nil)

	infer_opts := dsv.Write_Options{format = dsv.Dsv_Options{infer = true}}
	csv_out, _, cerr := dsv.write(&doc, .Csv, infer_opts)
	defer delete(csv_out)
	testing.expect_value(t, cerr, nil)
	testing.expect_value(t, string(csv_out), "a,b,c,d,e,f\n\"1\",\"true\",\"-0\",\"1e2\",\"false\",ok\n")

	// Round-trip under `infer = true`: every cell must read back as `.String`.
	rt, rerr := dsv.build(csv_out, .Csv, {format = dsv.Dsv_Options{infer = true}})
	defer dsv.destroy(&rt)
	testing.expect_value(t, rerr, nil)
	r := tape.Reader{doc = &rt}
	row, rp := tape.element(r, tape.ROOT, 0)
	testing.expect_value(t, rp, tape.Presence.Found)
	for name in ([?]string{"a", "b", "c", "d", "e", "f"}) {
		cell, cp := tape.member(r, row, name)
		testing.expectf(t, cp == .Found && rt.nodes[cell].kind == .String, "col %s: p=%v kind=%v", name, cp, rt.nodes[cell].kind if cp == .Found else tape.Kind.Null)
	}

	// TSV cannot quote strings, so typed-looking strings under `infer = true` are refused.
	tsv_out, _, terr := dsv.write(&doc, .Tsv, infer_opts)
	defer delete(tsv_out)
	tref, tok := terr.(write.Refused)
	testing.expectf(t, tok && tref.why == .No_Spelling, "expected No_Spelling for TSV infer string, got %v", terr)

	// Streaming `.Lines` writer respects `infer = true` re-quoting as well.
	w: dsv.Writer
	testing.expect_value(t, dsv.writer_start(&w, .Csv, {framing = .Lines, format = dsv.Dsv_Options{infer = true}}), nil)
	row_doc, rderr := json.build(transmute([]u8)string(`{"k":"2","b":"false"}`))
	defer json.destroy(&row_doc)
	testing.expect(t, rderr == nil && dsv.put(&w, &row_doc) == nil)
	s_out, serr := dsv.writer_end(&w)
	defer delete(s_out)
	testing.expect_value(t, serr, nil)
	testing.expect_value(t, string(s_out), "k,b\n\"2\",\"false\"\n")
}

// Regression (P14): `dsv.write_to` with `crlf = true` must not dereference a nil room pointer on sink failure or OOM.
@(test)
crlf_write_failing_sink_and_nil_allocator :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Build a multi-row CSV larger than `write.SINK_BYTES` so `put_line_end` hits a sink flush failure cleanly.
	b := strings.builder_make(context.temp_allocator)
	defer free_all(context.temp_allocator)
	strings.write_string(&b, "a,b\n")
	for i in 0 ..< 8000 {
		fmt.sbprintf(&b, "%d,row_value_%05d\n", i, i)
	}
	doc, berr := dsv.build(transmute([]u8)strings.to_string(b), .Csv)
	defer dsv.destroy(&doc)
	testing.expect_value(t, berr, nil)

	fail_proc :: proc(stream_data: rawptr, mode: io.Stream_Mode, p: []u8, offset: i64, whence: io.Seek_From) -> (i64, io.Error) {
		if mode == .Write {
			return 0, .Short_Write
		}
		return 0, .Empty
	}
	failing_sink := io.Writer{procedure = fail_proc}
	_, werr := dsv.write_to(failing_sink, &doc, .Csv, {format = dsv.Dsv_Options{crlf = true}})
	testing.expect(t, werr != nil)

	// Zero / nil allocator on `write` with `sort_keys` and object rows must return an allocator error, not crash.
	jdoc, jerr := json.build(transmute([]u8)string(`[{"b":1,"a":2},{"a":3,"b":4}]`))
	defer json.destroy(&jdoc)
	testing.expect_value(t, jerr, nil)
	_, _, nerr := dsv.write(&jdoc, .Csv, {sort_keys = true, format = dsv.Dsv_Options{crlf = true}}, mem.nil_allocator())
	testing.expect(t, nerr != nil)
}
