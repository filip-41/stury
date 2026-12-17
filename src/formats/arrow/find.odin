package arrow

import "stury:lib/core/tape"
import ops_build "stury:lib/ops/build"

// Random-access zero-copy `find` over Apache Arrow IPC File & Stream buffers.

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
	schema_tolerated := false
	f, info := open_meta(src, spec, opts, allocator, dups_mode = .Path, tolerated = &schema_tolerated) or_return
	defer destroy_file_info(&info)

	if len(path) == 0 {
		return {lo = 0, hi = u64(len(src)), kind = .Array, outcome = .Found, tolerated = schema_tolerated}, nil
	}

	row_idx, early, rerr, resolved := ops_build.resolve_columnar_row_step(path[0], info.num_rows, allow_slice = true)
	if !resolved {
		early.tolerated ||= schema_tolerated
		return early, rerr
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
		return {outcome = .Missing, tolerated = schema_tolerated}, nil
	}
	rb := &info.batches[target_bi]
	if rb.compression != .None {
		return {}, fault_at(rb.body_offset, .Unsupported_Compression)
	}
	if len(path) == 1 {
		return {lo = rb.body_offset, hi = rb.body_offset + rb.body_length, kind = .Object, outcome = .Found, tolerated = schema_tolerated}, nil
	}

	col_name, is_name := path[1].(tape.Name)
	if !is_name {
		return {kind = .Object, outcome = .Wrong_Kind, tolerated = schema_tolerated}, nil
	}
	dups := tape.read_dups(f, opts.dups)
	col_idx := find_field_index(info.schema.fields, string(col_name), dups)
	if col_idx < 0 {
		return {outcome = .Missing, tolerated = schema_tolerated}, nil
	}

	col_offs := compute_col_offsets(&info.schema, allocator) or_return
	defer delete(col_offs, allocator)

	bufs: []Buf_Span
	defer delete(bufs, allocator)
	co := col_offs[col_idx]
	lax_utf8 := .Invalid_Utf8 in opts.tolerate
	steps := u64(0)
	bd := prepare_single_column_uncompressed(src, rb, &info.schema.fields[col_idx], co, &bufs, lax_utf8, opts.dups, opts.budget, &steps, allocator) or_return

	ans = find_in_field(src, &info.schema.fields[col_idx], &bd, co.node_lo, co.buf_lo, local_row, path[2:], dups, lax_utf8) or_return
	ans.tolerated ||= schema_tolerated
	return ans, nil
}

// Iterative descent into nested Arrow fields.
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
) -> (ans: tape.Span_Answer, err: tape.Error) {
	fld := start_fld
	node_lo := start_node_lo
	buf_lo := start_buf_lo
	row := start_row
	rest := start_rest
	tol_any := false

	for {
		if row < 0 {
			return {}, fault_at(bd.body_offset, .Bad_Batch)
		}
		if len(rest) == 0 {
			#partial switch fld.kind {
			case .List, .Large_List, .Fixed_Size_List:
				if !bit_is_valid(src, bd.bufs[buf_lo], row) {
					return {kind = .Null, outcome = .Found, tolerated = tol_any}, nil
				}
				return {kind = .Array, outcome = .Found, tolerated = tol_any}, nil
			case .Struct:
				if !bit_is_valid(src, bd.bufs[buf_lo], row) {
					return {kind = .Null, outcome = .Found, tolerated = tol_any}, nil
				}
				return {kind = .Object, outcome = .Found, tolerated = tol_any}, nil
			case .Map:
				if !bit_is_valid(src, bd.bufs[buf_lo], row) {
					return {kind = .Null, outcome = .Found, tolerated = tol_any}, nil
				}
				return {kind = .Object if map_is_string_keyed(fld) else .Array, outcome = .Found, tolerated = tol_any}, nil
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
					tolerated = tol_any || tol,
				}, nil
			}
		}

		#partial switch fld.kind {
		case .List, .Large_List:
			if !bit_is_valid(src, bd.bufs[buf_lo], row) {
				return {kind = .Null, outcome = .Missing}, nil
			}
			lo, hi, ook := read_list_offsets(src, bd, fld, node_lo, buf_lo, row, fld.kind == .Large_List)
			if !ook { return {}, fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Offsets) }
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
			lo, hi, ook := read_list_offsets(src, bd, fld, node_lo, buf_lo, row)
			if !ook { return {}, fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Offsets) }
			entries := &fld.children[0]
			if map_is_string_keyed(fld) {
				name_step, is_name := rest[0].(tape.Name)
				if !is_name {
					return {kind = .Object, outcome = .Wrong_Kind}, nil
				}
				key_fld := &entries.children[0]
				val_fld := &entries.children[1]
				k_ni := node_lo + 2
				k_bi := buf_lo + 3
				v_ni := k_ni + 1
				v_bi := k_bi + 3
				found_ei := -1
				q_tok := tape.Token{lo = 0, n = u32(len(string(name_step))), kind = .String}
				for ei := int(lo); ei < int(hi); ei += 1 {
					kn_node, ktol, kerr := scalar_node_for_cell(src, key_fld, bd, k_ni, k_bi, ei, lax_utf8)
					if kerr != nil {
						return {}, kerr
					}
					tol_any ||= ktol
					// Match `emit_value_nodes`, which materializes null Map keys as empty string `""`.
					if kn_node.kind == .Null {
						kn_node = {lo = 0, n = 0, kind = .String, role = .Key}
					}
					if kn_node.kind == .String && tape.lax_same_text(src, kn_node, transmute([]u8)string(name_step), q_tok) {
						found_ei = ei
						if dups == .First {
							break
						}
					}
				}
				if found_ei < 0 {
					return {outcome = .Missing, tolerated = tol_any}, nil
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
				cn, cb := field_layout_counts_fast(&cf)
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
