package arrow

import "base:intrinsics"
import "stury:lib/base/kernel"
import "stury:lib/core/tape"

// Column-major strided flat-table `tape.Node` emitter.
// Hoists column dispatch, bounds, and offset stepping out of per-cell loops, blocked by `FLAT_CHUNK_ROWS`.

@(private)
FLAT_CHUNK_ROWS :: 1024

@(private, require_results)
arrow_field_date_kind :: proc "contextless" (fld: ^Field) -> tape.Date_Kind {
	#partial switch fld.kind {
	case .Date:
		return .Local_Date
	case .Time:
		return .Local_Time
	case .Timestamp:
		return .Datetime if len(fld.timezone) > 0 else .Local_Datetime
	}
	return .None
}

@(private, require_results)
field_has_dates :: proc "contextless" (f: ^Field) -> bool {
	if arrow_field_date_kind(f) != .None {
		return true
	}
	for &c in f.children {
		if field_has_dates(&c) {
			return true
		}
	}
	return false
}

// Validates and unpacks the `(offsets, text)` slab layout for a pre-formatted Date/Time/Timestamp/Decimal column.
@(private, require_results)
formatted_slab_layout :: #force_inline proc "contextless" (
	fld: ^Field,
	bd: ^Batch_Data,
	node_lo, buf_lo: int,
	row_end: i64,
) -> (fspan: Buf_Span, text_base, text_max: u64, kind: tape.Kind, sp: u16, ok: bool) #no_bounds_check {
	fspan = bd.bufs[buf_lo + 1]
	n_i64 := bd.nodes[node_lo].length
	if n_i64 < 0 || row_end > n_i64 || u64(n_i64) > max(u64) / 4 - 1 {
		return
	}
	offs_bytes := (u64(n_i64) + 1) * 4
	if offs_bytes > fspan.n {
		return
	}
	text_base = fspan.lo + offs_bytes
	text_max = fspan.n - offs_bytes
	if fld.kind == .Decimal {
		kind, sp = .Number, NUM_TEXT | tape.BINARY_NUM_TEXT
	} else {
		kind, sp = .String, tape.date_bits(arrow_field_date_kind(fld))
	}
	return fspan, text_base, text_max, kind, sp, true
}

@(private = "file", require_results)
fill_flat_column_fallback :: proc "contextless" (
	backing: []u8,
	fld: ^Field,
	bd: ^Batch_Data,
	node_lo, buf_lo: int,
	r_lo, r_hi: int,
	dst: [^]tape.Node,
	stride: int,
	lax_utf8: bool,
) -> (tolerated: bool, err: tape.Error) #no_bounds_check {
	p := dst
	for r in r_lo ..< r_hi {
		n, tol, serr := scalar_node_for_cell(backing, fld, bd, node_lo, buf_lo, r, lax_utf8)
		if serr != nil {
			return false, serr
		}
		tolerated ||= tol
		p[0] = n
		p = p[stride:]
	}
	return tolerated, nil
}

// Populates `dst[k * stride]` for `k in 0 ..< (r_hi - r_lo)` with the scalar `tape.Node` for column `fld` at row `r_lo + k`.
@(private, require_results)
fill_flat_column :: proc "contextless" (
	backing: []u8,
	fld: ^Field,
	bd: ^Batch_Data,
	node_lo, buf_lo: int,
	r_lo, r_hi: int,
	dst: [^]tape.Node,
	stride: int,
	lax_utf8: bool,
) -> (tolerated: bool, err: tape.Error) #no_bounds_check {
	if r_lo >= r_hi {
		return false, nil
	}
	if r_lo < 0 {
		return false, fault_at(bd.body_offset, .Bad_Batch)
	}

	#partial switch fld.kind {
	case .Null:
		p := dst
		for _ in r_lo ..< r_hi {
			p[0] = {kind = .Null, role = .Value}
			p = p[stride:]
		}
		return false, nil

	case .Int, .Floating_Point:
		val_span := bd.bufs[buf_lo]
		has_nulls := val_span.n != 0
		w := u64(fixed_byte_width(fld))
		vspan := bd.bufs[buf_lo + 1]
		if w == 0 || u128(u64(r_hi)) * u128(w) > u128(vspan.n) {
			return fill_flat_column_fallback(backing, fld, bd, node_lo, buf_lo, r_lo, r_hi, dst, stride, lax_utf8)
		}
		sp := number_spelling_for(fld)
		off := vspan.lo + u64(r_lo) * w
		p := dst
		if !has_nulls {
			for _ in r_lo ..< r_hi {
				p[0] = {lo = off, n = u32(w), kind = .Number, role = .Value, spelling = sp}
				off += w
				p = p[stride:]
			}
			return false, nil
		}
		if u64((r_hi - 1) >> 3) >= val_span.n {
			return fill_flat_column_fallback(backing, fld, bd, node_lo, buf_lo, r_lo, r_hi, dst, stride, lax_utf8)
		}
		vp := raw_data(backing)[val_span.lo:]
		for r in r_lo ..< r_hi {
			if (vp[r >> 3] >> uint(r & 7)) & 1 != 0 {
				p[0] = {lo = off, n = u32(w), kind = .Number, role = .Value, spelling = sp}
			} else {
				p[0] = {kind = .Null, role = .Value}
			}
			off += w
			p = p[stride:]
		}
		return false, nil

	case .Bool:
		val_span := bd.bufs[buf_lo]
		has_nulls := val_span.n != 0
		vspan := bd.bufs[buf_lo + 1]
		if u64((r_hi - 1) >> 3) >= vspan.n {
			return fill_flat_column_fallback(backing, fld, bd, node_lo, buf_lo, r_lo, r_hi, dst, stride, lax_utf8)
		}
		bp := raw_data(backing)[vspan.lo:]
		p := dst
		if !has_nulls {
			for r in r_lo ..< r_hi {
				bidx := u64(r >> 3)
				bit := (bp[bidx] >> uint(r & 7)) & 1 != 0
				p[0] = {lo = vspan.lo + bidx, kind = .True if bit else .False, role = .Value}
				p = p[stride:]
			}
			return false, nil
		}
		if u64((r_hi - 1) >> 3) >= val_span.n {
			return fill_flat_column_fallback(backing, fld, bd, node_lo, buf_lo, r_lo, r_hi, dst, stride, lax_utf8)
		}
		vp := raw_data(backing)[val_span.lo:]
		for r in r_lo ..< r_hi {
			bidx := u64(r >> 3)
			if (vp[bidx] >> uint(r & 7)) & 1 != 0 {
				bit := (bp[bidx] >> uint(r & 7)) & 1 != 0
				p[0] = {lo = vspan.lo + bidx, kind = .True if bit else .False, role = .Value}
			} else {
				p[0] = {kind = .Null, role = .Value}
			}
			p = p[stride:]
		}
		return false, nil

	case .Utf8, .Binary:
		val_span := bd.bufs[buf_lo]
		has_nulls := val_span.n != 0
		ospan := bd.bufs[buf_lo + 1]
		dspan := bd.bufs[buf_lo + 2]
		if ospan.n < 8 || u64(r_hi) > (ospan.n >> 2) - 1 {
			return fill_flat_column_fallback(backing, fld, bd, node_lo, buf_lo, r_lo, r_hi, dst, stride, lax_utf8)
		}
		if has_nulls && u64((r_hi - 1) >> 3) >= val_span.n {
			return fill_flat_column_fallback(backing, fld, bd, node_lo, buf_lo, r_lo, r_hi, dst, stride, lax_utf8)
		}
		kind := tape.Kind.Bytes if fld.kind == .Binary else tape.Kind.String
		need_utf8 := fld.kind == .Utf8 && (!bd.utf8_checked || lax_utf8)
		op := ([^]i32le)(raw_data(backing)[ospan.lo:])
		prev := i32(intrinsics.unaligned_load(&op[r_lo]))
		p := dst
		if !has_nulls && !need_utf8 {
			for r in r_lo ..< r_hi {
				hi := i32(intrinsics.unaligned_load(&op[r + 1]))
				if prev < 0 || hi < prev || u64(hi) > dspan.n {
					return false, fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Offsets)
				}
				p[0] = {lo = dspan.lo + u64(prev), n = u32(hi - prev), kind = kind, role = .Value}
				prev = hi
				p = p[stride:]
			}
			return false, nil
		}
		vp := raw_data(backing)[val_span.lo:] if has_nulls else nil
		for r in r_lo ..< r_hi {
			hi := i32(intrinsics.unaligned_load(&op[r + 1]))
			if has_nulls && ((vp[r >> 3] >> uint(r & 7)) & 1 == 0) {
				p[0] = {kind = .Null, role = .Value}
				prev = hi
				p = p[stride:]
				continue
			}
			if prev < 0 || hi < prev || u64(hi) > dspan.n {
				return false, fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Offsets)
			}
			n := u32(hi - prev)
			sp := u16(0)
			if need_utf8 && n > 0 && !kernel.utf8_valid(backing[dspan.lo + u64(prev):][:n]) {
				if !lax_utf8 {
					return false, fault_at(batch_utf8_src_off(bd, buf_lo + 2, u64(prev)), .Invalid_Utf8)
				}
				sp = tape.SPELLING_DECODE | tape.SPELLING_LAX
				tolerated = true
			}
			p[0] = {lo = dspan.lo + u64(prev), n = n, kind = kind, role = .Value, spelling = sp}
			prev = hi
			p = p[stride:]
		}
		return tolerated, nil

	case .Date, .Time, .Timestamp, .Decimal:
		val_span := bd.bufs[buf_lo]
		has_nulls := val_span.n != 0
		fspan, text_base, text_max, kind, sp, lok := formatted_slab_layout(fld, bd, node_lo, buf_lo, i64(r_hi))
		if !lok || (has_nulls && u64((r_hi - 1) >> 3) >= val_span.n) {
			return fill_flat_column_fallback(backing, fld, bd, node_lo, buf_lo, r_lo, r_hi, dst, stride, lax_utf8)
		}
		op := ([^]u32le)(raw_data(backing)[fspan.lo:])
		prev := u32(intrinsics.unaligned_load(&op[r_lo]))
		p := dst
		if !has_nulls {
			for r in r_lo ..< r_hi {
				hi := u32(intrinsics.unaligned_load(&op[r + 1]))
				if hi < prev || u64(hi) > text_max {
					return false, fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Offsets)
				}
				p[0] = {lo = text_base + u64(prev), n = hi - prev, kind = kind, role = .Value, spelling = sp}
				prev = hi
				p = p[stride:]
			}
			return false, nil
		}
		vp := raw_data(backing)[val_span.lo:]
		for r in r_lo ..< r_hi {
			hi := u32(intrinsics.unaligned_load(&op[r + 1]))
			if (vp[r >> 3] >> uint(r & 7)) & 1 == 0 {
				p[0] = {kind = .Null, role = .Value}
				prev = hi
				p = p[stride:]
				continue
			}
			if hi < prev || u64(hi) > text_max {
				return false, fault_at(batch_buf_src_off(bd, buf_lo + 1), .Bad_Offsets)
			}
			p[0] = {lo = text_base + u64(prev), n = hi - prev, kind = kind, role = .Value, spelling = sp}
			prev = hi
			p = p[stride:]
		}
		return false, nil

	case:
		return fill_flat_column_fallback(backing, fld, bd, node_lo, buf_lo, r_lo, r_hi, dst, stride, lax_utf8)
	}
}
