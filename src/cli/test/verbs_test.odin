package cli_tests

import "core:os"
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

	{
		r := invoke({"check", ok_p}); defer run_out_destroy(&r); testing.expect_value(t, r.code, 0)
	}
	{
		r := invoke_str({"check"}, "   \n"); defer run_out_destroy(&r); testing.expect_value(t, r.code, 5)
	}
	{
		r := invoke_str({"check", "--dups", "refuse"}, `{"a":1,"a":2}`); defer run_out_destroy(&r); testing.expect_value(t, r.code, 5)
	}
	{
		r := invoke({"check", "--schema", sch_p, ok_p}); defer run_out_destroy(&r); testing.expect_value(t, r.code, 0)
	}
	{
		r := invoke({"check", "--schema", sch_p, "--max-errors", "1", "--report", "lines", bad_p}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stderr, ":1:"), r.stderr)
	}
	{
		r := invoke({"check", "--schema", sch_p, "--report", "basic", bad_p}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stdout, `"valid"`), r.stdout)
	}
	{
		r := invoke({"check", "--schema", sch_p, "--report", "problem", bad_p}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stdout, `"status":422`), r.stdout)
	}
	{
		ref_p := write_tmp_file(t, dir, "num.json", transmute([]u8)string(`{"type":"integer","minimum":5}`)); defer delete(ref_p)
		top_p := write_tmp_file(t, dir, "top.json", transmute([]u8)string(`{"properties":{"x":{"$ref":"num.json"}}}`)); defer delete(top_p)
		ro := invoke_str({"check", "--schema", top_p, "--schema-ref", dir}, `{"x":7}`); defer run_out_destroy(&ro); testing.expect_value(t, ro.code, 0)
		rx := invoke_str({"check", "--schema", top_p, "--schema-ref", dir}, `{"x":2}`); defer run_out_destroy(&rx); testing.expect_value(t, rx.code, 1)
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
		testing.expect(t, strings.contains(rd.stdout, ".a: 1 -> 2"), rd.stdout)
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
		rp := invoke({"diff", "--patch", a_p, b_p}); defer run_out_destroy(&rp); testing.expect_value(t, rp.code, 1)
		testing.expect(t, strings.contains(rp.stdout, `"op": "replace"`) && strings.contains(rp.stdout, `"/a"`), rp.stdout)
	}
	{
		rsh := invoke({"diff", "--shape", a_p, b_p}); defer run_out_destroy(&rsh); testing.expect_value(t, rsh.code, 1)
		testing.expect(t, strings.contains(rsh.stdout, "backward:"), rsh.stdout)
	}
	{
		rsc := invoke({"diff", "--schema", "--compat", "backward", s1_p, s2_p}); defer run_out_destroy(&rsc)
		testing.expect_value(t, rsc.code, 1)
		rsc2 := invoke({"diff", "--old-schema", s1_p, "--new-schema", s3_p, "--compat", "backward"}); defer run_out_destroy(&rsc2)
		testing.expect_value(t, rsc2.code, 0)
	}
	{
		extra_p := write_tmp_file(t, dir, "extra.json", transmute([]u8)string(`{"a":5,"extra":1}`)); defer delete(extra_p)
		rdrift := invoke({"diff", "--old-schema", s1_p, extra_p}); defer run_out_destroy(&rdrift)
		testing.expect_value(t, rdrift.code, 1)
		testing.expect(t, strings.contains(rdrift.stdout, ".extra  not described by schema"), rdrift.stdout)
	}
	{
		rj := invoke({"diff", "--json", a_p, b_p}); defer run_out_destroy(&rj); testing.expect_value(t, rj.code, 1)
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

	rchk := invoke_str({"schema", "check", "--schema", sch_p}, `{"id":3}`); defer run_out_destroy(&rchk)
	testing.expect_value(t, rchk.code, 0)
	rchk_bad := invoke_str({"schema", "check", "--schema", sch_p}, `{"id":99}`); defer run_out_destroy(&rchk_bad)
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
fmt_edit_diff_and_schema_ref_audit_fixes :: proc(t: ^testing.T) {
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
	// `diff --json --facts` produces valid JSON; unused `--key` exits 2; `--from ndjson` compares records.
	{
		f1 := write_tmp_file(t, dir, "f1.jsonc", transmute([]u8)string("/* old \"quote\" */\n{\"a\":1}\n")); defer delete(f1)
		f2 := write_tmp_file(t, dir, "f2.jsonc", transmute([]u8)string("/* new */\n{\"a\":1}\n")); defer delete(f2)
		rjf := invoke({"diff", "--json", "--facts", f1, f2}); defer run_out_destroy(&rjf)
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
reaudit_verbs_comments_diff_edit_fixes :: proc(t: ^testing.T) {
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
	}

	// `stury schema diff` implies schema comparison without requiring `--schema` (and accepts `--schema` as 0-arg).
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
		testing.expect_value(t, rflag.code, 0)
		testing.expect(t, strings.contains(rflag.stdout, "backward: Yes"), rflag.stdout)
	}

	// Missing input files in `schema infer`, `diff --shape`, and `diff --schema` exit `2` (usage/open), not `5`.
	{
		missing := join_path(t, dir, "does_not_exist.json"); defer delete(missing)
		real_f := write_tmp_file(t, dir, "real.json", transmute([]u8)string(`{"x":1}`)); defer delete(real_f)
		sch := write_tmp_file(t, dir, "s.json", transmute([]u8)string(`{"type":"object"}`)); defer delete(sch)

		ri := invoke({"schema", "infer", missing}); defer run_out_destroy(&ri)
		testing.expect_value(t, ri.code, 2)

		rsh := invoke({"diff", "--shape", real_f, missing}); defer run_out_destroy(&rsh)
		testing.expect_value(t, rsh.code, 2)

		rds := invoke({"diff", "--schema", sch, missing}); defer run_out_destroy(&rds)
		testing.expect_value(t, rds.code, 2)
	}

	// `edit --diff --from ndjson` builds framed diff documents cleanly, and preserves leading text before dropped record 0.
	{
		red := invoke_str({"edit", "--diff", "--from", "ndjson", ".a += 10"}, "{\"a\":1}\n{\"a\":2}\n"); defer run_out_destroy(&red)
		testing.expect_value(t, red.code, 0)
		testing.expect(t, strings.contains(red.stdout, "[0].a: 1 -> 11") && strings.contains(red.stdout, "[1].a: 2 -> 12"), red.stdout)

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
		testing.expectf(t, strings.contains(red.stdout, `.&href: "/x" -> "/sale"`), "expected .&href diff, got: %q", red.stdout)
		testing.expectf(t, !strings.contains(red.stdout, `class`), "unchanged attr should not appear: %q", red.stdout)

		rd := invoke({"diff", h1, h2}); defer run_out_destroy(&rd)
		testing.expectf(t, rd.code == 1, "diff html attr-only: code=%d stdout=%q stderr=%q", rd.code, rd.stdout, rd.stderr)
		testing.expectf(t, strings.contains(rd.stdout, `.&href: "/x" -> "/sale"`), "expected .&href diff, got: %q", rd.stdout)
		testing.expectf(t, strings.contains(rd.stdout, `.&title: "a\nb" -> "a\nc"`), "expected multiline .&title diff, got: %q", rd.stdout)

		rd_nl := invoke({"diff", h3, h4}); defer run_out_destroy(&rd_nl)
		testing.expect_value(t, rd_nl.code, 1)
		testing.expectf(t, strings.contains(rd_nl.stdout, `.&title: "a\n" -> "a"`), "expected trailing-newline .&title diff, got: %q", rd_nl.stdout)

		rdj := invoke({"diff", "--json", h1, h2}); defer run_out_destroy(&rdj)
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
