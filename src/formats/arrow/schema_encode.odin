package arrow

import "base:runtime"

// Flatbuffers encoding for Apache Arrow IPC Schema, RecordBatch Message, and File Footer.

@(private = "file", require_results)
encode_field :: proc(b: ^Fb_Builder, f: ^Field, allocator: runtime.Allocator) -> Fb_Offset {
	name_off := fbb_create_string(b, f.name)

	// Encode children first (always emit a non-null vector per Arrow FlatBuffers / pyarrow expectations).
	children_off: Fb_Offset
	if len(f.children) > 0 {
		child_offs, aerr := alloc_slice(Fb_Offset, len(f.children), allocator)
		if aerr != nil {
			b.err = aerr
			return 0
		}
		defer delete(child_offs, allocator)
		for &c, i in f.children {
			child_offs[i] = encode_field(b, &c, allocator)
		}
		children_off = fbb_create_offset_vector(b, child_offs)
	} else {
		children_off = fbb_create_offset_vector(b, nil)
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

@(private = "file", require_results)
encode_schema :: proc(b: ^Fb_Builder, s: ^Schema, allocator: runtime.Allocator) -> Fb_Offset {
	fields_off: Fb_Offset
	if len(s.fields) > 0 {
		offs, aerr := alloc_slice(Fb_Offset, len(s.fields), allocator)
		if aerr != nil {
			b.err = aerr
			return 0
		}
		defer delete(offs, allocator)
		for &f, i in s.fields {
			offs[i] = encode_field(b, &f, allocator)
		}
		fields_off = fbb_create_offset_vector(b, offs)
	} else {
		fields_off = fbb_create_offset_vector(b, nil)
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
		// codec = 0 (LZ4_FRAME, default 0), method = 0 (BUFFER, default 0): empty table marks LZ4_FRAME present.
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

	// Empty `dictionaries` vector of 24-byte `Block` structs (always present per Arrow C++ / pyarrow).
	fbb_prep(b, 8, 0)
	fbb_put_u32(b, 0)
	dicts_off := fbb_offset(b)

	schema_off := encode_schema(b, s, allocator)

	fbb_start_table(b, 5)
	fbb_slot_i16(b, 0, METADATA_VERSION_V5, 0)
	fbb_slot_offset(b, 1, schema_off)
	fbb_slot_offset(b, 2, dicts_off)
	fbb_slot_offset(b, 3, blocks_off)
	footer_off := fbb_end_table(b)
	fbb_finish(b, footer_off)
	return b.err
}
