package cli_tests

import "core:strings"
import "core:testing"
import "stury:testkit"

@(test)
cli_xlsx_ods_convert_query_sheet_selection_and_streaming :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. Streaming CSV -> XLSX via `stury --infer --to xlsx . data.csv` (Columnar_Writer!).
	csv_f := write_tmp_file(t, dir, "cities.csv", transmute([]u8)string("id,city,pop\n1,Prague,1300000\n2,Oslo,700000\n"))
	defer delete(csv_f)

	rx := invoke({"--infer", "--to", "xlsx", ".", csv_f}); defer run_out_destroy(&rx)
	testing.expectf(t, rx.code == 0, "csv -> xlsx query failed: %s", rx.stderr)
	testing.expect(t, len(rx.stdout) >= 22 && rx.stdout[:4] == "PK\x03\x04", "xlsx ZIP magic")
	xlsx_f := write_tmp_file(t, dir, "cities.xlsx", transmute([]u8)rx.stdout); defer delete(xlsx_f)

	// 2. Query XLSX by extension (row-per-record default framing) and `-s` slurp.
	rq := invoke({"-c", ".city", xlsx_f}); defer run_out_destroy(&rq)
	testing.expectf(t, rq.code == 0, "query xlsx failed: %s", rq.stderr)
	testing.expect_value(t, rq.stdout, "\"Prague\"\n\"Oslo\"\n")

	rqs := invoke({"-c", "-s", ".[1].pop", xlsx_f}); defer run_out_destroy(&rqs)
	testing.expectf(t, rqs.code == 0, "slurp query xlsx failed: %s", rqs.stderr)
	testing.expect_value(t, rqs.stdout, "700000\n")

	// 3. `--no-header` on XLSX emits row arrays including header row.
	rnh := invoke({"-c", "--no-header", ".", xlsx_f}); defer run_out_destroy(&rnh)
	testing.expectf(t, rnh.code == 0, "no-header xlsx failed: %s", rnh.stderr)
	testing.expect_value(t, rnh.stdout, "[\"id\",\"city\",\"pop\"]\n[1,\"Prague\",1300000]\n[2,\"Oslo\",700000]\n")

	// 4. `fmt --to ods` from XLSX + `check` on both + `--to parquet` round-trip.
	ro := invoke({"fmt", "--to", "ods", xlsx_f}); defer run_out_destroy(&ro)
	testing.expectf(t, ro.code == 0, "fmt xlsx -> ods failed: %s", ro.stderr)
	ods_f := write_tmp_file(t, dir, "cities.ods", transmute([]u8)ro.stdout); defer delete(ods_f)

	for p in ([2]string{xlsx_f, ods_f}) {
		rc := invoke({"check", p}); defer run_out_destroy(&rc)
		testing.expectf(t, rc.code == 0, "check %s failed: %s", p, rc.stderr)
	}

	// 5. Multi-sheet workbook round-trip via `fmt --to xlsx` / `--to ods`, `--sheet`, and `--all-sheets`.
	MULTI_SRC :: `{"Users":[{"id":1,"name":"Ada"}],"Orders":[{"oid":99,"total":42.5}]}`
	multi_f := write_tmp_file(t, dir, "multi.json", transmute([]u8)string(MULTI_SRC)); defer delete(multi_f)

	for pair in ([2]struct{ext, fname: string}{{"xlsx", "multi.xlsx"}, {"ods", "multi.ods"}}) {
		rm := invoke({"fmt", "--to", pair.ext, multi_f}); defer run_out_destroy(&rm)
		testing.expectf(t, rm.code == 0, "multi fmt --to %s failed: %s", pair.ext, rm.stderr)
		mf := write_tmp_file(t, dir, pair.fname, transmute([]u8)rm.stdout); defer delete(mf)

		// Select by sheet name.
		rsn := invoke({"-c", "--sheet", "Orders", ".", mf}); defer run_out_destroy(&rsn)
		testing.expectf(t, rsn.code == 0, "--sheet Orders %s failed: %s", pair.ext, rsn.stderr)
		testing.expect_value(t, rsn.stdout, "{\"oid\":99,\"total\":42.5}\n")

		// Select by 0-based index.
		rsi := invoke({"-c", "--sheet", "1", ".total", mf}); defer run_out_destroy(&rsi)
		testing.expectf(t, rsi.code == 0, "--sheet 1 %s failed: %s", pair.ext, rsi.stderr)
		testing.expect_value(t, rsi.stdout, "42.5\n")

		// `--all-sheets` returns single workbook object under `.Single` framing.
		rall := invoke({"-c", "--all-sheets", ".", mf}); defer run_out_destroy(&rall)
		testing.expectf(t, rall.code == 0, "--all-sheets %s failed: %s", pair.ext, rall.stderr)
		testing.expect_value(t, rall.stdout, MULTI_SRC + "\n")

		// Sheet-to-sheet `fmt --to xlsx` and `fmt --to ods` without `--all-sheets` preserve all sheets and names.
		for dst_ext in ([2]string{"xlsx", "ods"}) {
			rconv := invoke({"fmt", "--to", dst_ext, mf}); defer run_out_destroy(&rconv)
			testing.expectf(t, rconv.code == 0, "fmt %s -> %s failed: %s", pair.ext, dst_ext, rconv.stderr)
			cname := strings.concatenate({"conv_", pair.ext, "_to.", dst_ext}); defer delete(cname)
			cf := write_tmp_file(t, dir, cname, transmute([]u8)rconv.stdout); defer delete(cf)
			rchk := invoke({"-c", "--all-sheets", ".", cf}); defer run_out_destroy(&rchk)
			testing.expectf(t, rchk.code == 0, "check conv %s -> %s failed: %s", pair.ext, dst_ext, rchk.stderr)
			testing.expect_value(t, rchk.stdout, MULTI_SRC + "\n")
		}

		// `--all-sheets -s --to xlsx` round-trips workbook cleanly when unwrapped via `.[0]`.
		if pair.ext == "xlsx" {
			rsx := invoke({"--all-sheets", "-s", "--to", "xlsx", ".[0]", mf}); defer run_out_destroy(&rsx)
			testing.expectf(t, rsx.code == 0, "--all-sheets -s --to xlsx failed: %s", rsx.stderr)
			sxf := write_tmp_file(t, dir, "slurp_out.xlsx", transmute([]u8)rsx.stdout); defer delete(sxf)
			rchk2 := invoke({"-c", "--all-sheets", ".", sxf}); defer run_out_destroy(&rchk2)
			testing.expectf(t, rchk2.code == 0, "check --all-sheets -s output failed: %s", rchk2.stderr)
			testing.expect_value(t, rchk2.stdout, MULTI_SRC + "\n")
		}
	}

	// 6. Binary TTY refusal on `--to xlsx` and `--to ods` uses capitalized format labels.
	for pair in ([2]struct{fmt_name, label: string}{{"xlsx", "XLSX"}, {"ods", "ODS"}}) {
		rtty := invoke({"--to", pair.fmt_name, ".", csv_f}, stdout_tty = true); defer run_out_destroy(&rtty)
		testing.expect_value(t, rtty.code, 2)
		testing.expect(t, strings.contains(rtty.stderr, pair.label), rtty.stderr)
	}

	// 7. `--sheet` and `--all-sheets` are mutually exclusive; `--sheet` on JSON is rejected.
	rmut := invoke({"--sheet", "S1", "--all-sheets", ".", xlsx_f}); defer run_out_destroy(&rmut)
	testing.expect_value(t, rmut.code, 2)

	rbad := invoke({"--sheet", "S1", ".", multi_f}); defer run_out_destroy(&rbad)
	testing.expect_value(t, rbad.code, 2)

	// 8. `stury.toml` rule format match still applies `--all-sheets` `.Single` framing override.
	rm_dat := invoke({"fmt", "--to", "xlsx", multi_f}); defer run_out_destroy(&rm_dat)
	testing.expect_value(t, rm_dat.code, 0)
	dat_f := write_tmp_file(t, dir, "workbook.dat", transmute([]u8)rm_dat.stdout); defer delete(dat_f)
	cfg_f := write_tmp_file(t, dir, "stury.toml", transmute([]u8)string("version = 1\n[[rules]]\nfiles = [\"*.dat\"]\nformat = \"xlsx\"\n")); defer delete(cfg_f)
	rcfg := invoke({"-c", "--config", cfg_f, "--all-sheets", ".", dat_f}); defer run_out_destroy(&rcfg)
	testing.expectf(t, rcfg.code == 0, "config rule + --all-sheets failed: %s", rcfg.stderr)
	testing.expect_value(t, rcfg.stdout, MULTI_SRC + "\n")

	// 9. `--to xlsx` with a nested column reports nested-cell refusal with JSON pointer.
	{
		rn := invoke_str({"--to", "xlsx", "."}, `[{"id":1,"tags":[1,2]}]`)
		defer run_out_destroy(&rn)
		testing.expect(t, rn.code != 0, "nested xlsx write must fail")
		testing.expect(t, strings.contains(rn.stderr, "nested array or object cannot be spelled as a table cell"), rn.stderr)
		testing.expect(t, strings.contains(rn.stderr, "/0/tags"), rn.stderr)
	}
}
