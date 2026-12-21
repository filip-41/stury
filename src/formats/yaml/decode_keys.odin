package yaml

import "core:math"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Canonical key spelling for non-string YAML keys, streaming decode-free key comparison/hashing, and arbitrary-width
// radix/decimal canonicalization.

@(private = "file")
num_text_in :: #force_inline proc "contextless" (src: []u8, t: tape.Node, stack: []u8) -> ([]u8, bool) #no_bounds_check {
	if !scalar_needs_decode(t) { return src[t.lo:][:t.n], true }
	ds, ok := decode_number_scalar_bytes(src[t.lo:][:t.n], t.spelling, stack)
	return transmute([]u8)ds, ok
}

@(private = "file")
needs_wide_norm :: #force_inline proc "contextless" (text: []u8) -> bool #no_bounds_check {
	if has_underscore(text) { return true }
	if len(text) == 0 { return false }
	i := int(text[0] == '+' || text[0] == '-')
	if text[0] == '+' { return true }
	if i >= len(text) { return false }
	return text[i] == '.' || (text[i] == '0' && i + 1 < len(text) && text[i + 1] >= '0' && text[i + 1] <= '9')
}

@(private = "file")
canonical_text_num :: proc "contextless" (text: []u8, nk: Number_Spelling, spelling: u16, buf: []u8, is_wide: bool) -> (string, bool) #no_bounds_check {
	if !number_is_forced_float(nk) {
		if digits, base, neg, is_radix := radix_parts(text, nk, spelling); is_radix {
			return radix_decimal_to(digits, base, neg, buf)
		}
	}
	if dec, ok_i, is_i := exact_int_text_to(text, buf); is_i { return dec, ok_i }
	if !is_wide { return "", false }
	if needs_wide_norm(text) {
		return wide_float_text_to(text, buf)
	}
	return copy_literal(string(text), buf)
}

@(private = "file", cold)
canonical_number_big :: #force_no_inline proc "contextless" (src: []u8, t: tape.Node, nk: Number_Spelling, buf: []u8, is_wide: bool) -> (string, bool) #no_bounds_check {
	big: [4300]u8 = ---
	text, dok := num_text_in(src, t, big[:])
	if !dok { return "", false }
	return canonical_text_num(text, nk, t.spelling, buf, is_wide)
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
				if s, ok := canonical_text_num(text, nk, t.spelling, buf, false); ok { return s, true }
			}
		}
		f := transmute(f64)n.bits
		if math.is_nan(f) || math.is_inf(f, 0) { return copy_literal(yaml_nonfinite_text(f), buf) }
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
		return canonical_text_num(text, nk, t.spelling, buf, true)
	}
	return "", false
}

@(private = "file")
wide_float_text_to :: proc "contextless" (text, buf: []u8) -> (string, bool) #no_bounds_check {
	o := Decoded{buf = buf}
	i := 0
	if i < len(text) && (text[i] == '-' || text[i] == '+') {
		if text[i] == '-' && !decoded_emit(&o, '-') { return "", false }
		i += 1
	}
	int_start := o.n
	seen_zero := false
	for i < len(text) && (text[i] == '0' || text[i] == '_') {
		if text[i] == '0' { seen_zero = true }
		i += 1
	}
	for i < len(text) && ((text[i] >= '0' && text[i] <= '9') || text[i] == '_') {
		if text[i] != '_' && !decoded_emit(&o, text[i]) { return "", false }
		i += 1
	}
	if o.n == int_start && (seen_zero || (i < len(text) && text[i] == '.')) {
		if !decoded_emit(&o, '0') { return "", false }
	}
	if i < len(text) && text[i] == '.' {
		if !decoded_emit(&o, '.') { return "", false }
		i += 1
		frac_start := o.n
		for i < len(text) && ((text[i] >= '0' && text[i] <= '9') || text[i] == '_') {
			if text[i] != '_' && !decoded_emit(&o, text[i]) { return "", false }
			i += 1
		}
		if o.n == frac_start && !decoded_emit(&o, '0') { return "", false }
	}
	for i < len(text) {
		if text[i] != '_' && !decoded_emit(&o, text[i]) { return "", false }
		i += 1
	}
	return string(buf[:o.n]), o.n > 0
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
RADIX_LIMBS :: 2600

@(private = "file")
radix_decimal_to :: proc "contextless" (digits: []u8, base: u64, neg: bool, buf: []u8) -> (string, bool) #no_bounds_check {
	limbs: [2600]u32 = ---
	d := spell.Dec_Limbs{limbs = limbs[:]}
	for b in digits {
		if b == '_' { continue }
		if !spell.dec_limbs_mul_add(&d, base, u64(spell.HEX_NIBBLE[b])) { return "", false }
	}
	return spell.dec_limbs_text(&d, buf, neg)
}

@(private)
key_hash :: proc "contextless" (src: []u8, t: tape.Token, seed: u64 = 0) -> u32 #no_bounds_check {
	if !tape.text_decodes(t) { return tape.text_hash(src[t.lo:][:t.n], seed) }
	if t.kind != .Bytes && (t.kind != .String || t.n <= 256) && (t.kind != .Plain || t.n <= 256) && (t.kind != .Number || t.n <= 400) {
		stack: [512]u8 = ---
		if s, ok := text_decoded(src, t, stack[:], nil); ok { return tape.text_hash(transmute([]u8)s, seed) }
	}
	if t.kind != .Number {
		return tape.stream_key_hash(src, t, scalar_reader_token, scalar_reader_next, seed)
	}
	x := tape.text_hasher(seed)
	stream_canonical_number(src, t, &x, proc "contextless" (state: rawptr, b: u8) -> bool {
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
	if t.kind != .Number && o.kind != .Number {
		return tape.stream_same_text(src, t, other, o, scalar_reader_token, scalar_reader_next)
	}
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
	#partial switch t.kind {
	case .Bytes:
		_ = stream_binary_bytes(src[t.lo:][:t.n], t.spelling, state, emit)
	case .String, .Plain:
		_ = stream_scalar_bytes(src[t.lo:][:t.n], t.spelling, state, emit)
	case .Number:
		stream_canonical_number(src, t, state, emit)
	case .Null, .False, .True:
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
		Base_State :: struct { d: spell.Dec_Limbs, skip, skip_n: int, base: u64, overflow: bool }
		limbs: [RADIX_LIMBS]u32 = ---
		bs := Base_State{d = {limbs = limbs[:]}, base = radix_base, skip_n = radix_skip}
		_ = stream_num(src, t, &bs, proc "contextless" (st: rawptr, b: u8) -> bool {
			s := (^Base_State)(st)
			if s.skip < s.skip_n { s.skip += 1; return true }
			if b == '_' { return true }
			if !spell.dec_limbs_mul_add(&s.d, s.base, u64(spell.HEX_NIBBLE[b])) { s.overflow = true; return false }
			return true
		})
		if !bs.overflow {
			if pr.neg && bs.d.n > 0 && !emit(state, '-') { return }
			_ = spell.dec_limbs_emit(bs.d.limbs[:bs.d.n], state, emit)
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
	Wide_Emit :: struct {
		inner:     rawptr,
		emit_cb:   proc "contextless" (state: rawptr, b: u8) -> bool,
		phase:     u8, // 0 sign/lead-zero, 1 int-digits, 2 frac-digits, 3 exp
		seen_zero: bool,
		wrote_int: bool,
		wrote_fr:  bool,
	}
	we := Wide_Emit{inner = state, emit_cb = emit}
	_ = stream_num(src, t, &we, proc "contextless" (st: rawptr, b: u8) -> bool {
		w := (^Wide_Emit)(st)
		if b == '_' { return true }
		if w.phase == 0 {
			if b == '+' { return true }
			if b == '-' { w.phase = 0; return w.emit_cb(w.inner, '-') }
			if b == '0' { w.seen_zero = true; return true }
			if b == '.' {
				w.phase = 2
				return w.emit_cb(w.inner, '0') && w.emit_cb(w.inner, '.')
			}
			w.phase = 1
			if b >= '0' && b <= '9' { w.wrote_int = true; return w.emit_cb(w.inner, b) }
			if w.seen_zero && !w.emit_cb(w.inner, '0') { return false }
			w.phase = 3
			return w.emit_cb(w.inner, b)
		}
		if w.phase == 1 {
			if b == '.' { w.phase = 2; return w.emit_cb(w.inner, '.') }
			if b < '0' || b > '9' { w.phase = 3 }
			return w.emit_cb(w.inner, b)
		}
		if w.phase == 2 {
			if b >= '0' && b <= '9' { w.wrote_fr = true; return w.emit_cb(w.inner, b) }
			if !w.wrote_fr && !w.emit_cb(w.inner, '0') { return false }
			w.phase = 3
			return w.emit_cb(w.inner, b)
		}
		return w.emit_cb(w.inner, b)
	})
	if we.phase == 2 && !we.wrote_fr { _ = emit(state, '0') }
	if we.phase == 0 && we.seen_zero { _ = emit(state, '0') }
}
