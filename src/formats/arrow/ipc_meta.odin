package arrow

import "base:runtime"
import "stury:lib/core/tape"

// Apache Arrow IPC File & Stream framing, footer/message parsing, and RecordBatch layout validation.

// Parses an Arrow IPC File or Stream header/footer and batch descriptors without reading column buffers.
@(private, require_results)
parse_metadata :: proc(src: []u8, spec: Spec, allocator := context.allocator, max_depth := u64(0), budget := tape.Budget{}, mem_used_out: ^u64 = nil) -> (info: File_Info, err: tape.Error) {
	info.allocator = allocator
	switch spec {
	case .File:
		return parse_file_metadata(src, max_depth, budget, allocator, mem_used_out)
	case .Stream:
		return parse_stream_metadata(src, max_depth, budget, allocator, mem_used_out)
	}
	return {}, tape.Bad_Option{"spec"}
}

@(private = "file", require_results)
open_file_footer :: proc "contextless" (src: []u8) -> (ft: Fb_Table, footer_buf: []u8, footer_off: u64, err: tape.Error) {
	if len(src) < FILE_HEADER_LEN + FILE_FOOTER_TAIL {
		return {}, nil, 0, fault_at(0, .Bad_Magic)
	}
	if string(src[:6]) != MAGIC || src[6] != 0 || src[7] != 0 || string(src[len(src) - 6:]) != MAGIC {
		return {}, nil, 0, fault_at(0, .Bad_Magic)
	}
	footer_len_raw, ok := fb_i32(src, u64(len(src) - FILE_FOOTER_TAIL))
	if !ok || footer_len_raw <= 0 {
		return {}, nil, 0, fault_at(u64(len(src) - FILE_FOOTER_TAIL), .Bad_Footer)
	}
	footer_len := u64(footer_len_raw)
	if footer_len > u64(len(src)) - FILE_HEADER_LEN - FILE_FOOTER_TAIL {
		return {}, nil, 0, fault_at(u64(len(src) - FILE_FOOTER_TAIL), .Bad_Footer)
	}
	footer_off = u64(len(src)) - FILE_FOOTER_TAIL - footer_len
	footer_buf = src[footer_off:][:footer_len]
	ft_ok: bool
	ft, ft_ok = fb_root(footer_buf)
	if !ft_ok {
		return {}, nil, 0, fault_at(footer_off, .Bad_Footer)
	}
	return ft, footer_buf, footer_off, nil
}

// Parses only the Arrow `Schema` from a File footer or Stream header without scanning RecordBatches.
@(private, require_results)
parse_schema_only :: proc(src: []u8, spec: Spec, allocator := context.allocator, budget := tape.Budget{}) -> (s: Schema, err: tape.Error) {
	mem_used := u64(0)
	switch spec {
	case .File:
		ft, _, footer_off := open_file_footer(src) or_return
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

@(private = "file", require_results)
decode_record_batch_table :: proc(
	rb: Fb_Table,
	body_offset: u64,
	body_length: u64,
	base_off: u64,
	budget: tape.Budget,
	mem_used: ^u64,
	allocator: runtime.Allocator,
) -> (Record_Batch_Meta, tape.Error) {
	meta: Record_Batch_Meta
	ok_ret := false
	defer if !ok_ret {
		delete(meta.nodes, allocator)
		delete(meta.buffers, allocator)
	}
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
		if cerr := charge_meta_mem(mem_used, u64(ncount) * size_of(Field_Node), budget, base_off); cerr != nil {
			return {}, cerr
		}
		nodes, aerr := alloc_slice(Field_Node, int(ncount), allocator)
		if aerr != nil {
			return {}, aerr
		}
		meta.nodes = nodes
		for i in 0 ..< ncount {
			p := npos + u64(i) * 16
			l, _ := fb_i64(rb.buf, p)
			nc, _ := fb_i64(rb.buf, p + 8)
			if l < 0 || nc < 0 || nc > l {
				return {}, fault_at(base_off, .Bad_Batch)
			}
			if l > i64(max(int)) {
				return {}, tape.Exceeded{at = base_off, kind = .Nodes}
			}
			meta.nodes[i] = {length = l, null_count = nc}
		}
	}

	// Buffers vector (slot 2): 16-byte structs `{offset: i64le, length: i64le}`.
	bpos, bcount, bufs_st := fb_field_vector(rb, 2)
	if bufs_st == .Corrupt {
		return {}, fault_at(base_off, .Bad_Flatbuffer)
	}
	if bufs_st == .Present && bcount > 0 {
		if bpos > u64(len(rb.buf)) || u64(bcount) > (u64(len(rb.buf)) - bpos) / 16 || u64(bcount) > u64(max(int)) {
			return {}, fault_at(base_off, .Bad_Flatbuffer)
		}
		if cerr := charge_meta_mem(mem_used, u64(bcount) * size_of(Buffer_Desc), budget, base_off); cerr != nil {
			return {}, cerr
		}
		bufs, aerr := alloc_slice(Buffer_Desc, int(bcount), allocator)
		if aerr != nil {
			return {}, aerr
		}
		meta.buffers = bufs
		for i in 0 ..< bcount {
			p := bpos + u64(i) * 16
			off, _ := fb_i64(rb.buf, p)
			length, _ := fb_i64(rb.buf, p + 8)
			if off < 0 || length < 0 || u64(off) > body_length || u64(length) > body_length - u64(off) {
				return {}, fault_at(base_off, .Bad_Batch)
			}
			meta.buffers[i] = {offset = off, length = length}
		}
	}
	ok_ret = true
	return meta, nil
}

@(private = "file", require_results)
parse_file_metadata :: proc(src: []u8, max_depth: u64, budget: tape.Budget, allocator: runtime.Allocator, mem_used_out: ^u64 = nil) -> (File_Info, tape.Error) {
	info := File_Info{allocator = allocator}
	ok_ret := false
	mem_used := u64(0)
	defer {
		if mem_used_out != nil {
			mem_used_out^ = mem_used
		}
		if !ok_ret {
			destroy_file_info(&info)
		}
	}
	ft, footer_buf, footer_off, ferr := open_file_footer(src)
	if ferr != nil {
		return {}, ferr
	}
	st, st_state := fb_field_table(ft, 1)
	if st_state != .Present {
		return {}, fault_at(footer_off, .Bad_Flatbuffer if st_state == .Corrupt else .Missing_Schema)
	}
	sch, sch_err := decode_schema_table(st, footer_off, max_depth, budget, &mem_used, allocator)
	if sch_err != nil {
		return {}, sch_err
	}
	info.schema = sch

	// Dictionaries (slot 2) are unsupported.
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
	batches, aerr := alloc_slice(Record_Batch_Meta, int(bcount), allocator)
	if aerr != nil {
		return {}, aerr
	}
	info.batches = batches

	prev_end := u64(FILE_HEADER_LEN)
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
		if off < prev_end {
			return {}, fault_at(off, .Bad_Batch)
		}
		if off > footer_off || mlen > footer_off - off || blen > footer_off - off - mlen {
			return {}, fault_at(off, .Truncated)
		}
		prev_end = off + mlen + blen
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

@(private = "file", require_results)
parse_stream_metadata :: proc(src: []u8, max_depth: u64, budget: tape.Budget, allocator: runtime.Allocator, mem_used_out: ^u64 = nil) -> (File_Info, tape.Error) {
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
		if mem_used_out != nil {
			mem_used_out^ = mem_used
		}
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

@(private = "file", require_results)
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

@(private = "file", require_results)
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

@(private = "file", require_results)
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
