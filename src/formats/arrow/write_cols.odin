package arrow

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"

// Column builders, bitmaps, and row-wise `tape.Document` cell encoding.

@(private)
Col_Builder :: struct {
	field:      ^Field,
	length:     i64,
	null_count: i64,
	row_hint:   int,
	validity:   [dynamic]u8,
	values:     [dynamic]u8, // fixed-width data, bit-packed bools, or 32-bit offsets
	data:       [dynamic]u8, // UTF-8 / Binary payload bytes
	children:   []Col_Builder,
}

@(private = "file")
init_offsets :: proc(cb: ^Col_Builder) -> runtime.Allocator_Error {
	if cb.field.kind == .Utf8 || cb.field.kind == .Binary || cb.field.kind == .List {
		// Arrow offsets start with leading 0 (`i32le`).
		z := [4]u8{}
		append(&cb.values, ..z[:]) or_return
	}
	return nil
}

@(private)
init_col_builder :: proc(cb: ^Col_Builder, f: ^Field, row_hint: int, a: runtime.Allocator) -> runtime.Allocator_Error {
	cb^ = {field = f, row_hint = row_hint}
	cb.validity.allocator = a
	cb.values.allocator = a
	cb.data.allocator = a
	if row_hint > 0 {
		#partial switch f.kind {
		case .Bool:
			reserve(&cb.values, (row_hint + 7) >> 3) or_return
		case .Int, .Floating_Point, .Date, .Time, .Timestamp, .Decimal, .Fixed_Size_Bin:
			w := fixed_byte_width(f)
			if w > 0 && row_hint <= max(int) / w {
				reserve(&cb.values, row_hint * w) or_return
			}
		case .Utf8, .Binary:
			if row_hint < max(int) / 8 {
				reserve(&cb.values, (row_hint + 1) * 4) or_return
				reserve(&cb.data, row_hint * 8) or_return
			}
		case .List:
			if row_hint < max(int) / 4 {
				reserve(&cb.values, (row_hint + 1) * 4) or_return
			}
		}
	}
	init_offsets(cb) or_return
	if len(f.children) > 0 {
		ch := alloc_slice(Col_Builder, len(f.children), a) or_return
		cb.children = ch
		for &cf, i in f.children {
			if err := init_col_builder(&cb.children[i], &cf, row_hint, a); err != nil {
				destroy_col_builder(cb, a)
				return err
			}
		}
	}
	return nil
}

@(private)
reset_col_builder :: proc(cb: ^Col_Builder) -> runtime.Allocator_Error {
	cb.length = 0
	cb.null_count = 0
	clear(&cb.validity)
	clear(&cb.values)
	clear(&cb.data)
	init_offsets(cb) or_return
	for &c in cb.children {
		reset_col_builder(&c) or_return
	}
	return nil
}

@(private)
destroy_col_builder :: proc(cb: ^Col_Builder, a: runtime.Allocator) {
	delete(cb.validity)
	delete(cb.values)
	delete(cb.data)
	for &c in cb.children {
		destroy_col_builder(&c, a)
	}
	delete(cb.children, a)
	cb^ = {}
}

// Geometrically grows `buf` so bit `idx` fits, zero-filling any newly exposed bytes, and sets bit `idx` when `val` is true.
@(private)
set_bitmap_bit :: #force_inline proc(buf: ^[dynamic]u8, idx: int, val: bool, row_hint: int) -> runtime.Allocator_Error #no_bounds_check {
	byte_idx := idx >> 3
	if byte_idx >= len(buf^) {
		grow_bitmap_bytes(buf, byte_idx + 1, row_hint, true) or_return
	}
	if val {
		buf[byte_idx] |= u8(1) << uint(idx & 7)
	}
	return nil
}

@(private = "file")
grow_bitmap_bytes :: proc(buf: ^[dynamic]u8, need, row_hint: int, zero: bool) -> runtime.Allocator_Error {
	old := len(buf^)
	if need > cap(buf^) {
		hint_bytes := (row_hint + 7) >> 3
		reserve(buf, max(cap(buf^) * 2, need, hint_bytes, 64)) or_return
	}
	non_zero_resize(buf, need) or_return
	if zero && need > old {
		runtime.mem_zero(&buf[old], need - old)
	}
	return nil
}

// Lazily initializes `cb.validity` on the first null at `idx` (marking `0 ..< idx` valid and `idx` null),
// or grows it so byte `idx >> 3` exists (zeroed) for subsequent nulls.
@(private)
validity_mark_null :: proc(cb: ^Col_Builder, idx: int) -> runtime.Allocator_Error {
	byte_idx := idx >> 3
	if len(cb.validity) == 0 {
		grow_bitmap_bytes(&cb.validity, byte_idx + 1, cb.row_hint, false) or_return
		for k in 0 ..< byte_idx {
			cb.validity[k] = 0xFF
		}
		cb.validity[byte_idx] = u8((u32(1) << uint(idx & 7)) - 1)
		return nil
	}
	return set_bitmap_bit(&cb.validity, idx, false, cb.row_hint)
}

@(private, require_results)
find_builder_slot :: #force_inline proc "contextless" (builders: []Col_Builder, kname: string, hint: ^int) -> int {
	if hint^ < len(builders) && builders[hint^].field.name == kname {
		ci := hint^
		hint^ += 1
		return ci
	}
	for &cb, j in builders {
		if cb.field.name == kname {
			hint^ = j + 1
			return j
		}
	}
	return -1
}

// Fast RFC 8259 signed integer parse for unheld `tape.number_strict` nodes (digit-hint fold, fallback to `spell.number_strict`).
@(private, require_results)
parse_strict_i64 :: #force_inline proc "contextless" (src: []u8, t: tape.Node) -> (v: i64, ok: bool) #no_bounds_check {
	sp := t.spelling
	if intrinsics.expect(sp & (tape.NUMBER_KIND | tape.NUMBER_EXP | tape.NUMBER_POINT) == 0, true) {
		idig, fdig := tape.number_digits(sp)
		if intrinsics.expect(fdig == 0 && idig > 0 && idig <= 18, true) {
			if num, nok := spell.number_int(src, t.lo, t.lo + u64(t.n), idig); intrinsics.expect(nok && num.kind == .Int, true) {
				return i64(num.bits), true
			}
		}
	}
	num, nok := spell.number_strict(src, t.lo, t.lo + u64(t.n))
	if !nok || num.kind != .Int {
		return 0, false
	}
	return i64(num.bits), true
}

// Fast RFC 8259 binary64 parse for unheld `tape.number_strict` nodes (digit-hint fold, fallback to `spell.number_strict`).
@(private, require_results)
parse_strict_f64_bits :: #force_inline proc "contextless" (src: []u8, t: tape.Node) -> (bits: u64, ok: bool) #no_bounds_check {
	sp := t.spelling
	if intrinsics.expect(sp & (tape.NUMBER_KIND | tape.NUMBER_EXP | tape.NUMBER_POINT) == 0, true) {
		idig, fdig := tape.number_digits(sp)
		if intrinsics.expect(idig > 0 && idig < 31 && fdig > 0 && fdig < 31, true) {
			if num := spell.number_fraction(src, t.lo, t.lo + u64(t.n), idig, fdig); intrinsics.expect(num.kind == .Float, true) {
				return num.bits, true
			}
		} else if fdig == 0 && idig > 0 && idig <= 18 {
			if num, nok := spell.number_int(src, t.lo, t.lo + u64(t.n), idig); nok && num.kind == .Int {
				return transmute(u64)f64(i64(num.bits)), true
			}
		}
	}
	num, nok := spell.number_strict(src, t.lo, t.lo + u64(t.n))
	if !nok { return 0, false }
	switch num.kind {
	case .Int:   return transmute(u64)f64(i64(num.bits)), true
	case .Uint:  return transmute(u64)f64(num.bits), true
	case .Float: return num.bits, true
	case .Wide:  return 0, false
	}
	return 0, false
}

@(private = "file", cold)
push_bytes_grow :: proc(buf: ^[dynamic]u8, src_p: [^]u8, n: int) -> runtime.Allocator_Error {
	_, err := append(buf, ..src_p[:n])
	return err
}

@(private, require_results)
push_bytes :: #force_inline proc(buf: ^[dynamic]u8, src_p: [^]u8, n: int) -> runtime.Allocator_Error #no_bounds_check {
	if n == 0 {
		return nil
	}
	raw := (^runtime.Raw_Dynamic_Array)(buf)
	if n <= raw.cap - raw.len {
		runtime.mem_copy_non_overlapping(([^]u8)(raw.data)[raw.len:], src_p, n)
		raw.len += n
		return nil
	}
	return push_bytes_grow(buf, src_p, n)
}

@(private, require_results)
push_i32_le :: #force_inline proc(buf: ^[dynamic]u8, v: i32) -> runtime.Allocator_Error #no_bounds_check {
	raw := (^runtime.Raw_Dynamic_Array)(buf)
	if 4 <= raw.cap - raw.len {
		intrinsics.unaligned_store((^i32le)(([^]u8)(raw.data)[raw.len:]), i32le(v))
		raw.len += 4
		return nil
	}
	b: [4]u8 = ---
	intrinsics.unaligned_store((^i32le)(&b[0]), i32le(v))
	return push_bytes_grow(buf, &b[0], 4)
}

@(private, require_results)
push_i64_le :: #force_inline proc(buf: ^[dynamic]u8, v: i64) -> runtime.Allocator_Error #no_bounds_check {
	raw := (^runtime.Raw_Dynamic_Array)(buf)
	if 8 <= raw.cap - raw.len {
		intrinsics.unaligned_store((^i64le)(([^]u8)(raw.data)[raw.len:]), i64le(v))
		raw.len += 8
		return nil
	}
	b: [8]u8 = ---
	intrinsics.unaligned_store((^i64le)(&b[0]), i64le(v))
	return push_bytes_grow(buf, &b[0], 8)
}

@(private, require_results)
push_u64_le :: #force_inline proc(buf: ^[dynamic]u8, v: u64) -> runtime.Allocator_Error #no_bounds_check {
	return push_i64_le(buf, i64(v))
}

@(private, require_results)
col_append_null :: proc(cb: ^Col_Builder) -> runtime.Allocator_Error {
	idx := int(cb.length)
	cb.length += 1
	cb.null_count += 1
	if cb.field.kind != .Null {
		validity_mark_null(cb, idx) or_return
	}
	#partial switch cb.field.kind {
	case .Null:
	case .Bool:
		set_bitmap_bit(&cb.values, idx, false, cb.row_hint) or_return
	case .Int, .Floating_Point, .Date, .Time, .Timestamp, .Decimal, .Fixed_Size_Bin:
		w := fixed_byte_width(cb.field)
		zeros: [16]u8
		for rem := w; rem > 0; {
			step := min(rem, len(zeros))
			append(&cb.values, ..zeros[:step]) or_return
			rem -= step
		}
	case .Utf8, .Binary:
		push_i32_le(&cb.values, i32(len(cb.data))) or_return
	case .List:
		child_len := i32(cb.children[0].length) if len(cb.children) > 0 else 0
		push_i32_le(&cb.values, child_len) or_return
	case .Struct:
		for &ch in cb.children {
			col_append_null(&ch) or_return
		}
	}
	return nil
}

@(private, require_results)
col_append_node :: proc(
	cb: ^Col_Builder,
	doc: ^tape.Document,
	at: tape.Node_Index,
	text_scratch: ^[dynamic]u8,
	a: runtime.Allocator,
	depth := 0,
) -> Write_Error {
	if depth > MAX_WRITE_DEPTH {
		return ops_write.Refused{at, .No_Spelling}
	}
	if at == tape.NO_NODE || doc.nodes[at].kind == .Null {
		if !cb.field.nullable {
			return ops_write.Refused{at if at != tape.NO_NODE else 0, .No_Spelling}
		}
		col_append_null(cb) or_return
		return nil
	}
	if cb.field.kind == .Null {
		return ops_write.Refused{at, .No_Spelling}
	}
	t := doc.nodes[at]
	idx := int(cb.length)
	cb.length += 1
	if cb.null_count > 0 {
		set_bitmap_bit(&cb.validity, idx, true, cb.row_hint) or_return
	}
	#partial switch cb.field.kind {
	case .Bool:
		if t.kind != .True && t.kind != .False {
			return ops_write.Refused{at, .No_Spelling}
		}
		set_bitmap_bit(&cb.values, idx, t.kind == .True, cb.row_hint) or_return
	case .Int:
		if t.kind != .Number {
			return ops_write.Refused{at, .No_Spelling}
		}
		w := fixed_byte_width(cb.field)
		strict_num := .Held not_in doc.flags && doc.format != nil && doc.format.number == tape.number_strict
		if w == 8 && cb.field.is_signed && strict_num {
			v, fok := parse_strict_i64(doc.src, t)
			if !fok { return ops_write.Refused{at, .No_Spelling} }
			push_i64_le(&cb.values, v) or_return
			return nil
		}
		num: spell.Number
		nok: bool
		if strict_num {
			num, nok = spell.number_strict(doc.src, t.lo, t.lo + u64(t.n))
		} else {
			num, nok = tape.node_number(doc, at)
		}
		if !nok { return ops_write.Refused{at, .No_Spelling} }
		raw: [8]u8 = ---
		if cb.field.is_signed {
			if num.kind != .Int {
				return ops_write.Refused{at, .No_Spelling}
			}
			v := i64(num.bits)
			switch w {
			case 1:
				if v < i64(min(i8)) || v > i64(max(i8)) { return ops_write.Refused{at, .No_Spelling} }
				raw[0] = u8(i8(v))
			case 2:
				if v < i64(min(i16)) || v > i64(max(i16)) { return ops_write.Refused{at, .No_Spelling} }
				intrinsics.unaligned_store((^i16le)(&raw[0]), i16le(v))
			case 4:
				if v < i64(min(i32)) || v > i64(max(i32)) { return ops_write.Refused{at, .No_Spelling} }
				intrinsics.unaligned_store((^i32le)(&raw[0]), i32le(v))
			case 8:
				push_i64_le(&cb.values, v) or_return
				return nil
			case:
				return ops_write.Refused{at, .No_Spelling}
			}
		} else {
			u: u64
			#partial switch num.kind {
			case .Int:
				if i64(num.bits) < 0 { return ops_write.Refused{at, .No_Spelling} }
				u = num.bits
			case .Uint:
				u = num.bits
			case:
				return ops_write.Refused{at, .No_Spelling}
			}
			switch w {
			case 1:
				if u > u64(max(u8)) { return ops_write.Refused{at, .No_Spelling} }
				raw[0] = u8(u)
			case 2:
				if u > u64(max(u16)) { return ops_write.Refused{at, .No_Spelling} }
				intrinsics.unaligned_store((^u16le)(&raw[0]), u16le(u))
			case 4:
				if u > u64(max(u32)) { return ops_write.Refused{at, .No_Spelling} }
				intrinsics.unaligned_store((^u32le)(&raw[0]), u32le(u))
			case 8:
				push_u64_le(&cb.values, u) or_return
				return nil
			case:
				return ops_write.Refused{at, .No_Spelling}
			}
		}
		push_bytes(&cb.values, &raw[0], w) or_return
	case .Floating_Point:
		if t.kind != .Number {
			return ops_write.Refused{at, .No_Spelling}
		}
		if cb.field.precision == .Double && .Held not_in doc.flags && doc.format != nil && doc.format.number == tape.number_strict {
			bits, fok := parse_strict_f64_bits(doc.src, t)
			if !fok { return ops_write.Refused{at, .No_Spelling} }
			push_u64_le(&cb.values, bits) or_return
			return nil
		}
		num, ok := tape.node_number(doc, at)
		if !ok { return ops_write.Refused{at, .No_Spelling} }
		fv: f64
		switch num.kind {
		case .Int:   fv = f64(i64(num.bits))
		case .Uint:  fv = f64(num.bits)
		case .Float: fv = transmute(f64)num.bits
		case .Wide:  return ops_write.Refused{at, .No_Spelling}
		}
		raw: [8]u8 = ---
		switch cb.field.precision {
		case .Half:
			h := f16(fv)
			intrinsics.unaligned_store((^u16le)(&raw[0]), u16le(transmute(u16)h))
			push_bytes(&cb.values, &raw[0], 2) or_return
		case .Single:
			s := f32(fv)
			intrinsics.unaligned_store((^u32le)(&raw[0]), u32le(transmute(u32)s))
			push_bytes(&cb.values, &raw[0], 4) or_return
		case .Double:
			push_u64_le(&cb.values, transmute(u64)fv) or_return
		}
	case .Fixed_Size_Bin:
		if t.kind != .Bytes && t.kind != .String && t.kind != .Plain {
			return ops_write.Refused{at, .No_Spelling}
		}
		w := fixed_byte_width(cb.field)
		s, st := tape.decode_text_into(doc, at, text_scratch)
		if st == .Out_Of_Memory { return runtime.Allocator_Error.Out_Of_Memory }
		if st != .Ok || len(s) != w { return ops_write.Refused{at, .No_Spelling} }
		push_bytes(&cb.values, raw_data(s), len(s)) or_return
	case .Date:
		if t.kind != .String && t.kind != .Plain {
			return ops_write.Refused{at, .No_Spelling}
		}
		s, st := tape.decode_text_into(doc, at, text_scratch)
		if st == .Out_Of_Memory { return runtime.Allocator_Error.Out_Of_Memory }
		if st != .Ok { return ops_write.Refused{at, .No_Spelling} }
		days, dok := spell.parse_date_days(s)
		if !dok { return ops_write.Refused{at, .No_Spelling} }
		if cb.field.date_unit == .Day {
			if days < i64(min(i32)) || days > i64(max(i32)) { return ops_write.Refused{at, .No_Spelling} }
			push_i32_le(&cb.values, i32(days)) or_return
		} else {
			ms128 := i128(days) * 86_400_000
			if ms128 < i128(min(i64)) || ms128 > i128(max(i64)) { return ops_write.Refused{at, .No_Spelling} }
			push_i64_le(&cb.values, i64(ms128)) or_return
		}
	case .Time:
		if t.kind != .String && t.kind != .Plain {
			return ops_write.Refused{at, .No_Spelling}
		}
		s, st := tape.decode_text_into(doc, at, text_scratch)
		if st == .Out_Of_Memory { return runtime.Allocator_Error.Out_Of_Memory }
		if st != .Ok { return ops_write.Refused{at, .No_Spelling} }
		fdig := int(cb.field.time_unit) * 3
		tv, _, tok := spell.parse_time_of_day(s, fdig)
		if !tok { return ops_write.Refused{at, .No_Spelling} }
		if cb.field.bit_width == 32 {
			if tv < i64(min(i32)) || tv > i64(max(i32)) { return ops_write.Refused{at, .No_Spelling} }
			push_i32_le(&cb.values, i32(tv)) or_return
		} else {
			push_i64_le(&cb.values, tv) or_return
		}
	case .Timestamp:
		if t.kind != .String && t.kind != .Plain {
			return ops_write.Refused{at, .No_Spelling}
		}
		s, st := tape.decode_text_into(doc, at, text_scratch)
		if st == .Out_Of_Memory { return runtime.Allocator_Error.Out_Of_Memory }
		if st != .Ok { return ops_write.Refused{at, .No_Spelling} }
		fdig := int(cb.field.time_unit) * 3
		ts, _, tok := spell.parse_timestamp(s, fdig)
		if !tok { return ops_write.Refused{at, .No_Spelling} }
		push_i64_le(&cb.values, ts) or_return
	case .Utf8, .Binary:
		if cb.field.kind == .Utf8 {
			if t.kind != .String && t.kind != .Plain {
				if doc.format != nil && doc.format.options == .Dsv && (t.kind == .Number || t.kind == .True || t.kind == .False) {
					s := "true" if t.kind == .True else ("false" if t.kind == .False else string(tape.span_bytes(doc, t.lo, t.n)))
					if u64(len(cb.data)) + u64(len(s)) > u64(max(i32)) {
						return ops_write.Refused{at, .No_Spelling}
					}
					if len(s) > 0 { push_bytes(&cb.data, raw_data(s), len(s)) or_return }
					push_i32_le(&cb.values, i32(len(cb.data))) or_return
					break
				}
				return ops_write.Refused{at, .No_Spelling}
			}
		} else {
			if t.kind != .Bytes && t.kind != .String && t.kind != .Plain {
				return ops_write.Refused{at, .No_Spelling}
			}
		}
		if .Held not_in doc.flags && t.spelling & tape.SPELLING_DECODE == 0 {
			n := int(t.n)
			if u64(len(cb.data)) + u64(n) > u64(max(i32)) {
				return ops_write.Refused{at, .No_Spelling}
			}
			if n > 0 {
				push_bytes(&cb.data, raw_data(doc.src)[t.lo:], n) or_return
			}
		} else {
			s, st := tape.decode_text_into(doc, at, text_scratch)
			if st == .Out_Of_Memory { return runtime.Allocator_Error.Out_Of_Memory }
			if st != .Ok || u64(len(cb.data)) + u64(len(s)) > u64(max(i32)) {
				return ops_write.Refused{at, .No_Spelling}
			}
			if len(s) > 0 {
				push_bytes(&cb.data, raw_data(s), len(s)) or_return
			}
		}
		push_i32_le(&cb.values, i32(len(cb.data))) or_return
	case .List:
		if t.kind != .Array || len(cb.children) != 1 {
			return ops_write.Refused{at, .No_Spelling}
		}
		r := tape.Reader{doc = doc}
		c, p, cerr := tape.children(r, at, a)
		if cerr != nil { return cerr }
		if p != .Found { return ops_write.Refused{at, .Partial} }
		defer tape.destroy_children(&c)
		for {
			_, val, cp := tape.next_child(r, &c)
			if cp == .Missing { break }
			if cp != .Found { return ops_write.Refused{at, .Partial} }
			col_append_node(&cb.children[0], doc, val, text_scratch, a, depth + 1) or_return
		}
		if cb.children[0].length > i64(max(i32)) {
			return ops_write.Refused{at, .No_Spelling}
		}
		push_i32_le(&cb.values, i32(cb.children[0].length)) or_return
	case .Struct:
		if t.kind != .Object {
			return ops_write.Refused{at, .No_Spelling}
		}
		r := tape.Reader{doc = doc}
		nch := len(cb.children)
		if nch <= 16 {
			svals: [16]tape.Node_Index = ---
			for j in 0 ..< nch {
				svals[j] = tape.NO_NODE
			}
			c, p, cerr := tape.children(r, at, a)
			if cerr != nil { return cerr }
			defer tape.destroy_children(&c)
			if p != .Found { return ops_write.Refused{at, .Partial} }
			dups_policy := tape.read_dups(doc.format, .Default) if doc.format != nil else .Last
			keep_first_dup := dups_policy == .First || dups_policy == .Group
			hint := 0
			for {
				key, val, cp := tape.next_child(r, &c)
				if cp == .Missing { break }
				if cp != .Found { return ops_write.Refused{at, .Partial} }
				kname := ops_write.columnar_read_key_into(doc, r, c, key, text_scratch) or_return
				if j := find_builder_slot(cb.children, kname, &hint); j >= 0 {
					if !keep_first_dup || svals[j] == tape.NO_NODE {
						svals[j] = val
					}
				}
			}
			for &ch, j in cb.children {
				col_append_node(&ch, doc, svals[j], text_scratch, a, depth + 1) or_return
			}
			return nil
		}
		if t.spelling & tape.CONTAINER_PARTIAL != 0 {
			return ops_write.Refused{at, .Partial}
		}
		for &ch in cb.children {
			val, p := tape.member(r, at, ch.field.name)
			cell := val if p == .Found else tape.NO_NODE
			col_append_node(&ch, doc, cell, text_scratch, a, depth + 1) or_return
		}
	case:
		return ops_write.Refused{at, .No_Spelling}
	}
	return nil
}

