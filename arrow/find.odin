package arrow

import "base:intrinsics"
import "stury:lib/core/tape"

// O(1) random-access zero-copy `find` over Apache Arrow IPC File & Stream buffers.

@(require_results)
find :: proc(
	src: []u8,
	path: []tape.Step,
	spec := Spec.File,
	read := tape.Read_Options{},
	opts := Options{},
	allocator := context.allocator,
) -> (ans: tape.Span_Answer, err: tape.Error) {
	_ = read
	if spec > max(Spec) {
		return {}, tape.Bad_Option{"spec"}
	}
	f := &FORMATS[spec]
	if e := tape.options_refused(f, opts); e != nil {
		return {}, e
	}
	if !tape.path_dups(f, opts) {
		return {}, tape.Bad_Option{"dups"}
	}
	if opts.pieces != nil {
		return {}, tape.Bad_Option{"pieces"}
	}

	info := parse_metadata(src, spec, allocator, tape.read_depth(opts), opts.budget) or_return
	defer destroy_file_info(&info)

	check_fields_utf8(info.schema.fields, .Invalid_Utf8 in opts.tolerate, nil) or_return
	if opts.dups == .Refuse {
		if dup_at, has_dup := find_duplicate_column(&info.schema); has_dup {
			return {}, fault_at(dup_at, .Duplicate_Column)
		}
	}

	if len(path) == 0 {
		return {lo = 0, hi = u64(len(src)), kind = .Array, outcome = .Found}, nil
	}

	row_idx: i64
	#partial switch s0 in path[0] {
	case tape.Index:
		resolved, ok := tape.index_in(i64(s0), u64(info.num_rows))
		if !ok {
			return {outcome = .Missing}, nil
		}
		row_idx = i64(resolved)
	case tape.All:
		if info.num_rows == 0 {
			return {outcome = .Missing}, nil
		}
		row_idx = 0
	case tape.Slice:
		lo := i64(s0.lo)
		if lo < 0 { lo = max(info.num_rows + lo, 0) }
		hi := info.num_rows
		if h, ok := s0.hi.?; ok {
			hi = i64(h)
			if hi < 0 { hi = max(info.num_rows + hi, 0) }
		}
		if lo >= min(hi, info.num_rows) {
			return {outcome = .Missing}, nil
		}
		row_idx = lo
	case tape.Name:
		return {kind = .Array, outcome = .Wrong_Kind}, nil
	case:
		return {}, tape.Bad_Option{"path"}
	}

	target_bi := -1
	local_row := 0
	acc := i64(0)
	for &rb, bi in info.batches {
		if row_idx < acc + rb.length {
			if row_idx - acc > i64(max(int)) {
				return {}, tape.Exceeded{at = rb.body_offset, kind = .Nodes}
			}
			target_bi = bi
			local_row = int(row_idx - acc)
			break
		}
		acc += rb.length
	}
	if target_bi < 0 {
		return {outcome = .Missing}, nil
	}
	rb := &info.batches[target_bi]
	if len(path) == 1 {
		return {lo = rb.body_offset, hi = rb.body_offset + rb.body_length, kind = .Object, outcome = .Found}, nil
	}
	if rb.compression != .None {
		return {}, fault_at(rb.body_offset, .Unsupported_Compression)
	}

	col_name, is_name := path[1].(tape.Name)
	if !is_name {
		return {kind = .Object, outcome = .Wrong_Kind}, nil
	}
	dups := tape.read_dups(f, opts.dups)
	col_idx := -1
	for &fld, ci in info.schema.fields {
		if field_name_equals(&fld, string(col_name)) {
			col_idx = ci
			if dups == .First {
				break
			}
		}
	}
	if col_idx < 0 {
		return {outcome = .Missing}, nil
	}

	col_offs := compute_col_offsets(&info.schema, allocator) or_return
	defer delete(col_offs, allocator)

	bufs, berr := alloc_slice(Buf_Span, len(rb.buffers), allocator)
	if berr != nil {
		return {}, berr
	}
	defer delete(bufs, allocator)
	co := col_offs[col_idx]
	for k in co.buf_lo ..< co.buf_lo + co.buf_n {
		bdesc := rb.buffers[k]
		if bdesc.length > 0 {
			bufs[k] = {lo = rb.body_offset + u64(bdesc.offset), n = u64(bdesc.length)}
		}
	}
	bd := Batch_Data{
		length      = rb.length,
		body_offset = rb.body_offset,
		compression = rb.compression,
		nodes       = rb.nodes,
		raw_bufs    = rb.buffers,
		bufs        = bufs,
	}
	lax_utf8 := .Invalid_Utf8 in opts.tolerate
	validate_prepared_field(src, &info.schema.fields[col_idx], &bd, co.node_lo, co.buf_lo, check_utf8 = !lax_utf8, lax_utf8 = lax_utf8, dups = opts.dups, budget = opts.budget, allocator = allocator) or_return
	bd.utf8_checked = !lax_utf8

	return find_in_field(src, &info.schema.fields[col_idx], &bd, co.node_lo, co.buf_lo, local_row, path[2:], dups, lax_utf8)
}

@(private, require_results)
field_name_equals :: proc "contextless" (fld: ^Field, name: string) -> bool {
	if !fld.name_invalid_utf8 {
		return fld.name == name
	}
	t := tape.Token{lo = 0, n = u32(len(fld.name)), kind = .String, spelling = field_key_spelling(fld)}
	o := tape.Token{lo = 0, n = u32(len(name)), kind = .String}
	return same_text(transmute([]u8)fld.name, t, transmute([]u8)name, o)
}

// Iterative zero-recursion descent into nested Arrow fields for `find` and `records_find`.
@(private, require_results)
find_in_field :: proc "contextless" (
	src: []u8,
	start_fld: ^Field,
	bd: ^Batch_Data,
	start_node_lo, start_buf_lo: int,
	start_row: int,
	start_rest: []tape.Step,
	dups: tape.Duplicates,
	lax_utf8: bool,
) -> (tape.Span_Answer, tape.Error) {
	fld := start_fld
	node_lo := start_node_lo
	buf_lo := start_buf_lo
	row := start_row
	rest := start_rest

	for {
		if row < 0 {
			return {}, fault_at(bd.body_offset, .Bad_Batch)
		}
		if len(rest) == 0 {
			#partial switch fld.kind {
			case .List, .Large_List, .Fixed_Size_List:
				if !bit_is_valid(src, bd.bufs[buf_lo], row) {
					return {kind = .Null, outcome = .Found}, nil
				}
				return {kind = .Array, outcome = .Found}, nil
			case .Struct:
				if !bit_is_valid(src, bd.bufs[buf_lo], row) {
					return {kind = .Null, outcome = .Found}, nil
				}
				return {kind = .Object, outcome = .Found}, nil
			case .Map:
				if !bit_is_valid(src, bd.bufs[buf_lo], row) {
					return {kind = .Null, outcome = .Found}, nil
				}
				is_str_map := len(fld.children) == 1 && fld.children[0].kind == .Struct && len(fld.children[0].children) == 2 &&
					(fld.children[0].children[0].kind == .Utf8 || fld.children[0].children[0].kind == .Large_Utf8)
				return {kind = .Object if is_str_map else .Array, outcome = .Found}, nil
			case .Date, .Time, .Timestamp, .Decimal:
				// Formatted logical types require slab conversion and have no direct in-place span.
				return {}, fault_at(bd.body_offset, .Unsupported_Type)
			case:
				n, tol, serr := scalar_node_for_cell(src, fld, bd, node_lo, buf_lo, row, lax_utf8)
				if serr != nil {
					return {}, serr
				}
				return {
					lo        = n.lo,
					hi        = n.lo + u64(n.n),
					kind      = n.kind,
					outcome   = .Found,
					spelling  = n.spelling,
					tolerated = tol,
				}, nil
			}
		}

		#partial switch fld.kind {
		case .List:
			if !bit_is_valid(src, bd.bufs[buf_lo], row) {
				return {kind = .Null, outcome = .Missing}, nil
			}
			ospan := bd.bufs[buf_lo + 1]
			if ospan.n < 8 || u64(row) > (ospan.n - 8) / 4 {
				return {}, fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Offsets)
			}
			lo := i32(intrinsics.unaligned_load((^i32le)(raw_data(src)[ospan.lo + u64(row) * 4:])))
			hi := i32(intrinsics.unaligned_load((^i32le)(raw_data(src)[ospan.lo + (u64(row) + 1) * 4:])))
			if lo < 0 || hi < lo || len(fld.children) != 1 || i64(hi) > bd.nodes[node_lo + 1].length {
				return {}, fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Offsets)
			}
			idx_step, is_idx := rest[0].(tape.Index)
			if !is_idx {
				return {kind = .Array, outcome = .Wrong_Kind}, nil
			}
			pos, ok := tape.index_in(i64(idx_step), u64(hi - lo))
			if !ok {
				return {outcome = .Missing}, nil
			}
			fld = &fld.children[0]
			node_lo += 1
			buf_lo += 2
			row = int(i64(lo) + i64(pos))
			rest = rest[1:]
		case .Large_List:
			if !bit_is_valid(src, bd.bufs[buf_lo], row) {
				return {kind = .Null, outcome = .Missing}, nil
			}
			ospan := bd.bufs[buf_lo + 1]
			if ospan.n < 16 || u64(row) > (ospan.n - 16) / 8 {
				return {}, fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Offsets)
			}
			lo := i64(intrinsics.unaligned_load((^i64le)(raw_data(src)[ospan.lo + u64(row) * 8:])))
			hi := i64(intrinsics.unaligned_load((^i64le)(raw_data(src)[ospan.lo + (u64(row) + 1) * 8:])))
			if lo < 0 || hi < lo || len(fld.children) != 1 || hi > bd.nodes[node_lo + 1].length || hi > i64(max(int)) {
				return {}, fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Offsets)
			}
			idx_step, is_idx := rest[0].(tape.Index)
			if !is_idx {
				return {kind = .Array, outcome = .Wrong_Kind}, nil
			}
			pos, ok := tape.index_in(i64(idx_step), u64(hi - lo))
			if !ok {
				return {outcome = .Missing}, nil
			}
			fld = &fld.children[0]
			node_lo += 1
			buf_lo += 2
			row = int(lo + i64(pos))
			rest = rest[1:]
		case .Fixed_Size_List:
			if !bit_is_valid(src, bd.bufs[buf_lo], row) {
				return {kind = .Null, outcome = .Missing}, nil
			}
			lsz := i64(fld.bit_width)
			if lsz < 0 || len(fld.children) != 1 || (lsz > 0 && (i64(row) >= max(i64) / lsz || (i64(row) + 1) * lsz > bd.nodes[node_lo + 1].length || (i64(row) + 1) * lsz > i64(max(int)))) {
				return {}, fault_at(bd.body_offset, .Bad_Batch)
			}
			idx_step, is_idx := rest[0].(tape.Index)
			if !is_idx {
				return {kind = .Array, outcome = .Wrong_Kind}, nil
			}
			pos, ok := tape.index_in(i64(idx_step), u64(lsz))
			if !ok {
				return {outcome = .Missing}, nil
			}
			fld = &fld.children[0]
			node_lo += 1
			buf_lo += 1
			row = int(i64(row) * lsz + i64(pos))
			rest = rest[1:]
		case .Map:
			if !bit_is_valid(src, bd.bufs[buf_lo], row) {
				return {kind = .Null, outcome = .Missing}, nil
			}
			ospan := bd.bufs[buf_lo + 1]
			if ospan.n < 8 || u64(row) > (ospan.n - 8) / 4 {
				return {}, fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Offsets)
			}
			lo := i32(intrinsics.unaligned_load((^i32le)(raw_data(src)[ospan.lo + u64(row) * 4:])))
			hi := i32(intrinsics.unaligned_load((^i32le)(raw_data(src)[ospan.lo + (u64(row) + 1) * 4:])))
			if lo < 0 || hi < lo || len(fld.children) != 1 || i64(hi) > bd.nodes[node_lo + 1].length {
				return {}, fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Offsets)
			}
			entries := &fld.children[0]
			if entries.kind == .Struct && len(entries.children) == 2 &&
			   (entries.children[0].kind == .Utf8 || entries.children[0].kind == .Large_Utf8) {
				name_step, is_name := rest[0].(tape.Name)
				if !is_name {
					return {kind = .Object, outcome = .Wrong_Kind}, nil
				}
				key_fld := &entries.children[0]
				val_fld := &entries.children[1]
				k_ni := node_lo + 2
				k_bi := buf_lo + 3
				kn, kb := field_layout_counts(key_fld)
				v_ni := k_ni + kn
				v_bi := k_bi + kb
				found_ei := -1
				q_tok := tape.Token{lo = 0, n = u32(len(string(name_step))), kind = .String}
				for ei := int(lo); ei < int(hi); ei += 1 {
					kn_node, _, kerr := scalar_node_for_cell(src, key_fld, bd, k_ni, k_bi, ei, lax_utf8)
					if kerr != nil {
						return {}, kerr
					}
					// Match `emit_value_nodes`, which materializes null Map keys as empty string `""`.
					if kn_node.kind == .Null {
						kn_node = {lo = 0, n = 0, kind = .String, role = .Key}
					}
					if kn_node.kind == .String && same_text(src, kn_node, transmute([]u8)string(name_step), q_tok) {
						found_ei = ei
						if dups == .First {
							break
						}
					}
				}
				if found_ei < 0 {
					return {outcome = .Missing}, nil
				}
				fld = val_fld
				node_lo = v_ni
				buf_lo = v_bi
				row = found_ei
				rest = rest[1:]
				continue
			}
			idx_step, is_idx := rest[0].(tape.Index)
			if !is_idx {
				return {kind = .Array, outcome = .Wrong_Kind}, nil
			}
			pos, ok := tape.index_in(i64(idx_step), u64(hi - lo))
			if !ok {
				return {outcome = .Missing}, nil
			}
			fld = entries
			node_lo += 1
			buf_lo += 2
			row = int(i64(lo) + i64(pos))
			rest = rest[1:]
		case .Struct:
			if !bit_is_valid(src, bd.bufs[buf_lo], row) {
				return {kind = .Null, outcome = .Missing}, nil
			}
			name_step, is_name := rest[0].(tape.Name)
			if !is_name {
				return {kind = .Object, outcome = .Wrong_Kind}, nil
			}
			c_ni := node_lo + 1
			c_bi := buf_lo + 1
			found_idx := -1
			found_ni, found_bi := 0, 0
			for &cf, ci in fld.children {
				if field_name_equals(&cf, string(name_step)) {
					found_idx = ci
					found_ni = c_ni
					found_bi = c_bi
					if dups == .First {
						break
					}
				}
				cn, cb := field_layout_counts(&cf)
				c_ni += cn
				c_bi += cb
			}
			if found_idx < 0 {
				return {outcome = .Missing}, nil
			}
			fld = &fld.children[found_idx]
			node_lo = found_ni
			buf_lo = found_bi
			rest = rest[1:]
		case .Null:
			return {kind = .Null, outcome = .Missing}, nil
		case .Date, .Time, .Timestamp, .Decimal:
			if !bit_is_valid(src, bd.bufs[buf_lo], row) {
				return {kind = .Null, outcome = .Missing}, nil
			}
			return {kind = .Number if fld.kind == .Decimal else .String, outcome = .Wrong_Kind}, nil
		case:
			n, _, serr := scalar_node_for_cell(src, fld, bd, node_lo, buf_lo, row, lax_utf8)
			if serr != nil {
				return {}, serr
			}
			if n.kind == .Null {
				return {kind = .Null, outcome = .Missing}, nil
			}
			return {kind = n.kind, outcome = .Wrong_Kind}, nil
		}
	}
}
