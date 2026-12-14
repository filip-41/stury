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
			return dsv.check(src, p, spec, {}, sink, context.allocator, {infer = true})
		},
		build_opts = {format = tape.Dsv_Options{infer = true}},
	)
}
