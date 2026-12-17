package arrow

import "base:runtime"
import "stury:lib/core/tape"

// Apache Arrow IPC File & Stream framing, footer/message parsing, and RecordBatch layout validation.

@(private)
Meta_Dups_Mode :: enum u8 {
	Any,
	Validate,
	Path,
}

// Validates Arrow spec/options, parses IPC metadata, checks field UTF-8, and enforces `.Refuse` duplicate columns.
@(private, require_results)
open_meta :: proc(
	src: []u8,
	spec: Spec,
	opts: Options,
	allocator: runtime.Allocator,
	dups_mode := Meta_Dups_Mode.Any,
	check_dups := true,
	tolerated: ^bool = nil,
	mem_used_out: ^u64 = nil,
) -> (f: ^tape.Format, info: File_Info, err: tape.Error) {
	if spec > max(Spec) {
		return nil, {}, tape.Bad_Option{"spec"}
	}
	f = &FORMATS[spec]
	if e := tape.options_refused(f, opts); e != nil {
		return nil, {}, e
	}
	switch dups_mode {
	case .Any:
	case .Validate:
		if !tape.validate_dups(f, opts) { return nil, {}, tape.Bad_Option{"dups"} }
	case .Path:
		if !tape.path_dups(f, opts) { return nil, {}, tape.Bad_Option{"dups"} }
	}
	if opts.pieces != nil {
		return nil, {}, tape.Bad_Option{"pieces"}
	}
	meta := parse_metadata(src, spec, allocator, tape.read_depth(opts), opts.budget, mem_used_out) or_return
	ok_ret := false
	defer if !ok_ret {
		destroy_file_info(&meta)
	}
	check_fields_utf8(meta.schema.fields, .Invalid_Utf8 in opts.tolerate, tolerated) or_return
	if check_dups && opts.dups == .Refuse {
		if dup_at, has_dup := find_duplicate_column(&meta.schema); has_dup {
			return nil, {}, fault_at(dup_at, .Duplicate_Column)
		}
	}
	ok_ret = true
	return f, meta, nil
}

// Parses an Arrow IPC File or Stream header/footer and batch descriptors without reading column buffers.
@(private, require_results)
parse_metadata :: proc(src: []u8, spec: Spec, allocator := context.allocator, max_depth := u64(0), budget := tape.Budget{}, mem_used_out: ^u64 = nil) -> (info: File_Info, err: tape.Error) {
	switch spec {
	case .File:
		return parse_file_metadata(src, max_depth, budget, allocator, mem_used_out)
	case .Stream:
		return parse_stream_metadata(src, max_depth, budget, allocator, mem_used_out)
	}
	return {}, tape.Bad_Option{"spec"}
}

@(private = "file", require_results)
decode_schema_slot :: proc(
	tbl: Fb_Table,
	slot: u16,
	base_off: u64,
	max_depth: u64,
	budget: tape.Budget,
	mem_used: ^u64,
	allocator: runtime.Allocator,
) -> (sch: Schema, err: tape.Error) {
	st, st_state := fb_field_table(tbl, slot)
	if st_state != .Present {
		return {}, fault_at(base_off, .Bad_Flatbuffer if st_state == .Corrupt else .Missing_Schema)
	}
	return decode_schema_table(st, base_off, max_depth, budget, mem_used, allocator)
}

@(private = "file", require_results)
open_file_footer :: proc "contextless" (src: []u8) -> (ft: Fb_Table, footer_buf: []u8, footer_off: u64, err: tape.Error) {
	if len(src) < FILE_HEADER_LEN + FILE_FOOTER_TAIL {
		return {}, nil, 0, fault_at(0, .Bad_Magic)
	}
	if string(src[:6]) != MAGIC || src[6] != 0 || src[7] != 0 || string(src[len(src) - 6:]) != MAGIC {
		return {}, nil, 0, fault_at(0, .Bad_Magic)
	}
	footer_len_raw, ok := fb_read(i32, src, u64(len(src) - FILE_FOOTER_TAIL))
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

@(private = "file", require_results)
read_message_prefix :: proc "contextless" (src: []u8, pos, end: u64, allow_eos: bool) -> (fb_off, fb_len: u64, eos: bool, err: tape.Error) {
	avail := end - pos
	if avail < 4 {
		return 0, 0, false, fault_at(pos, .Truncated if allow_eos else .Bad_Message)
	}
	first, _ := fb_read(u32, src, pos)
	if first == CONTINUATION {
		if avail < 8 {
			return 0, 0, false, fault_at(pos, .Truncated if allow_eos else .Bad_Message)
		}
		ms, _ := fb_read(i32, src, pos + 4)
		if allow_eos && ms == 0 {
			return 0, 0, true, nil
		}
		if ms <= 0 {
			return 0, 0, false, fault_at(pos + 4 if allow_eos else pos, .Bad_Message)
		}
		mlen := u64(ms)
		if mlen > avail - 8 {
			return 0, 0, false, fault_at(pos + 8 if allow_eos else pos, .Truncated if allow_eos else .Bad_Message)
		}
		return pos + 8, mlen, false, nil
	}
	if allow_eos && first == 0 {
		return 0, 0, true, nil
	}
	ms := i32(first)
	if ms <= 0 {
		return 0, 0, false, fault_at(pos, .Bad_Message)
	}
	mlen := u64(ms)
	if mlen > avail - 4 {
		return 0, 0, false, fault_at(pos + 4 if allow_eos else pos, .Truncated if allow_eos else .Bad_Message)
	}
	return pos + 4, mlen, false, nil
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
) -> (out: Record_Batch_Meta, err: tape.Error) {
	meta: Record_Batch_Meta
	ok_ret := false
	defer if !ok_ret {
		delete(meta.nodes, allocator)
		delete(meta.buffers, allocator)
	}
	meta.length = fb_field_scalar(rb, 0, i64(0), base_off) or_return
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
		codec := fb_field_scalar(ct, 0, i8(0), base_off) or_return
		method := fb_field_scalar(ct, 1, i8(0), base_off) or_return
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
		if cerr := tape.charge_meta_mem(mem_used, u64(ncount) * size_of(Field_Node), budget, base_off); cerr != nil {
			return {}, cerr
		}
		nodes, aerr := alloc_slice(Field_Node, int(ncount), allocator)
		if aerr != nil {
			return {}, aerr
		}
		meta.nodes = nodes
		for i in 0 ..< ncount {
			p := npos + u64(i) * 16
			l, _ := fb_read(i64, rb.buf, p)
			nc, _ := fb_read(i64, rb.buf, p + 8)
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
		if cerr := tape.charge_meta_mem(mem_used, u64(bcount) * size_of(Buffer_Desc), budget, base_off); cerr != nil {
			return {}, cerr
		}
		bufs, aerr := alloc_slice(Buffer_Desc, int(bcount), allocator)
		if aerr != nil {
			return {}, aerr
		}
		meta.buffers = bufs
		for i in 0 ..< bcount {
			p := bpos + u64(i) * 16
			off, _ := fb_read(i64, rb.buf, p)
			length, _ := fb_read(i64, rb.buf, p + 8)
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
decode_and_validate_batch :: proc(
	mt: Fb_Table,
	schema: ^Schema,
	body_off, body_len, base_off: u64,
	cur_rows: i64,
	budget: tape.Budget,
	mem_used: ^u64,
	allocator: runtime.Allocator,
) -> (out: Record_Batch_Meta, err: tape.Error) {
	rbt, rb_st := fb_field_table(mt, 2)
	if rb_st != .Present {
		return {}, fault_at(base_off, .Bad_Flatbuffer if rb_st == .Corrupt else .Bad_Batch)
	}
	rb := decode_record_batch_table(rbt, body_off, body_len, base_off, budget, mem_used, allocator) or_return
	ok_ret := false
	defer if !ok_ret {
		delete(rb.nodes, allocator)
		delete(rb.buffers, allocator)
	}
	validate_batch_layout(schema, &rb, base_off) or_return
	if rb.length > max(i64) - cur_rows {
		return {}, fault_at(base_off, .Bad_Batch)
	}
	ok_ret = true
	return rb, nil
}

@(private = "file", require_results)
parse_file_metadata :: proc(src: []u8, max_depth: u64, budget: tape.Budget, allocator: runtime.Allocator, mem_used_out: ^u64 = nil) -> (out: File_Info, err: tape.Error) {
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
	ft, footer_buf, footer_off := open_file_footer(src) or_return
	info.schema = decode_schema_slot(ft, 1, footer_off, max_depth, budget, &mem_used, allocator) or_return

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
	if bpos > u64(len(footer_buf)) || u64(bcount) > (u64(len(footer_buf)) - bpos) / size_of(Block_Desc) || u64(bcount) > u64(max(int)) {
		return {}, fault_at(footer_off, .Bad_Footer)
	}
	if cerr := tape.charge_meta_mem(&mem_used, u64(bcount) * size_of(Record_Batch_Meta), budget, footer_off); cerr != nil {
		return {}, cerr
	}
	batches, aerr := alloc_slice(Record_Batch_Meta, int(bcount), allocator)
	if aerr != nil {
		return {}, aerr
	}
	info.batches = batches

	prev_end := u64(FILE_HEADER_LEN)
	for i in 0 ..< bcount {
		bp := bpos + u64(i) * size_of(Block_Desc)
		blk_off, _ := fb_read(i64, footer_buf, bp + u64(offset_of(Block_Desc, offset)))
		blk_meta, _ := fb_read(i32, footer_buf, bp + u64(offset_of(Block_Desc, meta_length)))
		blk_body, _ := fb_read(i64, footer_buf, bp + u64(offset_of(Block_Desc, body_length)))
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
		if mlen < 8 {
			return {}, fault_at(off, .Bad_Message)
		}
		msg_off, msg_len, _ := read_message_prefix(src, off, off + mlen, allow_eos = false) or_return
		mt, mt_ok := fb_root(src[msg_off:][:msg_len])
		if !mt_ok {
			return {}, fault_at(msg_off, .Bad_Flatbuffer)
		}
		ht_u8 := fb_field_scalar(mt, 1, u8(0), msg_off) or_return
		if Message_Header(ht_u8) != .Record_Batch {
			return {}, fault_at(msg_off, .Bad_Message)
		}
		msg_body_len := fb_field_scalar(mt, 3, i64(0), msg_off) or_return
		if msg_body_len < 0 || u64(msg_body_len) != blen {
			return {}, fault_at(msg_off, .Bad_Batch)
		}
		rb := decode_and_validate_batch(mt, &info.schema, off + mlen, blen, msg_off, info.num_rows, budget, &mem_used, allocator) or_return
		info.batches[i] = rb
		info.num_rows += rb.length
	}
	ok_ret = true
	return info, nil
}

@(private = "file", require_results)
parse_stream_metadata :: proc(src: []u8, max_depth: u64, budget: tape.Budget, allocator: runtime.Allocator, mem_used_out: ^u64 = nil) -> (out: File_Info, err: tape.Error) {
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
		fb_start, mlen, eos := read_message_prefix(src, pos, u64(len(src)), allow_eos = true) or_return
		if eos {
			break
		}
		mt, mt_ok := fb_root(src[fb_start:][:mlen])
		if !mt_ok {
			return {}, fault_at(fb_start, .Bad_Flatbuffer)
		}
		ht := Message_Header(fb_field_scalar(mt, 1, u8(0), fb_start) or_return)
		body_len_i := fb_field_scalar(mt, 3, i64(0), fb_start) or_return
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
			info.schema = decode_schema_slot(mt, 2, fb_start, max_depth, budget, &mem_used, allocator) or_return
			got_schema = true
		case .Record_Batch:
			if !got_schema {
				return {}, fault_at(fb_start, .Missing_Schema)
			}
			rb := decode_and_validate_batch(mt, &info.schema, body_off, body_len, fb_start, info.num_rows, budget, &mem_used, allocator) or_return
			if merr := tape.charge_meta_mem(&mem_used, size_of(Record_Batch_Meta), budget, fb_start); merr != nil {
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
validate_field_node_lengths :: proc "contextless" (f: ^Field, expected_len: i64, exact: bool, rb: ^Record_Batch_Meta, ni: ^int, at: u64) -> tape.Error {
	if ni^ < 0 || ni^ >= len(rb.nodes) {
		return fault_at(at, .Bad_Batch)
	}
	fn := rb.nodes[ni^]
	ni^ += 1
	if exact {
		if fn.length != expected_len {
			return fault_at(at, .Bad_Batch)
		}
	} else if fn.length < expected_len {
		return fault_at(at, .Bad_Batch)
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
