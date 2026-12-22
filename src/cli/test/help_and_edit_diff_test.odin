package cli_tests

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "stury:cli"
import "stury:engine"
import "stury:testkit"

@(test)
cli_help_typos_enums_and_wrapping :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1, 2, 9, 14: Help text, grouping, width <= 80, no literal schema_verb, odin wording, --indent -1 tabs.
	help_cases := [?][]string{
		{"--help"},
		{"help", "check"},
		{"help", "fmt"},
		{"help", "edit"},
		{"help", "diff"},
		{"help", "inspect"},
		{"help", "schema"},
		{"help", "schema", "infer"},
		{"help", "schema", "sample"},
		{"help", "schema", "odin"},
		{"help", "schema", "diff"},
		{"help", "config"},
		{"help", "serve"},
		{"help", "completions"},
		{"help", "sq"},
	}
	for args in help_cases {
		r := invoke(args); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "help %v failed: %d %s", args, r.code, r.stderr)
		s := r.stdout
		for line in strings.split_lines_iterator(&s) {
			testing.expectf(t, len(line) <= 80, "help %v line > 80 cols (%d): %q", args, len(line), line)
		}
	}

	rmain := invoke({"--help"}); defer run_out_destroy(&rmain)
	testing.expect(t, !strings.contains(rmain.stdout, "schema_verb"), rmain.stdout)
	testing.expect(t, strings.contains(rmain.stdout, "stury help [subcommand]"), rmain.stdout)
	testing.expect(t, strings.contains(rmain.stdout, "stury help schema <infer|sample|odin|diff>"), rmain.stdout)
	testing.expect(t, strings.contains(rmain.stdout, "emit Odin (odin)"), rmain.stdout)
	testing.expect(t, !strings.contains(rmain.stdout, "Infer, sample, generate,"), rmain.stdout)
	testing.expect(t, strings.contains(rmain.stdout, "-1 for tabs"), rmain.stdout)
	testing.expect(t, strings.contains(rmain.stdout, "Input:"), rmain.stdout)
	testing.expect(t, strings.contains(rmain.stdout, "Output:"), rmain.stdout)
	testing.expect(t, strings.contains(rmain.stdout, "Query:"), rmain.stdout)
	testing.expect(t, strings.contains(rmain.stdout, "Budgets:"), rmain.stdout)
	testing.expect(t, strings.contains(rmain.stdout, "Checks/CI:"), rmain.stdout)

	// Narrow width wrapping via explicit write_help width=60.
	{
		sb := strings.builder_make(); defer strings.builder_destroy(&sb)
		testing.expect(t, cli.write_help(strings.to_writer(&sb), .Run, false, .None, width = 60))
		s := strings.to_string(sb)
		for line in strings.split_lines_iterator(&s) {
			testing.expectf(t, len(line) <= 60, "narrow help line > 60 cols (%d): %q", len(line), line)
		}
	}

	// 3: Invalid enum flags list valid choices `(one of ...)`.
	enum_cases := [?]struct {
		args: []string,
		want: string,
	}{
		{{"check", "--report", "bogus"}, "(one of lines, json, sarif, github, gitlab, junit)"},
		{{"--dups", "bogus", "."}, "(one of default, last, first, all, refuse)"},
		{{"check", "--schema-draft", "bogus"}, "(one of 4, 6, 7, 2019-09, 2020-12)"},
		{{"diff", "--compat", "bogus", "a.json", "b.json"}, "(one of backward, forward, full)"},
		{{"--xml-arrays", "bogus", "."}, "(one of auto, always, schema)"},
		{{"--yaml-schema", "bogus", "."}, "(one of core, json, failsafe, 1.1)"},
		{{"--compress", "bogus", "."}, "(one of none, auto, gz, zst, lz4)"},
		{{"--decompress", "bogus", "."}, "(one of auto, none, gz, zst, zlib, lz4, bz2, xz)"},
		{{"--encoding", "bogus", "."}, "(one of auto, utf-8,"},
		{{"completions", "bogus"}, "(one of bash, zsh, fish)"},
	}
	for ec in enum_cases {
		r := invoke(ec.args); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 2, "args=%v code=%d", ec.args, r.code)
		testing.expectf(t, strings.contains(r.stderr, ec.want), "args=%v stderr=%q missing %q", ec.args, r.stderr, ec.want)
	}

	// 4 & 5: Misleading flag typo suggestions fixed + unknown options point at help.
	typo_cases := [?]struct {
		args: []string,
		sug:  string,
		help: string,
	}{
		{{"--compact", "."}, "did you mean --compact-output?", "Use 'stury --help' for usage."},
		{{"--sort", "."}, "did you mean --sort-keys?", "Use 'stury --help' for usage."},
		{{"--raw", "."}, "did you mean --raw-output?", "Use 'stury --help' for usage."},
		{{"--form", "json", "."}, "did you mean --from?", "Use 'stury --help' for usage."},
		{{"check", "--bogus-flag"}, "", "Use 'stury check --help' for usage."},
		{{"-Z", "."}, "", "Use 'stury --help' for usage."},
	}
	for tc in typo_cases {
		r := invoke(tc.args); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 2, "args=%v code=%d", tc.args, r.code)
		if tc.sug != "" {
			testing.expectf(t, strings.contains(r.stderr, tc.sug), "args=%v stderr=%q missing %q", tc.args, r.stderr, tc.sug)
		}
		testing.expectf(t, strings.contains(r.stderr, tc.help), "args=%v stderr=%q missing %q", tc.args, r.stderr, tc.help)
	}
}

@(test)
cli_each_empty_stdin_tty_hints_and_schema_odin :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 6: `--each` prefixes FILE: unconditionally even for a single file (unless `--no-filename`).
	one_nd := write_tmp_file(t, dir, "one.ndjson", transmute([]u8)string("{\"x\":1}\n{\"x\":2}\n")); defer delete(one_nd)
	{
		r := invoke({"--each", "-c", ".x", one_nd}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		want := fmt.aprintf("%s:1\n%s:2\n", one_nd, one_nd); defer delete(want)
		testing.expect_value(t, r.stdout, want)

		rnf := invoke({"--each", "--no-filename", "-c", ".x", one_nd}); defer run_out_destroy(&rnf)
		testing.expect_value(t, rnf.code, 0)
		testing.expect_value(t, rnf.stdout, "1\n2\n")
	}

	// 8: No-arg TTY behavior for check and fmt emits concise 3-line hint mentioning `-`.
	{
		for verb in ([]string{"check", "fmt"}) {
			r := invoke({verb}, nil, stdout_tty = true, stdin_tty = true); defer run_out_destroy(&r)
			testing.expect_value(t, r.code, 2)
			lines := strings.split(strings.trim_right(r.stderr, "\n"), "\n"); defer delete(lines)
			testing.expectf(t, len(lines) == 3, "%s TTY hint expected 3 lines, got %d:\n%s", verb, len(lines), r.stderr)
			testing.expectf(t, strings.contains(r.stderr, "'-'"), "%s TTY hint missing '-': %q", verb, r.stderr)
		}
		// Plain `stury fmt` with TTY stdin even when stdout is piped also prints the 3-line hint.
		rfp := invoke({"fmt"}, nil, stdout_tty = false, stdin_tty = true); defer run_out_destroy(&rfp)
		testing.expect_value(t, rfp.code, 2)
		testing.expect(t, strings.contains(rfp.stderr, "Usage: stury fmt"), rfp.stderr)
		// Piped stdin still works identically.
		rpipe := invoke_str({"fmt", "-c"}, `{"a": 1}`); defer run_out_destroy(&rpipe)
		testing.expect_value(t, rpipe.code, 0)
		testing.expect_value(t, rpipe.stdout, "{\"a\":1}\n")
	}

	// 12 & 13: File-with-no-filter hint & mistyped subcommand hint.
	{
		jf := write_tmp_file(t, dir, "sample.json", transmute([]u8)string(`{"a":1}`)); defer delete(jf)
		rf := invoke({jf}); defer run_out_destroy(&rf)
		testing.expect_value(t, rf.code, 3)
		want_hint := fmt.aprintf("did you mean a filter? try: stury . %s", jf); defer delete(want_hint)
		testing.expect(t, strings.contains(rf.stderr, want_hint), rf.stderr)

		rs := invoke({"chek", jf}); defer run_out_destroy(&rs)
		testing.expect_value(t, rs.code, 3)
		testing.expect(t, strings.contains(rs.stderr, `did you mean "check"?`), rs.stderr)
	}

	// 15: `schema odin` emits clean public header comment (no `model.write_odin`).
	{
		sch := write_tmp_file(t, dir, "user.schema.json", transmute([]u8)string(`{"type":"object","properties":{"id":{"type":"integer"}}}`)); defer delete(sch)
		ro := invoke({"schema", "odin", sch}); defer run_out_destroy(&ro)
		testing.expect_value(t, ro.code, 0)
		testing.expect(t, strings.contains(ro.stdout, "// Generated by stury schema odin."), ro.stdout)
		testing.expect(t, !strings.contains(ro.stdout, "model.write_odin"), ro.stdout)
	}

	// 16: Empty `--files-from` emits clear stderr diagnostic and exits 0.
	{
		elist := write_tmp_file(t, dir, "empty.list", transmute([]u8)string("\n")); defer delete(elist)
		r := invoke_str({"-c", "--files-from", elist, "."}, `{"a":1}`); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "")
		testing.expect(t, strings.contains(r.stderr, "no supported files matched"), r.stderr)
	}
}

@(test)
cli_budgets_decompress_pins_fmt_cap_redact_facts_and_yaml :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 10: Budget exceeded ALWAYS says `budget exceeded` (never `parse error`) and names the flag.
	{
		deep_f := write_tmp_file(t, dir, "deep.json", transmute([]u8)string(`[[[[1]]]]`)); defer delete(deep_f)
		budget_cases := [?]struct {
			args: []string,
			inp:  string,
			flag: string,
		}{
			{{"--max-steps", "1", "."}, `[[[1]]]`, "--max-steps"},
			{{"--max-steps", "1", ".", deep_f}, "", "--max-steps"},
			{{"--max-steps", "10", "-n", "[range(1000)]"}, "", "--max-steps"},
			{{"--max-depth", "2", "."}, `[[[1]]]`, "--max-depth"},
			{{"--max-depth", "2", ".", deep_f}, "", "--max-depth"},
			{{"--max-nodes", "2", "."}, `[1,2,3,4,5]`, "--max-nodes"},
			{{"--max-memory", "64", "."}, `{"a":"abcdefghijklmnopqrstuvwxyz0123456789abcdefghijklmnopqrstuvwxyz0123456789"}`, "--max-memory"},
		}
		for bc in budget_cases {
			r := invoke_str(bc.args, bc.inp) if bc.inp != "" else invoke(bc.args); defer run_out_destroy(&r)
			testing.expectf(t, r.code == 5, "args=%v code=%d stderr=%q", bc.args, r.code, r.stderr)
			testing.expectf(t, strings.contains(r.stderr, "budget exceeded"), "args=%v stderr=%q missing 'budget exceeded'", bc.args, r.stderr)
			testing.expectf(t, !strings.contains(r.stderr, "parse error"), "args=%v stderr=%q must not say 'parse error'", bc.args, r.stderr)
			testing.expectf(t, strings.contains(r.stderr, bc.flag), "args=%v stderr=%q missing %q", bc.args, r.stderr, bc.flag)
		}
	}

	// 18: Compressed-input diagnostics: CRC/corrupt errors report actual codec error, not "memory limit".
	{
		payload := transmute([]u8)string(`{"ok":true}`)
		gz, gerr := engine.compress_bytes(.Gzip, payload); testing.expect_value(t, gerr, engine.Compress_Error.None); defer delete(gz)
		bad_gz := make([]u8, len(gz)); defer delete(bad_gz)
		copy(bad_gz, gz)
		bad_gz[len(bad_gz) - 6] ~= 0xFF // corrupt CRC32 in gzip trailer
		rgz := invoke({"."}, bad_gz); defer run_out_destroy(&rgz)
		testing.expect_value(t, rgz.code, 5)
		testing.expect(t, strings.contains(rgz.stderr, "gzip CRC mismatch"), rgz.stderr)
		testing.expect(t, !strings.contains(rgz.stderr, "memory limit"), rgz.stderr)

		zst, zerr := engine.compress_bytes(.Zstd, payload, {checksum = true}); testing.expect_value(t, zerr, engine.Compress_Error.None); defer delete(zst)
		bad_zst := make([]u8, len(zst)); defer delete(bad_zst)
		copy(bad_zst, zst)
		bad_zst[len(bad_zst) - 1] ~= 0xFF // corrupt zstd xxhash checksum
		rzst := invoke({"."}, bad_zst); defer run_out_destroy(&rzst)
		testing.expect_value(t, rzst.code, 5)
		testing.expect(t, strings.contains(rzst.stderr, "zstd checksum mismatch"), rzst.stderr)
		testing.expect(t, !strings.contains(rzst.stderr, "memory limit"), rzst.stderr)
	}

	// 20: Formatter amplification cap (both explicit `--max-memory` and default 64 MiB / 100x cap).
	{
		// Small valid JSON never trips it.
		rsmall := invoke_str({"fmt"}, `{}`); defer run_out_destroy(&rsmall)
		testing.expect_value(t, rsmall.code, 0)
		testing.expect_value(t, rsmall.stdout, "{}\n")

		// Deeply nested JSON with explicit `--max-memory` trips cleanly with exit 5.
		NEST_MEM :: 600
		sb_mem := strings.builder_make(0, NEST_MEM * 2); defer strings.builder_destroy(&sb_mem)
		for _ in 0 ..< NEST_MEM { strings.write_byte(&sb_mem, '[') }
		for _ in 0 ..< NEST_MEM { strings.write_byte(&sb_mem, ']') }
		rmem := invoke_str({"fmt", "--max-memory", "65536"}, strings.to_string(sb_mem)); defer run_out_destroy(&rmem)
		testing.expect_value(t, rmem.code, 5)
		testing.expect(t, strings.contains(rmem.stderr, "budget exceeded"), rmem.stderr)
		testing.expect_value(t, len(rmem.stdout), 0)

		// Deeply nested JSON without `--max-memory` trips default 64 MiB / 100x amplification cap.
		NEST_DEF :: 3400
		sb_def := strings.builder_make(0, NEST_DEF * 2); defer strings.builder_destroy(&sb_def)
		for _ in 0 ..< NEST_DEF { strings.write_byte(&sb_def, '[') }
		for _ in 0 ..< NEST_DEF { strings.write_byte(&sb_def, ']') }
		rdef := invoke_str({"fmt", "--indent", "7"}, strings.to_string(sb_def)); defer run_out_destroy(&rdef)
		testing.expect_value(t, rdef.code, 5)
		testing.expect(t, strings.contains(rdef.stderr, "amplification limit"), rdef.stderr)
		testing.expect_value(t, len(rdef.stdout), 0)

		// A large `--max-memory` must not raise the output cap above the 64 MiB / 100x amplification guard.
		rbig := invoke_str({"fmt", "--max-memory", "268435456", "--indent", "7"}, strings.to_string(sb_def)); defer run_out_destroy(&rbig)
		testing.expect_value(t, rbig.code, 5)
		testing.expect(t, strings.contains(rbig.stderr, "amplification limit"), rbig.stderr)
		testing.expect_value(t, len(rbig.stdout), 0)
	}

	// 20b: `stury check --from yaml` agrees with query and `fmt` in refusing YAML complex collection keys.
	{
		rc1 := invoke_str({"check", "--from", "yaml"}, "? [a, b]: c\n"); defer run_out_destroy(&rc1)
		testing.expect_value(t, rc1.code, 5)
		testing.expect(t, strings.contains(rc1.stderr, "collection as a key"), rc1.stderr)

		rc2 := invoke_str({"check", "--from", "yaml"}, "? [a, b]: c\n---\n? {x: 1}: y\n"); defer run_out_destroy(&rc2)
		testing.expect_value(t, rc2.code, 5)
		testing.expect(t, strings.contains(rc2.stderr, "collection as a key"), rc2.stderr)

		rq := invoke_str({"--from", "yaml", "."}, "? [a, b]: c\n"); defer run_out_destroy(&rq)
		testing.expect_value(t, rq.code, 5)

		rf := invoke_str({"fmt", "--from", "yaml"}, "? [a, b]: c\n"); defer run_out_destroy(&rf)
		testing.expect_value(t, rf.code, 5)

		testing.expect(t, strings.contains(rq.stderr, "collection as a key"), rq.stderr)
		testing.expect(t, strings.contains(rf.stderr, "collection as a key"), rf.stderr)

		// Multi-file check (parallel route) refuses complex keys consistently too.
		ck1 := write_tmp_file(t, dir, "ck1.yaml", transmute([]u8)string("? [a, b]: c\n")); defer delete(ck1)
		ck2 := write_tmp_file(t, dir, "ck2.yaml", transmute([]u8)string("? {x: 1}: y\n")); defer delete(ck2)
		rpar := invoke({"check", "--threads", "2", ck1, ck2}); defer run_out_destroy(&rpar)
		testing.expect_value(t, rpar.code, 5)

		// The schema path also refuses complex keys consistently.
		sch_f := write_tmp_file(t, dir, "ck_schema.json", transmute([]u8)string(`{"type":"object"}`)); defer delete(sch_f)
		rsc := invoke({"check", "--from", "yaml", "--schema", sch_f, ck1}); defer run_out_destroy(&rsc)
		testing.expect_value(t, rsc.code, 5)
		testing.expect(t, strings.contains(rsc.stderr, "collection as a key"), rsc.stderr)

		// `--skip-bad` and `--quarantine` reject/quarantine complex-key YAML records consistently.
		rskip := invoke_str({"check", "--from", "yaml", "--skip-bad"}, "? [a, b]: c\n"); defer run_out_destroy(&rskip)
		testing.expect_value(t, rskip.code, 5)

		qpath := join_path(t, dir, "ck_quarantine.jsonl"); defer delete(qpath)
		rquar := invoke_str({"check", "--from", "yaml", "--quarantine", qpath}, "? [a, b]: c\n"); defer run_out_destroy(&rquar)
		testing.expect_value(t, rquar.code, 5)
		qraw, qerr := os.read_entire_file_from_path(qpath, context.allocator)
		testing.expect(t, qerr == nil && strings.contains(string(qraw), "collection as a key"), string(qraw))
		if qerr == nil { delete(qraw) }

		// Both `--dups refuse` and `--dups last` refuse complex keys consistently.
		rdups := invoke_str({"check", "--from", "yaml", "--dups", "refuse"}, "? [a, b]: c\n"); defer run_out_destroy(&rdups)
		testing.expect_value(t, rdups.code, 5)

		rdupsl := invoke_str({"check", "--from", "yaml", "--dups", "last"}, "? [a, b]: c\n"); defer run_out_destroy(&rdupsl)
		testing.expect_value(t, rdupsl.code, 5)
	}

	// 21: `--redact` allowed on `fmt`, `edit`, and `diff` and suppresses raw source snippets on error.
	{
		secret := "TOP_SECRET_CRED_987654"
		broken := fmt.aprintf("{{\"password\":\"%s\", broken}}", secret); defer delete(broken)
		broken_f := write_tmp_file(t, dir, "broken.json", transmute([]u8)broken); defer delete(broken_f)
		ok_f := write_tmp_file(t, dir, "ok.json", transmute([]u8)string(`{"a":1}`)); defer delete(ok_f)

		rf := invoke({"fmt", "--redact", "/password", broken_f}); defer run_out_destroy(&rf)
		testing.expect_value(t, rf.code, 5)
		testing.expect(t, !strings.contains(rf.stderr, secret), rf.stderr)

		re := invoke({"edit", "--redact", "/password", ".", broken_f}); defer run_out_destroy(&re)
		testing.expect_value(t, re.code, 5)
		testing.expect(t, !strings.contains(re.stderr, secret), re.stderr)

		rd := invoke({"diff", "--redact", "/password", ok_f, broken_f}); defer run_out_destroy(&rd)
		testing.expect_value(t, rd.code, 5)
		testing.expect(t, !strings.contains(rd.stderr, secret), rd.stderr)
	}

	// 24 (Batch 3b integration hooks): declared XML/HTML encodings, `--unread-entities`, and unbound XML prefix refusal.
	{
		// ISO-8859-1 XML auto-transcoded without needing `--encoding`.
		xml_latin1 := []u8{
			'<', '?', 'x', 'm', 'l', ' ', 'v', 'e', 'r', 's', 'i', 'o', 'n', '=', '"', '1', '.', '0', '"', ' ',
			'e', 'n', 'c', 'o', 'd', 'i', 'n', 'g', '=', '"', 'I', 'S', 'O', '-', '8', '8', '5', '9', '-', '1', '"', '?', '>',
			'<', 'r', '>', 'c', 'a', 'f', 0xe9, '<', '/', 'r', '>',
		}
		xf_l1 := write_tmp_file(t, dir, "latin1.xml", xml_latin1); defer delete(xf_l1)
		rl1 := invoke({"-r", ".r", xf_l1}); defer run_out_destroy(&rl1)
		testing.expectf(t, rl1.code == 0, "latin1 xml failed: %s", rl1.stderr)
		testing.expect_value(t, rl1.stdout, "café\n")

		// HTML `<meta charset=windows-1252>` auto-transcoded (`0x80` = €).
		html_w1252 := []u8{
			'<', 'm', 'e', 't', 'a', ' ', 'c', 'h', 'a', 'r', 's', 'e', 't', '=', 'w', 'i', 'n', 'd', 'o', 'w', 's', '-', '1', '2', '5', '2', '>',
			'<', 'p', '>', 0x80, '9', '<', '/', 'p', '>',
		}
		hf_w := write_tmp_file(t, dir, "w1252.html", html_w1252); defer delete(hf_w)
		rhw := invoke({"-r", "--css", "p text{}", hf_w}); defer run_out_destroy(&rhw)
		testing.expectf(t, rhw.code == 0, "windows-1252 html failed: %s", rhw.stderr)
		testing.expect_value(t, rhw.stdout, "€9\n")

		// `--unread-entities` on bare DOCTYPE undeclared entity (and hint without flag).
		ent_xml := write_tmp_file(t, dir, "ent.xml", transmute([]u8)string("<!DOCTYPE r><r>&unknown;</r>")); defer delete(ent_xml)
		rent_no := invoke({"-r", ".r", ent_xml}); defer run_out_destroy(&rent_no)
		testing.expect_value(t, rent_no.code, 5)
		testing.expect(t, strings.contains(rent_no.stderr, "--unread-entities"), rent_no.stderr)
		rent_ok := invoke({"-r", "--unread-entities", ".r", ent_xml}); defer run_out_destroy(&rent_ok)
		testing.expectf(t, rent_ok.code == 0, "--unread-entities failed: %s", rent_ok.stderr)
		testing.expect_value(t, rent_ok.stdout, "&unknown;\n")

		// Unbound XML namespace prefix (e.g. XML -> JSON -> XML) gives clear xmlns message.
		pfx_json := write_tmp_file(t, dir, "pfx.json", transmute([]u8)string(`{"r":{"p:a":1}}`)); defer delete(pfx_json)
		rpfx := invoke({"fmt", "--to", "xml", pfx_json}); defer run_out_destroy(&rpfx)
		testing.expect_value(t, rpfx.code, 5)
		testing.expect(t, strings.contains(rpfx.stderr, "xmlns binding"), rpfx.stderr)

		// `-R` raw input starting with `<meta charset=windows-1252>` is NOT auto-transcoded as HTML.
		raw_meta := transmute([]u8)string("<meta charset=\"windows-1252\">café\n")
		rraw := invoke({"-R", "-r", "."}, raw_meta); defer run_out_destroy(&rraw)
		testing.expectf(t, rraw.code == 0, "-R raw meta failed: %s", rraw.stderr)
		testing.expect_value(t, rraw.stdout, "<meta charset=\"windows-1252\">café\n")

		// `fmt --to parquet` on empty `[]` prints the clear Parquet schema refusal message.
		rpq := invoke_str({"fmt", "--to", "parquet"}, `[]`); defer run_out_destroy(&rpq)
		testing.expect_value(t, rpq.code, 5)
		testing.expect(t, strings.contains(rpq.stderr, "Parquet requires at least one column"), rpq.stderr)

		// UTF-8 bytes declaring UTF-16 are rejected, while actual UTF-16 LE BOM XML succeeds; UTF-8 BOM + ISO-8859-1 still faults.
		ru16_bad := invoke_str({"fmt", "--from", "xml"}, `<?xml version="1.0" encoding="UTF-16"?><r>hi</r>`); defer run_out_destroy(&ru16_bad)
		testing.expect_value(t, ru16_bad.code, 5)

		u16_ascii :: `<?xml version="1.0" encoding="UTF-16"?><r>hi</r>`
		u16_le := make([dynamic]u8, 0, 2 + len(u16_ascii) * 2); defer delete(u16_le)
		append(&u16_le, 0xFF, 0xFE)
		for b in transmute([]u8)string(u16_ascii) {
			append(&u16_le, b, 0)
		}
		ru16_ok := invoke({"fmt", "--from", "xml"}, u16_le[:]); defer run_out_destroy(&ru16_ok)
		testing.expectf(t, ru16_ok.code == 0 && strings.contains(ru16_ok.stdout, "<r>hi</r>"), "real utf16le bom xml failed: code=%d out=%q err=%q", ru16_ok.code, ru16_ok.stdout, ru16_ok.stderr)

		bom_conflict := transmute([]u8)string("\xef\xbb\xbf<?xml version=\"1.0\" encoding=\"ISO-8859-1\"?><r/>")
		rbom := invoke({"fmt", "--from", "xml"}, bom_conflict); defer run_out_destroy(&rbom)
		testing.expect_value(t, rbom.code, 5)
	}

	// 11: `serve` prints `listening on <socket>` to stderr right after bind.
	when ODIN_OS == .Darwin || ODIN_OS == .Linux || ODIN_OS == .FreeBSD || ODIN_OS == .OpenBSD || ODIN_OS == .NetBSD {
		sync.mutex_lock(&stop_signal_test_lock)
		defer sync.mutex_unlock(&stop_signal_test_lock)
		cli.serve_reset_stop()
		rv, seq := unique_tmp_tag()
		sock_p := fmt.aprintf("/tmp/stury_b1_%x_%x.sock", rv, seq); defer delete(sock_p)
		defer os.remove(sock_p)
		rsrv := invoke({"serve", "--socket", sock_p, "--idle-timeout", "10"}); defer run_out_destroy(&rsrv)
		testing.expect_value(t, rsrv.code, 0)
		want_line := fmt.aprintf("listening on %s\n", sock_p); defer delete(want_line)
		testing.expect_value(t, rsrv.stderr, want_line)
	} else {
		_ = os.remove
		_ = sync.mutex_lock
	}
}

@(test)
cli_args_mutex_each_refusal_and_check_filter_hint :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `--args` and `--jsonargs` can be mixed per positional argument (jq 1.8.2 parity).
	expect_cli(t, {"-n", "-c", "$ARGS.positional", "--args", "a", "--jsonargs", "1"}, stdin_text = "", want_stdout = "[\"a\",1]\n")
	expect_cli(t, {"-n", "-c", "$ARGS.positional", "--jsonargs", "1", "--args", "a"}, stdin_text = "", want_stdout = "[1,\"a\"]\n")

	// 2. `--each` without `--no-filename` is refused for tabular and table/markdown renderers.
	for to_fmt in ([3]string{"csv", "table", "markdown"}) {
		expect_cli(t, {"--each", "--to", to_fmt, "."}, stdin_text = `[{"a":1}]`, want_code = 2, stderr_contains = "--no-filename")
	}

	// 3. `check --filter ... -f FILE` gives a clear hint about passing the filter file path to `--filter`.
	expect_cli(t, {"check", "-f", "--filter", ".a", "--schema", "s.json", "f.jq"}, want_code = 2, stderr_contains = "pass the filter file path to --filter")
}

@(test)
cli_help_formats_check_and_jcs_hints :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. New/updated help topics wrap within 80 columns.
	topics := [?][]string{
		{"--help"},
		{"-h"},
		{"help", "jq"},
		{"help", "formats"},
		{"help", "table"},
		{"help", "json"},
		{"help", "sql"},
		{"help", "csv"},
		{"help", "check"},
	}
	for args in topics {
		r := invoke(args); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "help %v failed: %d %s", args, r.code, r.stderr)
		s := r.stdout
		for line in strings.split_lines_iterator(&s) {
			testing.expectf(t, len(line) <= 80, "help %v line > 80 cols (%d): %q", args, len(line), line)
		}
	}

	// 2. `help formats` lists input/output format tokens, aliases, and output-only renderers.
	rf := invoke({"help", "formats"}); defer run_out_destroy(&rf)
	for want in ([]string{"json", "yaml", "toml", "bstury", "json:jcs", "table", "markdown", "aliases:"}) {
		testing.expectf(t, strings.contains(rf.stdout, want), "help formats missing %q:\n%s", want, rf.stdout)
	}

	// 3. Root `--help` and `-h` include docs pointer; `check --help` uses check-specific examples.
	rmain := invoke({"--help"}); defer run_out_destroy(&rmain)
	testing.expect(t, strings.contains(rmain.stdout, "Docs: man stury  |  docs/cli.md"), rmain.stdout)
	testing.expect(t, strings.contains(rmain.stdout, "jq|sq|sql|jsonpath|xpath|css"), rmain.stdout)
	testing.expect(t, strings.contains(rmain.stdout, "formats|table|markdown"), rmain.stdout)

	rshort := invoke({"-h"}); defer run_out_destroy(&rshort)
	testing.expect(t, strings.contains(rshort.stdout, "Docs: man stury  |  docs/cli.md"), rshort.stdout)

	rcheck := invoke({"check", "--help"}); defer run_out_destroy(&rcheck)
	testing.expect(t, strings.contains(rcheck.stdout, "stury check --canonical-jcs"), rcheck.stdout)
	testing.expect(t, !strings.contains(rcheck.stdout, "stury edit -i"), rcheck.stdout)

	rjq := invoke({"help", "jq"}); defer run_out_destroy(&rjq)
	testing.expect(t, strings.contains(rjq.stdout, "RFC 8259"), rjq.stdout)
	testing.expect(t, strings.contains(rjq.stdout, "--argjson"), rjq.stdout)
	testing.expect(t, strings.contains(rjq.stdout, "Divergences"), rjq.stdout)

	rjson := invoke({"help", "json"}); defer run_out_destroy(&rjson)
	testing.expect(t, strings.contains(rjson.stdout, "JSON-seq"), rjson.stdout)

	rsql := invoke({"help", "sql"}); defer run_out_destroy(&rsql)
	testing.expect(t, strings.contains(rsql.stdout, ".bstury"), rsql.stdout)

	rcsv := invoke({"help", "csv"}); defer run_out_destroy(&rcsv)
	testing.expect(t, strings.contains(rcsv.stdout, "--where"), rcsv.stdout)
	testing.expect(t, strings.contains(rcsv.stdout, "--path-out"), rcsv.stdout)

	// 4. `check --canonical-jcs` emits trailing-whitespace hint for newline, space, and tab,
	//    surfaces `suggestion` in `--report json`, and skips hint for whitespace-only input.
	HINT :: "RFC 8785 JCS forbids trailing whitespace including a final newline"
	for bad in ([]string{"{}\n", "{}\r\n", "{} ", "{}\t"}) {
		r := invoke_str({"check", "--canonical-jcs"}, bad); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		testing.expectf(t, strings.contains(r.stderr, HINT), "input=%q stderr=%q", bad, r.stderr)

		rr := invoke_str({"check", "--canonical-jcs", "--report", "json"}, bad); defer run_out_destroy(&rr)
		testing.expect_value(t, rr.code, 5)
		testing.expectf(t, strings.contains(rr.stdout, HINT), "report json input=%q stdout=%q", bad, rr.stdout)
	}
	rws := invoke_str({"check", "--canonical-jcs"}, "   "); defer run_out_destroy(&rws)
	testing.expect_value(t, rws.code, 5)
	testing.expect(t, !strings.contains(rws.stderr, HINT), rws.stderr)
}
