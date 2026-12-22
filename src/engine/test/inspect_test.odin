package engine_tests

import "core:strings"
import "core:testing"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:testkit"

@(test)
engine_inspect_formats :: proc(t: ^testing.T) {
	testkit.deadline(t)

	json_src := transmute([]u8)string(`[{"id":1,"name":"ada","score":98.5},{"id":2,"name":"grace","score":100.0}]`)
	doc, berr := engine.build(json_src, engine.spec_of_id(.Json))
	testing.expect_value(t, berr, nil)
	defer tape.destroy_document(&doc)

	// 1. Parquet, Arrow IPC File/Stream, XLSX, ODS, and CSV inspect via table.
	Inspect_Case :: struct {
		fid:     engine.Format_Id,
		raw_src: string, // empty => write `doc` to `fid`
		wants:   []string,
	}
	for tc in ([?]Inspect_Case{
		{.Parquet, "", {`"format":"parquet"`, `"num_rows":2`, `"num_row_groups":1`, `"path":"name"`, `"row_groups":[`, `"key_value_metadata":{`}},
		{.Arrow, "", {`"is_file":true`, `"num_rows":2`, `"name":"score"`}},
		{.Arrow_Stream, "", {`"is_file":false`, `"num_rows":2`, `"name":"score"`}},
		{.Xlsx, "", {`"sheets":[`, `"headers":["id","name","score"]`}},
		{.Ods, "", {`"sheets":[`, `"headers":["id","name","score"]`}},
		{.Csv, "id,name\n1,ada\n2,grace\n3,linus\n", {`"format":"csv"`, `"num_rows":3`, `"num_columns":2`, `"columns":["id","name"]`}},
	}) {
		src: []u8
		owned := false
		if tc.raw_src != "" {
			src = transmute([]u8)tc.raw_src
		} else {
			werr: engine.Write_Error
			src, _, werr = engine.write(&doc, engine.spec_of_id(tc.fid))
			testing.expect_value(t, werr, nil)
			owned = true
		}
		defer if owned { delete(src) }

		jb, ierr := engine.inspect_to_json(src, engine.spec_of_id(tc.fid))
		testing.expect_value(t, ierr, nil)
		defer delete(jb)
		s := string(jb)
		for want in tc.wants {
			testing.expect(t, strings.contains(s, want), s)
		}
	}

	// 5. Generic JSON format inspection produces format/root metadata.
	{
		jb, ierr := engine.inspect_to_json(json_src, engine.spec_of_id(.Json))
		testing.expect_value(t, ierr, nil)
		defer delete(jb)
		s := string(jb)
		testing.expect(t, strings.contains(s, `"format":"json"`), s)
		testing.expect(t, strings.contains(s, `"root_kind":"array"`), s)
		testing.expect(t, strings.contains(s, `"num_rows":2`), s)
	}

	// 6. Invalid UTF-8 in file_label is sanitized with `\uFFFD` so emitted JSON is valid RFC 8259.
	{
		csv_src := transmute([]u8)string("1,2,3\n4,5,6\n")
		bad_bytes := [?]u8{'f', 0xFF, 'x', '.', 'c', 's', 'v'}
		bad_label := string(bad_bytes[:])
		dopts := tape.Options{format = tape.Dsv_Options{no_header = true}}
		jb, ierr := engine.inspect_to_json(csv_src, engine.spec_of_id(.Csv), dopts, bad_label)
		testing.expect_value(t, ierr, nil)
		defer delete(jb)
		s := string(jb)
		testing.expect(t, strings.contains(s, `\uFFFD`), s)
		testing.expect(t, strings.contains(s, `"num_rows":2`), s)
		testing.expect(t, strings.contains(s, `"num_columns":3`), s)

		jdoc, jerr := engine.build(jb, engine.spec_of_id(.Json))
		testing.expect_value(t, jerr, nil)
		tape.destroy_document(&jdoc)
	}
}

@(test)
engine_inspect_malformed_ndjson_returns_error :: proc(t: ^testing.T) {
	testkit.deadline(t)

	for tc in ([?]struct {
		fr:  engine.Framing,
		src: string,
	}{
		{.Lines, "{\"a\":1}\n{bad}\n"},
		{.Seq, "\x1e{\"a\":1}\n\x1e{bad}\n"},
	}) {
		jb, ierr := engine.inspect_to_json(transmute([]u8)tc.src, engine.spec_of_id(.Json), framing = tc.fr)
		testing.expect(t, ierr != nil, "expected error on malformed stream")
		delete(jb)
	}

	// `0x7f` in label must be escaped as `\u007f` without under-sizing the JSON buffer.
	jb7f, err7f := engine.inspect_to_json(transmute([]u8)string(`{"a":1}`), engine.spec_of_id(.Json), file_label = "a\x7fb.json")
	testing.expect_value(t, err7f, nil)
	defer delete(jb7f)
	testing.expect(t, strings.contains(string(jb7f), `"file":"a\u007fb.json"`), string(jb7f))
	jdoc7f, jerr7f := engine.build(jb7f, engine.spec_of_id(.Json))
	testing.expect_value(t, jerr7f, nil)
	tape.destroy_document(&jdoc7f)

	// G252-F02: >128 object keys sets `keys_truncated: true`.
	sb: strings.Builder
	defer strings.builder_destroy(&sb)
	strings.write_byte(&sb, '{')
	for i in 0 ..< 130 { if i > 0 { strings.write_byte(&sb, ',') }; strings.write_string(&sb, "\"k"); strings.write_int(&sb, i); strings.write_string(&sb, "\":1") }
	strings.write_byte(&sb, '}')
	jbm, errm := engine.inspect_to_json(transmute([]u8)strings.to_string(sb), engine.spec_of_id(.Json))
	defer delete(jbm)
	testing.expect(t, errm == nil && strings.contains(string(jbm), `"keys_truncated":true`), string(jbm))

	// `path_hint` identifies `.xlsm` without emitting `"file"` when `file_label` is empty.
	xdoc, xerr := engine.build(transmute([]u8)string(`[{"a":1}]`), engine.spec_of_id(.Json))
	testing.expect_value(t, xerr, nil)
	defer tape.destroy_document(&xdoc)
	xlsx_bytes, _, werr := engine.write(&xdoc, engine.spec_of_id(.Xlsx))
	testing.expect_value(t, werr, nil)
	defer delete(xlsx_bytes)
	jbx, errx := engine.inspect_to_json(xlsx_bytes, engine.spec_of_id(.Xlsx), path_hint = "report.xlsm")
	defer delete(jbx)
	testing.expectf(t, errx == nil && strings.contains(string(jbx), `"format":"xlsm"`) && !strings.contains(string(jbx), `"file"`), "got=%q err=%v", string(jbx), errx)
}
