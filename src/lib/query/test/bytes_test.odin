package query_test

import "core:bytes"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:lib/query"
import "stury:testkit/util"

@(test)
bytes_values_hex_raw_and_tagged :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	// 1. Owned and borrowed `.Bytes` values, distinct from `.String` with identical bytes.
	raw_abc := [?]u8{'a', 'b', 'c'}
	raw_bin := [?]u8{0xDE, 0xAD, 0xBE, 0xEF}
	bv, bs := query.bytes_value(h, raw_abc[:])
	testing.expect_value(t, bs, query.Status.Ok)
	defer query.release(h, bv)
	bb := query.bytes_borrowed(raw_abc[:])
	sv, ss := query.text_value(h, "abc")
	testing.expect_value(t, ss, query.Status.Ok)
	defer query.release(h, sv)

	testing.expect_value(t, query.type_of(bv), query.Type.Bytes)
	testing.expect_value(t, query.type_of(bb), query.Type.Bytes)
	testing.expect(t, query.is_bytes(bv) && !query.is_text(bv))
	testing.expect(t, query.is_bytes(bb) && !query.is_text(bb))
	testing.expect(t, !query.is_bytes(sv) && query.is_text(sv))
	testing.expect(t, bytes.equal(query.bytes_of(bv), raw_abc[:]))

	eq_bb, _ := query.equal(h, bv, bb)
	eq_bs, _ := query.equal(h, bv, sv)
	testing.expect(t, eq_bb)
	testing.expect(t, !eq_bs)

	hbv, _ := query.hash(h, bv)
	hbb, _ := query.hash(h, bb)
	testing.expect_value(t, hbv, hbb)

	// 2. JSON serialization encodes `.Bytes` as RFC 4648 base64 strings.
	bin_v, _ := query.bytes_value(h, raw_bin[:])
	defer query.release(h, bin_v)
	testing.expect_value(t, as_json(h, bv), `"YWJj"`)
	testing.expect_value(t, as_json(h, bin_v), `"3q2+7w=="`)
	empty_b := query.bytes_borrowed(nil)
	testing.expect_value(t, as_json(h, empty_b), `""`)

	// 3. Hex and raw bytes literals read as `.Bytes` through a format, and `built_deep` keeps them.
	cv := read_text(t, h, "{\"def\": b\"deadbeef\", \"raw\": r\"\xde\xad\xbe\xef\", \"str\": \"abc\"}")
	defer query.release(h, cv)

	c_def, _ := query.member(h, cv, "def")
	defer query.release(h, c_def)
	c_raw, _ := query.member(h, cv, "raw")
	defer query.release(h, c_raw)
	c_str, _ := query.member(h, cv, "str")
	defer query.release(h, c_str)

	// A hex literal decodes into `Kind.Bytes`, a raw one is a zero-copy `Kind.Node`.
	testing.expect_value(t, c_def.kind, query.Kind.Bytes)
	testing.expect_value(t, query.type_of(c_def), query.Type.Bytes)
	testing.expect(t, bytes.equal(query.bytes_of(c_def), raw_bin[:]))
	testing.expect_value(t, c_raw.kind, query.Kind.Node)
	testing.expect_value(t, query.type_of(c_raw), query.Type.Bytes)
	testing.expect(t, bytes.equal(query.bytes_of(c_raw), raw_bin[:]))
	testing.expect_value(t, query.type_of(c_str), query.Type.String)

	// A binary format's bytes are `.Bytes` too.
	m_doc := read_text(t, h, `{"bin": b"deadbeef"}`, &MOCK_BINARY)
	defer query.release(h, m_doc)
	m_bin, _ := query.member(h, m_doc, "bin")
	defer query.release(h, m_bin)
	testing.expect_value(t, m_bin.kind, query.Kind.Bytes)
	testing.expect_value(t, query.type_of(m_bin), query.Type.Bytes)
	testing.expect(t, bytes.equal(query.bytes_of(m_bin), raw_bin[:]))

	// A tagged hex literal reads as bytes.
	tagged := read_text(t, h, `{"bin": @binary b"deadbeef"}`)
	defer query.release(h, tagged)
	y_bin, _ := query.member(h, tagged, "bin")
	defer query.release(h, y_bin)
	testing.expect_value(t, query.type_of(y_bin), query.Type.Bytes)
	testing.expect(t, bytes.equal(query.bytes_of(y_bin), raw_bin[:]))
	tag, tag_status := query.fact_read(h, y_bin, .Tag)
	testing.expect_value(t, tag_status, query.Status.Ok)
	defer query.release(h, tag)
	testing.expect_value(t, as_json(h, tag), `"binary"`)

	// Equality and hash consistency (hex == raw == binary format == tagged == owned).
	for other in ([?]query.Value{c_def, c_raw, m_bin, y_bin}) {
		eq, _ := query.equal(h, bin_v, other)
		testing.expect(t, eq)
		h1, _ := query.hash(h, bin_v)
		h2, _ := query.hash(h, other)
		testing.expect_value(t, h1, h2)
	}

	// 4. Collation order: `.String < .Bytes < .Array`, unsigned bytewise comparison.
	b_lo := query.bytes_borrowed([]u8{0x01, 0x7F})
	b_hi := query.bytes_borrowed([]u8{0x01, 0xFF})
	b_short := query.bytes_borrowed([]u8{0x01})
	cmp_s_b, _ := query.compare(h, sv, b_short)
	cmp_sh_lo, _ := query.compare(h, b_short, b_lo)
	cmp_lo_hi, _ := query.compare(h, b_lo, b_hi)
	testing.expect(t, cmp_s_b < 0 && cmp_sh_lo < 0 && cmp_lo_hi < 0)

	arr, _ := query.make_array(h, 4)
	defer query.release(h, arr)
	_ = query.append_owned(h, &arr, query.retain(b_hi))
	_ = query.append_owned(h, &arr, query.retain(sv))
	_ = query.append_owned(h, &arr, query.retain(b_lo))
	_ = query.append_owned(h, &arr, query.retain(b_short))
	sorted, sort_st := query.sort_by(h, arr)
	testing.expect_value(t, sort_st, query.Status.Ok)
	defer query.release(h, sorted)
	sitems := query.items_of(sorted)
	testing.expect_value(t, query.type_of(sitems[0]), query.Type.String)
	testing.expect(t, bytes.equal(query.bytes_of(sitems[1]), []u8{0x01}))
	testing.expect(t, bytes.equal(query.bytes_of(sitems[2]), []u8{0x01, 0x7F}))
	testing.expect(t, bytes.equal(query.bytes_of(sitems[3]), []u8{0x01, 0xFF}))

	// 5. `built_deep` preserves `.Bytes` values.
	deep, dst := query.built_deep(h, cv)
	testing.expect_value(t, dst, query.Status.Ok)
	defer query.release(h, deep)
	d_def, _ := query.member(h, deep, "def")
	defer query.release(h, d_def)
	testing.expect_value(t, d_def.kind, query.Kind.Bytes)
	testing.expect(t, bytes.equal(query.bytes_of(d_def), raw_bin[:]))
}

@(test)
bytes_overlay_preserves_native_type :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	doc, err := build_text(`{"a": b"0102", "b": "hi"}`, &MOCK_BINARY, allocator = h.allocator)
	testing.expect_value(t, err, tape.Error(nil))
	defer tape.destroy(&doc)

	ov_v, ov, ov_st := query.overlay_from_doc(h, doc, doc_owned = false)
	testing.expect_value(t, ov_st, query.Status.Ok)
	defer query.release(h, ov_v)

	// Reading untouched `.Bytes` through overlay preserves `.Bytes`.
	a_val, _ := query.member(h, ov_v, "a")
	defer query.release(h, a_val)
	testing.expect_value(t, query.type_of(a_val), query.Type.Bytes)
	testing.expect(t, bytes.equal(query.bytes_of(a_val), []u8{0x01, 0x02}))

	// Setting a new `.Bytes` value via `edit.set_member` reads back from `Overlay_Ref` as `.Bytes`.
	root_h, _ := edit.ensure_root(ov)
	new_raw := [?]u8{0xCA, 0xFE, 0xBA, 0xBE}
	_, sm_err := edit.set_member(ov, root_h, "a", edit.val_bytes(new_raw[:]))
	testing.expect_value(t, sm_err, edit.Error(nil))

	a_after, _ := query.member(h, ov_v, "a")
	defer query.release(h, a_after)
	testing.expect_value(t, a_after.kind, query.Kind.Overlay)
	testing.expect_value(t, query.type_of(a_after), query.Type.Bytes)
	testing.expect(t, query.is_bytes(a_after) && !query.is_text(a_after))
	testing.expect(t, bytes.equal(query.bytes_of(a_after), new_raw[:]))

	// Reconciling a built object with a `.Bytes` field into the overlay writes `edit.val_bytes`, and the materialized document keeps them as bytes.
	built_obj, _ := query.make_object(h, 2)
	defer query.release(h, built_obj)
	bv, _ := query.bytes_value(h, []u8{0xAA, 0xBB})
	_ = query.object_put(h, &built_obj, query.text_borrowed("a"), bv)
	_ = query.object_put(h, &built_obj, query.text_borrowed("b"), query.text_borrowed("hi"))

	testing.expect_value(t, query.reconcile_overlay(h, ov, built_obj), edit.Error(nil))
	re_doc, re_err := edit.materialize_subtree(ov, root_h, allocator = h.allocator)
	testing.expect_value(t, re_err, edit.Error(nil))
	defer tape.destroy(&re_doc)
	an, ap := tape.member(tape.Reader{doc = &re_doc}, tape.ROOT, "a")
	testing.expect_value(t, ap, tape.Presence.Found)
	testing.expect_value(t, re_doc.nodes[an].kind, tape.Kind.Bytes)
	testing.expect(t, bytes.equal(tape.span_bytes(&re_doc, re_doc.nodes[an].lo, re_doc.nodes[an].n), []u8{0xAA, 0xBB}))
	testing.expect_value(t, as_json(h, ov_v), `{"a":"qrs=","b":"hi"}`)
}

@(test)
bytes_values_copy_concatenate_and_differ_from_number_arrays :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	src := [?]u8{1, 2, 3}
	owned, s := query.bytes_value(h, src[:])
	testing.expect_value(t, s, query.Status.Ok)
	defer query.release(h, owned)
	src[0] = 9
	testing.expect(t, bytes.equal(query.bytes_of(owned), []u8{1, 2, 3}))

	made, ms := query.bytes_value(h, []u8{4, 5})
	testing.expect_value(t, ms, query.Status.Ok)
	defer query.release(h, made)
	joined, cs := query.bytes_concat(h, owned, made)
	testing.expect_value(t, cs, query.Status.Ok)
	defer query.release(h, joined)
	testing.expect(t, bytes.equal(query.bytes_of(joined), []u8{1, 2, 3, 4, 5}))
	empty := query.bytes_borrowed(nil)
	same, _ := query.bytes_concat(h, owned, empty)
	defer query.release(h, same)
	testing.expect(t, bytes.equal(query.bytes_of(same), []u8{1, 2, 3}))

	numbers := read_text(t, h, `[1, 2, 3]`)
	defer query.release(h, numbers)
	eq, _ := query.equal(h, owned, numbers)
	testing.expect(t, !eq)
	c, _ := query.compare(h, owned, numbers)
	testing.expect(t, c < 0)

	testing.expect_value(t, query.compare_bytes([]u8{1, 2}, []u8{1, 2, 0}), -1)
	testing.expect_value(t, query.compare_bytes([]u8{1, 0xFF}, []u8{1, 0x7F}), 1)
	testing.expect_value(t, query.compare_bytes(nil, nil), 0)
}

@(test)
bytes_write_as_base64_and_text_encodes_as_hex :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	out := make([dynamic]u8, context.temp_allocator)
	testing.expect_value(t, query.write_bytes_base64(h, &out, []u8{'f', 'o', 'o', 'b', 'a'}), query.Status.Ok)
	testing.expect_value(t, string(out[:]), `"Zm9vYmE="`)
	clear(&out)
	testing.expect_value(t, query.write_bytes_base64(h, &out, nil), query.Status.Ok)
	testing.expect_value(t, string(out[:]), `""`)
	limited := make([dynamic]u8, context.temp_allocator)
	h.limit = 4
	testing.expect_value(t, query.write_bytes_base64(h, &limited, []u8{'f', 'o', 'o', 'b', 'a'}), query.Status.Error)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Memory)
	query.clear_error(h)
	h.limit = 0

	hex, s := query.encode_hex(h, "\x00\xffAb")
	testing.expect_value(t, s, query.Status.Ok)
	testing.expect_value(t, query.text_of(hex), "00ff4162")
	query.release(h, hex)
}
