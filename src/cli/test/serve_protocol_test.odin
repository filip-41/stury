package cli_tests

import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:testkit"

@(test)
serve_stdio_compile_key_and_sql_vars :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Validate --stdio flag combinations.
	{
		r := invoke({"serve", "--stdio", "--socket", "/tmp/x.sock"}); defer run_out_destroy(&r)
		testing.expect(t, r.code != 0, "--stdio and --socket must be mutually exclusive")
	}

	// 2. Compile jq, jsonpath, sql, and schema over --stdio, then obtain keys.
	compile_reqs := strings.concatenate({
		`{"id":1,"op":"ping"}`, "\n",
		`{"id":2,"op":"compile","kind":"jq","source":".a + 1"}`, "\n",
		`{"id":3,"op":"compile","kind":"sql","source":"SELECT name, $bonus AS bonus FROM _ WHERE id = $id","opts":{"vars":["bonus","id"]}}`, "\n",
		`{"id":4,"op":"compile","kind":"schema","source":{"type":"object","required":["id"],"properties":{"id":{"type":"integer"}}}}`, "\n",
	})
	defer delete(compile_reqs)

	rc := invoke({"serve", "--stdio"}, transmute([]u8)compile_reqs); defer run_out_destroy(&rc)
	testing.expectf(t, rc.code == 0, "serve --stdio compile failed: %s", rc.stderr)
	clines := strings.split_lines(strings.trim_space(rc.stdout)); defer delete(clines)
	testing.expectf(t, len(clines) == 4, "expected 4 responses, got %d: %s", len(clines), rc.stdout)
	testing.expect(t, strings.contains(clines[0], `"ok":true`), clines[0])

	jq_key := extract_json_key_str(clines[1]); defer delete(jq_key)
	sql_key := extract_json_key_str(clines[2]); defer delete(sql_key)
	schema_key := extract_json_key_str(clines[3]); defer delete(schema_key)
	testing.expect(t, len(jq_key) == 16, clines[1])
	testing.expect(t, len(sql_key) == 16, clines[2])
	testing.expect(t, len(schema_key) == 16, clines[3])

	// 3. Full session in one process: compile -> execute by key -> cache miss -> stats.
	session := fmt.aprintf(
		`{{"id":1,"op":"compile","kind":"jq","source":".a + 1"}}` + "\n" +
		`{{"id":2,"op":"query","key":"%s","data":{{"a":41}}}}` + "\n" +
		`{{"id":3,"op":"query","key":"deadbeefdeadbeef","data":{{"a":1}}}}` + "\n" +
		`{{"id":4,"op":"compile","kind":"sql","source":"SELECT name, $bonus AS bonus FROM _ WHERE id = $id","opts":{{"vars":["bonus","id"]}}}}` + "\n" +
		`{{"id":5,"op":"query","key":"%s","data":[{{"id":1,"name":"alice"}},{{"id":2,"name":"bob"}}],"vars":{{"id":2,"bonus":50}}}}` + "\n" +
		`{{"id":6,"op":"query","lang":"sql","filter":"SELECT name, missing_col FROM _","null_missing_columns":true,"data":[{{"name":"alice"}}]}}` + "\n" +
		`{{"id":7,"op":"compile","kind":"schema","source":{{"type":"object","required":["id"],"properties":{{"id":{{"type":"integer"}}}}}}}}` + "\n" +
		`{{"id":8,"op":"check","key":"%s","data":{{"id":7}}}}` + "\n" +
		`{{"id":9,"op":"check","key":"%s","data":{{"id":"oops"}}}}` + "\n" +
		`{{"id":10,"op":"check","key":"0000000000000000","data":{{"id":1}}}}` + "\n" +
		`{{"id":11,"op":"query","lang":"jq","filter":".[]","to":"yaml","data":[{{"a":1}},{{"a":2}}]}}` + "\n" +
		`{{"id":12,"op":"query","lang":"jq","filter":".[]","to":"toml","data":[{{"a":1}},{{"a":2}}]}}` + "\n",
		jq_key, sql_key, schema_key, schema_key,
	)
	defer delete(session)

	rs := invoke({"serve", "--stdio"}, transmute([]u8)session); defer run_out_destroy(&rs)
	testing.expectf(t, rs.code == 0, "serve --stdio session failed: %s", rs.stderr)
	slines := strings.split_lines(strings.trim_space(rs.stdout)); defer delete(slines)
	testing.expectf(t, len(slines) == 12, "expected 12 responses, got %d:\n%s", len(slines), rs.stdout)

	testing.expect(t, strings.contains(slines[1], `"results":[42]`) && strings.contains(slines[1], `"cached":true`), slines[1])
	testing.expect(t, strings.contains(slines[2], `"code":"CACHE_MISS"`), slines[2])
	testing.expect(t, strings.contains(slines[4], `"name":"bob"`) && strings.contains(slines[4], `"bonus":50`) && strings.contains(slines[4], `"cached":true`), slines[4])
	testing.expect(t, strings.contains(slines[5], `"missing_col":null`), slines[5])
	testing.expect(t, strings.contains(slines[7], `"valid":true`) && strings.contains(slines[7], `"cached":true`), slines[7])
	testing.expect(t, strings.contains(slines[8], `"valid":false`) && strings.contains(slines[8], `"cached":true`), slines[8])
	testing.expect(t, strings.contains(slines[9], `"code":"CACHE_MISS"`), slines[9])
	testing.expect(t, strings.contains(slines[10], `"ok":true`) && strings.contains(slines[10], `---`), slines[10])
	testing.expect(t, strings.contains(slines[11], `"ok":false`) && strings.contains(slines[11], `"code":"RUNTIME_ERROR"`), slines[11])
}

@(test)
serve_inspect_diff_edit_and_file_inference :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	yaml_file := write_tmp_file(t, dir, "cfg.yaml", transmute([]u8)string("# header comment\nhost: localhost\nport: 8080\n"))
	defer delete(yaml_file)

	// Create a real gzipped JSON file via CLI `-o`.
	in_json := write_tmp_file(t, dir, "src.json", transmute([]u8)string(`{"items":[10,20,30]}` + "\n"))
	defer delete(in_json)
	gz_file := strings.concatenate({dir, "/data.json.gz"}); defer delete(gz_file)
	rgz := invoke({"fmt", "-c", "-o", gz_file, in_json}); defer run_out_destroy(&rgz)
	testing.expectf(t, rgz.code == 0, "create gz failed: %s", rgz.stderr)

	// First get the compiled jq key for edit (using the same --allow-files root so the cache key matches).
	rkey := invoke({"serve", "--stdio", "--allow-files", "--schema-ref", dir}, transmute([]u8)string(`{"id":1,"op":"compile","kind":"jq","source":".port = 9090"}` + "\n"))
	defer run_out_destroy(&rkey)
	edit_key := extract_json_key_str(rkey.stdout); defer delete(edit_key)
	testing.expect(t, len(edit_key) == 16, rkey.stdout)

	reqs := fmt.aprintf(
		// 1. Auto-infer YAML format from file extension on query, convert, inspect.
		`{{"id":1,"op":"query","lang":"jq","filter":".port","file":"cfg.yaml"}}` + "\n" +
		`{{"id":2,"op":"query","lang":"jq","filter":".items | add","file":"data.json.gz"}}` + "\n" +
		`{{"id":3,"op":"inspect","file":"cfg.yaml"}}` + "\n" +
		`{{"id":4,"op":"inspect","data":{{"a":[1,2,3],"b":"hi"}}}}` + "\n" +
		// 5-8. diff: changes, ignore_paths, emit_patch, emit_merge_patch.
		`{{"id":5,"op":"diff","old":{{"a":1,"ts":"old"}},"new":{{"a":2,"ts":"new"}}}}` + "\n" +
		`{{"id":6,"op":"diff","old":{{"a":1,"ts":"old"}},"new":{{"a":1,"ts":"new"}},"ignore_paths":["/ts"]}}` + "\n" +
		`{{"id":7,"op":"diff","old":{{"a":1,"ts":"old"}},"new":{{"a":2,"ts":"new"}},"emit_patch":true,"ignore_paths":["/ts"]}}` + "\n" +
		`{{"id":8,"op":"diff","old":{{"a":1,"b":2}},"new":{{"a":1,"b":3,"c":4}},"emit_merge_patch":true}}` + "\n" +
		// 9-12. edit: jq filter preserving YAML comments, compiled jq key, RFC 6902 patch, RFC 7396 merge_patch.
		`{{"id":9,"op":"edit","file":"cfg.yaml","filter":".port = 9000"}}` + "\n" +
		`{{"id":10,"op":"compile","kind":"jq","source":".port = 9090"}}` + "\n" +
		`{{"id":11,"op":"edit","file":"cfg.yaml","key":"%s"}}` + "\n" +
		`{{"id":12,"op":"edit","from":"jsonc","data":"// keep me\n{{\"a\": 1, \"b\": 2}}\n","patch":[{{"op":"replace","path":"/a","value":99}}]}}` + "\n" +
		`{{"id":13,"op":"edit","from":"jsonc","data":"// keep me\n{{\"a\": 1, \"b\": 2}}\n","merge_patch":{{"b":null,"c":3}}}}` + "\n" +
		`{{"id":14,"op":"edit","file":"cfg.yaml","filter":"."}}` + "\n",
		edit_key,
	)
	defer delete(reqs)

	rs := invoke({"serve", "--stdio", "--allow-files", "--schema-ref", dir}, transmute([]u8)reqs); defer run_out_destroy(&rs)
	testing.expectf(t, rs.code == 0, "serve extra ops failed: %s", rs.stderr)
	lines := strings.split_lines(strings.trim_space(rs.stdout)); defer delete(lines)
	if !testing.expectf(t, len(lines) == 14, "expected 14 responses, got %d:\n%s", len(lines), rs.stdout) {
		return
	}

	// 1-2: file inference & auto-decompression.
	testing.expect(t, strings.contains(lines[0], `"results":[8080]`), lines[0])
	testing.expect(t, strings.contains(lines[1], `"results":[60]`), lines[1])
	// 3-4: inspect.
	testing.expect(t, strings.contains(lines[2], `"ok":true`) && strings.contains(lines[2], `"format":"yaml"`), lines[2])
	testing.expect(t, strings.contains(lines[3], `"ok":true`) && strings.contains(lines[3], `"root_kind":"object"`), lines[3])
	// 5-8: diff.
	testing.expect(t, strings.contains(lines[4], `"equal":false`) && strings.contains(lines[4], `"changes":[`), lines[4])
	testing.expect(t, strings.contains(lines[5], `"equal":true`) && strings.contains(lines[5], `"changes":[]`), lines[5])
	testing.expect(t, strings.contains(lines[6], `"equal":false`) && strings.contains(lines[6], `"path":"/a"`) && !strings.contains(lines[6], `"/ts"`), lines[6])
	testing.expect(t, strings.contains(lines[7], `"equal":false`) && strings.contains(lines[7], `"merge_patch":{"b":3,"c":4}`), lines[7])
	// 9, 11, 12, 13: edit preserving comments/formatting.
	testing.expect(t, strings.contains(lines[8], `"ok":true`) && strings.contains(lines[8], `# header comment`) && strings.contains(lines[8], `port: 9000`) && strings.contains(lines[8], `"changed":true`), lines[8])
	testing.expect(t, strings.contains(lines[10], `"ok":true`) && strings.contains(lines[10], `port: 9090`) && strings.contains(lines[10], `"cached":true`), lines[10])
	testing.expect(t, strings.contains(lines[11], `"ok":true`) && strings.contains(lines[11], `// keep me`) && strings.contains(lines[11], `99`), lines[11])
	testing.expect(t, strings.contains(lines[12], `"ok":true`) && strings.contains(lines[12], `// keep me`) && strings.contains(lines[12], `3`) && !strings.contains(lines[12], `\"b\"`), lines[12])
	testing.expect(t, strings.contains(lines[13], `"ok":true`) && strings.contains(lines[13], `"changed":false`) && strings.contains(lines[13], `# header comment`), lines[13])
}

@(test)
serve_schema_ref_mount_map :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	p_sub := write_tmp_file(t, dir, "pos.json", transmute([]u8)string(`{"type":"integer","minimum":5}`))
	defer delete(p_sub)
	mount := fmt.aprintf("https://example.com/schemas=%s", dir); defer delete(mount)
	reqs :=
		`{"id":1,"op":"check","schema":{"$ref":"https://example.com/schemas/pos.json"},"data":10}` + "\n" +
		`{"id":2,"op":"check","schema":{"$ref":"https://example.com/schemas/pos.json"},"data":2}` + "\n"

	rs := invoke({"serve", "--stdio", "--allow-files", "--schema-ref", mount}, transmute([]u8)reqs)
	defer run_out_destroy(&rs)
	testing.expectf(t, rs.code == 0, "serve mount failed: %s", rs.stderr)
	lines := strings.split_lines(strings.trim_space(rs.stdout)); defer delete(lines)
	if testing.expectf(t, len(lines) == 2, "expected 2 responses, got %d:\n%s", len(lines), rs.stdout) {
		testing.expect(t, strings.contains(lines[0], `"valid":true`), lines[0])
		testing.expect(t, strings.contains(lines[1], `"valid":false`), lines[1])
	}

	// Non-directory mount target is rejected upfront at serve startup.
	bad_mount := fmt.aprintf("https://example.com/schemas=%s", p_sub); defer delete(bad_mount)
	rb := invoke({"serve", "--stdio", "--allow-files", "--schema-ref", bad_mount}, transmute([]u8)string(`{"id":1,"op":"ping"}` + "\n"))
	defer run_out_destroy(&rb)
	testing.expect_value(t, rb.code, 2)
	testing.expect(t, strings.contains(rb.stderr, "not an accessible directory"), rb.stderr)
}
