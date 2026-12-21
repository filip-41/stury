package parquet

import "base:intrinsics"
import "base:runtime"
import "core:math"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"

// Contiguous arena-backed RLE_DICTIONARY (strings, binary, ints, floats), DELTA_BINARY_PACKED,
// and PLAIN Parquet column chunk encoder supporting flat and arbitrarily nested Dremel levels.

@(private = "file", rodata)
PLAIN_ENCODINGS := [1]Encoding{.Plain}

@(private = "file", rodata)
PLAIN_RLE_ENCODINGS := [2]Encoding{.Rle, .Plain}

@(private = "file", rodata)
DICT_ENCODINGS := [2]Encoding{.Plain, .Rle_Dictionary}

@(private = "file", rodata)
DICT_RLE_ENCODINGS := [3]Encoding{.Rle, .Plain, .Rle_Dictionary}

@(private = "file", rodata)
DELTA_ENCODINGS := [1]Encoding{.Delta_Binary_Packed}

@(private = "file", rodata)
DELTA_RLE_ENCODINGS := [2]Encoding{.Rle, .Delta_Binary_Packed}

@(private = "file")
MAX_DICT_ENTRIES :: 65_536

@(private)
Dict_Scratch :: struct {
	buf:        [dynamic]u8,  // PLAIN-encoded dictionary page: `[u32le len][bytes]...` or packed 4B/8B values
	offs:       [dynamic]u32, // byte offset in `buf` of each unique BYTE_ARRAY entry's 4-byte length prefix
	slots:      [dynamic]u32, // power-of-two open-addressed hash table (0 = empty, id + 1 = entry index)
	indices:    [dynamic]u32, // per-value dictionary IDs
	delta_vals: [dynamic]i64, // reusable i64 buffer for DELTA_BINARY_PACKED
	delta_buf:  [dynamic]u8,  // reusable encoded DELTA_BINARY_PACKED payload
}

@(private)
dict_scratch_init :: proc(ds: ^Dict_Scratch, a: runtime.Allocator) {
	ds^ = {}
	ds.buf.allocator = a
	ds.offs.allocator = a
	ds.slots.allocator = a
	ds.indices.allocator = a
	ds.delta_vals.allocator = a
	ds.delta_buf.allocator = a
}

@(private)
dict_scratch_destroy :: proc(ds: ^Dict_Scratch) {
	delete(ds.buf)
	delete(ds.offs)
	delete(ds.slots)
	delete(ds.indices)
	delete(ds.delta_vals)
	delete(ds.delta_buf)
	ds^ = {}
}

@(private = "file")
hash_u64_key :: #force_inline proc "contextless" (v: u64) -> u32 {
	x := v ~ (v >> 33)
	x *= 0xFF51_AFD7_ED55_8CCD
	x ~= x >> 33
	return u32(x)
}

@(private = "file", require_results)
dict_reset_slots :: proc(ds: ^Dict_Scratch, cap_slots: int) -> runtime.Allocator_Error {
	if cap_slots > cap(ds.slots) {
		non_zero_reserve(&ds.slots, cap_slots) or_return
	}
	non_zero_resize(&ds.slots, cap_slots) or_return
	runtime.mem_zero(raw_data(ds.slots), cap_slots * size_of(u32))
	return nil
}

@(private = "file", require_results)
dict_over_cardinality :: #force_inline proc "contextless" (cur_dict, vi: int) -> bool {
	return cur_dict > MAX_DICT_ENTRIES || (vi >= 4096 && u64(cur_dict) * 4 > u64(vi + 1) * 3)
}

@(private = "file", require_results)
dict_beats_plain :: #force_inline proc "contextless" (dict_buf_len, nvals, ndict: int, plain_bytes: u64) -> bool {
	bw := dict_index_bit_width(ndict)
	return u64(dict_buf_len) + 1 + ((u64(nvals) * u64(bw) + 7) >> 3) < plain_bytes
}

@(private = "file", require_results)
dict_int_stats :: proc(buf_p: [^]u8, ndict: int, $T: typeid, $TLE: typeid, st: ^Statistics, a: runtime.Allocator) -> runtime.Allocator_Error #no_bounds_check {
	mn, mx := max(T), min(T)
	for i in 0 ..< ndict {
		x := T(intrinsics.unaligned_load((^TLE)(buf_p[i * size_of(T):])))
		if x < mn { mn = x }
		if x > mx { mx = x }
	}
	when size_of(T) == 4 {
		return set_le32_stats(st, u32(mn), u32(mx), a)
	}
	return set_le64_stats(st, u64(mn), u64(mx), a)
}

@(private = "file", require_results)
dict_float_stats :: proc(buf_p: [^]u8, ndict: int, $F: typeid, $U: typeid, $ULE: typeid, $NEG_ZERO: U, st: ^Statistics, a: runtime.Allocator) -> (distinct_ok: bool, err: runtime.Allocator_Error) #no_bounds_check {
	has_mm, has_nan, has_pos0, has_neg0 := false, false, false, false
	mn, mx: F
	for i in 0 ..< ndict {
		bits := U(intrinsics.unaligned_load((^ULE)(buf_p[i * size_of(U):])))
		if bits == 0 { has_pos0 = true }
		if bits == NEG_ZERO { has_neg0 = true }
		fv := transmute(F)bits
		if math.is_nan(fv) {
			has_nan = true
		} else if !has_mm {
			mn, mx, has_mm = fv, fv, true
		} else {
			if fv < mn { mn = fv }
			if fv > mx { mx = fv }
		}
	}
	distinct_ok = !has_nan && !(has_pos0 && has_neg0)
	if has_mm && !has_nan {
		when size_of(F) == 4 {
			err = set_f32_stats(st, mn, mx, a)
		} else {
			err = set_f64_stats(st, mn, mx, a)
		}
	}
	return distinct_ok, err
}

// Invariant for `#no_bounds_check` on `dict_scratch_*`: `len(ds.slots)` is always a non-zero power of two
// and load factor stays <= 0.5, guaranteeing open-addressed linear probes terminate in-bounds.
@(private = "file")
dict_scratch_rehash :: proc(ds: ^Dict_Scratch, new_cap: int) -> runtime.Allocator_Error #no_bounds_check {
	dict_reset_slots(ds, new_cap) or_return

	mask := u32(new_cap - 1)
	slots := raw_data(ds.slots)
	buf := raw_data(ds.buf)
	offs := ds.offs[:]
	for off, id in offs {
		elen := u32(intrinsics.unaligned_load((^u32le)(buf[off:])))
		h := tape.text_hash(buf[off + 4:][:elen])
		for idx := h & mask; ; idx = (idx + 1) & mask {
			if slots[idx] == 0 {
				slots[idx] = u32(id) + 1
				break
			}
		}
	}
	return nil
}

@(private = "file")
dict_scratch_rehash_fixed :: proc(ds: ^Dict_Scratch, new_cap: int, width: int) -> runtime.Allocator_Error #no_bounds_check {
	dict_reset_slots(ds, new_cap) or_return

	mask := u32(new_cap - 1)
	slots := raw_data(ds.slots)
	buf := raw_data(ds.buf)
	ndict := len(ds.buf) / width
	for id in 0 ..< ndict {
		key: u64
		if width == 4 {
			key = u64(u32(intrinsics.unaligned_load((^u32le)(buf[id * 4:]))))
		} else {
			key = u64(intrinsics.unaligned_load((^u64le)(buf[id * 8:])))
		}
		h := hash_u64_key(key)
		for idx := h & mask; ; idx = (idx + 1) & mask {
			if slots[idx] == 0 {
				slots[idx] = u32(id) + 1
				break
			}
		}
	}
	return nil
}

@(private = "file", require_results)
dict_entry_str :: #force_inline proc "contextless" (buf: []u8, off: u32) -> string #no_bounds_check {
	p := raw_data(buf)[off:]
	n := u32(intrinsics.unaligned_load((^u32le)(p)))
	return string(p[4:][:n])
}

@(private = "file", require_results)
dict_scratch_intern :: #force_inline proc(ds: ^Dict_Scratch, s: string) -> (id: u32, err: Write_Error) #no_bounds_check {
	sb := transmute([]u8)s
	h := tape.text_hash(sb)
	mask := u32(len(ds.slots) - 1)
	slots := raw_data(ds.slots)
	buf := raw_data(ds.buf)
	offs := raw_data(ds.offs)

	for idx := h & mask; ; idx = (idx + 1) & mask {
		slot := slots[idx]
		if slot == 0 {
			new_id := u32(len(ds.offs))
			off_u64 := u64(len(ds.buf))
			if off_u64 + 4 + u64(len(sb)) > u64(max(i32)) {
				return 0, ops_write.Refused{0, .No_Spelling}
			}
			off := u32(off_u64)
			lraw: [4]u8 = ---
			intrinsics.unaligned_store((^u32le)(&lraw[0]), u32le(u32(len(sb))))
			append(&ds.buf, ..lraw[:]) or_return
			if len(sb) > 0 {
				append(&ds.buf, ..sb) or_return
			}
			append(&ds.offs, off) or_return
			slots[idx] = new_id + 1
			if len(ds.offs) * 2 >= len(ds.slots) {
				dict_scratch_rehash(ds, len(ds.slots) * 2) or_return
			}
			return new_id, nil
		}
		eid := slot - 1
		eoff := offs[eid]
		ep := buf[eoff:]
		elen := u32(intrinsics.unaligned_load((^u32le)(ep)))
		if int(elen) == len(sb) && string(ep[4:][:elen]) == s {
			return eid, nil
		}
	}
}

@(private = "file", require_results)
dict_scratch_intern_fixed :: #force_inline proc(ds: ^Dict_Scratch, key: u64, width: int) -> (id: u32, err: runtime.Allocator_Error) #no_bounds_check {
	h := hash_u64_key(key)
	mask := u32(len(ds.slots) - 1)
	slots := raw_data(ds.slots)
	buf := raw_data(ds.buf)

	for idx := h & mask; ; idx = (idx + 1) & mask {
		slot := slots[idx]
		if slot == 0 {
			new_id := u32(len(ds.buf) / width)
			if width == 4 {
				raw: [4]u8 = ---
				intrinsics.unaligned_store((^u32le)(&raw[0]), u32le(u32(key)))
				append(&ds.buf, ..raw[:]) or_return
			} else {
				raw: [8]u8 = ---
				intrinsics.unaligned_store((^u64le)(&raw[0]), u64le(key))
				append(&ds.buf, ..raw[:]) or_return
			}
			slots[idx] = new_id + 1
			if int(new_id + 1) * 2 >= len(ds.slots) {
				dict_scratch_rehash_fixed(ds, len(ds.slots) * 2, width) or_return
			}
			return new_id, nil
		}
		eid := slot - 1
		existing: u64
		if width == 4 {
			existing = u64(u32(intrinsics.unaligned_load((^u32le)(buf[int(eid) * 4:]))))
		} else {
			existing = u64(intrinsics.unaligned_load((^u64le)(buf[int(eid) * 8:])))
		}
		if existing == key {
			return eid, nil
		}
	}
}

@(private = "file", require_results)
dict_prepare_slots :: proc(ds: ^Dict_Scratch, nvals: int) -> runtime.Allocator_Error {
	clear(&ds.buf)
	clear(&ds.offs)
	clear(&ds.indices)
	if nvals > cap(ds.indices) {
		non_zero_reserve(&ds.indices, nvals) or_return
	}
	init_slots := max(len(ds.slots), 256)
	if init_slots > 65536 {
		init_slots = 1024
	}
	dict_reset_slots(ds, init_slots) or_return
	non_zero_resize(&ds.indices, nvals) or_return
	return nil
}

@(private = "file")
MAX_DICT_BYTES :: 1 << 20 // 1 MiB cap on string dictionary buffer (matches Arrow/DuckDB)

// Attempts to build a dictionary page + indices in `ds` for `vals`.
// Returns `use_dict = true` iff cardinality is low enough that `RLE_DICTIONARY` beats `PLAIN`.
@(private = "file", require_results)
try_build_dictionary :: proc(
	doc: ^tape.Document,
	vals: []tape.Node_Index,
	se: ^Schema_Element,
	ds: ^Dict_Scratch,
	st: ^Statistics,
	text_scratch: ^[dynamic]u8,
	a: runtime.Allocator,
) -> (ndict: int, use_dict: bool, err: Write_Error) #no_bounds_check {
	nvals := len(vals)
	if nvals < 2 {
		return 0, false, nil
	}
	nodes := raw_data(doc.nodes)
	src := doc.src
	not_held := .Held not_in doc.flags
	strict_num := not_held && doc.format != nil && doc.format.number == tape.number_strict

	#partial switch se.phys_type {
	case .Byte_Array:
		dict_prepare_slots(ds, nvals) or_return
		idx_dst := raw_data(ds.indices)
		is_utf8 := schema_element_is_utf8(se)
		is_dec := is_decimal_col(se)
		plain_bytes := u64(0)
		intern_ba :: #force_inline proc(ds: ^Dict_Scratch, idx_dst: [^]u32, vi: int, s: string, plain_bytes: ^u64) -> (exceeded: bool, err: Write_Error) {
			if u64(len(s)) > MAX_DICT_BYTES - 4 || u64(len(ds.buf)) + 4 + u64(len(s)) > MAX_DICT_BYTES || len(ds.offs) >= MAX_DICT_ENTRIES {
				return true, nil
			}
			plain_bytes^ += 4 + u64(len(s))
			idx_dst[vi] = dict_scratch_intern(ds, s) or_return
			return dict_over_cardinality(len(ds.offs), vi), nil
		}
		if is_dec {
			dec_buf: [32]u8 = ---
			for v, vi in vals {
				s := read_logical_byte_array(doc, src, nodes, not_held, v, se, is_utf8, text_scratch, &dec_buf) or_return
				if intern_ba(ds, idx_dst, vi, s, &plain_bytes) or_return {
					return 0, false, nil
				}
			}
		} else {
			for v, vi in vals {
				s := read_node_bytes_fast(doc, src, nodes, not_held, v, is_utf8, text_scratch) or_return
				if intern_ba(ds, idx_dst, vi, s, &plain_bytes) or_return {
					return 0, false, nil
				}
			}
		}
		ndict = len(ds.offs)
		if ndict == 0 || ndict >= nvals {
			return 0, false, nil
		}
		if !dict_beats_plain(len(ds.buf), nvals, ndict, plain_bytes) {
			return 0, false, nil
		}
		if !is_dec {
			mn_off := ds.offs[0]
			mx_off := ds.offs[0]
			mn_s := dict_entry_str(ds.buf[:], mn_off)
			mx_s := dict_entry_str(ds.buf[:], mx_off)
			for off in ds.offs[1:] {
				es := dict_entry_str(ds.buf[:], off)
				if es < mn_s {
					mn_s = es
					mn_off = off
				}
				if es > mx_s {
					mx_s = es
					mx_off = off
				}
			}
			st.min_value = clone_bytes(transmute([]u8)dict_entry_str(ds.buf[:], mn_off), a) or_return
			st.max_value = clone_bytes(transmute([]u8)dict_entry_str(ds.buf[:], mx_off), a) or_return
			st.has_min, st.has_max = true, true
		}
		st.has_distinct = true
		st.distinct_count = i64(ndict)
		return ndict, true, nil

	case .Int32, .Int64, .Float, .Double:
		width := 4 if (se.phys_type == .Int32 || se.phys_type == .Float) else 8
		dict_prepare_slots(ds, nvals) or_return
		idx_dst := raw_data(ds.indices)
		unsigned := is_unsigned_column(se)
		int_bw := int_logical_bit_width(se)
		intern_fixed :: #force_inline proc(ds: ^Dict_Scratch, idx_dst: [^]u32, vi: int, key: u64, width: int) -> (exceeded: bool, err: Write_Error) {
			idx_dst[vi] = dict_scratch_intern_fixed(ds, key, width) or_return
			return dict_over_cardinality(len(ds.buf) / width, vi), nil
		}
		#partial switch se.phys_type {
		case .Int32:
			if needs_logical_int_format(se) {
				for v, vi in vals {
					x := extract_logical_int_from_node(doc, src, nodes, not_held, strict_num, v, se, true, text_scratch) or_return
					if intern_fixed(ds, idx_dst, vi, u64(u32(i32(x))), 4) or_return { return 0, false, nil }
				}
			} else {
				for v, vi in vals {
					x := extract_i64_from_node(doc, src, nodes, strict_num, v, unsigned, true, int_bw) or_return
					if intern_fixed(ds, idx_dst, vi, u64(u32(i32(x))), 4) or_return { return 0, false, nil }
				}
			}
		case .Int64:
			if needs_logical_int_format(se) {
				for v, vi in vals {
					x := extract_logical_int_from_node(doc, src, nodes, not_held, strict_num, v, se, false, text_scratch) or_return
					if intern_fixed(ds, idx_dst, vi, u64(x), 8) or_return { return 0, false, nil }
				}
			} else {
				for v, vi in vals {
					x := extract_i64_from_node(doc, src, nodes, strict_num, v, unsigned, false, int_bw) or_return
					if intern_fixed(ds, idx_dst, vi, u64(x), 8) or_return { return 0, false, nil }
				}
			}
		case .Float:
			for v, vi in vals {
				fv := f32(extract_f64_from_node(doc, src, nodes, strict_num, v) or_return)
				if intern_fixed(ds, idx_dst, vi, u64(transmute(u32)fv), 4) or_return { return 0, false, nil }
			}
		case .Double:
			for v, vi in vals {
				fv := extract_f64_from_node(doc, src, nodes, strict_num, v) or_return
				if intern_fixed(ds, idx_dst, vi, transmute(u64)fv, 8) or_return { return 0, false, nil }
			}
		}
		ndict = len(ds.buf) / width
		if ndict == 0 || ndict >= nvals {
			return 0, false, nil
		}
		plain_bytes := u64(nvals) * u64(width)
		if !dict_beats_plain(len(ds.buf), nvals, ndict, plain_bytes) {
			return 0, false, nil
		}
		// Compute min/max statistics from dictionary entries.
		buf_p := raw_data(ds.buf)
		distinct_ok := true
		#partial switch se.phys_type {
		case .Int32:
			if unsigned { dict_int_stats(buf_p, ndict, u32, u32le, st, a) or_return }
			else        { dict_int_stats(buf_p, ndict, i32, i32le, st, a) or_return }
		case .Int64:
			if unsigned { dict_int_stats(buf_p, ndict, u64, u64le, st, a) or_return }
			else        { dict_int_stats(buf_p, ndict, i64, i64le, st, a) or_return }
		case .Float:
			distinct_ok = dict_float_stats(buf_p, ndict, f32, u32, u32le, 0x8000_0000, st, a) or_return
		case .Double:
			distinct_ok = dict_float_stats(buf_p, ndict, f64, u64, u64le, 0x8000_0000_0000_0000, st, a) or_return
		}
		if distinct_ok {
			st.has_distinct = true
			st.distinct_count = i64(ndict)
		}
		return ndict, true, nil
	}
	return 0, false, nil
}

// Encodes INT32 or INT64 non-null values using `DELTA_BINARY_PACKED` when `len(delta_buf) <= plain_bytes`,
// falling back to `PLAIN` without re-parsing numbers if delta is larger.
@(private = "file", require_results)
encode_int_delta_or_plain :: proc(
	doc: ^tape.Document,
	vals: []tape.Node_Index,
	se: ^Schema_Element,
	ds: ^Dict_Scratch,
	page_buf: ^[dynamic]u8,
	st: ^Statistics,
	text_scratch: ^[dynamic]u8,
	a: runtime.Allocator,
) -> (enc: Encoding, err: Write_Error) #no_bounds_check {
	nvals := len(vals)
	is_32 := se.phys_type == .Int32
	unsigned := is_unsigned_column(se)
	int_bw := int_logical_bit_width(se)
	logical_int := needs_logical_int_format(se)
	nodes := raw_data(doc.nodes)
	src := doc.src
	not_held := .Held not_in doc.flags
	strict_num := not_held && doc.format != nil && doc.format.number == tape.number_strict

	clear(&ds.delta_vals)
	if nvals > cap(ds.delta_vals) {
		non_zero_reserve(&ds.delta_vals, nvals) or_return
	}
	non_zero_resize(&ds.delta_vals, nvals) or_return
	dv := raw_data(ds.delta_vals)

	if is_32 {
		if logical_int {
			mn, mx := max(i32), min(i32)
			for v, i in vals {
				x := extract_logical_int_from_node(doc, src, nodes, not_held, strict_num, v, se, true, text_scratch) or_return
				dv[i] = x
				xi := i32(x)
				if xi < mn { mn = xi }
				if xi > mx { mx = xi }
			}
			set_le32_stats(st, u32(mn), u32(mx), a) or_return
		} else if unsigned {
			mn, mx := max(u32), u32(0)
			for v, i in vals {
				x := extract_i64_from_node(doc, src, nodes, strict_num, v, true, true, int_bw) or_return
				dv[i] = x
				u := u32(i32(x))
				if u < mn { mn = u }
				if u > mx { mx = u }
			}
			set_le32_stats(st, mn, mx, a) or_return
		} else {
			mn, mx := max(i32), min(i32)
			for v, i in vals {
				x := extract_i64_from_node(doc, src, nodes, strict_num, v, false, true, int_bw) or_return
				dv[i] = x
				xi := i32(x)
				if xi < mn { mn = xi }
				if xi > mx { mx = xi }
			}
			set_le32_stats(st, u32(mn), u32(mx), a) or_return
		}
	} else {
		if logical_int {
			mn, mx := max(i64), min(i64)
			for v, i in vals {
				x := extract_logical_int_from_node(doc, src, nodes, not_held, strict_num, v, se, false, text_scratch) or_return
				dv[i] = x
				if x < mn { mn = x }
				if x > mx { mx = x }
			}
			set_le64_stats(st, u64(mn), u64(mx), a) or_return
		} else if unsigned {
			mn, mx := max(u64), u64(0)
			for v, i in vals {
				x := extract_i64_from_node(doc, src, nodes, strict_num, v, true, false, int_bw) or_return
				dv[i] = x
				u := u64(x)
				if u < mn { mn = u }
				if u > mx { mx = u }
			}
			set_le64_stats(st, mn, mx, a) or_return
		} else {
			mn, mx := max(i64), min(i64)
			for v, i in vals {
				x := extract_i64_from_node(doc, src, nodes, strict_num, v, false, false, int_bw) or_return
				dv[i] = x
				if x < mn { mn = x }
				if x > mx { mx = x }
			}
			set_le64_stats(st, u64(mn), u64(mx), a) or_return
		}
	}

	clear(&ds.delta_buf)
	delta_binary_packed_encode(&ds.delta_buf, ds.delta_vals[:nvals], is_32) or_return
	elem_bytes := 4 if is_32 else 8
	if nvals > max(int) / elem_bytes {
		return .Plain, runtime.Allocator_Error.Out_Of_Memory
	}
	plain_bytes := nvals * elem_bytes
	if len(ds.delta_buf) < plain_bytes {
		append(page_buf, ..ds.delta_buf[:]) or_return
		return .Delta_Binary_Packed, nil
	}

	// Fallback to PLAIN directly from already-parsed `delta_vals`.
	base := len(page_buf^)
	if plain_bytes > max(int) - base {
		return .Plain, runtime.Allocator_Error.Out_Of_Memory
	}
	if base + plain_bytes > cap(page_buf^) {
		non_zero_reserve(page_buf, base + plain_bytes) or_return
	}
	non_zero_resize(page_buf, base + plain_bytes) or_return
	dst := raw_data(page_buf^)[base:]
	if is_32 {
		for i in 0 ..< nvals {
			intrinsics.unaligned_store((^i32le)(dst[i * 4:]), i32le(i32(dv[i])))
		}
	} else {
		for i in 0 ..< nvals {
			intrinsics.unaligned_store((^i64le)(dst[i * 8:]), i64le(dv[i]))
		}
	}
	return .Plain, nil
}

@(private = "file", require_results)
append_v1_rle_levels :: proc(page_buf: ^[dynamic]u8, level_rle: ^[dynamic]u8, levels: []u32, max_level: u32) -> Write_Error {
	clear(level_rle)
	rle_encode(level_rle, levels, bit_width_for_u64(u64(max_level))) or_return
	if len(level_rle^) > int(max(i32)) {
		return ops_write.Refused{0, .No_Spelling}
	}
	lraw: [4]u8 = ---
	intrinsics.unaligned_store((^u32le)(&lraw[0]), u32le(u32(len(level_rle^))))
	append(page_buf, ..lraw[:]) or_return
	if len(level_rle^) > 0 {
		append(page_buf, ..level_rle[:]) or_return
	}
	return nil
}

// Writes one Parquet leaf `Column_Chunk` from pre-shredded levels and non-null value indices.
// Used by both the flat fast path (`max_rep == 0, max_def <= 1`) and the nested Dremel writer.
@(private, require_results)
write_leaf_chunk :: proc(
	out: ^ops_write.Out,
	file_pos: ^i64,
	doc: ^tape.Document,
	se: ^Schema_Element,
	path_slice: []string,
	num_values: int,
	null_count: i64,
	max_def: u32,
	max_rep: u32,
	def_levels: []u32,
	rep_levels: []u32,
	vals: []tape.Node_Index,
	codec: Compression_Codec,
	use_dictionary: bool,
	use_delta: bool,
	ds: ^Dict_Scratch,
	text_scratch: ^[dynamic]u8,
	tw: ^Thrift_Writer,
	page_buf: ^[dynamic]u8,
	comp_scratch: ^[dynamic]u8,
	level_rle: ^[dynamic]u8,
	a: runtime.Allocator,
) -> (cc: Column_Chunk, err: Write_Error) {
	clear(page_buf)

	// Emit legacy `min`/`max` alongside `min_value`/`max_value` + `column_orders` on non-unsigned columns
	// (matching DuckDB's writer so `parquet_metadata()` populates `stats_min`/`stats_max` without emitting signed bounds for `UINT_*`).
	st := Statistics{has_null_count = true, null_count = null_count, legacy_minmax = !is_unsigned_column(se)}
	defer if err != nil {
		delete(st.min_value, a)
		delete(st.max_value, a)
	}

	chunk_start := file_pos^
	has_dict := false
	dict_off := i64(0)
	total_uncomp := i64(0)
	total_comp := i64(0)
	data_enc := Encoding.Plain

	if max_rep > 0 && num_values > 0 {
		append_v1_rle_levels(page_buf, level_rle, rep_levels[:num_values], max_rep) or_return
	}
	if max_def > 0 && num_values > 0 {
		append_v1_rle_levels(page_buf, level_rle, def_levels[:num_values], max_def) or_return
	}

	if len(vals) > 0 {
		if se.logical.kind == .Null {
			return {}, ops_write.Refused{vals[0], .No_Spelling}
		}
		encoded := false
		if use_dictionary {
			ndict, dict_ok := try_build_dictionary(doc, vals, se, ds, &st, text_scratch, a) or_return
			if dict_ok {
				dict_comp := compress_page(comp_scratch, codec, ds.buf[:], a) or_return
				if len(ds.buf) > int(max(i32)) || len(dict_comp) > int(max(i32)) || ndict > int(max(i32)) {
					return {}, ops_write.Refused{0, .No_Spelling}
				}
				dph := Page_Header{
					type                   = .Dictionary_Page,
					uncompressed_page_size = i32(len(ds.buf)),
					compressed_page_size   = i32(len(dict_comp)),
					has_dict               = true,
					dict                   = {num_values = i32(ndict), encoding = .Plain},
				}
				tw_reset(tw)
				encode_page_header(tw, &dph)
				if tw.err != nil { return {}, tw.err }

				dict_off = file_pos^
				has_dict = true
				ops_write.put(out, tw.buf[:])
				ops_write.put(out, dict_comp)
				if out.err != nil { return {}, out.err }
				file_pos^ += i64(len(tw.buf)) + i64(len(dict_comp))
				total_uncomp += i64(len(tw.buf)) + i64(len(ds.buf))
				total_comp += i64(len(tw.buf)) + i64(len(dict_comp))

				bw := dict_index_bit_width(ndict)
				append(page_buf, bw) or_return
				rle_encode(page_buf, ds.indices[:], bw) or_return
				data_enc = .Rle_Dictionary
				encoded = true
			}
		}
		if !encoded && use_delta && (se.phys_type == .Int32 || se.phys_type == .Int64) {
			data_enc = encode_int_delta_or_plain(doc, vals, se, ds, page_buf, &st, text_scratch, a) or_return
			encoded = true
		}
		if !encoded {
			encode_plain_column_values(doc, vals, se, page_buf, &st, text_scratch, a) or_return
			data_enc = .Plain
		}
	}

	data_comp := compress_page(comp_scratch, codec, page_buf[:], a) or_return
	if len(page_buf^) > int(max(i32)) || len(data_comp) > int(max(i32)) || num_values > int(max(i32)) {
		return {}, ops_write.Refused{0, .No_Spelling}
	}
	ph := Page_Header{
		type                   = .Data_Page,
		uncompressed_page_size = i32(len(page_buf^)),
		compressed_page_size   = i32(len(data_comp)),
		has_data_v1            = true,
		data_v1 = {
			num_values                = i32(num_values),
			encoding                  = data_enc,
			definition_level_encoding = .Rle,
			repetition_level_encoding = .Rle,
		},
	}
	tw_reset(tw)
	encode_page_header(tw, &ph)
	if tw.err != nil { return {}, tw.err }

	data_off := file_pos^
	ops_write.put(out, tw.buf[:])
	ops_write.put(out, data_comp)
	file_pos^ += i64(len(tw.buf)) + i64(len(data_comp))
	total_uncomp += i64(len(tw.buf)) + i64(len(page_buf^))
	total_comp += i64(len(tw.buf)) + i64(len(data_comp))

	has_levels := max_def > 0 || max_rep > 0
	encs: []Encoding
	if has_dict {
		encs = DICT_RLE_ENCODINGS[:] if has_levels else DICT_ENCODINGS[:]
	} else if data_enc == .Delta_Binary_Packed {
		encs = DELTA_RLE_ENCODINGS[:] if has_levels else DELTA_ENCODINGS[:]
	} else {
		encs = PLAIN_RLE_ENCODINGS[:] if has_levels else PLAIN_ENCODINGS[:]
	}

	cc = Column_Chunk{
		file_offset = chunk_start,
		has_meta    = true,
		meta_data = {
			phys_type               = se.phys_type,
			encodings               = encs,
			path_in_schema          = path_slice,
			codec                   = codec,
			num_values              = i64(num_values),
			total_uncompressed_size = total_uncomp,
			total_compressed_size   = total_comp,
			data_page_offset        = data_off,
			dictionary_page_offset  = dict_off,
			has_dictionary_page     = has_dict,
			statistics              = st,
			has_statistics          = true,
		},
	}
	return cc, nil
}

@(private, require_results)
write_column_chunk :: proc(
	out: ^ops_write.Out,
	file_pos: ^i64,
	doc: ^tape.Document,
	r: tape.Reader,
	rows: []tape.Node_Index,
	se: ^Schema_Element,
	inf: Col_Infer,
	path_slice: []string,
	codec: Compression_Codec,
	use_dictionary: bool,
	use_delta: bool,
	uniform_tab: bool,
	tab_col_idx: int,
	tab_stride: tape.Node_Index,
	vals: ^[dynamic]tape.Node_Index,
	ds: ^Dict_Scratch,
	text_scratch: ^[dynamic]u8,
	tw: ^Thrift_Writer,
	page_buf: ^[dynamic]u8,
	comp_scratch: ^[dynamic]u8,
	def_levels: ^[dynamic]u32,
	def_rle: ^[dynamic]u8,
	a: runtime.Allocator,
) -> (cc: Column_Chunk, err: Write_Error) {
	nv := len(rows)
	is_optional := se.repetition == .Optional
	clear(def_levels)
	clear(vals)

	if is_optional {
		if nv > cap(def_levels^) {
			non_zero_reserve(def_levels, nv) or_return
		}
		non_zero_resize(def_levels, nv) or_return
	}
	if nv > cap(vals^) {
		non_zero_reserve(vals, nv) or_return
	}

	// Gather non-null column cell indices (O(1) positional stride on uniform tabular row groups).
	null_count := i64(0)
	nodes := raw_data(doc.nodes)
	if uniform_tab && tab_col_idx >= 0 {
		at := rows[0] + 1 + tape.Node_Index(tab_col_idx)
		if !is_optional {
			non_zero_resize(vals, nv) or_return
			vp := raw_data(vals^)
			#no_bounds_check for i in 0 ..< nv {
				vp[i] = at
				at += tab_stride
			}
		} else {
			non_zero_resize(vals, nv) or_return
			vp := raw_data(vals^)
			dp := raw_data(def_levels^)
			wn := 0
			#no_bounds_check for i in 0 ..< nv {
				if nodes[at].kind == .Null {
					null_count += 1
					dp[i] = 0
				} else {
					dp[i] = 1
					vp[wn] = at
					wn += 1
				}
				at += tab_stride
			}
			non_zero_resize(vals, wn) or_return
		}
	} else {
		for row_at, i in rows {
			v, p := tape.member(r, row_at, inf.name)
			if p != .Found || nodes[v].kind == .Null {
				null_count += 1
				if is_optional { def_levels[i] = 0 }
			} else {
				if is_optional { def_levels[i] = 1 }
				append(vals, v) or_return
			}
		}
	}

	return write_leaf_chunk(
		out,
		file_pos,
		doc,
		se,
		path_slice,
		nv,
		null_count,
		1 if is_optional else 0,
		0,
		def_levels[:],
		nil,
		vals[:],
		codec,
		use_dictionary,
		use_delta,
		ds,
		text_scratch,
		tw,
		page_buf,
		comp_scratch,
		def_rle,
		a,
	)
}
