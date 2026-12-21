package query_test

import "core:math"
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

	// C8: pct_change exact past 2^53 and Big.
	p53 := read_text(t, h, `[9007199254740992,9007199254740993]`)
	defer query.release(h, p53)
	pv, ps := query.pct_change(h, p53)
	testing.expect_value(t, ps, query.Status.Ok)
	defer query.release(h, pv)
	p0, _ := query.element(h, pv, 0)
	defer query.release(h, p0)
	testing.expect(t, query.as_f64(p0) > 0)

	// C9: cummin ignores stale non-memory error on h.
	_ = query.raise_text(h, "stale")
	cmv, cms := query.cummin(h, mixed)
	testing.expect_value(t, cms, query.Status.Ok)
	query.release(h, cmv)
	query.clear_error(h)

	// C10: moving_avg_emit refuses zero-initialized width < 1.
	zst: query.Moving_Avg_State
	_, zs := query.moving_avg_emit(h, &zst)
	testing.expect_value(t, zs, query.Status.Error)
	query.clear_error(h)

	// C11: moving_avg ticks on width == 1 and during initial fill.
	ticks := 0
	stop_cb :: proc(d: rawptr) -> bool { (^int)(d)^ += 1; return false }
	_, ts1 := query.moving_avg(h, nums, 1, stop_cb, &ticks)
	testing.expect(t, ts1 == .Error && ticks == 1)
	ticks = 0
	_, ts2 := query.moving_avg(h, nums, 3, stop_cb, &ticks)
	testing.expect(t, ts2 == .Error && ticks == 1)

	// C13: Big leaving non-Big sum triggers recompute.
	bm := read_text(t, h, `[100000000000000000000,1.5,1]`)
	defer query.release(h, bm)
	bmv, bms := query.moving_avg(h, bm, 2)
	testing.expect_value(t, bms, query.Status.Ok)
	defer query.release(h, bmv)
	be1, _ := query.element(h, bmv, 1)
	defer query.release(h, be1)
	testing.expect_value(t, query.as_f64(be1), 1.25)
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

	bad := read_text(t, h, `["a\nb"]`)
	defer query.release(h, bad)
	_, bs := query.melt(h, bad, ids, query.text_borrowed("k"), query.text_borrowed("v"))
	testing.expect_value(t, bs, query.Status.Error)
	query.clear_error(h)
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

	u7_ms, ok7m, s7m := query.uuid_v7(h, &host, 1717238096123)
	testing.expect(t, ok7m)
	testing.expect_value(t, text_answer(&x, t, u7_ms, s7m), `"018fd35d-e0fb-7607-8809-0a0b0c0d0e0f"`)

	u4, ok4, s4 := query.uuid_v4(h, &host)
	testing.expect(t, ok4)
	testing.expect_value(t, text_answer(&x, t, u4, s4), `"00010203-0405-4607-8809-0a0b0c0d0e0f"`)

	// Out-of-range ms fails cleanly.
	_, ok_bad, s_bad := query.uuid_v7(h, &host, -1)
	testing.expect(t, ok_bad)
	testing.expect_value(t, s_bad, query.Status.Error)
	query.clear_error(h)

	for bad_val in ([]f64{math.nan_f64(), math.inf_f64(1), -1.0}) {
		bad_now := bad_val
		bad_host := query.Embed_Host{
			data = &bad_now,
			now = proc(d: rawptr) -> f64 { return (^f64)(d)^ },
			random = host.random,
		}
		_, ok_n, s_n := query.uuid_v7(h, &bad_host)
		testing.expect(t, ok_n && s_n == .Error && h.err.kind == .Range)
		query.clear_error(h)
	}
}

@(test)
digests_and_hmac_vectors :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	for tc in ([]struct { input: string, kind: query.Digest, want: string }{
		{"abc", .Sha256, `"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"`},
		{"abc", .Sha1, `"a9993e364706816aba3e25717850c26c9cd0d89d"`},
		{"abc", .Md5, `"900150983cd24fb0d6963f7d28e17f72"`},
		{"", .Sha512, `"cf83e1357eefb8bdf1542850d66d8007d620e4050b5715dc83f4a921d36ce9ce47d0d13c5d85f2b0ff8318d2877eec2f63b931bd47417a81a538327af927da3e"`},
		{"abc", .Sha512, `"ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f"`},
	}) {
		v, s := query.digest_hex(h, tc.input, tc.kind)
		testing.expect_value(t, text_answer(&x, t, v, s), tc.want)
	}
	long_key: [131]u8
	for &b in long_key { b = 0xaa }
	for tc in ([]struct { msg, key: string, kind: query.Digest, want: string }{
		{"what do ya want for nothing?", "Jefe", .Sha256, `"5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843"`},
		{"what do ya want for nothing?", "Jefe", .Sha512, `"164b7a7bfcf819e2e395fbe73b56e0a387bd64222e831fd610270cd7ea2505549758bf75c05a994a6d034f65f8f0e6fdcaeab1a34d4a6b4b636e070a38bce737"`},
		{"Test Using Larger Than Block-Size Key - Hash Key First", string(long_key[:]), .Sha256, `"60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54"`},
	}) {
		v, s := query.hmac_hex(h, tc.msg, tc.key, tc.kind)
		testing.expect_value(t, text_answer(&x, t, v, s), tc.want)
	}
	testing.expect_value(t, query.crc32("123456789"), 3421780262)
	for kind in ([]query.Digest{.Md5, .Sha1}) {
		_, refused := query.hmac_hex(h, "data", "key", kind)
		testing.expect_value(t, refused, query.Status.Error)
		testing.expect_value(t, h.err.kind, query.Error_Kind.Types)
		query.clear_error(h)
	}
}
