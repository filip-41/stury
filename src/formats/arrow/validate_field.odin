package arrow

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/base/zstd"
import "stury:lib/core/tape"

// Arrow IPC field validation: depth, validity bitmaps, `null_count`, fixed widths,
// monotonic in-bounds offsets, UTF-8 validity, temporal/decimal formatting, and `.Refuse` Map duplicate keys.

@(private, require_results)
batch_buf_src_off :: #force_inline proc "contextless" (bd: ^Batch_Data, bi: int) -> u64 {
	if bi >= 0 && bi < len(bd.raw_bufs) {
		if bd.raw_bufs[bi].length > 0 {
			return bd.body_offset + u64(bd.raw_bufs[bi].offset)
		}
		return bd.body_offset
	}
	if bi >= 0 && bi < len(bd.bufs) && bd.bufs[bi].n > 0 {
		return bd.bufs[bi].lo
	}
	return bd.body_offset
}

@(private, require_results)
batch_utf8_src_off :: #force_inline proc "contextless" (bd: ^Batch_Data, data_bi: int, elem_lo: u64) -> u64 {
	base := batch_buf_src_off(bd, data_bi)
	return base + elem_lo if bd.compression == .None else base
}

// Validates one column directly from `src` and `rb`, using the same checks as `build`.
@(private, require_results)
validate_field_data :: proc(
	src: []u8,
	rb: ^Record_Batch_Meta,
	fld: ^Field,
	co: Col_Offsets,
	lax_utf8: bool,
	budget: tape.Budget,
	steps: ^u64,
	scratch: ^[dynamic]u8,
	tmp: ^[dynamic]u8,
	allocator: runtime.Allocator,
	zdec: ^zstd.Decoder,
	dups: tape.Duplicates = .Last,
	seed := u64(0),
	dicts: []Prepared_Dict = nil,
	dict_backing: []u8 = nil,
) -> tape.Error {
	stack_bufs: [64]Buf_Span = ---
	bufs: []Buf_Span
	heap_bufs: []Buf_Span
	if len(rb.buffers) <= len(stack_bufs) {
		bufs = stack_bufs[:len(rb.buffers)]
	} else {
		hb, aerr := tape.alloc_slice(Buf_Span, len(rb.buffers), allocator)
		if aerr != nil {
			return aerr
		}
		heap_bufs = hb
		bufs = hb
	}
	defer if heap_bufs != nil {
		delete(heap_bufs, allocator)
	}

	need_slab := rb.compression != .None
	if !need_slab {
		for k in co.buf_lo ..< co.buf_lo + co.buf_n {
			bdesc := rb.buffers[k]
			bufs[k] = {lo = rb.body_offset + u64(bdesc.offset), n = u64(bdesc.length)} if bdesc.length > 0 else {}
		}
	} else {
		clear(scratch)
		load_column_buffers(src, rb, co, true, scratch, tmp, zdec, bufs, budget, tape.effective_decomp_limit(budget), allocator) or_return
	}
	backing := scratch[:] if need_slab else src

	bd := Batch_Data{
		length       = rb.length,
		body_offset  = rb.body_offset,
		compression  = rb.compression,
		nodes        = rb.nodes,
		raw_bufs     = rb.buffers,
		bufs         = bufs,
		dicts        = dicts,
		dict_backing = dict_backing,
	}
	validate_prepared_field(backing, fld, &bd, co.node_lo, co.buf_lo, check_utf8 = !lax_utf8, lax_utf8 = lax_utf8, dups = dups, budget = budget, steps = steps, depth = 2, allocator = allocator, seed = seed) or_return
	if !fld.has_dict && field_needs_format(fld) {
		format_field_into_slab(backing, nil, fld, &bd, co.node_lo, co.buf_lo, steps = steps, budget = budget) or_return
	}
	return nil
}

@(private = "file", require_results)
validate_map_no_dup_keys_prepared :: proc(
	backing: []u8,
	bd: ^Batch_Data,
	map_val_span: Buf_Span,
	map_off_span: Buf_Span,
	map_len: int,
	key_fld: ^Field,
	k_ni, k_bi: int,
	lax_utf8: bool,
	budget: tape.Budget,
	steps: ^u64,
	allocator: runtime.Allocator,
	seed: u64,
) -> tape.Error {
	need_k_last := k_bi + (1 if key_fld.has_dict else 2)
	if map_len == 0 || k_ni < 0 || k_ni >= len(bd.nodes) || k_bi < 0 || need_k_last >= len(bd.bufs) {
		return nil
	}
	kfn := bd.nodes[k_ni]
	kdat_span := Buf_Span{} if key_fld.has_dict else bd.bufs[k_bi + 2]
	key_backing := bd.dict_backing if (key_fld.has_dict && bd.dict_backing != nil) else backing
	seen := make([dynamic]tape.Token, allocator)
	defer delete(seen)
	spill := make([dynamic]u32, allocator)
	defer delete(spill)
	small_slots: [64]u32 = ---
	@(static, rodata) lax_fmt := tape.Format{same_text = tape.lax_same_text, key_hash = tape.lax_key_hash}
	for r in 0 ..< map_len {
		if !bit_is_valid(backing, map_val_span, r) {
			continue
		}
		lo := i32(intrinsics.unaligned_load((^i32le)(raw_data(backing)[map_off_span.lo + u64(r) * 4:])))
		hi := i32(intrinsics.unaligned_load((^i32le)(raw_data(backing)[map_off_span.lo + u64(r + 1) * 4:])))
		if lo < 0 || hi < lo || i64(hi) > kfn.length {
			return fault_at(batch_buf_src_off(bd, k_bi + 1), .Bad_Offsets)
		}
		ent_n := int(hi - lo)
		if ent_n <= 1 {
			continue
		}
		if steps != nil {
			tape.step_charge(steps, budget.steps, u64(ent_n), bd.body_offset) or_return
		}
		slots_len, sok := tape.tabular_slots_len(ent_n)
		if !sok {
			return tape.Exceeded{at = bd.body_offset, kind = .Memory}
		}
		if budget.memory > 0 && u64(ent_n) * size_of(tape.Token) + u64(slots_len) * size_of(u32) > budget.memory {
			return tape.Exceeded{at = bd.body_offset, kind = .Memory}
		}
		clear(&seen)
		if ent_n > cap(seen) {
			non_zero_reserve(&seen, ent_n) or_return
		}
		slots: []u32
		if slots_len <= len(small_slots) {
			slots = small_slots[:slots_len]
		} else {
			if slots_len > cap(spill) {
				non_zero_reserve(&spill, slots_len) or_return
			}
			resize(&spill, slots_len) or_return
			slots = spill[:slots_len]
		}
		if slots_len > 0 {
			runtime.mem_zero(raw_data(slots), slots_len * size_of(u32))
		}
		for ei := int(lo); ei < int(hi); ei += 1 {
			ktok, _, kerr := scalar_node_for_cell(backing, key_fld, bd, k_ni, k_bi, ei, lax_utf8)
			if kerr != nil { return kerr }
			if ktok.kind == .Null {
				// Match `emit_value_nodes`, which materializes null Map keys as empty string `""`.
				ktok = {kind = .String, role = .Key}
			} else {
				ktok.role = .Key
			}
			append(&seen, ktok) or_return
		}
		if rep := tape.fill_tabular_slots(key_backing, &lax_fmt, seen[:], slots, seed); rep >= 0 {
			ktok := seen[rep]
			dup_at := batch_buf_src_off(bd, k_bi)
			if bit_is_valid(backing, bd.bufs[k_bi], int(lo) + rep) {
				if key_fld.has_dict {
					dup_at = batch_buf_src_off(bd, k_bi + 1)
				} else {
					dup_at = batch_utf8_src_off(bd, k_bi + 2, ktok.lo - kdat_span.lo)
				}
			}
			return fault_at(dup_at, .Duplicate_Column)
		}
	}
	return nil
}

@(private = "file", require_results)
validate_offsets :: #force_inline proc "contextless" (
	$T: typeid,
	backing: []u8,
	ospan: Buf_Span,
	length, max_end: i64,
) -> (first, prev: i64, ok: bool) #no_bounds_check {
	w :: u64(size_of(T))
	V :: i32 when size_of(T) == 4 else i64
	if length <= 0 {
		return 0, 0, true
	}
	if u64(length) > max(u64) / w - 1 || ospan.n < (u64(length) + 1) * w {
		return 0, 0, false
	}
	offs_base := raw_data(backing)[ospan.lo:]
	first_v := V(intrinsics.unaligned_load((^T)(offs_base)))
	if first_v < 0 {
		return 0, 0, false
	}
	prev_v := first_v
	for r in 1 ..= int(length) {
		cur_v := V(intrinsics.unaligned_load((^T)(offs_base[u64(r) * w:])))
		when size_of(T) == 8 {
			if cur_v < prev_v || u64(cur_v - prev_v) > u64(max(u32)) {
				return 0, 0, false
			}
		} else {
			if cur_v < prev_v {
				return 0, 0, false
			}
		}
		prev_v = cur_v
	}
	if i64(prev_v) > max_end {
		return 0, 0, false
	}
	return i64(first_v), i64(prev_v), true
}

@(private = "file", require_results)
validate_utf8_offsets :: #force_inline proc "contextless" (
	$T: typeid,
	backing: []u8,
	bd: ^Batch_Data,
	buf_lo: int,
	vspan, ospan, dspan: Buf_Span,
	length: i64,
	check_utf8: bool,
) -> tape.Error #no_bounds_check {
	w :: u64(size_of(T))
	if length <= 0 {
		return nil
	}
	first, prev, ok := validate_offsets(T, backing, ospan, length, i64(dspan.n))
	if !ok {
		return fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Offsets)
	}
	if check_utf8 && prev > first {
		span := backing[dspan.lo + u64(first):][:u64(prev - first)]
		if kernel.ascii_prefix(span) != len(span) {
			offs_base := raw_data(backing)[ospan.lo:]
			lo := first
			for r in 0 ..< int(length) {
				hi := i64(intrinsics.unaligned_load((^T)(offs_base[u64(r + 1) * w:])))
				if hi > lo && bit_is_valid(backing, vspan, r) {
					if !kernel.utf8_valid(backing[dspan.lo + u64(lo):][:u32(hi - lo)]) {
						return fault_at(batch_utf8_src_off(bd, buf_lo + 2, u64(lo)), .Invalid_Utf8)
					}
				}
				lo = hi
			}
		}
	}
	return nil
}

@(private, require_results)
validate_prepared_field :: proc(
	backing: []u8,
	fld: ^Field,
	bd: ^Batch_Data,
	node_lo, buf_lo: int,
	check_utf8 := false,
	lax_utf8 := false,
	dups := tape.Duplicates.Last,
	budget := tape.Budget{},
	steps: ^u64 = nil,
	depth := u64(2),
	allocator := context.allocator,
	seed := u64(0),
) -> tape.Error {
	max_depth := tape.read_depth({budget = budget})
	if depth > max_depth {
		return tape.Exceeded{at = bd.body_offset, kind = .Depth}
	}
	if node_lo < 0 || node_lo >= len(bd.nodes) {
		return fault_at(bd.body_offset, .Bad_Batch)
	}
	fn := bd.nodes[node_lo]
	if fn.length < 0 || fn.null_count < -1 || fn.null_count > fn.length || fn.length > i64(max(int)) {
		return fault_at(bd.body_offset, .Bad_Batch)
	}
	if budget.steps > 0 && steps != nil {
		steps^ += 1
		if steps^ > budget.steps {
			return tape.Exceeded{at = bd.body_offset, kind = .Steps}
		}
	}
	need_bitmap := u64(fn.length / 8 + (1 if (fn.length & 7) != 0 else 0))

	if fld.has_dict {
		vspan := bd.bufs[buf_lo]
		if (fn.null_count > 0 && vspan.n == 0) || (vspan.n > 0 && vspan.n < need_bitmap) {
			return fault_at(batch_buf_src_off(bd, buf_lo), .Bad_Batch)
		}
		w := int(fld.dict_index_bits / 8)
		if w <= 0 || u64(fn.length) > max(u64) / u64(w) {
			return fault_at(batch_buf_src_off(bd, buf_lo), .Bad_Batch)
		}
		dspan := bd.bufs[buf_lo + 1]
		if dspan.n < u64(fn.length) * u64(w) {
			return fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Batch)
		}
		pd, dok := find_prepared_dict(bd.dicts, fld.dict_id)
		if !dok {
			return fault_at(bd.body_offset, .Bad_Batch)
		}
		if budget.steps > 0 && steps != nil {
			tape.step_charge(steps, budget.steps, u64(fn.length), bd.body_offset) or_return
		}
		for r in 0 ..< int(fn.length) {
			if !bit_is_valid(backing, vspan, r) {
				continue
			}
			didx, iok := read_dict_index(backing, fld, dspan, r)
			if !iok || didx < 0 || didx >= pd.bd.length {
				return fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Batch)
			}
		}
		return nil
	}

	if fld.kind == .Null {
		return nil
	}
	vspan := bd.bufs[buf_lo]
	if (fn.null_count > 0 && vspan.n == 0) || (vspan.n > 0 && vspan.n < need_bitmap) {
		return fault_at(batch_buf_src_off(bd, buf_lo), .Bad_Batch)
	}
	#partial switch fld.kind {
	case .Bool:
		dspan := bd.bufs[buf_lo + 1]
		if dspan.n < need_bitmap {
			return fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Batch)
		}
		return nil
	case .Int, .Floating_Point, .Date, .Time, .Timestamp, .Decimal, .Fixed_Size_Bin:
		w := fixed_byte_width(fld)
		if w < 0 || (w > 0 && u64(fn.length) > max(u64) / u64(w)) {
			return fault_at(batch_buf_src_off(bd, buf_lo), .Bad_Batch)
		}
		dspan := bd.bufs[buf_lo + 1]
		if dspan.n < u64(fn.length) * u64(w) {
			return fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Batch)
		}
		return nil
	case .Utf8, .Binary:
		if budget.steps > 0 && steps != nil { tape.step_charge(steps, budget.steps, u64(fn.length), bd.body_offset) or_return }
		return validate_utf8_offsets(i32le, backing, bd, buf_lo, vspan, bd.bufs[buf_lo + 1], bd.bufs[buf_lo + 2], fn.length, check_utf8 && fld.kind == .Utf8 && !lax_utf8)
	case .Large_Utf8, .Large_Binary:
		if budget.steps > 0 && steps != nil { tape.step_charge(steps, budget.steps, u64(fn.length), bd.body_offset) or_return }
		return validate_utf8_offsets(i64le, backing, bd, buf_lo, vspan, bd.bufs[buf_lo + 1], bd.bufs[buf_lo + 2], fn.length, check_utf8 && fld.kind == .Large_Utf8 && !lax_utf8)
	case .List, .Map:
		if len(fld.children) != 1 || node_lo + 1 >= len(bd.nodes) {
			return fault_at(batch_buf_src_off(bd, buf_lo), .Bad_Batch)
		}
		if budget.steps > 0 && steps != nil { tape.step_charge(steps, budget.steps, u64(fn.length), bd.body_offset) or_return }
		ospan := bd.bufs[buf_lo + 1]
		if _, _, ok := validate_offsets(i32le, backing, ospan, fn.length, bd.nodes[node_lo + 1].length); !ok {
			return fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Offsets)
		}
		validate_prepared_field(backing, &fld.children[0], bd, node_lo + 1, buf_lo + 2, check_utf8, lax_utf8, dups, budget, steps, depth + 1, allocator, seed) or_return
		if fld.kind == .Map && dups == .Refuse && map_is_string_keyed(fld) {
			prev_utf8 := bd.utf8_checked
			bd.utf8_checked = check_utf8 && !lax_utf8
			defer bd.utf8_checked = prev_utf8
			validate_map_no_dup_keys_prepared(backing, bd, vspan, ospan, int(fn.length), &fld.children[0].children[0], node_lo + 2, buf_lo + 3, lax_utf8, budget, steps, allocator, seed) or_return
		}
		return nil
	case .Large_List:
		if len(fld.children) != 1 || node_lo + 1 >= len(bd.nodes) {
			return fault_at(batch_buf_src_off(bd, buf_lo), .Bad_Batch)
		}
		if budget.steps > 0 && steps != nil { tape.step_charge(steps, budget.steps, u64(fn.length), bd.body_offset) or_return }
		if _, _, ok := validate_offsets(i64le, backing, bd.bufs[buf_lo + 1], fn.length, bd.nodes[node_lo + 1].length); !ok {
			return fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Offsets)
		}
		return validate_prepared_field(backing, &fld.children[0], bd, node_lo + 1, buf_lo + 2, check_utf8, lax_utf8, dups, budget, steps, depth + 1, allocator, seed)
	case .Fixed_Size_List:
		if len(fld.children) != 1 || node_lo + 1 >= len(bd.nodes) || fld.bit_width < 0 {
			return fault_at(batch_buf_src_off(bd, buf_lo), .Bad_Batch)
		}
		lsz := i64(fld.bit_width)
		if lsz > 0 && (fn.length > max(i64) / lsz || fn.length * lsz > bd.nodes[node_lo + 1].length) {
			return fault_at(batch_buf_src_off(bd, buf_lo), .Bad_Batch)
		}
		return validate_prepared_field(backing, &fld.children[0], bd, node_lo + 1, buf_lo + 1, check_utf8, lax_utf8, dups, budget, steps, depth + 1, allocator, seed)
	case .Struct:
		c_ni := node_lo + 1
		c_bi := buf_lo + 1
		for &cf in fld.children {
			validate_prepared_field(backing, &cf, bd, c_ni, c_bi, check_utf8, lax_utf8, dups, budget, steps, depth + 1, allocator, seed) or_return
			cn, cb := field_layout_counts(&cf)
			c_ni += cn
			c_bi += cb
		}
		return nil
	case:
		return fault_at(bd.body_offset, .Unsupported_Type)
	}
}
