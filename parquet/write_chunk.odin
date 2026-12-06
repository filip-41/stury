package parquet

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"

// Contiguous arena-backed RLE_DICTIONARY builder and PLAIN/dictionary Parquet column chunk encoder.

@(private = "file", rodata)
PLAIN_ENCODINGS := [1]Encoding{.Plain}

@(private = "file", rodata)
DICT_ENCODINGS := [2]Encoding{.Plain, .Rle_Dictionary}

@(private)
Dict_Scratch :: struct {
	buf:     [dynamic]u8,  // PLAIN-encoded dictionary page: `[u32le len][bytes]...`
	offs:    [dynamic]u32, // byte offset in `buf` of each unique entry's 4-byte length prefix
	slots:   [dynamic]u32, // power-of-two open-addressed hash table (0 = empty, id + 1 = entry index)
	indices: [dynamic]u32, // per-row dictionary IDs
}

@(private)
dict_scratch_init :: proc(ds: ^Dict_Scratch, a: runtime.Allocator) {
	ds^ = {}
	ds.buf.allocator = a
	ds.offs.allocator = a
	ds.slots.allocator = a
	ds.indices.allocator = a
}

@(private)
dict_scratch_destroy :: proc(ds: ^Dict_Scratch) {
	delete(ds.buf)
	delete(ds.offs)
	delete(ds.slots)
	delete(ds.indices)
	ds^ = {}
}

@(private = "file")
dict_scratch_rehash :: proc(ds: ^Dict_Scratch, new_cap: int) -> runtime.Allocator_Error #no_bounds_check {
	if new_cap > cap(ds.slots) {
		reserve(&ds.slots, new_cap) or_return
	}
	non_zero_resize(&ds.slots, new_cap) or_return
	runtime.mem_zero(raw_data(ds.slots), new_cap * size_of(u32))

	mask := u32(new_cap - 1)
	slots := raw_data(ds.slots)
	buf := raw_data(ds.buf)
	offs := ds.offs[:]
	for off, id in offs {
		elen := u32(intrinsics.unaligned_load((^u32le)(buf[off:])))
		h := tape.text_hash(buf[off + 4:][:elen])
		for idx := h & mask; ; idx = (idx + 1) & mask {
			if slots[idx] == 0 {
				slots[idx] = u32(id) + 1
				break
			}
		}
	}
	return nil
}

@(private = "file", require_results)
dict_entry_str :: #force_inline proc "contextless" (buf: []u8, off: u32) -> string #no_bounds_check {
	p := raw_data(buf)[off:]
	n := u32(intrinsics.unaligned_load((^u32le)(p)))
	return string(p[4:][:n])
}

@(private = "file", require_results)
dict_scratch_intern :: #force_inline proc(ds: ^Dict_Scratch, s: string) -> (id: u32, err: Write_Error) #no_bounds_check {
	sb := transmute([]u8)s
	h := tape.text_hash(sb)
	mask := u32(len(ds.slots) - 1)
	slots := raw_data(ds.slots)
	buf := raw_data(ds.buf)
	offs := raw_data(ds.offs)

	for idx := h & mask; ; idx = (idx + 1) & mask {
		slot := slots[idx]
		if slot == 0 {
			new_id := u32(len(ds.offs))
			off_u64 := u64(len(ds.buf))
			if off_u64 + 4 + u64(len(sb)) > u64(max(i32)) {
				return 0, ops_write.Refused{0, .No_Spelling}
			}
			off := u32(off_u64)
			lraw: [4]u8 = ---
			intrinsics.unaligned_store((^u32le)(&lraw[0]), u32le(u32(len(sb))))
			append(&ds.buf, ..lraw[:]) or_return
			if len(sb) > 0 {
				append(&ds.buf, ..sb) or_return
			}
			append(&ds.offs, off) or_return
			slots[idx] = new_id + 1
			if len(ds.offs) * 2 >= len(ds.slots) {
				dict_scratch_rehash(ds, len(ds.slots) * 2) or_return
			}
			return new_id, nil
		}
		eid := slot - 1
		eoff := offs[eid]
		ep := buf[eoff:]
		elen := u32(intrinsics.unaligned_load((^u32le)(ep)))
		if int(elen) == len(sb) && string(ep[4:][:elen]) == s {
			return eid, nil
		}
	}
}

@(private, require_results)
write_column_chunk :: proc(
	out: ^ops_write.Out,
	file_pos: ^i64,
	doc: ^tape.Document,
	r: tape.Reader,
	rows: []tape.Node_Index,
	se: ^Schema_Element,
	inf: Col_Infer,
	path_slice: []string,
	codec: Compression_Codec,
	use_dictionary: bool,
	uniform_tab: bool,
	tab_col_idx: int,
	tab_stride: tape.Node_Index,
	vals: ^[dynamic]tape.Node_Index,
	ds: ^Dict_Scratch,
	text_scratch: ^[dynamic]u8,
	tw: ^Thrift_Writer,
	page_buf: ^[dynamic]u8,
	comp_scratch: ^[dynamic]u8,
	def_levels: ^[dynamic]u32,
	def_rle: ^[dynamic]u8,
	a: runtime.Allocator,
) -> (cc: Column_Chunk, err: Write_Error) {
	nv := len(rows)
	is_optional := se.repetition == .Optional
	clear(def_levels)
	clear(def_rle)
	clear(page_buf)
	clear(vals)

	if is_optional {
		if nv > cap(def_levels^) {
			reserve(def_levels, nv) or_return
		}
		non_zero_resize(def_levels, nv) or_return
	}
	if nv > cap(vals^) {
		reserve(vals, nv) or_return
	}

	// Gather non-null column cell indices (O(1) positional stride on uniform tabular row groups).
	null_count := i64(0)
	nodes := raw_data(doc.nodes)
	if uniform_tab && tab_col_idx >= 0 {
		at := rows[0] + 1 + tape.Node_Index(tab_col_idx)
		if !is_optional {
			non_zero_resize(vals, nv) or_return
			vp := raw_data(vals^)
			#no_bounds_check for i in 0 ..< nv {
				vp[i] = at
				at += tab_stride
			}
		} else {
			non_zero_resize(vals, nv) or_return
			vp := raw_data(vals^)
			dp := raw_data(def_levels^)
			wn := 0
			#no_bounds_check for i in 0 ..< nv {
				if nodes[at].kind == .Null {
					null_count += 1
					dp[i] = 0
				} else {
					dp[i] = 1
					vp[wn] = at
					wn += 1
				}
				at += tab_stride
			}
			non_zero_resize(vals, wn) or_return
		}
	} else {
		for row_at, i in rows {
			v, p := tape.member(r, row_at, inf.name)
			if p != .Found || nodes[v].kind == .Null {
				null_count += 1
				if is_optional { def_levels[i] = 0 }
			} else {
				if is_optional { def_levels[i] = 1 }
				append(vals, v) or_return
			}
		}
	}

	// Build Statistics (`min_value`, `max_value`, `null_count`).
	st := Statistics{has_null_count = true, null_count = null_count}
	defer if err != nil {
		delete(st.min_value, a)
		delete(st.max_value, a)
	}

	chunk_start := file_pos^
	has_dict := false
	dict_off := i64(0)
	total_uncomp := i64(0)
	total_comp := i64(0)
	data_enc := Encoding.Plain

	// Optional RLE_DICTIONARY encoding for `BYTE_ARRAY` columns (contiguous arena, zero per-string allocs).
	if use_dictionary && se.phys_type == .Byte_Array && len(vals^) > 0 {
		clear(&ds.buf)
		clear(&ds.offs)
		clear(&ds.indices)
		if len(vals^) > cap(ds.indices) {
			reserve(&ds.indices, len(vals^)) or_return
		}
		init_slots := max(len(ds.slots), 256)
		if init_slots > 65536 {
			init_slots = 1024
		}
		if init_slots > cap(ds.slots) {
			reserve(&ds.slots, init_slots) or_return
		}
		non_zero_resize(&ds.slots, init_slots) or_return
		runtime.mem_zero(raw_data(ds.slots), init_slots * size_of(u32))

		non_zero_resize(&ds.indices, len(vals^)) or_return
		idx_dst := raw_data(ds.indices)
		not_held := .Held not_in doc.flags
		src := doc.src

		for v, vi in vals^ {
			t := nodes[v]
			s: string
			if not_held && t.spelling & tape.SPELLING_DECODE == 0 && (t.kind == .String || t.kind == .Plain || t.kind == .Bytes) {
				s = string(src[t.lo:][:t.n])
			} else {
				decoded, dst := tape.decode_text_into(doc, v, text_scratch)
				if dst == .Out_Of_Memory { return {}, runtime.Allocator_Error.Out_Of_Memory }
				if dst != .Ok { return {}, ops_write.Refused{v, .No_Spelling} }
				s = decoded
			}
			id := dict_scratch_intern(ds, s) or_return
			idx_dst[vi] = id
		}

		ndict := len(ds.offs)
		if ndict > 0 {
			mn_off := ds.offs[0]
			mx_off := ds.offs[0]
			mn_s := dict_entry_str(ds.buf[:], mn_off)
			mx_s := dict_entry_str(ds.buf[:], mx_off)
			for off in ds.offs[1:] {
				es := dict_entry_str(ds.buf[:], off)
				if es < mn_s {
					mn_s = es
					mn_off = off
				}
				if es > mx_s {
					mx_s = es
					mx_off = off
				}
			}
			st.min_value = clone_bytes(transmute([]u8)dict_entry_str(ds.buf[:], mn_off), a) or_return
			st.max_value = clone_bytes(transmute([]u8)dict_entry_str(ds.buf[:], mx_off), a) or_return
			st.has_min, st.has_max = true, true
			st.has_distinct = true
			st.distinct_count = i64(ndict)
		}

		// `ds.buf` is already the PLAIN-encoded Dictionary Page.
		dict_comp := compress_page(comp_scratch, codec, ds.buf[:], a) or_return
		if len(ds.buf) > int(max(i32)) || len(dict_comp) > int(max(i32)) || ndict > int(max(i32)) {
			return {}, ops_write.Refused{0, .No_Spelling}
		}
		dph := Page_Header{
			type                   = .Dictionary_Page,
			uncompressed_page_size = i32(len(ds.buf)),
			compressed_page_size   = i32(len(dict_comp)),
			has_dict               = true,
			dict                   = {num_values = i32(ndict), encoding = .Plain},
		}
		tw_reset(tw)
		encode_page_header(tw, &dph)
		if tw.err != nil { return {}, tw.err }

		dict_off = file_pos^
		has_dict = true
		ops_write.put(out, tw.buf[:])
		ops_write.put(out, dict_comp)
		file_pos^ += i64(len(tw.buf) + len(dict_comp))
		total_uncomp += i64(len(tw.buf) + len(ds.buf))
		total_comp += i64(len(tw.buf) + len(dict_comp))

		// Build Data Page payload: [optional def levels] + [1B bit_width] + [RLE indices].
		if is_optional {
			rle_encode(def_rle, def_levels[:], 1) or_return
			dl_raw: [4]u8 = ---
			intrinsics.unaligned_store((^u32le)(&dl_raw[0]), u32le(u32(len(def_rle^))))
			append(page_buf, ..dl_raw[:]) or_return
			append(page_buf, ..def_rle[:]) or_return
		}
		bw := bit_width_for(u32(max(ndict - 1, 0)))
		append(page_buf, bw) or_return
		rle_encode(page_buf, ds.indices[:], bw) or_return
		data_enc = .Rle_Dictionary
	} else {
		// PLAIN Data Page payload.
		if is_optional {
			rle_encode(def_rle, def_levels[:], 1) or_return
			dl_raw: [4]u8 = ---
			intrinsics.unaligned_store((^u32le)(&dl_raw[0]), u32le(u32(len(def_rle^))))
			append(page_buf, ..dl_raw[:]) or_return
			append(page_buf, ..def_rle[:]) or_return
		}
		encode_plain_column_values(doc, vals[:], se, inf, page_buf, &st, text_scratch, a) or_return
		data_enc = .Plain
	}

	data_comp := compress_page(comp_scratch, codec, page_buf[:], a) or_return
	if len(page_buf^) > int(max(i32)) || len(data_comp) > int(max(i32)) || nv > int(max(i32)) {
		return {}, ops_write.Refused{0, .No_Spelling}
	}
	ph := Page_Header{
		type                   = .Data_Page,
		uncompressed_page_size = i32(len(page_buf^)),
		compressed_page_size   = i32(len(data_comp)),
		has_data_v1            = true,
		data_v1 = {
			num_values                = i32(nv),
			encoding                  = data_enc,
			definition_level_encoding = .Rle,
			repetition_level_encoding = .Rle,
		},
	}
	tw_reset(tw)
	encode_page_header(tw, &ph)
	if tw.err != nil { return {}, tw.err }

	data_off := file_pos^
	ops_write.put(out, tw.buf[:])
	ops_write.put(out, data_comp)
	file_pos^ += i64(len(tw.buf) + len(data_comp))
	total_uncomp += i64(len(tw.buf) + len(page_buf^))
	total_comp += i64(len(tw.buf) + len(data_comp))

	encs := DICT_ENCODINGS[:] if has_dict else PLAIN_ENCODINGS[:]
	cc = Column_Chunk{
		file_offset = chunk_start,
		has_meta    = true,
		meta_data = {
			phys_type               = se.phys_type,
			encodings               = encs,
			path_in_schema          = path_slice,
			codec                   = codec,
			num_values              = i64(nv),
			total_uncompressed_size = total_uncomp,
			total_compressed_size   = total_comp,
			data_page_offset        = data_off,
			dictionary_page_offset  = dict_off,
			has_dictionary_page     = has_dict,
			statistics              = st,
			has_statistics          = true,
		},
	}
	return cc, nil
}
