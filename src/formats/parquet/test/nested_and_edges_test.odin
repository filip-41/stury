package parquet_tests

import "base:intrinsics"
import "core:compress/deflate"
import "core:strings"
import "core:testing"
import "stury:host"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:lib/query"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"
import "stury:formats/parquet"
import "stury:testkit"

// ============================================================================
// Minimal Pure-Odin Parquet Fixture Builders (ZSTD, Snappy, V2, Delta, Nested)
// ============================================================================

tw_uvarint :: proc(buf: ^[dynamic]u8, v: u64) {
	u := v
	for {
		b := u8(u & 0x7F)
		u >>= 7
		if u != 0 {
			append(buf, b | 0x80)
		} else {
			append(buf, b)
			return
		}
	}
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

@(private)
tw_bool :: proc(buf: ^[dynamic]u8, last: ^i16, fid: i16, v: bool) {
	tw_fh(buf, last, fid, 1 if v else 2)
}

// Encodes `raw` as a valid single-frame RFC 8878 Zstandard stream (Raw_Block + optional RLE_Block).
@(private = "file")
make_zstd_frame :: proc(raw: []u8, use_rle_if_uniform := false, alloc := context.allocator) -> []u8 {
	out := make([dynamic]u8, alloc)
	// Magic: 28 B5 2F FD
	append(&out, 0x28, 0xB5, 0x2F, 0xFD)
	// Frame_Header: Single_Segment_Flag=1 (0x20), FCS_Field_Size=2 (4B u32le => 0x80) -> 0xA0
	append(&out, 0xA0)
	fcs: [4]u8
	intrinsics.unaligned_store((^u32le)(&fcs[0]), u32le(u32(len(raw))))
	append(&out, ..fcs[:])

	if len(raw) == 0 {
		// Last_Block=1, Raw_Block (type=0), size=0 -> 3 bytes: 0x01, 0x00, 0x00
		append(&out, 0x01, 0x00, 0x00)
		return out[:]
	}

	if use_rle_if_uniform {
		b0 := raw[0]
		uniform := true
		for b in raw[1:] {
			if b != b0 { uniform = false; break }
		}
		if uniform {
			pos := 0
			for pos < len(raw) {
				chunk := min(len(raw) - pos, 128 * 1024)
				last := u32(1) if pos + chunk >= len(raw) else u32(0)
				bh := last | (u32(1) << 1) | (u32(chunk) << 3) // type 1 = RLE_Block
				append(&out, u8(bh & 0xFF), u8((bh >> 8) & 0xFF), u8((bh >> 16) & 0xFF), b0)
				pos += chunk
			}
			return out[:]
		}
	}

	pos := 0
	for pos < len(raw) {
		chunk := min(len(raw) - pos, 128 * 1024)
		last := u32(1) if pos + chunk >= len(raw) else u32(0)
		bh := last | (u32(0) << 1) | (u32(chunk) << 3) // type 0 = Raw_Block
		append(&out, u8(bh & 0xFF), u8((bh >> 8) & 0xFF), u8((bh >> 16) & 0xFF))
		append(&out, ..raw[pos:][:chunk])
		pos += chunk
	}
	return out[:]
}

// Encodes `raw` as a valid Snappy raw block using literals (with optional back-reference copy).
@(private = "file")
make_snappy_block :: proc(raw: []u8, alloc := context.allocator) -> []u8 {
	out := make([dynamic]u8, alloc)
	tw_uvarint(&out, u64(len(raw)))
	if len(raw) == 0 {
		return out[:]
	}
	pos := 0
	for pos < len(raw) {
		chunk := min(len(raw) - pos, 60)
		append(&out, u8((chunk - 1) << 2))
		append(&out, ..raw[pos:][:chunk])
		pos += chunk
	}
	return out[:]
}

@(private)
make_rle_u32 :: proc(vals: []u32, bw: u8, alloc := context.allocator) -> []u8 {
	out := make([dynamic]u8, alloc)
	if bw == 0 || len(vals) == 0 {
		return out[:]
	}
	byte_w := int((uint(bw) + 7) >> 3)
	for v in vals {
		// Emit 1-element RLE run: hdr = (1 << 1) | 0 = 2
		tw_uvarint(&out, 2)
		for k in 0 ..< byte_w {
			append(&out, u8((v >> uint(8 * k)) & 0xFF))
		}
	}
	return out[:]
}

@(private = "file")
append_u32le :: proc(buf: ^[dynamic]u8, v: u32) {
	b: [4]u8
	intrinsics.unaligned_store((^u32le)(&b[0]), u32le(v))
	append(buf, ..b[:])
}

@(private = "file")
append_i32le :: proc(buf: ^[dynamic]u8, v: i32) {
	b: [4]u8
	intrinsics.unaligned_store((^i32le)(&b[0]), i32le(v))
	append(buf, ..b[:])
}

@(private = "file")
append_i64le :: proc(buf: ^[dynamic]u8, v: i64) {
	b: [8]u8
	intrinsics.unaligned_store((^i64le)(&b[0]), i64le(v))
	append(buf, ..b[:])
}

@(private = "file")
append_f32le :: proc(buf: ^[dynamic]u8, v: f32) {
	append_u32le(buf, transmute(u32)v)
}

@(private)
Raw_Column_Spec :: struct {
	elem:       parquet.Schema_Element,
	path:       []string,
	codec:      parquet.Compression_Codec,
	num_values: i64,
	pages:      []u8, // already framed with PageHeaders
	has_dict:   bool,
	dict_rel:   i64,  // relative offset of dictionary page inside `pages`
	data_rel:   i64,  // relative offset of first data page inside `pages`
}

@(private = "file")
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

@(private = "file")
make_page_v1 :: proc(
	payload: []u8,
	codec: parquet.Compression_Codec,
	num_values: i32,
	enc: parquet.Encoding,
	def_enc := parquet.Encoding.Rle,
	rep_enc := parquet.Encoding.Rle,
	alloc := context.allocator,
) -> []u8 {
	comp: []u8
	owns_comp := false
	#partial switch codec {
	case .Uncompressed:
		comp = payload
	case .Zstd:
		comp = make_zstd_frame(payload, true, alloc)
		owns_comp = true
	case .Snappy:
		comp = make_snappy_block(payload, alloc)
		owns_comp = true
	case .Gzip:
		tmp := make([dynamic]u8, alloc)
		_ = deflate.compress_gzip(&tmp, payload, allocator = alloc)
		comp = tmp[:]
		owns_comp = true
	}
	defer if owns_comp { delete(comp, alloc) }

	out := make([dynamic]u8, alloc)
	last := i16(0)
	tw_i32(&out, &last, 1, i32(parquet.Page_Type.Data_Page))
	tw_i32(&out, &last, 2, i32(len(payload)))
	tw_i32(&out, &last, 3, i32(len(comp)))
	tw_fh(&out, &last, 5, 12)
	dl := i16(0)
	tw_i32(&out, &dl, 1, num_values)
	tw_i32(&out, &dl, 2, i32(enc))
	tw_i32(&out, &dl, 3, i32(def_enc))
	tw_i32(&out, &dl, 4, i32(rep_enc))
	append(&out, 0, 0)
	append(&out, ..comp)
	return out[:]
}

@(private = "file")
make_page_v2 :: proc(
	rep_bytes: []u8,
	def_bytes: []u8,
	val_bytes: []u8,
	codec: parquet.Compression_Codec,
	num_values: i32,
	num_nulls: i32,
	num_rows: i32,
	enc: parquet.Encoding,
	is_compressed := true,
	alloc := context.allocator,
) -> []u8 {
	comp_vals := val_bytes
	owns_comp := false
	if is_compressed && codec != .Uncompressed {
		#partial switch codec {
		case .Zstd:
			comp_vals = make_zstd_frame(val_bytes, false, alloc)
			owns_comp = true
		case .Snappy:
			comp_vals = make_snappy_block(val_bytes, alloc)
			owns_comp = true
		}
	}
	defer if owns_comp { delete(comp_vals, alloc) }

	uncomp_sz := len(rep_bytes) + len(def_bytes) + len(val_bytes)
	comp_sz := len(rep_bytes) + len(def_bytes) + len(comp_vals)

	out := make([dynamic]u8, alloc)
	last := i16(0)
	tw_i32(&out, &last, 1, i32(parquet.Page_Type.Data_Page_V2))
	tw_i32(&out, &last, 2, i32(uncomp_sz))
	tw_i32(&out, &last, 3, i32(comp_sz))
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
	append(&out, ..comp_vals)
	return out[:]
}

@(private = "file")
make_dict_page :: proc(payload: []u8, codec: parquet.Compression_Codec, num_values: i32, alloc := context.allocator) -> []u8 {
	comp := payload
	owns_comp := false
	if codec == .Zstd {
		comp = make_zstd_frame(payload, false, alloc)
		owns_comp = true
	} else if codec == .Snappy {
		comp = make_snappy_block(payload, alloc)
		owns_comp = true
	}
	defer if owns_comp { delete(comp, alloc) }

	out := make([dynamic]u8, alloc)
	last := i16(0)
	tw_i32(&out, &last, 1, i32(parquet.Page_Type.Dictionary_Page))
	tw_i32(&out, &last, 2, i32(len(payload)))
	tw_i32(&out, &last, 3, i32(len(comp)))
	tw_fh(&out, &last, 7, 12)
	dl := i16(0)
	tw_i32(&out, &dl, 1, num_values)
	tw_i32(&out, &dl, 2, i32(parquet.Encoding.Plain))
	append(&out, 0, 0)
	append(&out, ..comp)
	return out[:]
}

@(private)
assemble_parquet_file :: proc(
	schema: []parquet.Schema_Element,
	num_rows: i64,
	chunks: []Raw_Column_Spec,
	alloc := context.allocator,
) -> []u8 {
	out := make([dynamic]u8, alloc)
	append(&out, 'P', 'A', 'R', '1')

	offsets := make([]i64, len(chunks), alloc)
	defer delete(offsets, alloc)
	for c, i in chunks {
		offsets[i] = i64(len(out))
		append(&out, ..c.pages)
	}

	footer := make([dynamic]u8, alloc)
	defer delete(footer)
	last := i16(0)
	tw_i32(&footer, &last, 1, 2)
	tw_fh(&footer, &last, 2, 9)
	tw_list(&footer, 12, len(schema))
	for se in schema { encode_schema_el(&footer, se) }
	tw_i64(&footer, &last, 3, num_rows)

	// Single RowGroup
	tw_fh(&footer, &last, 4, 9)
	tw_list(&footer, 12, 1)
	rgl := i16(0)
	tw_fh(&footer, &rgl, 1, 9)
	tw_list(&footer, 12, len(chunks))
	total_sz := i64(0)
	for c, i in chunks {
		total_sz += i64(len(c.pages))
		ccl := i16(0)
		tw_i64(&footer, &ccl, 2, offsets[i])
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
		tw_i64(&footer, &cml, 9, offsets[i] + c.data_rel)
		if c.has_dict {
			tw_i64(&footer, &cml, 11, offsets[i] + c.dict_rel)
		}
		append(&footer, 0, 0)
	}
	tw_i64(&footer, &rgl, 2, total_sz)
	tw_i64(&footer, &rgl, 3, num_rows)
	append(&footer, 0, 0)

	append(&out, ..footer[:])
	append_u32le(&out, u32(len(footer)))
	append(&out, 'P', 'A', 'R', '1')
	return out[:]
}

// ============================================================================
// Tests: ZSTD & Snappy Codecs, DataPage V2, Dictionary, Delta, BitPacked
// ============================================================================

@(test)
parquet_zstd_snappy_v2_and_dict_pages :: proc(t: ^testing.T) {
	testkit.deadline(t)
	schema := []parquet.Schema_Element{
		{name = "schema", repetition = .None, converted = .None, num_children = 3, has_children = true},
		{name = "n", has_type = true, phys_type = .Int32, repetition = .Required, converted = .None},
		{name = "s", has_type = true, phys_type = .Byte_Array, repetition = .Optional, converted = .Utf8, logical = {kind = .String}},
		{name = "b", has_type = true, phys_type = .Boolean, repetition = .Required, converted = .None},
	}

	for codec in ([?]parquet.Compression_Codec{.Zstd, .Snappy}) {
		// Column 0 (`n`): DataPage v2 compressed with ZSTD/Snappy, PLAIN int32 [10, 20, 30]
		n_vals: [dynamic]u8; defer delete(n_vals)
		append_i32le(&n_vals, 10)
		append_i32le(&n_vals, 20)
		append_i32le(&n_vals, 30)
		n_page := make_page_v2(nil, nil, n_vals[:], codec, 3, 0, 3, .Plain, true)
		defer delete(n_page)

		// Column 1 (`s`): Dictionary page (["foo", "bar"]) + DataPage v1 RLE_DICTIONARY with null at row 1
		dict_raw: [dynamic]u8; defer delete(dict_raw)
		append_u32le(&dict_raw, 3); append(&dict_raw, ..transmute([]u8)string("foo"))
		append_u32le(&dict_raw, 3); append(&dict_raw, ..transmute([]u8)string("bar"))
		s_dict := make_dict_page(dict_raw[:], codec, 2)
		defer delete(s_dict)

		s_def := make_rle_u32({1, 0, 1}, 1); defer delete(s_def)
		s_idx := make_rle_u32({0, 1}, 1); defer delete(s_idx)
		s_payload: [dynamic]u8; defer delete(s_payload)
		append_u32le(&s_payload, u32(len(s_def)))
		append(&s_payload, ..s_def)
		append(&s_payload, 1) // bit_width = 1
		append(&s_payload, ..s_idx)
		s_data := make_page_v1(s_payload[:], codec, 3, .Rle_Dictionary)
		defer delete(s_data)

		s_pages: [dynamic]u8; defer delete(s_pages)
		append(&s_pages, ..s_dict)
		data_rel := i64(len(s_pages))
		append(&s_pages, ..s_data)

		// Column 2 (`b`): DataPage v1 RLE booleans [true, false, true]
		b_rle := make_rle_u32({1, 0, 1}, 1); defer delete(b_rle)
		b_payload: [dynamic]u8; defer delete(b_payload)
		append_u32le(&b_payload, u32(len(b_rle)))
		append(&b_payload, ..b_rle)
		b_page := make_page_v1(b_payload[:], codec, 3, .Rle)
		defer delete(b_page)

		pq := assemble_parquet_file(schema, 3, {
			{elem = schema[1], path = {"n"}, codec = codec, num_values = 3, pages = n_page},
			{elem = schema[2], path = {"s"}, codec = codec, num_values = 3, pages = s_pages[:], has_dict = true, dict_rel = 0, data_rel = data_rel},
			{elem = schema[3], path = {"b"}, codec = codec, num_values = 3, pages = b_page},
		})
		defer delete(pq)

		testing.expect_value(t, parquet.validate(pq), nil)
		doc, berr := parquet.build(pq)
		testing.expect_value(t, berr, nil)
		defer tape.destroy(&doc)

		out, _, jerr := json.write(&doc)
		testing.expect_value(t, jerr, nil)
		defer delete(out)
		testing.expect_value(t, string(out), `[{"n":10,"s":"foo","b":true},{"n":20,"s":null,"b":false},{"n":30,"s":"bar","b":true}]`)
	}
}

@(test)
parquet_delta_binary_packed_and_bit_packed_levels :: proc(t: ^testing.T) {
	testkit.deadline(t)
	schema := []parquet.Schema_Element{
		{name = "schema", repetition = .None, converted = .None, num_children = 2, has_children = true},
		{name = "seq", has_type = true, phys_type = .Int32, repetition = .Required, converted = .None},
		{name = "opt", has_type = true, phys_type = .Int64, repetition = .Optional, converted = .None},
	}

	// Build a valid DELTA_BINARY_PACKED stream for [100, 105, 103, 110, 108]:
	// block_size=128, miniblocks=4 (vals_per_mb=32), total=5, first_val=100
	// deltas: +5, -2, +7, -2 -> min_delta=-2 -> adjusted: 7, 0, 9, 0 (fits in bw=4 bits -> 32*4/8 = 16 bytes for mb 0)
	dbp: [dynamic]u8; defer delete(dbp)
	tw_uvarint(&dbp, 128)
	tw_uvarint(&dbp, 4)
	tw_uvarint(&dbp, 5)
	tw_zz64(&dbp, 100)
	tw_zz64(&dbp, -2) // min_delta
	append(&dbp, 4, 0, 0, 0) // bit widths for 4 miniblocks
	mb0: [16]u8
	// Pack nibbles LSB-first: val0=7, val1=0 -> 0x07; val2=9, val3=0 -> 0x09
	mb0[0] = 0x07
	mb0[1] = 0x09
	append(&dbp, ..mb0[:])
	p0 := make_page_v1(dbp[:], .Uncompressed, 5, .Delta_Binary_Packed)
	defer delete(p0)

	// Column 1 (`opt`): deprecated BIT_PACKED (MSB-first) def levels [1, 0, 1, 0, 1] -> 0b10101_000 = 0xA8
	// + DELTA_BINARY_PACKED for 3 non-null i64 values [1000, 2000, 3000] (min_delta=1000, bw=0)
	p1_raw: [dynamic]u8; defer delete(p1_raw)
	append(&p1_raw, 0xA8) // BIT_PACKED MSB-first def levels (no 4B length prefix!)
	tw_uvarint(&p1_raw, 128)
	tw_uvarint(&p1_raw, 4)
	tw_uvarint(&p1_raw, 3)
	tw_zz64(&p1_raw, 1000)
	tw_zz64(&p1_raw, 1000) // min_delta
	append(&p1_raw, 0, 0, 0, 0) // all 0 bit widths!
	p1 := make_page_v1(p1_raw[:], .Uncompressed, 5, .Delta_Binary_Packed, def_enc = .Bit_Packed)
	defer delete(p1)

	pq := assemble_parquet_file(schema, 5, {
		{elem = schema[1], path = {"seq"}, codec = .Uncompressed, num_values = 5, pages = p0},
		{elem = schema[2], path = {"opt"}, codec = .Uncompressed, num_values = 5, pages = p1},
	})
	defer delete(pq)

	doc, berr := parquet.build(pq)
	testing.expect_value(t, berr, nil)
	defer tape.destroy(&doc)

	out, _, jerr := json.write(&doc)
	testing.expect_value(t, jerr, nil)
	defer delete(out)
	testing.expect_value(t, string(out), `[{"seq":100,"opt":1000},{"seq":105,"opt":null},{"seq":103,"opt":2000},{"seq":110,"opt":null},{"seq":108,"opt":3000}]`)
}

@(test)
parquet_logical_types_date_timestamp_decimal_uuid :: proc(t: ^testing.T) {
	testkit.deadline(t)
	schema := []parquet.Schema_Element{
		{name = "schema", repetition = .None, converted = .None, num_children = 5, has_children = true},
		{name = "dt",   has_type = true, phys_type = .Int32, repetition = .Required, converted = .Date, logical = {kind = .Date}},
		{name = "ts",   has_type = true, phys_type = .Int64, repetition = .Required, converted = .None, logical = {kind = .Timestamp, is_utc = true, time_unit = .Millis}},
		{name = "dec",  has_type = true, phys_type = .Fixed_Len_Byte_Array, type_length = 4, repetition = .Required, converted = .Decimal, precision = 9, scale = 2, logical = {kind = .Decimal, precision = 9, scale = 2}},
		{name = "id",   has_type = true, phys_type = .Fixed_Len_Byte_Array, type_length = 16, repetition = .Required, converted = .None, logical = {kind = .Uuid}},
		{name = "flt",  has_type = true, phys_type = .Float, repetition = .Required, converted = .None},
	}

	// Row 0: 1970-01-01 (0), 2024-01-01T00:00:00.5Z (1704067200500), -12.34 (-1234 big-endian = 0xFFFFFB2E), UUID, 1.5
	dt_raw: [dynamic]u8; defer delete(dt_raw)
	append_i32le(&dt_raw, 0)
	append_i32le(&dt_raw, 19723) // 2024-01-01
	p_dt := make_page_v1(dt_raw[:], .Uncompressed, 2, .Plain); defer delete(p_dt)

	ts_raw: [dynamic]u8; defer delete(ts_raw)
	append_i64le(&ts_raw, 1704067200500)
	append_i64le(&ts_raw, 0)
	p_ts := make_page_v1(ts_raw[:], .Uncompressed, 2, .Plain); defer delete(p_ts)

	dec_raw: [dynamic]u8; defer delete(dec_raw)
	// -1234 in 4-byte big-endian two's complement = 0xFF, 0xFF, 0xFB, 0x2E
	append(&dec_raw, 0xFF, 0xFF, 0xFB, 0x2E)
	// 5 in 4-byte big-endian = 0.05
	append(&dec_raw, 0x00, 0x00, 0x00, 0x05)
	p_dec := make_page_v1(dec_raw[:], .Uncompressed, 2, .Plain); defer delete(p_dec)

	uuid_raw: [dynamic]u8; defer delete(uuid_raw)
	append(&uuid_raw, 0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef, 0xfe, 0xdc, 0xba, 0x98, 0x76, 0x54, 0x32, 0x10)
	append(&uuid_raw, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1)
	p_uuid := make_page_v1(uuid_raw[:], .Uncompressed, 2, .Plain); defer delete(p_uuid)

	flt_raw: [dynamic]u8; defer delete(flt_raw)
	append_f32le(&flt_raw, 1.5)
	append_f32le(&flt_raw, -0.25)
	p_flt := make_page_v1(flt_raw[:], .Uncompressed, 2, .Plain); defer delete(p_flt)

	pq := assemble_parquet_file(schema, 2, {
		{elem = schema[1], path = {"dt"},  codec = .Uncompressed, num_values = 2, pages = p_dt},
		{elem = schema[2], path = {"ts"},  codec = .Uncompressed, num_values = 2, pages = p_ts},
		{elem = schema[3], path = {"dec"}, codec = .Uncompressed, num_values = 2, pages = p_dec},
		{elem = schema[4], path = {"id"},  codec = .Uncompressed, num_values = 2, pages = p_uuid},
		{elem = schema[5], path = {"flt"}, codec = .Uncompressed, num_values = 2, pages = p_flt},
	})
	defer delete(pq)

	doc, berr := parquet.build(pq)
	testing.expect_value(t, berr, nil)
	defer tape.destroy(&doc)

	out, _, jerr := json.write(&doc)
	testing.expect_value(t, jerr, nil)
	defer delete(out)
	testing.expect_value(
		t,
		string(out),
		`[{"dt":"1970-01-01","ts":"2024-01-01T00:00:00.5Z","dec":-12.34,"id":"01234567-89ab-cdef-fedc-ba9876543210","flt":1.5},{"dt":"2024-01-01","ts":"1970-01-01T00:00:00Z","dec":0.05,"id":"00000000-0000-0000-0000-000000000001","flt":-0.25}]`,
	)
}

// ============================================================================
// Tests: Nested Struct / List (3-level) / Map (Dremel Assembly + Rules Mapping)
// ============================================================================

@(test)
parquet_nested_struct_list_map_and_nulls :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Schema:
	// message schema {
	//   optional group user { required int32 id; optional binary name (STRING); }
	//   optional group tags (LIST) { repeated group list { optional int32 element; } }
	//   optional group attrs (MAP) { repeated group key_value { required binary key (STRING); optional int32 value; } }
	// }
	schema := []parquet.Schema_Element{
		{name = "schema", repetition = .None, converted = .None, num_children = 3, has_children = true},
		// user (optional struct): def=1
		{name = "user", repetition = .Optional, converted = .None, num_children = 2, has_children = true},
		{name = "id",   has_type = true, phys_type = .Int32, repetition = .Required, converted = .None}, // max_def=1, max_rep=0
		{name = "name", has_type = true, phys_type = .Byte_Array, repetition = .Optional, converted = .Utf8, logical = {kind = .String}}, // max_def=2, max_rep=0
		// tags (optional 3-level list): outer def=1, list def=2 rep=1, element def=3 rep=1
		{name = "tags", repetition = .Optional, converted = .List, logical = {kind = .List}, num_children = 1, has_children = true},
		{name = "list", repetition = .Repeated, converted = .None, num_children = 1, has_children = true},
		{name = "element", has_type = true, phys_type = .Int32, repetition = .Optional, converted = .None},
		// attrs (optional map): outer def=1, kv def=2 rep=1, key def=2 rep=1, value def=3 rep=1
		{name = "attrs", repetition = .Optional, converted = .Map, logical = {kind = .Map}, num_children = 1, has_children = true},
		{name = "key_value", repetition = .Repeated, converted = .Map_Key_Value, num_children = 2, has_children = true},
		{name = "key",   has_type = true, phys_type = .Byte_Array, repetition = .Required, converted = .Utf8, logical = {kind = .String}},
		{name = "value", has_type = true, phys_type = .Int32, repetition = .Optional, converted = .None},
	}

	// 3 rows:
	// Row 0: user={id:1, name:"ada"}, tags=[10, null, 20], attrs={"a": 1, "b": null}
	// Row 1: user=null,               tags=[],             attrs={}
	// Row 2: user={id:2, name:null},  tags=null,           attrs=null

	// Leaf 0: user.id (max_def=1, max_rep=0), 3 slots: defs=[1, 0, 1], vals=[1, 2]
	c0_raw: [dynamic]u8; defer delete(c0_raw)
	c0_def := make_rle_u32({1, 0, 1}, 1); defer delete(c0_def)
	append_u32le(&c0_raw, u32(len(c0_def))); append(&c0_raw, ..c0_def)
	append_i32le(&c0_raw, 1); append_i32le(&c0_raw, 2)
	p0 := make_page_v1(c0_raw[:], .Zstd, 3, .Plain); defer delete(p0)

	// Leaf 1: user.name (max_def=2, max_rep=0), 3 slots: defs=[2, 0, 1], vals=["ada"]
	c1_raw: [dynamic]u8; defer delete(c1_raw)
	c1_def := make_rle_u32({2, 0, 1}, 2); defer delete(c1_def)
	append_u32le(&c1_raw, u32(len(c1_def))); append(&c1_raw, ..c1_def)
	append_u32le(&c1_raw, 3); append(&c1_raw, ..transmute([]u8)string("ada"))
	p1 := make_page_v1(c1_raw[:], .Zstd, 3, .Plain); defer delete(p1)

	// Leaf 2: tags.list.element (max_def=3, max_rep=1), 5 slots:
	// reps=[0, 1, 1, 0, 0], defs=[3, 2, 3, 1, 0], vals=[10, 20]
	c2_raw: [dynamic]u8; defer delete(c2_raw)
	c2_rep := make_rle_u32({0, 1, 1, 0, 0}, 1); defer delete(c2_rep)
	c2_def := make_rle_u32({3, 2, 3, 1, 0}, 2); defer delete(c2_def)
	append_u32le(&c2_raw, u32(len(c2_rep))); append(&c2_raw, ..c2_rep)
	append_u32le(&c2_raw, u32(len(c2_def))); append(&c2_raw, ..c2_def)
	append_i32le(&c2_raw, 10); append_i32le(&c2_raw, 20)
	p2 := make_page_v1(c2_raw[:], .Zstd, 5, .Plain); defer delete(p2)

	// Leaf 3: attrs.key_value.key (max_def=2, max_rep=1), 4 slots:
	// reps=[0, 1, 0, 0], defs=[2, 2, 1, 0], vals=["a", "b"]
	c3_raw: [dynamic]u8; defer delete(c3_raw)
	c3_rep := make_rle_u32({0, 1, 0, 0}, 1); defer delete(c3_rep)
	c3_def := make_rle_u32({2, 2, 1, 0}, 2); defer delete(c3_def)
	append_u32le(&c3_raw, u32(len(c3_rep))); append(&c3_raw, ..c3_rep)
	append_u32le(&c3_raw, u32(len(c3_def))); append(&c3_raw, ..c3_def)
	append_u32le(&c3_raw, 1); append(&c3_raw, 'a')
	append_u32le(&c3_raw, 1); append(&c3_raw, 'b')
	p3 := make_page_v1(c3_raw[:], .Zstd, 4, .Plain); defer delete(p3)

	// Leaf 4: attrs.key_value.value (max_def=3, max_rep=1), 4 slots:
	// reps=[0, 1, 0, 0], defs=[3, 2, 1, 0], vals=[1]
	c4_raw: [dynamic]u8; defer delete(c4_raw)
	c4_rep := make_rle_u32({0, 1, 0, 0}, 1); defer delete(c4_rep)
	c4_def := make_rle_u32({3, 2, 1, 0}, 2); defer delete(c4_def)
	append_u32le(&c4_raw, u32(len(c4_rep))); append(&c4_raw, ..c4_rep)
	append_u32le(&c4_raw, u32(len(c4_def))); append(&c4_raw, ..c4_def)
	append_i32le(&c4_raw, 1)
	p4 := make_page_v1(c4_raw[:], .Zstd, 4, .Plain); defer delete(p4)

	pq := assemble_parquet_file(schema, 3, {
		{elem = schema[2],  path = {"user", "id"},              codec = .Zstd, num_values = 3, pages = p0},
		{elem = schema[3],  path = {"user", "name"},            codec = .Zstd, num_values = 3, pages = p1},
		{elem = schema[6],  path = {"tags", "list", "element"}, codec = .Zstd, num_values = 5, pages = p2},
		{elem = schema[9],  path = {"attrs", "key_value", "key"},   codec = .Zstd, num_values = 4, pages = p3},
		{elem = schema[10], path = {"attrs", "key_value", "value"}, codec = .Zstd, num_values = 4, pages = p4},
	})
	defer delete(pq)

	testing.expect_value(t, parquet.validate(pq), nil)
	doc, berr := parquet.build(pq)
	testing.expect_value(t, berr, nil)
	defer tape.destroy(&doc)

	out, _, jerr := json.write(&doc)
	testing.expect_value(t, jerr, nil)
	defer delete(out)
	testing.expect_value(
		t,
		string(out),
		`[{"user":{"id":1,"name":"ada"},"tags":[10,null,20],"attrs":{"a":1,"b":null}},{"user":null,"tags":[],"attrs":{}},{"user":{"id":2,"name":null},"tags":null,"attrs":null}]`,
	)

	// Verify nested streaming via `records_open` / `records_scan`.
	rec := parquet.records_open(pq, .Elements)
	defer tape.destroy_records(&rec)
	recs: [2]tape.Record
	docs: [2]tape.Document
	n1 := parquet.records_scan(&rec, nil, recs[:], docs[:])
	testing.expect_value(t, n1, 2)
	r0_json, _, _ := json.write(&docs[0]); defer delete(r0_json)
	testing.expect_value(t, string(r0_json), `{"user":{"id":1,"name":"ada"},"tags":[10,null,20],"attrs":{"a":1,"b":null}}`)
	n2 := parquet.records_scan(&rec, nil, recs[:], docs[:])
	testing.expect_value(t, n2, 1)
	r2_json, _, _ := json.write(&docs[0]); defer delete(r2_json)
	testing.expect_value(t, string(r2_json), `{"user":{"id":2,"name":null},"tags":null,"attrs":null}`)

	// Verify mid-RowGroup demand widening on nested Parquet advances reloaded leaf stream cursors
	// past already-emitted rows without repeating row 0 or failing `verify_streams_consumed`.
	{
		narrow_dem, nderr := tape.demand_of({{tape.Name("user"), tape.Name("name")}})
		testing.expect_value(t, nderr, nil); defer tape.destroy(&narrow_dem)
		wide_dem, wderr := tape.demand_of({{tape.Name("user")}, {tape.Name("tags")}, {tape.Name("attrs")}})
		testing.expect_value(t, wderr, nil); defer tape.destroy(&wide_dem)

		rec_w := parquet.records_open(pq, .Elements)
		defer tape.destroy_records(&rec_w)

		r1: [1]tape.Record
		d1: [1]tape.Document
		got1 := parquet.records_scan(&rec_w, &narrow_dem, r1[:], d1[:])
		testing.expect_value(t, got1, 1)
		a0, p0, ok0 := tape.answer({doc = &d1[0]}, 0, 0)
		testing.expect(t, ok0 && p0 == .Found)
		t0, _ := tape.node_text(&d1[0], a0, nil)
		testing.expect_value(t, t0, "ada")
		testing.expect(t, d1[0].nodes[0].spelling & tape.CONTAINER_PARTIAL != 0)
		_, lp0, lerr0 := tape.length({doc = &d1[0]}, tape.ROOT, context.allocator)
		testing.expect(t, lerr0 == nil && lp0 == .Not_Loaded)

		// Widen demand at `row_in_rg == 1`: must emit rows 1 and 2 cleanly and pass `verify_streams_consumed`.
		r2: [4]tape.Record
		d2: [4]tape.Document
		got2 := parquet.records_scan(&rec_w, &wide_dem, r2[:], d2[:])
		testing.expect_value(t, got2, 2)
		testing.expect_value(t, rec_w.err, nil)

		w1_json, _, w1err := json.write(&d2[0]); defer delete(w1_json)
		testing.expect_value(t, w1err, nil)
		testing.expect_value(t, string(w1_json), `{"user":null,"tags":[],"attrs":{}}`)

		w2_json, _, w2err := json.write(&d2[1]); defer delete(w2_json)
		testing.expect_value(t, w2err, nil)
		testing.expect_value(t, string(w2_json), `{"user":{"id":2,"name":null},"tags":null,"attrs":null}`)
	}

	// Verify nested `to_rules_description` -> `from_rules_description` -> `check`!
	desc, derr := parquet.to_rules_description(schema)
	testing.expect_value(t, derr, nil)
	defer rules.description_destroy(&desc)

	plan, perr := check.compile(&desc)
	testing.expect_value(t, perr.kind, check.Error_Kind.None)
	defer check.plan_destroy(&plan)

	cres := parquet.check(pq, &plan)
	defer check.result_destroy(&cres)
	testing.expectf(t, cres.valid, "nested parquet check failed: %v", cres.err)

	rt_schema, rserr := parquet.from_rules_description(&desc)
	testing.expect_value(t, rserr, parquet.Schema_Map_Error.None)
	defer parquet.destroy_schema_elements(rt_schema)
	testing.expect_value(t, len(rt_schema), len(schema))
}

// ============================================================================
// Tests: Parallel RowGroup Build & Scan Parity, Streaming Records, Standard API
// ============================================================================

@(test)
parquet_parallel_build_and_scan_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)
	jbuf: [dynamic]u8; defer delete(jbuf)
	append(&jbuf, '[')
	for r in 0 ..< 400 {
		if r > 0 { append(&jbuf, ',') }
		append(&jbuf, ..transmute([]u8)string(`{"id":`))
		append_int_p(&jbuf, r)
		append(&jbuf, ..transmute([]u8)string(`,"tag":"t`))
		append_int_p(&jbuf, r % 11)
		append(&jbuf, ..transmute([]u8)string(`","val":`))
		append_int_p(&jbuf, r * 7)
		append(&jbuf, ..transmute([]u8)string(`,"flag":`))
		append(&jbuf, ..transmute([]u8)string("true" if r % 2 == 0 else "false"))
		append(&jbuf, '}')
	}
	append(&jbuf, ']')

	jdoc, jerr := json.build(jbuf[:])
	testing.expect_value(t, jerr, nil)
	defer tape.destroy(&jdoc)

	pq, _, werr := parquet.write(&jdoc, .Parquet, {}, {row_group_rows = 50, codec = .Gzip, use_dictionary = true})
	testing.expect_value(t, werr, nil)
	defer delete(pq)

	pool: host.Pool
	host.pool_init(&pool, 4)
	defer host.pool_destroy(&pool)

	// 1. Serial vs Parallel `build` exact JSON parity.
	sdoc, serr := parquet.build(pq)
	testing.expect_value(t, serr, nil)
	defer tape.destroy(&sdoc)
	pdoc, perr := parquet.build(pq, .Parquet, {runner = &pool.runner})
	testing.expect_value(t, perr, nil)
	defer tape.destroy(&pdoc)

	sjson, _, _ := json.write(&sdoc); defer delete(sjson)
	pjson, _, _ := json.write(&pdoc); defer delete(pjson)
	testing.expect_value(t, string(pjson), string(sjson))

	// 2. Serial vs Parallel `scan_filtered` exact JSON + Scan_Stats parity.
	dem, _ := tape.demand_of({{tape.All{}, tape.Name("tag")}, {tape.All{}, tape.Name("val")}})
	defer tape.destroy(&dem)
	preds := []parquet.Stat_Pred{{column = "id", op = .Ge, value = i64(120)}, {column = "id", op = .Lt, value = i64(310)}}
	flt := parquet.Stat_Filter{preds = preds, filter_rows = true}

	st_ser, st_par: parquet.Scan_Stats
	d_ser, e_ser := parquet.scan_filtered(pq, &dem, &flt, .Parquet, {}, {}, &st_ser)
	testing.expect_value(t, e_ser, nil)
	defer tape.destroy(&d_ser)

	d_par, e_par := parquet.scan_filtered(pq, &dem, &flt, .Parquet, {}, {runner = &pool.runner}, &st_par)
	testing.expect_value(t, e_par, nil)
	defer tape.destroy(&d_par)

	testing.expect_value(t, st_par, st_ser)
	testing.expect_value(t, st_par.rows_returned, i64(190))

	r_ser := tape.Reader{doc = &d_ser}
	r_par := tape.Reader{doc = &d_par}
	for i in 0 ..< 190 {
		as0, _, ok0 := tape.answer(r_ser, 0, i)
		ap0, _, ok1 := tape.answer(r_par, 0, i)
		testing.expect(t, ok0 && ok1)
		ts, _ := tape.node_text(&d_ser, as0, nil)
		tp, _ := tape.node_text(&d_par, ap0, nil)
		testing.expect_value(t, tp, ts)

		as1, _, _ := tape.answer(r_ser, 1, i)
		ap1, _, _ := tape.answer(r_par, 1, i)
		ns, _ := tape.node_number(&d_ser, as1)
		np, _ := tape.node_number(&d_par, ap1)
		testing.expect_value(t, np, ns)
	}
}

@(test)
parquet_records_streaming_and_api_surface :: proc(t: ^testing.T) {
	testkit.deadline(t)
	Row :: struct {
		id:   i64 `parquet:"id"`,
		name: string `parquet:"name"`,
		ok:   bool `parquet:"ok"`,
	}
	rows := []Row{
		{id = 1, name = "alpha", ok = true},
		{id = 2, name = "beta",  ok = false},
		{id = 3, name = "gamma", ok = true},
		{id = 4, name = "delta", ok = false},
		{id = 5, name = "eps",   ok = true},
	}

	// `marshal` -> `unmarshal` roundtrip across 3 row groups (row_group_rows = 2).
	pq, merr := parquet.marshal(&rows, .Parquet, {}, {row_group_rows = 2, codec = .Lz4_Raw, use_dictionary = true})
	testing.expect_value(t, merr, nil)
	defer delete(pq)

	back: []Row
	uerr := parquet.unmarshal(pq, &back)
	testing.expect_value(t, uerr, nil)
	defer {
		for r in back { delete(r.name) }
		delete(back)
	}
	testing.expect_value(t, len(back), len(rows))
	for i in 0 ..< len(rows) {
		testing.expect_value(t, back[i].id, rows[i].id)
		testing.expect_value(t, back[i].name, rows[i].name)
		testing.expect_value(t, back[i].ok, rows[i].ok)
	}

	// `commit` rewrite-only `.Unsupported` refusal.
	doc, berr := parquet.build(pq)
	testing.expect_value(t, berr, nil)
	defer tape.destroy(&doc)
	ov: edit.Overlay
	testing.expect_value(t, edit.init(&ov, &doc), nil)
	defer edit.destroy(&ov)
	_, cerr := parquet.commit(&ov)
	ref, is_ref := cerr.(edit.Refusal)
	testing.expect(t, is_ref && ref.kind == .Unsupported)
	_, _, cderr := parquet.commit_document(&ov)
	ref2, is_ref2 := cderr.(edit.Refusal)
	testing.expect(t, is_ref2 && ref2.kind == .Unsupported)

	// Streaming `records_open` / `records_scan` across RowGroup boundaries (batch of 3 spans RG 0 & RG 1!).
	rec := parquet.records_open(pq, .Elements)
	defer tape.destroy_records(&rec)
	out_r: [3]tape.Record
	out_d: [3]tape.Document
	seen := 0
	for {
		n := parquet.records_scan(&rec, nil, out_r[:], out_d[:])
		if n == 0 { break }
		for i in 0 ..< n {
			v, p := tape.member({doc = &out_d[i]}, tape.ROOT, "id")
			testing.expect_value(t, p, tape.Presence.Found)
			num, ok := tape.node_number(&out_d[i], v)
			testing.expect(t, ok && i64(num.bits) == rows[seen].id)
			seen += 1
		}
	}
	testing.expect_value(t, rec.err, nil)
	testing.expect_value(t, seen, len(rows))
}

// ============================================================================
// Tests: Adversarial, Truncated, Corrupt, and Decompression Bomb Inputs
// ============================================================================

@(test)
parquet_adversarial_truncated_and_bombs :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := `[{"a": 1, "b": "hello"}, {"a": 2, "b": "world"}]`
	jdoc, jerr := json.build(transmute([]u8)src)
	testing.expect_value(t, jerr, nil)
	defer tape.destroy(&jdoc)
	valid_pq, _, werr := parquet.write(&jdoc, .Parquet, {}, {codec = .Gzip, use_dictionary = true})
	testing.expect_value(t, werr, nil)
	defer delete(valid_pq)

	// 1. Every truncated prefix must fail cleanly with zero panics and zero leaks.
	for cut in 0 ..< len(valid_pq) {
		testing.expect(t, parquet.validate(valid_pq[:cut]) != nil)
	}

	// 2. ZSTD decompression bomb: 256 KiB RLE ZSTD frame compressed into ~18 bytes, refused under `budget.memory = 4096`.
	big_raw := make([]u8, 256 * 1024); defer delete(big_raw)
	for i in 0 ..< len(big_raw) { big_raw[i] = 0x00 }
	bomb_page := make_page_v1(big_raw, .Zstd, i32(len(big_raw) / 4), .Plain); defer delete(bomb_page)
	bomb_schema := []parquet.Schema_Element{
		{name = "schema", repetition = .None, converted = .None, num_children = 1, has_children = true},
		{name = "x", has_type = true, phys_type = .Int32, repetition = .Required, converted = .None},
	}
	bomb_pq := assemble_parquet_file(bomb_schema, i64(len(big_raw) / 4), {
		{elem = bomb_schema[1], path = {"x"}, codec = .Zstd, num_values = i64(len(big_raw) / 4), pages = bomb_page},
	})
	defer delete(bomb_pq)

	berr := parquet.validate(bomb_pq, .Parquet, {budget = {memory = 4096}})
	ex, is_ex := berr.(tape.Exceeded)
	testing.expectf(t, is_ex && ex.kind == .Memory, "expected Memory Exceeded on ZSTD bomb, got %v", berr)

	// 3. Budget.nodes enforcement on `build`.
	_, nerr := parquet.build(valid_pq, .Parquet, {budget = {nodes = 2}})
	nex, is_nex := nerr.(tape.Exceeded)
	testing.expect(t, is_nex && nex.kind == .Nodes)

	// 4. Budget.depth enforcement on nested schema.
	derr := parquet.validate(valid_pq, .Parquet, {budget = {depth = 0}})
	testing.expect_value(t, derr, nil) // depth=0 means default max depth

	// 5. Thrift list-count bomb: valid PAR1 wrapper with footer claiming 1,000,000,000 schema elements.
	bad_footer: [dynamic]u8; defer delete(bad_footer)
	last := i16(0)
	tw_i32(&bad_footer, &last, 1, 2)
	tw_fh(&bad_footer, &last, 2, 9) // schema list
	append(&bad_footer, 0xFC)       // count>=15, elem_type=CT_STRUCT(12)
	tw_uvarint(&bad_footer, 1_000_000_000)
	append(&bad_footer, 0)
	bad_pq: [dynamic]u8; defer delete(bad_pq)
	append(&bad_pq, 'P', 'A', 'R', '1')
	append(&bad_pq, ..bad_footer[:])
	append_u32le(&bad_pq, u32(len(bad_footer)))
	append(&bad_pq, 'P', 'A', 'R', '1')
	testing.expect(t, parquet.validate(bad_pq[:]) != nil)
	_, bad_berr := parquet.build(bad_pq[:])
	testing.expect(t, bad_berr != nil)
}

@(test)
parquet_safety_filter_stats_and_schema_regressions :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Empty object key `[{"": 1}]` must roundtrip cleanly without invalid free.
	{
		jdoc, jerr := json.build(transmute([]u8)string(`[{"": 1}, {"": 2}]`))
		testing.expect_value(t, jerr, nil)
		defer tape.destroy(&jdoc)
		pq, _, werr := parquet.write(&jdoc)
		testing.expect_value(t, werr, nil)
		defer delete(pq)
		pdoc, perr := parquet.build(pq)
		testing.expect_value(t, perr, nil)
		defer tape.destroy(&pdoc)
		out, _, jwerr := json.write(&pdoc)
		testing.expect_value(t, jwerr, nil)
		defer delete(out)
		testing.expect_value(t, string(out), `[{"":1},{"":2}]`)
	}

	// 2. RLE_DICTIONARY with >512-byte strings (heap read_scalar_bytes) + `opts.sort_keys`.
	{
		sb: strings.Builder
		strings.builder_init(&sb)
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, `[{"z":"`)
		for _ in 0 ..< 600 { strings.write_byte(&sb, 'a') }
		strings.write_string(&sb, `","a":1},{"z":"`)
		for _ in 0 ..< 600 { strings.write_byte(&sb, 'b') }
		strings.write_string(&sb, `","a":2}]`)
		jdoc, jerr := json.build(transmute([]u8)strings.to_string(sb))
		testing.expect_value(t, jerr, nil)
		defer tape.destroy(&jdoc)
		pq, _, werr := parquet.write(&jdoc, .Parquet, {sort_keys = true}, {use_dictionary = true})
		testing.expect_value(t, werr, nil)
		defer delete(pq)
		pdoc, perr := parquet.build(pq)
		testing.expect_value(t, perr, nil)
		defer tape.destroy(&pdoc)
		out, _, jwerr := json.write(&pdoc)
		testing.expect_value(t, jwerr, nil)
		defer delete(out)
		testing.expect(t, strings.has_prefix(string(out), `[{"a":1,"z":"aaa`), string(out[:min(len(out), 32)]))
	}

	// 3. Float/Double `.Ne` pushdown must NOT skip a row group whose min==max==1.0 (may contain NaN).
	{
		one_bits: [8]u8
		intrinsics.unaligned_store((^u64le)(&one_bits[0]), u64le(transmute(u64)f64(1.0)))
		cols := []parquet.Schema_Element{
			{name = "x", has_type = true, phys_type = .Double, repetition = .Required},
		}
		rg := parquet.Row_Group{
			num_rows = 2,
			columns = []parquet.Column_Chunk{{
				has_meta = true,
				meta_data = {
					phys_type      = .Double,
					has_statistics = true,
					statistics = {
						has_null_count = true,
						null_count     = 0,
						has_min        = true,
						has_max        = true,
						min_value      = one_bits[:],
						max_value      = one_bits[:],
					},
				},
			}},
		}
		flt := parquet.Stat_Filter{
			preds = []parquet.Stat_Pred{{column = "x", op = .Ne, value = f64(1.0)}},
		}
		testing.expect(t, parquet.row_group_may_match(&rg, cols, &flt))

		// Legacy unsigned stats must also stay conservative.
		ucols := []parquet.Schema_Element{
			{name = "u", has_type = true, phys_type = .Int32, repetition = .Required, converted = .Uint_32},
		}
		u_min := [4]u8{1, 0, 0, 0}
		u_max := [4]u8{5, 0, 0, 0}
		urg := parquet.Row_Group{
			num_rows = 2,
			columns = []parquet.Column_Chunk{{
				has_meta = true,
				meta_data = {
					phys_type      = .Int32,
					has_statistics = true,
					statistics = {
						has_min   = true,
						has_max   = true,
						is_legacy = true,
						min_value = u_min[:],
						max_value = u_max[:],
					},
				},
			}},
		}
		uflt := parquet.Stat_Filter{
			preds = []parquet.Stat_Pred{{column = "u", op = .Eq, value = u64(0xFFFF_FFFF)}},
		}
		testing.expect(t, parquet.row_group_may_match(&urg, ucols, &uflt))
	}

	// 4. `scan_filtered` with BOTH `filter_rows = true` AND `demand` (`[0].name`, `[1:3].name`, `[*].name`).
	{
		src := `[{"id":1,"name":"a"},{"id":2,"name":"b"},{"id":3,"name":"c"},{"id":4,"name":"d"},{"id":5,"name":"e"}]`
		jdoc, jerr := json.build(transmute([]u8)src)
		testing.expect_value(t, jerr, nil)
		defer tape.destroy(&jdoc)
		pq, _, werr := parquet.write(&jdoc, .Parquet, {}, {row_group_rows = 2})
		testing.expect_value(t, werr, nil)
		defer delete(pq)

		flt := parquet.Stat_Filter{
			preds       = []parquet.Stat_Pred{{column = "id", op = .Gt, value = i64(2)}},
			filter_rows = true,
		}
		// Surviving rows are id=3 ("c"), id=4 ("d"), id=5 ("e").
		p0 := []tape.Step{tape.Index(0), tape.Name("name")}
		d0, derr0 := tape.demand_of({p0})
		testing.expect_value(t, derr0, nil)
		defer tape.destroy_demand(&d0)
		doc0, serr0 := parquet.scan_filtered(pq, &d0, &flt)
		testing.expect_value(t, serr0, nil)
		defer tape.destroy(&doc0)
		ans0, _, ok0 := tape.answer({doc = &doc0}, 0, 0)
		testing.expect(t, ok0)
		txt0, _ := tape.node_text(&doc0, ans0, nil)
		testing.expect_value(t, txt0, "c")

		// `[*].name` on filtered rows returns dense ["c", "d", "e"].
		pa := []tape.Step{tape.All{}, tape.Name("name")}
		da, derra := tape.demand_of({pa})
		testing.expect_value(t, derra, nil)
		defer tape.destroy_demand(&da)
		doca, serra := parquet.scan_filtered(pq, &da, &flt)
		testing.expect_value(t, serra, nil)
		defer tape.destroy(&doca)
		ra := tape.Reader{doc = &doca}
		expected_names := [3]string{"c", "d", "e"}
		for i in 0 ..< 3 {
			ai, _, oki := tape.answer(ra, 0, i)
			testing.expect(t, oki)
			ti, _ := tape.node_text(&doca, ai, nil)
			testing.expect_value(t, ti, expected_names[i])
		}
		_, _, extra_ok := tape.answer(ra, 0, 3)
		testing.expect(t, !extra_ok)

		// `find` with depth > 2 reports exact scalar `.Wrong_Kind` (Number for `id`).
		deep_path := []tape.Step{tape.Index(0), tape.Name("id"), tape.Name("sub")}
		fans, ferr := parquet.find(pq, deep_path)
		testing.expect_value(t, ferr, nil)
		testing.expect_value(t, fans.outcome, tape.Presence.Wrong_Kind)
		testing.expect_value(t, fans.kind, tape.Kind.Number)
	}

	// 5. `scan_filtered` on a nested schema applies filter (instead of silently returning all rows).
	{
		schema := []parquet.Schema_Element{
			{name = "schema", repetition = .None, converted = .None, num_children = 2, has_children = true},
			{name = "id", has_type = true, phys_type = .Int32, repetition = .Required, converted = .None},
			{name = "meta", repetition = .Optional, converted = .None, num_children = 1, has_children = true},
			{name = "k", has_type = true, phys_type = .Int32, repetition = .Required, converted = .None},
		}
		id_raw: [dynamic]u8; defer delete(id_raw)
		append_i32le(&id_raw, 10)
		append_i32le(&id_raw, 20)
		append_i32le(&id_raw, 30)
		id_page := make_page_v1(id_raw[:], .Uncompressed, 3, .Plain); defer delete(id_page)

		// meta.k: max_def = 1, values for rows 0,1,2 all present (def = [1,1,1]).
		k_payload: [dynamic]u8; defer delete(k_payload)
		k_defs := make_rle_u32({1, 1, 1}, 1); defer delete(k_defs)
		append_u32le(&k_payload, u32(len(k_defs)))
		append(&k_payload, ..k_defs)
		append_i32le(&k_payload, 100)
		append_i32le(&k_payload, 200)
		append_i32le(&k_payload, 300)
		k_page := make_page_v1(k_payload[:], .Uncompressed, 3, .Plain); defer delete(k_page)

		pq := assemble_parquet_file(schema, 3, {
			{elem = schema[1], path = {"id"}, codec = .Uncompressed, num_values = 3, pages = id_page},
			{elem = schema[3], path = {"meta", "k"}, codec = .Uncompressed, num_values = 3, pages = k_page},
		})
		defer delete(pq)

		flt := parquet.Stat_Filter{
			preds       = []parquet.Stat_Pred{{column = "id", op = .Ge, value = i64(20)}},
			filter_rows = true,
		}
		st: parquet.Scan_Stats
		doc, serr := parquet.scan_filtered(pq, nil, &flt, .Parquet, {}, {}, &st)
		testing.expect_value(t, serr, nil)
		defer tape.destroy(&doc)
		testing.expect_value(t, st.rows_returned, i64(2))
		out, _, jwerr := json.write(&doc)
		testing.expect_value(t, jwerr, nil)
		defer delete(out)
		testing.expect_value(t, string(out), `[{"id":20,"meta":{"k":200}},{"id":30,"meta":{"k":300}}]`)
	}

	// 6. Cyclic `rules.Description` refused cleanly without stack overflow.
	{
		d: rules.Description
		d.allocator = context.allocator
		defer rules.description_destroy(&d)
		// Node 0: object with member "self" pointing back to node 0.
		mems := make([]rules.Member, 1)
		mems[0] = {name = "self", node = 0, required = true}
		append(&d.objects, rules.Object{members = mems, additional = rules.NONE, keys = rules.NONE})
		append(&d.nodes, rules.Node{kinds = {.Object}, array = -1, object = 0})
		d.root = 0
		elems, serr := parquet.from_rules_description(&d)
		testing.expect_value(t, serr, parquet.Schema_Map_Error.Unsupported_Rule)
		testing.expect(t, elems == nil)
	}

	// 7. Unfiltered `parquet.scan` Case C row-index preservation (`[5]` and multi-path `[1].a`, `[8].b`) across RowGroups.
	{
		sb: strings.Builder
		strings.builder_init(&sb)
		defer strings.builder_destroy(&sb)
		strings.write_byte(&sb, '[')
		for i in 0 ..< 10 {
			if i > 0 { strings.write_byte(&sb, ',') }
			strings.write_string(&sb, `{"a":`)
			tmp: [dynamic]u8; defer delete(tmp)
			append_int_p(&tmp, i * 10)
			strings.write_bytes(&sb, tmp[:])
			strings.write_string(&sb, `,"b":`)
			clear(&tmp)
			append_int_p(&tmp, i * 100 + 7)
			strings.write_bytes(&sb, tmp[:])
			strings.write_byte(&sb, '}')
		}
		strings.write_byte(&sb, ']')
		jdoc, jerr := json.build(transmute([]u8)strings.to_string(sb))
		testing.expect_value(t, jerr, nil)
		defer tape.destroy(&jdoc)
		pq, _, werr := parquet.write(&jdoc, .Parquet, {}, {row_group_rows = 3})
		testing.expect_value(t, werr, nil)
		defer delete(pq)

		// Single-step row index `.[5]` triggers Case C (not handled by 2-step partial fast path).
		p5 := []tape.Step{tape.Index(5)}
		d5, d5err := tape.demand_of({p5})
		testing.expect_value(t, d5err, nil)
		defer tape.destroy_demand(&d5)
		doc5, s5err := parquet.scan(pq, &d5)
		testing.expect_value(t, s5err, nil)
		defer tape.destroy(&doc5)
		ans5, pres5, ok5 := tape.answer({doc = &doc5}, 0, 0)
		testing.expect(t, ok5 && pres5 == .Found)
		v5a, p5a := tape.member({doc = &doc5}, ans5, "a")
		testing.expect_value(t, p5a, tape.Presence.Found)
		n5a, _ := tape.node_number(&doc5, v5a)
		testing.expect_value(t, i64(n5a.bits), i64(50))

		// Multi-path with distinct row indices `.[1].a` and `.[8].b` also triggers Case C.
		p1a := []tape.Step{tape.Index(1), tape.Name("a")}
		p8b := []tape.Step{tape.Index(8), tape.Name("b")}
		dm, dmerr := tape.demand_of({p1a, p8b})
		testing.expect_value(t, dmerr, nil)
		defer tape.destroy_demand(&dm)
		docm, smerr := parquet.scan(pq, &dm)
		testing.expect_value(t, smerr, nil)
		defer tape.destroy(&docm)
		a1, pr1, ok1 := tape.answer({doc = &docm}, 0, 0)
		testing.expect(t, ok1 && pr1 == .Found)
		n1, _ := tape.node_number(&docm, a1)
		testing.expect_value(t, i64(n1.bits), i64(10))
		a8, pr8, ok8 := tape.answer({doc = &docm}, 1, 0)
		testing.expect(t, ok8 && pr8 == .Found)
		n8, _ := tape.node_number(&docm, a8)
		testing.expect_value(t, i64(n8.bits), i64(807))

		// Fast path `build_partial_fast` emits `.Missing` for missing column and OOB Index.
		pmiss := []tape.Step{tape.All{}, tape.Name("no_such_col")}
		dmiss, dmisserr := tape.demand_of({pmiss})
		testing.expect_value(t, dmisserr, nil)
		defer tape.destroy_demand(&dmiss)
		docmiss, smisserr := parquet.scan(pq, &dmiss)
		testing.expect_value(t, smisserr, nil)
		defer tape.destroy(&docmiss)
		_, prm0, okm0 := tape.answer({doc = &docmiss}, 0, 0)
		testing.expect(t, okm0 && prm0 == .Missing)

		poob := []tape.Step{tape.Index(99), tape.Name("a")}
		doob, dooberr := tape.demand_of({poob})
		testing.expect_value(t, dooberr, nil)
		defer tape.destroy_demand(&doob)
		docoob, sooberr := parquet.scan(pq, &doob)
		testing.expect_value(t, sooberr, nil)
		defer tape.destroy(&docoob)
		_, proob, okoob := tape.answer({doc = &docoob}, 0, 0)
		testing.expect(t, okoob && proob == .Missing)
	}

	// 8. DataPageV2 4-byte-length-prefixed RLE boolean `[true]` must decode to `true` (not `false`).
	{
		schema := []parquet.Schema_Element{
			{name = "schema", repetition = .None, converted = .None, num_children = 1, has_children = true},
			{name = "flag", has_type = true, phys_type = .Boolean, repetition = .Required, converted = .None},
		}
		// 4-byte LE length (2) followed by RLE run (header 0x02 = 1 repeated value, value 0x01 = true).
		rle_prefixed := [6]u8{0x02, 0x00, 0x00, 0x00, 0x02, 0x01}
		page := make_page_v2(nil, nil, rle_prefixed[:], .Uncompressed, 1, 0, 1, .Rle, false)
		defer delete(page)
		pq := assemble_parquet_file(schema, 1, {
			{elem = schema[1], path = {"flag"}, codec = .Uncompressed, num_values = 1, pages = page},
		})
		defer delete(pq)
		doc, berr := parquet.build(pq)
		testing.expect_value(t, berr, nil)
		defer tape.destroy(&doc)
		out, _, oerr := json.write(&doc)
		testing.expect_value(t, oerr, nil)
		defer delete(out)
		testing.expect_value(t, string(out), `[{"flag":true}]`)
	}

	// 9. UINT64 column mixing `0` and `max(u64)` stays UINT64 across write + build (no float demotion),
	//    and long (>256B) escaped JSON keys roundtrip cleanly.
	{
		u_src := `[{"u":0},{"u":18446744073709551615}]`
		jdoc, jerr := json.build(transmute([]u8)u_src)
		testing.expect_value(t, jerr, nil)
		defer tape.destroy(&jdoc)
		pq, _, werr := parquet.write(&jdoc)
		testing.expect_value(t, werr, nil)
		defer delete(pq)
		pdoc, perr := parquet.build(pq)
		testing.expect_value(t, perr, nil)
		defer tape.destroy(&pdoc)
		out, _, oerr := json.write(&pdoc)
		testing.expect_value(t, oerr, nil)
		defer delete(out)
		testing.expect_value(t, string(out), u_src)

		sb: strings.Builder
		strings.builder_init(&sb)
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, `[{"k\"`)
		for _ in 0 ..< 300 { strings.write_byte(&sb, 'p') }
		strings.write_string(&sb, `":7}]`)
		ldoc, lerr := json.build(transmute([]u8)strings.to_string(sb))
		testing.expect_value(t, lerr, nil)
		defer tape.destroy(&ldoc)
		lpq, _, lwerr := parquet.write(&ldoc)
		testing.expect_value(t, lwerr, nil)
		defer delete(lpq)
		testing.expect_value(t, parquet.validate(lpq), nil)
	}

	// 10. Integer `.Ne` stats pushdown prunes a single-value RowGroup (min==max==v, null_count==0).
	{
		val_bytes: [8]u8
		intrinsics.unaligned_store((^i64le)(&val_bytes[0]), i64le(42))
		icols := []parquet.Schema_Element{
			{name = "k", has_type = true, phys_type = .Int64, repetition = .Required},
		}
		irg := parquet.Row_Group{
			num_rows = 5,
			columns = []parquet.Column_Chunk{{
				has_meta = true,
				meta_data = {
					phys_type      = .Int64,
					has_statistics = true,
					statistics = {
						has_null_count = true,
						null_count     = 0,
						has_min        = true,
						has_max        = true,
						min_value      = val_bytes[:],
						max_value      = val_bytes[:],
					},
				},
			}},
		}
		iflt := parquet.Stat_Filter{
			preds = []parquet.Stat_Pred{{column = "k", op = .Ne, value = i64(42)}},
		}
		testing.expect(t, !parquet.row_group_may_match(&irg, icols, &iflt))
	}

	// 11. Malformed Thrift footer failing mid-parse after heap allocations must not leak.
	{
		bad_footer: [dynamic]u8; defer delete(bad_footer)
		last := i16(0)
		tw_i32(&bad_footer, &last, 1, 2)
		// Field 2: schema list with 2 elements; first allocates a name string, second is truncated!
		tw_fh(&bad_footer, &last, 2, 9)
		tw_list(&bad_footer, 12, 2)
		se_last := i16(0)
		tw_fstr(&bad_footer, &se_last, 4, "allocated_schema_name_before_failure")
		append(&bad_footer, 0) // end element 0
		// Element 1: start a string field with length 100 then truncate immediately.
		se_last2 := i16(0)
		tw_fh(&bad_footer, &se_last2, 4, 8)
		tw_uvarint(&bad_footer, 100)
		// Wrap in PAR1 ... len PAR1.
		bad_pq: [dynamic]u8; defer delete(bad_pq)
		append(&bad_pq, 'P', 'A', 'R', '1')
		append(&bad_pq, ..bad_footer[:])
		append_u32le(&bad_pq, u32(len(bad_footer)))
		append(&bad_pq, 'P', 'A', 'R', '1')
		testing.expect(t, parquet.validate(bad_pq[:]) != nil)
	}
}

@(test)
parquet_budget_partial_and_utf8_edges :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Memory and node budgets enforced upfront in scan & scan_filtered before decoding multi-column RLE-null files.
	{
		ncols :: 32
		nrows :: 4000
		schema := make([]parquet.Schema_Element, 1 + ncols)
		defer delete(schema)
		schema[0] = {name = "schema", repetition = .None, converted = .None, num_children = ncols, has_children = true}
		names := make([]string, ncols)
		defer {
			for nm in names { delete(nm) }
			delete(names)
		}
		// One RLE-0 def-level stream for 4,000 all-null rows (~8 bytes!).
		defs := make([]u32, nrows)
		defer delete(defs)
		rle_defs := make_rle_u32(defs, 1)
		defer delete(rle_defs)
		page_payload: [dynamic]u8; defer delete(page_payload)
		append_u32le(&page_payload, u32(len(rle_defs)))
		append(&page_payload, ..rle_defs)
		null_page := make_page_v1(page_payload[:], .Uncompressed, nrows, .Plain)
		defer delete(null_page)

		specs := make([]Raw_Column_Spec, ncols)
		defer delete(specs)
		paths := make([][1]string, ncols)
		defer delete(paths)
		for i in 0 ..< ncols {
			tmp: [dynamic]u8; defer delete(tmp)
			append(&tmp, 'c')
			append_int_p(&tmp, i)
			names[i] = strings.clone(string(tmp[:]))
			schema[1 + i] = {name = names[i], has_type = true, phys_type = .Int32, repetition = .Optional, converted = .None}
			paths[i] = {names[i]}
			specs[i] = {elem = schema[1 + i], path = paths[i][:], codec = .Uncompressed, num_values = nrows, pages = null_page}
		}
		pq := assemble_parquet_file(schema, nrows, specs)
		defer delete(pq)

		// Memory budget (256 KiB < 32 * 4000 * 16 = 2 MiB) refused upfront on scan.
		pall := []tape.Step{tape.All{}}
		dall, dall_err := tape.demand_of({pall})
		testing.expect_value(t, dall_err, nil)
		defer tape.destroy_demand(&dall)

		_, merr := parquet.scan(pq, &dall, .Parquet, {}, {budget = {memory = 256 * 1024}})
		mex, is_mex := merr.(tape.Exceeded)
		testing.expect(t, is_mex && mex.kind == .Memory)

		// Node budget (1000 < 128000) refused upfront on scan.
		_, nerr := parquet.scan(pq, &dall, .Parquet, {}, {budget = {nodes = 1000}})
		nex, is_nex := nerr.(tape.Exceeded)
		testing.expect(t, is_nex && nex.kind == .Nodes)

		// scan_filtered with row filter also enforces cumulative memory budget upfront.
		flt := parquet.Stat_Filter{
			preds       = []parquet.Stat_Pred{{column = "c0", op = .Is_Null}},
			filter_rows = true,
		}
		_, fmerr := parquet.scan_filtered(pq, nil, &flt, .Parquet, {}, {budget = {memory = 256 * 1024}})
		fmex, is_fmex := fmerr.(tape.Exceeded)
		testing.expect(t, is_fmex && fmex.kind == .Memory)
	}

	// 2. Column-pruned scan Case C emits CONTAINER_PARTIAL row objects with full schema count and .Not_Loaded for pruned columns.
	{
		jdoc, jerr := json.build(transmute([]u8)string(`[{"a":1,"b":10,"c":100},{"a":2,"b":20,"c":200},{"a":3,"b":30,"c":300}]`))
		testing.expect_value(t, jerr, nil)
		defer tape.destroy(&jdoc)
		pq, _, werr := parquet.write(&jdoc)
		testing.expect_value(t, werr, nil)
		defer delete(pq)

		// Multi-index demand `[0].a` and `[1].b` prunes `c` and routes through Case C (`build.query`).
		p0 := []tape.Step{tape.Index(0), tape.Name("a")}
		p1 := []tape.Step{tape.Index(1), tape.Name("b")}
		dem, derr := tape.demand_of({p0, p1})
		testing.expect_value(t, derr, nil)
		defer tape.destroy_demand(&dem)

		sdoc, serr := parquet.scan(pq, &dem)
		testing.expect_value(t, serr, nil)
		defer tape.destroy(&sdoc)

		a0, pr0, ok0 := tape.answer({doc = &sdoc}, 0, 0)
		testing.expect(t, ok0 && pr0 == .Found)
		n0, _ := tape.node_number(&sdoc, a0)
		testing.expect_value(t, i64(n0.bits), i64(1))
		a1, pr1, ok1 := tape.answer({doc = &sdoc}, 1, 0)
		testing.expect(t, ok1 && pr1 == .Found)
		n1, _ := tape.node_number(&sdoc, a1)
		testing.expect_value(t, i64(n1.bits), i64(20))

		// Verify row 0 object is partial, raw count == 3, tape.length returns .Not_Loaded,
		// pruned `c` returns .Not_Loaded, and json.write refuses to serialize the partial container.
		row0, r0pr := tape.element({doc = &sdoc}, tape.ROOT, 0)
		testing.expect_value(t, r0pr, tape.Presence.Found)
		testing.expect(t, (sdoc.nodes[row0].spelling & tape.CONTAINER_PARTIAL) != 0)
		testing.expect_value(t, sdoc.nodes[row0].spelling & tape.MAX_CHILDREN, u16(3))
		_, lpr, lerr := tape.length({doc = &sdoc}, row0, context.allocator)
		testing.expect_value(t, lerr, nil)
		testing.expect_value(t, lpr, tape.Presence.Not_Loaded)
		_, cpr := tape.member({doc = &sdoc}, row0, "c")
		testing.expect_value(t, cpr, tape.Presence.Not_Loaded)
		_, _, pwerr := json.write(&sdoc, .Json, {node = row0})
		testing.expect(t, pwerr != nil)
	}

	// 3. Parquet UTF-8 schema name validation + SPELLING_LAX key lookup & hashing on >= 8 column Tabular_Ext.
	{
		bad_bytes := [3]u8{'c', 0xFF, '7'}
		bad_name := string(bad_bytes[:])
		col_names := [10]string{"c0", "c1", "c2", "c3", "c4", "c5", "c6", bad_name, "c8", "c9"}
		schema: [11]parquet.Schema_Element
		schema[0] = {name = "schema", repetition = .None, converted = .None, num_children = 10, has_children = true}
		pages: [10][]u8
		defer for p in pages { delete(p) }
		paths: [10][1]string
		specs: [10]Raw_Column_Spec
		for i in 0 ..< 10 {
			schema[1 + i] = {name = col_names[i], has_type = true, phys_type = .Int32, repetition = .Required, converted = .None}
			raw := transmute([4]u8)i32le(i32(200 + i))
			pages[i] = make_page_v1(raw[:], .Uncompressed, 1, .Plain)
			paths[i] = {col_names[i]}
			specs[i] = {elem = schema[1 + i], path = paths[i][:], codec = .Uncompressed, num_values = 1, pages = pages[i]}
		}
		pq := assemble_parquet_file(schema[:], 1, specs[:])
		defer delete(pq)

		decoded_name := "c\uFFFD7"
		// Strict mode refuses invalid UTF-8 schema names across all read entry points.
		testing.expect(t, parquet.validate(pq) != nil)
		_, bstrict := parquet.build(pq)
		testing.expect(t, bstrict != nil)
		_, sstrict := parquet.scan(pq, nil)
		testing.expect(t, sstrict != nil)
		_, fstrict := parquet.find(pq, {tape.Index(0), tape.Name(decoded_name)})
		testing.expect(t, fstrict != nil)
		rec_s := parquet.records_open(pq)
		defer tape.destroy_records(&rec_s)
		rs_out: [1]tape.Record
		rs_docs: [1]tape.Document
		testing.expect_value(t, parquet.records_scan(&rec_s, nil, rs_out[:], rs_docs[:]), 0)
		testing.expect(t, rec_s.err != nil)

		// Lax UTF-8 tolerance accepts, marks .Tolerated, and resolves decoded U+FFFD key across build/find/scan/records.
		lax_opts := parquet.Options{tolerate = {.Invalid_Utf8}}
		testing.expect_value(t, parquet.validate(pq, .Parquet, lax_opts), nil)

		doc, blax := parquet.build(pq, .Parquet, lax_opts)
		testing.expect_value(t, blax, nil)
		defer tape.destroy(&doc)
		testing.expect(t, .Tolerated in doc.flags)
		r0, _ := tape.element({doc = &doc}, tape.ROOT, 0)
		v7, pr7 := tape.member({doc = &doc}, r0, decoded_name)
		testing.expect_value(t, pr7, tape.Presence.Found)
		n7, _ := tape.node_number(&doc, v7)
		testing.expect_value(t, i64(n7.bits), i64(207))
		tab := doc.ext.format.(tape.Tabular_Ext)
		testing.expect_value(t, doc.format.key_hash(doc.src, tab.keys[7]), tape.text_hash(transmute([]u8)decoded_name))

		fans, ferr := parquet.find(pq, {tape.Index(0), tape.Name(decoded_name)}, .Parquet, {}, lax_opts)
		testing.expect_value(t, ferr, nil)
		testing.expect_value(t, fans.outcome, tape.Presence.Found)
		testing.expect(t, fans.tolerated)

		dem, derr := tape.demand_of({[]tape.Step{tape.Index(0), tape.Name(decoded_name)}})
		testing.expect_value(t, derr, nil)
		defer tape.destroy_demand(&dem)
		sdoc, serr := parquet.scan(pq, &dem, .Parquet, {}, lax_opts)
		testing.expect_value(t, serr, nil)
		defer tape.destroy(&sdoc)
		sa, spr, sok := tape.answer({doc = &sdoc}, 0, 0)
		testing.expect(t, sok && spr == .Found)
		sn, _ := tape.node_number(&sdoc, sa)
		testing.expect_value(t, i64(sn.bits), i64(207))

		rec := parquet.records_open(pq, .Elements, .Parquet, lax_opts)
		defer tape.destroy_records(&rec)
		r_out: [1]tape.Record
		r_docs: [1]tape.Document
		rn := parquet.records_scan(&rec, nil, r_out[:], r_docs[:])
		testing.expect_value(t, rec.err, nil)
		testing.expect_value(t, rn, 1)
		testing.expect(t, .Tolerated in r_docs[0].flags)
		rv7, rpr7 := tape.member({doc = &r_docs[0]}, tape.ROOT, decoded_name)
		testing.expect_value(t, rpr7, tape.Presence.Found)
		rn7, _ := tape.node_number(&r_docs[0], rv7)
		testing.expect_value(t, i64(rn7.bits), i64(207))
	}

	// 4. Case C column-pruned scan with duplicate kept column names (`[a, a, b]` and 64-col `[a, a, c2..c63]`) under .First & .Last.
	{
		// 4a: 3-column `[a, a, b]` with 3 rows; demand `[0].a` and `[1].a` prunes `b` and compacts duplicate `a`.
		schema := [4]parquet.Schema_Element{
			{name = "schema", repetition = .None, converted = .None, num_children = 3, has_children = true},
			{name = "a", has_type = true, phys_type = .Int32, repetition = .Required, converted = .None},
			{name = "a", has_type = true, phys_type = .Int32, repetition = .Required, converted = .None},
			{name = "b", has_type = true, phys_type = .Int32, repetition = .Required, converted = .None},
		}
		a0_raw := transmute([12]u8)[3]i32le{1, 2, 3}
		a1_raw := transmute([12]u8)[3]i32le{10, 20, 30}
		b_raw := transmute([12]u8)[3]i32le{100, 200, 300}
		pa0 := make_page_v1(a0_raw[:], .Uncompressed, 3, .Plain); defer delete(pa0)
		pa1 := make_page_v1(a1_raw[:], .Uncompressed, 3, .Plain); defer delete(pa1)
		pb := make_page_v1(b_raw[:], .Uncompressed, 3, .Plain); defer delete(pb)
		p_a := [1]string{"a"}
		p_b := [1]string{"b"}
		pq := assemble_parquet_file(schema[:], 3, {
			{elem = schema[1], path = p_a[:], codec = .Uncompressed, num_values = 3, pages = pa0},
			{elem = schema[2], path = p_a[:], codec = .Uncompressed, num_values = 3, pages = pa1},
			{elem = schema[3], path = p_b[:], codec = .Uncompressed, num_values = 3, pages = pb},
		})
		defer delete(pq)

		p0 := []tape.Step{tape.Index(0), tape.Name("a")}
		p1 := []tape.Step{tape.Index(1), tape.Name("a")}
		dem, derr := tape.demand_of({p0, p1})
		testing.expect_value(t, derr, nil)
		defer tape.destroy_demand(&dem)

		Case_Dup :: struct {
			dups:  tape.Duplicates,
			want0: i64,
			want1: i64,
		}
		for tc in ([2]Case_Dup{{.First, 1, 2}, {.Last, 10, 20}}) {
			sdoc, serr := parquet.scan(pq, &dem, .Parquet, {}, {dups = tc.dups})
			testing.expect_value(t, serr, nil)
			defer tape.destroy(&sdoc)

			a0, pr0, ok0 := tape.answer({doc = &sdoc}, 0, 0)
			testing.expect(t, ok0 && pr0 == .Found)
			n0, _ := tape.node_number(&sdoc, a0)
			testing.expect_value(t, i64(n0.bits), tc.want0)

			a1, pr1, ok1 := tape.answer({doc = &sdoc}, 1, 0)
			testing.expect(t, ok1 && pr1 == .Found)
			n1, _ := tape.node_number(&sdoc, a1)
			testing.expect_value(t, i64(n1.bits), tc.want1)

			// Every row object must have CONTAINER_PARTIAL, raw count 3, and .Not_Loaded on pruned `b`.
			for r in 0 ..< 3 {
				row_n, rpr := tape.element({doc = &sdoc}, tape.ROOT, r)
				testing.expect_value(t, rpr, tape.Presence.Found)
				testing.expect(t, (sdoc.nodes[row_n].spelling & tape.CONTAINER_PARTIAL) != 0)
				testing.expect_value(t, sdoc.nodes[row_n].spelling & tape.MAX_CHILDREN, u16(3))
				_, bpr := tape.member({doc = &sdoc}, row_n, "b")
				testing.expect_value(t, bpr, tape.Presence.Not_Loaded)
			}
		}

		// 4b: 64-column `[a, a, c2..c63]` with 3 rows; verify compaction + partial stamping across wide schema.
		ncols64 :: 64
		sch64 := make([]parquet.Schema_Element, 1 + ncols64); defer delete(sch64)
		sch64[0] = {name = "schema", repetition = .None, converted = .None, num_children = ncols64, has_children = true}
		names64 := make([]string, ncols64)
		defer {
			for nm in names64 { delete(nm) }
			delete(names64)
		}
		paths64 := make([][1]string, ncols64); defer delete(paths64)
		specs64 := make([]Raw_Column_Spec, ncols64); defer delete(specs64)
		for i in 0 ..< ncols64 {
			if i == 0 || i == 1 {
				names64[i] = strings.clone("a")
			} else {
				tmp: [dynamic]u8; defer delete(tmp)
				append(&tmp, 'c')
				append_int_p(&tmp, i)
				names64[i] = strings.clone(string(tmp[:]))
			}
			sch64[1 + i] = {name = names64[i], has_type = true, phys_type = .Int32, repetition = .Required, converted = .None}
			paths64[i] = {names64[i]}
			pg := pa0 if i == 0 else pa1 if i == 1 else pb
			specs64[i] = {elem = sch64[1 + i], path = paths64[i][:], codec = .Uncompressed, num_values = 3, pages = pg}
		}
		pq64 := assemble_parquet_file(sch64, 3, specs64)
		defer delete(pq64)
		for tc in ([2]Case_Dup{{.First, 1, 2}, {.Last, 10, 20}}) {
			sdoc, serr := parquet.scan(pq64, &dem, .Parquet, {}, {dups = tc.dups})
			testing.expect_value(t, serr, nil)
			defer tape.destroy(&sdoc)
			a0, pr0, ok0 := tape.answer({doc = &sdoc}, 0, 0)
			testing.expect(t, ok0 && pr0 == .Found)
			n0, _ := tape.node_number(&sdoc, a0)
			testing.expect_value(t, i64(n0.bits), tc.want0)
			for r in 0 ..< 3 {
				row_n, rpr := tape.element({doc = &sdoc}, tape.ROOT, r)
				testing.expect_value(t, rpr, tape.Presence.Found)
				testing.expect(t, (sdoc.nodes[row_n].spelling & tape.CONTAINER_PARTIAL) != 0)
				testing.expect_value(t, sdoc.nodes[row_n].spelling & tape.MAX_CHILDREN, u16(ncols64))
				_, cpr := tape.member({doc = &sdoc}, row_n, "c63")
				testing.expect_value(t, cpr, tape.Presence.Not_Loaded)
			}
		}
	}

	// 5. Parquet nested MAP duplicate-key parity (validate, records_validate, build, filtered scan_nested) & SPELLING_LAX filter matching.
	{
		// 5a: Non-string-keyed MAP<Int32, Int32> with duplicate entry field names ["k", "k"] refused under .Refuse.
		ns_schema := []parquet.Schema_Element{
			{name = "schema", repetition = .None, converted = .None, num_children = 1, has_children = true},
			{name = "m", repetition = .Optional, converted = .Map, num_children = 1, has_children = true},
			{name = "key_value", repetition = .Repeated, converted = .None, num_children = 2, has_children = true},
			{name = "k", has_type = true, phys_type = .Int32, repetition = .Required, converted = .None},
			{name = "k", has_type = true, phys_type = .Int32, repetition = .Required, converted = .None},
		}
		kv_payload: [dynamic]u8; defer delete(kv_payload)
		rle_rep := make_rle_u32({0}, 1); defer delete(rle_rep)
		rle_def := make_rle_u32({2}, 2); defer delete(rle_def)
		append_u32le(&kv_payload, u32(len(rle_rep))); append(&kv_payload, ..rle_rep)
		append_u32le(&kv_payload, u32(len(rle_def))); append(&kv_payload, ..rle_def)
		append_i32le(&kv_payload, 7)
		kv_page := make_page_v1(kv_payload[:], .Uncompressed, 1, .Plain); defer delete(kv_page)
		p_kv := [3]string{"m", "key_value", "k"}
		pq_ns := assemble_parquet_file(ns_schema, 1, {
			{elem = ns_schema[3], path = p_kv[:], codec = .Uncompressed, num_values = 1, pages = kv_page},
			{elem = ns_schema[4], path = p_kv[:], codec = .Uncompressed, num_values = 1, pages = kv_page},
		})
		defer delete(pq_ns)
		testing.expect(t, parquet.validate(pq_ns, .Parquet, {dups = .Refuse}) != nil)
		_, b_ns := parquet.build(pq_ns, .Parquet, {dups = .Refuse})
		testing.expect(t, b_ns != nil)

		// 5b: String-keyed MAP<Utf8, Int32> with duplicate key "dup" (values 10, 20) + lax-UTF8 `id` column name.
		bad_id_b := [3]u8{'i', 0xFF, 'd'}
		bad_id := string(bad_id_b[:])
		dec_id := "i\uFFFDd"
		sm_schema := []parquet.Schema_Element{
			{name = "schema", repetition = .None, converted = .None, num_children = 2, has_children = true},
			{name = bad_id, has_type = true, phys_type = .Int32, repetition = .Required, converted = .None},
			{name = "m", repetition = .Optional, converted = .Map, num_children = 1, has_children = true},
			{name = "key_value", repetition = .Repeated, converted = .None, num_children = 2, has_children = true},
			{name = "key", has_type = true, phys_type = .Byte_Array, repetition = .Required, converted = .Utf8},
			{name = "value", has_type = true, phys_type = .Int32, repetition = .Required, converted = .None},
		}
		id_raw := transmute([4]u8)i32le(5)
		id_pg := make_page_v1(id_raw[:], .Uncompressed, 1, .Plain); defer delete(id_pg)
		k_pay: [dynamic]u8; defer delete(k_pay)
		k_rep := make_rle_u32({0, 1}, 1); defer delete(k_rep)
		k_def := make_rle_u32({2, 2}, 2); defer delete(k_def)
		append_u32le(&k_pay, u32(len(k_rep))); append(&k_pay, ..k_rep)
		append_u32le(&k_pay, u32(len(k_def))); append(&k_pay, ..k_def)
		append_u32le(&k_pay, 3); append(&k_pay, 'd', 'u', 'p')
		append_u32le(&k_pay, 3); append(&k_pay, 'd', 'u', 'p')
		k_pg := make_page_v1(k_pay[:], .Uncompressed, 2, .Plain); defer delete(k_pg)

		v_pay: [dynamic]u8; defer delete(v_pay)
		append_u32le(&v_pay, u32(len(k_rep))); append(&v_pay, ..k_rep)
		append_u32le(&v_pay, u32(len(k_def))); append(&v_pay, ..k_def)
		append_i32le(&v_pay, 10)
		append_i32le(&v_pay, 20)
		v_pg := make_page_v1(v_pay[:], .Uncompressed, 2, .Plain); defer delete(v_pg)

		p_id := [1]string{bad_id}
		p_mk := [3]string{"m", "key_value", "key"}
		p_mv := [3]string{"m", "key_value", "value"}
		pq_sm := assemble_parquet_file(sm_schema, 1, {
			{elem = sm_schema[1], path = p_id[:], codec = .Uncompressed, num_values = 1, pages = id_pg},
			{elem = sm_schema[4], path = p_mk[:], codec = .Uncompressed, num_values = 2, pages = k_pg},
			{elem = sm_schema[5], path = p_mv[:], codec = .Uncompressed, num_values = 2, pages = v_pg},
		})
		defer delete(pq_sm)

		// Under .Refuse (with lax UTF-8 for the schema name): validate, records_validate, build, and filtered scan_nested ALL refuse.
		ref_opts := parquet.Options{dups = .Refuse, tolerate = {.Invalid_Utf8}}
		testing.expect(t, parquet.validate(pq_sm, .Parquet, ref_opts) != nil)
		rec_v := parquet.records_open(pq_sm, .Elements, .Parquet, ref_opts)
		defer tape.destroy_records(&rec_v)
		rout: [1]tape.Record
		testing.expect_value(t, parquet.records_validate(&rec_v, rout[:]), 1)
		testing.expect(t, rec_v.err != nil)

		flt := parquet.Stat_Filter{
			preds       = []parquet.Stat_Pred{{column = dec_id, op = .Eq, value = i64(5)}},
			filter_rows = true,
		}
		_, sf_ref := parquet.scan_filtered(pq_sm, nil, &flt, .Parquet, {}, ref_opts)
		testing.expect(t, sf_ref != nil)

		// Filtered scan_nested matches SPELLING_LAX column name `dec_id` AND applies dups = .First (returning 10, not 20).
		first_opts := parquet.Options{dups = .First, tolerate = {.Invalid_Utf8}}
		doc_f, sf_err := parquet.scan_filtered(pq_sm, nil, &flt, .Parquet, {}, first_opts)
		testing.expect_value(t, sf_err, nil)
		defer tape.destroy(&doc_f)
		r0, r0p := tape.element({doc = &doc_f}, tape.ROOT, 0)
		testing.expect_value(t, r0p, tape.Presence.Found)
		mn, mp := tape.member({doc = &doc_f}, r0, "m")
		testing.expect_value(t, mp, tape.Presence.Found)
		dn, dp := tape.member({doc = &doc_f}, mn, "dup")
		testing.expect_value(t, dp, tape.Presence.Found)
		nv, _ := tape.node_number(&doc_f, dn)
		testing.expect_value(t, i64(nv.bits), i64(10))
	}
}

@(private = "file")
append_f64le :: proc(buf: ^[dynamic]u8, v: f64) {
	b: [8]u8
	intrinsics.unaligned_store((^u64le)(&b[0]), u64le(transmute(u64)v))
	append(buf, ..b[:])
}

@(private = "file")
encode_dbp_i32 :: proc(vals: []i32, alloc := context.allocator) -> []u8 {
	out := make([dynamic]u8, alloc)
	tw_uvarint(&out, 128) // block_size
	tw_uvarint(&out, 4)   // miniblocks_per_block (32 vals/mb)
	tw_uvarint(&out, u64(len(vals)))
	if len(vals) == 0 {
		tw_zz64(&out, 0)
		return out[:]
	}
	tw_zz64(&out, i64(vals[0]))
	idx := 1
	for idx < len(vals) {
		end := min(idx + 128, len(vals))
		cnt := end - idx
		deltas: [128]i32
		min_d := max(i32)
		for k in 0 ..< cnt {
			d := i32(u32(vals[idx + k]) - u32(vals[idx + k - 1]))
			deltas[k] = d
			if d < min_d { min_d = d }
		}
		tw_zz64(&out, i64(min_d))
		bws: [4]u8
		for m in 0 ..< 4 {
			mlo := m * 32
			if mlo >= cnt {
				bws[m] = 0
				continue
			}
			mhi := min(mlo + 32, cnt)
			mx := u32(0)
			for k in mlo ..< mhi {
				adj := u32(deltas[k]) - u32(min_d)
				if adj > mx { mx = adj }
			}
			bws[m] = u8(32 - intrinsics.count_leading_zeros(mx)) if mx != 0 else 0
		}
		append(&out, ..bws[:])
		for m in 0 ..< 4 {
			mlo := m * 32
			if mlo >= cnt {
				break
			}
			bw := uint(bws[m])
			if bw == 0 { continue }
			bit_buf := u64(0)
			bits_in := uint(0)
			for j in 0 ..< 32 {
				adj := u32(deltas[mlo + j]) - u32(min_d) if mlo + j < cnt else u32(0)
				bit_buf |= u64(adj) << bits_in
				bits_in += bw
				for bits_in >= 8 {
					append(&out, u8(bit_buf & 0xFF))
					bit_buf >>= 8
					bits_in -= 8
				}
			}
			if bits_in > 0 {
				append(&out, u8(bit_buf & 0xFF))
			}
		}
		idx = end
	}
	return out[:]
}

@(private = "file")
encode_delta_byte_array_raw :: proc(prefix_lens, suffix_lens: []i32, suffixes: []u8, alloc := context.allocator) -> []u8 {
	p := encode_dbp_i32(prefix_lens, alloc)
	defer delete(p, alloc)
	s := encode_dbp_i32(suffix_lens, alloc)
	defer delete(s, alloc)
	out := make([dynamic]u8, 0, len(p) + len(s) + len(suffixes), alloc)
	append(&out, ..p)
	append(&out, ..s)
	append(&out, ..suffixes)
	return out[:]
}

@(private = "file")
encode_delta_byte_array :: proc(vals: [][]u8, alloc := context.allocator) -> []u8 {
	plens := make([]i32, len(vals), alloc)
	defer delete(plens, alloc)
	slens := make([]i32, len(vals), alloc)
	defer delete(slens, alloc)
	sbytes := make([dynamic]u8, alloc)
	defer delete(sbytes)
	prev: []u8
	for v, i in vals {
		k := 0
		lim := min(len(prev), len(v))
		for k < lim && prev[k] == v[k] {
			k += 1
		}
		plens[i] = i32(k)
		slens[i] = i32(len(v) - k)
		if len(v) > k {
			append(&sbytes, ..v[k:])
		}
		prev = v
	}
	return encode_delta_byte_array_raw(plens, slens, sbytes[:], alloc)
}

@(private = "file")
encode_byte_stream_split :: proc(plain: []u8, count, width: int, alloc := context.allocator) -> []u8 {
	out := make([]u8, count * width, alloc)
	for b in 0 ..< width {
		for i in 0 ..< count {
			out[b * count + i] = plain[i * width + b]
		}
	}
	return out
}

@(test)
parquet_delta_byte_array_v1_v2_flba_and_corrupt :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Round-trip across DataPage V1 & V2: empty strings, shared prefixes, full resets, UTF-8, nulls,
	//    multiple pages in one column chunk, and FIXED_LEN_BYTE_ARRAY (raw + UUID).
	schema := []parquet.Schema_Element{
		{name = "schema", repetition = .None, converted = .None, num_children = 4, has_children = true},
		{name = "s_v1", has_type = true, phys_type = .Byte_Array, repetition = .Optional, converted = .Utf8, logical = {kind = .String}},
		{name = "s_v2", has_type = true, phys_type = .Byte_Array, repetition = .Optional, converted = .Utf8, logical = {kind = .String}},
		{name = "flba", has_type = true, phys_type = .Fixed_Len_Byte_Array, type_length = 4, repetition = .Required, converted = .None},
		{name = "uid",  has_type = true, phys_type = .Fixed_Len_Byte_Array, type_length = 16, repetition = .Optional, converted = .None, logical = {kind = .Uuid}},
	}

	// 7 rows across 2 pages for s_v1 (page 0: 4 rows, page 1: 3 rows -> verifies prev resets per page!).
	// Rows:
	//   0: s_v1="",              s_v2="apple",       flba="abcd", uid=0123...0001
	//   1: s_v1="apple",         s_v2="application", flba="abce", uid=0123...0002
	//   2: s_v1="application",   s_v2=null,          flba="abxy", uid=null
	//   3: s_v1=null,            s_v2="apply",       flba="zzzz", uid=0123...00ff
	//   4: s_v1="český",         s_v2="",            flba="zz00", uid=ffffffff...0000
	//   5: s_v1="český 🚀",      s_v2="český 🚀",    flba="zz01", uid=ffffffff...0001
	//   6: s_v1="zebra",         s_v2="česko",       flba="0000", uid=null

	// Column 0 (`s_v1`): two DataPage V1 pages.
	s1_p0_vals := encode_delta_byte_array({
		transmute([]u8)string(""),
		transmute([]u8)string("apple"),
		transmute([]u8)string("application"),
	})
	defer delete(s1_p0_vals)
	s1_p0_def := make_rle_u32({1, 1, 1, 0}, 1); defer delete(s1_p0_def)
	s1_p0_pay: [dynamic]u8; defer delete(s1_p0_pay)
	append_u32le(&s1_p0_pay, u32(len(s1_p0_def))); append(&s1_p0_pay, ..s1_p0_def)
	append(&s1_p0_pay, ..s1_p0_vals)
	s1_page0 := make_page_v1(s1_p0_pay[:], .Zstd, 4, .Delta_Byte_Array); defer delete(s1_page0)

	s1_p1_vals := encode_delta_byte_array({
		transmute([]u8)string("český"),
		transmute([]u8)string("český 🚀"),
		transmute([]u8)string("zebra"),
	})
	defer delete(s1_p1_vals)
	s1_p1_def := make_rle_u32({1, 1, 1}, 1); defer delete(s1_p1_def)
	s1_p1_pay: [dynamic]u8; defer delete(s1_p1_pay)
	append_u32le(&s1_p1_pay, u32(len(s1_p1_def))); append(&s1_p1_pay, ..s1_p1_def)
	append(&s1_p1_pay, ..s1_p1_vals)
	s1_page1 := make_page_v1(s1_p1_pay[:], .Zstd, 3, .Delta_Byte_Array); defer delete(s1_page1)

	s1_pages: [dynamic]u8; defer delete(s1_pages)
	append(&s1_pages, ..s1_page0)
	append(&s1_pages, ..s1_page1)

	// Column 1 (`s_v2`): DataPage V2 compressed with Snappy.
	s2_def := make_rle_u32({1, 1, 0, 1, 1, 1, 1}, 1); defer delete(s2_def)
	s2_vals := encode_delta_byte_array({
		transmute([]u8)string("apple"),
		transmute([]u8)string("application"),
		transmute([]u8)string("apply"),
		transmute([]u8)string(""),
		transmute([]u8)string("český 🚀"),
		transmute([]u8)string("česko"),
	})
	defer delete(s2_vals)
	s2_page := make_page_v2(nil, s2_def, s2_vals, .Snappy, 7, 1, 7, .Delta_Byte_Array, true)
	defer delete(s2_page)

	// Column 2 (`flba`): DataPage V2 uncompressed FLBA(4).
	flba_vals := encode_delta_byte_array({
		transmute([]u8)string("abcd"),
		transmute([]u8)string("abce"),
		transmute([]u8)string("abxy"),
		transmute([]u8)string("zzzz"),
		transmute([]u8)string("zz00"),
		transmute([]u8)string("zz01"),
		transmute([]u8)string("0000"),
	})
	defer delete(flba_vals)
	flba_page := make_page_v2(nil, nil, flba_vals, .Uncompressed, 7, 0, 7, .Delta_Byte_Array, false)
	defer delete(flba_page)

	// Column 3 (`uid`): DataPage V1 FLBA(16) with logical UUID + nulls.
	u0 := [16]u8{0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef, 0xfe, 0xdc, 0xba, 0x98, 0x76, 0x54, 0x00, 0x01}
	u1 := [16]u8{0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef, 0xfe, 0xdc, 0xba, 0x98, 0x76, 0x54, 0x00, 0x02}
	u3 := [16]u8{0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef, 0xfe, 0xdc, 0xba, 0x98, 0x76, 0x54, 0x00, 0xff}
	u4 := [16]u8{0xff, 0xff, 0xff, 0xff, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00}
	u5 := [16]u8{0xff, 0xff, 0xff, 0xff, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01}
	uid_vals := encode_delta_byte_array({u0[:], u1[:], u3[:], u4[:], u5[:]})
	defer delete(uid_vals)
	uid_def := make_rle_u32({1, 1, 0, 1, 1, 1, 0}, 1); defer delete(uid_def)
	uid_pay: [dynamic]u8; defer delete(uid_pay)
	append_u32le(&uid_pay, u32(len(uid_def))); append(&uid_pay, ..uid_def)
	append(&uid_pay, ..uid_vals)
	uid_page := make_page_v1(uid_pay[:], .Uncompressed, 7, .Delta_Byte_Array); defer delete(uid_page)

	pq := assemble_parquet_file(schema, 7, {
		{elem = schema[1], path = {"s_v1"}, codec = .Zstd, num_values = 7, pages = s1_pages[:]},
		{elem = schema[2], path = {"s_v2"}, codec = .Snappy, num_values = 7, pages = s2_page},
		{elem = schema[3], path = {"flba"}, codec = .Uncompressed, num_values = 7, pages = flba_page},
		{elem = schema[4], path = {"uid"},  codec = .Uncompressed, num_values = 7, pages = uid_page},
	})
	defer delete(pq)

	testing.expect_value(t, parquet.validate(pq), nil)
	doc, berr := parquet.build(pq)
	testing.expect_value(t, berr, nil)
	defer tape.destroy(&doc)

	r := tape.Reader{doc = &doc}
	want_s1 := [7]string{"", "apple", "application", "", "český", "český 🚀", "zebra"}
	want_s1_null := [7]bool{false, false, false, true, false, false, false}
	want_s2 := [7]string{"apple", "application", "", "apply", "", "český 🚀", "česko"}
	want_s2_null := [7]bool{false, false, true, false, false, false, false}
	want_flba := [7]string{"abcd", "abce", "abxy", "zzzz", "zz00", "zz01", "0000"}
	want_uid := [7]string{
		"01234567-89ab-cdef-fedc-ba9876540001",
		"01234567-89ab-cdef-fedc-ba9876540002",
		"",
		"01234567-89ab-cdef-fedc-ba98765400ff",
		"ffffffff-0000-0000-0000-000000000000",
		"ffffffff-0000-0000-0000-000000000001",
		"",
	}
	want_uid_null := [7]bool{false, false, true, false, false, false, true}

	for row_i in 0 ..< 7 {
		rn, rp := tape.element(r, tape.ROOT, row_i)
		testing.expect_value(t, rp, tape.Presence.Found)

		n1, _ := tape.member(r, rn, "s_v1")
		if want_s1_null[row_i] {
			testing.expect_value(t, doc.nodes[n1].kind, tape.Kind.Null)
		} else {
			t1, ok1 := tape.node_text(&doc, n1, nil)
			testing.expect(t, ok1 && t1 == want_s1[row_i])
		}

		n2, _ := tape.member(r, rn, "s_v2")
		if want_s2_null[row_i] {
			testing.expect_value(t, doc.nodes[n2].kind, tape.Kind.Null)
		} else {
			t2, ok2 := tape.node_text(&doc, n2, nil)
			testing.expect(t, ok2 && t2 == want_s2[row_i])
		}

		nf, _ := tape.member(r, rn, "flba")
		testing.expect_value(t, doc.nodes[nf].kind, tape.Kind.Bytes)
		tf, okf := tape.node_text(&doc, nf, nil)
		testing.expect(t, okf && tf == want_flba[row_i])

		nu, _ := tape.member(r, rn, "uid")
		if want_uid_null[row_i] {
			testing.expect_value(t, doc.nodes[nu].kind, tape.Kind.Null)
		} else {
			tu, oku := tape.node_text(&doc, nu, nil)
			testing.expect(t, oku && tu == want_uid[row_i])
		}
	}

	// 2. Corruption & validation guards for DELTA_BYTE_ARRAY.
	s_only := []parquet.Schema_Element{
		{name = "schema", repetition = .None, converted = .None, num_children = 1, has_children = true},
		{name = "s", has_type = true, phys_type = .Byte_Array, repetition = .Required, converted = .Utf8, logical = {kind = .String}},
	}
	check_bad_dba :: proc(t: ^testing.T, schema: []parquet.Schema_Element, raw_vals: []u8, nvals: i32, want_code: string) {
		pg := make_page_v1(raw_vals, .Uncompressed, nvals, .Delta_Byte_Array)
		defer delete(pg)
		pq := assemble_parquet_file(schema, i64(nvals), {
			{elem = schema[1], path = {schema[1].name}, codec = .Uncompressed, num_values = i64(nvals), pages = pg},
		})
		defer delete(pq)
		verr := parquet.validate(pq)
		f, is_f := verr.(tape.Fault)
		got_code := f.rules.details[f.detail].code if (is_f && f.rules != nil && int(f.detail) < len(f.rules.details)) else ""
		testing.expectf(t, is_f && got_code == want_code, "expected fault %q, got %v (%q)", want_code, verr, got_code)
		_, berr := parquet.build(pq)
		bf, is_bf := berr.(tape.Fault)
		bgot_code := bf.rules.details[bf.detail].code if (is_bf && bf.rules != nil && int(bf.detail) < len(bf.rules.details)) else ""
		testing.expectf(t, is_bf && bgot_code == want_code, "expected build fault %q, got %v (%q)", want_code, berr, bgot_code)
	}

	// 2a. First value has prefix_len > 0 (must be 0).
	bad_first := encode_delta_byte_array_raw({1}, {2}, transmute([]u8)string("hi"))
	defer delete(bad_first)
	check_bad_dba(t, s_only, bad_first, 1, "bad_data")

	// 2b. Second value has prefix_len > len(prev).
	bad_plen := encode_delta_byte_array_raw({0, 5}, {3, 1}, transmute([]u8)string("abcx"))
	defer delete(bad_plen)
	check_bad_dba(t, s_only, bad_plen, 2, "bad_data")

	// 2c. Negative prefix_len.
	bad_neg_p := encode_delta_byte_array_raw({0, -1}, {3, 1}, transmute([]u8)string("abcx"))
	defer delete(bad_neg_p)
	check_bad_dba(t, s_only, bad_neg_p, 2, "bad_data")

	// 2d. Negative suffix_len.
	bad_neg_s := encode_delta_byte_array_raw({0}, {-2}, nil)
	defer delete(bad_neg_s)
	check_bad_dba(t, s_only, bad_neg_s, 1, "bad_data")

	// 2e. Truncated suffix bytes.
	bad_trunc := encode_delta_byte_array_raw({0, 2}, {3, 10}, transmute([]u8)string("abcxy"))
	defer delete(bad_trunc)
	check_bad_dba(t, s_only, bad_trunc, 2, "bad_data")

	// 2f. FLBA where prefix_len + suffix_len != type_length.
	flba_only := []parquet.Schema_Element{
		{name = "schema", repetition = .None, converted = .None, num_children = 1, has_children = true},
		{name = "f", has_type = true, phys_type = .Fixed_Len_Byte_Array, type_length = 4, repetition = .Required, converted = .None},
	}
	bad_flba_len := encode_delta_byte_array_raw({0, 2}, {4, 3}, transmute([]u8)string("abcdxyz"))
	defer delete(bad_flba_len)
	check_bad_dba(t, flba_only, bad_flba_len, 2, "bad_data")

	// 2g. Unsupported physical type (INT32 with DELTA_BYTE_ARRAY, including all-null page).
	i32_only := []parquet.Schema_Element{
		{name = "schema", repetition = .None, converted = .None, num_children = 1, has_children = true},
		{name = "n", has_type = true, phys_type = .Int32, repetition = .Required, converted = .None},
	}
	ok_dba := encode_delta_byte_array({transmute([]u8)string("abcd")})
	defer delete(ok_dba)
	check_bad_dba(t, i32_only, ok_dba, 1, "unsupported_encoding")

	{
		i32_opt := []parquet.Schema_Element{
			{name = "schema", repetition = .None, converted = .None, num_children = 1, has_children = true},
			{name = "n", has_type = true, phys_type = .Int32, repetition = .Optional, converted = .None},
		}
		all_null_def := make_rle_u32({0, 0}, 1); defer delete(all_null_def)
		an_pay: [dynamic]u8; defer delete(an_pay)
		append_u32le(&an_pay, u32(len(all_null_def))); append(&an_pay, ..all_null_def)
		check_bad_dba(t, i32_opt, an_pay[:], 2, "unsupported_encoding")
	}

	// 2h. Tight budget.memory enforcement on prefix-amplified DELTA_BYTE_ARRAY.
	amp_plens := make([]i32, 32); defer delete(amp_plens)
	amp_slens := make([]i32, 32); defer delete(amp_slens)
	amp_sbytes := make([dynamic]u8); defer delete(amp_sbytes)
	amp_plens[0] = 0
	amp_slens[0] = 256
	for _ in 0 ..< 256 { append(&amp_sbytes, 'A') }
	for k in 1 ..< 32 {
		amp_plens[k] = 256
		amp_slens[k] = 0
	}
	amp_raw := encode_delta_byte_array_raw(amp_plens, amp_slens, amp_sbytes[:])
	defer delete(amp_raw)
	amp_pg := make_page_v1(amp_raw, .Uncompressed, 32, .Delta_Byte_Array)
	defer delete(amp_pg)
	amp_pq := assemble_parquet_file(s_only, 32, {
		{elem = s_only[1], path = {"s"}, codec = .Uncompressed, num_values = 32, pages = amp_pg},
	})
	defer delete(amp_pq)
	// Amplifies 256 bytes into 32 * 256 = 8192 bytes; budget.memory = 2048 must return Exceeded(.Memory).
	amp_err := parquet.validate(amp_pq, .Parquet, {budget = {memory = 2048}})
	ex, is_ex := amp_err.(tape.Exceeded)
	testing.expectf(t, is_ex && ex.kind == .Memory, "expected Exceeded(.Memory), got %v", amp_err)
}

@(test)
parquet_byte_stream_split_v1_v2_and_corrupt :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Round-trip FLOAT, DOUBLE, INT32 (with Date), INT64 (with nulls), FIXED_LEN_BYTE_ARRAY (raw + UUID)
	//    across DataPage V1 and DataPage V2.
	schema := []parquet.Schema_Element{
		{name = "schema", repetition = .None, converted = .None, num_children = 6, has_children = true},
		{name = "f32",  has_type = true, phys_type = .Float, repetition = .Required, converted = .None},
		{name = "f64",  has_type = true, phys_type = .Double, repetition = .Optional, converted = .None},
		{name = "i32",  has_type = true, phys_type = .Int32, repetition = .Required, converted = .None},
		{name = "i64",  has_type = true, phys_type = .Int64, repetition = .Optional, converted = .None},
		{name = "flba", has_type = true, phys_type = .Fixed_Len_Byte_Array, type_length = 5, repetition = .Required, converted = .None},
		{name = "dt",   has_type = true, phys_type = .Int32, repetition = .Optional, converted = .Date, logical = {kind = .Date}},
	}

	// 4 rows:
	// f32: [1.5, -2.25, 0.0, 42.125] (DataPage V1)
	f32_plain: [dynamic]u8; defer delete(f32_plain)
	append_f32le(&f32_plain, 1.5)
	append_f32le(&f32_plain, -2.25)
	append_f32le(&f32_plain, 0.0)
	append_f32le(&f32_plain, 42.125)
	f32_bss := encode_byte_stream_split(f32_plain[:], 4, 4); defer delete(f32_bss)
	f32_page := make_page_v1(f32_bss, .Uncompressed, 4, .Byte_Stream_Split); defer delete(f32_page)

	// f64: [3.25, null, -100.5, 0.125] (DataPage V2, Zstd)
	f64_plain: [dynamic]u8; defer delete(f64_plain)
	append_f64le(&f64_plain, 3.25)
	append_f64le(&f64_plain, -100.5)
	append_f64le(&f64_plain, 0.125)
	f64_bss := encode_byte_stream_split(f64_plain[:], 3, 8); defer delete(f64_bss)
	f64_def := make_rle_u32({1, 0, 1, 1}, 1); defer delete(f64_def)
	f64_page := make_page_v2(nil, f64_def, f64_bss, .Zstd, 4, 1, 4, .Byte_Stream_Split, true); defer delete(f64_page)

	// i32: [-100000, 0, 42, 2147483647] (DataPage V2, Snappy)
	i32_plain: [dynamic]u8; defer delete(i32_plain)
	append_i32le(&i32_plain, -100000)
	append_i32le(&i32_plain, 0)
	append_i32le(&i32_plain, 42)
	append_i32le(&i32_plain, 2147483647)
	i32_bss := encode_byte_stream_split(i32_plain[:], 4, 4); defer delete(i32_bss)
	i32_page := make_page_v2(nil, nil, i32_bss, .Snappy, 4, 0, 4, .Byte_Stream_Split, true); defer delete(i32_page)

	// i64: [null, -9000000000000, 1234567890123, null] (DataPage V1, Gzip)
	i64_plain: [dynamic]u8; defer delete(i64_plain)
	append_i64le(&i64_plain, -9000000000000)
	append_i64le(&i64_plain, 1234567890123)
	i64_bss := encode_byte_stream_split(i64_plain[:], 2, 8); defer delete(i64_bss)
	i64_def := make_rle_u32({0, 1, 1, 0}, 1); defer delete(i64_def)
	i64_pay: [dynamic]u8; defer delete(i64_pay)
	append_u32le(&i64_pay, u32(len(i64_def))); append(&i64_pay, ..i64_def)
	append(&i64_pay, ..i64_bss)
	i64_page := make_page_v1(i64_pay[:], .Gzip, 4, .Byte_Stream_Split); defer delete(i64_page)

	// flba(5): ["hello", "world", "12345", "\x00\x01\x02\x03\xff"] (DataPage V1)
	flba_plain: [dynamic]u8; defer delete(flba_plain)
	append(&flba_plain, ..transmute([]u8)string("hello"))
	append(&flba_plain, ..transmute([]u8)string("world"))
	append(&flba_plain, ..transmute([]u8)string("12345"))
	append(&flba_plain, 0x00, 0x01, 0x02, 0x03, 0xff)
	flba_bss := encode_byte_stream_split(flba_plain[:], 4, 5); defer delete(flba_bss)
	flba_page := make_page_v1(flba_bss, .Uncompressed, 4, .Byte_Stream_Split); defer delete(flba_page)

	// dt (DATE INT32): [0, null, 19723, 1] (DataPage V2, Uncompressed)
	dt_plain: [dynamic]u8; defer delete(dt_plain)
	append_i32le(&dt_plain, 0)
	append_i32le(&dt_plain, 19723)
	append_i32le(&dt_plain, 1)
	dt_bss := encode_byte_stream_split(dt_plain[:], 3, 4); defer delete(dt_bss)
	dt_def := make_rle_u32({1, 0, 1, 1}, 1); defer delete(dt_def)
	dt_page := make_page_v2(nil, dt_def, dt_bss, .Uncompressed, 4, 1, 4, .Byte_Stream_Split, false); defer delete(dt_page)

	pq := assemble_parquet_file(schema, 4, {
		{elem = schema[1], path = {"f32"},  codec = .Uncompressed, num_values = 4, pages = f32_page},
		{elem = schema[2], path = {"f64"},  codec = .Zstd,         num_values = 4, pages = f64_page},
		{elem = schema[3], path = {"i32"},  codec = .Snappy,       num_values = 4, pages = i32_page},
		{elem = schema[4], path = {"i64"},  codec = .Gzip,         num_values = 4, pages = i64_page},
		{elem = schema[5], path = {"flba"}, codec = .Uncompressed, num_values = 4, pages = flba_page},
		{elem = schema[6], path = {"dt"},   codec = .Uncompressed, num_values = 4, pages = dt_page},
	})
	defer delete(pq)

	testing.expect_value(t, parquet.validate(pq), nil)
	doc, berr := parquet.build(pq)
	testing.expect_value(t, berr, nil)
	defer tape.destroy(&doc)

	r := tape.Reader{doc = &doc}
	want_f32 := [4]f64{1.5, -2.25, 0.0, 42.125}
	want_f64 := [4]f64{3.25, 0.0, -100.5, 0.125}
	want_f64_null := [4]bool{false, true, false, false}
	want_i32 := [4]i64{-100000, 0, 42, 2147483647}
	want_i64 := [4]i64{0, -9000000000000, 1234567890123, 0}
	want_i64_null := [4]bool{true, false, false, true}
	want_dt := [4]string{"1970-01-01", "", "2024-01-01", "1970-01-02"}
	want_dt_null := [4]bool{false, true, false, false}

	for row_i in 0 ..< 4 {
		rn, rp := tape.element(r, tape.ROOT, row_i)
		testing.expect_value(t, rp, tape.Presence.Found)

		nf32, _ := tape.member(r, rn, "f32")
		v32, ok32 := tape.node_number(&doc, nf32)
		testing.expect(t, ok32 && v32.kind == .Float && transmute(f64)v32.bits == want_f32[row_i])

		nf64, _ := tape.member(r, rn, "f64")
		if want_f64_null[row_i] {
			testing.expect_value(t, doc.nodes[nf64].kind, tape.Kind.Null)
		} else {
			v64, ok64 := tape.node_number(&doc, nf64)
			testing.expect(t, ok64 && v64.kind == .Float && transmute(f64)v64.bits == want_f64[row_i])
		}

		ni32, _ := tape.member(r, rn, "i32")
		vi32, oki32 := tape.node_number(&doc, ni32)
		testing.expect(t, oki32 && vi32.kind == .Int && i64(vi32.bits) == want_i32[row_i])

		ni64, _ := tape.member(r, rn, "i64")
		if want_i64_null[row_i] {
			testing.expect_value(t, doc.nodes[ni64].kind, tape.Kind.Null)
		} else {
			vi64, oki64 := tape.node_number(&doc, ni64)
			testing.expect(t, oki64 && vi64.kind == .Int && i64(vi64.bits) == want_i64[row_i])
		}

		nfl, _ := tape.member(r, rn, "flba")
		testing.expect_value(t, doc.nodes[nfl].kind, tape.Kind.Bytes)
		tfl, okfl := tape.node_text(&doc, nfl, nil)
		testing.expect(t, okfl && len(tfl) == 5 && tfl == string(flba_plain[row_i * 5:][:5]))

		ndt, _ := tape.member(r, rn, "dt")
		if want_dt_null[row_i] {
			testing.expect_value(t, doc.nodes[ndt].kind, tape.Kind.Null)
		} else {
			tdt, okdt := tape.node_text(&doc, ndt, nil)
			testing.expect(t, okdt && tdt == want_dt[row_i])
		}
	}

	// 2. Corruption & invalid physical type guards for BYTE_STREAM_SPLIT.
	check_bad_bss :: proc(t: ^testing.T, se: parquet.Schema_Element, raw_vals: []u8, nvals: i32, want_code: string) {
		sch := []parquet.Schema_Element{
			{name = "schema", repetition = .None, converted = .None, num_children = 1, has_children = true},
			se,
		}
		pg := make_page_v1(raw_vals, .Uncompressed, nvals, .Byte_Stream_Split)
		defer delete(pg)
		pq := assemble_parquet_file(sch, i64(nvals), {
			{elem = se, path = {se.name}, codec = .Uncompressed, num_values = i64(nvals), pages = pg},
		})
		defer delete(pq)
		verr := parquet.validate(pq)
		f, is_f := verr.(tape.Fault)
		got_code := f.rules.details[f.detail].code if (is_f && f.rules != nil && int(f.detail) < len(f.rules.details)) else ""
		testing.expectf(t, is_f && got_code == want_code, "expected fault %q, got %v (%q)", want_code, verr, got_code)
		_, berr := parquet.build(pq)
		bf, is_bf := berr.(tape.Fault)
		bgot_code := bf.rules.details[bf.detail].code if (is_bf && bf.rules != nil && int(bf.detail) < len(bf.rules.details)) else ""
		testing.expectf(t, is_bf && bgot_code == want_code, "expected build fault %q, got %v (%q)", want_code, berr, bgot_code)
	}

	// 2a. Truncated FLOAT stream (4 values need 16 bytes, only 15 provided).
	check_bad_bss(t, {name = "f", has_type = true, phys_type = .Float, repetition = .Required, converted = .None}, f32_bss[:15], 4, "bad_data")
	// 2b. Truncated DOUBLE stream (2 values need 16 bytes, only 12 provided).
	check_bad_bss(t, {name = "d", has_type = true, phys_type = .Double, repetition = .Required, converted = .None}, f32_bss[:12], 2, "bad_data")
	// 2c. Unsupported physical types: BOOLEAN, BYTE_ARRAY, INT96.
	check_bad_bss(t, {name = "b", has_type = true, phys_type = .Boolean, repetition = .Required, converted = .None}, f32_bss[:4], 2, "unsupported_encoding")
	check_bad_bss(t, {name = "s", has_type = true, phys_type = .Byte_Array, repetition = .Required, converted = .None}, f32_bss[:8], 2, "unsupported_encoding")
	check_bad_bss(t, {name = "i96", has_type = true, phys_type = .Int96, repetition = .Required, converted = .None}, f32_bss[:12], 1, "unsupported_encoding")
	// 2d. FLBA with invalid type_length == 0.
	check_bad_bss(t, {name = "z", has_type = true, phys_type = .Fixed_Len_Byte_Array, type_length = 0, repetition = .Required, converted = .None}, f32_bss[:4], 1, "bad_data")
	// 2e. Trailing/mismatched bytes on FLOAT stream (4 values need 16 bytes, 17 provided).
	f32_extra := make([]u8, len(f32_bss) + 1); defer delete(f32_extra)
	copy(f32_extra, f32_bss)
	check_bad_bss(t, {name = "f", has_type = true, phys_type = .Float, repetition = .Required, converted = .None}, f32_extra, 4, "bad_data")
	// 2f. All-null page with unsupported physical type (BOOLEAN).
	{
		all_null_def := make_rle_u32({0, 0}, 1); defer delete(all_null_def)
		an_pay: [dynamic]u8; defer delete(an_pay)
		append_u32le(&an_pay, u32(len(all_null_def))); append(&an_pay, ..all_null_def)
		check_bad_bss(t, {name = "b", has_type = true, phys_type = .Boolean, repetition = .Optional, converted = .None}, an_pay[:], 2, "unsupported_encoding")
	}
}

// ============================================================================
// Multi-RowGroup Fixture Helper & Parallel Validate / Build Nested / Scan Nested / Write Tests
// ============================================================================

@(private = "file")
Raw_RG_Spec :: struct {
	num_rows: i64,
	chunks:   []Raw_Column_Spec,
	min_i32:  []i32,  // optional per-chunk min_value for INT32 statistics (len == 0 if unused)
	max_i32:  []i32,  // optional per-chunk max_value for INT32 statistics
	has_stat: []bool, // optional per-chunk statistics toggle
}

@(private = "file")
assemble_multi_rg_parquet_file :: proc(
	schema: []parquet.Schema_Element,
	rgs: []Raw_RG_Spec,
	alloc := context.allocator,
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
			if len(rg.has_stat) > ci && rg.has_stat[ci] {
				tw_fh(&footer, &cml, 12, 12) // Statistics
				stl := i16(0)
				tw_i64(&footer, &stl, 3, 0) // null_count = 0
				mx_b: [4]u8
				mn_b: [4]u8
				intrinsics.unaligned_store((^i32le)(&mx_b[0]), i32le(rg.max_i32[ci]))
				intrinsics.unaligned_store((^i32le)(&mn_b[0]), i32le(rg.min_i32[ci]))
				tw_fstr(&footer, &stl, 5, string(mx_b[:])) // max_value
				tw_fstr(&footer, &stl, 6, string(mn_b[:])) // min_value
				append(&footer, 0)
			}
			append(&footer, 0, 0)
		}
		tw_i64(&footer, &rgl, 2, total_sz)
		tw_i64(&footer, &rgl, 3, rg.num_rows)
		append(&footer, 0)
	}
	append(&footer, 0)

	append(&out, ..footer[:])
	append_u32le(&out, u32(len(footer)))
	append(&out, 'P', 'A', 'R', '1')
	return out[:]
}

@(private = "file")
build_multi_rg_nested_fixture :: proc(
	corrupt_rg1 := false,
	corrupt_rg2 := false,
	dup_map_rg1 := false,
	alloc := context.allocator,
) -> []u8 {
	// Schema:
	//   required int32 id;
	//   optional group user { required int32 uid; optional binary name (STRING); }
	//   optional group tags (LIST) { repeated group list { optional int32 element; } }
	//   optional group attrs (MAP) { repeated group key_value { required binary key (STRING); optional int32 value; } }
	schema := []parquet.Schema_Element{
		{name = "schema", repetition = .None, converted = .None, num_children = 4, has_children = true},
		{name = "id",   has_type = true, phys_type = .Int32, repetition = .Required, converted = .None},
		{name = "user", repetition = .Optional, converted = .None, num_children = 2, has_children = true},
		{name = "uid",  has_type = true, phys_type = .Int32, repetition = .Required, converted = .None},
		{name = "name", has_type = true, phys_type = .Byte_Array, repetition = .Optional, converted = .Utf8, logical = {kind = .String}},
		{name = "tags", repetition = .Optional, converted = .List, logical = {kind = .List}, num_children = 1, has_children = true},
		{name = "list", repetition = .Repeated, converted = .None, num_children = 1, has_children = true},
		{name = "element", has_type = true, phys_type = .Int32, repetition = .Optional, converted = .None},
		{name = "attrs", repetition = .Optional, converted = .Map, logical = {kind = .Map}, num_children = 1, has_children = true},
		{name = "key_value", repetition = .Repeated, converted = .Map_Key_Value, num_children = 2, has_children = true},
		{name = "key",   has_type = true, phys_type = .Byte_Array, repetition = .Required, converted = .Utf8, logical = {kind = .String}},
		{name = "value", has_type = true, phys_type = .Int32, repetition = .Optional, converted = .None},
	}

	// Build 4 RowGroups, 3 rows each (12 rows total, id = 0..11).
	// RG 0: id=[0,1,2], RG 1: id=[3,4,5], RG 2: id=[6,7,8], RG 3: id=[9,10,11].
	owned_pages := make([dynamic][]u8, alloc)
	defer {
		for p in owned_pages { delete(p, alloc) }
		delete(owned_pages)
	}
	rg_specs: [4]Raw_RG_Spec
	chunk_bufs: [4][6]Raw_Column_Spec
	min_bufs: [4][6]i32
	max_bufs: [4][6]i32
	stat_bufs: [4][6]bool

	p_id   := [1]string{"id"}
	p_uid  := [2]string{"user", "uid"}
	p_name := [2]string{"user", "name"}
	p_tags := [3]string{"tags", "list", "element"}
	p_mk   := [3]string{"attrs", "key_value", "key"}
	p_mv   := [3]string{"attrs", "key_value", "value"}

	for rgi in 0 ..< 4 {
		base_id := i32(rgi * 3)
		codec := parquet.Compression_Codec.Zstd if rgi % 2 == 0 else .Snappy

		// Leaf 0: id (required int32)
		c0_raw: [dynamic]u8; defer delete(c0_raw)
		append_i32le(&c0_raw, base_id + 0)
		append_i32le(&c0_raw, base_id + 1)
		append_i32le(&c0_raw, base_id + 2)
		p0: []u8
		if (rgi == 1 && corrupt_rg1) || (rgi == 2 && corrupt_rg2) {
			// Truncate value bytes so decode fails with Bad_Data at this RG's page offset.
			p0 = make_page_v1(c0_raw[:6], .Uncompressed, 3, .Plain, alloc = alloc)
		} else {
			p0 = make_page_v1(c0_raw[:], codec, 3, .Plain, alloc = alloc)
		}
		append(&owned_pages, p0)

		// Leaf 1: user.uid (max_def=1): defs=[1, 0, 1], vals=[100+base_id, 200+base_id]
		c1_raw: [dynamic]u8; defer delete(c1_raw)
		c1_def := make_rle_u32({1, 0, 1}, 1); defer delete(c1_def)
		append_u32le(&c1_raw, u32(len(c1_def))); append(&c1_raw, ..c1_def)
		append_i32le(&c1_raw, 100 + base_id)
		append_i32le(&c1_raw, 200 + base_id)
		p1 := make_page_v1(c1_raw[:], codec, 3, .Plain, alloc = alloc)
		append(&owned_pages, p1)

		// Leaf 2: user.name (max_def=2): defs=[2, 0, 1], vals=["u<rgi>"]
		c2_raw: [dynamic]u8; defer delete(c2_raw)
		c2_def := make_rle_u32({2, 0, 1}, 2); defer delete(c2_def)
		append_u32le(&c2_raw, u32(len(c2_def))); append(&c2_raw, ..c2_def)
		uname := [3]u8{'u', '_', u8('0' + rgi)}
		append_u32le(&c2_raw, 3); append(&c2_raw, ..uname[:])
		p2 := make_page_v1(c2_raw[:], codec, 3, .Plain, alloc = alloc)
		append(&owned_pages, p2)

		// Leaf 3: tags.list.element (max_def=3, max_rep=1), 5 slots:
		// Row 0: [10+rgi, null, 20+rgi], Row 1: [], Row 2: null
		c3_raw: [dynamic]u8; defer delete(c3_raw)
		c3_rep := make_rle_u32({0, 1, 1, 0, 0}, 1); defer delete(c3_rep)
		c3_def := make_rle_u32({3, 2, 3, 1, 0}, 2); defer delete(c3_def)
		append_u32le(&c3_raw, u32(len(c3_rep))); append(&c3_raw, ..c3_rep)
		append_u32le(&c3_raw, u32(len(c3_def))); append(&c3_raw, ..c3_def)
		append_i32le(&c3_raw, 10 + i32(rgi))
		append_i32le(&c3_raw, 20 + i32(rgi))
		p3 := make_page_v1(c3_raw[:], codec, 5, .Plain, alloc = alloc)
		append(&owned_pages, p3)

		// Leaf 4: attrs.key_value.key (max_def=2, max_rep=1), 4 slots:
		// Row 0: {"k0": 1+rgi, "k1": null} (or duplicate "k0" if dup_map_rg1 && rgi == 1), Row 1: {}, Row 2: null
		c4_raw: [dynamic]u8; defer delete(c4_raw)
		c4_rep := make_rle_u32({0, 1, 0, 0}, 1); defer delete(c4_rep)
		c4_def := make_rle_u32({2, 2, 1, 0}, 2); defer delete(c4_def)
		append_u32le(&c4_raw, u32(len(c4_rep))); append(&c4_raw, ..c4_rep)
		append_u32le(&c4_raw, u32(len(c4_def))); append(&c4_raw, ..c4_def)
		k0 := [2]u8{'k', u8('0' + rgi)}
		k1 := [2]u8{'k', u8('0' + rgi)} if (dup_map_rg1 && rgi == 1) else [2]u8{'m', u8('0' + rgi)}
		append_u32le(&c4_raw, 2); append(&c4_raw, ..k0[:])
		append_u32le(&c4_raw, 2); append(&c4_raw, ..k1[:])
		p4 := make_page_v1(c4_raw[:], codec, 4, .Plain, alloc = alloc)
		append(&owned_pages, p4)

		// Leaf 5: attrs.key_value.value (max_def=3, max_rep=1), 4 slots
		c5_raw: [dynamic]u8; defer delete(c5_raw)
		c5_rep := make_rle_u32({0, 1, 0, 0}, 1); defer delete(c5_rep)
		c5_def := make_rle_u32({3, 2, 1, 0}, 2); defer delete(c5_def)
		append_u32le(&c5_raw, u32(len(c5_rep))); append(&c5_raw, ..c5_rep)
		append_u32le(&c5_raw, u32(len(c5_def))); append(&c5_raw, ..c5_def)
		append_i32le(&c5_raw, 1 + i32(rgi))
		p5 := make_page_v1(c5_raw[:], codec, 4, .Plain, alloc = alloc)
		append(&owned_pages, p5)

		c0_codec := parquet.Compression_Codec.Uncompressed if ((rgi == 1 && corrupt_rg1) || (rgi == 2 && corrupt_rg2)) else codec
		chunk_bufs[rgi] = {
			{elem = schema[1],  path = p_id[:],   codec = c0_codec, num_values = 3, pages = p0},
			{elem = schema[3],  path = p_uid[:],  codec = codec,    num_values = 3, pages = p1},
			{elem = schema[4],  path = p_name[:], codec = codec,    num_values = 3, pages = p2},
			{elem = schema[7],  path = p_tags[:], codec = codec,    num_values = 5, pages = p3},
			{elem = schema[10], path = p_mk[:],   codec = codec,    num_values = 4, pages = p4},
			{elem = schema[11], path = p_mv[:],   codec = codec,    num_values = 4, pages = p5},
		}
		min_bufs[rgi][0] = base_id
		max_bufs[rgi][0] = base_id + 2
		stat_bufs[rgi][0] = true
		rg_specs[rgi] = {
			num_rows = 3,
			chunks   = chunk_bufs[rgi][:],
			min_i32  = min_bufs[rgi][:],
			max_i32  = max_bufs[rgi][:],
			has_stat = stat_bufs[rgi][:],
		}
	}

	return assemble_multi_rg_parquet_file(schema, rg_specs[:], alloc)
}

@(test)
parquet_parallel_validate_parity_and_earliest_error :: proc(t: ^testing.T) {
	testkit.deadline(t)
	pool: host.Pool
	host.pool_init(&pool, 4)
	defer host.pool_destroy(&pool)

	// 1. Valid flat multi-RowGroup parquet across codecs (counting_runner + host.Pool).
	jbuf: [dynamic]u8; defer delete(jbuf)
	append(&jbuf, '[')
	for r in 0 ..< 240 {
		if r > 0 { append(&jbuf, ',') }
		append(&jbuf, ..transmute([]u8)string(`{"id":`))
		append_int_p(&jbuf, r)
		append(&jbuf, ..transmute([]u8)string(`,"cat":"c`))
		append_int_p(&jbuf, r % 7)
		append(&jbuf, ..transmute([]u8)string(`"}`))
	}
	append(&jbuf, ']')
	jdoc, jerr := json.build(jbuf[:])
	testing.expect_value(t, jerr, nil)
	defer tape.destroy(&jdoc)

	for codec in ([?]parquet.Compression_Codec{.Uncompressed, .Lz4_Raw, .Gzip}) {
		pq, _, werr := parquet.write(&jdoc, .Parquet, {}, {row_group_rows = 40, codec = codec, use_dictionary = true})
		testing.expect_value(t, werr, nil)
		defer delete(pq)

		starts := 0
		cr := testkit.counting_runner(4, &starts)
		testing.expect_value(t, parquet.validate(pq), nil)
		testing.expect_value(t, parquet.validate(pq, .Parquet, {runner = &cr}), nil)
		testing.expectf(t, starts > 0, "expected parallel validate to dispatch runner, codec=%v", codec)
		testing.expect_value(t, parquet.validate(pq, .Parquet, {runner = &pool.runner}), nil)
	}

	// 2. Corrupt flat multi-RowGroup: faults in BOTH RG 1 and RG 3 -> earliest RG (RG 1) fault & offset match serial 100%!
	flat_schema := []parquet.Schema_Element{
		{name = "schema", repetition = .None, converted = .None, num_children = 1, has_children = true},
		{name = "n", has_type = true, phys_type = .Int32, repetition = .Required, converted = .None},
	}
	ok_vals: [dynamic]u8; defer delete(ok_vals)
	append_i32le(&ok_vals, 1); append_i32le(&ok_vals, 2)
	pg_ok := make_page_v1(ok_vals[:], .Uncompressed, 2, .Plain); defer delete(pg_ok)
	pg_bad1 := make_page_v1(ok_vals[:5], .Uncompressed, 2, .Plain); defer delete(pg_bad1)
	pg_bad3 := make_page_v1(ok_vals[:3], .Uncompressed, 2, .Plain); defer delete(pg_bad3)
	p_n := [1]string{"n"}
	c_ok   := [1]Raw_Column_Spec{{elem = flat_schema[1], path = p_n[:], codec = .Uncompressed, num_values = 2, pages = pg_ok}}
	c_bad1 := [1]Raw_Column_Spec{{elem = flat_schema[1], path = p_n[:], codec = .Uncompressed, num_values = 2, pages = pg_bad1}}
	c_bad3 := [1]Raw_Column_Spec{{elem = flat_schema[1], path = p_n[:], codec = .Uncompressed, num_values = 2, pages = pg_bad3}}
	pq_bad_flat := assemble_multi_rg_parquet_file(flat_schema, {
		{num_rows = 2, chunks = c_ok[:]},
		{num_rows = 2, chunks = c_bad1[:]},
		{num_rows = 2, chunks = c_ok[:]},
		{num_rows = 2, chunks = c_bad3[:]},
	})
	defer delete(pq_bad_flat)

	ser_err := parquet.validate(pq_bad_flat)
	par_err := parquet.validate(pq_bad_flat, .Parquet, {runner = &pool.runner})
	testing.expect(t, ser_err != nil)
	testing.expect_value(t, par_err, ser_err)

	// 3. Valid & corrupt nested multi-RowGroup validate parity (earliest-RG fault & map duplicate key refusal).
	pq_nested := build_multi_rg_nested_fixture()
	defer delete(pq_nested)
	n_starts := 0
	n_cr := testkit.counting_runner(4, &n_starts)
	testing.expect_value(t, parquet.validate(pq_nested), nil)
	testing.expect_value(t, parquet.validate(pq_nested, .Parquet, {runner = &n_cr}), nil)
	testing.expect(t, n_starts > 0)
	testing.expect_value(t, parquet.validate(pq_nested, .Parquet, {runner = &pool.runner}), nil)

	pq_nested_bad := build_multi_rg_nested_fixture(corrupt_rg1 = true, corrupt_rg2 = true)
	defer delete(pq_nested_bad)
	nser_err := parquet.validate(pq_nested_bad)
	npar_err := parquet.validate(pq_nested_bad, .Parquet, {runner = &pool.runner})
	testing.expect(t, nser_err != nil)
	testing.expect_value(t, npar_err, nser_err)

	pq_nested_dup := build_multi_rg_nested_fixture(dup_map_rg1 = true)
	defer delete(pq_nested_dup)
	dser_err := parquet.validate(pq_nested_dup, .Parquet, {dups = .Refuse})
	dpar_err := parquet.validate(pq_nested_dup, .Parquet, {dups = .Refuse, runner = &pool.runner})
	testing.expect(t, dser_err != nil)
	testing.expect_value(t, dpar_err, dser_err)
}

@(test)
parquet_parallel_build_nested_and_scan_nested_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)
	pool: host.Pool
	host.pool_init(&pool, 4)
	defer host.pool_destroy(&pool)

	pq := build_multi_rg_nested_fixture()
	defer delete(pq)

	// 1. Parallel vs serial `build` (build_nested) across 4 RowGroups: bit-for-bit src, nodes, counts, and JSON parity!
	sdoc, serr := parquet.build(pq)
	testing.expect_value(t, serr, nil)
	defer tape.destroy(&sdoc)

	b_starts := 0
	b_cr := testkit.counting_runner(4, &b_starts)
	cdoc, cerr := parquet.build(pq, .Parquet, {runner = &b_cr})
	testing.expect_value(t, cerr, nil)
	defer tape.destroy(&cdoc)
	testing.expect(t, b_starts > 0)

	pdoc, perr := parquet.build(pq, .Parquet, {runner = &pool.runner})
	testing.expect_value(t, perr, nil)
	defer tape.destroy(&pdoc)

	testing.expect_value(t, string(pdoc.src), string(sdoc.src))
	testing.expect_value(t, len(pdoc.nodes), len(sdoc.nodes))
	for i in 0 ..< len(sdoc.nodes) {
		testing.expect_value(t, pdoc.nodes[i], sdoc.nodes[i])
	}
	testing.expect_value(t, len(pdoc.counts), len(sdoc.counts))
	for i in 0 ..< len(sdoc.counts) {
		testing.expect_value(t, pdoc.counts[i], sdoc.counts[i])
	}
	sjson, _, _ := json.write(&sdoc); defer delete(sjson)
	pjson, _, _ := json.write(&pdoc); defer delete(pjson)
	testing.expect_value(t, string(pjson), string(sjson))

	// Earliest-RG error parity for parallel `build_nested`.
	pq_bad := build_multi_rg_nested_fixture(corrupt_rg1 = true, corrupt_rg2 = true)
	defer delete(pq_bad)
	_, bser_err := parquet.build(pq_bad)
	_, bpar_err := parquet.build(pq_bad, .Parquet, {runner = &pool.runner})
	testing.expect(t, bser_err != nil)
	testing.expect_value(t, bpar_err, bser_err)

	// 2. Parallel vs serial `scan_nested` with column pruning (only `user.name` out of 4 nested columns)!
	dem_user, derr1 := tape.demand_of({{tape.All{}, tape.Name("user"), tape.Name("name")}})
	testing.expect_value(t, derr1, nil)
	defer tape.destroy(&dem_user)

	st_ser1, st_par1, st_cnt1: parquet.Scan_Stats
	d_ser1, e_ser1 := parquet.scan_with_stats(pq, &dem_user, .Parquet, {}, {}, &st_ser1)
	testing.expect_value(t, e_ser1, nil)
	defer tape.destroy(&d_ser1)

	s1_starts := 0
	s1_cr := testkit.counting_runner(4, &s1_starts)
	d_cnt1, e_cnt1 := parquet.scan_with_stats(pq, &dem_user, .Parquet, {}, {runner = &s1_cr}, &st_cnt1)
	testing.expect_value(t, e_cnt1, nil)
	defer tape.destroy(&d_cnt1)
	testing.expect(t, s1_starts > 0)

	d_par1, e_par1 := parquet.scan_with_stats(pq, &dem_user, .Parquet, {}, {runner = &pool.runner}, &st_par1)
	testing.expect_value(t, e_par1, nil)
	defer tape.destroy(&d_par1)

	testing.expect_value(t, st_par1, st_ser1)
	testing.expect_value(t, st_par1.columns_total, 4)
	testing.expect_value(t, st_par1.columns_read, 1)
	testing.expect_value(t, st_par1.row_groups_read, 4)
	testing.expect_value(t, st_par1.rows_returned, i64(12))
	testing.expect_value(t, string(d_par1.src), string(d_ser1.src))
	testing.expect_value(t, len(d_par1.nodes), len(d_ser1.nodes))
	for i in 0 ..< len(d_ser1.nodes) {
		testing.expect_value(t, d_par1.nodes[i], d_ser1.nodes[i])
	}
	// Verify pruned column returns `.Not_Loaded` on row object.
	r_par1 := tape.Reader{doc = &d_par1}
	row0, r0p := tape.element(r_par1, tape.ROOT, 0)
	testing.expect_value(t, r0p, tape.Presence.Found)
	_, tags_p := tape.member(r_par1, row0, "tags")
	testing.expect_value(t, tags_p, tape.Presence.Not_Loaded)
	// Verify demanded answers match serial 100%.
	r_ser1 := tape.Reader{doc = &d_ser1}
	for i in 0 ..< 12 {
		as, ps, oks := tape.answer(r_ser1, 0, i)
		ap, pp, okp := tape.answer(r_par1, 0, i)
		testing.expect(t, oks == okp && ps == pp)
		if oks && ps == .Found {
			ts, _ := tape.node_text(&d_ser1, as, nil)
			tp, _ := tape.node_text(&d_par1, ap, nil)
			testing.expect_value(t, tp, ts)
		}
	}

	// 3. Parallel vs serial `scan_nested` with RowGroup stats pushdown + row filter + column pruning!
	// `id >= 4` skips RG 0 (max=2), reads RG 1..3 (3 RGs in parallel), returns 8 rows (id=4..11).
	dem_tags, derr2 := tape.demand_of({{tape.All{}, tape.Name("tags")}})
	testing.expect_value(t, derr2, nil)
	defer tape.destroy(&dem_tags)
	preds := []parquet.Stat_Pred{{column = "id", op = .Ge, value = i64(4)}}
	flt := parquet.Stat_Filter{preds = preds, filter_rows = true}

	st_ser2, st_par2: parquet.Scan_Stats
	d_ser2, e_ser2 := parquet.scan_filtered(pq, &dem_tags, &flt, .Parquet, {}, {}, &st_ser2)
	testing.expect_value(t, e_ser2, nil)
	defer tape.destroy(&d_ser2)

	s2_starts := 0
	s2_cr := testkit.counting_runner(4, &s2_starts)
	d_cnt2, e_cnt2 := parquet.scan_filtered(pq, &dem_tags, &flt, .Parquet, {}, {runner = &s2_cr})
	testing.expect_value(t, e_cnt2, nil)
	defer tape.destroy(&d_cnt2)
	testing.expect(t, s2_starts > 0)

	d_par2, e_par2 := parquet.scan_filtered(pq, &dem_tags, &flt, .Parquet, {}, {runner = &pool.runner}, &st_par2)
	testing.expect_value(t, e_par2, nil)
	defer tape.destroy(&d_par2)

	testing.expect_value(t, st_par2, st_ser2)
	testing.expect_value(t, st_par2.row_groups_skipped, 1)
	testing.expect_value(t, st_par2.row_groups_read, 3)
	testing.expect_value(t, st_par2.columns_read, 2) // `id` (filter) + `tags` (demanded)
	testing.expect_value(t, st_par2.rows_scanned, i64(9))
	testing.expect_value(t, st_par2.rows_returned, i64(8))
	testing.expect_value(t, string(d_par2.src), string(d_ser2.src))
	testing.expect_value(t, len(d_par2.nodes), len(d_ser2.nodes))
	for i in 0 ..< len(d_ser2.nodes) {
		testing.expect_value(t, d_par2.nodes[i], d_ser2.nodes[i])
	}

	// 4. Pruned nested scan demanding an existing column (`id`) AND an absent column (`no_such_col`):
	//    verifies partial-document contract for BOTH serial and parallel scans:
	//    - demanded absent column -> `.Missing`
	//    - undemanded pruned column (`tags`) -> `.Not_Loaded`
	//    - `tape.length(r, row_off)` -> `.Not_Loaded`
	dem_miss, derr3 := tape.demand_of({
		{tape.All{}, tape.Name("id")},
		{tape.All{}, tape.Name("no_such_col")},
	})
	testing.expect_value(t, derr3, nil)
	defer tape.destroy(&dem_miss)

	d_ser3, e_ser3 := parquet.scan(pq, &dem_miss)
	testing.expect_value(t, e_ser3, nil)
	defer tape.destroy(&d_ser3)

	d_par3, e_par3 := parquet.scan(pq, &dem_miss, .Parquet, {}, {runner = &pool.runner})
	testing.expect_value(t, e_par3, nil)
	defer tape.destroy(&d_par3)

	check_pruned_missing :: proc(t: ^testing.T, doc: ^tape.Document) {
		rd := tape.Reader{doc = doc}
		for row_i in 0 ..< 12 {
			row_off, rp := tape.element(rd, tape.ROOT, row_i)
			testing.expect_value(t, rp, tape.Presence.Found)

			id_n, id_p := tape.member(rd, row_off, "id")
			testing.expect_value(t, id_p, tape.Presence.Found)
			num, ok := tape.node_number(doc, id_n)
			testing.expect(t, ok && num.kind == .Int && i64(num.bits) == i64(row_i))

			_, miss_p := tape.member(rd, row_off, "no_such_col")
			testing.expect_value(t, miss_p, tape.Presence.Missing)

			_, pruned_p := tape.member(rd, row_off, "tags")
			testing.expect_value(t, pruned_p, tape.Presence.Not_Loaded)

			_, len_p, len_err := tape.length(rd, row_off, context.allocator)
			testing.expect(t, len_err == nil && len_p == .Not_Loaded)

			_, ans_miss_p, ans_miss_ok := tape.answer(rd, 1, row_i)
			testing.expect(t, ans_miss_ok && ans_miss_p == .Missing)
		}
	}
	check_pruned_missing(t, &d_ser3)
	check_pruned_missing(t, &d_par3)
}

@(test)
parquet_parallel_write_byte_for_byte_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)
	pool: host.Pool
	host.pool_init(&pool, 4)
	defer host.pool_destroy(&pool)

	jbuf: [dynamic]u8; defer delete(jbuf)
	append(&jbuf, '[')
	for r in 0 ..< 400 {
		if r > 0 { append(&jbuf, ',') }
		append(&jbuf, ..transmute([]u8)string(`{"id":`))
		append_int_p(&jbuf, r)
		append(&jbuf, ..transmute([]u8)string(`,"tag":"t`))
		append_int_p(&jbuf, r % 13)
		append(&jbuf, ..transmute([]u8)string(`","score":`))
		append_int_p(&jbuf, r * 3)
		append(&jbuf, ..transmute([]u8)string(`.5,"ok":`))
		append(&jbuf, ..transmute([]u8)string("true" if r % 3 == 0 else "false"))
		append(&jbuf, ..transmute([]u8)string(`,"note":`))
		if r % 5 == 0 {
			append(&jbuf, ..transmute([]u8)string(`null`))
		} else {
			append(&jbuf, ..transmute([]u8)string(`"row_`))
			append_int_p(&jbuf, r)
			append(&jbuf, '"')
		}
		append(&jbuf, '}')
	}
	append(&jbuf, ']')

	jdoc, jerr := json.build(jbuf[:])
	testing.expect_value(t, jerr, nil)
	defer tape.destroy(&jdoc)

	// Build a second doc WITH `Tabular_Ext` (from Parquet round-trip) to test BOTH tabular and non-tabular parallel write paths!
	pq_seed, _, seed_err := parquet.write(&jdoc, .Parquet, {}, {row_group_rows = 100, codec = .Uncompressed})
	testing.expect_value(t, seed_err, nil)
	defer delete(pq_seed)
	tdoc, terr := parquet.build(pq_seed)
	testing.expect_value(t, terr, nil)
	defer tape.destroy(&tdoc)

	docs := [2]^tape.Document{&jdoc, &tdoc}
	for src_doc in docs {
		for codec in ([?]parquet.Compression_Codec{.Uncompressed, .Lz4_Raw, .Gzip}) {
			for use_dict in ([?]bool{false, true}) {
				enc_ser := parquet.Encode_Options{
					row_group_rows = 50,
					codec          = codec,
					use_dictionary = use_dict,
				}
				pq_ser, _, werr_ser := parquet.write(src_doc, .Parquet, {}, enc_ser)
				testing.expectf(t, werr_ser == nil, "serial write failed: codec=%v dict=%v err=%v", codec, use_dict, werr_ser)
				defer delete(pq_ser)

				// Counting runner confirms parallel fan_each dispatch.
				starts := 0
				cr := testkit.counting_runner(4, &starts)
				enc_cnt := enc_ser
				enc_cnt.runner = &cr
				pq_cnt, _, werr_cnt := parquet.write(src_doc, .Parquet, {}, enc_cnt)
				testing.expectf(t, werr_cnt == nil, "counting write failed: codec=%v dict=%v err=%v", codec, use_dict, werr_cnt)
				defer delete(pq_cnt)
				testing.expect(t, starts > 0)
				testing.expect_value(t, string(pq_cnt), string(pq_ser))

				// Real multi-threaded host.Pool write: byte-for-byte identical to serial!
				enc_par := enc_ser
				enc_par.runner = &pool.runner
				pq_par, _, werr_par := parquet.write(src_doc, .Parquet, {}, enc_par)
				testing.expectf(t, werr_par == nil, "parallel write failed: codec=%v dict=%v err=%v", codec, use_dict, werr_par)
				defer delete(pq_par)
				testing.expectf(t, len(pq_par) == len(pq_ser) && string(pq_par) == string(pq_ser), "byte mismatch codec=%v dict=%v", codec, use_dict)
				testing.expect_value(t, parquet.validate(pq_par, .Parquet, {runner = &pool.runner}), nil)
			}
		}
	}
}

@(test)
parquet_decimal128_and_decimal256_exact_json_and_query_write :: proc(t: ^testing.T) {
	testkit.deadline(t)
	schema := []parquet.Schema_Element{
		{name = "schema", repetition = .None, converted = .None, num_children = 2, has_children = true},
		{name = "d128", has_type = true, phys_type = .Fixed_Len_Byte_Array, type_length = 16, repetition = .Required, converted = .Decimal, precision = 17, scale = 4, logical = {kind = .Decimal, precision = 17, scale = 4}},
		{name = "d256", has_type = true, phys_type = .Fixed_Len_Byte_Array, type_length = 32, repetition = .Required, converted = .Decimal, precision = 45, scale = 10, logical = {kind = .Decimal, precision = 45, scale = 10}},
	}
	src_json := `[{"d128":1234567890123.4567,"d256":12345678901234567890123456789012345.1234567890},{"d128":-1234567890123.4567,"d256":-98765432109876543210987654321098765.0987654321}]`
	jdoc, jerr := json.build(transmute([]u8)src_json)
	testing.expect_value(t, jerr, nil)
	defer tape.destroy(&jdoc)

	pq, _, werr := parquet.write(&jdoc, .Parquet, {}, {schema = schema})
	testing.expectf(t, werr == nil, "parquet.write decimal128/256 failed: %v", werr)
	defer delete(pq)

	testing.expect_value(t, parquet.validate(pq), nil)
	pdoc, berr := parquet.build(pq)
	testing.expectf(t, berr == nil, "parquet.build decimal128/256 failed: %v", berr)
	defer tape.destroy(&pdoc)

	// Verify exact decimal digits via `json.write` (no f64 double rounding).
	jout, _, jwerr := json.write(&pdoc)
	testing.expect_value(t, jwerr, nil)
	defer delete(jout)
	testing.expect_value(t, string(jout), src_json)

	// Verify exact decimal digits via `query.write_json` (`BINARY_NUM_TEXT` flag).
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)
	val, vs := query.document_value(&h, pdoc, false)
	testing.expect_value(t, vs, query.Status.Ok)
	defer query.release(&h, val)
	qbuf := make([dynamic]u8)
	defer delete(qbuf)
	testing.expect_value(t, query.write_json(&h, &qbuf, val), query.Status.Ok)
	testing.expect_value(t, string(qbuf[:]), src_json)

	// Verify `from_rules_description` picks FLBA(16) for p=17 and FLBA(32) for p=45.
	desc, derr := parquet.to_rules_description(schema)
	testing.expect_value(t, derr, nil)
	defer rules.description_destroy(&desc)
	rt, rterr := parquet.from_rules_description(&desc)
	testing.expect_value(t, rterr, nil)
	defer parquet.destroy_schema_elements(rt)
	testing.expect_value(t, len(rt), 3)
	testing.expect_value(t, rt[1].phys_type, parquet.Physical_Type.Int64) // p=17 <= 18 -> Int64
	testing.expect_value(t, rt[2].phys_type, parquet.Physical_Type.Fixed_Len_Byte_Array)
	testing.expect_value(t, rt[2].type_length, i32(32)) // p=45 > 38 -> FLBA(32)
}

@(private = "file")
append_int_p :: proc(buf: ^[dynamic]u8, v: int) {
	digits: [20]u8
	k := len(digits)
	x := v
	for {
		k -= 1
		digits[k] = u8('0' + x % 10)
		x /= 10
		if x == 0 { break }
	}
	append(buf, ..digits[k:])
}
