package jq_tests

import "core:strings"
import "core:testing"
import "stury:lang/jq"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:testkit"

// Tests for data reshaping, dedup, series, statistics, text, and date/duration builtins.

@(private, rodata)
DATA_BUILTINS := [?][3]string {
	// 1. Nested <-> flat reshaping (`flatten_keys`, `unflatten_keys`, `unsparsify`, `unnest`, `rename`, `rename_keys`, `fill_forward`, `fill_backward`, `prune`)
	{`flatten_keys`, `{"a":{"b":[1,2]},"c":{},"d":[]}`, `{"a.b.0":1,"a.b.1":2,"c":{},"d":[]}`},
	{`flatten_keys("/")`, `{"a":{"b":1}}`, `{"a/b":1}`},
	{`flatten_keys | unflatten_keys`, `{"a":{"b":[1,2],"c":"hi"}}`, `{"a":{"b":[1,2],"c":"hi"}}`},
	{`flatten_keys`, `{"":[1,2]}`, `{".0":1,".1":2}`},
	{`flatten_keys | unflatten_keys`, `{"":{"z":[null,{}]},"z":["hi"]}`, `{"":{"z":[null,{}]},"z":["hi"]}`},
	{`unflatten_keys("/")`, `{"a/b/0":"x","a/b/1":"y","id/42":"sparse"}`, `{"a":{"b":["x","y"]},"id":{"42":"sparse"}}`},
	{`unflatten_keys`, `{"a":{"0":"x"},"b.c":{"0":"y"}}`, `{"a":{"0":"x"},"b":{"c":{"0":"y"}}}`},
	{`unsparsify`, `[{"a":1},{"b":2,"a":null},{"c":3}]`, `[{"a":1,"b":null,"c":null},{"a":null,"b":2,"c":null},{"a":null,"b":null,"c":3}]`},
	{`unsparsify(0)`, `[{"a":1},{"b":2,"a":null}]`, `[{"a":1,"b":0},{"a":null,"b":2}]`},
	{`unnest("tags")`, `{"id":1,"tags":["a","b"]}`, `[{"id":1,"tags":"a"},{"id":1,"tags":"b"}]`},
	{`unnest("tags")`, `[{"id":1,"tags":["a","b"]},{"id":2,"tags":[]},{"id":3,"tags":"solo"}]`, `[{"id":1,"tags":"a"},{"id":1,"tags":"b"},{"id":3,"tags":"solo"}]`},
	{`rename({"a":"x","missing":"z"})`, `{"a":1,"b":2}`, `{"x":1,"b":2}`},
	{`rename({"b":"a"})`, `{"a":1,"b":2,"c":3}`, `{"a":2,"c":3}`},
	{`rename({"a":"b"})`, `{"a":1,"b":2}`, `{"b":1}`},
	{`rename({"a":"b","b":"a"})`, `{"a":1,"b":2}`, `{"b":1,"a":2}`},
	{`rename_keys(to_snake)`, `{"firstName":"Ada","HTTPPort":8080}`, `{"first_name":"Ada","http_port":8080}`},
	{`fill_forward`, `[null,1,null,2,null]`, `[null,1,1,2,2]`},
	{`fill_forward`, `[{"a":1,"b":null},{"a":null,"b":10},{"a":2,"b":null}]`, `[{"a":1,"b":null},{"a":1,"b":10},{"a":2,"b":10}]`},
	{`fill_backward`, `[null,1,null,2,null]`, `[1,1,2,2,null]`},
	{`fill_backward`, `[{"a":null,"b":1},{"a":10,"b":null},{"a":20,"b":2}]`, `[{"a":10,"b":1},{"a":10,"b":2},{"a":20,"b":2}]`},
	{`prune`, `{"a":{"b":null,"c":[]},"d":[null,1,{}],"e":false,"f":0}`, `{"d":[1],"e":false,"f":0}`},

	// 2. Order-preserving `dedup`, `chunk`, `partition`, `enumerate`, and always-on join helpers
	{`dedup`, `[3,1,2,1,3,4,2]`, `[3,1,2,4]`},
	{`dedup(.k)`, `[{"k":"b","v":1},{"k":"a","v":2},{"k":"b","v":3}]`, `[{"k":"b","v":1},{"k":"a","v":2}]`},
	{`[1, nan, nan, 2] | dedup | map(if isnan then "NaN" else . end)`, `null`, `[1,"NaN",2]`},
	{`chunk(2)`, `[1,2,3,4,5]`, `[[1,2],[3,4],[5]]`},
	{`chunk(3)`, `[]`, `[]`},
	{`chunk(9223372036854775807)`, `[1,2]`, `[[1,2]]`},
	{`partition(. % 2 == 0)`, `[1,2,3,4,5]`, `[[2,4],[1,3,5]]`},
	{`enumerate`, `["a","b","c"]`, `[[0,"a"],[1,"b"],[2,"c"]]`},
	{`[enumerate(.[])]`, `["x","y"]`, `[[0,"x"],[1,"y"]]`},
	{`group_by_key(.d) | lookup(.; "a") | map(.v)`, `[{"d":"b","v":1},{"d":"a","v":2},{"d":"a","v":3}]`, `[2,3]`},
	{`hash_join([{"id":1,"n":"Ada"},{"id":2,"n":"Bob"}]; .u; .id) | map({o:.[0].o,n:.[1].n})`, `[{"o":10,"u":2},{"o":11,"u":1}]`, `[{"o":10,"n":"Bob"},{"o":11,"n":"Ada"}]`},

	// 3. Running / series builtins (array & O(1) streaming generator forms)
	{`cumsum`, `[1,2,3,4]`, `[1,3,6,10]`},
	{`[cumsum(.[])]`, `[1,2.5,3]`, `[1,3.5,6.5]`},
	{`cummin`, `[5,3,4,1,2]`, `[5,3,3,1,1]`},
	{`[cummin(.[])]`, `[5,3,4,1]`, `[5,3,3,1]`},
	{`cummax`, `[1,4,2,5,3]`, `[1,4,4,5,5]`},
	{`[cummax(.[])]`, `[1,4,2,5]`, `[1,4,4,5]`},
	{`pct_change`, `[100,150,75]`, `[0.5,-0.5]`},
	{`[pct_change(.[])]`, `[0,10,20]`, `[null,1]`},

	// 4. Descriptive, tabular & bivariate statistics (including NaN/Inf and extreme-magnitude edge cases)
	{`summary | {count, min, p25, median, p75, max, mean, sum}`, `[1,2,3,4,5]`, `{"count":5,"min":1,"p25":2,"median":3,"p75":4,"max":5,"mean":3,"sum":15}`},
	{`summary | map({column_name, column_type, count, null_count, distinct_count, min, max})`, `[{"a":1,"b":"x"},{"a":3,"b":null},{"a":2,"b":"y"}]`, `[{"column_name":"a","column_type":"number","count":3,"null_count":0,"distinct_count":3,"min":1,"max":3},{"column_name":"b","column_type":"string","count":2,"null_count":1,"distinct_count":2,"min":"x","max":"y"}]`},
	{`[{"x":nan},{"x":nan}] | summary | .[0].distinct_count`, `null`, `1`},
	{`[infinite, infinite] | summary | [(.min|isinfinite), (.p25|isinfinite), (.median|isinfinite), (.p75|isinfinite), (.max|isinfinite)]`, `null`, `[true,true,true,true,true]`},
	{`histogram(2)`, `[0,1,2,8,9,10]`, `[{"lo":0,"hi":5,"count":3},{"lo":5,"hi":10,"count":3}]`},
	{`[-1e308, 1e308] | histogram(2) | map(.count)`, `null`, `[1,1]`},
	{`corr(.x; .y)`, `[{"x":1,"y":2},{"x":2,"y":4},{"x":3,"y":6}]`, `1`},
	{`[{"x":1e-100,"y":2e-100},{"x":2e-100,"y":4e-100},{"x":3e-100,"y":6e-100}] | corr(.x; .y) | round(6)`, `null`, `1`},
	{`[{"x":1e100,"y":2e100},{"x":2e100,"y":4e100},{"x":3e100,"y":6e100}] | corr(.x; .y) | round(6)`, `null`, `1`},
	{`cov(.x; .y)`, `[{"x":1,"y":2},{"x":2,"y":4},{"x":3,"y":6}]`, `1.3333333333333333`},
	{`linreg(.x; .y)`, `[{"x":1,"y":3},{"x":2,"y":5},{"x":3,"y":7}]`, `{"slope":2,"intercept":1,"r2":1}`},
	{`fractions`, `[1,3]`, `[0.25,0.75]`},
	{`zscore`, `[2,4,6]`, `[-1.224744871391589,0,1.224744871391589]`},
	{`minmax_scale`, `[10,20,30]`, `[0,0.5,1]`},
	{`[-1e308, 1e308] | minmax_scale`, `null`, `[0,1]`},
	{`[nan, 1, 2] | minmax_scale | map(isnan)`, `null`, `[true,true,true]`},
	{`iqr`, `[1,2,3,4,5]`, `2`},
	{`iqr`, `[]`, `null`},
	{`mad`, `[1,2,3,4,5]`, `1`},
	{`mode`, `["b","a","b","c","a","b"]`, `"b"`},
	{`[nan] | mode | isnan`, `null`, `true`},
	{`[1e308, -1e308] | summary | [.mean, (.stddev | isfinite)]`, `null`, `[0,true]`},
	{`[1e200, 2e200] | summary | (.stddev | isfinite)`, `null`, `true`},
	{`[{"a":1e308},{"a":-1e308}] | summary | .[0] | [.avg, (.stddev | isfinite)]`, `null`, `[0,true]`},
	{`[{"a":nan},{"a":1},{"a":3}] | summary | .[0] | [(.min|isnan), (.max|isnan), (.median|isnan)]`, `null`, `[true,true,true]`},
	{`[-1e308, 1e308] | quantile(0.5)`, `null`, `0`},
	{`[0, 1e308] | quantile(0.25)`, `null`, `2.5e+307`},
	{`[1, 100] | quantile(1e-16) > 1`, `null`, `true`},
	{`[-1e308, 1e308] | histogram(10) | all((.lo|isfinite) and (.hi|isfinite))`, `null`, `true`},
	{`[0, 5e-324] | [(histogram(2) | map(.count)), minmax_scale]`, `null`, `[[1,1],[0,1]]`},
	{`[1e308, 1e308] | [fractions, zscore]`, `null`, `[[0.5,0.5],[0,0]]`},
	{`[1e200, 2e200, 3e200] | zscore | map(round(6))`, `null`, `[-1.224745,0,1.224745]`},
	{`[infinite, 0, -infinite] | minmax_scale`, `null`, `[1,0.5,0]`},
	{`[{"x":nan,"y":5},{"x":1,"y":5}] | linreg(.x; .y) | .r2 | isnan`, `null`, `true`},
	{`[{"x":1e200,"y":1e200},{"x":2e200,"y":2e200}] | corr(.x; .y) | round(6)`, `null`, `1`},
	{`[([1e16,1,-1e16] | avg), ([1e308,1e308] | [avg, variance])]`, `null`, `[0.3333333333333333,[1e+308,0]]`},

	// 5. Numeric, text & type-inference helpers
	{`round(2)`, `3.14159`, `3.14`},
	{`round(0)`, `-2.5`, `-3`},
	{`round(-1)`, `125`, `130`},
	{`round(2)`, `9007199254740993`, `9007199254740993`},
	{`round(0)`, `0.49999999999999994`, `0`},
	{`round(0)`, `4503599627370497.0`, `4503599627370497`},
	{`(1e305 | round(-305)) == 1e305`, `null`, `true`},
	{`clamp(0; 10)`, `15`, `10`},
	{`clamp(0; 10)`, `-3`, `0`},
	{`clamp(0; 10)`, `7`, `7`},
	{`nan | clamp(0; 10) | isnan`, `null`, `true`},
	{`replace("a.b"; "X")`, `"a.b+axb+a.b"`, `"X+axb+X"`},
	{`infer_type`, `{"n":"42","f":" 3.14 ","b":"true","z":"null","s":"hello"}`, `{"n":42,"f":3.14,"b":true,"z":null,"s":"hello"}`},
	{`[to_snake, to_camel, to_kebab, to_pascal]`, `"HTTPServerPort"`, `["http_server_port","httpServerPort","http-server-port","HttpServerPort"]`},
	{`clean_whitespace`, `"  hello\t\n  world   ! "`, `"hello world !"`},
	{`[pad_left(5; "0"), pad_right(5; ".")]`, `"42"`, `["00042","42..."]`},

	// 6. Date bucketing & durations
	{`date_trunc("hour")`, `"2026-12-10T14:35:22Z"`, `"2026-12-10T14:00:00Z"`},
	{`date_trunc("week")`, `"2026-12-10T14:35:22Z"`, `"2026-12-07T00:00:00Z"`},
	{`date_trunc("day")`, `1796913322`, `"2026-12-10T00:00:00Z"`},
	{`[date_part("year"), date_part("month"), date_part("day"), date_part("dow"), date_part("hour")]`, `"2026-12-10T14:35:22Z"`, `[2026,12,10,4,14]`},
	{`parse_duration`, `"1h30m"`, `5400`},
	{`parse_duration`, `"-5m"`, `-300`},
	{`parse_duration`, `"500ms"`, `0.5`},
	{`parse_duration`, `"100ms200ms"`, `0.3`},
	{`parse_duration`, `"1000ms"`, `1`},
	{`parse_duration`, `"1h\t30m"`, `5400`},
	{`try parse_duration catch "err"`, `"500.s"`, `"err"`},
	{`format_duration`, `5400`, `"1h30m"`},
	{`format_duration`, `0`, `"0s"`},
	{`format_duration`, `-90`, `"-1m30s"`},
	{`format_duration`, `0.5`, `"500ms"`},

	// 7. Error guardrails & `builtins` invariants
	{`try chunk(0) catch "err"`, `[1,2]`, `"err"`},
	{`try histogram(0) catch "err"`, `[1,2]`, `"err"`},
	{`try clamp(10; 5) catch "err"`, `7`, `"err"`},
	{`try clamp(nan; 10) catch "err"`, `5`, `"err"`},
	{`try clamp(0; nan) catch "err"`, `5`, `"err"`},
	{`try ({} | iqr) catch "err"`, `null`, `"err"`},
	{`try (null | iqr) catch "err"`, `null`, `"err"`},
	{`try ({} | enumerate) catch "err"`, `null`, `"err"`},
	{`try unflatten_keys("") catch "err"`, `{"a":1}`, `"err"`},
	{`try date_trunc("century") catch "err"`, `"2026-12-10T00:00:00Z"`, `"err"`},
	{`try ("abc" | parse_duration) catch "err"`, `null`, `"err"`},
	{`try ("1e309s" | parse_duration) catch "err"`, `null`, `"err"`},
	{`try (1e20 | format_duration) catch "err"`, `null`, `"err"`},
	{`try decode("json") catch "no-codec"`, `"{}"`, `"no-codec"`},
	{`builtins | (length == (unique | length)) and (any(.[:1] == "_") | not)`, `null`, `true`},
	{`builtins | contains(["patch/1", "merge_patch/1"])`, `null`, `true`},

	// 8. RFC 6902 `patch/1` and RFC 7396 `merge_patch/1`
	{`patch([{"op":"add","path":"/b","value":2}])`, `{"a":1}`, `{"a":1,"b":2}`},
	{`patch([{"op":"replace","path":"/a","value":9}])`, `{"a":1,"b":2}`, `{"a":9,"b":2}`},
	{`patch([{"op":"remove","path":"/a"}])`, `{"a":1,"b":2}`, `{"b":2}`},
	{`patch([{"op":"move","from":"/a","path":"/c"}])`, `{"a":1,"b":2}`, `{"b":2,"c":1}`},
	{`patch([{"op":"copy","from":"/a","path":"/c"}])`, `{"a":[1,2]}`, `{"a":[1,2],"c":[1,2]}`},
	{`patch([{"op":"test","path":"/a","value":1},{"op":"replace","path":"/a","value":2}])`, `{"a":1}`, `{"a":2}`},
	{`patch([{"op":"add","path":"/items/-","value":3},{"op":"add","path":"/items/0","value":0}])`, `{"items":[1,2]}`, `{"items":[0,1,2,3]}`},
	{`. as $orig | [(try patch([{"op":"replace","path":"/a","value":99},{"op":"test","path":"/b","value":0}]) catch .), $orig]`, `{"a":1,"b":2}`, `["patch test failed",{"a":1,"b":2}]`},
	{`try patch({"op":"add","path":"/a","value":1}) catch .`, `{}`, `"JSON Patch must be an array"`},
	{`try patch([{"op":"remove","path":"/missing"}]) catch .`, `{"a":1}`, `"target object member does not exist"`},
	{`[patch([{"op":"add","path":"/x","value":1}], [{"op":"add","path":"/y","value":2}])]`, `{"a":0}`, `[{"a":0,"x":1},{"a":0,"y":2}]`},
	{`merge_patch({"a":{"c":3,"b":null},"d":4})`, `{"a":{"b":1,"keep":2},"e":5}`, `{"a":{"keep":2,"c":3},"e":5,"d":4}`},
	{`merge_patch({"arr":[3,4]})`, `{"arr":[1,2],"k":1}`, `{"arr":[3,4],"k":1}`},
	{`merge_patch("replaced")`, `{"a":1}`, `"replaced"`},
	{`merge_patch({"a":1})`, `42`, `{"a":1}`},
	{`merge_patch([1,2])`, `{"a":1}`, `[1,2]`},
	{`[merge_patch({"a":1}, {"a":2})]`, `{"a":0}`, `[{"a":1},{"a":2}]`},
}

@(test)
data_builtins_reshape_dedup_series_stats_text_time :: proc(t: ^testing.T) {
	testkit.deadline(t)
	run_case_table(t, "data_builtins", DATA_BUILTINS[:])
}

@(test)
data_builtins_deep_nesting_and_static_paths :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Iterative `prune`, `infer_type`, `flatten_keys`, `unflatten_keys` handle deep nesting without stack overflow.
	depth := 120
	b := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&b)
	for _ in 0 ..< depth {
		strings.write_string(&b, `{"a":`)
	}
	strings.write_string(&b, `"42"`)
	for _ in 0 ..< depth {
		strings.write_byte(&b, '}')
	}
	deep_json := strings.to_string(b)

	cases := [?][3]string {
		{`infer_type | flatten_keys | [.[]][0]`, deep_json, `42`},
		{`prune | flatten_keys | unflatten_keys | flatten_keys | [.[]][0]`, deep_json, `"42"`},
	}
	run_case_table(t, "deep_data_builtins", cases[:])

	// `static_paths` walks element-level prelude builtins without false root-field paths.
	{
		prog, errs := jq.compile(`dedup(.id) | partition(.active) | rename_keys(to_snake)`, {}, context.allocator)
		defer jq.destroy_program(prog)
		testing.expect_value(t, len(errs), 0)
		paths, perr := jq.static_paths(prog, context.allocator)
		defer query.destroy_demand_paths(paths, context.allocator)
		testing.expect_value(t, perr, nil)
		// Every collected path from `dedup(.id)` must start with `tape.All{}` (not bare `tape.Name("id")`).
		saw_id := false
		for p in paths {
			if len(p.steps) > 0 {
				_, is_all := p.steps[0].(tape.All)
				testing.expectf(t, is_all, "unexpected root step in static_paths: %v", p.steps)
				if len(p.steps) == 2 {
					if nm, ok := p.steps[1].(tape.Name); ok && string(nm) == "id" {
						saw_id = true
					}
				}
			}
		}
		testing.expect(t, saw_id, "expected [].id in static_paths for dedup(.id)")
	}

	// `patch/1` and `merge_patch/1` demand `.Whole` on `.`.
	for expr in ([2]string{`patch([{"op":"add","path":"/b","value":1}])`, `merge_patch({"b":1})`}) {
		prog, errs := jq.compile(expr, {}, context.allocator)
		defer jq.destroy_program(prog)
		testing.expect_value(t, len(errs), 0)
		plan := jq.analyze(prog, {}, context.allocator)
		defer jq.destroy_plan(&plan)
		testing.expect_value(t, plan.main.mode, query.Demand_Mode.Whole)
	}
}
