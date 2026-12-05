package arrow

import "base:runtime"
import "core:strings"
import "stury:lib/base/kernel"
import "stury:lib/core/tape"

// Apache Arrow IPC schema, message, record-batch, and footer structures plus Flatbuffers encode/decode.

@(private)
MAGIC :: "ARROW1"
@(private)
FILE_HEADER_LEN :: 8 // "ARROW1\x00\x00"
@(private)
FILE_FOOTER_TAIL :: 10 // i32le footer_len + "ARROW1"
@(private)
CONTINUATION :: u32(0xFFFFFFFF)
METADATA_VERSION_V5 :: i16(4)

Type_Kind :: enum u8 {
	None            = 0,
	Null            = 1,
	Int             = 2,
	Floating_Point  = 3,
	Binary          = 4,
	Utf8            = 5,
	Bool            = 6,
	Decimal         = 7,
	Date            = 8,
	Time            = 9,
	Timestamp       = 10,
	Interval        = 11,
	List            = 12,
	Struct          = 13,
	Union           = 14,
	Fixed_Size_Bin  = 15,
	Fixed_Size_List = 16,
	Map             = 17,
	Duration        = 18,
	Large_Binary    = 19,
	Large_Utf8      = 20,
	Large_List      = 21,
}

Float_Precision :: enum i16 {
	Half   = 0,
	Single = 1,
	Double = 2,
}

Date_Unit :: enum i16 {
	Day         = 0,
	Millisecond = 1,
}

Time_Unit :: enum i16 {
	Second      = 0,
	Millisecond = 1,
	Microsecond = 2,
	Nanosecond  = 3,
}

Compression_Codec :: enum u8 {
	None,
	LZ4_Frame,
	Zstd,
}

Message_Header :: enum u8 {
	None             = 0,
	Schema           = 1,
	Dictionary_Batch = 2,
	Record_Batch     = 3,
	Tensor           = 4,
	Sparse_Tensor    = 5,
}

// One field in an Arrow `Schema` (recursive for `List` and `Struct`).
Field :: struct {
	name:       string,
	name_lo:           u64,  // byte offset of `name` inside original IPC `src` (0 when constructed synthetically)
	name_n:            u32,
	name_owned:        bool, // true iff `name` was heap-allocated and must be freed by `destroy_fields`
	name_invalid_utf8: bool, // true when invalid UTF-8 in `name` was tolerated under `--lax`
	nullable:   bool,
	kind:       Type_Kind,
	// Type-specific parameters:
	bit_width:  i32, // Int (8/16/32/64), Time (32/64), Decimal (128/256), Fixed_Size_Bin (byte width)
	is_signed:  bool, // Int
	precision:  Float_Precision, // Floating_Point
	dec_prec:   i32, // Decimal
	dec_scale:  i32, // Decimal
	date_unit:  Date_Unit,
	time_unit:  Time_Unit,
	timezone:   string, // Timestamp
	children:   []Field, // List (1 child) or Struct (N children)
}

Schema :: struct {
	fields:        []Field,
	big_endian:    bool,
	has_nested:    bool, // true if any top-level column is List/Struct/Map/Union
	has_formatted: bool, // true if any column needs slab formatting (Decimal/Date/Time/Timestamp)
	allocator:     runtime.Allocator,
}

// 16-byte Flatbuffers struct `org.apache.arrow.flatbuf.FieldNode`.
Field_Node :: struct {
	length:     i64,
	null_count: i64,
}

// 16-byte Flatbuffers struct `org.apache.arrow.flatbuf.Buffer`.
Buffer_Desc :: struct {
	offset: i64,
	length: i64,
}

// 24-byte Flatbuffers struct `org.apache.arrow.flatbuf.Block`.
@(private)
Block_Desc :: struct {
	offset:       i64,
	meta_length:  i32,
	body_length:  i64,
}

Record_Batch_Meta :: struct {
	length:      i64,
	body_offset: u64, // byte offset of body in original IPC buffer
	body_length: u64,
	compression: Compression_Codec,
	nodes:       []Field_Node,
	buffers:     []Buffer_Desc,
}

File_Info :: struct {
	schema:    Schema,
	batches:   []Record_Batch_Meta,
	num_rows:  i64,
	allocator: runtime.Allocator,
}

destroy_schema :: proc(s: ^Schema) {
	if s == nil {
		return
	}
	destroy_fields(s.fields, s.allocator)
	s^ = {}
}

@(private)
destroy_fields :: proc(fields: []Field, a: runtime.Allocator) {
	for &f in fields {
		if f.name_owned && len(f.name) > 0 {
			delete(f.name, a)
		}
		if len(f.timezone) > 0 {
			delete(f.timezone, a)
		}
		destroy_fields(f.children, a)
	}
	delete(fields, a)
}

destroy_file_info :: proc(info: ^File_Info) {
	if info == nil {
		return
	}
	destroy_schema(&info.schema)
	for b in info.batches {
		delete(b.nodes, info.allocator)
		delete(b.buffers, info.allocator)
	}
	delete(info.batches, info.allocator)
	info^ = {}
}

// Returns how many `Field_Node` and `Buffer_Desc` entries `f` (and its descendants) consume in a `RecordBatch`.
@(private, require_results)
field_layout_counts :: proc "contextless" (f: ^Field) -> (nodes, buffers: int) {
	nodes = 1
	#partial switch f.kind {
	case .Null:
		buffers = 0
	case .Struct, .Fixed_Size_List:
		buffers = 1
		for &c in f.children {
			cn, cb := field_layout_counts(&c)
			nodes += cn
			buffers += cb
		}
	case .List, .Large_List, .Map:
		buffers = 2
		for &c in f.children {
			cn, cb := field_layout_counts(&c)
			nodes += cn
			buffers += cb
		}
	case .Utf8, .Binary, .Large_Utf8, .Large_Binary:
		buffers = 3
	case:
		// Bool, Int, Floating_Point, Decimal, Date, Time, Timestamp, Fixed_Size_Bin
		buffers = 2
	}
	return
}

// ============================================================================
// Flatbuffers Decoding: Schema, Message, RecordBatch, File Footer
// ============================================================================

@(private, require_results)
field_needs_format :: proc "contextless" (f: ^Field) -> bool {
	#partial switch f.kind {
	case .Decimal, .Date, .Time, .Timestamp:
		return true
	case .List, .Large_List, .Fixed_Size_List, .Struct, .Map:
		for &c in f.children {
			if field_needs_format(&c) {
				return true
			}
		}
	}
	return false
}

@(private)
MAX_SCHEMA_FIELDS :: u64(65_536)

@(private, require_results)
charge_meta_mem :: #force_inline proc "contextless" (used: ^u64, add: u64, budget: tape.Budget, at: u64) -> tape.Error {
	if add > max(u64) - used^ {
		return tape.Exceeded{at = at, kind = .Memory}
	}
	used^ += add
	if budget.memory > 0 && used^ > budget.memory {
		return tape.Exceeded{at = at, kind = .Memory}
	}
	return nil
}

@(private, require_results)
decode_schema_table :: proc(
	st: Fb_Table,
	base_off: u64,
	max_depth: u64,
	budget: tape.Budget,
	mem_used: ^u64,
	allocator: runtime.Allocator,
) -> (Schema, tape.Error) {
	res := Schema{allocator = allocator}
	res.big_endian = fb_field_i16(st, 0, 0) != 0
	if res.big_endian {
		return {}, fault_at(base_off, .Big_Endian)
	}
	data_pos, count, fields_st := fb_field_vector(st, 1)
	if fields_st == .Corrupt {
		return {}, fault_at(base_off, .Bad_Flatbuffer)
	}
	if fields_st == .Absent || count == 0 {
		return res, nil
	}
	if data_pos > u64(len(st.buf)) || u64(count) > (u64(len(st.buf)) - data_pos) / 4 {
		return {}, fault_at(base_off, .Bad_Flatbuffer)
	}
	total_fields := u64(count)
	if total_fields > MAX_SCHEMA_FIELDS || u64(count) > u64(max(int)) {
		return {}, tape.Exceeded{at = base_off, kind = .Memory}
	}
	if cerr := charge_meta_mem(mem_used, u64(count) * size_of(Field), budget, base_off); cerr != nil {
		return {}, cerr
	}
	fields, aerr := make([]Field, int(count), allocator)
	if aerr != nil {
		return {}, aerr
	}
	res.fields = fields
	ok_ret := false
	defer if !ok_ret {
		destroy_schema(&res)
	}
	for i in 0 ..< count {
		ft, ok := fb_vec_table(st.buf, data_pos, i)
		if !ok {
			return {}, fault_at(base_off, .Bad_Flatbuffer)
		}
		f, ferr := decode_field_table(ft, base_off, 2, max_depth, budget, &total_fields, mem_used, allocator)
		if ferr != nil {
			return {}, ferr
		}
		if f.kind == .List || f.kind == .Large_List || f.kind == .Struct || f.kind == .Map || f.kind == .Union || f.kind == .Fixed_Size_List {
			res.has_nested = true
		}
		if field_needs_format(&f) {
			res.has_formatted = true
		}
		res.fields[i] = f
	}
	ok_ret = true
	return res, nil
}

@(private, require_results)
decode_field_table :: proc(
	ft: Fb_Table,
	base_off: u64,
	depth: u64,
	max_depth: u64,
	budget: tape.Budget,
	total_fields: ^u64,
	mem_used: ^u64,
	allocator: runtime.Allocator,
) -> (f: Field, err: tape.Error) {
	eff_depth := min(max_depth, u64(64)) if max_depth > 0 else u64(64)
	if depth > eff_depth {
		return {}, tape.Exceeded{at = base_off, kind = .Depth}
	}
	name_lo, name_n, name_s, name_st := fb_field_string(ft, 0)
	if name_st == .Corrupt {
		return {}, fault_at(base_off, .Bad_Flatbuffer)
	}
	if name_st == .Present {
		f.name = name_s
		f.name_lo = base_off + name_lo
		f.name_n = name_n
	}
	f.nullable = fb_field_bool(ft, 1, false)
	tk_u8 := fb_field_u8(ft, 2, 0)
	if tk_u8 == 0 || tk_u8 > u8(Type_Kind.Large_List) {
		return {}, fault_at(base_off, .Unsupported_Type)
	}
	tk := Type_Kind(tk_u8)
	if tk == .Interval || tk == .Union || tk == .Duration {
		return {}, fault_at(base_off, .Unsupported_Type)
	}
	f.kind = tk

	// Dictionary-encoded Arrow fields (slot 4) are rejected even if the dict table itself is malformed.
	if _, dict_st := fb_field_pos(ft, 4); dict_st != .Absent {
		return {}, fault_at(base_off, .Bad_Flatbuffer if dict_st == .Corrupt else .Unsupported_Type)
	}

	// Schema.fbs defaults: Date.unit = MILLISECOND (1), Time.unit = MILLISECOND (1), Time.bitWidth = 32.
	if tk == .Date {
		f.date_unit = .Millisecond
	} else if tk == .Time {
		f.time_unit = .Millisecond
		f.bit_width = 32
	}

	tt, type_st := fb_field_table(ft, 3)
	if type_st == .Corrupt {
		return {}, fault_at(base_off, .Bad_Flatbuffer)
	}
	if type_st == .Present {
		#partial switch tk {
		case .Int:
			f.bit_width = fb_field_i32(tt, 0, 0)
			f.is_signed = fb_field_bool(tt, 1, false)
			if f.bit_width != 8 && f.bit_width != 16 && f.bit_width != 32 && f.bit_width != 64 {
				return {}, fault_at(base_off, .Unsupported_Type)
			}
		case .Floating_Point:
			prec := fb_field_i16(tt, 0, 0)
			if prec < 0 || prec > 2 {
				return {}, fault_at(base_off, .Unsupported_Type)
			}
			f.precision = Float_Precision(prec)
		case .Decimal:
			f.dec_prec = fb_field_i32(tt, 0, 0)
			f.dec_scale = fb_field_i32(tt, 1, 0)
			f.bit_width = fb_field_i32(tt, 2, 128)
			if f.dec_prec <= 0 || f.dec_prec > 76 || f.dec_scale < -76 || f.dec_scale > 76 || (f.bit_width != 128 && f.bit_width != 256) {
				return {}, fault_at(base_off, .Unsupported_Type)
			}
		case .Date:
			du := fb_field_i16(tt, 0, 1)
			if du < 0 || du > 1 {
				return {}, fault_at(base_off, .Unsupported_Type)
			}
			f.date_unit = Date_Unit(du)
		case .Time:
			tu := fb_field_i16(tt, 0, 1)
			f.bit_width = fb_field_i32(tt, 1, 32)
			if tu < 0 || tu > 3 || (f.bit_width != 32 && f.bit_width != 64) {
				return {}, fault_at(base_off, .Unsupported_Type)
			}
			f.time_unit = Time_Unit(tu)
		case .Timestamp:
			tu := fb_field_i16(tt, 0, 0)
			if tu < 0 || tu > 3 {
				return {}, fault_at(base_off, .Unsupported_Type)
			}
			f.time_unit = Time_Unit(tu)
			_, _, tz, tz_st := fb_field_string(tt, 1)
			if tz_st == .Corrupt {
				return {}, fault_at(base_off, .Bad_Flatbuffer)
			}
			if tz_st == .Present && len(tz) > 0 {
				charge_meta_mem(mem_used, u64(len(tz)), budget, base_off) or_return
				tz_copy, aerr := strings.clone(tz, allocator)
				if aerr != nil {
					return {}, aerr
				}
				f.timezone = tz_copy
			}
		case .Fixed_Size_Bin:
			f.bit_width = fb_field_i32(tt, 0, 0)
			if f.bit_width < 0 {
				return {}, fault_at(base_off, .Unsupported_Type)
			}
		case .Fixed_Size_List:
			f.bit_width = fb_field_i32(tt, 0, 0)
			if f.bit_width < 0 {
				return {}, fault_at(base_off, .Unsupported_Type)
			}
		}
	} else {
		#partial switch tk {
		case .Int, .Decimal:
			return {}, fault_at(base_off, .Unsupported_Type)
		}
	}

	cpos, ccount, children_st := fb_field_vector(ft, 5)
	if children_st == .Corrupt {
		if len(f.timezone) > 0 {
			delete(f.timezone, allocator)
		}
		return {}, fault_at(base_off, .Bad_Flatbuffer)
	}
	if children_st == .Present && ccount > 0 {
		if cpos > u64(len(ft.buf)) || u64(ccount) > (u64(len(ft.buf)) - cpos) / 4 {
			if len(f.timezone) > 0 {
				delete(f.timezone, allocator)
			}
			return {}, fault_at(base_off, .Bad_Flatbuffer)
		}
		if u64(ccount) > MAX_SCHEMA_FIELDS - total_fields^ || u64(ccount) > u64(max(int)) {
			if len(f.timezone) > 0 {
				delete(f.timezone, allocator)
			}
			return {}, tape.Exceeded{at = base_off, kind = .Memory}
		}
		total_fields^ += u64(ccount)
		if cerr := charge_meta_mem(mem_used, u64(ccount) * size_of(Field), budget, base_off); cerr != nil {
			if len(f.timezone) > 0 {
				delete(f.timezone, allocator)
			}
			return {}, cerr
		}
		children, aerr := make([]Field, int(ccount), allocator)
		if aerr != nil {
			if len(f.timezone) > 0 {
				delete(f.timezone, allocator)
			}
			return {}, aerr
		}
		f.children = children
		for ci in 0 ..< ccount {
			ct, ok := fb_vec_table(ft.buf, cpos, ci)
			if !ok {
				destroy_fields(f.children, allocator)
				if len(f.timezone) > 0 {
					delete(f.timezone, allocator)
				}
				return {}, fault_at(base_off, .Bad_Flatbuffer)
			}
			cf, cerr := decode_field_table(ct, base_off, depth + 1, max_depth, budget, total_fields, mem_used, allocator)
			if cerr != nil {
				destroy_fields(f.children, allocator)
				if len(f.timezone) > 0 {
					delete(f.timezone, allocator)
				}
				return {}, cerr
			}
			f.children[ci] = cf
		}
	}
	// Validate required type metadata and structural child counts.
	bad_field := false
	switch tk {
	case .Struct:
	case .List, .Large_List, .Fixed_Size_List:
		bad_field = len(f.children) != 1
	case .Map:
		bad_field = len(f.children) != 1 || f.children[0].kind != .Struct || len(f.children[0].children) != 2
	case .Int:
		bad_field = len(f.children) != 0 || (f.bit_width != 8 && f.bit_width != 16 && f.bit_width != 32 && f.bit_width != 64)
	case .Decimal:
		bad_field = len(f.children) != 0 || f.dec_prec <= 0 || (f.bit_width != 128 && f.bit_width != 256)
	case .Time:
		bad_field = len(f.children) != 0 || (f.bit_width != 32 && f.bit_width != 64)
	case .Fixed_Size_Bin:
		bad_field = len(f.children) != 0 || f.bit_width < 0
	case .Null, .Floating_Point, .Binary, .Utf8, .Bool, .Date, .Timestamp, .Large_Binary, .Large_Utf8:
		bad_field = len(f.children) != 0
	case .None, .Interval, .Union, .Duration:
		bad_field = true
	}
	if bad_field {
		destroy_fields(f.children, allocator)
		if len(f.timezone) > 0 {
			delete(f.timezone, allocator)
		}
		return {}, fault_at(base_off, .Unsupported_Type)
	}
	return f, nil
}

@(private, require_results)
check_fields_utf8 :: proc(fields: []Field, lax_utf8: bool, tolerated: ^bool) -> tape.Error {
	for &f in fields {
		if len(f.name) > 0 && !kernel.utf8_valid(transmute([]u8)f.name) {
			if !lax_utf8 {
				return fault_at(f.name_lo, .Invalid_Utf8)
			}
			f.name_invalid_utf8 = true
			if tolerated != nil {
				tolerated^ = true
			}
		}
		if len(f.children) > 0 {
			check_fields_utf8(f.children, lax_utf8, tolerated) or_return
		}
	}
	return nil
}

@(private, require_results)
field_key_spelling :: #force_inline proc "contextless" (f: ^Field) -> u16 {
	return (tape.SPELLING_DECODE | tape.SPELLING_LAX) if f.name_invalid_utf8 else 0
}

@(private, require_results)
decode_record_batch_table :: proc(
	rb: Fb_Table,
	body_offset: u64,
	body_length: u64,
	base_off: u64,
	budget: tape.Budget,
	mem_used: ^u64,
	allocator: runtime.Allocator,
) -> (meta: Record_Batch_Meta, err: tape.Error) {
	meta.length = fb_field_i64(rb, 0, 0)
	if meta.length < 0 {
		return {}, fault_at(base_off, .Bad_Batch)
	}
	if meta.length > i64(max(int)) {
		return {}, tape.Exceeded{at = base_off, kind = .Nodes}
	}
	meta.body_offset = body_offset
	meta.body_length = body_length

	// Optional BodyCompression (slot 3).
	ct, comp_st := fb_field_table(rb, 3)
	if comp_st == .Corrupt {
		return {}, fault_at(base_off, .Bad_Flatbuffer)
	}
	if comp_st == .Present {
		codec := fb_field_i8(ct, 0, 0)
		method := fb_field_i8(ct, 1, 0)
		if method != 0 {
			return {}, fault_at(base_off, .Unsupported_Compression)
		}
		switch codec {
		case 0: meta.compression = .LZ4_Frame
		case 1: meta.compression = .Zstd
		case:   return {}, fault_at(base_off, .Unsupported_Compression)
		}
	}

	// FieldNodes vector (slot 1): 16-byte structs `{length: i64le, null_count: i64le}`.
	npos, ncount, nodes_st := fb_field_vector(rb, 1)
	if nodes_st == .Corrupt {
		return {}, fault_at(base_off, .Bad_Flatbuffer)
	}
	if nodes_st == .Present && ncount > 0 {
		if npos > u64(len(rb.buf)) || u64(ncount) > (u64(len(rb.buf)) - npos) / 16 || u64(ncount) > u64(max(int)) {
			return {}, fault_at(base_off, .Bad_Flatbuffer)
		}
		charge_meta_mem(mem_used, u64(ncount) * size_of(Field_Node), budget, base_off) or_return
		nodes, aerr := make([]Field_Node, int(ncount), allocator)
		if aerr != nil {
			return {}, aerr
		}
		meta.nodes = nodes
		for i in 0 ..< ncount {
			p := npos + u64(i) * 16
			l, _ := fb_i64(rb.buf, p)
			nc, _ := fb_i64(rb.buf, p + 8)
			if l < 0 || nc < 0 || nc > l {
				delete(meta.nodes, allocator)
				return {}, fault_at(base_off, .Bad_Batch)
			}
			if l > i64(max(int)) {
				delete(meta.nodes, allocator)
				return {}, tape.Exceeded{at = base_off, kind = .Nodes}
			}
			meta.nodes[i] = {length = l, null_count = nc}
		}
	}

	// Buffers vector (slot 2): 16-byte structs `{offset: i64le, length: i64le}`.
	bpos, bcount, bufs_st := fb_field_vector(rb, 2)
	if bufs_st == .Corrupt {
		delete(meta.nodes, allocator)
		return {}, fault_at(base_off, .Bad_Flatbuffer)
	}
	if bufs_st == .Present && bcount > 0 {
		if bpos > u64(len(rb.buf)) || u64(bcount) > (u64(len(rb.buf)) - bpos) / 16 || u64(bcount) > u64(max(int)) {
			delete(meta.nodes, allocator)
			return {}, fault_at(base_off, .Bad_Flatbuffer)
		}
		if merr := charge_meta_mem(mem_used, u64(bcount) * size_of(Buffer_Desc), budget, base_off); merr != nil {
			delete(meta.nodes, allocator)
			return {}, merr
		}
		bufs, aerr := make([]Buffer_Desc, int(bcount), allocator)
		if aerr != nil {
			delete(meta.nodes, allocator)
			return {}, aerr
		}
		meta.buffers = bufs
		for i in 0 ..< bcount {
			p := bpos + u64(i) * 16
			off, _ := fb_i64(rb.buf, p)
			length, _ := fb_i64(rb.buf, p + 8)
			if off < 0 || length < 0 || u64(off) > body_length || u64(length) > body_length - u64(off) {
				delete(meta.nodes, allocator)
				delete(meta.buffers, allocator)
				return {}, fault_at(base_off, .Bad_Batch)
			}
			meta.buffers[i] = {offset = off, length = length}
		}
	}
	return meta, nil
}

// Parses an Arrow IPC File (`Spec.File`) or Stream (`Spec.Stream`) header/footer and batch descriptors
// WITHOUT reading any column data buffers.
@(require_results)
parse_metadata :: proc(src: []u8, spec: Spec, allocator := context.allocator, max_depth := u64(0), budget := tape.Budget{}) -> (info: File_Info, err: tape.Error) {
	info.allocator = allocator
	switch spec {
	case .File:
		return parse_file_metadata(src, max_depth, budget, allocator)
	case .Stream:
		return parse_stream_metadata(src, max_depth, budget, allocator)
	}
	return {}, tape.Bad_Option{"spec"}
}

// Parses ONLY the Arrow `Schema` from a File footer or Stream initial Schema message without scanning RecordBatches.
@(require_results)
parse_schema_only :: proc(src: []u8, spec: Spec, allocator := context.allocator, budget := tape.Budget{}) -> (s: Schema, err: tape.Error) {
	mem_used := u64(0)
	switch spec {
	case .File:
		if len(src) < FILE_HEADER_LEN + FILE_FOOTER_TAIL {
			return {}, fault_at(0, .Bad_Magic)
		}
		if string(src[:6]) != MAGIC || src[6] != 0 || src[7] != 0 || string(src[len(src) - 6:]) != MAGIC {
			return {}, fault_at(0, .Bad_Magic)
		}
		footer_len_raw, ok := fb_i32(src, u64(len(src) - FILE_FOOTER_TAIL))
		if !ok || footer_len_raw <= 0 {
			return {}, fault_at(u64(len(src) - FILE_FOOTER_TAIL), .Bad_Footer)
		}
		footer_len := u64(footer_len_raw)
		if footer_len > u64(len(src)) - FILE_HEADER_LEN - FILE_FOOTER_TAIL {
			return {}, fault_at(u64(len(src) - FILE_FOOTER_TAIL), .Bad_Footer)
		}
		footer_off := u64(len(src)) - FILE_FOOTER_TAIL - footer_len
		ft, ft_ok := fb_root(src[footer_off:][:footer_len])
		if !ft_ok {
			return {}, fault_at(footer_off, .Bad_Footer)
		}
		st, st_state := fb_field_table(ft, 1)
		if st_state != .Present {
			return {}, fault_at(footer_off, .Bad_Flatbuffer if st_state == .Corrupt else .Missing_Schema)
		}
		return decode_schema_table(st, footer_off, 0, budget, &mem_used, allocator)
	case .Stream:
		if len(src) < 8 {
			return {}, fault_at(0, .Truncated)
		}
		first, _ := fb_u32(src, 0)
		meta_size: i32
		fb_start: u64
		if first == CONTINUATION {
			ms, _ := fb_i32(src, 4)
			if ms <= 0 { return {}, fault_at(4, .Missing_Schema) }
			meta_size, fb_start = ms, 8
		} else {
			ms := i32(first)
			if ms <= 0 { return {}, fault_at(0, .Missing_Schema) }
			meta_size, fb_start = ms, 4
		}
		if u64(meta_size) > u64(len(src)) - fb_start {
			return {}, fault_at(fb_start, .Truncated)
		}
		mt, mt_ok := fb_root(src[fb_start:][:u64(meta_size)])
		if !mt_ok {
			return {}, fault_at(fb_start, .Bad_Flatbuffer)
		}
		if Message_Header(fb_field_u8(mt, 1, 0)) != .Schema {
			return {}, fault_at(fb_start, .Missing_Schema)
		}
		st, st_state := fb_field_table(mt, 2)
		if st_state != .Present {
			return {}, fault_at(fb_start, .Bad_Flatbuffer if st_state == .Corrupt else .Missing_Schema)
		}
		return decode_schema_table(st, fb_start, 0, budget, &mem_used, allocator)
	}
	return {}, tape.Bad_Option{"spec"}
}

@(private, require_results)
parse_file_metadata :: proc(src: []u8, max_depth: u64, budget: tape.Budget, allocator: runtime.Allocator) -> (File_Info, tape.Error) {
	info := File_Info{allocator = allocator}
	ok_ret := false
	defer if !ok_ret {
		destroy_file_info(&info)
	}
	if len(src) < FILE_HEADER_LEN + FILE_FOOTER_TAIL {
		return {}, fault_at(0, .Bad_Magic)
	}
	if string(src[:6]) != MAGIC || src[6] != 0 || src[7] != 0 || string(src[len(src) - 6:]) != MAGIC {
		return {}, fault_at(0, .Bad_Magic)
	}
	footer_len_raw, ok := fb_i32(src, u64(len(src) - FILE_FOOTER_TAIL))
	if !ok || footer_len_raw <= 0 {
		return {}, fault_at(u64(len(src) - FILE_FOOTER_TAIL), .Bad_Footer)
	}
	footer_len := u64(footer_len_raw)
	if footer_len > u64(len(src)) - FILE_HEADER_LEN - FILE_FOOTER_TAIL {
		return {}, fault_at(u64(len(src) - FILE_FOOTER_TAIL), .Bad_Footer)
	}
	footer_off := u64(len(src)) - FILE_FOOTER_TAIL - footer_len
	footer_buf := src[footer_off:][:footer_len]
	ft, ft_ok := fb_root(footer_buf)
	if !ft_ok {
		return {}, fault_at(footer_off, .Bad_Footer)
	}
	st, st_state := fb_field_table(ft, 1)
	if st_state != .Present {
		return {}, fault_at(footer_off, .Bad_Flatbuffer if st_state == .Corrupt else .Missing_Schema)
	}
	mem_used := u64(0)
	sch, sch_err := decode_schema_table(st, footer_off, max_depth, budget, &mem_used, allocator)
	if sch_err != nil {
		return {}, sch_err
	}
	info.schema = sch

	// Dictionaries (slot 2) are rejected cleanly.
	_, dcount, dicts_st := fb_field_vector(ft, 2)
	if dicts_st == .Corrupt {
		return {}, fault_at(footer_off, .Bad_Footer)
	}
	if dicts_st == .Present && dcount > 0 {
		return {}, fault_at(footer_off, .Unsupported_Type)
	}

	// RecordBatches (slot 3): vector of 24-byte `Block` structs.
	bpos, bcount, batches_st := fb_field_vector(ft, 3)
	if batches_st == .Corrupt {
		return {}, fault_at(footer_off, .Bad_Footer)
	}
	if batches_st == .Absent || bcount == 0 {
		ok_ret = true
		return info, nil
	}
	if bpos > u64(len(footer_buf)) || u64(bcount) > (u64(len(footer_buf)) - bpos) / 24 || u64(bcount) > u64(max(int)) {
		return {}, fault_at(footer_off, .Bad_Footer)
	}
	if cerr := charge_meta_mem(&mem_used, u64(bcount) * size_of(Record_Batch_Meta), budget, footer_off); cerr != nil {
		return {}, cerr
	}
	batches, aerr := make([]Record_Batch_Meta, int(bcount), allocator)
	if aerr != nil {
		return {}, aerr
	}
	info.batches = batches

	for i in 0 ..< bcount {
		bp := bpos + u64(i) * 24
		blk_off, _ := fb_i64(footer_buf, bp)
		blk_meta, _ := fb_i32(footer_buf, bp + 8)
		blk_body, _ := fb_i64(footer_buf, bp + 16)
		if blk_off < FILE_HEADER_LEN || blk_meta <= 0 || blk_body < 0 {
			return {}, fault_at(footer_off, .Bad_Batch)
		}
		off := u64(blk_off)
		mlen := u64(blk_meta)
		blen := u64(blk_body)
		if off > footer_off || mlen > footer_off - off || blen > footer_off - off - mlen {
			return {}, fault_at(off, .Truncated)
		}
		msg_off, msg_len, ok_enc := unpack_message_prefix(src, off, mlen)
		if !ok_enc {
			return {}, fault_at(off, .Bad_Message)
		}
		mt, mt_ok := fb_root(src[msg_off:][:msg_len])
		if !mt_ok {
			return {}, fault_at(msg_off, .Bad_Flatbuffer)
		}
		ht := Message_Header(fb_field_u8(mt, 1, 0))
		if ht != .Record_Batch {
			return {}, fault_at(msg_off, .Bad_Message)
		}
		msg_body_len := fb_field_i64(mt, 3, 0)
		if msg_body_len < 0 || u64(msg_body_len) != blen {
			return {}, fault_at(msg_off, .Bad_Batch)
		}
		rbt, rb_st := fb_field_table(mt, 2)
		if rb_st != .Present {
			return {}, fault_at(msg_off, .Bad_Flatbuffer if rb_st == .Corrupt else .Bad_Batch)
		}
		rb, rberr := decode_record_batch_table(rbt, off + mlen, blen, msg_off, budget, &mem_used, allocator)
		if rberr != nil {
			return {}, rberr
		}
		if verr := validate_batch_layout(&info.schema, &rb, msg_off); verr != nil {
			delete(rb.nodes, allocator)
			delete(rb.buffers, allocator)
			return {}, verr
		}
		if rb.length > max(i64) - info.num_rows {
			delete(rb.nodes, allocator)
			delete(rb.buffers, allocator)
			return {}, fault_at(msg_off, .Bad_Batch)
		}
		info.batches[i] = rb
		info.num_rows += rb.length
	}
	ok_ret = true
	return info, nil
}

@(private, require_results)
parse_stream_metadata :: proc(src: []u8, max_depth: u64, budget: tape.Budget, allocator: runtime.Allocator) -> (File_Info, tape.Error) {
	info := File_Info{allocator = allocator}
	if len(src) < 8 {
		return {}, fault_at(0, .Truncated)
	}
	pos := u64(0)
	got_schema := false
	mem_used := u64(0)
	batches := make([dynamic]Record_Batch_Meta, allocator)
	ok_ret := false
	defer {
		if !ok_ret {
			for b in batches {
				delete(b.nodes, allocator)
				delete(b.buffers, allocator)
			}
			delete(batches)
			destroy_file_info(&info)
		}
	}

	for pos < u64(len(src)) {
		if u64(len(src)) - pos < 4 {
			return {}, fault_at(pos, .Truncated)
		}
		first, _ := fb_u32(src, pos)
		meta_size: i32
		fb_start: u64
		if first == CONTINUATION {
			if u64(len(src)) - pos < 8 {
				return {}, fault_at(pos, .Truncated)
			}
			ms, _ := fb_i32(src, pos + 4)
			if ms == 0 {
				// EOS marker
				break
			}
			if ms < 0 {
				return {}, fault_at(pos + 4, .Bad_Message)
			}
			meta_size = ms
			fb_start = pos + 8
		} else if first == 0 {
			// Legacy 4-byte EOS marker
			break
		} else {
			ms := i32(first)
			if ms < 0 {
				return {}, fault_at(pos, .Bad_Message)
			}
			meta_size = ms
			fb_start = pos + 4
		}
		mlen := u64(meta_size)
		if mlen > u64(len(src)) - fb_start {
			return {}, fault_at(fb_start, .Truncated)
		}
		mt, mt_ok := fb_root(src[fb_start:][:mlen])
		if !mt_ok {
			return {}, fault_at(fb_start, .Bad_Flatbuffer)
		}
		ht := Message_Header(fb_field_u8(mt, 1, 0))
		body_len_i := fb_field_i64(mt, 3, 0)
		if body_len_i < 0 {
			return {}, fault_at(fb_start, .Bad_Message)
		}
		body_off := fb_start + mlen
		body_len := u64(body_len_i)
		if body_len > u64(len(src)) - body_off {
			return {}, fault_at(body_off, .Truncated)
		}
		#partial switch ht {
		case .Schema:
			if got_schema {
				return {}, fault_at(fb_start, .Bad_Message)
			}
			st, st_state := fb_field_table(mt, 2)
			if st_state != .Present {
				return {}, fault_at(fb_start, .Bad_Flatbuffer if st_state == .Corrupt else .Missing_Schema)
			}
			sch, sch_err := decode_schema_table(st, fb_start, max_depth, budget, &mem_used, allocator)
			if sch_err != nil {
				return {}, sch_err
			}
			info.schema = sch
			got_schema = true
		case .Record_Batch:
			if !got_schema {
				return {}, fault_at(fb_start, .Missing_Schema)
			}
			rbt, rb_st := fb_field_table(mt, 2)
			if rb_st != .Present {
				return {}, fault_at(fb_start, .Bad_Flatbuffer if rb_st == .Corrupt else .Bad_Batch)
			}
			rb, rberr := decode_record_batch_table(rbt, body_off, body_len, fb_start, budget, &mem_used, allocator)
			if rberr != nil {
				return {}, rberr
			}
			if verr := validate_batch_layout(&info.schema, &rb, fb_start); verr != nil {
				delete(rb.nodes, allocator)
				delete(rb.buffers, allocator)
				return {}, verr
			}
			if rb.length > max(i64) - info.num_rows {
				delete(rb.nodes, allocator)
				delete(rb.buffers, allocator)
				return {}, fault_at(fb_start, .Bad_Batch)
			}
			if merr := charge_meta_mem(&mem_used, size_of(Record_Batch_Meta), budget, fb_start); merr != nil {
				delete(rb.nodes, allocator)
				delete(rb.buffers, allocator)
				return {}, merr
			}
			if _, aerr := append(&batches, rb); aerr != nil {
				delete(rb.nodes, allocator)
				delete(rb.buffers, allocator)
				return {}, aerr
			}
			info.num_rows += rb.length
		case .Dictionary_Batch:
			return {}, fault_at(fb_start, .Unsupported_Type)
		case:
			return {}, fault_at(fb_start, .Bad_Message)
		}
		pos = body_off + body_len
	}
	if !got_schema {
		return {}, fault_at(0, .Missing_Schema)
	}
	shrink(&batches)
	info.batches = batches[:]
	ok_ret = true
	return info, nil
}

@(private, require_results)
unpack_message_prefix :: proc "contextless" (src: []u8, off, mlen: u64) -> (fb_off, fb_len: u64, ok: bool) {
	if mlen < 8 {
		return 0, 0, false
	}
	first := fb_u32(src, off) or_return
	if first == CONTINUATION {
		ms := fb_i32(src, off + 4) or_return
		if ms <= 0 || u64(ms) + 8 > mlen {
			return 0, 0, false
		}
		return off + 8, u64(ms), true
	}
	ms := i32(first)
	if ms <= 0 || u64(ms) + 4 > mlen {
		return 0, 0, false
	}
	return off + 4, u64(ms), true
}

@(private, require_results)
validate_field_node_lengths :: proc "contextless" (f: ^Field, expected_len: i64, exact: bool, rb: ^Record_Batch_Meta, ni: ^int, at: u64) -> tape.Error {
	if ni^ < 0 || ni^ >= len(rb.nodes) {
		return fault_at(at, .Bad_Batch)
	}
	fn := rb.nodes[ni^]
	ni^ += 1
	if fn.length < 0 || fn.null_count < 0 || fn.null_count > fn.length {
		return fault_at(at, .Bad_Batch)
	}
	if exact {
		if fn.length != expected_len {
			return fault_at(at, .Bad_Batch)
		}
	} else {
		if fn.length < expected_len {
			return fault_at(at, .Bad_Batch)
		}
	}
	#partial switch f.kind {
	case .Struct:
		for &c in f.children {
			validate_field_node_lengths(&c, fn.length, false, rb, ni, at) or_return
		}
	case .Fixed_Size_List:
		if len(f.children) != 1 || f.bit_width < 0 {
			return fault_at(at, .Bad_Batch)
		}
		lsz := i64(f.bit_width)
		if lsz > 0 && fn.length > max(i64) / lsz {
			return fault_at(at, .Bad_Batch)
		}
		validate_field_node_lengths(&f.children[0], fn.length * lsz, false, rb, ni, at) or_return
	case .List, .Large_List, .Map:
		for &c in f.children {
			validate_field_node_lengths(&c, 0, false, rb, ni, at) or_return
		}
	}
	return nil
}

@(private, require_results)
validate_batch_layout :: proc "contextless" (schema: ^Schema, rb: ^Record_Batch_Meta, at: u64) -> tape.Error {
	need_nodes, need_bufs := 0, 0
	for &f in schema.fields {
		cn, cb := field_layout_counts(&f)
		need_nodes += cn
		need_bufs += cb
	}
	if len(rb.nodes) != need_nodes || len(rb.buffers) != need_bufs {
		return fault_at(at, .Bad_Batch)
	}
	ni := 0
	for &f in schema.fields {
		validate_field_node_lengths(&f, rb.length, true, rb, &ni, at) or_return
	}
	return nil
}

// ============================================================================
// Flatbuffers Encoding: Schema, Message, RecordBatch, Footer
// ============================================================================

@(private, require_results)
encode_field :: proc(b: ^Fb_Builder, f: ^Field, allocator: runtime.Allocator) -> Fb_Offset {
	name_off := fbb_create_string(b, f.name)

	// Encode children first.
	children_off: Fb_Offset
	if len(f.children) > 0 {
		child_offs, aerr := make([]Fb_Offset, len(f.children), allocator)
		if aerr != nil {
			b.err = aerr
			return 0
		}
		defer delete(child_offs, allocator)
		for &c, i in f.children {
			child_offs[i] = encode_field(b, &c, allocator)
		}
		children_off = fbb_create_offset_vector(b, child_offs)
	}

	// Encode concrete type table.
	type_off: Fb_Offset
	#partial switch f.kind {
	case .Int:
		fbb_start_table(b, 2)
		fbb_slot_i32(b, 0, f.bit_width, 0)
		fbb_slot_bool(b, 1, f.is_signed, false)
		type_off = fbb_end_table(b)
	case .Floating_Point:
		fbb_start_table(b, 1)
		fbb_slot_i16(b, 0, i16(f.precision), 0)
		type_off = fbb_end_table(b)
	case .Decimal:
		fbb_start_table(b, 3)
		fbb_slot_i32(b, 0, f.dec_prec, 0)
		fbb_slot_i32(b, 1, f.dec_scale, 0)
		fbb_slot_i32(b, 2, f.bit_width, 128)
		type_off = fbb_end_table(b)
	case .Date:
		fbb_start_table(b, 1)
		fbb_slot_i16(b, 0, i16(f.date_unit), 1)
		type_off = fbb_end_table(b)
	case .Time:
		fbb_start_table(b, 2)
		fbb_slot_i16(b, 0, i16(f.time_unit), 1)
		fbb_slot_i32(b, 1, f.bit_width, 32)
		type_off = fbb_end_table(b)
	case .Timestamp:
		tz_off := fbb_create_string(b, f.timezone) if len(f.timezone) > 0 else Fb_Offset(0)
		fbb_start_table(b, 2)
		fbb_slot_i16(b, 0, i16(f.time_unit), 0)
		fbb_slot_offset(b, 1, tz_off)
		type_off = fbb_end_table(b)
	case .Fixed_Size_Bin:
		fbb_start_table(b, 1)
		fbb_slot_i32(b, 0, f.bit_width, 0)
		type_off = fbb_end_table(b)
	case .Fixed_Size_List:
		fbb_start_table(b, 1)
		fbb_slot_i32(b, 0, f.bit_width, 0)
		type_off = fbb_end_table(b)
	case .Map:
		fbb_start_table(b, 1)
		fbb_slot_bool(b, 0, false, false)
		type_off = fbb_end_table(b)
	case:
		// Null, Bool, Utf8, Binary, List, Struct, Large_Utf8, Large_Binary: empty table
		fbb_start_table(b, 0)
		type_off = fbb_end_table(b)
	}

	fbb_start_table(b, 7)
	fbb_slot_offset(b, 0, name_off)
	fbb_slot_bool(b, 1, f.nullable, false)
	fbb_slot_u8(b, 2, u8(f.kind), 0)
	fbb_slot_offset(b, 3, type_off)
	fbb_slot_offset(b, 5, children_off)
	return fbb_end_table(b)
}

@(private, require_results)
encode_schema :: proc(b: ^Fb_Builder, s: ^Schema, allocator: runtime.Allocator) -> Fb_Offset {
	fields_off: Fb_Offset
	if len(s.fields) > 0 {
		offs, aerr := make([]Fb_Offset, len(s.fields), allocator)
		if aerr != nil {
			b.err = aerr
			return 0
		}
		defer delete(offs, allocator)
		for &f, i in s.fields {
			offs[i] = encode_field(b, &f, allocator)
		}
		fields_off = fbb_create_offset_vector(b, offs)
	}
	fbb_start_table(b, 4)
	fbb_slot_i16(b, 0, 1 if s.big_endian else 0, 0)
	fbb_slot_offset(b, 1, fields_off)
	return fbb_end_table(b)
}

@(private, require_results)
encode_schema_message :: proc(b: ^Fb_Builder, s: ^Schema, allocator: runtime.Allocator) -> runtime.Allocator_Error {
	schema_off := encode_schema(b, s, allocator)
	fbb_start_table(b, 5)
	fbb_slot_i16(b, 0, METADATA_VERSION_V5, 0)
	fbb_slot_u8(b, 1, u8(Message_Header.Schema), 0)
	fbb_slot_offset(b, 2, schema_off)
	fbb_slot_i64(b, 3, 0, 0)
	msg_off := fbb_end_table(b)
	fbb_finish(b, msg_off)
	return b.err
}

@(private, require_results)
encode_record_batch_message :: proc(
	b: ^Fb_Builder,
	length: i64,
	nodes: []Field_Node,
	buffers: []Buffer_Desc,
	body_length: i64,
	compression: Compression_Codec,
) -> runtime.Allocator_Error {
	// Vector of `Buffer` structs (each 16 bytes: offset i64, length i64).
	fbb_prep(b, 8, len(buffers) * 16)
	for i := len(buffers) - 1; i >= 0; i -= 1 {
		fbb_put_i64(b, buffers[i].length)
		fbb_put_i64(b, buffers[i].offset)
	}
	fbb_put_u32(b, u32(len(buffers)))
	bufs_off := fbb_offset(b)

	// Vector of `FieldNode` structs (each 16 bytes: length i64, null_count i64).
	fbb_prep(b, 8, len(nodes) * 16)
	for i := len(nodes) - 1; i >= 0; i -= 1 {
		fbb_put_i64(b, nodes[i].null_count)
		fbb_put_i64(b, nodes[i].length)
	}
	fbb_put_u32(b, u32(len(nodes)))
	nodes_off := fbb_offset(b)

	comp_off: Fb_Offset
	if compression == .LZ4_Frame {
		fbb_start_table(b, 2)
		// codec = 0 (LZ4_FRAME, default 0), method = 0 (BUFFER, default 0) -> empty table marks LZ4_FRAME present!
		comp_off = fbb_end_table(b)
	} else if compression == .Zstd {
		fbb_start_table(b, 2)
		fbb_slot_i8(b, 0, 1, 0) // codec = 1 (ZSTD), method = 0 (BUFFER)
		comp_off = fbb_end_table(b)
	}

	fbb_start_table(b, 4)
	fbb_slot_i64(b, 0, length, 0)
	fbb_slot_offset(b, 1, nodes_off)
	fbb_slot_offset(b, 2, bufs_off)
	fbb_slot_offset(b, 3, comp_off)
	rb_off := fbb_end_table(b)

	fbb_start_table(b, 5)
	fbb_slot_i16(b, 0, METADATA_VERSION_V5, 0)
	fbb_slot_u8(b, 1, u8(Message_Header.Record_Batch), 0)
	fbb_slot_offset(b, 2, rb_off)
	fbb_slot_i64(b, 3, body_length, 0)
	msg_off := fbb_end_table(b)
	fbb_finish(b, msg_off)
	return b.err
}

@(private, require_results)
encode_footer :: proc(b: ^Fb_Builder, s: ^Schema, blocks: []Block_Desc, allocator: runtime.Allocator) -> runtime.Allocator_Error {
	// Vector of `Block` structs (each 24 bytes: offset i64, metaDataLength i32, pad i32, bodyLength i64).
	fbb_prep(b, 8, len(blocks) * 24)
	for i := len(blocks) - 1; i >= 0; i -= 1 {
		fbb_put_i64(b, blocks[i].body_length)
		fbb_put_i32(b, 0) // struct alignment padding
		fbb_put_i32(b, blocks[i].meta_length)
		fbb_put_i64(b, blocks[i].offset)
	}
	fbb_put_u32(b, u32(len(blocks)))
	blocks_off := fbb_offset(b)

	schema_off := encode_schema(b, s, allocator)

	fbb_start_table(b, 5)
	fbb_slot_i16(b, 0, METADATA_VERSION_V5, 0)
	fbb_slot_offset(b, 1, schema_off)
	fbb_slot_offset(b, 3, blocks_off)
	footer_off := fbb_end_table(b)
	fbb_finish(b, footer_off)
	return b.err
}
