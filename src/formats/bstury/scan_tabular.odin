package bstury

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/core/tape"

// Demand-driven column- and row-range-pruned decoder for `STREAM_TABULAR`.
//
// Shares Phase 1 (`parse_tab_header`, `validate_tab_col_hdr`, `parse_tab_col_payload`) with `load_tabular.odin`.
// Keeps `scatter_tab_col_chunk` local so `load_tabular.odin` can inline its Phase 2 scatter loop without
// call-site instruction growth. Emits regular partial object rows ONLY when
// `1 + sel_rows * (1 + 2 * kept_cols) < want_nodes` (or `kept_cols == 0` / `sel_rows == 0`).
// Unkept columns and skipped row ranges are validated identically to `validate` unless `stop_early`
// is enabled under `.First` after every demanded column was matched.

@(private = "file")
Tab_Col_Span :: struct {
	col_flags: u8,
	enc:       Col_Encoding,
	dk:        tape.Date_Kind,
	key_is_pl: bool,
	key_u:     u64,
	key_off:   int,
	non_nulls: u32,
	cp_off:    int,
	cp_len:    int,
}

@(private = "file")
Tab_Keep_State :: struct {
	cs:       Col_State,
	key_node: tape.Node,
	orig_c:   int,
}

@(private = "file")
count_ones_prefix :: proc "contextless" (bm: []u8, nrows_prefix: int) -> u32 #no_bounds_check {
	if nrows_prefix <= 0 {
		return 0
	}
	full_bytes := nrows_prefix >> 3
	rem_bits := uint(nrows_prefix & 7)
	ones := u32(0)
	i := 0
	for ; i + 8 <= full_bytes; i += 8 {
		ones += u32(intrinsics.count_ones(intrinsics.unaligned_load((^u64)(raw_data(bm)[i:]))))
	}
	for ; i < full_bytes; i += 1 {
		ones += u32(intrinsics.count_ones(bm[i]))
	}
	if rem_bits > 0 {
		mask := u8((u16(1) << rem_bits) - 1)
		ones += u32(intrinsics.count_ones(bm[full_bytes] & mask))
	}
	return ones
}

// Advances and validates rows `[from_row ..< to_row)` of a kept column (`check_end = true` verifies exact
// consumption of variable-length streams on trailing skip). Validates `.Dict_Str` indices in skipped prefixes
// and bounds-checks `fast_1b_lens` against `cs.data_end`.
@(private = "file")
skip_tab_col_rows :: proc "contextless" (
	cs: ^Col_State,
	from_row, to_row: int,
	allow_dates, allow_tmpls: bool,
	doc_src: []u8,
	check_end: bool,
) -> Error #no_bounds_check {
	if to_row <= from_row && !check_end {
		return {}
	}
	nn_start := int(count_ones_prefix(cs.null_bm, from_row)) if cs.has_nulls else from_row
	nn_end := int(cs.non_nulls) if check_end else (int(count_ones_prefix(cs.null_bm, to_row)) if cs.has_nulls else to_row)
	rem_nn := nn_end - nn_start
	switch cs.enc {
	case .All_Null:
		return {}
	case .Bool:
		cs.k_pos = nn_end
	case .I32, .I64, .U64, .F32, .F64:
		if rem_nn > 0 {
			cs.num_lo += u64(rem_nn) * cs.num_elem_sz
		}
		cs.k_pos = nn_end
	case .Dict_Str:
		dcount := u32(len(cs.dict_nodes))
		idx_p := raw_data(cs.idx_slice)
		k := nn_start
		switch cs.idx_w {
		case 1:
			if dcount < 256 {
				for ; k < nn_end; k += 1 {
					if u32(idx_p[k]) >= dcount { return ierr(.Bad_Data, "dict col id") }
				}
			}
		case 2:
			for ; k < nn_end; k += 1 {
				if u32(intrinsics.unaligned_load((^u16le)(idx_p[k * 2:]))) >= dcount { return ierr(.Bad_Data, "dict col id") }
			}
		case 4:
			for ; k < nn_end; k += 1 {
				if u32(intrinsics.unaligned_load((^u32le)(idx_p[k * 4:]))) >= dcount { return ierr(.Bad_Data, "dict col id") }
			}
		}
		cs.k_pos = nn_end
	case .Str, .Bytes:
		cur := cs.data_cur
		cur_end := cs.data_end
		lp := cs.lp
		if cs.fast_1b_lens {
			lp_p := raw_data(cs.lens_slice)
			for i in lp ..< nn_end {
				cur += u64(lp_p[i])
			}
			if cur > cur_end || (check_end && cur != cur_end) {
				return ierr(.Bad_Stream, "str col trailing")
			}
			cs.data_cur = cur
			cs.lp = nn_end
			cs.k_pos = nn_end
			return {}
		}
		check_b := cs.knd != .Bytes && cs.sp_base & tape.SPELLING_ASCII == 0
		for _ in 0 ..< rem_nn {
			l, ok := read_uvarint(cs.lens_slice, &lp)
			if !ok || l > u64(max(u32)) || l > cur_end - cur {
				return ierr(.Bad_Stream, "str col len")
			}
			cur += l
			if check_b && !utf8_boundary_ok(doc_src, cur, cur_end) {
				return ierr(.Bad_Utf8, "str col utf8 boundary")
			}
		}
		if check_end && (lp != len(cs.lens_slice) || cur != cur_end) {
			return ierr(.Bad_Stream, "str col trailing")
		}
		cs.data_cur = cur
		cs.lp = lp
		cs.k_pos = nn_end
	case .Mixed:
		o_raw := cs.mixed_ops
		op_pos := cs.mixed_op_pos
		for _ in 0 ..< rem_nn {
			if op_pos >= len(o_raw) { return ierr(.Bad_Stream, "mixed ops truncated") }
			vop := o_raw[op_pos]
			op_pos += 1
			if vop == OP_VAL_NULL { return ierr(.Bad_Data, "null op in mixed non-null") }
			_, tok_err := decode_scalar_op(vop, .Value, allow_dates, allow_tmpls, doc_src, o_raw, &op_pos, nil, &cs.ms_cur, cs.ms_end, cs.m_ascii, &cs.mb_cur, cs.mb_end, &cs.mn_cur, cs.mn_end, false, 0, 0)
			if tok_err.kind != .None { return tok_err }
		}
		if check_end && (op_pos != len(o_raw) || cs.ms_cur != cs.ms_end || cs.mb_cur != cs.mb_end || cs.mn_cur != cs.mn_end) {
			return ierr(.Bad_Stream, "mixed trailing")
		}
		cs.mixed_op_pos = op_pos
		cs.k_pos = nn_end
	}
	return {}
}

@(private = "file")
estimate_kept_col_arena :: proc "contextless" (raw: []u8, sp: Tab_Col_Span, bm_len_u: u64) -> (need: u64, ok: bool) #no_bounds_check {
	add_chk :: #force_inline proc "contextless" (a, b: u64) -> (u64, bool) {
		if b > max(u64) - a { return 0, false }
		return a + b, true
	}
	if !sp.key_is_pl {
		need = sp.key_u
	}
	cp := raw[sp.cp_off : sp.cp_off + sp.cp_len]
	has_nulls := sp.col_flags & COL_FLAG_HAS_NULLS != 0
	cp_pos := int(bm_len_u) if (has_nulls && sp.enc != .All_Null) else 0
	if cp_pos > len(cp) {
		return 0, false
	}
	avail := u64(len(cp) - cp_pos)
	switch sp.enc {
	case .All_Null, .Bool:
	case .I32, .I64, .U64, .F32, .F64:
		elem_sz := u64(4) if (sp.enc == .I32 || sp.enc == .F32) else u64(8)
		nb := u64(sp.non_nulls) * elem_sz
		if nb > avail { return 0, false }
		need = pad8(need)
		need, ok = add_chk(need, nb)
		if !ok { return 0, false }
	case .Dict_Str:
		if avail < 9 { return 0, false }
		dl := u64(get_u32(cp, cp_pos + 5))
		if dl > avail - 9 { return 0, false }
		need, ok = add_chk(need, dl)
		if !ok { return 0, false }
	case .Str, .Bytes:
		if avail < 8 { return 0, false }
		bl := get_u64(cp, cp_pos)
		if bl > avail - 8 { return 0, false }
		need, ok = add_chk(need, bl)
		if !ok { return 0, false }
	case .Mixed:
		if avail < 32 { return 0, false }
		rem := avail - 32
		s_len := get_u64(cp, cp_pos + 0)
		b_len := get_u64(cp, cp_pos + 8)
		n_len := get_u64(cp, cp_pos + 16)
		if s_len > rem || b_len > rem - s_len || n_len > rem - s_len - b_len {
			return 0, false
		}
		need, ok = add_chk(need, s_len + b_len)
		if !ok { return 0, false }
		need = pad8(need)
		need, ok = add_chk(need, n_len)
		if !ok { return 0, false }
	}
	if need > max(u64) - 7 { return 0, false }
	return pad8(need), true
}

// Fused single-pass scatter for `kept_cols == 1 && !row_partial` (common `.[] | .col` projection).
// Returns `fused = false` for rare `.Mixed` or non-fast `.Str` columns.
@(private = "file")
scatter_1col_fused :: #force_inline proc "contextless" (
	cs: ^Col_State,
	nodes_p: [^]tape.Node,
	row_tok, knode: tape.Node,
	nrows: int,
	$CHECK_FAST_BOUNDS: bool,
) -> (fused: bool, err: Error) #no_bounds_check {
	p := nodes_p
	null_tok := tape.Node{kind = .Null, role = .Value}
	switch cs.enc {
	case .All_Null:
		for _ in 0 ..< nrows {
			p[0] = row_tok; p[1] = knode; p[2] = null_tok
			p = p[3:]
		}
		return true, {}
	case .Bool:
		vbm := raw_data(cs.val_bm)
		k := cs.k_pos
		if !cs.has_nulls {
			for _ in 0 ..< nrows {
				is_t := (vbm[k >> 3] & (u8(1) << u32(k & 7))) != 0
				p[0] = row_tok; p[1] = knode; p[2] = {kind = .True if is_t else .False, role = .Value}
				k += 1; p = p[3:]
			}
		} else {
			nbm := raw_data(cs.null_bm)
			for r in 0 ..< nrows {
				v := null_tok
				if (nbm[r >> 3] & (u8(1) << u32(r & 7))) != 0 {
					is_t := (vbm[k >> 3] & (u8(1) << u32(k & 7))) != 0
					v = {kind = .True if is_t else .False, role = .Value}
					k += 1
				}
				p[0] = row_tok; p[1] = knode; p[2] = v
				p = p[3:]
			}
		}
		cs.k_pos = k
		return true, {}
	case .I32, .I64, .U64, .F32, .F64:
		lo := cs.num_lo
		esz := cs.num_elem_sz
		n32 := u32(esz)
		nsp := cs.num_sp
		if !cs.has_nulls {
			for _ in 0 ..< nrows {
				p[0] = row_tok; p[1] = knode; p[2] = {lo = lo, n = n32, kind = .Number, role = .Value, spelling = nsp}
				lo += esz; p = p[3:]
			}
		} else {
			nbm := raw_data(cs.null_bm)
			for r in 0 ..< nrows {
				v := null_tok
				if (nbm[r >> 3] & (u8(1) << u32(r & 7))) != 0 {
					v = {lo = lo, n = n32, kind = .Number, role = .Value, spelling = nsp}
					lo += esz
				}
				p[0] = row_tok; p[1] = knode; p[2] = v
				p = p[3:]
			}
		}
		cs.num_lo = lo
		return true, {}
	case .Dict_Str:
		dn := raw_data(cs.dict_nodes)
		dcount := u32(len(cs.dict_nodes))
		idx_p := raw_data(cs.idx_slice)
		k := cs.k_pos
		if !cs.has_nulls {
			switch cs.idx_w {
			case 1:
				for _ in 0 ..< nrows {
					id := u32(idx_p[k]); k += 1
					if intrinsics.expect(id >= dcount, false) { return true, ierr(.Bad_Data, "dict col id") }
					p[0] = row_tok; p[1] = knode; p[2] = dn[id]
					p = p[3:]
				}
			case 2:
				for _ in 0 ..< nrows {
					id := u32(intrinsics.unaligned_load((^u16le)(idx_p[k * 2:]))); k += 1
					if intrinsics.expect(id >= dcount, false) { return true, ierr(.Bad_Data, "dict col id") }
					p[0] = row_tok; p[1] = knode; p[2] = dn[id]
					p = p[3:]
				}
			case 4:
				for _ in 0 ..< nrows {
					id := u32(intrinsics.unaligned_load((^u32le)(idx_p[k * 4:]))); k += 1
					if intrinsics.expect(id >= dcount, false) { return true, ierr(.Bad_Data, "dict col id") }
					p[0] = row_tok; p[1] = knode; p[2] = dn[id]
					p = p[3:]
				}
			}
			cs.k_pos = k
			return true, {}
		}
		return false, {}
	case .Str, .Bytes:
		if !cs.fast_1b_lens {
			return false, {}
		}
		knd := cs.knd
		sp_base := cs.sp_base
		cur := cs.data_cur
		lp_p := raw_data(cs.lens_slice)[cs.lp:]
		i := 0
		for ; i + 4 <= nrows; i += 4 {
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
			p[0] = row_tok; p[1] = knode; p[2] = {lo = c0, n = l0, kind = knd, role = .Value, spelling = sp_base}
			p[3] = row_tok; p[4] = knode; p[5] = {lo = c1, n = l1, kind = knd, role = .Value, spelling = sp_base}
			p[6] = row_tok; p[7] = knode; p[8] = {lo = c2, n = l2, kind = knd, role = .Value, spelling = sp_base}
			p[9] = row_tok; p[10] = knode; p[11] = {lo = c3, n = l3, kind = knd, role = .Value, spelling = sp_base}
			p = p[12:]
		}
		for ; i < nrows; i += 1 {
			l := u32(lp_p[i])
			p[0] = row_tok; p[1] = knode; p[2] = {lo = cur, n = l, kind = knd, role = .Value, spelling = sp_base}
			cur += u64(l)
			p = p[3:]
		}
		when CHECK_FAST_BOUNDS {
			if cur > cs.data_end {
				return true, ierr(.Bad_Stream, "str col len")
			}
		}
		cs.data_cur = cur
		cs.lp += nrows
		return true, {}
	case .Mixed:
		return false, {}
	}
	return false, {}
}

@(private = "file")
scatter_tab_col_chunk :: #force_inline proc "contextless" (
	cs: ^Col_State,
	p_in: [^]tape.Node,
	stride_i, r0, r1: int,
	allow_dates, allow_tmpls: bool,
	doc_src: []u8,
	$CHECK_FAST_BOUNDS: bool,
) -> Error #no_bounds_check {
	p := p_in
	null_tok := tape.Node{kind = .Null, role = .Value}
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
						if intrinsics.expect(id >= dcount, false) { return ierr(.Bad_Data, "dict col id") }
						p[0] = dn[id]
						p = p[stride_i:]
					}
				}
			case 2:
				for _ in r0 ..< r1 {
					id := u32(intrinsics.unaligned_load((^u16le)(idx_p[k * 2:]))); k += 1
					if intrinsics.expect(id >= dcount, false) { return ierr(.Bad_Data, "dict col id") }
					p[0] = dn[id]
					p = p[stride_i:]
				}
			case 4:
				for _ in r0 ..< r1 {
					id := u32(intrinsics.unaligned_load((^u32le)(idx_p[k * 4:]))); k += 1
					if intrinsics.expect(id >= dcount, false) { return ierr(.Bad_Data, "dict col id") }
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
					if intrinsics.expect(id >= dcount, false) { return ierr(.Bad_Data, "dict col id") }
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
			lp_p := raw_data(cs.lens_slice)[cs.lp:]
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
			when CHECK_FAST_BOUNDS {
				if cur > cs.data_end {
					return ierr(.Bad_Stream, "str col len")
				}
			}
			cs.data_cur = cur
			cs.lp += count
		} else {
			cur_end := cs.data_end
			lp := cs.lp
			check_b := knd != .Bytes && sp_base & tape.SPELLING_ASCII == 0
			if !cs.has_nulls {
				for _ in r0 ..< r1 {
					l, ok := read_uvarint(cs.lens_slice, &lp)
					if !ok || l > u64(max(u32)) || l > cur_end - cur {
						return ierr(.Bad_Stream, "str col len")
					}
					p[0] = {lo = cur, n = u32(l), kind = knd, role = .Value, spelling = sp_base}
					cur += l
					if check_b && !utf8_boundary_ok(doc_src, cur, cur_end) {
						return ierr(.Bad_Utf8, "str col utf8 boundary")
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
							return ierr(.Bad_Stream, "str col len")
						}
						p[0] = {lo = cur, n = u32(l), kind = knd, role = .Value, spelling = sp_base}
						cur += l
						if check_b && !utf8_boundary_ok(doc_src, cur, cur_end) {
							return ierr(.Bad_Utf8, "str col utf8 boundary")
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
				if op_pos >= len(o_raw) { return ierr(.Bad_Stream, "mixed ops truncated") }
				vop := o_raw[op_pos]
				op_pos += 1
				if vop == OP_VAL_NULL { return ierr(.Bad_Data, "null op in mixed non-null") }
				tok, tok_err := decode_scalar_op(vop, .Value, allow_dates, allow_tmpls, doc_src, o_raw, &op_pos, nil, &cs.ms_cur, cs.ms_end, cs.m_ascii, &cs.mb_cur, cs.mb_end, &cs.mn_cur, cs.mn_end, false, 0, 0)
				if tok_err.kind != .None { return tok_err }
				p[0] = tok
			}
			p = p[stride_i:]
		}
		cs.mixed_op_pos = op_pos
	}
	return {}
}

@(private)
scan_tabular_stream :: proc(
	file_data: []u8,
	ts: ^Stream_Slot,
	zmeta: ^Zstd_Slot,
	node_count: u32,
	count_overflow: u32,
	doc_flags: u32,
	doc_dups: tape.Duplicates,
	opts_dups: tape.Duplicates,
	demand: ^tape.Demand,
	read: tape.Read_Options,
	borrow_file: bool,
	adopt_tab: bool,
	lim: Load_Limits,
	allocator: runtime.Allocator,
) -> (doc: tape.Document, handled: bool, stopped: bool, used_nodes: u32, used_arena: u64, err: Error) #no_bounds_check {
	raw := ts.raw
	hdr, herr := parse_tab_header(raw, node_count, count_overflow, lim, false)
	if herr.kind != .None {
		return {}, false, false, 0, 0, herr
	}
	nrows := hdr.nrows
	ncols := hdr.ncols
	tab_dups := tape.Duplicates(hdr.dups_b)
	if tab_dups == .Group {
		return {}, false, false, 0, 0, {}
	}
	doc_fmt := format_for(doc_dups, doc_flags & DOC_FLAG_FOLD_CSS != 0, doc_flags & DOC_FLAG_EXT_TAGS != 0, doc_flags & DOC_FLAG_PLAIN_EXPRS != 0)
	eff_dups := tab_dups if (tab_dups == .First || tab_dups == .Last) else tape.read_dups(doc_fmt, opts_dups)
	if eff_dups == .Group {
		return {}, false, false, 0, 0, {}
	}

	allow_dates := doc_flags & DOC_FLAG_DATES != 0
	allow_tmpls := doc_flags & DOC_FLAG_TEMPLATES != 0
	bm_len_u := (u64(nrows) + 7) / 8

	// Compute row range `[row_lo, row_hi)`.
	root := &demand.nodes[0]
	re := demand.edges[root.edges]
	rn := &demand.nodes[re.to]
	row_lo, row_hi: i64
	row_partial := false
	oob_index := false
	rows_i64 := i64(nrows)
	#partial switch s in re.step {
	case tape.All:
		if s.limit > 0 {
			row_lo = 0
			row_hi = min(i64(s.limit), rows_i64)
			row_partial = row_hi < rows_i64
		} else {
			row_lo = 0
			row_hi = rows_i64
		}
	case tape.Index:
		if idx, ok := tape.index_in(i64(s), u64(nrows)); ok {
			row_lo = i64(idx)
			row_hi = row_lo + 1
		} else {
			row_lo, row_hi = 0, 0
			oob_index = true
		}
		row_partial = true
	case tape.Slice:
		lo, hi := tape.slice_bounds(s, rows_i64)
		if lo < hi {
			row_lo, row_hi = lo, hi
		} else {
			row_lo, row_hi = 0, 0
		}
		row_partial = true
	}
	sel_rows := int(max(row_hi - row_lo, 0))

	// Stack-inline small scratch slices (drops typical allocations from 8 -> 3).
	spans_inline: [32]Tab_Col_Span = ---
	spans: []Tab_Col_Span
	spans_heap := false
	defer if spans_heap { delete(spans, allocator) }
	if ncols <= 32 {
		spans = spans_inline[:int(ncols)]
	} else {
		sp_h, sperr := make([]Tab_Col_Span, int(ncols), allocator)
		if sperr != nil { return {}, false, false, 0, 0, ierr(.Out_Of_Memory, "tabular scan spans") }
		spans = sp_h
		spans_heap = true
	}

	picks_inline: [32]tape.Flat_Pick = ---
	picks: []tape.Flat_Pick
	picks_heap := false
	defer if picks_heap { delete(picks, allocator) }
	if rn.n_edges <= 32 {
		picks = picks_inline[:int(rn.n_edges)]
	} else {
		pk_h, perr := make([]tape.Flat_Pick, int(rn.n_edges), allocator)
		if perr != nil { return {}, false, false, 0, 0, ierr(.Out_Of_Memory, "tabular scan picks") }
		picks = pk_h
		picks_heap = true
	}

	for i in 0 ..< int(rn.n_edges) {
		ce := demand.edges[rn.edges + u32(i)]
		to := &demand.nodes[ce.to]
		picks[i] = {name = string(ce.step.(tape.Name)), col_idx = -1, path_lo = to.ends, path_n = to.n_ends}
	}

	pos := 12
	rlen := len(raw)
	for c in 0 ..< int(ncols) {
		col_flags, enc, dk, ch_err := validate_tab_col_hdr(raw, &pos, allow_dates, allow_tmpls)
		if ch_err.kind != .None { return {}, false, false, 0, 0, ch_err }
		key_u, kok := read_uvarint(raw, &pos)
		if !kok { return {}, false, false, 0, 0, ierr(.Bad_Stream, "col key varint") }
		key_is_pl := col_flags & COL_FLAG_PLACED != 0
		key_off := pos
		if key_is_pl {
			if key_u == 0 || key_u > u64(max(u32)) { return {}, false, false, 0, 0, ierr(.Bad_Data, "col placed id") }
		} else {
			if key_u > u64(max(u32)) || key_u > u64(rlen - pos) { return {}, false, false, 0, 0, ierr(.Bad_Stream, "col key bounds") }
			pos += int(key_u)
		}
		if rlen - pos < 12 { return {}, false, false, 0, 0, ierr(.Bad_Stream, "col meta truncated") }
		non_nulls := get_u32(raw, pos)
		col_payload_len := get_u64(raw, pos + 4)
		pos += 12
		if non_nulls > nrows || col_payload_len > u64(rlen - pos) {
			return {}, false, false, 0, 0, ierr(.Bad_Stream, "col payload bounds")
		}
		spans[c] = {
			col_flags = col_flags, enc = enc, dk = dk,
			key_is_pl = key_is_pl, key_u = key_u, key_off = key_off,
			non_nulls = non_nulls, cp_off = pos, cp_len = int(col_payload_len),
		}
		pos += int(col_payload_len)
	}
	if pos != rlen {
		return {}, false, false, 0, 0, ierr(.Bad_Stream, "tabular trailing bytes")
	}

	// Enforce `.Refuse` header uniqueness when the table declares `.Refuse`.
	if tab_dups == .Refuse && ncols > 1 {
		if ncols > 256 {
			return {}, false, false, 0, 0, {}
		}
		buf_a: [48]u8 = ---
		buf_b: [48]u8 = ---
		for i in 0 ..< int(ncols) {
			si := spans[i]
			ki := tape.Node{lo = si.key_u if si.key_is_pl else u64(si.key_off), n = 0 if si.key_is_pl else u32(si.key_u), kind = .String, role = .Key, spelling = (tape.SPELLING_PLACED | tape.SPELLING_DECODE) if si.key_is_pl else 0}
			ti, ok_i := key_text_of(raw, ki, &buf_a)
			if !ok_i { return {}, false, false, 0, 0, ierr(.Bad_Data, "col key decode") }
			for j in i + 1 ..< int(ncols) {
				sj := spans[j]
				kj := tape.Node{lo = sj.key_u if sj.key_is_pl else u64(sj.key_off), n = 0 if sj.key_is_pl else u32(sj.key_u), kind = .String, role = .Key, spelling = (tape.SPELLING_PLACED | tape.SPELLING_DECODE) if sj.key_is_pl else 0}
				tj, ok_j := key_text_of(raw, kj, &buf_b)
				if !ok_j { return {}, false, false, 0, 0, ierr(.Bad_Data, "col key decode") }
				if ti == tj {
					return {}, false, false, 0, 0, ierr(.Bad_Data, "duplicate headers under dups=.Refuse")
				}
			}
		}
	}

	kbuf: [48]u8 = ---
	for c in 0 ..< int(ncols) {
		sp := spans[c]
		kn := tape.Node{
			lo       = sp.key_u if sp.key_is_pl else u64(sp.key_off),
			n        = 0 if sp.key_is_pl else u32(sp.key_u),
			kind     = .String,
			role     = .Key,
			spelling = (tape.SPELLING_PLACED | tape.SPELLING_DECODE) if sp.key_is_pl else 0,
		}
		kstr, kok := key_text_of(raw, kn, &kbuf)
		if !kok { continue }
		for &pk in picks {
			if pk.name == kstr {
				if pk.col_idx < 0 || eff_dups == .Last {
					pk.col_idx = c
				}
			}
		}
	}

	kept_cols := 0
	missing_cols := 0
	missing_name_bytes := 0
	ans_per_row := 0
	in_schema_order := true
	last_ci := -1
	for &pk, pi in picks {
		ans_per_row += int(pk.path_n)
		if pk.col_idx >= 0 {
			dup_pick := false
			for j := 0; j < pi; j += 1 {
				if picks[j].col_idx == pk.col_idx {
					dup_pick = true
					break
				}
			}
			if !dup_pick {
				if pk.col_idx <= last_ci { in_schema_order = false }
				last_ci = pk.col_idx
				kept_cols += 1
			}
		} else {
			missing_cols += 1
			missing_name_bytes += len(pk.name)
		}
	}
	if kept_cols != int(ncols) {
		in_schema_order = false
	}

	// Strict node-count cost guard.
	pruned_nodes_u64 := u64(1) + u64(sel_rows) * (u64(1) + 2 * u64(kept_cols))
	if sel_rows > 0 && kept_cols > 0 && pruned_nodes_u64 >= hdr.want_nodes {
		return {}, false, false, 0, 0, {}
	}
	if pruned_nodes_u64 > u64(lim.max_nodes) || pruned_nodes_u64 > u64(max(int) / size_of(tape.Node)) {
		return {}, false, false, 0, 0, limit_err(.Nodes, "tabular scan nodes")
	}

	km_inline: [32]int = ---
	keep_map: []int
	km_heap := false
	defer if km_heap { delete(keep_map, allocator) }
	if ncols <= 32 {
		keep_map = km_inline[:int(ncols)]
	} else {
		km_h, kmerr := make([]int, int(ncols), allocator)
		if kmerr != nil { return {}, false, false, 0, 0, ierr(.Out_Of_Memory, "keep map") }
		keep_map = km_h
		km_heap = true
	}
	for i in 0 ..< int(ncols) { keep_map[i] = -1 }

	ks_inline: [16]Tab_Keep_State = ---
	kept_states: []Tab_Keep_State
	ks_heap := false
	defer {
		for &ks in kept_states {
			if len(ks.cs.dict_nodes) > 0 { delete(ks.cs.dict_nodes, allocator) }
		}
		if ks_heap { delete(kept_states, allocator) }
	}
	if kept_cols <= 16 {
		kept_states = ks_inline[:kept_cols]
	} else {
		ks_h, kserr := make([]Tab_Keep_State, kept_cols, allocator)
		if kserr != nil { return {}, false, false, 0, 0, ierr(.Out_Of_Memory, "kept col states") }
		kept_states = ks_h
		ks_heap = true
	}
	for &ks in kept_states { ks = {} }

	ki_next := 0
	for &pk in picks {
		if pk.col_idx >= 0 && keep_map[pk.col_idx] < 0 {
			keep_map[pk.col_idx] = ki_next
			kept_states[ki_next].orig_c = pk.col_idx
			ki_next += 1
		}
	}

	can_stop := read.stop_early && eff_dups == .First && missing_cols == 0 && row_hi < rows_i64
	can_stop_cols := read.stop_early && eff_dups == .First && missing_cols == 0
	last_kept_col := -1
	for c in 0 ..< int(ncols) {
		if keep_map[c] >= 0 { last_kept_col = c }
	}
	if can_stop_cols && last_kept_col + 1 < int(ncols) {
		stopped = true
	}

	borrow_src := borrow_file
	owns_src := false
	doc_src: []u8
	kept_arena_bytes := u64(0)
	if borrow_src {
		doc_src = file_data
	} else if adopt_tab {
		doc_src = ts.raw
		ts.owned = false
		zmeta.owned_cap = 0
		owns_src = true
		kept_arena_bytes = u64(len(doc_src))
	} else {
		for &ks in kept_states {
			est, eok := estimate_kept_col_arena(raw, spans[ks.orig_c], bm_len_u)
			if !eok { return {}, false, false, 0, 0, ierr(.Bad_Stream, "col arena estimate") }
			if est > lim.max_arena_bytes || kept_arena_bytes > lim.max_arena_bytes - est {
				return {}, false, false, 0, 0, limit_err(.Memory, "arena_bytes")
			}
			kept_arena_bytes += est
		}
		if kept_arena_bytes > 0 {
			raw_src, serr := tape.alloc_exact(int(kept_arena_bytes), 8, allocator)
			if serr != nil { return {}, false, false, 0, 0, ierr(.Out_Of_Memory, "scan tabular arena") }
			doc_src = raw_src
			owns_src = true
		}
	}
	defer if err.kind != .None && owns_src && len(doc_src) > 0 {
		delete(doc_src, allocator)
	}

	// Phase 1: Validate unkept columns via shared `parse_tab_col_payload(..., VALIDATE = true)` and prepare kept columns.
	src_cur := u64(0)
	tab_file_off := ts.file_off if borrow_src else u64(0)
	src_cap := u64(len(doc_src))
	for c in 0 ..< int(ncols) {
		sp := spans[c]
		if can_stop_cols && c > last_kept_col {
			break
		}
		ki := keep_map[c]
		cp := raw[sp.cp_off : sp.cp_off + sp.cp_len]
		if ki < 0 || sel_rows == 0 {
			if !sp.key_is_pl {
				kb := raw[sp.key_off : sp.key_off + int(sp.key_u)]
				if valid, _ := kernel.utf8_valid(kb); !valid {
					return {}, false, false, 0, 0, ierr(.Bad_Utf8, "col key utf8")
				}
			}
			verr := parse_tab_col_payload(nil, cp, sp.enc, sp.col_flags, sp.dk, nrows, sp.non_nulls, bm_len_u, allow_dates, allow_tmpls, true, 0, nil, &src_cur, lim, allocator, true)
			if verr.kind != .None { return {}, false, false, 0, 0, verr }
			continue
		}
		// Prepare column header key node.
		kn: tape.Node
		if sp.key_is_pl {
			kn = tape.Node{lo = sp.key_u, n = 0, kind = .String, role = .Key, spelling = tape.SPELLING_PLACED | tape.SPELLING_DECODE}
		} else {
			kb := raw[sp.key_off : sp.key_off + int(sp.key_u)]
			valid, key_ascii := kernel.utf8_valid(kb)
			if !valid { return {}, false, false, 0, 0, ierr(.Bad_Utf8, "col key utf8") }
			lo: u64
			if borrow_src || adopt_tab {
				lo = tab_file_off + u64(sp.key_off)
			} else {
				if sp.key_u > src_cap - src_cur { return {}, false, false, 0, 0, ierr(.Bad_Stream, "col key arena") }
				lo = src_cur
				if len(kb) > 0 { copy(doc_src[int(lo):], kb) }
				src_cur += sp.key_u
			}
			kn = tape.Node{lo = lo, n = u32(sp.key_u), kind = .String, role = .Key, spelling = tape.SPELLING_ASCII if key_ascii else 0}
		}
		perr_col := parse_tab_col_payload(&kept_states[ki].cs, cp, sp.enc, sp.col_flags, sp.dk, nrows, sp.non_nulls, bm_len_u, allow_dates, allow_tmpls, borrow_src || adopt_tab, tab_file_off + u64(sp.cp_off), doc_src, &src_cur, lim, allocator, false)
		if perr_col.kind != .None {
			return {}, false, false, 0, 0, perr_col
		}
		kept_states[ki].key_node = kn
		if row_lo > 0 {
			if aerr := skip_tab_col_rows(&kept_states[ki].cs, 0, int(row_lo), allow_dates, allow_tmpls, doc_src, false); aerr.kind != .None {
				return {}, false, false, 0, 0, aerr
			}
		}
	}
	if !borrow_src && !adopt_tab && src_cur < kept_arena_bytes {
		runtime.mem_zero(raw_data(doc_src)[int(src_cur):], int(kept_arena_bytes - src_cur))
	}

	// Prepare `Partial` counts.
	n_paths := len(demand.paths)
	ans_rows := 1 if oob_index else sel_rows
	if (ans_per_row > 0 && u64(ans_rows) > u64(max(int)) / u64(ans_per_row)) ||
	   (missing_cols > 0 && u64(sel_rows) > u64(max(int)) / u64(missing_cols)) ||
	   (missing_name_bytes > 0 && u64(sel_rows) > u64(max(int)) / u64(missing_name_bytes)) {
		return {}, false, false, 0, 0, limit_err(.Memory, "partial overflow")
	}
	total_answers := ans_rows * ans_per_row
	total_kept := sel_rows if row_partial else 0
	total_missing := sel_rows * missing_cols
	total_mnames := sel_rows * missing_name_bytes
	need_counts := (1 if nrows >= u32(tape.MAX_CHILDREN) else 0) + (sel_rows if ncols >= u32(tape.MAX_CHILDREN) else 0)

	if u64(total_answers) * size_of(u64) + u64(total_kept) * size_of(type_of(tape.Partial{}.kept[0])) + u64(total_missing) * 12 + u64(total_mnames) > lim.max_arena_bytes {
		return {}, false, false, 0, 0, limit_err(.Memory, "partial budget")
	}

	total_nodes := int(pruned_nodes_u64)
	nodes_raw, nerr := tape.alloc_exact(total_nodes * size_of(tape.Node), align_of(tape.Node), allocator)
	if nerr != nil { return {}, false, false, 0, 0, ierr(.Out_Of_Memory, "scan tabular nodes") }
	nodes := ([^]tape.Node)(raw_data(nodes_raw))[:total_nodes]
	defer if err.kind != .None { free(raw_data(nodes), allocator) }

	partial, part_err := tape.partial_block(n_paths, total_answers, total_kept, total_missing, total_mnames, eff_dups, allocator)
	if part_err != nil { return {}, false, false, 0, 0, ierr(.Out_Of_Memory, "scan tabular partial") }
	partial.facts = demand.facts
	defer if err.kind != .None { free(partial, allocator) }

	counts: []tape.Child_Count
	if need_counts > 0 {
		craw, cerr := tape.alloc_exact(need_counts * size_of(tape.Child_Count), align_of(tape.Child_Count), allocator)
		if cerr != nil { return {}, false, false, 0, 0, ierr(.Out_Of_Memory, "scan tabular counts") }
		counts = ([^]tape.Child_Count)(raw_data(craw))[:need_counts]
		ci_w := 0
		if nrows >= u32(tape.MAX_CHILDREN) {
			counts[ci_w] = {node = tape.ROOT, count = nrows}
			ci_w += 1
		}
		if ncols >= u32(tape.MAX_CHILDREN) {
			row_stride := 1 + 2 * kept_cols
			for ri in 0 ..< sel_rows {
				counts[ci_w] = {node = tape.Node_Index(1 + ri * row_stride), count = ncols}
				ci_w += 1
			}
		}
	}
	defer if err.kind != .None && raw_data(counts) != nil { free(raw_data(counts), allocator) }

	root_sp := u16(min(nrows, u32(tape.MAX_CHILDREN)))
	if row_partial { root_sp |= tape.CONTAINER_PARTIAL }
	nodes[0] = {n = u32(total_nodes), kind = .Array, role = .Value, spelling = root_sp}

	row_sp := u16(min(ncols, u32(tape.MAX_CHILDREN)))
	if !in_schema_order { row_sp |= tape.CONTAINER_PARTIAL }
	row_stride := 1 + 2 * kept_cols
	row_tok := tape.Node{n = u32(row_stride), kind = .Object, role = .Value, spelling = row_sp}
	nodes_p := raw_data(nodes)

	pc_inline: [32]u32
	path_counts: []u32
	pc_heap := false
	defer if pc_heap { delete(path_counts, allocator) }
	if n_paths <= 32 {
		path_counts = pc_inline[:n_paths]
	} else {
		pc_h, pcerr := make([]u32, n_paths, allocator)
		if pcerr != nil { return {}, false, false, 0, 0, ierr(.Out_Of_Memory, "scan path counts") }
		path_counts = pc_h
		pc_heap = true
	}
	tape.init_partial_starts(demand, picks, u32(ans_rows), partial, path_counts)

	if oob_index {
		tape.fill_oob_missing(demand, picks, partial, path_counts)
	}

	// Phase 2: Fused 1-col fast path or adaptive L1D-tiled scatter over `[row_lo ..< row_hi)`.
	r_start := int(row_lo)
	r_end_total := int(row_hi)
	fused_done := false
	if kept_cols == 1 && !row_partial && sel_rows > 0 {
		ks := &kept_states[0]
		if can_stop {
			fused_done, err = scatter_1col_fused(&ks.cs, nodes_p[1:], row_tok, ks.key_node, sel_rows, true)
		} else {
			fused_done, err = scatter_1col_fused(&ks.cs, nodes_p[1:], row_tok, ks.key_node, sel_rows, false)
		}
		if err.kind != .None { return {}, false, false, 0, 0, err }
	}
	if !fused_done && sel_rows > 0 {
		chunk_rows := clamp(65536 / max(row_stride * size_of(tape.Node), 1), 64, TAB_CHUNK_ROWS)
		w := 1
		kept_w := 0
		miss_w := 0
		mname_w := 0
		for r0 := r_start; r0 < r_end_total; r0 += chunk_rows {
			r1 := min(r0 + chunk_rows, r_end_total)
			chunk_n := r1 - r0
			rp := nodes_p[w:]
			if row_partial {
				for r in r0 ..< r1 {
					rp[0] = row_tok
					partial.kept[kept_w] = {node = tape.Node_Index(w + (r - r0) * row_stride), index = u32(r)}
					kept_w += 1
					rp = rp[row_stride:]
				}
			} else {
				for _ in r0 ..< r1 {
					rp[0] = row_tok
					rp = rp[row_stride:]
				}
			}
			for &ks, ki in kept_states {
				knode := ks.key_node
				pk := nodes_p[w + 1 + 2 * ki:]
				for _ in r0 ..< r1 {
					pk[0] = knode
					pk = pk[row_stride:]
				}
				serr: Error
				if can_stop {
					serr = scatter_tab_col_chunk(&ks.cs, nodes_p[w + 2 + 2 * ki:], row_stride, r0, r1, allow_dates, allow_tmpls, doc_src, true)
				} else {
					serr = scatter_tab_col_chunk(&ks.cs, nodes_p[w + 2 + 2 * ki:], row_stride, r0, r1, allow_dates, allow_tmpls, doc_src, false)
				}
				if serr.kind != .None { return {}, false, false, 0, 0, serr }
			}
			if missing_cols > 0 {
				for ri in 0 ..< chunk_n {
					row_n := tape.Node_Index(w + ri * row_stride)
					for &pk in picks {
						if pk.col_idx >= 0 { continue }
						copy(partial.names[mname_w:], pk.name)
						partial.missing[miss_w] = {node = row_n, lo = u32(mname_w), n = u32(len(pk.name))}
						miss_w += 1
						mname_w += len(pk.name)
					}
				}
			}
			w += chunk_n * row_stride
		}
	}

	// Hoisted 4x-unrolled `partial.answers` population (runs once per pick outside the tile loop).
	if sel_rows > 0 {
		for &pk in picks {
			is_found := pk.col_idx >= 0
			out_kind := tape.Presence.Found if is_found else tape.Presence.Missing
			base_node := (3 + 2 * keep_map[pk.col_idx]) if is_found else 1
			for pi in pk.path_lo ..< pk.path_lo + pk.path_n {
				p := demand.ends[pi]
				ap := raw_data(partial.answers)[path_counts[p]:]
				vn := base_node
				s2 := row_stride * 2
				s3 := row_stride * 3
				s4 := row_stride * 4
				i := 0
				for ; i + 4 <= sel_rows; i += 4 {
					ap[0] = {node = tape.Node_Index(vn), outcome = out_kind}
					ap[1] = {node = tape.Node_Index(vn + row_stride), outcome = out_kind}
					ap[2] = {node = tape.Node_Index(vn + s2), outcome = out_kind}
					ap[3] = {node = tape.Node_Index(vn + s3), outcome = out_kind}
					vn += s4
					ap = ap[4:]
				}
				for ; i < sel_rows; i += 1 {
					ap[0] = {node = tape.Node_Index(vn), outcome = out_kind}
					vn += row_stride
					ap = ap[1:]
				}
				path_counts[p] += u32(sel_rows)
			}
		}
	}

	// Goal 1: validate trailing rows `[row_hi ..< nrows)` unless `read.stop_early` allows stopping.
	if sel_rows > 0 {
		if can_stop {
			stopped = true
		} else {
			for &ks in kept_states {
				if terr := skip_tab_col_rows(&ks.cs, r_end_total, int(nrows), allow_dates, allow_tmpls, doc_src, true); terr.kind != .None {
					return {}, false, false, 0, 0, terr
				}
			}
		}
	}

	tflags := tape_flags_from_doc(doc_flags)
	if owns_src { tflags += {.Owns_Src} }
	if stopped  { tflags += {.Stopped} }
	present := tape.Facts{}
	if doc_flags & DOC_FLAG_DATES != 0     { present += {.Tag} }
	if doc_flags & DOC_FLAG_TEMPLATES != 0 { present += {.Template_Syntax} }
	doc = tape.Document {
		src        = doc_src,
		nodes      = nodes,
		counts     = counts,
		present    = present,
		flags      = tflags,
		format     = doc_fmt,
		partial    = partial,
		root_close = u64(len(doc_src)) if (borrow_src || adopt_tab) else src_cur,
		allocator  = allocator,
	}
	return doc, true, stopped, u32(total_nodes), kept_arena_bytes, {}
}
