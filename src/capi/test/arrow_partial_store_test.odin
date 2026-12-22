package capi_test

import "base:intrinsics"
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

@(test)
capi_partial_recovery_toml_xml_schema_and_store_io_edges :: proc(t: ^testing.T) {
	testkit.deadline(t)
	a := test_arena(t)
	defer capi.stury_arena_free(a)

	// 1. Tight-budget `stury_partial_snapshot_json` failure must NOT corrupt `ps` — subsequent feeds & snapshots still work!
	{
		ps: ^capi.Partial_Handle
		testing.expect_value(t, capi.stury_partial_new(a, capi.STURY_FORMAT_JSON, nil, nil, &ps).code, capi.Err_Code.Ok)
		defer capi.stury_partial_free(ps)

		st: capi.Partial_State_C
		p1, n1 := c_slice(`{"a":1,"b":2,"c":3,`)
		testing.expect_value(t, capi.stury_partial_feed(a, ps, p1, n1, false, &st).code, capi.Err_Code.Ok)
		testing.expect_value(t, st.status, capi.STURY_PARTIAL_INCOMPLETE)

		// Force a tight node budget on snapshot build -> fails cleanly without destroying `ps.pieces` or setting `STURY_PARTIAL_ERROR`!
		ps.base_opts.budget.nodes = 3
		out_p: [^]u8
		out_n: c.size_t
		snap_err := capi.stury_partial_snapshot_json(a, ps, &out_p, &out_n)
		testing.expect_value(t, snap_err.code, capi.Err_Code.Budget)

		// Subsequent feed on the SAME `ps` handle still succeeds cleanly!
		ps.base_opts.budget.nodes = 0
		p2, n2 := c_slice(`"d":true}`)
		testing.expect_value(t, capi.stury_partial_feed(a, ps, p2, n2, true, &st).code, capi.Err_Code.Ok)
		testing.expect_value(t, st.status, capi.STURY_PARTIAL_COMPLETE)
		testing.expect_value(t, capi.stury_partial_snapshot_json(a, ps, &out_p, &out_n).code, capi.Err_Code.Ok)
		testing.expect(t, strings.contains(string(out_p[:out_n]), `"d":true`))
	}

	// 2. TOML partial snapshot with `nan` and `inf` succeeds for both JSON and Doc snapshots on `is_last = true`.
	{
		ps_toml: ^capi.Partial_Handle
		testing.expect_value(t, capi.stury_partial_new(a, capi.STURY_FORMAT_TOML_1_0, nil, nil, &ps_toml).code, capi.Err_Code.Ok)
		defer capi.stury_partial_free(ps_toml)

		st: capi.Partial_State_C
		tp, tn := c_slice("x = nan\ny = inf\n")
		testing.expect_value(t, capi.stury_partial_feed(a, ps_toml, tp, tn, true, &st).code, capi.Err_Code.Ok)
		testing.expect_value(t, st.status, capi.STURY_PARTIAL_COMPLETE)

		out_p: [^]u8
		out_n: c.size_t
		testing.expect_value(t, capi.stury_partial_snapshot_json(a, ps_toml, &out_p, &out_n).code, capi.Err_Code.Ok)
		testing.expect(t, strings.contains(string(out_p[:out_n]), `"x":null`))

		tdoc: ^tape.Document
		testing.expect_value(t, capi.stury_partial_snapshot_doc(a, ps_toml, &tdoc).code, capi.Err_Code.Ok)
		defer capi.stury_doc_free(tdoc)
	}

	// 3. XML open-spine schema validation: defers missing required child while `<root>` is open, rejects closed invalid sibling eagerly.
	{
		xml_schema := `{"type":"object","required":["root"],"properties":{"root":{"type":"object","required":["a","b"],"properties":{"a":{"type":"object","required":["ok"]}}}}}`
		xsc := test_schema_compile(t, a, xml_schema)
		defer capi.stury_schema_free(xsc)

		ps_xml: ^capi.Partial_Handle
		testing.expect_value(t, capi.stury_partial_new(a, capi.STURY_FORMAT_XML, xsc, nil, &ps_xml).code, capi.Err_Code.Ok)
		defer capi.stury_partial_free(ps_xml)

		st: capi.Partial_State_C
		xp, xn := c_slice("<root><a><ok>1</ok></a>")
		testing.expect_value(t, capi.stury_partial_feed(a, ps_xml, xp, xn, false, &st).code, capi.Err_Code.Ok)
		testing.expect_value(t, st.status, capi.STURY_PARTIAL_INCOMPLETE)

		xp2, xn2 := c_slice("<b>2</b></root>")
		testing.expect_value(t, capi.stury_partial_feed(a, ps_xml, xp2, xn2, true, &st).code, capi.Err_Code.Ok)
		testing.expect_value(t, st.status, capi.STURY_PARTIAL_COMPLETE)
	}

	// 4. Schema `if`/`then`/`else` on an open object spine defers until the object closes.
	{
		cond_schema := `{"type":"object","if":{"properties":{"kind":{"const":"a"}},"required":["kind"]},"then":{"required":["payload"],"properties":{"payload":{"type":"string"}}}}`
		sc := test_schema_compile(t, a, cond_schema)
		defer capi.stury_schema_free(sc)

		ps_if: ^capi.Partial_Handle
		testing.expect_value(t, capi.stury_partial_new(a, capi.STURY_FORMAT_JSON, sc, nil, &ps_if).code, capi.Err_Code.Ok)
		defer capi.stury_partial_free(ps_if)

		st: capi.Partial_State_C
		c1, n1 := c_slice(`{"kind":"a",`)
		testing.expect_value(t, capi.stury_partial_feed(a, ps_if, c1, n1, false, &st).code, capi.Err_Code.Ok)
		testing.expect_value(t, st.status, capi.STURY_PARTIAL_INCOMPLETE)

		c2, n2 := c_slice(`"payload":"ok"}`)
		testing.expect_value(t, capi.stury_partial_feed(a, ps_if, c2, n2, true, &st).code, capi.Err_Code.Ok)
		testing.expect_value(t, st.status, capi.STURY_PARTIAL_COMPLETE)
	}

	// 5. `stury_store_query_json` rejects non-empty `file_opt` for SQL and `sq` with `STURY_ERR_INVALID_ARG`.
	{
		store: ^capi.Store_Handle
		testing.expect_value(t, capi.stury_store_open_memory(a, &store).code, capi.Err_Code.Ok)
		defer capi.stury_store_free(store)
		up, un := c_slice("a.json")
		udp, udn := c_slice(`[{"id":1}]`)
		testing.expect_value(t, capi.stury_store_put(a, store, up, un, udp, udn, capi.STURY_FORMAT_JSON, "a", capi.STURY_STORE_KEEP_RAW_AUTO, nil).code, capi.Err_Code.Ok)

		out_p: [^]u8
		out_n: c.size_t
		q1p, q1n := c_slice("SELECT 1")
		testing.expect_value(t, capi.stury_store_query_json(a, store, q1p, q1n, capi.STURY_QUERY_SQL, "a", &out_p, &out_n).code, capi.Err_Code.Invalid_Arg)

		q2p, q2n := c_slice("for x in sources.a { yield x }")
		testing.expect_value(t, capi.stury_store_query_json(a, store, q2p, q2n, capi.STURY_QUERY_SQ, "a", &out_p, &out_n).code, capi.Err_Code.Invalid_Arg)
	}
}

@(private = "file")
build_tiny_dict_arrow_stream :: proc() -> []u8 {
	// Minimal FlatBuffers encoder producing a valid dictionary-encoded Arrow IPC Stream:
	// Schema: [{name="color", type=Utf8, dict_id=0, indexType=i8 signed}, {name="n", type=Int64}]
	// Dict 0: ["red", "green"]
	// Record: [{"color":"red","n":10},{"color":null,"n":20},{"color":"green","n":30}]
	Fbb :: struct { buf: [dynamic]u8, head: int, slots: [dynamic]u32, obj_end: u32 }
	init :: proc(b: ^Fbb) { b.buf = make([dynamic]u8, 256); b.head = 256 }
	destroy :: proc(b: ^Fbb) { delete(b.buf); delete(b.slots); b^ = {} }
	off :: proc(b: ^Fbb) -> u32 { return u32(len(b.buf) - b.head) }
	prep :: proc(b: ^Fbb, align, extra: int) {
		used := len(b.buf) - b.head
		pad := (-(used + extra)) & (align - 1)
		need := pad + extra
		if b.head < need {
			nl := len(b.buf) * 2
			for nl - used < need { nl *= 2 }
			nb := make([dynamic]u8, nl)
			copy(nb[nl - used:], b.buf[b.head:])
			delete(b.buf)
			b.buf = nb
			b.head = nl - used
		}
		b.head -= pad
		for i in 0 ..< pad { b.buf[b.head + i] = 0 }
	}
	put :: proc(b: ^Fbb, v: $T) {
		prep(b, size_of(T), size_of(T))
		b.head -= size_of(T)
		when T == u8 || T == i8 { b.buf[b.head] = u8(v) }
		else when T == u16 || T == i16 { intrinsics.unaligned_store((^u16le)(&b.buf[b.head]), u16le(v)) }
		else when T == u32 || T == i32 { intrinsics.unaligned_store((^u32le)(&b.buf[b.head]), u32le(v)) }
		else when T == i64 { intrinsics.unaligned_store((^i64le)(&b.buf[b.head]), i64le(v)) }
	}
	str :: proc(b: ^Fbb, s: string) -> u32 {
		put(b, u8(0)); prep(b, 4, len(s) + 4); b.head -= len(s); copy(b.buf[b.head:], s); put(b, u32(len(s))); return off(b)
	}
	start :: proc(b: ^Fbb, n: int) { resize(&b.slots, n); for i in 0 ..< n { b.slots[i] = 0 }; b.obj_end = off(b) }
	slot :: proc(b: ^Fbb, s: int, v: $T, def: T = {}) {
		if v == def { return }
		when T == bool { put(b, u8(1 if v else 0)) } else { put(b, v) }
		b.slots[s] = off(b)
	}
	slot_off :: proc(b: ^Fbb, s: int, o: u32) {
		if o != 0 { prep(b, 4, 4); put(b, off(b) - o + 4); b.slots[s] = off(b) }
	}
	end :: proc(b: ^Fbb) -> u32 {
		put(b, i32(0)); o := off(b); n := len(b.slots)
		for n > 0 && b.slots[n - 1] == 0 { n -= 1 }
		for i := n - 1; i >= 0; i -= 1 { put(b, u16(o - b.slots[i]) if b.slots[i] != 0 else 0) }
		put(b, u16(o - b.obj_end)); put(b, u16((n + 2) * 2))
		vt := off(b); intrinsics.unaligned_store((^i32le)(&b.buf[len(b.buf) - int(o)]), i32le(i32(vt) - i32(o)))
		return o
	}
	finish :: proc(b: ^Fbb, root: u32) -> []u8 { prep(b, 4, 4); put(b, off(b) - root + 4); return b.buf[b.head:] }
	emit_msg :: proc(dst: ^[dynamic]u8, fb, body: []u8) {
		pm := (-len(fb)) & 7
		hdr: [8]u8
		intrinsics.unaligned_store((^u32le)(&hdr[0]), u32le(0xFFFFFFFF))
		intrinsics.unaligned_store((^i32le)(&hdr[4]), i32le(i32(len(fb) + pm)))
		append(dst, ..hdr[:]); append(dst, ..fb)
		for _ in 0 ..< pm { append(dst, 0) }
		if len(body) > 0 {
			append(dst, ..body)
			for _ in 0 ..< ((-len(body)) & 7) { append(dst, 0) }
		}
	}

	out := make([dynamic]u8)
	b: Fbb; init(&b); defer destroy(&b)

	// 1. Schema message.
	c_name := str(&b, "color")
	start(&b, 0); utf8_t := end(&b)
	start(&b, 2); slot(&b, 0, i32(8), i32(0)); slot(&b, 1, true, false); idx_t := end(&b)
	start(&b, 4); slot(&b, 0, i64(0), i64(0)); slot_off(&b, 1, idx_t); dict_enc := end(&b)
	start(&b, 7); slot_off(&b, 0, c_name); slot(&b, 1, true, false); slot(&b, 2, u8(5), u8(0)); slot_off(&b, 3, utf8_t); slot_off(&b, 4, dict_enc); f0 := end(&b)

	n_name := str(&b, "n")
	start(&b, 2); slot(&b, 0, i32(64), i32(0)); slot(&b, 1, true, false); int_t := end(&b)
	start(&b, 7); slot_off(&b, 0, n_name); slot(&b, 2, u8(2), u8(0)); slot_off(&b, 3, int_t); f1 := end(&b)

	prep(&b, 4, 12); put(&b, off(&b) - f1 + 4); put(&b, off(&b) - f0 + 4); put(&b, u32(2)); fvec := off(&b)
	start(&b, 4); slot_off(&b, 1, fvec); sch := end(&b)
	start(&b, 5); slot(&b, 0, i16(4), i16(0)); slot(&b, 1, u8(1), u8(0)); slot_off(&b, 2, sch); smsg := end(&b)
	emit_msg(&out, finish(&b, smsg), nil)

	// 2. DictionaryBatch message: ["red", "green"].
	destroy(&b); init(&b)
	dbody := make([dynamic]u8); defer delete(dbody)
	doffs := transmute([12]u8)[3]i32le{0, 3, 8}
	ddata := "redgreen"
	append(&dbody, ..doffs[:])
	for len(dbody) & 7 != 0 { append(&dbody, 0) }
	ddata_off := i64(len(dbody))
	append(&dbody, ..transmute([]u8)ddata)
	for len(dbody) & 7 != 0 { append(&dbody, 0) }
	prep(&b, 8, 48)
	put(&b, i64(len(ddata))); put(&b, ddata_off)
	put(&b, i64(len(doffs))); put(&b, i64(0))
	put(&b, i64(0)); put(&b, i64(0))
	put(&b, u32(3)); dboff := off(&b)
	prep(&b, 8, 16); put(&b, i64(0)); put(&b, i64(2)); put(&b, u32(1)); dnoff := off(&b)
	start(&b, 4); slot(&b, 0, i64(2), i64(0)); slot_off(&b, 1, dnoff); slot_off(&b, 2, dboff); drb := end(&b)
	start(&b, 3); slot(&b, 0, i64(0), i64(0)); slot_off(&b, 1, drb); db := end(&b)
	start(&b, 5); slot(&b, 0, i16(4), i16(0)); slot(&b, 1, u8(2), u8(0)); slot_off(&b, 2, db); slot(&b, 3, i64(len(dbody)), i64(0)); dmsg := end(&b)
	emit_msg(&out, finish(&b, dmsg), dbody[:])

	// 3. RecordBatch message: color=[0, null, 1], n=[10, 20, 30].
	destroy(&b); init(&b)
	rbody := make([dynamic]u8); defer delete(rbody)
	append(&rbody, u8(0x05)) // bits 0 and 2 valid, bit 1 null
	for len(rbody) & 7 != 0 { append(&rbody, 0) }
	idx_off := i64(len(rbody))
	append(&rbody, u8(0), u8(0), u8(1))
	for len(rbody) & 7 != 0 { append(&rbody, 0) }
	n_off := i64(len(rbody))
	nvals := transmute([24]u8)[3]i64le{10, 20, 30}
	append(&rbody, ..nvals[:])
	prep(&b, 8, 64)
	put(&b, i64(24)); put(&b, n_off)
	put(&b, i64(0)); put(&b, i64(0))
	put(&b, i64(3)); put(&b, idx_off)
	put(&b, i64(1)); put(&b, i64(0))
	put(&b, u32(4)); rboff := off(&b)
	prep(&b, 8, 32)
	put(&b, i64(0)); put(&b, i64(3))
	put(&b, i64(1)); put(&b, i64(3))
	put(&b, u32(2)); rnoff := off(&b)
	start(&b, 4); slot(&b, 0, i64(3), i64(0)); slot_off(&b, 1, rnoff); slot_off(&b, 2, rboff); rb := end(&b)
	start(&b, 5); slot(&b, 0, i16(4), i16(0)); slot(&b, 1, u8(3), u8(0)); slot_off(&b, 2, rb); slot(&b, 3, i64(len(rbody)), i64(0)); rmsg := end(&b)
	emit_msg(&out, finish(&b, rmsg), rbody[:])

	eos := [8]u8{0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 0}
	append(&out, ..eos[:])
	return out[:]
}

@(test)
capi_arrow_stream_open_dictionary_ipc :: proc(t: ^testing.T) {
	testkit.deadline(t)
	a := test_arena(t)
	defer capi.stury_arena_free(a)

	ipc := build_tiny_dict_arrow_stream()
	defer delete(ipc)

	stream: engine.Arrow_Array_Stream
	err := capi.stury_arrow_stream_open(a, raw_data(ipc), c.size_t(len(ipc)), capi.STURY_FORMAT_ARROW_STREAM, 0, nil, &stream)
	testing.expect_value(t, err.code, capi.Err_Code.Ok)
	defer capi.stury_arrow_stream_release(&stream)

	sch: engine.Arrow_Schema
	testing.expect_value(t, stream.get_schema(&stream, &sch), 0)
	defer capi.stury_arrow_schema_release(&sch)
	testing.expect_value(t, sch.n_children, i64(2))
	testing.expect_value(t, string(sch.children[0].format), "u")

	arr: engine.Arrow_Array
	testing.expect_value(t, stream.get_next(&stream, &arr), 0)
	testing.expect(t, arr.release != nil)
	defer capi.stury_arrow_array_release(&arr)

	doc: ^tape.Document
	testing.expect_value(t, capi.stury_doc_from_arrow(a, &sch, &arr, &doc).code, capi.Err_Code.Ok)
	defer capi.stury_doc_free(doc)
	testing.expect_value(t, test_write(t, a, doc, capi.STURY_FORMAT_JSON), `[{"color":"red","n":10},{"color":null,"n":20},{"color":"green","n":30}]`)
}

@(test)
capi_partial_then_else_and_snapshot_dups :: proc(t: ^testing.T) {
	testkit.deadline(t)
	a := test_arena(t)
	defer capi.stury_arena_free(a)

	// 1. Properties literally named `"then"` or `"else"` must NOT be deferred on an open object.
	{
		sc := test_schema_compile(t, a, `{"type":"object","properties":{"then":{"type":"integer"},"else":{"type":"string"}}}`)
		defer capi.stury_schema_free(sc)

		for bad_chunk in ([2]string{`{"then":"not-an-int",`, `{"else":123,`}) {
			ps: ^capi.Partial_Handle
			testing.expect_value(t, capi.stury_partial_new(a, capi.STURY_FORMAT_JSON, sc, nil, &ps).code, capi.Err_Code.Ok)
			defer capi.stury_partial_free(ps)
			st: capi.Partial_State_C
			p, n := c_slice(bad_chunk)
			err := capi.stury_partial_feed(a, ps, p, n, false, &st)
			testing.expectf(t, err.code == .Schema_Invalid, "chunk %q expected Schema_Invalid, got %v", bad_chunk, err.code)
			testing.expect_value(t, st.status, capi.STURY_PARTIAL_ERROR)
		}
	}

	// 2. Closed array item `/0` failing `if`/`then` must fail immediately even while root `""` and `/1` are open.
	{
		sc := test_schema_compile(t, a, `{"type":"array","items":{"type":"object","if":{"properties":{"k":{"const":"a"}},"required":["k"]},"then":{"properties":{"v":{"type":"integer"}}}}}`)
		defer capi.stury_schema_free(sc)

		ps_bad: ^capi.Partial_Handle
		testing.expect_value(t, capi.stury_partial_new(a, capi.STURY_FORMAT_JSON, sc, nil, &ps_bad).code, capi.Err_Code.Ok)
		defer capi.stury_partial_free(ps_bad)
		st: capi.Partial_State_C
		bp, bn := c_slice(`[{"k":"a","v":"BAD"},{"k":"a"`)
		testing.expect_value(t, capi.stury_partial_feed(a, ps_bad, bp, bn, false, &st).code, capi.Err_Code.Schema_Invalid)
		testing.expect_value(t, st.status, capi.STURY_PARTIAL_ERROR)

		// While valid closed `/0` + open `/1` continues cleanly and completes.
		ps_ok: ^capi.Partial_Handle
		testing.expect_value(t, capi.stury_partial_new(a, capi.STURY_FORMAT_JSON, sc, nil, &ps_ok).code, capi.Err_Code.Ok)
		defer capi.stury_partial_free(ps_ok)
		p1, n1 := c_slice(`[{"k":"a","v":1},{"k":"a",`)
		testing.expect_value(t, capi.stury_partial_feed(a, ps_ok, p1, n1, false, &st).code, capi.Err_Code.Ok)
		testing.expect_value(t, st.status, capi.STURY_PARTIAL_INCOMPLETE)
		p2, n2 := c_slice(`"v":2}]`)
		testing.expect_value(t, capi.stury_partial_feed(a, ps_ok, p2, n2, true, &st).code, capi.Err_Code.Ok)
		testing.expect_value(t, st.status, capi.STURY_PARTIAL_COMPLETE)
	}

	// 3. Closed nested object property failing `if`/`then` while root object is open must fail immediately.
	{
		sc := test_schema_compile(t, a, `{"type":"object","properties":{"sub":{"type":"object","if":{"properties":{"k":{"const":"a"}},"required":["k"]},"then":{"properties":{"v":{"type":"integer"}}}}}}`)
		defer capi.stury_schema_free(sc)

		ps: ^capi.Partial_Handle
		testing.expect_value(t, capi.stury_partial_new(a, capi.STURY_FORMAT_JSON, sc, nil, &ps).code, capi.Err_Code.Ok)
		defer capi.stury_partial_free(ps)
		st: capi.Partial_State_C
		p, n := c_slice(`{"sub":{"k":"a","v":"BAD"},"other":`)
		testing.expect_value(t, capi.stury_partial_feed(a, ps, p, n, false, &st).code, capi.Err_Code.Schema_Invalid)
		testing.expect_value(t, st.status, capi.STURY_PARTIAL_ERROR)
	}

	// 4. Root-level `if`/`then`/`else` still defers while root is open even when `else` fails on a child property.
	{
		sc := test_schema_compile(t, a, `{"type":"object","if":{"required":["kind"]},"then":{"properties":{"v":{"type":"string"}}},"else":{"properties":{"v":{"type":"integer"}}}}`)
		defer capi.stury_schema_free(sc)

		ps: ^capi.Partial_Handle
		testing.expect_value(t, capi.stury_partial_new(a, capi.STURY_FORMAT_JSON, sc, nil, &ps).code, capi.Err_Code.Ok)
		defer capi.stury_partial_free(ps)
		st: capi.Partial_State_C
		p1, n1 := c_slice(`{"v":"hello",`)
		testing.expect_value(t, capi.stury_partial_feed(a, ps, p1, n1, false, &st).code, capi.Err_Code.Ok)
		testing.expect_value(t, st.status, capi.STURY_PARTIAL_INCOMPLETE)
		p2, n2 := c_slice(`"kind":1}`)
		testing.expect_value(t, capi.stury_partial_feed(a, ps, p2, n2, true, &st).code, capi.Err_Code.Ok)
		testing.expect_value(t, st.status, capi.STURY_PARTIAL_COMPLETE)
	}

	// 5. `stury_partial_snapshot_doc` preserves `STURY_DUPS_FIRST` on cut partial documents.
	{
		bopts := capi.Build_Opts{dups_policy = capi.STURY_DUPS_FIRST}
		ps: ^capi.Partial_Handle
		testing.expect_value(t, capi.stury_partial_new(a, capi.STURY_FORMAT_JSON, nil, &bopts, &ps).code, capi.Err_Code.Ok)
		defer capi.stury_partial_free(ps)

		st: capi.Partial_State_C
		p, n := c_slice(`{"a":1,"a":2,`)
		testing.expect_value(t, capi.stury_partial_feed(a, ps, p, n, false, &st).code, capi.Err_Code.Ok)
		testing.expect_value(t, st.status, capi.STURY_PARTIAL_INCOMPLETE)

		snap_doc: ^tape.Document
		testing.expect_value(t, capi.stury_partial_snapshot_doc(a, ps, &snap_doc).code, capi.Err_Code.Ok)
		defer capi.stury_doc_free(snap_doc)

		an, ap := tape.member(tape.Reader{doc = snap_doc}, tape.ROOT, "a")
		testing.expect_value(t, ap, tape.Presence.Found)
		num, nok := tape.node_number(snap_doc, an)
		testing.expect(t, nok && num.kind == .Int && i64(num.bits) == 1)
	}
}
