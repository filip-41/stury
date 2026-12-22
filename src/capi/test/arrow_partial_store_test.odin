package capi_test

import "core:c"
import "core:strings"
import "core:testing"
import "stury:capi"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:testkit"

@(test)
capi_arrow_export_stream_and_import :: proc(t: ^testing.T) {
	testkit.deadline(t)
	a := test_arena(t)
	defer capi.stury_arena_free(a)

	// 1. Export JSON doc -> standard Arrow + Utf8View Arrow -> import back to stury_doc_t -> write JSON.
	json_src := `[{"id":1,"name":"ada","note":"a long string exceeding twelve bytes"},{"id":2,"name":"bob","note":null}]`
	doc := test_build(t, a, json_src, capi.STURY_FORMAT_JSON)
	defer capi.stury_doc_free(doc)

	schema: engine.Arrow_Schema
	array: engine.Arrow_Array
	err := capi.stury_doc_export_arrow(a, doc, capi.STURY_ARROW_UTF8_VIEW, &schema, &array)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
	defer capi.stury_arrow_schema_release(&schema)
	defer capi.stury_arrow_array_release(&array)

	testing.expect_value(t, string(schema.format), "+s")
	testing.expect_value(t, schema.n_children, i64(3))
	testing.expect_value(t, string(schema.children[1].format), "vu")
	testing.expect_value(t, array.length, i64(2))

	imp_doc: ^tape.Document
	err = capi.stury_doc_from_arrow(a, &schema, &array, &imp_doc)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
	defer capi.stury_doc_free(imp_doc)

	roundtrip := test_write(t, a, imp_doc, capi.STURY_FORMAT_JSON)
	testing.expect_value(t, roundtrip, json_src)

	// 2. stury_doc_export_arrow_stream with batch_rows = 1.
	stream: engine.Arrow_Array_Stream
	err = capi.stury_doc_export_arrow_stream(a, doc, 0, 1, &stream)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
	defer capi.stury_arrow_stream_release(&stream)

	ss: engine.Arrow_Schema
	testing.expect_value(t, stream.get_schema(&stream, &ss), 0)
	defer capi.stury_arrow_schema_release(&ss)

	batches := 0
	for {
		ba: engine.Arrow_Array
		testing.expect_value(t, stream.get_next(&stream, &ba), 0)
		if ba.release == nil { break }
		testing.expect_value(t, ba.length, i64(1))
		capi.stury_arrow_array_release(&ba)
		batches += 1
	}
	testing.expect_value(t, batches, 2)

	// 3. stury_arrow_stream_open on CSV and NDJSON.
	csv_src := "k,v\na,1\nb,2\n"
	cp, cn := c_slice(csv_src)
	csv_stream: engine.Arrow_Array_Stream
	err = capi.stury_arrow_stream_open(a, cp, cn, capi.STURY_FORMAT_CSV, 0, nil, &csv_stream)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
	defer capi.stury_arrow_stream_release(&csv_stream)
	cs: engine.Arrow_Schema
	testing.expect_value(t, csv_stream.get_schema(&csv_stream, &cs), 0)
	defer capi.stury_arrow_schema_release(&cs)
	testing.expect_value(t, cs.n_children, i64(2))

	ndjson_src := "{\"x\":1}\n{\"x\":2}\n{\"x\":3}\n"
	np, nn := c_slice(ndjson_src)
	nd_stream: engine.Arrow_Array_Stream
	err = capi.stury_arrow_stream_open(a, np, nn, capi.STURY_FORMAT_JSON, 0, nil, &nd_stream)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
	defer capi.stury_arrow_stream_release(&nd_stream)
	nb: engine.Arrow_Array
	testing.expect_value(t, nd_stream.get_next(&nd_stream, &nb), 0)
	testing.expect_value(t, nb.length, i64(3))
	capi.stury_arrow_array_release(&nb)
}

@(test)
capi_partial_streaming_schema_and_snapshots :: proc(t: ^testing.T) {
	testkit.deadline(t)
	a := test_arena(t)
	defer capi.stury_arena_free(a)

	schema_src := `{"type":"object","required":["name","age"],"properties":{"name":{"type":"string"},"age":{"type":"integer","minimum":0}}}`
	schema_handle := test_schema_compile(t, a, schema_src)
	defer capi.stury_schema_free(schema_handle)

	ps: ^capi.Partial_Handle
	err := capi.stury_partial_new(a, capi.STURY_FORMAT_JSON, schema_handle, nil, &ps)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
	defer capi.stury_partial_free(ps)

	st: capi.Partial_State_C
	// Chunk 1: incomplete object missing required "age" -> deferred on open root!
	c1 := `{"name":"ad`
	p1, n1 := c_slice(c1)
	err = capi.stury_partial_feed(a, ps, p1, n1, false, &st)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
	testing.expect_value(t, st.status, capi.STURY_PARTIAL_INCOMPLETE)
	testing.expect_value(t, string(st.open_path), "/name")

	// Chunk 2: closes "name", still incomplete object -> snapshot valid JSON!
	c2 := `a",`
	p2, n2 := c_slice(c2)
	err = capi.stury_partial_feed(a, ps, p2, n2, false, &st)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
	testing.expect_value(t, st.status, capi.STURY_PARTIAL_INCOMPLETE)

	out_p: [^]u8
	out_n: c.size_t
	err = capi.stury_partial_snapshot_json(a, ps, &out_p, &out_n)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
	testing.expect_value(t, string(out_p[:out_n]), `{"name":"ada"}`)

	snap_doc: ^tape.Document
	err = capi.stury_partial_snapshot_doc(a, ps, &snap_doc)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
	defer capi.stury_doc_free(snap_doc)
	testing.expect_value(t, test_write(t, a, snap_doc, capi.STURY_FORMAT_JSON), `{"name":"ada"}`)

	// Chunk 3: completes object with valid age.
	c3 := `"age":36}`
	p3, n3 := c_slice(c3)
	err = capi.stury_partial_feed(a, ps, p3, n3, true, &st)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
	testing.expect_value(t, st.status, capi.STURY_PARTIAL_COMPLETE)
	testing.expect_value(t, st.open_path_len, c.size_t(0))

	// Feeding after STURY_PARTIAL_COMPLETE must fail with Invalid_Arg and preserve COMPLETE status.
	err = capi.stury_partial_feed(a, ps, p3, 1, true, &st)
	testing.expect_value(t, err.code, capi.Err_Code.Invalid_Arg)
	testing.expect_value(t, st.status, capi.STURY_PARTIAL_COMPLETE)

	// Closed invalid root with `is_last = false` must be rejected immediately (not deferred).
	{
		ps_closed: ^capi.Partial_Handle
		testing.expect_value(t, capi.stury_partial_new(a, capi.STURY_FORMAT_JSON, schema_handle, nil, &ps_closed).code, capi.Err_Code.Ok)
		defer capi.stury_partial_free(ps_closed)
		closed_missing := `{"name":"ada"}`
		cp, cn := c_slice(closed_missing)
		err = capi.stury_partial_feed(a, ps_closed, cp, cn, false, &st)
		testing.expect_value(t, err.code, capi.Err_Code.Schema_Invalid)
		testing.expect_value(t, st.status, capi.STURY_PARTIAL_ERROR)
	}

	// Combinator (oneOf) and enum on open container must defer until container closes.
	{
		comb_schema := `{"oneOf":[{"type":"object","required":["a","b"],"properties":{"a":{"type":"integer"},"b":{"type":"string"}}},{"type":"object","required":["x"],"properties":{"x":{"type":"boolean"}}}]}`
		comb_sc := test_schema_compile(t, a, comb_schema)
		defer capi.stury_schema_free(comb_sc)

		ps_comb: ^capi.Partial_Handle
		testing.expect_value(t, capi.stury_partial_new(a, capi.STURY_FORMAT_JSON, comb_sc, nil, &ps_comb).code, capi.Err_Code.Ok)
		defer capi.stury_partial_free(ps_comb)

		pa, na := c_slice(`{"a":1,`)
		testing.expect_value(t, capi.stury_partial_feed(a, ps_comb, pa, na, false, &st).code, capi.Err_Code.Ok)
		testing.expect_value(t, st.status, capi.STURY_PARTIAL_INCOMPLETE)

		pb, nb := c_slice(`"b":"ok"}`)
		testing.expect_value(t, capi.stury_partial_feed(a, ps_comb, pb, nb, true, &st).code, capi.Err_Code.Ok)
		testing.expect_value(t, st.status, capi.STURY_PARTIAL_COMPLETE)
	}

	// JSON5 partial snapshot with NaN / Infinity succeeds for both JSON and Doc snapshots.
	{
		ps_j5: ^capi.Partial_Handle
		testing.expect_value(t, capi.stury_partial_new(a, capi.STURY_FORMAT_JSON5, nil, nil, &ps_j5).code, capi.Err_Code.Ok)
		defer capi.stury_partial_free(ps_j5)

		j5p, j5n := c_slice(`{a: NaN, b: Infinity,`)
		testing.expect_value(t, capi.stury_partial_feed(a, ps_j5, j5p, j5n, false, &st).code, capi.Err_Code.Ok)
		testing.expect_value(t, capi.stury_partial_snapshot_json(a, ps_j5, &out_p, &out_n).code, capi.Err_Code.Ok)
		testing.expect(t, strings.contains(string(out_p[:out_n]), `"a":null`))

		j5_doc: ^tape.Document
		testing.expect_value(t, capi.stury_partial_snapshot_doc(a, ps_j5, &j5_doc).code, capi.Err_Code.Ok)
		defer capi.stury_doc_free(j5_doc)
	}

	// Eager schema rejection on a closed invalid field while root is still open; snapshot after error must fail.
	ps_bad: ^capi.Partial_Handle
	err = capi.stury_partial_new(a, capi.STURY_FORMAT_JSON, schema_handle, nil, &ps_bad)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
	defer capi.stury_partial_free(ps_bad)

	bad_chunk := `{"age":-5,`
	bp, bn := c_slice(bad_chunk)
	err = capi.stury_partial_feed(a, ps_bad, bp, bn, false, &st)
	testing.expect_value(t, err.code, capi.Err_Code.Schema_Invalid)
	testing.expect_value(t, st.status, capi.STURY_PARTIAL_ERROR)
	testing.expect_value(t, capi.stury_partial_snapshot_json(a, ps_bad, &out_p, &out_n).code, capi.Err_Code.Invalid_Arg)
}

@(test)
capi_store_memory_crud_index_search_and_query :: proc(t: ^testing.T) {
	testkit.deadline(t)
	a := test_arena(t)
	defer capi.stury_arena_free(a)

	store: ^capi.Store_Handle
	err := capi.stury_store_open_memory(a, &store)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
	defer capi.stury_store_free(store)

	users_json := `[{"id":"u1","name":"Ada Lovelace","city":"London"},{"id":"u2","name":"Grace Hopper","city":"New York"}]`
	orders_csv := "order_id,user_id,amount\n100,u1,42\n101,u2,99\n102,u1,15\n"

	up, un := c_slice("users.json")
	udp, udn := c_slice(users_json)
	fid1: u32
	err = capi.stury_store_put(a, store, up, un, udp, udn, capi.STURY_FORMAT_JSON, "users", capi.STURY_STORE_KEEP_RAW_AUTO, &fid1)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
	testing.expect(t, fid1 > 0)

	op, on := c_slice("orders.csv")
	odp, odn := c_slice(orders_csv)
	fid2: u32
	err = capi.stury_store_put(a, store, op, on, odp, odn, capi.STURY_FORMAT_CSV, "orders", capi.STURY_STORE_KEEP_RAW_AUTO, &fid2)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)

	// Hash index + SQL join query.
	err = capi.stury_store_index_add(a, store, "idx_user_id", "users", "id", true)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)

	out_p: [^]u8
	out_n: c.size_t
	err = capi.stury_store_index_ls_json(a, store, &out_p, &out_n)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
	testing.expect(t, strings.contains(string(out_p[:out_n]), `"idx_user_id"`))

	sql_q := "SELECT u.name, o.amount FROM orders o JOIN users u ON o.user_id = u.id ORDER BY o.order_id"
	qp, qn := c_slice(sql_q)
	err = capi.stury_store_query_json(a, store, qp, qn, capi.STURY_QUERY_SQL, nil, &out_p, &out_n)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
	testing.expect(t, strings.contains(string(out_p[:out_n]), `"Ada Lovelace"`))
	testing.expect(t, strings.contains(string(out_p[:out_n]), `"Grace Hopper"`))

	// Trigram fuzzy search.
	sq_p, sq_n := c_slice("Lovelace")
	err = capi.stury_store_search_json(a, store, sq_p, sq_n, 10, 0, &out_p, &out_n)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
	testing.expect(t, strings.contains(string(out_p[:out_n]), `"users.json"`))

	// In-place jq edit + get + ls + stat + mv + compact + rm.
	ep, en := c_slice(`.[0].city = "Prague"`)
	ref_p, ref_n := c_slice("users")
	err = capi.stury_store_edit(a, store, ref_p, ref_n, ep, en, capi.STURY_QUERY_JQ)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)

	err = capi.stury_store_get(a, store, ref_p, ref_n, capi.STURY_FORMAT_JSON, &out_p, &out_n)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
	testing.expect(t, strings.contains(string(out_p[:out_n]), `"Prague"`))

	err = capi.stury_store_ls_json(a, store, nil, &out_p, &out_n)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
	testing.expect(t, strings.contains(string(out_p[:out_n]), `"orders.csv"`))
	testing.expect(t, strings.contains(string(out_p[:out_n]), `"mode":"tabular"`))

	err = capi.stury_store_stat_json(a, store, nil, &out_p, &out_n)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
	testing.expect(t, strings.contains(string(out_p[:out_n]), `"files":2`))

	np2, nn2 := c_slice("people/users.json")
	err = capi.stury_store_mv(a, store, ref_p, ref_n, np2, nn2, "people")
	testing.expect_value(t, err.code, capi.Err_Code.Ok)

	err = capi.stury_store_index_rm(a, store, "idx_user_id")
	testing.expect_value(t, err.code, capi.Err_Code.Ok)

	err = capi.stury_store_compact(a, store)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)

	rp, rn := c_slice("people")
	err = capi.stury_store_rm(a, store, rp, rn)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
}
