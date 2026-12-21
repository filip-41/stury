package dsv_tests

import "base:runtime"
import "core:fmt"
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
put_doc :: proc(w: ^dsv.Writer, doc: ^tape.Document, node := tape.ROOT) -> dsv.Write_Error {
	return write.tokens_of(doc, node, w, dsv.token, context.allocator)
}

@(private = "file")
Row :: struct {
	id:   int,
	name: string `csv:"who"`,
}

@(test)
rows_marshal_and_lines_error_abort :: proc(t: ^testing.T) {
	testkit.deadline(t)
	rows := []Row{{1, "a,b"}, {2, "c"}}
	for c in ([?]struct { spec: dsv.Spec, want: string }{
		{.Csv, "id,who\n1,\"a,b\"\n2,c\n"},
		{.Tsv, "id\twho\n1\ta,b\n2\tc\n"},
	}) {
		text, err := dsv.marshal(&rows, c.spec)
		defer delete(text)
		testing.expectf(t, err == nil && string(text) == c.want, "%v: %v\n%s", c.spec, err, text)
	}

	// NaN under `.Lines` aborts without leak or flush.
	bad := struct{ x: f64 }{x = math.nan_f64()}
	text, err := dsv.marshal(&bad, .Csv, {framing = .Lines})
	testing.expect(t, err != nil && text == nil)
	sb: strings.Builder
	strings.builder_init(&sb)
	defer strings.builder_destroy(&sb)
	testing.expect(t, dsv.marshal_to(strings.to_writer(&sb), &bad, .Csv, {framing = .Lines}) != nil)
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
		defer tape.destroy(&doc)
		testing.expect(t, err == nil && put_doc(&w, &doc) == nil)
	}
	text, err := dsv.writer_end(&w)
	defer delete(text)
	testing.expectf(t, err == nil && string(text) == "a\tb\tc\n1\tx\t\n2\ty\\tz\t\n\tw\t3\n", "%v\n%s", err, text)
}

@(test)
writer_malformed_and_invalid_header_refusals :: proc(t: ^testing.T) {
	testkit.deadline(t)
	w: dsv.Writer
	testing.expect(t, dsv.writer_start(&w) == nil)
	testing.expect(t, dsv.token(&w, .Close) != nil)
	testing.expect(t, dsv.token(&w, .Array) == nil)
	_, err := dsv.writer_end(&w)
	refused, ok := err.(write.Refused)
	testing.expect(t, ok && refused.why == .Malformed)

	// Invalid UTF-8 explicit header is Bad_Option.
	raw := [2]u8{'a', 0xFF}
	bad := string(raw[:])
	testing.expect_value(t, dsv.writer_start(&w, .Csv, {header = {"ok", bad}}), dsv.Write_Error(tape.Bad_Option{"header"}))
	testing.expect_value(t, dsv.writer_start(&w, .Csv, {header = {"ok", bad}, sort_keys = true}), dsv.Write_Error(tape.Bad_Option{"header"}))
}

@(test)
rows_are_written_under_the_first_rows_keys :: proc(t: ^testing.T) {
	testkit.deadline(t)
	w: dsv.Writer
	testing.expect(t, dsv.writer_start(&w, .Csv, {framing = .Lines}) == nil)
	for src in ([?]string{`{"a":1,"b":"x"}`, `{"b":"y"}`, `{"b":"w","a":3}`, `{"a":1,"c":2}`}) {
		doc, err := json.build(transmute([]u8)src)
		defer tape.destroy(&doc)
		testing.expect(t, err == nil && put_doc(&w, &doc) == nil)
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
	testing.expect(t, dsv.writer_start(&w, .Csv, {header = {"a", "a"}}) == tape.Bad_Option{"header"})
	testing.expect(t, dsv.writer_start(&w, .Csv, {grow_header = true, header = {"a"}}) == tape.Bad_Option{"header"})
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
	testing.expect(t, dsv.writer_start(&w, .Csv, {framing = .Lines, format = tape.Dsv_Options{no_header = true}}) == nil)
	for row in ([?]string{`[1,"a,b"]`, `[2,"c"]`}) {
		doc, derr := json.build(transmute([]u8)row)
		defer tape.destroy(&doc)
		testing.expect(t, derr == nil && put_doc(&w, &doc) == nil)
	}
	rows_out, rerr := dsv.writer_end(&w)
	defer delete(rows_out)
	testing.expectf(t, rerr == nil && string(rows_out) == "1,\"a,b\"\n2,c\n", "array lines: %v %q", rerr, rows_out)

	// Unsupported options on `dsv.write` are refused with `Bad_Option`.
	doc, _ := dsv.build(transmute([]u8)string("a\n1\n"))
	defer tape.destroy(&doc)
	for bad in ([?]dsv.Write_Options{{indent = 2}, {tab = true}, {ascii = true}, {framing = .Lines}, {header = {"a"}}}) {
		_, _, err := dsv.write(&doc, .Csv, bad)
		_, is_bad := err.(tape.Bad_Option)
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
	defer tape.destroy(&doc)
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
	testing.expect(t, put_doc(&w, &doc) == nil)
	got, gerr := dsv.writer_end(&w)
	testing.expectf(t, gerr == nil && string(got) == string(want), "%v", gerr)
	delete(got, allocator)
	// A sink holds no more than a batch of the rows, whichever their count.
	sink := strings.builder_make()
	defer strings.builder_destroy(&sink)
	track.peak_memory_allocated = 0
	testing.expect(t, dsv.writer_start(&w, .Csv, {}, strings.to_writer(&sink), allocator) == nil)
	testing.expect(t, put_doc(&w, &doc) == nil)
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
	defer tape.destroy(&objects)
	cells, _ := json.build(transmute([]u8)string(`[["a","b,c"],[1,null],[2.5,"q\"z"]]`))
	defer tape.destroy(&cells)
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
		defer tape.destroy(&doc)
		testing.expect(t, put_doc(&w, &doc) == nil)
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
	doc, err := dsv.build(transmute([]u8)src, .Csv, {format = tape.Dsv_Options{infer = true}})
	defer tape.destroy(&doc)
	testing.expect(t, err == nil)
	want, _, _ := dsv.write(&doc, .Tsv)
	defer delete(want)
	for limit in ([?]int{1, 5, 4097}) {
		c: testkit.Chunked
		defer testkit.chunked_destroy(&c)
		w: dsv.Writer
		testing.expect(t, dsv.writer_start(&w, .Tsv, {}, testkit.chunked_sink(&c, limit)) == nil)
		testing.expect(t, put_doc(&w, &doc) == nil)
		_, werr := dsv.writer_end(&w)
		testing.expectf(t, werr == nil && string(c.taken[:]) == string(want), "pieces of %d: %v", limit, werr)
	}
}

@(test)
write_quoting_comment_and_sort_edge_cases :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// 1. Bare-quote CSV writes valid quoted CSV and round-trips.
	{
		doc, err := dsv.build(transmute([]u8)string("a,b\nfoo\"bar,2\n"), .Csv, {tolerate = {.Bare_Quote}})
		defer tape.destroy(&doc)
		testing.expect_value(t, err, nil)
		out, _, werr := dsv.write(&doc, .Csv)
		defer delete(out)
		testing.expectf(t, werr == nil && string(out) == "a,b\n\"foo\"\"bar\",2\n", "%v %q", werr, out)
		testing.expect_value(t, dsv.validate(out, .Csv), nil)
		back, berr := dsv.build(out, .Csv)
		defer tape.destroy(&back)
		testing.expect_value(t, berr, nil)
		testkit.values_agree(t, &doc, tape.ROOT, &back, tape.ROOT, {}, "bare_quote")
	}
	// 2. Sorted typed first cell matching comment char is refused with `.No_Spelling`.
	{
		doc, err := dsv.build(transmute([]u8)string("b,a\n2,10\n"), .Csv, {format = tape.Dsv_Options{infer = true, comment = '1'}})
		defer tape.destroy(&doc)
		testing.expect_value(t, err, nil)
		out, _, werr := dsv.write(&doc, .Csv, {sort_keys = true})
		defer delete(out)
		r, refused := werr.(write.Refused)
		testing.expectf(t, refused && r.why == .No_Spelling, "expected No_Spelling refusal, got %v (%q)", werr, out)
	}
	// 3. `sort_keys` reports dropped comment on last row value.
	{
		doc, err := json.build(transmute([]u8)string("[{\"b\": 1, \"a\":\n// val\n2}]"), .Jsonc)
		defer tape.destroy(&doc)
		testing.expect_value(t, err, nil)
		out, dropped, werr := dsv.write(&doc, .Csv, {sort_keys = true, format = tape.Dsv_Options{comment = '#'}})
		defer delete(out)
		testing.expectf(t, werr == nil && string(out) == "a,b\n2,1\n" && dropped == {.Comment}, "out=%q dropped=%v err=%v", out, dropped, werr)
	}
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
			defer tape.destroy(&doc)
			if err := put_doc(&w, &doc); err != nil {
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
	sorted_out, serr := dsv.marshal(&rows, .Csv, {sort_keys = true, format = tape.Dsv_Options{crlf = true, infer = true}})
	defer delete(sorted_out)
	testing.expect_value(t, serr, nil)
	testing.expect_value(t, string(sorted_out), "a_num,flag,kind,opt,z_text\r\n-42,true,Alpha,7,\"hi, \"\"world\"\"\nline\"\r\n0,false,Beta,,\"\"\r\n123,true,Alpha,-1,\"true\"\r\n")

	// `no_header` + `.Tsv` escaping.
	tsv_rows := []Rec{{z_text = "a\tb\\c\nd", a_num = 1, flag = true, opt = nil, kind = .Beta}}
	tsv_out, terr := dsv.marshal(&tsv_rows, .Tsv, {format = tape.Dsv_Options{no_header = true}})
	defer delete(tsv_out)
	testing.expect_value(t, terr, nil)
	testing.expect_value(t, string(tsv_out), "a\\tb\\\\c\\nd\t1\ttrue\t\tBeta\n")

	// Empty slice writes empty output (no header).
	empty: []Rec

	// Field name containing `omitempty` as a substring must stay on the flat fast path with an explicit plan.
	Sub_Omit :: struct { a: string `csv:"my_omitempty"` }
	so_plan, so_perr := dsv.plan_make([]Sub_Omit)
	testing.expect_value(t, so_perr, nil)
	defer dsv.plan_destroy(&so_plan)
	so_rows := []Sub_Omit{{a = "ok"}}
	so_out, so_err := dsv.marshal(&so_rows, .Csv, plan = &so_plan)
	defer delete(so_out)
	testing.expect(t, so_err == nil && string(so_out) == "my_omitempty\nok\n")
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
	for c in ([?]struct { src, want_csv, want_tsv: string }{
		{`[[1,"a,b"],[2,"c"]]`, "1,\"a,b\"\n2,c\n", "1\ta,b\n2\tc\n"},
		{`[[null,null],[1]]`, ",\n1\n", "\t\n1\n"},
	}) {
		doc, derr := json.build(transmute([]u8)c.src)
		defer tape.destroy(&doc)
		testing.expect_value(t, derr, nil)
		csv_out, _, cerr := dsv.write(&doc, .Csv)
		defer delete(csv_out)
		testing.expectf(t, cerr == nil && string(csv_out) == c.want_csv, "%s csv: %v %q", c.src, cerr, csv_out)
		tsv_out, _, terr := dsv.write(&doc, .Tsv)
		defer delete(tsv_out)
		testing.expectf(t, terr == nil && string(tsv_out) == c.want_tsv, "%s tsv: %v %q", c.src, terr, tsv_out)
	}

	// Streaming `.Lines` writer accepts variable-width array rows without `no_header`.
	{
		w: dsv.Writer
		testing.expect_value(t, dsv.writer_start(&w, .Csv, {framing = .Lines}), nil)
		for row in ([?]string{`[1,"x"]`, `[2]`, `[null,null]`}) {
			doc, derr := json.build(transmute([]u8)row)
			defer tape.destroy(&doc)
			testing.expect(t, derr == nil && put_doc(&w, &doc) == nil)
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
		defer tape.destroy(&doc)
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
	defer tape.destroy(&doc)
	testing.expect_value(t, derr, nil)

	infer_opts := dsv.Write_Options{format = tape.Dsv_Options{infer = true}}
	csv_out, _, cerr := dsv.write(&doc, .Csv, infer_opts)
	defer delete(csv_out)
	testing.expect_value(t, cerr, nil)
	testing.expect_value(t, string(csv_out), "a,b,c,d,e,f\n\"1\",\"true\",\"-0\",\"1e2\",\"false\",ok\n")

	// Round-trip under `infer = true`: every cell must read back as `.String`.
	rt, rerr := dsv.build(csv_out, .Csv, {format = tape.Dsv_Options{infer = true}})
	defer tape.destroy(&rt)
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
	testing.expect_value(t, dsv.writer_start(&w, .Csv, {framing = .Lines, format = tape.Dsv_Options{infer = true}}), nil)
	row_doc, rderr := json.build(transmute([]u8)string(`{"k":"2","b":"false"}`))
	defer tape.destroy(&row_doc)
	testing.expect(t, rderr == nil && put_doc(&w, &row_doc) == nil)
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
	defer tape.destroy(&doc)
	testing.expect_value(t, berr, nil)

	_, werr := dsv.write_to(testkit.eof_sink(), &doc, .Csv, {format = tape.Dsv_Options{crlf = true}})
	testing.expect(t, werr != nil)

	// Zero / nil allocator on `write` with `sort_keys` and object rows must return an allocator error, not crash.
	jdoc, jerr := json.build(transmute([]u8)string(`[{"b":1,"a":2},{"a":3,"b":4}]`))
	defer tape.destroy(&jdoc)
	testing.expect_value(t, jerr, nil)
	_, _, nerr := dsv.write(&jdoc, .Csv, {sort_keys = true, format = tape.Dsv_Options{crlf = true}}, mem.nil_allocator())
	testing.expect(t, nerr != nil)
}

// Round-trip `--infer` -> `--to csv` -> `--infer` preserves distinction between `null`, `""`,
// true booleans/numbers, and typed-looking strings (`"true"`, `"false"`, `"123"`, `"-0"`, `"1e2"`).
@(test)
infer_csv_roundtrip_null_empty_bool_number_and_quoted_strings :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	cols := []string{"nul", "emp", "bt", "st", "bf", "sf", "ni", "si", "nf", "sn", "se", "word"}
	expected_kinds := []tape.Kind{.Null, .String, .True, .String, .False, .String, .Number, .String, .Number, .String, .String, .String}
	expected_texts := []string{"", "", "true", "true", "false", "false", "42", "42", "-0.5", "-0", "1e2", "ok"}

	assert_row_roundtrip :: proc(t: ^testing.T, csv_bytes: []u8, cols: []string, kinds: []tape.Kind, texts: []string, label: string) {
		rt, rerr := dsv.build(csv_bytes, .Csv, {format = tape.Dsv_Options{infer = true}})
		defer tape.destroy(&rt)
		if !testing.expectf(t, rerr == nil, "%s build failed: %v\ncsv=%s", label, rerr, string(csv_bytes)) {
			return
		}
		r := tape.Reader{doc = &rt}
		row, rp := tape.element(r, tape.ROOT, 0)
		if !testing.expectf(t, rp == .Found, "%s row missing", label) {
			return
		}
		buf: [128]u8
		for col, i in cols {
			cell, cp := tape.member(r, row, col)
			if !testing.expectf(t, cp == .Found, "%s col %s missing", label, col) {
				continue
			}
			testing.expectf(t, rt.nodes[cell].kind == kinds[i], "%s col %s: got kind %v, want %v (csv=%q)", label, col, rt.nodes[cell].kind, kinds[i], string(csv_bytes))
			if kinds[i] == .String {
				txt, ok := tape.node_text(&rt, cell, buf[:])
				testing.expectf(t, ok && txt == texts[i], "%s col %s: got %q, want %q", label, col, txt, texts[i])
			}
		}
	}

	// 1. JSON array with typed + typed-looking strings + null + "" -> write CSV (infer) -> re-read CSV (infer).
	json_src := `[{"nul":null,"emp":"","bt":true,"st":"true","bf":false,"sf":"false","ni":42,"si":"42","nf":-0.5,"sn":"-0","se":"1e2","word":"ok"}]`
	jdoc, jerr := json.build(transmute([]u8)json_src)
	defer tape.destroy(&jdoc)
	testing.expect_value(t, jerr, nil)

	infer_out := dsv.Write_Options{format = tape.Dsv_Options{infer = true}}
	jcsv, _, jwerr := dsv.write(&jdoc, .Csv, infer_out)
	defer delete(jcsv)
	testing.expect_value(t, jwerr, nil)
	testing.expect_value(t, string(jcsv), "nul,emp,bt,st,bf,sf,ni,si,nf,sn,se,word\n,\"\",true,\"true\",false,\"false\",42,\"42\",-0.5,\"-0\",\"1e2\",ok\n")
	assert_row_roundtrip(t, jcsv, cols, expected_kinds, expected_texts, "json->csv(infer)")

	// 2. CSV built with `infer = true` -> written back with `infer = true` (verbatim, sorted, and CRLF) -> re-read with `infer = true`.
	csv_in := "nul,emp,bt,st,bf,sf,ni,si,nf,sn,se,word\n,\"\",true,\"true\",false,\"false\",42,\"42\",-0.5,\"-0\",\"1e2\",ok\n\"\",,false,\"false\",true,\"true\",0,\"0\",1,\"1\",\"2e3\",hi\n"
	cdoc, cerr := dsv.build(transmute([]u8)csv_in, .Csv, {format = tape.Dsv_Options{infer = true}})
	defer tape.destroy(&cdoc)
	testing.expect_value(t, cerr, nil)

	for tc in ([]struct {
		label: string,
		opts:  dsv.Write_Options,
	}{
		{"csv->csv(infer verbatim)", infer_out},
		{"csv->csv(infer crlf)", {format = tape.Dsv_Options{infer = true, crlf = true}}},
		{"csv->csv(infer sorted)", {sort_keys = true, format = tape.Dsv_Options{infer = true}}},
	}) {
		out, _, oerr := dsv.write(&cdoc, .Csv, tc.opts)
		defer delete(out)
		testing.expect_value(t, oerr, nil)
		assert_row_roundtrip(t, out, cols, expected_kinds, expected_texts, tc.label)

		// Also verify row 1 (quoted empty "" in col 0, null in col 1) round-trips accurately.
		rt2, rerr2 := dsv.build(out, .Csv, {format = tape.Dsv_Options{infer = true}})
		defer tape.destroy(&rt2)
		testing.expect_value(t, rerr2, nil)
		r2 := tape.Reader{doc = &rt2}
		row1, rp1 := tape.element(r2, tape.ROOT, 1)
		testing.expect_value(t, rp1, tape.Presence.Found)
		c_nul, _ := tape.member(r2, row1, "nul")
		c_emp, _ := tape.member(r2, row1, "emp")
		testing.expectf(t, rt2.nodes[c_nul].kind == .String, "%s row1 nul kind=%v", tc.label, rt2.nodes[c_nul].kind)
		testing.expectf(t, rt2.nodes[c_emp].kind == .Null, "%s row1 emp kind=%v", tc.label, rt2.nodes[c_emp].kind)
	}

	// 3. Streaming `.Lines` writer preserves `null` vs `""` and `"true"`/`"42"` under `infer = true`.
	w: dsv.Writer
	row_json := `{"nul":null,"emp":"","bt":true,"st":"true","bf":false,"sf":"false","ni":42,"si":"42","nf":-0.5,"sn":"-0","se":"1e2","word":"ok"}`
	row_doc, rderr := json.build(transmute([]u8)row_json)
	defer tape.destroy(&row_doc)
	testing.expect_value(t, rderr, nil)
	testing.expect_value(t, dsv.writer_start(&w, .Csv, {framing = .Lines, format = tape.Dsv_Options{infer = true}}), nil)
	testing.expect_value(t, put_doc(&w, &row_doc), nil)
	s_out, serr := dsv.writer_end(&w)
	defer delete(s_out)
	testing.expect_value(t, serr, nil)
	assert_row_roundtrip(t, s_out, cols, expected_kinds, expected_texts, "stream->csv(infer)")

	// 4. Without `infer`, verbatim CSV round-trip keeps unquoted empty cells unquoted (`,`, not `""`).
	raw_csv := "a,b,c\n,1,\n\"\",2,\"\"\n"
	raw_doc, raw_err := dsv.build(transmute([]u8)raw_csv, .Csv)
	defer tape.destroy(&raw_doc)
	testing.expect_value(t, raw_err, nil)
	raw_out, _, ro_err := dsv.write(&raw_doc, .Csv)
	defer delete(raw_out)
	testing.expect_value(t, ro_err, nil)
	testing.expect_value(t, string(raw_out), raw_csv)
}
