package query_test

import "core:strings"
import "core:testing"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:testkit/util"

@(test)
store_manifest_roundtrip_crc_and_truncation :: proc(t: ^testing.T) {
	util.deadline(t)

	m := query.store_manifest_init(context.allocator)
	defer query.destroy_manifest(&m)
	m.manifest_gen = 7
	m.next_file_id = 12
	m.next_idx_id = 3
	m.next_seg_gen = 42
	m.raw_cap_bytes = 8 << 20

	tags := make([]string, 2)
	tags[0] = strings.clone("prod")
	tags[1] = strings.clone("eu")
	cols := make([]string, 3)
	cols[0] = strings.clone("id")
	cols[1] = strings.clone("name")
	cols[2] = strings.clone("score")

	append(&m.files, query.Store_File_Entry{
		file_id            = 1,
		generation         = 4,
		synced_gen         = 2,
		exported_gen       = 1,
		path               = strings.clone("data/users.csv"),
		alias              = strings.clone("users"),
		origin_format      = tape.FORMAT_ID_DSV,
		origin_framing     = 1,
		origin_compression = 1,
		record_mode        = .Tabular_Rows,
		row_count          = 1024,
		byte_size          = 65536,
		bstury_size        = 12345,
		has_raw            = true,
		tags               = tags,
		source_path        = strings.clone("/tmp/users.csv"),
		source_mtime       = 1_700_000_000_123_456_789,
		source_size        = 65536,
		source_hash        = 0xDEAD_BEEF_CAFE_BABE,
		root_kind          = .Array,
		columns            = cols,
	})

	deltas := make([]query.Store_Delta_Seg, 2)
	deltas[0] = {seg_gen = 10, file_id = 1, file_gen = 3, tombstone = true}
	deltas[1] = {seg_gen = 11, file_id = 1, file_gen = 4, tombstone = false}
	append(&m.indexes, query.Store_Index_Entry{
		idx_id       = 1,
		kind         = .Hash,
		name         = strings.clone("users_id"),
		file_id      = 1,
		path_expr    = strings.clone("id"),
		unique       = true,
		key_mode     = 7,
		seed         = 0x1234_5678_9ABC_DEF0,
		base_seg_gen = 5,
		delta_segs   = deltas,
	})

	encoded, eerr := query.encode_manifest(&m, context.allocator)
	testing.expect_value(t, eerr, query.Store_Manifest_Error.None)
	defer delete(encoded)

	// Round-trip decode.
	dec, derr := query.decode_manifest(encoded, context.allocator)
	testing.expect_value(t, derr, query.Store_Manifest_Error.None)
	defer query.destroy_manifest(&dec)

	testing.expect_value(t, dec.version, query.STORE_MANIFEST_VERSION)
	testing.expect_value(t, dec.manifest_gen, u64(7))
	testing.expect_value(t, dec.next_file_id, u32(12))
	testing.expect_value(t, dec.next_idx_id, u32(3))
	testing.expect_value(t, dec.next_seg_gen, u64(42))
	testing.expect_value(t, dec.raw_cap_bytes, u64(8 << 20))
	testing.expect_value(t, len(dec.files), 1)
	testing.expect_value(t, dec.files[0].path, "data/users.csv")
	testing.expect_value(t, dec.files[0].alias, "users")
	testing.expect_value(t, dec.files[0].record_mode, query.Store_Record_Mode.Tabular_Rows)
	testing.expect_value(t, dec.files[0].source_mtime, i64(1_700_000_000_123_456_789))
	testing.expect_value(t, len(dec.files[0].tags), 2)
	testing.expect_value(t, len(dec.files[0].columns), 3)
	testing.expect_value(t, len(dec.indexes), 1)
	testing.expect_value(t, dec.indexes[0].name, "users_id")
	testing.expect_value(t, len(dec.indexes[0].delta_segs), 2)
	testing.expect_value(t, dec.indexes[0].delta_segs[0].tombstone, true)

	// Clone preserves everything independently.
	cloned, cerr := query.clone_manifest(&dec, context.allocator)
	testing.expect_value(t, cerr, query.Store_Manifest_Error.None)
	defer query.destroy_manifest(&cloned)
	testing.expect_value(t, len(cloned.files), 1)
	testing.expect_value(t, cloned.files[0].path, "data/users.csv")

	// CRC corruption at header, body, and checksum bytes.
	for off in ([?]int{10, len(encoded) / 2, len(encoded) - 1}) {
		bad := make([]u8, len(encoded))
		copy(bad, encoded)
		bad[off] ~= 0xFF
		_, berr := query.decode_manifest(bad, context.allocator)
		delete(bad)
		testing.expect_value(t, berr, query.Store_Manifest_Error.Bad_Checksum)
	}

	// Bad magic.
	bad_magic := make([]u8, len(encoded))
	copy(bad_magic, encoded)
	bad_magic[0] = 'X'
	_, bmerr := query.decode_manifest(bad_magic, context.allocator)
	delete(bad_magic)
	testing.expect_value(t, bmerr, query.Store_Manifest_Error.Bad_Magic)

	// Truncation at EVERY single byte offset 0 ..< len(encoded) must fail cleanly.
	for cut in 0 ..< len(encoded) {
		_, terr := query.decode_manifest(encoded[:cut], context.allocator)
		testing.expectf(t, terr != .None, "truncated manifest at len=%d unexpectedly succeeded", cut)
	}

	// Trailing extra byte rejected.
	extra := make([]u8, len(encoded) + 1)
	copy(extra, encoded)
	_, xerr := query.decode_manifest(extra, context.allocator)
	delete(extra)
	testing.expect(t, xerr != .None)
}

@(test)
store_path_validation_and_helpers :: proc(t: ^testing.T) {
	util.deadline(t)

	good := [?]string{
		"users.csv",
		"services/auth.yaml",
		"a/b/c/data.json.gz",
		".env",
		"config/.env",
		"utf8/café.toml",
	}
	for p in good {
		testing.expectf(t, query.validate_store_path(p), "expected valid path: %q", p)
	}

	bad := [?]string{
		"",
		"/leading.json",
		"trailing/",
		"a//b.json",
		".",
		"..",
		"../escape.json",
		"a/../b.json",
		"a/./b.json",
		`a\b.json`,
		"bad\x00null.json",
		"bad\nctrl.json",
		"C:drive.json",
		"dir/D:evil.json",
		"CON",
		"dir/con.txt",
		"PRN",
		"AUX.yaml",
		"NUL",
		"COM1",
		"COM0.json",
		"dir/com9.json",
		"LPT0",
		"LPT1",
		"lpt4.csv",
		"CON ",
		"dir/CON .json",
		".. ",
		"foo.",
		"bar ",
		"data.json:$DATA",
		"a<b.json",
		"a>b.json",
		"a\"b.json",
		"a|b.json",
		"a?b.json",
		"a*b.json",
	}
	for p in bad {
		testing.expectf(t, !query.validate_store_path(p), "expected invalid path rejected: %q", p)
	}

	// Alias validation & defaults.
	bad_utf8_bytes := [2]u8{0xFF, 0xFE}
	bad_utf8_str := string(bad_utf8_bytes[:])
	testing.expect(t, query.validate_store_alias("auth"))
	testing.expect(t, !query.validate_store_alias("a/b"))
	testing.expect(t, !query.validate_store_alias("bad\x01"))
	testing.expect(t, !query.validate_store_alias(bad_utf8_str))
	testing.expect_value(t, query.store_default_alias_for_path("data/users.csv"), "users")
	testing.expect_value(t, query.store_default_alias_for_path("services/auth.yaml"), "auth")
	testing.expect_value(t, query.store_default_alias_for_path("config/.env"), "env")

	// Manifest UTF-8 rejection on encode + uniqueness/monotonicity enforcement on decode.
	bad_utf8_man := query.store_manifest_init(context.allocator)
	defer query.destroy_manifest(&bad_utf8_man)
	bad_tags := make([]string, 1)
	bad_tags[0] = strings.clone(bad_utf8_str)
	append(&bad_utf8_man.files, query.Store_File_Entry{
		file_id = 1,
		path    = strings.clone("ok.json"),
		tags    = bad_tags,
	})
	_, uerr := query.encode_manifest(&bad_utf8_man, context.allocator)
	testing.expect_value(t, uerr, query.Store_Manifest_Error.Bad_Utf8)

	// Duplicate file_id / next_file_id monotonicity rejected by decode_manifest.
	dup_man := query.store_manifest_init(context.allocator)
	defer query.destroy_manifest(&dup_man)
	dup_man.next_file_id = 1 // invalid: <= max file_id (1)
	append(&dup_man.files, query.Store_File_Entry{file_id = 1, path = strings.clone("a.json")})
	raw_mono, merr1 := query.encode_manifest(&dup_man, context.allocator)
	testing.expect_value(t, merr1, query.Store_Manifest_Error.None)
	defer delete(raw_mono)
	_, d_mono := query.decode_manifest(raw_mono, context.allocator)
	testing.expect_value(t, d_mono, query.Store_Manifest_Error.Bad_Data)

	dup_man.next_file_id = 5
	append(&dup_man.files, query.Store_File_Entry{file_id = 1, path = strings.clone("b.json")})
	raw_dup, merr2 := query.encode_manifest(&dup_man, context.allocator)
	testing.expect_value(t, merr2, query.Store_Manifest_Error.None)
	defer delete(raw_dup)
	_, d_dup := query.decode_manifest(raw_dup, context.allocator)
	testing.expect_value(t, d_dup, query.Store_Manifest_Error.Bad_Data)

	// Shared linear glob matcher: basename matching, last-match-wins `!` negation, and ReDoS immunity.
	g_base := [?]spell.Glob{spell.glob_of("*.json")}
	testing.expect(t, spell.glob_list_matches(g_base[:], "services/auth.json", false))
	testing.expect(t, !spell.glob_list_matches(g_base[:], "services/auth.yaml", false))

	g_lmw := [?]spell.Glob{spell.glob_of("!services/*"), spell.glob_of("services/auth.yaml")}
	testing.expect(t, spell.glob_list_matches(g_lmw[:], "services/auth.yaml", false))
	testing.expect(t, !spell.glob_list_matches(g_lmw[:], "services/other.yaml", false))

	// Pathological backtracking pattern completes in linear time.
	evil_pat := "*a*a*a*a*a*a*a*a*a*a*a*a*a*a*b"
	evil_txt := "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	testing.expect(t, !spell.glob_match(evil_pat, evil_txt, false))

	// Index invariant checks on decode_manifest:
	// (a) next_seg_gen <= max_seg_gen rejected; (b) duplicate index name rejected;
	// (c) Hash with file_id == 0 rejected; (d) Trigram with file_id != 0 rejected.
	{
		m1 := query.store_manifest_init(context.allocator)
		defer query.destroy_manifest(&m1)
		m1.next_file_id = 3
		m1.next_idx_id = 3
		m1.next_seg_gen = 5 // <= base_seg_gen 5 -> invalid
		append(&m1.files, query.Store_File_Entry{file_id = 1, path = strings.clone("a.json")})
		append(&m1.indexes, query.Store_Index_Entry{
			idx_id = 1, kind = .Hash, name = strings.clone("idx_a"), file_id = 1, path_expr = strings.clone("id"), base_seg_gen = 5,
		})
		b1, _ := query.encode_manifest(&m1, context.allocator)
		defer delete(b1)
		_, e1 := query.decode_manifest(b1, context.allocator)
		testing.expect_value(t, e1, query.Store_Manifest_Error.Bad_Data)

		// Fix next_seg_gen, add duplicate index name.
		m1.next_seg_gen = 10
		append(&m1.indexes, query.Store_Index_Entry{
			idx_id = 2, kind = .Hash, name = strings.clone("idx_a"), file_id = 1, path_expr = strings.clone("id"), base_seg_gen = 6,
		})
		b2, _ := query.encode_manifest(&m1, context.allocator)
		defer delete(b2)
		_, e2 := query.decode_manifest(b2, context.allocator)
		testing.expect_value(t, e2, query.Store_Manifest_Error.Bad_Data)

		// Hash with file_id == 0 rejected.
		delete(m1.indexes[1].name)
		m1.indexes[1].name = strings.clone("idx_b")
		m1.indexes[1].file_id = 0
		b3, _ := query.encode_manifest(&m1, context.allocator)
		defer delete(b3)
		_, e3 := query.decode_manifest(b3, context.allocator)
		testing.expect_value(t, e3, query.Store_Manifest_Error.Bad_Data)

		// Trigram with file_id != 0 rejected.
		m1.indexes[1].kind = .Trigram
		m1.indexes[1].file_id = 1
		b4, _ := query.encode_manifest(&m1, context.allocator)
		defer delete(b4)
		_, e4 := query.decode_manifest(b4, context.allocator)
		testing.expect_value(t, e4, query.Store_Manifest_Error.Bad_Data)
	}
}
