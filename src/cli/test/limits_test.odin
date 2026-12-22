package cli_tests

import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:testkit"

// Resource-limit regressions: query-output amplification cap, bounded-memory `--sample`
// streaming, `--with-attrs` materialization, and `--schema-ref` cap diagnostics.

@(test)
query_output_amplification_cap :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Small output is unaffected.
	rsmall := invoke_str({"-c", "."}, `{"a":1}`); defer run_out_destroy(&rsmall)
	testing.expect_value(t, rsmall.code, 0)
	testing.expect_value(t, rsmall.stdout, "{\"a\":1}\n")

	// Deeply nested JSON pretty-printed with a wide indent: the default 64 MiB / 100x
	// amplification cap stops stdout at the cap with a budget error (exit 5), mirroring `fmt`.
	nest_sb := strings.builder_make(); defer strings.builder_destroy(&nest_sb)
	for _ in 0 ..< 3400 { strings.write_byte(&nest_sb, '[') }
	for _ in 0 ..< 3400 { strings.write_byte(&nest_sb, ']') }
	nest := strings.to_string(nest_sb)
	rdef := invoke_str({"-c", ".", "--indent", "7"}, nest); defer run_out_destroy(&rdef)
	testing.expect_value(t, rdef.code, 5)
	testing.expect(t, strings.contains(rdef.stderr, "budget exceeded"), rdef.stderr)
	testing.expect(t, strings.contains(rdef.stderr, "amplification limit"), rdef.stderr)
	testing.expect_value(t, len(rdef.stdout), 0)

	// With `--max-memory`, the output cap drops to the memory limit for a small document
	// (200-deep input: 100x is 40 KB, below the 64 KiB memory limit, which then binds).
	rmem := invoke_str({"--max-memory", "65536", "-c", ".", "--indent", "7"}, nest[:400]); defer run_out_destroy(&rmem)
	testing.expect_value(t, rmem.code, 5)
	testing.expect(t, strings.contains(rmem.stderr, "budget exceeded"), rmem.stderr)
	testing.expect(t, strings.contains(rmem.stderr, "--max-memory"), rmem.stderr)
	testing.expect_value(t, len(rmem.stdout), 0)

	// Same cap on the file-input path.
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	nest_p := write_tmp_file(t, dir, "nest.json", transmute([]u8)nest[:400]); defer delete(nest_p)
	rfile := invoke({"--max-memory", "65536", "-c", ".", "--indent", "7", nest_p}); defer run_out_destroy(&rfile)
	testing.expect_value(t, rfile.code, 5)
	testing.expect(t, strings.contains(rfile.stderr, "budget exceeded"), rfile.stderr)
	testing.expect_value(t, len(rfile.stdout), 0)
}

@(private = "file")
sample_count_lines :: proc(s: string) -> int {
	if s == "" {
		return 0
	}
	return strings.count(s, "\n")
}

@(test)
sample_streams_piped_stdin_bounded :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 2000 small records (~26 KiB total). With `--max-memory 16384` a whole-input drain
	// would exceed the budget; record-stream sampling must still succeed.
	nd_sb := strings.builder_make(); defer strings.builder_destroy(&nd_sb)
	for i in 0 ..< 2000 {
		fmt.sbprintf(&nd_sb, "{{\"id\":%d}}\n", i)
	}
	nd := strings.to_string(nd_sb)

	r1 := invoke_pipe_stdin(t, {"--from", "ndjson", "--max-memory", "16384", "--sample", "5", "--seed", "7", "-c", ".id"}, transmute([]u8)nd)
	defer run_out_destroy(&r1)
	testing.expectf(t, r1.code == 0, "ndjson piped sample failed: %d %s", r1.code, r1.stderr)
	testing.expect_value(t, sample_count_lines(r1.stdout), 5)

	r2 := invoke_pipe_stdin(t, {"--from", "ndjson", "--max-memory", "16384", "--sample", "5", "--seed", "7", "-c", ".id"}, transmute([]u8)nd)
	defer run_out_destroy(&r2)
	testing.expect_value(t, r2.stdout, r1.stdout) // deterministic --seed

	// CSV rows stream the same way (quote-aware row scanner, header retained per winner).
	csv_sb := strings.builder_make(); defer strings.builder_destroy(&csv_sb)
	strings.write_string(&csv_sb, "id,v\n")
	for i in 0 ..< 2000 {
		fmt.sbprintf(&csv_sb, "%d,xxxxxxxxxx\n", i)
	}
	csv := strings.to_string(csv_sb)
	rcsv := invoke_pipe_stdin(t, {"--from", "csv", "--max-memory", "16384", "--sample", "5", "--seed", "7", "-s", "-c", "length"}, transmute([]u8)csv)
	defer run_out_destroy(&rcsv)
	testing.expectf(t, rcsv.code == 0, "csv piped sample failed: %d %s", rcsv.code, rcsv.stderr)
	testing.expect_value(t, rcsv.stdout, "5\n")

	rcsv2 := invoke_pipe_stdin(t, {"--from", "csv", "--sample", "5", "--seed", "7", "-c", ".id"}, transmute([]u8)csv)
	defer run_out_destroy(&rcsv2)
	testing.expect_value(t, rcsv2.code, 0)
	testing.expect_value(t, sample_count_lines(rcsv2.stdout), 5)

	// Top-level JSON values (`--from json`, concatenated objects) stream value-by-value.
	rj := invoke_pipe_stdin(t, {"--from", "json", "--max-memory", "16384", "--sample", "5", "--seed", "7", "-c", ".id"}, transmute([]u8)nd)
	defer run_out_destroy(&rj)
	testing.expectf(t, rj.code == 0, "json values piped sample failed: %d %s", rj.code, rj.stderr)
	testing.expect_value(t, sample_count_lines(rj.stdout), 5)
	testing.expect_value(t, rj.stdout, r1.stdout) // same record stream + seed => same sample

	// Default (probed) JSON pipe.
	rjp := invoke_pipe_stdin(t, {"--sample", "5", "--seed", "7", "-c", ".id"}, transmute([]u8)nd)
	defer run_out_destroy(&rjp)
	testing.expect_value(t, rjp.code, 0)
	testing.expect_value(t, rjp.stdout, r1.stdout)

	// A lone JSON array keeps element sampling semantics.
	rarr := invoke_pipe_stdin(t, {"--sample", "3", "--seed", "123", "-s", "length"}, transmute([]u8)string("[0,1,2,3,4,5,6,7,8,9]"))
	defer run_out_destroy(&rarr)
	testing.expect_value(t, rarr.code, 0)
	testing.expect_value(t, rarr.stdout, "3\n")

	// RFC 7464 `--seq` records stream RS-delimited.
	seq_sb := strings.builder_make(); defer strings.builder_destroy(&seq_sb)
	for i in 0 ..< 100 {
		fmt.sbprintf(&seq_sb, "\x1e{{\"id\":%d}}", i)
	}
	rseq := invoke_pipe_stdin(t, {"--seq", "--sample", "3", "--seed", "5", "-c", ".id"}, transmute([]u8)strings.to_string(seq_sb))
	defer run_out_destroy(&rseq)
	testing.expectf(t, rseq.code == 0, "seq piped sample failed: %d %s", rseq.code, rseq.stderr)
	testing.expect_value(t, sample_count_lines(rseq.stdout), 3)

	// Multi-file semantics: one global reservoir in input order, deterministic with --seed.
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	f1 := write_tmp_file(t, dir, "s1.ndjson", transmute([]u8)string("{\"id\":1}\n{\"id\":2}\n")); defer delete(f1)
	f2 := write_tmp_file(t, dir, "s2.ndjson", transmute([]u8)string("{\"id\":3}\n{\"id\":4}\n")); defer delete(f2)
	rmulti := invoke({"--sample", "10", "--seed", "1", "-c", ".id", f1, f2}); defer run_out_destroy(&rmulti)
	testing.expect_value(t, rmulti.code, 0)
	testing.expect_value(t, rmulti.stdout, "1\n2\n3\n4\n")
	rm1 := invoke({"--sample", "2", "--seed", "9", "-c", ".id", f1, f2}); defer run_out_destroy(&rm1)
	rm2 := invoke({"--sample", "2", "--seed", "9", "-c", ".id", f1, f2}); defer run_out_destroy(&rm2)
	testing.expect_value(t, rm1.code, 0)
	testing.expect_value(t, rm2.stdout, rm1.stdout)
	testing.expect_value(t, sample_count_lines(rm1.stdout), 2)
}

@(test)
with_attrs_many_attributes_not_oom :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 60 attributes on one element: materialization used to OOM at ~19 attributes because
	// the source buffer capacity doubled on every attribute piece pushed.
	sb := strings.builder_make(); defer strings.builder_destroy(&sb)
	strings.write_string(&sb, "<root><e0")
	for j in 0 ..< 60 {
		fmt.sbprintf(&sb, " a%d=\"v%d\"", j, j)
	}
	strings.write_string(&sb, ">t</e0></root>")
	p := write_tmp_file(t, dir, "attrs.xml", transmute([]u8)strings.to_string(sb)); defer delete(p)

	rq := invoke({"--with-attrs", "-c", ".root.e0 | keys | length", p}); defer run_out_destroy(&rq)
	testing.expectf(t, rq.code == 0, "with-attrs query failed: %d %s", rq.code, rq.stderr)
	testing.expect_value(t, rq.stdout, "61\n")

	rf := invoke({"fmt", "--with-attrs", "-c", p}); defer run_out_destroy(&rf)
	testing.expectf(t, rf.code == 0, "with-attrs fmt failed: %d %s", rf.code, rf.stderr)
	testing.expect(t, strings.contains(rf.stdout, `a59="v59"`), rf.stdout[:min(len(rf.stdout), 200)])
}

@(test)
schema_ref_caps_are_diagnosed :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 521 tiny indexed schemas: a `$ref` by `$id` to the file sorting past the 512-file
	// index cap must fail with a budget diagnostic, not a silent not-found.
	for i in 0 ..< 521 {
		name := fmt.tprintf("a%03d.json", i)
		content := fmt.tprintf("{{\"$id\":\"https://example.com/a%03d.json\",\"type\":\"integer\"}}", i)
		p := write_tmp_file(t, dir, name, transmute([]u8)content)
		delete(p)
	}
	zzz := write_tmp_file(t, dir, "zzz.json", transmute([]u8)string(`{"$id":"https://example.com/zzz.json","type":"integer"}`)); defer delete(zzz)
	root := write_tmp_file(t, dir, "root.json", transmute([]u8)string(`{"$ref":"https://example.com/zzz.json"}`)); defer delete(root)
	rhit := invoke_str({"check", "--schema", root, "--schema-ref", dir}, `5`); defer run_out_destroy(&rhit)
	testing.expectf(t, rhit.code != 0, "ref beyond the file cap unexpectedly compiled")
	testing.expect(t, strings.contains(rhit.stderr, "budget exceeded"), rhit.stderr)
	testing.expect(t, strings.contains(rhit.stderr, "512-file limit"), rhit.stderr)

	// A ref inside the cap still compiles, but the truncation is warned about once.
	root2 := write_tmp_file(t, dir, "root2.json", transmute([]u8)string(`{"$ref":"https://example.com/a000.json"}`)); defer delete(root2)
	rwarn := invoke_str({"check", "--schema", root2, "--schema-ref", dir}, `5`); defer run_out_destroy(&rwarn)
	testing.expectf(t, rwarn.code == 0, "ref within cap failed: %d %s", rwarn.code, rwarn.stderr)
	testing.expect(t, strings.contains(rwarn.stderr, "truncated"), rwarn.stderr)
	testing.expect(t, strings.contains(rwarn.stderr, "512-file limit"), rwarn.stderr)

	// Byte cap: a single schema file larger than the 16 MiB index budget must be diagnosed.
	dir2 := make_tmp_dir(t); defer drop_tmp_dir(dir2)
	pad := strings.repeat("x", 17 * 1024 * 1024, context.allocator); defer delete(pad)
	big := strings.concatenate({`{"$id":"https://example.com/big.json","type":"integer","description":"`, pad, `"}`}, context.allocator)
	defer delete(big)
	big_p := write_tmp_file(t, dir2, "big.json", transmute([]u8)big); defer delete(big_p)
	root3 := write_tmp_file(t, dir2, "root3.json", transmute([]u8)string(`{"$ref":"https://example.com/big.json"}`)); defer delete(root3)
	rbytes := invoke_str({"check", "--schema", root3, "--schema-ref", dir2}, `5`); defer run_out_destroy(&rbytes)
	testing.expectf(t, rbytes.code != 0, "ref beyond the byte cap unexpectedly compiled")
	testing.expect(t, strings.contains(rbytes.stderr, "budget exceeded"), rbytes.stderr)
	testing.expect(t, strings.contains(rbytes.stderr, "16 MiB limit"), rbytes.stderr)

	// Same-format JSON->JSON `$ref` exceeding `--max-memory` must return an explicit
	// budget-exceeded diagnostic instead of falling through to a silent miss.
	dir3 := make_tmp_dir(t); defer drop_tmp_dir(dir3)
	pad_small := strings.repeat("a", 8192, context.allocator); defer delete(pad_small)
	big_ref := strings.concatenate({`{"type":"integer","description":"`, pad_small, `"}`}, context.allocator)
	defer delete(big_ref)
	target_p := write_tmp_file(t, dir3, "target.json", transmute([]u8)big_ref); defer delete(target_p)
	root4 := write_tmp_file(t, dir3, "root.json", transmute([]u8)string(`{"$ref":"target.json"}`)); defer delete(root4)
	rmem_ref := invoke_str({"check", "--max-memory", "2048", "--schema", root4, "--schema-ref", dir3}, `5`)
	defer run_out_destroy(&rmem_ref)
	testing.expectf(t, rmem_ref.code != 0, "json->json ref beyond --max-memory unexpectedly compiled")
	testing.expect(t, strings.contains(rmem_ref.stderr, "budget exceeded"), rmem_ref.stderr)
	testing.expect(t, strings.contains(rmem_ref.stderr, "--max-memory"), rmem_ref.stderr)
}

@(test)
sample_piped_max_memory_and_edge_cases :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Oversized single CSV row under `--max-memory` must fail with budget exceeded (exit 5),
	// never returning a truncated row or looping.
	big_cell := strings.repeat("x", 8192, context.allocator); defer delete(big_cell)
	big_csv := strings.concatenate({"id,val\n1,", big_cell, "\n"}, context.allocator); defer delete(big_csv)
	rcsv := invoke_pipe_stdin(t, {"--from", "csv", "--max-memory", "2048", "--sample", "1", "-c", "."}, transmute([]u8)big_csv)
	defer run_out_destroy(&rcsv)
	testing.expect_value(t, rcsv.code, 5)
	testing.expect(t, strings.contains(rcsv.stderr, "budget exceeded"), rcsv.stderr)

	// Oversized single `--seq` record under `--max-memory` must fail cleanly without spinning.
	big_seq := strings.concatenate({"\x1e{\"v\":\"", big_cell, "\"}\n"}, context.allocator); defer delete(big_seq)
	rseq := invoke_pipe_stdin(t, {"--seq", "--max-memory", "2048", "--sample", "1", "-c", "."}, transmute([]u8)big_seq)
	defer run_out_destroy(&rseq)
	testing.expect_value(t, rseq.code, 5)
	testing.expect(t, strings.contains(rseq.stderr, "budget exceeded"), rseq.stderr)

	// Empty piped JSON stdin matches file-based `--sample` (exit 0, empty output).
	rempty := invoke_pipe_stdin(t, {"--sample", "3", "-c", "."}, nil)
	defer run_out_destroy(&rempty)
	testing.expectf(t, rempty.code == 0, "empty piped sample failed: %d %s", rempty.code, rempty.stderr)
	testing.expect_value(t, rempty.stdout, "")

	// Piped `--sample --seq` rejects RFC 7464 cut numbers (no trailing whitespace).
	rcut := invoke_pipe_stdin(t, {"--seq", "--sample", "5", "-c", "."}, transmute([]u8)string("\x1e123\x1e456 "))
	defer run_out_destroy(&rcut)
	testing.expect_value(t, rcut.code, 0)
	testing.expect_value(t, rcut.stdout, "\x1e456\n")
	testing.expect(t, strings.contains(rcut.stderr, "no whitespace after it"), rcut.stderr)

	// Probed multi-doc YAML over pipe falls back through `.Concat_Promote` cleanly.
	ryaml := invoke_pipe_stdin(t, {"--sample", "5", "--seed", "1", "-c", ".a"}, transmute([]u8)string("a: 1\n---\na: 2\n"))
	defer run_out_destroy(&ryaml)
	testing.expectf(t, ryaml.code == 0, "probed multidoc yaml piped sample failed: %d %s", ryaml.code, ryaml.stderr)
	testing.expect_value(t, ryaml.stdout, "1\n2\n")

	// Multi-value JSON pipe starting with an array (`[1,2]\n[3,4]\n`) frees owned spans cleanly.
	rarrs := invoke_pipe_stdin(t, {"--sample", "5", "--seed", "1", "-c", "."}, transmute([]u8)string("[1,2]\n[3,4]\n"))
	defer run_out_destroy(&rarrs)
	testing.expectf(t, rarrs.code == 0, "multi-array piped sample failed: %d %s", rarrs.code, rarrs.stderr)
	testing.expect_value(t, rarrs.stdout, "[1,2]\n[3,4]\n")
}

@(test)
each_parallel_output_cap_reports_diagnostic :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	nest_sb := strings.builder_make(); defer strings.builder_destroy(&nest_sb)
	for _ in 0 ..< 3400 { strings.write_byte(&nest_sb, '[') }
	for _ in 0 ..< 3400 { strings.write_byte(&nest_sb, ']') }
	nest := strings.to_string(nest_sb)
	f1 := write_tmp_file(t, dir, "e1.json", transmute([]u8)string(`{"ok":1}`)); defer delete(f1)
	f2 := write_tmp_file(t, dir, "e2.json", transmute([]u8)nest); defer delete(f2)

	// No `--max-memory` so `run_jq_each_files_parallel` engages (`o.budget.memory == 0`).
	r := invoke({"--each", "--threads", "2", "--indent", "7", ".", f1, f2})
	defer run_out_destroy(&r)
	testing.expect_value(t, r.code, 5)
	testing.expect(t, strings.contains(r.stderr, "budget exceeded"), r.stderr)
	testing.expect(t, strings.contains(r.stderr, "amplification limit"), r.stderr)
}

@(test)
parallel_records_query_emit_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	sb := strings.builder_make(); defer strings.builder_destroy(&sb)
	for i in 0 ..< 4000 {
		fmt.sbprintf(&sb, "{{\"id\":%d,\"payload\":\"abcdefghijklmnopqrstuvwxyz0123456789\"}}\n", i)
	}
	f := write_tmp_file(t, dir, "recs.ndjson", transmute([]u8)strings.to_string(sb))
	defer delete(f)

	r := expect_parallel_parity(t, {"--from", "ndjson", "-c", "{id: (.id + 1), p: .payload}", f}, threads = {"2"}, want_code = 0)
	defer run_out_destroy(&r)
	testing.expect(t, strings.has_prefix(r.stdout, `{"id":1,"p":"abcdefghijklmnopqrstuvwxyz0123456789"}`), r.stdout[:min(len(r.stdout), 80)])
}
