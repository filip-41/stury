package html

import "base:intrinsics"
import "stury:lib/base/encoding"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Encoding sniffing of section 13.2.3: a byte order mark, else a `meta` in the first 1024 bytes, else the first `meta`
// the tree inserts. Texts read as UTF-8, so another encoding faults unless every byte matches UTF-8.

@(private)
PRESCAN_BYTES :: 1024

// Where a document's characters start past a UTF-8 BOM, its encoding and whether one was named, or a fault.
@(private)
sniff :: proc "contextless" (src: []u8) -> (from: u64, enc: Encoding, found: bool, fault: tape.Error) {
	at: u64
	enc, at, from, found = sniffed(src)
	if found && !reads_as_utf8(src[from:], enc) {
		return 0, enc, found, tape.Fault{at = at, rules = &RULES, kind = .Bad_Char, detail = u8(Detail.Encoding)}
	}
	return
}

// The encoding a BOM or prescan names, where the mark or label starts, and where characters start.
@(private)
sniffed :: proc "contextless" (src: []u8) -> (enc: Encoding, at, from: u64, found: bool) {
	switch {
	case len(src) >= 3 && src[0] == 0xEF && src[1] == 0xBB && src[2] == 0xBF:
		return .Utf_8, 0, 3, true
	case len(src) >= 2 && src[0] == 0xFE && src[1] == 0xFF:
		return .Utf_16be, 0, 2, true
	case len(src) >= 2 && src[0] == 0xFF && src[1] == 0xFE:
		return .Utf_16le, 0, 2, true
	}
	enc, at, found = prescan(src[:min(len(src), PRESCAN_BYTES)])
	return
}

// Returns `.Windows_1252` when HTML5 prescan of the first 1024 bytes of `src` declares a windows-1252 / Latin-1
// encoding (for pre-parse transcoding). Returns `(.Auto, false)` otherwise.
@(require_results)
declared_encoding :: proc "contextless" (src: []u8) -> (enc: encoding.Encoding, ok: bool) {
	if len(src) == 0 {
		return .Auto, false
	}
	henc, _, found := prescan(src[:min(len(src), PRESCAN_BYTES)])
	if found && henc == .Windows_1252 {
		return .Windows_1252, true
	}
	return .Auto, false
}

// A `meta` start tag the tree reads while tentative changes the encoding.
@(private)
meta_changes_encoding :: proc(t: ^Html_Tree, attrs: []Attribute) {
	enc, at, found := meta_encoding(t, attrs)
	if !found {
		return
	}
	t.tentative = false
	t.encoding = meta_named(enc)
	t.enc_at = at
	start := max(t.src_from, t.seen_to)
	if t.encoding == .Windows_1252 {
		bad := t.seen_bad_utf8
		if !bad {
			tmp_tail := t.utf8_tail
			tmp_n := t.utf8_tail_n
			tmp_hi, tmp_esc := t.seen_high, t.seen_esc
			if start < u64(len(t.src)) {
				scan_encoding_bytes(t.src[start:], &tmp_hi, &tmp_esc, &bad, &tmp_tail, &tmp_n)
			}
			if !t.in_pieces && tmp_n > 0 {
				bad = true
			}
		}
		if bad {
			t.misread = true
			t.at = at
		}
		return
	}
	if !encoding_ok_seen(t.encoding, t.seen_high, t.seen_esc, t.seen_bad_utf8) || (start < u64(len(t.src)) && !reads_as_utf8(t.src[start:], t.encoding)) {
		t.misread = true
		t.at = at
	}
}

@(private)
encoding_ok_seen :: proc "contextless" (enc: Encoding, seen_high, seen_esc, seen_bad_utf8: bool) -> bool {
	#partial switch enc {
	case .Utf_8:
		return true
	case .Windows_1252:
		return !seen_bad_utf8
	case .Replacement, .Utf_16be, .Utf_16le:
		return false
	case .Iso_2022_Jp:
		return !seen_high && !seen_esc
	}
	return !seen_high
}

@(private)
scan_encoding_bytes :: proc "contextless" (b: []u8, seen_high, seen_esc, seen_bad_utf8: ^bool, tail: ^[3]u8, tail_n: ^u8) #no_bounds_check {
	if !(seen_high^ && seen_esc^) {
		for c in b {
			if c >= 0x80 {
				seen_high^ = true
			} else if c == 0x0E || c == 0x0F || c == 0x1B {
				seen_esc^ = true
			}
		}
	}
	if seen_bad_utf8^ || len(b) == 0 {
		return
	}
	i := 0
	if tail_n^ > 0 {
		buf: [6]u8
		n := int(tail_n^)
		for k in 0 ..< n {
			buf[k] = tail[k]
		}
		take := min(len(b), 4 - n)
		for k in 0 ..< take {
			buf[n + k] = b[k]
		}
		tot := n + take
		bp := raw_data(buf[:])
		q, step := kernel.utf8_step(bp, bp[tot:])
		switch step {
		case .Ok:
			used := intrinsics.ptr_sub(q, bp)
			tail_n^ = 0
			i = used - n
		case .Truncated:
			for k in 0 ..< tot {
				tail[k] = buf[k]
			}
			tail_n^ = u8(tot)
			return
		case .Ill:
			seen_bad_utf8^ = true
			tail_n^ = 0
			return
		}
	}
	rem := b[i:]
	if len(rem) == 0 || kernel.utf8_valid(rem) {
		return
	}
	p := raw_data(rem)
	end := p[len(rem):]
	for p < end {
		if p[0] < 0x80 {
			p = p[kernel.ascii_prefix(p[:intrinsics.ptr_sub(end, p)]):]
			continue
		}
		q, step := kernel.utf8_step(p, end)
		switch step {
		case .Ok:
			p = q
		case .Truncated:
			left := intrinsics.ptr_sub(end, p)
			for k in 0 ..< left {
				tail[k] = p[k]
			}
			tail_n^ = u8(left)
			return
		case .Ill:
			seen_bad_utf8^ = true
			return
		}
	}
}

@(private)
meta_encoding :: proc(t: ^Html_Tree, attrs: []Attribute) -> (enc: Encoding, at: u64, found: bool) {
	label_at :: proc(a: ^Attribute, i: u64) -> u64 {
		return a.value.lo + i if a.value.flags & ~{.Missing, .Owned} == {} else a.value.lo
	}
	if a := attribute_of(t, attrs, "charset"); a != nil {
		v := transmute([]u8)decoded(t, a.value, 0)
		if e, i, ok := encoding_of(v, 0, len(v)); ok {
			return e, label_at(a, i), true
		}
	}
	if _, pragma := attr_value_is(t, attrs, "http-equiv", "content-type"); pragma {
		if a := attribute_of(t, attrs, "content"); a != nil {
			v := transmute([]u8)decoded(t, a.value, 0)
			if e, i, ok := content_charset(v, 0, len(v)); ok {
				return e, label_at(a, i), true
			}
		}
	}
	return
}

@(private)
meta_named :: proc "contextless" (enc: Encoding) -> Encoding {
	#partial switch enc {
	case .Utf_16be, .Utf_16le:
		return .Utf_8
	case .X_User_Defined:
		return .Windows_1252
	}
	return enc
}

@(private)
reads_as_utf8 :: proc "contextless" (src: []u8, enc: Encoding) -> bool {
	#partial switch enc {
	case .Utf_8:
		return true
	case .Windows_1252:
		return kernel.utf8_valid(src)
	case .Replacement, .Utf_16be, .Utf_16le:
		return false
	case .Iso_2022_Jp:
		for b in src {
			if b >= 0x80 || b == 0x0E || b == 0x0F || b == 0x1B {
				return false
			}
		}
		return true
	}
	for b in src {
		if b >= 0x80 {
			return false
		}
	}
	return true
}

@(private)
prescan :: proc "contextless" (b: []u8) -> (enc: Encoding, at: u64, found: bool) {
	n := len(b)
	for i := 0; i < n; i += 1 {
		if b[i] != '<' {
			continue
		}
		switch {
		case i + 4 <= n && string(b[i:][:4]) == "<!--":
			j := i + 2
			for j + 2 < n && !(b[j] == '-' && b[j + 1] == '-' && b[j + 2] == '>') {
				j += 1
			}
			if j + 2 >= n {
				return
			}
			i = j + 2
		case i + 5 < n && fold_equal(raw_data(b)[i:], transmute([]u8)string("<meta")) && (is_space(b[i + 5]) || b[i + 5] == '/'):
			i += 5
			e, a, ok, ended := meta(b, &i)
			if ended {
				return
			}
			if ok {
				return e, a, true
			}
		case i + 1 < n && (is_alpha(b[i + 1]) || b[i + 1] == '/' && i + 2 < n && is_alpha(b[i + 2])):
			for i < n && !is_space(b[i]) && b[i] != '>' {
				i += 1
			}
			for {
				_, more, ended := get_attribute(b, &i)
				if ended {
					return
				}
				if !more {
					break
				}
			}
		case i + 1 < n && (b[i + 1] == '!' || b[i + 1] == '/' || b[i + 1] == '?'):
			i += 1
			for i < n && b[i] != '>' {
				i += 1
			}
			if i >= n {
				return
			}
		}
	}
	return
}

@(private)
Prescan_Attribute :: struct {
	name_lo, name_hi, value_lo, value_hi: int,
}

@(private)
meta :: proc "contextless" (b: []u8, i: ^int) -> (enc: Encoding, at: u64, ok, ended: bool) {
	Pragma :: enum u8 {
		Unknown,
		Needed,
		Not_Needed,
	}
	Seen :: enum u8 {
		Http_Equiv,
		Content,
		Charset,
	}
	seen: bit_set[Seen; u8]
	got_pragma := false
	need := Pragma.Unknown
	charset_set, charset_ok := false, false
	for {
		attr, more, out := get_attribute(b, i)
		if out {
			return {}, 0, false, true
		}
		if !more {
			break
		}
		name := b[attr.name_lo:attr.name_hi]
		value := b[attr.value_lo:attr.value_hi]
		switch {
		case ascii_fold_equal(string(name), "http-equiv"):
			if .Http_Equiv not_in seen {
				seen += {.Http_Equiv}
				got_pragma ||= ascii_fold_equal(string(value), "content-type")
			}
		case ascii_fold_equal(string(name), "content"):
			if .Content not_in seen {
				seen += {.Content}
				if !charset_set {
					if e, a, found := content_charset(b, attr.value_lo, attr.value_hi); found {
						enc, at = e, a
						charset_set, charset_ok = true, true
						need = .Needed
					}
				}
			}
		case ascii_fold_equal(string(name), "charset"):
			if .Charset not_in seen {
				seen += {.Charset}
				e, a, found := encoding_of(b, attr.value_lo, attr.value_hi)
				enc, at = e, a
				charset_set, charset_ok = true, found
				need = .Not_Needed
			}
		}
	}
	if need == .Unknown || need == .Needed && !got_pragma || !charset_ok {
		return {}, 0, false, false
	}
	return meta_named(enc), at, true, false
}

@(private)
ascii_fold_equal :: #force_inline proc "contextless" (a, b: string) -> bool {
	return spell.ascii_eq_fold(a, b)
}

@(private)
get_attribute :: proc "contextless" (b: []u8, i: ^int) -> (attr: Prescan_Attribute, ok, ended: bool) {
	n := len(b)
	p := i^
	defer i^ = p
	for p < n && (is_space(b[p]) || b[p] == '/') {
		p += 1
	}
	if p >= n {
		return {}, false, true
	}
	if b[p] == '>' {
		return {}, false, false
	}
	attr.name_lo = p
	for {
		if p >= n {
			return {}, false, true
		}
		c := b[p]
		if c == '=' && p > attr.name_lo {
			attr.name_hi = p
			p += 1
			break
		}
		if is_space(c) {
			attr.name_hi = p
			for p < n && is_space(b[p]) {
				p += 1
			}
			if p >= n {
				return {}, false, true
			}
			if b[p] != '=' {
				attr.value_lo, attr.value_hi = p, p
				return attr, true, false
			}
			p += 1
			break
		}
		if c == '/' || c == '>' {
			attr.name_hi = p
			attr.value_lo, attr.value_hi = p, p
			return attr, true, false
		}
		p += 1
	}
	for p < n && is_space(b[p]) {
		p += 1
	}
	if p >= n {
		return {}, false, true
	}
	switch q := b[p]; q {
	case '"', '\'':
		p += 1
		attr.value_lo = p
		for p < n && b[p] != q {
			p += 1
		}
		if p >= n {
			return {}, false, true
		}
		attr.value_hi = p
		p += 1
		return attr, true, false
	case '>':
		attr.value_lo, attr.value_hi = p, p
		return attr, true, false
	}
	attr.value_lo = p
	for p < n && !is_space(b[p]) && b[p] != '>' {
		p += 1
	}
	if p >= n {
		return {}, false, true
	}
	attr.value_hi = p
	return attr, true, false
}

@(private)
content_charset :: proc "contextless" (b: []u8, lo, hi: int) -> (enc: Encoding, at: u64, ok: bool) {
	p := lo
	for {
		for p + 7 <= hi && !fold_equal(raw_data(b)[p:], transmute([]u8)string("charset")) {
			p += 1
		}
		if p + 7 > hi {
			return
		}
		p += 7
		for p < hi && is_space(b[p]) {
			p += 1
		}
		if p < hi && b[p] == '=' {
			break
		}
	}
	p += 1
	for p < hi && is_space(b[p]) {
		p += 1
	}
	if p >= hi {
		return
	}
	if q := b[p]; q == '"' || q == '\'' {
		for e := p + 1; e < hi; e += 1 {
			if b[e] == q {
				return encoding_of(b, p + 1, e)
			}
		}
		return
	}
	e := p
	for e < hi && !is_space(b[e]) && b[e] != ';' {
		e += 1
	}
	return encoding_of(b, p, e)
}

@(private)
encoding_of :: proc "contextless" (b: []u8, lo, hi: int) -> (enc: Encoding, at: u64, ok: bool) {
	lo, hi := lo, hi
	for lo < hi && is_space(b[lo]) {
		lo += 1
	}
	for hi > lo && is_space(b[hi - 1]) {
		hi -= 1
	}
	label := b[lo:hi]
	l, r := 0, len(ENCODING_LABELS)
	for l < r {
		m := (l + r) / 2
		c := compare_label(label, ENCODING_LABELS[m].label)
		if c == 0 {
			return ENCODING_LABELS[m].encoding, u64(lo), true
		}
		if c < 0 {
			r = m
		} else {
			l = m + 1
		}
	}
	return {}, u64(lo), false
}

@(private)
compare_label :: proc "contextless" (s: []u8, label: string) -> int {
	for i in 0 ..< min(len(s), len(label)) {
		c := s[i] | 0x20 if 'A' <= s[i] && s[i] <= 'Z' else s[i]
		if c != label[i] {
			return -1 if c < label[i] else 1
		}
	}
	return len(s) - len(label)
}

@(private)
is_space :: #force_inline proc "contextless" (c: u8) -> bool {
	return CLASS[c] & C_WS != 0
}

@(private)
is_alpha :: #force_inline proc "contextless" (c: u8) -> bool {
	return CLASS[c] & C_ALPHA != 0
}
