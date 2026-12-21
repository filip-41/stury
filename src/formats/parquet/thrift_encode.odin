package parquet

import "base:runtime"
import "stury:lib/base/kernel"

// Thrift Compact Protocol writer for Parquet page headers and `FileMetaData` footers.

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

@(private = "file")
tw_byte :: proc(w: ^Thrift_Writer, b: u8) {
	if w.err != nil { return }
	if _, err := append(&w.buf, b); err != nil {
		w.err = err
	}
}

@(private = "file")
tw_uvarint :: proc(w: ^Thrift_Writer, v: u64) {
	if w.err != nil { return }
	tmp: [10]u8 = ---
	n := kernel.write_uvarint_raw(&tmp[0], v)
	if _, err := append(&w.buf, ..tmp[:n]); err != nil {
		w.err = err
	}
}

@(private = "file")
tw_zigzag_i32 :: proc(w: ^Thrift_Writer, v: i32) {
	u := u32(v << 1) ~ u32(v >> 31)
	tw_uvarint(w, u64(u))
}

@(private = "file")
tw_zigzag_i64 :: proc(w: ^Thrift_Writer, v: i64) {
	u := u64(v << 1) ~ u64(v >> 63)
	tw_uvarint(w, u)
}

@(private = "file")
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

@(private = "file")
tw_stop :: proc(w: ^Thrift_Writer) {
	tw_byte(w, CT_STOP)
}

@(private = "file")
tw_field_bool :: proc(w: ^Thrift_Writer, last_id: ^i16, fid: i16, v: bool) {
	tw_field_header(w, last_id, fid, CT_BOOL_TRUE if v else CT_BOOL_FALSE)
}

@(private = "file")
tw_field_byte :: proc(w: ^Thrift_Writer, last_id: ^i16, fid: i16, v: i8) {
	tw_field_header(w, last_id, fid, CT_BYTE)
	tw_byte(w, u8(v))
}

@(private = "file")
tw_field_i32 :: proc(w: ^Thrift_Writer, last_id: ^i16, fid: i16, v: i32) {
	tw_field_header(w, last_id, fid, CT_I32)
	tw_zigzag_i32(w, v)
}

@(private = "file")
tw_field_i64 :: proc(w: ^Thrift_Writer, last_id: ^i16, fid: i16, v: i64) {
	tw_field_header(w, last_id, fid, CT_I64)
	tw_zigzag_i64(w, v)
}

@(private = "file")
tw_bytes :: proc(w: ^Thrift_Writer, b: []u8) {
	tw_uvarint(w, u64(len(b)))
	if w.err != nil || len(b) == 0 { return }
	if _, err := append(&w.buf, ..b); err != nil {
		w.err = err
	}
}

@(private = "file")
tw_field_bytes :: proc(w: ^Thrift_Writer, last_id: ^i16, fid: i16, b: []u8) {
	tw_field_header(w, last_id, fid, CT_BINARY)
	tw_bytes(w, b)
}

@(private = "file")
tw_field_string :: proc(w: ^Thrift_Writer, last_id: ^i16, fid: i16, s: string) {
	tw_field_bytes(w, last_id, fid, transmute([]u8)s)
}

@(private = "file")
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

	// 5: key_value_metadata
	if len(m.key_value_metadata) > 0 {
		tw_field_header(w, &last, 5, CT_LIST)
		tw_list_header(w, CT_STRUCT, len(m.key_value_metadata))
		for kv in m.key_value_metadata {
			kl := i16(0)
			tw_field_string(w, &kl, 1, kv.key)
			if len(kv.value) > 0 {
				tw_field_string(w, &kl, 2, kv.value)
			}
			tw_stop(w)
		}
	}

	// 6: created_by
	if len(m.created_by) > 0 {
		tw_field_string(w, &last, 6, m.created_by)
	}

	// 7: column_orders (one `TYPE_DEFINED_ORDER` per leaf column so readers honor `min_value`/`max_value` stats).
	leaf_count := 0
	for &se in m.schema {
		if se.has_type && !se.has_children {
			leaf_count += 1
		}
	}
	if leaf_count > 0 {
		tw_field_header(w, &last, 7, CT_LIST)
		tw_list_header(w, CT_STRUCT, leaf_count)
		for _ in 0 ..< leaf_count {
			co_last := i16(0)
			tw_field_header(w, &co_last, 1, CT_STRUCT) // 1: TypeDefinedOrder TYPE_ORDER
			tw_stop(w)
			tw_stop(w)
		}
	}
	tw_stop(w)
}

@(private = "file")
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

@(private = "file")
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
	case .Enum:
		tw_field_header(w, &last, 4, CT_STRUCT)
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
	case .Json:
		tw_field_header(w, &last, 12, CT_STRUCT)
		tw_stop(w)
	case .Bson:
		tw_field_header(w, &last, 13, CT_STRUCT)
		tw_stop(w)
	case .Uuid:
		tw_field_header(w, &last, 14, CT_STRUCT)
		tw_stop(w)
	}
	tw_stop(w)
}

@(private = "file")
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

@(private = "file")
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

@(private = "file")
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

@(private = "file")
encode_statistics :: proc(w: ^Thrift_Writer, st: ^Statistics) {
	last := i16(0)
	if st.legacy_minmax {
		if st.has_max {
			tw_field_bytes(w, &last, 1, st.max_value)
		}
		if st.has_min {
			tw_field_bytes(w, &last, 2, st.min_value)
		}
	}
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
	if st.has_max {
		tw_field_bool(w, &last, 7, true)
	}
	if st.has_min {
		tw_field_bool(w, &last, 8, true)
	}
	tw_stop(w)
}
