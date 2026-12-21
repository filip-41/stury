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
	expect_cli(t, {"fmt", "--from", "bstury", "--to", "json"}, "NOT_BSTURY", want_code = 5, stderr_contains = "error")

	// 4. Budget cap `--max-nodes 1` refuses `.bstury` cleanly.
	r_cap := invoke({"fmt", "--from", "bstury", "--to", "json", "--max-nodes", "1"}, transmute([]u8)r1.stdout); defer run_out_destroy(&r_cap)
	testing.expect(t, r_cap.code != 0 && (strings.contains(r_cap.stderr, "budget exceeded") || strings.contains(r_cap.stderr, "node")))

	// 5. `--to bstury` refuses to write raw binary to a TTY, and rejects empty output (G242-F02).
	expect_cli(t, {"fmt", "--from", "json", "--to", "bstury"}, src_json, want_code = 2, stderr_contains = "refusing to write binary bstury output", stdout_tty = true)
	expect_cli(t, {"--to", "bstury", "empty"}, src_json, want_code = 5)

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
	defer { _ = os.remove_all(tmp_dir); delete(tmp_dir) }
	bst_path, jerr := filepath.join({tmp_dir, "sample.bstury"}, context.allocator)
	testing.expect_value(t, jerr, nil)
	defer delete(bst_path)

	expect_cli(t, {"fmt", "--from", "json", "-o", bst_path}, src_json)
	expect_cli(t, {"fmt", bst_path, "-c"}, stdout_contains = src_json)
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
	expect_cli(t, {"fmt", "--from", "json", "-o", single_path, "--compress", "zstd"}, src_single)
	src_multi := "{\"id\":1,\"ok\":true}\n{\"id\":2,\"ok\":false}\n{\"id\":3,\"ok\":true}\n"
	expect_cli(t, {"fmt", "--from", "ndjson", "-o", multi_path}, src_multi)
	src_csv := "name,score\nalice,10\nbob,25\ncarol,15\n"
	expect_cli(t, {"fmt", "--from", "csv", "--infer", "-o", table_path}, src_csv)

	_ = os.write_entire_file(schema_path, transmute([]u8)string(`{"type":"object","required":["id"],"properties":{"id":{"type":"integer"}}}`))
	_ = os.write_entire_file(json_cmp_path, transmute([]u8)string(`{"user":"alice","age":31,"tags":["a","b"]}`))

	// 1. `query` (jq) on single-doc, multi-doc, slurp (`-s`), stdin magic sniff, and `--to bstury` / `-o *.bstury`.
	expect_cli(t, {"-r", ".user", single_path}, want_stdout = "alice\n")
	expect_cli(t, {"-c", ".id", multi_path}, want_stdout = "1\n2\n3\n")
	expect_cli(t, {"-s", "-c", "map(.id) | add", multi_path}, want_stdout = "6\n")
	expect_cli(t, {"select(.ok)", multi_path, "-o", qout_path, "--compress", "zstd"})
	expect_cli(t, {"-c", ".id", qout_path}, want_stdout = "1\n3\n")

	// Stdin magic sniff into jq query (no `--from bstury`).
	raw_single, rerr := os.read_entire_file(single_path, context.allocator)
	testing.expect_value(t, rerr, nil)
	defer delete(raw_single)
	expect_cli(t, {"-c", ".age + 5"}, string(raw_single), want_stdout = "35\n")

	// 2. `--sql` and `--jsonpath` on `.bstury`.
	expect_cli(t, {"--sql", "-c", "SELECT name, score FROM _ WHERE score >= 15 ORDER BY score DESC", table_path}, want_stdout = "{\"name\":\"bob\",\"score\":25}\n{\"name\":\"carol\",\"score\":15}\n")
	expect_cli(t, {"--jsonpath", "-c", "$.tags[1]", single_path}, want_stdout = "\"b\"\n")

	// 3. `check` (plain + `--schema` valid & invalid + corrupt).
	expect_cli(t, {"check", single_path, multi_path, table_path})
	expect_cli(t, {"check", "--schema", schema_path, multi_path})
	expect_cli(t, {"check", "--schema", schema_path, single_path}, want_code = 1)
	expect_cli(t, {"check", "--from", "bstury"}, "BSTURY\r\nBAD", want_code = 5)

	// 4. `edit` (single-doc `-i`, multi-doc, and `--to bstury` from NDJSON).
	expect_cli(t, {"edit", "-i", ".age = 31", single_path})
	expect_cli(t, {"-c", ".age", single_path}, want_stdout = "31\n")

	re_multi := invoke({"edit", ".id += 10", multi_path}); defer run_out_destroy(&re_multi)
	testing.expect(t, re_multi.code == 0 && strings.has_prefix(re_multi.stdout, "BSTURY\r\n"))
	expect_cli(t, {"-c", ".id"}, re_multi.stdout, want_stdout = "11\n12\n13\n")

	// 5. `diff` (`.bstury` vs JSON and multi-doc `.bstury` vs `.bstury`).
	expect_cli(t, {"diff", single_path, json_cmp_path})
	expect_cli(t, {"diff", multi_path, qout_path}, want_code = 1)

	// 6. `inspect` (metadata + tabular detection).
	ri1 := invoke({"inspect", "-c", table_path}); defer run_out_destroy(&ri1)
	testing.expect(t, ri1.code == 0 && strings.contains(ri1.stdout, `"format":"bstury"`) && strings.contains(ri1.stdout, `"is_tabular":true`) && strings.contains(ri1.stdout, `"origin_format":"csv"`))
	expect_cli(t, {"inspect", "-c", multi_path}, stdout_contains = `"num_documents":3`)

	// 7. `schema infer` on multi-doc `.bstury`.
	rs_inf := invoke({"schema", "infer", multi_path}); defer run_out_destroy(&rs_inf)
	testing.expect(t, rs_inf.code == 0 && strings.contains(rs_inf.stdout, `"id"`) && strings.contains(rs_inf.stdout, `"ok"`))

	// 8. `help bstury`.
	expect_cli(t, {"help", "bstury"}, stdout_contains = ".bstury")

	// 9. >256 KiB `.bstury` skips TTY missing-field hint (G241-F01).
	pad := strings.repeat("a", 270*1024, context.allocator); defer delete(pad)
	big_json := strings.concatenate({"{\"username\":\"", pad, "\"}"}, context.allocator); defer delete(big_json)
	rb := invoke({"fmt", "--from", "json", "--to", "bstury", "--compress", "none"}, transmute([]u8)big_json); defer run_out_destroy(&rb)
	testing.expect_value(t, rb.code, 0)
	expect_cli(t, {"--from", "bstury", ".usernam"}, rb.stdout, want_code = 0, want_stdout = "null\n", stderr_not_contains = "did you mean", stderr_tty = true)
}
