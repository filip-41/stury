package cli_tests

import "core:strings"
import "core:testing"
import "stury:testkit"

@(test)
cli_dotenv_ini_hcl_matrix :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	Fmt_Case :: struct {
		from_alias:   string,
		from_name:    string,
		src:          string,
		query_flag:   string,
		query_expr:   string,
		query_want:   string,
		fmt_contains: string,
		edit_expr:    string,
		edit_want:    string,
		f1_name:      string,
		f1_body:      string,
		f2_name:      string,
		f2_body:      string,
		f1_query:     string,
		f1_want:      string,
		f1_edit:      string,
		f1_comment:   string,
		f1_edited:    string,
		diff_needle:  string,
		auto_name:    string,
		auto_body:    string,
		auto_query:   string,
		auto_want:    string,
		bad_to_json:  string,
		bad_to_err:   string,
	}

	cases := [?]Fmt_Case{
		{
			from_alias   = "env",
			from_name    = "dotenv",
			src          = "# env\nexport DB_URL=\"postgres://localhost/app\"\nPORT=3000\n",
			query_flag   = "-r",
			query_expr   = ".DB_URL",
			query_want   = "postgres://localhost/app\n",
			fmt_contains = "DB_URL=",
			edit_expr    = `.PORT = "4000"`,
			edit_want    = "# env\nexport DB_URL=\"postgres://localhost/app\"\nPORT=4000\n",
			f1_name      = "app.env",
			f1_body      = "# header comment\nPORT=8080\nHOST=localhost\n",
			f2_name      = "app2.env",
			f2_body      = "# header comment\nPORT=9090\nHOST=localhost\n",
			f1_query     = ".PORT",
			f1_want      = "8080\n",
			f1_edit      = `.PORT = "9090"`,
			f1_comment   = "# header comment",
			f1_edited    = "PORT=9090",
			diff_needle  = "PORT",
			auto_name    = ".env.local",
			auto_body    = "API_HOST=api.local\n",
			auto_query   = ".API_HOST",
			auto_want    = "api.local\n",
			bad_to_json  = `{"nested":{"a":1}}`,
			bad_to_err   = "dotenv supports flat scalar key-value pairs only",
		},
		{
			from_alias   = "ini",
			from_name    = "ini",
			src          = "; keep\n[server]\nport = 8080 # note\n",
			query_flag   = "-c",
			query_expr   = ".server.port + 1",
			query_want   = "8081\n",
			fmt_contains = "[server]",
			edit_expr    = `.server.port = 9000`,
			edit_want    = "; keep\n[server]\nport = 9000 # note\n",
			f1_name      = "srv.ini",
			f1_body      = "; keep comment\n[server]\nport = 8080\n",
			f2_name      = "srv2.ini",
			f2_body      = "; keep comment\n[server]\nport = 9090\n",
			f1_query     = ".server.port",
			f1_want      = "8080\n",
			f1_edit      = `.server.port = "9090"`,
			f1_comment   = "; keep comment",
			f1_edited    = "9090",
			diff_needle  = "port",
			auto_name    = "app.ini",
			auto_body    = "[app]\nname = stury\n",
			auto_query   = ".app.name",
			auto_want    = "stury\n",
			bad_to_json  = `{"a":{"b":{"c":1}}}`,
			bad_to_err   = "INI sections cannot contain nested objects",
		},
		{
			from_alias   = "tf",
			from_name    = "hcl",
			src          = "# prod\nresource \"aws_instance\" \"web\" {\n  ami   = \"ami-123\"\n  count = 2\n}\n",
			query_flag   = "-r",
			query_expr   = ".resource.aws_instance.web.ami",
			query_want   = "ami-123\n",
			fmt_contains = "resource \"aws_instance\" \"web\" {",
			edit_expr    = ".resource.aws_instance.web.count = 4",
			edit_want    = "# prod\nresource \"aws_instance\" \"web\" {\n  ami   = \"ami-123\"\n  count = 4\n}\n",
			f1_name      = "main.tf",
			f1_body      = "# infra comment\nresource \"aws_instance\" \"web\" {\n  ami = \"ami-111\"\n}\n",
			f2_name      = "main2.tf",
			f2_body      = "# infra comment\nresource \"aws_instance\" \"web\" {\n  ami = \"ami-222\"\n}\n",
			f1_query     = ".resource.aws_instance.web.ami",
			f1_want      = "ami-111\n",
			f1_edit      = `.resource.aws_instance.web.ami = "ami-222"`,
			f1_comment   = "# infra comment",
			f1_edited    = "ami-222",
			diff_needle  = "ami",
			auto_name    = "locals.tf",
			auto_body    = "locals {\n  env = \"prod\"\n}\n",
			auto_query   = ".locals.env",
			auto_want    = "prod\n",
		},
	}

	for c in cases {
		// Stdin alias query, fmt, and exact comment-preserving edit.
		expect_cli(t, {"--from", c.from_alias, c.query_flag, c.query_expr}, stdin_text = c.src, want_stdout = c.query_want)
		expect_cli(t, {"--from", c.from_name, "fmt"}, stdin_text = c.src, stdout_contains = c.fmt_contains)
		expect_cli(t, {"--from", c.from_name, "edit", c.edit_expr}, stdin_text = c.src, want_stdout = c.edit_want)

		// File autodetect, check, comment-preserving edit, diff, fmt -i.
		f1 := write_tmp_str(t, dir, c.f1_name, c.f1_body); defer delete(f1)
		f2 := write_tmp_str(t, dir, c.f2_name, c.f2_body); defer delete(f2)
		fa := write_tmp_str(t, dir, c.auto_name, c.auto_body); defer delete(fa)

		expect_cli(t, {"-r", c.f1_query, f1}, want_stdout = c.f1_want)
		expect_cli(t, {"check", f1})
		re := invoke({"edit", c.f1_edit, f1}); defer run_out_destroy(&re)
		testing.expectf(t, re.code == 0 && strings.contains(re.stdout, c.f1_comment) && strings.contains(re.stdout, c.f1_edited), "%s edit: %s %s", c.from_name, re.stdout, re.stderr)
		expect_cli(t, {"diff", f1, f2}, want_code = 1, stdout_contains = c.diff_needle)
		expect_cli(t, {"fmt", "-i", f1})
		expect_cli(t, {"-r", c.auto_query, fa}, want_stdout = c.auto_want)

		// Helpful write refusal for unsupported nested shapes.
		if c.bad_to_json != "" {
			r_bad := invoke_str({"--to", c.from_name, "."}, c.bad_to_json); defer run_out_destroy(&r_bad)
			testing.expectf(t, r_bad.code != 0 && strings.contains(r_bad.stderr, c.bad_to_err), "%s bad write: code=%d stderr=%s", c.from_name, r_bad.code, r_bad.stderr)
		}
	}

	// HCL-specific surgical sibling block insertion + float arithmetic.
	tf_src := "# prod\nresource \"aws_instance\" \"web\" {\n  ami   = \"ami-123\"\n  count = 2\n}\n"
	r_add := invoke_str({"--from", "hcl", "edit", `.resource.aws_instance.db = {"ami": "ami-999"}`}, tf_src)
	defer run_out_destroy(&r_add)
	testing.expect_value(t, r_add.code, 0)
	testing.expect(t, strings.contains(r_add.stdout, "# prod\nresource \"aws_instance\" \"web\" {\n  ami   = \"ami-123\"\n  count = 2\n}"), r_add.stdout)
	testing.expect(t, strings.contains(r_add.stdout, "resource \"aws_instance\" \"db\" {\n  ami = \"ami-999\"\n}"), r_add.stdout)

	expect_cli(t, {"--from", "hcl", "-c", ".a + .b"}, stdin_text = "a = 1.5\nb = 2.25\n", want_stdout = "3.75\n")
}

@(test)
cli_hcl_template_syntax_fact_and_roundtrip :: proc(t: ^testing.T) {
	testkit.deadline(t)

	src := "a = \"${var.x}\"\nb = \"$${literal}\"\nc = <<-EOT\n  hi ${var.y}\nEOT\n"

	expect_cli(t, {"--from", "hcl", "-c", "[.a.@template_syntax, .b.@template_syntax, .c.@template_syntax]"}, stdin_text = src, want_stdout = "[true,false,true]\n")
	expect_cli(t, {"--from", "hcl", "--to", "hcl", "."}, stdin_text = src, want_stdout = src)

	r3 := invoke_str({"--from", "hcl", "--to", "hcl", `.a = "${var.z}"`}, src); defer run_out_destroy(&r3)
	testing.expect_value(t, r3.code, 0)
	testing.expect(t, strings.contains(r3.stdout, `a = "${var.z}"`), r3.stdout)
	testing.expect(t, !strings.contains(r3.stdout, `a = "$${var.z}"`), r3.stdout)

	expect_cli(t, {"--from", "hcl", "--to", "json", "--facts", "."}, stdin_text = src, stderr_contains = "template syntax")
}

@(test)
cli_hcl_ini_dotenv_surgical_edit_and_reflow_gates :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. HCL computed keys stay unquoted across `fmt`, surgical `edit`, and `edit --reflow`;
	//    literal `{ ... }` / `[ ... ]` surgical edits preserve alignment, blank lines, and commas;
	//    root-body reorder requires `--reflow`.
	hcl_src := "# hdr\n\ntags = {\n  env          = \"dev\"\n  (var.region) = \"us-east-1\"\n  local.k      = \"v\"\n  fn()         = \"x\"\n  -a           = 1\n  !a           = true\n}\n\nports = [\n  80,\n  443,\n]\n"
	expect_cli(t, {"fmt", "--from", "hcl"}, stdin_text = hcl_src, stdout_contains = "(var.region)")
	expect_cli(t, {"edit", "--from", "hcl", `.tags.env = "prod" | .tags.team = "infra" | .ports += [8080]`},
		stdin_text = hcl_src,
		want_stdout = "# hdr\n\ntags = {\n  env          = \"prod\"\n  (var.region) = \"us-east-1\"\n  local.k      = \"v\"\n  fn()         = \"x\"\n  -a           = 1\n  !a           = true\n  team = \"infra\"\n}\n\nports = [\n  80,\n  443,\n  8080,\n]\n")
	expect_cli(t, {"edit", "--from", "hcl", "--reflow", `.tags.team = "infra"`}, stdin_text = hcl_src, stdout_contains = "local.k = \"v\"")
	expect_cli(t, {"edit", "--from", "hcl", `to_entries | reverse | from_entries`}, stdin_text = "a = 1\nb = 2\n", want_code = 5, stderr_contains = "--reflow")
	expect_cli(t, {"edit", "--from", "hcl", "--reflow", `to_entries | reverse | from_entries`}, stdin_text = "a = 1\nb = 2\n", want_stdout = "b = 2\na = 1\n")

	// 2. INI surgical reorder preserves `;`, `:`, indent, comments, and blank lines; reopened sections require `--reflow`.
	ini_src := "; top\n  a: 1\n\n[s1]\n; k1 note\n  k1: v1\n  k2: v2\n"
	expect_cli(t, {"edit", "--from", "ini", `.s1 |= (to_entries | reverse | from_entries)`},
		stdin_text = ini_src,
		want_stdout = "; top\n  a: 1\n\n[s1]\n  k2: v2\n; k1 note\n  k1: v1\n")
	reopened := "[a]\nk1 = 1\n[b]\nk2 = 2\n[a]\nk3 = 3\n"
	expect_cli(t, {"edit", "--from", "ini", `to_entries | reverse | from_entries`}, stdin_text = reopened, want_code = 5, stderr_contains = "--reflow")
	expect_cli(t, {"edit", "--from", "ini", "--reflow", `to_entries | reverse | from_entries`}, stdin_text = reopened, stdout_contains = "[b]\n")

	// 3. Dotenv preserves header comments, `export `, and earlier duplicates on append & non-duplicate reorder.
	env_dup := "# header comment\nexport A=1\nexport B=2\nA=3\n"
	expect_cli(t, {"fmt", "--from", "dotenv"}, stdin_text = env_dup, want_stdout = env_dup)
	expect_cli(t, {"edit", "--from", "dotenv", `.C = "4"`}, stdin_text = env_dup, want_stdout = "# header comment\nexport A=1\nexport B=2\nA=3\nC=4\n")
	expect_cli(t, {"edit", "--from", "dotenv", `to_entries | reverse | from_entries`}, stdin_text = "# hdr\n\nexport A=1\nB=2\n", want_stdout = "# hdr\n\nB=2\nexport A=1\n")

	// 4. Java `.properties`: query, fmt, edit (including bare key), ascii-output, check, diff, inspect.
	prop_src := "! app config\nserver.host : localhost\nflag\nuni = café\n"
	expect_cli(t, {"--from", "properties", "-r", `."server.host"`}, stdin_text = prop_src, want_stdout = "localhost\n")
	expect_cli(t, {"fmt", "--from", "properties", "--ascii-output"}, stdin_text = prop_src, stdout_contains = `caf\u00e9`)
	expect_cli(t, {"edit", "--from", "properties", `.flag = "yes"`}, stdin_text = prop_src, stdout_contains = "flag=yes\n")
	expect_cli(t, {"check", "--from", "properties"}, stdin_text = prop_src, want_code = 0)
	expect_cli(t, {"inspect", "--from", "properties"}, stdin_text = prop_src, stdout_contains = `"format": "properties"`)

	// 5. Data-only Lua 5.4: query, fmt (indent/tab/compact), edit (in-place + reflow), check, inspect.
	lua_src := "-- hdr\nreturn {\n  host = 'localhost',\n  port = 8080,\n}\n"
	expect_cli(t, {"--from", "lua", "-r", `.host`}, stdin_text = lua_src, want_stdout = "localhost\n")
	expect_cli(t, {"fmt", "--from", "lua", "--tab"}, stdin_text = lua_src, stdout_contains = "\thost = 'localhost'")
	expect_cli(t, {"edit", "--from", "lua", `.port = 9090`}, stdin_text = lua_src, want_stdout = "-- hdr\nreturn {\n  host = 'localhost',\n  port = 9090,\n}\n")
	expect_cli(t, {"edit", "--from", "lua", "--reflow", `.extra = true`}, stdin_text = lua_src, stdout_contains = "extra = true")
	expect_cli(t, {"check", "--from", "lua"}, stdin_text = "local x = 1\n", want_code = 5)
	expect_cli(t, {"inspect", "--from", "lua"}, stdin_text = lua_src, stdout_contains = `"format": "lua"`)
}

@(test)
cli_properties_and_lua_full_matrix :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// P0-1: CSV/TSV -> Lua works for even (2) and odd (3) column counts, both unsorted and sorted (`-S`).
	csv_even := "a,b\n1,two\n3,four\n"
	csv_odd  := "z,m,a\n1,2,3\n4,5,6\n"
	Lua_Case :: struct { from, src, want_key: string }
	for tc in ([?]Lua_Case{
		{"csv", csv_even, `a = "1"`},
		{"csv", csv_odd, `z = "1"`},
		{"tsv", "a\tb\tc\n1\t2\t3\n", `b = "2"`},
	}) {
		expect_cli(t, {"fmt", "--from", tc.from, "--to", "lua"}, stdin_text = tc.src, stdout_contains = tc.want_key)
		expect_cli(t, {"fmt", "--from", tc.from, "--to", "lua", "-S"}, stdin_text = tc.src, stdout_contains = tc.want_key)
	}

	// `--indent`/`--tab` refused for Java `.properties`.
	expect_cli(t, {"fmt", "--from", "properties", "--indent", "4"}, stdin_text = "a=1\n", want_code = 2, stderr_contains = "--tab/--indent")
	expect_cli(t, {"fmt", "--from", "properties", "--tab"}, stdin_text = "a=1\n", want_code = 2, stderr_contains = "--tab/--indent")
	expect_cli(t, {"fmt", "--from", "json", "--to", "properties", "--indent", "2"}, stdin_text = `{"a":"1"}`, want_code = 2, stderr_contains = "--tab/--indent")

	// File autodetect, diff, fmt -i, fmt --range, merge (surgical, no --reflow), schema infer/sample, write refusals.
	p1 := write_tmp_str(t, dir, "a.properties", "! hdr\nhost = localhost\nport = 8080\n"); defer delete(p1)
	p2 := write_tmp_str(t, dir, "b.properties", "! hdr\nhost = localhost\nport = 9090\n"); defer delete(p2)
	p_theirs := write_tmp_str(t, dir, "t.properties", "! hdr\nhost = prod.local\nport = 8080\n"); defer delete(p_theirs)
	expect_cli(t, {"diff", p1, p2}, want_code = 1, stdout_contains = "port")
	expect_cli(t, {"fmt", "--range", "2:1-2:16", p1}, stdout_contains = "host=localhost")
	expect_cli(t, {"merge", p1, p2, p_theirs}, stdout_contains = "port = 9090")
	expect_cli(t, {"fmt", "-i", p1})
	expect_cli(t, {"schema", "infer", p1}, stdout_contains = `"host"`)
	expect_cli(t, {"--to", "properties", "."}, stdin_text = `{"nested":{"a":1}}`, want_code = 5)

	l_base   := write_tmp_str(t, dir, "base.lua", "-- hdr\nreturn {\n  host = 'localhost',\n  port = 8080,\n}\n"); defer delete(l_base)
	l_ours   := write_tmp_str(t, dir, "ours.lua", "-- hdr\nreturn {\n  host = 'localhost',\n  port = 9090,\n}\n"); defer delete(l_ours)
	l_theirs := write_tmp_str(t, dir, "theirs.lua", "-- hdr\nreturn {\n  host = 'prod.local',\n  port = 8080,\n}\n"); defer delete(l_theirs)
	expect_cli(t, {"diff", l_base, l_ours}, want_code = 1, stdout_contains = "port")
	expect_cli(t, {"merge", l_base, l_ours, l_theirs}, want_stdout = "-- hdr\nreturn {\n  host = 'prod.local',\n  port = 9090,\n}\n")
	expect_cli(t, {"fmt", "--range", "3:1-3:21", l_base}, stdout_contains = "host = 'localhost'")
	expect_cli(t, {"fmt", "-i", l_base})
	expect_cli(t, {"schema", "infer", l_base}, stdout_contains = `"port"`)

	// `serve` smoke for both formats.
	rpc := "{\"id\":1,\"op\":\"check\",\"from\":\"properties\",\"data\":\"a=1\\n\"}\n{\"id\":2,\"op\":\"check\",\"from\":\"lua\",\"data\":\"return {a=1}\"}\n"
	rs := invoke_str({"serve", "--stdio"}, rpc); defer run_out_destroy(&rs)
	testing.expect_value(t, rs.code, 0)
	testing.expect(t, strings.contains(rs.stdout, `"id":1,"ok":true`), rs.stdout)
	testing.expect(t, strings.contains(rs.stdout, `"id":2,"ok":true`), rs.stdout)
}
