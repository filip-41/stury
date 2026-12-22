package cli_tests

import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import "stury:engine"
import "stury:testkit"

@(test)
check_syntax_dups_and_schema :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	ok_p := write_tmp_file(t, dir, "ok.json", transmute([]u8)string(`{"a":1,"b":"hi"}`)); defer delete(ok_p)
	bad_p := write_tmp_file(t, dir, "bad.json", transmute([]u8)string(`{"a":1,"b":99,"extra":true}`)); defer delete(bad_p)
	sch_p := write_tmp_file(t, dir, "schema.json", transmute([]u8)string(`{"type":"object","required":["a"],"properties":{"a":{"type":"integer"},"b":{"type":"string"}},"additionalProperties":false}`)); defer delete(sch_p)

	ref_p := write_tmp_str(t, dir, "num.json", `{"type":"integer","minimum":5}`); defer delete(ref_p)
	top_p := write_tmp_str(t, dir, "top.json", `{"properties":{"x":{"$ref":"num.json"}}}`); defer delete(top_p)

	for tc in ([?]struct{ args: []string, stdin_text: Maybe(string), want_code: int, out_sub, err_sub: string }{
		{{"check", ok_p}, nil, 0, "", ""},
		{{"check"}, "   \n", 5, "", ""},
		{{"check", "--dups", "refuse"}, `{"a":1,"a":2}`, 5, "", ""},
		{{"check", "--schema", sch_p, ok_p}, nil, 0, "", ""},
		{{"check", "--schema", sch_p, "--max-errors", "1", "--report", "lines", bad_p}, nil, 1, "", ":1:"},
		{{"check", "--schema", sch_p, "--report", "json", bad_p}, nil, 1, `"diagnostics"`, ""},
		{{"check", "--schema", top_p, "--schema-ref", dir}, `{"x":7}`, 0, "", ""},
		{{"check", "--schema", top_p, "--schema-ref", dir}, `{"x":2}`, 1, "", ""},
	}) {
		expect_cli(t, tc.args, stdin_text = tc.stdin_text, want_code = tc.want_code, stdout_contains = tc.out_sub, stderr_contains = tc.err_sub)
	}
	{
		qp := join_path(t, dir, "quar.ndjson"); defer delete(qp)
		nd_p := write_tmp_file(t, dir, "items.ndjson", transmute([]u8)string("{\"a\":1}\n{bad\n{\"a\":\"no\"}\n")); defer delete(nd_p)
		r := invoke({"check", "--from", "ndjson", "--schema", sch_p, "--skip-bad", "--quarantine", qp, nd_p}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		qd, qerr := os.read_entire_file_from_path(qp, context.allocator); testing.expect(t, qerr == nil, "read quar")
		defer delete(qd)
		qtxt := string(qd)
		lines := strings.split_lines(strings.trim_right(qtxt, "\r\n"), context.allocator)
		defer delete(lines)
		testing.expect_value(t, len(lines), 2)
		for ln in lines {
			testing.expect(t, engine.validate(transmute([]u8)ln, engine.spec_of_id(.Json), {}) == nil, ln)
		}
		testing.expect(t, strings.contains(qtxt, "{bad") && strings.contains(qtxt, `"status":400`), qtxt)
		testing.expect(t, strings.contains(qtxt, `\"no\"`) && strings.contains(qtxt, `"status":422`), qtxt)
		testing.expect(t, strings.contains(qtxt, ":3:") && !strings.contains(qtxt, "expected expected"), qtxt)
	}
}

@(test)
fmt_pretty_compact_in_place_and_convert :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	{
		r := invoke_str({"fmt", "--indent", "4", "-S"}, `{"b":2,"a":1}`); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\n    \"a\": 1,\n    \"b\": 2\n}\n")
	}
	{
		p := write_tmp_file(t, dir, "u.json", transmute([]u8)string(`{"a":1,"b":2}`)); defer delete(p)
		rc := invoke({"fmt", "--check", p}); defer run_out_destroy(&rc); testing.expect_value(t, rc.code, 1)
		ri := invoke({"fmt", "-i", "--tab", p}); defer run_out_destroy(&ri); testing.expect_value(t, ri.code, 0)
		rc2 := invoke({"fmt", "--check", "--tab", p}); defer run_out_destroy(&rc2); testing.expect_value(t, rc2.code, 0)
		saved, rerr := os.read_entire_file_from_path(p, context.allocator); testing.expect(t, rerr == nil, "read formatted")
		defer delete(saved)
		testing.expect_value(t, string(saved), "{\n\t\"a\": 1,\n\t\"b\": 2\n}\n")
	}
	{
		r := invoke_str({"fmt", "--from", "toml", "--to", "xml"}, "[root]\nmsg = \"ok\"\n"); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stdout, "<root>") && strings.contains(r.stdout, "<msg>ok</msg>"), r.stdout)
		testing.expect(t, !strings.has_suffix(r.stdout, "\n\n"), r.stdout)
	}
	{
		rt := invoke_str({"fmt", "--from", "json", "--to", "toml"}, `{"x":{"y":1}}`); defer run_out_destroy(&rt)
		testing.expect_value(t, rt.code, 0)
		testing.expect(t, strings.contains(rt.stdout, "[x]") && strings.contains(rt.stdout, "y = 1"), rt.stdout)
		testing.expect(t, !strings.has_suffix(rt.stdout, "\n\n"), rt.stdout)
	}
	{
		rcsv := invoke_str({"fmt", "--from", "json", "--to", "csv"}, `[{"k":1,"v":"a"}]`); defer run_out_destroy(&rcsv)
		testing.expect_value(t, rcsv.code, 0)
		testing.expect_value(t, rcsv.stdout, "k,v\n1,a\n")
	}
	{
		rcbor := invoke_str({"fmt", "--from", "json", "--to", "cbor"}, `{"a":1}`); defer run_out_destroy(&rcbor)
		testing.expect_value(t, rcbor.code, 0)
		rback := invoke({"fmt", "--from", "cbor", "--to", "json", "-c"}, transmute([]u8)rcbor.stdout); defer run_out_destroy(&rback)
		testing.expect_value(t, rback.code, 0)
		testing.expect_value(t, rback.stdout, "{\"a\":1}\n")
	}
}

@(test)
edit_preserves_formatting_and_reflow :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	src := "{\n  // keep comment\n  \"a\":   1,\n  \"b\": 2\n}\n"
	{
		r := invoke_str({"edit", "--from", "jsonc", ".b = 9"}, src); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\n  // keep comment\n  \"a\":   1,\n  \"b\": 9\n}\n")
	}
	{
		r := invoke_str({"edit", "--arg", "k", "yes", ".b = $k"}, "{\"a\":1,\"b\":\"no\"}\n"); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"a\":1,\"b\":\"yes\"}\n")
	}
	{
		p := write_tmp_file(t, dir, "e.json", transmute([]u8)string("{\n  \"a\": 1\n}\n")); defer delete(p)
		rc := invoke({"edit", "--check", ".a = 2", p}); defer run_out_destroy(&rc); testing.expect_value(t, rc.code, 1)
		rd := invoke({"edit", "--diff", ".a = 2", p}); defer run_out_destroy(&rd); testing.expect_value(t, rd.code, 0)
		testing.expect(t, strings.contains(rd.stdout, "--- ") && strings.contains(rd.stdout, "+++ ") && strings.contains(rd.stdout, "-  \"a\": 1") && strings.contains(rd.stdout, "+  \"a\": 2"), rd.stdout)
		ri := invoke({"edit", "-i", ".a = 2", p}); defer run_out_destroy(&ri); testing.expect_value(t, ri.code, 0)
		got, rerr := os.read_entire_file_from_path(p, context.allocator); testing.expect(t, rerr == nil, "read edited")
		defer delete(got)
		testing.expect_value(t, string(got), "{\n  \"a\": 2\n}\n")
	}
	{
		rnd := invoke_str({"edit", "--from", "ndjson", ".a += 10"}, "{\"a\":1}\n{\"a\":2}\n"); defer run_out_destroy(&rnd)
		testing.expect_value(t, rnd.code, 0)
		testing.expect_value(t, rnd.stdout, "{\"a\":11}\n{\"a\":12}\n")
	}
	{
		rref := invoke_str({"edit", "1, 2"}, `{"a":1}`); defer run_out_destroy(&rref)
		testing.expect_value(t, rref.code, 5)
	}
	{
		rno := invoke_str({"edit", ".a = 99"}, `{"a":1,"a":2}`); defer run_out_destroy(&rno)
		testing.expect_value(t, rno.code, 5)
		testing.expect(t, strings.contains(rno.stderr, "--reflow"), rno.stderr)
		ryes := invoke_str({"edit", "--reflow", ".a = 99"}, `{"a":1,"a":2}`); defer run_out_destroy(&ryes)
		testing.expect_value(t, ryes.code, 0)
		testing.expect_value(t, ryes.stdout, `{"a":99}`)
	}
	{
		rxml := invoke_str({"edit", "--from", "xml", `.r.a.&["k"] = "2"`}, `<r><a aria-label="x">t</a></r>`); defer run_out_destroy(&rxml)
		testing.expect_value(t, rxml.code, 0)
		testing.expect_value(t, rxml.stdout, `<r><a aria-label="x" k="2">t</a></r>`)
	}
}

@(test)
diff_values_patch_shape_and_schemas :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	a_p := write_tmp_file(t, dir, "a.json", transmute([]u8)string(`{"a":1,"b":[1,2]}`)); defer delete(a_p)
	b_p := write_tmp_file(t, dir, "b.json", transmute([]u8)string(`{"a":2,"b":[2,1],"c":true}`)); defer delete(b_p)
	s1_p := write_tmp_file(t, dir, "s1.json", transmute([]u8)string(`{"type":"object","required":["a"],"properties":{"a":{"type":"integer"}},"additionalProperties":false}`)); defer delete(s1_p)
	s2_p := write_tmp_file(t, dir, "s2.json", transmute([]u8)string(`{"type":"object","required":["a","b"],"properties":{"a":{"type":"integer"},"b":{"type":"string"}},"additionalProperties":false}`)); defer delete(s2_p)
	s3_p := write_tmp_file(t, dir, "s3.json", transmute([]u8)string(`{"type":"object","required":["a"],"properties":{"a":{"type":"integer"},"b":{"type":"string"}},"additionalProperties":false}`)); defer delete(s3_p)

	{
		rs := invoke({"diff", a_p, a_p}); defer run_out_destroy(&rs); testing.expect_value(t, rs.code, 0)
		rd := invoke({"diff", a_p, b_p}); defer run_out_destroy(&rd); testing.expect_value(t, rd.code, 1)
		testing.expect(t, strings.contains(rd.stdout, ".a: 1 -> 2") && strings.contains(rd.stdout, "+ .c: true"), rd.stdout)
	}
	{
		rset := invoke({"diff", "--set", a_p, b_p}); defer run_out_destroy(&rset); testing.expect_value(t, rset.code, 1)
		testing.expect(t, !strings.contains(rset.stdout, ".b["), rset.stdout)
	}
	{
		rp := invoke({"diff", "--emit-patch", a_p, b_p}); defer run_out_destroy(&rp); testing.expect_value(t, rp.code, 1)
		testing.expect(t, strings.contains(rp.stdout, `"op": "replace"`) && strings.contains(rp.stdout, `"/a"`), rp.stdout)
	}
	{
		rsh := invoke({"diff", "--shape", a_p, b_p}); defer run_out_destroy(&rsh); testing.expect_value(t, rsh.code, 1)
		testing.expect(t, strings.contains(rsh.stdout, "backward:"), rsh.stdout)
	}
	{
		rsc := invoke({"schema", "diff", "--compat", "backward", s1_p, s2_p}); defer run_out_destroy(&rsc)
		testing.expect_value(t, rsc.code, 1)
		rsc2 := invoke({"schema", "diff", "--compat", "backward", s1_p, s3_p}); defer run_out_destroy(&rsc2)
		testing.expect_value(t, rsc2.code, 0)
	}
	{
		rj := invoke({"diff", "--report", "json", a_p, b_p}); defer run_out_destroy(&rj); testing.expect_value(t, rj.code, 1)
		testing.expect(t, strings.contains(rj.stdout, `"op":"changed"`), rj.stdout)
		k1 := write_tmp_file(t, dir, "k1.json", transmute([]u8)string(`[{"id":1,"v":"a"},{"id":2,"v":"b"}]`)); defer delete(k1)
		k2 := write_tmp_file(t, dir, "k2.json", transmute([]u8)string(`[{"id":2,"v":"b"},{"id":1,"v":"c"}]`)); defer delete(k2)
		rk := invoke({"diff", "--key", "id", k1, k2}); defer run_out_destroy(&rk); testing.expect_value(t, rk.code, 1)
		testing.expect(t, strings.contains(rk.stdout, ".v: \"a\" -> \"c\"") || strings.contains(rk.stdout, "\"a\" -> \"c\""), rk.stdout)
		f1 := write_tmp_file(t, dir, "f1.jsonc", transmute([]u8)string("/* old */\n{\"a\":1}\n")); defer delete(f1)
		f2 := write_tmp_file(t, dir, "f2.jsonc", transmute([]u8)string("/* new */\n{\"a\":1}\n")); defer delete(f2)
		rf := invoke({"diff", "--facts", f1, f2}); defer run_out_destroy(&rf); testing.expect_value(t, rf.code, 1)
		testing.expect(t, strings.contains(rf.stdout, "old") && strings.contains(rf.stdout, "new"), rf.stdout)
	}
}

@(test)
schema_infer_sample_and_odin :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	d_p := write_tmp_file(t, dir, "rows.ndjson", transmute([]u8)string("{\"id\":1,\"ok\":true}\n{\"id\":5,\"ok\":false}\n")); defer delete(d_p)
	rinf := invoke({"schema", "infer", "--ranges", d_p}); defer run_out_destroy(&rinf)
	testing.expect_value(t, rinf.code, 0)
	testing.expect(t, strings.contains(rinf.stdout, `"minimum": 1`) && strings.contains(rinf.stdout, `"maximum": 5`), rinf.stdout)

	sch_p := write_tmp_file(t, dir, "user.json", transmute([]u8)string(`{"type":"object","required":["id"],"properties":{"id":{"type":"integer","minimum":1,"maximum":9}}}`)); defer delete(sch_p)
	rsmp := invoke({"schema", "sample", "--count", "2", "--seed", "7", sch_p}); defer run_out_destroy(&rsmp)
	testing.expect_value(t, rsmp.code, 0)
	testing.expect(t, strings.contains(rsmp.stdout, `"id":`), rsmp.stdout)

	rodin := invoke({"schema", "odin", "--package", "users", "--format-assert", sch_p}); defer run_out_destroy(&rodin)
	testing.expect_value(t, rodin.code, 0)
	testing.expect(t, strings.contains(rodin.stdout, "package users") && strings.contains(rodin.stdout, "id: i64"), rodin.stdout)

	rchk := invoke_str({"check", "--schema", sch_p}, `{"id":3}`); defer run_out_destroy(&rchk)
	testing.expect_value(t, rchk.code, 0)
	rchk_bad := invoke_str({"check", "--schema", sch_p}, `{"id":99}`); defer run_out_destroy(&rchk_bad)
	testing.expect_value(t, rchk_bad.code, 1)
	rdiff := invoke({"schema", "diff", sch_p, sch_p}); defer run_out_destroy(&rdiff)
	testing.expect_value(t, rdiff.code, 0)
}

@(test)
in_place_symlink_refused_and_target_untouched :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	orig := `{"a":1,"b":2}`
	target_p := write_tmp_file(t, dir, "target.json", transmute([]u8)orig); defer delete(target_p)
	link_p := join_path(t, dir, "link.json"); defer delete(link_p)
	if os.symlink(target_p, link_p) != nil {
		return
	}

	rf := invoke({"fmt", "-i", link_p}); defer run_out_destroy(&rf)
	testing.expect_value(t, rf.code, 2)
	testing.expect(t, strings.contains(rf.stderr, "not a regular file"), rf.stderr)

	re := invoke({"edit", "-i", ".a = 9", link_p}); defer run_out_destroy(&re)
	testing.expect_value(t, re.code, 2)

	li, lerr := os.lstat(link_p, context.allocator)
	testing.expect(t, lerr == nil, "symlink still exists")
	if lerr == nil {
		testing.expect_value(t, li.type, os.File_Type.Symlink)
		os.file_info_delete(li, context.allocator)
	}
	saved, rerr := os.read_entire_file_from_path(target_p, context.allocator)
	testing.expect(t, rerr == nil, "target intact")
	defer delete(saved)
	testing.expect_value(t, string(saved), orig)
}

@(test)
fmt_edit_diff_and_schema_ref_behavior :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// `edit` handles record-dropping and multi-output filters cleanly on NDJSON.
	{
		rf := invoke_str({"edit", "--from", "ndjson", "select(.a > 1) | .a += 10"}, "{\"a\":1}\n{\"a\":2}\n"); defer run_out_destroy(&rf)
		testing.expect_value(t, rf.code, 0)
		testing.expect_value(t, rf.stdout, "{\"a\":12}\n")
		rm := invoke_str({"edit", "--from", "ndjson", ".a += 1, .a += 2"}, "{\"a\":1}\n"); defer run_out_destroy(&rm)
		testing.expect_value(t, rm.code, 0)
		testing.expect_value(t, rm.stdout, "{\"a\":2}\n{\"a\":3}\n")
	}
	// `diff --report json --facts` produces valid JSON; unused `--key` exits 2; `--from ndjson` compares records.
	{
		f1 := write_tmp_file(t, dir, "f1.jsonc", transmute([]u8)string("/* old \"quote\" */\n{\"a\":1}\n")); defer delete(f1)
		f2 := write_tmp_file(t, dir, "f2.jsonc", transmute([]u8)string("/* new */\n{\"a\":1}\n")); defer delete(f2)
		rjf := invoke({"diff", "--report", "json", "--facts", f1, f2}); defer run_out_destroy(&rjf)
		testing.expect_value(t, rjf.code, 1)
		lines := strings.split_lines(strings.trim_right(rjf.stdout, "\r\n"), context.allocator)
		defer delete(lines)
		testing.expect(t, len(lines) > 0, rjf.stdout)
		for ln in lines {
			testing.expect(t, engine.validate(transmute([]u8)ln, engine.spec_of_id(.Json), {}) == nil, ln)
		}

		k1 := write_tmp_file(t, dir, "k1.json", transmute([]u8)string(`[{"id":1},{"id":2}]`)); defer delete(k1)
		k2 := write_tmp_file(t, dir, "k2.json", transmute([]u8)string(`[{"id":1},{"id":3}]`)); defer delete(k2)
		ru := invoke({"diff", "--key", "items=id", k1, k2}); defer run_out_destroy(&ru)
		testing.expect_value(t, ru.code, 2)

		n1 := write_tmp_file(t, dir, "n1.ndjson", transmute([]u8)string("{\"a\":1}\n{\"a\":2}\n")); defer delete(n1)
		n2 := write_tmp_file(t, dir, "n2.ndjson", transmute([]u8)string("{\"a\":1}\n{\"a\":3}\n")); defer delete(n2)
		rnd_diff := invoke({"diff", "--from", "ndjson", n1, n2}); defer run_out_destroy(&rnd_diff)
		testing.expect_value(t, rnd_diff.code, 1)
		rnd_same := invoke({"diff", "--from", "ndjson", n1, n1}); defer run_out_destroy(&rnd_same)
		testing.expect_value(t, rnd_same.code, 0)
	}
	// Sibling-prefix directory traversal in `--schema-ref` (`dir/sub` vs `dir/sub_extra`) must be refused.
	{
		sub := join_path(t, dir, "sub"); defer delete(sub)
		sib := join_path(t, dir, "sub_extra"); defer delete(sib)
		testing.expect(t, os.make_directory(sub) == nil, "mkdir sub")
		testing.expect(t, os.make_directory(sib) == nil, "mkdir sib")
		sec := write_tmp_file(t, sib, "secret.json", transmute([]u8)string(`{"type":"integer"}`)); defer delete(sec)
		top := write_tmp_file(t, sub, "top.json", transmute([]u8)string(`{"properties":{"x":{"$ref":"../sub_extra/secret.json"}}}`)); defer delete(top)
		resc := invoke_str({"check", "--schema", top, "--schema-ref", sub}, `{"x":1}`); defer run_out_destroy(&resc)
		testing.expect_value(t, resc.code, 2)
		testing.expect(t, strings.contains(resc.stderr, "Schema is refused") || strings.contains(resc.stderr, "schema"), resc.stderr)
	}
}

@(test)
verbs_comments_diff_and_edit_behavior :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// `--comments` rejected on JSON schema sample (exit 2) and non-sample verbs (exit 2), emits descriptions on `--to jsonc`/`yaml`.
	{
		sch := write_tmp_file(t, dir, "sc.json", transmute([]u8)string(`{"description":"count","const":4}`)); defer delete(sch)
		rj := invoke({"schema", "sample", "--comments", sch}); defer run_out_destroy(&rj)
		testing.expect_value(t, rj.code, 2)
		testing.expect(t, strings.contains(rj.stderr, "holds no comment"), rj.stderr)

		rjc := invoke({"schema", "sample", "--to", "jsonc", "--comments", sch}); defer run_out_destroy(&rjc)
		testing.expect_value(t, rjc.code, 0)
		testing.expect_value(t, rjc.stdout, "// count\n4\n")

		obj_sch := write_tmp_file(t, dir, "obj_sc.json", transmute([]u8)string(
			`{"description":"user record","type":"object","required":["age"],"properties":{"age":{"description":"years old","const":30}}}`,
		)); defer delete(obj_sch)
		rjc_obj := invoke({"schema", "sample", "--to", "jsonc", "--indent", "2", "--comments", obj_sch}); defer run_out_destroy(&rjc_obj)
		testing.expect_value(t, rjc_obj.code, 0)
		testing.expect(t, strings.contains(rjc_obj.stdout, "// user record\n") && strings.contains(rjc_obj.stdout, "// years old\n"), rjc_obj.stdout)

		ryml_obj := invoke({"schema", "sample", "--to", "yaml", "--comments", obj_sch}); defer run_out_destroy(&ryml_obj)
		testing.expect_value(t, ryml_obj.code, 0)
		testing.expect(t, strings.contains(ryml_obj.stdout, "# user record\n") && strings.contains(ryml_obj.stdout, "# years old\n"), ryml_obj.stdout)

		rf := invoke_str({"fmt", "--comments"}, `{}`); defer run_out_destroy(&rf)
		testing.expect_value(t, rf.code, 2)

		// `schema sample --depth`: default 8 succeeds on depth-6 schema; `--depth 2` fails; out-of-range/non-sample rejected.
		deep_sch := write_tmp_file(t, dir, "deep6.json", transmute([]u8)string(
			`{"type":"object","required":["a"],"properties":{"a":{"type":"object","required":["b"],"properties":{"b":{"type":"object","required":["c"],"properties":{"c":{"type":"object","required":["d"],"properties":{"d":{"type":"object","required":["e"],"properties":{"e":{"type":"object","required":["f"],"properties":{"f":{"type":"integer","const":7}}}}}}}}}}}}}`,
		)); defer delete(deep_sch)
		rd_def := invoke({"schema", "sample", deep_sch}); defer run_out_destroy(&rd_def)
		testing.expectf(t, rd_def.code == 0 && strings.contains(rd_def.stdout, `"f":7`), "code=%d out=%q err=%q", rd_def.code, rd_def.stdout, rd_def.stderr)
		rd_exp := invoke({"schema", "sample", "--depth", "10", deep_sch}); defer run_out_destroy(&rd_exp)
		testing.expectf(t, rd_exp.code == 0 && strings.contains(rd_exp.stdout, `"f":7`), "code=%d out=%q err=%q", rd_exp.code, rd_exp.stdout, rd_exp.stderr)
		rd_bad0 := invoke({"schema", "sample", "--depth", "0", deep_sch}); defer run_out_destroy(&rd_bad0)
		testing.expect_value(t, rd_bad0.code, 2)
		rd_bad33 := invoke({"schema", "sample", "--depth", "33", deep_sch}); defer run_out_destroy(&rd_bad33)
		testing.expect_value(t, rd_bad33.code, 2)
		rd_scope := invoke_str({"fmt", "--depth", "4"}, `{}`); defer run_out_destroy(&rd_scope)
		testing.expect_value(t, rd_scope.code, 2)
		rd_chk := invoke({"schema", "check", deep_sch}); defer run_out_destroy(&rd_chk)
		testing.expect_value(t, rd_chk.code, 2)
		testing.expect(t, strings.contains(rd_chk.stderr, "stury check --schema"), rd_chk.stderr)
	}

	// `stury schema diff` compares two schemas directly; the old `diff --schema`/`schema diff --schema` spelling is rejected with a hint, and `--report json` emits JSON lines (or CI JSON with `--compat`).
	{
		s_int := write_tmp_file(t, dir, "s_int.json", transmute([]u8)string(`{"type":"integer"}`)); defer delete(s_int)
		s_num := write_tmp_file(t, dir, "s_num.json", transmute([]u8)string(`{"type":"number"}`)); defer delete(s_num)

		rok := invoke({"schema", "diff", "--compat", "backward", s_int, s_num}); defer run_out_destroy(&rok)
		testing.expect_value(t, rok.code, 0)
		testing.expect(t, strings.contains(rok.stdout, "backward: Yes"), rok.stdout)

		rbrk := invoke({"schema", "diff", "--compat", "backward", s_num, s_int}); defer run_out_destroy(&rbrk)
		testing.expect_value(t, rbrk.code, 1)
		testing.expect(t, strings.contains(rbrk.stdout, "backward: No"), rbrk.stdout)

		rflag := invoke({"schema", "diff", "--schema", "--compat", "backward", s_int, s_num}); defer run_out_destroy(&rflag)
		testing.expect_value(t, rflag.code, 2)
		testing.expect(t, strings.contains(rflag.stderr, "schema diff"), rflag.stderr)

		rnd := invoke({"schema", "diff", "--report", "json", s_num, s_int}); defer run_out_destroy(&rnd)
		testing.expect_value(t, rnd.code, 1)
		testing.expect(t, strings.contains(rnd.stdout, `"keyword":`) && strings.contains(rnd.stdout, `"effect":`), rnd.stdout)
		testing.expect(t, strings.contains(rnd.stdout, `"backward":{"verdict":"No"`), rnd.stdout)

		rci_brk := invoke({"schema", "diff", "--compat", "backward", "--report", "json", s_num, s_int}); defer run_out_destroy(&rci_brk)
		testing.expect_value(t, rci_brk.code, 1)
		testing.expect(t, strings.contains(rci_brk.stdout, `"compat.breaking"`), rci_brk.stdout)

		rci_ok := invoke({"schema", "diff", "--compat", "backward", "--report", "json", s_int, s_num}); defer run_out_destroy(&rci_ok)
		testing.expect_value(t, rci_ok.code, 0)
		testing.expect(t, strings.contains(rci_ok.stdout, `"diagnostics": []`), rci_ok.stdout)
	}

	// Missing input files in `schema infer`, `diff --shape`, and `schema diff` exit `2` (usage/open), not `5`.
	{
		missing := join_path(t, dir, "does_not_exist.json"); defer delete(missing)
		real_f := write_tmp_file(t, dir, "real.json", transmute([]u8)string(`{"x":1}`)); defer delete(real_f)
		sch := write_tmp_file(t, dir, "s.json", transmute([]u8)string(`{"type":"object"}`)); defer delete(sch)

		ri := invoke({"schema", "infer", missing}); defer run_out_destroy(&ri)
		testing.expect_value(t, ri.code, 2)

		rsh := invoke({"diff", "--shape", real_f, missing}); defer run_out_destroy(&rsh)
		testing.expect_value(t, rsh.code, 2)

		rds := invoke({"schema", "diff", sch, missing}); defer run_out_destroy(&rds)
		testing.expect_value(t, rds.code, 2)
	}

	// `edit --diff --from ndjson` builds framed diff documents cleanly, and preserves leading text before dropped record 0.
	{
		red := invoke_str({"edit", "--diff", "--from", "ndjson", ".a += 10"}, "{\"a\":1}\n{\"a\":2}\n"); defer run_out_destroy(&red)
		testing.expect_value(t, red.code, 0)
		testing.expect(t, strings.contains(red.stdout, "--- ") && strings.contains(red.stdout, "+++ ") && strings.contains(red.stdout, "-{\"a\":1}") && strings.contains(red.stdout, "+{\"a\":11}") && strings.contains(red.stdout, "+{\"a\":12}"), red.stdout)

		rlead := invoke_str({"edit", "--from", "ndjson", "select(.a > 1)"}, "\n\n{\"a\":1}\n{\"a\":2}\n"); defer run_out_destroy(&rlead)
		testing.expect_value(t, rlead.code, 0)
		testing.expect_value(t, rlead.stdout, "\n\n{\"a\":2}\n")
	}
}

@(test)
schema_ref_symlink_escape_and_non_json_refs :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. Symlink inside `--schema-ref` pointing outside the containment dir (file or directory) must be refused;
	// a symlink resolving inside the containment dir remains allowed.
	{
		sub := join_path(t, dir, "sub"); defer delete(sub)
		out_dir := join_path(t, dir, "outside"); defer delete(out_dir)
		testing.expect(t, os.make_directory(sub) == nil, "mkdir sub")
		testing.expect(t, os.make_directory(out_dir) == nil, "mkdir outside")

		secret := write_tmp_file(t, out_dir, "secret.json", transmute([]u8)string(`{"type":"integer","minimum":10}`)); defer delete(secret)
		inside := write_tmp_file(t, sub, "inside.json", transmute([]u8)string(`{"type":"integer","minimum":5}`)); defer delete(inside)

		link_escape := join_path(t, sub, "escape.json"); defer delete(link_escape)
		if os.symlink(secret, link_escape) == nil {
			top_esc := write_tmp_file(t, sub, "top_esc.json", transmute([]u8)string(`{"properties":{"x":{"$ref":"escape.json"}}}`)); defer delete(top_esc)
			resc := invoke_str({"check", "--schema", top_esc, "--schema-ref", sub}, `{"x":20}`); defer run_out_destroy(&resc)
			testing.expect_value(t, resc.code, 2)
			testing.expect(t, strings.contains(resc.stderr, "escape.json"), resc.stderr)
		}

		dir_escape := join_path(t, sub, "dir_escape"); defer delete(dir_escape)
		if os.symlink(out_dir, dir_escape) == nil {
			top_desc := write_tmp_file(t, sub, "top_desc.json", transmute([]u8)string(`{"properties":{"x":{"$ref":"dir_escape/secret.json"}}}`)); defer delete(top_desc)
			rdesc := invoke_str({"check", "--schema", top_desc, "--schema-ref", sub}, `{"x":20}`); defer run_out_destroy(&rdesc)
			testing.expect_value(t, rdesc.code, 2)
		}

		link_ok := join_path(t, sub, "good_link.json"); defer delete(link_ok)
		if os.symlink(inside, link_ok) == nil {
			top_ok := write_tmp_file(t, sub, "top_ok.json", transmute([]u8)string(`{"properties":{"x":{"$ref":"good_link.json"}}}`)); defer delete(top_ok)
			rpass := invoke_str({"check", "--schema", top_ok, "--schema-ref", sub}, `{"x":7}`); defer run_out_destroy(&rpass)
			testing.expect_value(t, rpass.code, 0)
			rfail := invoke_str({"check", "--schema", top_ok, "--schema-ref", sub}, `{"x":2}`); defer run_out_destroy(&rfail)
			testing.expect_value(t, rfail.code, 1)
		}
	}

	// 2. YAML schema with vendored JSON meta-schema + external YAML `$ref` + cross-format JSON `$ref`.
	{
		ydir := join_path(t, dir, "yaml_refs"); defer delete(ydir)
		testing.expect(t, os.make_directory(ydir) == nil, "mkdir yaml_refs")

		defs_y := write_tmp_file(t, ydir, "defs.yaml", transmute([]u8)string("type: integer\nminimum: 5\n")); defer delete(defs_y)
		common_j := write_tmp_file(t, ydir, "common.json", transmute([]u8)string(`{"type":"string","minLength":2}`)); defer delete(common_j)
		top_y := write_tmp_file(t, ydir, "top.yaml", transmute([]u8)string(
			"$schema: https://json-schema.org/draft/2020-12/schema\n" +
			"type: object\n" +
			"required:\n  - x\n  - name\n" +
			"properties:\n" +
			"  x:\n    $ref: defs.yaml\n" +
			"  name:\n    $ref: common.json\n",
		)); defer delete(top_y)

		ry_ok := invoke_str({"check", "--schema", top_y}, `{"x":7,"name":"ok"}`); defer run_out_destroy(&ry_ok)
		testing.expectf(t, ry_ok.code == 0, "yaml ref pass: code=%d stderr=%q", ry_ok.code, ry_ok.stderr)
		ry_bad_x := invoke_str({"check", "--schema", top_y}, `{"x":2,"name":"ok"}`); defer run_out_destroy(&ry_bad_x)
		testing.expect_value(t, ry_bad_x.code, 1)
		ry_bad_n := invoke_str({"check", "--schema", top_y}, `{"x":7,"name":"a"}`); defer run_out_destroy(&ry_bad_n)
		testing.expect_value(t, ry_bad_n.code, 1)

		// YAML schema explicitly referencing a vendored JSON meta-schema (`sopts.meta` must remain JSON).
		meta_y := write_tmp_file(t, ydir, "meta_ref.yaml", transmute([]u8)string(
			"$schema: https://json-schema.org/draft/2020-12/schema\n" +
			"$ref: https://json-schema.org/draft/2020-12/schema\n",
		)); defer delete(meta_y)
		rm_ok := invoke_str({"check", "--schema", meta_y}, `{"type":"string"}`); defer run_out_destroy(&rm_ok)
		testing.expectf(t, rm_ok.code == 0, "yaml vendored meta-schema ref: code=%d stderr=%q", rm_ok.code, rm_ok.stderr)
		rm_bad := invoke_str({"check", "--schema", meta_y}, `{"type":123}`); defer run_out_destroy(&rm_bad)
		testing.expect_value(t, rm_bad.code, 1)
	}

	// 3. TOML schema with external TOML `$ref` and vendored JSON meta-schema.
	{
		tdir := join_path(t, dir, "toml_refs"); defer delete(tdir)
		testing.expect(t, os.make_directory(tdir) == nil, "mkdir toml_refs")

		defs_t := write_tmp_file(t, tdir, "defs.toml", transmute([]u8)string("type = \"integer\"\nminimum = 10\n")); defer delete(defs_t)
		top_t := write_tmp_file(t, tdir, "top.toml", transmute([]u8)string(
			"\"$schema\" = \"https://json-schema.org/draft/2020-12/schema\"\n" +
			"type = \"object\"\n" +
			"required = [\"n\"]\n" +
			"[properties.n]\n" +
			"\"$ref\" = \"defs.toml\"\n",
		)); defer delete(top_t)

		rt_ok := invoke_str({"check", "--schema", top_t}, `{"n":15}`); defer run_out_destroy(&rt_ok)
		testing.expectf(t, rt_ok.code == 0, "toml ref pass: code=%d stderr=%q", rt_ok.code, rt_ok.stderr)
		rt_bad := invoke_str({"check", "--schema", top_t}, `{"n":3}`); defer run_out_destroy(&rt_bad)
		testing.expect_value(t, rt_bad.code, 1)
	}

	// 4. End-to-end CLI non-finite output: YAML/TOML preserve NaN/±Inf while JSON keeps jq 1.8.2 semantics.
	{
		ry := invoke_str({"-n", "--to", "yaml", `{a: nan, b: infinite, c: -infinite}`}, ""); defer run_out_destroy(&ry)
		testing.expectf(t, ry.code == 0, "yaml non-finite: code=%d stderr=%q", ry.code, ry.stderr)
		testing.expect(t, strings.contains(ry.stdout, ".nan") && strings.contains(ry.stdout, ".inf") && strings.contains(ry.stdout, "-.inf"), ry.stdout)

		rt := invoke_str({"-n", "--to", "toml", `{a: nan, b: infinite, c: -infinite}`}, ""); defer run_out_destroy(&rt)
		testing.expectf(t, rt.code == 0, "toml non-finite: code=%d stderr=%q", rt.code, rt.stderr)
		testing.expect(t, strings.contains(rt.stdout, "nan") && strings.contains(rt.stdout, "inf") && strings.contains(rt.stdout, "-inf"), rt.stdout)

		rj_nan := invoke_str({"-n", "-c", `nan`}, ""); defer run_out_destroy(&rj_nan)
		testing.expect_value(t, rj_nan.code, 0)
		testing.expect_value(t, rj_nan.stdout, "null\n")

		rj_inf := invoke_str({"-n", "-c", `infinite`}, ""); defer run_out_destroy(&rj_inf)
		testing.expect_value(t, rj_inf.code, 0)
		testing.expect_value(t, rj_inf.stdout, "1.7976931348623157e+308\n")
	}
}

@(test)
csv_array_output_html_attr_diff_and_yaml_reflow :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. Query `--to csv` accepts arrays of row objects/arrays, empty tables, and multi-output streams.
	{
		rows := `[{"a":1,"b":"x"},{"a":2,"b":"y"}]`
		rfmt := invoke_str({"fmt", "--from", "json", "--to", "csv"}, rows); defer run_out_destroy(&rfmt)
		rq := invoke_str({"--from", "json", "--to", "csv", "."}, rows); defer run_out_destroy(&rq)
		testing.expect_value(t, rfmt.code, 0)
		testing.expect_value(t, rq.code, 0)
		testing.expect_value(t, rq.stdout, rfmt.stdout)

		raa := invoke_str({"--from", "json", "--to", "csv", "."}, `[[1,2],[3,4]]`); defer run_out_destroy(&raa)
		testing.expect_value(t, raa.code, 0)
		testing.expect_value(t, raa.stdout, "1,2\n3,4\n")

		rempty := invoke_str({"--from", "json", "--to", "csv", "."}, `[]`); defer run_out_destroy(&rempty)
		testing.expect_value(t, rempty.code, 0)
		testing.expect_value(t, rempty.stdout, "")

		rmulti := invoke_str({"-n", "--to", "csv", `[{"a":1}], []`}, ""); defer run_out_destroy(&rmulti)
		testing.expect_value(t, rmulti.code, 0)
		testing.expect_value(t, rmulti.stdout, "a\n1\n")

		rsingle := invoke_str({"--from", "json", "--to", "csv", "."}, `[1,"hi"]`); defer run_out_destroy(&rsingle)
		testing.expect_value(t, rsingle.code, 0)
		testing.expect_value(t, rsingle.stdout, "1,hi\n")
	}

	// 2. HTML attribute-only edits (including multiline values) show up in `edit --diff` and default `diff`.
	{
		h1 := write_tmp_file(t, dir, "a.html", transmute([]u8)string(`<a class="ad" href="/x" title="a&#10;b">buy</a>`)); defer delete(h1)
		h2 := write_tmp_file(t, dir, "b.html", transmute([]u8)string(`<a class="ad" href="/sale" title="a&#10;c">buy</a>`)); defer delete(h2)
		h3 := write_tmp_file(t, dir, "c.html", transmute([]u8)string(`<a class="ad" href="/x" title="a&#10;">buy</a>`)); defer delete(h3)
		h4 := write_tmp_file(t, dir, "d.html", transmute([]u8)string(`<a class="ad" href="/x" title="a">buy</a>`)); defer delete(h4)

		red := invoke({"edit", "--diff", `(css("a.ad") | .&href) = "/sale"`, h1}); defer run_out_destroy(&red)
		testing.expectf(t, red.code == 0, "edit --diff html: code=%d stderr=%q", red.code, red.stderr)
		testing.expectf(t, strings.contains(red.stdout, "--- ") && strings.contains(red.stdout, `href="/x"`) && strings.contains(red.stdout, `+`+`<a class="ad" href="/sale"`), "expected unified html diff, got: %q", red.stdout)

		rd := invoke({"diff", h1, h2}); defer run_out_destroy(&rd)
		testing.expectf(t, rd.code == 1, "diff html attr-only: code=%d stdout=%q stderr=%q", rd.code, rd.stdout, rd.stderr)
		testing.expectf(t, strings.contains(rd.stdout, `.&href: "/x" -> "/sale"`), "expected .&href diff, got: %q", rd.stdout)
		testing.expectf(t, strings.contains(rd.stdout, `.&title: "a\nb" -> "a\nc"`), "expected multiline .&title diff, got: %q", rd.stdout)

		rd_nl := invoke({"diff", h3, h4}); defer run_out_destroy(&rd_nl)
		testing.expect_value(t, rd_nl.code, 1)
		testing.expectf(t, strings.contains(rd_nl.stdout, `.&title: "a\n" -> "a"`), "expected trailing-newline .&title diff, got: %q", rd_nl.stdout)

		rdj := invoke({"diff", "--report", "json", h1, h2}); defer run_out_destroy(&rdj)
		testing.expect_value(t, rdj.code, 1)
		testing.expect(t, strings.contains(rdj.stdout, `"fact":"attribute"`), rdj.stdout)
	}

	// 3. YAML anchor/alias refusal explains `--reflow` unsharing semantics.
	{
		ry := invoke_str({"edit", "--from", "yaml", ".base.x = 9"}, "base: &b\n  x: 1\ncopy: *b\n"); defer run_out_destroy(&ry)
		testing.expect_value(t, ry.code, 5)
		testing.expectf(t, strings.contains(ry.stderr, "--reflow") && strings.contains(ry.stderr, "unshare"), "expected reflow unshare hint: %q", ry.stderr)
	}
}

@(test)
check_schema_csv_tsv_quarantine_and_refs :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. Non-schema files in JSON, YAML, TOML, XML (including Draft-4-only `"id"` on default 2020-12) are rejected with exit 2.
	data_f := write_tmp_file(t, dir, "data.json", transmute([]u8)string(`{"a":1}`)); defer delete(data_f)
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

	// 2. CSV/TSV schema validation checks the whole table, catching invalid cells across file, stdin, `--no-header`, and TSV.
	cities := write_tmp_file(t, dir, "cities.csv", transmute([]u8)string("city,country,population\nOslo,NO,700000\nStockholm,SE,980000\n")); defer delete(cities)
	bad_csv := write_tmp_file(t, dir, "bad.csv", transmute([]u8)string("city,country,population\nOslo,NO,abc\n")); defer delete(bad_csv)

	rinf := invoke({"schema", "infer", "--infer", cities}); defer run_out_destroy(&rinf)
	testing.expect_value(t, rinf.code, 0)
	sch := write_tmp_file(t, dir, "cities.schema.json", transmute([]u8)rinf.stdout); defer delete(sch)

	nh_sch := write_tmp_str(t, dir, "nh.schema.json", `{"type":"array","items":{"type":"array","prefixItems":[{"type":"string"},{"type":"integer"}]}}`); defer delete(nh_sch)
	obj_sch := write_tmp_str(t, dir, "obj.schema.json", `{"type":"object","required":["city"]}`); defer delete(obj_sch)
	f_dup := write_tmp_str(t, dir, "dup.csv", "a,a,b\n1,2,3\n"); defer delete(f_dup)

	for tc in ([?]struct{ args: []string, stdin_text: Maybe(string), want_code: int, want_out: Maybe(string), err_sub: string }{
		{{"check", "--infer", "--schema", sch, cities}, nil, 0, nil, ""},
		{{"check", "--schema", sch, bad_csv}, nil, 1, nil, "/0/population"},
		{{"check", "--infer", "--schema", sch, bad_csv}, nil, 1, nil, "/0/population"},
		{{"check", "--from", "csv", "--infer", "--schema", sch}, "city,country,population\nOslo,NO,700000\n", 0, nil, ""},
		{{"check", "--from", "csv", "--infer", "--schema", sch}, "city,country,population\nOslo,NO,abc\n", 1, nil, ""},
		{{"check", "--from", "csv", "--no-header", "--infer", "--schema", nh_sch}, "Oslo,700000\n", 0, nil, ""},
		{{"check", "--from", "csv", "--no-header", "--infer", "--schema", nh_sch}, "Oslo,abc\n", 1, nil, ""},
		{{"check", "--schema", obj_sch, cities}, nil, 1, nil, ""},
		{{"check", "--from", "tsv", "--infer", "--schema", sch}, "city\tcountry\tpopulation\nOslo\tNO\t700000\n", 0, nil, ""},
		{{"check", "--from", "tsv", "--infer", "--schema", sch}, "city\tcountry\tpopulation\nOslo\tNO\tabc\n", 1, nil, ""},
		// 3. CSV duplicate headers refused by default, allowed with `--dups last`/`first`.
		{{"-c", ".", f_dup}, nil, 5, nil, ""},
		{{"check", f_dup}, nil, 5, nil, ""},
		{{"--dups", "last", "-c", ".", f_dup}, nil, 0, "{\"a\":\"2\",\"b\":\"3\"}\n", ""},
		{{"--dups", "first", "-c", ".", f_dup}, nil, 0, "{\"a\":\"1\",\"b\":\"3\"}\n", ""},
	}) {
		expect_cli(t, tc.args, stdin_text = tc.stdin_text, want_code = tc.want_code, want_stdout = tc.want_out, stderr_contains = tc.err_sub)
	}

	// 4. `stury check` on interactive TTY exits 2 with usage, and `check --seq --report json` passes on empty input.
	{
		rtty := invoke({"check"}, nil, stdout_tty = true, stdin_tty = true); defer run_out_destroy(&rtty)
		testing.expect_value(t, rtty.code, 2)
		testing.expect_value(t, rtty.stdout, "")
		testing.expect(t, strings.contains(rtty.stderr, "stury check"), rtty.stderr)

		rseqb := invoke_str({"check", "--seq", "--schema", obj_sch, "--report", "json"}, ""); defer run_out_destroy(&rseqb)
		testing.expect_value(t, rseqb.code, 0)
		testing.expect(t, strings.contains(rseqb.stdout, `"diagnostics": []`), rseqb.stdout)
	}

	// 5. `check --quarantine` emits passing records to stdout, writes bad/invalid records to quarantine, and prints summary.
	{
		qsch := write_tmp_file(t, dir, "s_q.json", transmute([]u8)string(`{"type":"object","properties":{"a":{"type":"integer"}},"required":["a"]}`)); defer delete(qsch)
		nd := write_tmp_file(t, dir, "r.ndjson", transmute([]u8)string("{\"a\":1}\n{bad}\n{\"a\":\"x\"}\n{\"a\":2}\n")); defer delete(nd)
		qp := join_path(t, dir, "q.ndjson"); defer delete(qp)
		rq := invoke({"check", "--quarantine", qp, "--schema", qsch, "--from", "ndjson", nd}); defer run_out_destroy(&rq)
		testing.expect_value(t, rq.code, 5)
		testing.expect_value(t, rq.stdout, "{\"a\":1}\n{\"a\":2}\n")
		testing.expect(t, strings.contains(rq.stderr, "1 bad record skipped"), rq.stderr)
		qbytes, qerr := os.read_entire_file_from_path(qp, context.allocator)
		testing.expect(t, qerr == nil, "read quarantine file")
		defer delete(qbytes)
		qstr := string(qbytes)
		testing.expect(t, strings.contains(qstr, `"record":2`) && strings.contains(qstr, `"record":3`), qstr)
	}

	// 6. Relative `$ref`, `--schema-ref DIR`, `--schema-ref URL=DIR` offline mount, and self-referential `$vocabulary`.
	{
		sub_dir := join_path(t, dir, "sub"); defer delete(sub_dir)
		_ = os.make_directory(sub_dir)
		root_int := write_tmp_file(t, dir, "int.json", transmute([]u8)string(`{"type":"integer"}`)); defer delete(root_int)
		sub_int := write_tmp_file(t, sub_dir, "int.json", transmute([]u8)string(`{"type":"string"}`)); defer delete(sub_int)
		sub_rel := write_tmp_file(t, sub_dir, "rel.json", transmute([]u8)string(`{"$ref":"int.json"}`)); defer delete(sub_rel)
		sub_up := write_tmp_file(t, sub_dir, "up.json", transmute([]u8)string(`{"$ref":"../int.json"}`)); defer delete(sub_up)
		one := write_tmp_file(t, dir, "one.json", transmute([]u8)string("1")); defer delete(one)

		rref1 := invoke({"check", "--schema", sub_rel, one}); defer run_out_destroy(&rref1)
		testing.expect_value(t, rref1.code, 1)
		rref2 := invoke({"check", "--schema", sub_rel, "--schema-ref", dir, one}); defer run_out_destroy(&rref2)
		testing.expect_value(t, rref2.code, 1)
		rref3 := invoke({"check", "--schema", sub_up, one}); defer run_out_destroy(&rref3)
		testing.expect_value(t, rref3.code, 2)
		rref4 := invoke({"check", "--schema", sub_up, "--schema-ref", dir, one}); defer run_out_destroy(&rref4)
		testing.expect_value(t, rref4.code, 0)

		rem_dir := join_path(t, dir, "remotes"); defer delete(rem_dir)
		testing.expect(t, os.make_directory(rem_dir) == nil)
		rf := write_tmp_file(t, rem_dir, "int.json", transmute([]u8)string(`{"type":"integer","minimum":5}`)); defer delete(rf)
		sf := write_tmp_file(t, dir, "remote_ref.json", transmute([]u8)string(`{"$schema":"https://json-schema.org/draft/2020-12/schema","$ref":"http://localhost:1234/int.json"}`)); defer delete(sf)
		sm := write_tmp_file(t, dir, "self_meta.json", transmute([]u8)string(`{"$id":"https://example.com/m","$schema":"https://example.com/m","$vocabulary":{"https://json-schema.org/draft/2020-12/vocab/core":true,"https://json-schema.org/draft/2020-12/vocab/validation":true,"https://json-schema.org/draft/2020-12/vocab/format-assertion":true},"type":"string","format":"email"}`)); defer delete(sm)

		mount := strings.concatenate({"http://localhost:1234/=", rem_dir}); defer delete(mount)
		r_pass := invoke_str({"check", "--schema", sf, "--schema-ref", mount}, `10`); defer run_out_destroy(&r_pass)
		testing.expect_value(t, r_pass.code, 0)
		r_fail := invoke_str({"check", "--schema", sf, "--schema-ref", mount}, `2`); defer run_out_destroy(&r_fail)
		testing.expect_value(t, r_fail.code, 1)

		// A relative `URL_PREFIX=DIR` mount must resolve exactly like the absolute form.
		cwd, cwd_err := os.get_working_directory(context.allocator)
		defer if cwd_err == nil { delete(cwd) }
		testing.expect(t, cwd_err == nil, "get working directory")
		if cwd_err == nil {
			depth :: proc "contextless" (p: string) -> int {
				n := 0
				for c in p { if c == '/' || c == '\\' { n += 1 } }
				return n
			}
			// `mount + rel(cwd, mount)` lexically cancels back to `mount` whenever `mount`
			// is not deeper than `cwd`, hiding the bug; nest until it is deeper.
			mount_probe := rem_dir
			mount_probe_owned := false
			defer if mount_probe_owned { delete(mount_probe) }
			for depth(mount_probe) <= depth(cwd) {
				next := join_path(t, mount_probe, "nested")
				if mount_probe_owned { delete(mount_probe) }
				mount_probe, mount_probe_owned = next, true
				testing.expect(t, os.make_directory(mount_probe) == nil, "make nested mount directory")
			}
			rel_target := write_tmp_file(t, mount_probe, "rel_int.json", transmute([]u8)string(`{"type":"integer","minimum":5}`)); defer delete(rel_target)
			rel_sf := write_tmp_file(t, dir, "remote_ref_rel.json", transmute([]u8)string(`{"$schema":"https://json-schema.org/draft/2020-12/schema","$ref":"http://localhost:1234/rel_int.json"}`)); defer delete(rel_sf)
			if rel_dir, rel_err := filepath.rel(cwd, mount_probe, context.allocator); rel_err == filepath.Relative_Error.None {
				defer delete(rel_dir)
				rel_mount := strings.concatenate({"http://localhost:1234/=", rel_dir}); defer delete(rel_mount)
				r_rel_pass := invoke_str({"check", "--schema", rel_sf, "--schema-ref", rel_mount}, `10`); defer run_out_destroy(&r_rel_pass)
				testing.expectf(t, r_rel_pass.code == 0, "relative mount pass: code=%d stderr=%q", r_rel_pass.code, r_rel_pass.stderr)
				r_rel_fail := invoke_str({"check", "--schema", rel_sf, "--schema-ref", rel_mount}, `2`); defer run_out_destroy(&r_rel_fail)
				testing.expectf(t, r_rel_fail.code == 1, "relative mount fail: code=%d stderr=%q", r_rel_fail.code, r_rel_fail.stderr)
			}
		}
		r_vocab := invoke_str({"check", "--schema", sm}, `"not-an-email"`); defer run_out_destroy(&r_vocab)
		testing.expect_value(t, r_vocab.code, 1)
	}
}

@(test)
fmt_and_check_dups_conversion_diff_and_schema_details :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. `check`/`fmt --dups refuse` and `--dups all` across JSON, YAML, NDJSON, and stdin.
	{
		c_json := write_tmp_file(t, dir, "clean.json", transmute([]u8)string("{\"a\":1}\n")); defer delete(c_json)
		d_json := write_tmp_file(t, dir, "dups.json", transmute([]u8)string("{\"a\":1,\"a\":2}\n")); defer delete(d_json)
		c_yaml := write_tmp_file(t, dir, "clean.yaml", transmute([]u8)string("a: 1\n")); defer delete(c_yaml)
		d_yaml := write_tmp_file(t, dir, "dups.yaml", transmute([]u8)string("a: 1\na: 2\n")); defer delete(d_yaml)
		c_nd := write_tmp_file(t, dir, "clean.ndjson", transmute([]u8)string("{\"a\":1}\n{\"b\":2}\n")); defer delete(c_nd)
		d_nd := write_tmp_file(t, dir, "dups.ndjson", transmute([]u8)string("{\"a\":1,\"a\":2}\n{\"b\":2}\n")); defer delete(d_nd)

		for p in ([?]string{c_json, c_yaml, c_nd}) {
			for verb in ([?]string{"check", "fmt"}) {
				for mode in ([?]string{"refuse", "all"}) {
					r := invoke({verb, "--dups", mode, p}); defer run_out_destroy(&r)
					testing.expectf(t, r.code == 0, "%s --dups %s %s: code=%d stderr=%q", verb, mode, p, r.code, r.stderr)
				}
			}
		}
		for p in ([?]string{d_json, d_yaml, d_nd}) {
			for verb in ([?]string{"check", "fmt"}) {
				r := invoke({verb, "--dups", "refuse", p}); defer run_out_destroy(&r)
				testing.expectf(t, r.code == 5, "%s --dups refuse %s: code=%d stderr=%q", verb, p, r.code, r.stderr)
			}
			ra := invoke({"fmt", "--dups", "all", p}); defer run_out_destroy(&ra)
			testing.expectf(t, ra.code == 0, "fmt --dups all %s: code=%d stderr=%q", p, ra.code, ra.stderr)
		}
		rca := invoke({"check", "--dups", "all", d_json}); defer run_out_destroy(&rca)
		testing.expect_value(t, rca.code, 0)
		rs_ok := invoke_str({"check", "--dups", "refuse"}, `{"a":1}`); defer run_out_destroy(&rs_ok)
		testing.expect_value(t, rs_ok.code, 0)
	}

	// 2. `fmt --to csv|tsv` and `fmt` CSV/TSV -> YAML and NDJSON.
	{
		rows_json := write_tmp_str(t, dir, "rows.json", `[{"a":1,"b":"x"},{"a":2,"b":"y"}]`); defer delete(rows_json)
		rows_nd := write_tmp_str(t, dir, "rows.ndjson", "{\"a\":1,\"b\":\"x\"}\n{\"a\":2,\"b\":\"y\"}\n"); defer delete(rows_nd)
		csv_f := write_tmp_str(t, dir, "x.csv", "a,b\n1,2\n3,4\n"); defer delete(csv_f)
		tsv_f := write_tmp_str(t, dir, "x.tsv", "a\tb\n1\t2\n3\t4\n"); defer delete(tsv_f)
		empty_csv := write_tmp_str(t, dir, "empty.csv", "a,b\n"); defer delete(empty_csv)

		for tc in ([?]struct{ args: []string, stdin_text: Maybe(string), want: string }{
			{{"fmt", "--to", "csv", rows_json}, nil, "a,b\n1,x\n2,y\n"},
			{{"fmt", "--to", "tsv", rows_json}, nil, "a\tb\n1\tx\n2\ty\n"},
			{{"fmt", "--to", "csv", rows_nd}, nil, "a,b\n1,x\n2,y\n"},
			{{"fmt", "--to", "tsv", rows_nd}, nil, "a\tb\n1\tx\n2\ty\n"},
			{{"fmt", "--from", "json", "--to", "csv"}, `[[1,2],[3,4]]`, "1,2\n3,4\n"},
			{{"fmt", "--from", "ndjson", "--to", "csv"}, "[1,2]\n[3,4]\n", "1,2\n3,4\n"},
			{{"fmt", "--from", "yaml", "--to", "csv"}, "- a: 1\n  b: x\n- a: 2\n  b: y\n", "a,b\n1,x\n2,y\n"},
			{{"fmt", "--from", "json", "--to", "csv"}, `[]`, ""},
			{{"fmt", "--from", "ndjson", "--to", "csv", "--grow-header"}, "{\"a\":1}\n{\"a\":2,\"b\":\"y\"}\n", "a,b\n1,\n2,y\n"},
			{{"fmt", "--to", "ndjson", csv_f}, nil, "{\"a\":\"1\",\"b\":\"2\"}\n{\"a\":\"3\",\"b\":\"4\"}\n"},
			{{"fmt", "--to", "ndjson", tsv_f}, nil, "{\"a\":\"1\",\"b\":\"2\"}\n{\"a\":\"3\",\"b\":\"4\"}\n"},
			{{"fmt", "--to", "ndjson", empty_csv}, nil, ""},
		}) {
			expect_cli(t, tc.args, stdin_text = tc.stdin_text, want_stdout = tc.want)
		}
		for f in ([2]string{csv_f, tsv_f}) {
			ry := invoke({"fmt", "--to", "yaml", f}); defer run_out_destroy(&ry)
			testing.expectf(t, ry.code == 0, "fmt %s->yaml failed: code=%d stderr=%q", f, ry.code, ry.stderr)
			expect_cli(t, {"--from", "yaml", "-c", "."}, stdin_text = ry.stdout, want_stdout = "[{\"a\":\"1\",\"b\":\"2\"},{\"a\":\"3\",\"b\":\"4\"}]\n")
		}
	}

	// 3. TOML `fmt` indentation, JSON `fmt --indent 0`, `fmt --facts`, JSONC trailing comment -> YAML, and writer refusal paths.
	{
		for tc in ([?]struct{ args: []string, input, want: string }{
			{{"fmt", "--from", "toml"}, "[server]\nhost = \"a\"\nport = 8080\n", "[server]\nhost = \"a\"\nport = 8080\n"},
			{{"fmt", "--from", "toml", "--indent", "2"}, "[server]\nhost = \"a\"\nport = 8080\n", "[server]\n  host = \"a\"\n  port = 8080\n"},
			{{"fmt", "--from", "toml", "--tab"}, "[server]\nhost = \"a\"\n", "[server]\n\thost = \"a\"\n"},
			{{"fmt", "--indent", "0"}, `[1,{"a":[]}]`, "[\n1,\n{\n\"a\": []\n}\n]\n"},
		}) {
			expect_cli(t, tc.args, stdin_text = tc.input, want_stdout = tc.want)
		}

		rf := invoke_str({"fmt", "--from", "jsonc", "--to", "json", "--facts"}, "// hi\n{\"a\":1}\n"); defer run_out_destroy(&rf)
		testing.expect_value(t, rf.code, 0)
		testing.expect_value(t, rf.stderr, "stury: note (<stdin>): dropped comments\n")
		testing.expect(t, !strings.contains(rf.stderr, "bit_set"), rf.stderr)

		// JSONC root trailing comment converts to valid YAML (block & compact scalar) that round-trips cleanly.
		r1 := invoke_str({"fmt", "--from", "jsonc", "--to", "yaml"}, `{"a":1} // foot` + "\n"); defer run_out_destroy(&r1)
		testing.expect_value(t, r1.code, 0)
		testing.expect(t, strings.contains(r1.stdout, "foot"), r1.stdout)
		expect_cli(t, {"--from", "yaml", "-s", "-c", "."}, stdin_text = r1.stdout, want_stdout = "[{\"a\":1}]\n")
		expect_cli(t, {"fmt", "-c", "--facts", "--from", "jsonc", "--to", "yaml"}, stdin_text = "123 // foot\n", stdout_contains = "foot")

		// Writer refusal reports specific reason and JSON pointer path.
		for wc in ([3]struct{ args: []string, input, e1, e2: string }{
			{{"--to", "toml", "."}, `{"a":{"b":null}}`, "null", "/a/b"},
			{{"fmt", "--from", "json", "--to", "toml"}, `{"a":{"b":null}}`, "null", "/a/b"},
			{{"--to", "toml", "."}, `[1,2]`, "object", "/"},
		}) {
			r := invoke_str(wc.args, wc.input); defer run_out_destroy(&r)
			testing.expect_value(t, r.code, 5)
			testing.expect(t, strings.contains(r.stderr, wc.e1) && strings.contains(r.stderr, wc.e2), r.stderr)
		}
	}

	// 4. `schema diff --report json` escaping, `schema sample --from yaml`, and `diff --key nope`.
	{
		s1 := write_tmp_file(t, dir, "s1.json", transmute([]u8)string(`{"type":"object","properties":{"a\u0001b\tc":{"type":"string"}}}`)); defer delete(s1)
		s2 := write_tmp_file(t, dir, "s2.json", transmute([]u8)string(`{"type":"object","properties":{"a\u0001b\tc":{"type":"integer"}}}`)); defer delete(s2)
		rsd := invoke({"schema", "diff", "--report", "json", s1, s2}); defer run_out_destroy(&rsd)
		testing.expect_value(t, rsd.code, 1)
		testing.expect(t, strings.contains(rsd.stdout, `\u0001`) && strings.contains(rsd.stdout, `\t`), rsd.stdout)
		testing.expect(t, !strings.contains(rsd.stdout, `\x01`), rsd.stdout)
		rchk := invoke_str({"check", "--from", "ndjson"}, rsd.stdout); defer run_out_destroy(&rchk)
		testing.expectf(t, rchk.code == 0, "schema diff --report json emitted invalid JSON: %q (err=%q)", rsd.stdout, rchk.stderr)

		ysch := write_tmp_file(t, dir, "s.txt", transmute([]u8)string("type: object\nproperties:\n  a: {type: integer, minimum: 1}\nrequired: [a]\n")); defer delete(ysch)
		rsamp1 := invoke({"schema", "sample", "--seed", "1", "--from", "yaml", "-c", ysch}); defer run_out_destroy(&rsamp1)
		testing.expect_value(t, rsamp1.code, 0)
		testing.expect(t, strings.contains(rsamp1.stdout, `"a":`), rsamp1.stdout)
		rsamp2 := invoke({"schema", "sample", "--seed", "1", "--count", "2", "--from", "yaml", "--to", "yaml", ysch}); defer run_out_destroy(&rsamp2)
		testing.expect_value(t, rsamp2.code, 0)
		testing.expect(t, strings.contains(rsamp2.stdout, "\n---\n"), rsamp2.stdout)

		d1 := write_tmp_file(t, dir, "d1.json", transmute([]u8)string(`[{"id":1}]`)); defer delete(d1)
		d2 := write_tmp_file(t, dir, "d2.json", transmute([]u8)string(`[{"id":1}]`)); defer delete(d2)
		d3 := write_tmp_file(t, dir, "d3.json", transmute([]u8)string(`[{"id":2}]`)); defer delete(d3)
		r_same := invoke({"diff", "--key", "nope", d1, d2}); defer run_out_destroy(&r_same)
		testing.expect_value(t, r_same.code, 2)
		testing.expect(t, strings.contains(r_same.stderr, "matched no array element"), r_same.stderr)
		r_diff := invoke({"diff", "--key", "nope", d1, d3}); defer run_out_destroy(&r_diff)
		testing.expect_value(t, r_diff.code, 2)
		testing.expect(t, strings.contains(r_diff.stderr, "matched no array element"), r_diff.stderr)
	}
}

@(test)
verbs_multidoc_framing_and_one_doc_refusal :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// `check` accepts concatenated JSON and validates multi-doc YAML per-document.
	rchk1 := invoke_str({"check"}, "1 2"); defer run_out_destroy(&rchk1)
	testing.expect_value(t, rchk1.code, 0)

	sch := write_tmp_file(t, dir, "s.json", transmute([]u8)string(`{"type":"object","required":["a"]}`)); defer delete(sch)
	ydoc := write_tmp_file(t, dir, "d.yaml", transmute([]u8)string("a: 1\n---\nb: 2\n")); defer delete(ydoc)
	rchk2 := invoke({"check", "--from", "yaml", "--schema", sch, ydoc}); defer run_out_destroy(&rchk2)
	testing.expect_value(t, rchk2.code, 1)

	// `fmt` formats multi-doc YAML and validates NDJSON per-record under `--schema`.
	yfmt := write_tmp_file(t, dir, "f.yaml", transmute([]u8)string("a: 1\n---\n- b\n")); defer delete(yfmt)
	rfmt := invoke({"fmt", "--from", "yaml", yfmt}); defer run_out_destroy(&rfmt)
	testing.expect_value(t, rfmt.code, 0)
	testing.expect_value(t, rfmt.stdout, "a: 1\n---\n- b\n")

	nd_bad := write_tmp_file(t, dir, "bad.ndjson", transmute([]u8)string("{\"a\":1}\n{\"b\":2}\n")); defer delete(nd_bad)
	rfmt_ip := invoke({"fmt", "--in-place", "--schema", sch, "--from", "ndjson", nd_bad}); defer run_out_destroy(&rfmt_ip)
	testing.expect_value(t, rfmt_ip.code, 1)

	// `diff` and `edit` handle multi-doc YAML.
	ya := write_tmp_file(t, dir, "a.yaml", transmute([]u8)string("a: 1\n---\nb: 2\n")); defer delete(ya)
	yb := write_tmp_file(t, dir, "b.yaml", transmute([]u8)string("a: 1\n---\nb: 3\n")); defer delete(yb)
	rdiff := invoke({"diff", "--from", "yaml", ya, yb}); defer run_out_destroy(&rdiff)
	testing.expect_value(t, rdiff.code, 1)
	testing.expect_value(t, rdiff.stdout, "~ .[1].b: 2 -> 3\n")

	redit := invoke_str({"edit", "--from", "yaml", ".a = 9"}, "a: 1\n---\na: 2\n"); defer run_out_destroy(&redit)
	testing.expect_value(t, redit.code, 0)
	testing.expect_value(t, redit.stdout, "a: 9\n---\na: 9\n")

	// `schema infer` handles concatenated JSON and JSONC.
	rinf := invoke_str({"schema", "infer", "-c"}, "{\"a\":1}\n{\"a\":2.5}\n"); defer run_out_destroy(&rinf)
	testing.expect_value(t, rinf.code, 0)
	testing.expect(t, strings.contains(rinf.stdout, `"number"`), rinf.stdout)

	rinf_jc := invoke_str({"schema", "infer", "--from", "jsonc", "-c"}, "// first\n{\"a\":1}\n// second\n{\"a\":2,\"b\":\"x\"}\n"); defer run_out_destroy(&rinf_jc)
	testing.expect_value(t, rinf_jc.code, 0)
	testing.expect(t, strings.contains(rinf_jc.stdout, `"a"`) && strings.contains(rinf_jc.stdout, `"b"`), rinf_jc.stdout)

	// `fmt --to toml|xml|html` refuses second document with exit 5 and emits zero partial TOML.
	ja := write_tmp_file(t, dir, "a.json", transmute([]u8)string(`{"p":"x"}`)); defer delete(ja)
	jb := write_tmp_file(t, dir, "b.json", transmute([]u8)string(`{"p":"x"}`)); defer delete(jb)
	for fmt_name in ([3]string{"toml", "xml", "html"}) {
		r1 := invoke({"fmt", "--to", fmt_name, ja, jb}); defer run_out_destroy(&r1)
		testing.expect_value(t, r1.code, 5)
		testing.expect(t, strings.contains(r1.stderr, "writes one document"), r1.stderr)
		if fmt_name == "toml" {
			testing.expect_value(t, r1.stdout, "")
		}
	}
	rtm := invoke_str({"fmt", "--from", "ndjson", "--to", "toml"}, "{\"a\":1}\n{\"b\":2}\n"); defer run_out_destroy(&rtm)
	testing.expect_value(t, rtm.code, 5)
	testing.expect_value(t, rtm.stdout, "")
	testing.expect(t, strings.contains(rtm.stderr, "writes one document"), rtm.stderr)
}

@(test)
cli_inspect_verb :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	src := `[{"id":1,"city":"Prague","temp":18.5},{"id":2,"city":"Oslo","temp":7.0}]`
	json_f := write_tmp_str(t, dir, "cities.json", src); defer delete(json_f)
	csv_f := write_tmp_str(t, dir, "cities.csv", "id,city,temp\n1,Prague,18.5\n2,Oslo,7.0\n"); defer delete(csv_f)
	csv2_f := write_tmp_str(t, dir, "two.csv", "x,y\n3,4\n"); defer delete(csv2_f)

	// Convert to binary/spreadsheet formats for inspect.
	rpq := invoke({"fmt", "--to", "parquet", json_f}); defer run_out_destroy(&rpq)
	testing.expect_value(t, rpq.code, 0)
	pq_f := write_tmp_file(t, dir, "cities.parquet", transmute([]u8)rpq.stdout); defer delete(pq_f)

	raf := invoke({"fmt", "--to", "arrow", json_f}); defer run_out_destroy(&raf)
	testing.expect_value(t, raf.code, 0)
	af_f := write_tmp_file(t, dir, "cities.arrow", transmute([]u8)raf.stdout); defer delete(af_f)

	rxlsx := invoke({"fmt", "--to", "xlsx", json_f}); defer run_out_destroy(&rxlsx)
	testing.expect_value(t, rxlsx.code, 0)
	xlsx_f := write_tmp_file(t, dir, "cities.xlsx", transmute([]u8)rxlsx.stdout); defer delete(xlsx_f)

	rods := invoke({"fmt", "--to", "ods", json_f}); defer run_out_destroy(&rods)
	testing.expect_value(t, rods.code, 0)
	ods_f := write_tmp_file(t, dir, "cities.ods", transmute([]u8)rods.stdout); defer delete(ods_f)

	// Table-driven inspect across binary, spreadsheet, tabular, and generic text formats.
	Inspect_Case :: struct {
		path:  string,
		wants: []string,
	}
	obj_f  := write_tmp_str(t, dir, "cfg.json", `{"host":"localhost","nested":{"ports":[80,443]}}`); defer delete(obj_f)
	nd_f   := write_tmp_str(t, dir, "events.ndjson", "{\"a\":1}\n{\"a\":2}\n{\"a\":3}\n"); defer delete(nd_f)
	yaml_f := write_tmp_str(t, dir, "multi.yaml", "# header comment\na: 1\n---\nb: 2\n"); defer delete(yaml_f)
	xml_f  := write_tmp_str(t, dir, "doc.xml", `<root id="1"><item>x</item></root>`); defer delete(xml_f)
	toml_f := write_tmp_str(t, dir, "app.toml", "name = \"demo\"\n[db]\nport = 5432\n"); defer delete(toml_f)
	env_f  := write_tmp_str(t, dir, "app.env", "PORT=8080\nDEBUG=true\n"); defer delete(env_f)

	for tc in ([?]Inspect_Case{
		{pq_f,   {`"format":"parquet"`, `"num_rows":2`, `"path":"city"`}},
		{af_f,   {`"format":"arrow"`, `"is_file":true`, `"num_batches":1`}},
		{xlsx_f, {`"format":"xlsx"`, `"headers":["id","city","temp"]`}},
		{ods_f,  {`"format":"ods"`, `"row_count":`}},
		{csv_f,  {`"format":"csv"`, `"num_rows":2`, `"columns":["id","city","temp"]`}},
		{json_f, {`"format":"json"`, `"num_documents":1`, `"root_kind":"array"`, `"num_rows":2`, `"columns":["id","city","temp"]`}},
		{obj_f,  {`"format":"json"`, `"root_kind":"object"`, `"max_depth":3`, `"keys":["host","nested"]`}},
		{nd_f,   {`"format":"ndjson"`, `"num_documents":3`}},
		{yaml_f, {`"format":"yaml"`, `"num_documents":2`, `"comment"`}},
		{xml_f,  {`"format":"xml"`, `"attribute"`}},
		{toml_f, {`"format":"toml"`, `"keys":["name","db"]`}},
		{env_f,  {`"format":"dotenv"`}},
	}) {
		r := invoke({"inspect", "-c", tc.path}); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "inspect %s failed: %s", tc.path, r.stderr)
		for w in tc.wants {
			testing.expectf(t, strings.contains(r.stdout, w), "inspect %s missing %q in %s", tc.path, w, r.stdout)
		}
	}

	// Parquet stdin auto-detect + `--encoding-lossy` on piped binary stdin.
	for args in ([2][]string{{"inspect", "-c"}, {"inspect", "-c", "--encoding-lossy"}}) {
		r := invoke(args, transmute([]u8)rpq.stdout); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0 && strings.contains(r.stdout, `"format":"parquet"`), "%v: code=%d out=%s err=%s", args, r.code, r.stdout, r.stderr)
	}

	// Output formats (`--to yaml`, `--to xml --root`, multi-file `--to yaml`/`--to toml` refusal, multi-file `"file"`).
	expect_cli(t, {"inspect", "--to", "yaml", csv_f}, stdout_contains = "format: csv")
	expect_cli(t, {"inspect", "--to", "yaml", csv_f, csv2_f}, stdout_contains = "---\n")
	expect_cli(t, {"inspect", "--to", "toml", csv_f, csv2_f}, want_code = 2, want_stdout = "")
	ixml := invoke({"inspect", "--to", "xml", "--root", "meta", csv_f}); defer run_out_destroy(&ixml)
	testing.expectf(t, ixml.code == 0 && strings.contains(ixml.stdout, "<meta>") && strings.contains(ixml.stdout, "</meta>"), "inspect xml: %s %s", ixml.stdout, ixml.stderr)

	imulti := invoke({"inspect", "-c", pq_f, csv_f}); defer run_out_destroy(&imulti)
	testing.expect_value(t, imulti.code, 0)
	testing.expect(t, strings.contains(imulti.stdout, `"file":"`) && strings.contains(imulti.stdout, `"format":"parquet"`) && strings.contains(imulti.stdout, `"format":"csv"`), imulti.stdout)
}

@(test)
cli_schema_warnings_ddl_checks_yaml11_and_empty_inputs :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. DDL cross-column CHECK compiles and enforces; unsupported complex CHECK fails closed (exit 2).
	{
		ddl_ok := write_tmp_file(t, dir, "range.sql", transmute([]u8)string("CREATE TABLE t (a INT, b INT, CHECK (a < b));\n")); defer delete(ddl_ok)
		r_pass := invoke_str({"check", "--schema", ddl_ok}, `{"a":1,"b":5}`); defer run_out_destroy(&r_pass)
		testing.expectf(t, r_pass.code == 0, "ddl check valid failed: %s", r_pass.stderr)

		r_fail := invoke_str({"check", "--schema", ddl_ok}, `{"a":5,"b":1}`); defer run_out_destroy(&r_fail)
		testing.expect_value(t, r_fail.code, 1)
		testing.expect(t, strings.contains(r_fail.stderr, "check constraint failed: a < b"), r_fail.stderr)

		ddl_bad := write_tmp_file(t, dir, "complex.sql", transmute([]u8)string("CREATE TABLE t (a INT, b INT, CHECK (a + b > 10));\n")); defer delete(ddl_bad)
		r_unsup := invoke_str({"check", "--schema", ddl_bad}, `{"a":1,"b":2}`); defer run_out_destroy(&r_unsup)
		testing.expect_value(t, r_unsup.code, 2)
		testing.expect(t, strings.contains(r_unsup.stderr, "unsupported CHECK constraint"), r_unsup.stderr)

		// Non-validation verbs (`schema odin`, `schema sample`, `schema diff`) warn and continue on unsupported CHECKs.
		r_odin_ddl := invoke({"schema", "odin", ddl_bad}); defer run_out_destroy(&r_odin_ddl)
		testing.expectf(t, r_odin_ddl.code == 0, "schema odin on DDL with unsupported CHECK failed: %s", r_odin_ddl.stderr)
		testing.expect(t, strings.contains(r_odin_ddl.stderr, "warning:") && strings.contains(r_odin_ddl.stderr, "unsupported CHECK constraint(s) ignored"), r_odin_ddl.stderr)
		testing.expect(t, strings.contains(r_odin_ddl.stdout, "package complex"), r_odin_ddl.stdout)

		r_samp_ddl := invoke({"schema", "sample", ddl_bad}); defer run_out_destroy(&r_samp_ddl)
		testing.expectf(t, r_samp_ddl.code == 0, "schema sample on DDL with unsupported CHECK failed: %s", r_samp_ddl.stderr)
		testing.expect(t, strings.contains(r_samp_ddl.stderr, "warning:") && strings.contains(r_samp_ddl.stderr, "unsupported CHECK constraint(s) ignored"), r_samp_ddl.stderr)

		r_diff_ddl := invoke({"schema", "diff", ddl_ok, ddl_bad}); defer run_out_destroy(&r_diff_ddl)
		testing.expect(t, r_diff_ddl.code == 0 || r_diff_ddl.code == 1, r_diff_ddl.stderr)
		testing.expect(t, strings.contains(r_diff_ddl.stderr, "warning:") && strings.contains(r_diff_ddl.stderr, "unsupported CHECK constraint(s) ignored"), r_diff_ddl.stderr)
	}

	// 2. Multi-table DDL emits a warning on stderr.
	{
		ddl_multi := write_tmp_file(t, dir, "two.sql", transmute([]u8)string("CREATE TABLE first_tbl (id INT NOT NULL);\nCREATE TABLE second_tbl (id INT NOT NULL);\n")); defer delete(ddl_multi)
		r_mt := invoke_str({"check", "--schema", ddl_multi}, `{"id":1}`); defer run_out_destroy(&r_mt)
		testing.expect_value(t, r_mt.code, 0)
		testing.expect(t, strings.contains(r_mt.stderr, "warning:") && strings.contains(r_mt.stderr, "defines 2 tables") && strings.contains(r_mt.stderr, `"first_tbl"`), r_mt.stderr)
	}

	// 3. `--schema-draft` conflicting with `$schema` emits warning on stderr.
	{
		d7_sch := write_tmp_file(t, dir, "d7.json", transmute([]u8)string(`{"$schema":"http://json-schema.org/draft-07/schema#","type":"object"}`)); defer delete(d7_sch)
		r_dw := invoke_str({"check", "--schema", d7_sch, "--schema-draft", "2020-12"}, `{}`); defer run_out_destroy(&r_dw)
		testing.expect_value(t, r_dw.code, 0)
		testing.expect(t, strings.contains(r_dw.stderr, "warning:") && strings.contains(r_dw.stderr, "declares $schema (7)") && strings.contains(r_dw.stderr, "ignoring --schema-draft 2020-12"), r_dw.stderr)
	}

	// 4. `schema odin schema.json` succeeds with `package schema_types`.
	{
		sjson := write_tmp_file(t, dir, "schema.json", transmute([]u8)string(`{"type":"object","properties":{"id":{"type":"integer"}}}`)); defer delete(sjson)
		ro := invoke({"schema", "odin", sjson}); defer run_out_destroy(&ro)
		testing.expectf(t, ro.code == 0, "schema odin schema.json failed: %s", ro.stderr)
		testing.expect(t, strings.contains(ro.stdout, "package schema_types\n"), ro.stdout)
	}

	// 5. `fmt --yaml-schema 1.1` preserves `<<: *base` instead of expanding merge keys.
	{
		ym_src := "base: &base\n  a: 1\nchild:\n  <<: *base\n  b: 2\n"
		yf := write_tmp_file(t, dir, "merge11.yaml", transmute([]u8)ym_src); defer delete(yf)
		rf := invoke({"fmt", "--yaml-schema", "1.1", yf}); defer run_out_destroy(&rf)
		testing.expectf(t, rf.code == 0, "fmt --yaml-schema 1.1 failed: %s", rf.stderr)
		testing.expect(t, strings.contains(rf.stdout, "<<: *base"), rf.stdout)
	}

	// 6. BOM-only JSON exits 5 across check, fmt, edit; empty NDJSON exits 0 consistently.
	{
		bom_only := []u8{0xEF, 0xBB, 0xBF}
		for args in ([3][]string{{"check"}, {"fmt"}, {"edit", "."}}) {
			r := invoke(args, bom_only); defer run_out_destroy(&r)
			testing.expect_value(t, r.code, 5)
			testing.expect(t, strings.contains(r.stderr, "empty input"), r.stderr)
		}
		for args in ([3][]string{{"check", "--from", "ndjson"}, {"fmt", "--from", "ndjson"}, {"edit", "--from", "ndjson", "."}}) {
			expect_cli(t, args, stdin_text = "", want_stdout = "")
		}
	}
}

@(test)
check_quarantine_no_schema_slicing_and_cap :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. Two bad records in an NDJSON file under `check --quarantine --skip-bad` (no schema):
	//    each quarantine line's `"text"` must contain ONLY the individual failing line,
	//    never the whole file or neighboring valid lines, with accurate line/col in `"at"`.
	nd_src := "{\"ok\":\"NEIGHBOR_ONE\"}\n{bad_first_line\n{\"ok\":\"NEIGHBOR_TWO\"}\n{bad_second_line\n{\"ok\":\"NEIGHBOR_THREE\"}\n"
	nd_p := write_tmp_file(t, dir, "two_bad.ndjson", transmute([]u8)nd_src); defer delete(nd_p)
	q_p := join_path(t, dir, "q_noschema.ndjson"); defer delete(q_p)

	r := invoke({"check", "--quarantine", q_p, "--skip-bad", nd_p}); defer run_out_destroy(&r)
	testing.expect_value(t, r.code, 5)
	testing.expect(t, strings.contains(r.stderr, "2 bad records skipped"), r.stderr)

	qbytes, qerr := os.read_entire_file_from_path(q_p, context.allocator)
	testing.expect(t, qerr == nil, "read quarantine file")
	defer delete(qbytes)
	qlines := strings.split(strings.trim_right(string(qbytes), "\n"), "\n")
	defer delete(qlines)
	testing.expect_value(t, len(qlines), 2)
	if len(qlines) == 2 {
		testing.expect(t, strings.contains(qlines[0], `"record":2`), qlines[0])
		testing.expect(t, strings.contains(qlines[0], `:2:`), qlines[0])
		testing.expect(t, strings.contains(qlines[0], `"text":"{bad_first_line"`), qlines[0])
		testing.expect(t, !strings.contains(qlines[0], "NEIGHBOR_ONE") && !strings.contains(qlines[0], "NEIGHBOR_TWO") && !strings.contains(qlines[0], "bad_second_line"), qlines[0])

		testing.expect(t, strings.contains(qlines[1], `"record":4`), qlines[1])
		testing.expect(t, strings.contains(qlines[1], `:4:`), qlines[1])
		testing.expect(t, strings.contains(qlines[1], `"text":"{bad_second_line"`), qlines[1])
		testing.expect(t, !strings.contains(qlines[1], "NEIGHBOR_TWO") && !strings.contains(qlines[1], "NEIGHBOR_THREE") && !strings.contains(qlines[1], "bad_first_line"), qlines[1])
	}

	// 2. With `--redact`, raw text is suppressed and secrets from valid or bad lines never leak.
	sec_src := "{\"secret\":\"TOP_SECRET_VALID\"}\n{\"secret\":\"TOP_SECRET_BROKEN\", bad}\n"
	sec_p := write_tmp_file(t, dir, "sec.ndjson", transmute([]u8)sec_src); defer delete(sec_p)
	q_sec := join_path(t, dir, "q_sec.ndjson"); defer delete(q_sec)
	rsec := invoke({"check", "--quarantine", q_sec, "--skip-bad", "--redact", "/secret", sec_p}); defer run_out_destroy(&rsec)
	testing.expect_value(t, rsec.code, 5)
	testing.expect(t, !strings.contains(rsec.stderr, "TOP_SECRET_VALID") && !strings.contains(rsec.stderr, "TOP_SECRET_BROKEN"), rsec.stderr)
	qsbytes, qserr := os.read_entire_file_from_path(q_sec, context.allocator)
	testing.expect(t, qserr == nil, "read redacted quarantine file")
	defer delete(qsbytes)
	qs := string(qsbytes)
	testing.expect(t, strings.contains(qs, "[REDACTED: unable to redact record]"), qs)
	testing.expect(t, !strings.contains(qs, "TOP_SECRET_VALID") && !strings.contains(qs, "TOP_SECRET_BROKEN"), qs)

	// 3. Oversized corrupt record (>64 KiB) is capped cleanly with `"truncated":true`.
	big_sb := strings.builder_make(); defer strings.builder_destroy(&big_sb)
	strings.write_string(&big_sb, "{\"ok\":1}\n{\"bad\":\"")
	for _ in 0 ..< (80 * 1024) { strings.write_byte(&big_sb, 'x') }
	strings.write_string(&big_sb, "\n{\"ok\":2}\n")
	big_p := write_tmp_file(t, dir, "big_bad.ndjson", transmute([]u8)strings.to_string(big_sb)); defer delete(big_p)
	q_big := join_path(t, dir, "q_big.ndjson"); defer delete(q_big)

	rbig := invoke({"check", "--quarantine", q_big, "--skip-bad", big_p}); defer run_out_destroy(&rbig)
	testing.expect_value(t, rbig.code, 5)
	qbbytes, qberr := os.read_entire_file_from_path(q_big, context.allocator)
	testing.expect(t, qberr == nil, "read capped quarantine file")
	defer delete(qbbytes)
	qbs := string(qbbytes)
	testing.expect(t, strings.contains(qbs, `"truncated":true`), qbs[:min(len(qbs), 512)])
	testing.expectf(t, len(qbbytes) < 70 * 1024, "expected capped quarantine entry <70 KiB, got %d bytes", len(qbbytes))
}

@(test)
auxiliary_output_same_path_and_fmt_yaml_separator :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	original := "{\"a\":1}\n{\"a\":2}\n"
	input := write_tmp_str(t, dir, "in.ndjson", original); defer delete(input)
	schema := write_tmp_str(t, dir, "s.json", `{"type":"object","properties":{"a":{"type":"integer"}},"required":["a"]}`); defer delete(schema)

	for args in ([?][]string{
		{"--quarantine", input, "-c", ".a", input},
		{"--follow", "--quarantine", input, "-c", ".a", input},
		{"check", "--schema", schema, "--quarantine", input, input},
	}) {
		expect_cli(t, args, want_code = 2, stderr_contains = "would overwrite input file")
		data, err := os.read_entire_file_from_path(input, context.allocator); defer delete(data)
		testing.expect(t, err == nil && string(data) == original, "input remains intact")
	}

	// Symlink alias pointing to the input must also be refused via file identity.
	sym := join_path(t, dir, "alias.ndjson"); defer delete(sym)
	if os.symlink(input, sym) == nil {
		expect_cli(t, {"--follow", "--quarantine", sym, "-c", ".a", input}, want_code = 2, stderr_contains = "would overwrite input file")
		data, err := os.read_entire_file_from_path(input, context.allocator); defer delete(data)
		testing.expect(t, err == nil && string(data) == original, "input remains intact after symlink refusal")
	}

	// `-o/--output` and `--quarantine` targeting the same path must be refused.
	same_out := join_path(t, dir, "same.jsonl"); defer delete(same_out)
	expect_cli(t, {"-o", same_out, "--quarantine", same_out, "-c", ".a", input}, want_code = 2, stderr_contains = "cannot target the same file")
	expect_cli(t, {"fmt", "-o", same_out, "--quarantine", same_out, input}, want_code = 2, stderr_contains = "cannot target the same file")

	// `--quarantine -` must be refused cleanly with exit 2.
	expect_cli(t, {"--quarantine", "-", "-c", ".a", input}, want_code = 2, stderr_contains = "--quarantine requires a file path")

	// CLI SQL standard DATE / TIMESTAMP typed literals.
	expect_cli(t, {"-c", "--sql", "SELECT DATE '2020-01-01' AS d, TIMESTAMP '2020-01-01 10:00:00' AS t"}, stdin_text = `{}`, want_code = 0, want_stdout = "{\"d\":\"2020-01-01\",\"t\":\"2020-01-01T10:00:00\"}\n")

	// `fmt --to yaml` separates documents across files.
	f1 := write_tmp_str(t, dir, "a.json", `{"a":1}`); defer delete(f1)
	f2 := write_tmp_str(t, dir, "b.json", `{"a":2}`); defer delete(f2)
	expect_cli(t, {"fmt", "--to", "yaml", f1, f2}, stdout_contains = "a: 1\n---\na: 2\n")

	// G220-F01: `--xpath '.'` on escaped scalar JSON string does not crash.
	expect_cli(t, {"--xpath", ".", "-c"}, stdin_text = `"a\nb"`, want_code = 0, stdout_contains = `a\nb`)
	// G220-F03: `--xpath --each --to yaml` keeps `---` separator across files.
	expect_cli(t, {"--xpath", "--each", "--no-filename", "--to", "yaml", ".", f1, f2}, want_code = 0, stdout_contains = "a: 1\n---\na: 2\n")
	// G215-F01/F02: `--dups first --skip-bad --quarantine` on bad CSV uses bad_cb with real error line.
	bad_csv := write_tmp_str(t, dir, "bad_dup.csv", "a,a\n1,2\n3,\"unclosed\n"); defer delete(bad_csv)
	q_csv := join_path(t, dir, "q_dup.jsonl"); defer delete(q_csv)
	expect_cli(t, {"--dups", "first", "--skip-bad", "--quarantine", q_csv, ".", bad_csv}, want_code = 5, stderr_contains = ":3:")
	// G202-F02: empty SQL `--to table --out-no-header` emits no header or dash row.
	expect_cli(t, {"--sql", "--to", "table", "--out-no-header", "SELECT a FROM _ WHERE 1 = 0"}, stdin_text = `{"a":1}`, want_code = 0, want_stdout = "")
	// G242-F01: piped `--seq --skip-bad --sample` drops pre-RS text.
	r_ss := invoke_pipe_stdin(t, {"--seq", "--skip-bad", "--sample", "5", "-c", "."}, transmute([]u8)string("junk\x1e{\"a\":1}\n")); defer run_out_destroy(&r_ss)
	testing.expect(t, r_ss.code == 5 && !strings.contains(r_ss.stdout, "junk") && strings.contains(r_ss.stdout, "{\"a\":1}"), r_ss.stdout)
	// G242-F03: wide built container (>64 keys) still reports dropped facts via --facts.
	wf_sb := strings.builder_make(); defer strings.builder_destroy(&wf_sb)
	strings.write_byte(&wf_sb, '{')
	for i in 0 ..< 70 { if i > 0 { strings.write_byte(&wf_sb, ',') }; strings.write_string(&wf_sb, "\"k"); strings.write_int(&wf_sb, i); strings.write_string(&wf_sb, "\":1") }
	strings.write_string(&wf_sb, ",\"tail\":.}")
	expect_cli(t, {"--from", "yaml", "--to", "json", "--facts", strings.to_string(wf_sb)}, stdin_text = "a: 1 # note\n", want_code = 0, stderr_contains = "comment")
	// G242-F06: YAML reconcile reports dropped facts when a commented node is replaced.
	expect_cli(t, {"--from", "yaml", "--to", "yaml", "--facts", ".a = {x: 1}"}, stdin_text = "a: 1 # note\n", want_code = 0)
}
