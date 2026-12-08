package cli_tests

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "stury:cli"
import "stury:testkit"

@(test)
regression_module_compile_error_no_uaf :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// Module not found must print compile error cleanly and exit 3 without UAF or invalid free.
	r := invoke({"-nc", "-L", dir, `import "nope" as n; 1`}); defer run_out_destroy(&r)
	testing.expect_value(t, r.code, 3)
	testing.expect_value(t, r.stdout, "")
	testing.expect(t, strings.contains(r.stderr, "nope"), r.stderr)

	// Missing include file as well.
	r2 := invoke({"-nc", "-L", dir, `include "missing"; .`}); defer run_out_destroy(&r2)
	testing.expect_value(t, r2.code, 3)
	testing.expect_value(t, r2.stdout, "")
	testing.expect(t, strings.contains(r2.stderr, "missing"), r2.stderr)
}

@(test)
regression_edit_csv_tsv_raw_slurp_seq :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// CSV per-row edit with quoting and embedded newlines.
	rc := invoke_str({"--from", "csv", "edit", `.a = "x\ny" | .b = "say \"hi\""`}, "a,b\n1,2\n3,4\n"); defer run_out_destroy(&rc)
	testing.expect_value(t, rc.code, 0)
	testing.expect_value(t, rc.stdout, "a,b\n\"x\ny\",\"say \"\"hi\"\"\"\n\"x\ny\",\"say \"\"hi\"\"\"\n")

	// CSV -s sort_by does not duplicate row 1.
	rcs := invoke_str({"--from", "csv", "-s", "edit", "sort_by(.b)"}, "a,b\n1,9\n2,5\n"); defer run_out_destroy(&rcs)
	testing.expect_value(t, rcs.code, 0)
	testing.expect_value(t, rcs.stdout, "a,b\n2,5\n1,9\n")

	// CSV array row output preserves header.
	rca := invoke_str({"--from", "csv", "edit", "[.b, .a]"}, "a,b\n1,2\n"); defer run_out_destroy(&rca)
	testing.expect_value(t, rca.code, 0)
	testing.expect_value(t, rca.stdout, "a,b\n2,1\n")

	// CSV edit with `input`.
	rci := invoke_str({"--from", "csv", "edit", ".b = input.b"}, "a,b\n1,2\n3,4\n"); defer run_out_destroy(&rci)
	testing.expect_value(t, rci.code, 0)
	testing.expect_value(t, rci.stdout, "a,b\n1,4\n")

	// TSV per-row edit.
	rt := invoke_str({"--from", "tsv", "edit", `.a = "abc"`}, "a\tb\n1\t2\n3\t4\n"); defer run_out_destroy(&rt)
	testing.expect_value(t, rt.code, 0)
	testing.expect_value(t, rt.stdout, "a\tb\nabc\t2\nabc\t4\n")

	// Raw-input `-R` edit (line-by-line, multi-output, and slurped).
	rr1 := invoke_str({"-R", "edit", `select(. != "y")`}, "x\ny\nz\n"); defer run_out_destroy(&rr1)
	testing.expect_value(t, rr1.code, 0)
	testing.expect_value(t, rr1.stdout, "x\nz\n")

	rr2 := invoke_str({"-R", "edit", `ascii_upcase, "more"`}, "x\ny\n"); defer run_out_destroy(&rr2)
	testing.expect_value(t, rr2.code, 0)
	testing.expect_value(t, rr2.stdout, "X\nmore\nY\nmore\n")

	rrs := invoke_str({"-R", "-s", "edit", "ascii_upcase"}, "x\ny\n"); defer run_out_destroy(&rrs)
	testing.expect_value(t, rrs.code, 0)
	testing.expect_value(t, rrs.stdout, "X\nY\n")

	// NDJSON `-s` edit and non-array refusal.
	rnds := invoke_str({"--from", "ndjson", "-s", "edit", "reverse"}, "{\"a\":1}\n{\"a\":2}\n{\"a\":3}\n"); defer run_out_destroy(&rnds)
	testing.expect_value(t, rnds.code, 0)
	testing.expect_value(t, rnds.stdout, "{\"a\":3}\n{\"a\":2}\n{\"a\":1}\n")

	rndbad := invoke_str({"--from", "ndjson", "-s", "edit", "1"}, "{\"a\":1}\n"); defer run_out_destroy(&rndbad)
	testing.expect_value(t, rndbad.code, 5)
	testing.expect(t, strings.contains(rndbad.stderr, "array of records"), rndbad.stderr)

	// `--seq` edit without doubled newlines or doubled RS bytes.
	rseq := invoke_str({"--seq", "edit", ".a += 10"}, "\x1e{\"a\":1}\n\x1e{\"a\":2}\n"); defer run_out_destroy(&rseq)
	testing.expect_value(t, rseq.code, 0)
	testing.expect_value(t, rseq.stdout, "\x1e{\"a\":11}\n\x1e{\"a\":12}\n")

	rseq2 := invoke_str({"--seq", "edit", "., {c: 1}"}, "\x1e{\"a\":1}\n"); defer run_out_destroy(&rseq2)
	testing.expect_value(t, rseq2.code, 0)
	testing.expect_value(t, rseq2.stdout, "\x1e{\"a\":1}\n\x1e{\"c\":1}\n")
}

@(test)
regression_stream_incremental_and_non_json :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Emits pre-error events incrementally before failing on invalid token.
	rs1 := invoke_str({"-c", "--stream", "."}, `[1,2,x]`); defer run_out_destroy(&rs1)
	testing.expect_value(t, rs1.code, 5)
	testing.expect_value(t, rs1.stdout, "[[0],1]\n[[1],2]\n")

	// `--stream-errors` reports error with exact path and exits 0.
	rs2 := invoke_str({"-c", "--stream-errors", "."}, `[1,x]`); defer run_out_destroy(&rs2)
	testing.expect_value(t, rs2.code, 0)
	testing.expect(t, strings.has_prefix(rs2.stdout, "[[0],1]\n[\""), rs2.stdout)
	testing.expect(t, strings.contains(rs2.stdout, ",[1]]\n"), rs2.stdout)

	// Preserves duplicate keys in `--stream`.
	rs3 := invoke_str({"-c", "--stream", "."}, `{"a":1,"a":2}`); defer run_out_destroy(&rs3)
	testing.expect_value(t, rs3.code, 0)
	testing.expect_value(t, rs3.stdout, "[[\"a\"],1]\n[[\"a\"],2]\n[[\"a\"]]\n")

	// `--stream` works on CSV and TOML inputs.
	rsc := invoke_str({"--from", "csv", "-c", "--stream", "."}, "a,b\n1,2\n"); defer run_out_destroy(&rsc)
	testing.expect_value(t, rsc.code, 0)
	testing.expect(t, strings.contains(rsc.stdout, `[["a"],"1"]`), rsc.stdout)

	rst := invoke_str({"--from", "toml", "-c", "--stream", "."}, "a = 1\n"); defer run_out_destroy(&rst)
	testing.expect_value(t, rst.code, 0)
	testing.expect(t, strings.contains(rst.stdout, `[["a"],1]`), rst.stdout)
}

@(test)
regression_multidoc_framing_and_one_doc_refusal :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// `check` accepts concatenated JSON and multi-doc YAML.
	rchk1 := invoke_str({"check"}, "1 2"); defer run_out_destroy(&rchk1)
	testing.expect_value(t, rchk1.code, 0)

	sch := write_tmp_file(t, dir, "s.json", transmute([]u8)string(`{"type":"object","required":["a"]}`)); defer delete(sch)
	ydoc := write_tmp_file(t, dir, "d.yaml", transmute([]u8)string("a: 1\n---\nb: 2\n")); defer delete(ydoc)
	rchk2 := invoke({"check", "--from", "yaml", "--schema", sch, ydoc}); defer run_out_destroy(&rchk2)
	testing.expect_value(t, rchk2.code, 1)

	// `fmt` formats multi-doc YAML and validates NDJSON per-record under `--schema`.
	yfmt := write_tmp_file(t, dir, "f.yaml", transmute([]u8)string("a: 1\n---\n- b\n")); defer delete(yfmt)
	rfmt := invoke({"fmt", "--from", "yaml", yfmt}); defer run_out_destroy(&rfmt)
	testing.expect_value(t, rfmt.code, 0)
	testing.expect_value(t, rfmt.stdout, "a: 1\n---\n- b\n")

	nd_bad := write_tmp_file(t, dir, "bad.ndjson", transmute([]u8)string("{\"a\":1}\n{\"b\":2}\n")); defer delete(nd_bad)
	rfmt_ip := invoke({"fmt", "--in-place", "--schema", sch, "--from", "ndjson", nd_bad}); defer run_out_destroy(&rfmt_ip)
	testing.expect_value(t, rfmt_ip.code, 1)

	// `diff` and `edit` handle multi-doc YAML.
	ya := write_tmp_file(t, dir, "a.yaml", transmute([]u8)string("a: 1\n---\nb: 2\n")); defer delete(ya)
	yb := write_tmp_file(t, dir, "b.yaml", transmute([]u8)string("a: 1\n---\nb: 3\n")); defer delete(yb)
	rdiff := invoke({"diff", "--from", "yaml", ya, yb}); defer run_out_destroy(&rdiff)
	testing.expect_value(t, rdiff.code, 1)
	testing.expect_value(t, rdiff.stdout, "~ .[1].b: 2 -> 3\n")

	redit := invoke_str({"edit", "--from", "yaml", ".a = 9"}, "a: 1\n---\na: 2\n"); defer run_out_destroy(&redit)
	testing.expect_value(t, redit.code, 0)
	testing.expect_value(t, redit.stdout, "a: 9\n---\na: 9\n")

	// `schema infer` handles concatenated JSON.
	rinf := invoke_str({"schema", "infer", "-c"}, "{\"a\":1}\n{\"a\":2.5}\n"); defer run_out_destroy(&rinf)
	testing.expect_value(t, rinf.code, 0)
	testing.expect(t, strings.contains(rinf.stdout, `"number"`), rinf.stdout)

	// `fmt --to toml|xml|html` refuses second document with exit 5.
	ja := write_tmp_file(t, dir, "a.json", transmute([]u8)string(`{"p":"x"}`)); defer delete(ja)
	jb := write_tmp_file(t, dir, "b.json", transmute([]u8)string(`{"p":"x"}`)); defer delete(jb)
	for fmt_name in ([3]string{"toml", "xml", "html"}) {
		r1 := invoke({"fmt", "--to", fmt_name, ja, jb}); defer run_out_destroy(&r1)
		testing.expect_value(t, r1.code, 5)
		testing.expect(t, strings.contains(r1.stderr, "writes one document"), r1.stderr)
	}
}

@(test)
regression_tty_check_each_j_quarantine_and_schema_refs :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// `stury check` on interactive tty exits 2 with check usage immediately.
	rtty := invoke({"check"}, nil, stdout_tty = true, stdin_tty = true); defer run_out_destroy(&rtty)
	testing.expect_value(t, rtty.code, 2)
	testing.expect_value(t, rtty.stdout, "")
	testing.expect(t, strings.contains(rtty.stderr, "stury check"), rtty.stderr)

	// `--each -j` prefixes filename on every emitted value.
	f1 := write_tmp_file(t, dir, "f1.json", transmute([]u8)string(`[{"a":"x"},{"a":"y"},{"a":"z"}]`)); defer delete(f1)
	f2 := write_tmp_file(t, dir, "f2.json", transmute([]u8)string(`[{"a":"w"}]`)); defer delete(f2)
	reach := invoke({"--each", "-j", ".[] | .a", f1, f2}); defer run_out_destroy(&reach)
	testing.expect_value(t, reach.code, 0)
	f1_lbl := strings.concatenate({f1, ":"}); defer delete(f1_lbl)
	f2_lbl := strings.concatenate({f2, ":"}); defer delete(f2_lbl)
	testing.expect_value(t, strings.count(reach.stdout, f1_lbl), 3)
	testing.expect_value(t, strings.count(reach.stdout, f2_lbl), 1)

	// `check --quarantine` emits passing records to stdout, writes bad/invalid to quarantine, and prints summary.
	sch := write_tmp_file(t, dir, "s.json", transmute([]u8)string(`{"type":"object","properties":{"a":{"type":"integer"}},"required":["a"]}`)); defer delete(sch)
	nd := write_tmp_file(t, dir, "r.ndjson", transmute([]u8)string("{\"a\":1}\n{bad}\n{\"a\":\"x\"}\n{\"a\":2}\n")); defer delete(nd)
	qp := join_path(t, dir, "q.ndjson"); defer delete(qp)
	rq := invoke({"check", "--quarantine", qp, "--schema", sch, "--from", "ndjson", nd}); defer run_out_destroy(&rq)
	testing.expect_value(t, rq.code, 5)
	testing.expect_value(t, rq.stdout, "{\"a\":1}\n{\"a\":2}\n")
	testing.expect(t, strings.contains(rq.stderr, "1 bad record skipped"), rq.stderr)
	qbytes, qerr := os.read_entire_file_from_path(qp, context.allocator)
	testing.expect(t, qerr == nil, "read quarantine file")
	defer delete(qbytes)
	qstr := string(qbytes)
	testing.expect(t, strings.contains(qstr, `"record":2`) && strings.contains(qstr, `"record":3`), qstr)

	// Relative `$ref` and `--schema-ref` resolution.
	sub_dir := join_path(t, dir, "sub"); defer delete(sub_dir)
	_ = os.make_directory(sub_dir)
	root_int := write_tmp_file(t, dir, "int.json", transmute([]u8)string(`{"type":"integer"}`)); defer delete(root_int)
	sub_int := write_tmp_file(t, sub_dir, "int.json", transmute([]u8)string(`{"type":"string"}`)); defer delete(sub_int)
	sub_rel := write_tmp_file(t, sub_dir, "rel.json", transmute([]u8)string(`{"$ref":"int.json"}`)); defer delete(sub_rel)
	sub_up := write_tmp_file(t, sub_dir, "up.json", transmute([]u8)string(`{"$ref":"../int.json"}`)); defer delete(sub_up)
	one := write_tmp_file(t, dir, "one.json", transmute([]u8)string("1")); defer delete(one)

	rref1 := invoke({"check", "--schema", sub_rel, one}); defer run_out_destroy(&rref1)
	testing.expect_value(t, rref1.code, 1) // sub/int.json requires string
	rref2 := invoke({"check", "--schema", sub_rel, "--schema-ref", dir, one}); defer run_out_destroy(&rref2)
	testing.expect_value(t, rref2.code, 1) // still resolves sub/int.json relative to sub/rel.json
	rref3 := invoke({"check", "--schema", sub_up, one}); defer run_out_destroy(&rref3)
	testing.expect_value(t, rref3.code, 2) // outside sub/ without --schema-ref
	rref4 := invoke({"check", "--schema", sub_up, "--schema-ref", dir, one}); defer run_out_destroy(&rref4)
	testing.expect_value(t, rref4.code, 0) // allowed under --schema-ref dir
}

@(test)
regression_jq_parity_errors_inputs_flags_and_format_details :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// A21: runtime error on record 1 continues to record 2 and exits 0.
	r21 := invoke_str({"-c", ".a"}, "[]\n{\"a\":1}\n"); defer run_out_destroy(&r21)
	testing.expect_value(t, r21.code, 0)
	testing.expect_value(t, r21.stdout, "1\n")
	testing.expect(t, len(r21.stderr) > 0, "stderr has error")

	// A22: `input` and `inputs` without `-n`.
	r22 := invoke_str({"-c", "[., input]"}, "1\n2\n3\n4\n"); defer run_out_destroy(&r22)
	testing.expect_value(t, r22.code, 0)
	testing.expect_value(t, r22.stdout, "[1,2]\n[3,4]\n")

	r22b := invoke_str({"-c", "[., inputs]"}, "1\n2\n3\n"); defer run_out_destroy(&r22b)
	testing.expect_value(t, r22b.code, 0)
	testing.expect_value(t, r22b.stdout, "[1,2,3]\n")

	// A24: `input_filename` under `-n` and `-s`.
	r24n := invoke({"-nc", "input_filename"}); defer run_out_destroy(&r24n)
	testing.expect_value(t, r24n.code, 0); testing.expect_value(t, r24n.stdout, "null\n")
	r24s := invoke_str({"-sc", "input_filename"}, "1\n2\n"); defer run_out_destroy(&r24s)
	testing.expect_value(t, r24s.code, 0); testing.expect_value(t, r24s.stdout, "\"<stdin>\"\n")

	// A25: `input_line_number` for multi-values-on-one-line.
	r25 := invoke_str({"-c", "input_line_number"}, "1 2\n3\n"); defer run_out_destroy(&r25)
	testing.expect_value(t, r25.code, 0); testing.expect_value(t, r25.stdout, "1\n1\n2\n")

	// A31: `$__prog_args` rejected, `--arg JQ_BUILD_CONFIGURATION` honored, `-M -C` / `-C -r` precedence.
	rpa := invoke({"-nc", "$__prog_args"}); defer run_out_destroy(&rpa)
	testing.expect_value(t, rpa.code, 3)

	rbuild := invoke({"-nc", "--arg", "JQ_BUILD_CONFIGURATION", "custom", "$JQ_BUILD_CONFIGURATION"}); defer run_out_destroy(&rbuild)
	testing.expect_value(t, rbuild.code, 0); testing.expect_value(t, rbuild.stdout, "\"custom\"\n")

	rmc := invoke_str({"-M", "-C", "-c", "."}, "1\n"); defer run_out_destroy(&rmc)
	testing.expect_value(t, rmc.code, 0); testing.expect_value(t, rmc.stdout, "1\n")

	rcr := invoke_str({"-C", "-r", "."}, "1\n"); defer run_out_destroy(&rcr)
	testing.expect_value(t, rcr.code, 0); testing.expect(t, strings.contains(rcr.stdout, "\x1b["), rcr.stdout)

	// A35: multi-file mid-stream BOM rejected.
	b1 := write_tmp_file(t, dir, "b1.json", transmute([]u8)string("1\n")); defer delete(b1)
	b2 := write_tmp_file(t, dir, "b2.json", transmute([]u8)string("\xef\xbb\xbf2\n")); defer delete(b2)
	rbom := invoke({"-c", ".", b1, b2}); defer run_out_destroy(&rbom)
	testing.expect_value(t, rbom.code, 5)
	testing.expect_value(t, rbom.stdout, "1\n")

	// A37: `fmt --indent 0`, `schema sample --from yaml` / `--to yaml --count 2`, `--to yaml .[]`,
	// `check --report problem` (`file` + `pointer`), `check --seq --report basic`, YAML->JSONC comments.
	ri0 := invoke_str({"fmt", "--indent", "0"}, `[1,{"a":[]}]`); defer run_out_destroy(&ri0)
	testing.expect_value(t, ri0.code, 0)
	testing.expect_value(t, ri0.stdout, "[\n1,\n{\n\"a\": []\n}\n]\n")

	ysch := write_tmp_file(t, dir, "s.txt", transmute([]u8)string("type: object\nproperties:\n  a: {type: integer, minimum: 1}\nrequired: [a]\n")); defer delete(ysch)
	rsamp1 := invoke({"schema", "sample", "--seed", "1", "--from", "yaml", "-c", ysch}); defer run_out_destroy(&rsamp1)
	testing.expect_value(t, rsamp1.code, 0)
	testing.expect(t, strings.contains(rsamp1.stdout, `"a":`), rsamp1.stdout)

	rsamp2 := invoke({"schema", "sample", "--seed", "1", "--count", "2", "--from", "yaml", "--to", "yaml", ysch}); defer run_out_destroy(&rsamp2)
	testing.expect_value(t, rsamp2.code, 0)
	testing.expect(t, strings.contains(rsamp2.stdout, "\n---\n"), rsamp2.stdout)

	ryout := invoke_str({"--to", "yaml", ".[]"}, `[{"a":1},[2],"s",null]`); defer run_out_destroy(&ryout)
	testing.expect_value(t, ryout.code, 0)
	testing.expect_value(t, ryout.stdout, "a: 1\n---\n- 2\n---\ns\n---\nnull\n")

	jsch := write_tmp_file(t, dir, "req.json", transmute([]u8)string(`{"type":"object","properties":{"name":{"type":"string"}},"required":["name"]}`)); defer delete(jsch)
	jbad := write_tmp_file(t, dir, "bad.json", transmute([]u8)string(`{"n":1}`)); defer delete(jbad)
	rprob := invoke({"check", "--schema", jsch, "--report", "problem", jbad}); defer run_out_destroy(&rprob)
	testing.expect_value(t, rprob.code, 1)
	testing.expect(t, strings.contains(rprob.stdout, `"file":`) && strings.contains(rprob.stdout, `"pointer":"/name"`), rprob.stdout)

	rseqb := invoke_str({"check", "--seq", "--schema", jsch, "--report", "basic"}, ""); defer run_out_destroy(&rseqb)
	testing.expect_value(t, rseqb.code, 0)
	testing.expect_value(t, rseqb.stdout, "{\"valid\":true}\n")

	rcmt := invoke_str({"--from", "yaml", "--to", "jsonc", "."}, "# keep me\na: 1\n"); defer run_out_destroy(&rcmt)
	testing.expect_value(t, rcmt.code, 0)
	testing.expect(t, strings.contains(rcmt.stdout, "// keep me"), rcmt.stdout)

	// A13: OS error formatting never yields "Unknown" for standard errors.
	testing.expect_value(t, cli.format_os_error(.Broken_Pipe), "Broken pipe")
	testing.expect_value(t, cli.format_os_error(.Invalid_File), "Bad file descriptor")

	// Numeric_Pred from AST works with `-f`, comments, and quoted CSV column keys (`.["unit price"]`).
	csv_path := write_tmp_file(t, dir, "prices.csv", transmute([]u8)string("name,unit price\napple,1.5\nsteak,25.0\nbread,4.0\n"))
	defer delete(csv_path)
	jq_path := write_tmp_file(t, dir, "filter.jq", transmute([]u8)string("# filter from file\nselect(.[\"unit price\"] | tonumber >= 4)\n"))
	defer delete(jq_path)
	rnum := invoke({"-c", "-f", jq_path, csv_path})
	defer run_out_destroy(&rnum)
	testing.expect_value(t, rnum.code, 0)
	testing.expect_value(t, rnum.stdout, "{\"name\":\"steak\",\"unit price\":\"25.0\"}\n{\"name\":\"bread\",\"unit price\":\"4.0\"}\n")

	rnum_csv := invoke({"--to", "csv", "-f", jq_path, csv_path})
	defer run_out_destroy(&rnum_csv)
	testing.expect_value(t, rnum_csv.code, 0)
	testing.expect_value(t, rnum_csv.stdout, "name,unit price\nsteak,25.0\nbread,4.0\n")

	// Shadowed `def tonumber` must NOT hijack the numeric fast path.
	rshad := invoke({"-c", `def tonumber: 999; select(.["unit price"] | tonumber >= 4)`, csv_path})
	defer run_out_destroy(&rshad)
	testing.expect_value(t, rshad.code, 0)
	testing.expect_value(t, rshad.stdout, "{\"name\":\"apple\",\"unit price\":\"1.5\"}\n{\"name\":\"steak\",\"unit price\":\"25.0\"}\n{\"name\":\"bread\",\"unit price\":\"4.0\"}\n")
}

@(test)
cli_update_preserves_spelling_style :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t)
	defer {
		os.remove_all(dir)
		delete(dir)
	}

	// 1. YAML: `edit` and query `--to yaml` both keep quote, block-scalar, radix, and flow styles; `.@style` reflects inheritance.
	yfile := write_tmp_file(t, dir, "styles.yaml", transmute([]u8)string(
		"sq: 'hello'\n" +
		"dq: \"world\"\n" +
		"lit: |-\n  one\n  two\n" +
		"lit1: |-\n  solo\n" +
		"fld1: >-\n  fold\n" +
		"hex: 0x10\n" +
		"oct: 0o10\n" +
		"arr: [1, 2]\n",
	))
	defer delete(yfile)

	yexpr := `.sq |= . + "!" | .dq |= . + "!" | .lit |= . + "!" | .lit1 |= . + "!" | .fld1 |= . + "!" | .hex |= . + 1 | .oct |= . + 1 | .arr[0] |= . + 1`
	ywant :=
		"sq: 'hello!'\n" +
		"dq: \"world!\"\n" +
		"lit: |-\n  one\n  two!\n" +
		"lit1: |-\n  solo!\n" +
		"fld1: >-\n  fold!\n" +
		"hex: 0x11\n" +
		"oct: 0o11\n" +
		"arr: [2, 2]\n"

	ry_edit := invoke({"edit", yexpr, yfile})
	defer run_out_destroy(&ry_edit)
	testing.expect_value(t, ry_edit.code, 0)
	testing.expect_value(t, ry_edit.stdout, ywant)

	ry_query := invoke({"--to", "yaml", yexpr, yfile})
	defer run_out_destroy(&ry_query)
	testing.expect_value(t, ry_query.code, 0)
	testing.expect_value(t, ry_query.stdout, ywant)

	// `.@style` on an updated value reads the inherited style; `.@style = null` clears it in both `edit` and `--to yaml`.
	ry_st := invoke({"-c", `(.sq |= . + "!") | [.sq.@style, .hex.@style]`, yfile})
	defer run_out_destroy(&ry_st)
	testing.expect_value(t, ry_st.code, 0)
	testing.expect_value(t, ry_st.stdout, "[\"single\",\"hex\"]\n")

	ry_clr_edit := invoke({"edit", `.sq |= . + "!" | .sq.@style = null | .hex |= . + 1 | .hex.@style = null`, yfile})
	defer run_out_destroy(&ry_clr_edit)
	testing.expect_value(t, ry_clr_edit.code, 0)
	testing.expect(t, strings.contains(ry_clr_edit.stdout, "sq: hello!\n"), ry_clr_edit.stdout)
	testing.expect(t, strings.contains(ry_clr_edit.stdout, "hex: 17\n"), ry_clr_edit.stdout)

	ry_clr_q := invoke({"--to", "yaml", `.sq |= . + "!" | .sq.@style = null | .hex |= . + 1 | .hex.@style = null`, yfile})
	defer run_out_destroy(&ry_clr_q)
	testing.expect_value(t, ry_clr_q.code, 0)
	testing.expect(t, strings.contains(ry_clr_q.stdout, "sq: hello!\n"), ry_clr_q.stdout)
	testing.expect(t, strings.contains(ry_clr_q.stdout, "hex: 17\n"), ry_clr_q.stdout)

	// Incompatible updates fall back cleanly without errors.
	ry_fb_edit := invoke({"edit", `.sq |= 42 | .hex |= -5 | .lit1 |= "a\u0001b"`, yfile})
	defer run_out_destroy(&ry_fb_edit)
	testing.expect_value(t, ry_fb_edit.code, 0)
	testing.expect(t, strings.contains(ry_fb_edit.stdout, "sq: 42\n"), ry_fb_edit.stdout)
	testing.expect(t, strings.contains(ry_fb_edit.stdout, "hex: -5\n"), ry_fb_edit.stdout)
	testing.expect(t, strings.contains(ry_fb_edit.stdout, "lit1: \"a\\x01b\"\n"), ry_fb_edit.stdout)

	ry_fb_q := invoke({"--to", "yaml", `.sq |= 42 | .hex |= -5 | .lit1 |= "a\u0001b"`, yfile})
	defer run_out_destroy(&ry_fb_q)
	testing.expect_value(t, ry_fb_q.code, 0)
	testing.expect(t, strings.contains(ry_fb_q.stdout, "sq: 42\n"), ry_fb_q.stdout)
	testing.expect(t, strings.contains(ry_fb_q.stdout, "hex: -5\n"), ry_fb_q.stdout)
	testing.expect(t, strings.contains(ry_fb_q.stdout, "lit1: \"a\\x01b\"\n"), ry_fb_q.stdout)

	// 2. TOML: `edit` and query `--to toml` both keep literal, multiline, and hex/octal/binary styles.
	tfile := write_tmp_file(t, dir, "styles.toml", transmute([]u8)string(
		"lit = 'hello'\n" +
		"mlit = '''\nline1\n'''\n" +
		"mbas = \"\"\"\nalpha\n\"\"\"\n" +
		"hex = 0xff\n" +
		"oct = 0o77\n" +
		"bin = 0b101\n",
	))
	defer delete(tfile)

	texpr := `.lit |= . + "!" | .mlit |= . + "line2" | .mbas |= . + "beta" | .hex |= . + 1 | .oct |= . + 1 | .bin |= . + 1`
	twant :=
		"lit = 'hello!'\n" +
		"mlit = '''\nline1\nline2'''\n" +
		"mbas = \"\"\"\nalpha\nbeta\"\"\"\n" +
		"hex = 0x100\n" +
		"oct = 0o100\n" +
		"bin = 0b110\n"

	rt_edit := invoke({"edit", texpr, tfile})
	defer run_out_destroy(&rt_edit)
	testing.expect_value(t, rt_edit.code, 0)
	testing.expect_value(t, rt_edit.stdout, twant)

	rt_query := invoke({"--to", "toml", texpr, tfile})
	defer run_out_destroy(&rt_query)
	testing.expect_value(t, rt_query.code, 0)
	testing.expect_value(t, rt_query.stdout, twant)

	// TOML incompatible fallbacks (`'` in literal string, negative int on hex).
	rt_fb := invoke({"edit", `.lit |= "it's" | .hex |= -5`, tfile})
	defer run_out_destroy(&rt_fb)
	testing.expect_value(t, rt_fb.code, 0)
	testing.expect(t, strings.contains(rt_fb.stdout, "lit = \"it's\"\n"), rt_fb.stdout)
	testing.expect(t, strings.contains(rt_fb.stdout, "hex = -5\n"), rt_fb.stdout)

	// 3. JSON5: `edit` keeps single quotes and hex ints (including hex + inline comment override).
	j5file := write_tmp_file(t, dir, "styles.json5", transmute([]u8)string("{a: 'hello', h: 0x10}\n"))
	defer delete(j5file)

	rj5 := invoke({"edit", `.a |= . + "!" | .h |= . + 1`, j5file})
	defer run_out_destroy(&rj5)
	testing.expect_value(t, rj5.code, 0)
	testing.expect_value(t, rj5.stdout, "{a: 'hello!', h: 0x11}\n")

	j5ml := write_tmp_file(t, dir, "styles_ml.json5", transmute([]u8)string("{\n  h: 0x10\n}\n"))
	defer delete(j5ml)
	rj5c := invoke({"edit", `.h |= . + 1 | .h.@comment_inline = "note"`, j5ml})
	defer run_out_destroy(&rj5c)
	testing.expect_value(t, rj5c.code, 0)
	testing.expect_value(t, rj5c.stdout, "{\n  h: 0x11 // note\n}\n")

	// 4. Whole `.Flow` YAML array replacement keeps flow style in `--to yaml`.
	ry_flow := invoke({"--to", "yaml", `.arr = [3, 4]`, yfile})
	defer run_out_destroy(&ry_flow)
	testing.expect_value(t, ry_flow.code, 0)
	testing.expect(t, strings.contains(ry_flow.stdout, "arr: [3, 4]\n"), ry_flow.stdout)
}

@(test)
explain_route_and_budget_message_accuracy :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Pretty output blocks projection_direct: `--explain` must report the real non-direct route (not projection_direct).
	{
		r := invoke_str({"--explain", "--from", "ndjson", `{a: .x}`}, "{\"x\":1}\n{\"x\":2}\n")
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, !strings.contains(r.stderr, "route: projection_direct"), r.stderr)
		testing.expect(t, strings.contains(r.stderr, "route: records_serial") || strings.contains(r.stderr, "route: records_parallel"), r.stderr)
	}
	// 2. `--to yaml` with projection query stays serial (never `records_parallel`).
	{
		big := strings.builder_make()
		defer strings.builder_destroy(&big)
		for _ in 0 ..< 4000 {
			strings.write_string(&big, "{\"x\":1}\n")
		}
		r := invoke_str({"--explain", "--threads", "4", "--from", "ndjson", "--to", "yaml", `{a: .x}`}, strings.to_string(big))
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stderr, "route: records_serial"), r.stderr)
		testing.expect(t, !strings.contains(r.stderr, "route: records_parallel"), r.stderr)
	}
	// 3. CSV with `--dups all` routes to `.Whole` (never `records_serial`), even for projection queries.
	{
		r := invoke_str({"--explain", "--from", "csv", "--dups", "all", "-c", `.`}, "x,x\n1,2\n")
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stderr, "route: whole"), r.stderr)

		rp := invoke_str({"--explain", "--from", "csv", "--dups", "all", `{a: .x}`}, "x,x\n1,2\n")
		defer run_out_destroy(&rp)
		testing.expect(t, strings.contains(rp.stderr, "route: whole"), rp.stderr)
		testing.expect(t, !strings.contains(rp.stderr, "route: records_serial"), rp.stderr)
	}
	// 4. Budget exceeded messages match `tape.error_message`.
	{
		r := invoke_str({"--max-depth", "2", "."}, `[[[1]]]`)
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		testing.expect(t, strings.contains(r.stderr, "Exceeds the depth limit"), r.stderr)
	}
	// 5. Compact (`-c`) query on multi-item CBOR and MessagePack sequences emits every item.
	{
		cbor_two := [?]u8{0xA1, 0x61, 'a', 0x01, 0xA1, 0x61, 'a', 0x02}
		rc := invoke_str({"--from", "cbor", "-c", ".a"}, string(cbor_two[:]))
		defer run_out_destroy(&rc)
		testing.expect_value(t, rc.code, 0)
		testing.expect_value(t, rc.stdout, "1\n2\n")

		mp_two := [?]u8{0x81, 0xA1, 'a', 0x01, 0x81, 0xA1, 'a', 0x02}
		rm := invoke_str({"--from", "msgpack", "-c", ".a"}, string(mp_two[:]))
		defer run_out_destroy(&rm)
		testing.expect_value(t, rm.code, 0)
		testing.expect_value(t, rm.stdout, "1\n2\n")
	}
	// 6. `schema infer` handles concatenated JSONC input.
	{
		r := invoke_str({"schema", "infer", "--from", "jsonc", "-c"}, "// first\n{\"a\":1}\n// second\n{\"a\":2,\"b\":\"x\"}\n")
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stdout, `"a"`) && strings.contains(r.stdout, `"b"`), r.stdout)
	}
	// 7. Concatenated framing parse failure with zero emitted values does not replay side effects.
	{
		r := invoke_str({"debug | empty"}, "{\"a\":1}\nINVALID")
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		testing.expect_value(t, r.stdout, "")
		testing.expect_value(t, strings.count(r.stderr, `["DEBUG:",{"a":1}]`), 1)
	}
}

@(test)
dsv_direct_projection_fallback_matches_ndjson :: proc(t: ^testing.T) {
	testkit.deadline(t)

	td := make_tmp_dir(t)
	defer drop_tmp_dir(td)

	csv_path := write_tmp_file(t, td, "m.csv", transmute([]u8)string("a,b\n,1\n5,2\n,3\n"))
	defer delete(csv_path)
	tsv_path := write_tmp_file(t, td, "m.tsv", transmute([]u8)string("a\tb\n\t1\n5\t2\n\t3\n"))
	defer delete(tsv_path)
	nd_path := write_tmp_file(t, td, "m.ndjson", transmute([]u8)string("{\"a\":null,\"b\":1}\n{\"a\":5,\"b\":2}\n{\"a\":null,\"b\":3}\n"))
	defer delete(nd_path)

	// 1. `-c --infer '.a.x' m.csv` matches NDJSON/jq 1.8.2: emits null, real error at line 3, null, exit 0.
	{
		r_nd := invoke({"-c", ".a.x", nd_path})
		defer run_out_destroy(&r_nd)
		testing.expect_value(t, r_nd.code, 0)
		testing.expect_value(t, r_nd.stdout, "null\nnull\n")
		testing.expect(t, strings.contains(r_nd.stderr, `Cannot index number with string ("x")`), r_nd.stderr)

		r_csv := invoke({"-c", "--infer", ".a.x", csv_path})
		defer run_out_destroy(&r_csv)
		testing.expect_value(t, r_csv.code, 0)
		testing.expect_value(t, r_csv.stdout, "null\nnull\n")
		testing.expect(t, strings.contains(r_csv.stderr, `Cannot index number with string ("x")`), r_csv.stderr)
		testing.expect(t, strings.contains(r_csv.stderr, ":3):"), r_csv.stderr)
		testing.expect(t, !strings.contains(r_csv.stderr, "execution failed"), r_csv.stderr)

		r_tsv := invoke({"-c", "--infer", ".a.x", tsv_path})
		defer run_out_destroy(&r_tsv)
		testing.expect_value(t, r_tsv.code, 0)
		testing.expect_value(t, r_tsv.stdout, "null\nnull\n")
		testing.expect(t, strings.contains(r_tsv.stderr, `Cannot index number with string ("x")`), r_tsv.stderr)
		testing.expect(t, strings.contains(r_tsv.stderr, ":3):"), r_tsv.stderr)
	}

	// 2. Without `--infer`, direct route emits real per-row errors with line numbers (never generic `execution failed`).
	{
		r_m := invoke({"-c", ".a.x", csv_path})
		defer run_out_destroy(&r_m)
		testing.expect_value(t, r_m.code, 0)
		testing.expect_value(t, r_m.stdout, "null\nnull\n")
		testing.expect(t, strings.contains(r_m.stderr, `Cannot index string with string ("x")`), r_m.stderr)
		testing.expect(t, strings.contains(r_m.stderr, ":3):"), r_m.stderr)
		testing.expect(t, !strings.contains(r_m.stderr, "execution failed"), r_m.stderr)

		all_str_path := write_tmp_file(t, td, "s.csv", transmute([]u8)string("a,b\nx,1\ny,2\nz,3\n"))
		defer delete(all_str_path)
		r := invoke({"-c", ".a.x", all_str_path})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		testing.expect_value(t, r.stdout, "")
		testing.expect_value(t, strings.count(r.stderr, `Cannot index string with string ("x")`), 3)
		testing.expect(t, strings.contains(r.stderr, ":2):"), r.stderr)
		testing.expect(t, strings.contains(r.stderr, ":3):"), r.stderr)
		testing.expect(t, strings.contains(r.stderr, ":4):"), r.stderr)
		testing.expect(t, !strings.contains(r.stderr, "execution failed"), r.stderr)
	}

	// 3. `--sql 'select a.x from input'` matches NDJSON (3 rows, exit 0) on CSV and TSV, with and without `--infer`.
	{
		r_nd := invoke({"-c", "--sql", "select a.x from input", nd_path})
		defer run_out_destroy(&r_nd)
		testing.expect_value(t, r_nd.code, 0)

		for args in ([?][]string{
			{"-c", "--infer", "--sql", "select a.x from input", csv_path},
			{"-c", "--sql", "select a.x from input", csv_path},
			{"-c", "--infer", "--sql", "select a.x from input", tsv_path},
			{"-c", "--sql", "select a.x from input", tsv_path},
		}) {
			r := invoke(args)
			defer run_out_destroy(&r)
			testing.expect_value(t, r.code, r_nd.code)
			testing.expect_value(t, r.stdout, r_nd.stdout)
			testing.expect_value(t, r.stderr, "")
		}
	}

	// 4. `--jsonpath '$.a.x'` matches NDJSON (empty result, exit 0) on CSV and TSV, with and without `--infer`.
	{
		r_nd := invoke({"-c", "--jsonpath", "$.a.x", nd_path})
		defer run_out_destroy(&r_nd)
		testing.expect_value(t, r_nd.code, 0)

		for args in ([?][]string{
			{"-c", "--infer", "--jsonpath", "$.a.x", csv_path},
			{"-c", "--jsonpath", "$.a.x", csv_path},
			{"-c", "--infer", "--jsonpath", "$.a.x", tsv_path},
			{"-c", "--jsonpath", "$.a.x", tsv_path},
		}) {
			r := invoke(args)
			defer run_out_destroy(&r)
			testing.expect_value(t, r.code, r_nd.code)
			testing.expect_value(t, r.stdout, r_nd.stdout)
			testing.expect_value(t, r.stderr, "")
		}
	}

	// 5. Large CSV with `--threads 2` and a middle error row reports the exact line and keeps all trailing rows.
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "a,b,pad\n")
		for i in 0 ..< 6000 {
			if i == 3000 {
				fmt.sbprintf(&sb, "5,%d,xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\n", i)
			} else {
				fmt.sbprintf(&sb, ",%d,xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\n", i)
			}
		}
		big_path := write_tmp_file(t, td, "big.csv", transmute([]u8)strings.to_string(sb))
		defer delete(big_path)

		r := invoke({"-c", "--threads", "2", "--infer", ".a.x", big_path})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, strings.count(r.stdout, "null\n"), 5999)
		testing.expect(t, strings.contains(r.stderr, `Cannot index number with string ("x")`), r.stderr)
		testing.expect(t, strings.contains(r.stderr, ":3002):"), r.stderr)
	}
}

@(test)
cli_audit_regressions_redact_file_refs_diff_stdin_and_wide_edit :: proc(t: ^testing.T) {
	testkit.deadline(t)
	td := make_tmp_dir(t)
	defer {
		os.remove_all(td)
		delete(td)
	}

	// 1. `--redact` fails closed on malformed records and budget failures in `--quarantine`.
	{
		sc_path := write_tmp_file(t, td, "s.json", transmute([]u8)string(`{"type":"object","required":["id"],"properties":{"id":{"type":"integer"}}}`))
		defer delete(sc_path)
		q_path := strings.concatenate({td, "/bad.jsonl"})
		defer delete(q_path)
		inp := "{\"secret\":\"TOP_SECRET\", broken\n"
		r := invoke({"check", "--schema", sc_path, "--from", "ndjson", "--skip-bad", "--redact", "/secret", "--quarantine", q_path}, transmute([]u8)inp)
		defer run_out_destroy(&r)
		qbytes, qerr := os.read_entire_file(q_path, context.allocator)
		testing.expect(t, qerr == nil)
		defer delete(qbytes)
		testing.expect(t, !strings.contains(string(qbytes), "TOP_SECRET"), string(qbytes))
		testing.expect(t, strings.contains(string(qbytes), "[REDACTED: unable to redact record]"), string(qbytes))
	}

	// 2. `--no-file-refs` disables SQL quoted file URI loading (direct SQL and jq `~sql(...)`).
	{
		r1 := invoke({"--sql", "--no-file-refs", "SELECT a FROM 'u.json'"}, transmute([]u8)string(`[]`))
		defer run_out_destroy(&r1)
		testing.expect_value(t, r1.code, 2)
		testing.expect(t, strings.contains(r1.stderr, "--no-file-refs"), r1.stderr)

		r2 := invoke({"--no-file-refs", `~sql("SELECT a FROM 'u.json'")`}, transmute([]u8)string(`[]`))
		defer run_out_destroy(&r2)
		testing.expect_value(t, r2.code, 2)
		testing.expect(t, strings.contains(r2.stderr, "--no-file-refs"), r2.stderr)
	}

	// 3. `stury diff --old-schema <schema> -` works on stdin without reading stdin twice.
	{
		sc_path := write_tmp_file(t, td, "old.schema.json", transmute([]u8)string(`{"type":"object","properties":{"a":{"type":"integer"}}}`))
		defer delete(sc_path)
		r := invoke({"diff", "--old-schema", sc_path, "-"}, transmute([]u8)string(`{"a":1,"extra":2}`))
		defer run_out_destroy(&r)
		testing.expect(t, r.code == 0 || r.code == 1, r.stderr)
		testing.expect(t, !strings.contains(r.stderr, "No JSON text"), r.stderr)
	}

	// 4. `stury edit` preserves wide integers and high-precision decimals when materializing sibling containers.
	{
		in_json := `{"obj":{"wide":123456789012345678901234567890,"dec":0.123456789012345678901234567890,"x":1}}`
		r := invoke({"edit", `.copy = .obj`, "-"}, transmute([]u8)in_json)
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.count(r.stdout, `"wide":123456789012345678901234567890`) == 2, r.stdout)
		testing.expect(t, strings.count(r.stdout, `"dec":0.123456789012345678901234567890`) == 2, r.stdout)
	}
}

@(test)
review_fixes_2026_12_07_regressions :: proc(t: ^testing.T) {
	testkit.deadline(t)
	td := make_tmp_dir(t)
	defer drop_tmp_dir(td)

	// 1. YAML flow-mapping replacement preserves inserted keys.
	{
		yf := write_tmp_file(t, td, "flow.yaml", transmute([]u8)string("a: {b: 1}\n"))
		defer delete(yf)
		r := invoke({"edit", `.a = {c: 1, d: 2}`, yf})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "a: {c: 1, d: 2}\n")
	}

	// 2. `edit -s` and `--from yaml --to yaml` on multi-doc YAML do not duplicate `---`.
	{
		mf := write_tmp_file(t, td, "multi.yaml", transmute([]u8)string("---\na: 1\n---\nb: 2\n"))
		defer delete(mf)
		r1 := invoke({"edit", "-s", ".", mf})
		defer run_out_destroy(&r1)
		testing.expect_value(t, r1.code, 0)
		testing.expect_value(t, r1.stdout, "---\na: 1\n---\nb: 2\n")

		r2 := invoke({"--from", "yaml", "--to", "yaml", ".", mf})
		defer run_out_destroy(&r2)
		testing.expect_value(t, r2.code, 0)
		testing.expect_value(t, r2.stdout, "---\na: 1\n---\nb: 2\n")
	}

	// 3. `diff --key nope` exits 2 on both identical and differing array inputs.
	{
		f1 := write_tmp_file(t, td, "d1.json", transmute([]u8)string(`[{"id":1}]`))
		f2 := write_tmp_file(t, td, "d2.json", transmute([]u8)string(`[{"id":1}]`))
		f3 := write_tmp_file(t, td, "d3.json", transmute([]u8)string(`[{"id":2}]`))
		defer { delete(f1); delete(f2); delete(f3) }

		r_same := invoke({"diff", "--key", "nope", f1, f2})
		defer run_out_destroy(&r_same)
		testing.expect_value(t, r_same.code, 2)
		testing.expect(t, strings.contains(r_same.stderr, "matched no array element"), r_same.stderr)

		r_diff := invoke({"diff", "--key", "nope", f1, f3})
		defer run_out_destroy(&r_diff)
		testing.expect_value(t, r_diff.code, 2)
		testing.expect(t, strings.contains(r_diff.stderr, "matched no array element"), r_diff.stderr)
	}

	// 4. `-f -` reads filter from stdin and refuses stdin conflict.
	{
		df := write_tmp_file(t, td, "data.json", transmute([]u8)string(`{"x":41}`))
		defer delete(df)
		r_ok := invoke_str({"-f", "-", df}, ".x + 1\n")
		defer run_out_destroy(&r_ok)
		testing.expect_value(t, r_ok.code, 0)
		testing.expect_value(t, r_ok.stdout, "42\n")

		r_null := invoke_str({"-n", "-f", "-"}, "2 + 3\n")
		defer run_out_destroy(&r_null)
		testing.expect_value(t, r_null.code, 0)
		testing.expect_value(t, r_null.stdout, "5\n")

		r_bad := invoke_str({"-f", "-"}, ".\n")
		defer run_out_destroy(&r_bad)
		testing.expect_value(t, r_bad.code, 2)
	}

	// 5. `--to xlsx` with nested column reports nested-cell error with pointer (while `--to parquet` now supports nested columns).
	{
		r := invoke_str({"--to", "xlsx", "."}, `[{"id":1,"tags":[1,2]}]`)
		defer run_out_destroy(&r)
		testing.expect(t, r.code != 0, "nested xlsx write must fail")
		testing.expect(t, strings.contains(r.stderr, "nested array or object cannot be spelled as a table cell"), r.stderr)
		testing.expect(t, strings.contains(r.stderr, "/0/tags"), r.stderr)

		rpq := invoke_str({"--to", "parquet", "."}, `[{"id":1,"tags":[1,2]}]`)
		defer run_out_destroy(&rpq)
		testing.expect_value(t, rpq.code, 0)
		testing.expect(t, len(rpq.stdout) >= 12 && rpq.stdout[:4] == "PAR1", "nested parquet should emit PAR1")
	}

	// 6. `--dups all` deduplicates consistently across JSON and `--to yaml` query output (while `fmt` keeps all keys).
	{
		rj := invoke_str({"--dups", "all", "-c", "."}, `{"a":1,"a":2}`)
		ry := invoke_str({"--dups", "all", "--to", "yaml", "."}, `{"a":1,"a":2}`)
		rf := invoke_str({"fmt", "--dups", "all", "-c"}, `{"a":1,"a":2}`)
		defer { run_out_destroy(&rj); run_out_destroy(&ry); run_out_destroy(&rf) }
		testing.expect_value(t, rj.code, 0)
		testing.expect_value(t, rj.stdout, "{\"a\":2}\n")
		testing.expect_value(t, ry.code, 0)
		testing.expect_value(t, ry.stdout, "a: 2\n")
		testing.expect_value(t, rf.code, 0)
		testing.expect_value(t, rf.stdout, "{\"a\":1,\"a\":2}\n")
	}

	// 7. `--schema-ref URL=DIR` maps remote `$ref` offline and self-referential `$vocabulary` format-assertion works.
	{
		rem_dir := join_path(t, td, "remotes")
		defer delete(rem_dir)
		testing.expect(t, os.make_directory(rem_dir) == nil)
		rf := write_tmp_file(t, rem_dir, "int.json", transmute([]u8)string(`{"type":"integer","minimum":5}`))
		sf := write_tmp_file(t, td, "remote_ref.json", transmute([]u8)string(`{"$schema":"https://json-schema.org/draft/2020-12/schema","$ref":"http://localhost:1234/int.json"}`))
		sm := write_tmp_file(t, td, "self_meta.json", transmute([]u8)string(`{"$id":"https://example.com/m","$schema":"https://example.com/m","$vocabulary":{"https://json-schema.org/draft/2020-12/vocab/core":true,"https://json-schema.org/draft/2020-12/vocab/validation":true,"https://json-schema.org/draft/2020-12/vocab/format-assertion":true},"type":"string","format":"email"}`))
		defer { delete(rf); delete(sf); delete(sm) }

		mount := strings.concatenate({"http://localhost:1234/=", rem_dir})
		defer delete(mount)
		r_pass := invoke_str({"check", "--schema", sf, "--schema-ref", mount}, `10`)
		defer run_out_destroy(&r_pass)
		testing.expect_value(t, r_pass.code, 0)

		r_fail := invoke_str({"check", "--schema", sf, "--schema-ref", mount}, `2`)
		defer run_out_destroy(&r_fail)
		testing.expect_value(t, r_fail.code, 1)

		r_vocab := invoke_str({"check", "--schema", sm}, `"not-an-email"`)
		defer run_out_destroy(&r_vocab)
		testing.expect_value(t, r_vocab.code, 1)
	}

	// 8. SQL `LIMIT $lim OFFSET $off` and `~sql` unknown table compile error.
	{
		r_lim := invoke_str({"--sql", "-c", "--argjson", "lim", "2", "--argjson", "off", "1", "SELECT id FROM input ORDER BY id LIMIT $lim OFFSET $off"}, `[{"id":1},{"id":2},{"id":3},{"id":4}]`)
		defer run_out_destroy(&r_lim)
		testing.expect_value(t, r_lim.code, 0)
		testing.expect_value(t, r_lim.stdout, "{\"id\":2}\n{\"id\":3}\n")

		r_bad_tbl := invoke_str({"-c", `~sql("SELECT id FROM nope")`}, `[{"id":1}]`)
		defer run_out_destroy(&r_bad_tbl)
		testing.expect_value(t, r_bad_tbl.code, 3)
		testing.expect(t, strings.contains(r_bad_tbl.stderr, "unknown table"), r_bad_tbl.stderr)
	}

	// 9. CSV `--infer` parallel conditional parity and CSV -> NDJSON query/fmt parity.
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "id,score,flag\n")
		for i in 0 ..< 5000 {
			fmt.sbprintf(&sb, "%d,%d,%s\n", i, i % 1000, "true" if i % 2 == 0 else "false")
		}
		cf := write_tmp_file(t, td, "scores.csv", transmute([]u8)strings.to_string(sb))
		defer delete(cf)

		r_1t := invoke({"--infer", "--threads", "1", "-c", "select(.score > 995)", cf})
		r_par := invoke({"--infer", "--threads", "4", "-c", "select(.score > 995)", cf})
		defer { run_out_destroy(&r_1t); run_out_destroy(&r_par) }
		testing.expect_value(t, r_1t.code, 0)
		testing.expect_value(t, r_par.code, 0)
		testing.expect_value(t, r_1t.stdout, r_par.stdout)

		r_q := invoke({"--from", "csv", "--to", "ndjson", ".", cf})
		r_f := invoke({"fmt", "--from", "csv", "--to", "ndjson", cf})
		defer { run_out_destroy(&r_q); run_out_destroy(&r_f) }
		testing.expect_value(t, r_q.code, 0)
		testing.expect_value(t, r_f.code, 0)
		testing.expect_value(t, r_q.stdout, r_f.stdout)
	}
}
