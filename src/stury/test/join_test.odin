package stury_tests

import "core:strings"
import "core:testing"
import "stury:engine"
import "stury:formats/dsv"
import "stury:formats/json"
import "stury:lib/query"
import "stury:stury"
import "stury:testkit"

@(private = "file")
noop_emit_join :: proc(_: rawptr, _: []u8) -> bool { return true }

@(test)
native_multi_source_joins_and_hash_joins :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `jq_compile_with_joins` (`hash_join`, `left_join`, `semi_join`, `anti_join`).
	jprog, jerrs := stury.jq_compile_with_joins(`hash_join([{"id":1,"name":"Ada"},{"id":2,"name":"Bob"}]; .uid; .id) | map({order: .[0].oid, user: .[1].name})`)
	testing.expect_value(t, len(jerrs), 0)
	defer stury.destroy(jprog)

	Capture :: struct {
		out: [dynamic]string,
	}
	cap := Capture{}
	defer {
		for s in cap.out {
			delete(s)
		}
		delete(cap.out)
	}
	cap_emit :: proc(ctx: rawptr, bytes: []u8) -> bool {
		c := (^Capture)(ctx)
		append(&c.out, strings.clone(string(bytes)))
		return true
	}
	orders := transmute([]u8)string(`[{"oid":10,"uid":1},{"oid":11,"uid":99},{"oid":12,"uid":2}]`)
	jres := stury.jq_run(jprog, orders, json.Spec.Json, cap_emit, &cap)
	defer stury.destroy(&jres)
	testing.expect_value(t, jres.err, stury.Query_Error.None)
	testing.expect_value(t, len(cap.out), 1)
	if len(cap.out) == 1 {
		testing.expect_value(t, cap.out[0], `[{"order":10,"user":"Ada"},{"order":12,"user":"Bob"}]`)
	}

	// 2. `load_aux_sources` + `aux_binding_for` + `aux_binding_hash_index` + `jq_join_hash_eval` + `hash_join_fields`.
	users_csv := transmute([]u8)string("id,name\n1,Ada\n2,Bob\n")
	aux_sources := [?]stury.Aux_Source{{name = "users", src = users_csv, spec = dsv.Spec.Csv, index_by_key = "id"}}

	aux_set, lres := stury.load_aux_sources(nil, aux_sources[:])
	testing.expect_value(t, lres.err, engine.Exec_Error.None)
	defer stury.destroy(&aux_set)

	binding, found := stury.aux_binding_for(&aux_set, "users")
	testing.expect(t, found && binding != nil)

	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)

	ridx, is := stury.aux_binding_hash_index(binding, &h)
	testing.expect_value(t, is, query.Status.Ok)
	defer stury.destroy(&ridx)

	lk_prog, lke := stury.jq_compile(`.uid`)
	testing.expect_value(t, len(lke), 0)
	defer stury.destroy(lk_prog)

	ldoc, lerr := stury.build(transmute([]u8)string(`[{"oid":10,"uid":"1"},{"oid":11,"uid":"2"}]`), json.Spec.Json)
	testing.expect_value(t, lerr, stury.Error(nil))
	defer stury.destroy(&ldoc)
	lval, lvs := query.document_value(&h, ldoc, owned = false)
	testing.expect_value(t, lvs, query.Status.Ok)
	defer query.release(&h, lval)

	joined_v, jhs := stury.jq_join_hash_eval(&h, lval, &ridx, lk_prog, .Inner, .Merge_Right)
	testing.expect_value(t, jhs, query.Status.Ok)
	defer query.release(&h, joined_v)
	jbuf: [dynamic]u8
	defer delete(jbuf)
	testing.expect_value(t, query.write_json(&h, &jbuf, joined_v), query.Status.Ok)
	testing.expect(t, strings.contains(string(jbuf[:]), `"name":"Ada"`) && strings.contains(string(jbuf[:]), `"name":"Bob"`))

	// `jq_join_lookup_object` `.First`, `.Last`, and `.Group` modes (deduplicated onto `query.index_by`).
	dup_doc, derr := stury.build(transmute([]u8)string(`[{"k":"a","v":1},{"k":"a","v":2},{"k":"b","v":3}]`), json.Spec.Json)
	testing.expect_value(t, derr, stury.Error(nil))
	defer stury.destroy(&dup_doc)
	dup_v, dvs := query.document_value(&h, dup_doc, owned = false)
	testing.expect_value(t, dvs, query.Status.Ok)
	defer query.release(&h, dup_v)

	kprog, ke := stury.jq_compile(`.k`)
	testing.expect_value(t, len(ke), 0)
	defer stury.destroy(kprog)

	first_obj, fs := stury.jq_join_lookup_object(&h, dup_v, kprog, .First)
	last_obj, ls := stury.jq_join_lookup_object(&h, dup_v, kprog, .Last)
	group_obj, gs := stury.jq_join_lookup_object(&h, dup_v, kprog, .Group)
	testing.expect(t, fs == .Ok && ls == .Ok && gs == .Ok)
	defer query.release(&h, first_obj)
	defer query.release(&h, last_obj)
	defer query.release(&h, group_obj)

	for tc in ([?]struct {
		v:    query.Value,
		want: string,
	}{
		{first_obj, `{"a":{"k":"a","v":1},"b":{"k":"b","v":3}}`},
		{last_obj, `{"a":{"k":"a","v":2},"b":{"k":"b","v":3}}`},
		{group_obj, `{"a":[{"k":"a","v":1},{"k":"a","v":2}],"b":[{"k":"b","v":3}]}`},
	}) {
		clear(&jbuf)
		testing.expect_value(t, query.write_json(&h, &jbuf, tc.v), query.Status.Ok)
		testing.expect_value(t, string(jbuf[:]), tc.want)
	}

	// `hash_join_fields` direct heap helper.
	rval, rvs := stury.aux_binding_to_value(binding, &h)
	testing.expect_value(t, rvs, query.Status.Ok)
	defer query.release(&h, rval)
	rval_plain_doc, rpe := stury.build(users_csv, dsv.Spec.Csv)
	testing.expect_value(t, rpe, stury.Error(nil))
	defer stury.destroy(&rval_plain_doc)
	rval_plain, rpvs := query.document_value(&h, rval_plain_doc, owned = false)
	testing.expect_value(t, rpvs, query.Status.Ok)
	defer query.release(&h, rval_plain)

	hjf, hjfs := stury.hash_join_fields(&h, lval, rval_plain, "uid", "id", .Inner, .Merge_Right)
	testing.expect_value(t, hjfs, query.Status.Ok)
	defer query.release(&h, hjf)
	testing.expect_value(t, query.length_of(&h, hjf), 2)

	// 3. `execute_with_sources` streaming join over NDJSON main input + CSV auxiliary table.
	Join_Ctx :: struct {
		matched: int,
	}
	jctx := Join_Ctx{}
	aux_eval_cb :: proc(ctx: rawptr, aux: ^stury.Aux_Set, doc: ^stury.Document, _: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
		jc := (^Join_Ctx)(ctx)
		b, ok := stury.aux_binding_for(aux, "users")
		if !ok {
			return .Failed
		}
		h_loc: query.Heap
		query.heap_init(&h_loc, context.allocator)
		defer query.heap_destroy(&h_loc)
		idx, ierr := stury.aux_binding_hash_index(b, &h_loc)
		if ierr != .Ok {
			return .Failed
		}
		defer stury.destroy(&idx)
		row, rs := query.document_value(&h_loc, doc^, owned = false)
		if rs != .Ok {
			return .Failed
		}
		defer query.release(&h_loc, row)
		uid, us := query.member(&h_loc, row, "uid")
		if us != .Ok {
			return .Failed
		}
		defer query.release(&h_loc, uid)
		matches, ms := query.hash_index_lookup(&idx, uid)
		if ms != .Ok {
			return .Failed
		}
		if len(matches) > 0 {
			jc.matched += 1
			if !engine.emit_bytes(emit, transmute([]u8)string("hit")) {
				return .Stopped
			}
		}
		return .None
	}
	ndjson_orders := transmute([]u8)string("{\"oid\":1,\"uid\":\"1\"}\n{\"oid\":2,\"uid\":\"9\"}\n{\"oid\":3,\"uid\":\"2\"}\n")
	exec_res, load_res := stury.execute_with_sources(nil, ndjson_orders, json.Spec.Json, .Lines, aux_sources[:], {
		aux_eval = aux_eval_cb,
		aux_ctx  = &jctx,
		exec     = {emit = {fn = noop_emit_join}},
	})
	testing.expect_value(t, load_res.err, engine.Exec_Error.None)
	testing.expect_value(t, exec_res.err, engine.Exec_Error.None)
	testing.expect_value(t, jctx.matched, 2)
	testing.expect_value(t, exec_res.emitted, u64(2))
}
