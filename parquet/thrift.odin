package parquet

import "base:intrinsics"
import "base:runtime"
import "core:strings"
import "stury:lib/core/tape"

// Pure-Odin Apache Parquet Thrift Compact Protocol reader/writer and metadata structs (`parquet.thrift`).
// Zero `core:os`, zero `context.temp_allocator`, WASM-clean.

@(private)
MAGIC :: "PAR1"

Physical_Type :: enum i32 {
	Boolean              = 0,
	Int32                = 1,
	Int64                = 2,
	Int96                = 3,
	Float                = 4,
	Double               = 5,
	Byte_Array           = 6,
	Fixed_Len_Byte_Array = 7,
}

Converted_Type :: enum i32 {
	None             = -1,
	Utf8             = 0,
	Map              = 1,
	Map_Key_Value    = 2,
	List             = 3,
	Enum             = 4,
	Decimal          = 5,
	Date             = 6,
	Time_Millis      = 7,
	Time_Micros      = 8,
	Timestamp_Millis = 9,
	Timestamp_Micros = 10,
	Uint_8           = 11,
	Uint_16          = 12,
	Uint_32          = 13,
	Uint_64          = 14,
	Int_8            = 15,
	Int_16           = 16,
	Int_32           = 17,
	Int_64           = 18,
	Json             = 19,
	Bson             = 20,
	Interval         = 21,
}

Repetition_Type :: enum i32 {
	None     = -1,
	Required = 0,
	Optional = 1,
	Repeated = 2,
}

Encoding :: enum i32 {
	Plain                   = 0,
	Plain_Dictionary        = 2,
	Rle                     = 3,
	Bit_Packed              = 4,
	Delta_Binary_Packed     = 5,
	Delta_Length_Byte_Array = 6,
	Delta_Byte_Array        = 7,
	Rle_Dictionary          = 8,
	Byte_Stream_Split       = 9,
}

Compression_Codec :: enum i32 {
	Uncompressed = 0,
	Snappy       = 1,
	Gzip         = 2,
	Lzo          = 3,
	Brotli       = 4,
	Lz4          = 5,
	Zstd         = 6,
	Lz4_Raw      = 7,
}

Page_Type :: enum i32 {
	Data_Page       = 0,
	Index_Page      = 1,
	Dictionary_Page = 2,
	Data_Page_V2    = 3,
}

Logical_Kind :: enum u8 {
	None,
	String,
	Map,
	List,
	Enum,
	Decimal,
	Date,
	Time,
	Timestamp,
	Integer,
	Null,
	Json,
	Bson,
	Uuid,
}

Time_Unit :: enum u8 {
	Millis,
	Micros,
	Nanos,
}

Logical_Type :: struct {
	kind:       Logical_Kind,
	bit_width:  i8,        // Integer (8/16/32/64)
	is_signed:  bool,      // Integer
	precision:  i32,       // Decimal
	scale:      i32,       // Decimal
	is_utc:     bool,      // Time / Timestamp
	time_unit:  Time_Unit, // Time / Timestamp
}

Schema_Element :: struct {
	name:              string,
	name_invalid_utf8: bool,
	has_type:          bool,
	phys_type:         Physical_Type,
	type_length:       i32,
	repetition:        Repetition_Type,
	num_children:      i32,
	has_children:      bool,
	converted:         Converted_Type,
	scale:             i32,
	precision:         i32,
	field_id:          i32,
	has_field_id:      bool,
	logical:           Logical_Type,
}

Statistics :: struct {
	has_min:         bool,
	has_max:         bool,
	has_null_count:  bool,
	has_distinct:    bool,
	is_legacy:       bool, // true when populated from deprecated `min`/`max` (fields 2/1) rather than `min_value`/`max_value` (6/5)
	min_value:       []u8,
	max_value:       []u8,
	null_count:      i64,
	distinct_count:  i64,
}

Column_Meta_Data :: struct {
	phys_type:               Physical_Type,
	encodings:               []Encoding,
	path_in_schema:          []string,
	codec:                   Compression_Codec,
	num_values:              i64,
	total_uncompressed_size: i64,
	total_compressed_size:   i64,
	data_page_offset:        i64,
	index_page_offset:       i64,
	has_index_page:          bool,
	dictionary_page_offset:  i64,
	has_dictionary_page:     bool,
	statistics:              Statistics,
	has_statistics:          bool,
}

Column_Chunk :: struct {
	file_path:   string,
	file_offset: i64,
	meta_data:   Column_Meta_Data,
	has_meta:    bool,
}

Row_Group :: struct {
	columns:               []Column_Chunk,
	total_byte_size:       i64,
	num_rows:              i64,
	file_offset:           i64,
	total_compressed_size: i64,
}

File_Meta_Data :: struct {
	version:    i32,
	schema:     []Schema_Element,
	num_rows:   i64,
	row_groups: []Row_Group,
	created_by: string,
	allocator:  runtime.Allocator,
}

@(private)
Data_Page_Header :: struct {
	num_values:                i32,
	encoding:                  Encoding,
	definition_level_encoding: Encoding,
	repetition_level_encoding: Encoding,
}

@(private)
Dictionary_Page_Header :: struct {
	num_values: i32,
	encoding:   Encoding,
	is_sorted:  bool,
}

@(private)
Data_Page_Header_V2 :: struct {
	num_values:                    i32,
	num_nulls:                     i32,
	num_rows:                      i32,
	encoding:                      Encoding,
	definition_levels_byte_length: i32,
	repetition_levels_byte_length: i32,
	is_compressed:                 bool,
}

@(private)
Page_Header :: struct {
	type:                   Page_Type,
	uncompressed_page_size: i32,
	compressed_page_size:   i32,
	crc:                    i32,
	has_crc:                bool,
	data_v1:                Data_Page_Header,
	has_data_v1:            bool,
	dict:                   Dictionary_Page_Header,
	has_dict:               bool,
	data_v2:                Data_Page_Header_V2,
	has_data_v2:            bool,
}

destroy_file_meta :: proc(m: ^File_Meta_Data) {
	if m == nil {
		return
	}
	a := m.allocator
	for se in m.schema {
		delete(se.name, a)
	}
	delete(m.schema, a)
	for rg in m.row_groups {
		for cc in rg.columns {
			delete(cc.file_path, a)
			delete(cc.meta_data.encodings, a)
			for p in cc.meta_data.path_in_schema {
				delete(p, a)
			}
			delete(cc.meta_data.path_in_schema, a)
			delete(cc.meta_data.statistics.min_value, a)
			delete(cc.meta_data.statistics.max_value, a)
		}
		delete(rg.columns, a)
	}
	delete(m.row_groups, a)
	delete(m.created_by, a)
	m^ = {}
}

// Reports whether leaf column `se` should be interpreted as UTF-8 text (as opposed to raw binary).
@(private, require_results)
schema_element_is_utf8 :: proc "contextless" (se: ^Schema_Element) -> bool {
	return se.phys_type == .Byte_Array && (se.logical.kind == .String || se.logical.kind == .Json || se.logical.kind == .Enum || se.converted == .Utf8 || se.converted == .Json || se.converted == .Enum)
}

// ============================================================================
// Thrift Compact Protocol Reader
// ============================================================================

@(private)
CT_STOP          :: u8(0)
@(private)
CT_BOOL_TRUE     :: u8(1)
@(private)
CT_BOOL_FALSE    :: u8(2)
@(private)
CT_BYTE          :: u8(3)
@(private)
CT_I16           :: u8(4)
@(private)
CT_I32           :: u8(5)
@(private)
CT_I64           :: u8(6)
@(private)
CT_DOUBLE        :: u8(7)
@(private)
CT_BINARY        :: u8(8)
@(private)
CT_LIST          :: u8(9)
@(private)
CT_SET           :: u8(10)
@(private)
CT_MAP           :: u8(11)
@(private)
CT_STRUCT        :: u8(12)
@(private)
CT_UUID          :: u8(13)

@(private)
Thrift_Reader :: struct {
	buf: []u8,
	pos: int,
}

@(private, require_results)
tr_byte :: #force_inline proc "contextless" (r: ^Thrift_Reader) -> (b: u8, ok: bool) #no_bounds_check {
	if r.pos >= len(r.buf) {
		return 0, false
	}
	b = r.buf[r.pos]
	r.pos += 1
	return b, true
}

@(private, require_results)
tr_uvarint :: proc "contextless" (r: ^Thrift_Reader) -> (v: u64, ok: bool) {
	shift := uint(0)
	for {
		b := tr_byte(r) or_return
		if shift >= 64 || (shift == 63 && b > 1) {
			return 0, false
		}
		v |= u64(b & 0x7F) << shift
		if b & 0x80 == 0 {
			return v, true
		}
		shift += 7
	}
}

@(private, require_results)
zigzag_decode_64 :: #force_inline proc "contextless" (u: u64) -> i64 {
	return i64((u >> 1) ~ -(u & 1))
}

@(private, require_results)
zigzag_decode_32 :: #force_inline proc "contextless" (u: u32) -> i32 {
	return i32((u >> 1) ~ -(u & 1))
}

@(private, require_results)
tr_i16 :: proc "contextless" (r: ^Thrift_Reader) -> (v: i16, ok: bool) {
	u := tr_uvarint(r) or_return
	if u > 0xFFFF {
		return 0, false
	}
	return i16(zigzag_decode_32(u32(u))), true
}

@(private, require_results)
tr_i32 :: proc "contextless" (r: ^Thrift_Reader) -> (v: i32, ok: bool) {
	u := tr_uvarint(r) or_return
	if u > 0xFFFF_FFFF {
		return 0, false
	}
	return zigzag_decode_32(u32(u)), true
}

@(private, require_results)
tr_i64 :: proc "contextless" (r: ^Thrift_Reader) -> (v: i64, ok: bool) {
	u := tr_uvarint(r) or_return
	return zigzag_decode_64(u), true
}

@(private, require_results)
tr_bytes :: proc "contextless" (r: ^Thrift_Reader) -> (out: []u8, ok: bool) #no_bounds_check {
	n := tr_uvarint(r) or_return
	if n > u64(len(r.buf) - r.pos) {
		return nil, false
	}
	out = r.buf[r.pos:][:int(n)]
	r.pos += int(n)
	return out, true
}

@(private, require_results)
tr_field_header :: proc "contextless" (r: ^Thrift_Reader, last_id: ^i16) -> (field_id: i16, ftype: u8, ok: bool) {
	b := tr_byte(r) or_return
	if b == CT_STOP {
		return 0, CT_STOP, true
	}
	ftype = b & 0x0F
	delta := i16((b >> 4) & 0x0F)
	if delta != 0 {
		if int(last_id^) + int(delta) > int(max(i16)) {
			return 0, 0, false
		}
		field_id = last_id^ + delta
	} else {
		field_id = tr_i16(r) or_return
	}
	last_id^ = field_id
	return field_id, ftype, true
}

@(private, require_results)
tr_list_header :: proc "contextless" (r: ^Thrift_Reader) -> (elem_type: u8, count: int, ok: bool) {
	b := tr_byte(r) or_return
	elem_type = b & 0x0F
	sz := int((b >> 4) & 0x0F)
	if sz == 15 {
		u := tr_uvarint(r) or_return
		if u > u64(max(i32)) {
			return 0, 0, false
		}
		count = int(u)
	} else {
		count = sz
	}
	return elem_type, count, true
}

@(private, require_results)
tr_skip :: proc "contextless" (r: ^Thrift_Reader, ftype: u8, depth := 0) -> bool {
	if depth > 64 {
		return false
	}
	switch ftype {
	case CT_BOOL_TRUE, CT_BOOL_FALSE:
		return true
	case CT_BYTE:
		_, ok := tr_byte(r)
		return ok
	case CT_I16, CT_I32, CT_I64:
		_, ok := tr_uvarint(r)
		return ok
	case CT_DOUBLE:
		if len(r.buf) - r.pos < 8 { return false }
		r.pos += 8
		return true
	case CT_BINARY:
		_, ok := tr_bytes(r)
		return ok
	case CT_UUID:
		if len(r.buf) - r.pos < 16 { return false }
		r.pos += 16
		return true
	case CT_LIST, CT_SET:
		et, count, ok := tr_list_header(r)
		if !ok || count < 0 || count > len(r.buf) - r.pos { return false }
		for _ in 0 ..< count {
			if et == CT_BOOL_TRUE || et == CT_BOOL_FALSE {
				if _, bok := tr_byte(r); !bok { return false }
			} else if !tr_skip(r, et, depth + 1) {
				return false
			}
		}
		return true
	case CT_MAP:
		count, ok := tr_uvarint(r)
		if !ok { return false }
		if count == 0 { return true }
		kv, kv_ok := tr_byte(r)
		if !kv_ok { return false }
		if count > u64(len(r.buf) - r.pos) { return false }
		kt := (kv >> 4) & 0x0F
		vt := kv & 0x0F
		for _ in 0 ..< count {
			if kt == CT_BOOL_TRUE || kt == CT_BOOL_FALSE {
				if _, bok := tr_byte(r); !bok { return false }
			} else if !tr_skip(r, kt, depth + 1) {
				return false
			}
			if vt == CT_BOOL_TRUE || vt == CT_BOOL_FALSE {
				if _, bok := tr_byte(r); !bok { return false }
			} else if !tr_skip(r, vt, depth + 1) {
				return false
			}
		}
		return true
	case CT_STRUCT:
		last := i16(0)
		for {
			_, ft, ok := tr_field_header(r, &last)
			if !ok { return false }
			if ft == CT_STOP { return true }
			if !tr_skip(r, ft, depth + 1) { return false }
		}
	}
	return false
}

// ============================================================================
// Parquet Thrift Decoding
// ============================================================================

@(private)
DEFAULT_MAX_META_BYTES :: u64(64 * 1024 * 1024)

@(private, require_results)
charge_thrift_mem :: #force_inline proc "contextless" (used: ^u64, add: u64, budget: tape.Budget, at: u64) -> tape.Error {
	cap_mem := budget.memory if budget.memory > 0 else DEFAULT_MAX_META_BYTES
	if add > max(u64) - used^ || used^ + add > cap_mem {
		return tape.Exceeded{at = at, kind = .Memory}
	}
	used^ += add
	return nil
}

@(private)
destroy_column_meta_data :: proc(cm: ^Column_Meta_Data, a: runtime.Allocator) {
	delete(cm.encodings, a)
	for p in cm.path_in_schema {
		delete(p, a)
	}
	delete(cm.path_in_schema, a)
	delete(cm.statistics.min_value, a)
	delete(cm.statistics.max_value, a)
	cm^ = {}
}

@(private)
destroy_column_chunk :: proc(cc: ^Column_Chunk, a: runtime.Allocator) {
	delete(cc.file_path, a)
	destroy_column_meta_data(&cc.meta_data, a)
	cc^ = {}
}

@(private)
destroy_row_group :: proc(rg: ^Row_Group, a: runtime.Allocator) {
	for &cc in rg.columns {
		destroy_column_chunk(&cc, a)
	}
	delete(rg.columns, a)
	rg^ = {}
}

// Parses the Parquet footer (`FileMetaData`) without touching any row group pages.
@(require_results)
parse_footer :: proc(src: []u8, allocator := context.allocator, budget := tape.Budget{}) -> (meta: File_Meta_Data, err: tape.Error) {
	if len(src) < 12 {
		return {}, fault_at(0, .Bad_Magic)
	}
	if string(src[:4]) != MAGIC || string(src[len(src) - 4:]) != MAGIC {
		return {}, fault_at(0, .Bad_Magic)
	}
	flen := u64(u32(intrinsics.unaligned_load((^u32le)(raw_data(src)[len(src) - 8:]))))
	if flen == 0 || flen > u64(len(src) - 12) {
		return {}, fault_at(u64(len(src) - 8), .Bad_Footer)
	}
	footer_off := len(src) - 8 - int(flen)
	r := Thrift_Reader{buf = src[footer_off:][:int(flen)]}
	mem_used := u64(0)
	meta, err = decode_file_meta_data(&r, u64(footer_off), budget, &mem_used, allocator)
	return meta, err
}

@(private, require_results)
decode_file_meta_data :: proc(r: ^Thrift_Reader, base_at: u64, budget: tape.Budget, mem_used: ^u64, a: runtime.Allocator) -> (out: File_Meta_Data, err: tape.Error) {
	m := File_Meta_Data{allocator = a}
	defer if err != nil {
		destroy_file_meta(&m)
	}
	last := i16(0)
	for {
		fid, ft, ok := tr_field_header(r, &last)
		if !ok { return {}, fault_at(base_at, .Bad_Thrift) }
		if ft == CT_STOP { break }
		switch fid {
		case 1:
			if ft != CT_I32 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i32(r)
			if !vok { return {}, fault_at(base_at, .Bad_Thrift) }
			m.version = v
		case 2:
			if ft != CT_LIST || m.schema != nil { return {}, fault_at(base_at, .Bad_Thrift) }
			et, count, lok := tr_list_header(r)
			if !lok || et != CT_STRUCT || count < 0 || count > len(r.buf) - r.pos { return {}, fault_at(base_at, .Bad_Thrift) }
			charge_thrift_mem(mem_used, u64(count) * size_of(Schema_Element), budget, base_at) or_return
			elems, aerr := make([]Schema_Element, count, a)
			if aerr != nil { return {}, aerr }
			m.schema = elems
			for i in 0 ..< count {
				m.schema[i] = decode_schema_element(r, base_at, budget, mem_used, a) or_return
			}
		case 3:
			if ft != CT_I64 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i64(r)
			if !vok || v < 0 { return {}, fault_at(base_at, .Bad_Thrift) }
			m.num_rows = v
		case 4:
			if ft != CT_LIST || m.row_groups != nil { return {}, fault_at(base_at, .Bad_Thrift) }
			et, count, lok := tr_list_header(r)
			if !lok || et != CT_STRUCT || count < 0 || count > len(r.buf) - r.pos { return {}, fault_at(base_at, .Bad_Thrift) }
			charge_thrift_mem(mem_used, u64(count) * size_of(Row_Group), budget, base_at) or_return
			rgs, aerr := make([]Row_Group, count, a)
			if aerr != nil { return {}, aerr }
			m.row_groups = rgs
			for i in 0 ..< count {
				m.row_groups[i] = decode_row_group(r, base_at, budget, mem_used, a) or_return
			}
		case 6:
			if ft != CT_BINARY { return {}, fault_at(base_at, .Bad_Thrift) }
			raw, bok := tr_bytes(r)
			if !bok { return {}, fault_at(base_at, .Bad_Thrift) }
			charge_thrift_mem(mem_used, u64(len(raw)), budget, base_at) or_return
			cp, aerr := strings.clone(string(raw), a)
			if aerr != nil { return {}, aerr }
			delete(m.created_by, a)
			m.created_by = cp
		case:
			if !tr_skip(r, ft) { return {}, fault_at(base_at, .Bad_Thrift) }
		}
	}
	if len(m.schema) == 0 {
		return {}, fault_at(base_at, .Bad_Schema)
	}
	return m, nil
}

@(private, require_results)
decode_schema_element :: proc(r: ^Thrift_Reader, base_at: u64, budget: tape.Budget, mem_used: ^u64, a: runtime.Allocator) -> (out: Schema_Element, err: tape.Error) {
	se := Schema_Element{repetition = .None, converted = .None}
	defer if err != nil {
		delete(se.name, a)
	}
	last := i16(0)
	for {
		fid, ft, ok := tr_field_header(r, &last)
		if !ok { return {}, fault_at(base_at, .Bad_Thrift) }
		if ft == CT_STOP { break }
		switch fid {
		case 1:
			if ft != CT_I32 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i32(r)
			if !vok { return {}, fault_at(base_at, .Bad_Thrift) }
			se.phys_type = Physical_Type(v)
			se.has_type = true
		case 2:
			if ft != CT_I32 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i32(r)
			if !vok { return {}, fault_at(base_at, .Bad_Thrift) }
			se.type_length = v
		case 3:
			if ft != CT_I32 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i32(r)
			if !vok { return {}, fault_at(base_at, .Bad_Thrift) }
			se.repetition = Repetition_Type(v)
		case 4:
			if ft != CT_BINARY { return {}, fault_at(base_at, .Bad_Thrift) }
			raw, bok := tr_bytes(r)
			if !bok { return {}, fault_at(base_at, .Bad_Thrift) }
			charge_thrift_mem(mem_used, u64(len(raw)), budget, base_at) or_return
			cp, aerr := strings.clone(string(raw), a)
			if aerr != nil { return {}, aerr }
			delete(se.name, a)
			se.name = cp
		case 5:
			if ft != CT_I32 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i32(r)
			if !vok { return {}, fault_at(base_at, .Bad_Thrift) }
			se.num_children = v
			se.has_children = true
		case 6:
			if ft != CT_I32 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i32(r)
			if !vok { return {}, fault_at(base_at, .Bad_Thrift) }
			se.converted = Converted_Type(v)
		case 7:
			if ft != CT_I32 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i32(r)
			if !vok { return {}, fault_at(base_at, .Bad_Thrift) }
			se.scale = v
		case 8:
			if ft != CT_I32 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i32(r)
			if !vok { return {}, fault_at(base_at, .Bad_Thrift) }
			se.precision = v
		case 9:
			if ft != CT_I32 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i32(r)
			if !vok { return {}, fault_at(base_at, .Bad_Thrift) }
			se.field_id = v
			se.has_field_id = true
		case 10:
			if ft != CT_STRUCT { return {}, fault_at(base_at, .Bad_Thrift) }
			se.logical = decode_logical_type(r, base_at) or_return
		case:
			if !tr_skip(r, ft) { return {}, fault_at(base_at, .Bad_Thrift) }
		}
	}
	return se, nil
}

@(private, require_results)
decode_logical_type :: proc(r: ^Thrift_Reader, base_at: u64) -> (lt: Logical_Type, err: tape.Error) {
	last := i16(0)
	for {
		fid, ft, ok := tr_field_header(r, &last)
		if !ok { return {}, fault_at(base_at, .Bad_Thrift) }
		if ft == CT_STOP { break }
		switch fid {
		case 1:
			if ft != CT_STRUCT { return {}, fault_at(base_at, .Bad_Thrift) }
			lt.kind = .String
			if !tr_skip(r, ft) { return {}, fault_at(base_at, .Bad_Thrift) }
		case 2:
			if ft != CT_STRUCT { return {}, fault_at(base_at, .Bad_Thrift) }
			lt.kind = .Map
			if !tr_skip(r, ft) { return {}, fault_at(base_at, .Bad_Thrift) }
		case 3:
			if ft != CT_STRUCT { return {}, fault_at(base_at, .Bad_Thrift) }
			lt.kind = .List
			if !tr_skip(r, ft) { return {}, fault_at(base_at, .Bad_Thrift) }
		case 4:
			if ft != CT_STRUCT { return {}, fault_at(base_at, .Bad_Thrift) }
			lt.kind = .Enum
			if !tr_skip(r, ft) { return {}, fault_at(base_at, .Bad_Thrift) }
		case 5:
			if ft != CT_STRUCT { return {}, fault_at(base_at, .Bad_Thrift) }
			lt.kind = .Decimal
			dlast := i16(0)
			for {
				dfid, dft, dok := tr_field_header(r, &dlast)
				if !dok { return {}, fault_at(base_at, .Bad_Thrift) }
				if dft == CT_STOP { break }
				switch dfid {
				case 1:
					if dft != CT_I32 { return {}, fault_at(base_at, .Bad_Thrift) }
					v, vok := tr_i32(r)
					if !vok { return {}, fault_at(base_at, .Bad_Thrift) }
					lt.scale = v
				case 2:
					if dft != CT_I32 { return {}, fault_at(base_at, .Bad_Thrift) }
					v, vok := tr_i32(r)
					if !vok { return {}, fault_at(base_at, .Bad_Thrift) }
					lt.precision = v
				case:
					if !tr_skip(r, dft) { return {}, fault_at(base_at, .Bad_Thrift) }
				}
			}
		case 6:
			if ft != CT_STRUCT { return {}, fault_at(base_at, .Bad_Thrift) }
			lt.kind = .Date
			if !tr_skip(r, ft) { return {}, fault_at(base_at, .Bad_Thrift) }
		case 7, 8:
			if ft != CT_STRUCT { return {}, fault_at(base_at, .Bad_Thrift) }
			lt.kind = .Time if fid == 7 else .Timestamp
			tlast := i16(0)
			for {
				tfid, tft, tok := tr_field_header(r, &tlast)
				if !tok { return {}, fault_at(base_at, .Bad_Thrift) }
				if tft == CT_STOP { break }
				if tfid == 1 {
					if tft != CT_BOOL_TRUE && tft != CT_BOOL_FALSE { return {}, fault_at(base_at, .Bad_Thrift) }
					lt.is_utc = tft == CT_BOOL_TRUE
				} else if tfid == 2 {
					if tft != CT_STRUCT { return {}, fault_at(base_at, .Bad_Thrift) }
					ulast := i16(0)
					for {
						ufid, uft, uok := tr_field_header(r, &ulast)
						if !uok { return {}, fault_at(base_at, .Bad_Thrift) }
						if uft == CT_STOP { break }
						switch ufid {
						case 1:
							if uft != CT_STRUCT { return {}, fault_at(base_at, .Bad_Thrift) }
							lt.time_unit = .Millis
						case 2:
							if uft != CT_STRUCT { return {}, fault_at(base_at, .Bad_Thrift) }
							lt.time_unit = .Micros
						case 3:
							if uft != CT_STRUCT { return {}, fault_at(base_at, .Bad_Thrift) }
							lt.time_unit = .Nanos
						}
						if !tr_skip(r, uft) { return {}, fault_at(base_at, .Bad_Thrift) }
					}
				} else if !tr_skip(r, tft) {
					return {}, fault_at(base_at, .Bad_Thrift)
				}
			}
		case 10:
			if ft != CT_STRUCT { return {}, fault_at(base_at, .Bad_Thrift) }
			lt.kind = .Integer
			ilast := i16(0)
			for {
				ifid, ift, iok := tr_field_header(r, &ilast)
				if !iok { return {}, fault_at(base_at, .Bad_Thrift) }
				if ift == CT_STOP { break }
				switch ifid {
				case 1:
					if ift != CT_BYTE { return {}, fault_at(base_at, .Bad_Thrift) }
					b, bok := tr_byte(r)
					if !bok { return {}, fault_at(base_at, .Bad_Thrift) }
					lt.bit_width = i8(b)
				case 2:
					if ift != CT_BOOL_TRUE && ift != CT_BOOL_FALSE { return {}, fault_at(base_at, .Bad_Thrift) }
					lt.is_signed = ift == CT_BOOL_TRUE
				case:
					if !tr_skip(r, ift) { return {}, fault_at(base_at, .Bad_Thrift) }
				}
			}
		case 11:
			if ft != CT_STRUCT { return {}, fault_at(base_at, .Bad_Thrift) }
			lt.kind = .Null
			if !tr_skip(r, ft) { return {}, fault_at(base_at, .Bad_Thrift) }
		case 12:
			if ft != CT_STRUCT { return {}, fault_at(base_at, .Bad_Thrift) }
			lt.kind = .Json
			if !tr_skip(r, ft) { return {}, fault_at(base_at, .Bad_Thrift) }
		case 13:
			if ft != CT_STRUCT { return {}, fault_at(base_at, .Bad_Thrift) }
			lt.kind = .Bson
			if !tr_skip(r, ft) { return {}, fault_at(base_at, .Bad_Thrift) }
		case 14:
			if ft != CT_STRUCT { return {}, fault_at(base_at, .Bad_Thrift) }
			lt.kind = .Uuid
			if !tr_skip(r, ft) { return {}, fault_at(base_at, .Bad_Thrift) }
		case:
			if !tr_skip(r, ft) { return {}, fault_at(base_at, .Bad_Thrift) }
		}
	}
	return lt, nil
}

@(private, require_results)
decode_row_group :: proc(r: ^Thrift_Reader, base_at: u64, budget: tape.Budget, mem_used: ^u64, a: runtime.Allocator) -> (out: Row_Group, err: tape.Error) {
	rg: Row_Group
	defer if err != nil {
		destroy_row_group(&rg, a)
	}
	last := i16(0)
	for {
		fid, ft, ok := tr_field_header(r, &last)
		if !ok { return {}, fault_at(base_at, .Bad_Thrift) }
		if ft == CT_STOP { break }
		switch fid {
		case 1:
			if ft != CT_LIST || rg.columns != nil { return {}, fault_at(base_at, .Bad_Thrift) }
			et, count, lok := tr_list_header(r)
			if !lok || et != CT_STRUCT || count < 0 || count > len(r.buf) - r.pos { return {}, fault_at(base_at, .Bad_Thrift) }
			charge_thrift_mem(mem_used, u64(count) * size_of(Column_Chunk), budget, base_at) or_return
			cols, aerr := make([]Column_Chunk, count, a)
			if aerr != nil { return {}, aerr }
			rg.columns = cols
			for i in 0 ..< count {
				rg.columns[i] = decode_column_chunk(r, base_at, budget, mem_used, a) or_return
			}
		case 2:
			if ft != CT_I64 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i64(r)
			if !vok { return {}, fault_at(base_at, .Bad_Thrift) }
			rg.total_byte_size = v
		case 3:
			if ft != CT_I64 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i64(r)
			if !vok || v < 0 { return {}, fault_at(base_at, .Bad_Thrift) }
			rg.num_rows = v
		case 5:
			if ft != CT_I64 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i64(r)
			if !vok { return {}, fault_at(base_at, .Bad_Thrift) }
			rg.file_offset = v
		case 6:
			if ft != CT_I64 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i64(r)
			if !vok { return {}, fault_at(base_at, .Bad_Thrift) }
			rg.total_compressed_size = v
		case:
			if !tr_skip(r, ft) { return {}, fault_at(base_at, .Bad_Thrift) }
		}
	}
	return rg, nil
}

@(private, require_results)
decode_column_chunk :: proc(r: ^Thrift_Reader, base_at: u64, budget: tape.Budget, mem_used: ^u64, a: runtime.Allocator) -> (out: Column_Chunk, err: tape.Error) {
	cc: Column_Chunk
	defer if err != nil {
		destroy_column_chunk(&cc, a)
	}
	last := i16(0)
	for {
		fid, ft, ok := tr_field_header(r, &last)
		if !ok { return {}, fault_at(base_at, .Bad_Thrift) }
		if ft == CT_STOP { break }
		switch fid {
		case 1:
			if ft != CT_BINARY { return {}, fault_at(base_at, .Bad_Thrift) }
			raw, bok := tr_bytes(r)
			if !bok { return {}, fault_at(base_at, .Bad_Thrift) }
			charge_thrift_mem(mem_used, u64(len(raw)), budget, base_at) or_return
			cp, aerr := strings.clone(string(raw), a)
			if aerr != nil { return {}, aerr }
			delete(cc.file_path, a)
			cc.file_path = cp
		case 2:
			if ft != CT_I64 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i64(r)
			if !vok { return {}, fault_at(base_at, .Bad_Thrift) }
			cc.file_offset = v
		case 3:
			if ft != CT_STRUCT || cc.has_meta { return {}, fault_at(base_at, .Bad_Thrift) }
			cc.meta_data = decode_column_meta_data(r, base_at, budget, mem_used, a) or_return
			cc.has_meta = true
		case:
			if !tr_skip(r, ft) { return {}, fault_at(base_at, .Bad_Thrift) }
		}
	}
	return cc, nil
}

@(private, require_results)
decode_column_meta_data :: proc(r: ^Thrift_Reader, base_at: u64, budget: tape.Budget, mem_used: ^u64, a: runtime.Allocator) -> (out: Column_Meta_Data, err: tape.Error) {
	cm: Column_Meta_Data
	defer if err != nil {
		destroy_column_meta_data(&cm, a)
	}
	last := i16(0)
	for {
		fid, ft, ok := tr_field_header(r, &last)
		if !ok { return {}, fault_at(base_at, .Bad_Thrift) }
		if ft == CT_STOP { break }
		switch fid {
		case 1:
			if ft != CT_I32 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i32(r)
			if !vok { return {}, fault_at(base_at, .Bad_Thrift) }
			cm.phys_type = Physical_Type(v)
		case 2:
			if ft != CT_LIST || cm.encodings != nil { return {}, fault_at(base_at, .Bad_Thrift) }
			et, count, lok := tr_list_header(r)
			if !lok || et != CT_I32 || count < 0 || count > len(r.buf) - r.pos { return {}, fault_at(base_at, .Bad_Thrift) }
			charge_thrift_mem(mem_used, u64(count) * size_of(Encoding), budget, base_at) or_return
			encs, aerr := make([]Encoding, count, a)
			if aerr != nil { return {}, aerr }
			cm.encodings = encs
			for i in 0 ..< count {
				ev, eok := tr_i32(r)
				if !eok { return {}, fault_at(base_at, .Bad_Thrift) }
				cm.encodings[i] = Encoding(ev)
			}
		case 3:
			if ft != CT_LIST || cm.path_in_schema != nil { return {}, fault_at(base_at, .Bad_Thrift) }
			et, count, lok := tr_list_header(r)
			if !lok || et != CT_BINARY || count < 0 || count > len(r.buf) - r.pos { return {}, fault_at(base_at, .Bad_Thrift) }
			charge_thrift_mem(mem_used, u64(count) * size_of(string), budget, base_at) or_return
			path, aerr := make([]string, count, a)
			if aerr != nil { return {}, aerr }
			cm.path_in_schema = path
			for i in 0 ..< count {
				raw, bok := tr_bytes(r)
				if !bok { return {}, fault_at(base_at, .Bad_Thrift) }
				charge_thrift_mem(mem_used, u64(len(raw)), budget, base_at) or_return
				cp, cerr := strings.clone(string(raw), a)
				if cerr != nil { return {}, cerr }
				cm.path_in_schema[i] = cp
			}
		case 4:
			if ft != CT_I32 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i32(r)
			if !vok { return {}, fault_at(base_at, .Bad_Thrift) }
			cm.codec = Compression_Codec(v)
		case 5:
			if ft != CT_I64 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i64(r)
			if !vok { return {}, fault_at(base_at, .Bad_Thrift) }
			cm.num_values = v
		case 6:
			if ft != CT_I64 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i64(r)
			if !vok { return {}, fault_at(base_at, .Bad_Thrift) }
			cm.total_uncompressed_size = v
		case 7:
			if ft != CT_I64 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i64(r)
			if !vok { return {}, fault_at(base_at, .Bad_Thrift) }
			cm.total_compressed_size = v
		case 9:
			if ft != CT_I64 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i64(r)
			if !vok { return {}, fault_at(base_at, .Bad_Thrift) }
			cm.data_page_offset = v
		case 10:
			if ft != CT_I64 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i64(r)
			if !vok { return {}, fault_at(base_at, .Bad_Thrift) }
			cm.index_page_offset = v
			cm.has_index_page = true
		case 11:
			if ft != CT_I64 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i64(r)
			if !vok { return {}, fault_at(base_at, .Bad_Thrift) }
			cm.dictionary_page_offset = v
			cm.has_dictionary_page = true
		case 12:
			if ft != CT_STRUCT || cm.has_statistics { return {}, fault_at(base_at, .Bad_Thrift) }
			cm.statistics = decode_statistics(r, base_at, budget, mem_used, a) or_return
			cm.has_statistics = true
		case:
			if !tr_skip(r, ft) { return {}, fault_at(base_at, .Bad_Thrift) }
		}
	}
	return cm, nil
}

@(private, require_results)
decode_statistics :: proc(r: ^Thrift_Reader, base_at: u64, budget: tape.Budget, mem_used: ^u64, a: runtime.Allocator) -> (out: Statistics, err: tape.Error) {
	st: Statistics
	defer if err != nil {
		delete(st.min_value, a)
		delete(st.max_value, a)
	}
	legacy_min, legacy_max: []u8
	has_lmin, has_lmax := false, false
	last := i16(0)
	for {
		fid, ft, ok := tr_field_header(r, &last)
		if !ok { return {}, fault_at(base_at, .Bad_Thrift) }
		if ft == CT_STOP { break }
		switch fid {
		case 1:
			if ft != CT_BINARY { return {}, fault_at(base_at, .Bad_Thrift) }
			raw, bok := tr_bytes(r)
			if !bok { return {}, fault_at(base_at, .Bad_Thrift) }
			legacy_max = raw
			has_lmax = true
		case 2:
			if ft != CT_BINARY { return {}, fault_at(base_at, .Bad_Thrift) }
			raw, bok := tr_bytes(r)
			if !bok { return {}, fault_at(base_at, .Bad_Thrift) }
			legacy_min = raw
			has_lmin = true
		case 3:
			if ft != CT_I64 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i64(r)
			if !vok { return {}, fault_at(base_at, .Bad_Thrift) }
			st.null_count = v
			st.has_null_count = true
		case 4:
			if ft != CT_I64 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i64(r)
			if !vok { return {}, fault_at(base_at, .Bad_Thrift) }
			st.distinct_count = v
			st.has_distinct = true
		case 5:
			if ft != CT_BINARY { return {}, fault_at(base_at, .Bad_Thrift) }
			raw, bok := tr_bytes(r)
			if !bok { return {}, fault_at(base_at, .Bad_Thrift) }
			charge_thrift_mem(mem_used, u64(len(raw)), budget, base_at) or_return
			cp, aerr := clone_bytes(raw, a)
			if aerr != nil { return {}, aerr }
			delete(st.max_value, a)
			st.max_value = cp
			st.has_max = true
		case 6:
			if ft != CT_BINARY { return {}, fault_at(base_at, .Bad_Thrift) }
			raw, bok := tr_bytes(r)
			if !bok { return {}, fault_at(base_at, .Bad_Thrift) }
			charge_thrift_mem(mem_used, u64(len(raw)), budget, base_at) or_return
			cp, aerr := clone_bytes(raw, a)
			if aerr != nil { return {}, aerr }
			delete(st.min_value, a)
			st.min_value = cp
			st.has_min = true
		case:
			if !tr_skip(r, ft) { return {}, fault_at(base_at, .Bad_Thrift) }
		}
	}
	if !st.has_min && has_lmin {
		charge_thrift_mem(mem_used, u64(len(legacy_min)), budget, base_at) or_return
		cp, aerr := clone_bytes(legacy_min, a)
		if aerr != nil { return {}, aerr }
		st.min_value = cp
		st.has_min = true
		st.is_legacy = true
	}
	if !st.has_max && has_lmax {
		charge_thrift_mem(mem_used, u64(len(legacy_max)), budget, base_at) or_return
		cp, aerr := clone_bytes(legacy_max, a)
		if aerr != nil { return {}, aerr }
		st.max_value = cp
		st.has_max = true
		st.is_legacy = true
	}
	return st, nil
}

@(private, require_results)
clone_bytes :: proc(b: []u8, a: runtime.Allocator) -> (out: []u8, err: runtime.Allocator_Error) {
	if len(b) == 0 {
		return nil, nil
	}
	out = make([]u8, len(b), a) or_return
	copy(out, b)
	return out, nil
}

@(private, require_results)
decode_page_header :: proc(buf: []u8, at: u64) -> (ph: Page_Header, consumed: int, err: tape.Error) {
	r := Thrift_Reader{buf = buf}
	last := i16(0)
	for {
		fid, ft, ok := tr_field_header(&r, &last)
		if !ok { return {}, 0, fault_at(at, .Bad_Page) }
		if ft == CT_STOP { break }
		switch fid {
		case 1:
			if ft != CT_I32 { return {}, 0, fault_at(at, .Bad_Page) }
			v, vok := tr_i32(&r)
			if !vok { return {}, 0, fault_at(at, .Bad_Page) }
			ph.type = Page_Type(v)
		case 2:
			if ft != CT_I32 { return {}, 0, fault_at(at, .Bad_Page) }
			v, vok := tr_i32(&r)
			if !vok || v < 0 { return {}, 0, fault_at(at, .Bad_Page) }
			ph.uncompressed_page_size = v
		case 3:
			if ft != CT_I32 { return {}, 0, fault_at(at, .Bad_Page) }
			v, vok := tr_i32(&r)
			if !vok || v < 0 { return {}, 0, fault_at(at, .Bad_Page) }
			ph.compressed_page_size = v
		case 4:
			if ft != CT_I32 { return {}, 0, fault_at(at, .Bad_Page) }
			v, vok := tr_i32(&r)
			if !vok { return {}, 0, fault_at(at, .Bad_Page) }
			ph.crc = v
			ph.has_crc = true
		case 5:
			if ft != CT_STRUCT { return {}, 0, fault_at(at, .Bad_Page) }
			ph.data_v1 = decode_data_page_header_v1(&r, at) or_return
			ph.has_data_v1 = true
		case 7:
			if ft != CT_STRUCT { return {}, 0, fault_at(at, .Bad_Page) }
			ph.dict = decode_dict_page_header(&r, at) or_return
			ph.has_dict = true
		case 8:
			if ft != CT_STRUCT { return {}, 0, fault_at(at, .Bad_Page) }
			ph.data_v2 = decode_data_page_header_v2(&r, at) or_return
			ph.has_data_v2 = true
		case:
			if !tr_skip(&r, ft) { return {}, 0, fault_at(at, .Bad_Page) }
		}
	}
	return ph, r.pos, nil
}

@(private, require_results)
decode_data_page_header_v1 :: proc(r: ^Thrift_Reader, at: u64) -> (h: Data_Page_Header, err: tape.Error) {
	last := i16(0)
	for {
		fid, ft, ok := tr_field_header(r, &last)
		if !ok { return {}, fault_at(at, .Bad_Page) }
		if ft == CT_STOP { break }
		switch fid {
		case 1:
			if ft != CT_I32 { return {}, fault_at(at, .Bad_Page) }
			v, vok := tr_i32(r)
			if !vok || v < 0 { return {}, fault_at(at, .Bad_Page) }
			h.num_values = v
		case 2:
			if ft != CT_I32 { return {}, fault_at(at, .Bad_Page) }
			v, vok := tr_i32(r)
			if !vok { return {}, fault_at(at, .Bad_Page) }
			h.encoding = Encoding(v)
		case 3:
			if ft != CT_I32 { return {}, fault_at(at, .Bad_Page) }
			v, vok := tr_i32(r)
			if !vok { return {}, fault_at(at, .Bad_Page) }
			h.definition_level_encoding = Encoding(v)
		case 4:
			if ft != CT_I32 { return {}, fault_at(at, .Bad_Page) }
			v, vok := tr_i32(r)
			if !vok { return {}, fault_at(at, .Bad_Page) }
			h.repetition_level_encoding = Encoding(v)
		case:
			if !tr_skip(r, ft) { return {}, fault_at(at, .Bad_Page) }
		}
	}
	return h, nil
}

@(private, require_results)
decode_dict_page_header :: proc(r: ^Thrift_Reader, at: u64) -> (h: Dictionary_Page_Header, err: tape.Error) {
	last := i16(0)
	for {
		fid, ft, ok := tr_field_header(r, &last)
		if !ok { return {}, fault_at(at, .Bad_Page) }
		if ft == CT_STOP { break }
		switch fid {
		case 1:
			if ft != CT_I32 { return {}, fault_at(at, .Bad_Page) }
			v, vok := tr_i32(r)
			if !vok || v < 0 { return {}, fault_at(at, .Bad_Page) }
			h.num_values = v
		case 2:
			if ft != CT_I32 { return {}, fault_at(at, .Bad_Page) }
			v, vok := tr_i32(r)
			if !vok { return {}, fault_at(at, .Bad_Page) }
			h.encoding = Encoding(v)
		case 3:
			if ft != CT_BOOL_TRUE && ft != CT_BOOL_FALSE { return {}, fault_at(at, .Bad_Page) }
			h.is_sorted = ft == CT_BOOL_TRUE
		case:
			if !tr_skip(r, ft) { return {}, fault_at(at, .Bad_Page) }
		}
	}
	return h, nil
}

@(private, require_results)
decode_data_page_header_v2 :: proc(r: ^Thrift_Reader, at: u64) -> (h: Data_Page_Header_V2, err: tape.Error) {
	h.is_compressed = true // per parquet.thrift spec default
	last := i16(0)
	for {
		fid, ft, ok := tr_field_header(r, &last)
		if !ok { return {}, fault_at(at, .Bad_Page) }
		if ft == CT_STOP { break }
		switch fid {
		case 1:
			if ft != CT_I32 { return {}, fault_at(at, .Bad_Page) }
			v, vok := tr_i32(r)
			if !vok || v < 0 { return {}, fault_at(at, .Bad_Page) }
			h.num_values = v
		case 2:
			if ft != CT_I32 { return {}, fault_at(at, .Bad_Page) }
			v, vok := tr_i32(r)
			if !vok || v < 0 { return {}, fault_at(at, .Bad_Page) }
			h.num_nulls = v
		case 3:
			if ft != CT_I32 { return {}, fault_at(at, .Bad_Page) }
			v, vok := tr_i32(r)
			if !vok || v < 0 { return {}, fault_at(at, .Bad_Page) }
			h.num_rows = v
		case 4:
			if ft != CT_I32 { return {}, fault_at(at, .Bad_Page) }
			v, vok := tr_i32(r)
			if !vok { return {}, fault_at(at, .Bad_Page) }
			h.encoding = Encoding(v)
		case 5:
			if ft != CT_I32 { return {}, fault_at(at, .Bad_Page) }
			v, vok := tr_i32(r)
			if !vok || v < 0 { return {}, fault_at(at, .Bad_Page) }
			h.definition_levels_byte_length = v
		case 6:
			if ft != CT_I32 { return {}, fault_at(at, .Bad_Page) }
			v, vok := tr_i32(r)
			if !vok || v < 0 { return {}, fault_at(at, .Bad_Page) }
			h.repetition_levels_byte_length = v
		case 7:
			if ft != CT_BOOL_TRUE && ft != CT_BOOL_FALSE { return {}, fault_at(at, .Bad_Page) }
			h.is_compressed = ft == CT_BOOL_TRUE
		case:
			if !tr_skip(r, ft) { return {}, fault_at(at, .Bad_Page) }
		}
	}
	return h, nil
}

// ============================================================================
// Thrift Compact Protocol Writer
// ============================================================================

@(private)
Thrift_Writer :: struct {
	buf: [dynamic]u8,
	err: runtime.Allocator_Error,
}

@(private)
tw_init :: proc(w: ^Thrift_Writer, a: runtime.Allocator) {
	w^ = {}
	w.buf.allocator = a
}

@(private)
tw_reset :: proc "contextless" (w: ^Thrift_Writer) {
	clear(&w.buf)
	w.err = nil
}

@(private)
tw_destroy :: proc(w: ^Thrift_Writer) {
	delete(w.buf)
	w^ = {}
}

@(private)
tw_byte :: proc(w: ^Thrift_Writer, b: u8) {
	if w.err != nil { return }
	if _, err := append(&w.buf, b); err != nil {
		w.err = err
	}
}

@(private)
tw_uvarint :: proc(w: ^Thrift_Writer, v: u64) {
	u := v
	for {
		b := u8(u & 0x7F)
		u >>= 7
		if u != 0 {
			tw_byte(w, b | 0x80)
		} else {
			tw_byte(w, b)
			return
		}
	}
}

@(private)
tw_zigzag_i32 :: proc(w: ^Thrift_Writer, v: i32) {
	u := u32(v << 1) ~ u32(v >> 31)
	tw_uvarint(w, u64(u))
}

@(private)
tw_zigzag_i64 :: proc(w: ^Thrift_Writer, v: i64) {
	u := u64(v << 1) ~ u64(v >> 63)
	tw_uvarint(w, u)
}

@(private)
tw_field_header :: proc(w: ^Thrift_Writer, last_id: ^i16, field_id: i16, ftype: u8) {
	delta := field_id - last_id^
	if delta > 0 && delta <= 15 {
		tw_byte(w, (u8(delta) << 4) | (ftype & 0x0F))
	} else {
		tw_byte(w, ftype & 0x0F)
		tw_zigzag_i32(w, i32(field_id))
	}
	last_id^ = field_id
}

@(private)
tw_stop :: proc(w: ^Thrift_Writer) {
	tw_byte(w, CT_STOP)
}

@(private)
tw_field_bool :: proc(w: ^Thrift_Writer, last_id: ^i16, fid: i16, v: bool) {
	tw_field_header(w, last_id, fid, CT_BOOL_TRUE if v else CT_BOOL_FALSE)
}

@(private)
tw_field_byte :: proc(w: ^Thrift_Writer, last_id: ^i16, fid: i16, v: i8) {
	tw_field_header(w, last_id, fid, CT_BYTE)
	tw_byte(w, u8(v))
}

@(private)
tw_field_i32 :: proc(w: ^Thrift_Writer, last_id: ^i16, fid: i16, v: i32) {
	tw_field_header(w, last_id, fid, CT_I32)
	tw_zigzag_i32(w, v)
}

@(private)
tw_field_i64 :: proc(w: ^Thrift_Writer, last_id: ^i16, fid: i16, v: i64) {
	tw_field_header(w, last_id, fid, CT_I64)
	tw_zigzag_i64(w, v)
}

@(private)
tw_bytes :: proc(w: ^Thrift_Writer, b: []u8) {
	tw_uvarint(w, u64(len(b)))
	if w.err != nil || len(b) == 0 { return }
	if _, err := append(&w.buf, ..b); err != nil {
		w.err = err
	}
}

@(private)
tw_field_bytes :: proc(w: ^Thrift_Writer, last_id: ^i16, fid: i16, b: []u8) {
	tw_field_header(w, last_id, fid, CT_BINARY)
	tw_bytes(w, b)
}

@(private)
tw_field_string :: proc(w: ^Thrift_Writer, last_id: ^i16, fid: i16, s: string) {
	tw_field_bytes(w, last_id, fid, transmute([]u8)s)
}

@(private)
tw_list_header :: proc(w: ^Thrift_Writer, elem_type: u8, count: int) {
	if count < 15 {
		tw_byte(w, (u8(count) << 4) | (elem_type & 0x0F))
	} else {
		tw_byte(w, 0xF0 | (elem_type & 0x0F))
		tw_uvarint(w, u64(count))
	}
}

@(private)
encode_page_header :: proc(w: ^Thrift_Writer, ph: ^Page_Header) {
	last := i16(0)
	tw_field_i32(w, &last, 1, i32(ph.type))
	tw_field_i32(w, &last, 2, ph.uncompressed_page_size)
	tw_field_i32(w, &last, 3, ph.compressed_page_size)
	if ph.has_crc {
		tw_field_i32(w, &last, 4, ph.crc)
	}
	if ph.has_data_v1 {
		tw_field_header(w, &last, 5, CT_STRUCT)
		dl := i16(0)
		tw_field_i32(w, &dl, 1, ph.data_v1.num_values)
		tw_field_i32(w, &dl, 2, i32(ph.data_v1.encoding))
		tw_field_i32(w, &dl, 3, i32(ph.data_v1.definition_level_encoding))
		tw_field_i32(w, &dl, 4, i32(ph.data_v1.repetition_level_encoding))
		tw_stop(w)
	}
	if ph.has_dict {
		tw_field_header(w, &last, 7, CT_STRUCT)
		dl := i16(0)
		tw_field_i32(w, &dl, 1, ph.dict.num_values)
		tw_field_i32(w, &dl, 2, i32(ph.dict.encoding))
		if ph.dict.is_sorted {
			tw_field_bool(w, &dl, 3, true)
		}
		tw_stop(w)
	}
	tw_stop(w)
}

@(private)
encode_file_meta_data :: proc(w: ^Thrift_Writer, m: ^File_Meta_Data) {
	last := i16(0)
	tw_field_i32(w, &last, 1, m.version)

	// 2: schema
	tw_field_header(w, &last, 2, CT_LIST)
	tw_list_header(w, CT_STRUCT, len(m.schema))
	for &se in m.schema {
		encode_schema_element(w, &se)
	}

	// 3: num_rows
	tw_field_i64(w, &last, 3, m.num_rows)

	// 4: row_groups
	tw_field_header(w, &last, 4, CT_LIST)
	tw_list_header(w, CT_STRUCT, len(m.row_groups))
	for &rg in m.row_groups {
		encode_row_group(w, &rg)
	}

	// 6: created_by
	if len(m.created_by) > 0 {
		tw_field_string(w, &last, 6, m.created_by)
	}
	tw_stop(w)
}

@(private)
encode_schema_element :: proc(w: ^Thrift_Writer, se: ^Schema_Element) {
	last := i16(0)
	if se.has_type {
		tw_field_i32(w, &last, 1, i32(se.phys_type))
	}
	if se.type_length > 0 {
		tw_field_i32(w, &last, 2, se.type_length)
	}
	if se.repetition != .None {
		tw_field_i32(w, &last, 3, i32(se.repetition))
	}
	tw_field_string(w, &last, 4, se.name)
	if se.has_children {
		tw_field_i32(w, &last, 5, se.num_children)
	}
	if se.converted != .None {
		tw_field_i32(w, &last, 6, i32(se.converted))
	}
	if se.scale != 0 {
		tw_field_i32(w, &last, 7, se.scale)
	}
	if se.precision != 0 {
		tw_field_i32(w, &last, 8, se.precision)
	}
	if se.has_field_id {
		tw_field_i32(w, &last, 9, se.field_id)
	}
	if se.logical.kind != .None {
		tw_field_header(w, &last, 10, CT_STRUCT)
		encode_logical_type(w, &se.logical)
	}
	tw_stop(w)
}

@(private)
encode_logical_type :: proc(w: ^Thrift_Writer, lt: ^Logical_Type) {
	last := i16(0)
	#partial switch lt.kind {
	case .String:
		tw_field_header(w, &last, 1, CT_STRUCT)
		tw_stop(w)
	case .Map:
		tw_field_header(w, &last, 2, CT_STRUCT)
		tw_stop(w)
	case .List:
		tw_field_header(w, &last, 3, CT_STRUCT)
		tw_stop(w)
	case .Decimal:
		tw_field_header(w, &last, 5, CT_STRUCT)
		dl := i16(0)
		tw_field_i32(w, &dl, 1, lt.scale)
		tw_field_i32(w, &dl, 2, lt.precision)
		tw_stop(w)
	case .Date:
		tw_field_header(w, &last, 6, CT_STRUCT)
		tw_stop(w)
	case .Time, .Timestamp:
		tw_field_header(w, &last, 7 if lt.kind == .Time else 8, CT_STRUCT)
		tl := i16(0)
		tw_field_bool(w, &tl, 1, lt.is_utc)
		tw_field_header(w, &tl, 2, CT_STRUCT)
		ul := i16(0)
		unit_fid := i16(1)
		switch lt.time_unit {
		case .Millis: unit_fid = 1
		case .Micros: unit_fid = 2
		case .Nanos:  unit_fid = 3
		}
		tw_field_header(w, &ul, unit_fid, CT_STRUCT)
		tw_stop(w)
		tw_stop(w)
		tw_stop(w)
	case .Integer:
		tw_field_header(w, &last, 10, CT_STRUCT)
		il := i16(0)
		tw_field_byte(w, &il, 1, lt.bit_width)
		tw_field_bool(w, &il, 2, lt.is_signed)
		tw_stop(w)
	case .Null:
		tw_field_header(w, &last, 11, CT_STRUCT)
		tw_stop(w)
	case .Uuid:
		tw_field_header(w, &last, 14, CT_STRUCT)
		tw_stop(w)
	}
	tw_stop(w)
}

@(private)
encode_row_group :: proc(w: ^Thrift_Writer, rg: ^Row_Group) {
	last := i16(0)
	tw_field_header(w, &last, 1, CT_LIST)
	tw_list_header(w, CT_STRUCT, len(rg.columns))
	for &cc in rg.columns {
		encode_column_chunk(w, &cc)
	}
	tw_field_i64(w, &last, 2, rg.total_byte_size)
	tw_field_i64(w, &last, 3, rg.num_rows)
	if rg.file_offset > 0 {
		tw_field_i64(w, &last, 5, rg.file_offset)
	}
	if rg.total_compressed_size > 0 {
		tw_field_i64(w, &last, 6, rg.total_compressed_size)
	}
	tw_stop(w)
}

@(private)
encode_column_chunk :: proc(w: ^Thrift_Writer, cc: ^Column_Chunk) {
	last := i16(0)
	if len(cc.file_path) > 0 {
		tw_field_string(w, &last, 1, cc.file_path)
	}
	tw_field_i64(w, &last, 2, cc.file_offset)
	if cc.has_meta {
		tw_field_header(w, &last, 3, CT_STRUCT)
		encode_column_meta_data(w, &cc.meta_data)
	}
	tw_stop(w)
}

@(private)
encode_column_meta_data :: proc(w: ^Thrift_Writer, cm: ^Column_Meta_Data) {
	last := i16(0)
	tw_field_i32(w, &last, 1, i32(cm.phys_type))

	tw_field_header(w, &last, 2, CT_LIST)
	tw_list_header(w, CT_I32, len(cm.encodings))
	for e in cm.encodings {
		tw_zigzag_i32(w, i32(e))
	}

	tw_field_header(w, &last, 3, CT_LIST)
	tw_list_header(w, CT_BINARY, len(cm.path_in_schema))
	for p in cm.path_in_schema {
		tw_bytes(w, transmute([]u8)p)
	}

	tw_field_i32(w, &last, 4, i32(cm.codec))
	tw_field_i64(w, &last, 5, cm.num_values)
	tw_field_i64(w, &last, 6, cm.total_uncompressed_size)
	tw_field_i64(w, &last, 7, cm.total_compressed_size)
	tw_field_i64(w, &last, 9, cm.data_page_offset)
	if cm.has_index_page {
		tw_field_i64(w, &last, 10, cm.index_page_offset)
	}
	if cm.has_dictionary_page {
		tw_field_i64(w, &last, 11, cm.dictionary_page_offset)
	}
	if cm.has_statistics {
		tw_field_header(w, &last, 12, CT_STRUCT)
		encode_statistics(w, &cm.statistics)
	}
	tw_stop(w)
}

@(private)
encode_statistics :: proc(w: ^Thrift_Writer, st: ^Statistics) {
	last := i16(0)
	if st.has_null_count {
		tw_field_i64(w, &last, 3, st.null_count)
	}
	if st.has_distinct {
		tw_field_i64(w, &last, 4, st.distinct_count)
	}
	if st.has_max {
		tw_field_bytes(w, &last, 5, st.max_value)
	}
	if st.has_min {
		tw_field_bytes(w, &last, 6, st.min_value)
	}
	tw_stop(w)
}
