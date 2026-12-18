package engine_tests

import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:engine"
import "stury:formats/cbor"
import "stury:formats/json"
import "stury:formats/toml"
import "stury:formats/yaml"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:testkit"

@(private = "file")
clone_fold_steps :: proc(steps: []tape.Step) -> []tape.Step {
	if len(steps) == 0 {
		return nil
	}
	out := make([]tape.Step, len(steps))
	copy(out, steps)
	return out
}

@(private = "file")
make_fold_plan :: proc(
	kind: query.Fold_Kind,
	source: query.Fold_Source,
	prefix: []tape.Step = nil,
	field_path: []tape.Step = nil,
	index: i64 = 0,
	pred: ^query.Conditional_Whole = nil,
	absent_on_empty := false,
) -> query.Plan {
	return {
		main = {mode = .Whole},
		hints = {
			fold = {
				kind            = kind,
				source          = source,
				prefix          = clone_fold_steps(prefix),
				field_path      = clone_fold_steps(field_path),
				index           = index,
				pred            = pred,
				absent_on_empty = absent_on_empty,
			},
		},
		allocator = context.allocator,
	}
}

@(private = "file")
make_fast_gt_pred :: proc(field: string, threshold: i64) -> ^query.Conditional_Whole {
	cw := new(query.Conditional_Whole)
	cw.active = true
	ops := make([]query.Cond_Op, 1)
	path := make([]tape.Step, 1)
	path[0] = tape.Name(field)
	ops[0] = {
		kind = .Compare,
		cmp  = {
			path    = path,
			op      = .Gt,
			literal = query.int_value(threshold),
		},
	}
	cw.pred_ops = ops
	raw_paths := [1][]tape.Step{path}
	grains := [1]tape.Grain{.Whole}
	d, derr := tape.demand_of(raw_paths[:], grains[:], nil, false, context.allocator)
	if derr == nil {
		cw.pred_demand = {mode = .Partial, demand = d, allocator = context.allocator}
	}
	return cw
}

@(private = "file")
make_callback_pred :: proc() -> ^query.Conditional_Whole {
	cw := new(query.Conditional_Whole)
	cw.active = true
	return cw
}

@(private = "file")
fold_eval_doc_json :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
	_ = ctx
	_ = meta
	if doc == nil || len(doc.nodes) == 0 {
		return .None if engine.emit_bytes(emit, transmute([]u8)string("null")) else .Stopped
	}
	text, _, werr := json.write(doc, .Json, {}, context.allocator)
	if werr != nil {
		return .Write_Error
	}
	defer delete(text)
	return .None if engine.emit_bytes(emit, text) else .Stopped
}

@(private = "file")
Fold_Pred_Ctx :: struct {
	field: string,
	limit: i64,
	calls: int,
}

@(private = "file")
fold_pred_callback :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta) -> (bool, engine.Exec_Error) {
	_ = meta
	c := (^Fold_Pred_Ctx)(ctx)
	c.calls += 1
	r := tape.Reader{doc = doc}
	node, pres := tape.root(r)
	if pres != .Found {
		return false, .None
	}
	val, vp := tape.member(r, node, c.field)
	if vp != .Found || doc.nodes[val].kind != .Number {
		return false, .None
	}
	num, ok := tape.node_number(doc, val)
	if !ok {
		return false, .None
	}
	#partial switch num.kind {
	case .Int:
		return i64(num.bits) > c.limit, .None
	case .Uint:
		return c.limit < 0 || num.bits > u64(c.limit), .None
	case .Float:
		return transmute(f64)num.bits > f64(c.limit), .None
	}
	return false, .None
}

@(private = "file")
run_fold_extra :: proc(
	t: ^testing.T,
	plan: ^query.Plan,
	framing: engine.Framing,
	src: []u8,
	opts := engine.Exec_Options{},
	spec: engine.Spec = json.Spec.Json,
) -> (res: engine.Exec_Result, out: string) {
	dec := engine.decide(plan, spec, framing, {avail_callbacks = {.Specified, .Eval_Each, .Eval_Pred}})
	testing.expectf(t, dec.kind == .Fold, "expected Fold route, got %v", dec.kind)
	sb := strings.builder_make()
	opts := opts
	opts.emit = {fn = sb_emit, data = &sb}
	res = engine.execute(plan, &dec, src, opts)
	return res, strings.to_string(sb)
}

@(private = "file")
fold_emit_total :: proc(ctx: rawptr, total: u64, emit: engine.Emitter) -> engine.Exec_Error {
	_ = ctx
	buf: [32]u8 = ---
	text := fmt.bprintf(buf[:], "%d", total)
	if !engine.emit_bytes(emit, transmute([]u8)text) {
		return .Stopped
	}
	return .None
}

@(test)
fold_first_if_ndjson_and_array_prefix :: proc(t: ^testing.T) {
	testkit.deadline(t)

	ndjson := transmute([]u8)string(
		`{"id":1,"x":1}` + "\n" +
		`{"id":2,"x":7}` + "\n" +
		`{"id":3,"x":9}` + "\n",
	)
	prefix := [1]tape.Step{tape.Name("items")}
	arr := transmute([]u8)string(`{"items":[{"id":1,"x":1},{"id":2,"x":7},{"id":3,"x":9}]}`)

	// 1. NDJSON match late, stop at first match.
	{
		p := make_fold_plan(.First_If, .Records, pred = make_fast_gt_pred("x", 5))
		defer query.destroy_plan(&p)
		res, out := run_fold_extra(t, &p, .Lines, ndjson, {eval_each = fold_eval_doc_json})
		defer delete(out)
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, out, `{"id":2,"x":7}`)
		testing.expect_value(t, res.records, u64(2))
	}

	// 2. Match early with stop_early: trailing malformed JSON is not read past the match.
	{
		early := transmute([]u8)string("{\"id\":1,\"x\":9}\n{bad\n")
		p := make_fold_plan(.First_If, .Records, pred = make_fast_gt_pred("x", 5))
		defer query.destroy_plan(&p)
		res, out := run_fold_extra(t, &p, .Lines, early, {eval_each = fold_eval_doc_json, read = {stop_early = true}})
		defer delete(out)
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, out, `{"id":1,"x":9}`)
		testing.expect_value(t, res.records, u64(1))
	}

	// 3. Single-document Array_Prefix.
	{
		p := make_fold_plan(.First_If, .Array_Prefix, prefix = prefix[:], pred = make_fast_gt_pred("x", 5))
		defer query.destroy_plan(&p)
		res, out := run_fold_extra(t, &p, .Single, arr, {eval_each = fold_eval_doc_json})
		defer delete(out)
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, out, `{"id":2,"x":7}`)
	}

	// 4. No match: absent_on_empty=true suppresses output; false emits null.
	{
		none := transmute([]u8)string("{\"x\":1}\n{\"x\":2}\n")
		p_abs := make_fold_plan(.First_If, .Records, pred = make_fast_gt_pred("x", 5), absent_on_empty = true)
		defer query.destroy_plan(&p_abs)
		res_a, out_a := run_fold_extra(t, &p_abs, .Lines, none, {eval_each = fold_eval_doc_json})
		defer delete(out_a)
		testing.expect_value(t, res_a.err, engine.Exec_Error.None)
		testing.expect_value(t, out_a, "")
		testing.expect_value(t, res_a.emitted, u64(0))

		p_null := make_fold_plan(.First_If, .Records, pred = make_fast_gt_pred("x", 5), absent_on_empty = false)
		defer query.destroy_plan(&p_null)
		res_n, out_n := run_fold_extra(t, &p_null, .Lines, none, {eval_each = fold_eval_doc_json})
		defer delete(out_n)
		testing.expect_value(t, res_n.err, engine.Exec_Error.None)
		testing.expect_value(t, out_n, "null")
		testing.expect_value(t, res_n.emitted, u64(1))

		// Empty input follows the same policy.
		arr_empty := transmute([]u8)string(`{"items":[]}`)
		p_arr_abs := make_fold_plan(.First_If, .Array_Prefix, prefix = prefix[:], pred = make_fast_gt_pred("x", 5), absent_on_empty = true)
		defer query.destroy_plan(&p_arr_abs)
		res_ea, out_ea := run_fold_extra(t, &p_arr_abs, .Single, arr_empty, {eval_each = fold_eval_doc_json})
		defer delete(out_ea)
		testing.expect_value(t, res_ea.err, engine.Exec_Error.None)
		testing.expect_value(t, out_ea, "")

		p_arr_null := make_fold_plan(.First_If, .Array_Prefix, prefix = prefix[:], pred = make_fast_gt_pred("x", 5), absent_on_empty = false)
		defer query.destroy_plan(&p_arr_null)
		res_en, out_en := run_fold_extra(t, &p_arr_null, .Single, arr_empty, {eval_each = fold_eval_doc_json})
		defer delete(out_en)
		testing.expect_value(t, res_en.err, engine.Exec_Error.None)
		testing.expect_value(t, out_en, "null")
	}

	// 5. Malformed JSON before the match reports Read_Error and emits nothing.
	{
		bad_before := transmute([]u8)string("{\"x\":1}\n{bad\n{\"x\":9}\n")
		p := make_fold_plan(.First_If, .Records, pred = make_fast_gt_pred("x", 5))
		defer query.destroy_plan(&p)
		res, out := run_fold_extra(t, &p, .Lines, bad_before, {eval_each = fold_eval_doc_json})
		defer delete(out)
		testing.expect_value(t, res.err, engine.Exec_Error.Read_Error)
		testing.expect_value(t, out, "")
	}

	// 5b. Malformed trailing JSON after a match is refused unless stop_early is set, including records
	// scanned in the same batch past the match.
	{
		bad_tail := transmute([]u8)string("{\"id\":1,\"x\":9}\n{bad\n")
		p := make_fold_plan(.First_If, .Records, pred = make_fast_gt_pred("x", 5))
		defer query.destroy_plan(&p)
		res, out := run_fold_extra(t, &p, .Lines, bad_tail, {eval_each = fold_eval_doc_json})
		defer delete(out)
		testing.expect_value(t, res.err, engine.Exec_Error.Read_Error)
		testing.expect_value(t, out, "")

		bad_batch_tail := transmute([]u8)string(
			`{"id":1,"x":1}` + "\n" +
			`{"id":2,"x":9}` + "\n" +
			"{bad\n" +
			`{"id":4,"x":4}` + "\n",
		)
		p2 := make_fold_plan(.First_If, .Records, pred = make_fast_gt_pred("x", 5))
		defer query.destroy_plan(&p2)
		res2, out2 := run_fold_extra(t, &p2, .Lines, bad_batch_tail, {eval_each = fold_eval_doc_json})
		defer delete(out2)
		testing.expect_value(t, res2.err, engine.Exec_Error.Read_Error)
		testing.expect_value(t, out2, "")

		// stop_early stops after the first 8-record batch once matched.
		early_batch := transmute([]u8)string(
			`{"id":1,"x":1}` + "\n" +
			`{"id":2,"x":9}` + "\n" +
			"{bad\n" +
			`{"id":4,"x":4}` + "\n",
		)
		p3 := make_fold_plan(.First_If, .Records, pred = make_fast_gt_pred("x", 5))
		defer query.destroy_plan(&p3)
		res3, out3 := run_fold_extra(t, &p3, .Lines, early_batch, {eval_each = fold_eval_doc_json, stop_early = true})
		defer delete(out3)
		testing.expect_value(t, res3.err, engine.Exec_Error.None)
		testing.expect_value(t, out3, `{"id":2,"x":9}`)
	}

	// 5c. Array prefix malformed trailing element is refused unless stop_early is set.
	{
		bad_arr := transmute([]u8)string(`{"items":[{"id":1,"x":9},{"id":2,"x":1},{"x":}]}`)
		p := make_fold_plan(.First_If, .Array_Prefix, prefix = prefix[:], pred = make_fast_gt_pred("x", 5))
		defer query.destroy_plan(&p)
		res, out := run_fold_extra(t, &p, .Single, bad_arr, {eval_each = fold_eval_doc_json})
		defer delete(out)
		testing.expect_value(t, res.err, engine.Exec_Error.Read_Error)
		testing.expect_value(t, out, "")

		p2 := make_fold_plan(.First_If, .Array_Prefix, prefix = prefix[:], pred = make_fast_gt_pred("x", 5))
		defer query.destroy_plan(&p2)
		res2, out2 := run_fold_extra(t, &p2, .Single, bad_arr, {eval_each = fold_eval_doc_json, stop_early = true})
		defer delete(out2)
		testing.expect_value(t, res2.err, engine.Exec_Error.None)
		testing.expect_value(t, out2, `{"id":1,"x":9}`)
	}

	// 6. Non-fast predicate uses opts.pred_eval callback.
	{
		p := make_fold_plan(.First_If, .Records, pred = make_callback_pred())
		defer query.destroy_plan(&p)
		ctx := Fold_Pred_Ctx{field = "x", limit = 5}
		res, out := run_fold_extra(t, &p, .Lines, ndjson, {
			eval_each = fold_eval_doc_json,
			pred_eval = fold_pred_callback,
			pred_ctx   = &ctx,
		})
		defer delete(out)
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, out, `{"id":2,"x":7}`)
		testing.expect_value(t, ctx.calls, 2)
	}
}

@(test)
fold_aggregates_ndjson_and_array_prefix :: proc(t: ^testing.T) {
	testkit.deadline(t)
	path := [1]tape.Step{tape.Name("x")}
	items := [1]tape.Step{tape.Name("items")}

	// 1. Sum/Avg skip null and missing fields, exact i64 fast path.
	{
		src := transmute([]u8)string(
			`{"x":1}` + "\n" +
			`{"x":2}` + "\n" +
			`{"x":null}` + "\n" +
			`{"y":99}` + "\n" +
			`{"x":3}` + "\n",
		)
		for tc in ([?]struct {
			kind: query.Fold_Kind,
			want: string,
		}{
			{.Sum, "6"},
			{.Avg, "2"},
		}) {
			p := make_fold_plan(tc.kind, .Records, field_path = path[:])
			defer query.destroy_plan(&p)
			res, out := run_fold_extra(t, &p, .Lines, src)
			defer delete(out)
			testing.expect_value(t, res.err, engine.Exec_Error.None)
			testing.expect_value(t, out, tc.want)
			testing.expect_value(t, res.records, u64(5))
		}
	}

	// 2. Exact large i64 sum and fractional average.
	{
		large := transmute([]u8)string("{\"x\":9223372036854775800}\n{\"x\":7}\n")
		p_sum := make_fold_plan(.Sum, .Records, field_path = path[:])
		defer query.destroy_plan(&p_sum)
		res_s, out_s := run_fold_extra(t, &p_sum, .Lines, large)
		defer delete(out_s)
		testing.expect_value(t, res_s.err, engine.Exec_Error.None)
		testing.expect_value(t, out_s, "9223372036854775807")

		frac := transmute([]u8)string("{\"x\":1}\n{\"x\":2}\n")
		p_avg := make_fold_plan(.Avg, .Records, field_path = path[:])
		defer query.destroy_plan(&p_avg)
		res_a, out_a := run_fold_extra(t, &p_avg, .Lines, frac)
		defer delete(out_a)
		testing.expect_value(t, res_a.err, engine.Exec_Error.None)
		testing.expect_value(t, out_a, "1.5")
	}

	// 3. Neumaier compensated floating summation: [1e16, 1.0, -1e16] -> 1.
	{
		cancel := transmute([]u8)string("{\"x\":1e16}\n{\"x\":1.0}\n{\"x\":-1e16}\n")
		p := make_fold_plan(.Sum, .Records, field_path = path[:])
		defer query.destroy_plan(&p)
		res, out := run_fold_extra(t, &p, .Lines, cancel)
		defer delete(out)
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, out, "1")
	}

	// 4. Min/Max over numbers and strings, skipping null/missing.
	{
		nums := transmute([]u8)string("{\"x\":3}\n{\"x\":-1}\n{\"x\":null}\n{\"y\":9}\n{\"x\":2}\n")
		for tc in ([?]struct {
			kind: query.Fold_Kind,
			want: string,
		}{
			{.Min, "-1"},
			{.Max, "3"},
		}) {
			p := make_fold_plan(tc.kind, .Records, field_path = path[:])
			defer query.destroy_plan(&p)
			res, out := run_fold_extra(t, &p, .Lines, nums)
			defer delete(out)
			testing.expect_value(t, res.err, engine.Exec_Error.None)
			testing.expect_value(t, out, tc.want)
		}

		strs := transmute([]u8)string("{\"x\":\"b\"}\n{\"x\":\"a\"}\n{\"x\":\"c\"}\n")
		p_min := make_fold_plan(.Min, .Records, field_path = path[:])
		defer query.destroy_plan(&p_min)
		res_m, out_m := run_fold_extra(t, &p_min, .Lines, strs)
		defer delete(out_m)
		testing.expect_value(t, res_m.err, engine.Exec_Error.None)
		testing.expect_value(t, out_m, `"a"`)

		p_max := make_fold_plan(.Max, .Records, field_path = path[:])
		defer query.destroy_plan(&p_max)
		res_x, out_x := run_fold_extra(t, &p_max, .Lines, strs)
		defer delete(out_x)
		testing.expect_value(t, res_x.err, engine.Exec_Error.None)
		testing.expect_value(t, out_x, `"c"`)
	}

	// 5. Whole-element mode (empty field_path) over NDJSON numbers and single-doc arrays.
	{
		nums := transmute([]u8)string("1\n2\n3\n")
		for tc in ([?]struct {
			kind: query.Fold_Kind,
			want: string,
		}{
			{.Sum, "6"},
			{.Avg, "2"},
			{.Min, "1"},
			{.Max, "3"},
		}) {
			p := make_fold_plan(tc.kind, .Records)
			defer query.destroy_plan(&p)
			res, out := run_fold_extra(t, &p, .Lines, nums)
			defer delete(out)
			testing.expect_value(t, res.err, engine.Exec_Error.None)
			testing.expect_value(t, out, tc.want)
		}
	}

	// 6. Single-document Array_Prefix with field_path and whole-element root array.
	{
		arr := transmute([]u8)string(`{"items":[{"x":10},{"x":20},{"x":null},{"y":1}]}`)
		for tc in ([?]struct {
			kind: query.Fold_Kind,
			want: string,
		}{
			{.Sum, "30"},
			{.Avg, "15"},
			{.Min, "10"},
			{.Max, "20"},
		}) {
			p := make_fold_plan(tc.kind, .Array_Prefix, prefix = items[:], field_path = path[:])
			defer query.destroy_plan(&p)
			res, out := run_fold_extra(t, &p, .Single, arr)
			defer delete(out)
			testing.expect_value(t, res.err, engine.Exec_Error.None)
			testing.expect_value(t, out, tc.want)
		}

		root_arr := transmute([]u8)string(`[4,1,9]`)
		p_root := make_fold_plan(.Max, .Array_Prefix)
		defer query.destroy_plan(&p_root)
		res_r, out_r := run_fold_extra(t, &p_root, .Single, root_arr)
		defer delete(out_r)
		testing.expect_value(t, res_r.err, engine.Exec_Error.None)
		testing.expect_value(t, out_r, "9")
	}

	// 7. Empty input and empty array emit null.
	{
		p_sum := make_fold_plan(.Sum, .Records, field_path = path[:])
		defer query.destroy_plan(&p_sum)
		res_s, out_s := run_fold_extra(t, &p_sum, .Lines, nil)
		defer delete(out_s)
		testing.expect_value(t, res_s.err, engine.Exec_Error.None)
		testing.expect_value(t, out_s, "null")

		p_avg := make_fold_plan(.Avg, .Records, field_path = path[:])
		defer query.destroy_plan(&p_avg)
		res_a, out_a := run_fold_extra(t, &p_avg, .Lines, transmute([]u8)string(""))
		defer delete(out_a)
		testing.expect_value(t, res_a.err, engine.Exec_Error.None)
		testing.expect_value(t, out_a, "null")

		p_min := make_fold_plan(.Min, .Array_Prefix, prefix = items[:], field_path = path[:])
		defer query.destroy_plan(&p_min)
		res_m, out_m := run_fold_extra(t, &p_min, .Single, transmute([]u8)string(`{"items":[]}`))
		defer delete(out_m)
		testing.expect_value(t, res_m.err, engine.Exec_Error.None)
		testing.expect_value(t, out_m, "null")

		p_max := make_fold_plan(.Max, .Array_Prefix)
		defer query.destroy_plan(&p_max)
		res_x, out_x := run_fold_extra(t, &p_max, .Single, transmute([]u8)string(`[]`))
		defer delete(out_x)
		testing.expect_value(t, res_x.err, engine.Exec_Error.None)
		testing.expect_value(t, out_x, "null")
	}

	// 8. Malformed trailing JSON errors with zero output.
	{
		bad := transmute([]u8)string("{\"x\":1}\n{\"x\":2}\n{bad\n")
		for kind in ([?]query.Fold_Kind{.Sum, .Avg, .Min, .Max}) {
			p := make_fold_plan(kind, .Records, field_path = path[:])
			defer query.destroy_plan(&p)
			res, out := run_fold_extra(t, &p, .Lines, bad)
			defer delete(out)
			testing.expect_value(t, res.err, engine.Exec_Error.Read_Error)
			testing.expect_value(t, out, "")
		}
		bad_arr := transmute([]u8)string(`{"items":[{"x":1},{"x":2},{"x":}]}`)
		p := make_fold_plan(.Sum, .Array_Prefix, prefix = items[:], field_path = path[:])
		defer query.destroy_plan(&p)
		res, out := run_fold_extra(t, &p, .Single, bad_arr)
		defer delete(out)
		testing.expect_value(t, res.err, engine.Exec_Error.Read_Error)
		testing.expect_value(t, out, "")
	}

	// 9. Non-numeric value falls back through fold_fallback cleanly (slurp reports Tainted, 0 bytes).
	{
		mixed := transmute([]u8)string("{\"x\":1}\n{\"x\":\"nope\"}\n")
		p := make_fold_plan(.Sum, .Records, field_path = path[:])
		defer query.destroy_plan(&p)
		dec := engine.decide(&p, json.Spec.Json, .Lines, {slurp = true})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Fold)
		sb := strings.builder_make()
		res := engine.execute(&p, &dec, mixed, {emit = {fn = sb_emit, data = &sb}})
		out := strings.to_string(sb)
		defer delete(out)
		testing.expect_value(t, res.err, engine.Exec_Error.Tainted)
		testing.expect_value(t, out, "")
	}
}

@(test)
fold_aggregates_fallback_on_mixed_kinds_and_dates :: proc(t: ^testing.T) {
	testkit.deadline(t)
	path := [1]tape.Step{tape.Name("x")}

	// Mixed scalar kinds must fall back to the evaluator rather than compare raw number vs string.
	mixed := transmute([]u8)string("{\"x\":1}\n{\"x\":\"a\"}\n")
	for kind in ([?]query.Fold_Kind{.Sum, .Avg, .Min, .Max}) {
		p := make_fold_plan(kind, .Records, field_path = path[:])
		defer query.destroy_plan(&p)
		res, out := run_fold_extra(t, &p, .Lines, mixed)
		defer delete(out)
		testing.expectf(t, res.err == engine.Exec_Error.Tainted, "kind %v: expected fallback Tainted, got %v", kind, res.err)
		testing.expect_value(t, out, "")
	}

	// Date-tagged strings fall back so canonical temporal ordering is not bypassed by byte compare.
	date_toml := transmute([]u8)string(
		"a = 2026-01-01T00:00:00+02:00\n" +
		"b = 2025-12-31T23:00:00Z\n",
	)
	for kind in ([?]query.Fold_Kind{.Min, .Max}) {
		p := make_fold_plan(kind, .Records)
		defer query.destroy_plan(&p)
		res, out := run_fold_extra(t, &p, .Members, date_toml, {}, toml.Spec.Toml_1_0)
		defer delete(out)
		testing.expectf(t, res.err == engine.Exec_Error.Tainted, "date kind %v: expected fallback Tainted, got %v", kind, res.err)
		testing.expect_value(t, out, "")
	}

	// Plain strings still take the fast fold path.
	plain_toml := transmute([]u8)string("a = \"b\"\nb = \"a\"\n")
	{
		p := make_fold_plan(.Min, .Records)
		defer query.destroy_plan(&p)
		res, out := run_fold_extra(t, &p, .Members, plain_toml, {}, toml.Spec.Toml_1_0)
		defer delete(out)
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, out, `"a"`)
	}

	// >64-bit JSON integers in Min/Max must fall back instead of comparing/emitting rounded f64 values.
	big_ints := transmute([]u8)string(
		"{\"x\":18446744073709551616}\n" +
		"{\"x\":18446744073709551617}\n",
	)
	for kind in ([?]query.Fold_Kind{.Min, .Max}) {
		p := make_fold_plan(kind, .Records, field_path = path[:])
		defer query.destroy_plan(&p)
		res, out := run_fold_extra(t, &p, .Lines, big_ints)
		defer delete(out)
		testing.expectf(t, res.err == engine.Exec_Error.Tainted, "big int kind %v: expected fallback Tainted, got %v (out=%q)", kind, res.err, out)
		testing.expect_value(t, out, "")
	}

	// YAML !!timestamp (YAML 1.2 .Tag fact) in Min/Max must keep facts and fall back cleanly.
	yaml_ts := transmute([]u8)string(
		"---\nx: !!timestamp 2026-01-01T00:00:00+02:00\n" +
		"---\nx: !!timestamp 2025-12-31T23:00:00Z\n",
	)
	for kind in ([?]query.Fold_Kind{.Min, .Max}) {
		p := make_fold_plan(kind, .Records, field_path = path[:])
		defer query.destroy_plan(&p)
		res, out := run_fold_extra(t, &p, .Concatenated, yaml_ts, {}, yaml.Spec.Yaml_1_2)
		defer delete(out)
		testing.expectf(t, res.err == engine.Exec_Error.Tainted, "yaml ts kind %v: expected fallback Tainted, got %v (out=%q)", kind, res.err, out)
		testing.expect_value(t, out, "")
	}

	// CBOR tag 0 (RFC 3339 date-time string) in Min/Max must keep .Tag_Number facts and fall back cleanly.
	// Concatenated CBOR items: 0xc0 (tag 0) + 0x74 (20-byte text) "2026-01-01T00:00:00Z" (twice).
	cbor_ts_buf := make([dynamic]u8, 0, 64, context.temp_allocator)
	for ts in ([?]string{"2026-01-01T00:00:00+02:00", "2025-12-31T23:00:00Z"}) {
		append(&cbor_ts_buf, 0xC0) // major 6, tag 0
		if len(ts) < 24 {
			append(&cbor_ts_buf, 0x60 | u8(len(ts)))
		} else {
			append(&cbor_ts_buf, 0x78, u8(len(ts)))
		}
		append(&cbor_ts_buf, ..transmute([]u8)ts)
	}
	for kind in ([?]query.Fold_Kind{.Min, .Max}) {
		p := make_fold_plan(kind, .Records)
		defer query.destroy_plan(&p)
		res, out := run_fold_extra(t, &p, .Concatenated, cbor_ts_buf[:], {}, cbor.Spec.Cbor)
		defer delete(out)
		testing.expectf(t, res.err == engine.Exec_Error.Tainted, "cbor tag-0 kind %v: expected fallback Tainted, got %v (out=%q)", kind, res.err, out)
		testing.expect_value(t, out, "")
	}
}

// Non-partial First_If (`use_partial == false`) with `!stop_early` must clone `docs[found_i]` before
// `validate_fold_tail` advances `recs` across subsequent batches and reuses internal scan buffers.
@(test)
fold_first_if_non_partial_survives_tail_validation :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Build a YAML stream (`.Cross_Record_Refs` forces `use_partial == false`) AND a JSON stream
	// with a callback predicate (`fast_pred == false` forces `use_partial == false`), each with >64
	// trailing records so `validate_fold_tail` drains multiple record batches after the match.
	sb_json := strings.builder_make()
	defer strings.builder_destroy(&sb_json)
	strings.write_string(&sb_json, `{"id":1,"x":99,"label":"winner"}` + "\n")
	for i in 2 ..= 200 {
		fmt.sbprintf(&sb_json, `{{"id":%d,"x":1,"label":"tail_%d"}}` + "\n", i, i)
	}
	{
		p := make_fold_plan(.First_If, .Records, pred = make_callback_pred())
		defer query.destroy_plan(&p)
		ctx := Fold_Pred_Ctx{field = "x", limit = 50}
		res, out := run_fold_extra(t, &p, .Lines, transmute([]u8)strings.to_string(sb_json), {
			eval_each = fold_eval_doc_json,
			pred_eval = fold_pred_callback,
			pred_ctx  = &ctx,
		})
		defer delete(out)
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, out, `{"id":1,"x":99,"label":"winner"}`)
		testing.expect_value(t, ctx.calls, 1)
	}

	sb_yaml := strings.builder_make()
	defer strings.builder_destroy(&sb_yaml)
	strings.write_string(&sb_yaml, "---\nid: 1\nx: 99\nlabel: winner\n")
	for i in 2 ..= 100 {
		fmt.sbprintf(&sb_yaml, "---\nid: %d\nx: 1\nlabel: tail_%d\n", i, i)
	}
	{
		p := make_fold_plan(.First_If, .Records, pred = make_fast_gt_pred("x", 50))
		defer query.destroy_plan(&p)
		res, out := run_fold_extra(t, &p, .Concatenated, transmute([]u8)strings.to_string(sb_yaml), {
			eval_each = fold_eval_doc_json,
		}, yaml.Spec.Yaml_1_2)
		defer delete(out)
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, out, `{"id":1,"x":99,"label":"winner"}`)
	}
}

@(test)
fold_can_use_respects_disable_projection_direct :: proc(t: ^testing.T) {
	testkit.deadline(t)
	path := [1]tape.Step{tape.Name("amt")}
	for kind in ([?]query.Fold_Kind{.Sum, .Avg, .Min, .Max}) {
		p := make_fold_plan(kind, .Records, field_path = path[:])
		defer query.destroy_plan(&p)
		avail := engine.Avail_Callbacks{.Specified, .Eval_Each, .Eval_Pred}
		dec_ok := engine.decide(&p, json.Spec.Json, .Lines, {avail_callbacks = avail})
		testing.expectf(t, dec_ok.kind == .Fold, "kind %v: expected Fold, got %v", kind, dec_ok.kind)
		dec_blocked := engine.decide(&p, json.Spec.Json, .Lines, {
			avail_callbacks           = avail,
			disable_projection_direct = true,
		})
		testing.expectf(t, dec_blocked.kind != .Fold, "kind %v: expected non-Fold with disable_projection_direct, got %v", kind, dec_blocked.kind)
	}
}

@(test)
fold_records_on_single_root_array_and_select_absent :: proc(t: ^testing.T) {
	testkit.deadline(t)
	path := [1]tape.Step{tape.Name("x")}
	arr := transmute([]u8)string(`[{"x":1},{"x":2},{"x":3}]`)

	// Bare input fold over a single root array.
	{
		p := make_fold_plan(.Count, .Records)
		defer query.destroy_plan(&p)
		dec := engine.decide(&p, json.Spec.Json, .Single, {avail_callbacks = {.Specified, .Emit_Total}})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Fold)
		sb := strings.builder_make()
		res := engine.execute(&p, &dec, arr, {emit = {fn = sb_emit, data = &sb}, emit_total = fold_emit_total})
		out := strings.to_string(sb)
		defer delete(out)
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, out, "3")
	}
	{
		p := make_fold_plan(.Sum, .Records, field_path = path[:])
		defer query.destroy_plan(&p)
		res, out := run_fold_extra(t, &p, .Single, arr)
		defer delete(out)
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, out, "6")
	}
	{
		p := make_fold_plan(.First_If, .Records, pred = make_fast_gt_pred("x", 1), absent_on_empty = true)
		defer query.destroy_plan(&p)
		res, out := run_fold_extra(t, &p, .Single, arr, {eval_each = fold_eval_doc_json})
		defer delete(out)
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, out, `{"x":2}`)
	}

	// Non-array root falls back cleanly to whole-document evaluation.
	{
		obj := transmute([]u8)string(`{"x":7}`)
		p := make_fold_plan(.Sum, .Records, field_path = path[:])
		defer query.destroy_plan(&p)
		res, out := run_fold_extra(t, &p, .Single, obj, {eval = fold_eval_doc_json})
		defer delete(out)
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, out, `{"x":7}`)
	}

	// `absent_on_empty` suppresses the null emission for First with no selected record.
	{
		p_abs := make_fold_plan(.First, .Records, absent_on_empty = true)
		defer query.destroy_plan(&p_abs)
		res_a, out_a := run_fold_extra(t, &p_abs, .Lines, nil, {eval_each = fold_eval_doc_json})
		defer delete(out_a)
		testing.expect_value(t, res_a.err, engine.Exec_Error.None)
		testing.expect_value(t, out_a, "")
		testing.expect_value(t, res_a.emitted, u64(0))

		p_null := make_fold_plan(.First, .Records, absent_on_empty = false)
		defer query.destroy_plan(&p_null)
		res_n, out_n := run_fold_extra(t, &p_null, .Lines, nil, {eval_each = fold_eval_doc_json})
		defer delete(out_n)
		testing.expect_value(t, res_n.err, engine.Exec_Error.None)
		testing.expect_value(t, out_n, "null")
	}
}

@(test)
fold_dups_first_disables_predicate_and_aggregate_folds :: proc(t: ^testing.T) {
	testkit.deadline(t)
	path := [1]tape.Step{tape.Name("x")}
	avail := engine.Avail_Callbacks{.Specified, .Eval_Each, .Eval_Pred}

	// First_If must not fold under `--dups first` (the stream path must select first duplicate keys).
	{
		p := make_fold_plan(.First_If, .Records, pred = make_fast_gt_pred("x", 1), absent_on_empty = true)
		defer query.destroy_plan(&p)
		dec := engine.decide(&p, json.Spec.Json, .Lines, {avail_callbacks = avail, dups = .First})
		testing.expectf(t, dec.kind != .Fold, "First_If unexpectedly folded under dups first: %v", dec.kind)
	}
	// Sum/Avg/Min/Max must not fold under `--dups first`.
	for kind in ([?]query.Fold_Kind{.Sum, .Avg, .Min, .Max}) {
		p := make_fold_plan(kind, .Records, field_path = path[:])
		defer query.destroy_plan(&p)
		dec := engine.decide(&p, json.Spec.Json, .Lines, {avail_callbacks = avail, dups = .First})
		testing.expectf(t, dec.kind != .Fold, "kind %v unexpectedly folded under dups first: %v", kind, dec.kind)
	}
	// Sum still folds under the default duplicate policy.
	{
		p := make_fold_plan(.Sum, .Records, field_path = path[:])
		defer query.destroy_plan(&p)
		dec := engine.decide(&p, json.Spec.Json, .Lines, {avail_callbacks = avail})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Fold)
	}
}

@(test)
fold_extra_explain_outputs_new_kinds :: proc(t: ^testing.T) {
	testkit.deadline(t)
	path := [1]tape.Step{tape.Name("amt")}

	for tc in ([?]struct {
		kind: query.Fold_Kind,
		name: string,
	}{
		{.Sum, "sum"},
		{.Avg, "avg"},
		{.Min, "min"},
		{.Max, "max"},
	}) {
		p := make_fold_plan(tc.kind, .Records, field_path = path[:])
		defer query.destroy_plan(&p)
		dec := engine.decide(&p, json.Spec.Json, .Lines, {})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Fold)
		sb := strings.builder_make()
		engine.explain_to(&sb, &p, &dec)
		text := strings.to_string(sb)
		defer delete(text)
		testing.expect(t, strings.contains(text, "route: fold (hint=fold"))
		testing.expectf(t, strings.contains(text, fmt.tprintf("hint fold (%s): records field=.amt", tc.name)), "got %q", text)
	}

	{
		p := make_fold_plan(.First_If, .Records, pred = make_fast_gt_pred("id", 42), absent_on_empty = true)
		defer query.destroy_plan(&p)
		dec := engine.decide(&p, json.Spec.Json, .Lines, {})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Fold)
		sb := strings.builder_make()
		engine.explain_to(&sb, &p, &dec)
		text := strings.to_string(sb)
		defer delete(text)
		testing.expect(t, strings.contains(text, "hint fold (first_if): records"))
		testing.expect(t, strings.contains(text, "pred="))
		testing.expect(t, strings.contains(text, "absent_on_empty"))
	}
}

@(test)
fold_min_max_preserves_raw_json_number_spellings :: proc(t: ^testing.T) {
	testkit.deadline(t)

	cases := [?]struct {
		src:      string,
		want_min: string,
		want_max: string,
	}{
		{`[1.0, 2.50]`, `1.0`, `2.50`},
		{`[1e2, 50]`, `50`, `1e2`},
		{`[-0.0, 0.0]`, `-0.0`, `-0.0`},
	}

	for tc in cases {
		p_min := make_fold_plan(.Min, .Records)
		defer query.destroy_plan(&p_min)
		res_min, out_min := run_fold_extra(t, &p_min, .Single, transmute([]u8)tc.src)
		defer delete(out_min)
		testing.expect_value(t, res_min.err, engine.Exec_Error.None)
		testing.expectf(t, out_min == tc.want_min, "min(%s): got %q, want %q", tc.src, out_min, tc.want_min)

		p_max := make_fold_plan(.Max, .Records)
		defer query.destroy_plan(&p_max)
		res_max, out_max := run_fold_extra(t, &p_max, .Single, transmute([]u8)tc.src)
		defer delete(out_max)
		testing.expect_value(t, res_max.err, engine.Exec_Error.None)
		testing.expectf(t, out_max == tc.want_max, "max(%s): got %q, want %q", tc.src, out_max, tc.want_max)
	}
}

@(test)
fold_select_first_and_index_honor_stop_early :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// `.First` with `stop_early` does not scan trailing malformed records.
	{
		early := transmute([]u8)string("{\"id\":1}\n{bad\n")
		p := make_fold_plan(.First, .Records)
		defer query.destroy_plan(&p)
		res, out := run_fold_extra(t, &p, .Lines, early, {eval_each = fold_eval_doc_json, read = {stop_early = true}})
		defer delete(out)
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, out, `{"id":1}`)
		testing.expect_value(t, res.records, u64(1))
	}

	// `.Index` with `opts.stop_early` stops right after the target record.
	{
		early := transmute([]u8)string("{\"id\":1}\n{\"id\":2}\n{bad\n")
		p := make_fold_plan(.Index, .Records, index = 1)
		defer query.destroy_plan(&p)
		res, out := run_fold_extra(t, &p, .Lines, early, {eval_each = fold_eval_doc_json, stop_early = true})
		defer delete(out)
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, out, `{"id":2}`)
		testing.expect_value(t, res.records, u64(2))
	}
}
