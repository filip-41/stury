package cli_tests

import "core:os"
import "core:strings"
import "core:testing"
import "stury:cli"
import "stury:testkit"

@(test)
tier1_output_flag_atomic_and_inference :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	in_json := write_tmp_file(t, dir, "in.json", transmute([]u8)string(`[{"id":1,"name":"alice"},{"id":2,"name":"bob"}]` + "\n"))
	defer delete(in_json)

	// 1. -o infers YAML format from extension and leaves no temp files behind.
	out_yaml := strings.concatenate({dir, "/out.yaml"}); defer delete(out_yaml)
	r1 := invoke({"-o", out_yaml, ".", in_json}); defer run_out_destroy(&r1)
	testing.expectf(t, r1.code == 0, "-o yaml failed: %s", r1.stderr)
	testing.expect_value(t, r1.stdout, "")
	ybytes, yerr := os.read_entire_file_from_path(out_yaml, context.allocator)
	testing.expectf(t, yerr == nil, "read out.yaml failed: %v", yerr)
	defer delete(ybytes)
	testing.expect(t, strings.contains(string(ybytes), "name: alice"), string(ybytes))

	// 2. -o infers gzip compression and works even when stdout is a TTY.
	out_gz := strings.concatenate({dir, "/out.json.gz"}); defer delete(out_gz)
	{
		sb_out := strings.builder_make(); defer strings.builder_destroy(&sb_out)
		sb_err := strings.builder_make(); defer strings.builder_destroy(&sb_err)
		code := cli.run_cli(
			{"fmt", "-c", "-o", out_gz, in_json},
			nil,
			strings.to_writer(&sb_out),
			strings.to_writer(&sb_err),
			stdout_is_tty = true,
		)
		testing.expectf(t, code == 0, "-o .json.gz on TTY failed: %s", strings.to_string(sb_err))
		// Verify round-trip by reading back via stury.
		r_rt := invoke({"-c", "length", out_gz}); defer run_out_destroy(&r_rt)
		testing.expectf(t, r_rt.code == 0 && r_rt.stdout == "2\n", "gzip round-trip: %d %q %s", r_rt.code, r_rt.stdout, r_rt.stderr)
	}

	// 3. -o infers binary Parquet output even when stdout is a TTY.
	out_pq := strings.concatenate({dir, "/out.parquet"}); defer delete(out_pq)
	{
		sb_out := strings.builder_make(); defer strings.builder_destroy(&sb_out)
		sb_err := strings.builder_make(); defer strings.builder_destroy(&sb_err)
		code := cli.run_cli(
			{"fmt", "-o", out_pq, in_json},
			nil,
			strings.to_writer(&sb_out),
			strings.to_writer(&sb_err),
			stdout_is_tty = true,
		)
		testing.expectf(t, code == 0, "-o .parquet on TTY failed: %s", strings.to_string(sb_err))
		r_insp := invoke({"inspect", "-c", out_pq}); defer run_out_destroy(&r_insp)
		testing.expectf(t, r_insp.code == 0, "inspect parquet failed: %s", r_insp.stderr)
		testing.expect(t, strings.contains(r_insp.stdout, `"format":"parquet"`), r_insp.stdout)
		testing.expect(t, strings.contains(r_insp.stdout, `"num_rows":2`), r_insp.stdout)
	}

	// 4. -o infers Markdown table output from .md extension.
	out_md := strings.concatenate({dir, "/out.md"}); defer delete(out_md)
	r_md := invoke({"-o", out_md, ".", in_json}); defer run_out_destroy(&r_md)
	testing.expectf(t, r_md.code == 0, "-o .md failed: %s", r_md.stderr)
	md_bytes, md_err := os.read_entire_file_from_path(out_md, context.allocator)
	testing.expect(t, md_err == nil)
	defer delete(md_bytes)
	testing.expect(t, strings.contains(string(md_bytes), "id |") && strings.contains(string(md_bytes), "alice"), string(md_bytes))

	// 5. -o conflicts with input file or --in-place.
	r_conf := invoke({"-o", in_json, ".", in_json}); defer run_out_destroy(&r_conf)
	testing.expect_value(t, r_conf.code, 2)
	testing.expect(t, strings.contains(r_conf.stderr, "-o/--output"), r_conf.stderr)

	r_ip := invoke({"fmt", "-i", "-o", out_yaml, in_json}); defer run_out_destroy(&r_ip)
	testing.expect_value(t, r_ip.code, 2)
	testing.expect(t, strings.contains(r_ip.stderr, "mutually exclusive"), r_ip.stderr)

	// 6. Failed execution does not create output file.
	out_fail := strings.concatenate({dir, "/never.json"}); defer delete(out_fail)
	r_fail := invoke({"-o", out_fail, "error(\"boom\")", in_json}); defer run_out_destroy(&r_fail)
	testing.expect(t, r_fail.code != 0)
	testing.expect(t, !os.exists(out_fail), "failed run must not commit -o file")
}

@(test)
tier1_generic_inspect_all_formats :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	obj_f := write_tmp_file(t, dir, "cfg.json", transmute([]u8)string(`{"host":"localhost","nested":{"ports":[80,443]}}`))
	defer delete(obj_f)
	r_obj := invoke({"inspect", "-c", obj_f}); defer run_out_destroy(&r_obj)
	testing.expectf(t, r_obj.code == 0, "inspect json obj failed: %s", r_obj.stderr)
	testing.expect(t, strings.contains(r_obj.stdout, `"format":"json"`), r_obj.stdout)
	testing.expect(t, strings.contains(r_obj.stdout, `"root_kind":"object"`), r_obj.stdout)
	testing.expect(t, strings.contains(r_obj.stdout, `"max_depth":3`), r_obj.stdout)
	testing.expect(t, strings.contains(r_obj.stdout, `"keys":["host","nested"]`), r_obj.stdout)

	nd_f := write_tmp_file(t, dir, "events.ndjson", transmute([]u8)string("{\"a\":1}\n{\"a\":2}\n{\"a\":3}\n"))
	defer delete(nd_f)
	r_nd := invoke({"inspect", "-c", nd_f}); defer run_out_destroy(&r_nd)
	testing.expectf(t, r_nd.code == 0, "inspect ndjson failed: %s", r_nd.stderr)
	testing.expect(t, strings.contains(r_nd.stdout, `"format":"ndjson"`), r_nd.stdout)
	testing.expect(t, strings.contains(r_nd.stdout, `"num_documents":3`), r_nd.stdout)

	yaml_f := write_tmp_file(t, dir, "multi.yaml", transmute([]u8)string("# header comment\na: 1\n---\nb: 2\n"))
	defer delete(yaml_f)
	r_y := invoke({"inspect", "-c", yaml_f}); defer run_out_destroy(&r_y)
	testing.expectf(t, r_y.code == 0, "inspect yaml failed: %s", r_y.stderr)
	testing.expect(t, strings.contains(r_y.stdout, `"format":"yaml"`), r_y.stdout)
	testing.expect(t, strings.contains(r_y.stdout, `"num_documents":2`), r_y.stdout)
	testing.expect(t, strings.contains(r_y.stdout, `"comment"`), r_y.stdout)

	xml_f := write_tmp_file(t, dir, "doc.xml", transmute([]u8)string(`<root id="1"><item>x</item></root>`))
	defer delete(xml_f)
	r_x := invoke({"inspect", "-c", xml_f}); defer run_out_destroy(&r_x)
	testing.expectf(t, r_x.code == 0, "inspect xml failed: %s", r_x.stderr)
	testing.expect(t, strings.contains(r_x.stdout, `"format":"xml"`), r_x.stdout)
	testing.expect(t, strings.contains(r_x.stdout, `"attribute"`), r_x.stdout)

	toml_f := write_tmp_file(t, dir, "app.toml", transmute([]u8)string("name = \"demo\"\n[db]\nport = 5432\n"))
	defer delete(toml_f)
	r_t := invoke({"inspect", "-c", toml_f}); defer run_out_destroy(&r_t)
	testing.expectf(t, r_t.code == 0, "inspect toml failed: %s", r_t.stderr)
	testing.expect(t, strings.contains(r_t.stdout, `"format":"toml"`), r_t.stdout)
	testing.expect(t, strings.contains(r_t.stdout, `"keys":["name","db"]`), r_t.stdout)

	env_f := write_tmp_file(t, dir, "app.env", transmute([]u8)string("PORT=8080\nDEBUG=true\n"))
	defer delete(env_f)
	r_e := invoke({"inspect", "-c", env_f}); defer run_out_destroy(&r_e)
	testing.expectf(t, r_e.code == 0, "inspect dotenv failed: %s", r_e.stderr)
	testing.expect(t, strings.contains(r_e.stdout, `"format":"dotenv"`), r_e.stdout)
}

@(test)
tier1_config_schema_init_and_introspection :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. `stury config schema` emits valid JSON Schema and supports -o.
	r_sc := invoke({"config", "schema"}); defer run_out_destroy(&r_sc)
	testing.expectf(t, r_sc.code == 0, "config schema failed: %s", r_sc.stderr)
	testing.expect(t, strings.contains(r_sc.stdout, `"$schema"`), r_sc.stdout)
	testing.expect(t, strings.contains(r_sc.stdout, `"defaults"`), r_sc.stdout)

	sc_out := strings.concatenate({dir, "/stury.schema.json"}); defer delete(sc_out)
	r_sco := invoke({"config", "schema", "-o", sc_out}); defer run_out_destroy(&r_sco)
	testing.expectf(t, r_sco.code == 0, "config schema -o failed: %s", r_sco.stderr)
	testing.expect(t, os.exists(sc_out))

	// 2. `stury config init` writes starter stury.toml, refuses overwrite, and validates cleanly.
	{
		sb_out := strings.builder_make(); defer strings.builder_destroy(&sb_out)
		sb_err := strings.builder_make(); defer strings.builder_destroy(&sb_err)
		code := cli.run_cli({"config", "init"}, nil, strings.to_writer(&sb_out), strings.to_writer(&sb_err), config_cwd = dir)
		testing.expectf(t, code == 0, "config init failed: %s", strings.to_string(sb_err))
		toml_path := strings.concatenate({dir, "/stury.toml"}); defer delete(toml_path)
		testing.expect(t, os.exists(toml_path))

		// Second init refuses overwrite.
		sb_out2 := strings.builder_make(); defer strings.builder_destroy(&sb_out2)
		sb_err2 := strings.builder_make(); defer strings.builder_destroy(&sb_err2)
		code2 := cli.run_cli({"config", "init"}, nil, strings.to_writer(&sb_out2), strings.to_writer(&sb_err2), config_cwd = dir)
		testing.expect_value(t, code2, 2)
		testing.expect(t, strings.contains(strings.to_string(sb_err2), "already exists"), strings.to_string(sb_err2))

		// Generated file validates with `stury config --check`.
		r_ck := invoke({"config", "--check", "--config", toml_path}); defer run_out_destroy(&r_ck)
		testing.expectf(t, r_ck.code == 0, "config --check on init file failed: %s", r_ck.stderr)
	}

	// 3. Full introspection of lib_dirs, redact, rules, and filters in text and --json.
	s_path := write_tmp_file(t, dir, "s.json", transmute([]u8)string(`{"type":"object"}`)); defer delete(s_path)
	cfg_path := write_tmp_file(t, dir, "rich.toml", transmute([]u8)string(
		"version = 1\n" +
		"[defaults]\n" +
		"lib_dirs = [\"mods\", \"extra\"]\n" +
		"[check]\n" +
		"redact = [\"/secret\", \"/token\"]\n" +
		"[[rules]]\n" +
		"files = [\"*.yaml\"]\n" +
		"dups = \"refuse\"\n" +
		"yaml_schema = \"1.1\"\n" +
		"indent = 4\n" +
		"sort_keys = true\n" +
		"[[filters]]\n" +
		"files = [\"*.jq\"]\n" +
		"schema = \"s.json\"\n" +
		"lang = \"jq\"\n" +
		"from = \"csv\"\n" +
		"infer = true\n" +
		"slurp = true\n",
	))
	defer delete(cfg_path)

	r_txt := invoke({"config", "--config", cfg_path}); defer run_out_destroy(&r_txt)
	testing.expectf(t, r_txt.code == 0, "config text failed: %s", r_txt.stderr)
	testing.expect(t, strings.contains(r_txt.stdout, "/secret, /token"), r_txt.stdout)
	testing.expect(t, strings.contains(r_txt.stdout, "dups=refuse"), r_txt.stdout)
	testing.expect(t, strings.contains(r_txt.stdout, "yaml_schema=1.1"), r_txt.stdout)
	testing.expect(t, strings.contains(r_txt.stdout, "sort_keys=true"), r_txt.stdout)
	testing.expect(t, strings.contains(r_txt.stdout, "from=csv"), r_txt.stdout)
	testing.expect(t, strings.contains(r_txt.stdout, "slurp=true"), r_txt.stdout)

	r_js := invoke({"config", "--json", "--config", cfg_path}); defer run_out_destroy(&r_js)
	testing.expectf(t, r_js.code == 0, "config --json failed: %s", r_js.stderr)
	testing.expect(t, strings.contains(r_js.stdout, `"dups": "refuse"`), r_js.stdout)
	testing.expect(t, strings.contains(r_js.stdout, `"yaml_schema": "1.1"`), r_js.stdout)
	testing.expect(t, strings.contains(r_js.stdout, `"sort_keys": true`), r_js.stdout)
	testing.expect(t, strings.contains(r_js.stdout, `"from": "csv"`), r_js.stdout)
	testing.expect(t, strings.contains(r_js.stdout, `"slurp": true`), r_js.stdout)
}

@(test)
tier1_color_diff_ignore_path_and_responsive_table :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	a_f := write_tmp_file(t, dir, "a.json", transmute([]u8)string(`{"id":1,"updated_at":"2026-01-01","meta":{"rev":1,"note":"old"},"items":[{"id":1,"ts":10},{"id":2,"ts":20}]}`))
	defer delete(a_f)
	b_f := write_tmp_file(t, dir, "b.json", transmute([]u8)string(`{"id":1,"updated_at":"2026-12-01","meta":{"rev":2,"note":"old"},"items":[{"id":1,"ts":99},{"id":2,"ts":88}]}`))
	defer delete(b_f)

	// 1. Colorized `stury diff -C` and monochrome `stury diff -M`.
	rc := invoke({"diff", "-C", a_f, b_f}); defer run_out_destroy(&rc)
	testing.expect_value(t, rc.code, 1)
	testing.expect(t, strings.contains(rc.stdout, "\x1b[33m~ "), rc.stdout)

	rm := invoke({"diff", "-M", a_f, b_f}); defer run_out_destroy(&rm)
	testing.expect_value(t, rm.code, 1)
	testing.expect(t, !strings.contains(rm.stdout, "\x1b["), rm.stdout)

	// 2. Colorized `stury fmt --diff -C`.
	ugly_f := write_tmp_file(t, dir, "ugly.json", transmute([]u8)string(`{"a":1,"b":2}`))
	defer delete(ugly_f)
	rf := invoke({"fmt", "--diff", "-C", ugly_f}); defer run_out_destroy(&rf)
	testing.expect_value(t, rf.code, 0)
	testing.expect(t, strings.contains(rf.stdout, "\x1b[36m@@ "), rf.stdout)
	testing.expect(t, strings.contains(rf.stdout, "\x1b[32m+"), rf.stdout)
	testing.expect(t, strings.contains(rf.stdout, "\x1b[31m-"), rf.stdout)

	// 3. `diff --ignore-path` filters exact, nested, and `*` wildcard pointers; exits 0 when all diffs are ignored.
	ri := invoke({"diff", "--ignore-path", "/updated_at", "--ignore-path", "/items/*/ts", a_f, b_f}); defer run_out_destroy(&ri)
	testing.expect_value(t, ri.code, 1)
	testing.expect(t, !strings.contains(ri.stdout, "updated_at"), ri.stdout)
	testing.expect(t, !strings.contains(ri.stdout, ".ts"), ri.stdout)
	testing.expect(t, strings.contains(ri.stdout, ".meta.rev"), ri.stdout)

	ri_all := invoke({"diff", "--ignore-path", "/updated_at", "--ignore-path", "/meta", "--ignore-path", "/items/*/ts", a_f, b_f}); defer run_out_destroy(&ri_all)
	testing.expectf(t, ri_all.code == 0 && ri_all.stdout == "", "expected equal after ignoring all diffs: code=%d out=%q err=%s", ri_all.code, ri_all.stdout, ri_all.stderr)

	// 4. `diff --emit-patch --ignore-path` omits ignored operations.
	rp := invoke({"diff", "--emit-patch", "--ignore-path", "/updated_at", "--ignore-path", "/items/*/ts", a_f, b_f}); defer run_out_destroy(&rp)
	testing.expect_value(t, rp.code, 1)
	testing.expect(t, !strings.contains(rp.stdout, "updated_at"), rp.stdout)
	testing.expect(t, strings.contains(rp.stdout, "/meta/rev"), rp.stdout)

	// 5. `--max-width` truncates wide cells with `…` on both `--to table` and `--to markdown`.
	wide_in := `[{"name":"alice","description":"a very long description that exceeds the requested terminal width","score":42,"ok":true,"extra":null}]`
	rt_w := invoke_str({"--to", "table", "--max-width", "35", "."}, wide_in); defer run_out_destroy(&rt_w)
	testing.expectf(t, rt_w.code == 0, "table --max-width failed: %s", rt_w.stderr)
	testing.expect(t, strings.contains(rt_w.stdout, "…"), rt_w.stdout)
	lines := strings.split_lines(strings.trim_right(rt_w.stdout, "\n")); defer delete(lines)
	for line in lines {
		// Verify visual width is bounded (each ellipsis is 3 UTF-8 bytes for 1 col, so byte len <= 35 + 4).
		testing.expectf(t, len(line) <= 45, "table line too wide (%d): %q", len(line), line)
	}

	rmd_w := invoke_str({"--to", "markdown", "--max-width", "40", "."}, wide_in); defer run_out_destroy(&rmd_w)
	testing.expectf(t, rmd_w.code == 0, "markdown --max-width failed: %s", rmd_w.stderr)
	testing.expect(t, strings.contains(rmd_w.stdout, "…"), rmd_w.stdout)

	// 6. Colorized `--to table -C` styles headers/numbers/booleans/nulls without breaking column layout.
	rt_c := invoke_str({"--to", "table", "-C", "."}, `[{"name":"alice","score":42,"ok":true,"extra":null}]`); defer run_out_destroy(&rt_c)
	testing.expectf(t, rt_c.code == 0, "table -C failed: %s", rt_c.stderr)
	testing.expect(t, strings.contains(rt_c.stdout, "\x1b[1;36mname\x1b[0m"), rt_c.stdout)
	testing.expect(t, strings.contains(rt_c.stdout, "\x1b[36m42\x1b[0m"), rt_c.stdout)
	testing.expect(t, strings.contains(rt_c.stdout, "\x1b[33mtrue\x1b[0m"), rt_c.stdout)
	testing.expect(t, strings.contains(rt_c.stdout, "\x1b[2mnull\x1b[0m"), rt_c.stdout)
}

@(test)
tier1_sql_and_jsonpath_each :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	f1 := write_tmp_file(t, dir, "a.json", transmute([]u8)string(`[{"dept":"eng","n":10},{"dept":"eng","n":20}]`))
	defer delete(f1)
	f2 := write_tmp_file(t, dir, "b.json", transmute([]u8)string(`[{"dept":"ops","n":5},{"dept":"ops","n":7},{"dept":"ops","n":8}]`))
	defer delete(f2)

	// 1. --sql --each with row-streaming SELECT labels each file.
	r_sel := invoke({"--sql", "--each", "-c", "SELECT dept, n FROM _ WHERE n >= 8", f1, f2}); defer run_out_destroy(&r_sel)
	testing.expectf(t, r_sel.code == 0, "sql --each SELECT failed: %s", r_sel.stderr)
	w_sel1 := strings.concatenate({f1, `:{"dept":"eng","n":10}`}); defer delete(w_sel1)
	w_sel2 := strings.concatenate({f2, `:{"dept":"ops","n":8}`}); defer delete(w_sel2)
	testing.expect(t, strings.contains(r_sel.stdout, w_sel1), r_sel.stdout)
	testing.expect(t, strings.contains(r_sel.stdout, w_sel2), r_sel.stdout)

	// 2. --sql --each with pipeline GROUP BY resets state per file.
	r_grp := invoke({"--sql", "--each", "-c", "SELECT dept, COUNT(*) AS cnt, SUM(n) AS total FROM _ GROUP BY dept", f1, f2}); defer run_out_destroy(&r_grp)
	testing.expectf(t, r_grp.code == 0, "sql --each GROUP BY failed: %s", r_grp.stderr)
	w_grp1 := strings.concatenate({f1, `:{"dept":"eng","cnt":2,"total":30}`}); defer delete(w_grp1)
	w_grp2 := strings.concatenate({f2, `:{"dept":"ops","cnt":3,"total":20}`}); defer delete(w_grp2)
	testing.expect(t, strings.contains(r_grp.stdout, w_grp1), r_grp.stdout)
	testing.expect(t, strings.contains(r_grp.stdout, w_grp2), r_grp.stdout)

	// 3. --sql --each --no-filename omits labels.
	r_nf := invoke({"--sql", "--each", "--no-filename", "-c", "SELECT COUNT(*) AS c FROM _", f1, f2}); defer run_out_destroy(&r_nf)
	testing.expectf(t, r_nf.code == 0, "sql --each --no-filename failed: %s", r_nf.stderr)
	testing.expect_value(t, r_nf.stdout, "{\"c\":2}\n{\"c\":3}\n")

	// 4. --jsonpath --each labels each file cleanly.
	r_jp := invoke({"--jsonpath", "--each", "-c", "$[0].dept", f1, f2}); defer run_out_destroy(&r_jp)
	testing.expectf(t, r_jp.code == 0, "jsonpath --each failed: %s", r_jp.stderr)
	w_jp1 := strings.concatenate({f1, `:"eng"`}); defer delete(w_jp1)
	w_jp2 := strings.concatenate({f2, `:"ops"`}); defer delete(w_jp2)
	testing.expect(t, strings.contains(r_jp.stdout, w_jp1), r_jp.stdout)
	testing.expect(t, strings.contains(r_jp.stdout, w_jp2), r_jp.stdout)
}

@(test)
tier1_repl_upgrades :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. Extensionless YAML file content-probed + --with auxiliary source + :mode + :raw + :compact + :history + :save + multiline.
	extless_yaml := write_tmp_file(t, dir, "data_noext", transmute([]u8)string("name: alice\nid: 1\n"))
	defer delete(extless_yaml)
	aux_json := write_tmp_file(t, dir, "roles.json", transmute([]u8)string(`{"1":"admin"}`))
	defer delete(aux_json)
	saved_path := strings.concatenate({dir, "/repl_saved.txt"}); defer delete(saved_path)

	with_arg := strings.concatenate({"roles=", aux_json}); defer delete(with_arg)
	cmds := strings.concatenate({
		"{ \\\n  who: .name, \\\n  role: $roles[(.id | tostring)] \\\n}\n",
		":mode jsonpath\n",
		"$.name\n",
		":mode jq\n",
		":raw\n",
		".name\n",
		":save ", saved_path, "\n",
		":history\n",
		":quit\n",
	})
	defer delete(cmds)

	sb_out := strings.builder_make(); defer strings.builder_destroy(&sb_out)
	sb_err := strings.builder_make(); defer strings.builder_destroy(&sb_err)
	code := cli.run_cli(
		{"--repl", "--with", with_arg, extless_yaml},
		nil,
		strings.to_writer(&sb_out),
		strings.to_writer(&sb_err),
		repl_input_override = transmute([]u8)cmds,
	)
	out_s := strings.to_string(sb_out)
	err_s := strings.to_string(sb_err)
	testing.expectf(t, code == 0, "repl upgrades failed: %s", err_s)
	testing.expect_value(t, out_s, "alice\n")
	testing.expect(t, strings.contains(err_s, `"role": "admin"`), err_s)
	testing.expect(t, strings.contains(err_s, "mode: jsonpath"), err_s)
	testing.expect(t, strings.contains(err_s, "raw: on"), err_s)
	testing.expect(t, strings.contains(err_s, "saved 6 bytes"), err_s)
	testing.expect(t, strings.contains(err_s, "  1  "), err_s)

	saved_bytes, serr := os.read_entire_file_from_path(saved_path, context.allocator)
	testing.expectf(t, serr == nil, "read :save file failed: %v", serr)
	defer delete(saved_bytes)
	testing.expect_value(t, string(saved_bytes), "alice\n")

	// 2. Multi-output `--to yaml` in REPL emits `---` document separators rather than a synthetic JSON array.
	{
		sb_out2 := strings.builder_make(); defer strings.builder_destroy(&sb_out2)
		sb_err2 := strings.builder_make(); defer strings.builder_destroy(&sb_err2)
		in_arr := `[{"a":1},{"a":2}]`
		repl_in := ".[]\n:quit\n"
		code2 := cli.run_cli(
			{"--repl", "--to", "yaml"},
			transmute([]u8)in_arr,
			strings.to_writer(&sb_out2),
			strings.to_writer(&sb_err2),
			repl_input_override = transmute([]u8)repl_in,
		)
		testing.expectf(t, code2 == 0, "repl --to yaml failed: %s", strings.to_string(sb_err2))
		testing.expect_value(t, strings.to_string(sb_out2), "a: 1\n---\na: 2\n")
	}
}
