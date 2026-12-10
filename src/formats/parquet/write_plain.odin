package parquet

import "base:intrinsics"
import "base:runtime"
import "core:math"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"

// Parquet PLAIN physical column value encoder and numeric extraction helpers
// using SWAR `spell.number_int` / `spell.number_fraction` over walk-spelled numeric tokens,
// with per-column min/max `Statistics` generation.

// Precondition for `#no_bounds_check` helpers in this file: callers guarantee every node index `v`
// is `< len(doc.nodes)` and each token span satisfies `t.lo + t.n <= len(doc.src)`.
@(private, require_results)
read_strict_number :: #force_inline proc "contextless" (src: []u8, t: tape.Node) -> (num: spell.Number, ok: bool) #no_bounds_check {
	hi := t.lo + u64(t.n)
	if t.spelling != 0 && t.spelling & (tape.NUMBER_KIND | tape.NUMBER_EXP | tape.NUMBER_POINT) == 0 {
		int_d, frac_d := tape.number_digits(t.spelling)
		if frac_d == 0 {
			if int_d > 0 && int_d <= 19 {
				if v, vok := spell.number_int(src, t.lo, hi, int_d); vok {
					return v, true
				}
			}
		} else if int_d > 0 && int_d < 31 && frac_d < 31 {
			return spell.number_fraction(src, t.lo, hi, int_d, frac_d), true
		}
	}
	return spell.number_strict(src, t.lo, hi)
}

@(private, require_results)
read_node_number_fast :: #force_inline proc "contextless" (
	doc: ^tape.Document,
	src: []u8,
	nodes: [^]tape.Node,
	strict_num: bool,
	v: tape.Node_Index,
) -> (num: spell.Number, ok: bool) #no_bounds_check {
	if strict_num {
		t := nodes[v]
		if t.kind == .Number {
			return read_strict_number(src, t)
		}
		return {}, false
	}
	return tape.node_number(doc, v)
}

@(private, require_results)
int_logical_bit_width :: #force_inline proc "contextless" (se: ^Schema_Element) -> u8 {
	phys_bw := u8(32) if se.phys_type == .Int32 else u8(64)
	if se.logical.kind == .Integer {
		switch se.logical.bit_width {
		case 8:  return 8
		case 16: return 16
		case 32: return 32
		case 64: return min(u8(64), phys_bw)
		}
	}
	#partial switch se.converted {
	case .Int_8, .Uint_8:   return 8
	case .Int_16, .Uint_16: return 16
	case .Int_32, .Uint_32: return 32
	case .Int_64, .Uint_64: return min(u8(64), phys_bw)
	}
	return phys_bw
}

@(private, require_results)
extract_i64_from_node :: #force_inline proc "contextless" (
	doc: ^tape.Document,
	src: []u8,
	nodes: [^]tape.Node,
	strict_num: bool,
	v: tape.Node_Index,
	unsigned: bool,
	is_32: bool,
	bw: u8,
) -> (val: i64, err: Write_Error) #no_bounds_check {
	num, ok := read_node_number_fast(doc, src, nodes, strict_num, v)
	if !ok {
		return 0, ops_write.Refused{v, .No_Spelling}
	}
	eff_bw := min(bw, u8(32)) if is_32 else bw
	if unsigned {
		if num.kind != .Uint && (num.kind != .Int || i64(num.bits) < 0) {
			return 0, ops_write.Refused{v, .No_Spelling}
		}
		umax := max(u64) if eff_bw >= 64 else (u64(1) << uint(eff_bw)) - 1
		if num.bits > umax {
			return 0, ops_write.Refused{v, .No_Spelling}
		}
		if is_32 {
			return i64(i32(u32(num.bits))), nil
		}
		return i64(num.bits), nil
	}
	if num.kind == .Uint {
		smax := u64(max(i64)) if eff_bw >= 64 else (u64(1) << uint(eff_bw - 1)) - 1
		if num.bits > smax {
			return 0, ops_write.Refused{v, .No_Spelling}
		}
		return i64(num.bits), nil
	}
	if num.kind != .Int {
		return 0, ops_write.Refused{v, .No_Spelling}
	}
	x := i64(num.bits)
	if eff_bw < 64 {
		smax := i64((u64(1) << uint(eff_bw - 1)) - 1)
		smin := -smax - 1
		if x < smin || x > smax {
			return 0, ops_write.Refused{v, .No_Spelling}
		}
	}
	return x, nil
}

@(private, require_results)
set_le32_stats :: proc(st: ^Statistics, mn, mx: u32, a: runtime.Allocator) -> runtime.Allocator_Error {
	mn_b, mx_b: [4]u8 = ---, ---
	intrinsics.unaligned_store((^u32le)(&mn_b[0]), u32le(mn))
	intrinsics.unaligned_store((^u32le)(&mx_b[0]), u32le(mx))
	st.min_value = clone_bytes(mn_b[:], a) or_return
	st.max_value = clone_bytes(mx_b[:], a) or_return
	st.has_min, st.has_max = true, true
	return nil
}

@(private, require_results)
set_le64_stats :: proc(st: ^Statistics, mn, mx: u64, a: runtime.Allocator) -> runtime.Allocator_Error {
	mn_b, mx_b: [8]u8 = ---, ---
	intrinsics.unaligned_store((^u64le)(&mn_b[0]), u64le(mn))
	intrinsics.unaligned_store((^u64le)(&mx_b[0]), u64le(mx))
	st.min_value = clone_bytes(mn_b[:], a) or_return
	st.max_value = clone_bytes(mx_b[:], a) or_return
	st.has_min, st.has_max = true, true
	return nil
}

@(private, require_results)
set_f32_stats :: proc(st: ^Statistics, mn, mx: f32, a: runtime.Allocator) -> runtime.Allocator_Error {
	mn_n := f32(-0.0) if mn == 0 else mn
	mx_n := f32(+0.0) if mx == 0 else mx
	return set_le32_stats(st, transmute(u32)mn_n, transmute(u32)mx_n, a)
}

@(private, require_results)
set_f64_stats :: proc(st: ^Statistics, mn, mx: f64, a: runtime.Allocator) -> runtime.Allocator_Error {
	mn_n := f64(-0.0) if mn == 0 else mn
	mx_n := f64(+0.0) if mx == 0 else mx
	return set_le64_stats(st, transmute(u64)mn_n, transmute(u64)mx_n, a)
}

@(private, require_results)
extract_f64_from_node :: #force_inline proc "contextless" (
	doc: ^tape.Document,
	src: []u8,
	nodes: [^]tape.Node,
	strict_num: bool,
	v: tape.Node_Index,
) -> (fv: f64, err: Write_Error) #no_bounds_check {
	num, ok := read_node_number_fast(doc, src, nodes, strict_num, v)
	if !ok {
		return 0, ops_write.Refused{v, .No_Spelling}
	}
	switch num.kind {
	case .Int:   return f64(i64(num.bits)), nil
	case .Uint:  return f64(num.bits), nil
	case .Float: return transmute(f64)num.bits, nil
	case .Wide:  return 0, ops_write.Refused{v, .No_Spelling}
	}
	return 0, ops_write.Refused{v, .No_Spelling}
}

@(private, require_results)
read_node_bytes_fast :: #force_inline proc(
	doc: ^tape.Document,
	src: []u8,
	nodes: [^]tape.Node,
	not_held: bool,
	v: tape.Node_Index,
	is_utf8: bool,
	text_scratch: ^[dynamic]u8,
) -> (s: string, err: Write_Error) #no_bounds_check {
	t := nodes[v]
	if is_utf8 {
		if t.kind != .String && t.kind != .Plain {
			return "", ops_write.Refused{v, .No_Spelling}
		}
	} else {
		if t.kind != .Bytes && t.kind != .String && t.kind != .Plain {
			return "", ops_write.Refused{v, .No_Spelling}
		}
	}
	if not_held && t.spelling & tape.SPELLING_DECODE == 0 {
		return string(src[t.lo:][:t.n]), nil
	}
	decoded, dst := tape.decode_text_into(doc, v, text_scratch)
	if dst == .Out_Of_Memory { return "", runtime.Allocator_Error.Out_Of_Memory }
	if dst != .Ok { return "", ops_write.Refused{v, .No_Spelling} }
	return decoded, nil
}

@(private = "file", require_results)
parse_2d :: #force_inline proc "contextless" (a, b: u8) -> (v: int, ok: bool) {
	da := u32(a) - '0'
	db := u32(b) - '0'
	return int(da * 10 + db), da < 10 && db < 10
}

@(private = "file", require_results)
parse_hex_nibble :: #force_inline proc "contextless" (c: u8) -> (v: u8, ok: bool) {
	switch c {
	case '0' ..= '9': return c - '0', true
	case 'a' ..= 'f': return c - 'a' + 10, true
	case 'A' ..= 'F': return c - 'A' + 10, true
	}
	return 0, false
}

// Parses a leading ISO-8601 date `[-]YYYY...-MM-DD` into proleptic Gregorian days since 1970-01-01.
@(private = "file", require_results)
parse_iso_date_prefix :: proc "contextless" (s: string) -> (days: i64, consumed: int, ok: bool) #no_bounds_check {
	n := len(s)
	p := 0
	neg := false
	if p < n && s[p] == '-' {
		neg = true
		p += 1
	}
	y_start := p
	y_mag := i64(0)
	for p < n && s[p] >= '0' && s[p] <= '9' {
		if y_mag > 99_999_999 {
			return 0, 0, false
		}
		y_mag = y_mag * 10 + i64(s[p] - '0')
		p += 1
	}
	if p - y_start < 4 || p + 6 > n || s[p] != '-' || s[p + 3] != '-' {
		return 0, 0, false
	}
	mo, mok := parse_2d(s[p + 1], s[p + 2])
	dy, dok := parse_2d(s[p + 4], s[p + 5])
	y := -y_mag if neg else y_mag
	if !mok || !dok || mo < 1 || mo > 12 || dy < 1 || dy > spell.days_in_month(int(y), mo) {
		return 0, 0, false
	}
	return spell.days_from_civil_i64(y, i64(mo), i64(dy)), p + 6, true
}

@(private, require_results)
parse_parquet_date_str :: proc "contextless" (s: string) -> (days: i32, ok: bool) {
	d, consumed, dok := parse_iso_date_prefix(s)
	if !dok || consumed != len(s) || d < i64(min(i32)) || d > i64(max(i32)) {
		return 0, false
	}
	return i32(d), true
}

@(private = "file", require_results)
parse_frac_for_unit :: proc "contextless" (s: string, p: ^int, unit: Time_Unit) -> (frac: i64, ok: bool) #no_bounds_check {
	want := time_unit_frac_digits(unit)
	start := p^
	f := i64(0)
	for p^ < len(s) && s[p^] >= '0' && s[p^] <= '9' {
		if p^ - start < want {
			f = f * 10 + i64(s[p^] - '0')
		}
		p^ += 1
	}
	nd := p^ - start
	if nd == 0 {
		return 0, false
	}
	for k := nd; k < want; k += 1 {
		f *= 10
	}
	return f, true
}

@(private, require_results)
parse_parquet_time_str :: proc "contextless" (s: string, unit: Time_Unit) -> (val: i64, is_utc: bool, ok: bool) #no_bounds_check {
	n := len(s)
	if n < 8 || s[2] != ':' || s[5] != ':' {
		return 0, false, false
	}
	h, hok := parse_2d(s[0], s[1])
	mi, miok := parse_2d(s[3], s[4])
	sec, sok := parse_2d(s[6], s[7])
	if !hok || !miok || !sok || h > 23 || mi > 59 || sec > 59 {
		return 0, false, false
	}
	p := 8
	frac := i64(0)
	if p < n && s[p] == '.' {
		p += 1
		fok: bool
		frac, fok = parse_frac_for_unit(s, &p, unit)
		if !fok {
			return 0, false, false
		}
	}
	if p < n && (s[p] == 'Z' || s[p] == 'z') {
		is_utc = true
		p += 1
	}
	if p != n {
		return 0, false, false
	}
	scale := i64(1_000) if unit == .Millis else (i64(1_000_000) if unit == .Micros else i64(1_000_000_000))
	return i64(h * 3600 + mi * 60 + sec) * scale + frac, is_utc, true
}

@(private, require_results)
parse_parquet_timestamp_str :: proc "contextless" (s: string, unit: Time_Unit) -> (val: i64, ok: bool) #no_bounds_check {
	days, p, dok := parse_iso_date_prefix(s)
	n := len(s)
	if !dok || p >= n || (s[p] != 'T' && s[p] != 't' && s[p] != ' ') {
		return 0, false
	}
	p += 1
	if p + 5 > n || s[p + 2] != ':' {
		return 0, false
	}
	h, hok := parse_2d(s[p], s[p + 1])
	mi, miok := parse_2d(s[p + 3], s[p + 4])
	if !hok || !miok || h > 23 || mi > 59 {
		return 0, false
	}
	p += 5
	sec := 0
	frac := i64(0)
	if p < n && s[p] == ':' {
		if p + 3 > n {
			return 0, false
		}
		sok: bool
		sec, sok = parse_2d(s[p + 1], s[p + 2])
		if !sok || sec > 60 {
			return 0, false
		}
		p += 3
		if p < n && s[p] == '.' {
			p += 1
			fok: bool
			frac, fok = parse_frac_for_unit(s, &p, unit)
			if !fok {
				return 0, false
			}
		}
	}
	offset_min := 0
	has_offset := false
	rem := n - p
	switch {
	case rem == 0:
	case rem == 1 && (s[p] == 'Z' || s[p] == 'z'):
		has_offset = true
	case rem == 6 && (s[p] == '+' || s[p] == '-') && s[p + 3] == ':':
		oh, ohok := parse_2d(s[p + 1], s[p + 2])
		om, omok := parse_2d(s[p + 4], s[p + 5])
		if !ohok || !omok || oh > 23 || om > 59 {
			return 0, false
		}
		offset_min = -(oh * 60 + om) if s[p] == '-' else (oh * 60 + om)
		has_offset = true
	case:
		return 0, false
	}
	if sec == 60 {
		utc_min := h * 60 + mi - offset_min
		if !has_offset || (utc_min != 1439 && utc_min != -1) {
			return 0, false
		}
	}
	scale := i128(1_000) if unit == .Millis else (i128(1_000_000) if unit == .Micros else i128(1_000_000_000))
	sec128 := i128(days) * 86400 + i128(h * 3600 + mi * 60 + sec) - i128(offset_min) * 60
	val128 := sec128 * scale + i128(frac)
	if val128 < i128(min(i64)) || val128 > i128(max(i64)) {
		return 0, false
	}
	return i64(val128), true
}

@(private = "file", require_results)
parse_uuid_str :: proc "contextless" (s: string, out: ^[16]u8) -> bool #no_bounds_check {
	if len(s) != 36 || s[8] != '-' || s[13] != '-' || s[18] != '-' || s[23] != '-' {
		return false
	}
	p := 0
	for i in 0 ..< 16 {
		if i == 4 || i == 6 || i == 8 || i == 10 {
			p += 1
		}
		hi, hok := parse_hex_nibble(s[p])
		lo, lok := parse_hex_nibble(s[p + 1])
		if !hok || !lok {
			return false
		}
		out[i] = (hi << 4) | lo
		p += 2
	}
	return true
}

@(private = "file", require_results)
mul10_add_u256 :: #force_inline proc "contextless" (w: ^[4]u64, add: u64) -> bool {
	carry := u128(add)
	for i in 0 ..< 4 {
		cur := u128(w[i]) * 10 + carry
		w[i] = u64(cur)
		carry = cur >> 64
	}
	return carry == 0
}

@(private = "file", require_results)
parse_decimal_unscaled_u256 :: proc "contextless" (s: string, scale: i32, prec: i32) -> (w: [4]u64, neg: bool, ok: bool) {
	d, dok := spell.decimal_parse(s)
	if !dok {
		return {}, false, false
	}
	if d.head == "" {
		return {}, false, true
	}
	if d.wide != "" {
		return {}, false, false
	}
	num_digits := len(d.head) + len(d.tail)
	shift := d.point + i128(scale) - i128(num_digits)
	if shift < 0 || shift > 78 {
		return {}, false, false
	}
	total_digits := num_digits + int(shift)
	if total_digits > 78 || (prec > 0 && total_digits > int(prec)) {
		return {}, false, false
	}
	for c in transmute([]u8)d.head {
		if !mul10_add_u256(&w, u64(c - '0')) {
			return {}, false, false
		}
	}
	for c in transmute([]u8)d.tail {
		if !mul10_add_u256(&w, u64(c - '0')) {
			return {}, false, false
		}
	}
	for _ in 0 ..< int(shift) {
		if !mul10_add_u256(&w, 0) {
			return {}, false, false
		}
	}
	return w, d.neg, true
}

@(private = "file", require_results)
encode_decimal_twos_comp_be :: proc "contextless" (w_in: [4]u64, neg: bool, out: ^[32]u8) -> bool #no_bounds_check {
	w := w_in
	if !neg {
		if (w[3] >> 63) != 0 {
			return false
		}
	} else {
		is_min256 := w[0] == 0 && w[1] == 0 && w[2] == 0 && w[3] == (u64(1) << 63)
		if (w[3] >> 63) != 0 && !is_min256 {
			return false
		}
		carry := u64(1)
		for i in 0 ..< 4 {
			inv := ~w[i]
			sum := inv + carry
			carry = 1 if sum < inv else 0
			w[i] = sum
		}
	}
	for limb in 0 ..< 4 {
		intrinsics.unaligned_store((^u64be)(&out[(3 - limb) * 8]), u64be(w[limb]))
	}
	return true
}

@(private = "file", require_results)
read_node_decimal_text :: proc(
	doc: ^tape.Document,
	src: []u8,
	nodes: [^]tape.Node,
	not_held: bool,
	v: tape.Node_Index,
	text_scratch: ^[dynamic]u8,
	num_buf: ^[64]u8,
) -> (s: string, err: Write_Error) #no_bounds_check {
	t := nodes[v]
	if t.kind == .String || t.kind == .Plain {
		return read_node_bytes_fast(doc, src, nodes, not_held, v, true, text_scratch)
	}
	if t.kind != .Number {
		return "", ops_write.Refused{v, .No_Spelling}
	}
	if doc.format != nil && .Binary in doc.format.caps {
		if t.spelling & tape.BINARY_NUM_TEXT != 0 {
			return string(tape.span_bytes(doc, t.lo, t.n)), nil
		}
		ts, tok := tape.node_text(doc, t, num_buf[:])
		if !tok {
			return "", ops_write.Refused{v, .No_Spelling}
		}
		return ts, nil
	}
	if not_held && t.spelling & tape.NUMBER_KIND == 0 && tape.is_standard_decimal_format(doc.format) {
		return string(src[t.lo:][:t.n]), nil
	}
	raw := tape.span_bytes(doc, t.lo, t.n)
	if tape.is_json_number(raw) {
		return string(raw), nil
	}
	num, nok := tape.node_number(doc, v)
	if !nok {
		return "", ops_write.Refused{v, .No_Spelling}
	}
	switch num.kind {
	case .Int:
		k := spell.put_i64(&num_buf[0], i64(num.bits))
		return string(num_buf[:k]), nil
	case .Uint:
		k := spell.put_u64(&num_buf[0], num.bits)
		return string(num_buf[:k]), nil
	case .Float:
		fs, fok := spell.float64_text(transmute(f64)num.bits, num_buf[:])
		if !fok {
			return "", ops_write.Refused{v, .No_Spelling}
		}
		return fs, nil
	case .Wide:
		return "", ops_write.Refused{v, .No_Spelling}
	}
	return "", ops_write.Refused{v, .No_Spelling}
}

@(private, require_results)
extract_logical_int_from_node :: proc(
	doc: ^tape.Document,
	src: []u8,
	nodes: [^]tape.Node,
	not_held: bool,
	strict_num: bool,
	v: tape.Node_Index,
	se: ^Schema_Element,
	is_32: bool,
	text_scratch: ^[dynamic]u8,
) -> (val: i64, err: Write_Error) #no_bounds_check {
	t := nodes[v]
	if se.logical.kind == .Null {
		return 0, ops_write.Refused{v, .No_Spelling}
	}
	if is_date_col(se) {
		if t.kind == .Number {
			return extract_i64_from_node(doc, src, nodes, strict_num, v, false, true, 32)
		}
		s := read_node_bytes_fast(doc, src, nodes, not_held, v, true, text_scratch) or_return
		d, ok := parse_parquet_date_str(s)
		if !ok { return 0, ops_write.Refused{v, .No_Spelling} }
		return i64(d), nil
	}
	if is_time_col(se) {
		if t.kind == .Number {
			return extract_i64_from_node(doc, src, nodes, strict_num, v, false, is_32, 32 if is_32 else 64)
		}
		unit, _ := effective_time_unit(se)
		s := read_node_bytes_fast(doc, src, nodes, not_held, v, true, text_scratch) or_return
		tv, _, ok := parse_parquet_time_str(s, unit)
		if !ok || (is_32 && (tv < i64(min(i32)) || tv > i64(max(i32)))) {
			return 0, ops_write.Refused{v, .No_Spelling}
		}
		return tv, nil
	}
	if is_timestamp_col(se) {
		if t.kind == .Number {
			return extract_i64_from_node(doc, src, nodes, strict_num, v, false, false, 64)
		}
		unit, _ := effective_time_unit(se)
		s := read_node_bytes_fast(doc, src, nodes, not_held, v, true, text_scratch) or_return
		ts, ok := parse_parquet_timestamp_str(s, unit)
		if !ok { return 0, ops_write.Refused{v, .No_Spelling} }
		return ts, nil
	}
	if is_decimal_col(se) {
		num_buf: [64]u8 = ---
		s := read_node_decimal_text(doc, src, nodes, not_held, v, text_scratch, &num_buf) or_return
		w, neg, ok := parse_decimal_unscaled_u256(s, effective_decimal_scale(se), effective_decimal_precision(se))
		if !ok || (w[1] | w[2] | w[3]) != 0 {
			return 0, ops_write.Refused{v, .No_Spelling}
		}
		mag := w[0]
		if is_32 {
			if neg {
				if mag > u64(max(i32)) + 1 { return 0, ops_write.Refused{v, .No_Spelling} }
				return i64(min(i32)) if mag == u64(max(i32)) + 1 else -i64(mag), nil
			}
			if mag > u64(max(i32)) { return 0, ops_write.Refused{v, .No_Spelling} }
			return i64(mag), nil
		}
		if neg {
			if mag > u64(max(i64)) + 1 { return 0, ops_write.Refused{v, .No_Spelling} }
			return min(i64) if mag == u64(max(i64)) + 1 else -i64(mag), nil
		}
		if mag > u64(max(i64)) { return 0, ops_write.Refused{v, .No_Spelling} }
		return i64(mag), nil
	}
	return 0, ops_write.Refused{v, .No_Spelling}
}

@(private, require_results)
read_logical_byte_array :: proc(
	doc: ^tape.Document,
	src: []u8,
	nodes: [^]tape.Node,
	not_held: bool,
	v: tape.Node_Index,
	se: ^Schema_Element,
	is_utf8: bool,
	text_scratch: ^[dynamic]u8,
	dec_buf: ^[32]u8,
) -> (s: string, err: Write_Error) #no_bounds_check {
	if is_decimal_col(se) && nodes[v].kind != .Bytes {
		num_buf: [64]u8 = ---
		ds := read_node_decimal_text(doc, src, nodes, not_held, v, text_scratch, &num_buf) or_return
		w, neg, ok := parse_decimal_unscaled_u256(ds, effective_decimal_scale(se), effective_decimal_precision(se))
		if !ok || !encode_decimal_twos_comp_be(w, neg, dec_buf) {
			return "", ops_write.Refused{v, .No_Spelling}
		}
		start := 0
		for start < 31 {
			if (dec_buf[start] == 0x00 && (dec_buf[start + 1] & 0x80) == 0) ||
			   (dec_buf[start] == 0xFF && (dec_buf[start + 1] & 0x80) != 0) {
				start += 1
			} else {
				break
			}
		}
		return string(dec_buf[start:32]), nil
	}
	return read_node_bytes_fast(doc, src, nodes, not_held, v, is_utf8, text_scratch)
}

@(private, require_results)
read_logical_flba :: proc(
	doc: ^tape.Document,
	src: []u8,
	nodes: [^]tape.Node,
	not_held: bool,
	v: tape.Node_Index,
	se: ^Schema_Element,
	tlen: int,
	text_scratch: ^[dynamic]u8,
	tmp_buf: ^[32]u8,
) -> (s: string, err: Write_Error) #no_bounds_check {
	if is_uuid_col(se) && nodes[v].kind != .Bytes {
		us := read_node_bytes_fast(doc, src, nodes, not_held, v, true, text_scratch) or_return
		if !parse_uuid_str(us, (^[16]u8)(&tmp_buf[0])) {
			return "", ops_write.Refused{v, .No_Spelling}
		}
		return string(tmp_buf[:16]), nil
	}
	if is_decimal_col(se) && nodes[v].kind != .Bytes {
		if tlen > 32 {
			return "", ops_write.Refused{v, .No_Spelling}
		}
		num_buf: [64]u8 = ---
		ds := read_node_decimal_text(doc, src, nodes, not_held, v, text_scratch, &num_buf) or_return
		w, neg, ok := parse_decimal_unscaled_u256(ds, effective_decimal_scale(se), effective_decimal_precision(se))
		if !ok || !encode_decimal_twos_comp_be(w, neg, tmp_buf) {
			return "", ops_write.Refused{v, .No_Spelling}
		}
		start := 32 - tlen
		fill := u8(0xFF) if neg else u8(0x00)
		if ((tmp_buf[start] & 0x80) != 0) != neg {
			return "", ops_write.Refused{v, .No_Spelling}
		}
		for i in 0 ..< start {
			if tmp_buf[i] != fill {
				return "", ops_write.Refused{v, .No_Spelling}
			}
		}
		return string(tmp_buf[start:32]), nil
	}
	raw := read_node_bytes_fast(doc, src, nodes, not_held, v, false, text_scratch) or_return
	if len(raw) != tlen {
		return "", ops_write.Refused{v, .No_Spelling}
	}
	return raw, nil
}

@(private, require_results)
encode_plain_column_values :: proc(
	doc: ^tape.Document,
	vals: []tape.Node_Index,
	se: ^Schema_Element,
	out: ^[dynamic]u8,
	st: ^Statistics,
	text_scratch: ^[dynamic]u8,
	a: runtime.Allocator,
) -> Write_Error #no_bounds_check {
	if len(vals) == 0 { return nil }
	nodes := raw_data(doc.nodes)
	src := doc.src
	not_held := .Held not_in doc.flags
	strict_num := not_held && doc.format != nil && doc.format.number == tape.number_strict
	unsigned := is_unsigned_column(se)
	int_bw := int_logical_bit_width(se)
	is_utf8 := schema_element_is_utf8(se)
	track_byte_stats := !is_decimal_col(se)

	#partial switch se.phys_type {
	case .Boolean:
		nbytes := int((u64(len(vals)) + 7) >> 3)
		base := len(out^)
		if nbytes > max(int) - base {
			return runtime.Allocator_Error.Out_Of_Memory
		}
		if base + nbytes > cap(out^) {
			non_zero_reserve(out, base + nbytes) or_return
		}
		non_zero_resize(out, base + nbytes) or_return
		dst := raw_data(out^)[base:]
		runtime.mem_zero(dst, nbytes)
		has_false, has_true := false, false
		for v, i in vals {
			k := nodes[v].kind
			if k == .True {
				dst[i >> 3] |= u8(1) << uint(i & 7)
				has_true = true
			} else if k == .False {
				has_false = true
			} else {
				return ops_write.Refused{v, .No_Spelling}
			}
		}
		mn := [1]u8{0 if has_false else 1}
		mx := [1]u8{1 if has_true else 0}
		st.min_value = clone_bytes(mn[:], a) or_return
		st.max_value = clone_bytes(mx[:], a) or_return
		st.has_min, st.has_max = true, true
		return nil

	case .Int32:
		base := len(out^)
		if len(vals) > (max(int) - base) / 4 {
			return runtime.Allocator_Error.Out_Of_Memory
		}
		need := len(vals) * 4
		if base + need > cap(out^) {
			non_zero_reserve(out, base + need) or_return
		}
		non_zero_resize(out, base + need) or_return
		dst := raw_data(out^)[base:]
		if needs_logical_int_format(se) {
			mn, mx := max(i32), min(i32)
			for v, i in vals {
				x_i64 := extract_logical_int_from_node(doc, src, nodes, not_held, strict_num, v, se, true, text_scratch) or_return
				x := i32(x_i64)
				if x < mn { mn = x }
				if x > mx { mx = x }
				intrinsics.unaligned_store((^i32le)(dst[i * 4:]), i32le(x))
			}
			set_le32_stats(st, u32(mn), u32(mx), a) or_return
			return nil
		}
		if unsigned {
			mn, mx := max(u32), u32(0)
			for v, i in vals {
				x_i64 := extract_i64_from_node(doc, src, nodes, strict_num, v, true, true, int_bw) or_return
				x := u32(i32(x_i64))
				if x < mn { mn = x }
				if x > mx { mx = x }
				intrinsics.unaligned_store((^u32le)(dst[i * 4:]), u32le(x))
			}
			set_le32_stats(st, mn, mx, a) or_return
			return nil
		}
		mn, mx := max(i32), min(i32)
		for v, i in vals {
			x_i64 := extract_i64_from_node(doc, src, nodes, strict_num, v, false, true, int_bw) or_return
			x := i32(x_i64)
			if x < mn { mn = x }
			if x > mx { mx = x }
			intrinsics.unaligned_store((^i32le)(dst[i * 4:]), i32le(x))
		}
		set_le32_stats(st, u32(mn), u32(mx), a) or_return
		return nil

	case .Int64:
		base := len(out^)
		if len(vals) > (max(int) - base) / 8 {
			return runtime.Allocator_Error.Out_Of_Memory
		}
		need := len(vals) * 8
		if base + need > cap(out^) {
			non_zero_reserve(out, base + need) or_return
		}
		non_zero_resize(out, base + need) or_return
		if needs_logical_int_format(se) {
			dst := raw_data(out^)[base:]
			mn, mx := max(i64), min(i64)
			for v, i in vals {
				x := extract_logical_int_from_node(doc, src, nodes, not_held, strict_num, v, se, false, text_scratch) or_return
				if x < mn { mn = x }
				if x > mx { mx = x }
				intrinsics.unaligned_store((^i64le)(dst[i * 8:]), i64le(x))
			}
			set_le64_stats(st, u64(mn), u64(mx), a) or_return
			return nil
		}
		if unsigned {
			dst := raw_data(out^)[base:]
			mn, mx := max(u64), u64(0)
			for v, i in vals {
				x_i64 := extract_i64_from_node(doc, src, nodes, strict_num, v, true, false, int_bw) or_return
				x := u64(x_i64)
				if x < mn { mn = x }
				if x > mx { mx = x }
				intrinsics.unaligned_store((^u64le)(dst[i * 8:]), u64le(x))
			}
			set_le64_stats(st, mn, mx, a) or_return
			return nil
		}
		dst := raw_data(out^)[base:]
		mn, mx := max(i64), min(i64)
		for v, i in vals {
			x := extract_i64_from_node(doc, src, nodes, strict_num, v, false, false, int_bw) or_return
			if x < mn { mn = x }
			if x > mx { mx = x }
			intrinsics.unaligned_store((^i64le)(dst[i * 8:]), i64le(x))
		}
		set_le64_stats(st, u64(mn), u64(mx), a) or_return
		return nil

	case .Float:
		base := len(out^)
		if len(vals) > (max(int) - base) / 4 {
			return runtime.Allocator_Error.Out_Of_Memory
		}
		need := len(vals) * 4
		if base + need > cap(out^) {
			non_zero_reserve(out, base + need) or_return
		}
		non_zero_resize(out, base + need) or_return
		dst := raw_data(out^)[base:]
		has_mm := false
		mn, mx: f32
		has_nan := false
		for v, i in vals {
			fv64 := extract_f64_from_node(doc, src, nodes, strict_num, v) or_return
			fv := f32(fv64)
			if math.is_nan(fv) {
				has_nan = true
			} else if !has_mm {
				mn, mx, has_mm = fv, fv, true
			} else {
				if fv < mn { mn = fv }
				if fv > mx { mx = fv }
			}
			intrinsics.unaligned_store((^u32le)(dst[i * 4:]), u32le(transmute(u32)fv))
		}
		if has_mm && !has_nan {
			set_f32_stats(st, mn, mx, a) or_return
		}
		return nil

	case .Double:
		base := len(out^)
		if len(vals) > (max(int) - base) / 8 {
			return runtime.Allocator_Error.Out_Of_Memory
		}
		need := len(vals) * 8
		if base + need > cap(out^) {
			non_zero_reserve(out, base + need) or_return
		}
		non_zero_resize(out, base + need) or_return
		dst := raw_data(out^)[base:]
		has_mm := false
		mn, mx: f64
		has_nan := false
		for v, i in vals {
			fv := extract_f64_from_node(doc, src, nodes, strict_num, v) or_return
			if math.is_nan(fv) {
				has_nan = true
			} else if !has_mm {
				mn, mx, has_mm = fv, fv, true
			} else {
				if fv < mn { mn = fv }
				if fv > mx { mx = fv }
			}
			intrinsics.unaligned_store((^u64le)(dst[i * 8:]), u64le(transmute(u64)fv))
		}
		if has_mm && !has_nan {
			set_f64_stats(st, mn, mx, a) or_return
		}
		return nil

	case .Byte_Array:
		write_ba :: #force_inline proc(out: ^[dynamic]u8, dst_p: ^[^]u8, dst_cap, w: ^int, v: tape.Node_Index, s: string) -> (str_off: int, err: Write_Error) {
			slen := len(s)
			if slen > int(max(i32)) - 4 {
				return 0, ops_write.Refused{v, .No_Spelling}
			}
			need := 4 + slen
			if need > dst_cap^ - w^ {
				if need > max(int) - w^ {
					return 0, runtime.Allocator_Error.Out_Of_Memory
				}
				want := w^ + need
				grow := max(want, dst_cap^ * 2) if dst_cap^ <= max(int) / 2 else want
				non_zero_resize(out, w^) or_return
				non_zero_reserve(out, grow) or_return
				dst_cap^ = cap(out^)
				dst_p^ = raw_data(out^)
			}
			intrinsics.unaligned_store((^u32le)(dst_p^[w^:]), u32le(u32(slen)))
			str_off = w^ + 4
			if slen > 0 {
				intrinsics.mem_copy_non_overlapping(dst_p^[str_off:], raw_data(s), slen)
			}
			w^ = str_off + slen
			return str_off, nil
		}
		w := len(out^)
		dst_cap := cap(out^)
		dst_p := raw_data(out^)
		if is_decimal_col(se) {
			dec_buf: [32]u8 = ---
			for v in vals {
				s := read_logical_byte_array(doc, src, nodes, not_held, v, se, is_utf8, text_scratch, &dec_buf) or_return
				_ = write_ba(out, &dst_p, &dst_cap, &w, v, s) or_return
			}
			non_zero_resize(out, w) or_return
			return nil
		}
		has_mm := false
		mn_off, mn_len := 0, 0
		mx_off, mx_len := 0, 0
		for v in vals {
			s := read_node_bytes_fast(doc, src, nodes, not_held, v, is_utf8, text_scratch) or_return
			str_off := write_ba(out, &dst_p, &dst_cap, &w, v, s) or_return
			slen := len(s)
			if !has_mm {
				mn_off, mn_len = str_off, slen
				mx_off, mx_len = str_off, slen
				has_mm = true
			} else {
				if s < string(dst_p[mn_off:][:mn_len]) {
					mn_off, mn_len = str_off, slen
				}
				if s > string(dst_p[mx_off:][:mx_len]) {
					mx_off, mx_len = str_off, slen
				}
			}
		}
		non_zero_resize(out, w) or_return
		if has_mm {
			st.min_value = clone_bytes(out[mn_off:][:mn_len], a) or_return
			st.max_value = clone_bytes(out[mx_off:][:mx_len], a) or_return
			st.has_min, st.has_max = true, true
		}
		return nil

	case .Fixed_Len_Byte_Array:
		tlen := int(se.type_length)
		if tlen <= 0 {
			return ops_write.Refused{0, .No_Spelling}
		}
		if len(vals) > (max(int) - len(out^)) / tlen {
			return runtime.Allocator_Error.Out_Of_Memory
		}
		base := len(out^)
		need := len(vals) * tlen
		if base + need > cap(out^) {
			non_zero_reserve(out, base + need) or_return
		}
		non_zero_resize(out, base + need) or_return
		dst_p := raw_data(out^)[base:]
		has_mm := false
		mn_off, mx_off := 0, 0
		tmp_buf: [32]u8 = ---
		for v, i in vals {
			s := read_logical_flba(doc, src, nodes, not_held, v, se, tlen, text_scratch, &tmp_buf) or_return
			off := i * tlen
			intrinsics.mem_copy_non_overlapping(dst_p[off:], raw_data(s), tlen)
			if track_byte_stats {
				if !has_mm {
					mn_off, mx_off, has_mm = off, off, true
				} else {
					if s < string(dst_p[mn_off:][:tlen]) { mn_off = off }
					if s > string(dst_p[mx_off:][:tlen]) { mx_off = off }
				}
			}
		}
		if has_mm {
			st.min_value = clone_bytes(out[base + mn_off:][:tlen], a) or_return
			st.max_value = clone_bytes(out[base + mx_off:][:tlen], a) or_return
			st.has_min, st.has_max = true, true
		}
		return nil
	}
	return ops_write.Refused{0, .No_Spelling}
}
