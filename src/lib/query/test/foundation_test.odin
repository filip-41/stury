package query_test

import "base:runtime"
import "core:math"
import "core:mem"
import "core:testing"
import "stury:lib/base/regex"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:lib/query"
import util "stury:testkit"

@(test)
plan_need_lattice_and_hint_builders :: proc(t: ^testing.T) {
	util.deadline(t)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator, block_size = 4096)
	defer mem.dynamic_arena_destroy(&arena)
	scratch := mem.dynamic_arena_allocator(&arena)

	empty: query.Need
	testing.expect(t, query.need_is_empty(empty))
	facts_only := query.Need{facts = true}
	testing.expect(t, !query.need_is_empty(facts_only))
	testing.expect(t, query.need_is_empty(facts_only, check_facts = false))

	// grain_need + need_prepend + need_join merges grains and limits on equal paths.
	g_ex := query.grain_need(scratch, .Exists)
	g_keys := query.grain_need(scratch, .Keys, facts = true)
	p1 := query.need_prepend(scratch, tape.Name("user"), g_ex)
	p2 := query.need_prepend(scratch, tape.Name("user"), g_keys)
	joined := query.need_join(scratch, p1, p2)
	testing.expect(t, !joined.whole && joined.facts)
	testing.expect_value(t, len(joined.paths), 1)
	testing.expect_value(t, joined.paths[0].grain, tape.Grain.Keys)

	// max_paths cap degrades cleanly to `.Whole` with `.Analysis_Cap`.
	p3 := query.need_prepend(scratch, tape.Name("other"), g_ex)
	capped := query.need_join(scratch, joined, p3, max_paths = 1)
	testing.expect(t, capped.whole && capped.facts)
	testing.expect_value(t, capped.reason, query.Whole_Reason.Analysis_Cap)

	// need_prefix prepends a multi-step prefix and preserves whole->partial path promotion.
	pref := [2]tape.Step{tape.Name("items"), tape.All{}}
	prefixed := query.need_prefix(scratch, pref[:], query.whole_need(.Identity, facts = true))
	testing.expect(t, !prefixed.whole && prefixed.facts)
	testing.expect_value(t, len(prefixed.paths), 1)
	testing.expect_value(t, len(prefixed.paths[0].steps), 2)
	testing.expect_value(t, prefixed.paths[0].grain, tape.Grain.Whole)

	// G143-F01: per-element `limit` survives non-repeating steps but clears across All/Slice/Descend.
	lim_need := query.need_prepend(scratch, tape.Name("k"), g_ex)
	lim_need.paths[0].limit = 1
	testing.expect_value(t, query.need_prepend(scratch, tape.Name("a"), lim_need).paths[0].limit, 1)
	for s in ([3]tape.Step{tape.All{}, tape.Slice{hi = 2}, tape.Descend{}}) {
		testing.expect_value(t, query.need_prepend(scratch, s, lim_need).paths[0].limit, 0)
	}
	testing.expect_value(t, query.need_prefix(scratch, pref[:], lim_need).paths[0].limit, 0)

	// need_unwrap_container peels matching object key or array steps.
	unwrapped_obj := query.need_unwrap_container(scratch, joined, true, "user")
	testing.expect(t, !unwrapped_obj.whole && unwrapped_obj.facts)
	testing.expect_value(t, len(unwrapped_obj.paths), 1)
	testing.expect_value(t, len(unwrapped_obj.paths[0].steps), 0)
	testing.expect_value(t, unwrapped_obj.paths[0].grain, tape.Grain.Keys)

	unwrapped_miss := query.need_unwrap_container(scratch, joined, true, "other")
	testing.expect(t, query.need_is_empty(unwrapped_miss))

	// finalize_need & round-trip via need_from_source_demand.
	sd_jq := query.finalize_need(facts_only, context.allocator, facts_only_whole = true)
	defer query.destroy_source_demand(&sd_jq)
	testing.expect_value(t, sd_jq.mode, query.Demand_Mode.Whole)
	testing.expect(t, sd_jq.facts)

	sd_sq := query.finalize_need(facts_only, context.allocator, facts_only_whole = false)
	defer query.destroy_source_demand(&sd_sq)
	testing.expect_value(t, sd_sq.mode, query.Demand_Mode.None)
	testing.expect(t, sd_sq.facts)

	sd_partial := query.finalize_need(joined, context.allocator)
	defer query.destroy_source_demand(&sd_partial)
	testing.expect_value(t, sd_partial.mode, query.Demand_Mode.Partial)
	rt := query.need_from_source_demand(scratch, sd_partial)
	testing.expect(t, !rt.whole && rt.facts)
	testing.expect_value(t, len(rt.paths), 1)

	// Hint builders in plan.odin.
	testing.expect_value(t, query.flip_compare_op(.Lt), query.Compare_Op.Gt)
	testing.expect_value(t, query.flip_compare_op(.Le), query.Compare_Op.Ge)
	testing.expect_value(t, query.flip_compare_op(.Gt), query.Compare_Op.Lt)
	testing.expect_value(t, query.flip_compare_op(.Ge), query.Compare_Op.Le)
	testing.expect_value(t, query.flip_compare_op(.Eq), query.Compare_Op.Eq)

	static_ok := [3]tape.Step{tape.Name("a"), tape.Index(2), tape.Slice{lo = 0, hi = 5}}
	raw_ops := [1]query.Cond_Op{{kind = .Compare, cmp = {path = static_ok[:2], op = .Eq, literal = query.int_value(7)}}}
	cloned_ops, cerr := query.clone_cond_ops(raw_ops[:], context.allocator)
	testing.expect_value(t, cerr, runtime.Allocator_Error.None)
	cw := query.Conditional_Whole{active = true, pred_ops = cloned_ops}
	cw_ptr, cw_ok := query.alloc_fold_pred(cw, context.allocator)
	testing.expect(t, cw_ok && cw_ptr != nil)
	testing.expect_value(t, len(cw_ptr.pred_ops), 1)
	testing.expect_value(t, len(cw_ptr.pred_ops[0].cmp.path), 2)
	query.destroy_conditional_whole(cw_ptr, context.allocator)
	free(cw_ptr, context.allocator)

	raw_fields := [1]query.Projection_Field{{key = "k", path = static_ok[:1], ci = true}}
	cloned_fields, ferr := query.clone_projection_fields(raw_fields[:], context.allocator)
	testing.expect_value(t, ferr, runtime.Allocator_Error.None)
	testing.expect_value(t, len(cloned_fields), 1)
	testing.expect(t, cloned_fields[0].key == "k" && cloned_fields[0].ci && len(cloned_fields[0].path) == 1)
	delete(cloned_fields[0].path, context.allocator)
	delete(cloned_fields, context.allocator)
}

@(test)
embed_provider_config_budget_finish_and_error_summary :: proc(t: ^testing.T) {
	util.deadline(t)
	dummy_compile :: proc(req: query.Embed_Compile_Request) -> (query.Embed_Compile_Result, query.Compile_Error) {
		if req.provider_config != 0xCAFE {
			return {}, query.compile_error(.Semantic, 0, "missing provider_config", req.allocator)
		}
		return {handle = rawptr(uintptr(1))}, {}
	}
	dummy_run :: proc(req: query.Embed_Run_Request, emit: query.Emit_Proc, emit_data: rawptr) -> query.Run_End {
		return .Done
	}

	reg: query.Embed_Registry
	reg.providers[.Sq] = {
		compile = dummy_compile,
		run     = dummy_run,
		config  = 0xCAFE,
	}
	ep, cerr := query.compile_embed(&reg, .Sq, {src = "input", allocator = context.allocator})
	defer query.destroy_embed_program(&ep)
	testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)

	rem: u64 = 100
	sb := query.step_budget_init(rem, nil)
	for _ in 0 ..< 25 {
		_ = query.step_budget_take(&sb)
	}
	query.embed_step_budget_finish(&rem, &sb)
	testing.expect_value(t, rem, u64(75))

	// C4/C6: chunk == 0 clamps to 1, and count_used increments only on .Ok.
	zero_c: u32
	sb_z := query.step_budget_init(2, &zero_c, chunk = 0)
	testing.expect_value(t, query.step_budget_take(&sb_z, false, true), query.Step_Status.Ok)
	testing.expect_value(t, query.step_budget_take(&sb_z, false, true), query.Step_Status.Ok)
	testing.expect_value(t, query.step_budget_take(&sb_z, false, true), query.Step_Status.Exceeded)
	testing.expect_value(t, sb_z.used, u64(2))

	// Error summary checks raised string, detail, and every Error_Kind.
	raised := query.Error{kind = .Raised, a = query.text_borrowed("boom")}
	testing.expect_value(t, query.error_summary(&raised), "boom")
	detailed := query.Error{kind = .Parse, detail = "bad syntax"}
	testing.expect_value(t, query.error_summary(&detailed), "bad syntax")
	zdiv := query.Error{kind = .Zero_Divisor}
	testing.expect_value(t, query.error_summary(&zdiv), "division by zero")
	bud := query.Error{kind = .Budget}
	testing.expect_value(t, query.error_summary(&bud), "budget exceeded")
	none_err := query.Error{kind = .None}
	testing.expect_value(t, query.error_summary(&none_err, "custom fallback"), "custom fallback")
}

@(test)
key_mode_hash_equal_value_set_and_hash_index :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	t_utc, st1 := query.date_literal_value(h, query.text_borrowed("2026-01-01T00:00:00Z"))
	testing.expect_value(t, st1, query.Status.Ok)
	defer query.release(h, t_utc)
	t_off, st2 := query.date_literal_value(h, query.text_borrowed("2026-01-01T01:00:00+01:00"))
	testing.expect_value(t, st2, query.Status.Ok)
	defer query.release(h, t_off)
	plain_str := query.text_borrowed("2026-01-01T00:00:00Z")

	// Default equal/hash treat temporal strings lexically; Key_Mode{.Temporal} equates by UTC instant.
	eq_def, _ := query.equal(h, t_utc, t_off)
	testing.expect(t, !eq_def)
	eq_tmp, _ := query.equal_with(h, t_utc, t_off, {.Temporal})
	testing.expect(t, eq_tmp)

	// Nan_Equal & Distinct_Absent.
	nan := query.double_value(math.nan_f64())
	eq_nan_def, _ := query.equal(h, nan, nan)
	testing.expect(t, !eq_nan_def)
	eq_nan_mode, _ := query.equal_with(h, nan, nan, {.Nan_Equal})
	testing.expect(t, eq_nan_mode)

	// Value_Set with default mode coalesces Absent == Null; with Distinct_Absent keeps them distinct.
	vs_def: query.Value_Set
	query.value_set_init(&vs_def, h)
	defer query.value_set_destroy(&vs_def)
	_, a1, _ := query.value_set_add(&vs_def, query.NULL)
	_, a2, _ := query.value_set_add(&vs_def, query.ABSENT)
	testing.expect(t, a1 && !a2)

	sq_mode := query.Key_Mode{.Temporal, .Distinct_Absent, .Nan_Equal}
	vs_sq: query.Value_Set
	query.value_set_init(&vs_sq, h, sq_mode)
	defer query.value_set_destroy(&vs_sq)
	_, s1, _ := query.value_set_add(&vs_sq, query.NULL)
	_, s2, _ := query.value_set_add(&vs_sq, query.ABSENT)
	_, s3, _ := query.value_set_add(&vs_sq, query.ABSENT)
	_, s4, _ := query.value_set_add(&vs_sq, nan)
	_, s5, _ := query.value_set_add(&vs_sq, nan)
	_, s6, _ := query.value_set_add(&vs_sq, t_utc)
	_, s7, _ := query.value_set_add(&vs_sq, t_off)
	_, s8, _ := query.value_set_add(&vs_sq, plain_str)
	testing.expect(t, s1 && s2 && !s3 && s4 && !s5 && s6 && !s7 && s8)

	// Hash_Index with sq_mode matches Absent, NaN, and offset-equivalent datetimes.
	idx: query.Hash_Index
	query.hash_index_init(&idx, h, sq_mode)
	defer query.hash_index_destroy(&idx)
	testing.expect_value(t, query.hash_index_add(&idx, query.ABSENT, query.int_value(1)), query.Status.Ok)
	testing.expect_value(t, query.hash_index_add(&idx, query.NULL, query.int_value(2)), query.Status.Ok)
	testing.expect_value(t, query.hash_index_add(&idx, nan, query.int_value(3)), query.Status.Ok)
	testing.expect_value(t, query.hash_index_add(&idx, t_utc, query.int_value(4)), query.Status.Ok)
	testing.expect_value(t, query.hash_index_seal(&idx), query.Status.Ok)

	m_abs, _ := query.hash_index_lookup(&idx, query.ABSENT)
	m_null, _ := query.hash_index_lookup(&idx, query.NULL)
	m_nan, _ := query.hash_index_lookup(&idx, nan)
	m_off, _ := query.hash_index_lookup(&idx, t_off)
	m_plain, _ := query.hash_index_lookup(&idx, plain_str)
	testing.expect(t, len(m_abs) == 1 && m_abs[0].i == 1)
	testing.expect(t, len(m_null) == 1 && m_null[0].i == 2)
	testing.expect(t, len(m_nan) == 1 && m_nan[0].i == 3)
	testing.expect(t, len(m_off) == 1 && m_off[0].i == 4)
	testing.expect_value(t, len(m_plain), 0)

	// C3: runs_by with nan_distinct honors coll.temporal on container keys.
	ta, _ := query.make_array(h, 1)
	defer query.release(h, ta)
	_ = query.append_owned(h, &ta, query.retain(t_utc))
	tc, _ := query.make_array(h, 1)
	defer query.release(h, tc)
	_ = query.append_owned(h, &tc, query.retain(t_off))
	arr_t, _ := query.make_array(h, 2)
	defer query.release(h, arr_t)
	_ = query.append_owned(h, &arr_t, query.retain(ta))
	_ = query.append_owned(h, &arr_t, query.retain(tc))
	tgrps, _ := query.runs_by(h, arr_t, arr_t, .Group, coll = {rank = query.JSON_ORDER.rank, temporal = true}, nan_distinct = true)
	defer query.release(h, tgrps)
	testing.expect_value(t, query.length_of(h, tgrps), 1)
}

@(test)
collation_temporal_nulls_first_and_step_budgeted_order :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	// Temporal collation orders chronologically across offsets.
	t_later, _ := query.date_literal_value(h, query.text_borrowed("2026-01-01T00:00:00-02:00")) // 02:00 UTC
	defer query.release(h, t_later)
	t_earlier, _ := query.date_literal_value(h, query.text_borrowed("2026-01-01T01:00:00Z")) // 01:00 UTC
	defer query.release(h, t_earlier)

	tcoll := query.JSON_ORDER
	tcoll.temporal = true
	cmp, st := query.compare(h, t_earlier, t_later, tcoll)
	testing.expect_value(t, st, query.Status.Ok)
	testing.expect(t, cmp < 0)

	// nulls_first keeps Absent and Null first even when descending = true.
	nf_coll := query.JSON_ORDER
	nf_coll.nulls_first = true
	vals := [4]query.Value{query.int_value(1), query.NULL, query.int_value(3), query.ABSENT}
	ord: [4]int
	testing.expect_value(t, query.order_values(h, vals[:], ord[:], nf_coll, descending = true), query.Status.Ok)
	testing.expect_value(t, vals[ord[0]].kind, query.Kind.Absent)
	testing.expect_value(t, vals[ord[1]].kind, query.Kind.Null)
	testing.expect_value(t, vals[ord[2]].i, i64(3))
	testing.expect_value(t, vals[ord[3]].i, i64(1))

	// Step-budgeted radix path (N >= 64) succeeds with enough budget and aborts with .Budget when tiny.
	big_vals: [80]query.Value
	big_ord: [80]int
	for i in 0 ..< len(big_vals) {
		big_vals[i] = query.int_value(i64(len(big_vals) - i))
	}
	sb_ok := query.step_budget_init(10_000, nil)
	testing.expect_value(t, query.order_values(h, big_vals[:], big_ord[:], query.JSON_ORDER, false, nil, &sb_ok), query.Status.Ok)
	testing.expect_value(t, big_vals[big_ord[0]].i, i64(1))
	testing.expect_value(t, big_vals[big_ord[79]].i, i64(80))

	sb_tiny := query.step_budget_init(5, nil)
	testing.expect_value(t, query.order_values(h, big_vals[:], big_ord[:], query.JSON_ORDER, false, nil, &sb_tiny), query.Status.Error)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Budget)
	query.clear_error(h)
}

@(test)
set_ordered_and_collection_helpers :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	a := read_text(t, h, `[3, 1, 2, 1, 3]`)
	defer query.release(h, a)
	b := read_text(t, h, `[2, 4, 1]`)
	defer query.release(h, b)

	dist, st := query.set_ordered(h, a, query.ABSENT, .Distinct)
	testing.expect_value(t, st, query.Status.Ok)
	defer query.release(h, dist)
	testing.expect_value(t, as_json(h, dist), "[3,1,2]")

	uni, ust := query.set_ordered(h, a, b, .Union)
	testing.expect_value(t, ust, query.Status.Ok)
	defer query.release(h, uni)
	testing.expect_value(t, as_json(h, uni), "[3,1,2,4]")

	inter, ist := query.set_ordered(h, a, b, .Intersect)
	testing.expect_value(t, ist, query.Status.Ok)
	defer query.release(h, inter)
	testing.expect_value(t, as_json(h, inter), "[1,2]")

	exc, est := query.set_ordered(h, a, b, .Except)
	testing.expect_value(t, est, query.Status.Ok)
	defer query.release(h, exc)
	testing.expect_value(t, as_json(h, exc), "[3]")

	obj := read_text(t, h, `{"b": 2, "a": 1}`)
	defer query.release(h, obj)
	vals, vst := query.values_of(h, obj)
	testing.expect_value(t, vst, query.Status.Ok)
	defer query.release(h, vals)
	testing.expect_value(t, as_json(h, vals), "[2,1]")

	ents, enst := query.entries_array(h, obj)
	testing.expect_value(t, enst, query.Status.Ok)
	defer query.release(h, ents)
	testing.expect_value(t, as_json(h, ents), `[{"key":"b","value":2},{"key":"a","value":1}]`)

	rebuilt, fault, culprit, rst_fe := query.object_from_entries(h, ents)
	testing.expect_value(t, rst_fe, query.Status.Ok)
	testing.expect_value(t, fault, query.Entries_Fault.None)
	testing.expect_value(t, culprit.kind, query.Kind.Absent)
	defer query.release(h, rebuilt)
	testing.expect_value(t, as_json(h, rebuilt), `{"b":2,"a":1}`)

	_, _, _, fe_scalar := query.object_from_entries(h, query.int_value(1))
	testing.expect_value(t, fe_scalar, query.Status.Error)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Types)
	query.clear_error(h)

	rev, rst := query.array_reverse(h, b)
	testing.expect_value(t, rst, query.Status.Ok)
	defer query.release(h, rev)
	testing.expect_value(t, as_json(h, rev), "[1,4,2]")

	tv, tst := query.text_trim_chars(h, query.text_borrowed("xxhiyy"), "xy", true, true)
	testing.expect_value(t, tst, query.Status.Ok)
	defer query.release(h, tv)
	testing.expect_value(t, query.text_of(tv), "hi")

	sp_jq, sp_jq_st := query.text_split(h, query.text_borrowed(""), ",")
	testing.expect_value(t, sp_jq_st, query.Status.Ok)
	defer query.release(h, sp_jq)
	testing.expect_value(t, as_json(h, sp_jq), "[]")

	sp_sq, sp_sq_st := query.text_split(h, query.text_borrowed(""), ",", keep_empty = true)
	testing.expect_value(t, sp_sq_st, query.Status.Ok)
	defer query.release(h, sp_sq)
	testing.expect_value(t, as_json(h, sp_sq), `[""]`)

	testing.expect(t, query.is_named_nonfinite("NaN"))
	testing.expect(t, query.is_named_nonfinite("-nan"))
	testing.expect(t, query.is_named_nonfinite("+Infinity"))
	testing.expect(t, !query.is_named_nonfinite("123"))

	bgt := query.remaining_budget(h)
	testing.expect(t, bgt.depth > 0 && bgt.memory == 0)
}

@(test)
statistics_skip_nulls_and_bivariate_pairwise :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	with_nulls := read_text(t, h, `[1, null, 3, 5]`)
	defer query.release(h, with_nulls)

	iqr_v, iqr_st := query.iqr(h, with_nulls)
	testing.expect_value(t, iqr_st, query.Status.Ok)
	defer query.release(h, iqr_v)
	testing.expect_value(t, query.as_f64(iqr_v), 2.0)

	ewma_v, ewma_st := query.ewma(h, with_nulls, query.double_value(0.5))
	testing.expect_value(t, ewma_st, query.Status.Ok)
	defer query.release(h, ewma_v)
	testing.expect_value(t, query.as_f64(ewma_v), 3.5)

	inf_arr := query.make_array(h, 2) or_else panic("oom")
	defer query.release(h, inf_arr)
	_ = query.append_owned(h, &inf_arr, query.double_value(math.inf_f64(1)))
	_ = query.append_owned(h, &inf_arr, query.double_value(2.0))
	ewma_inf, eist := query.ewma(h, inf_arr, query.double_value(1.0))
	testing.expect(t, eist == .Ok && query.as_f64(ewma_inf) == 2.0)

	xs := read_text(t, h, `[1, null, 3, 4]`)
	defer query.release(h, xs)
	ys := read_text(t, h, `[2, 999, null, 8]`)
	defer query.release(h, ys)
	lr, lrst := query.bivariate(h, xs, ys, .Linreg, skip_nulls = true)
	testing.expect_value(t, lrst, query.Status.Ok)
	defer query.release(h, lr)
	slope, _ := query.member(h, lr, "slope")
	defer query.release(h, slope)
	testing.expect_value(t, query.as_f64(slope), 2.0)

	// Pairwise null-skip still rejects mismatched array lengths.
	short_y := read_text(t, h, `[1, 2]`)
	defer query.release(h, short_y)
	_, bad_len := query.bivariate(h, xs, short_y, .Corr, skip_nulls = true)
	testing.expect_value(t, bad_len, query.Status.Error)
	query.clear_error(h)

	// `summary` skips null elements in numeric arrays, returns null when all elements are null,
	// and still rejects non-null non-numeric elements.
	sum_nulls, sn_st := query.summary(h, with_nulls)
	testing.expect_value(t, sn_st, query.Status.Ok)
	defer query.release(h, sum_nulls)
	sum_clean := read_text(t, h, `[1, 3, 5]`)
	defer query.release(h, sum_clean)
	sum_expected, se_st := query.summary(h, sum_clean)
	testing.expect_value(t, se_st, query.Status.Ok)
	defer query.release(h, sum_expected)
	testing.expect_value(t, as_json(h, sum_nulls), as_json(h, sum_expected))

	all_nulls := read_text(t, h, `[null, null]`)
	defer query.release(h, all_nulls)
	sum_all_null, san_st := query.summary(h, all_nulls)
	testing.expect_value(t, san_st, query.Status.Ok)
	defer query.release(h, sum_all_null)
	testing.expect_value(t, query.type_of(sum_all_null), query.Type.Null)

	mixed_bad := read_text(t, h, `[1, null, "x"]`)
	defer query.release(h, mixed_bad)
	_, bad_sum_st := query.summary(h, mixed_bad)
	testing.expect_value(t, bad_sum_st, query.Status.Error)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Types)
	query.clear_error(h)
}

@(test)
facts_tag_number_copy_all_entries_and_values_same_numbers :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	fk, fok := query.fact_named("tag_number")
	testing.expect(t, fok && fk == .Tag_Number)

	// write_fact_to_handle sets and deletes .Tag_Number directly on an overlay handle.
	doc, derr := build_text(`{"a": 1}`, allocator = h.allocator)
	testing.expect(t, derr == nil)
	ov_root, ov, ost := query.overlay_from_doc(h, doc, doc_owned = true)
	testing.expect_value(t, ost, query.Status.Ok)
	defer query.release(h, ov_root)
	rh, rerr := edit.ensure_root(ov)
	testing.expect(t, rerr == nil)
	testing.expect_value(t, query.write_fact_to_handle(h, ov, rh, .Tag_Number, "", false, query.int_value(42)), query.Status.Ok)
	tn, tnst := query.fact_read(h, ov_root, .Tag_Number)
	testing.expect_value(t, tnst, query.Status.Ok)
	testing.expect_value(t, tn.i, i64(42))
	query.release(h, tn)

	testing.expect_value(t, query.write_fact_to_handle(h, ov, rh, .Comment, "", false, query.text_borrowed("hello")), query.Status.Ok)
	testing.expect_value(t, query.write_fact_to_handle(h, ov, rh, .Attribute, "id", true, query.text_borrowed("x1")), query.Status.Ok)

	// fact_entries lists comment, tag, and attribute without synthesized defaults.
	entries, est := query.fact_entries(h, ov_root)
	testing.expect_value(t, est, query.Status.Ok)
	defer query.release(h, entries)
	testing.expect_value(t, query.length_of(h, entries), 3)

	// fact_copy_all copies writable facts & attributes onto a synthetic target.
	copied, cst := query.fact_copy_all(h, query.int_value(99), ov_root)
	testing.expect_value(t, cst, query.Status.Ok)
	defer query.release(h, copied)
	c_tn, _ := query.fact_read(h, copied, .Tag_Number)
	c_id, _ := query.fact_read(h, copied, .Attribute, "id", true)
	defer query.release(h, c_tn)
	defer query.release(h, c_id)
	testing.expect_value(t, c_tn.i, i64(42))
	testing.expect_value(t, query.text_of(c_id), "x1")

	// Deleting .Tag_Number via write_fact_to_handle clears it.
	testing.expect_value(t, query.write_fact_to_handle(h, ov, rh, .Tag_Number, "", false, query.NULL), query.Status.Ok)
	tn2, _ := query.fact_read(h, ov_root, .Tag_Number)
	testing.expect_value(t, tn2.kind, query.Kind.Null)

	// values_same distinguishes int vs float and raw source numeric spellings.
	d_int := read_text(t, h, `1`)
	d_f1 := read_text(t, h, `1.0`)
	d_f2 := read_text(t, h, `1.00`)
	d_f1_b := read_text(t, h, `1.0`)
	defer query.release(h, d_int)
	defer query.release(h, d_f1)
	defer query.release(h, d_f2)
	defer query.release(h, d_f1_b)

	s_if, _ := query.values_same(h, d_int, d_f1)
	s_sp, _ := query.values_same(h, d_f1, d_f2)
	s_eq, _ := query.values_same(h, d_f1, d_f1_b)
	testing.expect(t, !s_if)
	testing.expect(t, !s_sp)
	testing.expect(t, s_eq)
}

@(test)
member_fast_walk_slice_regex_replace_and_to_rfc3339 :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	// member_fast with retain_node = false performs zero Doc_Block refcount traffic on direct nodes.
	doc_v := read_text(t, h, `{"a": 42, "s": "plain", "e": "a\nb", "n": {"k": [10, 20]}}`)
	defer query.release(h, doc_v)
	db := (^query.Doc_Block)(doc_v.p)
	rc_before := db.rc
	va, oa, sa := query.member_fast(h, doc_v, "a", false)
	testing.expect(t, sa == .Ok && !oa && db.rc == rc_before)
	testing.expect_value(t, query.as_f64(va), 42.0)

	ve, oe, se := query.member_fast(h, doc_v, "e", false)
	testing.expect(t, se == .Ok && oe)
	testing.expect_value(t, query.text_of(ve), "a\nb")
	query.release(h, ve)

	// walk_value_steps navigates nested object/array steps.
	steps := [3]tape.Step{tape.Name("n"), tape.Name("k"), tape.Index(1)}
	walked, wok, wst := query.walk_value_steps(h, doc_v, steps[:])
	testing.expect(t, wok && wst == .Ok)
	testing.expect_value(t, query.as_f64(walked), 20.0)
	query.release(h, walked)

	// slice on .Bytes and strict_int bounds.
	bv, _ := query.bytes_value(h, []u8{10, 20, 30, 40, 50})
	defer query.release(h, bv)
	bsl, bst := query.slice(h, bv, query.int_value(1), query.int_value(-1), strict_int = true)
	testing.expect_value(t, bst, query.Status.Ok)
	defer query.release(h, bsl)
	testing.expect_value(t, len(query.bytes_of(bsl)), 3)
	testing.expect(t, query.bytes_of(bsl)[0] == 20 && query.bytes_of(bsl)[2] == 40)

	_, bad_frac := query.slice(h, bv, query.double_value(1.5), query.int_value(3), strict_int = true)
	testing.expect_value(t, bad_frac, query.Status.Error)
	query.clear_error(h)
	bsl_max, bmax_st := query.slice(h, bv, query.int_value(0), query.double_value(9223372036854775808.0), strict_int = true)
	defer query.release(h, bsl_max)
	testing.expect(t, bmax_st == .Ok && len(query.bytes_of(bsl_max)) == 5)
	arr2 := read_text(t, h, `[10, 20]`)
	defer query.release(h, arr2)
	big_idx, _ := query.get(h, arr2, query.int_value(1 << 32))
	testing.expect_value(t, query.type_of(big_idx), query.Type.Null)
	big_p := read_text(t, h, `[4294967296]`)
	defer query.release(h, big_p)
	when size_of(int) == 4 {
		_, bsp_st := query.set_path(h, query.retain(arr2), big_p, query.int_value(1))
		testing.expect(t, bsp_st == .Error && h.err.kind == .Range)
		query.clear_error(h)
	}

	// regex_replace_template with numbered, named, and $$ escapes.
	re_arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&re_arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&re_arena)
	re, rerr := query.regex_compile_owned(`(?<k>[a-z]+)=(\d+)`, {}, mem.dynamic_arena_allocator(&re_arena))
	testing.expect_value(t, rerr.kind, regex.Error_Kind.None)
	rep, matched, rst := query.regex_replace_template(h, re, nil, "a=1 b=22", "${k}:$2($$)", all = true)
	testing.expect(t, rst == .Ok && matched)
	defer query.release(h, rep)
	testing.expect_value(t, query.text_of(rep), "a:1($) b:22($)")

	_, nomatch, nst := query.regex_replace_template(h, re, nil, "nothing", "$0", all = true)
	testing.expect(t, nst == .Ok && !nomatch)
	_, _, rbst := query.regex_replace_template(h, re, nil, "nothing", "$z", all = true)
	testing.expect_value(t, rbst, query.Status.Error)
	query.clear_error(h)

	// to_rfc3339 accepts ISO-8601 strings and temporal values while preserving numeric behavior.
	r1, s1 := query.to_rfc3339(h, query.text_borrowed("2026-01-01"))
	testing.expect_value(t, s1, query.Status.Ok)
	defer query.release(h, r1)
	testing.expect_value(t, query.text_of(r1), "2026-01-01T00:00:00Z")

	r2, s2 := query.to_rfc3339(h, query.text_borrowed("2026-01-01T01:00:00+01:00"))
	testing.expect_value(t, s2, query.Status.Ok)
	defer query.release(h, r2)
	testing.expect_value(t, query.text_of(r2), "2026-01-01T00:00:00Z")

	dt_opt, _ := query.date_literal_value(h, query.text_borrowed("2026-01-01T12:30Z"))
	defer query.release(h, dt_opt)
	r3, s3 := query.to_rfc3339(h, dt_opt)
	testing.expect_value(t, s3, query.Status.Ok)
	defer query.release(h, r3)
	testing.expect_value(t, query.text_of(r3), "2026-01-01T12:30:00Z")

	r4, s4 := query.to_rfc3339(h, query.text_borrowed("2024-01-01T00:00:00.12345678901234567890"))
	defer query.release(h, r4)
	testing.expect(t, s4 == .Ok && query.text_of(r4) == "2024-01-01T00:00:00.123456789Z")
	dt_frac, _ := query.date_literal_value(h, query.text_borrowed("2020-01-01T00:00:00.5Z"))
	defer query.release(h, dt_frac)
	r5, s5 := query.to_rfc3339(h, dt_frac)
	defer query.release(h, r5)
	r6, s6 := query.to_rfc3339(h, query.text_borrowed("2020-01-01T00:00:00.5Z"))
	defer query.release(h, r6)
	testing.expect(t, s5 == .Ok && query.text_of(r5) == "2020-01-01T00:00:00.5Z" && s6 == .Ok && query.text_of(r6) == "2020-01-01T00:00:00.5Z")
	tr_opt, trst := query.date_trunc_utc(h, query.text_borrowed("2026-01-01T12:30Z"), "hour")
	defer query.release(h, tr_opt)
	pt_opt, ptst := query.date_part_utc(h, query.text_borrowed("2026-01-01T12:30"), "minute")
	testing.expect(t, trst == .Ok && query.text_of(tr_opt) == "2026-01-01T12:00:00Z" && ptst == .Ok && query.as_f64(pt_opt) == 30.0)

	_, bad_str := query.to_rfc3339(h, query.text_borrowed("not-a-date"))
	testing.expect_value(t, bad_str, query.Status.Error)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Types)
	query.clear_error(h)
}
