package query_test

import "core:testing"
import "stury:lib/query"
import "stury:testkit/util"

// Unit tests for shared query series, row reshaping (`melt`/`pivot`), Base58, and UUID helpers.

@(test)
series_shared_operations :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	nums := read_text(t, h, `[1,2,3,4,5]`)
	defer query.release(h, nums)

	v, s := query.cumsum(h, nums)
	testing.expect_value(t, text_answer(&x, t, v, s), `[1,3,6,10,15]`)

	mixed := read_text(t, h, `[5,3,4,1,2]`)
	defer query.release(h, mixed)
	v, s = query.cummin(h, mixed)
	testing.expect_value(t, text_answer(&x, t, v, s), `[5,3,3,1,1]`)
	v, s = query.cummax(h, mixed)
	testing.expect_value(t, text_answer(&x, t, v, s), `[5,5,5,5,5]`)

	d_in := read_text(t, h, `[10,13,12,20]`)
	defer query.release(h, d_in)
	v, s = query.deltas(h, d_in)
	testing.expect_value(t, text_answer(&x, t, v, s), `[3,-1,8]`)

	v, s = query.moving_avg(h, nums, 3)
	testing.expect_value(t, text_answer(&x, t, v, s), `[2,3,4]`)
	v, s = query.moving_avg(h, nums, 2)
	testing.expect_value(t, text_answer(&x, t, v, s), `[1.5,2.5,3.5,4.5]`)
	v, s = query.moving_avg(h, nums, 1)
	testing.expect_value(t, text_answer(&x, t, v, s), `[1,2,3,4,5]`)

	pct_in := read_text(t, h, `[0,10,20,10]`)
	defer query.release(h, pct_in)
	v, s = query.pct_change(h, pct_in)
	testing.expect_value(t, text_answer(&x, t, v, s), `[null,1,-0.5]`)

	v, s = query.windows(h, nums, 3)
	testing.expect_value(t, text_answer(&x, t, v, s), `[[1,2,3],[2,3,4],[3,4,5]]`)
	v, s = query.windows(h, nums, 10)
	testing.expect_value(t, text_answer(&x, t, v, s), `[]`)

	// Invalid window width fails cleanly without leaking.
	_, s = query.windows(h, nums, 0)
	testing.expect_value(t, s, query.Status.Error)
	query.clear_error(h)
	_, s = query.moving_avg(h, nums, 0)
	testing.expect_value(t, s, query.Status.Error)
	query.clear_error(h)
}

@(test)
rows_melt_and_pivot :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	wide := read_text(t, h, `[{"id":1,"x":10,"y":20},{"id":2,"x":30,"y":40}]`)
	defer query.release(h, wide)
	ids := read_text(t, h, `["id"]`)
	defer query.release(h, ids)

	melted, ms := query.melt(h, wide, ids, query.text_borrowed("k"), query.text_borrowed("v"))
	testing.expect_value(t, ms, query.Status.Ok)
	defer query.release(h, melted)
	testing.expect_value(t, as_json(h, melted), `[{"id":1,"k":"x","v":10},{"id":1,"k":"y","v":20},{"id":2,"k":"x","v":30},{"id":2,"k":"y","v":40}]`)

	roundtrip, ps := query.pivot(h, melted, ids, query.text_borrowed("k"), query.text_borrowed("v"))
	testing.expect_value(t, text_answer(&x, t, roundtrip, ps), `[{"id":1,"x":10,"y":20},{"id":2,"x":30,"y":40}]`)
}

@(test)
base58_and_uuid_host_helpers :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	// Base58 standard test vectors and leading-zero preservation.
	cases := [?][2]string {
		{"", ""},
		{"abc", "ZiCa"},
		{"Hello World!", "2NEpo7TZRRrLZSi2U"},
		{"The quick brown fox jumps over the lazy dog.", "USm3fpXnKG5EUBx2ndxBDMPVciP5hGey2Jh4NDv6gmeo1LkMeiKrLJUUBk6Z"},
		{"\x00", "1"},
		{"\x00\x00abc", "11ZiCa"},
	}
	for c in cases {
		enc, es := query.encode_base(h, c[0], .Base58, false)
		testing.expect_value(t, es, query.Status.Ok)
		testing.expect_value(t, query.text_of(enc), c[1])
		query.release(h, enc)

		dec, fault, ds := query.decode_base(h, c[1], .Base58)
		testing.expect_value(t, ds, query.Status.Ok)
		testing.expect_value(t, fault, query.Decode_Fault.None)
		testing.expect_value(t, query.text_of(dec), c[0])
		query.release(h, dec)
	}
	for bad in ([]string{"0", "O", "I", "l", "ZiCa0", "=="}) {
		_, fault, ds := query.decode_base(h, bad, .Base58)
		testing.expect_value(t, ds, query.Status.Ok)
		testing.expect_value(t, fault, query.Decode_Fault.Bad_Digit)
	}

	// UUID v4 / v7 host hooks.
	_, ok, st := query.uuid_v7(h, nil)
	testing.expect_value(t, st, query.Status.Ok)
	testing.expect(t, !ok)

	host := query.Embed_Host{
		now = proc(_: rawptr) -> f64 { return 1717238096.123 },
		random = proc(_: rawptr, b: []u8) {
			for &dst, i in b { dst = u8(i) }
		},
	}
	u7, ok7, s7 := query.uuid_v7(h, &host)
	testing.expect(t, ok7)
	testing.expect_value(t, text_answer(&x, t, u7, s7), `"018fd35d-e0fb-7607-8809-0a0b0c0d0e0f"`)

	u7_ms, ok7m, s7m := query.uuid_v7(h, &host, 1717238096123, has_ms = true)
	testing.expect(t, ok7m)
	testing.expect_value(t, text_answer(&x, t, u7_ms, s7m), `"018fd35d-e0fb-7607-8809-0a0b0c0d0e0f"`)

	u4, ok4, s4 := query.uuid_v4(h, &host)
	testing.expect(t, ok4)
	testing.expect_value(t, text_answer(&x, t, u4, s4), `"00010203-0405-4607-8809-0a0b0c0d0e0f"`)

	// Out-of-range ms fails cleanly.
	_, ok_bad, s_bad := query.uuid_v7(h, &host, -1, has_ms = true)
	testing.expect(t, ok_bad)
	testing.expect_value(t, s_bad, query.Status.Error)
	query.clear_error(h)
}
