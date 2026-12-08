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

	// 1. Parquet inspect
	{
		pq_bytes, _, werr := engine.write(&doc, engine.spec_of_id(.Parquet))
		testing.expect_value(t, werr, nil)
		defer delete(pq_bytes)

		jb, ierr := engine.inspect_to_json(pq_bytes, engine.spec_of_id(.Parquet))
		testing.expect_value(t, ierr, nil)
		defer delete(jb)

		s := string(jb)
		testing.expect(t, strings.contains(s, `"format":"parquet"`), s)
		testing.expect(t, strings.contains(s, `"num_rows":2`), s)
		testing.expect(t, strings.contains(s, `"num_row_groups":1`), s)
		testing.expect(t, strings.contains(s, `"path":"name"`), s)
		testing.expect(t, strings.contains(s, `"row_groups":[`), s)
		testing.expect(t, strings.contains(s, `"key_value_metadata":{`), s)
	}

	// 2. Arrow IPC File & Stream inspect
	for fid in ([2]engine.Format_Id{.Arrow, .Arrow_Stream}) {
		ab, _, werr := engine.write(&doc, engine.spec_of_id(fid))
		testing.expect_value(t, werr, nil)
		defer delete(ab)

		jb, ierr := engine.inspect_to_json(ab, engine.spec_of_id(fid))
		testing.expect_value(t, ierr, nil)
		defer delete(jb)

		s := string(jb)
		want_file := `"is_file":true` if fid == .Arrow else `"is_file":false`
		testing.expect(t, strings.contains(s, want_file), s)
		testing.expect(t, strings.contains(s, `"num_rows":2`), s)
		testing.expect(t, strings.contains(s, `"name":"score"`), s)
	}

	// 3. XLSX & ODS inspect
	for fid in ([2]engine.Format_Id{.Xlsx, .Ods}) {
		sb, _, werr := engine.write(&doc, engine.spec_of_id(fid))
		testing.expect_value(t, werr, nil)
		defer delete(sb)

		jb, ierr := engine.inspect_to_json(sb, engine.spec_of_id(fid))
		testing.expect_value(t, ierr, nil)
		defer delete(jb)

		s := string(jb)
		testing.expect(t, strings.contains(s, `"sheets":[`), s)
		testing.expect(t, strings.contains(s, `"headers":["id","name","score"]`), s)
	}

	// 4. CSV & TSV inspect
	{
		csv_src := transmute([]u8)string("id,name\n1,ada\n2,grace\n3,linus\n")
		jb, ierr := engine.inspect_to_json(csv_src, engine.spec_of_id(.Csv))
		testing.expect_value(t, ierr, nil)
		defer delete(jb)
		s := string(jb)
		testing.expect(t, strings.contains(s, `"format":"csv"`), s)
		testing.expect(t, strings.contains(s, `"num_rows":3`), s)
		testing.expect(t, strings.contains(s, `"num_columns":2`), s)
		testing.expect(t, strings.contains(s, `"columns":["id","name"]`), s)
	}

	// 5. Unsupported format returns Inspect_Unsupported
	{
		_, ierr := engine.inspect_to_json(json_src, engine.spec_of_id(.Json))
		unsup, is_u := ierr.(engine.Inspect_Unsupported)
		testing.expect(t, is_u, "expected Inspect_Unsupported for JSON")
		testing.expect_value(t, unsup.format_name, "json")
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
