package parquet_tests

import "base:intrinsics"
import "core:hash"
import "core:strings"
import "stury:formats/parquet"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"

// ============================================================================
// Shared Thrift Compact Encoders, LE / Int Formatting, and Parquet Assemblers
// ============================================================================

tw_uvarint :: proc(buf: ^[dynamic]u8, v: u64) {
	tmp: [10]u8 = ---
	n := kernel.write_uvarint_raw(&tmp[0], v)
	append(buf, ..tmp[:n])
}

tw_zz32 :: proc(buf: ^[dynamic]u8, v: i32) {
	tw_uvarint(buf, u64(u32(v << 1) ~ u32(v >> 31)))
}

tw_zz64 :: proc(buf: ^[dynamic]u8, v: i64) {
	tw_uvarint(buf, u64(v << 1) ~ u64(v >> 63))
}

tw_fh :: proc(buf: ^[dynamic]u8, last: ^i16, fid: i16, ft: u8) {
	d := fid - last^
	if d > 0 && d <= 15 {
		append(buf, (u8(d) << 4) | (ft & 0x0F))
	} else {
		append(buf, ft & 0x0F)
		tw_zz32(buf, i32(fid))
	}
	last^ = fid
}

tw_list :: proc(buf: ^[dynamic]u8, et: u8, n: int) {
	if n < 15 {
		append(buf, (u8(n) << 4) | (et & 0x0F))
	} else {
		append(buf, 0xF0 | (et & 0x0F))
		tw_uvarint(buf, u64(n))
	}
}

tw_str :: proc(buf: ^[dynamic]u8, s: string) {
	tw_uvarint(buf, u64(len(s)))
	append(buf, ..transmute([]u8)s)
}

tw_i32 :: proc(buf: ^[dynamic]u8, last: ^i16, fid: i16, v: i32) {
	tw_fh(buf, last, fid, 5)
	tw_zz32(buf, v)
}

tw_i64 :: proc(buf: ^[dynamic]u8, last: ^i16, fid: i16, v: i64) {
	tw_fh(buf, last, fid, 6)
	tw_zz64(buf, v)
}

tw_fstr :: proc(buf: ^[dynamic]u8, last: ^i16, fid: i16, s: string) {
	tw_fh(buf, last, fid, 8)
	tw_str(buf, s)
}

tw_fbytes :: proc(buf: ^[dynamic]u8, last: ^i16, fid: i16, b: []u8) {
	tw_fh(buf, last, fid, 8)
	tw_uvarint(buf, u64(len(b)))
	append(buf, ..b)
}

tw_bool :: proc(buf: ^[dynamic]u8, last: ^i16, fid: i16, v: bool) {
	tw_fh(buf, last, fid, 1 if v else 2)
}

append_u32le :: proc(buf: ^[dynamic]u8, v: u32) {
	b: [4]u8
	intrinsics.unaligned_store((^u32le)(&b[0]), u32le(v))
	append(buf, ..b[:])
}

append_i32le :: proc(buf: ^[dynamic]u8, v: i32) {
	b: [4]u8
	intrinsics.unaligned_store((^i32le)(&b[0]), i32le(v))
	append(buf, ..b[:])
}

append_i64le :: proc(buf: ^[dynamic]u8, v: i64) {
	b: [8]u8
	intrinsics.unaligned_store((^i64le)(&b[0]), i64le(v))
	append(buf, ..b[:])
}

append_f32le :: proc(buf: ^[dynamic]u8, v: f32) {
	append_u32le(buf, transmute(u32)v)
}

make_page_v1_raw :: proc(
	payload: []u8,
	num_values: i32,
	enc: parquet.Encoding,
	with_crc := false,
	crc_xor: u32 = 0,
	uncomp_size := -1,
	def_enc := parquet.Encoding.Rle,
	rep_enc := parquet.Encoding.Rle,
	alloc := context.allocator,
) -> []u8 {
	out := make([dynamic]u8, alloc)
	last := i16(0)
	tw_i32(&out, &last, 1, 0) // DATA_PAGE
	tw_i32(&out, &last, 2, i32(uncomp_size if uncomp_size >= 0 else len(payload)))
	tw_i32(&out, &last, 3, i32(len(payload)))
	if with_crc {
		tw_i32(&out, &last, 4, i32(hash.crc32(payload) ~ crc_xor))
	}
	tw_fh(&out, &last, 5, 12)
	dl := i16(0)
	tw_i32(&out, &dl, 1, num_values)
	tw_i32(&out, &dl, 2, i32(enc))
	tw_i32(&out, &dl, 3, i32(def_enc))
	tw_i32(&out, &dl, 4, i32(rep_enc))
	append(&out, 0, 0)
	append(&out, ..payload)
	return out[:]
}

make_dict_page_raw :: proc(
	payload: []u8,
	num_values: i32,
	enc := parquet.Encoding.Plain,
	uncomp_size := -1,
	alloc := context.allocator,
) -> []u8 {
	out := make([dynamic]u8, alloc)
	last := i16(0)
	tw_i32(&out, &last, 1, 2) // DICTIONARY_PAGE
	tw_i32(&out, &last, 2, i32(uncomp_size if uncomp_size >= 0 else len(payload)))
	tw_i32(&out, &last, 3, i32(len(payload)))
	tw_fh(&out, &last, 7, 12)
	dl := i16(0)
	tw_i32(&out, &dl, 1, num_values)
	tw_i32(&out, &dl, 2, i32(enc))
	append(&out, 0, 0)
	append(&out, ..payload)
	return out[:]
}

make_page_v2_raw :: proc(
	rep_bytes, def_bytes, val_bytes: []u8,
	num_values, num_nulls, num_rows: i32,
	enc: parquet.Encoding,
	is_compressed := false,
	uncomp_size := -1,
	alloc := context.allocator,
) -> []u8 {
	comp_sz := i32(len(rep_bytes) + len(def_bytes) + len(val_bytes))
	uncomp_sz := i32(uncomp_size) if uncomp_size >= 0 else comp_sz
	out := make([dynamic]u8, alloc)
	last := i16(0)
	tw_i32(&out, &last, 1, 3) // DATA_PAGE_V2
	tw_i32(&out, &last, 2, uncomp_sz)
	tw_i32(&out, &last, 3, comp_sz)
	tw_fh(&out, &last, 8, 12)
	dl := i16(0)
	tw_i32(&out, &dl, 1, num_values)
	tw_i32(&out, &dl, 2, num_nulls)
	tw_i32(&out, &dl, 3, num_rows)
	tw_i32(&out, &dl, 4, i32(enc))
	tw_i32(&out, &dl, 5, i32(len(def_bytes)))
	tw_i32(&out, &dl, 6, i32(len(rep_bytes)))
	tw_bool(&out, &dl, 7, is_compressed)
	append(&out, 0, 0)
	append(&out, ..rep_bytes)
	append(&out, ..def_bytes)
	append(&out, ..val_bytes)
	return out[:]
}

append_rle_run_u32 :: proc(out: ^[dynamic]u8, count: int, val: u32, bw: u8) {
	tw_uvarint(out, u64(count << 1))
	byte_w := int((uint(bw) + 7) >> 3)
	for k in 0 ..< byte_w {
		append(out, u8((val >> uint(8 * k)) & 0xFF))
	}
}

append_bitpack_run_u32 :: proc(out: ^[dynamic]u8, vals: []u32, bw: u8) {
	if bw == 0 || len(vals) == 0 {
		return
	}
	n := len(vals)
	ng := (n + 7) / 8
	tw_uvarint(out, u64((ng << 1) | 1))
	acc: u64 = 0
	bits: uint = 0
	mask := (u64(1) << uint(bw)) - 1 if bw < 32 else u64(0xffff_ffff)
	for i in 0 ..< ng * 8 {
		v := u64(vals[i]) & mask if i < n else 0
		acc |= v << bits
		bits += uint(bw)
		for bits >= 8 {
			append(out, u8(acc & 0xFF))
			acc >>= 8
			bits -= 8
		}
	}
	if bits > 0 {
		append(out, u8(acc & 0xFF))
	}
}

append_int_bytes :: proc(buf: ^[dynamic]u8, v: int) {
	digits: [24]u8 = ---
	n := spell.put_i64(&digits[0], i64(v))
	append(buf, ..digits[:n])
}

append_int_sb :: proc(sb: ^strings.Builder, v: int) {
	digits: [24]u8 = ---
	n := spell.put_i64(&digits[0], i64(v))
	strings.write_bytes(sb, digits[:n])
}

append_int :: proc {append_int_bytes, append_int_sb}

append_raw_footer :: proc(file: ^[dynamic]u8, fmd: []u8) {
	append(file, ..fmd)
	append_u32le(file, u32(len(fmd)))
	append(file, 'P', 'A', 'R', '1')
}

wrap_thrift_footer :: proc(fmd: []u8, alloc := context.allocator) -> []u8 {
	file := make([dynamic]u8, 0, len(fmd) + 12, alloc)
	append(&file, 'P', 'A', 'R', '1')
	append_raw_footer(&file, fmd)
	return file[:]
}

Raw_Col_Stats :: struct {
	present:    bool,
	null_count: i64,
	min_bytes:  []u8,
	max_bytes:  []u8,
	legacy:     bool, // emit legacy Thrift fields 1/2 instead of 5/6
}

Raw_Column_Spec :: struct {
	elem:       parquet.Schema_Element,
	path:       []string,
	codec:      parquet.Compression_Codec,
	num_values: i64,
	pages:      []u8, // already framed with PageHeaders
	has_dict:   bool,
	dict_rel:   i64,  // relative offset of dictionary page inside `pages`
	data_rel:   i64,  // relative offset of first data page inside `pages`
	stats:      Raw_Col_Stats,
}

Raw_RG_Spec :: struct {
	num_rows: i64,
	chunks:   []Raw_Column_Spec,
	min_i32:  []i32,  // optional per-chunk min_value for INT32 statistics (len == 0 if unused)
	max_i32:  []i32,  // optional per-chunk max_value for INT32 statistics
	has_stat: []bool, // optional per-chunk statistics toggle
}

encode_schema_el :: proc(buf: ^[dynamic]u8, se: parquet.Schema_Element) {
	last := i16(0)
	if se.has_type { tw_i32(buf, &last, 1, i32(se.phys_type)) }
	if se.type_length > 0 { tw_i32(buf, &last, 2, se.type_length) }
	if se.repetition != .None { tw_i32(buf, &last, 3, i32(se.repetition)) }
	tw_fstr(buf, &last, 4, se.name)
	if se.has_children { tw_i32(buf, &last, 5, se.num_children) }
	if se.converted != .None { tw_i32(buf, &last, 6, i32(se.converted)) }
	if se.scale != 0 { tw_i32(buf, &last, 7, se.scale) }
	if se.precision != 0 { tw_i32(buf, &last, 8, se.precision) }
	if se.logical.kind != .None {
		tw_fh(buf, &last, 10, 12)
		ll := i16(0)
		#partial switch se.logical.kind {
		case .String:
			tw_fh(buf, &ll, 1, 12); append(buf, 0)
		case .Map:
			tw_fh(buf, &ll, 2, 12); append(buf, 0)
		case .List:
			tw_fh(buf, &ll, 3, 12); append(buf, 0)
		case .Decimal:
			tw_fh(buf, &ll, 5, 12)
			dl := i16(0)
			tw_i32(buf, &dl, 1, se.logical.scale)
			tw_i32(buf, &dl, 2, se.logical.precision)
			append(buf, 0)
		case .Date:
			tw_fh(buf, &ll, 6, 12); append(buf, 0)
		case .Time, .Timestamp:
			tw_fh(buf, &ll, 7 if se.logical.kind == .Time else 8, 12)
			tl := i16(0)
			tw_bool(buf, &tl, 1, se.logical.is_utc)
			tw_fh(buf, &tl, 2, 12)
			ul := i16(0)
			ufid := i16(1)
			switch se.logical.time_unit {
			case .Millis: ufid = 1
			case .Micros: ufid = 2
			case .Nanos:  ufid = 3
			}
			tw_fh(buf, &ul, ufid, 12); append(buf, 0)
			append(buf, 0)
			append(buf, 0)
		case .Integer:
			tw_fh(buf, &ll, 10, 12)
			il := i16(0)
			tw_fh(buf, &il, 1, 3); append(buf, u8(se.logical.bit_width))
			tw_bool(buf, &il, 2, se.logical.is_signed)
			append(buf, 0)
		case .Null:
			tw_fh(buf, &ll, 11, 12); append(buf, 0)
		case .Uuid:
			tw_fh(buf, &ll, 14, 12); append(buf, 0)
		}
		append(buf, 0)
	}
	append(buf, 0)
}

assemble_multi_rg_parquet_file :: proc(
	schema: []parquet.Schema_Element,
	rgs: []Raw_RG_Spec,
	alloc := context.allocator,
	kv_meta: [][2]string = nil,
	created_by := "",
) -> []u8 {
	out := make([dynamic]u8, alloc)
	append(&out, 'P', 'A', 'R', '1')

	rg_offsets := make([][]i64, len(rgs), alloc)
	defer {
		for o in rg_offsets { delete(o, alloc) }
		delete(rg_offsets, alloc)
	}
	total_rows := i64(0)
	for rg, rgi in rgs {
		total_rows += rg.num_rows
		offs := make([]i64, len(rg.chunks), alloc)
		for c, ci in rg.chunks {
			offs[ci] = i64(len(out))
			append(&out, ..c.pages)
		}
		rg_offsets[rgi] = offs
	}

	footer := make([dynamic]u8, alloc)
	defer delete(footer)
	last := i16(0)
	tw_i32(&footer, &last, 1, 2)
	tw_fh(&footer, &last, 2, 9)
	tw_list(&footer, 12, len(schema))
	for se in schema { encode_schema_el(&footer, se) }
	tw_i64(&footer, &last, 3, total_rows)

	tw_fh(&footer, &last, 4, 9)
	tw_list(&footer, 12, len(rgs))
	for rg, rgi in rgs {
		rgl := i16(0)
		tw_fh(&footer, &rgl, 1, 9)
		tw_list(&footer, 12, len(rg.chunks))
		total_sz := i64(0)
		for c, ci in rg.chunks {
			off := rg_offsets[rgi][ci]
			total_sz += i64(len(c.pages))
			ccl := i16(0)
			tw_i64(&footer, &ccl, 2, off)
			tw_fh(&footer, &ccl, 3, 12)
			cml := i16(0)
			tw_i32(&footer, &cml, 1, i32(c.elem.phys_type))
			tw_fh(&footer, &cml, 2, 9)
			tw_list(&footer, 5, 1)
			tw_zz32(&footer, i32(parquet.Encoding.Plain))
			tw_fh(&footer, &cml, 3, 9)
			tw_list(&footer, 8, len(c.path))
			for p in c.path { tw_str(&footer, p) }
			tw_i32(&footer, &cml, 4, i32(c.codec))
			tw_i64(&footer, &cml, 5, c.num_values)
			tw_i64(&footer, &cml, 6, i64(len(c.pages)))
			tw_i64(&footer, &cml, 7, i64(len(c.pages)))
			tw_i64(&footer, &cml, 9, off + c.data_rel)
			if c.has_dict {
				tw_i64(&footer, &cml, 11, off + c.dict_rel)
			}
			if c.stats.present {
				tw_fh(&footer, &cml, 12, 12) // Statistics
				stl := i16(0)
				if c.stats.legacy {
					if len(c.stats.max_bytes) > 0 { tw_fbytes(&footer, &stl, 1, c.stats.max_bytes) }
					if len(c.stats.min_bytes) > 0 { tw_fbytes(&footer, &stl, 2, c.stats.min_bytes) }
					tw_i64(&footer, &stl, 3, c.stats.null_count)
				} else {
					tw_i64(&footer, &stl, 3, c.stats.null_count)
					if len(c.stats.max_bytes) > 0 { tw_fbytes(&footer, &stl, 5, c.stats.max_bytes) }
					if len(c.stats.min_bytes) > 0 { tw_fbytes(&footer, &stl, 6, c.stats.min_bytes) }
				}
				append(&footer, 0)
			} else if len(rg.has_stat) > ci && rg.has_stat[ci] {
				tw_fh(&footer, &cml, 12, 12) // Statistics
				stl := i16(0)
				tw_i64(&footer, &stl, 3, 0) // null_count = 0
				mx_b, mn_b: [4]u8
				intrinsics.unaligned_store((^i32le)(&mx_b[0]), i32le(rg.max_i32[ci]))
				intrinsics.unaligned_store((^i32le)(&mn_b[0]), i32le(rg.min_i32[ci]))
				tw_fbytes(&footer, &stl, 5, mx_b[:])
				tw_fbytes(&footer, &stl, 6, mn_b[:])
				append(&footer, 0)
			}
			append(&footer, 0, 0)
		}
		tw_i64(&footer, &rgl, 2, total_sz)
		tw_i64(&footer, &rgl, 3, rg.num_rows)
		append(&footer, 0)
	}
	if len(kv_meta) > 0 {
		tw_fh(&footer, &last, 5, 9)
		tw_list(&footer, 12, len(kv_meta))
		for kv in kv_meta {
			kl := i16(0)
			tw_fstr(&footer, &kl, 1, kv[0])
			tw_fstr(&footer, &kl, 2, kv[1])
			append(&footer, 0)
		}
	}
	if len(created_by) > 0 {
		tw_fstr(&footer, &last, 6, created_by)
	}
	append(&footer, 0)

	append_raw_footer(&out, footer[:])
	return out[:]
}

assemble_parquet_file :: proc(
	schema: []parquet.Schema_Element,
	num_rows: i64,
	chunks: []Raw_Column_Spec,
	alloc := context.allocator,
) -> []u8 {
	rgs := [1]Raw_RG_Spec{{num_rows = num_rows, chunks = chunks}}
	return assemble_multi_rg_parquet_file(schema, rgs[:], alloc)
}

make_raw_single_col_parquet :: proc(
	phys_type: i32,
	col_name: string,
	is_utf8: bool,
	raw_pages: []u8,
	num_rows: i64,
	alloc := context.allocator,
) -> []u8 {
	leaf := parquet.Schema_Element{
		name       = col_name,
		has_type   = true,
		phys_type  = parquet.Physical_Type(phys_type),
		repetition = .Required,
		converted  = .Utf8 if is_utf8 else .None,
	}
	schema := [2]parquet.Schema_Element{
		{name = "schema", num_children = 1, has_children = true},
		leaf,
	}
	path := [1]string{col_name}
	chunks := [1]Raw_Column_Spec{{
		elem       = leaf,
		path       = path[:],
		codec      = .Uncompressed,
		num_values = num_rows,
		pages      = raw_pages,
	}}
	return assemble_parquet_file(schema[:], num_rows, chunks[:], alloc)
}
