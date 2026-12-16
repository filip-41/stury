package cli_tests

import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:engine"
import "stury:testkit"

@(test)
cli_yaml_fmt_preserves_flow_comments_and_refuses_loss :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// A comment inside a flow collection forces block style instead of being silently dropped.
	r := invoke_str({"fmt", "--from", "yaml", "--to", "yaml"}, "x: [1, # one\n  2]\n")
	defer run_out_destroy(&r)
	testing.expect_value(t, r.code, 0)
	testing.expect_value(t, r.stdout, "x:\n  - 1 # one\n  - 2\n")

	// A comment-only file has no document; formatting it would erase it.
	rc := invoke_str({"fmt", "--from", "yaml", "--to", "yaml"}, "# only a comment\n")
	defer run_out_destroy(&rc)
	testing.expect_value(t, rc.code, 5)
	testing.expect(t, strings.contains(rc.stderr, "only comments"), rc.stderr)

	// A tagged mapping key cannot be spelled in the same YAML document without losing the tag.
	rt := invoke_str({"fmt", "--from", "yaml", "--to", "yaml"}, "? !!int 1\n: a\n")
	defer run_out_destroy(&rt)
	testing.expect_value(t, rt.code, 5)
	testing.expect(t, strings.contains(rt.stderr, "key tag"), rt.stderr)
}

@(test)
cli_markdown_fmt_refuses_instead_of_rewriting_the_body :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t)
	defer drop_tmp_dir(dir)
	src := "---\ntitle: Test\n---\n# Heading\n\nBody text.\n"
	path := write_tmp_file(t, dir, "post.md", transmute([]u8)src)
	defer delete(path)

	r := invoke({"fmt", path})
	defer run_out_destroy(&r)
	testing.expect_value(t, r.code, 5)
	testing.expect(t, strings.contains(r.stderr, "Markdown is output-only"), r.stderr)
}

@(test)
cli_stream_truncated_input_has_no_phantom_leaf :: proc(t: ^testing.T) {
	testkit.deadline(t)

	r := invoke_str({"--stream", "-c", "."}, "[1,2")
	defer run_out_destroy(&r)
	testing.expect_value(t, r.code, 5)
	testing.expect_value(t, r.stdout, "[[0],1]\n")

	ro := invoke_str({"--stream", "-c", "."}, `{"a":1`)
	defer run_out_destroy(&ro)
	testing.expect_value(t, ro.code, 5)
	testing.expect_value(t, ro.stdout, "")

	re := invoke_str({"--stream", "--stream-errors", "-c", "."}, "[1,2")
	defer run_out_destroy(&re)
	testing.expect_value(t, re.code, 0)
	testing.expect(t, strings.contains(re.stdout, `[[0],1]`), re.stdout)
	testing.expect(t, !strings.contains(re.stdout, `[[1],2]`), re.stdout)
	testing.expect(t, strings.contains(re.stdout, "Unfinished JSON term"), re.stdout)
}

@(test)
cli_yaml_fmt_multidoc_key_anchor_refused_and_empty_ok :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Multi-document input must not bypass the key-anchor guard via the record path.
	r := invoke_str({"fmt", "--from", "yaml", "--to", "yaml"}, "? &a k\n: 1\n---\n? &b j\n: 2\n")
	defer run_out_destroy(&r)
	testing.expect_value(t, r.code, 5)
	testing.expect(t, strings.contains(r.stderr, "key tag"), r.stderr)

	// Empty / whitespace-only YAML has no comment to erase and formats normally.
	for src in ([]string{"", "  \n\n", "\t\n"}) {
		re := invoke_str({"fmt", "--from", "yaml", "--to", "yaml"}, src)
		defer run_out_destroy(&re)
		testing.expectf(t, re.code == 0, "empty yaml %q: code=%d stderr=%q", src, re.code, re.stderr)
	}
}

@(test)
cli_dotenv_reorder_with_duplicate_keys :: proc(t: ^testing.T) {
	testkit.deadline(t)
	r := invoke_str({"edit", "--from", "dotenv", "to_entries | reverse | from_entries"}, "A=1\nA=2\nB=3\n")
	defer run_out_destroy(&r)
	testing.expect_value(t, r.code, 5)
	testing.expect(t, strings.contains(r.stderr, "--reflow"), r.stderr)

	rr := invoke_str({"edit", "--from", "dotenv", "--reflow", "to_entries | reverse | from_entries"}, "A=1\nA=2\nB=3\n")
	defer run_out_destroy(&rr)
	testing.expect_value(t, rr.code, 0)
	testing.expect_value(t, rr.stdout, "B=3\nA=2\n")
}

@(test)
cli_toml_small_max_nodes_on_large_input_refuses :: proc(t: ^testing.T) {
	testkit.deadline(t)
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	for i in 0 ..< 3000 {
		fmt.sbprintf(&sb, "k%d = %d\n", i, i)
	}
	r := invoke_str({"--from", "toml", "--max-nodes", "5", "-c", "."}, strings.to_string(sb))
	defer run_out_destroy(&r)
	testing.expect_value(t, r.code, 5)
	testing.expect(t, strings.contains(r.stderr, "node limit"), r.stderr)
}

@(test)
cli_toml_max_nodes_refuses_during_parse :: proc(t: ^testing.T) {
	testkit.deadline(t)
	r := invoke_str({"--from", "toml", "--max-nodes", "3", "-c", "."}, "a = [1,2,3,4,5]\n")
	defer run_out_destroy(&r)
	testing.expect_value(t, r.code, 5)
	testing.expect(t, strings.contains(r.stderr, "node limit"), r.stderr)
}

@(test)
cli_fmt_safety_refusals_record_ci_and_xml_mixed_reject :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// Comment-only YAML under `fmt --check --report json` records a CI refusal entry.
	yc := write_tmp_file(t, dir, "only.yaml", transmute([]u8)string("# just a comment\n")); defer delete(yc)
	rc := invoke({"fmt", "--check", "--report", "json", yc}); defer run_out_destroy(&rc)
	testing.expect_value(t, rc.code, 5)
	testing.expect(t, strings.contains(rc.stdout, `"fmt.refused"`) && strings.contains(rc.stdout, "only comments"), rc.stdout)

	// Markdown under `fmt --check --report json` records a CI refusal entry.
	md := write_tmp_file(t, dir, "doc.md", transmute([]u8)string("---\ntitle: Hi\n---\nBody\n")); defer delete(md)
	rm := invoke({"fmt", "--check", "--report", "json", md}); defer run_out_destroy(&rm)
	testing.expect_value(t, rm.code, 5)
	testing.expect(t, strings.contains(rm.stdout, `"fmt.refused"`) && strings.contains(rm.stdout, "Markdown"), rm.stdout)

	// `--xml-mixed reject` on `check` is refused as a usage error (same as `--xml-mixed allow`).
	rx := invoke_str({"check", "--xml-mixed", "reject"}, `<r/>`); defer run_out_destroy(&rx)
	testing.expect_value(t, rx.code, 2)
	testing.expect(t, strings.contains(rx.stderr, "--xml-mixed"), rx.stderr)
}

@(test)
cli_max_memory_grow_header_render_fmt_and_ratio_cap :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// `--grow-header` CSV/TSV, `--to table`, and `--to markdown` honor `--max-memory`.
	for to_args in ([?][]string{
		{"--max-memory", "262144", "--to", "csv", "--grow-header", `range(2500) | {a: ., s: "0123456789abcdef0123456789abcdef0123456789abcdef"}`},
		{"--max-memory", "262144", "--to", "tsv", "--grow-header", `range(2500) | {a: ., s: "0123456789abcdef0123456789abcdef0123456789abcdef"}`},
		{"--max-memory", "262144", "--to", "table", `range(2500) | {a: ., s: "0123456789abcdef0123456789abcdef0123456789abcdef"}`},
		{"--max-memory", "262144", "--to", "markdown", `range(2500) | {a: ., s: "0123456789abcdef0123456789abcdef0123456789abcdef"}`},
	}) {
		r := invoke_str(to_args, "null"); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 5, "args=%v code=%d stderr=%s", to_args, r.code, r.stderr)
		testing.expectf(t, strings.contains(r.stderr, "memory") || strings.contains(r.stderr, "budget"), "args=%v stderr=%s", to_args, r.stderr)
	}

	// `xpath --to csv --grow-header` honors `--max-memory`.
	xsb := strings.builder_make(); defer strings.builder_destroy(&xsb)
	strings.write_string(&xsb, "<root>")
	for i in 0 ..< 1200 {
		fmt.sbprintf(&xsb, `<row a="%d" s="0123456789abcdef0123456789abcdef0123456789abcdef"/>`, i)
	}
	strings.write_string(&xsb, "</root>")
	xp := write_tmp_str(t, dir, "rows.xml", strings.to_string(xsb)); defer delete(xp)
	rxp := invoke({"--max-memory", "262144", "--xpath", "//row", "--to", "csv", "--grow-header", xp}); defer run_out_destroy(&rxp)
	testing.expect_value(t, rxp.code, 5)
	testing.expect(t, strings.contains(rxp.stderr, "memory") || strings.contains(rxp.stderr, "budget"), rxp.stderr)

	// `fmt` honoring `--max-memory` on JSON array formatting and `--to table`.
	jsb := strings.builder_make(); defer strings.builder_destroy(&jsb)
	strings.write_byte(&jsb, '[')
	for i in 0 ..< 2500 {
		if i > 0 { strings.write_byte(&jsb, ',') }
		strings.write_string(&jsb, `{"a":`)
		fmt.sbprint(&jsb, i)
		strings.write_string(&jsb, `,"s":"0123456789abcdef0123456789abcdef"}`)
	}
	strings.write_byte(&jsb, ']')
	jp := write_tmp_str(t, dir, "big.json", strings.to_string(jsb)); defer delete(jp)
	rf := invoke({"fmt", "--max-memory", "131072", jp}); defer run_out_destroy(&rf)
	testing.expect_value(t, rf.code, 5)
	testing.expect(t, strings.contains(rf.stderr, "memory") || strings.contains(rf.stderr, "budget"), rf.stderr)

	rft := invoke({"fmt", "--max-memory", "262144", "--to", "table", jp}); defer run_out_destroy(&rft)
	testing.expect_value(t, rft.code, 5)
	testing.expect(t, strings.contains(rft.stderr, "memory") || strings.contains(rft.stderr, "budget"), rft.stderr)

	// `fmt --to json:jcs` (single-doc buffered `one_doc_osink`) reports budget exceeded (exit 5), not `EXIT_USAGE` (2).
	rfj := invoke({"fmt", "--max-memory", "262144", "--to", "json:jcs", jp}); defer run_out_destroy(&rfj)
	testing.expect_value(t, rfj.code, 5)
	testing.expect(t, strings.contains(rfj.stderr, "memory") || strings.contains(rfj.stderr, "budget"), rfj.stderr)

	// CLI refuses high-ratio gzip/zstd bomb by default (even with high `--max-memory`, and on piped stdin),
	// and allows it when `--expansion-limit` explicitly overrides decompression bounds.
	spaces := make([]u8, 256 * 1024); defer delete(spaces)
	for i in 0 ..< len(spaces) { spaces[i] = ' ' }
	for tc in ([2]struct {
		ext:  string,
		kind: engine.Compression_Kind,
	}{
		{"bomb.json.gz", .Gzip},
		{"bomb.json.zst", .Zstd},
	}) {
		comp, cerr := engine.compress_bytes(tc.kind, spaces)
		testing.expect_value(t, cerr, engine.Compress_Error.None)
		defer delete(comp)
		bp := write_tmp_file(t, dir, tc.ext, comp); defer delete(bp)

		rb_def := invoke({".", bp}); defer run_out_destroy(&rb_def)
		testing.expect_value(t, rb_def.code, 5)
		testing.expect(t, strings.contains(rb_def.stderr, "ratio"), rb_def.stderr)

		rb_mem := invoke({"--max-memory", "10485760", ".", bp}); defer run_out_destroy(&rb_mem)
		testing.expect_value(t, rb_mem.code, 5)
		testing.expect(t, strings.contains(rb_mem.stderr, "ratio"), rb_mem.stderr)

		// Empty payload triggers empty/unexpected EOF after successful decompression under `--expansion-limit 1048576` (exit 5 syntax error, not ratio error).
		rb_exp := invoke({"--expansion-limit", "1048576", "check", bp}); defer run_out_destroy(&rb_exp)
		testing.expect(t, !strings.contains(rb_exp.stderr, "ratio"), rb_exp.stderr)

		// Piped compressed stdin also enforces default ratio cap and honors explicit `--expansion-limit`.
		rp_def := invoke_pipe_stdin(t, {"."}, comp); defer run_out_destroy(&rp_def)
		testing.expect_value(t, rp_def.code, 5)
		testing.expect(t, strings.contains(rp_def.stderr, "ratio"), rp_def.stderr)

		rp_exp := invoke_pipe_stdin(t, {"--expansion-limit", "1048576", "."}, comp); defer run_out_destroy(&rp_exp)
		testing.expect(t, !strings.contains(rp_exp.stderr, "ratio"), rp_exp.stderr)
	}
}

@(test)
cli_yaml_merge_fmt_preserve_and_out_yaml_schema :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// `fmt --from yaml:merge` preserves `<<: *base` on YAML->YAML, while `--to json` expands merges.
	merge_yml := "base: &base\n  x: 1\nchild:\n  <<: *base\n  y: 2\n"
	{
		ry := invoke_str({"fmt", "--from", "yaml:merge"}, merge_yml); defer run_out_destroy(&ry)
		testing.expectf(t, ry.code == 0, "stderr=%q", ry.stderr)
		testing.expect_value(t, ry.stdout, merge_yml)

		ry2 := invoke_str({"fmt", "--from", "yaml:merge", "--to", "yaml"}, merge_yml); defer run_out_destroy(&ry2)
		testing.expectf(t, ry2.code == 0, "stderr=%q", ry2.stderr)
		testing.expect_value(t, ry2.stdout, merge_yml)

		rj := invoke_str({"fmt", "--from", "yaml:merge", "--to", "json", "-c"}, merge_yml); defer run_out_destroy(&rj)
		testing.expectf(t, rj.code == 0, "stderr=%q", rj.stderr)
		testing.expect_value(t, rj.stdout, "{\"base\":{\"x\":1},\"child\":{\"y\":2,\"x\":1}}\n")

		// Schema validation under `fmt --from yaml:merge --schema` still validates merged keys while preserving `<<: *base`.
		sch := write_tmp_str(t, dir, "merge_sch.json", `{"type":"object","properties":{"child":{"type":"object","required":["x","y"]}}}`); defer delete(sch)
		rs := invoke_str({"fmt", "--from", "yaml:merge", "--schema", sch}, merge_yml); defer run_out_destroy(&rs)
		testing.expectf(t, rs.code == 0, "stderr=%q", rs.stderr)
		testing.expect_value(t, rs.stdout, merge_yml)
	}

	// Independent `--out-yaml-schema core|json|1.1` overrides write dialect separately from read `--yaml-schema`.
	{
		// Read YAML 1.1 (`yes`/`no`/`0755`), write YAML 1.2 Core (`true`/`false`/`0o755`).
		r11_to_core := invoke_str({"fmt", "--from", "yaml", "--yaml-schema", "1.1", "--out-yaml-schema", "core"}, "a: yes\nb: no\nc: 0755\n"); defer run_out_destroy(&r11_to_core)
		testing.expectf(t, r11_to_core.code == 0, "stderr=%q", r11_to_core.stderr)
		testing.expect_value(t, r11_to_core.stdout, "a: true\nb: false\nc: 0o755\n")
		rback_core := invoke_str({"fmt", "--from", "yaml", "--yaml-schema", "core", "--to", "json", "-c"}, r11_to_core.stdout); defer run_out_destroy(&rback_core)
		testing.expectf(t, rback_core.code == 0, "stderr=%q", rback_core.stderr)
		testing.expect_value(t, rback_core.stdout, "{\"a\":true,\"b\":false,\"c\":493}\n")

		// Vice versa: read YAML 1.2 Core (`yes`/`no` as strings), write YAML 1.1 (quoted `'yes'`/`'no'`).
		rcore_to_11 := invoke_str({"fmt", "--from", "yaml", "--yaml-schema", "core", "--out-yaml-schema", "1.1"}, "a: yes\nb: no\nc: true\n"); defer run_out_destroy(&rcore_to_11)
		testing.expectf(t, rcore_to_11.code == 0, "stderr=%q", rcore_to_11.stderr)
		testing.expect_value(t, rcore_to_11.stdout, "a: 'yes'\nb: 'no'\nc: true\n")
		// Re-reading the YAML 1.1 output under 1.1 preserves strings `"yes"`/`"no"` and boolean `true`.
		rback := invoke_str({"fmt", "--from", "yaml", "--yaml-schema", "1.1", "--to", "json", "-c"}, rcore_to_11.stdout); defer run_out_destroy(&rback)
		testing.expectf(t, rback.code == 0, "stderr=%q", rback.stderr)
		testing.expect_value(t, rback.stdout, "{\"a\":\"yes\",\"b\":\"no\",\"c\":true}\n")

		// Query mode `--to yaml --out-yaml-schema core` with `--yaml-schema 1.1`.
		rq := invoke_str({"--from", "yaml", "--yaml-schema", "1.1", "--to", "yaml", "--out-yaml-schema", "core", "."}, "a: yes\nb: 0755\n"); defer run_out_destroy(&rq)
		testing.expectf(t, rq.code == 0, "stderr=%q", rq.stderr)
		testing.expect_value(t, rq.stdout, "a: true\nb: 0o755\n")

		// Merge preservation with cross-dialect `--yaml-schema 1.1 --out-yaml-schema core`.
		rm_cross := invoke_str({"fmt", "--from", "yaml", "--yaml-schema", "1.1", "--out-yaml-schema", "core"}, "base: &b\n  ok: yes\nchild:\n  <<: *b\n  mode: 0755\n"); defer run_out_destroy(&rm_cross)
		testing.expectf(t, rm_cross.code == 0, "stderr=%q", rm_cross.stderr)
		testing.expect_value(t, rm_cross.stdout, "base: &b\n  ok: true\nchild:\n  <<: *b\n  mode: 0o755\n")

		// Usage errors for invalid values / non-YAML output.
		for bad in ([?][]string{
			{"fmt", "--from", "yaml", "--out-yaml-schema", "failsafe"},
			{"fmt", "--from", "json", "--to", "json", "--out-yaml-schema", "core"},
			{"check", "--from", "yaml", "--out-yaml-schema", "core"},
			{"inspect", "--from", "yaml", "--out-yaml-schema", "core"},
			{"--from", "yaml", "--out-yaml-schema", "core", "."},
		}) {
			rb := invoke_str(bad, "a: 1\n"); defer run_out_destroy(&rb)
			testing.expectf(t, rb.code == 2, "expected exit 2 for %v, got %d (stderr=%q)", bad, rb.code, rb.stderr)
		}
	}

	// `fmt --infer --to csv` forwards `infer = true` to CSV output options.
	{
		rcsv := invoke_str({"fmt", "--from", "json", "--infer", "--to", "csv"}, `[{"a":"","b":null,"c":"123","d":true}]`); defer run_out_destroy(&rcsv)
		testing.expectf(t, rcsv.code == 0, "stderr=%q", rcsv.stderr)
		testing.expect_value(t, rcsv.stdout, "a,b,c,d\n\"\",,\"123\",true\n")
	}
}
