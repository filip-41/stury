package cli_tests

import "core:strings"
import "core:testing"
import "stury:testkit"

// Bug #1: CSV/TSV schema validation must check the whole table (not headerless lines), catching invalid cells.
@(test)
r6_bug1_csv_tsv_schema_validation :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	cities := write_tmp_file(t, dir, "cities.csv", transmute([]u8)string("city,country,population\nOslo,NO,700000\nStockholm,SE,980000\n")); defer delete(cities)
	bad := write_tmp_file(t, dir, "bad.csv", transmute([]u8)string("city,country,population\nOslo,NO,abc\n")); defer delete(bad)

	rinf := invoke({"schema", "infer", "--infer", cities}); defer run_out_destroy(&rinf)
	testing.expect_value(t, rinf.code, 0)
	sch := write_tmp_file(t, dir, "cities.schema.json", transmute([]u8)rinf.stdout); defer delete(sch)

	// Valid CSV passes with `--infer`, invalid CSV fails with exit 1 both with and without `--infer`.
	rok := invoke({"check", "--infer", "--schema", sch, cities}); defer run_out_destroy(&rok)
	testing.expect_value(t, rok.code, 0)

	rbad1 := invoke({"check", "--schema", sch, bad}); defer run_out_destroy(&rbad1)
	testing.expect_value(t, rbad1.code, 1)
	testing.expect(t, strings.contains(rbad1.stderr, "/0/population"), rbad1.stderr)

	rbad2 := invoke({"check", "--infer", "--schema", sch, bad}); defer run_out_destroy(&rbad2)
	testing.expect_value(t, rbad2.code, 1)
	testing.expect(t, strings.contains(rbad2.stderr, "/0/population"), rbad2.stderr)

	// Stdin `--from csv --infer` works identically.
	rstdin_ok := invoke_str({"check", "--from", "csv", "--infer", "--schema", sch}, "city,country,population\nOslo,NO,700000\n"); defer run_out_destroy(&rstdin_ok)
	testing.expect_value(t, rstdin_ok.code, 0)
	rstdin_bad := invoke_str({"check", "--from", "csv", "--infer", "--schema", sch}, "city,country,population\nOslo,NO,abc\n"); defer run_out_destroy(&rstdin_bad)
	testing.expect_value(t, rstdin_bad.code, 1)

	// `--no-header` with array-of-arrays schema.
	nh_sch := write_tmp_file(t, dir, "nh.schema.json", transmute([]u8)string(`{"type":"array","items":{"type":"array","prefixItems":[{"type":"string"},{"type":"integer"}]}}`)); defer delete(nh_sch)
	rnh_ok := invoke_str({"check", "--from", "csv", "--no-header", "--infer", "--schema", nh_sch}, "Oslo,700000\n"); defer run_out_destroy(&rnh_ok)
	testing.expect_value(t, rnh_ok.code, 0)
	rnh_bad := invoke_str({"check", "--from", "csv", "--no-header", "--infer", "--schema", nh_sch}, "Oslo,abc\n"); defer run_out_destroy(&rnh_bad)
	testing.expect_value(t, rnh_bad.code, 1)

	// Hand-written object schema rejects whole-table array CSV with exit 1.
	obj_sch := write_tmp_file(t, dir, "obj.schema.json", transmute([]u8)string(`{"type":"object","required":["city"]}`)); defer delete(obj_sch)
	robj := invoke({"check", "--schema", obj_sch, cities}); defer run_out_destroy(&robj)
	testing.expect_value(t, robj.code, 1)

	// TSV validation catches invalid cells too.
	rtsv_ok := invoke_str({"check", "--from", "tsv", "--infer", "--schema", sch}, "city\tcountry\tpopulation\nOslo\tNO\t700000\n"); defer run_out_destroy(&rtsv_ok)
	testing.expect_value(t, rtsv_ok.code, 0)
	rtsv_bad := invoke_str({"check", "--from", "tsv", "--infer", "--schema", sch}, "city\tcountry\tpopulation\nOslo\tNO\tabc\n"); defer run_out_destroy(&rtsv_bad)
	testing.expect_value(t, rtsv_bad.code, 1)
}

// Bug #2: `fmt --dups refuse` and `fmt --dups all` (and `check`) succeed on clean inputs and refuse duplicates cleanly.
@(test)
r6_bug2_fmt_check_dups_refuse_and_all :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	c_json := write_tmp_file(t, dir, "clean.json", transmute([]u8)string("{\"a\":1}\n")); defer delete(c_json)
	d_json := write_tmp_file(t, dir, "dups.json", transmute([]u8)string("{\"a\":1,\"a\":2}\n")); defer delete(d_json)
	c_yaml := write_tmp_file(t, dir, "clean.yaml", transmute([]u8)string("a: 1\n")); defer delete(c_yaml)
	d_yaml := write_tmp_file(t, dir, "dups.yaml", transmute([]u8)string("a: 1\na: 2\n")); defer delete(d_yaml)
	c_nd := write_tmp_file(t, dir, "clean.ndjson", transmute([]u8)string("{\"a\":1}\n{\"b\":2}\n")); defer delete(c_nd)
	d_nd := write_tmp_file(t, dir, "dups.ndjson", transmute([]u8)string("{\"a\":1,\"a\":2}\n{\"b\":2}\n")); defer delete(d_nd)

	for p in ([?]string{c_json, c_yaml, c_nd}) {
		for verb in ([?]string{"check", "fmt"}) {
			for mode in ([?]string{"refuse", "all"}) {
				r := invoke({verb, "--dups", mode, p}); defer run_out_destroy(&r)
				testing.expectf(t, r.code == 0, "%s --dups %s %s: code=%d stderr=%q", verb, mode, p, r.code, r.stderr)
			}
		}
	}
	for p in ([?]string{d_json, d_yaml, d_nd}) {
		for verb in ([?]string{"check", "fmt"}) {
			r := invoke({verb, "--dups", "refuse", p}); defer run_out_destroy(&r)
			testing.expectf(t, r.code == 5, "%s --dups refuse %s: code=%d stderr=%q", verb, p, r.code, r.stderr)
		}
		ra := invoke({"fmt", "--dups", "all", p}); defer run_out_destroy(&ra)
		testing.expectf(t, ra.code == 0, "fmt --dups all %s: code=%d stderr=%q", p, ra.code, ra.stderr)
	}
}

// Bug #3: `--seq` query mode matches RFC 7464 / jq-1.8.2 (warns + exits 0, or 4 under `-e`), while `check --seq` exits 5.
@(test)
r6_bug3_seq_query_vs_check :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	p := write_tmp_file(t, dir, "not-a-seq.json", transmute([]u8)string(`{"a":1}`)); defer delete(p)

	rq := invoke({"--seq", "-c", ".", p}); defer run_out_destroy(&rq)
	testing.expect_value(t, rq.code, 0)
	testing.expect(t, strings.contains(rq.stderr, "ignoring parse error"), rq.stderr)

	rqe := invoke({"--seq", "-e", "-c", ".", p}); defer run_out_destroy(&rqe)
	testing.expect_value(t, rqe.code, 4)

	rc := invoke({"--seq", "check", p}); defer run_out_destroy(&rc)
	testing.expect_value(t, rc.code, 5)
	testing.expect(t, strings.contains(rc.stderr, "parse error"), rc.stderr)
}

// Bug #4: `fmt --to csv` and `fmt --to tsv` transcode JSON arrays, NDJSON streams, YAML lists, and `--grow-header`.
@(test)
r6_bug4_fmt_to_csv_tsv :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	rows_json := write_tmp_file(t, dir, "rows.json", transmute([]u8)string(`[{"a":1,"b":"x"},{"a":2,"b":"y"}]`)); defer delete(rows_json)
	rows_nd := write_tmp_file(t, dir, "rows.ndjson", transmute([]u8)string("{\"a\":1,\"b\":\"x\"}\n{\"a\":2,\"b\":\"y\"}\n")); defer delete(rows_nd)

	rjc := invoke({"fmt", "--to", "csv", rows_json}); defer run_out_destroy(&rjc)
	testing.expect_value(t, rjc.code, 0)
	testing.expect_value(t, rjc.stdout, "a,b\n1,x\n2,y\n")

	rjt := invoke({"fmt", "--to", "tsv", rows_json}); defer run_out_destroy(&rjt)
	testing.expect_value(t, rjt.code, 0)
	testing.expect_value(t, rjt.stdout, "a\tb\n1\tx\n2\ty\n")

	rnc := invoke({"fmt", "--to", "csv", rows_nd}); defer run_out_destroy(&rnc)
	testing.expect_value(t, rnc.code, 0)
	testing.expect_value(t, rnc.stdout, "a,b\n1,x\n2,y\n")

	rnt := invoke({"fmt", "--to", "tsv", rows_nd}); defer run_out_destroy(&rnt)
	testing.expect_value(t, rnt.code, 0)
	testing.expect_value(t, rnt.stdout, "a\tb\n1\tx\n2\ty\n")

	// Array-of-arrays (JSON and NDJSON), YAML list of objects, empty array, and `--grow-header`.
	raa := invoke_str({"fmt", "--from", "json", "--to", "csv"}, `[[1,2],[3,4]]`); defer run_out_destroy(&raa)
	testing.expect_value(t, raa.code, 0)
	testing.expect_value(t, raa.stdout, "1,2\n3,4\n")

	rna := invoke_str({"fmt", "--from", "ndjson", "--to", "csv"}, "[1,2]\n[3,4]\n"); defer run_out_destroy(&rna)
	testing.expect_value(t, rna.code, 0)
	testing.expect_value(t, rna.stdout, "1,2\n3,4\n")

	ryc := invoke_str({"fmt", "--from", "yaml", "--to", "csv"}, "- a: 1\n  b: x\n- a: 2\n  b: y\n"); defer run_out_destroy(&ryc)
	testing.expect_value(t, ryc.code, 0)
	testing.expect_value(t, ryc.stdout, "a,b\n1,x\n2,y\n")

	rempty := invoke_str({"fmt", "--from", "json", "--to", "csv"}, `[]`); defer run_out_destroy(&rempty)
	testing.expect_value(t, rempty.code, 0)
	testing.expect_value(t, rempty.stdout, "")

	rgrow := invoke_str({"fmt", "--from", "ndjson", "--to", "csv", "--grow-header"}, "{\"a\":1}\n{\"a\":2,\"b\":\"y\"}\n"); defer run_out_destroy(&rgrow)
	testing.expect_value(t, rgrow.code, 0)
	testing.expect_value(t, rgrow.stdout, "a,b\n1,\n2,y\n")
}

// Bug #5, #7, #8, #9, #10: CSV help note, unindented default TOML fmt, strict Basic report, RFC 9457 Problem report, clean dropped-facts note.
@(test)
r6_bugs_5_7_8_9_10_ux_format_reports_facts :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// Bug #5: `--help` mentions CSV/TSV string default and `--infer`.
	rh := invoke({"--help"}); defer run_out_destroy(&rh)
	testing.expect_value(t, rh.code, 0)
	testing.expect(t, strings.contains(rh.stdout, "CSV/TSV cells are strings by default") && strings.contains(rh.stdout, "--infer"), rh.stdout)

	// Bug #7: TOML `fmt` does not indent table keys by default, while honoring explicit `--indent` / `--tab`.
	rt0 := invoke_str({"fmt", "--from", "toml"}, "[server]\nhost = \"a\"\nport = 8080\n"); defer run_out_destroy(&rt0)
	testing.expect_value(t, rt0.code, 0)
	testing.expect_value(t, rt0.stdout, "[server]\nhost = \"a\"\nport = 8080\n")

	rt2 := invoke_str({"fmt", "--from", "toml", "--indent", "2"}, "[server]\nhost = \"a\"\nport = 8080\n"); defer run_out_destroy(&rt2)
	testing.expect_value(t, rt2.code, 0)
	testing.expect_value(t, rt2.stdout, "[server]\n  host = \"a\"\n  port = 8080\n")

	rtt := invoke_str({"fmt", "--from", "toml", "--tab"}, "[server]\nhost = \"a\"\n"); defer run_out_destroy(&rtt)
	testing.expect_value(t, rtt.code, 0)
	testing.expect_value(t, rtt.stdout, "[server]\n\thost = \"a\"\n")

	// Bug #8: `--report basic` omits `"file"` on single-file/stdin input, includes `"file"` on multi-file input.
	sch := write_tmp_file(t, dir, "req.json", transmute([]u8)string(`{"type":"object","required":["a"]}`)); defer delete(sch)
	bad1 := write_tmp_file(t, dir, "bad1.json", transmute([]u8)string(`{"b":1}`)); defer delete(bad1)
	bad2 := write_tmp_file(t, dir, "bad2.json", transmute([]u8)string(`{"b":2}`)); defer delete(bad2)

	rb_single := invoke({"check", "--schema", sch, "--report", "basic", bad1}); defer run_out_destroy(&rb_single)
	testing.expect_value(t, rb_single.code, 1)
	testing.expect(t, !strings.contains(rb_single.stdout, `"file"`), rb_single.stdout)
	testing.expect(t, strings.has_prefix(rb_single.stdout, `{"valid":false,"errors":[`), rb_single.stdout)

	rb_multi := invoke({"check", "--schema", sch, "--report", "basic", bad1, bad2}); defer run_out_destroy(&rb_multi)
	testing.expect_value(t, rb_multi.code, 1)
	testing.expect(t, strings.contains(rb_multi.stdout, `"file":"`) && strings.contains(rb_multi.stdout, "bad1.json") && strings.contains(rb_multi.stdout, "bad2.json"), rb_multi.stdout)

	// Bug #9: `--report problem` emits complete RFC 9457 members (`type`, `title`, `status`, `detail`, `instance` when filename known, `errors`).
	rp_file := invoke({"check", "--schema", sch, "--report", "problem", bad1}); defer run_out_destroy(&rp_file)
	testing.expect_value(t, rp_file.code, 1)
	testing.expect(t, strings.contains(rp_file.stdout, `"type":"about:blank"`), rp_file.stdout)
	testing.expect(t, strings.contains(rp_file.stdout, `"title":"Invalid input"`), rp_file.stdout)
	testing.expect(t, strings.contains(rp_file.stdout, `"status":422`), rp_file.stdout)
	testing.expect(t, strings.contains(rp_file.stdout, `"detail":"1 validation error"`), rp_file.stdout)
	testing.expect(t, strings.contains(rp_file.stdout, `"instance":"`), rp_file.stdout)
	testing.expect(t, strings.contains(rp_file.stdout, `"errors":[`), rp_file.stdout)

	rp_stdin := invoke_str({"check", "--schema", sch, "--report", "problem"}, `{"b":1}`); defer run_out_destroy(&rp_stdin)
	testing.expect_value(t, rp_stdin.code, 1)
	testing.expect(t, strings.contains(rp_stdin.stdout, `"type":"about:blank"`) && strings.contains(rp_stdin.stdout, `"detail":"1 validation error"`), rp_stdin.stdout)
	testing.expect(t, !strings.contains(rp_stdin.stdout, `"instance"`), rp_stdin.stdout)

	// Bug #10: `fmt --facts` prints human-readable dropped fact names (no Odin `bit_set[...]`).
	rf := invoke_str({"fmt", "--from", "jsonc", "--to", "json", "--facts"}, "// hi\n{\"a\":1}\n"); defer run_out_destroy(&rf)
	testing.expect_value(t, rf.code, 0)
	testing.expect_value(t, rf.stderr, "stury: note (<stdin>): dropped comments\n")
	testing.expect(t, !strings.contains(rf.stderr, "bit_set"), rf.stderr)
}
