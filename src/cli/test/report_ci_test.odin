package cli_tests

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "stury:cli"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:testkit"

@(private = "file")
parse_json_doc :: proc(t: ^testing.T, text: string, loc := #caller_location) -> tape.Document {
	err := engine.validate(transmute([]u8)text, engine.spec_of_id(.Json), {})
	testing.expectf(t, err == nil, "invalid JSON (%v): %s", err, text, loc = loc)
	doc, berr := engine.build(transmute([]u8)text, engine.spec_of_id(.Json), {}, context.allocator)
	testing.expectf(t, berr == nil, "failed to build JSON doc (%v): %s", berr, text, loc = loc)
	return doc
}

@(private = "file")
json_at :: proc(doc: ^tape.Document, steps: []tape.Step) -> (tape.Node_Index, bool) {
	r := tape.Reader{doc = doc}
	cur := tape.ROOT
	for s in steps {
		#partial switch v in s {
		case tape.Name:
			nxt, p := tape.member(r, cur, string(v))
			if p != .Found { return tape.NO_NODE, false }
			cur = nxt
		case tape.Index:
			nxt, p := tape.element(r, cur, int(v))
			if p != .Found { return tape.NO_NODE, false }
			cur = nxt
		case:
			return tape.NO_NODE, false
		}
	}
	return cur, true
}

@(private = "file")
json_str_at :: proc(t: ^testing.T, doc: ^tape.Document, steps: []tape.Step, loc := #caller_location) -> string {
	n, ok := json_at(doc, steps)
	testing.expectf(t, ok, "missing JSON path %v", steps, loc = loc)
	if !ok { return "" }
	testing.expect_value(t, doc.nodes[n].kind, tape.Kind.String, loc = loc)
	buf := make([]u8, max(tape.text_room(doc, n), 1), context.allocator)
	defer delete(buf)
	s, tok := tape.node_text(doc, n, buf)
	testing.expect(t, tok, "node_text failed", loc = loc)
	return strings.clone(s, context.allocator)
}

@(private = "file")
json_int_at :: proc(t: ^testing.T, doc: ^tape.Document, steps: []tape.Step, loc := #caller_location) -> i64 {
	n, ok := json_at(doc, steps)
	testing.expectf(t, ok, "missing JSON path %v", steps, loc = loc)
	if !ok { return 0 }
	v, _, _, nok := tape.number_exact(doc, n)
	testing.expect(t, nok, "expected integer node", loc = loc)
	return v
}

@(private = "file")
json_len_at :: proc(t: ^testing.T, doc: ^tape.Document, steps: []tape.Step, loc := #caller_location) -> int {
	n, ok := json_at(doc, steps)
	testing.expectf(t, ok, "missing JSON path %v", steps, loc = loc)
	if !ok { return 0 }
	r := tape.Reader{doc = doc}
	it, _, cerr := tape.children(r, n, context.allocator)
	testing.expect(t, cerr == nil, "children failed", loc = loc)
	defer tape.destroy_children(&it)
	cnt := 0
	for {
		_, _, p := tape.next_child(r, &it, .All)
		if p != .Found { break }
		cnt += 1
	}
	return cnt
}

@(private = "file")
expect_sarif_envelope :: proc(t: ^testing.T, doc: ^tape.Document, want_rules, want_results: int, loc := #caller_location) {
	sch := json_str_at(t, doc, {tape.Name("$schema")}, loc = loc); defer delete(sch)
	ver := json_str_at(t, doc, {tape.Name("version")}, loc = loc); defer delete(ver)
	testing.expect_value(t, sch, cli.SARIF_SCHEMA_URI, loc = loc)
	testing.expect_value(t, ver, cli.SARIF_VERSION, loc = loc)
	testing.expect_value(t, json_len_at(t, doc, {tape.Name("runs")}, loc = loc), 1, loc = loc)

	dname := json_str_at(t, doc, {tape.Name("runs"), tape.Index(0), tape.Name("tool"), tape.Name("driver"), tape.Name("name")}, loc = loc); defer delete(dname)
	dver := json_str_at(t, doc, {tape.Name("runs"), tape.Index(0), tape.Name("tool"), tape.Name("driver"), tape.Name("version")}, loc = loc); defer delete(dver)
	duri := json_str_at(t, doc, {tape.Name("runs"), tape.Index(0), tape.Name("tool"), tape.Name("driver"), tape.Name("informationUri")}, loc = loc); defer delete(duri)
	testing.expect_value(t, dname, "stury", loc = loc)
	testing.expect_value(t, dver, cli.VERSION, loc = loc)
	testing.expect_value(t, duri, cli.STURY_INFO_URI, loc = loc)

	if want_rules >= 0 {
		testing.expect_value(t, json_len_at(t, doc, {tape.Name("runs"), tape.Index(0), tape.Name("tool"), tape.Name("driver"), tape.Name("rules")}, loc = loc), want_rules, loc = loc)
	}
	if want_results >= 0 {
		testing.expect_value(t, json_len_at(t, doc, {tape.Name("runs"), tape.Index(0), tape.Name("results")}, loc = loc), want_results, loc = loc)
	}
}

@(private = "file")
is_sha256_hex :: proc(s: string) -> bool {
	if len(s) != 64 { return false }
	for i in 0 ..< len(s) {
		c := s[i]
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) { return false }
	}
	return true
}

@(test)
ci_report_sarif_github_gitlab_units_and_escaping :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Path normalization.
	{
		Path_Case :: struct { raw, want: string }
		cases := [?]Path_Case{
			{"", ""},
			{"-", ""},
			{"<stdin>", ""},
			{"./config.json", "config.json"},
			{"././sub/a.yaml", "sub/a.yaml"},
			{`dir\sub\file.toml`, "dir/sub/file.toml"},
			{`.\win\file.json`, "win/file.json"},
			{`C:\repo\app.json`, "C:/repo/app.json"},
			{"/tmp/abs/file.json", "/tmp/abs/file.json"},
			{"dir//./sub/a.json", "dir/sub/a.json"},
		}
		for tc in cases {
			got, err := cli.ci_normalize_path(tc.raw, context.allocator)
			testing.expect_value(t, err, nil)
			testing.expect_value(t, got, tc.want)
			delete(got)
		}
	}

	// 2. Deterministic line-independent SHA-256 fingerprints + domain separation.
	{
		f1 := cli.CI_Finding{code = "schema.type", file = "a.json", line = 2, col = 5, pointer = "/x", schema_path = "/properties/x/type", detail_key = "type:integer", message = "bad"}
		f2 := f1
		f2.line = 99
		f2.col = 42
		f3 := f1
		f3.schema_path = "/properties/x/minimum"
		f4 := cli.CI_Finding{code = "a", file = "bc", line = 1, col = 1, pointer = "", message = "m"}
		f5 := cli.CI_Finding{code = "ab", file = "c", line = 1, col = 1, pointer = "", message = "m"}
		b1, b2, b3, b4, b5: [64]u8
		h1 := cli.ci_compute_fingerprint(f1, &b1)
		h2 := cli.ci_compute_fingerprint(f2, &b2)
		h3 := cli.ci_compute_fingerprint(f3, &b3)
		h4 := cli.ci_compute_fingerprint(f4, &b4)
		h5 := cli.ci_compute_fingerprint(f5, &b5)
		testing.expect(t, is_sha256_hex(h1), h1)
		testing.expect_value(t, h1, h2) // line/col shift MUST NOT change fingerprint
		testing.expect(t, h1 != h3, "fingerprint must distinguish different schema paths")
		testing.expect(t, h4 != h5, "fingerprint must separate fields cleanly")
	}

	// 3. GitHub escaping (newlines, CR, %, colons, commas), JSON, SARIF, GitLab, and JUnit XML escaping.
	{
		rep: cli.CI_Report
		cli.ci_report_init(&rep, context.allocator, "stury unit")
		defer cli.ci_report_destroy(&rep)
		testing.expect(t, cli.ci_report_add_target(&rep, "clean.json"))
		testing.expect(t, cli.ci_report_add_target(&rep, `dir\a:b,c%1.json`))
		testing.expect(t, cli.ci_report_add_target(&rep, "<stdin>"))
		testing.expect(t, cli.ci_report_add_target(&rep, "plain.json"))

		testing.expect(t, cli.ci_report_push(&rep, {
			code        = "custom.rule:1,2%x",
			rule_name   = "Rule with special chars",
			level       = .Error,
			file        = `dir\a:b,c%1.json`,
			line        = 4,
			col         = 9,
			pointer     = "/a",
			schema_path = "/properties/a/type",
			message     = "100% bad: <tag & \"q\" 's'>, b\r\nnext line",
			suggestion  = "fix",
		}))
		testing.expect(t, cli.ci_report_push(&rep, {
			code      = "custom.rule:1,2%x",
			rule_name = "Rule with special chars",
			level     = .Warning,
			file      = "<stdin>",
			line      = 3,
			col       = 2,
			message   = "warn on stdin",
		}))
		testing.expect(t, cli.ci_report_push(&rep, {
			code      = "custom.note",
			rule_name = "Note rule",
			level     = .Note,
			file      = "plain.json",
			line      = 0,
			col       = 0,
			message   = "file-level notice",
		}))

		// Emit GitHub
		gh_sb := strings.builder_make()
		defer strings.builder_destroy(&gh_sb)
		gh_sink: cli.Out_Stream
		cli.out_stream_init(&gh_sink, strings.to_writer(&gh_sb))
		testing.expect(t, cli.ci_report_emit(&rep, .Github, &gh_sink, context.allocator))
		testing.expect(t, cli.out_stream_flush(&gh_sink))
		gh_out := strings.to_string(gh_sb)
		lines := strings.split_lines(strings.trim_right(gh_out, "\n"), context.allocator)
		defer delete(lines)
		testing.expect_value(t, len(lines), 3)
		testing.expect_value(t, lines[0], "::error file=dir/a%3Ab%2Cc%251.json,line=4,col=9,title=custom.rule%3A1%2C2%25x::100%25 bad: <tag & \"q\" 's'>, b%0D%0Anext line")
		testing.expect_value(t, lines[1], "::warning title=custom.rule%3A1%2C2%25x::warn on stdin")
		testing.expect_value(t, lines[2], "::notice file=plain.json,title=custom.note::file-level notice")

		// Emit JSON
		js_sb := strings.builder_make()
		defer strings.builder_destroy(&js_sb)
		js_sink: cli.Out_Stream
		cli.out_stream_init(&js_sink, strings.to_writer(&js_sb))
		testing.expect(t, cli.ci_report_emit(&rep, .Json, &js_sink, context.allocator))
		testing.expect(t, cli.out_stream_flush(&js_sink))
		jdoc := parse_json_doc(t, strings.to_string(js_sb))
		defer tape.destroy_document(&jdoc)
		testing.expect_value(t, json_int_at(t, &jdoc, {tape.Name("version")}), 1)
		testing.expect_value(t, json_int_at(t, &jdoc, {tape.Name("summary"), tape.Name("total")}), 3)
		testing.expect_value(t, json_int_at(t, &jdoc, {tape.Name("summary"), tape.Name("errors")}), 1)
		testing.expect_value(t, json_int_at(t, &jdoc, {tape.Name("summary"), tape.Name("warnings")}), 1)
		testing.expect_value(t, json_int_at(t, &jdoc, {tape.Name("summary"), tape.Name("baselined")}), 0)
		testing.expect_value(t, json_int_at(t, &jdoc, {tape.Name("summary"), tape.Name("new")}), 3)
		testing.expect_value(t, json_len_at(t, &jdoc, {tape.Name("diagnostics")}), 3)
		jfp0 := json_str_at(t, &jdoc, {tape.Name("diagnostics"), tape.Index(0), tape.Name("fingerprint")}); defer delete(jfp0)
		testing.expect(t, is_sha256_hex(jfp0), jfp0)
		jsp0 := json_str_at(t, &jdoc, {tape.Name("diagnostics"), tape.Index(0), tape.Name("schema_path")}); defer delete(jsp0)
		testing.expect_value(t, jsp0, "/properties/a/type")

		// Emit SARIF (2 deduplicated rules for 3 results, URI escaping, partialFingerprints, properties, omitted locations/region)
		sf_sb := strings.builder_make()
		defer strings.builder_destroy(&sf_sb)
		sf_sink: cli.Out_Stream
		cli.out_stream_init(&sf_sink, strings.to_writer(&sf_sb))
		testing.expect(t, cli.ci_report_emit(&rep, .Sarif, &sf_sink, context.allocator))
		testing.expect(t, cli.out_stream_flush(&sf_sink))
		doc := parse_json_doc(t, strings.to_string(sf_sb))
		defer tape.destroy_document(&doc)
		expect_sarif_envelope(t, &doc, 2, 3)

		u0 := json_str_at(t, &doc, {tape.Name("runs"), tape.Index(0), tape.Name("results"), tape.Index(0), tape.Name("locations"), tape.Index(0), tape.Name("physicalLocation"), tape.Name("artifactLocation"), tape.Name("uri")})
		defer delete(u0)
		testing.expect_value(t, u0, "dir/a:b,c%251.json")
		testing.expect_value(t, json_int_at(t, &doc, {tape.Name("runs"), tape.Index(0), tape.Name("results"), tape.Index(0), tape.Name("ruleIndex")}), 0)
		testing.expect_value(t, json_int_at(t, &doc, {tape.Name("runs"), tape.Index(0), tape.Name("results"), tape.Index(1), tape.Name("ruleIndex")}), 0)
		testing.expect_value(t, json_int_at(t, &doc, {tape.Name("runs"), tape.Index(0), tape.Name("results"), tape.Index(2), tape.Name("ruleIndex")}), 1)
		sfp0 := json_str_at(t, &doc, {tape.Name("runs"), tape.Index(0), tape.Name("results"), tape.Index(0), tape.Name("partialFingerprints"), tape.Name("primaryLocationLineHash")}); defer delete(sfp0)
		testing.expect_value(t, sfp0, jfp0)
		// Stdin result omits `locations`.
		_, has_loc1 := json_at(&doc, {tape.Name("runs"), tape.Index(0), tape.Name("results"), tape.Index(1), tape.Name("locations")})
		testing.expect(t, !has_loc1, "stdin SARIF result must omit locations")
		// File-level result with line == 0 omits `region`.
		_, has_reg2 := json_at(&doc, {tape.Name("runs"), tape.Index(0), tape.Name("results"), tape.Index(2), tape.Name("locations"), tape.Index(0), tape.Name("physicalLocation"), tape.Name("region")})
		testing.expect(t, !has_reg2, "line==0 SARIF result must omit region")
		// Properties on result 0.
		p0 := json_str_at(t, &doc, {tape.Name("runs"), tape.Index(0), tape.Name("results"), tape.Index(0), tape.Name("properties"), tape.Name("pointer")}); defer delete(p0)
		sp0 := json_str_at(t, &doc, {tape.Name("runs"), tape.Index(0), tape.Name("results"), tape.Index(0), tape.Name("properties"), tape.Name("schemaPath")}); defer delete(sp0)
		s0 := json_str_at(t, &doc, {tape.Name("runs"), tape.Index(0), tape.Name("results"), tape.Index(0), tape.Name("properties"), tape.Name("suggestion")}); defer delete(s0)
		testing.expect_value(t, p0, "/a")
		testing.expect_value(t, sp0, "/properties/a/type")
		testing.expect_value(t, s0, "fix")

		// Emit GitLab (major / minor / info, <stdin> fallback, line >= 1 fallback, exact fingerprint match).
		gl_sb := strings.builder_make()
		defer strings.builder_destroy(&gl_sb)
		gl_sink: cli.Out_Stream
		cli.out_stream_init(&gl_sink, strings.to_writer(&gl_sb))
		testing.expect(t, cli.ci_report_emit(&rep, .Gitlab, &gl_sink, context.allocator))
		testing.expect(t, cli.out_stream_flush(&gl_sink))
		gdoc := parse_json_doc(t, strings.to_string(gl_sb))
		defer tape.destroy_document(&gdoc)
		testing.expect_value(t, json_len_at(t, &gdoc, nil), 3)
		glfp0 := json_str_at(t, &gdoc, {tape.Index(0), tape.Name("fingerprint")}); defer delete(glfp0)
		testing.expect_value(t, glfp0, jfp0)
		sev0 := json_str_at(t, &gdoc, {tape.Index(0), tape.Name("severity")}); defer delete(sev0)
		sev1 := json_str_at(t, &gdoc, {tape.Index(1), tape.Name("severity")}); defer delete(sev1)
		sev2 := json_str_at(t, &gdoc, {tape.Index(2), tape.Name("severity")}); defer delete(sev2)
		testing.expect_value(t, sev0, "major")
		testing.expect_value(t, sev1, "minor")
		testing.expect_value(t, sev2, "info")
		path1 := json_str_at(t, &gdoc, {tape.Index(1), tape.Name("location"), tape.Name("path")}); defer delete(path1)
		testing.expect_value(t, path1, "<stdin>")
		testing.expect_value(t, json_int_at(t, &gdoc, {tape.Index(2), tape.Name("location"), tape.Name("lines"), tape.Name("begin")}), 1)

		// Emit JUnit XML: valid XML 1.0, proper XML escaping, 4 tests (1 passing clean.json + 3 failing).
		ju_sb := strings.builder_make()
		defer strings.builder_destroy(&ju_sb)
		ju_sink: cli.Out_Stream
		cli.out_stream_init(&ju_sink, strings.to_writer(&ju_sb))
		testing.expect(t, cli.ci_report_emit(&rep, .Junit, &ju_sink, context.allocator))
		testing.expect(t, cli.out_stream_flush(&ju_sink))
		ju_xml := strings.to_string(ju_sb)
		xerr := engine.validate(transmute([]u8)ju_xml, engine.spec_of_id(.Xml), {})
		testing.expectf(t, xerr == nil, "invalid JUnit XML (%v):\n%s", xerr, ju_xml)
		testing.expect(t, strings.contains(ju_xml, `tests="4" failures="3" errors="0"`), ju_xml)
		testing.expect(t, strings.contains(ju_xml, `<testcase classname="stury unit" name="clean.json"/>`), ju_xml)
		testing.expect(t, strings.contains(ju_xml, `&lt;tag &amp; &quot;q&quot; &apos;s&apos;&gt;`), ju_xml)
		testing.expect(t, strings.contains(ju_xml, `&#13;&#10;`), ju_xml)
	}
}

@(test)
ci_report_check_syntax_dups_schema_and_redact :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	sch := write_tmp_file(t, dir, "user.schema.json", transmute([]u8)string(`{
		"type": "object",
		"required": ["id", "secret"],
		"properties": {
			"id": {"type": "integer", "minimum": 1},
			"secret": {"type": "string", "minLength": 10}
		},
		"additionalProperties": false
	}`)); defer delete(sch)

	ok_f := write_tmp_file(t, dir, "ok.json", transmute([]u8)string("{\n  \"id\": 7,\n  \"secret\": \"top-secret-value\"\n}\n")); defer delete(ok_f)
	bad_schema_f := write_tmp_file(t, dir, "bad_schema.json", transmute([]u8)string("{\n  \"id\": 0,\n  \"secret\": \"s3cr3t!\",\n  \"extra\": true\n}\n")); defer delete(bad_schema_f)
	bad_syn_f := write_tmp_file(t, dir, "bad_syn.json", transmute([]u8)string("{\n  \"id\": 01\n}\n")); defer delete(bad_syn_f)
	dup_f := write_tmp_file(t, dir, "dup.json", transmute([]u8)string("{\"a\":1,\"a\":2}\n")); defer delete(dup_f)

	// 1. Passing check emits valid empty JSON, SARIF, GitHub, GitLab, and passing JUnit XML.
	{
		rj := invoke({"check", "--schema", sch, "--report", "json", ok_f}); defer run_out_destroy(&rj)
		testing.expect_value(t, rj.code, 0)
		testing.expect_value(t, rj.stderr, "")
		jdoc := parse_json_doc(t, rj.stdout); defer tape.destroy_document(&jdoc)
		testing.expect_value(t, json_int_at(t, &jdoc, {tape.Name("summary"), tape.Name("total")}), 0)
		testing.expect_value(t, json_len_at(t, &jdoc, {tape.Name("diagnostics")}), 0)

		rs := invoke({"check", "--schema", sch, "--report", "sarif", ok_f}); defer run_out_destroy(&rs)
		testing.expect_value(t, rs.code, 0)
		testing.expect_value(t, rs.stderr, "")
		doc := parse_json_doc(t, rs.stdout); defer tape.destroy_document(&doc)
		expect_sarif_envelope(t, &doc, 0, 0)

		rg := invoke({"check", "--schema", sch, "--report", "github", ok_f}); defer run_out_destroy(&rg)
		testing.expect_value(t, rg.code, 0)
		testing.expect_value(t, rg.stdout, "")
		testing.expect_value(t, rg.stderr, "")

		rl := invoke({"check", "--schema", sch, "--report", "gitlab", ok_f}); defer run_out_destroy(&rl)
		testing.expect_value(t, rl.code, 0)
		testing.expect_value(t, rl.stdout, "[]\n")
		testing.expect_value(t, rl.stderr, "")

		rju := invoke({"check", "--schema", sch, "--report", "junit", ok_f}); defer run_out_destroy(&rju)
		testing.expect_value(t, rju.code, 0)
		testing.expect_value(t, rju.stderr, "")
		testing.expect(t, engine.validate(transmute([]u8)rju.stdout, engine.spec_of_id(.Xml), {}) == nil, rju.stdout)
		testing.expect(t, strings.contains(rju.stdout, `tests="1" failures="0"`), rju.stdout)
		testing.expect(t, strings.contains(rju.stdout, "<testcase "), rju.stdout)
		testing.expect(t, !strings.contains(rju.stdout, "<failure "), rju.stdout)
	}

	// 2. Syntax error (file + stdin + empty JSON) -> exit 5.
	{
		rs := invoke({"check", "--report", "sarif", bad_syn_f}); defer run_out_destroy(&rs)
		testing.expect_value(t, rs.code, 5)
		testing.expect_value(t, rs.stderr, "")
		doc := parse_json_doc(t, rs.stdout); defer tape.destroy_document(&doc)
		expect_sarif_envelope(t, &doc, 1, 1)
		rid := json_str_at(t, &doc, {tape.Name("runs"), tape.Index(0), tape.Name("results"), tape.Index(0), tape.Name("ruleId")}); defer delete(rid)
		testing.expect(t, strings.has_prefix(rid, "parse."), rid)
		testing.expect_value(t, json_int_at(t, &doc, {tape.Name("runs"), tape.Index(0), tape.Name("results"), tape.Index(0), tape.Name("locations"), tape.Index(0), tape.Name("physicalLocation"), tape.Name("region"), tape.Name("startLine")}), 2)

		rg := invoke({"check", "--report", "github", bad_syn_f}); defer run_out_destroy(&rg)
		testing.expect_value(t, rg.code, 5)
		testing.expect_value(t, rg.stderr, "")
		testing.expect(t, strings.has_prefix(rg.stdout, "::error file="), rg.stdout)
		testing.expect(t, strings.contains(rg.stdout, ",line=2,col="), rg.stdout)

		// Stdin syntax error omits file/line/col in GitHub and locations in SARIF.
		r_stdin_gh := invoke_str({"check", "--report", "github"}, `{"a":}`); defer run_out_destroy(&r_stdin_gh)
		testing.expect_value(t, r_stdin_gh.code, 5)
		testing.expect(t, strings.has_prefix(r_stdin_gh.stdout, "::error title=parse."), r_stdin_gh.stdout)
		testing.expect(t, !strings.contains(r_stdin_gh.stdout, "file="), r_stdin_gh.stdout)

		r_empty := invoke_str({"check", "--report", "sarif"}, "   \n"); defer run_out_destroy(&r_empty)
		testing.expect_value(t, r_empty.code, 5)
		edoc := parse_json_doc(t, r_empty.stdout); defer tape.destroy_document(&edoc)
		expect_sarif_envelope(t, &edoc, 1, 1)
		erid := json_str_at(t, &edoc, {tape.Name("runs"), tape.Index(0), tape.Name("results"), tape.Index(0), tape.Name("ruleId")}); defer delete(erid)
		testing.expect_value(t, erid, "parse.empty_input")
	}

	// 3. Duplicate key refusal -> exit 5, `parse.duplicate_key`.
	{
		rd := invoke({"check", "--dups", "refuse", "--report", "sarif", dup_f}); defer run_out_destroy(&rd)
		testing.expect_value(t, rd.code, 5)
		testing.expect_value(t, rd.stderr, "")
		doc := parse_json_doc(t, rd.stdout); defer tape.destroy_document(&doc)
		expect_sarif_envelope(t, &doc, 1, 1)
		rid := json_str_at(t, &doc, {tape.Name("runs"), tape.Index(0), tape.Name("results"), tape.Index(0), tape.Name("ruleId")}); defer delete(rid)
		testing.expect_value(t, rid, "parse.duplicate_key")
	}

	// 4. Schema validation + `--redact /secret` across json, sarif, github, gitlab, junit -> exit 1, plus line-shift fingerprint stability.
	{
		rj := invoke({"check", "--schema", sch, "--report", "json", "--redact", "/secret", bad_schema_f}); defer run_out_destroy(&rj)
		testing.expect_value(t, rj.code, 1)
		testing.expect_value(t, rj.stderr, "")
		testing.expect(t, !strings.contains(rj.stdout, "s3cr3t!"), rj.stdout)
		testing.expect(t, strings.contains(rj.stdout, "[REDACTED]"), rj.stdout)
		jdoc := parse_json_doc(t, rj.stdout); defer tape.destroy_document(&jdoc)
		testing.expect_value(t, json_int_at(t, &jdoc, {tape.Name("summary"), tape.Name("total")}), 3)
		testing.expect_value(t, json_int_at(t, &jdoc, {tape.Name("summary"), tape.Name("errors")}), 3)
		fp_orig := json_str_at(t, &jdoc, {tape.Name("diagnostics"), tape.Index(0), tape.Name("fingerprint")}); defer delete(fp_orig)
		testing.expect(t, is_sha256_hex(fp_orig), fp_orig)
		testing.expect_value(t, json_int_at(t, &jdoc, {tape.Name("diagnostics"), tape.Index(0), tape.Name("line")}), 2)

		// Inserting blank lines above the error shifts `line` from 2 to 5, yet fingerprint stays IDENTICAL.
		shifted_err := os.write_entire_file(bad_schema_f, transmute([]u8)string("\n\n\n{\n  \"id\": 0,\n  \"secret\": \"s3cr3t!\",\n  \"extra\": true\n}\n"))
		testing.expect(t, shifted_err == nil, "rewrite shifted bad_schema_f")
		rj_shift := invoke({"check", "--schema", sch, "--report", "json", "--redact", "/secret", bad_schema_f}); defer run_out_destroy(&rj_shift)
		testing.expect_value(t, rj_shift.code, 1)
		jsdoc := parse_json_doc(t, rj_shift.stdout); defer tape.destroy_document(&jsdoc)
		fp_shift := json_str_at(t, &jsdoc, {tape.Name("diagnostics"), tape.Index(0), tape.Name("fingerprint")}); defer delete(fp_shift)
		testing.expect_value(t, json_int_at(t, &jsdoc, {tape.Name("diagnostics"), tape.Index(0), tape.Name("line")}), 5)
		testing.expect_value(t, fp_shift, fp_orig)

		rs := invoke({"check", "--schema", sch, "--report", "sarif", "--redact", "/secret", bad_schema_f}); defer run_out_destroy(&rs)
		testing.expect_value(t, rs.code, 1)
		testing.expect_value(t, rs.stderr, "")
		testing.expect(t, !strings.contains(rs.stdout, "s3cr3t!"), rs.stdout)
		testing.expect(t, strings.contains(rs.stdout, "[REDACTED]"), rs.stdout)
		doc := parse_json_doc(t, rs.stdout); defer tape.destroy_document(&doc)
		expect_sarif_envelope(t, &doc, 3, 3)
		sfp0 := json_str_at(t, &doc, {tape.Name("runs"), tape.Index(0), tape.Name("results"), tape.Index(0), tape.Name("partialFingerprints"), tape.Name("primaryLocationLineHash")}); defer delete(sfp0)
		testing.expect_value(t, sfp0, fp_orig)

		rg := invoke({"check", "--schema", sch, "--report", "github", "--redact", "/secret", bad_schema_f}); defer run_out_destroy(&rg)
		testing.expect_value(t, rg.code, 1)
		testing.expect_value(t, rg.stderr, "")
		testing.expect(t, !strings.contains(rg.stdout, "s3cr3t!"), rg.stdout)
		testing.expect(t, strings.contains(rg.stdout, "[REDACTED]"), rg.stdout)
		testing.expect(t, strings.contains(rg.stdout, "title=schema."), rg.stdout)

		rl := invoke({"check", "--schema", sch, "--report", "gitlab", "--redact", "/secret", bad_schema_f}); defer run_out_destroy(&rl)
		testing.expect_value(t, rl.code, 1)
		testing.expect_value(t, rl.stderr, "")
		testing.expect(t, !strings.contains(rl.stdout, "s3cr3t!"), rl.stdout)
		testing.expect(t, strings.contains(rl.stdout, "[REDACTED]"), rl.stdout)
		gdoc := parse_json_doc(t, rl.stdout); defer tape.destroy_document(&gdoc)
		testing.expect_value(t, json_len_at(t, &gdoc, nil), 3)
		fp0 := json_str_at(t, &gdoc, {tape.Index(0), tape.Name("fingerprint")}); defer delete(fp0)
		testing.expect_value(t, fp0, fp_orig)

		rju := invoke({"check", "--schema", sch, "--report", "junit", "--redact", "/secret", bad_schema_f}); defer run_out_destroy(&rju)
		testing.expect_value(t, rju.code, 1)
		testing.expect_value(t, rju.stderr, "")
		testing.expect(t, !strings.contains(rju.stdout, "s3cr3t!"), rju.stdout)
		testing.expect(t, strings.contains(rju.stdout, "[REDACTED]"), rju.stdout)
		testing.expect(t, engine.validate(transmute([]u8)rju.stdout, engine.spec_of_id(.Xml), {}) == nil, rju.stdout)
		testing.expect(t, strings.contains(rju.stdout, `tests="1" failures="1"`), rju.stdout)
	}
}

@(test)
ci_report_check_multifile_walk_and_parallel_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	data_dir := join_path(t, dir, "configs"); defer delete(data_dir)
	testing.expect(t, os.make_directory(data_dir) == nil, "mkdir configs")

	sch := write_tmp_file(t, dir, "cfg.schema.json", transmute([]u8)string(
		`{"type":"object","required":["id","name"],"properties":{"id":{"type":"integer","minimum":0},"name":{"type":"string"}}}`,
	)); defer delete(sch)

	f_ok := write_tmp_file(t, data_dir, "01_ok.json", transmute([]u8)string(`{"id":1,"name":"ok"}`)); defer delete(f_ok)
	f_bad1 := write_tmp_file(t, data_dir, "02_bad_schema.json", transmute([]u8)string(`{"id":-2,"name":42}`)); defer delete(f_bad1)
	f_bad2 := write_tmp_file(t, data_dir, "03_bad_syntax.json", transmute([]u8)string(`{"id": 01}`)); defer delete(f_bad2)

	// Directory walk produces ONE unified SARIF / GitLab document across all files, exit 5.
	{
		rs := invoke({"check", "--schema", sch, "--report", "sarif", data_dir}); defer run_out_destroy(&rs)
		testing.expect_value(t, rs.code, 5)
		testing.expect_value(t, rs.stderr, "")
		doc := parse_json_doc(t, rs.stdout); defer tape.destroy_document(&doc)
		expect_sarif_envelope(t, &doc, 3, 3)

		rl := invoke({"check", "--schema", sch, "--report", "gitlab", data_dir}); defer run_out_destroy(&rl)
		testing.expect_value(t, rl.code, 5)
		testing.expect_value(t, rl.stderr, "")
		gdoc := parse_json_doc(t, rl.stdout); defer tape.destroy_document(&gdoc)
		testing.expect_value(t, json_len_at(t, &gdoc, nil), 3)

		rg := invoke({"check", "--schema", sch, "--report", "github", data_dir}); defer run_out_destroy(&rg)
		testing.expect_value(t, rg.code, 5)
		testing.expect_value(t, rg.stderr, "")
		lines := strings.split_lines(strings.trim_right(rg.stdout, "\n"), context.allocator)
		defer delete(lines)
		testing.expect_value(t, len(lines), 3)

		rju := invoke({"check", "--schema", sch, "--report", "junit", data_dir}); defer run_out_destroy(&rju)
		testing.expect_value(t, rju.code, 5)
		testing.expect_value(t, rju.stderr, "")
		testing.expect(t, engine.validate(transmute([]u8)rju.stdout, engine.spec_of_id(.Xml), {}) == nil, rju.stdout)
		testing.expect(t, strings.contains(rju.stdout, `tests="3" failures="2"`), rju.stdout)
		testing.expect(t, strings.contains(rju.stdout, "01_ok.json\"/>"), rju.stdout)
	}

	// Parallel NDJSON parity (`--threads 1` vs `--threads 4`) across json, sarif, github, gitlab, junit.
	{
		inv_sb := strings.builder_make()
		defer strings.builder_destroy(&inv_sb)
		for i in 0 ..< 2500 {
			if i == 600 || i == 1700 {
				strings.write_string(&inv_sb, "{\"id\":-5,\"name\":123,\"pad\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"}\n")
			} else {
				fmt.sbprintf(&inv_sb, "{{\"id\":%d,\"name\":\"user-%04d\",\"pad\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"}}\n", i, i)
			}
		}
		nd_p := write_tmp_file(t, dir, "big.ndjson", transmute([]u8)strings.to_string(inv_sb)); defer delete(nd_p)

		for rep in ([5]string{"json", "sarif", "github", "gitlab", "junit"}) {
			r1 := invoke({"check", "--threads", "1", "--schema", sch, "--report", rep, nd_p}); defer run_out_destroy(&r1)
			r4 := invoke({"check", "--threads", "4", "--schema", sch, "--report", rep, nd_p}); defer run_out_destroy(&r4)
			testing.expect_value(t, r1.code, 1)
			testing.expect_value(t, r4.code, 1)
			testing.expect_value(t, r4.stdout, r1.stdout)
			testing.expect_value(t, r4.stderr, "")
			testing.expect_value(t, r1.stderr, "")
		}
	}
}

@(test)
ci_report_check_filter_jq_and_jsonpath :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	sch := write_tmp_file(t, dir, "user.json", transmute([]u8)string(`{
		"type": "object",
		"properties": {
			"user": {
				"type": "object",
				"properties": {"name": {"type": "string"}, "age": {"type": "integer"}},
				"additionalProperties": false
			},
			"items": {
				"type": "array",
				"items": {
					"type": "object",
					"properties": {"sku": {"type": "string"}},
					"additionalProperties": false
				}
			}
		},
		"additionalProperties": false
	}`)); defer delete(sch)

	// Passing filter emits valid empty SARIF / empty GitHub / `[]\n` GitLab.
	{
		rs := invoke({"check", "--filter", ".user.name", "--schema", sch, "--report", "sarif"}); defer run_out_destroy(&rs)
		testing.expect_value(t, rs.code, 0)
		testing.expect_value(t, rs.stderr, "")
		doc := parse_json_doc(t, rs.stdout); defer tape.destroy_document(&doc)
		expect_sarif_envelope(t, &doc, 0, 0)

		rg := invoke({"check", "--filter", ".user.name", "--schema", sch, "--report", "github"}); defer run_out_destroy(&rg)
		testing.expect_value(t, rg.code, 0)
		testing.expect_value(t, rg.stdout, "")

		rl := invoke({"check", "--filter", ".user.name", "--schema", sch, "--report", "gitlab"}); defer run_out_destroy(&rl)
		testing.expect_value(t, rl.code, 0)
		testing.expect_value(t, rl.stdout, "[]\n")
	}

	// Failing inline filter includes suggestion + pointer, omits `file=` on GitHub and `locations` on SARIF.
	{
		rs := invoke({"check", "--filter", ".user.nmae", "--schema", sch, "--report", "sarif"}); defer run_out_destroy(&rs)
		testing.expect_value(t, rs.code, 1)
		testing.expect_value(t, rs.stderr, "")
		doc := parse_json_doc(t, rs.stdout); defer tape.destroy_document(&doc)
		expect_sarif_envelope(t, &doc, 1, 1)
		rid := json_str_at(t, &doc, {tape.Name("runs"), tape.Index(0), tape.Name("results"), tape.Index(0), tape.Name("ruleId")}); defer delete(rid)
		sug := json_str_at(t, &doc, {tape.Name("runs"), tape.Index(0), tape.Name("results"), tape.Index(0), tape.Name("properties"), tape.Name("suggestion")}); defer delete(sug)
		ptr := json_str_at(t, &doc, {tape.Name("runs"), tape.Index(0), tape.Name("results"), tape.Index(0), tape.Name("properties"), tape.Name("pointer")}); defer delete(ptr)
		testing.expect_value(t, rid, "filter.unknown_property")
		testing.expect_value(t, sug, "name")
		testing.expect_value(t, ptr, ".user.nmae")

		rg := invoke({"check", "--filter", ".user.nmae", "--schema", sch, "--report", "github"}); defer run_out_destroy(&rg)
		testing.expect_value(t, rg.code, 1)
		testing.expect(t, strings.has_prefix(rg.stdout, "::error title=filter.unknown_property::"), rg.stdout)
		testing.expect(t, strings.contains(rg.stdout, `did you mean "name"?`), rg.stdout)

		rl := invoke({"check", "--filter", ".user.nmae", "--schema", sch, "--report", "gitlab"}); defer run_out_destroy(&rl)
		testing.expect_value(t, rl.code, 1)
		gdoc := parse_json_doc(t, rl.stdout); defer tape.destroy_document(&gdoc)
		testing.expect_value(t, json_len_at(t, &gdoc, nil), 1)

		rj := invoke({"check", "--filter", ".user.nmae", "--schema", sch, "--report", "json"}); defer run_out_destroy(&rj)
		testing.expect_value(t, rj.code, 1)
		jdoc := parse_json_doc(t, rj.stdout); defer tape.destroy_document(&jdoc)
		jsug := json_str_at(t, &jdoc, {tape.Name("diagnostics"), tape.Index(0), tape.Name("suggestion")}); defer delete(jsug)
		testing.expect_value(t, jsug, "name")

		rju := invoke({"check", "--filter", ".user.nmae", "--schema", sch, "--report", "junit"}); defer run_out_destroy(&rju)
		testing.expect_value(t, rju.code, 1)
		testing.expect(t, engine.validate(transmute([]u8)rju.stdout, engine.spec_of_id(.Xml), {}) == nil, rju.stdout)
		testing.expect(t, strings.contains(rju.stdout, `type="filter.unknown_property"`), rju.stdout)
	}

	// `-f query.jq` sets `file` location in SARIF/GitHub/GitLab, and `schema check --jsonpath --filter` works.
	{
		jq_f := write_tmp_file(t, dir, "query.jq", transmute([]u8)string(".user.nmae\n")); defer delete(jq_f)
		rf := invoke({"check", "-f", "--filter", jq_f, "--schema", sch, "--report", "github"}); defer run_out_destroy(&rf)
		testing.expect_value(t, rf.code, 1)
		testing.expect(t, strings.contains(rf.stdout, "file="), rf.stdout)
		testing.expect(t, strings.contains(rf.stdout, "query.jq"), rf.stdout)

		rjp := invoke({"schema", "check", "--jsonpath", "--filter", "$.items[*].suk", "--schema", sch, "--report", "sarif"}); defer run_out_destroy(&rjp)
		testing.expect_value(t, rjp.code, 1)
		doc := parse_json_doc(t, rjp.stdout); defer tape.destroy_document(&doc)
		expect_sarif_envelope(t, &doc, 1, 1)
		sug := json_str_at(t, &doc, {tape.Name("runs"), tape.Index(0), tape.Name("results"), tape.Index(0), tape.Name("properties"), tape.Name("suggestion")}); defer delete(sug)
		testing.expect_value(t, sug, "sku")

		// Filter syntax error preserves exit 3.
		rsyn := invoke({"check", "--filter", ".[", "--schema", sch, "--report", "sarif"}); defer run_out_destroy(&rsyn)
		testing.expect_value(t, rsyn.code, 3)
	}
}

@(test)
ci_report_diff_compat_backward_forward_full_and_shape :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	s_old := write_tmp_file(t, dir, "v1.schema.json", transmute([]u8)string(`{
		"type": "object",
		"required": ["age"],
		"properties": {"age": {"type": "integer"}},
		"additionalProperties": false
	}`)); defer delete(s_old)
	s_wide := write_tmp_file(t, dir, "v2_wide.schema.json", transmute([]u8)string(`{
		"type": "object",
		"required": ["age"],
		"properties": {"age": {"type": "number"}, "nick": {"type": "string"}},
		"additionalProperties": false
	}`)); defer delete(s_wide)
	s_narrow := write_tmp_file(t, dir, "v2_narrow.schema.json", transmute([]u8)string(`{
		"type": "object",
		"required": ["age"],
		"properties": {"age": {"type": "integer", "minimum": 18}},
		"additionalProperties": false
	}`)); defer delete(s_narrow)

	// 1. Backward-compatible widening -> exit 0, zero findings.
	{
		rs := invoke({"diff", "--schema", "--compat", "backward", "--report", "sarif", s_old, s_wide}); defer run_out_destroy(&rs)
		testing.expect_value(t, rs.code, 0)
		testing.expect_value(t, rs.stderr, "")
		doc := parse_json_doc(t, rs.stdout); defer tape.destroy_document(&doc)
		expect_sarif_envelope(t, &doc, 0, 0)

		rg := invoke({"schema", "diff", "--compat", "backward", "--report", "github", s_old, s_wide}); defer run_out_destroy(&rg)
		testing.expect_value(t, rg.code, 0)
		testing.expect_value(t, rg.stdout, "")

		rl := invoke({"diff", "--old-schema", s_old, "--new-schema", s_wide, "--compat", "backward", "--report", "gitlab"}); defer run_out_destroy(&rl)
		testing.expect_value(t, rl.code, 0)
		testing.expect_value(t, rl.stdout, "[]\n")
	}

	// 2. Backward-breaking narrowing -> exit 1, findings include change pointer + witness.
	{
		rs := invoke({"diff", "--old-schema", s_old, "--new-schema", s_narrow, "--compat", "backward", "--report", "sarif"}); defer run_out_destroy(&rs)
		testing.expect_value(t, rs.code, 1)
		testing.expect_value(t, rs.stderr, "")
		doc := parse_json_doc(t, rs.stdout); defer tape.destroy_document(&doc)
		expect_sarif_envelope(t, &doc, -1, -1)
		nres := json_len_at(t, &doc, {tape.Name("runs"), tape.Index(0), tape.Name("results")})
		testing.expect(t, nres >= 2, rs.stdout)
		testing.expect(t, strings.contains(rs.stdout, "compat.breaking"), rs.stdout)
		testing.expect(t, strings.contains(rs.stdout, "witness"), rs.stdout)
		testing.expect(t, strings.contains(rs.stdout, "v2_narrow.schema.json"), rs.stdout)
		testing.expect(t, strings.contains(rs.stdout, `"/age"`), rs.stdout)

		rg := invoke({"schema", "diff", "--compat", "backward", "--report", "github", s_old, s_narrow}); defer run_out_destroy(&rg)
		testing.expect_value(t, rg.code, 1)
		testing.expect(t, strings.contains(rg.stdout, "::error file="), rg.stdout)
		testing.expect(t, strings.contains(rg.stdout, "title=compat.breaking"), rg.stdout)

		rl := invoke({"diff", "--schema", "--compat", "full", "--report", "gitlab", s_old, s_narrow}); defer run_out_destroy(&rl)
		testing.expect_value(t, rl.code, 1)
		gdoc := parse_json_doc(t, rl.stdout); defer tape.destroy_document(&gdoc)
		testing.expect(t, json_len_at(t, &gdoc, nil) >= 2, rl.stdout)

		rju := invoke({"diff", "--old-schema", s_old, "--new-schema", s_narrow, "--compat", "backward", "--report", "junit"}); defer run_out_destroy(&rju)
		testing.expect_value(t, rju.code, 1)
		testing.expect(t, engine.validate(transmute([]u8)rju.stdout, engine.spec_of_id(.Xml), {}) == nil, rju.stdout)
		testing.expect(t, strings.contains(rju.stdout, `type="compat.breaking"`), rju.stdout)
	}

	// 3. Forward-breaking widening (`d1` integer -> `d2` number under `diff --shape --compat forward`) -> exit 1.
	{
		d1 := write_tmp_file(t, dir, "d1.json", transmute([]u8)string(`{"a":1}`)); defer delete(d1)
		d2 := write_tmp_file(t, dir, "d2.json", transmute([]u8)string(`{"a":1.5}`)); defer delete(d2)
		rf := invoke({"diff", "--shape", "--compat", "forward", "--report", "sarif", d1, d2}); defer run_out_destroy(&rf)
		testing.expect_value(t, rf.code, 1)
		doc := parse_json_doc(t, rf.stdout); defer tape.destroy_document(&doc)
		expect_sarif_envelope(t, &doc, -1, -1)
		testing.expect(t, strings.contains(rf.stdout, "compat.forward_breaking"), rf.stdout)
	}
}

@(test)
ci_report_fmt_check_and_edit_check :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	clean_f := write_tmp_file(t, dir, "clean.json", transmute([]u8)string("{\n  \"a\": 1,\n  \"b\": 2\n}\n")); defer delete(clean_f)
	ugly1 := write_tmp_file(t, dir, "ugly1.json", transmute([]u8)string("{\"a\":1,\"b\":2}\n")); defer delete(ugly1)
	ugly2 := write_tmp_file(t, dir, "ugly2.json", transmute([]u8)string("{\n  \"a\": 1,\n  \"b\":2\n}\n")); defer delete(ugly2)
	patch_f := write_tmp_file(t, dir, "patch.json", transmute([]u8)string(`[{"op":"replace","path":"/a","value":99}]`)); defer delete(patch_f)

	// 1. `fmt --check`: passing run emits empty SARIF / empty GitHub / `[]\n` GitLab.
	{
		rs := invoke({"fmt", "--check", "--report", "sarif", clean_f}); defer run_out_destroy(&rs)
		testing.expect_value(t, rs.code, 0)
		testing.expect_value(t, rs.stderr, "")
		doc := parse_json_doc(t, rs.stdout); defer tape.destroy_document(&doc)
		expect_sarif_envelope(t, &doc, 0, 0)

		rg := invoke({"fmt", "--check", "--report", "github", clean_f}); defer run_out_destroy(&rg)
		testing.expect_value(t, rg.code, 0)
		testing.expect_value(t, rg.stdout, "")
		testing.expect_value(t, rg.stderr, "")

		rl := invoke({"fmt", "--check", "--report", "gitlab", clean_f}); defer run_out_destroy(&rl)
		testing.expect_value(t, rl.code, 0)
		testing.expect_value(t, rl.stdout, "[]\n")
		testing.expect_value(t, rl.stderr, "")
	}

	// 2. `fmt --check` on multiple files: 1 clean + 2 unformatted -> ONE SARIF/GitLab doc, empty stderr, exact diff lines.
	{
		rs := invoke({"fmt", "--check", "--report", "sarif", clean_f, ugly1, ugly2}); defer run_out_destroy(&rs)
		testing.expect_value(t, rs.code, 1)
		testing.expect_value(t, rs.stderr, "")
		doc := parse_json_doc(t, rs.stdout); defer tape.destroy_document(&doc)
		expect_sarif_envelope(t, &doc, 1, 2)
		rid := json_str_at(t, &doc, {tape.Name("runs"), tape.Index(0), tape.Name("results"), tape.Index(0), tape.Name("ruleId")}); defer delete(rid)
		testing.expect_value(t, rid, "fmt.unformatted")
		// ugly2 differs first on line 3 (`"b":2` vs `"b": 2`).
		testing.expect_value(t, json_int_at(t, &doc, {tape.Name("runs"), tape.Index(0), tape.Name("results"), tape.Index(1), tape.Name("locations"), tape.Index(0), tape.Name("physicalLocation"), tape.Name("region"), tape.Name("startLine")}), 3)

		rg := invoke({"fmt", "--check", "--report", "github", clean_f, ugly1, ugly2}); defer run_out_destroy(&rg)
		testing.expect_value(t, rg.code, 1)
		testing.expect_value(t, rg.stderr, "")
		lines := strings.split_lines(strings.trim_right(rg.stdout, "\n"), context.allocator)
		defer delete(lines)
		testing.expect_value(t, len(lines), 2)
		testing.expect(t, strings.contains(lines[0], "title=fmt.unformatted::"), lines[0])
		testing.expect(t, strings.contains(lines[1], ",line=3,col="), lines[1])

		rl := invoke({"fmt", "--check", "--report", "gitlab", clean_f, ugly1, ugly2}); defer run_out_destroy(&rl)
		testing.expect_value(t, rl.code, 1)
		testing.expect_value(t, rl.stderr, "")
		gdoc := parse_json_doc(t, rl.stdout); defer tape.destroy_document(&gdoc)
		testing.expect_value(t, json_len_at(t, &gdoc, nil), 2)
		testing.expect_value(t, json_int_at(t, &gdoc, {tape.Index(1), tape.Name("location"), tape.Name("lines"), tape.Name("begin")}), 3)

		rju := invoke({"fmt", "--check", "--report", "junit", clean_f, ugly1, ugly2}); defer run_out_destroy(&rju)
		testing.expect_value(t, rju.code, 1)
		testing.expect_value(t, rju.stderr, "")
		testing.expect(t, engine.validate(transmute([]u8)rju.stdout, engine.spec_of_id(.Xml), {}) == nil, rju.stdout)
		testing.expect(t, strings.contains(rju.stdout, `tests="3" failures="2"`), rju.stdout)
		testing.expect(t, strings.contains(rju.stdout, `type="fmt.unformatted"`), rju.stdout)
	}

	// 3. `edit --check` (jq filter): passing identity `.` vs changing `.a = 99` across multiple files.
	{
		r_ok := invoke({"edit", "--check", "--report", "sarif", ".", clean_f}); defer run_out_destroy(&r_ok)
		testing.expect_value(t, r_ok.code, 0)
		testing.expect_value(t, r_ok.stderr, "")
		ok_doc := parse_json_doc(t, r_ok.stdout); defer tape.destroy_document(&ok_doc)
		expect_sarif_envelope(t, &ok_doc, 0, 0)

		rs := invoke({"edit", "--check", "--report", "sarif", ".a = 99", clean_f, ugly1}); defer run_out_destroy(&rs)
		testing.expect_value(t, rs.code, 1)
		testing.expect_value(t, rs.stderr, "")
		doc := parse_json_doc(t, rs.stdout); defer tape.destroy_document(&doc)
		expect_sarif_envelope(t, &doc, 1, 2)
		rid := json_str_at(t, &doc, {tape.Name("runs"), tape.Index(0), tape.Name("results"), tape.Index(0), tape.Name("ruleId")}); defer delete(rid)
		testing.expect_value(t, rid, "edit.changed")
		// In clean.json, `"a": 1` changes to `"a": 99` on line 2.
		testing.expect_value(t, json_int_at(t, &doc, {tape.Name("runs"), tape.Index(0), tape.Name("results"), tape.Index(0), tape.Name("locations"), tape.Index(0), tape.Name("physicalLocation"), tape.Name("region"), tape.Name("startLine")}), 2)

		rg := invoke({"edit", "--check", "--report", "github", ".a = 99", clean_f}); defer run_out_destroy(&rg)
		testing.expect_value(t, rg.code, 1)
		testing.expect_value(t, rg.stderr, "")
		testing.expect(t, strings.contains(rg.stdout, "title=edit.changed::"), rg.stdout)
		testing.expect(t, strings.contains(rg.stdout, ",line=2,col="), rg.stdout)

		rl := invoke({"edit", "--check", "--report", "gitlab", "--patch", patch_f, clean_f}); defer run_out_destroy(&rl)
		testing.expect_value(t, rl.code, 1)
		testing.expect_value(t, rl.stderr, "")
		gdoc := parse_json_doc(t, rl.stdout); defer tape.destroy_document(&gdoc)
		testing.expect_value(t, json_len_at(t, &gdoc, nil), 1)
		cn := json_str_at(t, &gdoc, {tape.Index(0), tape.Name("check_name")}); defer delete(cn)
		testing.expect_value(t, cn, "edit.changed")

		rju := invoke({"edit", "--check", "--report", "junit", "--patch", patch_f, clean_f}); defer run_out_destroy(&rju)
		testing.expect_value(t, rju.code, 1)
		testing.expect(t, engine.validate(transmute([]u8)rju.stdout, engine.spec_of_id(.Xml), {}) == nil, rju.stdout)
		testing.expect(t, strings.contains(rju.stdout, `type="edit.changed"`), rju.stdout)
	}
}

@(test)
ci_report_xsd_dtd_and_xml_attributes :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	xsd_v1 := write_tmp_file(t, dir, "inv_v1.xsd", transmute([]u8)string(`<?xml version="1.0"?>
<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
  <xs:simpleType name="Currency">
    <xs:restriction base="xs:string">
      <xs:enumeration value="USD"/>
      <xs:enumeration value="EUR"/>
    </xs:restriction>
  </xs:simpleType>
  <xs:element name="invoice">
    <xs:complexType>
      <xs:sequence>
        <xs:element name="price">
          <xs:complexType>
            <xs:simpleContent>
              <xs:extension base="xs:decimal">
                <xs:attribute name="currency" type="Currency" use="required"/>
              </xs:extension>
            </xs:simpleContent>
          </xs:complexType>
        </xs:element>
      </xs:sequence>
    </xs:complexType>
  </xs:element>
</xs:schema>
`)); defer delete(xsd_v1)

	xsd_v2 := write_tmp_file(t, dir, "inv_v2.xsd", transmute([]u8)string(`<?xml version="1.0"?>
<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
  <xs:simpleType name="Currency">
    <xs:restriction base="xs:string">
      <xs:enumeration value="USD"/>
    </xs:restriction>
  </xs:simpleType>
  <xs:element name="invoice">
    <xs:complexType>
      <xs:sequence>
        <xs:element name="price">
          <xs:complexType>
            <xs:simpleContent>
              <xs:extension base="xs:decimal">
                <xs:attribute name="currency" type="Currency" use="required"/>
              </xs:extension>
            </xs:simpleContent>
          </xs:complexType>
        </xs:element>
      </xs:sequence>
    </xs:complexType>
  </xs:element>
</xs:schema>
`)); defer delete(xsd_v2)

	dtd_f := write_tmp_file(t, dir, "note.dtd", transmute([]u8)string(`<!ELEMENT note (to, body)>
<!ELEMENT to (#PCDATA)>
<!ELEMENT body (#PCDATA)>
`)); defer delete(dtd_f)

	bad_xml := write_tmp_file(t, dir, "bad_inv.xml", transmute([]u8)string(`<invoice><price currency="GBP">19.99</price></invoice>`)); defer delete(bad_xml)
	bad_note := write_tmp_file(t, dir, "bad_note.xml", transmute([]u8)string(`<note><to>Ada</to></note>`)); defer delete(bad_note)

	// 1. XSD attribute enum validation across all 5 CI formats.
	for rep in ([5]string{"json", "sarif", "github", "gitlab", "junit"}) {
		r := invoke({"check", "--schema", xsd_v1, "--report", rep, bad_xml}); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 1, "xsd check --report %s: got %d (%s)", rep, r.code, r.stderr)
		testing.expect_value(t, r.stderr, "")
		testing.expectf(t, strings.contains(r.stdout, "schema.enum"), "missing schema.enum in %s: %s", rep, r.stdout)
		if rep == "junit" {
			testing.expect(t, engine.validate(transmute([]u8)r.stdout, engine.spec_of_id(.Xml), {}) == nil, r.stdout)
		} else if rep != "github" {
			doc := parse_json_doc(t, r.stdout); defer tape.destroy_document(&doc)
		}
	}

	// 2. XSD `.&attr` filter check (`did you mean "@currency"?`) across all 5 CI formats.
	for rep in ([5]string{"json", "sarif", "github", "gitlab", "junit"}) {
		r := invoke({"check", "--filter", ".invoice.price.&currecny", "--schema", xsd_v1, "--report", rep}); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 1, "xsd filter --report %s: got %d (%s)", rep, r.code, r.stderr)
		testing.expect_value(t, r.stderr, "")
		testing.expectf(t, strings.contains(r.stdout, "filter.unknown_property"), "missing code in %s: %s", rep, r.stdout)
		testing.expectf(t, strings.contains(r.stdout, "@currency"), "missing @currency suggestion in %s: %s", rep, r.stdout)
		if rep == "junit" {
			testing.expect(t, engine.validate(transmute([]u8)r.stdout, engine.spec_of_id(.Xml), {}) == nil, r.stdout)
		} else if rep != "github" {
			doc := parse_json_doc(t, r.stdout); defer tape.destroy_document(&doc)
		}
	}

	// 3. XSD schema compatibility diff across JSON, SARIF, and JUnit.
	for rep in ([3]string{"json", "sarif", "junit"}) {
		r := invoke({"diff", "--old-schema", xsd_v1, "--new-schema", xsd_v2, "--compat", "backward", "--report", rep}); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 1, "xsd diff --report %s: got %d (%s)", rep, r.code, r.stderr)
		testing.expect(t, strings.contains(r.stdout, "compat.breaking"), r.stdout)
		if rep == "junit" {
			testing.expect(t, engine.validate(transmute([]u8)r.stdout, engine.spec_of_id(.Xml), {}) == nil, r.stdout)
		} else {
			doc := parse_json_doc(t, r.stdout); defer tape.destroy_document(&doc)
		}
	}

	// 4. DTD validation error emits `schema.required` in JSON & JUnit.
	{
		r := invoke({"check", "--schema", dtd_f, "--report", "json", bad_note}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		doc := parse_json_doc(t, r.stdout); defer tape.destroy_document(&doc)
		code0 := json_str_at(t, &doc, {tape.Name("diagnostics"), tape.Index(0), tape.Name("code")}); defer delete(code0)
		testing.expect_value(t, code0, "schema.required")
	}
}

@(test)
ci_report_invalid_flag_combinations :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	f := write_tmp_file(t, dir, "a.json", transmute([]u8)string(`{"a":1}`)); defer delete(f)
	s := write_tmp_file(t, dir, "s.json", transmute([]u8)string(`{"type":"object"}`)); defer delete(s)
	q := join_path(t, dir, "q.jsonl"); defer delete(q)

	bad_cases := [?][]string{
		{"fmt", "--report", "sarif", f},
		{"fmt", "--report", "lines", f},
		{"fmt", "--check", "--report", "basic", f},
		{"fmt", "--check", "--report", "problem", f},
		{"edit", "--report", "sarif", ".a = 2", f},
		{"edit", "--report", "github", ".a = 2", f},
		{"edit", "--check", "--report", "basic", ".a = 2", f},
		{"edit", "--check", "--report", "problem", ".a = 2", f},
		{"edit", "--check", "--diff", "--report", "sarif", ".a = 2", f},
		{"diff", "--report", "sarif", f, f},
		{"diff", "--schema", "--report", "sarif", s, s},
		{"schema", "diff", "--report", "github", s, s},
		{"diff", "--schema", "--compat", "backward", "--report", "basic", s, s},
		{"diff", "--schema", "--compat", "backward", "--report", "problem", s, s},
		{"diff", "--schema", "--compat", "backward", "--json", "--report", "sarif", s, s},
		{"diff", "--compat", "backward", "--report", "sarif", f, f},
		{"diff", "--old-schema", s, "--compat", "backward", "--report", "json", f},
		{"check", "--filter", ".a", "--schema", s, "--report", "basic"},
		{"check", "--schema", s, "--quarantine", q, "--report", "sarif", f},
		{"--report", "sarif", ".", f},
		{"schema", "infer", "--report", "sarif", f},
		{"check", "--report", "bogus", f},
	}

	for args in bad_cases {
		r := invoke(args)
		testing.expectf(t, r.code == 2, "expected exit 2 for %v, got %d (stdout=%q stderr=%q)", args, r.code, r.stdout, r.stderr)
		testing.expectf(t, r.stderr != "", "expected stderr message for %v", args)
		run_out_destroy(&r)
	}
}

@(test)
ci_report_uri_junit_edit_and_caps :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. SARIF RFC 3986 URI encoding: Windows drive path, first-segment colon, UTF-8 non-ASCII.
	{
		rep: cli.CI_Report
		cli.ci_report_init(&rep, context.allocator, "stury uri")
		defer cli.ci_report_destroy(&rep)
		testing.expect(t, cli.ci_report_push(&rep, {code = "c1", level = .Error, file = `C:\repo\app 1.json`, line = 1, col = 1, message = "win"}))
		testing.expect(t, cli.ci_report_push(&rep, {code = "c1", level = .Error, file = "a:b.json", line = 1, col = 1, message = "colon"}))
		testing.expect(t, cli.ci_report_push(&rep, {code = "c1", level = .Error, file = "caf\xc3\xa9.json", line = 1, col = 1, message = "utf8"}))
		sb := strings.builder_make(); defer strings.builder_destroy(&sb)
		sink: cli.Out_Stream
		cli.out_stream_init(&sink, strings.to_writer(&sb))
		testing.expect(t, cli.ci_report_emit(&rep, .Sarif, &sink, context.allocator))
		testing.expect(t, cli.out_stream_flush(&sink))
		doc := parse_json_doc(t, strings.to_string(sb)); defer tape.destroy_document(&doc)
		u0 := json_str_at(t, &doc, {tape.Name("runs"), tape.Index(0), tape.Name("results"), tape.Index(0), tape.Name("locations"), tape.Index(0), tape.Name("physicalLocation"), tape.Name("artifactLocation"), tape.Name("uri")}); defer delete(u0)
		u1 := json_str_at(t, &doc, {tape.Name("runs"), tape.Index(0), tape.Name("results"), tape.Index(1), tape.Name("locations"), tape.Index(0), tape.Name("physicalLocation"), tape.Name("artifactLocation"), tape.Name("uri")}); defer delete(u1)
		u2 := json_str_at(t, &doc, {tape.Name("runs"), tape.Index(0), tape.Name("results"), tape.Index(2), tape.Name("locations"), tape.Index(0), tape.Name("physicalLocation"), tape.Name("artifactLocation"), tape.Name("uri")}); defer delete(u2)
		testing.expect_value(t, u0, "file:///C:/repo/app%201.json")
		testing.expect_value(t, u1, "a%3Ab.json")
		testing.expect_value(t, u2, "caf%C3%A9.json")
	}

	// 2. JUnit XML: strictly 1 <failure> per failing <testcase>, errors="0", XML 1.0 illegal-char + invalid-UTF-8 sanitization.
	{
		rep: cli.CI_Report
		cli.ci_report_init(&rep, context.allocator, "stury junit")
		defer cli.ci_report_destroy(&rep)
		testing.expect(t, cli.ci_report_add_target(&rep, "ok.json"))
		testing.expect(t, cli.ci_report_add_target(&rep, "multi.json"))
		testing.expect(t, cli.ci_report_push(&rep, {code = "schema.type", level = .Error, file = "multi.json", line = 2, col = 3, message = "bad\x01ctrl\xffbytes\xef\xbf\xbeend"}))
		testing.expect(t, cli.ci_report_push(&rep, {code = "schema.required", level = .Error, file = "multi.json", line = 4, col = 1, message = "missing bar"}))
		sb := strings.builder_make(); defer strings.builder_destroy(&sb)
		sink: cli.Out_Stream
		cli.out_stream_init(&sink, strings.to_writer(&sb))
		testing.expect(t, cli.ci_report_emit(&rep, .Junit, &sink, context.allocator))
		testing.expect(t, cli.out_stream_flush(&sink))
		xml := strings.to_string(sb)
		xerr := engine.validate(transmute([]u8)xml, engine.spec_of_id(.Xml), {})
		testing.expectf(t, xerr == nil, "JUnit XML invalid after illegal chars (%v):\n%s", xerr, xml)
		testing.expect(t, strings.contains(xml, `tests="2" failures="1" errors="0"`), xml)
		testing.expect_value(t, strings.count(xml, "<failure "), 1)
		testing.expect(t, strings.contains(xml, "schema.type"), xml)
		testing.expect(t, strings.contains(xml, "schema.required"), xml)
		testing.expect(t, strings.contains(xml, "missing bar"), xml)
	}

	// 3. `oneOf` matching multiple arms produces distinct `schema.one_of_many` code.
	{
		s := write_tmp_file(t, dir, "oneof.schema.json", transmute([]u8)string(`{"oneOf":[{"type":"integer"},{"minimum":0}]}`)); defer delete(s)
		d := write_tmp_file(t, dir, "oneof.json", transmute([]u8)string(`5`)); defer delete(d)
		r := invoke({"check", "--schema", s, "--report", "json", d}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		doc := parse_json_doc(t, r.stdout); defer tape.destroy_document(&doc)
		c0 := json_str_at(t, &doc, {tape.Name("diagnostics"), tape.Index(0), tape.Name("code")}); defer delete(c0)
		testing.expect_value(t, c0, "schema.one_of_many")
	}

	// 4. `--skip-bad --max-errors 2 --report json` caps parse errors to 2 while preserving exact totals and `summary.truncated`.
	{
		bad_nd := write_tmp_file(t, dir, "bad.ndjson", transmute([]u8)string("{\n{\n{\n{\n{\n")); defer delete(bad_nd)
		r := invoke({"check", "--from", "ndjson", "--skip-bad", "--max-errors", "2", "--report", "json", bad_nd}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		testing.expect_value(t, r.stderr, "")
		doc := parse_json_doc(t, r.stdout); defer tape.destroy_document(&doc)
		testing.expect_value(t, json_len_at(t, &doc, {tape.Name("diagnostics")}), 2)
		testing.expect_value(t, json_int_at(t, &doc, {tape.Name("summary"), tape.Name("total")}), 5)
		testing.expect_value(t, json_int_at(t, &doc, {tape.Name("summary"), tape.Name("errors")}), 5)
		testing.expect_value(t, json_int_at(t, &doc, {tape.Name("summary"), tape.Name("new")}), 5)
		tn, tok := json_at(&doc, {tape.Name("summary"), tape.Name("truncated")})
		testing.expect(t, tok && doc.nodes[tn].kind == .True, r.stdout)
		c0 := json_str_at(t, &doc, {tape.Name("diagnostics"), tape.Index(0), tape.Name("code")}); defer delete(c0)
		testing.expect_value(t, c0, "parse.truncated")
	}

	// 5. `edit --check -s --report json 42 f` routes slurp/non-array error cleanly to JSON (empty stderr).
	{
		f := write_tmp_file(t, dir, "ed.json", transmute([]u8)string(`{"a":1}`)); defer delete(f)
		r := invoke({"edit", "--check", "-s", "--report", "json", "42", f}); defer run_out_destroy(&r)
		testing.expect(t, r.code != 0, "expected non-zero exit")
		testing.expect_value(t, r.stderr, "")
		doc := parse_json_doc(t, r.stdout); defer tape.destroy_document(&doc)
		testing.expect(t, json_len_at(t, &doc, {tape.Name("diagnostics")}) >= 1, r.stdout)
		c0 := json_str_at(t, &doc, {tape.Name("diagnostics"), tape.Index(0), tape.Name("code")}); defer delete(c0)
		testing.expect_value(t, c0, "edit.error")
	}

	// 6. `CI_Report` OOM under tight `--max-memory` on 1,500 schema-invalid NDJSON records:
	//    stops early, emits a single OOM error line, and exits 5 cleanly.
	{
		s := write_tmp_file(t, dir, "oom.schema.json", transmute([]u8)string(`{"type":"object","properties":{"id":{"type":"integer"}}}`)); defer delete(s)
		sb := strings.builder_make(0, 32768); defer strings.builder_destroy(&sb)
		for _ in 0 ..< 1500 {
			strings.write_string(&sb, "{\"id\":\"not_an_int\"}\n")
		}
		nd := write_tmp_file(t, dir, "oom.ndjson", transmute([]u8)strings.to_string(sb)); defer delete(nd)

		r := invoke({"check", "--schema", s, "--threads", "1", "--report", "json", "--max-memory", "65536", nd}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		testing.expect_value(t, strings.count(r.stderr, "out of memory"), 1)
	}
}

@(test)
ci_report_missing_required_pointer_matches_lines :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	sch := write_tmp_file(t, dir, "req.schema.json", transmute([]u8)string(`{
		"type": "object",
		"required": ["name", "email"],
		"properties": {
			"name": {"type": "string"},
			"email": {"type": "string"},
			"child": {
				"type": "object",
				"required": ["code"],
				"properties": {"code": {"type": "string"}}
			}
		}
	}`)); defer delete(sch)

	root_bad := write_tmp_file(t, dir, "root_bad.json", transmute([]u8)string(`{"child":{}}`)); defer delete(root_bad)

	// Default lines report uses `/` for root missing required and `/child` for nested missing required.
	rlines := invoke({"check", "--schema", sch, root_bad}); defer run_out_destroy(&rlines)
	testing.expect_value(t, rlines.code, 1)
	testing.expect(t, strings.contains(rlines.stderr, `missing required property "name" at /`), rlines.stderr)
	testing.expect(t, strings.contains(rlines.stderr, `missing required property "code" at /child`), rlines.stderr)

	// GitHub report matches `/` and `/child` (not `/name` or `/child/code`).
	rgh := invoke({"check", "--schema", sch, "--report", "github", root_bad}); defer run_out_destroy(&rgh)
	testing.expect_value(t, rgh.code, 1)
	testing.expect(t, strings.contains(rgh.stdout, `at /`) && !strings.contains(rgh.stdout, `at /name`), rgh.stdout)
	testing.expect(t, strings.contains(rgh.stdout, `at /child`) && !strings.contains(rgh.stdout, `at /child/code`), rgh.stdout)

	// JSON report has pointer `/` for root missing required properties with distinct fingerprints per property,
	// and `/child` for the nested missing property.
	rj := invoke({"check", "--schema", sch, "--report", "json", root_bad}); defer run_out_destroy(&rj)
	testing.expect_value(t, rj.code, 1)
	jdoc := parse_json_doc(t, rj.stdout); defer tape.destroy_document(&jdoc)
	testing.expect_value(t, json_len_at(t, &jdoc, {tape.Name("diagnostics")}), 3)
	root_fps := make([dynamic]string); defer { for s in root_fps { delete(s) }; delete(root_fps) }
	saw_child := false
	for i in 0 ..< 3 {
		ptr := json_str_at(t, &jdoc, {tape.Name("diagnostics"), tape.Index(i), tape.Name("pointer")}); defer delete(ptr)
		fp := json_str_at(t, &jdoc, {tape.Name("diagnostics"), tape.Index(i), tape.Name("fingerprint")})
		if ptr == "/" {
			append(&root_fps, fp)
		} else {
			delete(fp)
			testing.expect_value(t, ptr, "/child")
			saw_child = true
		}
	}
	testing.expect_value(t, len(root_fps), 2)
	testing.expect(t, root_fps[0] != root_fps[1], "distinct fingerprints for missing /name vs /email")
	testing.expect(t, saw_child)

	// SARIF, GitLab, and JUnit also use `/` and `/child`.
	for rep in ([3]string{"sarif", "gitlab", "junit"}) {
		rc := invoke({"check", "--schema", sch, "--report", rep, root_bad}); defer run_out_destroy(&rc)
		testing.expect_value(t, rc.code, 1)
		testing.expect(t, !strings.contains(rc.stdout, `at /name`), rc.stdout)
		testing.expect(t, !strings.contains(rc.stdout, `at /child/code`), rc.stdout)
	}

	// `--redact /name` still matches missing required property `name`, while `--report problem` keeps `/name`.
	rred := invoke({"check", "--schema", sch, "--report", "github", "--redact", "/name", root_bad}); defer run_out_destroy(&rred)
	testing.expect_value(t, rred.code, 1)
	testing.expect(t, strings.contains(rred.stdout, "Required field is missing ([REDACTED]) at /"), rred.stdout)

	rprob := invoke({"check", "--schema", sch, "--report", "problem", root_bad}); defer run_out_destroy(&rprob)
	testing.expect_value(t, rprob.code, 1)
	testing.expect(t, strings.contains(rprob.stdout, `"pointer":"/name"`), rprob.stdout)
	testing.expect(t, strings.contains(rprob.stdout, `"pointer":"/child/code"`), rprob.stdout)
}

@(test)
ci_report_problem_basic_redact_and_max_errors :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	sch := write_tmp_file(t, dir, "item.schema.json", transmute([]u8)string(`{
		"type": "object",
		"required": ["a", "b", "c"],
		"properties": {
			"a": {"type": "integer"},
			"b": {"type": "integer"},
			"c": {"type": "integer"}
		},
		"additionalProperties": false
	}`)); defer delete(sch)

	// 1. Multi-record NDJSON under `--max-errors 1 --report problem`:
	//    emits strictly 1 Problem Details object (no duplicate empty truncated records) and matches empty baseline.
	nd3 := write_tmp_file(t, dir, "nd3.ndjson", transmute([]u8)string(
		"{\"a\":\"bad1\",\"b\":1,\"c\":1}\n" +
		"{\"a\":\"bad2\",\"b\":1,\"c\":1}\n" +
		"{\"a\":\"bad3\",\"b\":1,\"c\":1}\n",
	)); defer delete(nd3)
	empty_bl := write_tmp_file(t, dir, "empty_bl.json", transmute([]u8)string(`{"version":1,"entries":[]}`)); defer delete(empty_bl)
	{
		rp := invoke({"check", "--schema", sch, "--max-errors", "1", "--report", "problem", nd3}); defer run_out_destroy(&rp)
		testing.expect_value(t, rp.code, 1)
		lines := strings.split_lines(strings.trim_right(rp.stdout, "\n")); defer delete(lines)
		testing.expect_value(t, len(lines), 1)
		testing.expect(t, !strings.contains(rp.stdout, `"errors":[]`), rp.stdout)
		testing.expect(t, !strings.contains(rp.stdout, "input failed schema validation"), rp.stdout)

		rpb := invoke({"check", "--schema", sch, "--baseline", empty_bl, "--max-errors", "1", "--report", "problem", nd3}); defer run_out_destroy(&rpb)
		testing.expect_value(t, rpb.code, 1)
		bl_lines := strings.split_lines(strings.trim_right(rpb.stdout, "\n")); defer delete(bl_lines)
		testing.expect_value(t, len(bl_lines), 1)
	}

	// 2. Multi-record NDJSON where each record has 2 errors under `--max-errors 1 --report problem`:
	//    emits strictly 1 line with 1 error and `"truncated":true`.
	nd2_multi := write_tmp_file(t, dir, "nd2m.ndjson", transmute([]u8)string(
		"{\"a\":\"x\",\"b\":\"y\",\"c\":1}\n" +
		"{\"a\":\"z\",\"b\":\"w\",\"c\":1}\n",
	)); defer delete(nd2_multi)
	{
		rp := invoke({"check", "--schema", sch, "--max-errors", "1", "--report", "problem", nd2_multi}); defer run_out_destroy(&rp)
		testing.expect_value(t, rp.code, 1)
		lines := strings.split_lines(strings.trim_right(rp.stdout, "\n")); defer delete(lines)
		testing.expect_value(t, len(lines), 1)
		testing.expect(t, strings.contains(rp.stdout, `"truncated":true`), rp.stdout)
		testing.expect(t, !strings.contains(rp.stdout, `"errors":[]`), rp.stdout)
	}

	// 3. `--report json` summary counts and `summary.truncated` across single doc, non-truncated, NDJSON, `--baseline`, and `--filter`.
	single3 := write_tmp_file(t, dir, "single3.json", transmute([]u8)string(`{"a":"x","b":"y","c":"z"}`)); defer delete(single3)
	{
		rj := invoke({"check", "--schema", sch, "--max-errors", "1", "--report", "json", single3}); defer run_out_destroy(&rj)
		testing.expect_value(t, rj.code, 1)
		doc := parse_json_doc(t, rj.stdout); defer tape.destroy_document(&doc)
		testing.expect_value(t, json_len_at(t, &doc, {tape.Name("diagnostics")}), 1)
		testing.expect_value(t, json_int_at(t, &doc, {tape.Name("summary"), tape.Name("total")}), 3)
		testing.expect_value(t, json_int_at(t, &doc, {tape.Name("summary"), tape.Name("errors")}), 3)
		testing.expect_value(t, json_int_at(t, &doc, {tape.Name("summary"), tape.Name("new")}), 3)
		tn, tok := json_at(&doc, {tape.Name("summary"), tape.Name("truncated")})
		testing.expect(t, tok && doc.nodes[tn].kind == .True, rj.stdout)
	}
	{
		rj := invoke({"check", "--schema", sch, "--max-errors", "10", "--report", "json", single3}); defer run_out_destroy(&rj)
		testing.expect_value(t, rj.code, 1)
		doc := parse_json_doc(t, rj.stdout); defer tape.destroy_document(&doc)
		testing.expect_value(t, json_len_at(t, &doc, {tape.Name("diagnostics")}), 3)
		testing.expect_value(t, json_int_at(t, &doc, {tape.Name("summary"), tape.Name("total")}), 3)
		_, tok := json_at(&doc, {tape.Name("summary"), tape.Name("truncated")})
		testing.expect(t, !tok, rj.stdout)
	}
	{
		rj := invoke({"check", "--schema", sch, "--max-errors", "1", "--report", "json", nd3}); defer run_out_destroy(&rj)
		testing.expect_value(t, rj.code, 1)
		doc := parse_json_doc(t, rj.stdout); defer tape.destroy_document(&doc)
		testing.expect_value(t, json_len_at(t, &doc, {tape.Name("diagnostics")}), 1)
		testing.expect_value(t, json_int_at(t, &doc, {tape.Name("summary"), tape.Name("total")}), 3)
		testing.expect_value(t, json_int_at(t, &doc, {tape.Name("summary"), tape.Name("errors")}), 3)
		testing.expect_value(t, json_int_at(t, &doc, {tape.Name("summary"), tape.Name("new")}), 3)
		tn, tok := json_at(&doc, {tape.Name("summary"), tape.Name("truncated")})
		testing.expect(t, tok && doc.nodes[tn].kind == .True, rj.stdout)
	}
	{
		rj := invoke({"check", "--schema", sch, "--baseline", empty_bl, "--max-errors", "1", "--report", "json", single3}); defer run_out_destroy(&rj)
		testing.expect_value(t, rj.code, 1)
		doc := parse_json_doc(t, rj.stdout); defer tape.destroy_document(&doc)
		testing.expect_value(t, json_len_at(t, &doc, {tape.Name("diagnostics")}), 1)
		testing.expect_value(t, json_int_at(t, &doc, {tape.Name("summary"), tape.Name("total")}), 3)
		testing.expect_value(t, json_int_at(t, &doc, {tape.Name("summary"), tape.Name("errors")}), 3)
		testing.expect_value(t, json_int_at(t, &doc, {tape.Name("summary"), tape.Name("new")}), 3)
		tn, tok := json_at(&doc, {tape.Name("summary"), tape.Name("truncated")})
		testing.expect(t, tok && doc.nodes[tn].kind == .True, rj.stdout)
	}
	{
		rj := invoke({"check", "--filter", ".x1, .x2, .x3", "--schema", sch, "--max-errors", "1", "--report", "json"}); defer run_out_destroy(&rj)
		testing.expect_value(t, rj.code, 1)
		doc := parse_json_doc(t, rj.stdout); defer tape.destroy_document(&doc)
		testing.expect_value(t, json_len_at(t, &doc, {tape.Name("diagnostics")}), 1)
		tn, tok := json_at(&doc, {tape.Name("summary"), tape.Name("truncated")})
		testing.expect(t, tok && doc.nodes[tn].kind == .True, rj.stdout)
	}

	// 4. `--report basic`: omits `"file"` on single-file/stdin, includes `"file"` on multi-file, handles `$dynamicRef`,
	//    and never emits `"valid":true` for invalid records under `--max-errors 1`.
	req_sch := write_tmp_file(t, dir, "req_a.json", transmute([]u8)string(`{"type":"object","required":["a"]}`)); defer delete(req_sch)
	bad1 := write_tmp_file(t, dir, "bad1.json", transmute([]u8)string(`{"b":1}`)); defer delete(bad1)
	bad2 := write_tmp_file(t, dir, "bad2.json", transmute([]u8)string(`{"b":2}`)); defer delete(bad2)
	{
		rb_single := invoke({"check", "--schema", req_sch, "--report", "basic", bad1}); defer run_out_destroy(&rb_single)
		testing.expect_value(t, rb_single.code, 1)
		testing.expect(t, !strings.contains(rb_single.stdout, `"file"`), rb_single.stdout)
		testing.expect(t, strings.has_prefix(rb_single.stdout, `{"valid":false,"errors":[`), rb_single.stdout)

		rb_multi := invoke({"check", "--schema", req_sch, "--report", "basic", bad1, bad2}); defer run_out_destroy(&rb_multi)
		testing.expect_value(t, rb_multi.code, 1)
		testing.expect(t, strings.contains(rb_multi.stdout, `"file":"`) && strings.contains(rb_multi.stdout, "bad1.json") && strings.contains(rb_multi.stdout, "bad2.json"), rb_multi.stdout)

		dyn_schema := `{"$schema":"https://json-schema.org/draft/2020-12/schema","$dynamicAnchor":"node","type":"object","properties":{"v":{"type":"integer"},"next":{"$dynamicRef":"#node"}}}`
		dyn_f := write_tmp_file(t, dir, "dyn.schema.json", transmute([]u8)dyn_schema); defer delete(dyn_f)
		rdyn := invoke_str({"check", "--schema", dyn_f, "--report", "basic"}, `{"v":1,"next":{"v":"bad"}}`); defer run_out_destroy(&rdyn)
		testing.expect_value(t, rdyn.code, 1)
		testing.expect(t, strings.contains(rdyn.stdout, `"valid":false`) || strings.contains(rdyn.stdout, `"valid": false`), rdyn.stdout)

		num_f := write_tmp_file(t, dir, "num.schema.json", transmute([]u8)string(`{"type":"object","properties":{"a":{"type":"integer"}}}`)); defer delete(num_f)
		rmax := invoke_str({"check", "--from", "ndjson", "--schema", num_f, "--max-errors", "1", "--report", "basic"}, "{\"a\":\"x\"}\n{\"a\":\"y\"}\n"); defer run_out_destroy(&rmax)
		testing.expect_value(t, rmax.code, 1)
		testing.expect(t, !strings.contains(rmax.stdout, `"valid":true`) && !strings.contains(rmax.stdout, `"valid": true`), rmax.stdout)
	}

	// 5. `--report problem` emits complete RFC 9457 members (`type`, `title`, `status`, `detail`, `file`/`instance`, `errors`).
	{
		rp_file := invoke({"check", "--schema", req_sch, "--report", "problem", bad1}); defer run_out_destroy(&rp_file)
		testing.expect_value(t, rp_file.code, 1)
		testing.expect(t, strings.contains(rp_file.stdout, `"type":"about:blank"`), rp_file.stdout)
		testing.expect(t, strings.contains(rp_file.stdout, `"title":"Invalid input"`), rp_file.stdout)
		testing.expect(t, strings.contains(rp_file.stdout, `"status":422`), rp_file.stdout)
		testing.expect(t, strings.contains(rp_file.stdout, `"detail":"1 validation error"`), rp_file.stdout)
		testing.expect(t, strings.contains(rp_file.stdout, `"instance":"`), rp_file.stdout)
		testing.expect(t, strings.contains(rp_file.stdout, `"file":`), rp_file.stdout)
		testing.expect(t, strings.contains(rp_file.stdout, `"pointer":"/a"`), rp_file.stdout)
		testing.expect(t, strings.contains(rp_file.stdout, `"errors":[`), rp_file.stdout)

		rp_stdin := invoke_str({"check", "--schema", req_sch, "--report", "problem"}, `{"b":1}`); defer run_out_destroy(&rp_stdin)
		testing.expect_value(t, rp_stdin.code, 1)
		testing.expect(t, strings.contains(rp_stdin.stdout, `"type":"about:blank"`) && strings.contains(rp_stdin.stdout, `"detail":"1 validation error"`), rp_stdin.stdout)
		testing.expect(t, !strings.contains(rp_stdin.stdout, `"instance"`), rp_stdin.stdout)
	}

	// 6. `--redact` masks matching paths in `--report problem` and `--quarantine` without duplicating unrelated messages.
	{
		rsch := write_tmp_file(t, dir, "redact.schema.json", transmute([]u8)string(`{"type":"object","properties":{"secret":{"type":"string","minLength":10},"age":{"type":"integer","minimum":0}}}`)); defer delete(rsch)
		rdata := write_tmp_file(t, dir, "redact.ndjson", transmute([]u8)string("{\"secret\":\"topsecret\",\"age\":-3}\n")); defer delete(rdata)

		rprob := invoke({"check", "--schema", rsch, "--report", "problem", "--redact", "/secret", rdata}); defer run_out_destroy(&rprob)
		testing.expect_value(t, rprob.code, 1)
		testing.expect(t, strings.contains(rprob.stdout, "[REDACTED]"), rprob.stdout)
		testing.expect(t, !strings.contains(rprob.stdout, "topsecret"), rprob.stdout)
		testing.expect(t, !strings.contains(rprob.stdout, "Number is below minimum, number must be at least 0"), rprob.stdout)
		testing.expect(t, strings.contains(rprob.stdout, `"message":"number must be at least 0"`), rprob.stdout)

		qfile := join_path(t, dir, "q.jsonl"); defer delete(qfile)
		rq := invoke({"check", "--schema", rsch, "--quarantine", qfile, "--redact", "/secret", rdata}); defer run_out_destroy(&rq)
		testing.expect_value(t, rq.code, 1)
		qraw, qerr := os.read_entire_file_from_path(qfile, context.allocator)
		testing.expect(t, qerr == nil, "quarantine file readable")
		defer delete(qraw)
		qs := string(qraw)
		testing.expect(t, strings.contains(qs, "[REDACTED]"), qs)
		testing.expect(t, !strings.contains(qs, "topsecret"), qs)
		testing.expect(t, !strings.contains(qs, "Number is below minimum, number must be at least 0"), qs)
		testing.expect(t, strings.contains(qs, `"message":"number must be at least 0"`), qs)
	}
}
