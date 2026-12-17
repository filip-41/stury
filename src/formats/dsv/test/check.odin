// Streaming `dsv.check` vs `check.check_document(dsv.build)` parity across CSV, TSV, and Plain.
package dsv_tests

import "core:testing"
import "stury:formats/dsv"
import "stury:lib/core/tape"
import "stury:lib/schema/check"
import "stury:testkit"

@(test)
test_dsv_check_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)
	plan := testkit.rules_compile_rows_plan(t, {
		{name = "name", kinds = {.String}, rules = {min_length = 1}, required = true},
		{name = "score", kinds = {.Integer}, rules = {minimum = "0", maximum = "100"}, required = true},
	})
	defer check.plan_destroy(&plan)

	cases := [?]testkit.Check_Spec_Case(dsv.Spec){
		{.Csv, "name,score\nAlice,95\nBob,80\n", true},
		{.Tsv, "name\tscore\nAlice\t100\nBob\t0\n", true},
		{.Plain, "name,score\nAlice,42\n", true},
		{.Csv, "name,score\nAlice,150\n", false},
		{.Csv, "name,score\n,50\n", false},
		{.Tsv, "name\tscore\nAlice\tnope\n", false},
	}
	testkit.check_parity_cases(
		t, &plan, cases[:],
		proc(s: dsv.Spec) -> ^tape.Reads { return dsv.reads(s) },
		proc(s: dsv.Spec) -> ^tape.Format { return dsv.as(s) },
		proc(src: []u8, p: ^check.Plan, spec: dsv.Spec, sink: ^check.Sink) -> check.Result {
			return dsv.check(src, p, spec, {format = tape.Dsv_Options{infer = true}}, sink, context.allocator)
		},
		build_opts = {format = tape.Dsv_Options{infer = true}},
	)

	// Foreign format options in `opts.format` are refused with `.Bad_Option` / `"format"`.
	bad_fmt := dsv.check(transmute([]u8)string("name,score\nAlice,95\n"), &plan, .Csv, {format = tape.Sheet_Options{}})
	testing.expect(t, !bad_fmt.valid && bad_fmt.err.kind == .Bad_Option && bad_fmt.err.keyword == "format")
	testing.expect_value(t, bad_fmt.err.walk_err, tape.Error(tape.Bad_Option{"format"}))
}
