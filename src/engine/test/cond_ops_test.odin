package engine_tests

import "core:strings"
import "core:testing"
import "stury:engine"
import "stury:formats/cbor"
import "stury:formats/json"
import "stury:lang/jq"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:testkit"

@(private = "file")
cond_ops_run_ndjson :: proc(
	t: ^testing.T,
	src_jq: string,
	ndjson: string,
) -> (lines: [dynamic]string, eval_calls: int, res: engine.Exec_Result) {
	prog, errs := jq.compile(src_jq)
	testing.expectf(t, len(errs) == 0, "compile %q: %v", src_jq, errs)
	defer jq.destroy_program(prog)

	plan := jq.analyze(prog)
	defer jq.destroy_plan(&plan)
	testing.expectf(t, plan.hints.conditional.active, "%q: expected conditional active", src_jq)
	testing.expectf(t, query.conditional_has_fast_pred(&plan.hints.conditional), "%q: expected fast pred", src_jq)

	dec := engine.decide(&plan.contract, json.Spec.Json, .Lines, {input_bytes = len(ndjson)})
	testing.expect_value(t, dec.kind, engine.Route_Kind.Conditional_Whole)

	st: Jq_Eval_State
	eval_state_init(&st, prog, context.allocator)
	defer eval_state_destroy(&st)

	out_lines := make([dynamic]string, context.allocator)
	on_bytes :: proc(ctx: rawptr, data: []u8) -> bool {
		arr := (^[dynamic]string)(ctx)
		append(arr, strings.clone(string(data)))
		return true
	}
	on_eval :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
		s := (^Jq_Eval_State)(ctx)
		s.eval_count += 1
		s.hook_data.meta = meta
		v, vs := query.document_value(&s.h, doc^, owned = false)
		if vs != .Ok {
			return .Failed
		}
		defer query.release(&s.h, v)
		return jq_run_emit(&s.run, &s.h, v, emit, s.alloc)
	}

	// Leave `pred_eval = nil` so ONLY `exec_cond.odin`'s `eval_cond_op` runs the predicate.
	eopts := engine.Exec_Options{
		eval      = on_eval,
		eval_ctx  = &st,
		emit      = {fn = on_bytes, data = &out_lines},
		allocator = context.allocator,
	}
	res = engine.execute(&plan.contract, &dec, transmute([]u8)ndjson, eopts)
	return out_lines, st.eval_count, res
}

@(test)
conditional_whole_compound_pred_ops_ndjson :: proc(t: ^testing.T) {
	testkit.deadline(t)

	ndjson := strings.concatenate({
		`{"service":"shipping","status":503,"ok":false,"temp":-20,"msg":"db timeout error"}`, "\n",
		`{"service":"shipping","status":200,"ok":true,"temp":15,"msg":"ok"}`, "\n",
		`{"service":"payments","status":402,"ok":false,"temp":-5,"msg":"card \"timeout\" retry"}`, "\n",
		`{"service":"billing","status":500,"temp":0,"msg":"a\u0074imeout b"}`, "\n",
	})
	defer delete(ndjson)

	// 1. Compound `and`: only matching record builds whole and calls `eval`.
	{
		lines, calls, res := cond_ops_run_ndjson(t, `select(.service == "shipping" and .status >= 400)`, ndjson)
		defer { for s in lines { delete(s) }; delete(lines) }
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, len(lines), 1)
		testing.expect_value(t, calls, 1)
		testing.expect(t, strings.contains(lines[0], `"status":503`))
	}

	// 2. Compound `or`.
	{
		lines, calls, res := cond_ops_run_ndjson(t, `select(.service == "shipping" or .service == "payments")`, ndjson)
		defer { for s in lines { delete(s) }; delete(lines) }
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, len(lines), 3)
		testing.expect_value(t, calls, 3)
	}

	// 3. `contains("timeout")` matches unescaped, `\"`-escaped, and `\u0074`-escaped strings!
	{
		lines, calls, res := cond_ops_run_ndjson(t, `select(.msg | contains("timeout"))`, ndjson)
		defer { for s in lines { delete(s) }; delete(lines) }
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, len(lines), 3)
		testing.expect_value(t, calls, 3)
	}

	// 4. Long (> 512 B) escaped string exercises heap decode buffer in `eval_cond_contains_fast`.
	{
		pad := strings.repeat("a", 600)
		defer delete(pad)
		long_ndjson := strings.concatenate({`{"msg":"`, pad, `\"timeout\"`, pad, `"}`, "\n", `{"msg":"`, pad, `\"other\"`, pad, `"}`, "\n"})
		defer delete(long_ndjson)
		lines, calls, res := cond_ops_run_ndjson(t, `select(.msg | contains("timeout"))`, long_ndjson)
		defer { for s in lines { delete(s) }; delete(lines) }
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, len(lines), 1)
		testing.expect_value(t, calls, 1)
	}

	// 5. `(.ok | not) and .status >= 500` handles both explicit `false` and missing `.ok` (null -> falsy -> not = true).
	{
		lines, calls, res := cond_ops_run_ndjson(t, `select((.ok | not) and .status >= 500)`, ndjson)
		defer { for s in lines { delete(s) }; delete(lines) }
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, len(lines), 2)
		testing.expect_value(t, calls, 2)
	}

	// 6. Flipped comparison + negative literal.
	{
		lines, calls, res := cond_ops_run_ndjson(t, `select(400 <= .status and .temp < -10)`, ndjson)
		defer { for s in lines { delete(s) }; delete(lines) }
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, len(lines), 1)
		testing.expect_value(t, calls, 1)
	}

	// 7. Short-circuit error semantics: `.a == 1 and (.bad | contains("x"))`:
	//    When `.a != 1`, non-string/missing `.bad` MUST NOT error or invoke `eval`!
	{
		sc_ok := `{"a":2,"bad":123}` + "\n" + `{"a":2}` + "\n" + `{"a":1,"bad":"xy"}` + "\n"
		lines, calls, res := cond_ops_run_ndjson(t, `select(.a == 1 and (.bad | contains("x")))`, sc_ok)
		defer { for s in lines { delete(s) }; delete(lines) }
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, len(lines), 1)
		testing.expect_value(t, calls, 1)
	}
	//    When `.a == 1` and `.bad` is a non-string (`123` or `null`), `wrong_kind = true` falls back to jq VM,
	//    which raises the jq type error (`Exec_Error.Failed`)!
	for bad_rec in ([?]string{`{"a":1,"bad":123}` + "\n", `{"a":1}` + "\n"}) {
		lines, calls, res := cond_ops_run_ndjson(t, `select(.a == 1 and (.bad | contains("x")))`, bad_rec)
		defer { for s in lines { delete(s) }; delete(lines) }
		testing.expect_value(t, res.err, engine.Exec_Error.Failed)
		testing.expect_value(t, len(lines), 0)
		testing.expect_value(t, calls, 1)
	}

	// 8. Short-circuit `or`: `.a == 1 or (.bad | contains("x"))` matches directly when `.a == 1` even if `.bad` is 123.
	{
		sc_or := `{"a":1,"bad":123}` + "\n" + `{"a":2,"bad":"xyz"}` + "\n"
		lines, calls, res := cond_ops_run_ndjson(t, `select(.a == 1 or (.bad | contains("x")))`, sc_or)
		defer { for s in lines { delete(s) }; delete(lines) }
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, len(lines), 2)
		testing.expect_value(t, calls, 2)
	}
}

@(test)
conditional_whole_compound_pred_ops_cbor_fallback :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Binary format (CBOR) exercises the `resolve_heap_path` slow path (`eval_cond_contains_slow`, `eval_cond_truthy_slow`).
	// CBOR map: {"ok": false, "msg": "server timeout", "code": 504}
	cbor_buf := []u8{
		0xA3,
		0x62, 'o', 'k', 0xF4,
		0x63, 'm', 's', 'g', 0x6E, 's', 'e', 'r', 'v', 'e', 'r', ' ', 't', 'i', 'm', 'e', 'o', 'u', 't',
		0x64, 'c', 'o', 'd', 'e', 0x19, 0x01, 0xF8,
	}

	prog, errs := jq.compile(`select((.ok | not) and (.msg | contains("timeout")) and .code >= 500)`)
	testing.expect_value(t, len(errs), 0)
	defer jq.destroy_program(prog)

	plan := jq.analyze(prog)
	defer jq.destroy_plan(&plan)

	dec := engine.decide(&plan.contract, cbor.Spec.Cbor, .Single, {input_bytes = len(cbor_buf)})
	testing.expect_value(t, dec.kind, engine.Route_Kind.Conditional_Whole)

	st: Jq_Eval_State
	eval_state_init(&st, prog, context.allocator)
	defer eval_state_destroy(&st)

	emitted := 0
	on_bytes :: proc(ctx: rawptr, data: []u8) -> bool {
		_ = data
		(^int)(ctx)^ += 1
		return true
	}
	on_eval :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
		s := (^Jq_Eval_State)(ctx)
		s.eval_count += 1
		s.hook_data.meta = meta
		v, vs := query.document_value(&s.h, doc^, owned = false)
		if vs != .Ok {
			return .Failed
		}
		defer query.release(&s.h, v)
		return jq_run_emit(&s.run, &s.h, v, emit, s.alloc)
	}

	eopts := engine.Exec_Options{
		eval      = on_eval,
		eval_ctx  = &st,
		emit      = {fn = on_bytes, data = &emitted},
		allocator = context.allocator,
	}
	res := engine.execute(&plan.contract, &dec, cbor_buf, eopts)
	testing.expect_value(t, res.err, engine.Exec_Error.None)
	testing.expect_value(t, emitted, 1)
	testing.expect_value(t, st.eval_count, 1)
}
