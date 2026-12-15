package yaml

import "core:math"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Canonical key spelling for non-string YAML keys, streaming decode-free key comparison/hashing, and arbitrary-width
// radix/decimal canonicalization.

@(private = "file")
num_text_in :: #force_inline proc "contextless" (src: []u8, t: tape.Node, stack: []u8) -> ([]u8, bool) #no_bounds_check {
	if !scalar_needs_decode(t) { return src[t.lo:][:t.n], true }
	ds, ok := decode_number_scalar_bytes(src, t, stack)
	return transmute([]u8)ds, ok
}

@(private = "file", cold)
canonical_number_big :: #force_no_inline proc "contextless" (src: []u8, t: tape.Node, nk: Number_Spelling, buf: []u8, is_wide: bool) -> (string, bool) #no_bounds_check {
	big: [4300]u8 = ---
	text, dok := num_text_in(src, t, big[:])
	if !dok { return "", false }
	if len(text) == 0 { text = src[t.lo:][:t.n] }
	if !number_is_forced_float(nk) {
		if digits, base, neg, is_radix := radix_parts(text, nk, t.spelling); is_radix {
			return radix_decimal_to(digits, base, neg, buf)
		}
	}
	if dec, ok_i, is_i := exact_int_text_to(text, buf); is_i { return dec, ok_i }
	if !is_wide { return "", false }
	if has_underscore(text) || (len(text) > 0 && (text[0] == '+' || text[0] == '.')) {
		return wide_float_text_to(text, buf)
	}
	return copy_literal(string(text), buf)
}

@(private)
canonical_number_to :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8) -> (string, bool) #no_bounds_check {
	nk := Number_Spelling(t.spelling & tape.NUMBER_KIND)
	n := number_value(src, t)
	switch n.kind {
	case .Int:
		tmp: [24]u8 = ---
		w := spell.put_i64(&tmp[0], i64(n.bits))
		return copy_literal(string(tmp[:w]), buf)
	case .Uint:
		tmp: [24]u8 = ---
		w := spell.put_u64(&tmp[0], n.bits)
		return copy_literal(string(tmp[:w]), buf)
	case .Float:
		if !number_is_forced_float(nk) && nk != .Inf && nk != .Quoted_Inf && nk != .Nan && nk != .Quoted_Nan {
			if scalar_needs_decode(t) && t.n > 512 {
				if s, ok := canonical_number_big(src, t, nk, buf, false); ok { return s, true }
			} else {
				stack: [512]u8 = ---
				text, dok := num_text_in(src, t, stack[:])
				if !dok { return "", false }
				if digits, base, neg, is_radix := radix_parts(text, nk, t.spelling); is_radix {
					return radix_decimal_to(digits, base, neg, buf)
				}
				if dec, ok_i, is_i := exact_int_text_to(text, buf); is_i { return dec, ok_i }
			}
		}
		f := transmute(f64)n.bits
		if math.is_nan(f) { return copy_literal(".nan", buf) }
		if math.is_inf(f, 1) { return copy_literal(".inf", buf) }
		if math.is_inf(f, -1) { return copy_literal("-.inf", buf) }
		tmp: [40]u8 = ---
		w, _ := spell.put_f64(&tmp[0], f)
		return copy_literal(string(tmp[:w]), buf)
	case .Wide:
		if scalar_needs_decode(t) && t.n > 512 {
			return canonical_number_big(src, t, nk, buf, true)
		}
		stack: [512]u8 = ---
		text, dok := num_text_in(src, t, stack[:])
		if !dok { return "", false }
		if len(text) == 0 { text = src[t.lo:][:t.n] }
		if !number_is_forced_float(nk) {
			if digits, base, neg, is_radix := radix_parts(text, nk, t.spelling); is_radix {
				return radix_decimal_to(digits, base, neg, buf)
			}
		}
		if dec, ok_i, is_i := exact_int_text_to(text, buf); is_i { return dec, ok_i }
		if has_underscore(text) || (len(text) > 0 && (text[0] == '+' || text[0] == '.')) {
			return wide_float_text_to(text, buf)
		}
		return copy_literal(string(text), buf)
	}
	return "", false
}

@(private = "file")
wide_float_text_to :: proc "contextless" (text, buf: []u8) -> (string, bool) #no_bounds_check {
	put :: #force_inline proc "contextless" (buf: []u8, at: ^int, b: u8) -> bool #no_bounds_check {
		if at^ >= len(buf) { return false }
		buf[at^] = b
		at^ += 1
		return true
	}
	at, i := 0, 0
	if i < len(text) && (text[i] == '-' || text[i] == '+') {
		if text[i] == '-' && !put(buf, &at, '-') { return "", false }
		i += 1
	}
	int_start := at
	seen_zero := false
	for i < len(text) && (text[i] == '0' || text[i] == '_') {
		if text[i] == '0' { seen_zero = true }
		i += 1
	}
	for i < len(text) && ((text[i] >= '0' && text[i] <= '9') || text[i] == '_') {
		if text[i] != '_' && !put(buf, &at, text[i]) { return "", false }
		i += 1
	}
	if at == int_start && (seen_zero || (i < len(text) && text[i] == '.')) {
		if !put(buf, &at, '0') { return "", false }
	}
	if i < len(text) && text[i] == '.' {
		if !put(buf, &at, '.') { return "", false }
		i += 1
		frac_start := at
		for i < len(text) && ((text[i] >= '0' && text[i] <= '9') || text[i] == '_') {
			if text[i] != '_' && !put(buf, &at, text[i]) { return "", false }
			i += 1
		}
		if at == frac_start && !put(buf, &at, '0') { return "", false }
	}
	for i < len(text) {
		if text[i] != '_' && !put(buf, &at, text[i]) { return "", false }
		i += 1
	}
	return string(buf[:at]), at > 0
}

@(private = "file")
exact_int_text_to :: proc "contextless" (text, buf: []u8) -> (out: string, ok, is_int: bool) #no_bounds_check {
	if len(text) == 0 { return "", false, false }
	i := 0
	neg := false
	if text[0] == '-' || text[0] == '+' { neg, i = text[0] == '-', 1 }
	if i >= len(text) { return "", false, false }
	digits := 0
	for b in text[i:] {
		if b == '_' { continue }
		if b < '0' || b > '9' { return "", false, false }
		digits += 1
	}
	if digits == 0 { return "", false, false }
	for i < len(text) && (text[i] == '0' || text[i] == '_') { i += 1 }
	if i == len(text) { s, dok := copy_literal("0", buf); return s, dok, true }
	sig_len := 0
	for b in text[i:] { if b != '_' { sig_len += 1 } }
	if len(buf) < int(neg) + sig_len { return "", false, true }
	at := 0
	if neg { buf[0] = '-'; at = 1 }
	for b in text[i:] {
		if b != '_' { buf[at] = b; at += 1 }
	}
	return string(buf[:at]), true, true
}

@(private = "file")
LIMB_BASE :: u64(1_000_000_000)

@(private = "file")
radix_push_digit :: #force_inline proc "contextless" (limbs: []u32, n: ^int, base, d: u64) -> bool #no_bounds_check {
	carry := d
	for k in 0 ..< n^ {
		v := u64(limbs[k]) * base + carry
		limbs[k], carry = u32(v % LIMB_BASE), v / LIMB_BASE
	}
	for carry > 0 {
		if n^ == len(limbs) { return false }
		limbs[n^] = u32(carry % LIMB_BASE)
		n^ += 1
		carry /= LIMB_BASE
	}
	return true
}

@(private = "file")
emit_limbs_dec :: proc "contextless" (limbs: []u32, state: rawptr, $emit: proc "contextless" (state: rawptr, b: u8) -> bool) -> bool #no_bounds_check {
	if len(limbs) == 0 { return emit(state, '0') }
	dec: [9]u8 = ---
	w := 0
	for v := limbs[len(limbs) - 1]; v > 0; v /= 10 { dec[w] = '0' + u8(v % 10); w += 1 }
	for k := w - 1; k >= 0; k -= 1 { if !emit(state, dec[k]) { return false } }
	for l := len(limbs) - 2; l >= 0; l -= 1 {
		v := limbs[l]
		for k := 8; k >= 0; k -= 1 { dec[k] = '0' + u8(v % 10); v /= 10 }
		for k in 0 ..< 9 { if !emit(state, dec[k]) { return false } }
	}
	return true
}

@(private = "file")
radix_decimal_to :: proc "contextless" (digits: []u8, base: u64, neg: bool, buf: []u8) -> (string, bool) #no_bounds_check {
	limbs: [2600]u32 = ---
	n := 0
	for b in digits {
		if b == '_' { continue }
		if !radix_push_digit(limbs[:], &n, base, u64(spell.HEX_NIBBLE[b])) { return "", false }
	}
	o := Decoded{buf = buf}
	if neg && n > 0 { _ = decoded_emit(&o, '-') }
	_ = emit_limbs_dec(limbs[:n], &o, decoded_emit)
	return string(buf[:o.n]), !o.over
}

@(private)
key_hash :: proc "contextless" (src: []u8, t: tape.Token, seed: u64 = 0) -> u32 #no_bounds_check {
	if !tape.text_decodes(t) { return tape.text_hash(src[t.lo:][:t.n], seed) }
	if t.kind != .Bytes && (t.kind != .String || t.n <= 256) && (t.kind != .Plain || t.n <= 256) && (t.kind != .Number || t.n <= 400) {
		stack: [512]u8 = ---
		if s, ok := text_decoded(src, t, stack[:], nil); ok { return tape.text_hash(transmute([]u8)s, seed) }
	}
	x := tape.text_hasher(seed)
	emit_slice(src, t, &x, proc "contextless" (state: rawptr, b: u8) -> bool {
		tape.text_hash_byte((^tape.Text_Hasher)(state), b)
		return true
	})
	return tape.text_hasher_end(&x)
}

@(private)
same_text :: proc "contextless" (src: []u8, t: tape.Token, other: []u8, o: tape.Token) -> bool #no_bounds_check {
	dt, do_b := tape.text_decodes(t), tape.text_decodes(o)
	if !dt && !do_b { return t.n == o.n && string(src[t.lo:][:t.n]) == string(other[o.lo:][:o.n]) }
	stack_a, stack_b: [512]u8 = ---, ---
	sa, ok_a := string(src[t.lo:][:t.n]), true
	if dt { sa, ok_a = text_decoded(src, t, stack_a[:], nil) }
	sb, ok_b := string(other[o.lo:][:o.n]), true
	if do_b { sb, ok_b = text_decoded(other, o, stack_b[:], nil) }
	if ok_a && ok_b { return sa == sb }
	return same_text_slow(src, t, dt, sa, ok_a, other, o, do_b, sb, ok_b)
}

@(private = "file", cold)
same_text_slow :: #force_no_inline proc "contextless" (src: []u8, t: tape.Token, dt: bool, sa_in: string, ok_a_in: bool, other: []u8, o: tape.Token, do_b: bool, sb_in: string, ok_b_in: bool) -> bool #no_bounds_check {
	sa, ok_a := sa_in, ok_a_in
	sb, ok_b := sb_in, ok_b_in
	wide_a, wide_b: [4096]u8 = ---, ---
	if !ok_a && dt { sa, ok_a = text_decoded(src, t, wide_a[:], nil) }
	if !ok_b && ok_a && do_b { sb, ok_b = text_decoded(other, o, wide_b[:], nil) }
	if ok_a && ok_b { return sa == sb }
	return same_streamed_long(src, t, other, o)
}

@(private = "file", cold)
same_streamed_long :: #force_no_inline proc "contextless" (src: []u8, t: tape.Token, other: []u8, o: tape.Token) -> bool #no_bounds_check {
	W :: 4096
	win: [W]u8 = ---
	Fill :: struct { win: ^[W]u8, skip, seen: u64, filled: int }
	Cmp :: struct { target: []u8, skip, seen: u64, match: bool }
	for offset := u64(0); ; offset += W {
		fs := Fill{win = &win, skip = offset}
		emit_slice(src, t, &fs, proc "contextless" (st: rawptr, b: u8) -> bool {
			f := (^Fill)(st)
			if f.seen >= f.skip {
				if f.filled == W { f.seen += 1; return false }
				f.win[f.filled] = b; f.filled += 1
			}
			f.seen += 1
			return true
		})
		cs := Cmp{target = win[:fs.filled], skip = offset, match = true}
		emit_slice(other, o, &cs, proc "contextless" (st: rawptr, b: u8) -> bool {
			c := (^Cmp)(st)
			if c.seen >= c.skip {
				pos := int(c.seen - c.skip)
				if pos == W { c.seen += 1; return false }
				if pos >= len(c.target) || c.target[pos] != b { c.match = false; return false }
			}
			c.seen += 1
			return true
		})
		if !cs.match { return false }
		more_a, more_b := fs.seen > offset + W, cs.seen > offset + W
		if more_a != more_b { return false }
		if !more_a { return cs.seen == offset + u64(fs.filled) }
	}
}

@(private = "file")
emit_slice :: proc "contextless" (src: []u8, t: tape.Token, state: rawptr, $emit: proc "contextless" (state: rawptr, b: u8) -> bool) #no_bounds_check {
	if !tape.text_decodes(t) {
		for b in src[t.lo:][:t.n] { if !emit(state, b) { return } }
		return
	}
	switch t.kind {
	case .Bytes:
		Wrap :: struct { inner: rawptr, emit: proc "contextless" (state: rawptr, b: u8) -> bool }
		w := Wrap{inner = state, emit = emit}
		_ = stream_scalar_bytes(src[t.lo:][:t.n], t.spelling, &w, proc "contextless" (st: rawptr, b: u8) -> bool {
			if b == ' ' || b == '\t' || b == '\n' || b == '\r' { return true }
			wr := (^Wrap)(st)
			return wr.emit(wr.inner, b)
		})
	case .String, .Plain:
		_ = stream_scalar_bytes(src[t.lo:][:t.n], t.spelling, state, emit)
	case .Number:
		stream_canonical_number(src, t, state, emit)
	case .Null, .False, .True, .Array, .Object, .End:
		tmp: [16]u8 = ---
		if s, ok := text_decoded(src, t, tmp[:], nil); ok {
			for b in transmute([]u8)s { if !emit(state, b) { return } }
		}
	}
}

@(private = "file", cold)
stream_canonical_number :: #force_no_inline proc "contextless" (src: []u8, t: tape.Node, state: rawptr, $emit: proc "contextless" (state: rawptr, b: u8) -> bool) #no_bounds_check {
	tmp: [4096]u8 = ---
	if s, ok := canonical_number_to(src, t, tmp[:]); ok {
		for b in transmute([]u8)s { if !emit(state, b) { return } }
		return
	}
	stream_num :: #force_inline proc "contextless" (src: []u8, t: tape.Node, st: rawptr, $cb: proc "contextless" (st: rawptr, b: u8) -> bool) -> bool {
		if scalar_needs_decode(t) { return stream_number_scalar_bytes(src[t.lo:][:t.n], t.spelling, st, cb) }
		for b in src[t.lo:][:t.n] { if !cb(st, b) { return false } }
		return true
	}

	nk := Number_Spelling(t.spelling & tape.NUMBER_KIND)
	Probe :: struct { n: int, head: [4]u8, pure, neg, has_sign, non_z: bool }
	pr := Probe{pure = true}
	_ = stream_num(src, t, &pr, proc "contextless" (st: rawptr, b: u8) -> bool {
		p := (^Probe)(st)
		idx := p.n; p.n += 1
		if idx < 4 { p.head[idx] = b }
		if idx == 0 && (b == '+' || b == '-') { p.neg, p.has_sign = b == '-', true; return true }
		if b == '_' { return true }
		if b < '0' || b > '9' { p.pure = false; return true }
		if b != '0' { p.non_z = true }
		return true
	})

	radix_base: u64
	radix_skip := 0
	radix_pfx: u8
	if !number_is_forced_float(nk) {
		head := pr.head[:min(pr.n, 4)]
		if digits, base, _, is_radix := radix_parts(head, nk, t.spelling); is_radix {
			radix_base = base
			radix_skip = len(head) - len(digits)
			radix_pfx = 'x' if base == 16 else ('b' if base == 2 else 'o')
		}
	}
	if radix_base != 0 {
		Base_State :: struct { limbs: [2048]u32, n, skip, skip_n: int, base: u64, overflow: bool }
		bs := Base_State{base = radix_base, skip_n = radix_skip}
		_ = stream_num(src, t, &bs, proc "contextless" (st: rawptr, b: u8) -> bool {
			s := (^Base_State)(st)
			if s.skip < s.skip_n { s.skip += 1; return true }
			if b == '_' { return true }
			if !radix_push_digit(s.limbs[:], &s.n, s.base, u64(spell.HEX_NIBBLE[b])) { s.overflow = true; return false }
			return true
		})
		if !bs.overflow {
			if pr.neg && bs.n > 0 && !emit(state, '-') { return }
			_ = emit_limbs_dec(bs.limbs[:bs.n], state, emit)
			return
		}
		Raw_Radix :: struct { inner: rawptr, skip, skip_n: int, started: bool, emit_cb: proc "contextless" (state: rawptr, b: u8) -> bool }
		rr := Raw_Radix{inner = state, skip_n = radix_skip, emit_cb = emit}
		if pr.neg && !emit(state, '-') { return }
		if !emit(state, '0') || !emit(state, radix_pfx) { return }
		_ = stream_num(src, t, &rr, proc "contextless" (st: rawptr, b: u8) -> bool {
			r := (^Raw_Radix)(st)
			if r.skip < r.skip_n { r.skip += 1; return true }
			if b == '_' { return true }
			c := b | 0x20 if b >= 'A' && b <= 'F' else b
			if !r.started { if c == '0' { return true }; r.started = true }
			return r.emit_cb(r.inner, c)
		})
		if !rr.started { _ = emit(state, '0') }
		return
	}

	if pr.pure && !number_is_forced_float(nk) {
		if !pr.non_z { _ = emit(state, '0'); return }
		if pr.neg && !emit(state, '-') { return }
		Int_Emit :: struct { inner: rawptr, started, skip_s: bool, emit_cb: proc "contextless" (state: rawptr, b: u8) -> bool }
		ie := Int_Emit{inner = state, skip_s = pr.has_sign, emit_cb = emit}
		_ = stream_num(src, t, &ie, proc "contextless" (st: rawptr, b: u8) -> bool {
			s := (^Int_Emit)(st)
			if s.skip_s { s.skip_s = false; return true }
			if b == '_' { return true }
			if !s.started { if b == '0' { return true }; s.started = true }
			return s.emit_cb(s.inner, b)
		})
		return
	}
	_ = stream_num(src, t, state, emit)
}
