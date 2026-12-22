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
	tolerated: ^bool = nil,
	mem_used_out: ^u64 = nil,
	steps: ^u64 = nil,
	has_dup_out: ^bool = nil,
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
	max_depth := tape.read_depth(opts)
	meta: File_Info
	switch spec {
	case .File:
		meta = parse_file_metadata(src, max_depth, opts.budget, allocator, mem_used_out, steps) or_return
	case .Stream:
		meta = parse_stream_metadata(src, max_depth, opts.budget, allocator, mem_used_out, steps) or_return
	}
	ok_ret := false
	defer if !ok_ret {
		destroy_file_info(&meta)
	}
	check_fields_utf8(meta.schema.fields, .Invalid_Utf8 in opts.tolerate, tolerated) or_return
	if opts.dups == .Refuse || has_dup_out != nil {
		dup_at, has_dup, derr := find_duplicate_column(&meta.schema, opts.budget, steps, opts.seed, allocator)
		if derr != nil {
			return nil, {}, derr
		}
		if has_dup_out != nil {
			has_dup_out^ = has_dup
		}
		if opts.dups == .Refuse && has_dup {
			return nil, {}, fault_at(dup_at, .Duplicate_Column)
		}
	}
	ok_ret = true
	return f, meta, nil
}

@(private = "file", require_results)
decode_message_header :: proc "contextless" (src: []u8, fb_off, fb_len: u64) -> (mt: Fb_Table, ht: Message_Header, body_len: u64, err: tape.Error) {
	mt_ok: bool
	mt, mt_ok = fb_root(src[fb_off:][:fb_len])
	if !mt_ok {
		return {}, .None, 0, fault_at(fb_off, .Bad_Flatbuffer)
	}
	ht_u8 := fb_field_scalar(mt, 1, u8(0), fb_off) or_return
	bl_i := fb_field_scalar(mt, 3, i64(0), fb_off) or_return
	if bl_i < 0 {
		return {}, .None, 0, fault_at(fb_off, .Bad_Message)
	}
	return mt, Message_Header(ht_u8), u64(bl_i), nil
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
	steps: ^u64 = nil,
) -> (sch: Schema, err: tape.Error) {
	st, st_state := fb_field_table(tbl, slot)
	if st_state != .Present {
		return {}, fault_at(base_off, .Bad_Flatbuffer if st_state == .Corrupt else .Missing_Schema)
	}
	return decode_schema_table(st, base_off, max_depth, budget, mem_used, allocator, steps)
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
		nodes, aerr := tape.alloc_slice(Field_Node, int(ncount), allocator)
		if aerr != nil {
			return {}, aerr
		}
		meta.nodes = nodes
		for i in 0 ..< ncount {
			p := npos + u64(i) * 16
			l, _ := fb_read(i64, rb.buf, p)
			nc, _ := fb_read(i64, rb.buf, p + 8)
			if l < 0 || nc < -1 || nc > l {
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
		bufs, aerr := tape.alloc_slice(Buffer_Desc, int(bcount), allocator)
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

@(private, require_results)
find_dict_field :: proc "contextless" (fields: []Field, id: i64) -> (^Field, bool) {
	for &f in fields {
		if f.has_dict && f.dict_id == id {
			return &f, true
		}
		if len(f.children) > 0 {
			if cf, ok := find_dict_field(f.children, id); ok {
				return cf, true
			}
		}
	}
	return nil, false
}

@(private = "file", require_results)
field_children_have_dict :: proc "contextless" (f: ^Field) -> bool {
	for &c in f.children {
		if field_has_dict(&c) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
verify_all_dicts_present :: proc "contextless" (fields: []Field, dicts: []Dict_Batch_Meta, at: u64) -> tape.Error {
	for &f in fields {
		if f.has_dict {
			found := false
			for &d in dicts {
				if d.id == f.dict_id {
					found = true
					break
				}
			}
			if !found {
				return fault_at(at, .Bad_Batch)
			}
		}
		if len(f.children) > 0 {
			verify_all_dicts_present(f.children, dicts, at) or_return
		}
	}
	return nil
}

@(private = "file", require_results)
decode_and_validate_dict_batch :: proc(
	mt: Fb_Table,
	schema: ^Schema,
	body_off, body_len, base_off: u64,
	budget: tape.Budget,
	mem_used: ^u64,
	allocator: runtime.Allocator,
	elems_used: ^u64,
	max_exp: u64,
) -> (out: Dict_Batch_Meta, err: tape.Error) {
	dbt, db_st := fb_field_table(mt, 2)
	if db_st != .Present {
		return {}, fault_at(base_off, .Bad_Flatbuffer if db_st == .Corrupt else .Bad_Batch)
	}
	id := fb_field_scalar(dbt, 0, i64(0), base_off) or_return
	is_delta := fb_field_scalar(dbt, 2, false, base_off) or_return
	if is_delta {
		return {}, fault_at(base_off, .Unsupported_Type)
	}
	df, df_ok := find_dict_field(schema.fields, id)
	if !df_ok {
		return {}, fault_at(base_off, .Bad_Batch)
	}
	if field_children_have_dict(df) {
		return {}, fault_at(base_off, .Unsupported_Type)
	}
	rbt, rb_st := fb_field_table(dbt, 1)
	if rb_st != .Present {
		return {}, fault_at(base_off, .Bad_Flatbuffer if rb_st == .Corrupt else .Bad_Batch)
	}
	rb := decode_record_batch_table(rbt, body_off, body_len, base_off, budget, mem_used, allocator) or_return
	ok_ret := false
	defer if !ok_ret {
		delete(rb.nodes, allocator)
		delete(rb.buffers, allocator)
	}
	val_f := df^
	val_f.has_dict = false
	val_fields := [1]Field{val_f}
	val_schema := Schema{fields = val_fields[:]}
	validate_batch_layout(&val_schema, &rb, base_off, elems_used, max_exp) or_return
	ok_ret = true
	return {id = id, is_delta = false, data = rb}, nil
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
	elems_used: ^u64,
	max_exp: u64,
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
	validate_batch_layout(schema, &rb, base_off, elems_used, max_exp) or_return
	if rb.length > max(i64) - cur_rows {
		return {}, fault_at(base_off, .Bad_Batch)
	}
	ok_ret = true
	return rb, nil
}

@(private = "file", require_results)
parse_file_metadata :: proc(src: []u8, max_depth: u64, budget: tape.Budget, allocator: runtime.Allocator, mem_used_out: ^u64 = nil, steps: ^u64 = nil) -> (out: File_Info, err: tape.Error) {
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
	info.schema = decode_schema_slot(ft, 1, footer_off, max_depth, budget, &mem_used, allocator, steps) or_return

	max_exp := budget.expansion if budget.expansion > 0 else tape.default_expansion(u64(len(src)))
	elems_used := u64(0)

	// Dictionaries (slot 2): vector of 24-byte `Block` structs pointing to `DictionaryBatch` messages.
	dpos, dcount, dicts_st := fb_field_vector(ft, 2)
	if dicts_st == .Corrupt {
		return {}, fault_at(footer_off, .Bad_Footer)
	}
	if dicts_st == .Present && dcount > 0 {
		if dpos > u64(len(footer_buf)) || u64(dcount) > (u64(len(footer_buf)) - dpos) / size_of(Block_Desc) || u64(dcount) > u64(max(int)) {
			return {}, fault_at(footer_off, .Bad_Footer)
		}
		if cerr := tape.charge_meta_mem(&mem_used, u64(dcount) * size_of(Dict_Batch_Meta), budget, footer_off); cerr != nil {
			return {}, cerr
		}
		dicts, daerr := tape.alloc_slice(Dict_Batch_Meta, int(dcount), allocator)
		if daerr != nil {
			return {}, daerr
		}
		info.dicts = dicts
		prev_dict_end := u64(FILE_HEADER_LEN)
		for i in 0 ..< dcount {
			if steps != nil {
				tape.step_charge(steps, budget.steps, 1, footer_off) or_return
			}
			bp := dpos + u64(i) * size_of(Block_Desc)
			blk_off, _ := fb_read(i64, footer_buf, bp + u64(offset_of(Block_Desc, offset)))
			blk_meta, _ := fb_read(i32, footer_buf, bp + u64(offset_of(Block_Desc, meta_length)))
			blk_body, _ := fb_read(i64, footer_buf, bp + u64(offset_of(Block_Desc, body_length)))
			if blk_off < FILE_HEADER_LEN || blk_meta <= 0 || blk_body < 0 {
				return {}, fault_at(footer_off, .Bad_Batch)
			}
			off := u64(blk_off)
			mlen := u64(blk_meta)
			blen := u64(blk_body)
			if off < prev_dict_end {
				return {}, fault_at(off, .Bad_Batch)
			}
			if off > footer_off || mlen > footer_off - off || blen > footer_off - off - mlen {
				return {}, fault_at(off, .Truncated)
			}
			prev_dict_end = off + mlen + blen
			if mlen < 8 {
				return {}, fault_at(off, .Bad_Message)
			}
			msg_off, msg_len, _ := read_message_prefix(src, off, off + mlen, allow_eos = false) or_return
			if msg_off + msg_len != off + mlen {
				return {}, fault_at(off, .Bad_Message)
			}
			mt, ht, msg_body_len := decode_message_header(src, msg_off, msg_len) or_return
			if ht != .Dictionary_Batch {
				return {}, fault_at(msg_off, .Bad_Message)
			}
			if msg_body_len != blen {
				return {}, fault_at(msg_off, .Bad_Batch)
			}
			dm := decode_and_validate_dict_batch(mt, &info.schema, off + mlen, blen, msg_off, budget, &mem_used, allocator, &elems_used, max_exp) or_return
			for j in 0 ..< i {
				if info.dicts[j].id == dm.id {
					delete(dm.data.nodes, allocator)
					delete(dm.data.buffers, allocator)
					return {}, fault_at(msg_off, .Unsupported_Type)
				}
			}
			info.dicts[i] = dm
		}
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
	batches, aerr := tape.alloc_slice(Record_Batch_Meta, int(bcount), allocator)
	if aerr != nil {
		return {}, aerr
	}
	info.batches = batches

	if info.schema.has_dict {
		verify_all_dicts_present(info.schema.fields, info.dicts, footer_off) or_return
	}

	prev_end := u64(FILE_HEADER_LEN)
	for i in 0 ..< bcount {
		if steps != nil {
			tape.step_charge(steps, budget.steps, 1, footer_off) or_return
		}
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
		if msg_off + msg_len != off + mlen {
			return {}, fault_at(off, .Bad_Message)
		}
		mt, ht, msg_body_len := decode_message_header(src, msg_off, msg_len) or_return
		if ht != .Record_Batch {
			return {}, fault_at(msg_off, .Bad_Message)
		}
		if msg_body_len != blen {
			return {}, fault_at(msg_off, .Bad_Batch)
		}
		rb := decode_and_validate_batch(mt, &info.schema, off + mlen, blen, msg_off, info.num_rows, budget, &mem_used, allocator, &elems_used, max_exp) or_return
		info.batches[i] = rb
		info.num_rows += rb.length
	}
	ok_ret = true
	return info, nil
}

@(private = "file", require_results)
parse_stream_metadata :: proc(src: []u8, max_depth: u64, budget: tape.Budget, allocator: runtime.Allocator, mem_used_out: ^u64 = nil, steps: ^u64 = nil) -> (out: File_Info, err: tape.Error) {
	info := File_Info{allocator = allocator}
	if len(src) < 8 {
		return {}, fault_at(0, .Truncated)
	}
	pos := u64(0)
	got_schema := false
	mem_used := u64(0)
	batches := make([dynamic]Record_Batch_Meta, allocator)
	dicts := make([dynamic]Dict_Batch_Meta, allocator)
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
			for d in dicts {
				delete(d.data.nodes, allocator)
				delete(d.data.buffers, allocator)
			}
			delete(dicts)
			destroy_file_info(&info)
		}
	}

	max_exp := budget.expansion if budget.expansion > 0 else tape.default_expansion(u64(len(src)))
	elems_used := u64(0)
	for pos < u64(len(src)) {
		if steps != nil {
			tape.step_charge(steps, budget.steps, 1, pos) or_return
		}
		fb_start, mlen, eos := read_message_prefix(src, pos, u64(len(src)), allow_eos = true) or_return
		if eos {
			break
		}
		mt, ht, body_len := decode_message_header(src, fb_start, mlen) or_return
		body_off := fb_start + mlen
		if body_len > u64(len(src)) - body_off {
			return {}, fault_at(body_off, .Truncated)
		}
		#partial switch ht {
		case .Schema:
			if got_schema || body_len != 0 {
				return {}, fault_at(fb_start, .Bad_Message)
			}
			info.schema = decode_schema_slot(mt, 2, fb_start, max_depth, budget, &mem_used, allocator, steps) or_return
			got_schema = true
		case .Record_Batch:
			if !got_schema {
				return {}, fault_at(fb_start, .Missing_Schema)
			}
			if info.schema.has_dict {
				verify_all_dicts_present(info.schema.fields, dicts[:], fb_start) or_return
			}
			rb := decode_and_validate_batch(mt, &info.schema, body_off, body_len, fb_start, info.num_rows, budget, &mem_used, allocator, &elems_used, max_exp) or_return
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
			if !got_schema {
				return {}, fault_at(fb_start, .Missing_Schema)
			}
			dm := decode_and_validate_dict_batch(mt, &info.schema, body_off, body_len, fb_start, budget, &mem_used, allocator, &elems_used, max_exp) or_return
			replaced := false
			for &prev in dicts {
				if prev.id == dm.id {
					if len(batches) > 0 {
						delete(dm.data.nodes, allocator)
						delete(dm.data.buffers, allocator)
						return {}, fault_at(fb_start, .Unsupported_Type)
					}
					delete(prev.data.nodes, allocator)
					delete(prev.data.buffers, allocator)
					prev = dm
					replaced = true
					break
				}
			}
			if !replaced {
				if merr := tape.charge_meta_mem(&mem_used, size_of(Dict_Batch_Meta), budget, fb_start); merr != nil {
					delete(dm.data.nodes, allocator)
					delete(dm.data.buffers, allocator)
					return {}, merr
				}
				if _, aerr := append(&dicts, dm); aerr != nil {
					delete(dm.data.nodes, allocator)
					delete(dm.data.buffers, allocator)
					return {}, aerr
				}
			}
		case:
			return {}, fault_at(fb_start, .Bad_Message)
		}
		pos = body_off + body_len
	}
	if !got_schema {
		return {}, fault_at(0, .Missing_Schema)
	}
	if len(batches) > 0 && info.schema.has_dict {
		verify_all_dicts_present(info.schema.fields, dicts[:], pos) or_return
	}
	shrink(&dicts)
	info.dicts = dicts[:]
	shrink(&batches)
	info.batches = batches[:]
	ok_ret = true
	return info, nil
}

@(private = "file", require_results)
validate_field_node_lengths :: proc "contextless" (f: ^Field, expected_len: i64, exact: bool, rb: ^Record_Batch_Meta, ni: ^int, at: u64, elems_used: ^u64, max_exp: u64) -> tape.Error {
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
	if f.kind == .Null && fn.null_count != -1 && fn.null_count != fn.length {
		return fault_at(at, .Bad_Batch)
	}
	if u64(fn.length) > max_exp - elems_used^ {
		return tape.Exceeded{at = at, kind = .Expansion}
	}
	elems_used^ += u64(fn.length)
	if f.has_dict {
		return nil
	}
	#partial switch f.kind {
	case .Struct:
		for &c in f.children {
			validate_field_node_lengths(&c, fn.length, true, rb, ni, at, elems_used, max_exp) or_return
		}
	case .Fixed_Size_List:
		if len(f.children) != 1 || f.bit_width < 0 {
			return fault_at(at, .Bad_Batch)
		}
		lsz := i64(f.bit_width)
		if lsz > 0 && fn.length > max(i64) / lsz {
			return fault_at(at, .Bad_Batch)
		}
		validate_field_node_lengths(&f.children[0], fn.length * lsz, true, rb, ni, at, elems_used, max_exp) or_return
	case .List, .Large_List, .Map:
		for &c in f.children {
			validate_field_node_lengths(&c, 0, false, rb, ni, at, elems_used, max_exp) or_return
		}
	}
	return nil
}

@(private = "file", require_results)
validate_batch_layout :: proc "contextless" (schema: ^Schema, rb: ^Record_Batch_Meta, at: u64, elems_used: ^u64, max_exp: u64) -> tape.Error {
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
		validate_field_node_lengths(&f, rb.length, true, rb, &ni, at, elems_used, max_exp) or_return
	}
	return nil
}
