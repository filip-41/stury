package rules

import "core:unicode/utf8"
import "stury:lib/base/spell"

@(private = "file") MAX_LABEL :: 63
@(private = "file") MAX_NAME  :: 253

// RFC 5322 §3.2.3 ASCII `atext` bytes allowed in dot-atom email local parts.
@(private = "file", rodata)
ATEXT := [256]bool {
	'0' ..= '9' = true,
	'A' ..= 'Z' = true,
	'a' ..= 'z' = true,
	'!' = true, '#' = true, '$' = true, '%' = true, '&' = true, '\'' = true,
	'*' = true, '+' = true, '-' = true, '/' = true, '=' = true, '?' = true,
	'^' = true, '_' = true, '`' = true, '{' = true, '|' = true, '}' = true, '~' = true,
}

// RFC 5321 / 6531 mailbox validator (`email` and `idn-email`).
@(private, require_results)
mailbox_valid :: proc "contextless" (s: string, idn: bool) -> bool {
	// RFC 5321 §4.5.3.1.3: max forward-path is 256 octets including `<` and `>`, so max mailbox is 254.
	if len(s) == 0 || len(s) > 254 { return false }
	if idn && !utf8.valid_string(s) { return false }
	local_end := 0
	if s[0] == '"' {
		i := 1
		for ; i < len(s) && s[i] != '"'; i += 1 {
			if s[i] == '\\' {
				// RFC 5321 §4.1.2 / RFC 6531 §3.3: `quoted-pairSMTP` is ASCII `0x20..=0x7E`.
				i += 1
				if i >= len(s) || s[i] < 0x20 || s[i] >= 0x7F { return false }
			} else if !(s[i] >= 0x20 && s[i] < 0x7F || idn && s[i] >= 0x80) {
				return false
			}
		}
		local_end = i + 1
	} else {
		prev_dot := true
		i := 0
		for ; i < len(s) && s[i] != '@'; i += 1 {
			c := s[i]
			atext := ATEXT[c] || idn && c >= 0x80
			if c == '.' && prev_dot || !atext && c != '.' { return false }
			prev_dot = c == '.'
		}
		if prev_dot { return false }
		local_end = i
	}
	if local_end > 64 || local_end >= len(s) || s[local_end] != '@' { return false }
	domain := s[local_end + 1:]
	if len(domain) >= 2 && domain[0] == '[' && domain[len(domain) - 1] == ']' {
		lit := domain[1:len(domain) - 1]
		is_ipv6 := len(lit) > 5 && (lit[0] | 0x20) == 'i' && (lit[1] | 0x20) == 'p' && (lit[2] | 0x20) == 'v' && lit[3] == '6' && lit[4] == ':'
		if _, ok4 := spell.parse_ip4(lit); ok4 { return true }
		if is_ipv6 {
			_, ok6 := spell.parse_ip6(lit[5:])
			return ok6
		}
		return false
	}
	return domain_valid(domain, idn)
}

// Fast byte-level validator for pure-ASCII non-`xn--` hostnames (no rune decoding or `[63]rune` buffer).
// Returns `(valid, handled)`; when `handled == false`, caller falls back to full IDNA/Punycode `domain_pass`.
@(private = "file", require_results)
domain_ascii_fast :: proc "contextless" (s: string, idn: bool) -> (valid, handled: bool) {
	n := len(s)
	if n == 0 { return false, true }
	if n > MAX_NAME { return false, !idn }
	start := 0
	for i := 0; i <= n; i += 1 {
		c := s[i] if i < n else u8('.')
		if c == '.' {
			llen := i - start
			if llen == 0 || llen > MAX_LABEL || s[start] == '-' || s[i - 1] == '-' {
				return false, true
			}
			if llen >= 4 && s[start + 2] == '-' && s[start + 3] == '-' {
				if (s[start] | 0x20) == 'x' && (s[start + 1] | 0x20) == 'n' {
					return false, false
				}
				if idn { return false, true }
			}
			start = i + 1
			continue
		}
		if c >= 0x80 { return false, !idn }
		lc := c | 0x20
		if !(lc >= 'a' && lc <= 'z' || c >= '0' && c <= '9' || c == '-') {
			return false, true
		}
	}
	return true, true
}

// RFC 1034 / 5890 / 5893 hostname validator. Per RFC 5893, if any label contains an RTL character,
// the Bidi Rule must hold on every label in the domain (including earlier ASCII labels), requiring a second pass.
@(private, require_results)
domain_valid :: proc "contextless" (s: string, idn: bool) -> bool {
	if valid, handled := domain_ascii_fast(s, idn); handled { return valid }
	ok, rtl := domain_pass(s, idn, false)
	if ok && rtl { ok, _ = domain_pass(s, idn, true) }
	return ok
}

@(private = "file", require_results)
domain_pass :: proc "contextless" (s: string, idn, bidi: bool) -> (ok, rtl: bool) {
	judge :: proc "contextless" (cps: []rune, idn, bidi: bool, total: ^int, rtl: ^bool) -> bool {
		length, label_rtl, label_ok := label_valid(cps, idn, bidi)
		total^ += length + 1
		rtl^ ||= label_rtl
		return label_ok && total^ <= MAX_NAME
	}
	label: [MAX_LABEL]rune = ---
	// Start at -1 so adding `length + 1` per label gives the exact dot-joined wire length.
	n, total := 0, -1
	for r in s {
		out: [MAX_MAPPED]rune = ---
		count := 1
		if idn {
			mapped_ok: bool
			if count, mapped_ok = map_code_point(r, &out); !mapped_ok { return false, false }
		} else if r < 0x80 {
			out[0] = r + 32 if r >= 'A' && r <= 'Z' else r
		} else {
			return false, false
		}
		for m in out[:count] {
			if m == '.' {
				judge(label[:n], idn, bidi, &total, &rtl) or_return
				n = 0
			} else if n == len(label) {
				return false, false
			} else {
				label[n], n = m, n + 1
			}
		}
	}
	return judge(label[:n], idn, bidi, &total, &rtl), rtl
}

// Validates one mapped label. `xn--` Punycode A-labels are validated even when `idn == false`,
// while non-`xn--` `??--` R-LDH rejection (RFC 5891 §4.2.3.1) applies only when `idn == true`.
@(private = "file", require_results)
label_valid :: proc "contextless" (cps: []rune, idn, bidi: bool) -> (length: int, rtl, ok: bool) {
	if len(cps) == 0 { return }
	plain := true
	for c in cps { plain &&= c < 0x80 }
	if plain {
		for c in cps { if !(c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '-') { return } }
		if length = len(cps); length > MAX_LABEL { return }
		if length >= 4 && cps[0] == 'x' && cps[1] == 'n' && cps[2] == '-' && cps[3] == '-' {
			u: [MAX_LABEL]rune = ---
			body: [MAX_LABEL - 4]u8 = ---
			for c, i in cps[4:] { body[i] = u8(c) }
			decoded, decoded_ok := punycode_decode(string(body[:length - 4]), u[:])
			if !decoded_ok || decoded >= 4 && u[2] == '-' && u[3] == '-' { return }
			unicode_label := u[:decoded]
			some_unicode := false
			for c in unicode_label { some_unicode ||= c >= 0x80 }
			encoded: [MAX_LABEL - 4]u8 = ---
			again, again_ok := punycode_encode(unicode_label, encoded[:])
			if !some_unicode || !again_ok || string(encoded[:again]) != string(body[:length - 4]) { return }
			rtl, ok = ulabel_valid(unicode_label, bidi)
			return
		}
		if cps[0] == '-' || cps[length - 1] == '-' { return }
		if idn && length >= 4 && cps[2] == '-' && cps[3] == '-' { return }
		if bidi && !bidi_valid(cps) { return }
		return length, false, true
	}
	encoded: [MAX_LABEL - 4]u8 = ---
	count, encoded_ok := punycode_encode(cps, encoded[:])
	if !encoded_ok || len(cps) >= 4 && cps[2] == '-' && cps[3] == '-' { return }
	length = 4 + count
	rtl, ok = ulabel_valid(cps, bidi)
	return
}

@(private = "file", require_results)
adapt :: proc "contextless" (delta, points: int, first: bool) -> (bias: int) {
	d := delta / 700 if first else delta / 2
	d += d / points
	k := 0
	for ; d > 35 * 26 / 2; k += 36 { d /= 35 }
	return k + 36 * d / (d + 38)
}

@(private = "file", require_results)
punycode_threshold :: proc "contextless" (k, bias: int) -> int {
	return 1 if k <= bias else (26 if k >= bias + 26 else k - bias)
}

// RFC 3492 §6.2 Punycode decoder.
@(private = "file", require_results)
punycode_decode :: proc "contextless" (body: string, out: []rune) -> (n: int, ok: bool) {
	basic := -1
	for k := len(body) - 1; k >= 0; k -= 1 {
		if body[k] == '-' { basic = k; break }
	}
	for c in transmute([]u8)body[:max(basic, 0)] {
		if c >= 0x80 || n == len(out) { return }
		out[n], n = rune(c), n + 1
	}
	i, code, bias := 0, 128, 72
	for at := basic + 1; at < len(body); {
		before, w := i, 1
		for k := 36; ; k += 36 {
			if at >= len(body) { return }
			c, digit := body[at], 0
			switch {
			case c >= 'a' && c <= 'z': digit = int(c - 'a')
			case c >= 'A' && c <= 'Z': digit = int(c - 'A')
			case c >= '0' && c <= '9': digit = int(c - '0') + 26
			case: return
			}
			at += 1
			// Exceeds the maximum valid 63-byte label delta (~7.1e7) while keeping `code + i/(n+1)` within `i32` on wasm32.
			LIMIT :: 1 << 30
			if digit > (LIMIT - i) / w { return }
			i += digit * w
			t := punycode_threshold(k, bias)
			if digit < t { break }
			if w > LIMIT / (36 - t) { return }
			w *= 36 - t
		}
		bias = adapt(i - before, n + 1, before == 0)
		code += i / (n + 1)
		i %= n + 1
		if code > 0x10FFFF || (code >= 0xD800 && code <= 0xDFFF) || n == len(out) { return }
		copy(out[i + 1:n + 1], out[i:n])
		out[i] = rune(code)
		i, n = i + 1, n + 1
	}
	return n, true
}

// RFC 3492 §6.3 Punycode encoder.
@(private = "file", require_results)
punycode_encode :: proc "contextless" (cps: []rune, out: []u8) -> (n: int, ok: bool) {
	put :: proc "contextless" (out: []u8, n: ^int, c: u8) -> bool {
		if n^ == len(out) { return false }
		out[n^] = c; n^ += 1; return true
	}
	digit :: proc "contextless" (d: int) -> u8 { return u8('a' + d) if d < 26 else u8('0' + d - 26) }
	basic := 0
	for c in cps { if c < 0x80 { put(out, &n, u8(c)) or_return; basic += 1 } }
	if basic > 0 { put(out, &n, '-') or_return }
	code, delta, bias, done := 128, 0, 72, basic
	for done < len(cps) {
		next := max(int)
		for c in cps { if int(c) >= code { next = min(next, int(c)) } }
		delta += (next - code) * (done + 1)
		code = next
		for c in cps {
			if int(c) < code {
				delta += 1
			} else if int(c) == code {
				q := delta
				for k := 36; ; k += 36 {
					t := punycode_threshold(k, bias)
					if q < t { break }
					put(out, &n, digit(t + (q - t) % (36 - t))) or_return
					q = (q - t) / (36 - t)
				}
				put(out, &n, digit(q)) or_return
				bias, delta, done = adapt(delta, done + 1, done == basic), 0, done + 1
			}
		}
		delta, code = delta + 1, code + 1
	}
	return n, true
}
