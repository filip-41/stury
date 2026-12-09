package stury_tests

import "base:intrinsics"
import "core:strings"
import "core:testing"
import "stury:engine"
import "stury:formats/json"
import "stury:lang/jq"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:stury"
import "stury:testkit"

@(private = "file")
Collect_Out :: struct {
	items: [dynamic]string,
}

@(private = "file")
collect_out_emit :: proc(ctx: rawptr, data: []u8) -> bool {
	c := (^Collect_Out)(ctx)
	append(&c.items, strings.clone(string(data)))
	return true
}

@(test)
jq_run_cancellation :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Pre-set cancel flag aborts immediately (both infinite stream and simple projection).
	inf_prog, e1 := stury.jq_compile(`try (repeat(.)) catch "caught"`)
	testing.expect_value(t, len(e1), 0)
	defer stury.destroy(inf_prog)

	proj_prog, e2 := stury.jq_compile(`.a`)
	testing.expect_value(t, len(e2), 0)
	defer stury.destroy(proj_prog)

	noop_emit :: proc(_: rawptr, _: []u8) -> bool { return true }

	preset: u32 = 1
	r1 := stury.jq_run(inf_prog, transmute([]u8)string(`1`), json.Spec.Json, noop_emit, nil, {cancel = &preset})
	defer stury.destroy(&r1)
	testing.expect(t, r1.err == .Stopped && r1.cancelled && r1.emitted == 0)

	r2 := stury.jq_run(proj_prog, transmute([]u8)string(`{"a":7}`), json.Spec.Json, noop_emit, nil, {cancel = &preset})
	defer stury.destroy(&r2)
	testing.expect(t, r2.err == .Stopped && r2.cancelled && r2.emitted == 0)

	// 2. Flipping cancel flag mid-run aborts uncatchably inside `try ... catch` (sink keeps returning true).
	Mid_Cancel :: struct {
		flag:  u32,
		count: int,
	}
	mid := Mid_Cancel{}
	flip_emit :: proc(ctx: rawptr, _: []u8) -> bool {
		mc := (^Mid_Cancel)(ctx)
		mc.count += 1
		if mc.count >= 3 {
			intrinsics.atomic_store_explicit(&mc.flag, 1, .Relaxed)
		}
		return true
	}
	r3 := stury.jq_run(inf_prog, transmute([]u8)string(`1`), json.Spec.Json, flip_emit, &mid, {cancel = &mid.flag})
	defer stury.destroy(&r3)
	testing.expect(t, r3.err == .Stopped && r3.cancelled && mid.count >= 3)

	// 3. Unset cancel flag (0) runs to completion normally.
	unset: u32 = 0
	seen := 0
	count_emit :: proc(ctx: rawptr, _: []u8) -> bool {
		(^int)(ctx)^ += 1
		return true
	}
	r4 := stury.jq_run(proj_prog, transmute([]u8)string(`{"a":7}`), json.Spec.Json, count_emit, &seen, {cancel = &unset})
	defer stury.destroy(&r4)
	testing.expect(t, r4.err == .None && !r4.cancelled && seen == 1 && r4.emitted == 1)
}

@(test)
jsonpath_cancel_bad_records_and_jq_embed_host :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `stury.jsonpath_eval` honors `cancel`.
	{
		jp, jerr := stury.jsonpath_compile("$.a")
		testing.expect(t, jerr.kind == .None)
		defer stury.jsonpath_destroy(jp)

		cancel_flag := u32(1)
		col: Collect_Out
		defer {
			for s in col.items { delete(s) }
			delete(col.items)
		}
		jp_emit :: proc(ctx: rawptr, json_bytes: []u8, _: string) -> bool {
			return collect_out_emit(ctx, json_bytes)
		}
		res := stury.jsonpath_eval(jp, transmute([]u8)string(`{"a":1}`), json.Spec.Json, jp_emit, &col, {cancel = &cancel_flag})
		testing.expect_value(t, res.err, stury.Query_Error.Stopped)
		testing.expect_value(t, len(col.items), 0)
	}

	// 2. `.Jsonpath` `Query_Session` honors `cancel` (both direct & VM routes) and `skip_bad` + `on_bad_record`.
	{
		jp, jerr := stury.jsonpath_compile("$.v")
		testing.expect(t, jerr.kind == .None)
		defer stury.jsonpath_destroy(jp)

		// Pre-cancelled session on direct route returns `.Stopped` and emits nothing.
		cancel_flag := u32(1)
		sess_c: stury.Query_Session
		stury.session_init_jsonpath(&sess_c, jp, {cancel = &cancel_flag}, context.allocator)
		defer stury.session_destroy(&sess_c)
		wc, wcok := stury.session_new_worker(&sess_c, sess_c.locked_alloc, true)
		testing.expect(t, wcok && wc != nil)
		defer stury.session_free_worker(wc)

		col_c: Collect_Out
		defer {
			for s in col_c.items { delete(s) }
			delete(col_c.items)
		}
		dec_c := engine.decide(&jp.plan, json.Spec.Json, .Single, {})
		rc := stury.session_execute_bytes(&sess_c, wc, &jp.plan, &dec_c, transmute([]u8)string(`{"v":1}`), {
			emit = {fn = collect_out_emit, data = &col_c},
		})
		testing.expect_value(t, rc.err, engine.Exec_Error.Stopped)
		testing.expect_value(t, len(col_c.items), 0)

		// VM-evaluated JSONPath (`session_eval_jp_doc`) honors `cancel` inside `jsonpath.run_init`.
		jp_vm, jerr_vm := stury.jsonpath_compile("$[?@.v > 0].v")
		testing.expect(t, jerr_vm.kind == .None)
		defer stury.jsonpath_destroy(jp_vm)
		sess_vm: stury.Query_Session
		stury.session_init_jsonpath(&sess_vm, jp_vm, {cancel = &cancel_flag}, context.allocator)
		defer stury.session_destroy(&sess_vm)
		wvm, wvmok := stury.session_new_worker(&sess_vm, sess_vm.locked_alloc, true)
		testing.expect(t, wvmok && wvm != nil)
		defer stury.session_free_worker(wvm)
		vdoc, vberr := engine.build(transmute([]u8)string(`[{"v":1},{"v":2}]`), json.Spec.Json)
		testing.expect_value(t, vberr, tape.Error(nil))
		defer tape.destroy(&vdoc)
		re_vm := stury.session_eval_doc(wvm, &vdoc, {}, {fn = collect_out_emit, data = &col_c})
		testing.expect_value(t, re_vm, engine.Exec_Error.Stopped)
		testing.expect_value(t, len(col_c.items), 0)

		// `skip_bad = true` + `on_bad_record` skips malformed NDJSON lines and invokes callback.
		sess_b: stury.Query_Session
		stury.session_init_jsonpath(&sess_b, jp, {}, context.allocator)
		defer stury.session_destroy(&sess_b)
		wb, wbok := stury.session_new_worker(&sess_b, sess_b.locked_alloc, true)
		testing.expect(t, wbok && wb != nil)
		defer stury.session_free_worker(wb)

		bad_calls := 0
		col_b: Collect_Out
		defer {
			for s in col_b.items { delete(s) }
			delete(col_b.items)
		}
		nd := transmute([]u8)string("{\"v\":1}\n{bad\n{\"v\":2}\n")
		dec_b := engine.decide(&jp.plan, json.Spec.Json, .Lines, {})
		rb := stury.session_execute_bytes(&sess_b, wb, &jp.plan, &dec_b, nd, {
			emit          = {fn = collect_out_emit, data = &col_b},
			skip_bad      = true,
			bad_ctx       = &bad_calls,
			on_bad_record = proc(ctx: rawptr, _: tape.Bad_Record) -> bool {
				(^int)(ctx)^ += 1
				return true
			},
		})
		testing.expect_value(t, rb.err, engine.Exec_Error.None)
		testing.expect_value(t, bad_calls, 1)
		testing.expect_value(t, len(col_b.items), 2)
		if len(col_b.items) == 2 {
			testing.expect_value(t, col_b.items[0], "1")
			testing.expect_value(t, col_b.items[1], "2")
		}
	}

	// 3. `.Jq` `Query_Session` forwards `Session_Config.embed_host` into embedded `~sql(...)` / `~jq(...)`.
	{
		reg := stury.embed_registry()
		prog, errs := jq.compile(`~sql("SELECT ~jq('now') AS t FROM _")`, {embed = &reg})
		testing.expect_value(t, len(errs), 0)
		if len(errs) > 0 { return }
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog, {materialize_each = true})
		defer jq.destroy_plan(&plan)

		now_calls := 0
		eh := query.Embed_Host{
			data = &now_calls,
			now  = proc(d: rawptr) -> f64 {
				(^int)(d)^ += 1
				return 123456.0
			},
		}
		sess: stury.Query_Session
		stury.session_init_jq(&sess, prog, &plan, {embed_host = &eh}, context.allocator)
		defer stury.session_destroy(&sess)
		w, wok := stury.session_new_worker(&sess, sess.locked_alloc, true)
		testing.expect(t, wok && w != nil)
		defer stury.session_free_worker(w)

		col: Collect_Out
		defer {
			for s in col.items { delete(s) }
			delete(col.items)
		}
		dec := engine.decide(&plan.contract, json.Spec.Json, .Single, {})
		res := stury.session_execute_bytes(&sess, w, &plan.contract, &dec, transmute([]u8)string(`{"a":1}`), {
			emit = {fn = collect_out_emit, data = &col},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect(t, now_calls >= 1)
		testing.expect_value(t, len(col.items), 1)
		if len(col.items) == 1 {
			testing.expect_value(t, col.items[0], `{"t":123456}`)
		}
	}
}
