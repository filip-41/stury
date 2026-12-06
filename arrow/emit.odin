package arrow

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Temporal/decimal slab formatting and scalar/nested `tape.Node` emission for Arrow IPC batches.

@(private = "file", cold)
push_node_grow :: proc(nodes: ^[dynamic]tape.Node, n: tape.Node) -> tape.Error {
	if _, err := append(nodes, n); err != nil {
		return err
	}
	return nil
}

@(private, require_results)
push_node :: #force_inline proc(nodes: ^[dynamic]tape.Node, n: tape.Node) -> tape.Error #no_bounds_check {
	raw := (^runtime.Raw_Dynamic_Array)(nodes)
	if raw.len < raw.cap {
		(([^]tape.Node)(raw.data))[raw.len] = n
		raw.len += 1
		return nil
	}
	return push_node_grow(nodes, n)
}

@(private, require_results)
number_spelling_for :: #force_inline proc "contextless" (f: ^Field) -> u16 {
	#partial switch f.kind {
	case .Int:
		if f.is_signed {
			switch f.bit_width {
			case 8:  return NUM_I8
			case 16: return NUM_I16
			case 32: return NUM_I32
			case 64: return NUM_I64
			}
		} else {
			switch f.bit_width {
			case 8:  return NUM_U8
			case 16: return NUM_U16
			case 32: return NUM_U32
			case 64: return NUM_U64
			}
		}
	case .Floating_Point:
		switch f.precision {
		case .Half:   return NUM_F16
		case .Single: return NUM_F32
		case .Double: return NUM_F64
		}
	}
	return NUM_I64
}

@(private = "file", require_results)
time_unit_div :: #force_inline proc "contextless" (unit: Time_Unit) -> (div: i64, fdig: int) {
	switch unit {
	case .Second:      return 1, 0
	case .Millisecond: return 1_000, 3
	case .Microsecond: return 1_000_000, 6
	case .Nanosecond:  return 1_000_000_000, 9
	}
	return 1, 0
}

@(private, require_results)
format_temporal_decimal_cell :: proc "contextless" (
	backing: []u8,
	fld: ^Field,
	cell_off: u64,
	tmp_buf: []u8,
) -> (fl: int, fok: bool) {
	#partial switch fld.kind {
	case .Date:
		if fld.date_unit == .Day {
			days := i64(i32(intrinsics.unaligned_load((^i32le)(raw_data(backing)[cell_off:]))))
			fl, fok = spell.format_date_days(days, tmp_buf)
		} else {
			ms := i64(intrinsics.unaligned_load((^i64le)(raw_data(backing)[cell_off:])))
			days := ms / 86_400_000
			if ms % 86_400_000 < 0 { days -= 1 }
			fl, fok = spell.format_date_days(days, tmp_buf)
		}
	case .Time:
		tval: i64
		if fld.bit_width <= 32 {
			tval = i64(i32(intrinsics.unaligned_load((^i32le)(raw_data(backing)[cell_off:]))))
		} else {
			tval = i64(intrinsics.unaligned_load((^i64le)(raw_data(backing)[cell_off:])))
		}
		div, fdig := time_unit_div(fld.time_unit)
		fl, fok = spell.format_time_of_day(tval, div, fdig, false, tmp_buf)
	case .Timestamp:
		ts := i64(intrinsics.unaligned_load((^i64le)(raw_data(backing)[cell_off:])))
		div, fdig := time_unit_div(fld.time_unit)
		fl, fok = spell.format_timestamp(ts, div, fdig, len(fld.timezone) > 0, tmp_buf)
	case .Decimal:
		if fld.bit_width == 128 {
			fl, fok = spell.format_decimal128_le(backing[cell_off:][:16], fld.dec_scale, tmp_buf)
		} else {
			fl, fok = spell.format_decimal256_le(backing[cell_off:][:32], fld.dec_scale, tmp_buf)
		}
	}
	return fl, fok
}

// Formats temporal/decimal buffers in-place into Arrow Utf8-style `(offsets, text)` buffers inside `slab`,
// replacing `bd.bufs[buf_lo + 1]` so `scalar_node_for_cell` reads formatted strings/decimals in O(1) without allocating!
@(private, require_results)
format_field_into_slab :: proc(
	slab: ^[dynamic]u8,
	fld: ^Field,
	bd: ^Batch_Data,
	node_lo, buf_lo: int,
	budget: tape.Budget,
) -> tape.Error {
	#partial switch fld.kind {
	case .Date, .Time, .Timestamp, .Decimal:
		fn := bd.nodes[node_lo]
		w := u64(fixed_byte_width(fld))
		vspan := bd.bufs[buf_lo + 1]
		if fn.length < 0 || w == 0 || fn.length > max(i64) / max(i64(w), 4) - 1 || u64(fn.length) > vspan.n / w || u64(fn.length) > u64(max(int)) {
			return fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Batch)
		}
		n := int(fn.length)
		// Layout appended to `slab`: `(n + 1) * u32le` offsets followed by concatenated formatted text bytes.
		offs_lo := u64(len(slab^))
		offs_bytes_u64 := u64(n + 1) * 4
		if offs_bytes_u64 > u64(max(int)) - u64(len(slab^)) {
			return tape.Exceeded{at = bd.body_offset, kind = .Memory}
		}
		offs_bytes := int(offs_bytes_u64)
		if budget.memory > 0 && (offs_bytes_u64 > budget.memory || u64(len(slab^)) > budget.memory - offs_bytes_u64) {
			return tape.Exceeded{at = bd.body_offset, kind = .Memory}
		}
		if rerr := resize(slab, len(slab^) + offs_bytes); rerr != nil {
			return rerr
		}
		text_start := u64(len(slab^))
		tmp_buf: [256]u8 = ---
		for r in 0 ..< n {
			cur_rel_u64 := u64(len(slab^)) - text_start
			if cur_rel_u64 > u64(max(u32)) {
				return tape.Exceeded{at = bd.body_offset, kind = .Memory}
			}
			intrinsics.unaligned_store((^u32le)(raw_data(slab^)[offs_lo + u64(r) * 4:]), u32le(cur_rel_u64))
			if !bit_is_valid(slab^[:], bd.bufs[buf_lo], r) {
				continue
			}
			fl, fok := format_temporal_decimal_cell(slab^[:], fld, vspan.lo + u64(r) * w, tmp_buf[:])
			if !fok {
				return fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Batch)
			}
			if budget.memory > 0 && u64(len(slab^)) + u64(fl) > budget.memory {
				return tape.Exceeded{at = bd.body_offset, kind = .Memory}
			}
			if fl > 0 {
				if _, aerr := append(slab, ..tmp_buf[:fl]); aerr != nil {
					return aerr
				}
			}
		}
		end_rel_u64 := u64(len(slab^)) - text_start
		if end_rel_u64 > u64(max(u32)) {
			return tape.Exceeded{at = bd.body_offset, kind = .Memory}
		}
		intrinsics.unaligned_store((^u32le)(raw_data(slab^)[offs_lo + u64(n) * 4:]), u32le(end_rel_u64))
		// Store formatted table span (`offs_lo` .. end of text) in `bd.bufs[buf_lo + 1]`.
		bd.bufs[buf_lo + 1] = {lo = offs_lo, n = u64(len(slab^)) - offs_lo}
		return nil
	case .List, .Large_List, .Map:
		if len(fld.children) == 1 {
			return format_field_into_slab(slab, &fld.children[0], bd, node_lo + 1, buf_lo + 2, budget)
		}
	case .Fixed_Size_List:
		if len(fld.children) == 1 {
			return format_field_into_slab(slab, &fld.children[0], bd, node_lo + 1, buf_lo + 1, budget)
		}
	case .Struct:
		c_ni := node_lo + 1
		c_bi := buf_lo + 1
		for &cf in fld.children {
			if field_needs_format(&cf) {
				format_field_into_slab(slab, &cf, bd, c_ni, c_bi, budget) or_return
			}
			cn, cb := field_layout_counts(&cf)
			c_ni += cn
			c_bi += cb
		}
	}
	return nil
}

// ============================================================================
// Scalar / Nested Tape Node Emission
// ============================================================================

@(private, require_results)
scalar_node_for_cell :: #force_inline proc "contextless" (
	backing: []u8,
	fld: ^Field,
	bd: ^Batch_Data,
	node_lo: int,
	buf_lo: int,
	row: int,
	lax_utf8: bool,
) -> (node: tape.Node, tolerated: bool, err: tape.Error) #no_bounds_check {
	if row < 0 {
		return {}, false, fault_at(bd.body_offset, .Bad_Batch)
	}
	#partial switch fld.kind {
	case .Null:
		return {kind = .Null, role = .Value}, false, nil
	case .Bool:
		if !bit_is_valid(backing, bd.bufs[buf_lo], row) {
			return {kind = .Null, role = .Value}, false, nil
		}
		vspan := bd.bufs[buf_lo + 1]
		if u64(row >> 3) >= vspan.n {
			return {}, false, fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Batch)
		}
		bit := (backing[vspan.lo + u64(row >> 3)] >> uint(row & 7)) & 1 != 0
		return {lo = vspan.lo + u64(row >> 3), kind = .True if bit else .False, role = .Value}, false, nil
	case .Int, .Floating_Point:
		if !bit_is_valid(backing, bd.bufs[buf_lo], row) {
			return {kind = .Null, role = .Value}, false, nil
		}
		w := u64(fixed_byte_width(fld))
		vspan := bd.bufs[buf_lo + 1]
		off := u64(row) * w
		if w == 0 || off > vspan.n || vspan.n - off < w {
			return {}, false, fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Batch)
		}
		return {lo = vspan.lo + off, n = u32(w), kind = .Number, role = .Value, spelling = number_spelling_for(fld)}, false, nil
	case .Date, .Time, .Timestamp, .Decimal:
		if !bit_is_valid(backing, bd.bufs[buf_lo], row) {
			return {kind = .Null, role = .Value}, false, nil
		}
		// Pre-formatted in `format_field_into_slab`: `fspan.lo` holds `(n+1)*u32le` offsets followed by text.
		fspan := bd.bufs[buf_lo + 1]
		n_i64 := bd.nodes[node_lo].length
		if n_i64 < 0 || i64(row) >= n_i64 || u64(n_i64) > max(u64) / 4 - 1 {
			return {}, false, fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Batch)
		}
		offs_bytes := (u64(n_i64) + 1) * 4
		if offs_bytes > fspan.n {
			return {}, false, fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Batch)
		}
		lo := u32(intrinsics.unaligned_load((^u32le)(raw_data(backing)[fspan.lo + u64(row) * 4:])))
		hi := u32(intrinsics.unaligned_load((^u32le)(raw_data(backing)[fspan.lo + (u64(row) + 1) * 4:])))
		text_base := fspan.lo + offs_bytes
		if hi < lo || u64(hi) > fspan.n - offs_bytes {
			return {}, false, fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Offsets)
		}
		if fld.kind == .Decimal {
			return {lo = text_base + u64(lo), n = hi - lo, kind = .Number, role = .Value, spelling = NUM_TEXT}, false, nil
		}
		return {lo = text_base + u64(lo), n = hi - lo, kind = .String, role = .Value}, false, nil
	case .Fixed_Size_Bin:
		if !bit_is_valid(backing, bd.bufs[buf_lo], row) {
			return {kind = .Null, role = .Value}, false, nil
		}
		w := u64(fixed_byte_width(fld))
		vspan := bd.bufs[buf_lo + 1]
		if w > 0 && u128(u64(row) + 1) * u128(w) > u128(vspan.n) {
			return {}, false, fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Batch)
		}
		off := u64(row) * w
		return {lo = vspan.lo + off, n = u32(w), kind = .Bytes, role = .Value}, false, nil
	case .Utf8, .Binary:
		if !bit_is_valid(backing, bd.bufs[buf_lo], row) {
			return {kind = .Null, role = .Value}, false, nil
		}
		ospan := bd.bufs[buf_lo + 1]
		dspan := bd.bufs[buf_lo + 2]
		if ospan.n < 8 || u64(row) > (ospan.n - 8) >> 2 {
			return {}, false, fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Offsets)
		}
		lo := i32(intrinsics.unaligned_load((^i32le)(raw_data(backing)[ospan.lo + u64(row) * 4:])))
		hi := i32(intrinsics.unaligned_load((^i32le)(raw_data(backing)[ospan.lo + (u64(row) + 1) * 4:])))
		if lo < 0 || hi < lo || u64(hi) > dspan.n {
			return {}, false, fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Offsets)
		}
		n := u32(hi - lo)
		if fld.kind == .Binary {
			return {lo = dspan.lo + u64(lo), n = n, kind = .Bytes, role = .Value}, false, nil
		}
		sp := u16(0)
		if n > 0 && (!bd.utf8_checked || lax_utf8) && !kernel.utf8_valid(backing[dspan.lo + u64(lo):][:n]) {
			if !lax_utf8 {
				return {}, false, fault_at(batch_utf8_src_off(bd, buf_lo + 2, u64(lo)), .Invalid_Utf8)
			}
			sp = tape.SPELLING_DECODE | tape.SPELLING_LAX
			tolerated = true
		}
		return {lo = dspan.lo + u64(lo), n = n, kind = .String, role = .Value, spelling = sp}, tolerated, nil
	case .Large_Utf8, .Large_Binary:
		if !bit_is_valid(backing, bd.bufs[buf_lo], row) {
			return {kind = .Null, role = .Value}, false, nil
		}
		ospan := bd.bufs[buf_lo + 1]
		dspan := bd.bufs[buf_lo + 2]
		if ospan.n < 16 || u64(row) > (ospan.n - 16) >> 3 {
			return {}, false, fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Offsets)
		}
		lo := i64(intrinsics.unaligned_load((^i64le)(raw_data(backing)[ospan.lo + u64(row) * 8:])))
		hi := i64(intrinsics.unaligned_load((^i64le)(raw_data(backing)[ospan.lo + (u64(row) + 1) * 8:])))
		if lo < 0 || hi < lo || u64(hi) > dspan.n || u64(hi - lo) > u64(max(u32)) {
			return {}, false, fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Offsets)
		}
		n := u32(hi - lo)
		if fld.kind == .Large_Binary {
			return {lo = dspan.lo + u64(lo), n = n, kind = .Bytes, role = .Value}, false, nil
		}
		sp := u16(0)
		if n > 0 && (!bd.utf8_checked || lax_utf8) && !kernel.utf8_valid(backing[dspan.lo + u64(lo):][:n]) {
			if !lax_utf8 {
				return {}, false, fault_at(batch_utf8_src_off(bd, buf_lo + 2, u64(lo)), .Invalid_Utf8)
			}
			sp = tape.SPELLING_DECODE | tape.SPELLING_LAX
			tolerated = true
		}
		return {lo = dspan.lo + u64(lo), n = n, kind = .String, role = .Value, spelling = sp}, tolerated, nil
	case:
		return {}, false, fault_at(bd.body_offset, .Unsupported_Type)
	}
}

@(private, require_results)
emit_value_nodes :: proc(
	nodes: ^[dynamic]tape.Node,
	counts: ^[dynamic]tape.Child_Count,
	backing: []u8,
	name_spans: []Buf_Span,
	fld: ^Field,
	bd: ^Batch_Data,
	node_lo, buf_lo: int,
	row: int,
	lax_utf8: bool,
	tolerated: ^bool,
	max_nodes: u64,
	depth: u64,
	max_depth: u64,
	steps: ^u64,
	max_steps: u64,
) -> tape.Error {
	if u64(len(nodes^)) >= max_nodes {
		return tape.Exceeded{at = 0, kind = .Nodes}
	}
	if depth > max_depth {
		return tape.Exceeded{at = bd.body_offset, kind = .Depth}
	}
	if max_steps > 0 {
		steps^ += 1
		if steps^ > max_steps {
			return tape.Exceeded{at = bd.body_offset, kind = .Steps}
		}
	}
	#partial switch fld.kind {
	case .List:
		if row < 0 { return fault_at(bd.body_offset, .Bad_Batch) }
		if !bit_is_valid(backing, bd.bufs[buf_lo], row) {
			return push_node(nodes, tape.Node{kind = .Null, role = .Value})
		}
		ospan := bd.bufs[buf_lo + 1]
		if ospan.n < 8 || u64(row) > (ospan.n - 8) >> 2 {
			return fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Offsets)
		}
		lo := i32(intrinsics.unaligned_load((^i32le)(raw_data(backing)[ospan.lo + u64(row) * 4:])))
		hi := i32(intrinsics.unaligned_load((^i32le)(raw_data(backing)[ospan.lo + (u64(row) + 1) * 4:])))
		if lo < 0 || hi < lo || len(fld.children) != 1 || i64(hi) > bd.nodes[node_lo + 1].length {
			return fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Offsets)
		}
		arr_idx := len(nodes^)
		elem_n := u32(hi - lo)
		sp := u16(min(elem_n, u32(tape.MAX_CHILDREN)))
		push_node(nodes, tape.Node{kind = .Array, role = .Value, spelling = sp}) or_return
		if elem_n >= u32(tape.MAX_CHILDREN) {
			if _, aerr := append(counts, tape.Child_Count{node = tape.Node_Index(arr_idx), count = elem_n}); aerr != nil { return aerr }
		}
		for ei := int(lo); ei < int(hi); ei += 1 {
			emit_value_nodes(nodes, counts, backing, name_spans, &fld.children[0], bd, node_lo + 1, buf_lo + 2, ei, lax_utf8, tolerated, max_nodes, depth + 1, max_depth, steps, max_steps) or_return
		}
		nodes[arr_idx].n = u32(len(nodes^) - arr_idx)
		return nil
	case .Large_List:
		if row < 0 { return fault_at(bd.body_offset, .Bad_Batch) }
		if !bit_is_valid(backing, bd.bufs[buf_lo], row) {
			return push_node(nodes, tape.Node{kind = .Null, role = .Value})
		}
		ospan := bd.bufs[buf_lo + 1]
		if ospan.n < 16 || u64(row) > (ospan.n - 16) >> 3 {
			return fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Offsets)
		}
		lo := i64(intrinsics.unaligned_load((^i64le)(raw_data(backing)[ospan.lo + u64(row) * 8:])))
		hi := i64(intrinsics.unaligned_load((^i64le)(raw_data(backing)[ospan.lo + (u64(row) + 1) * 8:])))
		if lo < 0 || hi < lo || len(fld.children) != 1 || hi > bd.nodes[node_lo + 1].length || u64(hi - lo) > u64(max(u32)) || hi > i64(max(int)) {
			return fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Offsets)
		}
		arr_idx := len(nodes^)
		elem_n := u32(hi - lo)
		sp := u16(min(elem_n, u32(tape.MAX_CHILDREN)))
		push_node(nodes, tape.Node{kind = .Array, role = .Value, spelling = sp}) or_return
		if elem_n >= u32(tape.MAX_CHILDREN) {
			if _, aerr := append(counts, tape.Child_Count{node = tape.Node_Index(arr_idx), count = elem_n}); aerr != nil { return aerr }
		}
		for ei := int(lo); ei < int(hi); ei += 1 {
			emit_value_nodes(nodes, counts, backing, name_spans, &fld.children[0], bd, node_lo + 1, buf_lo + 2, ei, lax_utf8, tolerated, max_nodes, depth + 1, max_depth, steps, max_steps) or_return
		}
		nodes[arr_idx].n = u32(len(nodes^) - arr_idx)
		return nil
	case .Fixed_Size_List:
		if row < 0 { return fault_at(bd.body_offset, .Bad_Batch) }
		if !bit_is_valid(backing, bd.bufs[buf_lo], row) {
			return push_node(nodes, tape.Node{kind = .Null, role = .Value})
		}
		lsz := i64(fld.bit_width)
		if lsz < 0 || len(fld.children) != 1 || (lsz > 0 && (i64(row) >= max(i64) / lsz || (i64(row) + 1) * lsz > bd.nodes[node_lo + 1].length || (i64(row) + 1) * lsz > i64(max(int)))) {
			return fault_at(batch_buf_src_off(bd, buf_lo), .Bad_Batch)
		}
		arr_idx := len(nodes^)
		sp := u16(min(u32(lsz), u32(tape.MAX_CHILDREN)))
		push_node(nodes, tape.Node{kind = .Array, role = .Value, spelling = sp}) or_return
		if u32(lsz) >= u32(tape.MAX_CHILDREN) {
			if _, aerr := append(counts, tape.Child_Count{node = tape.Node_Index(arr_idx), count = u32(lsz)}); aerr != nil { return aerr }
		}
		base := int(i64(row) * lsz)
		end_i := int((i64(row) + 1) * lsz)
		for ei in base ..< end_i {
			emit_value_nodes(nodes, counts, backing, name_spans, &fld.children[0], bd, node_lo + 1, buf_lo + 1, ei, lax_utf8, tolerated, max_nodes, depth + 1, max_depth, steps, max_steps) or_return
		}
		nodes[arr_idx].n = u32(len(nodes^) - arr_idx)
		return nil
	case .Map:
		if row < 0 { return fault_at(bd.body_offset, .Bad_Batch) }
		if !bit_is_valid(backing, bd.bufs[buf_lo], row) {
			return push_node(nodes, tape.Node{kind = .Null, role = .Value})
		}
		ospan := bd.bufs[buf_lo + 1]
		if ospan.n < 8 || u64(row) > (ospan.n - 8) >> 2 {
			return fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Offsets)
		}
		lo := i32(intrinsics.unaligned_load((^i32le)(raw_data(backing)[ospan.lo + u64(row) * 4:])))
		hi := i32(intrinsics.unaligned_load((^i32le)(raw_data(backing)[ospan.lo + (u64(row) + 1) * 4:])))
		if lo < 0 || hi < lo || len(fld.children) != 1 || i64(hi) > bd.nodes[node_lo + 1].length {
			return fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Offsets)
		}
		entries := &fld.children[0]
		// Arrow Map has 1 child: Struct<key, value>. Emit as JSON Object when keys are Utf8/Large_Utf8,
		// else as Array of `{key, value}` objects.
		if entries.kind == .Struct && len(entries.children) == 2 &&
		   (entries.children[0].kind == .Utf8 || entries.children[0].kind == .Large_Utf8) {
			key_fld := &entries.children[0]
			val_fld := &entries.children[1]
			k_ni := node_lo + 2
			k_bi := buf_lo + 3
			kn, kb := field_layout_counts_fast(key_fld)
			v_ni := k_ni + kn
			v_bi := k_bi + kb

			obj_idx := len(nodes^)
			ent_n := u32(hi - lo)
			sp := u16(min(ent_n, u32(tape.MAX_CHILDREN)))
			push_node(nodes, tape.Node{kind = .Object, role = .Value, spelling = sp}) or_return
			if ent_n >= u32(tape.MAX_CHILDREN) {
				if _, aerr := append(counts, tape.Child_Count{node = tape.Node_Index(obj_idx), count = ent_n}); aerr != nil { return aerr }
			}
			for ei := int(lo); ei < int(hi); ei += 1 {
				kn_node, ktol, kerr := scalar_node_for_cell(backing, key_fld, bd, k_ni, k_bi, ei, lax_utf8)
				if kerr != nil { return kerr }
				tolerated^ ||= ktol
				kn_node.role = .Key
				kn_node.kind = .String
				if u64(len(nodes^)) >= max_nodes { return tape.Exceeded{at = 0, kind = .Nodes} }
				push_node(nodes, kn_node) or_return
				emit_value_nodes(nodes, counts, backing, name_spans, val_fld, bd, v_ni, v_bi, ei, lax_utf8, tolerated, max_nodes, depth + 1, max_depth, steps, max_steps) or_return
			}
			nodes[obj_idx].n = u32(len(nodes^) - obj_idx)
			return nil
		}
		arr_idx := len(nodes^)
		ent_n := u32(hi - lo)
		sp := u16(min(ent_n, u32(tape.MAX_CHILDREN)))
		push_node(nodes, tape.Node{kind = .Array, role = .Value, spelling = sp}) or_return
		if ent_n >= u32(tape.MAX_CHILDREN) {
			if _, aerr := append(counts, tape.Child_Count{node = tape.Node_Index(arr_idx), count = ent_n}); aerr != nil { return aerr }
		}
		for ei := int(lo); ei < int(hi); ei += 1 {
			emit_value_nodes(nodes, counts, backing, name_spans, entries, bd, node_lo + 1, buf_lo + 2, ei, lax_utf8, tolerated, max_nodes, depth + 1, max_depth, steps, max_steps) or_return
		}
		nodes[arr_idx].n = u32(len(nodes^) - arr_idx)
		return nil
	case .Struct:
		if !bit_is_valid(backing, bd.bufs[buf_lo], row) {
			return push_node(nodes, tape.Node{kind = .Null, role = .Value})
		}
		obj_idx := len(nodes^)
		child_n := u32(len(fld.children))
		sp := u16(min(child_n, u32(tape.MAX_CHILDREN)))
		push_node(nodes, tape.Node{kind = .Object, role = .Value, spelling = sp}) or_return
		if child_n >= u32(tape.MAX_CHILDREN) {
			if _, aerr := append(counts, tape.Child_Count{node = tape.Node_Index(obj_idx), count = child_n}); aerr != nil { return aerr }
		}
		c_ni := node_lo + 1
		c_bi := buf_lo + 1
		for &cf in fld.children {
			if u64(len(nodes^)) >= max_nodes {
				return tape.Exceeded{at = 0, kind = .Nodes}
			}
			klo, kn := field_name_span(&cf, name_spans, c_ni)
			push_node(nodes, tape.Node{lo = klo, n = kn, kind = .String, role = .Key, spelling = field_key_spelling(&cf)}) or_return
			emit_value_nodes(nodes, counts, backing, name_spans, &cf, bd, c_ni, c_bi, row, lax_utf8, tolerated, max_nodes, depth + 1, max_depth, steps, max_steps) or_return
			cn, cb := field_layout_counts_fast(&cf)
			c_ni += cn
			c_bi += cb
		}
		nodes[obj_idx].n = u32(len(nodes^) - obj_idx)
		return nil
	case:
		n, tol, serr := scalar_node_for_cell(backing, fld, bd, node_lo, buf_lo, row, lax_utf8)
		if serr != nil {
			return serr
		}
		tolerated^ ||= tol
		return push_node(nodes, n)
	}
}
