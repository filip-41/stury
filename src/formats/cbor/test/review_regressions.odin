// Regression tests for bugs and edge cases found during the cbor package review.
package cbor_tests

import "base:runtime"
import "core:mem"
import "core:testing"
import "stury:formats/cbor"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:lib/schema/model"
import "stury:testkit"

// 1. Tags 2..5 must reject non-preferred inner byte-string, array, and nested bignum tag heads under strict specs.
@(test)
preferred_refuses_non_shortest_inner_tag_heads :: proc(t: ^testing.T) {
	testkit.deadline(t)
	cases := [?]Case{
		// Tag 2 with 9-byte bignum using 2-byte length `58 09` instead of `49`.
		{"c2 58 09 01 00 00 00 00 00 00 00 00", "not_preferred"},
		// Tag 3 with 9-byte bignum using 2-byte length `58 09` instead of `49`.
		{"c3 58 09 01 00 00 00 00 00 00 00 00", "not_preferred"},
		// Tag 4 decimal fraction using 2-byte array header `98 02` instead of `82`.
		{"c4 98 02 00 01", "not_preferred"},
		// Tag 5 bigfloat using 2-byte array header `98 02` instead of `82`.
		{"c5 98 02 00 01", "not_preferred"},
		// Tag 4 decimal fraction with non-preferred 2-byte nested tag 2 header `d8 02` instead of `c2`.
		{"c4 82 00 d8 02 49 01 00 00 00 00 00 00 00 00", "not_preferred"},
		// Tag 5 bigfloat with non-preferred 2-byte nested tag 3 header `d8 03` instead of `c3`.
		{"c5 82 00 d8 03 49 01 00 00 00 00 00 00 00 00", "not_preferred"},
	}
	for c in cases {
		// Well-formed under `.Cbor`, refused under strict specs.
		expect_read(t, c.hex, .Cbor)
		for spec in ([?]cbor.Spec{.Preferred, .Deterministic, .Length_First}) {
			expect_refused(t, c, spec)
		}
	}
}

// 2. Negative zero (`"-0.0"`, `"-0"`, and wide zero `"-000...0"`) must never underflow `put_bignum` into `-1000000000`.
@(test)
negative_zero_encodes_as_float_not_corrupted_bignum :: proc(t: ^testing.T) {
	testkit.deadline(t)
	want_nz := []u8{0xF9, 0x80, 0x00}

	w: cbor.Writer
	testing.expect_value(t, cbor.writer_start(&w), nil)
	testing.expect_value(t, cbor.token(&w, .Number, "-0.0"), nil)
	item, err := cbor.writer_end(&w)
	defer delete(item)
	testing.expectf(t, err == nil && string(item) == string(want_nz), "token -0.0: err=%v got=% x", err, item)

	// A 20-digit negative zero node (`t.n >= 19`, `.Float(-0.0)`) hits `preorder_put_wide_number` -> `put_bignum`.
	// `put_bignum` must reject negative zero so it falls back to `-0.0` instead of emitting `-1000000000`.
	wide_nz := "-00000000000000000000"
	nodes := [1]tape.Node{{lo = 0, n = u32(len(wide_nz)), kind = .Number, role = .Value}}
	fmt_nz := tape.Format{
		name   = "test",
		number = proc "contextless" (_: []u8, _: tape.Node) -> cbor.Number {
			return {0x8000_0000_0000_0000, .Float}
		},
	}
	nz_doc := tape.Document{src = transmute([]u8)wide_nz, nodes = nodes[:], format = &fmt_nz}
	nz_out, _, nz_err := cbor.write(&nz_doc, .Preferred)
	defer delete(nz_out)
	testing.expectf(t, nz_err == nil && string(nz_out) == string(want_nz), "wide -0: err=%v got=% x", nz_err, nz_out)

	Raw_Num_Doc :: struct {
		n: model.Number_Text,
	}
	reg: model.Registry
	defer model.destroy(&reg)
	m, cerr := model.compile(&reg, Raw_Num_Doc)
	testing.expect_value(t, cerr, nil)
	defer model.destroy(&m)
	v := Raw_Num_Doc{n = {text = "-0.0"}}
	for spec in ([?]cbor.Spec{.Cbor, .Preferred}) {
		out, derr := cbor.dump(&m, &v, spec)
		defer delete(out)
		testing.expect_value(t, derr, nil)
		doc, berr := cbor.build(out, spec)
		defer cbor.destroy(&doc)
		testing.expect_value(t, berr, nil)
		nidx, found := testkit.member_at(&doc, {"n"})
		testing.expect(t, found)
		num, nok := cbor.node_number(&doc, nidx)
		testing.expectf(t, nok && num.kind == .Float && num.bits == 0x8000_0000_0000_0000, "dump %v -0.0: ok=%v num=%v", spec, nok, num)
	}
}

// 3. `cbor.write` must preserve raw CBOR byte-string map keys (both definite and indefinite) instead of re-encoding
// their base64 `node_text` as byte-string payloads.
@(test)
cbor_write_preserves_raw_byte_string_map_keys :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Definite `{ h'0102': 1 }`: non-verbatim `.Preferred` write goes through `write_preorder_plain`.
	def_src := []u8{0xA1, 0x42, 0x01, 0x02, 0x01}
	doc, err := cbor.build(def_src, .Cbor)
	defer cbor.destroy(&doc)
	testing.expect_value(t, err, nil)
	out, _, werr := cbor.write(&doc, .Preferred)
	defer delete(out)
	testing.expectf(t, werr == nil && string(out) == string(def_src), "def bstr key: err=%v got=% x want=% x", werr, out, def_src)

	// Indefinite byte-string key `{ (_ h'01', h'02'): 1 }` written as `.Preferred` must coalesce raw chunks to `h'0102'`.
	indef_src := []u8{0xA1, 0x5F, 0x41, 0x01, 0x41, 0x02, 0xFF, 0x01}
	idoc, ierr := cbor.build(indef_src, .Cbor)
	defer cbor.destroy(&idoc)
	testing.expect_value(t, ierr, nil)
	iout, _, iwerr := cbor.write(&idoc, .Preferred)
	defer delete(iout)
	testing.expectf(t, iwerr == nil && string(iout) == string(def_src), "indef bstr key: err=%v got=% x want=% x", iwerr, iout, def_src)

	// Also exercise `write_steps` (`put_scalar`) via a tagged document with a byte-string key: `{ h'0102': 32("x") }`.
	tagged_src := []u8{0xA1, 0x42, 0x01, 0x02, 0xD8, 0x20, 0x61, 'x'}
	tdoc, terr := cbor.build(tagged_src, .Cbor)
	defer cbor.destroy(&tdoc)
	testing.expect_value(t, terr, nil)
	tout, _, twerr := cbor.write(&tdoc, .Preferred)
	defer delete(tout)
	testing.expectf(t, twerr == nil && string(tout) == string(tagged_src), "tagged bstr key: err=%v got=% x want=% x", twerr, tout, tagged_src)
}

// 4. Writing a fact-free `cbor.scan` document containing a folded bignum/decimal under `.Cbor` must still emit its tag.
@(test)
scan_without_facts_writes_folded_number_with_tag :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// `{"n": 2(h'010000000000000000')}`
	src := []u8{0xA1, 0x61, 'n', 0xC2, 0x49, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00}
	p := [1]tape.Step{tape.Name("n")}
	dem, derr := cbor.demand_of([][]tape.Step{p[:]})
	testing.expect_value(t, derr, nil)
	defer cbor.destroy(&dem)

	sdoc, serr := cbor.scan(src, &dem, .Cbor)
	testing.expect_value(t, serr, nil)
	defer cbor.destroy(&sdoc)
	testing.expect_value(t, sdoc.present, tape.Facts{})

	nidx, pres, ok := cbor.answer(cbor.Reader{doc = &sdoc}, 0, 0)
	testing.expect(t, ok && pres == .Found)
	out, _, werr := cbor.write(&sdoc, .Cbor, {node = nidx})
	defer delete(out)
	want := []u8{0xC2, 0x49, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00}
	testing.expectf(t, werr == nil && string(out) == string(want), "scan bignum write: err=%v got=% x want=% x", werr, out, want)
}

// 5. `cbor.commit` validates UTF-8 on inserted map keys, preserves indefinite byte-string keys, and preserves `-2^64` integer keys.
@(test)
edit_key_utf8_indef_bytes_and_neg_2_64 :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Invalid UTF-8 inserted key is refused with `.Unspellable_Value`.
	{
		doc, err := cbor.build([]u8{0xA0})
		defer cbor.destroy(&doc)
		testing.expect_value(t, err, nil)
		ov: cbor.Overlay
		testing.expect_value(t, cbor.edit_init(&ov, &doc), nil)
		defer cbor.edit_destroy(&ov)
		bad_bytes := [2]u8{0xFF, 0xFE}
		bad_key := string(bad_bytes[:])
		_, serr := edit.set_path(&ov, {tape.Name(bad_key)}, edit.val_int(1))
		testing.expect_value(t, serr, nil)
		_, cerr := cbor.commit(&ov, .Cbor)
		ref, is_ref := cerr.(edit.Refusal)
		testing.expectf(t, is_ref && ref.kind == .Unspellable_Value, "bad utf8 key: got %v", cerr)
	}

	// Indefinite byte-string key + `-2^64` integer key survive map edit in `.Preferred`.
	{
		// `{ (_ h'01', h'02'): 1, -18446744073709551616: 2 }`
		src := []u8{
			0xA2,
			0x5F, 0x41, 0x01, 0x41, 0x02, 0xFF, 0x01,
			0x3B, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x02,
		}
		doc, err := cbor.build(src, .Cbor)
		defer cbor.destroy(&doc)
		testing.expect_value(t, err, nil)
		ov: cbor.Overlay
		testing.expect_value(t, cbor.edit_init(&ov, &doc), nil)
		defer cbor.edit_destroy(&ov)
		_, serr := edit.set_path(&ov, {tape.Name("k")}, edit.val_int(3))
		testing.expect_value(t, serr, nil)
		res, cerr := cbor.commit(&ov, .Preferred)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cbor.validate(res.bytes, .Preferred), nil)
		want := []u8{
			0xA3,
			0x42, 0x01, 0x02, 0x01,
			0x3B, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x02,
			0x61, 'k', 0x03,
		}
		testing.expectf(t, string(res.bytes) == string(want), "edited bstr/-2^64 map: got=% x want=% x", res.bytes, want)
	}
}

// 6. `write_sorted_plain` handles `nil_allocator` gracefully without crashing when pushing nested object pairs.
@(test)
sorted_plain_write_oom_safe_under_nil_allocator :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Nested object forces `pair_buf` allocation in `write_sorted_plain`.
	src := []u8{0xA1, 0x61, 'a', 0xA1, 0x61, 'b', 0x01}
	doc, err := cbor.build(src, .Cbor)
	defer cbor.destroy(&doc)
	testing.expect_value(t, err, nil)

	// Custom allocator that grants the initial output buffer (1st alloc) and then returns `(nil, nil)` like `nil_allocator`.
	Ctx :: struct {
		backing: runtime.Allocator,
		granted: int,
	}
	fail_after_one :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
		c := (^Ctx)(data)
		if mode == .Free || mode == .Free_All {
			return c.backing.procedure(c.backing.data, mode, size, alignment, old_memory, old_size, loc)
		}
		if c.granted > 0 {
			return nil, nil
		}
		c.granted += 1
		return c.backing.procedure(c.backing.data, mode, size, alignment, old_memory, old_size, loc)
	}
	ctx := Ctx{backing = context.allocator}
	alloc := runtime.Allocator{procedure = fail_after_one, data = &ctx}
	_, _, werr := cbor.write(&doc, .Deterministic, {}, alloc)
	testing.expect_value(t, werr, cbor.Write_Error(runtime.Allocator_Error.Out_Of_Memory))
}

// 7. Direct coverage of `cbor.writer_drop` mid-stream with zero leaks under tracking allocator.
@(test)
writer_drop_aborts_mid_stream_cleanly :: proc(t: ^testing.T) {
	testkit.deadline(t)
	w: cbor.Writer
	testing.expect_value(t, cbor.writer_start(&w), nil)
	testing.expect_value(t, cbor.token(&w, .Object), nil)
	testing.expect_value(t, cbor.tag(&w, 0), nil)
	testing.expect_value(t, cbor.token(&w, .Key, "k"), nil)
	cbor.writer_drop(&w)
	testing.expect_value(t, w.held, 0)
	// Also test `nil_allocator` rejection in `writer_start`.
	w2: cbor.Writer
	testing.expect_value(t, cbor.writer_start(&w2, {}, {}, mem.nil_allocator()), cbor.Write_Error(runtime.Allocator_Error.Out_Of_Memory))
}
