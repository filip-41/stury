package arrow

import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/core/tape"

// Apache Arrow IPC schema, field, and metadata types plus Flatbuffers schema decoding.

@(private)
MAGIC :: "ARROW1"
@(private)
FILE_HEADER_LEN :: 8 // "ARROW1\x00\x00"
@(private)
FILE_FOOTER_TAIL :: 10 // i32le footer_len + "ARROW1"
@(private)
CONTINUATION :: u32(0xFFFFFFFF)
@(private)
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

@(private)
Message_Header :: enum u8 {
	None             = 0,
	Schema           = 1,
	Dictionary_Batch = 2,
	Record_Batch     = 3,
}

// One field in an Arrow `Schema` (recursive for `List`, `Large_List`, `Fixed_Size_List`, `Struct`, and `Map`).
// `name_lo`, `name_n`, `name_owned`, `name_invalid_utf8`, and `timezone_owned` are decoder-internal metadata.
Field :: struct {
	name:              string,
	name_lo:           u64,  // decoder-internal: byte offset of `name` inside original IPC `src` (0 if synthetic)
	name_n:            u32,  // decoder-internal: byte length of `name`
	name_owned:        bool, // decoder-internal: true iff `name` was heap-allocated
	name_invalid_utf8: bool, // decoder-internal: true when invalid UTF-8 in `name` was tolerated under `--lax`
	timezone_owned:    bool, // decoder-internal: true iff `timezone` was heap-allocated
	nullable:          bool,
	kind:              Type_Kind,
	// Type-specific parameters:
	bit_width:         i32, // Int (8/16/32/64), Time (32/64), Decimal (128/256), Fixed_Size_Bin/List
	is_signed:         bool, // Int
	precision:         Float_Precision, // Floating_Point
	dec_prec:          i32, // Decimal
	dec_scale:         i32, // Decimal
	date_unit:         Date_Unit,
	time_unit:         Time_Unit,
	timezone:          string, // Timestamp
	children:          []Field, // List/Large_List/Fixed_Size_List (1 child), Struct (N children), or Map (1 entry struct)
}

Schema :: struct {
	fields:        []Field,
	big_endian:    bool,
	has_nested:    bool, // decoder-internal: true if any top-level column is List/Large_List/Fixed_Size_List/Struct/Map
	has_formatted: bool, // decoder-internal: true if any column needs slab formatting (Decimal/Date/Time/Timestamp)
	has_dates:     bool, // decoder-internal: true if any column carries Date/Time/Timestamp logical types
	allocator:     runtime.Allocator, // decoder-internal
}

// 16-byte Flatbuffers struct `org.apache.arrow.flatbuf.FieldNode`.
@(private)
Field_Node :: struct {
	length:     i64,
	null_count: i64,
}

// 16-byte Flatbuffers struct `org.apache.arrow.flatbuf.Buffer`.
@(private)
Buffer_Desc :: struct {
	offset: i64,
	length: i64,
}

// 24-byte Flatbuffers struct `org.apache.arrow.flatbuf.Block`.
@(private)
Block_Desc :: struct {
	offset:      i64,
	meta_length: i32,
	body_length: i64,
}
#assert(size_of(Block_Desc) == 24)

@(private)
Record_Batch_Meta :: struct {
	length:      i64,
	body_offset: u64, // byte offset of body in original IPC buffer
	body_length: u64,
	compression: Compression_Codec,
	nodes:       []Field_Node,
	buffers:     []Buffer_Desc,
}

@(private)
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
		if f.timezone_owned && len(f.timezone) > 0 {
			delete(f.timezone, a)
		}
		destroy_fields(f.children, a)
	}
	delete(fields, a)
}

@(private)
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
field_layout_counts_fast :: #force_inline proc "contextless" (f: ^Field) -> (nodes, buffers: int) {
	if len(f.children) == 0 {
		#partial switch f.kind {
		case .Null:
			return 1, 0
		case .Struct, .Fixed_Size_List:
			return 1, 1
		case .Utf8, .Binary, .Large_Utf8, .Large_Binary:
			return 1, 3
		case:
			return 1, 2
		}
	}
	return field_layout_counts(f)
}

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

@(private, require_results)
arrow_field_date_kind :: proc "contextless" (fld: ^Field) -> tape.Date_Kind {
	#partial switch fld.kind {
	case .Date:
		return .Local_Date
	case .Time:
		return .Local_Time
	case .Timestamp:
		return .Datetime if len(fld.timezone) > 0 else .Local_Datetime
	}
	return .None
}

@(private, require_results)
field_has_dates :: proc "contextless" (f: ^Field) -> bool {
	if arrow_field_date_kind(f) != .None {
		return true
	}
	for &c in f.children {
		if field_has_dates(&c) {
			return true
		}
	}
	return false
}

@(private = "file")
MAX_SCHEMA_FIELDS :: u64(65_536)

@(private)
set_schema_flags :: proc "contextless" (s: ^Schema, f: ^Field) {
	if f.kind == .List || f.kind == .Large_List || f.kind == .Struct || f.kind == .Map || f.kind == .Fixed_Size_List {
		s.has_nested = true
	}
	if field_needs_format(f) {
		s.has_formatted = true
		if !s.has_dates && field_has_dates(f) {
			s.has_dates = true
		}
	}
}

@(private, require_results)
decode_schema_table :: proc(
	st: Fb_Table,
	base_off: u64,
	max_depth: u64,
	budget: tape.Budget,
	mem_used: ^u64,
	allocator: runtime.Allocator,
	steps: ^u64 = nil,
) -> (out: Schema, err: tape.Error) {
	res := Schema{allocator = allocator}
	endian := fb_field_scalar(st, 0, i16(0), base_off) or_return
	res.big_endian = endian != 0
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
	tape.charge_meta_mem(mem_used, u64(count) * size_of(Field), budget, base_off) or_return
	fields, aerr := tape.alloc_slice(Field, int(count), allocator)
	if aerr != nil {
		return {}, aerr
	}
	res.fields = fields
	ok_ret := false
	defer if !ok_ret {
		destroy_schema(&res)
	}
	for i in 0 ..< count {
		if steps != nil {
			tape.step_charge(steps, budget.steps, 1, base_off) or_return
		}
		ft, ok := fb_vec_table(st.buf, data_pos, i)
		if !ok {
			return {}, fault_at(base_off, .Bad_Flatbuffer)
		}
		f, ferr := decode_field_table(ft, base_off, 2, max_depth, budget, &total_fields, mem_used, allocator, steps)
		if ferr != nil {
			return {}, ferr
		}
		set_schema_flags(&res, &f)
		res.fields[i] = f
	}
	ok_ret = true
	return res, nil
}

@(private = "file", require_results)
decode_field_table :: proc(
	ft: Fb_Table,
	base_off: u64,
	depth: u64,
	max_depth: u64,
	budget: tape.Budget,
	total_fields: ^u64,
	mem_used: ^u64,
	allocator: runtime.Allocator,
	steps: ^u64 = nil,
) -> (out: Field, err: tape.Error) {
	if steps != nil {
		tape.step_charge(steps, budget.steps, 1, base_off) or_return
	}
	eff_depth := min(max_depth, u64(64)) if max_depth > 0 else u64(64)
	if depth > eff_depth {
		return {}, tape.Exceeded{at = base_off, kind = .Depth}
	}
	f: Field
	ok_ret := false
	defer if !ok_ret {
		destroy_fields(f.children, allocator)
		if f.timezone_owned && len(f.timezone) > 0 {
			delete(f.timezone, allocator)
		}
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
	f.nullable = fb_field_scalar(ft, 1, false, base_off) or_return
	tk_u8 := fb_field_scalar(ft, 2, u8(0), base_off) or_return
	if tk_u8 == 0 || tk_u8 > u8(Type_Kind.Large_List) {
		return {}, fault_at(base_off, .Unsupported_Type)
	}
	tk := Type_Kind(tk_u8)
	if tk == .Interval || tk == .Union || tk == .Duration {
		return {}, fault_at(base_off, .Unsupported_Type)
	}
	f.kind = tk

	// Dictionary-encoded Arrow fields (slot 4) are rejected even if the dict table itself is malformed.
	if _, dict_st := fb_field_pos(ft, 4, 4); dict_st != .Absent {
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
			f.bit_width = fb_field_scalar(tt, 0, i32(0), base_off) or_return
			f.is_signed = fb_field_scalar(tt, 1, false, base_off) or_return
			if f.bit_width != 8 && f.bit_width != 16 && f.bit_width != 32 && f.bit_width != 64 {
				return {}, fault_at(base_off, .Unsupported_Type)
			}
		case .Floating_Point:
			prec := fb_field_scalar(tt, 0, i16(0), base_off) or_return
			if prec < 0 || prec > 2 {
				return {}, fault_at(base_off, .Unsupported_Type)
			}
			f.precision = Float_Precision(prec)
		case .Decimal:
			f.dec_prec = fb_field_scalar(tt, 0, i32(0), base_off) or_return
			f.dec_scale = fb_field_scalar(tt, 1, i32(0), base_off) or_return
			f.bit_width = fb_field_scalar(tt, 2, i32(128), base_off) or_return
			max_prec := i32(38) if f.bit_width == 128 else i32(76)
			if f.dec_prec <= 0 || f.dec_prec > max_prec || f.dec_scale < -76 || f.dec_scale > 76 || (f.bit_width != 128 && f.bit_width != 256) {
				return {}, fault_at(base_off, .Unsupported_Type)
			}
		case .Date:
			du := fb_field_scalar(tt, 0, i16(1), base_off) or_return
			if du < 0 || du > 1 {
				return {}, fault_at(base_off, .Unsupported_Type)
			}
			f.date_unit = Date_Unit(du)
		case .Time:
			tu := fb_field_scalar(tt, 0, i16(1), base_off) or_return
			f.bit_width = fb_field_scalar(tt, 1, i32(32), base_off) or_return
			want_w := i32(32) if (tu == 0 || tu == 1) else i32(64)
			if tu < 0 || tu > 3 || f.bit_width != want_w {
				return {}, fault_at(base_off, .Unsupported_Type)
			}
			f.time_unit = Time_Unit(tu)
		case .Timestamp:
			tu := fb_field_scalar(tt, 0, i16(0), base_off) or_return
			if tu < 0 || tu > 3 {
				return {}, fault_at(base_off, .Unsupported_Type)
			}
			f.time_unit = Time_Unit(tu)
			_, _, tz, tz_st := fb_field_string(tt, 1)
			if tz_st == .Corrupt {
				return {}, fault_at(base_off, .Bad_Flatbuffer)
			}
			if tz_st == .Present && len(tz) > 0 {
				f.timezone = tz
			}
		case .Fixed_Size_Bin, .Fixed_Size_List:
			f.bit_width = fb_field_scalar(tt, 0, i32(0), base_off) or_return
			if f.bit_width < 0 {
				return {}, fault_at(base_off, .Unsupported_Type)
			}
		}
	} else {
		#partial switch tk {
		case .Int, .Decimal, .Fixed_Size_Bin, .Fixed_Size_List:
			return {}, fault_at(base_off, .Unsupported_Type)
		}
	}

	cpos, ccount, children_st := fb_field_vector(ft, 5)
	if children_st == .Corrupt {
		return {}, fault_at(base_off, .Bad_Flatbuffer)
	}
	if children_st == .Present && ccount > 0 {
		if cpos > u64(len(ft.buf)) || u64(ccount) > (u64(len(ft.buf)) - cpos) / 4 {
			return {}, fault_at(base_off, .Bad_Flatbuffer)
		}
		if u64(ccount) > MAX_SCHEMA_FIELDS - total_fields^ || u64(ccount) > u64(max(int)) {
			return {}, tape.Exceeded{at = base_off, kind = .Memory}
		}
		total_fields^ += u64(ccount)
		tape.charge_meta_mem(mem_used, u64(ccount) * size_of(Field), budget, base_off) or_return
		children, aerr := tape.alloc_slice(Field, int(ccount), allocator)
		if aerr != nil {
			return {}, aerr
		}
		f.children = children
		for ci in 0 ..< ccount {
			ct, ok := fb_vec_table(ft.buf, cpos, ci)
			if !ok {
				return {}, fault_at(base_off, .Bad_Flatbuffer)
			}
			cf, cerr := decode_field_table(ct, base_off, depth + 1, max_depth, budget, total_fields, mem_used, allocator, steps)
			if cerr != nil {
				return {}, cerr
			}
			f.children[ci] = cf
		}
	}
	// Validate structural child counts (type metadata was checked above).
	bad_field := false
	#partial switch tk {
	case .Struct:
	case .List, .Large_List, .Fixed_Size_List:
		bad_field = len(f.children) != 1
	case .Map:
		bad_field = len(f.children) != 1 || f.children[0].kind != .Struct || len(f.children[0].children) != 2
	case:
		bad_field = len(f.children) != 0
	}
	if bad_field {
		return {}, fault_at(base_off, .Unsupported_Type)
	}
	ok_ret = true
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
		if len(f.timezone) > 0 && !kernel.utf8_valid(transmute([]u8)f.timezone) {
			if !lax_utf8 {
				return fault_at(f.name_lo, .Invalid_Utf8)
			}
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
map_is_string_keyed :: #force_inline proc "contextless" (f: ^Field) -> bool {
	return len(f.children) == 1 && f.children[0].kind == .Struct && len(f.children[0].children) == 2 &&
		(f.children[0].children[0].kind == .Utf8 || f.children[0].children[0].kind == .Large_Utf8)
}

@(private, require_results)
raw_field_names_equal :: proc "contextless" (a: ^Field, b_name: string, b_invalid_utf8: bool) -> bool {
	if !a.name_invalid_utf8 && !b_invalid_utf8 {
		return a.name == b_name
	}
	if u64(len(a.name)) > u64(max(u32)) || u64(len(b_name)) > u64(max(u32)) {
		return false
	}
	ta := tape.Token{lo = 0, n = u32(len(a.name)), kind = .String, spelling = field_key_spelling(a)}
	tb := tape.Token{lo = 0, n = u32(len(b_name)), kind = .String, spelling = (tape.SPELLING_DECODE | tape.SPELLING_LAX) if b_invalid_utf8 else 0}
	return tape.lax_same_text(transmute([]u8)a.name, ta, transmute([]u8)b_name, tb)
}

@(private, require_results)
field_name_equals :: proc "contextless" (fld: ^Field, name: string) -> bool {
	return raw_field_names_equal(fld, name, false)
}

@(private, require_results)
find_field_index :: proc "contextless" (fields: []Field, name: string, dups := tape.Duplicates.First) -> int {
	found := -1
	for &fld, ci in fields {
		if field_name_equals(&fld, name) {
			found = ci
			if dups == .First {
				break
			}
		}
	}
	return found
}

@(private)
set_doc_date_flags :: #force_inline proc "contextless" (flags: ^tape.Doc_Flags, present: ^tape.Facts, has_dates: bool) {
	if has_dates {
		flags^ += {.Dates}
		present^ += {.Tag}
	}
}
