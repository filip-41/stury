package arrow_tests

import "base:intrinsics"
import "base:runtime"
import "core:bytes"
import "core:io"
import "core:mem"
import "core:testing"
import "stury:formats/arrow"
import "stury:formats/cbor"
import "stury:formats/dsv"
import "stury:lang/jq"
import "stury:formats/json"
import "stury:lang/jsonpath"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"
import "stury:lib/query"
import "stury:lib/schema/rules"
import "stury:testkit"
import "stury:formats/yaml"

arrow_roundtrip_doc :: proc(
	t: ^testing.T,
	src_doc: ^tape.Document,
	spec := arrow.Spec.File,
	enc := arrow.DEFAULT_ENCODE_OPTIONS,
	validate := false,
	loc := #caller_location,
) -> (ipc: []u8, adoc: tape.Document) {
	werr: arrow.Write_Error
	ipc, _, werr = arrow.write(src_doc, spec, {}, enc)
	testing.expectf(t, werr == nil, "arrow.write failed: %v", werr, loc = loc)
	if validate {
		testing.expect_value(t, arrow.validate(ipc, spec), nil, loc = loc)
	}
	berr: tape.Error
	adoc, berr = arrow.build(ipc, spec)
	testing.expectf(t, berr == nil, "arrow.build failed: %v", berr, loc = loc)
	return ipc, adoc
}

arrow_write_json :: proc(
	t: ^testing.T,
	src_json: string,
	spec := arrow.Spec.File,
	wopts := ops_write.Options{},
	enc := arrow.DEFAULT_ENCODE_OPTIONS,
	loc := #caller_location,
) -> []u8 {
	jdoc, jerr := json.build(transmute([]u8)src_json)
	testing.expect_value(t, jerr, nil, loc = loc)
	defer tape.destroy(&jdoc)
	ipc, _, werr := arrow.write(&jdoc, spec, wopts, enc)
	testing.expectf(t, werr == nil, "arrow.write failed: %v", werr, loc = loc)
	return ipc
}

arrow_roundtrip_json :: proc(
	t: ^testing.T,
	src_json: string,
	spec := arrow.Spec.File,
	enc := arrow.DEFAULT_ENCODE_OPTIONS,
	validate := false,
	loc := #caller_location,
) -> (ipc: []u8, adoc: tape.Document) {
	jdoc, jerr := json.build(transmute([]u8)src_json)
	testing.expect_value(t, jerr, nil, loc = loc)
	defer tape.destroy(&jdoc)
	return arrow_roundtrip_doc(t, &jdoc, spec, enc, validate, loc)
}

arrow_readback_json :: proc(t: ^testing.T, ipc: []u8, spec: arrow.Spec, loc := #caller_location) -> string {
	adoc, berr := arrow.build(ipc, spec)
	testing.expectf(t, berr == nil, "arrow rebuild failed: %v", berr, loc = loc)
	defer tape.destroy(&adoc)
	out_json, _, jwerr := json.write(&adoc)
	testing.expect_value(t, jwerr, nil, loc = loc)
	return string(out_json)
}

@(private = "file")
arrow_stream_roundtrip_json :: proc(t: ^testing.T, docs: []^tape.Document, spec: arrow.Spec, label := "", loc := #caller_location) -> string {
	acc: ops_write.Columnar_Accum
	arrow.schema_accum_init(&acc, context.allocator)
	for d, i in docs {
		ok, aerr := ops_write.columnar_accum_add(&acc, d, tape.ROOT)
		testing.expectf(t, ok && aerr == nil, "%s prescan chunk %d err=%v", label, i, aerr, loc = loc)
	}
	schema, serr := arrow.schema_accum_finish(&acc)
	testing.expect_value(t, serr, nil, loc = loc)
	defer arrow.destroy_schema(&schema)

	buf: bytes.Buffer
	bytes.buffer_init_allocator(&buf, 0, 1024, context.allocator)
	defer bytes.buffer_destroy(&buf)
	sw: arrow.Stream_Writer
	ok, werr := arrow.stream_writer_begin_schema(&sw, bytes.buffer_to_stream(&buf), spec, {}, arrow.DEFAULT_ENCODE_OPTIONS, &schema, context.allocator)
	testing.expectf(t, ok && werr == nil, "%s spec=%v stream begin ok=%v err=%v", label, spec, ok, werr, loc = loc)
	defer arrow.stream_writer_destroy(&sw)
	for d in docs {
		testing.expect_value(t, arrow.stream_writer_write_doc(&sw, d, tape.ROOT), nil, loc = loc)
	}
	testing.expect_value(t, arrow.stream_writer_finish(&sw), nil, loc = loc)
	return arrow_readback_json(t, bytes.buffer_to_bytes(&buf), spec, loc)
}

@(test)
arrow_file_and_stream_flat_roundtrip :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src_json := `[
		{"id": 1, "score": 9.5, "ok": true,  "name": "alice", "note": null},
		{"id": -2, "score": -0.25, "ok": false, "name": "bob", "note": "hi"},
		{"id": 3000000000, "score": 0.0, "ok": null, "name": "", "note": "héllo 🚀"},
		{"id": 4, "score": 12.75, "ok": true,  "name": null, "note": "end"}
	]`
	jdoc, jerr := json.build(transmute([]u8)src_json)
	testing.expect_value(t, jerr, nil)
	defer tape.destroy(&jdoc)

	for spec in ([?]arrow.Spec{.File, .Stream}) {
		for comp in ([?]arrow.Compression_Codec{.None, .LZ4_Frame, .Zstd}) {
			ipc, _, werr := arrow.write(&jdoc, spec, {}, {batch_rows = 2, compression = comp})
			testing.expectf(t, werr == nil, "spec=%v comp=%v werr=%v", spec, comp, werr)
			defer delete(ipc)

			verr := arrow.validate(ipc, spec)
			testing.expectf(t, verr == nil, "spec=%v comp=%v verr=%v", spec, comp, verr)

			adoc, berr := arrow.build(ipc, spec)
			testing.expectf(t, berr == nil, "spec=%v comp=%v berr=%v", spec, comp, berr)
			defer tape.destroy(&adoc)

			// Verify zero-copy for uncompressed IPC and `.Owns_Src` for LZ4_Frame.
			if comp == .None {
				testing.expect(t, .Owns_Src not_in adoc.flags)
				testing.expect(t, raw_data(adoc.src) == raw_data(ipc))
			} else {
				testing.expect(t, .Owns_Src in adoc.flags)
			}

			// Verify flat Arrow document uses `Tabular_Ext`.
			testing.expect(t, adoc.ext != nil)
			_, is_tab := adoc.ext.format.(tape.Tabular_Ext)
			testing.expect(t, is_tab)

			// Check cell values and row count directly on the Arrow `tape.Document`.
			r := tape.Reader{doc = &adoc}
			row0, p0 := tape.element(r, tape.ROOT, 0)
			testing.expect_value(t, p0, tape.Presence.Found)
			id0, pid := tape.member(r, row0, "id")
			testing.expect_value(t, pid, tape.Presence.Found)
			num0, nok := tape.node_number(&adoc, id0)
			testing.expect(t, nok && num0.kind == .Int && i64(num0.bits) == 1)

			row2, _ := tape.element(r, tape.ROOT, 2)
			note2, _ := tape.member(r, row2, "note")
			buf: [64]u8
			s2, s2ok := tape.node_text(&adoc, note2, buf[:])
			testing.expect(t, s2ok && s2 == "héllo 🚀")

			ok2, _ := tape.member(r, row2, "ok")
			testing.expect_value(t, adoc.nodes[ok2].kind, tape.Kind.Null)

			n_rows, np, _ := tape.length(r, tape.ROOT, context.allocator)
			testing.expect(t, np == .Found && n_rows == 4)
		}
	}
}

@(test)
arrow_all_integer_and_float_widths_and_binary :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Build a JSON document with integers, floats, and raw byte strings.
	num_json := `[
		{"i8": -120, "i16": -30000, "i32": -100000, "i64": -9000000000, "u8": 250, "u16": 65000, "u32": 4000000000, "u64": 18000000000000000000, "f32": 1.5, "f64": 3.141592653589793}
	]`

	fields := []arrow.Field{
		{name = "i8",  kind = .Int, bit_width = 8,  is_signed = true,  nullable = true},
		{name = "i16", kind = .Int, bit_width = 16, is_signed = true,  nullable = true},
		{name = "i32", kind = .Int, bit_width = 32, is_signed = true,  nullable = true},
		{name = "i64", kind = .Int, bit_width = 64, is_signed = true,  nullable = true},
		{name = "u8",  kind = .Int, bit_width = 8,  is_signed = false, nullable = true},
		{name = "u16", kind = .Int, bit_width = 16, is_signed = false, nullable = true},
		{name = "u32", kind = .Int, bit_width = 32, is_signed = false, nullable = true},
		{name = "u64", kind = .Int, bit_width = 64, is_signed = false, nullable = true},
		{name = "f32", kind = .Floating_Point, precision = .Single,    nullable = true},
		{name = "f64", kind = .Floating_Point, precision = .Double,    nullable = true},
	}
	explicit_schema := arrow.Schema{fields = fields}

	ipc, adoc := arrow_roundtrip_json(t, num_json, .File, {schema = &explicit_schema})
	defer delete(ipc)
	defer tape.destroy(&adoc)

	r := tape.Reader{doc = &adoc}
	row0, _ := tape.element(r, tape.ROOT, 0)

	for ic in ([?]struct {
		col:  string,
		want: i64,
	}{
		{"i8", -120}, {"i16", -30000}, {"i32", -100000}, {"i64", -9000000000},
		{"u8", 250}, {"u16", 65000}, {"u32", 4000000000},
	}) {
		n, p := tape.member(r, row0, ic.col)
		testing.expectf(t, p == .Found, "missing %s", ic.col)
		v, ok := tape.node_number(&adoc, n)
		testing.expectf(t, ok && v.kind == .Int && i64(v.bits) == ic.want, "%s: got %v want %d", ic.col, v, ic.want)
	}

	u64_node, _ := tape.member(r, row0, "u64")
	u64_num, u64_ok := tape.node_number(&adoc, u64_node)
	testing.expect(t, u64_ok && u64_num.kind == .Uint && u64_num.bits == 18000000000000000000)

	for fc in ([?]struct {
		col:  string,
		want: f64,
	}{{"f32", 1.5}, {"f64", 3.141592653589793}}) {
		fn, _ := tape.member(r, row0, fc.col)
		fv, fok := tape.node_number(&adoc, fn)
		testing.expect(t, fok && fv.kind == .Float && transmute(f64)fv.bits == fc.want)
	}

	// Binary column round-trip via CBOR: [ { "bin": h'deadbeef' } ]
	cdoc, cerr := cbor.build(testkit.hex("81 a1 63 62696e 44 deadbeef"))
	testing.expect_value(t, cerr, nil)
	defer tape.destroy(&cdoc)

	b_ipc, bdoc := arrow_roundtrip_doc(t, &cdoc)
	defer delete(b_ipc)
	defer tape.destroy(&bdoc)

	br := tape.Reader{doc = &bdoc}
	brow, _ := tape.element(br, tape.ROOT, 0)
	bval, bp := tape.member(br, brow, "bin")
	testing.expect_value(t, bp, tape.Presence.Found)
	testing.expect_value(t, bdoc.nodes[bval].kind, tape.Kind.Bytes)
	bstr, bok := tape.node_text(&bdoc, bval, nil)
	testing.expect(t, bok && len(bstr) == 4 && bstr[0] == 0xde && bstr[3] == 0xef)
}

@(test)
arrow_nested_list_and_struct_roundtrip :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src_json := `[
		{"id": 1, "tags": ["a", "b"], "meta": {"city": "Prague", "pop": 1300000}},
		{"id": 2, "tags": [], "meta": null},
		{"id": 3, "tags": null, "meta": {"city": "Brno", "pop": 400000}}
	]`
	ipc, adoc := arrow_roundtrip_json(t, src_json, .File, {batch_rows = 2}, true)
	defer delete(ipc)
	defer tape.destroy(&adoc)

	// Nested schemas cannot use `Tabular_Ext` (demonstrated architectural constraint).
	testing.expect(t, adoc.ext == nil)

	// Navigate nested `Struct` and `List` via standard `tape` APIs!
	r := tape.Reader{doc = &adoc}
	row0, _ := tape.element(r, tape.ROOT, 0)
	tags0, tp := tape.member(r, row0, "tags")
	testing.expect_value(t, tp, tape.Presence.Found)
	tag1, t1p := tape.element(r, tags0, 1)
	testing.expect_value(t, t1p, tape.Presence.Found)
	ts, tok := tape.node_text(&adoc, tag1, nil)
	testing.expect(t, tok && ts == "b")

	meta0, mp := tape.member(r, row0, "meta")
	testing.expect_value(t, mp, tape.Presence.Found)
	city0, cp := tape.member(r, meta0, "city")
	testing.expect_value(t, cp, tape.Presence.Found)
	cs, cok := tape.node_text(&adoc, city0, nil)
	testing.expect(t, cok && cs == "Prague")

	// Demand-driven scan on nested field prunes unrelated top-level columns!
	dem, derr := tape.demand_of({{tape.All{}, tape.Name("meta"), tape.Name("city")}})
	testing.expect_value(t, derr, nil)
	defer tape.destroy(&dem)

	sdoc, serr := arrow.scan(ipc, &dem, .File)
	testing.expect_value(t, serr, nil)
	defer tape.destroy(&sdoc)

	sr := tape.Reader{doc = &sdoc}
	a0, p0, ok0 := tape.answer(sr, 0, 0)
	testing.expect(t, ok0 && p0 == .Found)
	s0, _ := tape.node_text(&sdoc, a0, nil)
	testing.expect_value(t, s0, "Prague")
	// Row 1 has `meta: null`, so `.meta.city` records `.Missing` before Row 2's `"Brno"`.
	_, p1, ok1 := tape.answer(sr, 0, 1)
	testing.expect(t, ok1 && p1 == .Missing)
	a2, p2, ok2 := tape.answer(sr, 0, 2)
	testing.expect(t, ok2 && p2 == .Found)
	s2, _ := tape.node_text(&sdoc, a2, nil)
	testing.expect_value(t, s2, "Brno")
}

@(test)
arrow_column_pruning_and_batch_skipping :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Build a 10-column, 100-row Arrow IPC File split across 4 batches of 25 rows.
	jbuf: [dynamic]u8
	defer delete(jbuf)
	append(&jbuf, '[')
	for r in 0 ..< 100 {
		if r > 0 { append(&jbuf, ',') }
		append(&jbuf, '{')
		for c in 0 ..< 10 {
			if c > 0 { append(&jbuf, ',') }
			append(&jbuf, ..transmute([]u8)string("\"c"))
			append(&jbuf, u8('0' + c))
			append(&jbuf, ..transmute([]u8)string("\":"))
			if c == 9 {
				append(&jbuf, ..transmute([]u8)string("\"payload_string_0123456789_abcdef\""))
			} else {
				nbuf: [24]u8
				append(&jbuf, ..nbuf[:spell.put_i64(&nbuf[0], i64(r * 10 + c))])
			}
		}
		append(&jbuf, '}')
	}
	append(&jbuf, ']')

	jdoc, jerr := json.build(jbuf[:])
	testing.expect_value(t, jerr, nil)
	defer tape.destroy(&jdoc)

	ipc, _, werr := arrow.write(&jdoc, .File, {}, {batch_rows = 25})
	testing.expect_value(t, werr, nil)
	defer delete(ipc)

	// 1. Prune to 1 of 10 columns across all rows.
	dem1, _ := tape.demand_of({{tape.All{}, tape.Name("c2")}})
	defer tape.destroy(&dem1)
	sdoc1, serr1 := arrow.scan(ipc, &dem1, .File)
	testing.expect_value(t, serr1, nil)
	defer tape.destroy(&sdoc1)

	// Verify answers match row 0 and row 99.
	sr1 := tape.Reader{doc = &sdoc1}
	n0, p0, ok0 := tape.answer(sr1, 0, 0)
	testing.expect(t, ok0 && p0 == .Found)
	num0, _ := tape.node_number(&sdoc1, n0)
	testing.expect_value(t, i64(num0.bits), i64(2))

	n99, p99, ok99 := tape.answer(sr1, 0, 99)
	testing.expect(t, ok99 && p99 == .Found)
	num99, _ := tape.node_number(&sdoc1, n99)
	testing.expect_value(t, i64(num99.bits), i64(992))

	// Un-demanded column returns `.Not_Loaded` on partial row object!
	row0, _ := tape.element(sr1, tape.ROOT, 0)
	_, p_other := tape.member(sr1, row0, "c5")
	testing.expect_value(t, p_other, tape.Presence.Not_Loaded)

	// 2. Single row + single column: skips 3 of 4 batches AND 9 of 10 columns!
	dem2, _ := tape.demand_of({{tape.Index(77), tape.Name("c3")}})
	defer tape.destroy(&dem2)
	sdoc2, serr2 := arrow.scan(ipc, &dem2, .File)
	testing.expect_value(t, serr2, nil)
	defer tape.destroy(&sdoc2)

	sr2 := tape.Reader{doc = &sdoc2}
	a77, p77, ok77 := tape.answer(sr2, 0, 0)
	testing.expect(t, ok77 && p77 == .Found)
	v77, _ := tape.node_number(&sdoc2, a77)
	testing.expect_value(t, i64(v77.bits), i64(773))

	// 3. Missing column reports `.Missing` (not `.Not_Loaded`) via `Partial.missing`.
	dem3, _ := tape.demand_of({{tape.Index(0), tape.Name("nonexistent")}})
	defer tape.destroy(&dem3)
	sdoc3, serr3 := arrow.scan(ipc, &dem3, .File)
	testing.expect_value(t, serr3, nil)
	defer tape.destroy(&sdoc3)
	sr3 := tape.Reader{doc = &sdoc3}
	r3_0, p3_0 := tape.element(sr3, tape.ROOT, 0)
	testing.expect_value(t, p3_0, tape.Presence.Found)
	_, pm := tape.member(sr3, r3_0, "nonexistent")
	testing.expect_value(t, pm, tape.Presence.Missing)
}

@(test)
arrow_from_rules_description :: proc(t: ^testing.T) {
	testkit.deadline(t)
	d := rules.description_init()
	defer rules.description_destroy(&d)

	// Build a rules.Description exercising scalar types, Decimal, Timestamp, List, and Struct.
	n_id := rules.Node_Index(len(d.nodes)); append(&d.nodes, rules.Node{kinds = {.Integer}, scalar = {kind = .Int64}, array = -1, object = -1})
	n_u8 := rules.Node_Index(len(d.nodes)); append(&d.nodes, rules.Node{kinds = {.Integer, .Null}, scalar = {kind = .UInt8}, array = -1, object = -1})
	n_flag := rules.Node_Index(len(d.nodes)); append(&d.nodes, rules.Node{kinds = {.Bool}, array = -1, object = -1})
	n_price := rules.Node_Index(len(d.nodes)); append(&d.nodes, rules.Node{kinds = {.Number, .Null}, scalar = {kind = .Decimal, precision = 10, scale = 2}, array = -1, object = -1})
	n_created := rules.Node_Index(len(d.nodes)); append(&d.nodes, rules.Node{kinds = {.String}, scalar = {kind = .Timestamp, with_tz = true}, array = -1, object = -1})
	n_i32 := rules.Node_Index(len(d.nodes)); append(&d.nodes, rules.Node{kinds = {.Integer}, scalar = {kind = .Int32}, array = -1, object = -1})
	arr_nums := i32(len(d.arrays)); append(&d.arrays, rules.Array{items = n_i32})
	n_nums := rules.Node_Index(len(d.nodes)); append(&d.nodes, rules.Node{kinds = {.Array, .Null}, array = arr_nums, object = -1})
	n_x := rules.Node_Index(len(d.nodes)); append(&d.nodes, rules.Node{kinds = {.Number}, scalar = {kind = .F64}, array = -1, object = -1})
	n_y := rules.Node_Index(len(d.nodes)); append(&d.nodes, rules.Node{kinds = {.String, .Null}, array = -1, object = -1})
	pt_members := make([]rules.Member, 2)
	pt_members[0] = {name = "x", node = n_x, required = true}
	pt_members[1] = {name = "y", node = n_y, required = false}
	obj_pt := i32(len(d.objects)); append(&d.objects, rules.Object{members = pt_members, additional = rules.NONE, keys = rules.NONE})
	n_pt := rules.Node_Index(len(d.nodes)); append(&d.nodes, rules.Node{kinds = {.Object, .Null}, array = -1, object = obj_pt})

	row_members := make([]rules.Member, 7)
	row_members[0] = {name = "id", node = n_id, required = true}
	row_members[1] = {name = "u8_col", node = n_u8, required = false}
	row_members[2] = {name = "flag", node = n_flag, required = true}
	row_members[3] = {name = "price", node = n_price, required = false}
	row_members[4] = {name = "created", node = n_created, required = true}
	row_members[5] = {name = "nums", node = n_nums, required = false}
	row_members[6] = {name = "pt", node = n_pt, required = false}
	obj_row := i32(len(d.objects)); append(&d.objects, rules.Object{members = row_members, additional = rules.NONE, keys = rules.NONE})
	n_row := rules.Node_Index(len(d.nodes)); append(&d.nodes, rules.Node{kinds = {.Object}, array = -1, object = obj_row})
	arr_root := i32(len(d.arrays)); append(&d.arrays, rules.Array{items = n_row})
	d.root = rules.Node_Index(len(d.nodes)); append(&d.nodes, rules.Node{kinds = {.Array}, array = arr_root, object = -1})

	rt, rerr := arrow.from_rules_description(&d)
	testing.expect_value(t, rerr, rules.Schema_Map_Error.None)
	defer arrow.destroy_schema(&rt)

	testing.expect_value(t, len(rt.fields), 7)
	testing.expect(t, rt.fields[0].name == "id" && rt.fields[0].kind == .Int && rt.fields[0].bit_width == 64 && rt.fields[0].is_signed && !rt.fields[0].nullable)
	testing.expect(t, rt.fields[1].name == "u8_col" && rt.fields[1].kind == .Int && rt.fields[1].bit_width == 8 && !rt.fields[1].is_signed && rt.fields[1].nullable)
	testing.expect(t, rt.fields[2].name == "flag" && rt.fields[2].kind == .Bool && !rt.fields[2].nullable)
	testing.expect(t, rt.fields[3].name == "price" && rt.fields[3].kind == .Decimal && rt.fields[3].dec_prec == 10 && rt.fields[3].dec_scale == 2)
	testing.expect(t, rt.fields[4].name == "created" && rt.fields[4].kind == .Timestamp && rt.fields[4].timezone == "UTC")
	testing.expect(t, rt.fields[5].name == "nums" && rt.fields[5].kind == .List && len(rt.fields[5].children) == 1 && rt.fields[5].children[0].bit_width == 32)
	testing.expect(t, rt.fields[6].name == "pt" && rt.fields[6].kind == .Struct && len(rt.fields[6].children) == 2 && rt.fields[6].children[0].precision == .Double)
	testing.expect(t, rt.has_nested && rt.has_formatted && rt.has_dates)

	// C3: Decimal128/256 round-trip through arrow.write -> arrow.build.
	{
		jdoc, jerr := json.build(transmute([]u8)string(`[{"d128":"12.34","d256":"-12345678901234567890123456789012345678901234.123456"}]`))
		testing.expect_value(t, jerr, nil)
		defer tape.destroy(&jdoc)
		df := []arrow.Field{
			{name = "d128", kind = .Decimal, dec_prec = 10, dec_scale = 2, bit_width = 128},
			{name = "d256", kind = .Decimal, dec_prec = 50, dec_scale = 6, bit_width = 256},
		}
		ds := arrow.Schema{fields = df}
		ipc, _, werr := arrow.write(&jdoc, .File, {}, {schema = &ds})
		testing.expect_value(t, werr, nil)
		defer delete(ipc)
		doc, derr := arrow.build(ipc, .File)
		testing.expect_value(t, derr, nil)
		defer tape.destroy(&doc)
	}
	// C1/C2/C3/C5: reject map-only/mixed additional, unknown Scalar_Kind, bad Decimal bounds, and depth-64.
	{
		chk := proc(t: ^testing.T, fn: proc(d: ^rules.Description), loc := #caller_location) {
			d2 := rules.description_init()
			defer rules.description_destroy(&d2)
			fn(&d2)
			_, err := arrow.from_rules_description(&d2)
			testing.expect_value(t, err, rules.Schema_Map_Error.Unsupported_Rule, loc = loc)
		}
		chk(t, proc(d: ^rules.Description) {
			nv := rules.Node_Index(len(d.nodes)); append(&d.nodes, rules.Node{kinds = {.Integer}, array = -1, object = -1})
			oi := i32(len(d.objects)); append(&d.objects, rules.Object{additional = nv, keys = rules.NONE})
			nm := rules.Node_Index(len(d.nodes)); append(&d.nodes, rules.Node{kinds = {.Object}, array = -1, object = oi})
			ms := make([]rules.Member, 1); ms[0] = {name = "m", node = nm, required = true}
			ri := i32(len(d.objects)); append(&d.objects, rules.Object{members = ms, additional = rules.NONE, keys = rules.NONE})
			d.root = rules.Node_Index(len(d.nodes)); append(&d.nodes, rules.Node{kinds = {.Object}, array = -1, object = ri})
		})
		chk(t, proc(d: ^rules.Description) {
			n0 := rules.Node_Index(len(d.nodes)); append(&d.nodes, rules.Node{kinds = {.Number}, scalar = {kind = rules.Scalar_Kind(255)}, array = -1, object = -1})
			ms := make([]rules.Member, 1); ms[0] = {name = "x", node = n0, required = true}
			ri := i32(len(d.objects)); append(&d.objects, rules.Object{members = ms, additional = rules.NONE, keys = rules.NONE})
			d.root = rules.Node_Index(len(d.nodes)); append(&d.nodes, rules.Node{kinds = {.Object}, array = -1, object = ri})
		})
		chk(t, proc(d: ^rules.Description) {
			n0 := rules.Node_Index(len(d.nodes)); append(&d.nodes, rules.Node{kinds = {.Number}, scalar = {kind = .Decimal, precision = 77, scale = 0}, array = -1, object = -1})
			ms := make([]rules.Member, 1); ms[0] = {name = "d", node = n0, required = true}
			ri := i32(len(d.objects)); append(&d.objects, rules.Object{members = ms, additional = rules.NONE, keys = rules.NONE})
			d.root = rules.Node_Index(len(d.nodes)); append(&d.nodes, rules.Node{kinds = {.Object}, array = -1, object = ri})
		})
		chk(t, proc(d: ^rules.Description) {
			cur := rules.Node_Index(len(d.nodes)); append(&d.nodes, rules.Node{kinds = {.Integer}, array = -1, object = -1})
			for _ in 0 ..< 64 {
				ai := i32(len(d.arrays)); append(&d.arrays, rules.Array{items = cur})
				cur = rules.Node_Index(len(d.nodes)); append(&d.nodes, rules.Node{kinds = {.Array}, array = ai, object = -1})
			}
			ms := make([]rules.Member, 1); ms[0] = {name = "deep", node = cur, required = true}
			ri := i32(len(d.objects)); append(&d.objects, rules.Object{members = ms, additional = rules.NONE, keys = rules.NONE})
			d.root = rules.Node_Index(len(d.nodes)); append(&d.nodes, rules.Node{kinds = {.Object}, array = -1, object = ri})
		})
	}
}

@(test)
arrow_cross_format_jq_jsonpath_csv_pipeline :: proc(t: ^testing.T) {
	testkit.deadline(t)
	csv_src := "name,age,score\nalice,30,9.5\nbob,25,8.0\ncara,35,9.75\n"
	cdoc, cerr := dsv.build(transmute([]u8)csv_src, .Csv, {format = tape.Dsv_Options{infer = true}})
	testing.expect_value(t, cerr, nil)
	defer tape.destroy(&cdoc)

	// CSV -> Arrow IPC -> tape.Document
	ipc, adoc := arrow_roundtrip_doc(t, &cdoc)
	defer delete(ipc)
	defer tape.destroy(&adoc)

	// Run jq over the Arrow `tape.Document`!
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)

	inp, is := query.document_value(&h, adoc, false)
	testing.expect_value(t, is, query.Status.Ok)
	defer query.release(&h, inp)

	Collect :: struct {
		h:   ^query.Heap,
		buf: [dynamic]u8,
	}
	jq_emit :: proc(data: rawptr, v: query.Value, h: ^query.Heap) -> bool {
		col := (^Collect)(data)
		_ = query.write_json(h, &col.buf, v)
		query.release(h, v)
		return true
	}
	jp_emit :: proc(data: rawptr, v: query.Value, _: string) -> bool {
		col := (^Collect)(data)
		_ = query.write_json(col.h, &col.buf, v)
		query.release(col.h, v)
		return true
	}

	prog, perrs := jq.compile("[.[] | select(.age >= 30) | .name]")
	testing.expect_value(t, len(perrs), 0)
	defer jq.destroy_program(prog)

	jq_run: jq.Run
	jq.run_init(&jq_run, prog, &h, nil)
	defer jq.run_destroy(&jq_run)
	jq_col := Collect{h = &h}
	defer delete(jq_col.buf)
	jq_end := jq.run_value(&jq_run, inp, jq_emit, &jq_col)
	testing.expect_value(t, jq_end, jq.Run_End.Done)
	testing.expect_value(t, string(jq_col.buf[:]), `["alice","cara"]`)

	// Run JSONPath over the Arrow `tape.Document`!
	jp_prog, jperr := jsonpath.compile("$[?@.age < 30].name")
	testing.expect_value(t, jperr.kind, query.Compile_Error_Kind.None)
	defer jsonpath.destroy_program(jp_prog)

	jp_run: jsonpath.Run
	jsonpath.run_init(&jp_run, jp_prog, &h)
	defer jsonpath.run_destroy(&jp_run)
	jp_col := Collect{h = &h}
	defer delete(jp_col.buf)
	jp_end := jsonpath.run_value(&jp_run, inp, jp_emit, &jp_col)
	testing.expect_value(t, jp_end, query.Run_End.Done)
	testing.expect_value(t, string(jp_col.buf[:]), `"bob"`)

	// Arrow -> CSV round-trip!
	out_csv, _, cwerr := dsv.write(&adoc, .Csv)
	testing.expect_value(t, cwerr, nil)
	defer delete(out_csv)
	testing.expect_value(t, string(out_csv), "name,age,score\nalice,30,9.5\nbob,25,8.0\ncara,35,9.75\n")
}

@(test)
arrow_rejects_malformed_inputs :: proc(t: ^testing.T) {
	testkit.deadline(t)
	bad := transmute([]u8)string("not arrow")
	verr := arrow.validate(bad, .File)
	testing.expect(t, verr != nil)
	buf: [256]u8
	testing.expect(t, len(arrow.error_message(buf[:], verr, bad)) > 0)

	testing.expect(t, arrow.validate(transmute([]u8)string("ARROW1\x00\x00ARROW1"), .File) != nil)

	bad_s := transmute([]u8)string("\xff\xff\xff\xff\x00\x00\x00\x00")
	verr_s := arrow.validate(bad_s, .Stream)
	testing.expect(t, verr_s != nil)
	testing.expect(t, len(arrow.error_message(buf[:], verr_s, bad_s, .Stream)) > 0)
}

@(test)
arrow_write_yaml_forced_float_roundtrip :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src_yaml := `[{a: !!float 1}, {a: !!float -0}]`
	ydoc, yerr := yaml.build(transmute([]u8)src_yaml)
	testing.expect_value(t, yerr, nil)
	defer tape.destroy(&ydoc)

	ipc, adoc := arrow_roundtrip_doc(t, &ydoc)
	defer delete(ipc)
	defer tape.destroy(&adoc)

	r := tape.Reader{doc = &adoc}
	row0, p0 := tape.element(r, tape.ROOT, 0)
	row1, p1 := tape.element(r, tape.ROOT, 1)
	testing.expect_value(t, p0, tape.Presence.Found)
	testing.expect_value(t, p1, tape.Presence.Found)

	a0, pa0 := tape.member(r, row0, "a")
	a1, pa1 := tape.member(r, row1, "a")
	testing.expect_value(t, pa0, tape.Presence.Found)
	testing.expect_value(t, pa1, tape.Presence.Found)

	n0, ok0 := tape.node_number(&adoc, a0)
	n1, ok1 := tape.node_number(&adoc, a1)
	testing.expect(t, ok0 && ok1)
	testing.expect_value(t, n0.kind, spell.Number_Kind.Float)
	testing.expect_value(t, n1.kind, spell.Number_Kind.Float)
	testing.expect_value(t, transmute(f64)n0.bits, f64(1.0))
	testing.expect_value(t, n1.bits, u64(1) << 63) // -0.0 preserves sign bit
}

@(test)
arrow_empty_output_has_non_null_flatbuffer_vectors :: proc(t: ^testing.T) {
	testkit.deadline(t)

	read_u16le :: proc(b: []u8, off: int) -> u16 {
		return u16(intrinsics.unaligned_load((^u16le)(&b[off])))
	}
	read_i32le :: proc(b: []u8, off: int) -> i32 {
		return i32(intrinsics.unaligned_load((^i32le)(&b[off])))
	}
	read_u32le :: proc(b: []u8, off: int) -> u32 {
		return u32(intrinsics.unaligned_load((^u32le)(&b[off])))
	}
	table_slot_offset :: proc(buf: []u8, tpos: int, slot: int) -> (off: int, present: bool) {
		soff := int(read_i32le(buf, tpos))
		vt := tpos - soff
		vlen := int(read_u16le(buf, vt))
		slot_off := 4 + slot * 2
		if slot_off + 2 > vlen {
			return 0, false
		}
		foff := int(read_u16le(buf, vt + slot_off))
		if foff == 0 {
			return 0, false
		}
		return tpos + foff, true
	}

	// 1. Empty array `[]` and empty-object rows `[{}]` without an explicit schema refuse cleanly with `.No_Spelling`,
	//    matching Parquet's refusal when no columns can be inferred.
	jdoc, jerr := json.build(transmute([]u8)string("[]"))
	testing.expect_value(t, jerr, nil)
	defer tape.destroy(&jdoc)

	for spec in ([?]arrow.Spec{.File, .Stream}) {
		_, _, werr := arrow.write(&jdoc, spec)
		ref, is_ref := werr.(ops_write.Refused)
		testing.expectf(t, is_ref && ref.node == 0 && ref.why == .No_Spelling, "spec=%v expected Refused{0, .No_Spelling}, got %v", spec, werr)
	}
	empty_row_doc, ererr := json.build(transmute([]u8)string("[{}]"))
	testing.expect_value(t, ererr, nil)
	defer tape.destroy(&empty_row_doc)
	for spec in ([?]arrow.Spec{.File, .Stream}) {
		_, _, werr := arrow.write(&empty_row_doc, spec)
		ref, is_ref := werr.(ops_write.Refused)
		testing.expectf(t, is_ref && ref.node == 0 && ref.why == .No_Spelling, "spec=%v [{}] expected Refused{0, .No_Spelling}, got %v", spec, werr)
	}

	// 1b. Empty array `[]` WITH an explicit 0-column schema still emits non-null empty `Schema.fields`,
	//     `Footer.dictionaries`, and `Footer.recordBatches` FlatBuffers vectors (required by `pyarrow`), and round-trips cleanly.
	empty_sch := arrow.Schema{}
	for spec in ([?]arrow.Spec{.File, .Stream}) {
		ipc, _, werr := arrow.write(&jdoc, spec, {}, {schema = &empty_sch})
		testing.expectf(t, werr == nil, "spec=%v err=%v", spec, werr)
		defer delete(ipc)

		testing.expect_value(t, arrow.validate(ipc, spec), nil)
		info, ierr := arrow.inspect(ipc)
		testing.expect_value(t, ierr, nil)
		defer arrow.inspect_destroy(&info)
		testing.expect_value(t, info.num_rows, i64(0))
		testing.expect_value(t, len(info.columns), 0)

		adoc, berr := arrow.build(ipc, spec)
		testing.expect_value(t, berr, nil)
		defer tape.destroy(&adoc)
		jout, _, joerr := json.write(&adoc)
		defer delete(jout)
		testing.expect_value(t, joerr, nil)
		testing.expect_value(t, string(jout), "[]")

		// Verify FlatBuffer `Schema.fields` vector is explicitly present (non-null, length 0).
		msg_off := 8 if spec == .File else 0
		meta_len := int(read_i32le(ipc, msg_off + 4))
		msg_buf := ipc[msg_off + 8:][:meta_len]
		msg_root := int(read_u32le(msg_buf, 0))
		hdr_field, hdr_ok := table_slot_offset(msg_buf, msg_root, 2)
		testing.expect(t, hdr_ok)
		schema_pos := hdr_field + int(read_u32le(msg_buf, hdr_field))
		fields_slot, fields_present := table_slot_offset(msg_buf, schema_pos, 1)
		testing.expectf(t, fields_present, "spec=%v: Schema.fields must not be null", spec)
		if fields_present {
			vec_pos := fields_slot + int(read_u32le(msg_buf, fields_slot))
			testing.expect_value(t, read_u32le(msg_buf, vec_pos), u32(0))
		}

		if spec == .File {
			flen := int(read_i32le(ipc, len(ipc) - 10))
			fbuf := ipc[len(ipc) - 10 - flen:][:flen]
			froot := int(read_u32le(fbuf, 0))
			fs_slot, fs_ok := table_slot_offset(fbuf, froot, 1)
			testing.expect(t, fs_ok)
			fschema_pos := fs_slot + int(read_u32le(fbuf, fs_slot))
			ff_slot, ff_present := table_slot_offset(fbuf, fschema_pos, 1)
			testing.expect(t, ff_present)
			if ff_present {
				testing.expect_value(t, read_u32le(fbuf, ff_slot + int(read_u32le(fbuf, ff_slot))), u32(0))
			}
			_, dicts_present := table_slot_offset(fbuf, froot, 2)
			_, batches_present := table_slot_offset(fbuf, froot, 3)
			testing.expect(t, dicts_present && batches_present)
		}
	}

	// 2. Empty array `[]` with explicit schema emits valid 0-row Arrow IPC preserving column definitions.
	fields := [2]arrow.Field{
		{name = "id", kind = .Int, bit_width = 64, is_signed = true, nullable = false},
		{name = "name", kind = .Utf8, nullable = true},
	}
	sch := arrow.Schema{fields = fields[:]}
	for spec in ([?]arrow.Spec{.File, .Stream}) {
		ipc, _, werr := arrow.write(&jdoc, spec, {}, {schema = &sch})
		testing.expect_value(t, werr, nil)
		defer delete(ipc)
		testing.expect_value(t, arrow.validate(ipc, spec), nil)
		info, ierr := arrow.inspect(ipc)
		testing.expect_value(t, ierr, nil)
		defer arrow.inspect_destroy(&info)
		testing.expect_value(t, info.num_rows, i64(0))
		testing.expect_value(t, len(info.columns), 2)
		testing.expect_value(t, info.columns[0].name, "id")
		testing.expect_value(t, info.columns[1].name, "name")
	}
}

@(test)
arrow_zstd_and_lz4_compress_large_table :: proc(t: ^testing.T) {
	testkit.deadline(t)
	b := make([dynamic]u8, 0, 128 * 1024)
	defer delete(b)
	append(&b, '[')
	for i in 0 ..< 1500 {
		if i > 0 { append(&b, ',') }
		append(&b, `{"id":`)
		nbuf: [24]u8
		append(&b, ..nbuf[:spell.put_i64(&nbuf[0], i64(i))])
		append(&b, `,"svc":"payments-eu-central-1","msg":"repeated compressible payload 0123456789abcdef"}`)
	}
	append(&b, ']')

	jdoc, jerr := json.build(b[:])
	testing.expect_value(t, jerr, nil)
	defer tape.destroy(&jdoc)

	raw_ipc, _, rerr := arrow.write(&jdoc, .File, {}, {compression = .None})
	testing.expect_value(t, rerr, nil)
	defer delete(raw_ipc)

	for spec in ([?]arrow.Spec{.File, .Stream}) {
		for comp in ([?]arrow.Compression_Codec{.LZ4_Frame, .Zstd}) {
			ipc, adoc := arrow_roundtrip_doc(t, &jdoc, spec, {compression = comp}, true)
			defer delete(ipc)
			defer tape.destroy(&adoc)
			testing.expectf(t, len(ipc) < len(raw_ipc) / 2, "expected %v (%d B) < 50%% of raw (%d B)", comp, len(ipc), len(raw_ipc))
			r := tape.Reader{doc = &adoc}
			row, rp := tape.element(r, tape.ROOT, 1499)
			testing.expect_value(t, rp, tape.Presence.Found)
			id_n, _ := tape.member(r, row, "id")
			num, nok := tape.node_number(&adoc, id_n)
			testing.expect(t, nok && num.bits == 1499)
		}
	}
}

@(test)
arrow_nil_allocator_oom_safety :: proc(t: ^testing.T) {
	testkit.deadline(t)
	nil_a := runtime.nil_allocator()
	oom_tape := tape.Error(runtime.Allocator_Error.Out_Of_Memory)
	oom_write := arrow.Write_Error(runtime.Allocator_Error.Out_Of_Memory)

	jdoc, jerr := json.build(transmute([]u8)string(`[{"id": 1, "name": "alice"}, {"id": 2, "name": "bob"}]`))
	testing.expect_value(t, jerr, nil)
	defer tape.destroy(&jdoc)

	ipc, _, werr := arrow.write(&jdoc, .File)
	testing.expect_value(t, werr, nil)
	defer delete(ipc)

	// Read / metadata / scan paths must return Out_Of_Memory cleanly under nil_allocator.
	testing.expect_value(t, arrow.validate(ipc, .File, {}, nil_a), oom_tape)
	_, berr := arrow.build(ipc, .File, {}, nil_a)
	testing.expect_value(t, berr, oom_tape)
	dem, derr := tape.demand_of({{tape.Index(0), tape.Name("id")}})
	testing.expect_value(t, derr, nil)
	defer tape.destroy(&dem)
	_, serr := arrow.scan(ipc, &dem, .File, {}, {}, nil_a)
	testing.expect_value(t, serr, oom_tape)

	// Write / marshal / rules paths must return Out_Of_Memory cleanly under nil_allocator.
	_, _, wwerr := arrow.write(&jdoc, .File, {}, {}, nil_a)
	testing.expect_value(t, wwerr, oom_write)
	buf: bytes.Buffer
	bytes.buffer_init_allocator(&buf, 0, 64, context.allocator)
	defer bytes.buffer_destroy(&buf)
	_, wterr := arrow.write_to(bytes.buffer_to_stream(&buf), &jdoc, .File, {}, {}, nil_a)
	testing.expect_value(t, wterr, oom_write)
	Row :: struct { id: i64 `arrow:"id"` }
	rows := [1]Row{{id = 7}}
	s := rows[:]
	_, merr := arrow.marshal(&s, .File, {}, {}, nil, nil_a)
	testing.expect_value(t, merr, oom_write)
	desc := rules.description_init()
	defer rules.description_destroy(&desc)
	n_id := rules.Node_Index(len(desc.nodes)); append(&desc.nodes, rules.Node{kinds = {.Integer}, array = -1, object = -1})
	row_m := make([]rules.Member, 1)
	row_m[0] = {name = "id", node = n_id, required = true}
	obj_i := i32(len(desc.objects)); append(&desc.objects, rules.Object{members = row_m, additional = rules.NONE, keys = rules.NONE})
	desc.root = rules.Node_Index(len(desc.nodes)); append(&desc.nodes, rules.Node{kinds = {.Object}, array = -1, object = obj_i})
	_, frerr := arrow.from_rules_description(&desc, nil_a)
	testing.expect_value(t, frerr, rules.Schema_Map_Error.Out_Of_Memory)
}

@(test)
arrow_flatbuf_corrupt_vtable_slot_rejected :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Craft a minimal Flatbuffer root table whose vtable slot 0 has offset 2 (< 4, overlapping soffset32).
	fb := [20]u8{}
	intrinsics.unaligned_store((^u32le)(&fb[0]), u32le(12))
	intrinsics.unaligned_store((^u16le)(&fb[4]), u16le(8))  // vtable_len
	intrinsics.unaligned_store((^u16le)(&fb[6]), u16le(8))  // object_len
	intrinsics.unaligned_store((^u16le)(&fb[8]), u16le(2))  // slot 0 = 2 (< 4: corrupt!)
	intrinsics.unaligned_store((^u16le)(&fb[10]), u16le(0)) // slot 1 = absent
	intrinsics.unaligned_store((^i32le)(&fb[12]), i32le(8)) // soffset -> byte 4

	msg := make([dynamic]u8)
	defer delete(msg)
	hdr := [8]u8{}
	intrinsics.unaligned_store((^u32le)(&hdr[0]), u32le(0xFFFFFFFF))
	intrinsics.unaligned_store((^i32le)(&hdr[4]), i32le(24))
	append(&msg, ..hdr[:])
	append(&msg, ..fb[:])
	pad := [4]u8{}
	append(&msg, ..pad[:])
	eos := [8]u8{0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 0}
	append(&msg, ..eos[:])

	verr := arrow.validate(msg[:], .Stream)
	testing.expect(t, verr != nil)
	_, berr := arrow.build(msg[:], .Stream)
	testing.expect(t, berr != nil)
	testing.expect_value(t, berr, verr)
}

@(test)
arrow_write_options_nullable_and_number_edges :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Unsupported write options are rejected with Bad_Option.
	jdoc, jerr := json.build(transmute([]u8)string(`[{"a": 1}]`))
	testing.expect_value(t, jerr, nil)
	defer tape.destroy(&jdoc)

	for bad_opt in ([?]struct {
		spec: arrow.Spec,
		opts: ops_write.Options,
	}{
		{.File, {indent = 2}},
		{.File, {ascii = true}},
		{.Stream, {framing = .Lines}},
	}) {
		_, _, err := arrow.write(&jdoc, bad_opt.spec, bad_opt.opts)
		_, is_bo := err.(tape.Bad_Option)
		testing.expect(t, is_bo)
	}

	Row :: struct { a: i64 `arrow:"a"` }
	rows := [1]Row{{a = 1}}
	rs := rows[:]
	_, m_indent := arrow.marshal(&rs, .File, {indent = 2})
	_, is_bo_m := m_indent.(tape.Bad_Option)
	testing.expect(t, is_bo_m)

	// 2. Explicit non-nullable schema refuses missing fields across generic JSON, uniform CSV, and nested Structs.
	req_fields := [2]arrow.Field{
		{name = "a", kind = .Int, bit_width = 64, is_signed = true, nullable = false},
		{name = "b", kind = .Int, bit_width = 64, is_signed = true, nullable = false},
	}
	req_schema := arrow.Schema{fields = req_fields[:]}
	_, _, e_miss_json := arrow.write(&jdoc, .File, {}, {schema = &req_schema})
	_, is_ref_json := e_miss_json.(ops_write.Refused)
	testing.expect(t, is_ref_json)

	csv_doc, cerr := dsv.build(transmute([]u8)string("a\n1\n2\n"), .Csv, {format = tape.Dsv_Options{infer = true}})
	testing.expect_value(t, cerr, nil)
	defer tape.destroy(&csv_doc)
	_, _, e_miss_csv := arrow.write(&csv_doc, .File, {}, {schema = &req_schema})
	_, is_ref_csv := e_miss_csv.(ops_write.Refused)
	testing.expect(t, is_ref_csv)

	// Missing nested Struct field when nullable = false must also be refused.
	nested_doc, nerr := json.build(transmute([]u8)string(`[{"s": {"x": 1}}]`))
	testing.expect_value(t, nerr, nil)
	defer tape.destroy(&nested_doc)
	st_children := [2]arrow.Field{
		{name = "x", kind = .Int, bit_width = 64, is_signed = true, nullable = false},
		{name = "y", kind = .Int, bit_width = 64, is_signed = true, nullable = false},
	}
	st_fields := [1]arrow.Field{{name = "s", kind = .Struct, nullable = false, children = st_children[:]}}
	st_schema := arrow.Schema{fields = st_fields[:], has_nested = true}
	_, _, e_miss_struct := arrow.write(&nested_doc, .File, {}, {schema = &st_schema})
	_, is_ref_struct := e_miss_struct.(ops_write.Refused)
	testing.expect(t, is_ref_struct)

	// 3. Bit-exact parity for fast-path i64 / f64 edge numbers (CSV uniform tabular + JSON).
	csv_pure := "id,val\n0,-0.0\n-0,0.0\n-9223372036854775808,-67.54717\n9223372036854775807,0.00000000000001\n123456789012345678,1e300\n-123456789012345678,1e-300\n"
	pdoc, perr := dsv.build(transmute([]u8)csv_pure, .Csv, {format = tape.Dsv_Options{infer = true}})
	testing.expect_value(t, perr, nil)
	defer tape.destroy(&pdoc)

	for spec in ([2]arrow.Spec{.File, .Stream}) {
		ipc, adoc := arrow_roundtrip_doc(t, &pdoc, spec, {batch_rows = 2}, true)
		defer delete(ipc)
		defer tape.destroy(&adoc)

		r := tape.Reader{doc = &adoc}
		expected_ids := [6]i64{0, 0, min(i64), max(i64), 123456789012345678, -123456789012345678}
		expected_vals := [6]u64{
			u64(1) << 63, // -0.0
			0,            // +0.0
			transmute(u64)f64(-67.54717),
			transmute(u64)f64(0.00000000000001),
			transmute(u64)f64(1e300),
			transmute(u64)f64(1e-300),
		}
		for i in 0 ..< 6 {
			row, rp := tape.element(r, tape.ROOT, i)
			testing.expect_value(t, rp, tape.Presence.Found)
			id_n, idp := tape.member(r, row, "id")
			val_n, valp := tape.member(r, row, "val")
			testing.expect_value(t, idp, tape.Presence.Found)
			testing.expect_value(t, valp, tape.Presence.Found)
			id_num, ok1 := tape.node_number(&adoc, id_n)
			val_num, ok2 := tape.node_number(&adoc, val_n)
			testing.expect(t, ok1 && ok2)
			testing.expect_value(t, id_num.kind, spell.Number_Kind.Int)
			testing.expect_value(t, i64(id_num.bits), expected_ids[i])
			testing.expect_value(t, val_num.kind, spell.Number_Kind.Float)
			testing.expect_value(t, val_num.bits, expected_vals[i])
		}
	}

	// Wide float (1e400) must still be refused cleanly during inference.
	wdoc, wjerr := json.build(transmute([]u8)string(`[{"x": 1.5}, {"x": 1e400}]`))
	testing.expect_value(t, wjerr, nil)
	defer tape.destroy(&wdoc)
	_, _, w_wide_err := arrow.write(&wdoc, .File)
	_, is_wide_ref := w_wide_err.(ops_write.Refused)
	testing.expect(t, is_wide_ref)

	// G060-F04: header-only CSV emits 2 nullable .Null fields and reads back [].
	hdr_doc, herr := dsv.build(transmute([]u8)string("a,b\n"), .Csv); defer tape.destroy(&hdr_doc)
	hdr_ipc, _, hwe := arrow.write(&hdr_doc, .File); defer delete(hdr_ipc)
	hdr_json := arrow_readback_json(t, hdr_ipc, .File); defer delete(transmute([]u8)hdr_json)
	testing.expect(t, herr == nil && hwe == nil && hdr_json == "[]")

	// R1-C1: nanosecond Time/Timestamp preserved on inferred write.
	ns_fields := [2]arrow.Field{
		{name = "tm", kind = .Time, bit_width = 64, time_unit = .Nanosecond, nullable = true},
		{name = "ts", kind = .Timestamp, time_unit = .Nanosecond, timezone = "UTC", nullable = true},
	}
	ns_schema := arrow.Schema{fields = ns_fields[:]}
	ns_src, _ := json.build(transmute([]u8)string(`[{"tm":"10:20:30.123456789","ts":"2024-01-15T10:20:30.123456789Z"}]`)); defer tape.destroy(&ns_src)
	ns_ipc0, _, _ := arrow.write(&ns_src, .File, {}, {schema = &ns_schema}); defer delete(ns_ipc0)
	ns_doc, _ := arrow.build(ns_ipc0); defer tape.destroy(&ns_doc)
	ns_ipc1, _, nw1 := arrow.write(&ns_doc, .File); defer delete(ns_ipc1)
	ns_rb := arrow_readback_json(t, ns_ipc1, .File); defer delete(transmute([]u8)ns_rb)
	testing.expect(t, nw1 == nil && ns_rb == `[{"tm":"10:20:30.123456789","ts":"2024-01-15T10:20:30.123456789Z"}]`)
}

@(test)
arrow_prescan_late_gone_nullable_and_destroy :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// A field first appearing in a later prescan chunk must merge as
	// nullable (earlier rows lack it), and a field absent from a later
	// chunk must gain nullable too; the streamed write with the merged
	// schema then accepts both shapes. A conflicting prescan must abandon
	// and destroy cleanly (regression: fields-buffer double free).
	d1_src := `[{"id":1,"v":10},{"id":2,"v":20}]`
	d2_src := `[{"id":3,"v":30,"extra":"x"}]`
	d3_src := `[{"id":4}]`
	dbad_src := `[{"id":5,"v":{"x":1}}]`
	d1, e1 := json.build(transmute([]u8)d1_src)
	testing.expect_value(t, e1, nil)
	defer tape.destroy(&d1)
	d2, e2 := json.build(transmute([]u8)d2_src)
	testing.expect_value(t, e2, nil)
	defer tape.destroy(&d2)
	d3, e3 := json.build(transmute([]u8)d3_src)
	testing.expect_value(t, e3, nil)
	defer tape.destroy(&d3)
	dbad, e4 := json.build(transmute([]u8)dbad_src)
	testing.expect_value(t, e4, nil)
	defer tape.destroy(&dbad)

	acc: ops_write.Columnar_Accum
	arrow.schema_accum_init(&acc, context.allocator)
	for d in ([3]^tape.Document{&d1, &d2, &d3}) {
		ok, aerr := ops_write.columnar_accum_add(&acc, d, tape.ROOT)
		testing.expect(t, ok && aerr == nil)
	}
	schema, serr := arrow.schema_accum_finish(&acc)
	testing.expect_value(t, serr, nil)
	defer arrow.destroy_schema(&schema)
	testing.expect_value(t, len(schema.fields), 3)
	for &f in schema.fields {
		switch f.name {
		case "id":
			testing.expect(t, !f.nullable, "id present in every chunk stays non-nullable")
		case "v", "extra":
			testing.expect(t, f.nullable, "late/gone field must merge as nullable")
		case:
			testing.expectf(t, false, "unexpected field %q", f.name)
		}
	}

	out_json := arrow_stream_roundtrip_json(t, {&d1, &d2, &d3}, .File, "late_gone")
	defer delete(transmute([]u8)out_json)
	testing.expect_value(t, out_json, `[{"id":1,"v":10,"extra":null},{"id":2,"v":20,"extra":null},{"id":3,"v":30,"extra":"x"},{"id":4,"v":null,"extra":null}]`)

	// Conflicting chunk abandons the prescan; destroy must be clean.
	acc2: ops_write.Columnar_Accum
	arrow.schema_accum_init(&acc2, context.allocator)
	ok1, e_ok1 := ops_write.columnar_accum_add(&acc2, &d1, tape.ROOT)
	testing.expect(t, ok1 && e_ok1 == nil)
	ok2, e_ok2 := ops_write.columnar_accum_add(&acc2, &dbad, tape.ROOT)
	testing.expect(t, !ok2 && e_ok2 == nil, "struct/int conflict must abandon prescan")
	ops_write.columnar_accum_destroy(&acc2)

	// R1-C2: schema_accum_finish propagates OOM instead of returning an empty Schema.
	acc_oom: ops_write.Columnar_Accum
	arrow.schema_accum_init(&acc_oom, context.allocator)
	aok_o, aerr_o := ops_write.columnar_accum_add(&acc_oom, &d1, tape.ROOT)
	testing.expect(t, aok_o && aerr_o == nil)
	saved_alloc := acc_oom.allocator
	acc_oom.allocator = mem.Allocator{
		procedure = proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
			if mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed { return nil, .Out_Of_Memory }
			a := (^mem.Allocator)(data)
			return a.procedure(a.data, mode, size, alignment, old_memory, old_size, loc)
		},
		data = &saved_alloc,
	}
	_, ferr_o := arrow.schema_accum_finish(&acc_oom)
	testing.expect_value(t, ferr_o, runtime.Allocator_Error.Out_Of_Memory)
}

@(private = "file")
check_stream_vs_buffered_json :: proc(t: ^testing.T, chunks: []string, combined: string, spec: arrow.Spec, label: string, dups := tape.Duplicates.Default, loc := #caller_location) {
	docs: [2]tape.Document
	ptrs: [2]^tape.Document
	for c, i in chunks {
		d, e := json.build(transmute([]u8)c, .Json, {dups = dups})
		testing.expect_value(t, e, nil, loc = loc)
		docs[i], ptrs[i] = d, &docs[i]
	}
	defer for i in 0 ..< len(chunks) { tape.destroy(&docs[i]) }
	dall := ptrs[0]
	combined_doc: tape.Document
	if len(combined) > 0 {
		e: tape.Error
		combined_doc, e = json.build(transmute([]u8)combined, .Json, {dups = dups})
		testing.expect_value(t, e, nil, loc = loc)
		dall = &combined_doc
	}
	defer if len(combined) > 0 { tape.destroy(&combined_doc) }
	bipc, _, bwerr := arrow.write(dall, spec); defer delete(bipc)
	testing.expectf(t, bwerr == nil, "%s spec=%v buffered write: %v", label, spec, bwerr, loc = loc)
	want := arrow_readback_json(t, bipc, spec, loc); defer delete(transmute([]u8)want)
	got := arrow_stream_roundtrip_json(t, ptrs[:len(chunks)], spec, label, loc); defer delete(transmute([]u8)got)
	testing.expectf(t, got == want, "%s spec=%v streamed=%s buffered=%s", label, spec, got, want, loc = loc)
}

// Buffered-vs-streamed parity through the prescan stream writer (File and Stream specs).
@(test)
arrow_prescan_streamed_vs_buffered_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)
	cases := [?][4]string{
		{"widening", `[{"v":1},{"v":2}]`, `[{"v":1.5}]`, `[{"v":1},{"v":2},{"v":1.5}]`},
		{"neg_u64", `[{"v":-1}]`, `[{"v":18446744073709551615}]`, `[{"v":-1},{"v":18446744073709551615}]`},
		{"u64", `[{"v":9223372036854775808}]`, `[{"v":5}]`, `[{"v":9223372036854775808},{"v":5}]`},
		{"late_gone", `[{"a":1,"b":"x"},{"a":2,"b":"y"}]`, `[{"a":3,"c":true}]`, `[{"a":1,"b":"x"},{"a":2,"b":"y"},{"a":3,"c":true}]`},
		{"all_null", `[{"a":1,"n":null}]`, `[{"a":2,"n":null}]`, `[{"a":1,"n":null},{"a":2,"n":null}]`},
		{"nulls", `[{"a":1,"b":10},{"a":null,"b":20}]`, `[{"a":3,"b":null}]`, `[{"a":1,"b":10},{"a":null,"b":20},{"a":3,"b":null}]`},
	}
	for spec in ([2]arrow.Spec{.File, .Stream}) {
		for c in cases { check_stream_vs_buffered_json(t, {c[1], c[2]}, c[3], spec, c[0]) }
	}
	for pol in ([?]tape.Duplicates{.First, .Last, .Group, .All}) {
		check_stream_vs_buffered_json(t, {`[{"a":1,"a":3},{"a":2,"a":4}]`}, "", .File, "dups", pol)
	}
}

// Mixed-type duplicate values: only the policy-selected occurrence may widen the schema.
@(test)
arrow_prescan_dup_mixed_type_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)
	cases := [?][2]string{
		{"int_float", `[{"a":1,"a":2.5},{"a":3,"a":4.5}]`},
		{"float_int", `[{"a":2.5,"a":1},{"a":4.5,"a":3}]`},
		{"neg_u64", `[{"a":-1,"a":18446744073709551615},{"a":-2,"a":9223372036854775808}]`},
		{"u64_neg", `[{"a":18446744073709551615,"a":-1},{"a":9223372036854775808,"a":-2}]`},
	}
	for pol in ([?]tape.Duplicates{.First, .Group, .Last}) {
		for c in cases { check_stream_vs_buffered_json(t, {c[1]}, "", .File, c[0], pol) }
	}
}

@(test)
arrow_agg_scan_ci_and_dedup :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := `[{"Dept":"eng","Amount":10},{"Dept":"eng","Amount":20},{"Dept":"ops","Amount":5}]`
	jdoc, jerr := json.build(transmute([]u8)src)
	testing.expect_value(t, jerr, nil)
	defer tape.destroy(&jdoc)

	ipc, _, werr := arrow.write(&jdoc, .File, {}, {batch_rows = 2})
	testing.expect_value(t, werr, nil)
	defer delete(ipc)

	Sink_State :: struct {
		t:            ^testing.T,
		matched_rows: int,
		sum_amount:   i64,
		batches:      int,
	}
	sink_cb :: proc(ctx: rawptr, batch: ^tape.Column_Batch) -> bool {
		st := (^Sink_State)(ctx)
		st.batches += 1
		testing.expect_value(st.t, len(batch.names), 3)
		if len(batch.names) == 3 {
			testing.expect_value(st.t, batch.names[0], "Dept")
			testing.expect_value(st.t, batch.names[1], "Amount")
			testing.expect_value(st.t, batch.names[2], "Dept")
		}
		testing.expect_value(st.t, len(batch.cols), 3)
		for col in batch.cols {
			testing.expect_value(st.t, len(col), batch.nrows)
		}
		for r in 0 ..< batch.nrows {
			if batch.row_mask != nil && !batch.row_mask[r] {
				continue
			}
			st.matched_rows += 1
			num := batch.format.number(batch.src, batch.cols[1][r])
			testing.expect_value(st.t, num.kind, spell.Number_Kind.Int)
			st.sum_amount += i64(num.bits)
		}
		return true
	}

	cols := []tape.Batch_Col{
		{name = "dept", ci = true},
		{name = "amount", ci = true},
		{name = "DEPT", ci = true},
	}
	preds := []tape.Col_Pred{
		{column = "Amount", op = .Ge, value = i64(10)},
	}
	flt := tape.Col_Filter{preds = preds, filter_rows = true}
	st := Sink_State{t = t}
	stats: tape.Agg_Scan_Stats
	handled, aerr := arrow.agg_scan_batches(ipc, 0, 2, &flt, .File, {}, cols, sink_cb, &st, context.allocator, &stats)
	testing.expect_value(t, aerr, nil)
	testing.expect(t, handled, "ci + dedup arrow agg scan must be handled")
	testing.expect_value(t, st.matched_rows, 2)
	testing.expect_value(t, st.sum_amount, i64(30))
	testing.expect_value(t, stats.total_rows, u64(3))

	// Float/Double vs |i64| >= 2^53 must decline pushdown instead of lossy f64(pv).
	fsrc := `[{"x":9007199254740992.0},{"x":1.5}]`
	fdoc, ferr := json.build(transmute([]u8)fsrc)
	testing.expect_value(t, ferr, nil)
	defer tape.destroy(&fdoc)
	fipc, _, fwerr := arrow.write(&fdoc, .File)
	testing.expect_value(t, fwerr, nil)
	defer delete(fipc)

	big_preds := []tape.Col_Pred{
		{column = "x", op = .Eq, value = (i64(1) << 53) + 1},
	}
	big_flt := tape.Col_Filter{preds = big_preds, filter_rows = true}
	fcols := []tape.Batch_Col{{name = "x"}}
	fst := Sink_State{t = t}
	fhandled, faerr := arrow.agg_scan_batches(fipc, 0, 1, &big_flt, .File, {}, fcols, sink_cb, &fst)
	testing.expect_value(t, faerr, nil)
	testing.expect(t, !fhandled, "Float/Double vs 2^53+1 predicate must decline pushdown")
	testing.expect_value(t, fst.batches, 0)
}

@(test)
arrow_stream_group_dup_and_validation :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// 1. Buffered `.Group` materializes repeated sibling keys into arrays; flat prescan falls back cleanly.
	dup_src := `[{"a":1,"a":3},{"a":2,"a":4}]`
	d1, e1 := json.build(transmute([]u8)dup_src, .Json, {dups = .All})
	testing.expect_value(t, e1, nil)
	defer tape.destroy(&d1)
	grp_fmt := d1.format^
	grp_fmt.dups = .Group
	d1.format = &grp_fmt

	bipc, _, bwerr := arrow.write(&d1, .File)
	testing.expect_value(t, bwerr, nil)
	defer delete(bipc)
	want := arrow_readback_json(t, bipc, .File)
	defer delete(transmute([]u8)want)
	testing.expect_value(t, want, `[{"a":[1,3]},{"a":[2,4]}]`)

	gacc: ops_write.Columnar_Accum
	arrow.schema_accum_init(&gacc, context.allocator)
	gok, gerr := ops_write.columnar_accum_add(&gacc, &d1, tape.ROOT)
	ops_write.columnar_accum_destroy(&gacc)
	testing.expect(t, !gok && gerr == nil)

	// C2: negative batch_rows rejected; max(int) batch_rows does not overflow.
	_, _, br_err := arrow.write(&d1, .File, {}, {batch_rows = -1})
	_, is_br_bo := br_err.(tape.Bad_Option)
	testing.expect(t, is_br_bo)
	big_ipc, _, big_err := arrow.write(&d1, .File, {}, {batch_rows = max(int)}); defer delete(big_ipc)
	testing.expect_value(t, big_err, nil)

	// C4: sort_keys with nil sink must not mutate caller's schema.fields order.
	sk_fields := [2]arrow.Field{{name = "z", kind = .Int, bit_width = 64, is_signed = true}, {name = "a", kind = .Int, bit_width = 64, is_signed = true}}
	sk_schema := arrow.Schema{fields = sk_fields[:]}
	sk_sw: arrow.Stream_Writer
	_, sk_err := arrow.stream_writer_begin_schema(&sk_sw, {}, .Stream, {sort_keys = true}, arrow.DEFAULT_ENCODE_OPTIONS, &sk_schema, context.allocator)
	testing.expect(t, sk_err != nil && sk_schema.fields[0].name == "z")

	// G059-F01: .Null field with nullable=false accepts null values.
	ndoc, _ := json.build(transmute([]u8)string(`[{"n":null}]`)); defer tape.destroy(&ndoc)
	nsc := arrow.Schema{fields = ([]arrow.Field{{name = "n", kind = .Null, nullable = false}})}
	nipc, _, nwe := arrow.write(&ndoc, .File, {}, {schema = &nsc}); defer delete(nipc)
	testing.expect_value(t, nwe, nil)

	// 2. Nil sink, invalid codec, big-endian schema, and invalid flat field rejection (with tracking allocator).
	make_single_field_schema :: proc(f: arrow.Field, big_endian: bool, a: runtime.Allocator) -> arrow.Schema {
		fields := make([]arrow.Field, 1, a)
		fields[0] = f
		return arrow.Schema{fields = fields, big_endian = big_endian, allocator = a}
	}
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	talloc := mem.tracking_allocator(&track)

	buf: bytes.Buffer
	bytes.buffer_init_allocator(&buf, 0, 256, context.allocator)
	defer bytes.buffer_destroy(&buf)
	valid_f := arrow.Field{name = "x", kind = .Int, bit_width = 64, is_signed = true, nullable = true}

	for rc in ([?]struct {
		field:      arrow.Field,
		big_endian: bool,
		nil_sink:   bool,
		enc:        arrow.Encode_Options,
		want_opt:   string,
	}{
		{valid_f, false, true, {}, "sink"},
		{valid_f, false, false, {compression = arrow.Compression_Codec(99)}, "compression"},
		{valid_f, true, false, {}, "schema"},
		{{name = "a", kind = .None}, false, false, {}, "schema"},
		{{name = "a", kind = .Large_Utf8}, false, false, {}, "schema"},
		{{name = "a", kind = .Large_Binary}, false, false, {}, "schema"},
		{{name = "a", kind = .Int, bit_width = 7}, false, false, {}, "schema"},
		{{name = "a", kind = .Floating_Point, precision = arrow.Float_Precision(9)}, false, false, {}, "schema"},
		{{name = "a", kind = .Fixed_Size_Bin, bit_width = -1}, false, false, {}, "schema"},
	}) {
		sc2 := make_single_field_schema(rc.field, rc.big_endian, talloc)
		sw2: arrow.Stream_Writer
		sink := io.Writer{} if rc.nil_sink else bytes.buffer_to_stream(&buf)
		ok2, err2 := arrow.stream_writer_begin_schema(&sw2, sink, .File, {}, rc.enc, &sc2, talloc)
		arrow.stream_writer_destroy(&sw2)
		arrow.destroy_schema(&sc2)
		testing.expect(t, !ok2)
		testing.expect_value(t, err2, arrow.Write_Error(tape.Bad_Option{rc.want_opt}))
	}
	testing.expectf(t, len(track.allocation_map) == 0 && len(track.bad_free_array) == 0,
		"arrow stream rejection leaked: allocs=%d bad_frees=%d", len(track.allocation_map), len(track.bad_free_array))

	// 3. Nil doc / OOB root guard in stream_writer_write_doc.
	{
		buf3: bytes.Buffer
		bytes.buffer_init_allocator(&buf3, 0, 128, context.allocator)
		defer bytes.buffer_destroy(&buf3)
		sc3 := make_single_field_schema(valid_f, false, context.allocator)
		defer arrow.destroy_schema(&sc3)
		sw3: arrow.Stream_Writer
		ok3, err3 := arrow.stream_writer_begin_schema(&sw3, bytes.buffer_to_stream(&buf3), .File, {}, {}, &sc3, context.allocator)
		testing.expectf(t, ok3 && err3 == nil, "ok3=%v err3=%v", ok3, err3)
		defer arrow.stream_writer_destroy(&sw3)
		_, is_ref_nil := arrow.stream_writer_write_doc(&sw3, nil, tape.ROOT).(ops_write.Refused)
		testing.expect(t, is_ref_nil, "nil doc must be refused")
		_, is_ref_oob := arrow.stream_writer_write_doc(&sw3, &d1, tape.Node_Index(9999)).(ops_write.Refused)
		testing.expect(t, is_ref_oob, "OOB root must be refused")
	}
}

@(test)
arrow_debloat_regressions :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Decimal256 width (>38 digits -> 256-bit, <=38 -> 128-bit) in `from_rules_description`.
	{
		d := rules.description_init()
		defer rules.description_destroy(&d)
		n128 := rules.Node_Index(len(d.nodes)); append(&d.nodes, rules.Node{kinds = {.Number}, scalar = {kind = .Decimal, precision = 38, scale = 4}, array = -1, object = -1})
		n256 := rules.Node_Index(len(d.nodes)); append(&d.nodes, rules.Node{kinds = {.Number}, scalar = {kind = .Decimal, precision = 50, scale = 6}, array = -1, object = -1})
		ms := make([]rules.Member, 2)
		ms[0] = {name = "d128", node = n128, required = true}
		ms[1] = {name = "d256", node = n256, required = true}
		oi := i32(len(d.objects)); append(&d.objects, rules.Object{members = ms, additional = rules.NONE, keys = rules.NONE})
		d.root = rules.Node_Index(len(d.nodes)); append(&d.nodes, rules.Node{kinds = {.Object}, array = -1, object = oi})
		sc, serr := arrow.from_rules_description(&d)
		testing.expect_value(t, serr, rules.Schema_Map_Error.None)
		defer arrow.destroy_schema(&sc)
		testing.expect_value(t, sc.fields[0].bit_width, i32(128))
		testing.expect_value(t, sc.fields[1].bit_width, i32(256))
	}

	// 2. Nested Struct `.First` duplicate-key policy in `arrow.write` (nch <= 16).
	{
		jdoc, jerr := json.build(transmute([]u8)string(`[{"s":{"x":1,"x":2}}]`), .Json, {dups = .First})
		testing.expect_value(t, jerr, nil)
		defer tape.destroy(&jdoc)
		ipc, _, werr := arrow.write(&jdoc, .File)
		testing.expect_value(t, werr, nil)
		defer delete(ipc)
		adoc, berr := arrow.build(ipc, .File)
		testing.expect_value(t, berr, nil)
		defer tape.destroy(&adoc)
		js, _, jwerr := json.write(&adoc)
		testing.expect_value(t, jwerr, nil)
		defer delete(js)
		testing.expect_value(t, string(js), `[{"s":{"x":1}}]`)
	}

	// 3. `scan_fast_flat` keeps row objects non-partial when all schema cols are demanded in order + a missing col.
	{
		jdoc, jerr := json.build(transmute([]u8)string(`[{"a":1,"b":10},{"a":2,"b":20}]`))
		testing.expect_value(t, jerr, nil)
		defer tape.destroy(&jdoc)
		ipc, _, werr := arrow.write(&jdoc, .File)
		testing.expect_value(t, werr, nil)
		defer delete(ipc)

		dem, derr := tape.demand_of({{tape.All{}, tape.Name("a")}, {tape.All{}, tape.Name("b")}, {tape.All{}, tape.Name("missing")}})
		testing.expect_value(t, derr, nil)
		defer tape.destroy(&dem)
		sdoc, serr := arrow.scan(ipc, &dem, .File)
		testing.expect_value(t, serr, nil)
		defer tape.destroy(&sdoc)
		testing.expect(t, len(sdoc.nodes) > 1 && sdoc.nodes[1].spelling & tape.CONTAINER_PARTIAL == 0,
			"complete row with extra missing demand must not set CONTAINER_PARTIAL")

		// 4. G024-F01: missing column name stored once in `partial.names`, not once per row.
		dm, dmerr := tape.demand_of({{tape.All{}, tape.Name("a")}, {tape.All{}, tape.Name("missing_col_name")}})
		testing.expect_value(t, dmerr, nil)
		defer tape.destroy(&dm)
		mdoc, mderr := arrow.scan(ipc, &dm, .File)
		testing.expect_value(t, mderr, nil)
		defer tape.destroy(&mdoc)
		testing.expect_value(t, len(mdoc.partial.names), len("missing_col_name"))
		row1, r1p := tape.element(tape.Reader{doc = &mdoc}, tape.ROOT, 1)
		testing.expect_value(t, r1p, tape.Presence.Found)
		_, mp := tape.member(tape.Reader{doc = &mdoc}, row1, "missing_col_name")
		testing.expect_value(t, mp, tape.Presence.Missing)
	}

	// 5. G022-F01/F02: duplicate top-level column parity for scan & records_scan under .First/.Last/.Group.
	{
		df := [2]arrow.Field{{name = "x", kind = .Int, bit_width = 64, is_signed = true}, {name = "x", kind = .Int, bit_width = 64, is_signed = true}}
		v1, v2 := transmute([8]u8)i64le(11), transmute([8]u8)i64le(22)
		fns := [2]Test_Field_Node{{length = 1}, {length = 1}}
		bufs := [4][]u8{nil, v1[:], nil, v2[:]}
		ds := build_custom_ipc_stream(df[:], []i64{1}, [][]Test_Field_Node{fns[:]}, [][][]u8{bufs[:]}, .None)
		defer delete(ds)
		dx, _ := tape.demand_of({{tape.All{}, tape.Name("x")}})
		defer tape.destroy(&dx)
		drx, _ := tape.demand_of({{tape.Name("x")}})
		defer tape.destroy(&drx)
		for tc in ([3]struct{ d: tape.Duplicates, want: int }{{.First, 1}, {.Last, 1}, {.Group, 2}}) {
			sd, se := arrow.scan(ds, &dx, .Stream, {}, {dups = tc.d})
			testing.expect_value(t, se, nil)
			testing.expect_value(t, len(sd.partial.answers), tc.want)
			tape.destroy(&sd)
			rr := arrow.records_open(ds, .Elements, .Stream, {dups = tc.d})
			rm: [1]tape.Record; rd: [1]tape.Document
			testing.expect_value(t, arrow.records_scan(&rr, &drx, rm[:], rd[:]), 1)
			testing.expect_value(t, len(rd[0].partial.answers), tc.want)
			tape.destroy_records(&rr)
		}
	}

	// 6. G024-F02 + G025-F02 + R1 C3: num_rows > max(u32) and step budgets across scan paths.
	{
		nf := [1]arrow.Field{{name = "n", kind = .Null, nullable = true}}
		big_fns := [1]Test_Field_Node{{length = 5_000_000_000, null_count = 5_000_000_000}}
		bs := build_custom_ipc_stream(nf[:], []i64{5_000_000_000}, [][]Test_Field_Node{big_fns[:]}, [][][]u8{nil}, .None)
		defer delete(bs)
		d0, _ := tape.demand_of({{tape.Index(0), tape.Name("n")}})
		defer tape.destroy(&d0)
		_, berr := arrow.scan(bs, &d0, .Stream, {}, {budget = {expansion = max(u64)}})
		bex, is_bex := berr.(tape.Exceeded)
		testing.expectf(t, is_bex && bex.kind == .Nodes, "G024-F02 got %v", berr)

		sfns := [1]Test_Field_Node{{length = 1000, null_count = 1000}}
		ss := build_custom_ipc_stream(nf[:], []i64{1000}, [][]Test_Field_Node{sfns[:]}, [][][]u8{nil}, .None)
		defer delete(ss)
		dall, _ := tape.demand_of({{tape.All{}}})
		defer tape.destroy(&dall)
		_, werr := arrow.scan(ss, &dall, .Stream, {}, {budget = {steps = 5}})
		wex, is_wex := werr.(tape.Exceeded)
		testing.expect(t, is_wex && wex.kind == .Steps)
		dfast, _ := tape.demand_of({{tape.All{}, tape.Name("n")}})
		defer tape.destroy(&dfast)
		_, ferr := arrow.scan(ss, &dfast, .Stream, {}, {budget = {steps = 5}})
		fex, is_fex := ferr.(tape.Exceeded)
		testing.expect(t, is_fex && fex.kind == .Steps)
	}
}
