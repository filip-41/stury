package stury_tests

import "core:testing"
import "stury:engine"
import "stury:formats/dsv"
import "stury:formats/json"
import "stury:lib/query"
import "stury:stury"
import "stury:testkit"

@(test)
native_multi_source_joins_and_hash_joins :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Native jq `hash_join` prelude builtin (`hash_join`, `left_join`, `semi_join`, `anti_join`).
	jprog, jerrs := stury.jq_compile(`hash_join([{"id":1,"name":"Ada"},{"id":2,"name":"Bob"}]; .uid; .id) | map({order: .[0].oid, user: .[1].name})`)
	testing.expect_value(t, len(jerrs), 0)
	defer stury.destroy(jprog)

	col: Test_Collect
	defer test_collect_destroy(&col)
	orders := transmute([]u8)string(`[{"oid":10,"uid":1},{"oid":11,"uid":99},{"oid":12,"uid":2}]`)
	jres := stury.jq_run(jprog, orders, json.Spec.Json, test_emit, &col)
	defer stury.destroy(&jres)
	testing.expect_value(t, jres.err, stury.Query_Error.None)
	assert_items_equal(t, col.items[:], {`[{"order":10,"user":"Ada"},{"order":12,"user":"Bob"}]`})

	// 2. `load_aux_sources` + `aux_binding_for` + `aux_binding_to_value` + `query.hash_index_build`.
	users_csv := transmute([]u8)string("id,name\n1,Ada\n2,Bob\n")
	aux_sources := [?]stury.Aux_Source{{name = "users", src = users_csv, spec = dsv.Spec.Csv}}

	aux_set, lres := stury.load_aux_sources(nil, aux_sources[:])
	testing.expect_value(t, lres.err, engine.Exec_Error.None)
	defer engine.destroy_aux_set(&aux_set)

	binding, found := stury.aux_binding_for(&aux_set, "users")
	testing.expect(t, found && binding != nil)

	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)

	rval, rvs := stury.aux_binding_to_value(binding, &h)
	testing.expect_value(t, rvs, query.Status.Ok)
	defer query.release(&h, rval)

	field_id_key :: proc(_: rawptr, h: ^query.Heap, row: query.Value) -> (key: query.Value, ok: bool, status: query.Status) {
		if query.type_of(row) != .Object { return query.ABSENT, false, .Ok }
		v := query.member(h, row, "id") or_return
		return v, v.kind != .Absent, .Ok
	}
	ridx, is := query.hash_index_build(&h, rval, field_id_key)
	testing.expect_value(t, is, query.Status.Ok)
	defer query.hash_index_destroy(&ridx)

	k1 := query.text_borrowed("1")
	m1, ms1 := query.hash_index_lookup(&ridx, k1)
	testing.expect(t, ms1 == .Ok && len(m1) == 1)

	// 3. `jq_run` streaming join over NDJSON main input + CSV auxiliary table via `Query_Options.aux`.
	sprog, serrs := stury.jq_compile(`hash_join($users; .uid; .id) | {oid: .[0].oid, name: .[1].name}`, {variables = {"users"}})
	testing.expect_value(t, len(serrs), 0)
	defer stury.destroy(sprog)

	col2: Test_Collect
	defer test_collect_destroy(&col2)
	ndjson_orders := transmute([]u8)string("{\"oid\":1,\"uid\":\"1\"}\n{\"oid\":2,\"uid\":\"9\"}\n{\"oid\":3,\"uid\":\"2\"}\n")
	sres := stury.jq_run(sprog, ndjson_orders, json.Spec.Json, test_emit, &col2, {framing = .Lines, aux = aux_sources[:]})
	defer stury.destroy(&sres)
	testing.expect_value(t, sres.err, stury.Query_Error.None)
	assert_items_equal(t, col2.items[:], {`{"oid":1,"name":"Ada"}`, `{"oid":3,"name":"Bob"}`})
}
