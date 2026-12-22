package parquet_tests

import "base:intrinsics"
import "core:testing"
import "stury:formats/parquet"
import "stury:lib/core/tape"
import "stury:testkit"

// Tests for Parquet fast paths: selective zero-copy footer parsing, zero-copy validate,
// RLE/bit-unpack across widths 0..32, single-run def-level shortcut, BSS widths 4/8,
// DELTA_BINARY_PACKED edge cases, UTF-8 plain byte array length buckets, Snappy edge cases,
// and direct typed/SIMD numeric predicate evaluation.

@(test)
parquet_footer_selective_malformed_and_skip_budget :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Helper to assemble a 1-col footer with custom raw field override inside ColumnMetaData.
	make_bad_cm_file :: proc(extra_fid: i16, extra_ft: u8, extra_bytes: []u8) -> []u8 {
		fmd := make([dynamic]u8); defer delete(fmd)
		last := i16(0)
		tw_i32(&fmd, &last, 1, 2) // version
		tw_fh(&fmd, &last, 2, 9); tw_list(&fmd, 12, 2) // schema[2]
		encode_schema_el(&fmd, {name = "s", num_children = 1, has_children = true})
		encode_schema_el(&fmd, {name = "c", has_type = true, phys_type = .Int32, repetition = .Required})
		tw_i64(&fmd, &last, 3, 0) // num_rows
		tw_fh(&fmd, &last, 4, 9); tw_list(&fmd, 12, 1) // row_groups[1]
		rgl := i16(0)
		tw_fh(&fmd, &rgl, 1, 9); tw_list(&fmd, 12, 1) // columns[1]
		ccl := i16(0)
		tw_i64(&fmd, &ccl, 2, 4)
		tw_fh(&fmd, &ccl, 3, 12) // ColumnMetaData
		cml := i16(0)
		tw_i32(&fmd, &cml, 1, 1) // INT32
		if extra_fid == 2 {
			tw_fh(&fmd, &cml, 2, extra_ft); append(&fmd, ..extra_bytes)
		} else {
			tw_fh(&fmd, &cml, 2, 9); tw_list(&fmd, 5, 1); tw_zz32(&fmd, 0)
		}
		if extra_fid == 3 {
			tw_fh(&fmd, &cml, 3, extra_ft); append(&fmd, ..extra_bytes)
		} else {
			tw_fh(&fmd, &cml, 3, 9); tw_list(&fmd, 8, 1); tw_str(&fmd, "c")
		}
		tw_i32(&fmd, &cml, 4, 0) // codec
		tw_i64(&fmd, &cml, 5, 0) // num_values
		tw_i64(&fmd, &cml, 6, 0) // uncomp
		tw_i64(&fmd, &cml, 7, 0) // comp
		tw_i64(&fmd, &cml, 9, 4) // data_page_offset
		if extra_fid == 12 {
			tw_fh(&fmd, &cml, 12, extra_ft); append(&fmd, ..extra_bytes)
		}
		append(&fmd, 0, 0, 0, 0) // end CM, CC, RG, FMD
		return wrap_thrift_footer(fmd[:])
	}

	// Wrong wire type for encodings (list of binary instead of list of i32) must still be rejected by validate.
	{
		bad_list := [4]u8{0x18, 1, 'x', 0} // list<binary>[1] = ["x"], trailing byte
		pq := make_bad_cm_file(2, 9, bad_list[:3]); defer delete(pq)
		err := parquet.validate(pq)
		testing.expect(t, err != nil)
	}
	// Wrong wire type for encodings (i32 instead of list).
	{
		pq := make_bad_cm_file(2, 5, []u8{0}); defer delete(pq)
		err := parquet.validate(pq)
		testing.expect(t, err != nil)
	}
	// Wrong wire type for path_in_schema (list of i32 instead of list of binary).
	{
		pq := make_bad_cm_file(3, 9, []u8{0x15, 0}); defer delete(pq)
		err := parquet.validate(pq)
		testing.expect(t, err != nil)
	}
	// Wrong wire type for statistics (byte instead of struct).
	{
		pq := make_bad_cm_file(12, 3, []u8{7}); defer delete(pq)
		err := parquet.validate(pq)
		testing.expect(t, err != nil)
	}
	// Primitive list skip respects step budget.
	{
		list_bytes := make([dynamic]u8); defer delete(list_bytes)
		tw_list(&list_bytes, 5, 32)
		for i in 0 ..< 32 { tw_zz32(&list_bytes, i32(i)) }
		pq := make_bad_cm_file(2, 9, list_bytes[:]); defer delete(pq)
		testing.expect(t, parquet.validate(pq) == nil)
		err := parquet.validate(pq, opts = {budget = {steps = 12}})
		ex, is_ex := err.(tape.Exceeded)
		testing.expectf(t, is_ex && ex.kind == .Steps, "expected Steps exceeded, got %v", err)
	}

	// Malformed skipped Statistics (negative null_count, dup field ID, bad field type) must be rejected by validate.
	{
		// negative null_count (field 3 = i64(-1))
		st_neg := [3]u8{0x36, 0x01, 0x00}
		pq := make_bad_cm_file(12, 12, st_neg[:]); defer delete(pq)
		testing.expect(t, parquet.validate(pq) != nil)
	}
	{
		// duplicate field 3 (null_count = 0, then delta=0 fid=3 null_count = 1)
		st_dup := [6]u8{0x36, 0x00, 0x06, 0x06, 0x02, 0x00}
		pq := make_bad_cm_file(12, 12, st_dup[:]); defer delete(pq)
		testing.expect(t, parquet.validate(pq) != nil)
	}
	{
		// bad type on field 6 (min_value as i32 instead of binary)
		st_badt := [3]u8{0x65, 0x00, 0x00}
		pq := make_bad_cm_file(12, 12, st_badt[:]); defer delete(pq)
		testing.expect(t, parquet.validate(pq) != nil)
	}

	// Helper to emit a 1-col footer with custom top-level FileMetaData field `extra_fid`.
	make_bad_fmd_file :: proc(extra_fid: i16, extra_ft: u8, extra_bytes: []u8) -> []u8 {
		fmd := make([dynamic]u8); defer delete(fmd)
		last := i16(0)
		tw_i32(&fmd, &last, 1, 2)
		tw_fh(&fmd, &last, 2, 9); tw_list(&fmd, 12, 2)
		encode_schema_el(&fmd, {name = "s", num_children = 1, has_children = true})
		encode_schema_el(&fmd, {name = "c", has_type = true, phys_type = .Int32, repetition = .Required})
		tw_i64(&fmd, &last, 3, 0)
		tw_fh(&fmd, &last, 4, 9); tw_list(&fmd, 12, 0) // row_groups[0]
		tw_fh(&fmd, &last, extra_fid, extra_ft)
		append(&fmd, ..extra_bytes)
		append(&fmd, 0) // end FMD
		return wrap_thrift_footer(fmd[:])
	}

	// Malformed skipped KeyValue (missing required key, dup field ID, bad field type) rejected by validate.
	{
		kv_nokey := [4]u8{0x1C, 0x28, 0x00, 0x00} // list<struct>[1] { field 2 = "" } (missing field 1 key)
		pq := make_bad_fmd_file(5, 9, kv_nokey[:]); defer delete(pq)
		testing.expect(t, parquet.validate(pq) != nil)
	}
	{
		kv_dup := [8]u8{0x1C, 0x18, 0x01, 'k', 0x08, 0x02, 0x01, 0x00} // dup field 1
		pq := make_bad_fmd_file(5, 9, kv_dup[:]); defer delete(pq)
		testing.expect(t, parquet.validate(pq) != nil)
	}
	{
		kv_badt := [4]u8{0x1C, 0x15, 0x00, 0x00} // field 1 as i32 instead of binary
		pq := make_bad_fmd_file(5, 9, kv_badt[:]); defer delete(pq)
		testing.expect(t, parquet.validate(pq) != nil)
	}

	// Depth-65 unknown nested struct containing a primitive list must be rejected by MAX_SKIP_DEPTH (64).
	{
		nested := make([dynamic]u8); defer delete(nested)
		// Push 64 outer structs (sp goes 1 -> 65 after root value popped), innermost has list<byte>[1].
		for _ in 0 ..< 64 {
			append(&nested, 0x1C) // field delta=1, CT_STRUCT
		}
		append(&nested, 0x19, 0x13, 0x42) // field delta=1, CT_LIST<CT_BYTE>[1] = {0x42}
		for _ in 0 ..< 64 {
			append(&nested, 0x00) // CT_STOP
		}
		pq := make_bad_fmd_file(99, 12, nested[:]); defer delete(pq)
		testing.expect(t, parquet.validate(pq) != nil)
	}
}

@(test)
parquet_zero_copy_validate_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Plain UTF-8 valid & invalid (strict vs lax)
	make_utf8_pq :: proc(strs: []string) -> []u8 {
		pay := make([dynamic]u8); defer delete(pay)
		for s in strs {
			append_u32le(&pay, u32(len(s)))
			append(&pay, ..transmute([]u8)s)
		}
		pg := make_page_v1_raw(pay[:], i32(len(strs)), .Plain); defer delete(pg)
		elem := parquet.Schema_Element{
			name = "s", has_type = true, phys_type = .Byte_Array,
			repetition = .Required, converted = .Utf8, logical = {kind = .String},
		}
		schema := [2]parquet.Schema_Element{{name = "schema", num_children = 1, has_children = true}, elem}
		path := [1]string{"s"}
		chunks := [1]Raw_Column_Spec{{elem = elem, path = path[:], codec = .Uncompressed, num_values = i64(len(strs)), pages = pg}}
		return assemble_parquet_file(schema[:], i64(len(strs)), chunks[:])
	}
	{
		pq_ok := make_utf8_pq([]string{"", "ascii", "01234567", "0123456789abcdef", "café-héllo-0123456789-世界"}); defer delete(pq_ok)
		testing.expect(t, parquet.validate(pq_ok) == nil)
		doc, berr := parquet.build(pq_ok)
		testing.expect(t, berr == nil)
		tape.destroy(&doc)
	}
	{
		bad_s := "abc\xff\xfexyz123456789"
		pq_bad := make_utf8_pq([]string{"ok", bad_s}); defer delete(pq_bad)
		testing.expect(t, parquet.validate(pq_bad) != nil)
		testing.expect(t, parquet.validate(pq_bad, opts = {tolerate = {.Invalid_Utf8}}) == nil)
		doc, berr := parquet.build(pq_bad, opts = {tolerate = {.Invalid_Utf8}})
		testing.expect(t, berr == nil)
		tape.destroy(&doc)
	}

	// 2. RLE_DICTIONARY valid & OOB dict ID in validate-only path
	{
		dict_pay := make([dynamic]u8); defer delete(dict_pay)
		for v in ([?]i32{100, 200, 300}) { append_i32le(&dict_pay, v) }
		dict_pg := make_dict_page_raw(dict_pay[:], 3); defer delete(dict_pg)
		elem := parquet.Schema_Element{name = "k", has_type = true, phys_type = .Int32, repetition = .Required}
		schema := [2]parquet.Schema_Element{{name = "schema", num_children = 1, has_children = true}, elem}
		path := [1]string{"k"}

		// Valid dict IDs
		dp_ok := make([dynamic]u8); defer delete(dp_ok)
		append(&dp_ok, 2)
		vals_ok := [9]u32{0, 1, 2, 0, 2, 1, 0, 1, 2}
		append_bitpack_run_u32(&dp_ok, vals_ok[:], 2)
		pg_ok := make_page_v1_raw(dp_ok[:], 9, .Rle_Dictionary); defer delete(pg_ok)
		pages_ok := make([dynamic]u8); defer delete(pages_ok)
		append(&pages_ok, ..dict_pg); drel := i64(len(pages_ok)); append(&pages_ok, ..pg_ok)
		chunks_ok := [1]Raw_Column_Spec{{elem = elem, path = path[:], num_values = 9, pages = pages_ok[:], has_dict = true, dict_rel = 0, data_rel = drel}}
		pq_ok := assemble_parquet_file(schema[:], 9, chunks_ok[:]); defer delete(pq_ok)
		testing.expect(t, parquet.validate(pq_ok) == nil)

		// OOB dict ID 3 >= dnv (3)
		dp_bad := make([dynamic]u8); defer delete(dp_bad)
		append(&dp_bad, 2)
		vals_bad := [8]u32{0, 1, 2, 0, 3, 1, 0, 1}
		append_bitpack_run_u32(&dp_bad, vals_bad[:], 2)
		pg_bad := make_page_v1_raw(dp_bad[:], 8, .Rle_Dictionary); defer delete(pg_bad)
		pages_bad := make([dynamic]u8); defer delete(pages_bad)
		append(&pages_bad, ..dict_pg); drel2 := i64(len(pages_bad)); append(&pages_bad, ..pg_bad)
		chunks_bad := [1]Raw_Column_Spec{{elem = elem, path = path[:], num_values = 8, pages = pages_bad[:], has_dict = true, dict_rel = 0, data_rel = drel2}}
		pq_bad := assemble_parquet_file(schema[:], 8, chunks_bad[:]); defer delete(pq_bad)
		testing.expect(t, parquet.validate(pq_bad) != nil)
	}

	// 3. Logical-type dictionary (DATE) under tight budget.memory must still return Exceeded{.Memory} during validate.
	{
		dnv := 16
		dict_pay := make([dynamic]u8); defer delete(dict_pay)
		for i in 0 ..< dnv { append_i32le(&dict_pay, i32(19000 + i)) }
		dict_pg := make_dict_page_raw(dict_pay[:], i32(dnv)); defer delete(dict_pg)
		dp := make([dynamic]u8); defer delete(dp)
		append(&dp, 4)
		vals := [8]u32{0, 1, 2, 3, 4, 5, 6, 7}
		append_bitpack_run_u32(&dp, vals[:], 4)
		data_pg := make_page_v1_raw(dp[:], 8, .Rle_Dictionary); defer delete(data_pg)
		pages := make([dynamic]u8); defer delete(pages)
		append(&pages, ..dict_pg); drel := i64(len(pages)); append(&pages, ..data_pg)
		elem := parquet.Schema_Element{
			name = "d", has_type = true, phys_type = .Int32,
			repetition = .Required, converted = .Date, logical = {kind = .Date},
		}
		schema := [2]parquet.Schema_Element{{name = "schema", num_children = 1, has_children = true}, elem}
		path := [1]string{"d"}
		chunks := [1]Raw_Column_Spec{{elem = elem, path = path[:], num_values = 8, pages = pages[:], has_dict = true, dict_rel = 0, data_rel = drel}}
		pq := assemble_parquet_file(schema[:], 8, chunks[:]); defer delete(pq)
		testing.expect(t, parquet.validate(pq) == nil)
		// 16 dict_nodes * 16 B = 256 B > budget.memory (128 B).
		err := parquet.validate(pq, opts = {budget = {memory = 128}})
		ex, is_ex := err.(tape.Exceeded)
		testing.expectf(t, is_ex && ex.kind == .Memory, "expected Memory exceeded for DATE dict validate, got %v", err)
	}
}

@(test)
parquet_rle_all_bit_widths_and_single_run_defs :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Round-trip RLE_DICTIONARY across bit-widths covering every unpack_bits_8_u32 specialization
	// (bw=1, 2, 4, 8, 16, bw<=7: 3/5/7, bw>8: 9/10) plus unaligned counts.
	for bw in ([?]int{1, 2, 3, 4, 5, 7, 8, 9, 10}) {
		ndict := 1 << uint(bw)
		if ndict > 1024 { ndict = 1024 }
		dict_pay := make([dynamic]u8); defer delete(dict_pay)
		for d in 0 ..< ndict { append_i32le(&dict_pay, i32(d * 3 + 1)) }
		dict_pg := make_dict_page_raw(dict_pay[:], i32(ndict)); defer delete(dict_pg)
		elem := parquet.Schema_Element{name = "k", has_type = true, phys_type = .Int32, repetition = .Required}
		schema := [2]parquet.Schema_Element{{name = "schema", num_children = 1, has_children = true}, elem}
		path := [1]string{"k"}

		for n in ([?]int{1, 7, 8, 9, 15, 16, 17, 33, 65}) {
			mask := u32(ndict - 1)
			src_vals := make([]u32, n); defer delete(src_vals)
			for i in 0 ..< n {
				src_vals[i] = u32((u64(i) * 2654435761 + 17) & u64(mask))
			}
			dp := make([dynamic]u8); defer delete(dp)
			append(&dp, u8(bw))
			append_bitpack_run_u32(&dp, src_vals, u8(bw))
			data_pg := make_page_v1_raw(dp[:], i32(n), .Rle_Dictionary); defer delete(data_pg)
			pages := make([dynamic]u8); defer delete(pages)
			append(&pages, ..dict_pg); drel := i64(len(pages)); append(&pages, ..data_pg)
			chunks := [1]Raw_Column_Spec{{elem = elem, path = path[:], num_values = i64(n), pages = pages[:], has_dict = true, dict_rel = 0, data_rel = drel}}
			pq := assemble_parquet_file(schema[:], i64(n), chunks[:]); defer delete(pq)
			doc, berr := parquet.build(pq)
			testing.expectf(t, berr == nil, "dict RLE bw=%d n=%d err=%v", bw, n, berr)
			if berr == nil {
				for i in 0 ..< n {
					num := tape.binary_number_value(doc.src, doc.nodes[1 + i * 2 + 1])
					want := i64(src_vals[i] * 3 + 1)
					testing.expectf(t, num.kind == .Int && i64(num.bits) == want, "dict RLE mismatch bw=%d n=%d i=%d", bw, n, i)
				}
				tape.destroy(&doc)
			}
			testing.expectf(t, parquet.validate(pq) == nil, "dict RLE validate bw=%d n=%d failed", bw, n)

			// Boolean RLE direct fill for bw=1.
			if bw == 1 {
				pay := make([dynamic]u8); defer delete(pay)
				append_u32le(&pay, u32(len(dp) - 1))
				append(&pay, ..dp[1:])
				pg := make_page_v1_raw(pay[:], i32(n), .Rle); defer delete(pg)
				belem := parquet.Schema_Element{name = "b", has_type = true, phys_type = .Boolean, repetition = .Required}
				bschema := [2]parquet.Schema_Element{{name = "schema", num_children = 1, has_children = true}, belem}
				bpath := [1]string{"b"}
				bchunks := [1]Raw_Column_Spec{{elem = belem, path = bpath[:], num_values = i64(n), pages = pg}}
				bpq := assemble_parquet_file(bschema[:], i64(n), bchunks[:]); defer delete(bpq)
				bdoc, bberr := parquet.build(bpq)
				testing.expectf(t, bberr == nil, "bool RLE n=%d failed: %v", n, bberr)
				if bberr == nil {
					for i in 0 ..< n {
						want := tape.Kind.True if src_vals[i] != 0 else tape.Kind.False
						testing.expectf(t, bdoc.nodes[1 + i * 2 + 1].kind == want, "bool RLE mismatch n=%d i=%d", n, i)
					}
					tape.destroy(&bdoc)
				}
			}
		}
	}

	// Single-run RLE def-level shortcut: all non-null and all null.
	elem := parquet.Schema_Element{name = "v", has_type = true, phys_type = .Int32, repetition = .Optional}
	schema := [2]parquet.Schema_Element{{name = "schema", num_children = 1, has_children = true}, elem}
	path := [1]string{"v"}
	for all_null in ([?]bool{false, true}) {
		pay := make([dynamic]u8); defer delete(pay)
		def_rle := make([dynamic]u8); defer delete(def_rle)
		append_rle_run_u32(&def_rle, 17, 0 if all_null else 1, 1)
		append_u32le(&pay, u32(len(def_rle)))
		append(&pay, ..def_rle[:])
		if !all_null {
			for i in 0 ..< 17 { append_i32le(&pay, i32(i * 10)) }
		}
		pg := make_page_v1_raw(pay[:], 17, .Plain); defer delete(pg)
		chunks := [1]Raw_Column_Spec{{elem = elem, path = path[:], num_values = 17, pages = pg}}
		pq := assemble_parquet_file(schema[:], 17, chunks[:]); defer delete(pq)
		testing.expect(t, parquet.validate(pq) == nil)
		doc, berr := parquet.build(pq)
		testing.expectf(t, berr == nil, "def shortcut all_null=%v err=%v", all_null, berr)
		if berr == nil {
			for i in 0 ..< 17 {
				nd := doc.nodes[1 + i * 2 + 1]
				if all_null {
					testing.expect(t, nd.kind == .Null)
				} else {
					testing.expect(t, nd.kind == .Number)
					num := tape.binary_number_value(doc.src, nd)
					testing.expect(t, num.kind == .Int && i64(num.bits) == i64(i * 10))
				}
			}
			tape.destroy(&doc)
		}
	}
}

@(test)
parquet_bss_widths_4_and_8 :: proc(t: ^testing.T) {
	testkit.deadline(t)

	for n in ([?]int{0, 1, 7, 15, 16, 17, 31, 32, 33, 100}) {
		// width = 4 (FLOAT)
		{
			pay := make([]u8, n * 4); defer delete(pay)
			want := make([]f32, n); defer delete(want)
			for i in 0 ..< n {
				v := f32(i) * 1.25 - 7.5
				want[i] = v
				b := transmute(u32)v
				for k in 0 ..< 4 { pay[k * n + i] = u8(b >> uint(k * 8)) }
			}
			pg := make_page_v1_raw(pay, i32(n), .Byte_Stream_Split); defer delete(pg)
			elem := parquet.Schema_Element{name = "f", has_type = true, phys_type = .Float, repetition = .Required}
			schema := [2]parquet.Schema_Element{{name = "schema", num_children = 1, has_children = true}, elem}
			path := [1]string{"f"}
			chunks := [1]Raw_Column_Spec{{elem = elem, path = path[:], num_values = i64(n), pages = pg}}
			pq := assemble_parquet_file(schema[:], i64(n), chunks[:]); defer delete(pq)
			doc, err := parquet.build(pq)
			testing.expectf(t, err == nil, "BSS f32 n=%d err=%v", n, err)
			if err == nil {
				for i in 0 ..< n {
					num := tape.binary_number_value(doc.src, doc.nodes[1 + i * 2 + 1])
					testing.expectf(t, num.kind == .Float && transmute(f64)num.bits == f64(want[i]), "BSS f32 n=%d i=%d", n, i)
				}
				tape.destroy(&doc)
			}
		}
		// width = 8 (DOUBLE)
		{
			pay := make([]u8, n * 8); defer delete(pay)
			want := make([]f64, n); defer delete(want)
			for i in 0 ..< n {
				v := f64(i) * 0.375 - 123.5
				want[i] = v
				b := transmute(u64)v
				for k in 0 ..< 8 { pay[k * n + i] = u8(b >> uint(k * 8)) }
			}
			pg := make_page_v1_raw(pay, i32(n), .Byte_Stream_Split); defer delete(pg)
			elem := parquet.Schema_Element{name = "d", has_type = true, phys_type = .Double, repetition = .Required}
			schema := [2]parquet.Schema_Element{{name = "schema", num_children = 1, has_children = true}, elem}
			path := [1]string{"d"}
			chunks := [1]Raw_Column_Spec{{elem = elem, path = path[:], num_values = i64(n), pages = pg}}
			pq := assemble_parquet_file(schema[:], i64(n), chunks[:]); defer delete(pq)
			doc, err := parquet.build(pq)
			testing.expectf(t, err == nil, "BSS f64 n=%d err=%v", n, err)
			if err == nil {
				for i in 0 ..< n {
					num := tape.binary_number_value(doc.src, doc.nodes[1 + i * 2 + 1])
					testing.expectf(t, num.kind == .Float && transmute(f64)num.bits == want[i], "BSS f64 n=%d i=%d", n, i)
				}
				tape.destroy(&doc)
			}
		}
	}
}

@(test)
parquet_delta_edge_cases :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Encode DELTA_BINARY_PACKED directly via parquet.write with use_delta=true covering bw=0, bw=32, bw=56, negative deltas, wrap.
	make_i64_doc :: proc(vals: []i64) -> tape.Document {
		slab := make([dynamic]u8)
		nodes := make([dynamic]tape.Node)
		append(&nodes, tape.Node{n = u32(1 + len(vals) * 3), kind = .Array, role = .Value, spelling = u16(min(len(vals), int(tape.MAX_CHILDREN)))})
		klo := u64(len(slab))
		append(&slab, "v")
		for v in vals {
			append(&nodes, tape.Node{n = 3, kind = .Object, role = .Value, spelling = 1})
			append(&nodes, tape.Node{lo = klo, n = 1, kind = .String, role = .Key})
			vlo := u64(len(slab))
			raw: [8]u8
			intrinsics.unaligned_store((^i64le)(&raw[0]), i64le(v))
			append(&slab, ..raw[:])
			append(&nodes, tape.Node{lo = vlo, n = 8, kind = .Number, role = .Value, spelling = tape.BIN_NUM_I64})
		}
		return tape.Document{
			src = slab[:], nodes = nodes[:], format = parquet.as(.Parquet),
			flags = {.Owns_Src}, root_close = u64(len(slab)), allocator = context.allocator,
		}
	}

	cases := [][]i64{
		// bw = 0 arithmetic progression (constant +7, then -3)
		make([]i64, 150),
		// bw = 56/63 large alternating jumps
		make([]i64, 70),
		// Negative + wrapping near i64 min/max
		make([]i64, 35),
	}
	defer { for c in cases { delete(c) } }
	for i in 0 ..< len(cases[0]) { cases[0][i] = 1000 + i64(i) * 7 }
	for i in 0 ..< len(cases[1]) {
		step := i64(1 << 55) if (i & 1) == 0 else -i64(1 << 55)
		cases[1][i] = step if i != 0 else 0
	}
	for i in 0 ..< len(cases[2]) {
		cases[2][i] = min(i64) + i64(i * 100) if (i & 1) == 0 else max(i64) - i64(i * 100)
	}

	for vals, ci in cases {
		doc := make_i64_doc(vals)
		defer tape.destroy(&doc)
		pq, _, werr := parquet.write(&doc, .Parquet, {}, {codec = .Uncompressed, use_delta = true})
		testing.expectf(t, werr == nil, "delta write case %d err=%v", ci, werr)
		if werr != nil { continue }
		defer delete(pq)
		rt, rerr := parquet.build(pq)
		testing.expectf(t, rerr == nil, "delta read case %d err=%v", ci, rerr)
		if rerr != nil { continue }
		defer tape.destroy(&rt)
		for v, i in vals {
			num := tape.binary_number_value(rt.src, rt.nodes[1 + i * 2 + 1])
			testing.expectf(t, num.kind == .Int && i64(num.bits) == v, "delta mismatch case=%d i=%d got=%v want=%d", ci, i, i64(num.bits), v)
		}
	}
}

@(test)
parquet_snappy_overlapping_and_corrupt :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Build raw Snappy block with overlapping copy offsets 1..8 and round-trip through parquet.build.
	check_snappy_raw :: proc(t: ^testing.T, comp: []u8, want: []u8, expect_ok: bool, label: string) {
		pg := make_page_v1_raw(comp, i32(len(want)), .Plain, uncomp_size = len(want)); defer delete(pg)
		elem := parquet.Schema_Element{name = "b", has_type = true, phys_type = .Fixed_Len_Byte_Array, type_length = 1, repetition = .Required}
		schema := [2]parquet.Schema_Element{{name = "schema", num_children = 1, has_children = true}, elem}
		path := [1]string{"b"}
		chunks := [1]Raw_Column_Spec{{elem = elem, path = path[:], codec = .Snappy, num_values = i64(len(want)), pages = pg}}
		pq := assemble_parquet_file(schema[:], i64(len(want)), chunks[:]); defer delete(pq)
		doc, err := parquet.build(pq)
		if !expect_ok {
			testing.expectf(t, err != nil, "snappy %s expected error", label)
			return
		}
		testing.expectf(t, err == nil, "snappy %s err=%v", label, err)
		if err == nil {
			for i in 0 ..< len(want) {
				nd := doc.nodes[1 + i * 2 + 1]
				testing.expectf(t, nd.n == 1 && doc.src[nd.lo] == want[i], "snappy %s mismatch at %d", label, i)
			}
			tape.destroy(&doc)
		}
	}

	// Test every overlapping period 1..8 with length 29.
	for off in 1 ..= 8 {
		comp := make([dynamic]u8); defer delete(comp)
		want := make([dynamic]u8); defer delete(want)
		for i in 0 ..< off { append(&want, u8('A' + i)) }
		for i in 0 ..< 29 { append(&want, want[i]) }
		tw_uvarint(&comp, u64(len(want)))
		// literal of length `off`
		append(&comp, u8((off - 1) << 2))
		for i in 0 ..< off { append(&comp, u8('A' + i)) }
		// copy-2 with length 29, offset `off`
		append(&comp, u8(2 | ((29 - 1) << 2)), u8(off), 0)
		check_snappy_raw(t, comp[:], want[:], true, "overlap")
	}

	// Corrupt offset (offset > cur)
	check_snappy_raw(t, []u8{5, 0x00, 'X', 0x01, 5}, []u8{0, 0, 0, 0, 0}, false, "oob_off")
	// Truncated copy-4 offset
	check_snappy_raw(t, []u8{4, 0x00, 'X', 0x03, 1, 0}, []u8{0, 0, 0, 0}, false, "trunc_copy4")
}

@(test)
parquet_direct_numeric_predicates :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Build a 3-col table: i32 (signed), i64 (signed), f64 (incl. NaN at i=5 and explicit 0.0 at i=11).
	n := 12
	i32_pay := make([dynamic]u8); defer delete(i32_pay)
	i64_pay := make([dynamic]u8); defer delete(i64_pay)
	f64_pay := make([dynamic]u8); defer delete(f64_pay)
	for i in 0 ..< n {
		append_i32le(&i32_pay, i32(i * 10 - 50))
		append_i64le(&i64_pay, i64(i * 100 - 500))
		fv := f64(i) - 5.0
		if i == 5 { fv = transmute(f64)u64(0x7FF8_0000_0000_0000) } // NaN
		if i == 11 { fv = 0.0 } // explicit non-NaN 0.0
		append_i64le(&f64_pay, transmute(i64)fv)
	}
	pg_i32 := make_page_v1_raw(i32_pay[:], i32(n), .Plain); defer delete(pg_i32)
	pg_i64 := make_page_v1_raw(i64_pay[:], i32(n), .Plain); defer delete(pg_i64)
	pg_f64 := make_page_v1_raw(f64_pay[:], i32(n), .Plain); defer delete(pg_f64)

	e0 := parquet.Schema_Element{name = "a", has_type = true, phys_type = .Int32, repetition = .Required}
	e1 := parquet.Schema_Element{name = "b", has_type = true, phys_type = .Int64, repetition = .Required}
	e2 := parquet.Schema_Element{name = "c", has_type = true, phys_type = .Double, repetition = .Required}
	schema := [4]parquet.Schema_Element{{name = "schema", num_children = 3, has_children = true}, e0, e1, e2}
	p0, p1, p2 := [1]string{"a"}, [1]string{"b"}, [1]string{"c"}
	chunks := [3]Raw_Column_Spec{
		{elem = e0, path = p0[:], num_values = i64(n), pages = pg_i32},
		{elem = e1, path = p1[:], num_values = i64(n), pages = pg_i64},
		{elem = e2, path = p2[:], num_values = i64(n), pages = pg_f64},
	}
	pq := assemble_parquet_file(schema[:], i64(n), chunks[:]); defer delete(pq)

	count_rows :: proc(pq: []u8, preds: []tape.Col_Pred) -> (int, tape.Error) {
		cnt := 0
		sink :: proc(ctx: rawptr, b: ^tape.Column_Batch) -> bool {
			c := (^int)(ctx)
			if len(b.row_mask) == 0 {
				c^ += b.nrows
			} else {
				for m in b.row_mask { if m { c^ += 1 } }
			}
			return true
		}
		flt := tape.Col_Filter{preds = preds, filter_rows = true}
		cols := [1]tape.Batch_Col{{name = "a"}}
		_, err := parquet.agg_scan_rgs(pq, 0, -1, &flt, .Parquet, {}, cols[:], sink, &cnt)
		return cnt, err
	}

	c1, e_1 := count_rows(pq, []tape.Col_Pred{{column = "a", op = .Ge, value = i64(10)}})
	testing.expect(t, e_1 == nil && c1 == 6) // i=6..11
	c2, e_2 := count_rows(pq, []tape.Col_Pred{{column = "b", op = .Lt, value = i64(-200)}})
	testing.expect(t, e_2 == nil && c2 == 3)
	// NaN != 0.0 is true; explicit 0.0 at i=11 is false -> 11 of 12 rows.
	c3, e_3 := count_rows(pq, []tape.Col_Pred{{column = "c", op = .Ne, value = f64(0.0)}})
	testing.expectf(t, e_3 == nil && c3 == 11, "NaN != 0.0 count=%d err=%v", c3, e_3)
	// NaN == 0.0 is false; explicit 0.0 at i=11 is true -> 1 of 12 rows.
	c4, e_4 := count_rows(pq, []tape.Col_Pred{{column = "c", op = .Eq, value = f64(0.0)}})
	testing.expectf(t, e_4 == nil && c4 == 1, "NaN == 0.0 count=%d err=%v", c4, e_4)
	// Multi-column AND chaining
	c5, e_5 := count_rows(pq, []tape.Col_Pred{
		{column = "a", op = .Ge, value = i64(-20)},
		{column = "b", op = .Le, value = i64(200)},
		{column = "c", op = .Gt, value = f64(-1.0)},
	})
	// i=5 is NaN -> false; i=6 -> a=10, b=100, c=1.0; i=7 -> a=20, b=200, c=2.0 -> 2 rows
	testing.expectf(t, e_5 == nil && c5 == 2, "AND chain count=%d err=%v", c5, e_5)
}

// ---------------------------------------------------------------------------
// Phase 3 Closure Tests
// ---------------------------------------------------------------------------

@(test)
parquet_validate_only_all_encodings_and_records_validate :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Minimal DELTA_BINARY_PACKED i32 encoder (single block, bw=0 or bw=16) for Phase 3 validate_only tests.
	encode_dbp_i32_local :: proc(vals: []i32) -> []u8 {
		out := make([dynamic]u8)
		tw_uvarint(&out, 128)
		tw_uvarint(&out, 4)
		tw_uvarint(&out, u64(len(vals)))
		tw_zz64(&out, i64(vals[0]))
		min_d := max(i32)
		for i in 1 ..< len(vals) {
			d := vals[i] - vals[i - 1]
			if d < min_d { min_d = d }
		}
		tw_zz64(&out, i64(min_d))
		// Check if all adjusted deltas fit in 0 bits; otherwise pack with 16 bits.
		bw := u8(0)
		for i in 1 ..< len(vals) {
			if u32(vals[i] - vals[i - 1]) - u32(min_d) != 0 { bw = 16; break }
		}
		mbs := (len(vals) - 1 + 31) / 32
		append(&out, bw, bw, bw, bw)
		if bw > 0 {
			for m in 0 ..< mbs {
				for j in 0 ..< 32 {
					idx := 1 + m * 32 + j
					adj := u32(vals[idx] - vals[idx - 1]) - u32(min_d) if idx < len(vals) else 0
					append(&out, u8(adj), u8(adj >> 8))
				}
			}
		}
		return out[:]
	}

	// 1. DELTA_BINARY_PACKED (INT32 & INT64): valid, trailing byte, bad bw, and budget.memory parity.
	{
		vals32 := make([]i32, 40); defer delete(vals32)
		for i in 0 ..< len(vals32) { vals32[i] = i32(i * 7 - 100) }
		raw := encode_dbp_i32_local(vals32); defer delete(raw)
		pg := make_page_v1_raw(raw, i32(len(vals32)), .Delta_Binary_Packed); defer delete(pg)
		elem := parquet.Schema_Element{name = "x", has_type = true, phys_type = .Int32, repetition = .Required}
		schema := [2]parquet.Schema_Element{{name = "schema", num_children = 1, has_children = true}, elem}
		path := [1]string{"x"}
		pq := assemble_parquet_file(schema[:], i64(len(vals32)), {{elem = elem, path = path[:], num_values = i64(len(vals32)), pages = pg}})
		defer delete(pq)
		testing.expect_value(t, parquet.validate(pq), nil)
		r := parquet.records_open(pq); defer tape.destroy_records(&r)
		out: [2]tape.Record
		testing.expect_value(t, parquet.records_validate(&r, out[:]), 0)
		testing.expect_value(t, r.index, u64(len(vals32)))
		testing.expect_value(t, r.err, nil)
		// Tiny budget.memory must return Exceeded(.Memory) on validate too.
		err_mem := parquet.validate(pq, opts = {budget = {memory = 64}})
		ex, is_ex := err_mem.(tape.Exceeded)
		testing.expectf(t, is_ex && ex.kind == .Memory, "expected Memory exceeded for DELTA validate, got %v", err_mem)
		// Trailing garbage byte must fail validate & records_validate.
		bad_raw := make([dynamic]u8); defer delete(bad_raw)
		append(&bad_raw, ..raw); append(&bad_raw, 0xFF)
		bad_pg := make_page_v1_raw(bad_raw[:], i32(len(vals32)), .Delta_Binary_Packed); defer delete(bad_pg)
		bad_pq := assemble_parquet_file(schema[:], i64(len(vals32)), {{elem = elem, path = path[:], num_values = i64(len(vals32)), pages = bad_pg}})
		defer delete(bad_pq)
		testing.expect(t, parquet.validate(bad_pq) != nil)
		rb := parquet.records_open(bad_pq); defer tape.destroy_records(&rb)
		testing.expect_value(t, parquet.records_validate(&rb, out[:]), 1)
	}

	// 2. BYTE_STREAM_SPLIT (DOUBLE): valid, wrong length, and budget.memory parity.
	{
		n := 16
		bss := make([]u8, n * 8); defer delete(bss)
		for i in 0 ..< n {
			bits := transmute(u64)(f64(i) * 0.5)
			for b in 0 ..< 8 { bss[b * n + i] = u8(bits >> uint(b * 8)) }
		}
		pg := make_page_v1_raw(bss, i32(n), .Byte_Stream_Split); defer delete(pg)
		elem := parquet.Schema_Element{name = "d", has_type = true, phys_type = .Double, repetition = .Required}
		schema := [2]parquet.Schema_Element{{name = "schema", num_children = 1, has_children = true}, elem}
		path := [1]string{"d"}
		pq := assemble_parquet_file(schema[:], i64(n), {{elem = elem, path = path[:], num_values = i64(n), pages = pg}})
		defer delete(pq)
		testing.expect_value(t, parquet.validate(pq), nil)
		r := parquet.records_open(pq); defer tape.destroy_records(&r)
		out: [2]tape.Record
		testing.expect_value(t, parquet.records_validate(&r, out[:]), 0)
		testing.expect_value(t, r.index, u64(n))
		// Budget.memory < 16*8 must reject.
		err_mem := parquet.validate(pq, opts = {budget = {memory = 64}})
		ex, is_ex := err_mem.(tape.Exceeded)
		testing.expectf(t, is_ex && ex.kind == .Memory, "expected Memory exceeded for BSS validate, got %v", err_mem)
		// Truncated payload must fail.
		bad_pg := make_page_v1_raw(bss[:len(bss) - 1], i32(n), .Byte_Stream_Split); defer delete(bad_pg)
		bad_pq := assemble_parquet_file(schema[:], i64(n), {{elem = elem, path = path[:], num_values = i64(n), pages = bad_pg}})
		defer delete(bad_pq)
		testing.expect(t, parquet.validate(bad_pq) != nil)
	}

	// 3. DELTA_LENGTH_BYTE_ARRAY (UTF-8): valid, invalid UTF-8 strict vs lax, trailing byte.
	{
		strs := [4]string{"alpha", "beta", "gamma", "delta"}
		lens := [4]i32{5, 4, 5, 5}
		raw := encode_dbp_i32_local(lens[:]); defer delete(raw)
		pay := make([dynamic]u8); defer delete(pay)
		append(&pay, ..raw)
		for s in strs { append(&pay, ..transmute([]u8)s) }
		pg := make_page_v1_raw(pay[:], 4, .Delta_Length_Byte_Array); defer delete(pg)
		elem := parquet.Schema_Element{
			name = "s", has_type = true, phys_type = .Byte_Array,
			repetition = .Required, converted = .Utf8, logical = {kind = .String},
		}
		schema := [2]parquet.Schema_Element{{name = "schema", num_children = 1, has_children = true}, elem}
		path := [1]string{"s"}
		pq := assemble_parquet_file(schema[:], 4, {{elem = elem, path = path[:], num_values = 4, pages = pg}})
		defer delete(pq)
		testing.expect_value(t, parquet.validate(pq), nil)
		// Corrupt UTF-8 byte in place.
		bad_pay := make([dynamic]u8); defer delete(bad_pay)
		append(&bad_pay, ..pay[:]); bad_pay[len(raw)] = 0xFF
		bad_pg := make_page_v1_raw(bad_pay[:], 4, .Delta_Length_Byte_Array); defer delete(bad_pg)
		bad_pq := assemble_parquet_file(schema[:], 4, {{elem = elem, path = path[:], num_values = 4, pages = bad_pg}})
		defer delete(bad_pq)
		testing.expect(t, parquet.validate(bad_pq) != nil)
		testing.expect_value(t, parquet.validate(bad_pq, opts = {tolerate = {.Invalid_Utf8}}), nil)
		// Trailing byte fails even under lax UTF-8.
		trail_pay := make([dynamic]u8); defer delete(trail_pay)
		append(&trail_pay, ..pay[:]); append(&trail_pay, 0x41)
		trail_pg := make_page_v1_raw(trail_pay[:], 4, .Delta_Length_Byte_Array); defer delete(trail_pg)
		trail_pq := assemble_parquet_file(schema[:], 4, {{elem = elem, path = path[:], num_values = 4, pages = trail_pg}})
		defer delete(trail_pq)
		testing.expect(t, parquet.validate(trail_pq, opts = {tolerate = {.Invalid_Utf8}}) != nil)
	}

	// 4. Boolean RLE (v1 len-prefixed) & BIT_PACKED: valid + truncated.
	{
		bool_rle := make([dynamic]u8); defer delete(bool_rle)
		bits := [8]u32{1, 0, 1, 1, 0, 0, 1, 0}
		append_bitpack_run_u32(&bool_rle, bits[:], 1)
		prefixed := make([dynamic]u8); defer delete(prefixed)
		append_i32le(&prefixed, i32(len(bool_rle)))
		append(&prefixed, ..bool_rle[:])
		pg_rle := make_page_v1_raw(prefixed[:], 8, .Rle); defer delete(pg_rle)
		elem := parquet.Schema_Element{name = "b", has_type = true, phys_type = .Boolean, repetition = .Required}
		schema := [2]parquet.Schema_Element{{name = "schema", num_children = 1, has_children = true}, elem}
		path := [1]string{"b"}
		pq_rle := assemble_parquet_file(schema[:], 8, {{elem = elem, path = path[:], num_values = 8, pages = pg_rle}})
		defer delete(pq_rle)
		testing.expect_value(t, parquet.validate(pq_rle), nil)

		bp_raw := [1]u8{0b10110010}
		pg_bp := make_page_v1_raw(bp_raw[:], 8, .Bit_Packed); defer delete(pg_bp)
		pq_bp := assemble_parquet_file(schema[:], 8, {{elem = elem, path = path[:], num_values = 8, pages = pg_bp}})
		defer delete(pq_bp)
		testing.expect_value(t, parquet.validate(pq_bp), nil)
		pg_bp_bad := make_page_v1_raw(nil, 8, .Bit_Packed); defer delete(pg_bp_bad)
		pq_bp_bad := assemble_parquet_file(schema[:], 8, {{elem = elem, path = path[:], num_values = 8, pages = pg_bp_bad}})
		defer delete(pq_bp_bad)
		testing.expect(t, parquet.validate(pq_bp_bad) != nil)
	}

	// 5. UUID FLBA(16) zero-copy validate.
	{
		n := 6
		raw := make([]u8, n * 16); defer delete(raw)
		for i in 0 ..< len(raw) { raw[i] = u8(i * 13 + 3) }
		pg := make_page_v1_raw(raw, i32(n), .Plain); defer delete(pg)
		elem := parquet.Schema_Element{
			name = "u", has_type = true, phys_type = .Fixed_Len_Byte_Array,
			type_length = 16, repetition = .Required, logical = {kind = .Uuid},
		}
		schema := [2]parquet.Schema_Element{{name = "schema", num_children = 1, has_children = true}, elem}
		path := [1]string{"u"}
		pq := assemble_parquet_file(schema[:], i64(n), {{elem = elem, path = path[:], num_values = i64(n), pages = pg}})
		defer delete(pq)
		testing.expect_value(t, parquet.validate(pq), nil)
		bad_pg := make_page_v1_raw(raw[:len(raw) - 1], i32(n), .Plain); defer delete(bad_pg)
		bad_pq := assemble_parquet_file(schema[:], i64(n), {{elem = elem, path = path[:], num_values = i64(n), pages = bad_pg}})
		defer delete(bad_pq)
		testing.expect(t, parquet.validate(bad_pq) != nil)
	}
}

@(test)
parquet_dict_bitpack_filter_and_projected_preds :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Dictionary bit-packed runs across widths 1, 2, 3, 4, 5, 9 (exercises `unpack_bits_8_u32` inside `rle_filter_dict_stream`).
	for bw in ([6]u8{1, 2, 3, 4, 5, 9}) {
		n := 24
		dnv := int(min(u64(1) << bw, 32))
		dict_pay := make([dynamic]u8); defer delete(dict_pay)
		for i in 0 ..< dnv { append_i32le(&dict_pay, i32(i * 10)) }
		dict_pg := make_dict_page_raw(dict_pay[:], i32(dnv)); defer delete(dict_pg)

		ids := make([]u32, n); defer delete(ids)
		expected_hits := 0
		for i in 0 ..< n {
			ids[i] = u32((i * 7 + 1) % dnv)
			if i32(ids[i] * 10) >= 20 { expected_hits += 1 }
		}
		dp := make([dynamic]u8); defer delete(dp)
		append(&dp, bw)
		append_bitpack_run_u32(&dp, ids, bw)
		data_pg := make_page_v1_raw(dp[:], i32(n), .Rle_Dictionary); defer delete(data_pg)
		pages := make([dynamic]u8); defer delete(pages)
		append(&pages, ..dict_pg); drel := i64(len(pages)); append(&pages, ..data_pg)

		// Also include a plain INT32 column `p` to test projected + unprojected numeric preds & masked emit.
		p_pay := make([dynamic]u8); defer delete(p_pay)
		for i in 0 ..< n { append_i32le(&p_pay, i32(i)) }
		p_pg := make_page_v1_raw(p_pay[:], i32(n), .Plain); defer delete(p_pg)

		e0 := parquet.Schema_Element{name = "k", has_type = true, phys_type = .Int32, repetition = .Required}
		e1 := parquet.Schema_Element{name = "p", has_type = true, phys_type = .Int32, repetition = .Required}
		schema := [3]parquet.Schema_Element{{name = "schema", num_children = 2, has_children = true}, e0, e1}
		p0, p1 := [1]string{"k"}, [1]string{"p"}
		pq := assemble_parquet_file(schema[:], i64(n), {
			{elem = e0, path = p0[:], num_values = i64(n), pages = pages[:], has_dict = true, dict_rel = 0, data_rel = drel},
			{elem = e1, path = p1[:], num_values = i64(n), pages = p_pg},
		})
		defer delete(pq)

		// Dict filter with projected `k` + `p` (writes `out_ids` and exercises `skip_masked_nodes`).
		{
			Cnt :: struct { rows: int, p_sum: i64 }
			sink :: proc(ctx: rawptr, b: ^tape.Column_Batch) -> bool {
				c := (^Cnt)(ctx)
				for m, i in b.row_mask {
					if m {
						c.rows += 1
						pv := b.src[b.cols[1][i].lo:][:4]
						c.p_sum += i64(i32(intrinsics.unaligned_load((^i32le)(raw_data(pv)))))
					}
				}
				return true
			}
			preds := [2]tape.Col_Pred{
				{column = "k", op = .Ge, value = i64(20)},
				{column = "p", op = .Lt, value = i64(18)},
			}
			cols := [2]tape.Batch_Col{{name = "k"}, {name = "p"}}
			flt := tape.Col_Filter{preds = preds[:], filter_rows = true}
			cnt: Cnt
			handled, err := parquet.agg_scan_rgs(pq, 0, -1, &flt, .Parquet, {}, cols[:], sink, &cnt)
			testing.expectf(t, handled && err == nil, "bw=%d handled=%v err=%v", bw, handled, err)
			want_rows, want_sum := 0, i64(0)
			for i in 0 ..< n {
				if i32(ids[i] * 10) >= 20 && i < 18 { want_rows += 1; want_sum += i64(i) }
			}
			testing.expectf(t, cnt.rows == want_rows && cnt.p_sum == want_sum, "bw=%d got (%d,%d) want (%d,%d)", bw, cnt.rows, cnt.p_sum, want_rows, want_sum)
		}

		// Projected PLAIN numeric filter (`p >= 10` while projecting `["p", "k"]`) and unprojected (`["k"]`).
		{
			count_agg :: proc(pq: []u8, cols: []tape.Batch_Col, preds: []tape.Col_Pred) -> (int, tape.Error) {
				cnt := 0
				sink :: proc(ctx: rawptr, b: ^tape.Column_Batch) -> bool {
					c := (^int)(ctx)
					for m in b.row_mask { if m { c^ += 1 } }
					return true
				}
				flt := tape.Col_Filter{preds = preds, filter_rows = true}
				_, err := parquet.agg_scan_rgs(pq, 0, -1, &flt, .Parquet, {}, cols, sink, &cnt)
				return cnt, err
			}
			preds := [1]tape.Col_Pred{{column = "p", op = .Ge, value = i64(10)}}
			c_proj, e_proj := count_agg(pq, []tape.Batch_Col{{name = "p"}, {name = "k"}}, preds[:])
			c_unproj, e_unproj := count_agg(pq, []tape.Batch_Col{{name = "k"}}, preds[:])
			testing.expectf(t, e_proj == nil && e_unproj == nil && c_proj == n - 10 && c_unproj == n - 10,
				"bw=%d proj=(%d,%v) unproj=(%d,%v)", bw, c_proj, e_proj, c_unproj, e_unproj)
		}
		_ = expected_hits
	}
}

@(test)
parquet_records_fast_filtered_and_skip_rgs_footer :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Multi-row Parquet built via `parquet.write`, scanned via `records_scan` with `filter_rows` + fast flat demand.
	src_doc: tape.Document
	{
		slab := make([dynamic]u8)
		nodes := make([dynamic]tape.Node)
		append(&nodes, tape.Node{n = u32(1 + 64 * 5), kind = .Array, role = .Value, spelling = 64})
		k_id := u64(len(slab)); append(&slab, "id")
		k_nm := u64(len(slab)); append(&slab, "name")
		for i in 0 ..< 64 {
			append(&nodes, tape.Node{n = 5, kind = .Object, role = .Value, spelling = 2})
			append(&nodes, tape.Node{lo = k_id, n = 2, kind = .String, role = .Key})
			vlo := u64(len(slab))
			raw: [8]u8
			intrinsics.unaligned_store((^i64le)(&raw[0]), i64le(i64(i)))
			append(&slab, ..raw[:])
			append(&nodes, tape.Node{lo = vlo, n = 8, kind = .Number, role = .Value, spelling = tape.BIN_NUM_I64})
			append(&nodes, tape.Node{lo = k_nm, n = 4, kind = .String, role = .Key})
			slo := u64(len(slab)); append(&slab, "row")
			append(&nodes, tape.Node{lo = slo, n = 3, kind = .String, role = .Value})
		}
		src_doc = {
			src = slab[:], nodes = nodes[:], format = parquet.as(.Parquet),
			flags = {.Owns_Src}, root_close = u64(len(slab)), allocator = context.allocator,
		}
	}
	defer tape.destroy(&src_doc)
	pq, _, werr := parquet.write(&src_doc, .Parquet, {}, {row_group_rows = 16, codec = .Uncompressed})
	testing.expect_value(t, werr, nil)
	defer delete(pq)

	// Selective footer: `extract_schema_and_metadata`, `count_rows`, `row_group_count`.
	elems, kvs, ex_err := parquet.extract_schema_and_metadata(pq)
	testing.expect_value(t, ex_err, nil)
	defer parquet.destroy_schema_elements(elems)
	defer parquet.destroy_key_value_metadata(kvs)
	testing.expect(t, len(elems) > 1)

	rc, rc_err := parquet.count_rows(pq)
	rgc, rgc_err := parquet.row_group_count(pq)
	testing.expectf(t, rc_err == nil && rc == 64 && rgc_err == nil && rgc == 4, "rc=%d(%v) rgc=%d(%v)", rc, rc_err, rgc, rgc_err)

	// `records_scan` with `records_open_range` + `Col_Filter` on `id >= 40` (RG 0/1 dead, RG 2 partial, RG 3 full).
	p_id := [1]tape.Step{tape.Name("id")}
	p_name := [1]tape.Step{tape.Name("name")}
	dem, derr := tape.demand_of([][]tape.Step{p_id[:], p_name[:]})
	testing.expect_value(t, derr, nil)
	defer tape.destroy(&dem)

	preds := [1]tape.Col_Pred{{column = "id", op = .Ge, value = i64(40)}}
	flt := tape.Col_Filter{preds = preds[:], filter_rows = true}
	r := parquet.records_open_range(pq, 0, -1, &flt)
	defer tape.destroy_records(&r)

	recs: [16]tape.Record
	docs: [16]tape.Document
	total := 0
	for {
		n := parquet.records_scan(&r, &dem, recs[:], docs[:])
		for i in 0 ..< n {
			testing.expect_value(t, recs[i].err, nil)
			rd := tape.Reader{doc = &docs[i]}
			id_node, p, _ := tape.answer(rd, 0, 0)
			testing.expect_value(t, p, tape.Presence.Found)
			nv, nok := tape.node_number(&docs[i], id_node)
			testing.expectf(t, nok && nv.kind == .Int && i64(nv.bits) >= 40, "unexpected id=%v", nv)
		}
		total += n
		if n < len(recs) { break }
	}
	testing.expectf(t, r.err == nil && total == 24, "total=%d err=%v", total, r.err)

	// Malformed footer with mismatched RG row sum must still be refused by `count_rows` / `row_group_count`.
	{
		fmd := make([dynamic]u8); defer delete(fmd)
		last := i16(0)
		tw_i32(&fmd, &last, 1, 2)
		tw_fh(&fmd, &last, 2, 9); tw_list(&fmd, 12, 2)
		encode_schema_el(&fmd, {name = "s", num_children = 1, has_children = true})
		encode_schema_el(&fmd, {name = "c", has_type = true, phys_type = .Int32, repetition = .Required})
		tw_i64(&fmd, &last, 3, 99) // claims 99 rows
		tw_fh(&fmd, &last, 4, 9); tw_list(&fmd, 12, 1)
		rgl := i16(0)
		tw_fh(&fmd, &rgl, 1, 9); tw_list(&fmd, 12, 1)
		ccl := i16(0); tw_i64(&fmd, &ccl, 2, 4); append(&fmd, 0)
		tw_i64(&fmd, &rgl, 3, 10) // RG only has 10 rows
		append(&fmd, 0, 0)
		bad_pq := wrap_thrift_footer(fmd[:]); defer delete(bad_pq)
		_, e1 := parquet.count_rows(bad_pq)
		_, e2 := parquet.row_group_count(bad_pq)
		testing.expect(t, e1 != nil && e2 != nil)
	}
}
