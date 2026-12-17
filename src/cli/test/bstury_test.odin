package cli_tests

import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import "stury:testkit"

@(test)
fmt_bstury_roundtrip_and_multidoc :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. JSON -> .bstury (zstd) -> JSON.
	src_json := `{"user":"alice","scores":[10,20,30],"active":true}`
	r1 := invoke({"fmt", "--from", "json", "--to", "bstury", "--compress", "zstd"}, transmute([]u8)src_json)
	defer run_out_destroy(&r1)
	testing.expect_value(t, r1.code, 0)
	testing.expect(t, strings.has_prefix(r1.stdout, "BSTURY\r\n"))

	r2 := invoke({"fmt", "--from", "bstury", "--to", "json", "-c"}, transmute([]u8)r1.stdout)
	defer run_out_destroy(&r2)
	testing.expect_value(t, r2.code, 0)
	testing.expect_value(t, strings.trim_space(r2.stdout), src_json)

	// Default target with `--from bstury` restores origin format (JSON).
	r_def := invoke({"fmt", "--from", "bstury", "-c"}, transmute([]u8)r1.stdout)
	defer run_out_destroy(&r_def)
	testing.expect_value(t, r_def.code, 0)
	testing.expect_value(t, strings.trim_space(r_def.stdout), src_json)

	// Magic sniffing on stdin (no `--from bstury`).
	r_sniff := invoke({"fmt", "-c"}, transmute([]u8)r1.stdout)
	defer run_out_destroy(&r_sniff)
	testing.expect_value(t, r_sniff.code, 0)
	testing.expect_value(t, strings.trim_space(r_sniff.stdout), src_json)

	// 2. Multi-document NDJSON -> single multi-doc .bstury -> JSON lines.
	ndjson := "{\"id\":1}\n{\"id\":2}\n{\"id\":3}\n"
	r3 := invoke({"fmt", "--from", "ndjson", "--to", "bstury"}, transmute([]u8)ndjson)
	defer run_out_destroy(&r3)
	testing.expect_value(t, r3.code, 0)

	r4 := invoke({"fmt", "--from", "bstury", "--to", "json", "-c"}, transmute([]u8)r3.stdout)
	defer run_out_destroy(&r4)
	testing.expect_value(t, r4.code, 0)
	testing.expect_value(t, r4.stdout, ndjson)

	// 3. Corrupted `.bstury` fails cleanly.
	r_bad := invoke({"fmt", "--from", "bstury", "--to", "json"}, transmute([]u8)string("NOT_BSTURY"))
	defer run_out_destroy(&r_bad)
	testing.expect(t, r_bad.code != 0)
	testing.expect(t, strings.contains(r_bad.stderr, "error"))

	// 4. Budget cap `--max-nodes 1` refuses `.bstury` cleanly.
	r_cap := invoke({"fmt", "--from", "bstury", "--to", "json", "--max-nodes", "1"}, transmute([]u8)r1.stdout)
	defer run_out_destroy(&r_cap)
	testing.expect(t, r_cap.code != 0)
	testing.expect(t, strings.contains(r_cap.stderr, "budget exceeded") || strings.contains(r_cap.stderr, "node"))

	// 5. `--to bstury` refuses to write raw binary to a TTY.
	r_tty := invoke({"fmt", "--from", "json", "--to", "bstury"}, transmute([]u8)src_json, stdout_tty = true)
	defer run_out_destroy(&r_tty)
	testing.expect_value(t, r_tty.code, 2)
	testing.expect(t, strings.contains(r_tty.stderr, "refusing to write binary bstury output"))

	// 6. `--from bstury --to bstury` preserves original format provenance (still restores JSON by default).
	r_re := invoke({"fmt", "--from", "bstury", "--to", "bstury"}, transmute([]u8)r1.stdout)
	defer run_out_destroy(&r_re)
	testing.expect_value(t, r_re.code, 0)
	r_re_def := invoke({"fmt", "--from", "bstury", "-c"}, transmute([]u8)r_re.stdout)
	defer run_out_destroy(&r_re_def)
	testing.expect_value(t, r_re_def.code, 0)
	testing.expect_value(t, strings.trim_space(r_re_def.stdout), src_json)

	// 7. Multi-doc `.bstury` to single-doc target (`toml`) refuses cleanly instead of corrupting output.
	r_single := invoke({"fmt", "--from", "bstury", "--to", "toml"}, transmute([]u8)r3.stdout)
	defer run_out_destroy(&r_single)
	testing.expect(t, r_single.code != 0)
	testing.expect(t, strings.contains(r_single.stderr, "writes one document"))

	// 8. `.bstury` extension auto-inference (`-o out.bstury` and reading `out.bstury` without `--from`).
	tmp_dir, derr := os.make_directory_temp("", "stury-bstury-*", context.allocator)
	testing.expect_value(t, derr, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir)
	}
	bst_path, jerr := filepath.join({tmp_dir, "sample.bstury"}, context.allocator)
	testing.expect_value(t, jerr, nil)
	defer delete(bst_path)

	r_ext_out := invoke({"fmt", "--from", "json", "-o", bst_path}, transmute([]u8)src_json)
	defer run_out_destroy(&r_ext_out)
	testing.expect_value(t, r_ext_out.code, 0)

	r_ext_in := invoke({"fmt", bst_path, "-c"})
	defer run_out_destroy(&r_ext_in)
	testing.expect_value(t, r_ext_in.code, 0)
	testing.expect_value(t, strings.trim_space(r_ext_in.stdout), src_json)
}

@(test)
bstury_all_cli_verbs :: proc(t: ^testing.T) {
	testkit.deadline(t)

	tmp_dir, derr := os.make_directory_temp("", "stury-bstury-verbs-*", context.allocator)
	testing.expect_value(t, derr, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir)
	}

	single_path, _ := filepath.join({tmp_dir, "single.bstury"}, context.allocator)
	defer delete(single_path)
	multi_path, _ := filepath.join({tmp_dir, "multi.bstury"}, context.allocator)
	defer delete(multi_path)
	table_path, _ := filepath.join({tmp_dir, "table.bstury"}, context.allocator)
	defer delete(table_path)
	qout_path, _ := filepath.join({tmp_dir, "qout.bstury"}, context.allocator)
	defer delete(qout_path)
	schema_path, _ := filepath.join({tmp_dir, "schema.json"}, context.allocator)
	defer delete(schema_path)
	json_cmp_path, _ := filepath.join({tmp_dir, "cmp.json"}, context.allocator)
	defer delete(json_cmp_path)

	// Prepare single-doc, multi-doc, and tabular `.bstury` fixtures.
	src_single := `{"user":"alice","age":30,"tags":["a","b"]}`
	r_mk1 := invoke({"fmt", "--from", "json", "-o", single_path, "--compress", "zstd"}, transmute([]u8)src_single)
	defer run_out_destroy(&r_mk1)
	testing.expect_value(t, r_mk1.code, 0)

	src_multi := "{\"id\":1,\"ok\":true}\n{\"id\":2,\"ok\":false}\n{\"id\":3,\"ok\":true}\n"
	r_mk2 := invoke({"fmt", "--from", "ndjson", "-o", multi_path}, transmute([]u8)src_multi)
	defer run_out_destroy(&r_mk2)
	testing.expect_value(t, r_mk2.code, 0)

	src_csv := "name,score\nalice,10\nbob,25\ncarol,15\n"
	r_mk3 := invoke({"fmt", "--from", "csv", "--infer", "-o", table_path}, transmute([]u8)src_csv)
	defer run_out_destroy(&r_mk3)
	testing.expect_value(t, r_mk3.code, 0)

	_ = os.write_entire_file(schema_path, transmute([]u8)string(`{"type":"object","required":["id"],"properties":{"id":{"type":"integer"}}}`))
	_ = os.write_entire_file(json_cmp_path, transmute([]u8)string(`{"user":"alice","age":31,"tags":["a","b"]}`))

	// 1. `query` (jq) on single-doc, multi-doc, slurp (`-s`), stdin magic sniff, and `--to bstury` / `-o *.bstury`.
	rq1 := invoke({"-r", ".user", single_path})
	defer run_out_destroy(&rq1)
	testing.expect_value(t, rq1.code, 0)
	testing.expect_value(t, strings.trim_space(rq1.stdout), "alice")

	rq_multi := invoke({"-c", ".id", multi_path})
	defer run_out_destroy(&rq_multi)
	testing.expect_value(t, rq_multi.code, 0)
	testing.expect_value(t, rq_multi.stdout, "1\n2\n3\n")

	rq_slurp := invoke({"-s", "-c", "map(.id) | add", multi_path})
	defer run_out_destroy(&rq_slurp)
	testing.expect_value(t, rq_slurp.code, 0)
	testing.expect_value(t, strings.trim_space(rq_slurp.stdout), "6")

	rq_to_bst := invoke({"select(.ok)", multi_path, "-o", qout_path, "--compress", "zstd"})
	defer run_out_destroy(&rq_to_bst)
	testing.expect_value(t, rq_to_bst.code, 0)

	rq_from_qout := invoke({"-c", ".id", qout_path})
	defer run_out_destroy(&rq_from_qout)
	testing.expect_value(t, rq_from_qout.code, 0)
	testing.expect_value(t, rq_from_qout.stdout, "1\n3\n")

	// Stdin magic sniff into jq query (no `--from bstury`).
	raw_single, rerr := os.read_entire_file(single_path, context.allocator)
	testing.expect_value(t, rerr, nil)
	defer delete(raw_single)
	rq_sniff := invoke({"-c", ".age + 5"}, raw_single)
	defer run_out_destroy(&rq_sniff)
	testing.expect_value(t, rq_sniff.code, 0)
	testing.expect_value(t, strings.trim_space(rq_sniff.stdout), "35")

	// 2. `--sql` and `--jsonpath` on `.bstury`.
	rq_sql := invoke({"--sql", "-c", "SELECT name, score FROM _ WHERE score >= 15 ORDER BY score DESC", table_path})
	defer run_out_destroy(&rq_sql)
	testing.expect_value(t, rq_sql.code, 0)
	testing.expect_value(t, rq_sql.stdout, "{\"name\":\"bob\",\"score\":25}\n{\"name\":\"carol\",\"score\":15}\n")

	rq_jp := invoke({"--jsonpath", "-c", "$.tags[1]", single_path})
	defer run_out_destroy(&rq_jp)
	testing.expect_value(t, rq_jp.code, 0)
	testing.expect_value(t, strings.trim_space(rq_jp.stdout), `"b"`)

	// 3. `check` (plain + `--schema` valid & invalid + corrupt).
	rc_ok := invoke({"check", single_path, multi_path, table_path})
	defer run_out_destroy(&rc_ok)
	testing.expect_value(t, rc_ok.code, 0)

	rc_sc_ok := invoke({"check", "--schema", schema_path, multi_path})
	defer run_out_destroy(&rc_sc_ok)
	testing.expect_value(t, rc_sc_ok.code, 0)

	rc_sc_bad := invoke({"check", "--schema", schema_path, single_path})
	defer run_out_destroy(&rc_sc_bad)
	testing.expect(t, rc_sc_bad.code != 0)

	rc_corrupt := invoke({"check", "--from", "bstury"}, transmute([]u8)string("BSTURY\r\nBAD"))
	defer run_out_destroy(&rc_corrupt)
	testing.expect(t, rc_corrupt.code != 0)

	// 4. `edit` (single-doc `-i`, multi-doc, and `--to bstury` from NDJSON).
	re_single := invoke({"edit", "-i", ".age = 31", single_path})
	defer run_out_destroy(&re_single)
	testing.expect_value(t, re_single.code, 0)

	rq_after_edit := invoke({"-c", ".age", single_path})
	defer run_out_destroy(&rq_after_edit)
	testing.expect_value(t, rq_after_edit.code, 0)
	testing.expect_value(t, strings.trim_space(rq_after_edit.stdout), "31")

	re_multi := invoke({"edit", ".id += 10", multi_path})
	defer run_out_destroy(&re_multi)
	testing.expect_value(t, re_multi.code, 0)
	testing.expect(t, strings.has_prefix(re_multi.stdout, "BSTURY\r\n"))

	rq_after_multi := invoke({"-c", ".id"}, transmute([]u8)re_multi.stdout)
	defer run_out_destroy(&rq_after_multi)
	testing.expect_value(t, rq_after_multi.code, 0)
	testing.expect_value(t, rq_after_multi.stdout, "11\n12\n13\n")

	// 5. `diff` (`.bstury` vs JSON and multi-doc `.bstury` vs `.bstury`).
	rd_eq := invoke({"diff", single_path, json_cmp_path})
	defer run_out_destroy(&rd_eq)
	testing.expect_value(t, rd_eq.code, 0)

	rd_ne := invoke({"diff", multi_path, qout_path})
	defer run_out_destroy(&rd_ne)
	testing.expect_value(t, rd_ne.code, 1)

	// 6. `inspect` (metadata + tabular detection).
	ri1 := invoke({"inspect", "-c", table_path})
	defer run_out_destroy(&ri1)
	testing.expect_value(t, ri1.code, 0)
	testing.expect(t, strings.contains(ri1.stdout, `"format":"bstury"`))
	testing.expect(t, strings.contains(ri1.stdout, `"is_tabular":true`))
	testing.expect(t, strings.contains(ri1.stdout, `"origin_format":"csv"`))

	ri2 := invoke({"inspect", "-c", multi_path})
	defer run_out_destroy(&ri2)
	testing.expect_value(t, ri2.code, 0)
	testing.expect(t, strings.contains(ri2.stdout, `"num_documents":3`))

	// 7. `schema infer` on multi-doc `.bstury`.
	rs_inf := invoke({"schema", "infer", multi_path})
	defer run_out_destroy(&rs_inf)
	testing.expect_value(t, rs_inf.code, 0)
	testing.expect(t, strings.contains(rs_inf.stdout, `"id"`))
	testing.expect(t, strings.contains(rs_inf.stdout, `"ok"`))

	// 8. `help bstury`.
	rh := invoke({"help", "bstury"})
	defer run_out_destroy(&rh)
	testing.expect_value(t, rh.code, 0)
	testing.expect(t, strings.contains(rh.stdout, ".bstury"))
}
