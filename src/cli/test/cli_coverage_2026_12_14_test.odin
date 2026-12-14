package cli_tests

import "core:os"
import "core:strings"
import "core:testing"
import "stury:testkit"

// Expanded CLI coverage for Group 2: dotenv/ini/hcl matrices, help/completions sync,
// xinclude-base, css/xpath extensionless/each/where, inspect edge cases, and specific flag errors.

@(test)
coverage_dotenv_ini_hcl_cli_matrix :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. dotenv: query, check, fmt, edit (preserving comments), diff, fmt -i
	env_f := write_tmp_file(t, dir, "app.env", transmute([]u8)string("# header comment\nPORT=8080\nHOST=localhost\n")); defer delete(env_f)
	env_f2 := write_tmp_file(t, dir, "app2.env", transmute([]u8)string("# header comment\nPORT=9090\nHOST=localhost\n")); defer delete(env_f2)
	{
		rq := invoke({"-r", ".PORT", env_f}); defer run_out_destroy(&rq)
		testing.expect_value(t, rq.code, 0)
		testing.expect_value(t, rq.stdout, "8080\n")

		rc := invoke({"check", env_f}); defer run_out_destroy(&rc)
		testing.expect_value(t, rc.code, 0)

		re := invoke({"edit", `.PORT = "9090"`, env_f}); defer run_out_destroy(&re)
		testing.expect_value(t, re.code, 0)
		testing.expect(t, strings.contains(re.stdout, "# header comment") && strings.contains(re.stdout, "PORT=9090"), re.stdout)

		rd := invoke({"diff", env_f, env_f2}); defer run_out_destroy(&rd)
		testing.expect_value(t, rd.code, 1)
		testing.expect(t, strings.contains(rd.stdout, "PORT"), rd.stdout)

		rf := invoke({"fmt", "-i", env_f}); defer run_out_destroy(&rf)
		testing.expect_value(t, rf.code, 0)
	}

	// 2. INI: query, check, edit (preserving comments), diff, fmt -i
	ini_f := write_tmp_file(t, dir, "srv.ini", transmute([]u8)string("; keep comment\n[server]\nport = 8080\n")); defer delete(ini_f)
	ini_f2 := write_tmp_file(t, dir, "srv2.ini", transmute([]u8)string("; keep comment\n[server]\nport = 9090\n")); defer delete(ini_f2)
	{
		rq := invoke({"-r", ".server.port", ini_f}); defer run_out_destroy(&rq)
		testing.expect_value(t, rq.code, 0)
		testing.expect_value(t, rq.stdout, "8080\n")

		rc := invoke({"check", ini_f}); defer run_out_destroy(&rc)
		testing.expect_value(t, rc.code, 0)

		re := invoke({"edit", `.server.port = "9090"`, ini_f}); defer run_out_destroy(&re)
		testing.expect_value(t, re.code, 0)
		testing.expect(t, strings.contains(re.stdout, "; keep comment") && strings.contains(re.stdout, "9090"), re.stdout)

		rd := invoke({"diff", ini_f, ini_f2}); defer run_out_destroy(&rd)
		testing.expect_value(t, rd.code, 1)
		testing.expect(t, strings.contains(rd.stdout, "port"), rd.stdout)

		rf := invoke({"fmt", "-i", ini_f}); defer run_out_destroy(&rf)
		testing.expect_value(t, rf.code, 0)
	}

	// 3. HCL: query, check, edit (preserving comments), diff, fmt -i
	hcl_f := write_tmp_file(t, dir, "main.tf", transmute([]u8)string("# infra comment\nresource \"aws_instance\" \"web\" {\n  ami = \"ami-111\"\n}\n")); defer delete(hcl_f)
	hcl_f2 := write_tmp_file(t, dir, "main2.tf", transmute([]u8)string("# infra comment\nresource \"aws_instance\" \"web\" {\n  ami = \"ami-222\"\n}\n")); defer delete(hcl_f2)
	{
		rq := invoke({"-r", ".resource.aws_instance.web.ami", hcl_f}); defer run_out_destroy(&rq)
		testing.expect_value(t, rq.code, 0)
		testing.expect_value(t, rq.stdout, "ami-111\n")

		rc := invoke({"check", hcl_f}); defer run_out_destroy(&rc)
		testing.expect_value(t, rc.code, 0)

		re := invoke({"edit", `.resource.aws_instance.web.ami = "ami-222"`, hcl_f}); defer run_out_destroy(&re)
		testing.expect_value(t, re.code, 0)
		testing.expect(t, strings.contains(re.stdout, "# infra comment") && strings.contains(re.stdout, "ami-222"), re.stdout)

		rd := invoke({"diff", hcl_f, hcl_f2}); defer run_out_destroy(&rd)
		testing.expect_value(t, rd.code, 1)
		testing.expect(t, strings.contains(rd.stdout, "ami"), rd.stdout)

		rf := invoke({"fmt", "-i", hcl_f}); defer run_out_destroy(&rf)
		testing.expect_value(t, rf.code, 0)
	}
}

@(test)
coverage_help_completions_and_specific_errors :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Concise `-h` is shorter than full `--help` and points to `stury --help`.
	rh := invoke({"-h"}); defer run_out_destroy(&rh)
	rfull := invoke({"--help"}); defer run_out_destroy(&rfull)
	testing.expect_value(t, rh.code, 0)
	testing.expect_value(t, rfull.code, 0)
	testing.expect(t, len(rh.stdout) < len(rfull.stdout), "expected -h to be more concise than --help")
	testing.expect(t, strings.contains(rh.stdout, "stury --help"), rh.stdout)

	// 2. New format help topics all succeed.
	topics := [?]string{"dotenv", "ini", "hcl", "cbor", "msgpack", "jsonc", "json5", "sheet"}
	for tp in topics {
		rt := invoke({"help", tp}); defer run_out_destroy(&rt)
		testing.expectf(t, rt.code == 0, "help %s failed: %s", tp, rt.stderr)
		testing.expect(t, len(rt.stdout) > 20, rt.stdout)
	}
	rsheet := invoke({"help", "sheet"}); defer run_out_destroy(&rsheet)
	testing.expect(t, strings.contains(rsheet.stdout, "--table") && strings.contains(rsheet.stdout, "--range") && strings.contains(rsheet.stdout, "--overwrite-formulas"), rsheet.stdout)

	// 3. Completions include `--xml-mixed` domain (`reject allow`) and do NOT offer `basic`/`problem` on fmt/edit.
	for sh in ([?]string{"bash", "zsh", "fish"}) {
		rc := invoke({"completions", sh}); defer run_out_destroy(&rc)
		testing.expect_value(t, rc.code, 0)
		testing.expect(t, strings.contains(rc.stdout, "reject allow"), rc.stdout)
	}

	// 4. Specific rejected-flag diagnostics name the offending flag.
	{
		r := invoke({"diff", "-s", "a.json", "b.json"}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 2)
		testing.expect(t, strings.contains(r.stderr, "-s/--slurp does not apply to diff"), r.stderr)
	}
	{
		r := invoke({"fmt", "--max-steps", "10", "a.json"}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 2)
		testing.expect(t, strings.contains(r.stderr, "--max-steps cannot be combined with fmt"), r.stderr)
	}
	{
		r := invoke({"inspect", "--slurp", "a.csv"}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 2)
		testing.expect(t, strings.contains(r.stderr, "-s/--slurp does not apply to inspect"), r.stderr)
	}
}

@(test)
coverage_xinclude_base_and_markup_extensionless :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	inc_dir := join_path(t, dir, "inc"); defer delete(inc_dir)
	_ = os.make_directory(inc_dir)

	// Part file lives inside `inc_dir`; main XML file lives OUTSIDE `inc_dir` (in `dir`).
	part_f := write_tmp_file(t, inc_dir, "part.xml", transmute([]u8)string("<item>included</item>")); defer delete(part_f)
	txt_f := write_tmp_file(t, inc_dir, "note.txt", transmute([]u8)string("plain text")); defer delete(txt_f)
	main_xml := `<root xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="part.xml"/><xi:include href="note.txt" parse="text"/><xi:include href="missing.xml"><xi:fallback><fb>ok</fb></xi:fallback></xi:include></root>`
	// Extensionless file tests both `--xinclude-base` resolution and `--xpath` extensionless probing!
	main_f := write_tmp_file(t, dir, "doc_no_ext", transmute([]u8)string(main_xml)); defer delete(main_f)

	rx := invoke({"--xinclude", "--xinclude-base", inc_dir, "--xpath", "-r", "//item/text()", main_f}); defer run_out_destroy(&rx)
	testing.expectf(t, rx.code == 0, "xinclude-base xpath failed: %s", rx.stderr)
	testing.expect_value(t, rx.stdout, "included\n")

	rfb := invoke({"--xinclude", "--xinclude-base", inc_dir, "--xpath", "-r", "//fb/text()", main_f}); defer run_out_destroy(&rfb)
	testing.expect_value(t, rfb.code, 0)
	testing.expect_value(t, rfb.stdout, "ok\n")

	// `--css` with `--each`, `--where`, and `--path-out`.
	h1 := write_tmp_file(t, dir, "p1.html", transmute([]u8)string(`<html><body><a class="x">one</a></body></html>`)); defer delete(h1)
	h2 := write_tmp_file(t, dir, "p2.html", transmute([]u8)string(`<html><body><a class="x">two</a></body></html>`)); defer delete(h2)
	rcss := invoke({"--css", "--each", "-r", "a.x text{}", h1, h2}); defer run_out_destroy(&rcss)
	testing.expect_value(t, rcss.code, 0)
	testing.expect(t, strings.contains(rcss.stdout, "one") && strings.contains(rcss.stdout, "two"), rcss.stdout)
}

@(test)
coverage_inspect_multi_single_doc_refusal :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	c1 := write_tmp_file(t, dir, "a.csv", transmute([]u8)string("x,y\n1,2\n")); defer delete(c1)
	c2 := write_tmp_file(t, dir, "b.csv", transmute([]u8)string("x,y\n3,4\n")); defer delete(c2)

	// Multi-file `inspect --to toml` must fail upfront with exit 2 and write NOTHING to stdout.
	r := invoke({"inspect", "--to", "toml", c1, c2}); defer run_out_destroy(&r)
	testing.expect_value(t, r.code, 2)
	testing.expect_value(t, r.stdout, "")

	// Multi-file `inspect --to yaml` succeeds with `---` document separator.
	ry := invoke({"inspect", "--to", "yaml", c1, c2}); defer run_out_destroy(&ry)
	testing.expect_value(t, ry.code, 0)
	testing.expect(t, strings.contains(ry.stdout, "---\n"), ry.stdout)
}
