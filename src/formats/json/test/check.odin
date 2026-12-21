// Streaming `json.check` vs `check.check_document(json.build)` parity across JSON, JSONC, and JSON5.
package json_tests

import "core:testing"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/schema/check"
import "stury:testkit"

@(test)
test_json_check_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)
	plan := testkit.rules_compile_object_plan(t, {
		{name = "name", kinds = {.String}, rules = {min_length = 1}, required = true},
		{name = "age", kinds = {.Integer}, rules = {minimum = "0", maximum = "150"}, required = true},
	})
	defer check.plan_destroy(&plan)

	cases := [?]testkit.Check_Spec_Case(json.Spec){
		{.Json, `{"name": "Alice", "age": 30}`, true},
		{.Json, `{"age": 30, "name": "Alice"}`, true},
		{.Json, `{"name": "", "age": 30}`, false},
		{.Json, `{"name": "Alice", "age": 200}`, false},
		{.Json, `{"name": "Alice", "age": 30, "extra": true}`, false},
		{.Jsonc, "// comment\n{\"name\": \"Bob\", /* block */ \"age\": 42,}", true},
		{.Jsonc, `{"name": "Bob", /* bad age */ "age": -5}`, false},
		{.Json5, `{name: 'Charlie', age: 0x10,}`, true},
		{.Json5, `{name: 'Charlie', age: 'nope'}`, false},
	}
	testkit.check_parity_cases(
		t, &plan, cases[:],
		proc(s: json.Spec) -> ^tape.Reads { return json.reads(s) },
		proc(s: json.Spec) -> ^tape.Format { return json.as(s) },
		proc(src: []u8, p: ^check.Plan, spec: json.Spec, sink: ^check.Sink) -> check.Result {
			return json.check(src, p, spec, {}, sink)
		},
	)
	any_plan := testkit.rules_compile_object_plan(t, {})
	defer check.plan_destroy(&any_plan)
	huge := transmute([]u8)string(`{"x":[0,1,2,3,4,5,6,7,8,9,0,1,2,3,4,5,6,7,8,9,0,1,2,3,4,5,6,7,8,9]}`)
	for spec in json.Spec {
		for dups in ([2]tape.Duplicates{.Last, .Refuse}) {
			r := json.check(huge, &any_plan, spec, {dups = dups, budget = {nodes = 20}})
			testing.expectf(t, !r.valid && r.err.kind == .Exceeded, "%v/%v: %v", spec, dups, r)
		}
	}
}
