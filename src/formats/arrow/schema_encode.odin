package arrow

import "base:runtime"
import "stury:lib/core/tape"

// Flatbuffers encoding for Apache Arrow IPC Schema, RecordBatch Message, and File Footer.

@(private = "file", require_results)
encode_field_vector :: proc(b: ^Fb_Builder, fields: []Field, allocator: runtime.Allocator) -> Fb_Offset {
	if len(fields) == 0 {
		return fbb_create_offset_vector(b, nil)
	}
	offs, aerr := tape.alloc_slice(Fb_Offset, len(fields), allocator)
	if aerr != nil {
		b.err = aerr
		return 0
	}
	defer delete(offs, allocator)
	for &f, i in fields {
		offs[i] = encode_field(b, &f, allocator)
	}
	return fbb_create_offset_vector(b, offs)
}

@(private = "file", require_results)
encode_field :: proc(b: ^Fb_Builder, f: ^Field, allocator: runtime.Allocator) -> Fb_Offset {
	name_off := fbb_create_string(b, f.name)

	// Always emit a non-null children vector per Arrow FlatBuffers / pyarrow expectations.
	children_off := encode_field_vector(b, f.children, allocator)

	// Encode concrete type table.
	type_off: Fb_Offset
	#partial switch f.kind {
	case .Int:
		fbb_start_table(b, 2)
		fbb_slot(b, 0, f.bit_width)
		fbb_slot(b, 1, f.is_signed)
		type_off = fbb_end_table(b)
	case .Floating_Point:
		fbb_start_table(b, 1)
		fbb_slot(b, 0, i16(f.precision))
		type_off = fbb_end_table(b)
	case .Decimal:
		fbb_start_table(b, 3)
		fbb_slot(b, 0, f.dec_prec)
		fbb_slot(b, 1, f.dec_scale)
		fbb_slot(b, 2, f.bit_width, i32(128))
		type_off = fbb_end_table(b)
	case .Date:
		fbb_start_table(b, 1)
		fbb_slot(b, 0, i16(f.date_unit), i16(1))
		type_off = fbb_end_table(b)
	case .Time:
		fbb_start_table(b, 2)
		fbb_slot(b, 0, i16(f.time_unit), i16(1))
		fbb_slot(b, 1, f.bit_width, i32(32))
		type_off = fbb_end_table(b)
	case .Timestamp:
		tz_off := fbb_create_string(b, f.timezone) if len(f.timezone) > 0 else Fb_Offset(0)
		fbb_start_table(b, 2)
		fbb_slot(b, 0, i16(f.time_unit))
		fbb_slot_offset(b, 1, tz_off)
		type_off = fbb_end_table(b)
	case .Fixed_Size_Bin, .Fixed_Size_List:
		fbb_start_table(b, 1)
		fbb_slot(b, 0, f.bit_width)
		type_off = fbb_end_table(b)
	case:
		// Null, Bool, Utf8, Binary, List, Large_List, Struct, Map, Large_Utf8, Large_Binary: empty table
		fbb_start_table(b, 0)
		type_off = fbb_end_table(b)
	}

	fbb_start_table(b, 7)
	fbb_slot_offset(b, 0, name_off)
	fbb_slot(b, 1, f.nullable)
	fbb_slot(b, 2, u8(f.kind))
	fbb_slot_offset(b, 3, type_off)
	fbb_slot_offset(b, 5, children_off)
	return fbb_end_table(b)
}

@(private = "file", require_results)
encode_schema :: proc(b: ^Fb_Builder, s: ^Schema, allocator: runtime.Allocator) -> Fb_Offset {
	fields_off := encode_field_vector(b, s.fields, allocator)
	fbb_start_table(b, 4)
	fbb_slot(b, 0, i16(1) if s.big_endian else i16(0))
	fbb_slot_offset(b, 1, fields_off)
	return fbb_end_table(b)
}

@(private, require_results)
encode_schema_message :: proc(b: ^Fb_Builder, s: ^Schema, allocator: runtime.Allocator) -> runtime.Allocator_Error {
	schema_off := encode_schema(b, s, allocator)
	fbb_start_table(b, 5)
	fbb_slot(b, 0, i16(METADATA_VERSION_V5))
	fbb_slot(b, 1, u8(Message_Header.Schema))
	fbb_slot_offset(b, 2, schema_off)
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
	if len(buffers) > MAX_FB_BYTES / 16 {
		b.err = .Out_Of_Memory
		return b.err
	}
	fbb_prep(b, 8, len(buffers) * 16)
	if b.err != nil { return b.err }
	for i := len(buffers) - 1; i >= 0; i -= 1 {
		fbb_put(b, buffers[i].length)
		fbb_put(b, buffers[i].offset)
	}
	fbb_put(b, u32(len(buffers)))
	bufs_off := fbb_offset(b)

	// Vector of `FieldNode` structs (each 16 bytes: length i64, null_count i64).
	if len(nodes) > MAX_FB_BYTES / 16 {
		b.err = .Out_Of_Memory
		return b.err
	}
	fbb_prep(b, 8, len(nodes) * 16)
	if b.err != nil { return b.err }
	for i := len(nodes) - 1; i >= 0; i -= 1 {
		fbb_put(b, nodes[i].null_count)
		fbb_put(b, nodes[i].length)
	}
	fbb_put(b, u32(len(nodes)))
	nodes_off := fbb_offset(b)

	comp_off: Fb_Offset
	if compression != .None {
		fbb_start_table(b, 2)
		if compression == .Zstd {
			fbb_slot(b, 0, i8(1)) // codec = 1 (ZSTD); LZ4_Frame uses default codec = 0, method = 0 (BUFFER)
		}
		comp_off = fbb_end_table(b)
	}

	fbb_start_table(b, 4)
	fbb_slot(b, 0, length)
	fbb_slot_offset(b, 1, nodes_off)
	fbb_slot_offset(b, 2, bufs_off)
	fbb_slot_offset(b, 3, comp_off)
	rb_off := fbb_end_table(b)

	fbb_start_table(b, 5)
	fbb_slot(b, 0, i16(METADATA_VERSION_V5))
	fbb_slot(b, 1, u8(Message_Header.Record_Batch))
	fbb_slot_offset(b, 2, rb_off)
	fbb_slot(b, 3, body_length)
	msg_off := fbb_end_table(b)
	fbb_finish(b, msg_off)
	return b.err
}

@(private, require_results)
encode_footer :: proc(b: ^Fb_Builder, s: ^Schema, blocks: []Block_Desc, allocator: runtime.Allocator) -> runtime.Allocator_Error {
	// Vector of `Block` structs (each 24 bytes: offset i64, metaDataLength i32, pad i32, bodyLength i64).
	if len(blocks) > MAX_FB_BYTES / 24 {
		b.err = .Out_Of_Memory
		return b.err
	}
	fbb_prep(b, 8, len(blocks) * 24)
	if b.err != nil { return b.err }
	for i := len(blocks) - 1; i >= 0; i -= 1 {
		fbb_put(b, blocks[i].body_length)
		fbb_put(b, i32(0)) // struct alignment padding
		fbb_put(b, blocks[i].meta_length)
		fbb_put(b, blocks[i].offset)
	}
	fbb_put(b, u32(len(blocks)))
	blocks_off := fbb_offset(b)

	// Empty `dictionaries` vector of 24-byte `Block` structs (always present per Arrow C++ / pyarrow).
	fbb_prep(b, 8, 0)
	fbb_put(b, u32(0))
	dicts_off := fbb_offset(b)

	schema_off := encode_schema(b, s, allocator)

	fbb_start_table(b, 5)
	fbb_slot(b, 0, i16(METADATA_VERSION_V5))
	fbb_slot_offset(b, 1, schema_off)
	fbb_slot_offset(b, 2, dicts_off)
	fbb_slot_offset(b, 3, blocks_off)
	footer_off := fbb_end_table(b)
	fbb_finish(b, footer_off)
	return b.err
}
