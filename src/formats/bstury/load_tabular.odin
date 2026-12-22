package bstury

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/core/tape"

// Columnar tabular decoder (`Stream_Kind.Tabular`):
// - Phase 1: validates all column descriptors, UTF-8 (reusing `kernel.utf8_valid`'s `ascii` flag),
//   null-bitmap popcounts, and prepares borrowed or copied backing slices in `[]Col_State`.
// - Phase 2: cache-blocked `CHUNK_ROWS = 1024` scatter into `nodes[]` so `nodes[]` is written to RAM
//   ONCE in L2-resident tiles instead of striding across 39+ MiB once per column!
// - Includes a branchless 1-byte `lens` fast path for short-string columns (all strings < 128 B).

@(private)
Decoded_Tabular :: struct {
	nodes:   []tape.Node,
	counts:  []tape.Child_Count,
	tab_ext: tape.Tabular_Ext,
	src_end: u64,
}

@(private)
TAB_CHUNK_ROWS :: 1024

@(private)
Col_State :: struct {
	null_bm:        []u8,
	val_bm:         []u8,
	dict_nodes:     []tape.Node,
	idx_slice:      []u8,
	lens_slice:     []u8,
	mixed_ops:      []u8,
	num_lo:         u64,
	num_elem_sz:    u64,
	data_cur:       u64,
	data_end:       u64,
	ms_cur, ms_end: u64,
	mb_cur, mb_end: u64,
	mn_cur, mn_end: u64,
	k_pos:          int, // running non-null counter for bool/num/dict
	lp:             int,
	mixed_op_pos:   int,
	non_nulls:      u32,
	sp_base:        u16,
	num_sp:         u16,
	m_ascii:        u16,
	enc:            Col_Encoding,
	knd:            tape.Kind,
	idx_w:          u8,
	has_nulls:      bool,
	fast_1b_lens:   bool, // true when `!has_nulls`, `(enc == .Bytes || all_ascii)`, and every length byte is < 0x80
}

// Counts set bits in a validity bitmap of `nrows` bits (rejects non-zero trailing padding bits).
@(private)
popcount_bitmap :: proc "contextless" (bm: []u8, nrows: int) -> (ones: u32, ok: bool) #no_bounds_check {
	full_bytes := nrows >> 3
	rem_bits := uint(nrows & 7)
	i := 0
	for ; i + 8 <= full_bytes; i += 8 {
		ones += u32(intrinsics.count_ones(intrinsics.unaligned_load((^u64)(raw_data(bm)[i:]))))
	}
	for ; i < full_bytes; i += 1 {
		ones += u32(intrinsics.count_ones(bm[i]))
	}
	if rem_bits > 0 {
		last := bm[full_bytes]
		mask := u8((u16(1) << rem_bits) - 1)
		if last & ~mask != 0 {
			return 0, false
		}
		ones += u32(intrinsics.count_ones(last))
	}
	return ones, true
}

@(private)
decode_tabular_stream :: proc(
	raw: []u8,
	node_count: u32,
	count_overflow: u32,
	doc_flags: u32,
	doc_src: []u8,
	borrow: bool,
	tab_file_off: u64,
	lim: Load_Limits,
	hash_seed: u64,
	allocator: runtime.Allocator,
	validate_only := false,
) -> (out: Decoded_Tabular, err: Error) #no_bounds_check {
	if validate_only {
		return decode_tabular_stream_impl(raw, node_count, count_overflow, doc_flags, doc_src, borrow, tab_file_off, lim, hash_seed, allocator, true)
	}
	return decode_tabular_stream_impl(raw, node_count, count_overflow, doc_flags, doc_src, borrow, tab_file_off, lim, hash_seed, allocator, false)
}

@(private)
Tab_Header :: struct {
	nrows:          u32,
	ncols:          u32,
	dups_b:         u8,
	delim:          u8,
	comment:        u8,
	dsv_flags:      u8,
	want_nodes:     u64,
	want_overflow:  u32,
}

@(private)
parse_tab_header :: #force_inline proc "contextless" (
	raw: []u8,
	node_count, count_overflow: u32,
	lim: Load_Limits,
	check_node_limit: bool,
) -> (h: Tab_Header, err: Error) #no_bounds_check {
	if len(raw) < 12 {
		return {}, ierr(.Bad_Stream, "tabular header truncated")
	}
	h.nrows = get_u32(raw, 0)
	h.ncols = get_u32(raw, 4)
	h.dups_b = raw[8]
	h.delim = raw[9]
	h.comment = raw[10]
	h.dsv_flags = raw[11]
	if h.ncols > lim.max_cols {
		return {}, limit_err(.Nodes, "tabular cols")
	}
	if h.ncols == 0 || h.dups_b > u8(tape.Duplicates.Group) || h.dsv_flags & ~u8(7) != 0 {
		return {}, ierr(.Bad_Stream, "tabular header values")
	}
	if u64(h.ncols) * 17 > u64(len(raw) - 12) {
		return {}, ierr(.Bad_Stream, "tabular cols exceed stream")
	}
	h.want_nodes = 1 + u64(h.nrows) * (u64(h.ncols) + 1)
	if h.want_nodes != u64(node_count) {
		return {}, ierr(.Bad_Stream, "tabular node_count mismatch")
	}
	if check_node_limit && h.want_nodes > u64(lim.max_nodes) {
		return {}, limit_err(.Nodes, "tabular node_count")
	}
	h.want_overflow = (u32(1) if h.nrows >= u32(tape.MAX_CHILDREN) else 0) + (h.nrows if h.ncols >= u32(tape.MAX_CHILDREN) else 0)
	if h.want_overflow != count_overflow {
		return {}, ierr(.Bad_Stream, "tabular count_overflow")
	}
	return h, {}
}

@(private)
validate_tab_col_hdr :: #force_inline proc "contextless" (
	raw: []u8,
	pos: ^int,
	allow_dates, allow_tmpls: bool,
) -> (col_flags: u8, enc: Col_Encoding, dk: tape.Date_Kind, err: Error) #no_bounds_check {
	if len(raw) - pos^ < 4 { return 0, .All_Null, .None, ierr(.Bad_Stream, "col hdr truncated") }
	col_flags = raw[pos^ + 0]
	enc_b := raw[pos^ + 1]
	date_b := raw[pos^ + 2]
	if col_flags & ~COL_FLAGS_KNOWN != 0 || raw[pos^ + 3] != 0 ||
	   enc_b > u8(Col_Encoding.Mixed) || date_b > u8(tape.Date_Kind.Local_Time) {
		return 0, .All_Null, .None, ierr(.Bad_Stream, "col hdr values")
	}
	pos^ += 4
	enc = Col_Encoding(enc_b)
	dk = tape.Date_Kind(date_b)
	is_plain := col_flags & COL_FLAG_PLAIN != 0
	is_tmpl := col_flags & COL_FLAG_TEMPLATE != 0
	if dk != .None && (!allow_dates || is_plain || !(enc == .Dict_Str || enc == .Str)) {
		return 0, .All_Null, .None, ierr(.Bad_Data, "col date flag mismatch")
	}
	if is_tmpl && (!allow_tmpls || is_plain || !(enc == .Dict_Str || enc == .Str)) {
		return 0, .All_Null, .None, ierr(.Bad_Data, "col template flag mismatch")
	}
	if is_plain && !(enc == .Dict_Str || enc == .Str) {
		return 0, .All_Null, .None, ierr(.Bad_Data, "col plain flag mismatch")
	}
	return col_flags, enc, dk, {}
}

// Single-pass fused `< 0x80` check + byte sum for 1-byte string/bytes column lengths.
@(private = "file")
sum_fast_1b_lens :: proc "contextless" (lens: []u8) -> (sum: u64, all_lt128: bool) #no_bounds_check {
	n := len(lens)
	p := raw_data(lens)
	high := u64(0)
	i := 0
	for ; i + 8 <= n; i += 8 {
		w := u64(intrinsics.unaligned_load((^u64le)(p[i:])))
		high |= w
		w0 := w & 0x00FF_00FF_00FF_00FF
		w1 := (w >> 8) & 0x00FF_00FF_00FF_00FF
		s := w0 + w1
		s = (s & 0x0000_FFFF_0000_FFFF) + ((s >> 16) & 0x0000_FFFF_0000_FFFF)
		sum += (s & 0xFFFF_FFFF) + (s >> 32)
	}
	for ; i < n; i += 1 {
		b := u64(p[i])
		high |= b
		sum += b
	}
	return sum, (high & 0x8080_8080_8080_8080) == 0
}

// Shared column payload validator/preparer for both `load_tabular` and `scan_tabular`.
// Enforces `!has_nulls && enc != .All_Null => non_nulls == nrows`.
@(private)
parse_tab_col_payload :: #force_no_inline proc(
	cs: ^Col_State,
	cp: []u8,
	enc: Col_Encoding,
	col_flags: u8,
	dk: tape.Date_Kind,
	nrows, non_nulls: u32,
	bm_len_u: u64,
	allow_dates, allow_tmpls: bool,
	borrow: bool,
	cp_off: u64,
	doc_src: []u8,
	src_cur: ^u64,
	lim: Load_Limits,
	allocator: runtime.Allocator,
	$VALIDATE: bool,
) -> (err: Error) #no_bounds_check {
	is_plain := col_flags & COL_FLAG_PLAIN != 0
	is_tmpl := col_flags & COL_FLAG_TEMPLATE != 0
	has_nulls := col_flags & COL_FLAG_HAS_NULLS != 0
	src_cap := u64(len(doc_src))
	when VALIDATE {
		_ = cs; _ = is_plain; _ = is_tmpl; _ = src_cap
	} else {
		cs^ = {}
		cs.enc = enc
		cs.non_nulls = non_nulls
		cs.has_nulls = has_nulls
	}

	if !has_nulls && enc != .All_Null && non_nulls != nrows {
		return ierr(.Bad_Data, "non_nulls without null bitmap")
	}

	cp_pos := 0
	if has_nulls && enc != .All_Null {
		if bm_len_u > u64(len(cp)) { return ierr(.Bad_Stream, "null bm truncated") }
		null_bm := cp[:int(bm_len_u)]
		when !VALIDATE { cs.null_bm = null_bm }
		cp_pos = int(bm_len_u)
		ones, pok := popcount_bitmap(null_bm, int(nrows))
		if !pok || ones != non_nulls {
			return ierr(.Bad_Data, "null bitmap count mismatch")
		}
	}

	switch enc {
	case .All_Null:
		if has_nulls || non_nulls != 0 || len(cp) != 0 { return ierr(.Bad_Stream, "all_null payload") }

	case .Bool:
		vbm_len := (u64(non_nulls) + 7) / 8
		if u64(len(cp) - cp_pos) != vbm_len { return ierr(.Bad_Stream, "bool payload") }
		when !VALIDATE { cs.val_bm = cp[cp_pos:] }

	case .I32, .I64, .U64, .F32, .F64:
		elem_sz := u64(4) if (enc == .I32 || enc == .F32) else u64(8)
		need := u64(non_nulls) * elem_sz
		if u64(len(cp) - cp_pos) != need { return ierr(.Bad_Stream, "num col payload") }
		when !VALIDATE {
			num_sp: u16
			#partial switch enc {
			case .I32: num_sp = NUM_I32
			case .I64: num_sp = NUM_I64
			case .U64: num_sp = NUM_U64
			case .F32: num_sp = NUM_F32
			case .F64: num_sp = NUM_F64
			}
			cs.num_elem_sz = elem_sz
			cs.num_sp = num_sp
			if borrow {
				cs.num_lo = cp_off + u64(cp_pos)
			} else {
				next := pad8(src_cur^)
				if next > src_cap || need > src_cap - next { return ierr(.Bad_Stream, "num col arena") }
				if next > src_cur^ {
					runtime.mem_zero(raw_data(doc_src)[int(src_cur^):], int(next - src_cur^))
				}
				cs.num_lo = next
				if need > 0 { copy(doc_src[int(next):], cp[cp_pos:]) }
				src_cur^ = next + need
			}
		}

	case .Dict_Str:
		if len(cp) - cp_pos < 9 { return ierr(.Bad_Stream, "dict col hdr") }
		idx_w := cp[cp_pos]
		dcount := get_u32(cp, cp_pos + 1)
		dbytes_len := get_u32(cp, cp_pos + 5)
		cp_pos += 9
		if !(idx_w == 1 || idx_w == 2 || idx_w == 4) || dcount == 0 || dcount > lim.max_dict_entries {
			return ierr(.Bad_Stream, "dict col hdr values")
		}
		idx_bytes_need := u64(non_nulls) * u64(idx_w)
		if u64(dcount) > u64(len(cp) - cp_pos) || u64(dbytes_len) > u64(len(cp) - cp_pos) ||
		   idx_bytes_need > u64(len(cp) - cp_pos) - u64(dbytes_len) {
			return ierr(.Bad_Stream, "dict col bounds")
		}
		dn: []tape.Node
		when !VALIDATE {
			raw_dn, derr := tape.alloc_exact(int(dcount) * size_of(tape.Node), align_of(tape.Node), allocator)
			if derr != nil { return ierr(.Out_Of_Memory, "col dict nodes") }
			dn = ([^]tape.Node)(raw_data(raw_dn))[:int(dcount)]
			cs.dict_nodes = dn
		}
		defer when !VALIDATE {
			if err.kind != .None && len(dn) > 0 {
				delete(dn, allocator)
				cs.dict_nodes = nil
			}
		}
		lstart := cp_pos
		sum_l := u64(0)
		for i in 0 ..< int(dcount) {
			l, ok := read_uvarint(cp, &cp_pos)
			if !ok || l > u64(dbytes_len) - sum_l { return ierr(.Bad_Stream, "col dict len") }
			when !VALIDATE { dn[i].n = u32(l) } else { _ = i; _ = dn }
			sum_l += l
		}
		if sum_l != u64(dbytes_len) || u64(len(cp) - cp_pos) != u64(dbytes_len) + idx_bytes_need {
			return ierr(.Bad_Stream, "col dict sizes")
		}
		db := cp[cp_pos : cp_pos + int(dbytes_len)]
		valid, d_ascii := kernel.utf8_valid(db)
		if !valid { return ierr(.Bad_Utf8, "col dict utf8") }
		cp_pos += int(dbytes_len)
		idx_slice := cp[cp_pos:]
		when VALIDATE {
			if !d_ascii {
				lp := lstart
				bcur := u64(0)
				for _ in 0 ..< int(dcount) {
					l, _ := read_uvarint(cp, &lp)
					bcur += l
					if !utf8_boundary_ok(db, bcur, u64(dbytes_len)) {
						return ierr(.Bad_Utf8, "dict utf8 boundary")
					}
				}
			}
			idx_p := raw_data(idx_slice)
			switch idx_w {
			case 1:
				if dcount < 256 {
					for k in 0 ..< int(non_nulls) {
						if u32(idx_p[k]) >= dcount { return ierr(.Bad_Data, "dict col id") }
					}
				}
			case 2:
				for k in 0 ..< int(non_nulls) {
					if u32(intrinsics.unaligned_load((^u16le)(idx_p[k * 2:]))) >= dcount { return ierr(.Bad_Data, "dict col id") }
				}
			case 4:
				for k in 0 ..< int(non_nulls) {
					if u32(intrinsics.unaligned_load((^u32le)(idx_p[k * 4:]))) >= dcount { return ierr(.Bad_Data, "dict col id") }
				}
			}
		} else {
			_ = lstart
			db_lo: u64
			if borrow {
				db_lo = cp_off + u64(cp_pos - int(dbytes_len))
			} else {
				if u64(dbytes_len) > src_cap - src_cur^ { return ierr(.Bad_Stream, "col dict arena") }
				db_lo = src_cur^
				if dbytes_len > 0 { copy(doc_src[int(db_lo):], db) }
				src_cur^ += u64(dbytes_len)
			}
			cs.idx_w = idx_w
			cs.idx_slice = idx_slice
			extra_sp := (tape.date_bits(dk) if dk != .None else u16(0)) | (tape.SPELLING_TEMPLATE if is_tmpl else u16(0))
			knd := tape.Kind.Plain if is_plain else tape.Kind.String
			cs.knd = knd
			if ferr := fill_dict_nodes(dn, db, db_lo, d_ascii, knd, .Value, extra_sp); ferr.kind != .None {
				return ferr
			}
		}

	case .Str, .Bytes:
		if len(cp) - cp_pos < 8 { return ierr(.Bad_Stream, "str col hdr") }
		blen := get_u64(cp, cp_pos)
		cp_pos += 8
		if blen > u64(len(cp) - cp_pos) { return ierr(.Bad_Stream, "str col data bounds") }
		data_start := len(cp) - int(blen)
		lens_slice := cp[cp_pos:data_start]
		data_slice := cp[data_start:]
		all_ascii := false
		if enc == .Str {
			valid, is_ascii := kernel.utf8_valid(data_slice)
			if !valid { return ierr(.Bad_Utf8, "str col utf8") }
			all_ascii = is_ascii
		}
		when VALIDATE {
			done_fast := false
			if (enc == .Bytes || all_ascii) && len(lens_slice) == int(non_nulls) {
				sum, lt128 := sum_fast_1b_lens(lens_slice)
				if lt128 {
					if sum != blen { return ierr(.Bad_Stream, "str col trailing") }
					done_fast = true
				}
			}
			if !done_fast {
				lp := 0
				cur := u64(0)
				check_b := enc == .Str && !all_ascii
				for _ in 0 ..< int(non_nulls) {
					l, ok := read_uvarint(lens_slice, &lp)
					if !ok || l > u64(max(u32)) || l > blen - cur {
						return ierr(.Bad_Stream, "str col len")
					}
					cur += l
					if check_b && !utf8_boundary_ok(data_slice, cur, blen) {
						return ierr(.Bad_Utf8, "str col utf8 boundary")
					}
				}
				if lp != len(lens_slice) || cur != blen {
					return ierr(.Bad_Stream, "str col trailing")
				}
			}
		} else {
			data_lo: u64
			if borrow {
				data_lo = cp_off + u64(data_start)
			} else {
				if blen > src_cap - src_cur^ { return ierr(.Bad_Stream, "str col arena") }
				data_lo = src_cur^
				if blen > 0 { copy(doc_src[int(data_lo):], data_slice) }
				src_cur^ += blen
			}
			cs.lens_slice = lens_slice
			cs.data_cur = data_lo
			cs.data_end = data_lo + blen
			if enc == .Bytes {
				cs.knd = .Bytes
				cs.sp_base = 0
			} else {
				cs.knd = .Plain if is_plain else .String
				cs.sp_base = (tape.SPELLING_ASCII if all_ascii else u16(0)) |
				             (tape.date_bits(dk) if dk != .None else u16(0)) |
				             (tape.SPELLING_TEMPLATE if is_tmpl else u16(0))
			}
			if !has_nulls && (enc == .Bytes || all_ascii) && len(lens_slice) == int(nrows) && kernel.ascii_prefix(lens_slice) == int(nrows) {
				cs.fast_1b_lens = true
			}
		}

	case .Mixed:
		if len(cp) - cp_pos < 32 { return ierr(.Bad_Stream, "mixed hdr") }
		s_len := get_u64(cp, cp_pos + 0)
		b_len := get_u64(cp, cp_pos + 8)
		n_len := get_u64(cp, cp_pos + 16)
		o_len := get_u64(cp, cp_pos + 24)
		cp_pos += 32
		rem := u64(len(cp) - cp_pos)
		if s_len > rem || b_len > rem - s_len || n_len > rem - s_len - b_len || o_len != rem - s_len - b_len - n_len {
			return ierr(.Bad_Stream, "mixed lens")
		}
		s_off := cp_pos
		s_raw := cp[s_off : s_off + int(s_len)]
		b_off := s_off + int(s_len)
		b_raw := cp[b_off : b_off + int(b_len)]
		n_off := b_off + int(b_len)
		n_raw := cp[n_off : n_off + int(n_len)]
		o_raw := cp[n_off + int(n_len):]

		m_ascii := u16(tape.SPELLING_ASCII)
		if len(s_raw) > 0 {
			valid, is_ascii := kernel.utf8_valid(s_raw)
			if !valid { return ierr(.Bad_Utf8, "mixed utf8") }
			if !is_ascii { m_ascii = 0 }
		}
		when VALIDATE {
			_ = b_raw; _ = n_raw
			op_pos := 0
			ms_cur, mb_cur, mn_cur := u64(0), u64(0), u64(0)
			for _ in 0 ..< int(non_nulls) {
				if op_pos >= len(o_raw) { return ierr(.Bad_Stream, "mixed ops truncated") }
				vop := o_raw[op_pos]
				op_pos += 1
				if vop == OP_VAL_NULL { return ierr(.Bad_Data, "null op in mixed non-null") }
				_, tok_err := decode_scalar_op(vop, .Value, allow_dates, allow_tmpls, s_raw, o_raw, &op_pos, nil, &ms_cur, s_len, m_ascii, &mb_cur, b_len, &mn_cur, n_len, true, 0, 0)
				if tok_err.kind != .None { return tok_err }
			}
			if op_pos != len(o_raw) || ms_cur != s_len || mb_cur != b_len || mn_cur != n_len {
				return ierr(.Bad_Stream, "mixed trailing")
			}
		} else {
			if borrow {
				cs.ms_cur = cp_off + u64(s_off)
				cs.mb_cur = cp_off + u64(b_off)
				cs.mn_cur = cp_off + u64(n_off)
			} else {
				if s_len > src_cap - src_cur^ || b_len > src_cap - src_cur^ - s_len {
					return ierr(.Bad_Stream, "mixed arena")
				}
				cs.ms_cur = src_cur^
				if s_len > 0 { copy(doc_src[int(src_cur^):], s_raw); src_cur^ += s_len }
				cs.mb_cur = src_cur^
				if b_len > 0 { copy(doc_src[int(src_cur^):], b_raw); src_cur^ += b_len }
				next := pad8(src_cur^)
				if next > src_cap || n_len > src_cap - next { return ierr(.Bad_Stream, "mixed nums arena") }
				if next > src_cur^ {
					runtime.mem_zero(raw_data(doc_src)[int(src_cur^):], int(next - src_cur^))
				}
				cs.mn_cur = next
				if n_len > 0 { copy(doc_src[int(next):], n_raw) }
				src_cur^ = next + n_len
			}
			cs.ms_end = cs.ms_cur + s_len
			cs.mb_end = cs.mb_cur + b_len
			cs.mn_end = cs.mn_cur + n_len
			cs.m_ascii = m_ascii
			cs.mixed_ops = o_raw
		}
	}
	return {}
}

@(private = "file")
decode_tabular_stream_impl :: proc(
	raw: []u8,
	node_count: u32,
	count_overflow: u32,
	doc_flags: u32,
	doc_src: []u8,
	borrow: bool,
	tab_file_off: u64,
	lim: Load_Limits,
	hash_seed: u64,
	allocator: runtime.Allocator,
	$VALIDATE: bool,
) -> (out: Decoded_Tabular, err: Error) #no_bounds_check {
	hdr, herr := parse_tab_header(raw, node_count, count_overflow, lim, !VALIDATE)
	if herr.kind != .None {
		return {}, herr
	}
	nrows := hdr.nrows
	ncols := hdr.ncols
	dups_b := hdr.dups_b
	delim := hdr.delim
	comment := hdr.comment
	dsv_flags := hdr.dsv_flags
	want_overflow := hdr.want_overflow
	when VALIDATE { _ = want_overflow }
	stride := u64(ncols) + 1

	allow_dates := doc_flags & DOC_FLAG_DATES != 0
	allow_tmpls := doc_flags & DOC_FLAG_TEMPLATES != 0

	// Allocate exact `nodes` (unzeroed, written in L2-blocked tiles below), `counts`, and `Tabular_Ext`.
	nodes: []tape.Node
	counts: []tape.Child_Count
	keys: []tape.Node
	tables: []tape.Table
	slots: []u32
	cols: []Col_State
	defer when !VALIDATE {
		for &cs in cols {
			if len(cs.dict_nodes) > 0 { delete(cs.dict_nodes, allocator) }
		}
		if len(cols) > 0 { delete(cols, allocator) }
		if err.kind != .None {
			delete(nodes, allocator)
			if len(counts) > 0 { delete(counts, allocator) }
			if len(keys) > 0   { delete(keys, allocator) }
			if len(tables) > 0 { delete(tables, allocator) }
			if len(slots) > 0  { delete(slots, allocator) }
		}
	}

	when !VALIDATE {
		raw_nodes, nerr := tape.alloc_exact(int(node_count) * size_of(tape.Node), align_of(tape.Node), allocator)
		if nerr != nil {
			return {}, ierr(.Out_Of_Memory, "tabular nodes")
		}
		nodes = ([^]tape.Node)(raw_data(raw_nodes))[:int(node_count)]
		if want_overflow > 0 {
			cs_arr, cerr := make([]tape.Child_Count, int(want_overflow), allocator)
			if cerr != nil { return {}, ierr(.Out_Of_Memory, "tabular counts") }
			counts = cs_arr
		}
		ks, kerr := make([]tape.Node, int(ncols), allocator)
		if kerr != nil { return {}, ierr(.Out_Of_Memory, "tabular keys") }
		keys = ks
		ts, terr := make([]tape.Table, 1, allocator)
		if terr != nil { return {}, ierr(.Out_Of_Memory, "tabular tables") }
		tables = ts
		col_states, cserr := make([]Col_State, int(ncols), allocator)
		if cserr != nil { return {}, ierr(.Out_Of_Memory, "tabular col states") }
		cols = col_states
	}

	// Phase 1: Parse and validate every column descriptor + backing data once.
	pos := 12
	rlen := len(raw)
	src_cur := u64(0)
	src_cap := u64(len(doc_src))
	bm_len_u := (u64(nrows) + 7) / 8

	for c in 0 ..< int(ncols) {
		when VALIDATE { _ = c }
		col_flags, enc, dk, ch_err := validate_tab_col_hdr(raw, &pos, allow_dates, allow_tmpls)
		if ch_err.kind != .None { return {}, ch_err }

		// Column header key.
		key_u, kok := read_uvarint(raw, &pos)
		if !kok { return {}, ierr(.Bad_Stream, "col key varint") }
		if col_flags & COL_FLAG_PLACED != 0 {
			if key_u == 0 || key_u > u64(max(u32)) { return {}, ierr(.Bad_Data, "col placed id") }
			when !VALIDATE {
				keys[c] = tape.Node{lo = key_u, n = 0, kind = .String, role = .Key, spelling = tape.SPELLING_PLACED | tape.SPELLING_DECODE}
			}
		} else {
			if key_u > u64(max(u32)) || key_u > u64(rlen - pos) { return {}, ierr(.Bad_Stream, "col key bounds") }
			kb := raw[pos : pos + int(key_u)]
			valid, key_ascii := kernel.utf8_valid(kb)
			if !valid { return {}, ierr(.Bad_Utf8, "col key utf8") }
			when !VALIDATE {
				lo: u64
				if borrow {
					lo = tab_file_off + u64(pos)
				} else {
					if key_u > src_cap - src_cur { return {}, ierr(.Bad_Stream, "col key arena") }
					lo = src_cur
					if len(kb) > 0 { copy(doc_src[int(src_cur):], kb) }
					src_cur += key_u
				}
				keys[c] = tape.Node{lo = lo, n = u32(key_u), kind = .String, role = .Key, spelling = tape.SPELLING_ASCII if key_ascii else 0}
			} else {
				_ = key_ascii
			}
			pos += int(key_u)
		}

		if rlen - pos < 12 { return {}, ierr(.Bad_Stream, "col meta truncated") }
		non_nulls := get_u32(raw, pos)
		col_payload_len := get_u64(raw, pos + 4)
		pos += 12
		if non_nulls > nrows || col_payload_len > u64(rlen - pos) {
			return {}, ierr(.Bad_Stream, "col payload bounds")
		}
		cp_off := tab_file_off + u64(pos)
		cp := raw[pos : pos + int(col_payload_len)]
		pos += int(col_payload_len)

		when !VALIDATE {
			perr := parse_tab_col_payload(&cols[c], cp, enc, col_flags, dk, nrows, non_nulls, bm_len_u, allow_dates, allow_tmpls, borrow, cp_off, doc_src, &src_cur, lim, allocator, false)
		} else {
			perr := parse_tab_col_payload(nil, cp, enc, col_flags, dk, nrows, non_nulls, bm_len_u, allow_dates, allow_tmpls, borrow, cp_off, doc_src, &src_cur, lim, allocator, true)
		}
		if perr.kind != .None { return {}, perr }
	}
	if pos != rlen {
		return {}, ierr(.Bad_Stream, "tabular trailing bytes")
	}
	when VALIDATE {
		return {}, {}
	}

	// Phase 2: Write root + L1D-sized adaptive tiles into `nodes[]` (single RAM write pass!).
	root_sat := u16(min(nrows, u32(tape.MAX_CHILDREN)))
	nodes[0] = tape.Node{lo = 0, n = node_count, kind = .Array, role = .Value, spelling = root_sat}
	ci := 0
	if nrows >= u32(tape.MAX_CHILDREN) {
		counts[ci] = {node = tape.ROOT, count = nrows}
		ci += 1
	}
	row_sat := u16(min(ncols, u32(tape.MAX_CHILDREN)))
	stride_i := int(stride)
	row_tok := tape.Node{lo = 0, n = u32(stride), kind = .Object, role = .Value, spelling = row_sat}
	null_tok := tape.Node{kind = .Null, role = .Value}
	nodes_p := raw_data(nodes)
	chunk_rows := clamp(65536 / max(stride_i * size_of(tape.Node), 1), 64, TAB_CHUNK_ROWS)

	for r0 := 0; r0 < int(nrows); r0 += chunk_rows {
		r1 := min(r0 + chunk_rows, int(nrows))

		// Emit row object headers for this L2-resident tile.
		rp := nodes_p[1 + r0 * stride_i:]
		for r := r0; r < r1; r += 1 {
			rp[0] = row_tok
			if intrinsics.expect(ncols >= u32(tape.MAX_CHILDREN), false) {
				counts[ci] = {node = tape.Node_Index(1 + r * stride_i), count = ncols}
				ci += 1
			}
			rp = rp[stride_i:]
		}

		// Scatter each column's slice for rows [r0 ..< r1) while the tile is hot in L1/L2 cache!
		for c in 0 ..< int(ncols) {
			cs := &cols[c]
			p := nodes_p[2 + c + r0 * stride_i:]

			switch cs.enc {
			case .All_Null:
				for _ in r0 ..< r1 {
					p[0] = null_tok
					p = p[stride_i:]
				}

			case .Bool:
				vbm := raw_data(cs.val_bm)
				k := cs.k_pos
				if !cs.has_nulls {
					for _ in r0 ..< r1 {
						is_t := (vbm[k >> 3] & (u8(1) << u32(k & 7))) != 0
						p[0] = {kind = .True if is_t else .False, role = .Value}
						k += 1
						p = p[stride_i:]
					}
				} else {
					nbm := raw_data(cs.null_bm)
					for r in r0 ..< r1 {
						if (nbm[r >> 3] & (u8(1) << u32(r & 7))) == 0 {
							p[0] = null_tok
						} else {
							is_t := (vbm[k >> 3] & (u8(1) << u32(k & 7))) != 0
							p[0] = {kind = .True if is_t else .False, role = .Value}
							k += 1
						}
						p = p[stride_i:]
					}
				}
				cs.k_pos = k

			case .I32, .I64, .U64, .F32, .F64:
				lo := cs.num_lo
				esz := cs.num_elem_sz
				n32 := u32(esz)
				nsp := cs.num_sp
				if !cs.has_nulls {
					for _ in r0 ..< r1 {
						p[0] = {lo = lo, n = n32, kind = .Number, role = .Value, spelling = nsp}
						lo += esz
						p = p[stride_i:]
					}
				} else {
					nbm := raw_data(cs.null_bm)
					for r in r0 ..< r1 {
						if (nbm[r >> 3] & (u8(1) << u32(r & 7))) == 0 {
							p[0] = null_tok
						} else {
							p[0] = {lo = lo, n = n32, kind = .Number, role = .Value, spelling = nsp}
							lo += esz
						}
						p = p[stride_i:]
					}
				}
				cs.num_lo = lo

			case .Dict_Str:
				dn := raw_data(cs.dict_nodes)
				dcount := u32(len(cs.dict_nodes))
				idx_p := raw_data(cs.idx_slice)
				k := cs.k_pos
				if !cs.has_nulls {
					switch cs.idx_w {
					case 1:
						if dcount >= 256 {
							for _ in r0 ..< r1 {
								id := u32(idx_p[k]); k += 1
								p[0] = dn[id]
								p = p[stride_i:]
							}
						} else {
							for _ in r0 ..< r1 {
								id := u32(idx_p[k]); k += 1
								if intrinsics.expect(id >= dcount, false) { return {}, ierr(.Bad_Data, "dict col id") }
								p[0] = dn[id]
								p = p[stride_i:]
							}
						}
					case 2:
						for _ in r0 ..< r1 {
							id := u32(intrinsics.unaligned_load((^u16le)(idx_p[k * 2:]))); k += 1
							if intrinsics.expect(id >= dcount, false) { return {}, ierr(.Bad_Data, "dict col id") }
							p[0] = dn[id]
							p = p[stride_i:]
						}
					case 4:
						for _ in r0 ..< r1 {
							id := u32(intrinsics.unaligned_load((^u32le)(idx_p[k * 4:]))); k += 1
							if intrinsics.expect(id >= dcount, false) { return {}, ierr(.Bad_Data, "dict col id") }
							p[0] = dn[id]
							p = p[stride_i:]
						}
					}
				} else {
					nbm := raw_data(cs.null_bm)
					for r in r0 ..< r1 {
						if (nbm[r >> 3] & (u8(1) << u32(r & 7))) == 0 {
							p[0] = null_tok
						} else {
							id: u32
							switch cs.idx_w {
							case 1: id = u32(idx_p[k])
							case 2: id = u32(intrinsics.unaligned_load((^u16le)(idx_p[k * 2:])))
							case 4: id = u32(intrinsics.unaligned_load((^u32le)(idx_p[k * 4:])))
							}
							k += 1
							if intrinsics.expect(id >= dcount, false) { return {}, ierr(.Bad_Data, "dict col id") }
							p[0] = dn[id]
						}
						p = p[stride_i:]
					}
				}
				cs.k_pos = k

			case .Str, .Bytes:
				knd := cs.knd
				sp_base := cs.sp_base
				cur := cs.data_cur
				if intrinsics.expect(cs.fast_1b_lens, true) {
					lp_p := raw_data(cs.lens_slice)[r0:]
					count := r1 - r0
					s2 := stride_i * 2
					s3 := stride_i * 3
					s4 := stride_i * 4
					i := 0
					for ; i + 4 <= count; i += 4 {
						w := u32(intrinsics.unaligned_load((^u32le)(lp_p[i:])))
						l0 := w & 0xFF
						l1 := (w >> 8) & 0xFF
						l2 := (w >> 16) & 0xFF
						l3 := w >> 24
						c0 := cur
						c1 := c0 + u64(l0)
						c2 := c1 + u64(l1)
						c3 := c2 + u64(l2)
						cur = c3 + u64(l3)
						p[0] = {lo = c0, n = l0, kind = knd, role = .Value, spelling = sp_base}
						p[stride_i] = {lo = c1, n = l1, kind = knd, role = .Value, spelling = sp_base}
						p[s2] = {lo = c2, n = l2, kind = knd, role = .Value, spelling = sp_base}
						p[s3] = {lo = c3, n = l3, kind = knd, role = .Value, spelling = sp_base}
						p = p[s4:]
					}
					for ; i < count; i += 1 {
						l := u32(lp_p[i])
						p[0] = {lo = cur, n = l, kind = knd, role = .Value, spelling = sp_base}
						cur += u64(l)
						p = p[stride_i:]
					}
					cs.data_cur = cur
					cs.lp = r1
				} else {
					cur_end := cs.data_end
					lp := cs.lp
					check_b := knd != .Bytes && sp_base & tape.SPELLING_ASCII == 0
					if !cs.has_nulls {
						for _ in r0 ..< r1 {
							l, ok := read_uvarint(cs.lens_slice, &lp)
							if !ok || l > u64(max(u32)) || l > cur_end - cur {
								return {}, ierr(.Bad_Stream, "str col len")
							}
							p[0] = {lo = cur, n = u32(l), kind = knd, role = .Value, spelling = sp_base}
							cur += l
							if check_b && !utf8_boundary_ok(doc_src, cur, cur_end) {
								return {}, ierr(.Bad_Utf8, "str col utf8 boundary")
							}
							p = p[stride_i:]
						}
					} else {
						nbm := raw_data(cs.null_bm)
						for r in r0 ..< r1 {
							if (nbm[r >> 3] & (u8(1) << u32(r & 7))) == 0 {
								p[0] = null_tok
							} else {
								l, ok := read_uvarint(cs.lens_slice, &lp)
								if !ok || l > u64(max(u32)) || l > cur_end - cur {
									return {}, ierr(.Bad_Stream, "str col len")
								}
								p[0] = {lo = cur, n = u32(l), kind = knd, role = .Value, spelling = sp_base}
								cur += l
								if check_b && !utf8_boundary_ok(doc_src, cur, cur_end) {
									return {}, ierr(.Bad_Utf8, "str col utf8 boundary")
								}
							}
							p = p[stride_i:]
						}
					}
					cs.data_cur = cur
					cs.lp = lp
				}

			case .Mixed:
				o_raw := cs.mixed_ops
				op_pos := cs.mixed_op_pos
				for r in r0 ..< r1 {
					if cs.has_nulls && (cs.null_bm[r >> 3] & (u8(1) << u32(r & 7)) == 0) {
						p[0] = null_tok
					} else {
						if op_pos >= len(o_raw) { return {}, ierr(.Bad_Stream, "mixed ops truncated") }
						vop := o_raw[op_pos]
						op_pos += 1
						if vop == OP_VAL_NULL { return {}, ierr(.Bad_Data, "null op in mixed non-null") }
						tok, tok_err := decode_scalar_op(vop, .Value, allow_dates, allow_tmpls, doc_src, o_raw, &op_pos, nil, &cs.ms_cur, cs.ms_end, cs.m_ascii, &cs.mb_cur, cs.mb_end, &cs.mn_cur, cs.mn_end, false, 0, 0)
						if tok_err.kind != .None { return {}, tok_err }
						p[0] = tok
					}
					p = p[stride_i:]
				}
				cs.mixed_op_pos = op_pos
			}
		}
	}

	// Verify every variable-length stream was consumed completely (no trailing garbage).
	for &cs in cols {
		#partial switch cs.enc {
		case .Str, .Bytes:
			if cs.lp != len(cs.lens_slice) || cs.data_cur != cs.data_end {
				return {}, ierr(.Bad_Stream, "str col trailing")
			}
		case .Mixed:
			if cs.mixed_op_pos != len(cs.mixed_ops) || cs.ms_cur != cs.ms_end || cs.mb_cur != cs.mb_end || cs.mn_cur != cs.mn_end {
				return {}, ierr(.Bad_Stream, "mixed trailing")
			}
		}
	}

	tab_ext, te_err := build_tabular_ext(
		doc_src, tables, keys, nrows, ncols, dups_b, delim, comment, dsv_flags, hash_seed, allocator,
	)
	if te_err.kind != .None {
		return {}, te_err
	}
	slots = tab_ext.slots

	src_end_out := u64(0)
	if !borrow {
		next := pad8(src_cur)
		if next > src_cap { return {}, ierr(.Bad_Stream, "tabular arena end") }
		if next > src_cur {
			runtime.mem_zero(raw_data(doc_src)[int(src_cur):], int(next - src_cur))
		}
		src_end_out = next
	}

	return Decoded_Tabular {
		nodes   = nodes,
		counts  = counts,
		tab_ext = tab_ext,
		src_end = src_end_out,
	}, {}
}

// Shared `Tabular_Ext` + slot table builder for `load_tabular` and `fetch_rows` (cold path).
@(private)
build_tabular_ext :: proc(
	doc_src: []u8,
	tables: []tape.Table,
	keys: []tape.Node,
	nrows, ncols: u32,
	dups_b, delim, comment, dsv_flags: u8,
	hash_seed: u64,
	allocator: runtime.Allocator,
) -> (tab_ext: tape.Tabular_Ext, err: Error) {
	slots_n, sok := tape.tabular_slots_len(int(ncols))
	if !sok {
		return {}, limit_err(.Nodes, "tabular slots")
	}
	slots: []u32
	if slots_n > 0 {
		sl, serr := make([]u32, slots_n, allocator)
		if serr != nil { return {}, ierr(.Out_Of_Memory, "tabular slots") }
		slots = sl
	}
	seed := hash_seed
	if seed == 0 {
		seed = tape.random_seed()
		if seed == 0 {
			seed = 0x517C_C1B7_2722_0A95 ~ (u64(nrows) << 17) ~ u64(ncols)
		}
	}
	repeat := tape.fill_tabular_slots(doc_src, &SPEC_FORMATS[.Bstury], keys, slots, seed)
	if tape.Duplicates(dups_b) == .Refuse && repeat >= 0 {
		if len(slots) > 0 { delete(slots, allocator) }
		return {}, ierr(.Bad_Data, "duplicate headers under dups=.Refuse")
	}
	tables[0] = tape.Table {
		node        = tape.ROOT,
		keys_lo     = 0,
		keys_n      = ncols,
		first_row   = 1 if nrows > 0 else 0,
		width       = ncols if nrows > 0 else 0,
		slots_lo    = 0,
		slots_len   = u32(slots_n),
		unique_keys = b32(ncols > 0 && repeat < 0),
	}
	return tape.Tabular_Ext {
		tables  = tables,
		keys    = keys,
		slots   = slots,
		seed    = seed,
		dups    = tape.Duplicates(dups_b),
		options = unpack_dsv_flags(delim, comment, dsv_flags),
	}, {}
}
