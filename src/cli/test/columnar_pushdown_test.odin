package cli_tests

import "core:strings"
import "core:testing"
import "stury:testkit"

// Regression tests for columnar predicate pushdown short-circuit parity, empty Arrow refusal,
// and `.Dates` fact preservation through `--to parquet`.

@(test)
cli_columnar_pushdown_preserves_errors_and_debug :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	ndjson := "{\"a\":2,\"b\":10}\n{\"a\":3,\"b\":20}\n"
	nd_f := write_tmp_file(t, dir, "rows2.ndjson", transmute([]u8)ndjson); defer delete(nd_f)

	rpq := invoke({"fmt", "--to", "parquet", nd_f}); defer run_out_destroy(&rpq)
	testing.expectf(t, rpq.code == 0, "ndjson -> parquet failed: %s", rpq.stderr)
	pq_f := write_tmp_file(t, dir, "rows2.parquet", transmute([]u8)rpq.stdout); defer delete(pq_f)

	rar := invoke({"fmt", "--to", "arrow", nd_f}); defer run_out_destroy(&rar)
	testing.expectf(t, rar.code == 0, "ndjson -> arrow failed: %s", rar.stderr)
	ar_f := write_tmp_file(t, dir, "rows2.arrow", transmute([]u8)rar.stdout); defer delete(ar_f)

	// 1. Left-hand `error("boom")` in `and` must fire on Parquet and Arrow just like NDJSON (exit 5).
	for f in ([3]string{nd_f, pq_f, ar_f}) {
		r := invoke({"-c", `select((error("boom")|true) and .a == 1)`, f}); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 5, "file=%s expected exit 5, got %d (stderr=%q)", f, r.code, r.stderr)
		testing.expectf(t, strings.contains(r.stderr, "boom"), "file=%s expected 'boom' in stderr, got %q", f, r.stderr)
		testing.expect_value(t, r.stdout, "")
	}

	// 2. Piped `select(error("boom")|true) | select(.a == 1)` must also fire on Parquet and Arrow.
	for f in ([3]string{nd_f, pq_f, ar_f}) {
		r := invoke({"-c", `select(error("boom")|true) | select(.a == 1)`, f}); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 5, "piped file=%s expected exit 5, got %d (stderr=%q)", f, r.code, r.stderr)
		testing.expectf(t, strings.contains(r.stderr, "boom"), "piped file=%s expected 'boom' in stderr, got %q", f, r.stderr)
	}

	// 3. Right-hand `error("boom")` after false left conjunct short-circuits cleanly (exit 0, no error).
	for f in ([3]string{nd_f, pq_f, ar_f}) {
		r := invoke({"-c", `select(.a == 1 and (error("boom")|true))`, f}); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "short-circuit file=%s expected exit 0, got %d (stderr=%q)", f, r.code, r.stderr)
		testing.expect_value(t, r.stdout, "")
	}

	// 4. `select((debug|true) and .a == 1)` emits identical debug lines for all rows across NDJSON, Parquet, and Arrow.
	nd_dbg := invoke({"-c", `select((debug|true) and .a == 1)`, nd_f}); defer run_out_destroy(&nd_dbg)
	testing.expect_value(t, nd_dbg.code, 0)
	testing.expect_value(t, nd_dbg.stdout, "")
	testing.expect(t, strings.contains(nd_dbg.stderr, `"a":2`) && strings.contains(nd_dbg.stderr, `"a":3`), nd_dbg.stderr)

	for f in ([2]string{pq_f, ar_f}) {
		r := invoke({"-c", `select((debug|true) and .a == 1)`, f}); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "debug file=%s failed: %s", f, r.stderr)
		testing.expect_value(t, r.stdout, nd_dbg.stdout)
		testing.expect_value(t, r.stderr, nd_dbg.stderr)
	}

	// 5. Legitimate pushdowns (`select(.a == 2 and .b > 5)`) still match identically across formats.
	for f in ([3]string{nd_f, pq_f, ar_f}) {
		r := invoke({"-c", `select(.a == 2 and .b > 5)`, f}); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "valid pushdown file=%s failed: %s", f, r.stderr)
		testing.expect_value(t, r.stdout, "{\"a\":2,\"b\":10}\n")
	}
}

@(test)
cli_arrow_refuses_empty_inferred_schema :: proc(t: ^testing.T) {
	testkit.deadline(t)

	for target in ([2]string{"arrow", "arrow:stream"}) {
		for input in ([2]string{"[]", "[{}]"}) {
			r := invoke_str({"--to", target, "."}, input); defer run_out_destroy(&r)
			testing.expectf(t, r.code == 5, "target=%s input=%s expected exit 5, got %d (stderr=%q)", target, input, r.code, r.stderr)
			testing.expect_value(t, len(r.stdout), 0)
			testing.expectf(t, strings.contains(r.stderr, "Arrow requires at least one column (cannot infer schema from empty input)"),
				"target=%s input=%s unexpected stderr: %q", target, input, r.stderr)
		}
	}
}

@(test)
cli_columnar_parquet_preserves_dates_from_toml_yaml_and_parquet :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. TOML dates (`Local_Date`, `Datetime`, `Local_Datetime`, `Local_Time`) survive `--to parquet` as native Parquet logical types.
	toml_src :=
		"[[rows]]\n" +
		"id = 1\n" +
		"day = 2026-04-01\n" +
		"ts = 2026-04-01T12:30:00Z\n" +
		"local_ts = 2026-04-01T12:30:00\n" +
		"tod = 12:30:00\n" +
		"name = \"ada\"\n" +
		"\n" +
		"[[rows]]\n" +
		"id = 2\n" +
		"day = 2026-04-02\n" +
		"ts = 2026-04-02T08:15:30Z\n" +
		"local_ts = 2026-04-02T08:15:30\n" +
		"tod = 08:15:30\n" +
		"name = \"grace\"\n"

	toml_f := write_tmp_file(t, dir, "events.toml", transmute([]u8)toml_src); defer delete(toml_f)
	rpq := invoke({"--from", "toml", "--to", "parquet", ".rows", toml_f}); defer run_out_destroy(&rpq)
	testing.expectf(t, rpq.code == 0, "toml -> parquet failed: %s", rpq.stderr)
	pq_f := write_tmp_file(t, dir, "events.parquet", transmute([]u8)rpq.stdout); defer delete(pq_f)

	rinsp := invoke({"inspect", "-c", pq_f}); defer run_out_destroy(&rinsp)
	testing.expectf(t, rinsp.code == 0, "inspect parquet failed: %s", rinsp.stderr)
	testing.expectf(t, strings.contains(rinsp.stdout, `"path":"day"`), "missing day col: %s", rinsp.stdout)
	testing.expectf(t, strings.contains(rinsp.stdout, `"logical_type":"DATE"`), "expected DATE logical type: %s", rinsp.stdout)
	testing.expectf(t, strings.contains(rinsp.stdout, `"logical_type":"TIMESTAMP(MICROS, UTC)"`), "expected UTC TIMESTAMP: %s", rinsp.stdout)
	testing.expectf(t, strings.contains(rinsp.stdout, `"logical_type":"TIMESTAMP(MICROS, LOCAL)"`), "expected LOCAL TIMESTAMP: %s", rinsp.stdout)
	testing.expectf(t, strings.contains(rinsp.stdout, `"logical_type":"TIME(MICROS, LOCAL)"`), "expected LOCAL TIME: %s", rinsp.stdout)

	rq := invoke({"-c", ".day", pq_f}); defer run_out_destroy(&rq)
	testing.expect_value(t, rq.code, 0)
	testing.expect_value(t, rq.stdout, "\"2026-04-01\"\n\"2026-04-02\"\n")

	// 2. Filtering Parquet -> Parquet via jq query preserves native DATE / TIMESTAMP logical types.
	rpq2 := invoke({"--to", "parquet", "select(.id == 2)", pq_f}); defer run_out_destroy(&rpq2)
	testing.expectf(t, rpq2.code == 0, "parquet -> parquet query failed: %s", rpq2.stderr)
	pq2_f := write_tmp_file(t, dir, "events2.parquet", transmute([]u8)rpq2.stdout); defer delete(pq2_f)

	rinsp2 := invoke({"inspect", "-c", pq2_f}); defer run_out_destroy(&rinsp2)
	testing.expect_value(t, rinsp2.code, 0)
	testing.expectf(t, strings.contains(rinsp2.stdout, `"logical_type":"DATE"`), "filtered parquet lost DATE: %s", rinsp2.stdout)
	testing.expectf(t, strings.contains(rinsp2.stdout, `"logical_type":"TIMESTAMP(MICROS, UTC)"`), "filtered parquet lost TIMESTAMP: %s", rinsp2.stdout)

	// 3. YAML 1.1 dates survive `--from yaml --yaml-schema 1.1 --to parquet .` as native Parquet DATE / TIMESTAMP.
	yaml_src := "- day: 2026-05-10\n  ts: 2026-05-10T09:00:00Z\n  label: alpha\n"
	yaml_f := write_tmp_file(t, dir, "events.yaml", transmute([]u8)yaml_src); defer delete(yaml_f)
	rypq := invoke({"--from", "yaml", "--yaml-schema", "1.1", "--to", "parquet", ".", yaml_f}); defer run_out_destroy(&rypq)
	testing.expectf(t, rypq.code == 0, "yaml 1.1 -> parquet failed: %s", rypq.stderr)
	ypq_f := write_tmp_file(t, dir, "yaml_events.parquet", transmute([]u8)rypq.stdout); defer delete(ypq_f)

	ryinsp := invoke({"inspect", "-c", ypq_f}); defer run_out_destroy(&ryinsp)
	testing.expect_value(t, ryinsp.code, 0)
	testing.expectf(t, strings.contains(ryinsp.stdout, `"logical_type":"DATE"`), "yaml parquet lost DATE: %s", ryinsp.stdout)
	testing.expectf(t, strings.contains(ryinsp.stdout, `"logical_type":"TIMESTAMP(MICROS, UTC)"`), "yaml parquet lost TIMESTAMP: %s", ryinsp.stdout)

	ryq := invoke({"-c", "{day, ts, label}", ypq_f}); defer run_out_destroy(&ryq)
	testing.expect_value(t, ryq.code, 0)
	testing.expect_value(t, ryq.stdout, "{\"day\":\"2026-05-10\",\"ts\":\"2026-05-10T09:00:00Z\",\"label\":\"alpha\"}\n")
}
