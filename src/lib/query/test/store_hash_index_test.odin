package query_test

import "core:encoding/endian"
import "core:hash"
import "core:math"
import "core:testing"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:testkit/util"

@(test)
store_hash_segment_encode_decode_crc_and_truncation :: proc(t: ^testing.T) {
	util.deadline(t)

	// 1. Empty segment round-trip.
	{
		b: query.Store_Hash_Builder
		query.store_hash_builder_init(&b, query.store_hash_default_seed(1), false, context.allocator)
		defer query.store_hash_builder_destroy(&b)

		seg, ferr := query.store_hash_builder_finish(&b, context.allocator)
		testing.expect_value(t, ferr, query.Store_Hash_Index_Error.None)
		defer query.destroy_store_hash_segment(&seg)

		enc, eerr := query.encode_store_hash_segment(&seg, context.allocator)
		testing.expect_value(t, eerr, query.Store_Hash_Index_Error.None)
		defer delete(enc)

		dec, derr := query.decode_store_hash_segment(enc, context.allocator)
		testing.expect_value(t, derr, query.Store_Hash_Index_Error.None)
		defer query.destroy_store_hash_segment(&dec)
		testing.expect_value(t, len(dec.entries), 0)
		testing.expect_value(t, len(dec.postings), 0)
	}

	// 2. Populated segment round-trip + CRC corruption + truncation at EVERY byte offset.
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)

	b: query.Store_Hash_Builder
	seed := query.store_hash_default_seed(7)
	query.store_hash_builder_init(&b, seed, false, context.allocator)
	defer query.store_hash_builder_destroy(&b)

	testing.expect_value(t, query.store_hash_builder_add_value(&b, &h, query.int_value(42), {file_id = 1, record_ref = 0}), query.Store_Hash_Index_Error.None)
	testing.expect_value(t, query.store_hash_builder_add_value(&b, &h, query.double_value(42.0), {file_id = 1, record_ref = 3}), query.Store_Hash_Index_Error.None)
	testing.expect_value(t, query.store_hash_builder_add_value(&b, &h, query.text_borrowed("alice"), {file_id = 1, record_ref = 1}), query.Store_Hash_Index_Error.None)
	testing.expect_value(t, query.store_hash_builder_add_value(&b, &h, query.TRUE, {file_id = 1, record_ref = 2}), query.Store_Hash_Index_Error.None)
	testing.expect_value(t, query.store_hash_builder_add_value(&b, &h, query.NULL, {file_id = 1, record_ref = 4}), query.Store_Hash_Index_Error.None)

	seg, ferr := query.store_hash_builder_finish(&b, context.allocator)
	testing.expect_value(t, ferr, query.Store_Hash_Index_Error.None)
	defer query.destroy_store_hash_segment(&seg)

	enc, eerr := query.encode_store_hash_segment(&seg, context.allocator)
	testing.expect_value(t, eerr, query.Store_Hash_Index_Error.None)
	defer delete(enc)

	dec, derr := query.decode_store_hash_segment(enc, context.allocator)
	testing.expect_value(t, derr, query.Store_Hash_Index_Error.None)
	defer query.destroy_store_hash_segment(&dec)
	testing.expect_value(t, dec.seed, seed)
	testing.expect_value(t, len(dec.entries), 4) // 42 and 42.0 coalesced into 1 canonical key
	testing.expect_value(t, len(dec.postings), 5)

	// Truncation at EVERY byte offset 0 ..< len(enc) must fail cleanly without OOB/crash.
	for n in 0 ..< len(enc) {
		_, terr := query.decode_store_hash_segment(enc[:n], context.allocator)
		testing.expectf(t, terr != .None, "truncation at byte %d should fail", n)
	}

	// Trailing bytes must fail.
	extra := make([]u8, len(enc) + 1)
	defer delete(extra)
	copy(extra, enc)
	extra[len(enc)] = 0xAA
	_, xerr := query.decode_store_hash_segment(extra, context.allocator)
	testing.expect(t, xerr != .None)

	// CRC bit-flip corruption at header, middle, and CRC tail.
	for off in ([?]int{10, len(enc) / 2, len(enc) - 1}) {
		bad := make([]u8, len(enc))
		copy(bad, enc)
		bad[off] ~= 0x01
		_, cerr := query.decode_store_hash_segment(bad, context.allocator)
		delete(bad)
		testing.expect_value(t, cerr, query.Store_Hash_Index_Error.Bad_Checksum)
	}

	// Bad magic.
	bad_magic := make([]u8, len(enc))
	defer delete(bad_magic)
	copy(bad_magic, enc)
	bad_magic[0] = 'X'
	_, merr := query.decode_store_hash_segment(bad_magic, context.allocator)
	testing.expect_value(t, merr, query.Store_Hash_Index_Error.Bad_Magic)

	// Unsupported version (with valid CRC recomputed would hit Unsupported_Version; header version check runs after CRC or before - verify non-None).
	bad_ver := make([]u8, len(enc))
	defer delete(bad_ver)
	copy(bad_ver, enc)
	endian.put_u16(bad_ver[8:10], .Little, 99)
	_, verr := query.decode_store_hash_segment(bad_ver, context.allocator)
	testing.expect(t, verr != .None)
}

@(test)
store_hash_key_parity_and_collisions :: proc(t: ^testing.T) {
	util.deadline(t)

	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)

	t_utc, st1 := query.date_literal_value(&h, query.text_borrowed("2026-03-04T12:00:00Z"))
	testing.expect_value(t, st1, query.Status.Ok)
	defer query.release(&h, t_utc)
	t_off, st2 := query.date_literal_value(&h, query.text_borrowed("2026-03-04T14:00:00+02:00"))
	testing.expect_value(t, st2, query.Status.Ok)
	defer query.release(&h, t_off)
	plain_ts := query.text_borrowed("2026-03-04T12:00:00Z")

	nan_val := query.double_value(math.nan_f64())
	neg_zero := query.double_value(-0.0)

	b: query.Store_Hash_Builder
	query.store_hash_builder_init(&b, query.store_hash_default_seed(2), false, context.allocator)
	defer query.store_hash_builder_destroy(&b)

	testing.expect_value(t, query.store_hash_builder_add_value(&b, &h, query.int_value(42), {1, 10}), query.Store_Hash_Index_Error.None)
	testing.expect_value(t, query.store_hash_builder_add_value(&b, &h, query.double_value(42.0), {1, 11}), query.Store_Hash_Index_Error.None)
	testing.expect_value(t, query.store_hash_builder_add_value(&b, &h, neg_zero, {1, 12}), query.Store_Hash_Index_Error.None)
	testing.expect_value(t, query.store_hash_builder_add_value(&b, &h, t_utc, {1, 20}), query.Store_Hash_Index_Error.None)
	testing.expect_value(t, query.store_hash_builder_add_value(&b, &h, query.NULL, {1, 30}), query.Store_Hash_Index_Error.None)
	testing.expect_value(t, query.store_hash_builder_add_value(&b, &h, query.ABSENT, {1, 31}), query.Store_Hash_Index_Error.None)
	testing.expect_value(t, query.store_hash_builder_add_value(&b, &h, nan_val, {1, 32}), query.Store_Hash_Index_Error.None)

	seg, ferr := query.store_hash_builder_finish(&b, context.allocator)
	testing.expect_value(t, ferr, query.Store_Hash_Index_Error.None)
	defer query.destroy_store_hash_segment(&seg)

	hits: [dynamic]query.Store_Posting
	defer delete(hits)

	// 42 == 42.0
	clear(&hits)
	testing.expect_value(t, query.store_hash_segment_probe_value(&seg, &h, query.double_value(42.0), query.STORE_HASH_KEY_MODE, true, true, &hits), query.Status.Ok)
	testing.expect_value(t, len(hits), 2)
	testing.expect_value(t, hits[0].record_ref, u32(10))
	testing.expect_value(t, hits[1].record_ref, u32(11))

	// -0.0 == 0
	clear(&hits)
	testing.expect_value(t, query.store_hash_segment_probe_value(&seg, &h, query.int_value(0), query.STORE_HASH_KEY_MODE, true, true, &hits), query.Status.Ok)
	testing.expect_value(t, len(hits), 1)
	testing.expect_value(t, hits[0].record_ref, u32(12))

	// Temporal instant parity across UTC offsets (+02:00 matches Z).
	clear(&hits)
	testing.expect_value(t, query.store_hash_segment_probe_value(&seg, &h, t_off, query.STORE_HASH_KEY_MODE, true, true, &hits), query.Status.Ok)
	testing.expect_value(t, len(hits), 1)
	testing.expect_value(t, hits[0].record_ref, u32(20))

	// SQL cross-temporal parity: plain string "2026-03-04T12:00:00Z" matches temporal index entry when sql_cross_temporal=true,
	// while sq mode (sql_cross_temporal=false) does NOT equate plain string with temporal unless same tag.
	clear(&hits)
	testing.expect_value(t, query.store_hash_segment_probe_value(&seg, &h, plain_ts, {.Temporal}, true, true, &hits), query.Status.Ok)
	testing.expect_value(t, len(hits), 1)
	testing.expect_value(t, hits[0].record_ref, u32(20))

	// SQL mode (skip_null = true) skips NULL, ABSENT, and NaN.
	for v in ([3]query.Value{query.NULL, query.ABSENT, nan_val}) {
		clear(&hits)
		testing.expect_value(t, query.store_hash_segment_probe_value(&seg, &h, v, {.Temporal}, true, true, &hits), query.Status.Ok)
		testing.expect_value(t, len(hits), 0)
	}

	// sq mode (skip_null = false, STORE_HASH_KEY_MODE) matches NULL only with NULL, ABSENT only with ABSENT, NaN only with NaN.
	clear(&hits)
	testing.expect_value(t, query.store_hash_segment_probe_value(&seg, &h, query.NULL, query.STORE_HASH_KEY_MODE, false, false, &hits), query.Status.Ok)
	testing.expect_value(t, len(hits), 1)
	testing.expect_value(t, hits[0].record_ref, u32(30))

	clear(&hits)
	testing.expect_value(t, query.store_hash_segment_probe_value(&seg, &h, query.ABSENT, query.STORE_HASH_KEY_MODE, false, false, &hits), query.Status.Ok)
	testing.expect_value(t, len(hits), 1)
	testing.expect_value(t, hits[0].record_ref, u32(31))

	clear(&hits)
	testing.expect_value(t, query.store_hash_segment_probe_value(&seg, &h, nan_val, query.STORE_HASH_KEY_MODE, false, false, &hits), query.Status.Ok)
	testing.expect_value(t, len(hits), 1)
	testing.expect_value(t, hits[0].record_ref, u32(32))

	// Synthetic hash collision resolution: force two distinct canonical keys to share the exact same
	// 64-bit hash and bucket probe chain; verify exact canonical key check returns ONLY the matching key.
	{
		cb: query.Store_Hash_Builder
		cseed := query.store_hash_default_seed(99)
		query.store_hash_builder_init(&cb, cseed, false, context.allocator)
		defer query.store_hash_builder_destroy(&cb)
		testing.expect_value(t, query.store_hash_builder_add_value(&cb, &h, query.text_borrowed("alpha"), {1, 1}), query.Store_Hash_Index_Error.None)
		testing.expect_value(t, query.store_hash_builder_add_value(&cb, &h, query.text_borrowed("beta"), {1, 2}), query.Store_Hash_Index_Error.None)

		cseg, cerr := query.store_hash_builder_finish(&cb, context.allocator)
		testing.expect_value(t, cerr, query.Store_Hash_Index_Error.None)
		defer query.destroy_store_hash_segment(&cseg)

		// Force entry[1] to collide with entry[0]'s exact hash & place them in consecutive slots of the same probe chain.
		shared_hash := cseg.entries[0].hash
		cseg.entries[1].hash = shared_hash
		for &bkt in cseg.buckets { bkt = 0 }
		mask := u64(len(cseg.buckets) - 1)
		slot0 := shared_hash & mask
		slot1 := (slot0 + 1) & mask
		cseg.buckets[slot0] = 1 // entry 0
		cseg.buckets[slot1] = 2 // entry 1 (collides with entry 0!)

		k0 := cseg.key_arena[cseg.entries[0].key_off : cseg.entries[0].key_off + cseg.entries[0].key_len]
		k1 := cseg.key_arena[cseg.entries[1].key_off : cseg.entries[1].key_off + cseg.entries[1].key_len]
		// Determine which entry holds "alpha" vs "beta" and put the colliding non-matching entry FIRST at slot0.
		want_ref := cseg.postings[cseg.entries[0].post_off].record_ref
		probe_s := "alpha" if want_ref == 1 else "beta"

		clear(&hits)
		testing.expect_value(t, query.store_hash_segment_probe_value(&cseg, &h, query.text_borrowed(probe_s), query.STORE_HASH_KEY_MODE, true, false, &hits), query.Status.Ok)
		testing.expect_value(t, len(hits), 1)
		testing.expect_value(t, hits[0].record_ref, want_ref)

		// Put entry 1 FIRST at slot0 (same hash as entry 0!) and entry 0 at slot1 -> probing `probe_s` MUST reject
		// entry 1 by canonical byte comparison and find entry 0 at slot1.
		cseg.buckets[slot0] = 2
		cseg.buckets[slot1] = 1
		clear(&hits)
		testing.expect_value(t, query.store_hash_segment_probe_value(&cseg, &h, query.text_borrowed(probe_s), query.STORE_HASH_KEY_MODE, true, false, &hits), query.Status.Ok)
		testing.expect_value(t, len(hits), 1)
		testing.expect_value(t, hits[0].record_ref, want_ref)
		testing.expect(t, string(k0) != string(k1))
	}

	// Wide integral literal `1.00000000000000000000` canonicalizes to Int64(1) and matches `1`.
	{
		wide_src := "1.00000000000000000000"
		wide_nodes := [1]tape.Node{{kind = .Number, lo = 0, n = u32(len(wide_src)), spelling = tape.NUMBER_POINT}}
		wide_fmt := tape.Format{
			number = proc "contextless" (src: []u8, tok: tape.Token) -> spell.Number {
				sn, _ := spell.number_loose(src, tok.lo, u64(tok.n))
				return sn
			},
		}
		wide_doc := tape.Document{src = transmute([]u8)wide_src, nodes = wide_nodes[:], format = &wide_fmt}
		wide_v, wst := query.document_value(&h, wide_doc, owned = false)
		testing.expect_value(t, wst, query.Status.Ok)
		defer query.release(&h, wide_v)

		wb: query.Store_Hash_Builder
		query.store_hash_builder_init(&wb, query.store_hash_default_seed(77), false, context.allocator)
		defer query.store_hash_builder_destroy(&wb)
		testing.expect_value(t, query.store_hash_builder_add_value(&wb, &h, wide_v, {1, 55}), query.Store_Hash_Index_Error.None)

		wseg, werr := query.store_hash_builder_finish(&wb, context.allocator)
		testing.expect_value(t, werr, query.Store_Hash_Index_Error.None)
		defer query.destroy_store_hash_segment(&wseg)

		clear(&hits)
		testing.expect_value(t, query.store_hash_segment_probe_value(&wseg, &h, query.int_value(1), query.STORE_HASH_KEY_MODE, true, true, &hits), query.Status.Ok)
		testing.expect_value(t, len(hits), 1)
		testing.expect_value(t, hits[0].record_ref, u32(55))
	}
}

@(test)
store_hash_segment_untrusted_decode_guards :: proc(t: ^testing.T) {
	util.deadline(t)

	re_crc :: proc(buf: []u8) {
		c := hash.crc32(buf[:len(buf) - 4])
		endian.put_u32(buf[len(buf) - 4:], .Little, c)
	}

	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)

	t_utc, st1 := query.date_literal_value(&h, query.text_borrowed("2026-03-04T12:00:00Z"))
	testing.expect_value(t, st1, query.Status.Ok)
	defer query.release(&h, t_utc)

	b: query.Store_Hash_Builder
	query.store_hash_builder_init(&b, query.store_hash_default_seed(11), false, context.allocator)
	defer query.store_hash_builder_destroy(&b)
	testing.expect_value(t, query.store_hash_builder_add_value(&b, &h, t_utc, {1, 10}), query.Store_Hash_Index_Error.None)
	testing.expect_value(t, query.store_hash_builder_add_value(&b, &h, t_utc, {1, 20}), query.Store_Hash_Index_Error.None)
	testing.expect_value(t, query.store_hash_builder_add_value(&b, &h, query.double_value(1.5), {1, 30}), query.Store_Hash_Index_Error.None)

	seg, ferr := query.store_hash_builder_finish(&b, context.allocator)
	testing.expect_value(t, ferr, query.Store_Hash_Index_Error.None)
	defer query.destroy_store_hash_segment(&seg)

	enc, eerr := query.encode_store_hash_segment(&seg, context.allocator)
	testing.expect_value(t, eerr, query.Store_Hash_Index_Error.None)
	defer delete(enc)

	// 1. Clearing HAS_TEMPORAL flag while temporal key exists -> Bad_Data.
	{
		bad := make([]u8, len(enc)); defer delete(bad)
		copy(bad, enc)
		endian.put_u16(bad[10:12], .Little, 0)
		re_crc(bad)
		_, derr := query.decode_store_hash_segment(bad, context.allocator)
		testing.expect_value(t, derr, query.Store_Hash_Index_Error.Bad_Data)
	}

	// 2. Setting unique=1 when a non-null key has 2 postings -> Bad_Data.
	{
		bad := make([]u8, len(enc)); defer delete(bad)
		copy(bad, enc)
		bad[21] = 1
		re_crc(bad)
		_, derr := query.decode_store_hash_segment(bad, context.allocator)
		testing.expect_value(t, derr, query.Store_Hash_Index_Error.Bad_Data)
	}

	// 3. Tampering entry hash -> Bad_Data.
	{
		bad := make([]u8, len(enc)); defer delete(bad)
		copy(bad, enc)
		entry0_off := 40 + len(seg.buckets) * 4
		bad[entry0_off] ~= 0x01
		re_crc(bad)
		_, derr := query.decode_store_hash_segment(bad, context.allocator)
		testing.expect_value(t, derr, query.Store_Hash_Index_Error.Bad_Data)
	}

	// 4. Setting post_len == 0 -> Bad_Data.
	{
		bad := make([]u8, len(enc)); defer delete(bad)
		copy(bad, enc)
		entry0_off := 40 + len(seg.buckets) * 4
		endian.put_u32(bad[entry0_off + 20 : entry0_off + 24], .Little, 0)
		re_crc(bad)
		_, derr := query.decode_store_hash_segment(bad, context.allocator)
		testing.expect_value(t, derr, query.Store_Hash_Index_Error.Bad_Data)
	}

	// 5. Unsorted/duplicate postings within an entry -> Bad_Data.
	{
		bad := make([]u8, len(enc)); defer delete(bad)
		copy(bad, enc)
		post_base := 40 + len(seg.buckets) * 4 + len(seg.entries) * 24
		// Find the entry with 2 postings and duplicate its first posting over its second.
		for e in seg.entries {
			if e.post_len == 2 {
				p0 := post_base + int(e.post_off) * 8
				copy(bad[p0 + 8 : p0 + 16], bad[p0 : p0 + 8])
				break
			}
		}
		re_crc(bad)
		_, derr := query.decode_store_hash_segment(bad, context.allocator)
		testing.expect_value(t, derr, query.Store_Hash_Index_Error.Bad_Data)
	}

	// 6. Non-canonical F64 (integral 2.0) and Str_Temporal nsec >= 1e9 -> Bad_Data.
	{
		bad_f := make([]u8, len(enc)); defer delete(bad_f)
		copy(bad_f, enc)
		arena_base := 40 + len(seg.buckets) * 4 + len(seg.entries) * 24 + len(seg.postings) * 8
		for e in seg.entries {
			koff := arena_base + int(e.key_off)
			if bad_f[koff] == u8(query.Store_Key_Tag.F64) {
				endian.put_u64(bad_f[koff + 1 : koff + 9], .Little, transmute(u64)f64(2.0))
				break
			}
		}
		re_crc(bad_f)
		_, derr := query.decode_store_hash_segment(bad_f, context.allocator)
		testing.expect_value(t, derr, query.Store_Hash_Index_Error.Bad_Data)
	}
	{
		bad_ns := make([]u8, len(enc)); defer delete(bad_ns)
		copy(bad_ns, enc)
		arena_base := 40 + len(seg.buckets) * 4 + len(seg.entries) * 24 + len(seg.postings) * 8
		for e in seg.entries {
			koff := arena_base + int(e.key_off)
			if bad_ns[koff] == u8(query.Store_Key_Tag.Str_Temporal) {
				endian.put_u32(bad_ns[koff + 10 : koff + 14], .Little, 1_000_000_000)
				break
			}
		}
		re_crc(bad_ns)
		_, derr := query.decode_store_hash_segment(bad_ns, context.allocator)
		testing.expect_value(t, derr, query.Store_Hash_Index_Error.Bad_Data)
	}
}

@(test)
store_hash_layered_deltas_tombstones_and_merge :: proc(t: ^testing.T) {
	util.deadline(t)

	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)

	seed := query.store_hash_default_seed(5)

	// Base segment contains postings for file 1 (gen 1), file 2 (gen 1), and file 3 (gen 1).
	b0: query.Store_Hash_Builder
	query.store_hash_builder_init(&b0, seed, false, context.allocator)
	defer query.store_hash_builder_destroy(&b0)
	_ = query.store_hash_builder_add_value(&b0, &h, query.int_value(10), {file_id = 1, record_ref = 0})
	_ = query.store_hash_builder_add_value(&b0, &h, query.int_value(10), {file_id = 2, record_ref = 5})
	_ = query.store_hash_builder_add_value(&b0, &h, query.int_value(10), {file_id = 3, record_ref = 9})
	base_seg, berr0 := query.store_hash_builder_finish(&b0, context.allocator)
	testing.expect_value(t, berr0, query.Store_Hash_Index_Error.None)
	defer query.destroy_store_hash_segment(&base_seg)

	// Delta replacing file 1 at gen 2: key 10 now points to record_ref 77 instead of 0.
	bd: query.Store_Hash_Builder
	query.store_hash_builder_init(&bd, seed, false, context.allocator)
	defer query.store_hash_builder_destroy(&bd)
	_ = query.store_hash_builder_add_value(&bd, &h, query.int_value(10), {file_id = 1, record_ref = 77})
	delta_seg, berrd := query.store_hash_builder_finish(&bd, context.allocator)
	testing.expect_value(t, berrd, query.Store_Hash_Index_Error.None)
	defer query.destroy_store_hash_segment(&delta_seg)

	// Deltas: tombstone file 1 gen 1, add file 1 gen 2, tombstone file 2 gen 1.
	// Active files: file 1 @ gen 2, file 2 @ gen 1 (tombstoned!), file 3 is NOT active (deleted).
	deltas := [?]query.Store_Loaded_Delta{
		{meta = {seg_gen = 2, file_id = 1, file_gen = 1, tombstone = true}, seg = nil},
		{meta = {seg_gen = 3, file_id = 1, file_gen = 2, tombstone = false}, seg = &delta_seg},
		{meta = {seg_gen = 4, file_id = 2, file_gen = 1, tombstone = true}, seg = nil},
	}
	active := [?]query.Store_Active_File{
		{file_id = 1, file_gen = 2},
		{file_id = 2, file_gen = 1},
	}

	hits: [dynamic]query.Store_Posting
	defer delete(hits)
	st := query.store_hash_probe_layered(&base_seg, deltas[:], active[:], &h, query.int_value(10), query.STORE_HASH_KEY_MODE, true, true, &hits)
	testing.expect_value(t, st, query.Status.Ok)
	testing.expect_value(t, len(hits), 1)
	testing.expect_value(t, hits[0], query.Store_Posting{file_id = 1, record_ref = 77})

	// Merge base + deltas into a single clean base segment and verify identical probe results.
	merged, merr := query.store_hash_merge_segments(&base_seg, deltas[:], active[:], seed, false, context.allocator)
	testing.expect_value(t, merr, query.Store_Hash_Index_Error.None)
	defer query.destroy_store_hash_segment(&merged)
	testing.expect_value(t, len(merged.postings), 1)

	clear(&hits)
	st2 := query.store_hash_segment_probe_value(&merged, &h, query.int_value(10), query.STORE_HASH_KEY_MODE, true, true, &hits)
	testing.expect_value(t, st2, query.Status.Ok)
	testing.expect_value(t, len(hits), 1)
	testing.expect_value(t, hits[0], query.Store_Posting{file_id = 1, record_ref = 77})
}

@(test)
store_hash_unique_and_json_pointer_extraction :: proc(t: ^testing.T) {
	util.deadline(t)

	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)

	// 1. Unique constraint: refuses duplicate non-null (including 42 then 42.0), allows multiple NULL & ABSENT,
	//    and refuses non-scalar keys (object/array).
	ub: query.Store_Hash_Builder
	query.store_hash_builder_init(&ub, query.store_hash_default_seed(3), true, context.allocator)
	defer query.store_hash_builder_destroy(&ub)

	testing.expect_value(t, query.store_hash_builder_add_value(&ub, &h, query.int_value(42), {1, 0}), query.Store_Hash_Index_Error.None)
	testing.expect_value(t, query.store_hash_builder_add_value(&ub, &h, query.double_value(42.0), {1, 1}), query.Store_Hash_Index_Error.Unique_Violation)
	testing.expect_value(t, query.store_hash_builder_add_value(&ub, &h, query.NULL, {1, 2}), query.Store_Hash_Index_Error.None)
	testing.expect_value(t, query.store_hash_builder_add_value(&ub, &h, query.NULL, {1, 3}), query.Store_Hash_Index_Error.None)
	testing.expect_value(t, query.store_hash_builder_add_value(&ub, &h, query.ABSENT, {1, 4}), query.Store_Hash_Index_Error.None)
	testing.expect_value(t, query.store_hash_builder_add_value(&ub, &h, query.ABSENT, {1, 5}), query.Store_Hash_Index_Error.None)

	empty_arr, _ := query.make_array(&h, 0)
	defer query.release(&h, empty_arr)
	testing.expect_value(t, query.store_hash_builder_add_value(&ub, &h, empty_arr, {1, 6}), query.Store_Hash_Index_Error.Non_Scalar_Key)

	// 2. Plain column and RFC 6901 JSON Pointer extraction.
	kp_bad1, err_bad1 := query.store_parse_key_path("", context.allocator)
	defer query.store_key_path_destroy(&kp_bad1)
	testing.expect_value(t, err_bad1, query.Store_Hash_Index_Error.Bad_Path)

	kp_bad2, err_bad2 := query.store_parse_key_path("/bad~2escape", context.allocator)
	defer query.store_key_path_destroy(&kp_bad2)
	testing.expect_value(t, err_bad2, query.Store_Hash_Index_Error.Bad_Path)

	// Build nested object: {"user_id": 7, "meta": {"owner": "ops"}, "items": [{"id": 99}], "a/b": "slashed"}
	meta, _ := query.make_object(&h, 1)
	_ = query.object_put_fresh(&h, &meta, query.text_borrowed("owner"), query.text_borrowed("ops"))
	item0, _ := query.make_object(&h, 1)
	_ = query.object_put_fresh(&h, &item0, query.text_borrowed("id"), query.int_value(99))
	items, _ := query.make_array(&h, 1)
	_ = query.append_owned(&h, &items, item0)
	rec, _ := query.make_object(&h, 4)
	_ = query.object_put_fresh(&h, &rec, query.text_borrowed("user_id"), query.int_value(7))
	_ = query.object_put_fresh(&h, &rec, query.text_borrowed("meta"), meta)
	_ = query.object_put_fresh(&h, &rec, query.text_borrowed("items"), items)
	_ = query.object_put_fresh(&h, &rec, query.text_borrowed("a/b"), query.text_borrowed("slashed"))
	defer query.release(&h, rec)

	check_path :: proc(t: ^testing.T, h: ^query.Heap, rec: query.Value, expr: string, want: query.Value) {
		kp, perr := query.store_parse_key_path(expr, context.allocator)
		testing.expect_value(t, perr, query.Store_Hash_Index_Error.None)
		defer query.store_key_path_destroy(&kp)
		got, st := query.store_extract_key_value(h, rec, &kp)
		testing.expect_value(t, st, query.Status.Ok)
		defer query.release(h, got)
		eq, est := query.equal_with(h, got, want, query.STORE_HASH_KEY_MODE)
		testing.expect_value(t, est, query.Status.Ok)
		testing.expectf(t, eq, "key path %q mismatch", expr)
	}

	check_path(t, &h, rec, "user_id", query.int_value(7))
	check_path(t, &h, rec, "/meta/owner", query.text_borrowed("ops"))
	check_path(t, &h, rec, "/items/0/id", query.int_value(99))
	check_path(t, &h, rec, "/a~1b", query.text_borrowed("slashed"))
	check_path(t, &h, rec, "/missing/leaf", query.ABSENT)
}
