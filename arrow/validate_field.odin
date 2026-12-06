package arrow

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/base/zstd"
import "stury:lib/core/tape"

// Unified Arrow IPC field validation shared across `validate`, `build`, `scan`, `find`, and `records`:
// validates depth, validity bitmap lengths, `null_count`, fixed widths, monotonic in-bounds offsets,
// UTF-8 validity across valid cells, temporal/decimal cell formatting, and `.Refuse` Map duplicate keys.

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

// Validates one top-level or nested column directly from `src` and `rb`, delegating to the same
// `validate_prepared_field` + `validate_field_format` pipeline used by `build` so verdicts and fault offsets match.
@(private, require_results)
validate_field_data :: proc(
	src: []u8,
	rb: ^Record_Batch_Meta,
	fld: ^Field,
	ni, bi: ^int,
	lax_utf8: bool,
	budget: tape.Budget,
	steps: ^u64,
	depth: u64,
	scratch: ^[dynamic]u8,
	allocator: runtime.Allocator,
	zdec: ^zstd.Decoder = nil,
	dups: tape.Duplicates = .Last,
) -> tape.Error {
	node_lo := ni^
	buf_lo := bi^
	cn, cb := field_layout_counts(fld)
	ni^ += cn
	bi^ += cb

	stack_bufs: [64]Buf_Span = ---
	bufs: []Buf_Span
	heap_bufs: []Buf_Span
	if len(rb.buffers) <= len(stack_bufs) {
		bufs = stack_bufs[:len(rb.buffers)]
	} else {
		hb, aerr := alloc_slice(Buf_Span, len(rb.buffers), allocator)
		if aerr != nil {
			return aerr
		}
		heap_bufs = hb
		bufs = hb
	}
	defer if heap_bufs != nil {
		delete(heap_bufs, allocator)
	}

	max_decomp := effective_decomp_limit(budget)
	backing: []u8
	if rb.compression == .None {
		for k in buf_lo ..< buf_lo + cb {
			if k < 0 || k >= len(rb.buffers) {
				return fault_at(rb.body_offset, .Bad_Batch)
			}
			bdesc := rb.buffers[k]
			bufs[k] = {lo = rb.body_offset + u64(bdesc.offset), n = u64(bdesc.length)} if bdesc.length > 0 else {}
		}
		backing = src
	} else {
		clear(scratch)
		tmp: [dynamic]u8
		tmp.allocator = allocator
		defer delete(tmp)
		for k in buf_lo ..< buf_lo + cb {
			if k < 0 || k >= len(rb.buffers) {
				return fault_at(rb.body_offset, .Bad_Batch)
			}
			bdesc := rb.buffers[k]
			if bdesc.length == 0 {
				bufs[k] = {}
				continue
			}
			raw := load_buffer_raw(src, rb, k, &tmp, max_decomp, allocator, zdec) or_return
			if budget.memory > 0 && u64(len(scratch^)) + u64(len(raw)) > budget.memory {
				return tape.Exceeded{at = rb.body_offset, kind = .Memory}
			}
			lo := u64(len(scratch^))
			if len(raw) > 0 {
				if _, aerr := append(scratch, ..raw); aerr != nil {
					return aerr
				}
			}
			bufs[k] = {lo = lo, n = u64(len(raw))}
		}
		backing = scratch[:]
	}

	bd := Batch_Data{
		length      = rb.length,
		body_offset = rb.body_offset,
		compression = rb.compression,
		nodes       = rb.nodes,
		raw_bufs    = rb.buffers,
		bufs        = bufs,
	}
	validate_prepared_field(backing, fld, &bd, node_lo, buf_lo, check_utf8 = !lax_utf8, lax_utf8 = lax_utf8, dups = dups, budget = budget, steps = steps, depth = depth, allocator = allocator) or_return
	if field_needs_format(fld) {
		validate_field_format(backing, fld, &bd, node_lo, buf_lo) or_return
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
) -> tape.Error {
	if map_len == 0 || k_ni < 0 || k_ni >= len(bd.nodes) || k_bi + 2 >= len(bd.bufs) {
		return nil
	}
	kfn := bd.nodes[k_ni]
	kval_span := bd.bufs[k_bi]
	koff_span := bd.bufs[k_bi + 1]
	kdat_span := bd.bufs[k_bi + 2]
	is_large := key_fld.kind == .Large_Utf8
	stride := u64(8 if is_large else 4)
	if kfn.length < 0 || kfn.null_count < 0 || kfn.null_count > kfn.length || u64(kfn.length) > max(u64) / stride - 1 {
		return fault_at(batch_buf_src_off(bd, k_bi + 1), .Bad_Offsets)
	}
	need_kbm := u64(kfn.length / 8 + (1 if (kfn.length & 7) != 0 else 0))
	if (kfn.null_count > 0 && kval_span.n == 0) || (kval_span.n > 0 && kval_span.n < need_kbm) {
		return fault_at(batch_buf_src_off(bd, k_bi), .Bad_Batch)
	}
	if kfn.length > 0 && koff_span.n < (u64(kfn.length) + 1) * stride {
		return fault_at(batch_buf_src_off(bd, k_bi + 1), .Bad_Offsets)
	}
	kdat_b := backing[kdat_span.lo:][:kdat_span.n] if kdat_span.n > 0 else nil
	Map_Dup_Slot :: struct {
		hash: u32,
		idx:  u32, // 1-based index into `seen`, 0 = empty
	}
	seen := make([dynamic]tape.Token, allocator)
	defer delete(seen)
	spill := make([dynamic]Map_Dup_Slot, allocator)
	defer delete(spill)
	small_tab: [64]Map_Dup_Slot = ---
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
		if budget.steps > 0 && steps != nil {
			steps^ += u64(ent_n)
			if steps^ > budget.steps {
				return tape.Exceeded{at = bd.body_offset, kind = .Steps}
			}
		}
		clear(&seen)
		if ent_n > max(int) / 4 {
			return tape.Exceeded{at = bd.body_offset, kind = .Memory}
		}
		if budget.memory > 0 && u64(ent_n) * size_of(tape.Token) > budget.memory {
			return tape.Exceeded{at = bd.body_offset, kind = .Memory}
		}
		cap_slots := 8
		for cap_slots < ent_n * 2 {
			cap_slots <<= 1
		}
		tab: []Map_Dup_Slot
		if cap_slots <= len(small_tab) {
			tab = small_tab[:cap_slots]
		} else {
			if budget.memory > 0 && u64(cap_slots) * size_of(Map_Dup_Slot) > budget.memory {
				return tape.Exceeded{at = bd.body_offset, kind = .Memory}
			}
			if rerr := resize(&spill, cap_slots); rerr != nil { return rerr }
			tab = spill[:cap_slots]
		}
		runtime.mem_zero(raw_data(tab), cap_slots * size_of(Map_Dup_Slot))
		mask := u32(cap_slots - 1)
		for ei := int(lo); ei < int(hi); ei += 1 {
			ktok: tape.Token
			dup_at := batch_buf_src_off(bd, k_bi)
			if !bit_is_valid(backing, kval_span, ei) {
				// Match `emit_value_nodes`, which materializes null Map keys as empty string `""`.
				ktok = {lo = 0, n = 0, kind = .String, role = .Key}
			} else {
				klo, khi: i64
				if is_large {
					klo = i64(intrinsics.unaligned_load((^i64le)(raw_data(backing)[koff_span.lo + u64(ei) * 8:])))
					khi = i64(intrinsics.unaligned_load((^i64le)(raw_data(backing)[koff_span.lo + u64(ei + 1) * 8:])))
				} else {
					klo = i64(i32(intrinsics.unaligned_load((^i32le)(raw_data(backing)[koff_span.lo + u64(ei) * 4:]))))
					khi = i64(i32(intrinsics.unaligned_load((^i32le)(raw_data(backing)[koff_span.lo + u64(ei + 1) * 4:]))))
				}
				if klo < 0 || khi < klo || u64(khi) > kdat_span.n || u64(khi - klo) > u64(max(u32)) {
					return fault_at(batch_buf_src_off(bd, k_bi + 1), .Bad_Offsets)
				}
				kn := u32(khi - klo)
				dup_at = batch_utf8_src_off(bd, k_bi + 2, u64(klo))
				sp := u16(0)
				if kn > 0 && !kernel.utf8_valid(kdat_b[u64(klo):][:kn]) {
					if !lax_utf8 {
						return fault_at(dup_at, .Invalid_Utf8)
					}
					sp = tape.SPELLING_DECODE | tape.SPELLING_LAX
				}
				ktok = {lo = u64(klo), n = kn, kind = .String, role = .Key, spelling = sp}
			}
			h := key_hash(kdat_b, ktok)
			slot := h & mask
			for {
				sl := tab[slot]
				if sl.idx == 0 {
					if _, aerr := append(&seen, ktok); aerr != nil { return aerr }
					tab[slot] = {hash = h, idx = u32(len(seen))}
					break
				}
				if sl.hash == h && same_text(kdat_b, seen[sl.idx - 1], kdat_b, ktok) {
					return fault_at(dup_at, .Duplicate_Column)
				}
				slot = (slot + 1) & mask
			}
		}
	}
	return nil
}

// Unified field validator shared by `validate`, `build`, `scan`, `find`, and `records`.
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
) -> tape.Error {
	max_depth := tape.read_depth({budget = budget})
	if depth > max_depth {
		return tape.Exceeded{at = bd.body_offset, kind = .Depth}
	}
	if node_lo < 0 || node_lo >= len(bd.nodes) {
		return fault_at(bd.body_offset, .Bad_Batch)
	}
	fn := bd.nodes[node_lo]
	if fn.length < 0 || fn.null_count < 0 || fn.null_count > fn.length || fn.length > i64(max(int)) {
		return fault_at(bd.body_offset, .Bad_Batch)
	}
	if budget.steps > 0 && steps != nil {
		steps^ += 1
		if steps^ > budget.steps {
			return tape.Exceeded{at = bd.body_offset, kind = .Steps}
		}
	}
	need_bitmap := u64(fn.length / 8 + (1 if (fn.length & 7) != 0 else 0))

	#partial switch fld.kind {
	case .Null:
		return nil
	case .Bool:
		vspan := bd.bufs[buf_lo]
		if (fn.null_count > 0 && vspan.n == 0) || (vspan.n > 0 && vspan.n < need_bitmap) {
			return fault_at(batch_buf_src_off(bd, buf_lo), .Bad_Batch)
		}
		dspan := bd.bufs[buf_lo + 1]
		if dspan.n < need_bitmap {
			return fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Batch)
		}
		return nil
	case .Int, .Floating_Point, .Date, .Time, .Timestamp, .Decimal, .Fixed_Size_Bin:
		vspan := bd.bufs[buf_lo]
		if (fn.null_count > 0 && vspan.n == 0) || (vspan.n > 0 && vspan.n < need_bitmap) {
			return fault_at(batch_buf_src_off(bd, buf_lo), .Bad_Batch)
		}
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
		vspan := bd.bufs[buf_lo]
		if (fn.null_count > 0 && vspan.n == 0) || (vspan.n > 0 && vspan.n < need_bitmap) {
			return fault_at(batch_buf_src_off(bd, buf_lo), .Bad_Batch)
		}
		ospan := bd.bufs[buf_lo + 1]
		dspan := bd.bufs[buf_lo + 2]
		if fn.length > 0 {
			if u64(fn.length) > max(u64) / 4 - 1 || ospan.n < (u64(fn.length) + 1) * 4 {
				return fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Offsets)
			}
			offs_base := raw_data(backing)[ospan.lo:]
			first := i32(intrinsics.unaligned_load((^i32le)(offs_base)))
			if first < 0 {
				return fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Offsets)
			}
			prev := first
			#no_bounds_check for r in 1 ..= int(fn.length) {
				cur := i32(intrinsics.unaligned_load((^i32le)(offs_base[u64(r) * 4:])))
				if cur < prev {
					return fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Offsets)
				}
				prev = cur
			}
			if u64(prev) > dspan.n {
				return fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Offsets)
			}
			if check_utf8 && fld.kind == .Utf8 && !lax_utf8 && prev > first {
				span := backing[dspan.lo + u64(first):][:u64(prev - first)]
				if kernel.ascii_prefix(span) != len(span) {
					lo := first
					#no_bounds_check for r in 0 ..< int(fn.length) {
						hi := i32(intrinsics.unaligned_load((^i32le)(offs_base[u64(r + 1) * 4:])))
						if hi > lo && bit_is_valid(backing, vspan, r) {
							if !kernel.utf8_valid(backing[dspan.lo + u64(lo):][:u32(hi - lo)]) {
								return fault_at(batch_utf8_src_off(bd, buf_lo + 2, u64(lo)), .Invalid_Utf8)
							}
						}
						lo = hi
					}
				}
			}
		}
		return nil
	case .Large_Utf8, .Large_Binary:
		vspan := bd.bufs[buf_lo]
		if (fn.null_count > 0 && vspan.n == 0) || (vspan.n > 0 && vspan.n < need_bitmap) {
			return fault_at(batch_buf_src_off(bd, buf_lo), .Bad_Batch)
		}
		ospan := bd.bufs[buf_lo + 1]
		dspan := bd.bufs[buf_lo + 2]
		if fn.length > 0 {
			if u64(fn.length) > max(u64) / 8 - 1 || ospan.n < (u64(fn.length) + 1) * 8 {
				return fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Offsets)
			}
			offs_base := raw_data(backing)[ospan.lo:]
			first := i64(intrinsics.unaligned_load((^i64le)(offs_base)))
			if first < 0 {
				return fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Offsets)
			}
			prev := first
			#no_bounds_check for r in 1 ..= int(fn.length) {
				cur := i64(intrinsics.unaligned_load((^i64le)(offs_base[u64(r) * 8:])))
				if cur < prev || u64(cur - prev) > u64(max(u32)) {
					return fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Offsets)
				}
				prev = cur
			}
			if u64(prev) > dspan.n {
				return fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Offsets)
			}
			if check_utf8 && fld.kind == .Large_Utf8 && !lax_utf8 && prev > first {
				span := backing[dspan.lo + u64(first):][:u64(prev - first)]
				if kernel.ascii_prefix(span) != len(span) {
					lo := first
					#no_bounds_check for r in 0 ..< int(fn.length) {
						hi := i64(intrinsics.unaligned_load((^i64le)(offs_base[u64(r + 1) * 8:])))
						if hi > lo && bit_is_valid(backing, vspan, r) {
							if !kernel.utf8_valid(backing[dspan.lo + u64(lo):][:u32(hi - lo)]) {
								return fault_at(batch_utf8_src_off(bd, buf_lo + 2, u64(lo)), .Invalid_Utf8)
							}
						}
						lo = hi
					}
				}
			}
		}
		return nil
	case .List, .Map:
		vspan := bd.bufs[buf_lo]
		if (fn.null_count > 0 && vspan.n == 0) || (vspan.n > 0 && vspan.n < need_bitmap) {
			return fault_at(batch_buf_src_off(bd, buf_lo), .Bad_Batch)
		}
		if len(fld.children) != 1 || node_lo + 1 >= len(bd.nodes) {
			return fault_at(batch_buf_src_off(bd, buf_lo), .Bad_Batch)
		}
		ospan := bd.bufs[buf_lo + 1]
		child_len := bd.nodes[node_lo + 1].length
		if fn.length > 0 {
			if u64(fn.length) > max(u64) / 4 - 1 || ospan.n < (u64(fn.length) + 1) * 4 {
				return fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Offsets)
			}
			offs_base := raw_data(backing)[ospan.lo:]
			prev := i32(intrinsics.unaligned_load((^i32le)(offs_base)))
			if prev < 0 {
				return fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Offsets)
			}
			#no_bounds_check for r in 1 ..= int(fn.length) {
				cur := i32(intrinsics.unaligned_load((^i32le)(offs_base[u64(r) * 4:])))
				if cur < prev {
					return fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Offsets)
				}
				prev = cur
			}
			if i64(prev) > child_len {
				return fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Offsets)
			}
		}
		validate_prepared_field(backing, &fld.children[0], bd, node_lo + 1, buf_lo + 2, check_utf8, lax_utf8, dups, budget, steps, depth + 1, allocator) or_return
		if fld.kind == .Map && dups == .Refuse && fld.children[0].kind == .Struct && len(fld.children[0].children) == 2 &&
		   (fld.children[0].children[0].kind == .Utf8 || fld.children[0].children[0].kind == .Large_Utf8) {
			validate_map_no_dup_keys_prepared(backing, bd, vspan, ospan, int(fn.length), &fld.children[0].children[0], node_lo + 2, buf_lo + 3, lax_utf8, budget, steps, allocator) or_return
		}
		return nil
	case .Large_List:
		vspan := bd.bufs[buf_lo]
		if (fn.null_count > 0 && vspan.n == 0) || (vspan.n > 0 && vspan.n < need_bitmap) {
			return fault_at(batch_buf_src_off(bd, buf_lo), .Bad_Batch)
		}
		if len(fld.children) != 1 || node_lo + 1 >= len(bd.nodes) {
			return fault_at(batch_buf_src_off(bd, buf_lo), .Bad_Batch)
		}
		ospan := bd.bufs[buf_lo + 1]
		child_len := bd.nodes[node_lo + 1].length
		if fn.length > 0 {
			if u64(fn.length) > max(u64) / 8 - 1 || ospan.n < (u64(fn.length) + 1) * 8 {
				return fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Offsets)
			}
			offs_base := raw_data(backing)[ospan.lo:]
			prev := i64(intrinsics.unaligned_load((^i64le)(offs_base)))
			if prev < 0 {
				return fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Offsets)
			}
			#no_bounds_check for r in 1 ..= int(fn.length) {
				cur := i64(intrinsics.unaligned_load((^i64le)(offs_base[u64(r) * 8:])))
				if cur < prev || u64(cur - prev) > u64(max(u32)) {
					return fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Offsets)
				}
				prev = cur
			}
			if prev > child_len {
				return fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Offsets)
			}
		}
		return validate_prepared_field(backing, &fld.children[0], bd, node_lo + 1, buf_lo + 2, check_utf8, lax_utf8, dups, budget, steps, depth + 1, allocator)
	case .Fixed_Size_List:
		vspan := bd.bufs[buf_lo]
		if (fn.null_count > 0 && vspan.n == 0) || (vspan.n > 0 && vspan.n < need_bitmap) {
			return fault_at(batch_buf_src_off(bd, buf_lo), .Bad_Batch)
		}
		if len(fld.children) != 1 || node_lo + 1 >= len(bd.nodes) || fld.bit_width < 0 {
			return fault_at(batch_buf_src_off(bd, buf_lo), .Bad_Batch)
		}
		lsz := i64(fld.bit_width)
		if lsz > 0 && (fn.length > max(i64) / lsz || fn.length * lsz > bd.nodes[node_lo + 1].length) {
			return fault_at(batch_buf_src_off(bd, buf_lo), .Bad_Batch)
		}
		return validate_prepared_field(backing, &fld.children[0], bd, node_lo + 1, buf_lo + 1, check_utf8, lax_utf8, dups, budget, steps, depth + 1, allocator)
	case .Struct:
		vspan := bd.bufs[buf_lo]
		if (fn.null_count > 0 && vspan.n == 0) || (vspan.n > 0 && vspan.n < need_bitmap) {
			return fault_at(batch_buf_src_off(bd, buf_lo), .Bad_Batch)
		}
		c_ni := node_lo + 1
		c_bi := buf_lo + 1
		for &cf in fld.children {
			validate_prepared_field(backing, &cf, bd, c_ni, c_bi, check_utf8, lax_utf8, dups, budget, steps, depth + 1, allocator) or_return
			cn, cb := field_layout_counts(&cf)
			c_ni += cn
			c_bi += cb
		}
		return nil
	case:
		return fault_at(bd.body_offset, .Unsupported_Type)
	}
}

// Validates temporal/decimal values without allocating a slab (exact parity with `format_field_into_slab`).
@(private = "file", require_results)
validate_field_format :: proc "contextless" (
	backing: []u8,
	fld: ^Field,
	bd: ^Batch_Data,
	node_lo, buf_lo: int,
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
		tmp_buf: [256]u8 = ---
		for r in 0 ..< n {
			if !bit_is_valid(backing, bd.bufs[buf_lo], r) {
				continue
			}
			_, fok := format_temporal_decimal_cell(backing, fld, vspan.lo + u64(r) * w, tmp_buf[:])
			if !fok {
				return fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Batch)
			}
		}
		return nil
	case .List, .Large_List, .Map:
		if len(fld.children) == 1 {
			return validate_field_format(backing, &fld.children[0], bd, node_lo + 1, buf_lo + 2)
		}
	case .Fixed_Size_List:
		if len(fld.children) == 1 {
			return validate_field_format(backing, &fld.children[0], bd, node_lo + 1, buf_lo + 1)
		}
	case .Struct:
		c_ni := node_lo + 1
		c_bi := buf_lo + 1
		for &cf in fld.children {
			if field_needs_format(&cf) {
				validate_field_format(backing, &cf, bd, c_ni, c_bi) or_return
			}
			cn, cb := field_layout_counts(&cf)
			c_ni += cn
			c_bi += cb
		}
	}
	return nil
}
