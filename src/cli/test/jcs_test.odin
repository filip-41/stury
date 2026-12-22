package cli_tests

import "core:strings"
import "core:testing"
import "stury:testkit"

@(test)
cli_jcs_fmt_query_and_check :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `stury fmt --to json:jcs`: canonical bytes with NO trailing newline.
	src := `{"\uF000":1,"\uD800\uDC00":2,"del":"\u007f","slash":"\/","neg0":-0,"exp":1e21,"plain":1e20,"f":1.0}`
	want := `{"del":"` + "\x7f" + `","exp":1e+21,"f":1,"neg0":0,"plain":100000000000000000000,"slash":"/","` + "\U00010000" + `":2,"` + "\uF000" + `":1}`

	rf := invoke({"fmt", "--to", "json:jcs"}, transmute([]u8)src)
	defer run_out_destroy(&rf)
	testing.expect_value(t, rf.code, 0)
	testing.expect_value(t, rf.stdout, want)
	testing.expect_value(t, rf.stderr, "")

	// Pipe canonical output straight into `check --canonical-jcs` (must accept byte-for-byte).
	rc_ok := invoke({"check", "--canonical-jcs"}, transmute([]u8)want)
	defer run_out_destroy(&rc_ok)
	testing.expect_value(t, rc_ok.code, 0)

	// 2. Query mode `--to json:jcs` (jq filter, JSONPath, SQL) emits exact canonical JCS with no trailing newline.
	rq := invoke({`{b: 1.0, a: -0, del: "\u007f"}`, "--to", "json:jcs"}, transmute([]u8)string(`null`))
	defer run_out_destroy(&rq)
	testing.expect_value(t, rq.code, 0)
	testing.expect_value(t, rq.stdout, `{"a":0,"b":1,"del":"` + "\x7f" + `"}`)

	// Multiple query outputs refused for `--to json:jcs`.
	rq_multi := invoke({`.[]`, "--to", "json:jcs"}, transmute([]u8)string(`[1,2]`))
	defer run_out_destroy(&rq_multi)
	testing.expect(t, rq_multi.code != 0)
	testing.expect(t, strings.contains(rq_multi.stderr, "--to json:jcs writes one document"))

	// YAML input -> `--to json:jcs`.
	ry := invoke({"fmt", "--from", "yaml", "--to", "json:jcs"}, transmute([]u8)string("z: -0.0\na: 1e-7\n"))
	defer run_out_destroy(&ry)
	testing.expect_value(t, ry.code, 0)
	testing.expect_value(t, ry.stdout, `{"a":1e-7,"z":0}`)

	// 3. `fmt --to json:jcs --check` & `-i` on a temp file.
	dir := make_tmp_dir(t)
	defer drop_tmp_dir(dir)
	p := write_tmp_str(t, dir, "doc.json", `{ "b" : 1.0 , "a" : 2 }`)
	defer delete(p)

	rc_dirty := invoke({"fmt", "--to", "json:jcs", "--check", p})
	defer run_out_destroy(&rc_dirty)
	testing.expect_value(t, rc_dirty.code, 1)

	ri := invoke({"fmt", "--to", "json:jcs", "-i", p})
	defer run_out_destroy(&ri)
	testing.expect_value(t, ri.code, 0)

	rc_clean := invoke({"fmt", "--to", "json:jcs", "--check", p})
	defer run_out_destroy(&rc_clean)
	testing.expect_value(t, rc_clean.code, 0)

	rc_file := invoke({"check", "--canonical-jcs", p})
	defer run_out_destroy(&rc_file)
	testing.expect_value(t, rc_file.code, 0)

	// 4. Finite integers > 2^53 (JSON, CBOR, MessagePack) canonicalize per RFC 8785 and pass `check --canonical-jcs`.
	big_want := `[1000000000000000100,-9223372036854776000,9007199254740992,18446744073709552000]`
	for bc in ([?]struct {
		args: []string,
		src:  []u8,
	}{
		{{"fmt", "--to", "json:jcs"}, transmute([]u8)string(`[1000000000000000128,-9223372036854775808,9007199254740993,18446744073709551615]`)},
		{{"fmt", "--from", "cbor", "--to", "json:jcs"}, testkit.hex("84 1b 0de0b6b3a7640080 3b 7fffffffffffffff 1b 0020000000000001 1b ffffffffffffffff")},
		{{"fmt", "--from", "msgpack", "--to", "json:jcs"}, testkit.hex("94 cf 0de0b6b3a7640080 d3 8000000000000000 cf 0020000000000001 cf ffffffffffffffff")},
	}) {
		r := invoke(bc.args, bc.src); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0 && r.stdout == big_want, "%v: code=%d got=%s stderr=%s", bc.args, r.code, r.stdout, r.stderr)
		rc := invoke({"check", "--canonical-jcs"}, transmute([]u8)r.stdout); defer run_out_destroy(&rc)
		testing.expect_value(t, rc.code, 0)
	}
}

@(test)
cli_jcs_check_rejects_and_option_guards :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Reject non-canonical inputs under `check --canonical-jcs`.
	bad_inputs := [?]string{
		"",
		"\xEF\xBB\xBF{}",
		"{}\n",
		`{"a": 1}`,
		`{"b":1,"a":2}`,
		`{"\uF000":1,"` + "\U00010000" + `":2}`,
		`[-0]`,
		`[1.0]`,
		`[1e21]`,
		`[9007199254740993]`,
		`["\/"]`,
		`["\u007f"]`,
		`{"a":1,"a":2}`,
	}
	for s in bad_inputs {
		r := invoke({"check", "--canonical-jcs"}, transmute([]u8)s)
		defer run_out_destroy(&r)
		testing.expectf(t, r.code != 0, "expected non-zero exit for %q", s)
	}

	// CI `--report json` works with `check --canonical-jcs`.
	r_ci := invoke({"check", "--canonical-jcs", "--report", "json"}, transmute([]u8)string(`{"b":1,"a":2}`))
	defer run_out_destroy(&r_ci)
	testing.expect(t, r_ci.code != 0)
	testing.expect(t, strings.contains(r_ci.stdout, "canonical UTF-16 order") || strings.contains(r_ci.stdout, "jcs_key_order"))

	// Invalid CLI combinations exit 2.
	bad_cmds := [?][]string{
		{"fmt", "--from", "json:jcs"},
		{"fmt", "--to", "json:jcs", "--indent", "2"},
		{"fmt", "--to", "json:jcs", "--tab"},
		{"fmt", "--to", "json:jcs", "-a"},
		{"fmt", "--to", "json:jcs", "--seq"},
		{".", "--to", "json:jcs", "--where"},
		{".", "--to", "json:jcs", "--path-out", "jq"},
		{".", "--to", "json:jcs", "-r"},
		{".", "--to", "json:jcs", "-C"},
		{"fmt", "--canonical-jcs"},
		{"check", "--canonical-jcs", "--schema", "s.json"},
		{"check", "--canonical-jcs", "--records"},
		{"check", "--canonical-jcs", "--seq"},
		{"check", "--canonical-jcs", "--non-finite"},
		{"check", "--canonical-jcs", "--dups", "last"},
		{"check", "--canonical-jcs", "--skip-bad"},
		{"check", "--canonical-jcs", "--from", "yaml"},
		{"check", "--canonical-jcs", "--encoding", "utf-8"},
		{"check", "--canonical-jcs", "--encoding-lossy"},
	}
	for args in bad_cmds {
		r := invoke(args, transmute([]u8)string(`{}`))
		defer run_out_destroy(&r)
		testing.expectf(t, r.code == 2, "expected exit 2 for %v, got %d (%s)", args, r.code, r.stderr)
	}

	// `fmt --to json:jcs --diff -C` is allowed and prints a colored diff (exit 0).
	rd := invoke({"fmt", "--to", "json:jcs", "--diff", "-C"}, transmute([]u8)string(`{"b":1,"a":2}`))
	defer run_out_destroy(&rd)
	testing.expect_value(t, rd.code, 0)
	testing.expect(t, strings.contains(rd.stdout, `{"a":2,"b":1}`), rd.stdout)

	// Typo suggestion and shell completions include `json:jcs` and `--canonical-jcs`.
	r_typo := invoke({"fmt", "--to", "json:jsc"}, transmute([]u8)string(`{}`))
	defer run_out_destroy(&r_typo)
	testing.expect_value(t, r_typo.code, 2)
	testing.expect(t, strings.contains(r_typo.stderr, "json:jcs"), r_typo.stderr)

	r_comp := invoke({"completions", "bash"})
	defer run_out_destroy(&r_comp)
	testing.expect_value(t, r_comp.code, 0)
	testing.expect(t, strings.contains(r_comp.stdout, "json:jcs"))
	testing.expect(t, strings.contains(r_comp.stdout, "--canonical-jcs"))
	testing.expect(t, strings.contains(r_comp.stdout, "--warn"))
}

@(test)
cli_check_html_warn_mode :: proc(t: ^testing.T) {
	testkit.deadline(t)

	bad_html := `<div><p>unclosed</span>`
	// Default strict check exits non-zero.
	r_strict := invoke({"check", "--from", "html"}, transmute([]u8)bad_html)
	defer run_out_destroy(&r_strict)
	testing.expect(t, r_strict.code != 0)

	// `--warn` exits 0 and emits warnings to stderr.
	r_warn := invoke({"check", "--warn", "--from", "html"}, transmute([]u8)bad_html)
	defer run_out_destroy(&r_warn)
	testing.expect_value(t, r_warn.code, 0)
	testing.expect(t, strings.contains(r_warn.stderr, "warning"), r_warn.stderr)

	// `--warn --from html:fragment --report json` exits 0 with warning findings.
	r_rep := invoke({"check", "--warn", "--from", "html:fragment", "--report", "json"}, transmute([]u8)bad_html)
	defer run_out_destroy(&r_rep)
	testing.expect_value(t, r_rep.code, 0)
	testing.expect(t, strings.contains(r_rep.stdout, `"severity": "warning"`), r_rep.stdout)

	// `--warn` outside `check` is a usage error.
	r_bad := invoke({"fmt", "--warn"}, transmute([]u8)string(`{}`))
	defer run_out_destroy(&r_bad)
	testing.expect_value(t, r_bad.code, 2)
}
