package query_test

import "base:intrinsics"
import "core:hash"
import "core:strings"
import "core:testing"
import "core:unicode/utf8"
import "stury:formats/dsv"
import "stury:formats/json"
import "stury:lib/base/kernel"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:testkit"

@(private = "file")
recompute_trigram_crc :: proc(buf: []u8) {
	if len(buf) < 4 { return }
	crc := hash.crc32(buf[:len(buf) - 4])
	intrinsics.unaligned_store((^u32le)(raw_data(buf)[len(buf) - 4:]), u32le(crc))
}

@(test)
store_trigram_extraction_utf8_and_prefix_cap :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Short strings (< 3 runes) produce zero trigrams.
	g0, e0 := query.store_extract_trigrams("", context.allocator)
	testing.expect_value(t, e0, query.Store_Trigram_Error.None)
	testing.expect_value(t, len(g0), 0)

	g2, e2 := query.store_extract_trigrams("東京", context.allocator)
	testing.expect_value(t, e2, query.Store_Trigram_Error.None)
	testing.expect_value(t, len(g2), 0)

	// ASCII + case folding + deduplication ("aaa" repeats).
	ga, ea := query.store_extract_trigrams("AAAa", context.allocator)
	testing.expect_value(t, ea, query.Store_Trigram_Error.None)
	defer delete(ga)
	testing.expect_value(t, len(ga), 1)
	testing.expect_value(t, ga[0], query.store_trigram_pack('a', 'a', 'a'))

	// UTF-8 accents fold identically.
	gu1, eu1 := query.store_extract_trigrams("CAFÉ", context.allocator)
	gu2, eu2 := query.store_extract_trigrams("café", context.allocator)
	testing.expect_value(t, eu1, query.Store_Trigram_Error.None)
	testing.expect_value(t, eu2, query.Store_Trigram_Error.None)
	defer delete(gu1)
	defer delete(gu2)
	testing.expect_value(t, len(gu1), 2) // "caf", "afé"
	testing.expect_value(t, len(gu2), 2)
	testing.expect_value(t, gu1[0], gu2[0])
	testing.expect_value(t, gu1[1], gu2[1])

	// CJK 3-grams.
	gcjk, ecjk := query.store_extract_trigrams("東京タワー", context.allocator)
	testing.expect_value(t, ecjk, query.Store_Trigram_Error.None)
	defer delete(gcjk)
	testing.expect_value(t, len(gcjk), 3) // 東京タ, 京タワ, タワー

	// 512-byte UTF-8 rune-aligned cap: put a unique marker after byte 512 and verify it is excluded.
	sb := strings.builder_make(0, 600)
	defer strings.builder_destroy(&sb)
	for _ in 0 ..< 170 {
		strings.write_string(&sb, "日") // 3 bytes each -> 510 bytes
	}
	strings.write_string(&sb, "本") // straddles 510..513 -> must stop cleanly before 513!
	strings.write_string(&sb, "xyz")
	gcap, ecap := query.store_extract_trigrams(strings.to_string(sb), context.allocator)
	testing.expect_value(t, ecap, query.Store_Trigram_Error.None)
	defer delete(gcap)
	xyz_gram := query.store_trigram_pack('x', 'y', 'z')
	hon_gram := query.store_trigram_pack('日', '日', '本')
	for g in gcap {
		testing.expect(t, g != xyz_gram, "trigram past 512 B cap must not be indexed")
		testing.expect(t, g != hon_gram, "rune crossing 512 B boundary must not be indexed")
	}
}

@(test)
store_trigram_codec_roundtrip_corruption_and_bounds :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Empty segment round-trip.
	{
		eb: query.Store_Trigram_Builder
		query.store_trigram_builder_init(&eb, context.allocator)
		defer query.store_trigram_builder_destroy(&eb)
		eseg, ferr := query.store_trigram_builder_finish(&eb, context.allocator)
		testing.expect_value(t, ferr, query.Store_Trigram_Error.None)
		defer query.destroy_store_trigram_segment(&eseg)
		wire, eerr := query.encode_store_trigram_segment(&eseg, context.allocator)
		testing.expect_value(t, eerr, query.Store_Trigram_Error.None)
		defer delete(wire)
		dec, derr := query.decode_store_trigram_segment(wire, context.allocator)
		testing.expect_value(t, derr, query.Store_Trigram_Error.None)
		defer query.destroy_store_trigram_segment(&dec)
		testing.expect_value(t, len(dec.entries), 0)
		testing.expect_value(t, len(dec.postings), 0)
	}

	// 2. Multi-file, multi-record segment with key+value flag merging.
	b: query.Store_Trigram_Builder
	query.store_trigram_builder_init(&b, context.allocator)
	defer query.store_trigram_builder_destroy(&b)

	testing.expect_value(t, query.store_trigram_builder_add_string(&b, 1, 0, "timeout", {.Key}), query.Store_Trigram_Error.None)
	testing.expect_value(t, query.store_trigram_builder_add_string(&b, 1, 0, "connection timeout", {.Value}), query.Store_Trigram_Error.None)
	testing.expect_value(t, query.store_trigram_builder_add_string(&b, 1, 150, "auth-service", {.Value}), query.Store_Trigram_Error.None)
	testing.expect_value(t, query.store_trigram_builder_add_string(&b, 7, 300, "timeout_ms", {.Key}), query.Store_Trigram_Error.None)
	testing.expect_value(t, query.store_trigram_builder_add_string(&b, 200, 0, "東京タワー", {.Value}), query.Store_Trigram_Error.None)

	seg, ferr := query.store_trigram_builder_finish(&b, context.allocator)
	testing.expect_value(t, ferr, query.Store_Trigram_Error.None)
	defer query.destroy_store_trigram_segment(&seg)

	// Verify per-(file_id, record_ref) dedup merged .Key | .Value for (1, 0) on "tim".
	tim_ps := query.store_trigram_segment_lookup(&seg, query.store_trigram_pack('t', 'i', 'm'))
	testing.expect_value(t, len(tim_ps), 2)
	testing.expect_value(t, tim_ps[0].file_id, u32(1))
	testing.expect_value(t, tim_ps[0].record_ref, u32(0))
	testing.expect_value(t, tim_ps[0].flags, query.Store_Trigram_Flags{.Key, .Value})
	testing.expect_value(t, tim_ps[1].file_id, u32(7))
	testing.expect_value(t, tim_ps[1].record_ref, u32(300))
	testing.expect_value(t, tim_ps[1].flags, query.Store_Trigram_Flags{.Key})

	wire, eerr := query.encode_store_trigram_segment(&seg, context.allocator)
	testing.expect_value(t, eerr, query.Store_Trigram_Error.None)
	defer delete(wire)

	dec, derr := query.decode_store_trigram_segment(wire, context.allocator)
	testing.expect_value(t, derr, query.Store_Trigram_Error.None)
	defer query.destroy_store_trigram_segment(&dec)
	testing.expect_value(t, len(dec.entries), len(seg.entries))
	testing.expect_value(t, len(dec.postings), len(seg.postings))
	for i in 0 ..< len(seg.entries) {
		testing.expect_value(t, dec.entries[i], seg.entries[i])
	}
	for i in 0 ..< len(seg.postings) {
		testing.expect_value(t, dec.postings[i], seg.postings[i])
	}

	// 3. Truncation at EVERY byte offset must fail cleanly.
	for cut in 0 ..< len(wire) {
		_, terr := query.decode_store_trigram_segment(wire[:cut], context.allocator)
		testing.expectf(t, terr != .None, "truncation at offset %d unexpectedly succeeded", cut)
	}

	// 4. Single-bit flip at every byte offset must fail CRC (or magic).
	corrupt := make([]u8, len(wire))
	defer delete(corrupt)
	for i in 0 ..< len(wire) {
		copy(corrupt, wire)
		corrupt[i] ~= 0x01
		_, cerr := query.decode_store_trigram_segment(corrupt, context.allocator)
		if i < 8 {
			testing.expect_value(t, cerr, query.Store_Trigram_Error.Bad_Magic)
		} else {
			testing.expect_value(t, cerr, query.Store_Trigram_Error.Bad_Checksum)
		}
	}

	// 5. Trailing byte with valid CRC -> Trailing_Bytes.
	with_extra := make([]u8, len(wire) + 1)
	defer delete(with_extra)
	copy(with_extra, wire[:len(wire) - 4])
	with_extra[len(wire) - 4] = 0xAA
	recompute_trigram_crc(with_extra)
	_, tr_err := query.decode_store_trigram_segment(with_extra, context.allocator)
	testing.expect_value(t, tr_err, query.Store_Trigram_Error.Trailing_Bytes)

	// 6. Untrusted header with huge entry_count (valid CRC) -> rejected BEFORE allocation.
	bad_hdr := make([]u8, len(wire))
	defer delete(bad_hdr)
	copy(bad_hdr, wire)
	intrinsics.unaligned_store((^u32le)(&bad_hdr[12]), u32le(9_999_999))
	recompute_trigram_crc(bad_hdr)
	_, bh_err := query.decode_store_trigram_segment(bad_hdr, context.allocator)
	testing.expect_value(t, bh_err, query.Store_Trigram_Error.Bad_Data)

	// 7. Unsupported version (valid CRC).
	copy(bad_hdr, wire)
	intrinsics.unaligned_store((^u16le)(&bad_hdr[8]), u16le(99))
	recompute_trigram_crc(bad_hdr)
	_, ver_err := query.decode_store_trigram_segment(bad_hdr, context.allocator)
	testing.expect_value(t, ver_err, query.Store_Trigram_Error.Unsupported_Version)

	// 8. Non-zero reserved header bytes (valid CRC).
	copy(bad_hdr, wire)
	intrinsics.unaligned_store((^u16le)(&bad_hdr[10]), u16le(1))
	recompute_trigram_crc(bad_hdr)
	_, res_err := query.decode_store_trigram_segment(bad_hdr, context.allocator)
	testing.expect_value(t, res_err, query.Store_Trigram_Error.Bad_Data)

	// 9. Invalid Unicode surrogate in gram table (valid CRC).
	copy(bad_hdr, wire)
	bad_gram := (u64(0xD800) << 42) | (u64('a') << 21) | u64('b')
	intrinsics.unaligned_store((^u64le)(&bad_hdr[24]), u64le(bad_gram))
	recompute_trigram_crc(bad_hdr)
	_, ug_err := query.decode_store_trigram_segment(bad_hdr, context.allocator)
	testing.expect_value(t, ug_err, query.Store_Trigram_Error.Bad_Data)
}

@(test)
store_trigram_document_indexing_layered_probe_and_merge :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Build base segment from a JSON doc (file 1) and a tabular CSV doc (file 2).
	jdoc, jerr := json.build(transmute([]u8)string(`{"auth_service":{"timeout_ms":"30s","note":"upstream timeout error"}}`), .Json, {}, context.allocator)
	testing.expect(t, jerr == nil)
	defer tape.destroy_document(&jdoc)

	cdoc, cerr := dsv.build(transmute([]u8)string("id,service,status\n1,billing,healthy\n2,gateway,timeout\n"), .Csv, {}, context.allocator)
	testing.expect(t, cerr == nil)
	defer tape.destroy_document(&cdoc)

	bb: query.Store_Trigram_Builder
	query.store_trigram_builder_init(&bb, context.allocator)
	defer query.store_trigram_builder_destroy(&bb)
	testing.expect_value(t, query.store_trigram_builder_index_document(&bb, &jdoc, 1, .Single_Doc), query.Store_Trigram_Error.None)
	testing.expect_value(t, query.store_trigram_builder_index_document(&bb, &cdoc, 2, .Tabular_Rows), query.Store_Trigram_Error.None)

	base_seg, bferr := query.store_trigram_builder_finish(&bb, context.allocator)
	testing.expect_value(t, bferr, query.Store_Trigram_Error.None)
	defer query.destroy_store_trigram_segment(&base_seg)

	// Replace file 2 (gen 2) with updated CSV via delta, and add file 3, and tombstone file 1!
	cdoc2, cerr2 := dsv.build(transmute([]u8)string("id,service,status\n1,billing,timeout\n2,gateway,ok\n"), .Csv, {}, context.allocator)
	testing.expect(t, cerr2 == nil)
	defer tape.destroy_document(&cdoc2)

	db2: query.Store_Trigram_Builder
	query.store_trigram_builder_init(&db2, context.allocator)
	defer query.store_trigram_builder_destroy(&db2)
	testing.expect_value(t, query.store_trigram_builder_index_document(&db2, &cdoc2, 2, .Tabular_Rows), query.Store_Trigram_Error.None)
	delta2, d2err := query.store_trigram_builder_finish(&db2, context.allocator)
	testing.expect_value(t, d2err, query.Store_Trigram_Error.None)
	defer query.destroy_store_trigram_segment(&delta2)

	deltas := [?]query.Store_Trigram_Loaded_Delta{
		{meta = {file_id = 1, file_gen = 1, tombstone = true}, seg = nil},
		{meta = {file_id = 2, file_gen = 1, tombstone = true}, seg = nil},
		{meta = {seg_gen = 2, file_id = 2, file_gen = 2, tombstone = false}, seg = &delta2},
	}
	active := [?]query.Store_Active_File{
		{file_id = 2, file_gen = 2},
	}

	// Probe for "timeout" in values only -> must hit ONLY (file 2, row 0), NOT tombstoned file 1 or old row 1!
	cands_val, perr1 := query.store_trigram_probe_layered(&base_seg, deltas[:], active[:], "timeout", {.Value}, 16, context.allocator)
	testing.expect_value(t, perr1, query.Store_Trigram_Error.None)
	defer delete(cands_val)
	testing.expect_value(t, len(cands_val), 1)
	testing.expect_value(t, cands_val[0].file_id, u32(2))
	testing.expect_value(t, cands_val[0].record_ref, u32(0))

	// Probe for "timeout" in keys only -> 0 hits (keys in CSV are id, service, status).
	cands_key, perr2 := query.store_trigram_probe_layered(&base_seg, deltas[:], active[:], "timeout", {.Key}, 16, context.allocator)
	testing.expect_value(t, perr2, query.Store_Trigram_Error.None)
	defer delete(cands_key)
	testing.expect_value(t, len(cands_key), 0)

	// Probe for "service" in keys only -> hits both rows of file 2.
	cands_srv, perr3 := query.store_trigram_probe_layered(&base_seg, deltas[:], active[:], "service", {.Key}, 16, context.allocator)
	testing.expect_value(t, perr3, query.Store_Trigram_Error.None)
	defer delete(cands_srv)
	testing.expect_value(t, len(cands_srv), 2)

	// Merge into fresh base segment -> tombstoned file 1 and old file 2 row 1 are permanently dropped!
	merged, merr := query.store_trigram_merge_segments(&base_seg, deltas[:], active[:], context.allocator)
	testing.expect_value(t, merr, query.Store_Trigram_Error.None)
	defer query.destroy_store_trigram_segment(&merged)

	// Verify merged segment matches layered probe identically.
	cands_m, perr4 := query.store_trigram_probe_layered(&merged, nil, active[:], "timeout", {.Value}, 16, context.allocator)
	testing.expect_value(t, perr4, query.Store_Trigram_Error.None)
	defer delete(cands_m)
	testing.expect_value(t, len(cands_m), 1)
	testing.expect_value(t, cands_m[0].file_id, u32(2))
	testing.expect_value(t, cands_m[0].record_ref, u32(0))

	// "auth_service" from tombstoned file 1 must be completely gone from merged segment.
	testing.expect_value(t, len(query.store_trigram_segment_lookup(&merged, query.store_trigram_pack('a', 'u', 't'))), 0)
}

@(test)
store_fuzzy_scorer_ranking_utf8_long_strings_and_snippets :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Strict tier ordering: exact > whole-word substring > word prefix > mid-word substring > typo > subsequence.
	m_exact := query.store_fuzzy_score("timeout", "timeout")
	m_word_sub := query.store_fuzzy_score("timeout", "upstream timeout error")
	m_prefix := query.store_fuzzy_score("timeout", "timeouts_enabled")
	m_mid := query.store_fuzzy_score("timeout", "mytimeoutvalue")
	m_typo := query.store_fuzzy_score("timout", "connection timeout after 30s on upstream auth-service")
	m_subseq := query.store_fuzzy_score("tmt", "upstream timeout error")

	testing.expect(t, m_exact.matched && m_word_sub.matched && m_prefix.matched && m_mid.matched && m_typo.matched && m_subseq.matched)
	testing.expectf(t, m_exact.score > m_word_sub.score, "exact (%d) must beat whole-word substring (%d)", m_exact.score, m_word_sub.score)
	testing.expectf(t, m_word_sub.score > m_prefix.score, "whole-word substring (%d) must beat word prefix (%d)", m_word_sub.score, m_prefix.score)
	testing.expectf(t, m_prefix.score > m_mid.score, "word prefix (%d) must beat mid-word substring (%d)", m_prefix.score, m_mid.score)
	testing.expectf(t, m_mid.score > m_typo.score, "mid-word substring (%d) must beat typo (%d)", m_mid.score, m_typo.score)
	testing.expectf(t, m_typo.score > m_subseq.score, "typo (%d) must beat subsequence (%d)", m_typo.score, m_subseq.score)

	// 2. Typo inside a LONG (> 96 bytes, > 200 bytes) string: deletion, transposition, substitution.
	long_log := "2026-12-22T02:00:00Z [WARN] worker-pool-04 shard=eu-west-1: request_id=9f812b3a-4c11-4f9e-8b2d-001122334455 connection timeout after 30s on upstream auth-service endpoint /v2/tokens/refresh"
	testing.expect(t, len(long_log) > 150)

	for typo_q in ([3]string{"timout", "tiemout", "timexut"}) {
		mt := query.store_fuzzy_score(typo_q, long_log)
		testing.expectf(t, mt.matched, "expected typo %q to match long log", typo_q)
		testing.expectf(t, mt.score >= 4_000, "expected DL tier score (>=4000) for %q, got %d", typo_q, mt.score)
		matched_span := long_log[mt.match_lo:mt.match_hi]
		testing.expectf(t, matched_span == "timeout", "expected matched span 'timeout' for %q, got %q", typo_q, matched_span)
	}

	// 3. Multi-token prefix match.
	m_mt := query.store_fuzzy_score("conn time", "connection timeout handler")
	testing.expect(t, m_mt.matched && m_mt.score >= 6_000)

	// 4. UTF-8 case folding & CJK.
	paris := "Le café de Paris"
	m_accent := query.store_fuzzy_score("CAFÉ", paris)
	testing.expect(t, m_accent.matched)
	testing.expect_value(t, paris[m_accent.match_lo:m_accent.match_hi], "café")

	tokyo := "日本の東京タワーへ"
	m_cjk := query.store_fuzzy_score("東京", tokyo)
	testing.expect(t, m_cjk.matched)
	testing.expect_value(t, tokyo[m_cjk.match_lo:m_cjk.match_hi], "東京")

	// 5. UTF-8-safe snippet extraction truncating cleanly on multi-byte rune boundaries with `...`.
	long_utf8 := "前のテキストがたくさんあります。ここに重要なキーワード東京タワーが含まれています。後ろのテキストもたくさん続きます。"
	m_sn := query.store_fuzzy_score("東京タワー", long_utf8)
	testing.expect(t, m_sn.matched)
	snip, sok := query.store_fuzzy_snippet(long_utf8, m_sn.match_lo, m_sn.match_hi, 15, context.allocator)
	testing.expect(t, sok)
	defer delete(snip)
	valid_u8, _ := kernel.utf8_valid(transmute([]u8)snip)
	testing.expect(t, valid_u8, "snippet must be valid UTF-8")
	testing.expect(t, strings.has_prefix(snip, "..."))
	testing.expect(t, strings.has_suffix(snip, "..."))
	testing.expect(t, strings.contains(snip, "東京タワー"))
	testing.expect(t, utf8.rune_count_in_string(snip) <= 21) // 15 runes + 6 dots

	// Short string fits untouched without `...`.
	short_snip, ssok := query.store_fuzzy_snippet("hello world", 0, 5, 40, context.allocator)
	testing.expect(t, ssok)
	defer delete(short_snip)
	testing.expect_value(t, short_snip, "hello world")

	// 6. Snippet bounds regression: match_lo == len(haystack) and match_lo > len(haystack) never OOB.
	s_end, ok_end := query.store_fuzzy_snippet("hello", 5, 5, 16, context.allocator)
	testing.expect(t, ok_end)
	defer delete(s_end)
	testing.expect_value(t, s_end, "hello")

	s_oob, ok_oob := query.store_fuzzy_snippet("hello", 99, 99, 16, context.allocator)
	testing.expect(t, ok_oob)
	defer delete(s_oob)
	testing.expect_value(t, s_oob, "hello")

	// 7. Multi-token prefix cap (> 8 tokens returns non-match rather than silently matching first 8).
	m_9tok := query.store_fuzzy_score("a b c d e f g h ZZZ", "alpha beta charlie delta echo foxtrot golf hotel india")
	testing.expect(t, !m_9tok.matched, "9-token query with mismatched 9th token must not match")

	// Pathological long alternating-case query + haystack completes cleanly without quadratic blowup.
	alt_q := strings.repeat("aA ", 30)
	defer delete(alt_q)
	alt_h := strings.repeat("aAbB ", 400)
	defer delete(alt_h)
	_ = query.store_fuzzy_score(alt_q, alt_h, context.allocator)

	// 8. Exported separator predicate covers punctuation/path separators used by fuzzy tokenization.
	testing.expect(t, query.store_fuzzy_is_sep('/'))
	testing.expect(t, query.store_fuzzy_is_sep('_'))
	testing.expect(t, query.store_fuzzy_is_sep('-'))
	testing.expect(t, !query.store_fuzzy_is_sep('a'))

	// 9. Layered trigram probe enforces tight step budget cleanly with .Budget_Exceeded.
	{
		tb: query.Store_Trigram_Builder
		query.store_trigram_builder_init(&tb, context.allocator)
		defer query.store_trigram_builder_destroy(&tb)
		for i in u32(1) ..= 8 {
			testing.expect_value(t, query.store_trigram_builder_add_string(&tb, i, 0, "timeout_service_error", {.Value}), query.Store_Trigram_Error.None)
		}
		seg, serr := query.store_trigram_builder_finish(&tb, context.allocator)
		testing.expect_value(t, serr, query.Store_Trigram_Error.None)
		defer query.destroy_store_trigram_segment(&seg)
		act := [?]query.Store_Active_File{{file_id = 1, file_gen = 1}, {file_id = 2, file_gen = 1}, {file_id = 3, file_gen = 1}}
		steps: u64
		cands, perr := query.store_trigram_probe_layered(&seg, nil, act[:], "timeout", {.Value}, 16, context.allocator, step_limit = 1, steps_used = &steps)
		delete(cands)
		testing.expect_value(t, perr, query.Store_Trigram_Error.Budget_Exceeded)
	}
}
