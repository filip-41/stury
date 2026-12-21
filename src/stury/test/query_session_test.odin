package stury_tests

import "base:intrinsics"
import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:engine"
import "stury:formats/cbor"
import "stury:formats/json"
import "stury:host"
import "stury:lang/jq"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:stury"
import "stury:testkit"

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

	preset: u32 = 1
	r1 := stury.jq_run(inf_prog, transmute([]u8)string(`1`), json.Spec.Json, test_noop_emit, nil, {cancel = &preset})
	defer stury.destroy(&r1)
	testing.expect(t, r1.err == .Stopped && r1.cancelled && r1.emitted == 0)

	r2 := stury.jq_run(proj_prog, transmute([]u8)string(`{"a":7}`), json.Spec.Json, test_noop_emit, nil, {cancel = &preset})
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
		col: Test_Collect
		defer test_collect_destroy(&col)
		res := stury.jsonpath_eval(jp, transmute([]u8)string(`{"a":1}`), json.Spec.Json, test_jp_emit, &col, {cancel = &cancel_flag})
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
		wc, wcok := stury.session_new_worker(&sess_c, sess_c.locked_alloc)
		testing.expect(t, wcok && wc != nil)
		defer stury.session_free_worker(wc)

		col_c: Test_Collect
		defer test_collect_destroy(&col_c)
		dec_c := engine.decide(&jp.plan, json.Spec.Json, .Single, {})
		rc := stury.session_execute_bytes(&sess_c, wc, &jp.plan, &dec_c, transmute([]u8)string(`{"v":1}`), {
			emit = {fn = test_emit, data = &col_c},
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
		wvm, wvmok := stury.session_new_worker(&sess_vm, sess_vm.locked_alloc)
		testing.expect(t, wvmok && wvm != nil)
		defer stury.session_free_worker(wvm)
		vdoc, vberr := engine.build(transmute([]u8)string(`[{"v":1},{"v":2}]`), json.Spec.Json)
		testing.expect_value(t, vberr, tape.Error(nil))
		defer tape.destroy(&vdoc)
		re_vm := stury.session_eval_doc(wvm, &vdoc, {}, {fn = test_emit, data = &col_c})
		testing.expect_value(t, re_vm, engine.Exec_Error.Stopped)
		testing.expect_value(t, len(col_c.items), 0)

		// `skip_bad = true` + `on_bad_record` skips malformed NDJSON lines and invokes callback.
		sess_b: stury.Query_Session
		stury.session_init_jsonpath(&sess_b, jp, {}, context.allocator)
		defer stury.session_destroy(&sess_b)
		wb, wbok := stury.session_new_worker(&sess_b, sess_b.locked_alloc)
		testing.expect(t, wbok && wb != nil)
		defer stury.session_free_worker(wb)

		bad_calls := 0
		col_b: Test_Collect
		defer test_collect_destroy(&col_b)
		nd := transmute([]u8)string("{\"v\":1}\n{bad\n{\"v\":2}\n")
		dec_b := engine.decide(&jp.plan, json.Spec.Json, .Lines, {})
		rb := stury.session_execute_bytes(&sess_b, wb, &jp.plan, &dec_b, nd, {
			emit          = {fn = test_emit, data = &col_b},
			skip_bad      = true,
			bad_ctx       = &bad_calls,
			on_bad_record = proc(ctx: rawptr, _: tape.Bad_Record) -> bool {
				(^int)(ctx)^ += 1
				return true
			},
		})
		testing.expect_value(t, rb.err, engine.Exec_Error.None)
		testing.expect_value(t, bad_calls, 1)
		assert_items_equal(t, col_b.items[:], {"1", "2"})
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
		w, wok := stury.session_new_worker(&sess, sess.locked_alloc)
		testing.expect(t, wok && w != nil)
		defer stury.session_free_worker(w)

		col: Test_Collect
		defer test_collect_destroy(&col)
		dec := engine.decide(&plan.contract, json.Spec.Json, .Single, {})
		res := stury.session_execute_bytes(&sess, w, &plan.contract, &dec, transmute([]u8)string(`{"a":1}`), {
			emit = {fn = test_emit, data = &col},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect(t, now_calls >= 1)
		assert_items_equal(t, col.items[:], {`{"t":123456}`})
	}
}

@(test)
jsonpath_spine_parallel_parity_and_formats :: proc(t: ^testing.T) {
	testkit.deadline(t)

	pool: host.Pool
	testing.expect(t, host.pool_init(&pool, 4) == nil)
	defer host.pool_destroy(&pool)
	runner := &pool.runner

	min_bytes := max(int(engine.SPINE_PARALLEL_FROM) + 128 * 1024, 96 * 1024)

	// Build JSON array, JSON object `{"items":[...]}`, JSONC, JSON5, and CBOR payloads all > `SPINE_PARALLEL_FROM`.
	arr_sb := strings.builder_make()
	defer strings.builder_destroy(&arr_sb)
	obj_sb := strings.builder_make()
	defer strings.builder_destroy(&obj_sb)
	jsonc_sb := strings.builder_make()
	defer strings.builder_destroy(&jsonc_sb)
	json5_sb := strings.builder_make()
	defer strings.builder_destroy(&json5_sb)

	strings.write_byte(&arr_sb, '[')
	strings.write_string(&obj_sb, `{"items":[`)
	strings.write_string(&jsonc_sb, "/* header */\n{\"items\":[\n")
	strings.write_string(&json5_sb, "// json5 header\n{items:[\n")
	names := [?]string{"alpha", "apricot", "berry", "cherry", "avocado"}
	// Ensure compact JSON5 and binary CBOR encodings both cross `SPINE_PARALLEL_FROM`.
	target_json_bytes := max(min_bytes, int(engine.SPINE_PARALLEL_FROM) * 3 / 2)
	for i := 0; strings.builder_len(obj_sb) < target_json_bytes || i < 400; i += 1 {
		if i > 0 {
			strings.write_byte(&arr_sb, ',')
			strings.write_byte(&obj_sb, ',')
			strings.write_string(&jsonc_sb, ",\n")
			strings.write_string(&json5_sb, ",\n")
		}
		nm := names[i % len(names)]
		price := (i * 7) % 30
		fmt.sbprintf(&arr_sb, "{{\"id\":%d,\"name\":\"%s\",\"price\":%d,\"tags\":[{{\"id\":%d}},{{\"id\":%d}}],\"pad\":\"0123456789abcdef0123456789abcdef0123456789abcdef\"}}", i, nm, price, i * 2, i * 2 + 1)
		fmt.sbprintf(&obj_sb, "{{\"id\":%d,\"name\":\"%s\",\"price\":%d,\"tags\":[{{\"id\":%d}},{{\"id\":%d}}],\"pad\":\"0123456789abcdef0123456789abcdef0123456789abcdef\"}}", i, nm, price, i * 2, i * 2 + 1)
		fmt.sbprintf(&jsonc_sb, "/* item %d */ {{\"id\":%d,\"name\":\"%s\",\"price\":%d,\"tags\":[{{\"id\":%d}},{{\"id\":%d}}],\"pad\":\"0123456789abcdef0123456789abcdef0123456789abcdef\"}}", i, i, nm, price, i * 2, i * 2 + 1)
		fmt.sbprintf(&json5_sb, "{{id:%d,name:'%s',price:%d,tags:[{{id:%d}},{{id:%d}},],pad:'0123456789abcdef0123456789abcdef0123456789abcdef',}}", i, nm, price, i * 2, i * 2 + 1)
	}
	strings.write_byte(&arr_sb, ']')
	strings.write_string(&obj_sb, `]}`)
	strings.write_string(&jsonc_sb, "\n]}")
	strings.write_string(&json5_sb, ",\n],}")

	arr_bytes := transmute([]u8)strings.to_string(arr_sb)
	obj_bytes := transmute([]u8)strings.to_string(obj_sb)
	jsonc_bytes := transmute([]u8)strings.to_string(jsonc_sb)
	json5_bytes := transmute([]u8)strings.to_string(json5_sb)

	obj_doc, oderr := json.build(obj_bytes, .Json)
	testing.expect(t, oderr == nil)
	cbor_bytes, _, cwerr := engine.write(&obj_doc, cbor.Spec.Cbor)
	tape.destroy(&obj_doc)
	testing.expect(t, cwerr == nil)
	defer delete(cbor_bytes)

	run_jp_collect :: proc(t: ^testing.T, prog: ^stury.Jsonpath_Program, spec: engine.Spec, src: []u8, r: ^tape.Runner, want_paths := false, fast_mode := engine.Fast_Json_Mode.None) -> (out: string, dec: engine.Decision) {
		ropts := stury.build_route_options({
			runner          = r,
			where_mode      = want_paths,
			input_bytes     = len(src),
			avail_callbacks = stury.jsonpath_avail_callbacks(prog, want_paths),
		})
		dec = engine.decide(&prog.plan, spec, .Single, ropts)

		s: stury.Query_Session
		stury.session_init_jsonpath(&s, prog, {want_paths = want_paths, fast_json = fast_mode}, context.allocator)
		defer stury.session_destroy(&s)
		w, wok := stury.session_new_worker(&s, s.locked_alloc)
		testing.expect(t, wok)
		defer stury.session_free_worker(w)

		sb := strings.builder_make()
		emit_fn :: proc(ctx: rawptr, b: []u8) -> bool {
			sbp := (^strings.Builder)(ctx)
			strings.write_bytes(sbp, b)
			if len(b) == 0 || b[len(b) - 1] != '\n' {
				strings.write_byte(sbp, '\n')
			}
			return true
		}
		eres := stury.session_execute_bytes(&s, w, &prog.plan, &dec, src, {
			read   = {runner = r},
			runner = r,
			emit   = {fn = emit_fn, data = &sb},
		})
		testing.expectf(t, eres.err == .None, "err=%v", eres.err)
		return strings.to_string(sb), dec
	}

	// 1. `$[*]` on top-level JSON array (both normal and `fast_json_each = .Compact`).
	{
		prog, cerr := stury.jsonpath_compile(`$[*]`)
		testing.expect(t, cerr.kind == .None)
		defer stury.jsonpath_destroy(prog)

		ser_out, _ := run_jp_collect(t, prog, json.Spec.Json, arr_bytes, nil)
		defer delete(ser_out)
		par_out, par_dec := run_jp_collect(t, prog, json.Spec.Json, arr_bytes, runner)
		defer delete(par_out)
		fast_out, _ := run_jp_collect(t, prog, json.Spec.Json, arr_bytes, runner, fast_mode = .Compact)
		defer delete(fast_out)

		testing.expect_value(t, par_dec.kind, engine.Route_Kind.Spine_Parallel)
		testing.expect(t, par_dec.parallel)
		eb: strings.Builder; defer strings.builder_destroy(&eb)
		engine.explain_to(&eb, &prog.plan, &par_dec)
		exp := strings.to_string(eb)
		testing.expect(t, strings.contains(exp, "route: spine_parallel"), exp)
		testing.expect_value(t, par_out, ser_out)
		testing.expect_value(t, fast_out, ser_out)
	}

	// 2. Full query matrix across JSON, JSONC, JSON5, and CBOR: 1-thread vs 4-thread exact parity + `route: spine_parallel`.
	queries := [?]string{
		`$.items[*]`,
		`$.items[*].name`,
		`$.items[?@.price > 10]`,
		`$.items[?@.price > 10].name`,
		`$.items[?match(@.name, "^a")].id`,
		`$.items[*].tags[*].id`,
	}
	formats := [?]struct {
		name: string,
		spec: engine.Spec,
		src:  []u8,
	}{
		{"json", json.Spec.Json, obj_bytes},
		{"jsonc", json.Spec.Jsonc, jsonc_bytes},
		{"json5", json.Spec.Json5, json5_bytes},
		{"cbor", cbor.Spec.Cbor, cbor_bytes},
	}
	for q in queries {
		prog, cerr := stury.jsonpath_compile(q)
		testing.expectf(t, cerr.kind == .None, "%s: compile err %v", q, cerr)
		defer stury.jsonpath_destroy(prog)

		for fm in formats {
			ser_out, _ := run_jp_collect(t, prog, fm.spec, fm.src, nil)
			defer delete(ser_out)
			par_out, par_dec := run_jp_collect(t, prog, fm.spec, fm.src, runner, fast_mode = .Compact)
			defer delete(par_out)

			testing.expectf(t, par_dec.kind == .Spine_Parallel && par_dec.parallel, "%s/%s: expected Spine_Parallel got %v", fm.name, q, par_dec.kind)
			testing.expectf(t, par_out == ser_out, "%s/%s: parallel output mismatch (par len=%d ser len=%d)", fm.name, q, len(par_out), len(ser_out))
		}
	}

	// 3. Edge cases: object-at-prefix fallback, empty array, negative-index prefix stays non-spine, `--where` stays non-spine.
	{
		pad := strings.repeat(" ", min_bytes)
		defer delete(pad)
		obj_at_prefix := fmt.tprintf(`{{"items":{{"a":{{"name":"x"}},"b":{{"name":"y"}}}},"pad":"%s"}}`, pad)
		empty_arr := fmt.tprintf(`{{"items":[],"pad":"%s"}}`, pad)

		prog, cerr := stury.jsonpath_compile(`$.items[*].name`)
		testing.expect(t, cerr.kind == .None)
		defer stury.jsonpath_destroy(prog)

		s1, _ := run_jp_collect(t, prog, json.Spec.Json, transmute([]u8)obj_at_prefix, nil)
		defer delete(s1)
		p1, d1 := run_jp_collect(t, prog, json.Spec.Json, transmute([]u8)obj_at_prefix, runner)
		defer delete(p1)
		testing.expect_value(t, d1.kind, engine.Route_Kind.Spine_Parallel)
		testing.expect_value(t, p1, s1)

		s2, _ := run_jp_collect(t, prog, json.Spec.Json, transmute([]u8)empty_arr, nil)
		defer delete(s2)
		p2, d2 := run_jp_collect(t, prog, json.Spec.Json, transmute([]u8)empty_arr, runner)
		defer delete(p2)
		testing.expect_value(t, d2.kind, engine.Route_Kind.Spine_Parallel)
		testing.expect_value(t, p2, "")
		testing.expect_value(t, s2, "")

		// `--where` (`want_paths = true`) stays non-spine.
		s_where, d_where := run_jp_collect(t, prog, json.Spec.Json, obj_bytes, runner, want_paths = true)
		defer delete(s_where)
		testing.expect(t, d_where.kind != .Spine_Parallel, "want_paths must stay non-spine")

		// Negative-index prefix (`$[-1][*].name`) stays non-spine.
		neg_prog, ncerr := stury.jsonpath_compile(`$[-1][*].name`)
		testing.expect(t, ncerr.kind == .None)
		defer stury.jsonpath_destroy(neg_prog)
		neg_in := fmt.tprintf(`[[{{"name":"a"}}],%s]`, arr_bytes)
		s_neg, _ := run_jp_collect(t, neg_prog, json.Spec.Json, transmute([]u8)neg_in, nil)
		defer delete(s_neg)
		p_neg, d_neg := run_jp_collect(t, neg_prog, json.Spec.Json, transmute([]u8)neg_in, runner)
		defer delete(p_neg)
		testing.expect(t, d_neg.kind != .Spine_Parallel, "negative-index prefix must stay non-spine")
		testing.expect_value(t, p_neg, s_neg)
	}
	// G234-F02/F03: per-error e.src + e.file + ascending cursor in jq_compile_error_message.
	errs := [2]jq.Compile_Error{
		{msg = "e1", file = "m.jq", src = "a\nb", loc = {start = 2}, kind = .Located},
		{msg = "e2", file = "m.jq", src = "a\nb", loc = {start = 3}, kind = .Located},
	}
	dmsg := stury.jq_compile_error_message(errs[:], context.allocator, "ignored")
	defer delete(dmsg)
	testing.expect_value(t, dmsg, "m.jq:2:1: e1; m.jq:2:2: e2")
	// G210-F03: $ENV defaults to {} even when build_config == "".
	ep, eerrs := stury.jq_compile(`$ENV`)
	testing.expect_value(t, len(eerrs), 0); defer stury.jq_destroy(ep)
	ecol: Test_Collect; defer test_collect_destroy(&ecol)
	eres := stury.jq_run(ep, transmute([]u8)string(`null`), json.Spec.Json, test_emit, &ecol)
	defer stury.query_result_destroy(&eres)
	assert_items_equal(t, ecol.items[:], {`{}`})
}
