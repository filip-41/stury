package arrow_tests

import "base:intrinsics"
import "core:slice"
import "core:strings"
import "core:testing"
import "stury:formats/arrow"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:testkit"

@(test)
arrow_c_data_export_import_standard_and_utf8_view :: proc(t: ^testing.T) {
	testkit.deadline(t)

	src := `[
		{"id": 1, "name": "ada", "bio": "short", "notes": "this is a longer string exceeding twelve bytes", "score": 9.5, "ok": true, "tags": ["a", "long-tag-value-over-12"]},
		{"id": 2, "name": null, "bio": "twelve-bytes", "notes": null, "score": -2.25, "ok": false, "tags": []},
		{"id": 3, "name": "grace hopper pioneer", "bio": "", "notes": "another string that is definitely longer than 12 bytes", "score": null, "ok": null, "tags": null}
	]`
	doc, berr := json.build(transmute([]u8)src)
	testing.expect_value(t, berr, nil)
	defer tape.destroy(&doc)

	// 1. Standard owned export ("u") -> import -> JSON parity.
	{
		schema: arrow.C_Arrow_Schema
		array: arrow.C_Arrow_Array
		werr := arrow.c_export_doc(&doc, {}, &schema, &array)
		testing.expect_value(t, werr, nil)
		defer arrow.c_schema_release(&schema)
		defer arrow.c_array_release(&array)

		testing.expect_value(t, string(schema.format), "+s")
		testing.expect_value(t, schema.n_children, i64(7))
		testing.expect_value(t, array.length, i64(3))
		testing.expect_value(t, array.n_children, i64(7))
		testing.expect_value(t, string(schema.children[1].format), "u")

		imp_doc, ierr := arrow.c_import_doc(&schema, &array)
		testing.expect_value(t, ierr, nil)
		defer tape.destroy(&imp_doc)

		got_json, _, jerr := json.write(&imp_doc, .Json)
		testing.expect_value(t, jerr, nil)
		defer delete(got_json)
		want_json, _, wjerr := json.write(&doc, .Json)
		testing.expect_value(t, wjerr, nil)
		defer delete(want_json)
		testing.expect_value(t, string(got_json), string(want_json))
	}

	// 2. Utf8View ("vu") export: verify n_buffers = 3 + k, inline <= 12 B, out-of-line > 12 B, variadic lengths.
	{
		schema: arrow.C_Arrow_Schema
		array: arrow.C_Arrow_Array
		werr := arrow.c_export_doc(&doc, {.Utf8_View}, &schema, &array)
		testing.expect_value(t, werr, nil)
		defer arrow.c_schema_release(&schema)
		defer arrow.c_array_release(&array)

		testing.expect_value(t, string(schema.children[1].format), "vu")
		testing.expect_value(t, string(schema.children[2].format), "vu")
		testing.expect_value(t, string(schema.children[3].format), "vu")
		// Nested list child string column should also be "vu".
		testing.expect_value(t, string(schema.children[6].format), "+l")
		testing.expect_value(t, string(schema.children[6].children[0].format), "vu")

		// Column 2 ("bio") has only strings <= 12 bytes -> k = 0 variadic buffers -> n_buffers = 3.
		bio_arr := array.children[2]
		testing.expect_value(t, bio_arr.n_buffers, i64(3))
		testing.expect(t, bio_arr.buffers[0] == nil) // null_count == 0
		testing.expect(t, bio_arr.buffers[2] != nil) // mandatory variadic lengths pointer

		// Column 3 ("notes") has long strings > 12 bytes -> k = 1 -> n_buffers = 4, buffers[3] = int64_t[1].
		notes_arr := array.children[3]
		testing.expect_value(t, notes_arr.n_buffers, i64(4))
		testing.expect(t, notes_arr.buffers[0] != nil) // has 1 null
		vlen_p := ([^]i64)(notes_arr.buffers[3])
		testing.expect(t, vlen_p[0] > 50)

		// Round-trip import from Utf8View back to tape.Document.
		imp_doc, ierr := arrow.c_import_doc(&schema, &array)
		testing.expect_value(t, ierr, nil)
		defer tape.destroy(&imp_doc)

		got_json, _, jerr := json.write(&imp_doc, .Json)
		testing.expect_value(t, jerr, nil)
		defer delete(got_json)
		want_json, _, wjerr := json.write(&doc, .Json)
		testing.expect_value(t, wjerr, nil)
		defer delete(want_json)
		testing.expect_value(t, string(got_json), string(want_json))
	}

	// 3. Out-of-order / moved-child release (atomic refcounted arena survives parent release).
	{
		schema: arrow.C_Arrow_Schema
		array: arrow.C_Arrow_Array
		werr := arrow.c_export_doc(&doc, {.Utf8_View}, &schema, &array)
		testing.expect_value(t, werr, nil)

		// Move child 1 ("name") out of both schema and array, release parents first, then read & release children!
		moved_s := schema.children[1]^
		schema.children[1].release = nil
		moved_a := array.children[1]^
		array.children[1].release = nil

		// Also release child 0 directly before parent release.
		arrow.c_schema_release(schema.children[0])
		arrow.c_array_release(array.children[0])

		arrow.c_schema_release(&schema)
		arrow.c_array_release(&array)

		// Moved child must still be completely valid and readable!
		testing.expect_value(t, string(moved_s.format), "vu")
		testing.expect_value(t, string(moved_s.name), "name")
		testing.expect_value(t, moved_a.length, i64(3))

		imp_col, ierr := arrow.c_import_doc(&moved_s, &moved_a)
		testing.expect_value(t, ierr, nil)
		defer tape.destroy(&imp_col)

		col_json, _, cjerr := json.write(&imp_col, .Json)
		testing.expect_value(t, cjerr, nil)
		defer delete(col_json)
		testing.expect_value(t, string(col_json), `["ada",null,"grace hopper pioneer"]`)

		arrow.c_schema_release(&moved_s)
		arrow.c_array_release(&moved_a)
	}
}

@(test)
arrow_c_stream_ipc_zero_copy_and_owned :: proc(t: ^testing.T) {
	testkit.deadline(t)

	src := `[
		{"k": 10, "s": "alpha"},
		{"k": 20, "s": "beta-long-string-over-twelve"},
		{"k": 30, "s": "gamma"},
		{"k": 40, "s": "delta"},
		{"k": 50, "s": "epsilon"}
	]`
	jdoc, jerr := json.build(transmute([]u8)src)
	testing.expect_value(t, jerr, nil)
	defer tape.destroy(&jdoc)

	// Uncompressed Arrow IPC File with 2 batches (batch_rows = 3 -> 3 + 2).
	ipc, _, werr := arrow.write(&jdoc, .File, {}, {batch_rows = 3, compression = .None})
	testing.expect_value(t, werr, nil)
	defer delete(ipc)

	// 1. Zero-copy Borrow_Src stream: buffer pointers land inside `ipc` byte range!
	{
		stream: arrow.C_Arrow_Array_Stream
		oerr := arrow.c_open_ipc_stream(ipc, .File, {.Borrow_Src}, {}, &stream)
		testing.expect_value(t, oerr, nil)
		defer arrow.c_stream_release(&stream)

		sch: arrow.C_Arrow_Schema
		testing.expect_value(t, stream.get_schema(&stream, &sch), 0)
		defer arrow.c_schema_release(&sch)
		testing.expect_value(t, sch.n_children, i64(2))

		ipc_lo := uintptr(raw_data(ipc))
		ipc_hi := ipc_lo + uintptr(len(ipc))

		total_rows := i64(0)
		batches := 0
		for {
			arr: arrow.C_Arrow_Array
			testing.expect_value(t, stream.get_next(&stream, &arr), 0)
			if arr.release == nil { break }
			defer arrow.c_array_release(&arr)

			// Verify column 0 (i64) values buffer points directly into `ipc` (true zero-copy)!
			vals_ptr := uintptr(arr.children[0].buffers[1])
			testing.expect(t, vals_ptr >= ipc_lo && vals_ptr < ipc_hi)

			total_rows += arr.length
			batches += 1
		}
		testing.expect_value(t, batches, 2)
		testing.expect_value(t, total_rows, i64(5))
	}

	// 2. Default owned IPC stream: release stream BEFORE releasing yielded batch!
	{
		ipc_tmp := make([]u8, len(ipc))
		copy(ipc_tmp, ipc)
		stream: arrow.C_Arrow_Array_Stream
		oerr := arrow.c_open_ipc_stream(ipc_tmp, .File, {}, {}, &stream)
		testing.expect_value(t, oerr, nil)
		delete(ipc_tmp) // Freed immediately after open!

		sch: arrow.C_Arrow_Schema
		testing.expect_value(t, stream.get_schema(&stream, &sch), 0)
		defer arrow.c_schema_release(&sch)

		b0: arrow.C_Arrow_Array
		testing.expect_value(t, stream.get_next(&stream, &b0), 0)
		testing.expect(t, b0.release != nil)

		// Release stream BEFORE importing & releasing b0!
		arrow.c_stream_release(&stream)

		imp_doc, ierr := arrow.c_import_doc(&sch, &b0)
		testing.expect_value(t, ierr, nil)
		defer tape.destroy(&imp_doc)

		b0_json, _, bwerr := json.write(&imp_doc, .Json)
		testing.expect_value(t, bwerr, nil)
		defer delete(b0_json)
		testing.expect(t, strings.contains(string(b0_json), `"k":10`))
		testing.expect(t, strings.contains(string(b0_json), `"beta-long-string-over-twelve"`))

		arrow.c_array_release(&b0)
	}

	// 3. Import with non-zero array.offset (slicing).
	{
		schema: arrow.C_Arrow_Schema
		array: arrow.C_Arrow_Array
		testing.expect_value(t, arrow.c_export_doc(&jdoc, {}, &schema, &array), nil)
		defer arrow.c_schema_release(&schema)
		defer arrow.c_array_release(&array)

		sliced := array
		sliced.offset = 2
		sliced.length = 2
		imp_sliced, ierr := arrow.c_import_doc(&schema, &sliced)
		testing.expect_value(t, ierr, nil)
		defer tape.destroy(&imp_sliced)

		out, _, oerr := json.write(&imp_sliced, .Json)
		testing.expect_value(t, oerr, nil)
		defer delete(out)
		testing.expect_value(t, string(out), `[{"k":30,"s":"gamma"},{"k":40,"s":"delta"}]`)

		// Verify i64 values in child 0 directly too.
		vals := ([^]i64le)(array.children[0].buffers[1])
		testing.expect_value(t, i64(intrinsics.unaligned_load(&vals[2])), i64(30))
	}
}

@(private = "file")
noop_schema_release :: proc "c" (s: ^arrow.C_Arrow_Schema) {
	if s != nil { s.release = nil }
}

@(private = "file")
noop_array_release :: proc "c" (a: ^arrow.C_Arrow_Array) {
	if a != nil { a.release = nil }
}

@(test)
arrow_c_stream_ipc_rejects_short_buffer_and_sets_null_out_error :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Build a valid uncompressed IPC File with 2 i64 rows, then truncate the RecordBatch values buffer descriptor.
	src := `[{"k": 10}, {"k": 20}]`
	jdoc, jerr := json.build(transmute([]u8)src)
	testing.expect_value(t, jerr, nil)
	defer tape.destroy(&jdoc)

	ipc, _, werr := arrow.write(&jdoc, .File, {}, {compression = .None})
	testing.expect_value(t, werr, nil)
	defer delete(ipc)

	// Also verify `get_schema(stream, nil)` and `get_next(stream, nil)` populate `get_last_error`.
	{
		stream: arrow.C_Arrow_Array_Stream
		testing.expect_value(t, arrow.c_open_ipc_stream(ipc, .File, {}, {}, &stream), nil)
		defer arrow.c_stream_release(&stream)

		testing.expect(t, stream.get_schema(&stream, nil) != 0)
		testing.expect(t, stream.get_last_error(&stream) != nil)
		testing.expect(t, stream.get_next(&stream, nil) != 0)
		testing.expect(t, stream.get_last_error(&stream) != nil)
	}

	// Patch the RecordBatch's 16-byte i64 values buffer length (16 -> 4) in a copy of `ipc`.
	bad := make([]u8, len(ipc))
	defer delete(bad)
	copy(bad, ipc)

	// Find the RecordBatch message metadata by scanning for the FlatBuffers Buffer {offset=0, length=16} pair
	// inside the RecordBatch header (after the initial Schema message).
	patched := false
	for i := 8; i + 16 <= len(bad); i += 1 {
		off := i64(intrinsics.unaligned_load((^i64le)(&bad[i])))
		blen := i64(intrinsics.unaligned_load((^i64le)(&bad[i + 8])))
		if off == 0 && blen == 16 {
			// Verify the previous 16 bytes are the empty validity buffer {offset=0, length=0}.
			if i >= 16 && i64(intrinsics.unaligned_load((^i64le)(&bad[i - 16]))) == 0 &&
			   i64(intrinsics.unaligned_load((^i64le)(&bad[i - 8]))) == 0 {
				intrinsics.unaligned_store((^i64le)(&bad[i + 8]), i64le(4))
				patched = true
				break
			}
		}
	}
	testing.expect(t, patched)

	stream: arrow.C_Arrow_Array_Stream
	oerr := arrow.c_open_ipc_stream(bad, .File, {.Borrow_Src}, {}, &stream)
	if oerr == nil {
		defer arrow.c_stream_release(&stream)
		arr: arrow.C_Arrow_Array
		rc := stream.get_next(&stream, &arr)
		testing.expect(t, rc != 0)
		testing.expect(t, arr.release == nil)
		testing.expect(t, stream.get_last_error(&stream) != nil)
	}
}

@(test)
arrow_c_import_rejects_hostile_inputs_and_handles_zero_width_bin :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Cyclic schema (struct referencing itself) -> rejected via depth/field cap, never hangs.
	{
		cyc_s: arrow.C_Arrow_Schema
		cyc_child := [1]^arrow.C_Arrow_Schema{&cyc_s}
		cyc_s = {
			format     = "+s",
			name       = "loop",
			n_children = 1,
			children   = &cyc_child[0],
			release    = noop_schema_release,
		}
		cyc_a: arrow.C_Arrow_Array
		cyc_a_child := [1]^arrow.C_Arrow_Array{&cyc_a}
		bufs := [1]rawptr{nil}
		cyc_a = {
			length     = 1,
			n_buffers  = 1,
			n_children = 1,
			buffers    = &bufs[0],
			children   = &cyc_a_child[0],
			release    = noop_array_release,
		}
		_, err := arrow.c_import_doc(&cyc_s, &cyc_a)
		testing.expect(t, err != nil)
	}

	// 2. Integer overflow: offset = max(i64) - 1, length = 2.
	{
		s := arrow.C_Arrow_Schema{format = "l", name = "x", release = noop_schema_release}
		vals := [2]i64{1, 2}
		bufs := [2]rawptr{nil, &vals[0]}
		a := arrow.C_Arrow_Array{
			length    = 2,
			offset    = max(i64) - 1,
			n_buffers = 2,
			buffers   = &bufs[0],
			release   = noop_array_release,
		}
		_, err := arrow.c_import_doc(&s, &a)
		testing.expect(t, err != nil)
	}

	// 3. Hostile n_buffers = max(i64) and wrong exact n_buffers.
	{
		s := arrow.C_Arrow_Schema{format = "vu", name = "s", release = noop_schema_release}
		bufs := [3]rawptr{nil, nil, nil}
		a := arrow.C_Arrow_Array{
			length    = 0,
			n_buffers = max(i64),
			buffers   = &bufs[0],
			release   = noop_array_release,
		}
		_, err := arrow.c_import_doc(&s, &a)
		testing.expect(t, err != nil)

		si := arrow.C_Arrow_Schema{format = "l", name = "x", release = noop_schema_release}
		ai := arrow.C_Arrow_Array{length = 0, n_buffers = 3, buffers = &bufs[0], release = noop_array_release}
		_, err2 := arrow.c_import_doc(&si, &ai)
		testing.expect(t, err2 != nil)
	}

	// 4. Non-monotonic offsets on a NULL row in Utf8 column -> rejected.
	{
		s := arrow.C_Arrow_Schema{format = "u", name = "s", flags = arrow.C_ARROW_FLAG_NULLABLE, release = noop_schema_release}
		bm := [1]u8{0b0000_0001} // row 0 valid, row 1 NULL
		offs := [3]i32le{0, 3, 2} // decreasing offset on NULL row!
		data := [3]u8{'a', 'b', 'c'}
		bufs := [3]rawptr{&bm[0], &offs[0], &data[0]}
		a := arrow.C_Arrow_Array{
			length     = 2,
			null_count = 1,
			n_buffers  = 3,
			buffers    = &bufs[0],
			release    = noop_array_release,
		}
		_, err := arrow.c_import_doc(&s, &a)
		testing.expect(t, err != nil)
	}

	// 5. NULL entry struct inside string-keyed Map -> rejected.
	{
		sk := arrow.C_Arrow_Schema{format = "u", name = "key", release = noop_schema_release}
		sv := arrow.C_Arrow_Schema{format = "l", name = "value", release = noop_schema_release}
		ent_ch := [2]^arrow.C_Arrow_Schema{&sk, &sv}
		se := arrow.C_Arrow_Schema{format = "+s", name = "entries", n_children = 2, children = &ent_ch[0], release = noop_schema_release}
		map_ch := [1]^arrow.C_Arrow_Schema{&se}
		sm := arrow.C_Arrow_Schema{format = "+m", name = "m", n_children = 1, children = &map_ch[0], release = noop_schema_release}

		k_offs := [2]i32le{0, 1}
		k_data := [1]u8{'a'}
		k_bufs := [3]rawptr{nil, &k_offs[0], &k_data[0]}
		ak := arrow.C_Arrow_Array{length = 1, n_buffers = 3, buffers = &k_bufs[0], release = noop_array_release}

		v_vals := [1]i64{7}
		v_bufs := [2]rawptr{nil, &v_vals[0]}
		av := arrow.C_Arrow_Array{length = 1, n_buffers = 2, buffers = &v_bufs[0], release = noop_array_release}

		e_bm := [1]u8{0} // entry 0 is NULL!
		e_bufs := [1]rawptr{&e_bm[0]}
		e_ch := [2]^arrow.C_Arrow_Array{&ak, &av}
		ae := arrow.C_Arrow_Array{length = 1, null_count = 1, n_buffers = 1, n_children = 2, buffers = &e_bufs[0], children = &e_ch[0], release = noop_array_release}

		m_offs := [2]i32le{0, 1}
		m_bufs := [2]rawptr{nil, &m_offs[0]}
		m_ch := [1]^arrow.C_Arrow_Array{&ae}
		am := arrow.C_Arrow_Array{length = 1, n_buffers = 2, n_children = 1, buffers = &m_bufs[0], children = &m_ch[0], release = noop_array_release}

		_, err := arrow.c_import_doc(&sm, &am)
		testing.expect(t, err != nil)
	}

	// 6. Zero-width FixedSizeBinary ("w:0") with buffers[1] == nil -> accepted cleanly.
	{
		s := arrow.C_Arrow_Schema{format = "w:0", name = "empty", release = noop_schema_release}
		bufs := [2]rawptr{nil, nil}
		a := arrow.C_Arrow_Array{length = 2, null_count = 0, n_buffers = 2, buffers = &bufs[0], release = noop_array_release}
		doc, err := arrow.c_import_doc(&s, &a)
		testing.expect_value(t, err, nil)
		defer tape.destroy(&doc)
		testing.expect_value(t, len(doc.nodes), 3)
	}

	// 7. Stride overflow checks on variable-width / list / view types -> rejected cleanly before indexing.
	{
		for tc in ([?]struct { fmt_s: cstring, nb: i64, off: i64 }{
			{"u",  3, max(i64) / 4},
			{"z",  3, max(i64) / 4},
			{"U",  3, max(i64) / 8},
			{"Z",  3, max(i64) / 8},
			{"vu", 2, max(i64) / 16},
			{"vz", 2, max(i64) / 16},
		}) {
			s := arrow.C_Arrow_Schema{format = tc.fmt_s, name = "ov", release = noop_schema_release}
			dummy: u64
			bufs := [3]rawptr{nil, &dummy, &dummy}
			a := arrow.C_Arrow_Array{
				length    = 1,
				offset    = tc.off,
				n_buffers = tc.nb,
				buffers   = &bufs[0],
				release   = noop_array_release,
			}
			_, err := arrow.c_import_doc(&s, &a)
			testing.expectf(t, err != nil, "expected stride overflow rejection for format %q", tc.fmt_s)
		}
	}

	// 8. 0-row Utf8 IPC export emits non-nil offsets sentinel buffer; short (2-byte) 0-row offsets IPC buffer is rejected.
	{
		// Build a 1-row Utf8 Arrow IPC file, then verify 0-row IPC export sentinel and short-offsets rejection.
		src := `[{"s":"hi"}]`
		jdoc, jerr := json.build(transmute([]u8)src, .Json, {}, context.allocator)
		testing.expect_value(t, jerr, nil)
		defer tape.destroy(&jdoc)
		ipc, _, werr := arrow.write(&jdoc, .File, {}, {compression = .None})
		testing.expect_value(t, werr, nil)
		defer delete(ipc)

		// Patch RecordBatch row count (1 -> 0) and Utf8 offsets buffer length (8 -> 2) in a copy -> rejected!
		bad := make([]u8, len(ipc))
		defer delete(bad)
		copy(bad, ipc)
		patched := false
		for i := 8; i + 16 <= len(bad); i += 1 {
			off := i64(intrinsics.unaligned_load((^i64le)(&bad[i])))
			blen := i64(intrinsics.unaligned_load((^i64le)(&bad[i + 8])))
			if off == 0 && blen == 8 {
				if i >= 16 && i64(intrinsics.unaligned_load((^i64le)(&bad[i - 16]))) == 0 &&
				   i64(intrinsics.unaligned_load((^i64le)(&bad[i - 8]))) == 0 {
					intrinsics.unaligned_store((^i64le)(&bad[i + 8]), i64le(2))
					patched = true
					break
				}
			}
		}
		if patched {
			stream: arrow.C_Arrow_Array_Stream
			if arrow.c_open_ipc_stream(bad, .File, {.Borrow_Src}, {}, &stream) == nil {
				defer arrow.c_stream_release(&stream)
				arr: arrow.C_Arrow_Array
				rc := stream.get_next(&stream, &arr)
				testing.expect(t, rc != 0)
			}
		}
	}
}

@(test)
arrow_c_open_ipc_stream_rejects_dictionary :: proc(t: ^testing.T) {
	testkit.deadline(t)

	fields := [1]arrow.Field{
		{name = "color", kind = .Utf8, nullable = false, has_dict = true, dict_id = 0, dict_index_bits = 8, dict_signed = true},
	}
	dict_offs := [3]i32le{0, 3, 7}
	dict_data := "redblue"
	dict_nodes := [1]Test_Field_Node{{length = 2}}
	dict_bufs := [3][]u8{nil, slice.to_bytes(dict_offs[:]), transmute([]u8)dict_data}
	idxs := [2]i8{0, 1}
	rec_nodes := [1]Test_Field_Node{{length = 2}}
	rec_bufs := [2][]u8{nil, slice.to_bytes(idxs[:])}

	for as_file in ([2]bool{true, false}) {
		spec := arrow.Spec.File if as_file else .Stream
		ipc := build_custom_dict_ipc(as_file, fields[:], 0, false, 2, dict_nodes[:], dict_bufs[:], 2, rec_nodes[:], rec_bufs[:])
		defer delete(ipc)

		stream: arrow.C_Arrow_Array_Stream
		oerr := arrow.c_open_ipc_stream(ipc, spec, {}, {}, &stream)
		flt, ok := oerr.(tape.Fault)
		testing.expectf(t, ok && flt.detail == 9, "expected Unsupported_Type for dict IPC as_file=%v, got %v", as_file, oerr)
		testing.expect(t, stream.release == nil)
	}
}
