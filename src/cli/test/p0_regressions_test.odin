package cli_tests

import "core:os"
import "core:strings"
import "core:testing"
import "stury:testkit"

@(test)
p0_04_sql_strictness_and_duckdb_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	emp_f := write_tmp_file(t, dir, "emp.csv", transmute([]u8)string("id,name,salary\n1,Ada,100\n2,Bob,200\n")); defer delete(emp_f)

	// 1. Unknown column & unknown table fail closed by default; --permissive restores JSON absent-key NULL.
	{
		r := invoke({"--sql", "SELECT nope FROM _", emp_f}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		testing.expect(t, strings.contains(r.stderr, "unknown column: nope"), r.stderr)
	}
	{
		r := invoke({"--sql", "SELECT * FROM ghost", emp_f}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 3)
		testing.expect(t, strings.contains(r.stderr, "unknown table"), r.stderr)
	}
	{
		r := invoke({"--sql", "SELECT _.* FROM _ JOIN ghost ON _.id = ghost.id", emp_f}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 3)
		testing.expect(t, strings.contains(r.stderr, "unknown table"), r.stderr)
	}
	{
		r := invoke_str({"--sql", "--permissive", "-c", "SELECT nope FROM _"}, `{"id":1}`); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"nope\":null}\n")
	}

	// 2. Case-insensitive unquoted identifiers, alias visibility in WHERE, NULLS LAST default, round-on-cast.
	{
		r := invoke({"--sql", "-c", "SELECT ID, NAME FROM _ WHERE ID = '1'", emp_f}); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "CI SELECT failed: code=%d stderr=%s", r.code, r.stderr)
		testing.expect_value(t, r.stdout, "{\"ID\":\"1\",\"NAME\":\"Ada\"}\n")
	}
	{
		r := invoke({"--sql", "--infer", "-c", "SELECT name, salary * 2 AS doubled FROM _ WHERE doubled > 300", emp_f}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"name\":\"Bob\",\"doubled\":400}\n")
	}
	{
		nd := `{"x":2}` + "\n" + `{"x":null}` + "\n" + `{"x":1}` + "\n"
		r_asc := invoke_str({"--sql", "-c", "SELECT x FROM _ ORDER BY x ASC"}, nd); defer run_out_destroy(&r_asc)
		testing.expect_value(t, r_asc.code, 0)
		testing.expect_value(t, r_asc.stdout, "{\"x\":1}\n{\"x\":2}\n{\"x\":null}\n")

		r_desc := invoke_str({"--sql", "-c", "SELECT x FROM _ ORDER BY x DESC"}, nd); defer run_out_destroy(&r_desc)
		testing.expect_value(t, r_desc.code, 0)
		testing.expect_value(t, r_desc.stdout, "{\"x\":2}\n{\"x\":1}\n{\"x\":null}\n")
	}
	{
		r := invoke_str({"--sql", "-c", "SELECT CAST(12.9 AS INTEGER) AS n"}, `{}`); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"n\":13}\n")
	}

	// 3. Exact integer SUM above 2^53 and 2^63, SELECT * duplicate disambiguation, SELECT 1 single row, LIMIT $param.
	{
		big := `{"v":9007199254740992}` + "\n" + `{"v":1}` + "\n"
		r := invoke_str({"--sql", "-c", "SELECT SUM(v) AS s FROM _"}, big); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"s\":9007199254740993}\n")
	}
	{
		huge := `{"v":9223372036854775807}` + "\n" + `{"v":1}` + "\n"
		r := invoke_str({"--sql", "-c", "SELECT SUM(v) AS s FROM _"}, huge); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"s\":9223372036854775808}\n")
	}
	{
		r := invoke({"--sql", "-c", "SELECT 1 AS one", emp_f}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"one\":1}\n")
	}
	{
		r := invoke({"--sql", "--arg", "lim", "1", "-c", "SELECT id FROM _ LIMIT $lim", emp_f}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"id\":\"1\"}\n")
	}
	{
		r := invoke_str({"--sql", "-c", "SELECT 1 AS a, 2 AS a"}, `{}`); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"a\":1,\"a_2\":2}\n")
	}
	// 4. Reviewer regressions: long (>126B) duplicate aliases, LEFT JOIN NULL row unqualified lookup,
	//    duplicate aliases on NDJSON fast path, mixed quoted/unquoted nested path, TO_TIMESTAMP truncation, --permissive without --sql.
	{
		long_k := strings.repeat("k", 130); defer delete(long_k)
		q := strings.concatenate({"SELECT 1 AS ", long_k, ", 2 AS ", long_k}); defer delete(q)
		r := invoke_str({"--sql", "-c", q}, `{}`); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stdout, "_2\":2"), r.stdout)
	}
	{
		r_f := write_tmp_file(t, dir, "depts.json", transmute([]u8)string(`[{"id":1,"dept":"eng"}]`)); defer delete(r_f)
		with_arg := strings.concatenate({"depts=", r_f}); defer delete(with_arg)
		r := invoke_str({"--sql", "--with", with_arg, "-c", "SELECT id, dept FROM _ LEFT JOIN depts ON _.id = depts.id"}, `[{"id":1},{"id":2}]`)
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"id\":1,\"dept\":\"eng\"}\n{\"id\":2,\"dept\":null}\n")
	}
	{
		r := invoke_str({"--sql", "--from", "ndjson", "-c", "SELECT a AS x, b AS x FROM _"}, "{\"a\":1,\"b\":2}\n")
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"x\":1,\"x_2\":2}\n")
	}
	{
		// Mixed unquoted/quoted nested path (`meta."CITY"`): quoted nested step must stay case-sensitive (not match `"city"`).
		r := invoke_str({"--sql", "--from", "ndjson", "-c", `SELECT * FROM _ WHERE meta."CITY" = 'nyc'`}, "{\"meta\":{\"city\":\"nyc\"}}\n{\"meta\":{\"CITY\":\"nyc\"}}\n")
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"meta\":{\"CITY\":\"nyc\"}}\n")
	}
	{
		r := invoke_str({"--sql", "--permissive", "--from", "ndjson", "-c", `SELECT * FROM _ WHERE meta."CITY" = 'nyc'`}, "{\"meta\":{\"city\":\"nyc\"}}\n{\"meta\":{\"CITY\":\"nyc\"}}\n")
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"meta\":{\"CITY\":\"nyc\"}}\n")
	}
	{
		r := invoke_str({"--sql", "-c", "SELECT TO_TIMESTAMP(0.9) AS ts"}, `{}`); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"ts\":\"1970-01-01T00:00:00Z\"}\n")
	}
	{
		r := invoke_str({"--permissive", "."}, `{}`); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 2)
		testing.expect(t, strings.contains(r.stderr, "--permissive requires --sql"), r.stderr)
	}
}

@(test)
p0_05_validation_rejects_non_schemas_and_basic_report_safe :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	data_f := write_tmp_file(t, dir, "data.json", transmute([]u8)string(`{"a":1}`)); defer delete(data_f)

	// 1. Non-schema files in JSON, YAML, TOML, XML (including Draft-4-only `"id"` on default 2020-12) are rejected with exit 2.
	for bad in ([5]struct{name, body: string}{
		{"bad.xml",     "<root><item/></root>"},
		{"bad.json",    `{"foo":"bar"}`},
		{"bad_id.json", `{"id":1,"name":"Ada"}`},
		{"bad.yaml",    "foo: bar\n"},
		{"bad.toml",    "foo = \"bar\"\n"},
	}) {
		sf := write_tmp_file(t, dir, bad.name, transmute([]u8)bad.body); defer delete(sf)
		r := invoke({"check", "--schema", sf, data_f}); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 2, "%s: expected exit 2, got %d (stderr=%s)", bad.name, r.code, r.stderr)
	}

	// 2. Draft 2020-12 $dynamicRef under --report basic does not crash (SIGABRT double-free fixed).
	dyn_schema := `{"$schema":"https://json-schema.org/draft/2020-12/schema","$dynamicAnchor":"node","type":"object","properties":{"v":{"type":"integer"},"next":{"$dynamicRef":"#node"}}}`
	dyn_f := write_tmp_file(t, dir, "dyn.schema.json", transmute([]u8)dyn_schema); defer delete(dyn_f)
	{
		r := invoke_str({"check", "--schema", dyn_f, "--report", "basic"}, `{"v":1,"next":{"v":"bad"}}`); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stdout, `"valid":false`) || strings.contains(r.stdout, `"valid": false`), r.stdout)
	}

	// 3. --max-errors + --report basic never emits "valid": true for an invalid record.
	num_schema := `{"type":"object","properties":{"a":{"type":"integer"}}}`
	num_f := write_tmp_file(t, dir, "num.schema.json", transmute([]u8)num_schema); defer delete(num_f)
	{
		r := invoke_str({"check", "--from", "ndjson", "--schema", num_f, "--max-errors", "1", "--report", "basic"}, "{\"a\":\"x\"}\n{\"a\":\"y\"}\n"); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, !strings.contains(r.stdout, `"valid":true`) && !strings.contains(r.stdout, `"valid": true`), r.stdout)
	}
}

@(test)
p0_06_xpath_depth_guard :: proc(t: ^testing.T) {
	testkit.deadline(t)
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	for i in 0 ..< 5000 {
		if i > 0 { strings.write_byte(&sb, '+') }
		strings.write_byte(&sb, '1')
	}
	expr := strings.to_string(sb)
	r := invoke_str({"--xpath", "--from", "xml", expr}, "<r/>"); defer run_out_destroy(&r)
	testing.expect_value(t, r.code, 5)
}

@(test)
p0_07_08_09_decomp_yaml_comments_csv_dups :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// P0-07: Plain text starting with zlib ("x ") or bzip2 prefix ("BZh9") must not trigger decompression.
	f_toml := write_tmp_file(t, dir, "x.toml", transmute([]u8)string("x = 1\n")); defer delete(f_toml)
	f_csv := write_tmp_file(t, dir, "x.csv", transmute([]u8)string("x ,y\n1 ,2\n")); defer delete(f_csv)
	f_bz := write_tmp_file(t, dir, "b.toml", transmute([]u8)string("BZh9 = 1\n")); defer delete(f_bz)
	{
		r := invoke({"-c", ".", f_toml}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"x\":1}\n")
	}
	{
		r := invoke({"-c", ".", f_csv}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"x \":\"1 \",\"y\":\"2\"}\n")
	}
	{
		r := invoke({"-c", ".", f_bz}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"BZh9\":1}\n")
	}
	{
		// Plain text starting with "LZIP = 1\n" on stdin must not trigger Lzip decompression (version byte != 1).
		r := invoke_str({"--from", "toml", "-c", "."}, "LZIP = 1\n"); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"LZIP\":1}\n")
	}

	// P0-08: JSONC root trailing comment converts to valid YAML (block & compact scalar) that round-trips cleanly.
	{
		r1 := invoke_str({"fmt", "--from", "jsonc", "--to", "yaml"}, `{"a":1} // foot` + "\n"); defer run_out_destroy(&r1)
		testing.expect_value(t, r1.code, 0)
		testing.expect(t, strings.contains(r1.stdout, "foot"), r1.stdout)
		r2 := invoke_str({"--from", "yaml", "-s", "-c", "."}, r1.stdout); defer run_out_destroy(&r2)
		testing.expect_value(t, r2.code, 0)
		testing.expect_value(t, r2.stdout, "[{\"a\":1}]\n")
	}
	{
		r := invoke_str({"fmt", "-c", "--facts", "--from", "jsonc", "--to", "yaml"}, "123 // foot\n"); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stdout, "foot"), r.stdout)
	}

	// P0-09: CSV duplicate headers refused by default, allowed with --dups last/first.
	f_dup := write_tmp_file(t, dir, "dup.csv", transmute([]u8)string("a,a,b\n1,2,3\n")); defer delete(f_dup)
	{
		r := invoke({"-c", ".", f_dup}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
	}
	{
		r := invoke({"check", f_dup}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
	}
	{
		r := invoke({"--dups", "last", "-c", ".", f_dup}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"a\":\"2\",\"b\":\"3\"}\n")
	}
	{
		r := invoke({"--dups", "first", "-c", ".", f_dup}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"a\":\"1\",\"b\":\"3\"}\n")
	}
}

@(test)
p0_11_12_edit_encoding_preservation_and_multirecord :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// P0-11: UTF-16LE BOM preserved on edit -i; identity edit leaves file untouched; Latin-1 preserved.
	u16_orig := []u8{0xFF, 0xFE, '{', 0, '"', 0, 'a', 0, '"', 0, ':', 0, '1', 0, '}', 0, '\n', 0}
	u16_f := write_tmp_file(t, dir, "u16.json", u16_orig); defer delete(u16_f)
	{
		r := invoke({"edit", "-i", ".", u16_f}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		got, gerr := os.read_entire_file(u16_f, context.allocator); defer delete(got)
		testing.expect_value(t, gerr, nil)
		testing.expect_value(t, string(got), string(u16_orig))
	}
	{
		r := invoke({"edit", "-i", ".a = 2", u16_f}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		got, gerr := os.read_entire_file(u16_f, context.allocator); defer delete(got)
		testing.expect_value(t, gerr, nil)
		want := []u8{0xFF, 0xFE, '{', 0, '"', 0, 'a', 0, '"', 0, ':', 0, '2', 0, '}', 0, '\n', 0}
		testing.expect_value(t, string(got), string(want))
	}

	l1_orig := []u8{'{', '"', 'a', '"', ':', '1', ',', '"', 's', '"', ':', '"', 'c', 'a', 'f', 0xE9, '"', '}', '\n'}
	l1_f := write_tmp_file(t, dir, "l1.json", l1_orig); defer delete(l1_f)
	{
		r := invoke({"edit", "-i", "--encoding", "latin1", ".a = 9", l1_f}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		got, gerr := os.read_entire_file(l1_f, context.allocator); defer delete(got)
		testing.expect_value(t, gerr, nil)
		want := []u8{'{', '"', 'a', '"', ':', '9', ',', '"', 's', '"', ':', '"', 'c', 'a', 'f', 0xE9, '"', '}', '\n'}
		testing.expect_value(t, string(got), string(want))
	}

	// P0-12: Concatenated JSON (preserving comments/separators), NDJSON --patch, multi-item CBOR & MessagePack succeed in `edit`.
	{
		r := invoke_str({"edit", ".a += 1"}, `{"a":1}{"a":2}`); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, `{"a":2}{"a":3}`)
	}
	{
		jc := "// lead\n{\"a\":1}\n// mid\n{\"a\":2}\n// tail\n"
		r_chk := invoke_str({"edit", "--from", "jsonc", "--check", "."}, jc); defer run_out_destroy(&r_chk)
		testing.expect_value(t, r_chk.code, 0)
		r_ed := invoke_str({"edit", "--from", "jsonc", ".a += 1"}, jc); defer run_out_destroy(&r_ed)
		testing.expect_value(t, r_ed.code, 0)
		testing.expect_value(t, r_ed.stdout, "// lead\n{\"a\":2}\n// mid\n{\"a\":3}\n// tail\n")
	}
	{
		pf := write_tmp_file(t, dir, "patch.json", transmute([]u8)string(`[{"op":"replace","path":"/a","value":9}]`)); defer delete(pf)
		r := invoke_str({"edit", "--from", "ndjson", "--patch", pf}, "{\"a\":1}\n{\"a\":2}\n"); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"a\":9}\n{\"a\":9}\n")
	}
	{
		r_mk := invoke_str({"fmt", "--from", "ndjson", "--to", "cbor"}, "{\"a\":1}\n{\"a\":2}\n"); defer run_out_destroy(&r_mk)
		testing.expect_value(t, r_mk.code, 0)
		r_ed := invoke({"edit", "--from", "cbor", ".a += 10"}, transmute([]u8)r_mk.stdout); defer run_out_destroy(&r_ed)
		testing.expect_value(t, r_ed.code, 0)
		r_rd := invoke({"--from", "cbor", "-c", "."}, transmute([]u8)r_ed.stdout); defer run_out_destroy(&r_rd)
		testing.expect_value(t, r_rd.code, 0)
		testing.expect_value(t, r_rd.stdout, "{\"a\":11}\n{\"a\":12}\n")
	}
	{
		r_mk := invoke_str({"fmt", "--from", "ndjson", "--to", "msgpack"}, "{\"a\":1}\n{\"a\":2}\n"); defer run_out_destroy(&r_mk)
		testing.expect_value(t, r_mk.code, 0)
		r_ed := invoke({"edit", "--from", "msgpack", ".a += 20"}, transmute([]u8)r_mk.stdout); defer run_out_destroy(&r_ed)
		testing.expect_value(t, r_ed.code, 0)
		r_rd := invoke({"--from", "msgpack", "-c", "."}, transmute([]u8)r_ed.stdout); defer run_out_destroy(&r_rd)
		testing.expect_value(t, r_rd.code, 0)
		testing.expect_value(t, r_rd.stdout, "{\"a\":21}\n{\"a\":22}\n")
	}
}
