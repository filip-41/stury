package cli_tests

import "core:fmt"
import "core:strings"
import "core:testing"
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
