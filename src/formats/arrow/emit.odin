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
			case 8:  return tape.BIN_NUM_I8
			case 16: return tape.BIN_NUM_I16
			case 32: return tape.BIN_NUM_I32
			case 64: return tape.BIN_NUM_I64
			}
		} else {
			switch f.bit_width {
			case 8:  return tape.BIN_NUM_U8
			case 16: return tape.BIN_NUM_U16
			case 32: return tape.BIN_NUM_U32
			case 64: return tape.BIN_NUM_U64
			}
		}
	case .Floating_Point:
		switch f.precision {
		case .Half:   return tape.BIN_NUM_F16
		case .Single: return tape.BIN_NUM_F32
		case .Double: return tape.BIN_NUM_F64
		}
	}
	return tape.BIN_NUM_I64
}

@(private = "file", require_results)
time_unit_frac_digits :: #force_inline proc "contextless" (unit: Time_Unit) -> int {
	return int(unit) * 3
}

@(private = "file", require_results)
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
		fl, fok = spell.format_time_of_day(tval, time_unit_frac_digits(fld.time_unit), false, tmp_buf)
	case .Timestamp:
		ts := i64(intrinsics.unaligned_load((^i64le)(raw_data(backing)[cell_off:])))
		fl, fok = spell.format_timestamp(ts, time_unit_frac_digits(fld.time_unit), len(fld.timezone) > 0, tmp_buf)
	case .Decimal:
		width := u64(fixed_byte_width(fld))
		fl, fok = spell.format_decimal_bytes(backing[cell_off:][:width], fld.dec_scale, false, tmp_buf)
	}
	return fl, fok
}

@(private, require_results)
read_list_offsets :: #force_inline proc "contextless" (
	src: []u8,
	bd: ^Batch_Data,
	fld: ^Field,
	node_lo, buf_lo, row: int,
	$LARGE: bool,
) -> (lo, hi: i64, ok: bool) #no_bounds_check {
	ospan := bd.bufs[buf_lo + 1]
	when !LARGE {
		if ospan.n < 8 || u64(row) > (ospan.n - 8) >> 2 {
			return 0, 0, false
		}
		lo = i64(i32(intrinsics.unaligned_load((^i32le)(raw_data(src)[ospan.lo + u64(row) * 4:]))))
		hi = i64(i32(intrinsics.unaligned_load((^i32le)(raw_data(src)[ospan.lo + (u64(row) + 1) * 4:]))))
		if lo < 0 || hi < lo || len(fld.children) != 1 || hi > bd.nodes[node_lo + 1].length {
			return 0, 0, false
		}
		return lo, hi, true
	} else {
		if ospan.n < 16 || u64(row) > (ospan.n - 16) >> 3 {
			return 0, 0, false
		}
		lo = i64(intrinsics.unaligned_load((^i64le)(raw_data(src)[ospan.lo + u64(row) * 8:])))
		hi = i64(intrinsics.unaligned_load((^i64le)(raw_data(src)[ospan.lo + (u64(row) + 1) * 8:])))
		if lo < 0 || hi < lo || len(fld.children) != 1 || hi > bd.nodes[node_lo + 1].length || hi > i64(max(int)) || u64(hi - lo) > u64(max(u32)) {
			return 0, 0, false
		}
		return lo, hi, true
	}
}

@(private, require_results)
read_fixed_list_range :: #force_inline proc "contextless" (
	fld: ^Field,
	bd: ^Batch_Data,
	node_lo, row: int,
) -> (base, end_i: int, ok: bool) #no_bounds_check {
	lsz := i64(fld.bit_width)
	if lsz < 0 || len(fld.children) != 1 || (lsz > 0 && (i64(row) >= max(i64) / lsz || (i64(row) + 1) * lsz > bd.nodes[node_lo + 1].length || (i64(row) + 1) * lsz > i64(max(int)))) {
		return 0, 0, false
	}
	return int(i64(row) * lsz), int((i64(row) + 1) * lsz), true
}

// Fills flat row object headers and column cells for one batch in cache-sized chunks.
@(private, require_results)
fill_flat_batch_nodes :: #force_inline proc "contextless" (
	backing: []u8,
	fields: []Field,
	col_offs: []Col_Offsets,
	bd: ^Batch_Data,
	nodes: []tape.Node,
	start_w: int,
	lax_utf8: bool,
	steps: ^u64 = nil,
	max_steps := u64(0),
) -> (tolerated: bool, next_w: int, err: tape.Error) #no_bounds_check {
	blen := int(bd.length)
	if max_steps > 0 && steps != nil {
		if u64(blen) > max_steps - steps^ {
			return false, start_w, tape.Exceeded{at = 0, kind = .Steps}
		}
		steps^ += u64(blen)
	}
	ncols := len(fields)
	row_sp := u16(min(ncols, int(tape.MAX_CHILDREN)))
	row_stride := 1 + ncols
	w := start_w
	for r_base := 0; r_base < blen; r_base += FLAT_CHUNK_ROWS {
		r_end := min(r_base + FLAT_CHUNK_ROWS, blen)
		chunk_n := r_end - r_base
		p := raw_data(nodes)[w:]
		for _ in 0 ..< chunk_n {
			p[0] = {n = u32(row_stride), kind = .Object, role = .Value, spelling = row_sp}
			p = p[row_stride:]
		}
		for &fld, ci in fields {
			tol, serr := fill_flat_column(backing, &fld, bd, col_offs[ci].node_lo, col_offs[ci].buf_lo, r_base, r_end, raw_data(nodes)[w + 1 + ci:], row_stride, lax_utf8)
			if serr != nil {
				return false, w, serr
			}
			tolerated ||= tol
		}
		w += chunk_n * row_stride
	}
	return tolerated, w, nil
}

// Formats temporal/decimal buffers into `(offsets, text)` tables in `slab` and replaces
// `bd.bufs[buf_lo + 1]` so `scalar_node_for_cell` reads them in O(1). When `slab == nil`, validates only.
@(private, require_results)
format_field_into_slab :: proc(
	backing: []u8,
	slab: ^[dynamic]u8,
	fld: ^Field,
	bd: ^Batch_Data,
	node_lo, buf_lo: int,
	budget: tape.Budget = {},
	shared_mem: ^u64 = nil,
	steps: ^u64 = nil,
	backing_is_slab := false,
) -> tape.Error {
	if fld.has_dict {
		return nil
	}
	#partial switch fld.kind {
	case .Date, .Time, .Timestamp, .Decimal:
		fn := bd.nodes[node_lo]
		w := u64(fixed_byte_width(fld))
		vspan := bd.bufs[buf_lo + 1]
		if fn.length < 0 || w == 0 || fn.length > max(i64) / max(i64(w), 4) - 1 || u64(fn.length) > vspan.n / w || u64(fn.length) > u64(max(int)) {
			return fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Batch)
		}
		n := int(fn.length)
		if steps != nil {
			tape.step_charge(steps, budget.steps, u64(n), bd.body_offset) or_return
		}
		tmp_buf: [256]u8 = ---
		if slab == nil {
			for r in 0 ..< n {
				if !bit_is_valid(backing, bd.bufs[buf_lo], r) {
					continue
				}
				if _, fok := format_temporal_decimal_cell(backing, fld, vspan.lo + u64(r) * w, tmp_buf[:]); !fok {
					return fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Batch)
				}
			}
			return nil
		}
		// Layout appended to `slab`: `(n + 1) * u32le` offsets followed by concatenated formatted text bytes.
		offs_lo := u64(len(slab^))
		offs_bytes_u64 := (u64(n) + 1) * 4
		if offs_bytes_u64 > u64(max(int)) - u64(len(slab^)) {
			return tape.Exceeded{at = bd.body_offset, kind = .Memory}
		}
		offs_bytes := int(offs_bytes_u64)
		charge_slab_mem(len(slab^), offs_bytes_u64, budget, shared_mem, bd.body_offset) or_return
		if rerr := non_zero_resize(slab, len(slab^) + offs_bytes); rerr != nil {
			return rerr
		}
		text_start := u64(len(slab^))
		pending_mem := u64(0)
		for r in 0 ..< n {
			cur_rel_u64 := u64(len(slab^)) - text_start
			if cur_rel_u64 > u64(max(u32)) {
				return tape.Exceeded{at = bd.body_offset, kind = .Memory}
			}
			intrinsics.unaligned_store((^u32le)(raw_data(slab^)[offs_lo + u64(r) * 4:]), u32le(cur_rel_u64))
			if !bit_is_valid(slab^[:], bd.bufs[buf_lo], r) {
				continue
			}
			src_buf := slab^[:] if backing_is_slab else backing
			fl, fok := format_temporal_decimal_cell(src_buf, fld, vspan.lo + u64(r) * w, tmp_buf[:])
			if !fok {
				return fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Batch)
			}
			if shared_mem != nil {
				pending_mem += u64(fl)
				if pending_mem >= 4096 {
					charge_slab_mem(len(slab^), pending_mem, budget, shared_mem, bd.body_offset) or_return
					pending_mem = 0
				}
			} else {
				charge_slab_mem(len(slab^), u64(fl), budget, nil, bd.body_offset) or_return
			}
			if fl > 0 {
				if _, aerr := append(slab, ..tmp_buf[:fl]); aerr != nil {
					return aerr
				}
			}
		}
		if shared_mem != nil && pending_mem > 0 {
			charge_slab_mem(len(slab^), pending_mem, budget, shared_mem, bd.body_offset) or_return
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
			return format_field_into_slab(backing, slab, &fld.children[0], bd, node_lo + 1, buf_lo + 2, budget, shared_mem, steps, backing_is_slab)
		}
	case .Fixed_Size_List:
		if len(fld.children) == 1 {
			return format_field_into_slab(backing, slab, &fld.children[0], bd, node_lo + 1, buf_lo + 1, budget, shared_mem, steps, backing_is_slab)
		}
	case .Struct:
		c_ni := node_lo + 1
		c_bi := buf_lo + 1
		for &cf in fld.children {
			if field_needs_format(&cf) {
				format_field_into_slab(backing, slab, &cf, bd, c_ni, c_bi, budget, shared_mem, steps, backing_is_slab) or_return
			}
			cn, cb := field_layout_counts(&cf)
			c_ni += cn
			c_bi += cb
		}
	}
	return nil
}

@(private = "file", cold, require_results)
dict_scalar_node_for_cell :: #force_no_inline proc "contextless" (
	backing: []u8,
	fld: ^Field,
	bd: ^Batch_Data,
	buf_lo: int,
	row: int,
	lax_utf8: bool,
) -> (node: tape.Node, tolerated: bool, err: tape.Error) #no_bounds_check {
	if !bit_is_valid(backing, bd.bufs[buf_lo], row) {
		return {kind = .Null, role = .Value}, false, nil
	}
	didx, iok := read_dict_index(backing, fld, bd.bufs[buf_lo + 1], row)
	if !iok || didx < 0 {
		return {}, false, fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Batch)
	}
	pd, dok := find_prepared_dict(bd.dicts, fld.dict_id)
	if !dok || didx >= pd.bd.length {
		return {}, false, fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Batch)
	}
	val_backing := bd.dict_backing if bd.dict_backing != nil else backing
	return scalar_node_for_cell(val_backing, &pd.val_fld, &pd.bd, 0, 0, int(didx), lax_utf8)
}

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
	if intrinsics.expect(fld.has_dict, false) {
		return dict_scalar_node_for_cell(backing, fld, bd, buf_lo, row, lax_utf8)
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
		fspan, text_base, text_max, kind, sp, lok := formatted_slab_layout(fld, bd, node_lo, buf_lo, i64(row) + 1)
		if !lok {
			return {}, false, fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Batch)
		}
		lo := u32(intrinsics.unaligned_load((^u32le)(raw_data(backing)[fspan.lo + u64(row) * 4:])))
		hi := u32(intrinsics.unaligned_load((^u32le)(raw_data(backing)[fspan.lo + (u64(row) + 1) * 4:])))
		if hi < lo || u64(hi) > text_max {
			return {}, false, fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Offsets)
		}
		return {lo = text_base + u64(lo), n = hi - lo, kind = kind, role = .Value, spelling = sp}, false, nil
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
push_count :: #force_inline proc(
	counts: ^[dynamic]tape.Child_Count,
	nodes_len: int,
	item: tape.Child_Count,
	mem_limit: u64,
	slab_bytes: u64,
) -> tape.Error {
	if mem_limit > 0 && slab_bytes + u64(nodes_len) * size_of(tape.Node) + u64(len(counts^) + 1) * size_of(tape.Child_Count) > mem_limit {
		return tape.Exceeded{at = 0, kind = .Memory}
	}
	append(counts, item) or_return
	return nil
}

@(private)
Emit_Limits :: struct {
	max_nodes:  u64,
	eff_lim:    u64,
	mem_limit:  u64,
	slab_bytes: u64,
	max_depth:  u64,
	max_steps:  u64,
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
	depth: u64,
	steps: ^u64,
	lim: ^Emit_Limits,
) -> tape.Error {
	if u64(len(nodes^)) >= lim.eff_lim {
		return tape.Exceeded{at = 0, kind = .Nodes if u64(len(nodes^)) >= lim.max_nodes else .Memory}
	}
	if depth > lim.max_depth {
		return tape.Exceeded{at = bd.body_offset, kind = .Depth}
	}
	if lim.max_steps > 0 {
		steps^ += 1
		if steps^ > lim.max_steps {
			return tape.Exceeded{at = bd.body_offset, kind = .Steps}
		}
	}
	if intrinsics.expect(fld.has_dict, false) {
		if row < 0 { return fault_at(bd.body_offset, .Bad_Batch) }
		if !bit_is_valid(backing, bd.bufs[buf_lo], row) {
			return push_node(nodes, tape.Node{kind = .Null, role = .Value})
		}
		didx, iok := read_dict_index(backing, fld, bd.bufs[buf_lo + 1], row)
		if !iok || didx < 0 {
			return fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Batch)
		}
		pd, dok := find_prepared_dict(bd.dicts, fld.dict_id)
		if !dok || didx >= pd.bd.length {
			return fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Batch)
		}
		return emit_value_nodes(nodes, counts, backing, pd.name_spans, &pd.val_fld, &pd.bd, 0, 0, int(didx), lax_utf8, tolerated, depth, steps, lim)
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
			push_count(counts, len(nodes^), {node = tape.Node_Index(arr_idx), count = elem_n}, lim.mem_limit, lim.slab_bytes) or_return
		}
		for ei := int(lo); ei < int(hi); ei += 1 {
			emit_value_nodes(nodes, counts, backing, name_spans, &fld.children[0], bd, node_lo + 1, buf_lo + 2, ei, lax_utf8, tolerated, depth + 1, steps, lim) or_return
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
			push_count(counts, len(nodes^), {node = tape.Node_Index(arr_idx), count = elem_n}, lim.mem_limit, lim.slab_bytes) or_return
		}
		for ei := int(lo); ei < int(hi); ei += 1 {
			emit_value_nodes(nodes, counts, backing, name_spans, &fld.children[0], bd, node_lo + 1, buf_lo + 2, ei, lax_utf8, tolerated, depth + 1, steps, lim) or_return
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
		elem_n := u32(lsz)
		sp := u16(min(elem_n, u32(tape.MAX_CHILDREN)))
		push_node(nodes, tape.Node{kind = .Array, role = .Value, spelling = sp}) or_return
		if elem_n >= u32(tape.MAX_CHILDREN) {
			push_count(counts, len(nodes^), {node = tape.Node_Index(arr_idx), count = elem_n}, lim.mem_limit, lim.slab_bytes) or_return
		}
		base := int(i64(row) * lsz)
		end_i := int((i64(row) + 1) * lsz)
		for ei in base ..< end_i {
			emit_value_nodes(nodes, counts, backing, name_spans, &fld.children[0], bd, node_lo + 1, buf_lo + 1, ei, lax_utf8, tolerated, depth + 1, steps, lim) or_return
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
		elem_n := u32(hi - lo)
		sp := u16(min(elem_n, u32(tape.MAX_CHILDREN)))
		// Arrow Map has 1 child: Struct<key, value>. Emit as JSON Object when keys are Utf8/Large_Utf8,
		// else as Array of `{key, value}` objects.
		if map_is_string_keyed(fld) {
			key_fld := &entries.children[0]
			val_fld := &entries.children[1]
			k_ni := node_lo + 2
			k_bi := buf_lo + 3
			kn, kb := field_layout_counts_fast(key_fld)
			v_ni := k_ni + kn
			v_bi := k_bi + kb

			obj_idx := len(nodes^)
			push_node(nodes, tape.Node{kind = .Object, role = .Value, spelling = sp}) or_return
			if elem_n >= u32(tape.MAX_CHILDREN) {
				push_count(counts, len(nodes^), {node = tape.Node_Index(obj_idx), count = elem_n}, lim.mem_limit, lim.slab_bytes) or_return
			}
			for ei := int(lo); ei < int(hi); ei += 1 {
				kn_node, ktol, kerr := scalar_node_for_cell(backing, key_fld, bd, k_ni, k_bi, ei, lax_utf8)
				if kerr != nil { return kerr }
				tolerated^ ||= ktol
				kn_node.role = .Key
				kn_node.kind = .String
				if u64(len(nodes^)) >= lim.eff_lim { return tape.Exceeded{at = 0, kind = .Nodes if u64(len(nodes^)) >= lim.max_nodes else .Memory} }
				push_node(nodes, kn_node) or_return
				emit_value_nodes(nodes, counts, backing, name_spans, val_fld, bd, v_ni, v_bi, ei, lax_utf8, tolerated, depth + 1, steps, lim) or_return
			}
			nodes[obj_idx].n = u32(len(nodes^) - obj_idx)
			return nil
		}
		arr_idx := len(nodes^)
		push_node(nodes, tape.Node{kind = .Array, role = .Value, spelling = sp}) or_return
		if elem_n >= u32(tape.MAX_CHILDREN) {
			push_count(counts, len(nodes^), {node = tape.Node_Index(arr_idx), count = elem_n}, lim.mem_limit, lim.slab_bytes) or_return
		}
		for ei := int(lo); ei < int(hi); ei += 1 {
			emit_value_nodes(nodes, counts, backing, name_spans, entries, bd, node_lo + 1, buf_lo + 2, ei, lax_utf8, tolerated, depth + 1, steps, lim) or_return
		}
		nodes[arr_idx].n = u32(len(nodes^) - arr_idx)
		return nil
	case .Struct:
		if !bit_is_valid(backing, bd.bufs[buf_lo], row) {
			return push_node(nodes, tape.Node{kind = .Null, role = .Value})
		}
		obj_idx := len(nodes^)
		nch := u32(len(fld.children))
		sp := u16(min(nch, u32(tape.MAX_CHILDREN)))
		push_node(nodes, tape.Node{kind = .Object, role = .Value, spelling = sp}) or_return
		if nch >= u32(tape.MAX_CHILDREN) {
			push_count(counts, len(nodes^), {node = tape.Node_Index(obj_idx), count = nch}, lim.mem_limit, lim.slab_bytes) or_return
		}
		c_ni := node_lo + 1
		c_bi := buf_lo + 1
		for &cf in fld.children {
			if u64(len(nodes^)) >= lim.eff_lim {
				return tape.Exceeded{at = 0, kind = .Nodes if u64(len(nodes^)) >= lim.max_nodes else .Memory}
			}
			klo, kn := field_name_span(&cf, name_spans, c_ni)
			push_node(nodes, tape.Node{lo = klo, n = kn, kind = .String, role = .Key, spelling = field_key_spelling(&cf)}) or_return
			emit_value_nodes(nodes, counts, backing, name_spans, &cf, bd, c_ni, c_bi, row, lax_utf8, tolerated, depth + 1, steps, lim) or_return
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
