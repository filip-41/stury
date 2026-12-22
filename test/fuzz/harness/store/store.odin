package fuzz_store

import "base:intrinsics"
import "base:runtime"
import "core:c"
import "core:hash"
import fc "fuzz:harness/common"
import "stury:lib/base/kernel"
import "stury:lib/query"

// Store codec & fuzzy-scorer fuzz target:
// Exercises hostile binary wire payloads against `decode_manifest`, `decode_store_hash_segment`,
// `decode_store_trigram_segment` (both raw AND with stamped magic + valid IEEE CRC-32 so libFuzzer
// penetrates deep body decoders), strict path/alias validation, UTF-8 fuzzy scoring + arbitrary
// snippet bounds, and trigram builder + layered delta/tombstone probe + merge round-trips.

@(export)
stury_fuzz_store :: proc "c" (ptr: [^]u8, n: c.size_t) {
	fc.fuzz_dispatch(ptr, n, "store", run_store)
}

@(private = "file")
stamp_magic_and_crc :: proc(payload: []u8, magic: string, alloc: runtime.Allocator) -> (buf: []u8, ok: bool) {
	if len(payload) < 12 || len(magic) != 8 {
		return nil, false
	}
	out, err := make([]u8, len(payload), alloc)
	if err != nil {
		return nil, false
	}
	copy(out, payload)
	copy(out[:8], magic)
	crc := hash.crc32(out[:len(out) - 4])
	intrinsics.unaligned_store((^u32le)(raw_data(out)[len(out) - 4:]), u32le(crc))
	return out, true
}

@(private = "file")
run_store :: proc(cur: ^fc.Cursor, alloc: runtime.Allocator) {
	mode, ok := fc.cursor_u8(cur)
	if !ok {
		return
	}
	payload := fc.cursor_rest(cur)
	if len(payload) == 0 {
		return
	}
	fix_crc := (mode & 0x80) != 0

	switch (mode & 0x7F) % 6 {
	case 0:
		// Hostile manifest decode + round-trip encode/re-decode parity.
		wire := payload
		owned := false
		if fix_crc {
			if stamped, sok := stamp_magic_and_crc(payload, "STDBMAN\x00", alloc); sok {
				wire = stamped
				owned = true
			}
		}
		defer if owned { delete(wire, alloc) }
		if man, err := query.decode_manifest(wire, alloc); err == .None {
			defer query.destroy_manifest(&man)
			if re, eerr := query.encode_manifest(&man, alloc); eerr == .None {
				defer delete(re, alloc)
				man2, err2 := query.decode_manifest(re, alloc)
				if err2 != .None {
					fc.fuzz_abort("store manifest round-trip re-decode failed: %v", err2)
				}
				query.destroy_manifest(&man2)
			}
		}

	case 1:
		// Hostile equality hash index segment decode + round-trip encode/re-decode.
		wire := payload
		owned := false
		if fix_crc {
			if stamped, sok := stamp_magic_and_crc(payload, "STDBHIDX", alloc); sok {
				wire = stamped
				owned = true
			}
		}
		defer if owned { delete(wire, alloc) }
		if seg, err := query.decode_store_hash_segment(wire, alloc); err == .None {
			defer query.destroy_store_hash_segment(&seg)
			if re, eerr := query.encode_store_hash_segment(&seg, alloc); eerr == .None {
				defer delete(re, alloc)
				seg2, err2 := query.decode_store_hash_segment(re, alloc)
				if err2 != .None {
					fc.fuzz_abort("store hash segment round-trip re-decode failed: %v", err2)
				}
				query.destroy_store_hash_segment(&seg2)
			}
		}

	case 2:
		// Hostile trigram index segment decode + round-trip encode/re-decode + probe.
		wire := payload
		owned := false
		if fix_crc {
			if stamped, sok := stamp_magic_and_crc(payload, "STDBTRIG", alloc); sok {
				wire = stamped
				owned = true
			}
		}
		defer if owned { delete(wire, alloc) }
		if seg, err := query.decode_store_trigram_segment(wire, alloc); err == .None {
			defer query.destroy_store_trigram_segment(&seg)
			if re, eerr := query.encode_store_trigram_segment(&seg, alloc); eerr == .None {
				defer delete(re, alloc)
				seg2, err2 := query.decode_store_trigram_segment(re, alloc)
				if err2 != .None {
					fc.fuzz_abort("store trigram segment round-trip re-decode failed: %v", err2)
				}
				query.destroy_store_trigram_segment(&seg2)
			}
			active := [1]query.Store_Active_File{{file_id = 1, file_gen = 1}}
			if cands, perr := query.store_trigram_probe_layered(&seg, nil, active[:], "abc", query.STORE_TRIGRAM_ALL_FLAGS, 16, alloc); perr == .None {
				delete(cands, alloc)
			}
		}

	case 3:
		// Strict logical path & alias validation + trigram extraction on arbitrary UTF-8/bytes.
		s := string(payload)
		_ = query.validate_store_path(s)
		_ = query.validate_store_alias(s)
		if grams, gerr := query.store_extract_trigrams(s, alloc); gerr == .None {
			delete(grams, alloc)
		}

	case 4:
		// UTF-8 fuzzy scorer & snippet extraction (both matched spans AND arbitrary cursor bounds).
		sub_cur := fc.Cursor{data = payload}
		raw_lo, ok1 := fc.cursor_u16(&sub_cur)
		raw_hi, ok2 := fc.cursor_u16(&sub_cur)
		raw_max, ok3 := fc.cursor_u8(&sub_cur)
		lhs, rhs := fc.cursor_split_nul(&sub_cur)
		q_str := string(lhs)
		h_str := string(rhs)
		h_valid, _ := kernel.utf8_valid(rhs)

		m := query.store_fuzzy_score(q_str, h_str, alloc)
		if m.matched {
			if m.match_lo < 0 || m.match_hi < m.match_lo || m.match_hi > len(h_str) {
				fc.fuzz_abort("store_fuzzy_score out-of-bounds span [%d:%d] for len=%d", m.match_lo, m.match_hi, len(h_str))
			}
			if snip, sok := query.store_fuzzy_snippet(h_str, m.match_lo, m.match_hi, 32, alloc); sok {
				defer delete(snip, alloc)
				if h_valid {
					if s_valid, _ := kernel.utf8_valid(transmute([]u8)snip); !s_valid {
						fc.fuzz_abort("store_fuzzy_snippet split a UTF-8 rune on valid UTF-8 haystack")
					}
				}
			}
		}
		if ok1 && ok2 && ok3 {
			if snip2, sok2 := query.store_fuzzy_snippet(h_str, int(raw_lo), int(raw_hi), int(raw_max), alloc); sok2 {
				defer delete(snip2, alloc)
				if h_valid {
					if s_valid, _ := kernel.utf8_valid(transmute([]u8)snip2); !s_valid {
						fc.fuzz_abort("store_fuzzy_snippet (arbitrary bounds) split a UTF-8 rune")
					}
				}
			}
		}

	case 5:
		// Trigram builder + encode/decode + layered delta/tombstone probe + merge round-trip.
		sub_cur := fc.Cursor{data = payload}
		a, b_part, q_part := fc.cursor_split_3(&sub_cur)

		b1: query.Store_Trigram_Builder
		query.store_trigram_builder_init(&b1, alloc)
		defer query.store_trigram_builder_destroy(&b1)
		_ = query.store_trigram_builder_add_string(&b1, 1, 0, string(a), {.Key})
		_ = query.store_trigram_builder_add_string(&b1, 2, 1, string(b_part), {.Value})
		base_seg, f1 := query.store_trigram_builder_finish(&b1, alloc)
		if f1 != .None { return }
		defer query.destroy_store_trigram_segment(&base_seg)

		b2: query.Store_Trigram_Builder
		query.store_trigram_builder_init(&b2, alloc)
		defer query.store_trigram_builder_destroy(&b2)
		_ = query.store_trigram_builder_add_string(&b2, 2, 0, string(a), {.Key, .Value})
		delta_seg, f2 := query.store_trigram_builder_finish(&b2, alloc)
		if f2 != .None { return }
		defer query.destroy_store_trigram_segment(&delta_seg)

		deltas := [?]query.Store_Trigram_Loaded_Delta{
			{meta = {file_id = 1, file_gen = 1, tombstone = true}, seg = nil},
			{meta = {seg_gen = 2, file_id = 2, file_gen = 2, tombstone = false}, seg = &delta_seg},
		}
		active := [?]query.Store_Active_File{{file_id = 2, file_gen = 2}}

		if cands, perr := query.store_trigram_probe_layered(&base_seg, deltas[:], active[:], string(q_part), query.STORE_TRIGRAM_ALL_FLAGS, 16, alloc); perr == .None {
			delete(cands, alloc)
		}
		if merged, merr := query.store_trigram_merge_segments(&base_seg, deltas[:], active[:], alloc); merr == .None {
			defer query.destroy_store_trigram_segment(&merged)
			if wire, eerr := query.encode_store_trigram_segment(&merged, alloc); eerr == .None {
				defer delete(wire, alloc)
				dec, derr := query.decode_store_trigram_segment(wire, alloc)
				if derr != .None {
					fc.fuzz_abort("merged trigram segment failed decode: %v", derr)
				}
				query.destroy_store_trigram_segment(&dec)
			}
		}
	}
}
