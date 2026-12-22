package cli_tests

import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:engine"
import "stury:testkit"

@(private = "file")
PEG_NGINX_GRAMMAR :: `~peg#{
	%skip     := ([ \t\r\n] / '#' [^\n]*)+
	file      <- @[ stmt* ] !.
	stmt      <- block / directive
	block     <- { kind = 'block', name: ident, args: @[ arg* ], '{' body: @[ stmt* ] '}' }
	directive <- { kind = 'directive', name: ident, args: @[ arg+ ] ';' }
	ident     := [a-zA-Z_][a-zA-Z0-9_-]*
	arg       <- num / bool_kw / quoted / bare
	num       := [0-9]+ ![^ \t\r\n;#{}"] :int
	bool_kw   := ('on' / 'off') ![^ \t\r\n;#{}"] :bool
	quoted    := '"' <~r/(?:[^"\\]|\\.)*/> '"'
	bare      := [^ \t\r\n;#{}"]+
}#`

@(test)
cli_sq_peg_nginx_formats :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	nginx_src := strings.trim_left(`
# edge proxy config
server {
    listen 80;
    location /api {
        proxy_pass http://backend:8080;
    }
    location /auth {
        proxy_pass http://auth:9000;
    }
    location /static {
        root /var/www;
    }
}
`, "\n")
	conf := write_tmp_str(t, dir, "nginx.conf", nginx_src); defer delete(conf)

	query := "let nginx = " + PEG_NGINX_GRAMMAR + `;
let cfg = parse(raw(input), nginx);
[for srv in cfg[*] where matches(srv, ~p{ kind: 'block', name: 'server' }) {
	for loc_blk in srv.body[*] where loc_blk.name == 'location' {
		for d in loc_blk.body[*] where d.name == 'proxy_pass' {
			yield {
				route:  loc_blk.args[0],
				target: d.args[0],
				line:   loc(d).line,
			}
		}
	}
}]`

	// `--to json` (compact)
	{
		r := invoke({"-R", "-s", "-c", "--sq", "--to", "json", query, conf})
		defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "json failed: %s", r.stderr)
		testing.expect_value(
			t,
			r.stdout,
			`[{"route":"/api","target":"http://backend:8080","line":5},{"route":"/auth","target":"http://auth:9000","line":8}]` + "\n",
		)
	}

	// `--to yaml`
	{
		r := invoke({"-R", "-s", "--sq", "--to", "yaml", query, conf})
		defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "yaml failed: %s", r.stderr)
		testing.expect(t, strings.contains(r.stdout, "route: /api"), r.stdout)
		testing.expect(t, strings.contains(r.stdout, "target: http://backend:8080"), r.stdout)
		testing.expect(t, strings.contains(r.stdout, "line: 5"), r.stdout)
		testing.expect(t, strings.contains(r.stdout, "route: /auth"), r.stdout)
		testing.expect(t, strings.contains(r.stdout, "line: 8"), r.stdout)
	}

	// `--to csv`
	{
		r := invoke({"-R", "-s", "--sq", "--to", "csv", query, conf})
		defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "csv failed: %s", r.stderr)
		testing.expect_value(
			t,
			r.stdout,
			"route,target,line\n/api,http://backend:8080,5\n/auth,http://auth:9000,8\n",
		)
	}

	// `--to parquet` with full round-trip readback
	{
		r := invoke({"-R", "-s", "--sq", "--to", "parquet", query, conf})
		defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "parquet failed: %s", r.stderr)
		testing.expect(t, len(r.stdout) >= 8 && r.stdout[:4] == "PAR1" && r.stdout[len(r.stdout) - 4:] == "PAR1", "expected PAR1 magic in parquet output")
		back := columnar_readback(t, dir, "parquet", transmute([]u8)r.stdout)
		defer delete(back)
		testing.expect_value(
			t,
			back,
			`{"route":"/api","target":"http://backend:8080","line":5}` + "\n" + `{"route":"/auth","target":"http://auth:9000","line":8}` + "\n",
		)
	}
}

@(test)
cli_sq_peg_git_diff_csv :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	diff_src := strings.trim_left(`
diff --git a/app.go b/app.go
--- a/app.go
+++ b/app.go
@@ -1,3 +1,4 @@
 line1
-old
+new1
+new2
 line3
@@ -20,2 +21,2 @@
 keep
-drop
+keep2
diff --git a/util.go b/util.go
--- a/util.go
+++ b/util.go
@@ -5,3 +5,2 @@
 a
-b
-c
+d
`, "\n")
	diff_file := write_tmp_str(t, dir, "changes.diff", diff_src); defer delete(diff_file)

	query := `
let git_diff = ~peg{
	diff      <- @[ file_blk+ ] !.
	file_blk  <- {
		_hdr*
		'--- ' old: line_val _nl
		'+++ ' new: line_val _nl
		hunks: @[ hunk+ ]
	}
	_hdr      := !('--- ') [^\n]* '\n'
	hunk      <- {
		'@@ -' old_start: uint (',' old_len: uint)?
		' +'   new_start: uint (',' new_len: uint)?
		' @@' [^\n]* _nl
		lines: @[ hunk_line* ]
	}
	hunk_line <- { op: <[+\- ]>, text: line_val _nl }
	uint      := [0-9]+ :int
	line_val  := [^\n]*
	_nl       := '\r'? '\n'
};
let files = parse(raw(input), git_diff);
[group f in files[*] by path = f.new into fs {
	let adds = count(for x in fs[*] { for h in x.hunks[*] { for l in h.lines[*] where l.op == '+' { yield l } } });
	let dels = count(for x in fs[*] { for h in x.hunks[*] { for l in h.lines[*] where l.op == '-' { yield l } } });
	order by path;
	yield { path, adds, dels, first_hunk_line: loc(first(fs).hunks[0]).line }
}]`

	// Verify JSON summary including exact `loc(hunk).line` for both files (lines 4 and 17).
	{
		r := invoke({"-R", "-s", "-c", "--sq", query, diff_file})
		defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "git diff json failed: %s", r.stderr)
		testing.expect_value(
			t,
			r.stdout,
			`[{"path":"b/app.go","adds":3,"dels":2,"first_hunk_line":4},{"path":"b/util.go","adds":1,"dels":2,"first_hunk_line":17}]` + "\n",
		)
	}

	// Verify `--to csv`.
	{
		r := invoke({"-R", "-s", "--sq", "--to", "csv", query, diff_file})
		defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "git diff csv failed: %s", r.stderr)
		testing.expect_value(
			t,
			r.stdout,
			"path,adds,dels,first_hunk_line\nb/app.go,3,2,4\nb/util.go,1,2,17\n",
		)
	}
}

@(test)
cli_sq_peg_check_report_json :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	nginx_src := strings.trim_left(`
server {
    listen 80;
    location /api {
        proxy_pass http://insecure:8080;
    }
}
`, "\n")
	conf := write_tmp_str(t, dir, "site.conf", nginx_src); defer delete(conf)

	check_prog := "let nginx = " + PEG_NGINX_GRAMMAR + `;
let cfg = parse(raw(input), nginx);
check {
	for srv in cfg[*] where srv.name == 'server' {
		for loc_blk in srv.body[*] where loc_blk.name == 'location' {
			for d in loc_blk.body[*] where d.name == 'proxy_pass' {
				assert on d: starts_with(d.args[0], 'https://') else 'proxy_pass must use https'
			}
		}
	}
}`

	// 1. Raw-only `check --sq --report json` (`parse(raw(input), nginx)`) without `-R`.
	{
		r := invoke({"check", "--sq", "--report", "json", check_prog, conf})
		defer run_out_destroy(&r)
		testing.expectf(t, r.code == 1, "code=%d stdout=%s stderr=%s", r.code, r.stdout, r.stderr)
		testing.expect(t, engine.validate(transmute([]u8)strings.trim_space(r.stdout), engine.spec_of_id(.Json), {}) == nil, r.stdout)
		testing.expect(t, strings.contains(r.stdout, `"severity": "error"`), r.stdout)
		testing.expect(t, strings.contains(r.stdout, `"proxy_pass must use https"`), r.stdout)
		testing.expect(t, strings.contains(r.stdout, `"format": "peg"`), r.stdout)
		testing.expect(t, strings.contains(r.stdout, `"line": 4`), r.stdout)
		testing.expect(t, strings.contains(r.stdout, `"column": 9`), r.stdout)
		testing.expect(t, strings.contains(r.stdout, "site.conf"), r.stdout)
	}

	// 2. Explicit `-R -s` (`parse(input, nginx)`) produces the same exact `line`/`column`.
	{
		check_raw_in := "let nginx = " + PEG_NGINX_GRAMMAR + `;
let cfg = parse(input, nginx);
check {
	for srv in cfg[*] where srv.name == 'server' {
		for loc_blk in srv.body[*] where loc_blk.name == 'location' {
			for d in loc_blk.body[*] where d.name == 'proxy_pass' {
				assert on d: starts_with(d.args[0], 'https://') else 'proxy_pass must use https'
			}
		}
	}
}`
		r := invoke({"check", "-R", "-s", "--sq", "--report", "json", check_raw_in, conf})
		defer run_out_destroy(&r)
		testing.expectf(t, r.code == 1, "code=%d stdout=%s stderr=%s", r.code, r.stdout, r.stderr)
		testing.expect(t, engine.validate(transmute([]u8)strings.trim_space(r.stdout), engine.spec_of_id(.Json), {}) == nil, r.stdout)
		testing.expect(t, strings.contains(r.stdout, `"proxy_pass must use https"`), r.stdout)
		testing.expect(t, strings.contains(r.stdout, `"line": 4`), r.stdout)
		testing.expect(t, strings.contains(r.stdout, `"column": 9`), r.stdout)
		testing.expect(t, strings.contains(r.stdout, "site.conf"), r.stdout)
	}
}

@(test)
cli_sq_peg_framed_parallel_lines :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// Build 40 raw lines mixing structured log entries and noise/comment lines.
	sb := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&sb)
	for i in 1 ..= 40 {
		if i % 4 == 0 {
			fmt.sbprintf(&sb, "# comment line %d\n", i)
		} else {
			status := 200 + (i % 5) * 100
			fmt.sbprintf(&sb, "INFO seq=%d status=%d\n", i, status)
		}
	}
	raw_file := write_tmp_str(t, dir, "events.log", strings.to_string(sb)); defer delete(raw_file)

	// `-R --threads 2 --sq` with `try_parse(input, g)` preserves exact deterministic order.
	{
		q_try := `let g = ~peg{ line <- { 'INFO seq=', seq: [0-9]+ :int, ' status=', status: [0-9]+ :int } }; try_parse(input, g) ?? { seq: 0, status: 0 }`
		r := expect_parallel_parity(t, {"-R", "-c", "--sq", q_try, raw_file}, threads = {"2"}, want_code = 0)
		defer run_out_destroy(&r)
		lines := strings.split(strings.trim_right(r.stdout, "\n"), "\n")
		defer delete(lines)
		testing.expect_value(t, len(lines), 40)
		testing.expect_value(t, lines[0], `{"seq":1,"status":300}`)
		testing.expect_value(t, lines[3], `{"seq":0,"status":0}`)
		testing.expect_value(t, lines[38], `{"seq":39,"status":600}`)
		testing.expect_value(t, lines[39], `{"seq":0,"status":0}`)
	}

	// `-R --threads 2 --sq` with `matches(input, g)` preserves exact deterministic order.
	{
		q_match := `let g = ~peg{ line <- 'INFO seq=' [0-9]+ ' status=' [0-9]+ }; matches(input, g)`
		r := expect_parallel_parity(t, {"-R", "--sq", q_match, raw_file}, threads = {"2"}, want_code = 0)
		defer run_out_destroy(&r)
		lines := strings.split(strings.trim_right(r.stdout, "\n"), "\n")
		defer delete(lines)
		testing.expect_value(t, len(lines), 40)
		testing.expect_value(t, lines[0], "true")
		testing.expect_value(t, lines[3], "false")
	}
}

@(test)
cli_sq_peg_explain_planner :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	nd_file := write_tmp_str(t, dir, "logs.ndjson", "{\"msg\":\"200 ok\",\"extra\":1}\n{\"msg\":\"503 err\",\"extra\":2}\n"); defer delete(nd_file)

	// 1. Slurped `for r in inputs { let p = parse(r.msg, g); yield p.status }`:
	//    confirms `.Partial` demand (`[.msg]`) and no serial blocker from `parse`.
	{
		q := `let g = ~peg{ log <- { status: [0-9]+ :int, ' ', text: [a-z]+ } }; for r in inputs { let p = parse(r.msg, g); yield p.status }`
		r := invoke({"--explain", "-s", "--from", "ndjson", "--sq", q, nd_file})
		defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "explain slurp failed: %s", r.stderr)
		testing.expect_value(t, r.stdout, "200\n503\n")
		testing.expect(t, strings.contains(r.stderr, "source main: partial [.msg]"), r.stderr)
		testing.expect(t, !strings.contains(r.stderr, "parse"), r.stderr)
	}

	// 2. Per-record framed `parse(input.msg, g).status` with `--threads 2`:
	//    confirms `.Partial` demand (`[.msg]`), `records_parallel`, and zero `serial:` blocker.
	{
		q := `let g = ~peg{ log <- { status: [0-9]+ :int, ' ', text: [a-z]+ } }; parse(input.msg, g).status`
		r := invoke({"--explain", "--threads", "2", "--from", "ndjson", "--sq", q, nd_file})
		defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "explain framed failed: %s", r.stderr)
		testing.expect_value(t, r.stdout, "200\n503\n")
		testing.expect(t, strings.contains(r.stderr, "source main: partial [.msg]"), r.stderr)
		testing.expect(t, strings.contains(r.stderr, "route: records_parallel"), r.stderr)
		testing.expect(t, strings.contains(r.stderr, "parallel=yes"), r.stderr)
		testing.expect(t, !strings.contains(r.stderr, "serial:"), r.stderr)
	}

	// 3. Raw-only `parse(raw(input), g)`:
	//    confirms minimal demand (`partial+facts [.:exists]`) and zero `serial:`.
	{
		txt_file := write_tmp_str(t, dir, "pair.txt", "port=8080"); defer delete(txt_file)
		q := `let g = ~peg{ pair <- { k: [a-z]+, '=', v: [0-9]+ :int } }; parse(raw(input), g)`
		r := invoke({"--explain", "-c", "--sq", q, txt_file})
		defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "explain raw failed: %s", r.stderr)
		testing.expect_value(t, r.stdout, `{"k":"port","v":8080}` + "\n")
		testing.expect(t, strings.contains(r.stderr, "source main: partial+facts [.:exists]"), r.stderr)
		testing.expect(t, !strings.contains(r.stderr, "serial:"), r.stderr)
	}
}

@(test)
cli_sq_peg_cross_language_embeds :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Inside `jq`: `.msg | ~sq{ parse(input, ~peg#{ ... }#) }`
	{
		jq_prog := `.msg | ~sq{ parse(input, ~peg#{ blk <- { '{', key: [a-z]+, ':', val: [0-9]+ :int, '}' } }#) }`
		r := invoke_str({"-c", jq_prog}, `{"msg":"{port:8080}"}`)
		defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "jq embed failed: %s", r.stderr)
		testing.expect_value(t, r.stdout, `{"key":"port","val":8080}` + "\n")
	}

	// Inside `SQL`: `SELECT ... FROM ~sq{ ... ~peg#{ ... }# ... }`
	{
		sql_prog := `SELECT k, v FROM ~sq{ let g = ~peg#{ pair <- { '{', k: [a-z]+, '=', v: [0-9]+ :int, '}' } }#; for s in input { yield parse(s, g) } } WHERE v >= 100 ORDER BY k`
		r := invoke_str({"-c", "--sql", sql_prog}, `["{alpha=50}","{beta=200}","{gamma=100}"]`)
		defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "sql embed failed: %s", r.stderr)
		testing.expect_value(t, r.stdout, `{"k":"beta","v":200}` + "\n" + `{"k":"gamma","v":100}` + "\n")
	}

	// Direct `~peg` Embed_Lang inside `jq`: raw-brace, raw-hash, quoted, `-R -s`, `where`, and nested inside `~sql{...}`.
	{
		r := invoke_str({"-c", `.msg | ~peg#{ blk <- { '{', key: [a-z]+, ':', val: [0-9]+ :int, '}' } !. }#`}, `{"msg":"{port:8080}"}`)
		defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "jq direct ~peg#{} failed: %s", r.stderr)
		testing.expect_value(t, r.stdout, `{"key":"port","val":8080}` + "\n")
	}
	{
		// `where` builtin inside jq propagates exact content-start provenance through `~peg{...}`.
		r := invoke_str({"-c", `.msg | ~peg{ p <- { k: [a-z]+, '=', v: [0-9]+ :int } !. } | .v | where`}, `{"msg":"port=8080"}`)
		defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "jq ~peg{} where failed: %s", r.stderr)
		testing.expect_value(t, r.stdout, `{"file":"<stdin>","line":1,"column":14}` + "\n")
	}
	{
		r := invoke_str({"-c", "-R", "-s", `~peg{ %skip := [ \t\n]+; doc <- @[ pair+ ] !.; pair <- { k: [a-z]+, '=', v: [0-9]+ :int } }`}, "a=1\nb=2\n")
		defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "jq -R -s ~peg{} failed: %s", r.stderr)
		testing.expect_value(t, r.stdout, `[{"k":"a","v":1},{"k":"b","v":2}]` + "\n")
	}
	{
		// Nested `jq -> ~sql{ ... ~peg{...} ... }`
		r := invoke_str({"-c", `~sql{ SELECT id, ~peg{ p <- [a-z]+ '=' [0-9]+ :int !. }(msg) AS v FROM _ ORDER BY id }`}, `[{"id":1,"msg":"x=10"},{"id":2,"msg":null}]`)
		defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "jq -> ~sql -> ~peg failed: %s", r.stderr)
		testing.expect_value(t, r.stdout, `{"id":1,"v":10}` + "\n" + `{"id":2,"v":null}` + "\n")
	}

	// Direct `~peg` Embed_Lang inside `SQL`: `UNNEST(~peg{...})` over string column / raw-input via jq + compile/runtime errors.
	{
		sql_prog := `SELECT p.k, p.v FROM UNNEST(~peg{ %skip := [ \t\n]+; doc <- @[ pair+ ] !.; pair <- { k: [a-z]+, '=', v: [0-9]+ :int } }(body)) AS p WHERE p.v >= 100 ORDER BY p.k`
		r := invoke_str({"-c", "--sql", sql_prog}, `{"body":"alpha=50\nbeta=200\ngamma=100\n"}`)
		defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "sql UNNEST(~peg{}) failed: %s", r.stderr)
		testing.expect_value(t, r.stdout, `{"k":"beta","v":200}` + "\n" + `{"k":"gamma","v":100}` + "\n")
	}
	{
		// Compile error exits 3.
		r := invoke_str({"-c", `. | ~peg{ e <- e '+' '1' / '1' }`}, `"1"`)
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 3)
		testing.expect(t, strings.contains(r.stderr, "left-recursive"), r.stderr)
	}
	{
		// Runtime parse failure reports line/col and rule name.
		r := invoke_str({"-c", `. | ~peg{ pair <- { k: [a-z]+, '=', v: num } !.; num := [0-9]+ :int }`}, `"x=bad"`)
		defer run_out_destroy(&r)
		testing.expect(t, r.code != 0)
		testing.expect(t, strings.contains(r.stderr, "~peg: PEG parse failed at line 1, col 3 (rule 'num')"), r.stderr)
	}
	{
		// Non-string input in jq fails cleanly (and `try ~peg{...}` catches it).
		r_err := invoke_str({"-c", `. | ~peg{ r <- 'a' }`}, `42`)
		defer run_out_destroy(&r_err)
		testing.expect(t, r_err.code != 0)
		testing.expect(t, strings.contains(r_err.stderr, "~peg: requires string input"), r_err.stderr)

		r_try := invoke_str({"-c", `try ~peg{ r <- 'a' } catch "nope"`}, `42`)
		defer run_out_destroy(&r_try)
		testing.expectf(t, r_try.code == 0, "try ~peg failed: %s", r_try.stderr)
		testing.expect_value(t, r_try.stdout, `"nope"` + "\n")
	}
}

@(test)
cli_sq_peg_compile_and_runtime_errors :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Left-recursive `~peg` compile error exits 3 with exact `line:col`.
	{
		prog := "let g = ~peg{\n  expr <- expr '+' '1' / '1'\n};\nparse('1', g)"
		r := invoke_str({"--sq", prog}, `{}`)
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 3)
		testing.expect(t, strings.contains(r.stderr, "2:"), r.stderr)
		testing.expect(t, strings.contains(r.stderr, "left-recursive"), r.stderr)
	}

	// 2. `parse()` mismatch exits cleanly (5) naming furthest `line:col` and rule.
	{
		prog := `
let g = ~peg{
	doc  <- line '\n' line
	line <- [a-z]+ '=' num
	num  := [0-9]+ :int
};
parse(raw(input), g)`
		r := invoke_str({"-R", "-s", "--sq", prog}, "a=1\nb=xyz")
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		testing.expect(t, strings.contains(r.stderr, "line 2, col 3"), r.stderr)
		testing.expect(t, strings.contains(r.stderr, "rule 'num'"), r.stderr)
	}

	// 3. `check -R --sq` stops immediately on first fatal runtime error instead of spamming remaining lines.
	{
		dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
		log_file := write_tmp_str(t, dir, "bad.log", "bad1\nbad2\nbad3\nbad4\n"); defer delete(log_file)
		prog := `let g = ~peg{ row <- { k: [a-z]+, '=', v: [0-9]+ :int } }; let p = parse(input, g); check { assert on p: p.v > 0 }`
		r := invoke({"check", "-R", "--sq", prog, log_file})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		testing.expect_value(t, strings.count(r.stderr, "PEG parse failed"), 1)
	}

	// 4. `check -R --sq` remaps line/col even when `--from` is a binary format spec (raw mode is text).
	{
		dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
		log_file := write_tmp_str(t, dir, "lines.txt", "ok=1\nbad=0\n"); defer delete(log_file)
		prog := `let g = ~peg{ row <- { k: [a-z]+, '=', v: [0-9]+ :int } }; let p = parse(input, g); check { assert on p.v: p.v > 0 else 'must be positive' }`
		r := invoke({"check", "-R", "--from", "cbor", "--sq", "--report", "json", prog, log_file})
		defer run_out_destroy(&r)
		testing.expectf(t, r.code == 1, "code=%d stdout=%s stderr=%s", r.code, r.stdout, r.stderr)
		testing.expect(t, strings.contains(r.stdout, `"line": 2`), r.stdout)
		testing.expect(t, strings.contains(r.stdout, `"column": 5`), r.stdout)
	}
}

@(test)
cli_sq_peg_r2_regressions :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// P0-1: Empty 0-byte input on raw-only `sq` query and `check --sq` (stdin and file).
	{
		r := invoke_str({"-c", "--sq", `parse(raw(input), ~peg{ f <- @[ [a-z]+ * ] !. })`}, "")
		defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "empty parse failed: code=%d stderr=%s", r.code, r.stderr)
		testing.expect_value(t, r.stdout, "[]\n")
	}
	{
		r := invoke_str({"check", "--sq", `let f = parse(raw(input), ~peg{ f <- @[ [a-z]+ * ] !. }); check { assert count(f) == 0 }`}, "")
		defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "empty check failed: code=%d stderr=%s", r.code, r.stderr)
	}
	{
		r := invoke_str({"--sq", `search(raw(input), ~peg{ a <- 'x' })`}, "")
		defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "empty search failed: code=%d stderr=%s", r.code, r.stderr)
		testing.expect_value(t, r.stdout, "")
	}
	{
		empty_file := write_tmp_str(t, dir, "empty.txt", ""); defer delete(empty_file)
		r := invoke({"-c", "--sq", `parse(raw(input), ~peg{ f <- @[ [a-z]+ * ] !. })`, empty_file})
		defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "empty file parse failed: code=%d stderr=%s", r.code, r.stderr)
		testing.expect_value(t, r.stdout, "[]\n")
	}

	// P1-3: YAML ConfigMap block scalar provenance points at line 7 (not line 6).
	{
		cm_yaml := "apiVersion: v1\nkind: ConfigMap\ndata:\n  nginx.conf: |\n    server {\n      listen 80;\n      proxy_pass http://insecure;\n    }\n"
		cm_prog := `
let nginx = ~peg##{
	%skip     := ([ \t\r\n] / '#' [^\n]*)+
	file      <- @[ stmt* ] !.
	stmt      <- block / directive
	block     <- { kind = 'block', name: ident, args: @[ arg* ], '{' body: @[ stmt* ] '}' }
	directive <- { kind = 'directive', name: ident, args: @[ arg+ ] ';' }
	ident     := [a-zA-Z_][a-zA-Z0-9_-]*
	arg       := [^\s;{}#"]+
}##;
let cfg = parse(input.data['nginx.conf'], nginx);
check {
	for srv in cfg[*] where srv.name == 'server' {
		for d in srv.body[*] where d.name == 'proxy_pass' {
			assert on d: starts_with(d.args[0], 'https://') else 'proxy_pass must use https'
		}
	}
}`
		r := invoke_str({"check", "--from", "yaml", "--sq", cm_prog}, cm_yaml)
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect_value(t, r.stderr, "<stdin>:7:7: error: proxy_pass must use https (at /0/body/1)\n")
	}

	// P1-4: `--max-nodes` is enforced by PEG `parse()`.
	{
		r := invoke_str({"-R", "-s", "--max-nodes", "3", "--sq", `parse(raw(input), ~peg{ %skip := ' '+; a <- @[ num* ]; num := [0-9]+ })`}, "1 2 3 4 5 6 7 8 9 10")
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		testing.expect(t, strings.contains(r.stderr, "budget exceeded"), r.stderr)
	}

	// P1-5: `stury check -R --sq` (line-by-line) reports line/col for findings without `on <peg_node>`.
	{
		r := invoke_str({"check", "-R", "--sq", `check { assert input != 'BAD' else 'bad line' }`}, "ok\nBAD\nok\n")
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect_value(t, r.stderr, "<stdin>:2:1: error: bad line\n")
	}

	// PEG float/int/bool/string rows round-trip through `--to parquet`.
	{
		rows_file := write_tmp_str(t, dir, "metrics.txt", "api 8080 0.75 true\nworker 9090 1.0 false\n"); defer delete(rows_file)
		q := `let g = ~peg{
	%skip := [ \t]+
	file  <- @[ row+ ] !.
	row   <- { name: word, port: uint, ratio: flt, ok: flag } '\n'?
	word  := [a-z]+
	uint  := [0-9]+ :int
	flt   := [0-9]+ '.' [0-9]+ :float
	flag  := ('true' / 'false') :bool
};
parse(raw(input), g)`
		r := invoke({"-R", "-s", "--sq", "--to", "parquet", q, rows_file})
		defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "parquet float rows failed: code=%d stderr=%s", r.code, r.stderr)
		testing.expect(t, len(r.stdout) >= 8 && r.stdout[:4] == "PAR1" && r.stdout[len(r.stdout) - 4:] == "PAR1", "expected PAR1 magic")
		back := columnar_readback(t, dir, "parquet", transmute([]u8)r.stdout)
		defer delete(back)
		testing.expect_value(
			t,
			back,
			`{"name":"api","port":8080,"ratio":0.75,"ok":true}` + "\n" + `{"name":"worker","port":9090,"ratio":1,"ok":false}` + "\n",
		)
	}

	// Serial NDJSON (`--threads 1`) `loc(parse(input.msg, g))` exact line/col + linear-time 20k records.
	{
		sb := strings.builder_make(context.allocator)
		defer strings.builder_destroy(&sb)
		N :: 20_000
		for i in 1 ..= N {
			fmt.sbprintf(&sb, "{{\"msg\":\"k%d=%d\"}}\n", i, i * 10)
		}
		nd_file := write_tmp_str(t, dir, "records20k.ndjson", strings.to_string(sb)); defer delete(nd_file)

		// Without provenance: fast path skips `peg_origin_spans_for_value` completely.
		{
			q := `let g = ~peg{ p <- { k: [a-z0-9]+, '=', v: [0-9]+ :int } }; parse(input.msg, g).v`
			r := invoke({"--threads", "1", "--from", "ndjson", "--sq", q, nd_file})
			defer run_out_destroy(&r)
			testing.expectf(t, r.code == 0, "serial 20k parse failed: %s", r.stderr)
			lines := strings.split(strings.trim_right(r.stdout, "\n"), "\n")
			defer delete(lines)
			testing.expect_value(t, len(lines), N)
			testing.expect_value(t, lines[0], "10")
			testing.expect_value(t, lines[N - 1], "200000")
		}

		// With provenance (`loc(...)`): amortized `Run.origin_lines` keeps 20k serial NDJSON linear with exact line/col.
		{
			q := `let g = ~peg{ p <- { k: [a-z0-9]+, '=', v: [0-9]+ :int } }; let r = parse(input.msg, g); { v: r.v, line: loc(r.v).line, col: loc(r.v).column }`
			r := invoke({"--threads", "1", "-c", "--from", "ndjson", "--sq", q, nd_file})
			defer run_out_destroy(&r)
			testing.expectf(t, r.code == 0, "serial 20k loc(parse) failed: %s", r.stderr)
			lines := strings.split(strings.trim_right(r.stdout, "\n"), "\n")
			defer delete(lines)
			testing.expect_value(t, len(lines), N)
			// Line 1: `{"msg":"k1=10"}` -> `10` starts at 1-based col 12.
			testing.expect_value(t, lines[0], `{"v":10,"line":1,"col":12}`)
			// Line 20000: `{"msg":"k20000=200000"}` -> `200000` starts at 1-based col 16.
			testing.expect_value(t, lines[N - 1], `{"v":200000,"line":20000,"col":16}`)
		}
	}
}

@(test)
cli_sq_peg_parallel_origin_and_synthetic_loc :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. Multi-thousand-record NDJSON exceeding `RECORDS_PARALLEL_FROM`: `--threads 1` and `--threads 4`
	//    must produce byte-identical output for `loc(parse(input.msg, g))` and `loc(input.msg)`.
	{
		sb := strings.builder_make(context.allocator)
		defer strings.builder_destroy(&sb)
		N :: 5000
		for i in 1 ..= N {
			fmt.sbprintf(&sb, "{{\"id\":%d,\"msg\":\"item%04d=%d\",\"pad\":\"xxxxxxxxxxxxxxxxxxxxxxxx\"}}\n", i, i, i * 3)
		}
		nd_bytes := strings.to_string(sb)
		testing.expect(t, len(nd_bytes) >= int(engine.RECORDS_PARALLEL_FROM))
		nd_file := write_tmp_str(t, dir, "par5k.ndjson", nd_bytes); defer delete(nd_file)

		q := `let g = ~peg{ p <- { k: [a-z0-9]+, '=', v: [0-9]+ :int } }; let p = parse(input.msg, g); { v: p.v, at: loc(p), vat: loc(p.v), mat: loc(input.msg) }`

		r1 := invoke({"--threads", "1", "-c", "--from", "ndjson", "--sq", q, nd_file})
		defer run_out_destroy(&r1)
		testing.expectf(t, r1.code == 0, "threads=1 failed: %s", r1.stderr)

		r4 := invoke({"--threads", "4", "-c", "--from", "ndjson", "--explain", "--sq", q, nd_file})
		defer run_out_destroy(&r4)
		testing.expectf(t, r4.code == 0, "threads=4 failed: %s", r4.stderr)
		testing.expect(t, strings.contains(r4.stderr, "records_parallel"), r4.stderr)
		testing.expect(t, r1.stdout == r4.stdout, "parallel and serial loc() output diverged")
	}

	// 2. Broken record at line 3000 reports `line 3000` (not chunk-relative) under both `--threads 1` and `--threads 4`.
	{
		sb := strings.builder_make(context.allocator)
		defer strings.builder_destroy(&sb)
		N :: 4500
		for i in 1 ..= N {
			if i == 3000 {
				fmt.sbprintf(&sb, "{{\"id\":%d,\"msg\":\"item3000=BAD\",\"pad\":\"xxxxxxxxxxxxxxxxxxxxxxxx\"}}\n", i)
			} else {
				fmt.sbprintf(&sb, "{{\"id\":%d,\"msg\":\"item%04d=%d\",\"pad\":\"xxxxxxxxxxxxxxxxxxxxxxxx\"}}\n", i, i, i)
			}
		}
		bad_bytes := strings.to_string(sb)
		testing.expect(t, len(bad_bytes) >= int(engine.RECORDS_PARALLEL_FROM))
		bad_file := write_tmp_str(t, dir, "bad3000.ndjson", bad_bytes); defer delete(bad_file)

		// Test both without `loc()` (`uses_provenance == false`) and with `loc()` (`uses_provenance == true`).
		for q in ([]string{
			`let g = ~peg{ p <- { k: [a-z0-9]+, '=', v: [0-9]+ :int } }; parse(input.msg, g).v`,
			`let g = ~peg{ p <- { k: [a-z0-9]+, '=', v: [0-9]+ :int } }; let p = parse(input.msg, g); { v: p.v, at: loc(p) }`,
		}) {
			r1 := invoke({"--threads", "1", "-c", "--from", "ndjson", "--sq", q, bad_file})
			defer run_out_destroy(&r1)
			testing.expect_value(t, r1.code, 5)
			testing.expect(t, strings.contains(r1.stderr, "line 3000"), r1.stderr)

			r4 := invoke({"--threads", "4", "-c", "--from", "ndjson", "--sq", q, bad_file})
			defer run_out_destroy(&r4)
			testing.expect_value(t, r4.code, 5)
			testing.expect(t, strings.contains(r4.stderr, "line 3000"), r4.stderr)
		}
	}

	// 3. Computed strings and `-n` (`<null>`) do not fabricate file provenance.
	{
		in_file := write_tmp_str(t, dir, "in.json", `{"msg":"500"}`); defer delete(in_file)
		r_comp := invoke({"-c", "--sq", `let g = ~peg{ n := [0-9]+ :int }; present(loc(parse("5" + "00", g)))`, in_file})
		defer run_out_destroy(&r_comp)
		testing.expectf(t, r_comp.code == 0, "computed loc failed: %s", r_comp.stderr)
		testing.expect_value(t, r_comp.stdout, "false\n")

		r_null := invoke({"-n", "-c", "--sq", `let g = ~peg{ n := [0-9]+ :int }; present(loc(parse("42", g)))`})
		defer run_out_destroy(&r_null)
		testing.expectf(t, r_null.code == 0, "-n loc failed: %s", r_null.stderr)
		testing.expect_value(t, r_null.stdout, "false\n")
		testing.expect(t, !strings.contains(r_null.stdout, "<null>"), r_null.stdout)
	}

	// 4. `-R -s --max-memory` prints a non-empty budget diagnostic naming `--max-memory` and the file.
	{
		big := strings.repeat("a", 100_000)
		defer delete(big)
		big_file := write_tmp_str(t, dir, "m100k.txt", big); defer delete(big_file)

		r_file := invoke({"-R", "-s", "--max-memory", "65536", "--sq", `parse(raw(input), ~peg{ r <- @[ [a]+ ] })`, big_file})
		defer run_out_destroy(&r_file)
		testing.expect_value(t, r_file.code, 5)
		testing.expect(t, strings.contains(r_file.stderr, "budget exceeded"), r_file.stderr)
		testing.expect(t, strings.contains(r_file.stderr, "--max-memory"), r_file.stderr)
		testing.expect(t, strings.contains(r_file.stderr, "m100k.txt"), r_file.stderr)

		r_stdin := invoke_str({"-R", "-s", "--max-memory", "65536", "--sq", `parse(raw(input), ~peg{ r <- @[ [a]+ ] })`}, big)
		defer run_out_destroy(&r_stdin)
		testing.expect_value(t, r_stdin.code, 5)
		testing.expect(t, strings.contains(r_stdin.stderr, "budget exceeded"), r_stdin.stderr)
		testing.expect(t, strings.contains(r_stdin.stderr, "--max-memory"), r_stdin.stderr)
		testing.expect(t, strings.contains(r_stdin.stderr, "<stdin>"), r_stdin.stderr)

		// Tight `--max-memory` where file fits under limit but `sq` heap allocation exceeds budget must still report on stderr.
		med := strings.repeat("a", 60_000)
		defer delete(med)
		med_file := write_tmp_str(t, dir, "m60k.txt", med); defer delete(med_file)
		r_tight := invoke({"-R", "-s", "--max-memory", "65536", "--sq", `parse(raw(input), ~peg{ r <- @[ [a]+ ] })`, med_file})
		defer run_out_destroy(&r_tight)
		testing.expect_value(t, r_tight.code, 5)
		testing.expect(t, strings.contains(r_tight.stderr, "budget exceeded"), r_tight.stderr)
		testing.expect(t, strings.contains(r_tight.stderr, "--max-memory"), r_tight.stderr)
	}

	// 5. `check --sq --report json` populates `"pointer"` for `assert on` over YAML and PEG documents.
	{
		r_yaml := invoke_str(
			{"check", "--from", "yaml", "--sq", "--report", "json", `for s in input.services { assert on s.replicas: s.replicas > 0 else "bad" }`},
			"services:\n  - replicas: 0\n",
		)
		defer run_out_destroy(&r_yaml)
		testing.expect_value(t, r_yaml.code, 1)
		testing.expect(t, strings.contains(r_yaml.stdout, `"pointer": "/services/0/replicas"`), r_yaml.stdout)

		conf := write_tmp_str(t, dir, "ptr.conf", "server {\n  listen 80;\n  proxy_pass http://bad;\n}\n"); defer delete(conf)
		peg_chk := "let nginx = " + PEG_NGINX_GRAMMAR + `;
let cfg = parse(raw(input), nginx);
check {
	for srv in cfg[*] where srv.name == 'server' {
		for d in srv.body[*] where d.name == 'proxy_pass' {
			assert on d: starts_with(d.args[0], 'https://') else 'must use https'
		}
	}
}`
		r_peg := invoke({"check", "--sq", "--report", "json", peg_chk, conf})
		defer run_out_destroy(&r_peg)
		testing.expect_value(t, r_peg.code, 1)
		testing.expect(t, strings.contains(r_peg.stdout, `"pointer": "/0/body/1"`), r_peg.stdout)
	}

	// 6. Runtime `sq` errors separate input filename from query `line:col`, and `check --report json` populates PEG failure `line`/`column`/`format`.
	{
		bad := write_tmp_str(t, dir, "bad.conf", "ok 1\nerr !!\n"); defer delete(bad)
		g_def :: "let g = ~peg{\n  %skip := [ \\t\\n]+\n  doc <- @[ item+ ] !.\n  item <- { k: [a-z]+, v: [0-9]+ :int }\n};\n"
		q :: g_def + "parse(raw(input), g)"
		q_chk :: g_def + "let p = parse(raw(input), g);\ncheck { assert true }"

		r_q := invoke({"-R", "-s", "--sq", q, bad})
		defer run_out_destroy(&r_q)
		testing.expect_value(t, r_q.code, 5)
		testing.expect(t, strings.contains(r_q.stderr, "bad.conf, query 6:1): PEG parse failed at line 2, col 5 (rule 'item')"), r_q.stderr)

		r_chk := invoke({"check", "--sq", q_chk, bad})
		defer run_out_destroy(&r_chk)
		testing.expect_value(t, r_chk.code, 5)
		testing.expect(t, strings.contains(r_chk.stderr, "bad.conf, query 6:9): PEG parse failed at line 2, col 5 (rule 'item')"), r_chk.stderr)

		r_json := invoke({"check", "--sq", "--report", "json", q_chk, bad})
		defer run_out_destroy(&r_json)
		testing.expect_value(t, r_json.code, 5)
		testing.expect(t, strings.contains(r_json.stdout, `"line": 2`), r_json.stdout)
		testing.expect(t, strings.contains(r_json.stdout, `"column": 5`), r_json.stdout)
		testing.expect(t, strings.contains(r_json.stdout, `"format": "peg"`), r_json.stdout)

		r_line := invoke({"check", "-R", "--sq", "--report", "json", `let p = parse(input, ~peg{ item <- [a-z]+ ' ' [0-9]+ }); check { assert true }`, bad})
		defer run_out_destroy(&r_line)
		testing.expect_value(t, r_line.code, 5)
		testing.expect(t, strings.contains(r_line.stdout, `"line": 2`), r_line.stdout)
		testing.expect(t, strings.contains(r_line.stdout, `"column": 5`), r_line.stdout)

		ej := write_tmp_str(t, dir, "edit.json", `{"a": 1}`); defer delete(ej)
		r_ed := invoke({"edit", "--sq", "set input.a = 1 / 0", ej})
		defer run_out_destroy(&r_ed)
		testing.expect_value(t, r_ed.code, 5)
		testing.expect(t, strings.contains(r_ed.stderr, "edit.json, query 1:17): division by zero"), r_ed.stderr)
	}

	// 7. `try_decode` CLI integration: JSON/binary/absent/sequence-mapping, unsupported format, and budget propagation.
	{
		r_ok := invoke_str({"-n", "-c", "--sq", `{
			ok: try_decode('{"x":1}', 'json'),
			bad: try_decode('{bad', 'json') ?? { fb: true },
			bin_bad: try_decode('not-bytes', 'cbor') ?? 'not-bin',
			seq: collect(try_decode(['{"a":1}', 'oops', 99, '{"a":2}'][*], 'json'))
		}`}, "")
		defer run_out_destroy(&r_ok)
		testing.expectf(t, r_ok.code == 0, "code=%d stderr=%s", r_ok.code, r_ok.stderr)
		testing.expect_value(t, r_ok.stdout, `{"ok":{"x":1},"bad":{"fb":true},"bin_bad":"not-bin","seq":[{"a":1},{"a":2}]}` + "\n")

		r_unsup := invoke_str({"-n", "-c", "--sq", `try_decode('{}', 'no_such_format')`}, "")
		defer run_out_destroy(&r_unsup)
		testing.expect_value(t, r_unsup.code, 5)
		testing.expect(t, strings.contains(r_unsup.stderr, "unsupported format"), r_unsup.stderr)

		r_depth := invoke_str({"-n", "-c", "--max-depth", "2", "--sq", `try_decode('[[[[1]]]]', 'json')`}, "")
		defer run_out_destroy(&r_depth)
		testing.expect_value(t, r_depth.code, 5)
	}

	// 8. `let x: Shape = ...` inside `check --sq` emits structured finding (exit 1) and `check -R --sq` remaps PEG stderr line.
	{
		conf := write_tmp_str(t, dir, "let_shape.conf", "server {\n  listen 80;\n}\n"); defer delete(conf)
		chk_prog := "shape Stmt { kind: string, name: string, port: int }\nlet nginx = " + PEG_NGINX_GRAMMAR + `;
let cfg = parse(raw(input), nginx);
check {
	let x: Stmt = cfg[0].body[0];
	assert true
}`
		r_json := invoke({"check", "--sq", "--report", "json", chk_prog, conf})
		defer run_out_destroy(&r_json)
		testing.expectf(t, r_json.code == 1, "code=%d stdout=%s stderr=%s", r_json.code, r_json.stdout, r_json.stderr)
		testing.expect(t, strings.contains(r_json.stdout, `"line": 2`), r_json.stdout)
		testing.expect(t, strings.contains(r_json.stdout, `"format": "peg"`), r_json.stdout)
		testing.expect(t, strings.contains(r_json.stdout, `"pointer": "/"`), r_json.stdout)

		lines_file := write_tmp_str(t, dir, "lines.txt", "ok 1\nok 2\nerr !!\n"); defer delete(lines_file)
		line_prog := `let p = parse(input, ~peg{ item <- [a-z]+ ' ' [0-9]+ }); check { assert true }`
		r_stderr := invoke({"check", "-R", "--sq", line_prog, lines_file})
		defer run_out_destroy(&r_stderr)
		testing.expect_value(t, r_stderr.code, 5)
		testing.expect(t, strings.contains(r_stderr.stderr, "PEG parse failed at line 3, col 5"), r_stderr.stderr)

		r_ljson := invoke({"check", "-R", "--sq", "--report", "json", line_prog, lines_file})
		defer run_out_destroy(&r_ljson)
		testing.expect_value(t, r_ljson.code, 5)
		testing.expect(t, strings.contains(r_ljson.stdout, `"line": 3`), r_ljson.stdout)
		testing.expect(t, strings.contains(r_ljson.stdout, `"column": 5`), r_ljson.stdout)
		testing.expect(t, strings.contains(r_ljson.stdout, "PEG parse failed at line 3, col 5"), r_ljson.stdout)
	}

	// 8. CLI PEG parse errors include `: expected ...` and adjacent field-term warnings render snippets.
	{
		r_exp := invoke({"--sq", "-n", `parse("x", ~peg{ num <- [0-9]+ })`})
		defer run_out_destroy(&r_exp)
		testing.expect_value(t, r_exp.code, 5)
		testing.expect(t, strings.contains(r_exp.stderr, "PEG parse failed at line 1, col 1 (rule 'num'): expected [0-9]"), r_exp.stderr)

		r_warn := invoke({"--sq", "-n", `let g = ~peg{ e <- { k: [a-z]+':' } }; 1`})
		defer run_out_destroy(&r_warn)
		testing.expect_value(t, r_warn.code, 0)
		testing.expect(t, strings.contains(r_warn.stderr, "adjacent uncaptured"), r_warn.stderr)
		testing.expect(t, strings.contains(r_warn.stderr, "^"), r_warn.stderr)
	}
}

@(test)
sq_peg_cli_cookbook_nginx_and_git_diff :: proc(t: ^testing.T) {
	testkit.deadline(t)
	nginx_sq := `
let nginx = ~peg##{
  %skip     := [ \t]+
  file      <- _ws @[ (stmt _ws)* ] !.
  stmt      <- block / directive
  block     <- { kind = "block", name: ident, args: @[ arg* ], "{" _ws body: @[ (stmt _ws)* ] "}" }
  directive <- { kind = "directive", name: ident, args: @[ arg+ ] ";" }
  ident     := [a-zA-Z_][a-zA-Z0-9_-]*
  arg       <- num / bool_kw / dquoted / squoted / bare
  num       := [0-9]+ ![^\s;{}#"'] :int
  bool_kw   := ("on" / "off") ![^\s;{}#"'] :bool
  dquoted   := "\"" <~r/(?:[^"\\]|\\.)*/> "\""
  squoted   := "'" <~r/(?:[^'\\]|\\.)*/> "'"
  bare      := [^\s;{}#"']+
  _ws       := ([ \t\r\n] / "#" [^\n]*)*
}##;
parse(raw(input), nginx)`
	r_ng_bad := invoke({"-R", "-s", "--sq", nginx_sq}, transmute([]u8)string("server {\n  listen 8080\n  location / {\n    return 200;\n  }\n}\n"))
	defer run_out_destroy(&r_ng_bad)
	testing.expect(t, r_ng_bad.code != 0, r_ng_bad.stdout)
	testing.expect(t, strings.contains(r_ng_bad.stderr, "line 2"), r_ng_bad.stderr)

	diff_sq := `
let git_diff = ~peg{
  diff      <- @[ file_blk* ] !.
  file_blk  <- {
    "diff --git " old: path_tok " " new: path_tok _nl_eof
    _meta*
    ("--- " [^\r\n]* _nl_eof "+++ " [^\r\n]* _nl_eof hunks: @[ hunk* ])?
  }
  _meta     := !("diff --git " / "--- ") ([^\r\n]+ _nl_eof / _nl)
  hunk      <- {
    "@@ -" old_start: uint ("," old_len: uint)?
    " +"   new_start: uint ("," new_len: uint)?
    " @@" [^\r\n]* _nl_eof
    lines: @[ hunk_line* ]
  }
  hunk_line <- { op: <[+\- ]>, text: line_val _nl_eof } / _noeol
  _noeol    := "\\ No newline at end of file" _nl_eof
  path_tok  := [^\r\n ]+
  uint      := [0-9]+ :int
  line_val  := [^\r\n]*
  _nl       := "\r"? "\n"
  _nl_eof   := _nl / !.
};
let files = parse(raw(input), git_diff);
[group f in files[*] by path = f.new into fs {
  let adds = count(for x in fs[*] { for h in x.hunks[*] { for l in h.lines[*] where l.op == "+" { yield l } } });
  let dels = count(for x in fs[*] { for h in x.hunks[*] { for l in h.lines[*] where l.op == "-" { yield l } } });
  yield { path, adds, dels, first_hunk_line: loc(first(fs).hunks[0]).line ?? null }
}]`
	diff_in := "diff --git a/app.go b/app.go\n--- a/app.go\n+++ b/app.go\n@@ -1,2 +1,3 @@\n keep\n-old\n+n1\n+n2\n\\ No newline at end of file\ndiff --git a/bin.dat b/bin.dat\nBinary files a/bin.dat and b/bin.dat differ\ndiff --git a/mod.sh b/mod.sh\nold mode 100644\nnew mode 100755\ndiff --git a/a.txt b/b.txt\nrename from a.txt\nrename to b.txt\ndiff --git a/e.txt b/e.txt\ndiff --git a/t.sh b/t.sh\nnew mode 100755"
	r_df := invoke({"-R", "-s", "--sq", diff_sq, "--to", "csv"}, transmute([]u8)diff_in)
	defer run_out_destroy(&r_df)
	testing.expectf(t, r_df.code == 0, "code=%d stderr=%s", r_df.code, r_df.stderr)
	want := "path,adds,dels,first_hunk_line\nb/app.go,2,1,4\nb/bin.dat,0,0,\nb/mod.sh,0,0,\nb/b.txt,0,0,\nb/e.txt,0,0,\nb/t.sh,0,0,\n"
	testing.expect_value(t, r_df.stdout, want)
}

