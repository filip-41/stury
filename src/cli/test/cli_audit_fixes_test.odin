package cli_tests

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "stury:testkit"

@(test)
audit_serve_edit_patch_merge_and_hooks :: proc(t: ^testing.T) {
	testkit.deadline(t)
	reqs := strings.concatenate({
		// 1. RFC 6902 patch adding a nested object (used to UAF pdoc/patch_bytes before reconcile_edit).
		`{"id":1,"op":"edit","data":"{\n  \"a\": 1\n}\n","patch":[{"op":"add","path":"/b","value":{"k":"v","n":2}}]}`, "\n",
		// 2. RFC 7396 merge_patch with string replacement value (including numeric-looking string).
		`{"id":2,"op":"edit","data":"{\"a\":1}","merge_patch":"hello"}`, "\n",
		`{"id":3,"op":"edit","data":"{\"a\":1}","merge_patch":"123"}`, "\n",
		// 3. Edit filter using jq hooks (`fromjson`, `now`).
		`{"id":4,"op":"edit","data":"{\"a\":1}","filter":".b = (\"{\\\"x\\\":7}\" | fromjson) | .ts = (now | type)"}`, "\n",
		// 4. Diff error messages reference old/new (not data/file), and reject set+emit_patch.
		`{"id":5,"op":"diff","new":{"a":1}}`, "\n",
		`{"id":6,"op":"diff","old":[1,2],"new":[2,1],"arrays":"set","emit_patch":true}`, "\n",
		// 5. Query rejects null_missing_columns combined with compiled key.
		`{"id":7,"op":"compile","kind":"sql","source":"SELECT a FROM _"}`, "\n",
		// 6. Check with CSV no_header=true forwards dsv_opts to schema check.
		`{"id":8,"op":"check","from":"csv","no_header":true,"data":"1,2\n3,4\n","schema":{"type":"array","items":{"type":"array","minItems":2}}}`, "\n",
	})
	defer delete(reqs)

	r := invoke({"serve", "--stdio"}, transmute([]u8)reqs); defer run_out_destroy(&r)
	testing.expectf(t, r.code == 0, "serve --stdio failed: %s", r.stderr)
	lines := strings.split_lines(strings.trim_space(r.stdout)); defer delete(lines)
	testing.expectf(t, len(lines) == 8, "expected 8 responses, got %d:\n%s", len(lines), r.stdout)

	testing.expect(t, strings.contains(lines[0], `"ok":true`) && strings.contains(lines[0], `\"k\"`), lines[0])
	testing.expect(t, strings.contains(lines[1], `"ok":true`) && strings.contains(lines[1], `"output":"\"hello\""`), lines[1])
	testing.expect(t, strings.contains(lines[2], `"ok":true`) && strings.contains(lines[2], `"output":"\"123\""`), lines[2])
	testing.expect(t, strings.contains(lines[3], `"ok":true`) && strings.contains(lines[3], `\"number\"`), lines[3])
	testing.expect(t, strings.contains(lines[4], `"ok":false`) && strings.contains(lines[4], `\"old\"`), lines[4])
	testing.expect(t, strings.contains(lines[5], `"ok":false`) && strings.contains(lines[5], `INVALID_REQUEST`), lines[5])
	testing.expect(t, strings.contains(lines[6], `"ok":true`), lines[6])
	testing.expect(t, strings.contains(lines[7], `"ok":true`) && strings.contains(lines[7], `"valid":true`), lines[7])

	// Verify key + null_missing_columns rejection in a single session.
	if idx := strings.index(lines[6], `"key":"`); idx >= 0 {
		rest := lines[6][idx + 7:]
		if end := strings.index_byte(rest, '"'); end > 0 {
			k := rest[:end]
			reqs2 := strings.concatenate({
				`{"id":1,"op":"compile","kind":"sql","source":"SELECT a FROM _"}`, "\n",
				`{"id":2,"op":"query","key":"`, k, `","null_missing_columns":true,"data":[{"a":1}]}`, "\n",
			})
			defer delete(reqs2)
			r2 := invoke({"serve", "--stdio"}, transmute([]u8)reqs2); defer run_out_destroy(&r2)
			lines2 := strings.split_lines(strings.trim_space(r2.stdout)); defer delete(lines2)
			testing.expectf(t, len(lines2) == 2 && strings.contains(lines2[1], `INVALID_REQUEST`), "expected key+null_missing_columns error: %s", r2.stdout)
		}
	}
}

@(test)
audit_output_inference_and_config_policy :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. `-o` inference runs before validate_options:
	csv_out := strings.concatenate({dir, "/out.csv"}); defer delete(csv_out)
	xml_out := strings.concatenate({dir, "/out.xml"}); defer delete(xml_out)
	gz_out := strings.concatenate({dir, "/out.json.gz"}); defer delete(gz_out)
	md_out := strings.concatenate({dir, "/out.md"}); defer delete(md_out)
	json_out := strings.concatenate({dir, "/out.json"}); defer delete(json_out)
	xlsx_out := strings.concatenate({dir, "/out.xlsx"}); defer delete(xlsx_out)

	{
		r := invoke({"-o", csv_out, "--crlf", "."}, transmute([]u8)string(`[{"a":1,"b":2}]`)); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "-o out.csv --crlf failed: %s", r.stderr)
		data, err := os.read_entire_file_from_path(csv_out, context.allocator); defer delete(data)
		testing.expect(t, err == nil && strings.contains(string(data), "\r\n"), "expected CRLF CSV output")
	}
	{
		r := invoke({"-o", xml_out, "--root", "items", "."}, transmute([]u8)string(`{"a":1}`)); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "-o out.xml --root failed: %s", r.stderr)
		data, err := os.read_entire_file_from_path(xml_out, context.allocator); defer delete(data)
		testing.expect(t, err == nil && strings.contains(string(data), "<items>"), "expected XML root element")
	}
	{
		r := invoke({"-o", gz_out, "--compress-level", "1", "."}, transmute([]u8)string(`{"a":1}`)); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "-o out.json.gz --compress-level 1 failed: %s", r.stderr)
		r2 := invoke({"-o", gz_out, "--compress", "none", "."}, transmute([]u8)string(`{"a":1}`)); defer run_out_destroy(&r2)
		testing.expectf(t, r2.code == 0, "-o out.json.gz --compress none failed: %s", r2.stderr)
		data, err := os.read_entire_file_from_path(gz_out, context.allocator); defer delete(data)
		testing.expect(t, err == nil && len(data) >= 2 && !(data[0] == 0x1f && data[1] == 0x8b), "expected uncompressed output")
	}
	{
		r := invoke({"-o", md_out, "--max-width", "40", "."}, transmute([]u8)string(`[{"a":1}]`)); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "-o out.md --max-width 40 failed: %s", r.stderr)
	}
	{
		r := invoke({"-o", json_out, "--max-width", "40", "."}, transmute([]u8)string(`[{"a":1}]`)); defer run_out_destroy(&r)
		testing.expectf(t, r.code != 0, "-o out.json --max-width must be rejected")
	}
	{
		r := invoke({"--each", "-o", xlsx_out, "."}, transmute([]u8)string(`[{"a":1}]`)); defer run_out_destroy(&r)
		testing.expectf(t, r.code != 0, "--each -o out.xlsx must be rejected")
	}
	for ext in ([?]string{"csv", "tsv", "parquet", "arrow", "xlsx", "ods", "cbor", "msgpack", "bstury"}) {
		bad_out := fmt.aprintf("%s/conflict.%s", dir, ext); defer delete(bad_out)
		rc := invoke({"-c", ".", "-o", bad_out}, transmute([]u8)string(`[{"a":1}]`)); defer run_out_destroy(&rc)
		testing.expectf(t, rc.code != 0, "-c -o conflict.%s must be rejected", ext)
	}
	// Piped dotenv (`DEBUG=true\nPORT=1`) must preserve string values rather than typing as TOML.
	expect_cli(t, {"-c", "."}, stdin_text = "DEBUG=true\nPORT=1\n", want_stdout = "{\"DEBUG\":\"true\",\"PORT\":\"1\"}\n")
	// SQL `--arg` string param compared against numeric column warns pointing to `--argjson`.
	for raw in ([?]string{"10", "notanumber", "10.0"}) {
		rs := invoke({"-c", "--arg", "minqty", raw, "--sql", "SELECT COUNT(*) AS n FROM _ WHERE qty >= $minqty"}, transmute([]u8)string(`[{"qty":3},{"qty":12}]`)); defer run_out_destroy(&rs)
		testing.expectf(t, rs.code == 0 && rs.stdout == "{\"n\":0}\n" && strings.contains(rs.stderr, "--argjson"), "sql --arg %s: code=%d out=%q err=%q", raw, rs.code, rs.stdout, rs.stderr)
	}
	expect_cli(t, {"-c", "--argjson", "minqty", "10", "--sql", "SELECT COUNT(*) AS n FROM _ WHERE qty >= $minqty"}, stdin_text = `[{"qty":3},{"qty":12}]`, want_stdout = "{\"n\":1}\n", stderr_not_contains = "--argjson")
	expect_cli(t, {"-c", "--arg", "tag", "10", "--sql", "SELECT COUNT(*) AS n FROM _ WHERE name = $tag"}, stdin_text = `[{"name":"10"}]`, want_stdout = "{\"n\":1}\n", stderr_not_contains = "--argjson")

	// 2. Unrelated [[rules]] in stury.toml must not force extensionless files to JSON.
	cfg_path := strings.concatenate({dir, "/stury.toml"}); defer delete(cfg_path)
	yaml_noext := strings.concatenate({dir, "/manifest"}); defer delete(yaml_noext)
	_ = os.write_entire_file(cfg_path, transmute([]u8)string("[[rules]]\nfiles = [\"*.other\"]\nformat = \"toml\"\n"))
	_ = os.write_entire_file(yaml_noext, transmute([]u8)string("name: stury\nversion: 1\n"))
	{
		r := invoke({"-c", ".name", yaml_noext}, config_cwd = dir); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "extensionless YAML with unrelated rule failed: %s", r.stderr)
		testing.expect_value(t, strings.trim_space(r.stdout), `"stury"`)
	}
}

@(test)
audit_fmt_table_each_sql_sheet_and_repl :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. `fmt --from ndjson --to table --max-width 18` honors --max-width.
	{
		nd := "{\"name\":\"abcdefghijklmnopqrstuvwxyz\"}\n{\"name\":\"12345678901234567890123456\"}\n"
		r := invoke({"fmt", "--from", "ndjson", "--to", "table", "--max-width", "18"}, transmute([]u8)nd); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "fmt ndjson table max-width failed: %s", r.stderr)
		tlines := strings.split_lines(strings.trim_space(r.stdout)); defer delete(tlines)
		for line in tlines {
			testing.expectf(t, len(line) <= 24, "expected truncated table width, got %d: %s", len(line), line)
		}
	}

	// 2. `--each --sql -s` runs per-file slurped SQL cleanly.
	f1 := strings.concatenate({dir, "/a.json"}); defer delete(f1)
	f2 := strings.concatenate({dir, "/b.json"}); defer delete(f2)
	_ = os.write_entire_file(f1, transmute([]u8)string(`{"v":1}` + "\n" + `{"v":2}` + "\n"))
	_ = os.write_entire_file(f2, transmute([]u8)string(`{"v":10}` + "\n"))
	{
		r := invoke({"--each", "--sql", "-s", "-c", "SELECT COUNT(*) AS n FROM _", f1, f2}); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "--each --sql -s failed: %s", r.stderr)
		testing.expect(t, strings.contains(r.stdout, `"n":2`) && strings.contains(r.stdout, `"n":1`), r.stdout)
	}

	// 3. `--fill-merged` rejected on JSON input; `path#Sheet` works in REPL & `--in-place` preflight.
	{
		r := invoke({"--fill-merged", ".", f1}); defer run_out_destroy(&r)
		testing.expect(t, r.code != 0, "--fill-merged on JSON must be rejected")
	}
	book := strings.concatenate({dir, "/book.xlsx"}); defer delete(book)
	{
		r := invoke({"--to", "xlsx", "-o", book}, transmute([]u8)string(`{"S1":[{"x":1}],"S2":[{"x":42}]}`)); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "write book.xlsx failed: %s", r.stderr)
	}
	book_s2 := strings.concatenate({book, "#S2"}); defer delete(book_s2)
	expect_cli(t, {"--repl", "-c", book_s2}, want_stdout = "42\n", repl_input = ".x\n:quit\n")
	{
		r := invoke({"edit", "-i", ".x = 99", book_s2}); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "edit -i path#Sheet failed: %s", r.stderr)
		q := invoke({"-c", ".x", book_s2}); defer run_out_destroy(&q)
		testing.expect_value(t, strings.trim_space(q.stdout), "99")
	}
	// REPL halt (code 0) is a clean exit, not a runtime error.
	expect_cli(t, {"--repl", "-c", "-n"}, want_stdout = "1\n", stderr_not_contains = "error:", repl_input = "1, halt\n:quit\n")
}
