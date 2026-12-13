package sheet

import "base:runtime"
import "core:unicode/utf8"
import "stury:lib/base/kernel"
import "stury:lib/core/tape"

// XML byte validation (SIMD ASCII fast path), entity decoding/validation, zero-copy text
// accumulation, well-formedness checking, and XML character escaping.

// Scans `b` for illegal XML 1.0 control bytes (< 0x20 except tab/LF/CR) and U+FFFE/U+FFFF.
// Returns `(bad_pos, has_high)` where `bad_pos >= 0` is the first illegal byte offset, or `-1` if valid.
@(private = "file")
xml_scan_ctrl_and_high :: #force_inline proc "contextless" (b: []u8) -> (bad_pos: int, has_high: bool) #no_bounds_check {
	n := len(b)
	i := 0
	when !kernel.NO_SIMD {
		p := raw_data(b)
		for i + 16 <= n {
			if kernel.all_zero(kernel.control_or_high(kernel.load16(p[i:]), false)) {
				i += 16
				continue
			}
			end := i + 16
			for j := i; j < end; j += 1 {
				c := b[j]
				if c < 0x20 {
					if c != '\t' && c != '\n' && c != '\r' { return j, has_high }
				} else if c >= 0x80 {
					has_high = true
					if c == 0xEF && j + 2 < n && b[j + 1] == 0xBF && (b[j + 2] == 0xBE || b[j + 2] == 0xBF) {
						return j, has_high
					}
				}
			}
			i = end
		}
	}
	for ; i < n; i += 1 {
		c := b[i]
		if c < 0x20 {
			if c != '\t' && c != '\n' && c != '\r' { return i, has_high }
		} else if c >= 0x80 {
			has_high = true
			if c == 0xEF && i + 2 < n && b[i + 1] == 0xBF && (b[i + 2] == 0xBE || b[i + 2] == 0xBF) {
				return i, has_high
			}
		}
	}
	return -1, has_high
}

@(private, require_results)
xml_validate_bytes :: proc(body: []u8, bom: int, lax_utf8: bool) -> (tolerated: bool, err: tape.Error) {
	bad_pos, has_high := xml_scan_ctrl_and_high(body)
	if bad_pos >= 0 {
		return false, fault_at(u64(bom + bad_pos), .Bad_Xml)
	}
	if has_high && !utf8.valid_string(string(body)) {
		if !lax_utf8 {
			return false, fault_at(u64(bom), .Invalid_Utf8)
		}
		tolerated = true
	}
	return tolerated, nil
}

@(private)
has_cr :: #force_inline proc "contextless" (s: string) -> bool {
	for c in transmute([]u8)s {
		if c == '\r' {
			return true
		}
	}
	return false
}

// Appends a text token into a zero-copy fast slot (`raw`) or spills into `buf` on multi-chunk/escaped text.
@(private, require_results)
text_accum_push :: proc(
	raw: ^string,
	has_raw: ^bool,
	buf: ^[dynamic]u8,
	tok: Xml_Token,
	mem_limit: u64,
) -> tape.Error {
	if len(tok.text) == 0 {
		return nil
	}
	if !has_raw^ && len(buf) == 0 && (tok.is_cdata || !tok.has_amp) && !tok.has_cr {
		if u64(len(tok.text)) > mem_limit {
			return tape.Exceeded{at = 0, kind = .Memory}
		}
		raw^ = tok.text
		has_raw^ = true
		return nil
	}
	if has_raw^ {
		if u64(len(raw^)) + u64(len(tok.text)) > mem_limit {
			return tape.Exceeded{at = 0, kind = .Memory}
		}
		append(buf, ..transmute([]u8)raw^) or_return
		raw^ = ""
		has_raw^ = false
	}
	if u64(len(buf)) + u64(len(tok.text)) > mem_limit {
		return tape.Exceeded{at = 0, kind = .Memory}
	}
	return xml_unescape_append(buf, tok.text, tok.is_cdata, tok.has_amp)
}

// Appends decoded XML text (expanding standard & numeric character references and normalizing CR/CRLF -> LF).
@(private, require_results)
xml_unescape_append :: proc(dst: ^[dynamic]u8, raw: string, is_cdata: bool, has_amp: bool) -> tape.Error {
	if len(raw) == 0 {
		return nil
	}
	b := transmute([]u8)raw
	if is_cdata || !has_amp {
		if !has_cr(raw) {
			if _, aerr := append(dst, ..b); aerr != nil {
				return aerr
			}
			return nil
		}
		i := 0
		for i < len(b) {
			start := i
			for i < len(b) && b[i] != '\r' {
				i += 1
			}
			if i > start {
				if _, aerr := append(dst, ..b[start:i]); aerr != nil {
					return aerr
				}
			}
			if i < len(b) {
				if i + 1 < len(b) && b[i + 1] == '\n' {
					i += 2
				} else {
					i += 1
				}
				if _, aerr := append(dst, '\n'); aerr != nil {
					return aerr
				}
			}
		}
		return nil
	}

	i := 0
	for i < len(b) {
		c := b[i]
		if c == '\r' {
			if i + 1 < len(b) && b[i + 1] == '\n' {
				i += 1
			}
			if _, aerr := append(dst, '\n'); aerr != nil {
				return aerr
			}
			i += 1
			continue
		}
		if c != '&' {
			start := i
			for i < len(b) && b[i] != '&' && b[i] != '\r' {
				i += 1
			}
			if _, aerr := append(dst, ..b[start:i]); aerr != nil {
				return aerr
			}
			continue
		}

		semi := -1
		lim := min(len(b), i + 16)
		for j in i + 1 ..< lim {
			if b[j] == ';' {
				semi = j
				break
			}
		}
		if semi < 0 {
			return fault_at(u64(i), .Bad_Xml)
		}
		ent := string(b[i + 1:semi])
		switch ent {
		case "amp":
			if _, aerr := append(dst, '&'); aerr != nil { return aerr }
		case "lt":
			if _, aerr := append(dst, '<'); aerr != nil { return aerr }
		case "gt":
			if _, aerr := append(dst, '>'); aerr != nil { return aerr }
		case "quot":
			if _, aerr := append(dst, '"'); aerr != nil { return aerr }
		case "apos":
			if _, aerr := append(dst, '\''); aerr != nil { return aerr }
		case:
			if len(ent) < 2 || ent[0] != '#' {
				return fault_at(u64(i), .Bad_Xml)
			}
			cp, cp_ok := parse_xml_char_ref(ent[1:])
			if !cp_ok {
				return fault_at(u64(i), .Bad_Xml)
			}
			enc, enc_n := utf8.encode_rune(cp)
			if _, aerr := append(dst, ..enc[:enc_n]); aerr != nil {
				return aerr
			}
		}
		i = semi + 1
	}
	return nil
}

@(private, require_results)
xml_validate_entities :: proc "contextless" (raw: string, base_pos: int) -> tape.Error {
	b := transmute([]u8)raw
	i := 0
	for i < len(b) {
		if b[i] != '&' {
			i += 1
			continue
		}
		semi := -1
		lim := min(len(b), i + 16)
		for j in i + 1 ..< lim {
			if b[j] == ';' {
				semi = j
				break
			}
		}
		if semi < 0 {
			return fault_at(u64(base_pos + i), .Bad_Xml)
		}
		ent := string(b[i + 1:semi])
		switch ent {
		case "amp", "lt", "gt", "quot", "apos":
		case:
			if len(ent) < 2 || ent[0] != '#' {
				return fault_at(u64(base_pos + i), .Bad_Xml)
			}
			if _, ok := parse_xml_char_ref(ent[1:]); !ok {
				return fault_at(u64(base_pos + i), .Bad_Xml)
			}
		}
		i = semi + 1
	}
	return nil
}

@(private = "file")
parse_xml_char_ref :: proc "contextless" (body: string) -> (r: rune, ok: bool) {
	if len(body) == 0 {
		return 0, false
	}
	v := u32(0)
	// XML 1.0 §4.1 requires lowercase `x` in hex character references (`&#x...;`).
	if body[0] == 'x' {
		if len(body) < 2 {
			return 0, false
		}
		for c in transmute([]u8)body[1:] {
			d: u32
			switch {
			case c >= '0' && c <= '9': d = u32(c - '0')
			case c >= 'a' && c <= 'f': d = u32(c - 'a' + 10)
			case c >= 'A' && c <= 'F': d = u32(c - 'A' + 10)
			case: return 0, false
			}
			if v > 0x10FFFF {
				return 0, false
			}
			v = v * 16 + d
		}
	} else {
		for c in transmute([]u8)body {
			if c < '0' || c > '9' {
				return 0, false
			}
			if v > 0x10FFFF {
				return 0, false
			}
			v = v * 10 + u32(c - '0')
		}
	}
	// XML 1.0 valid Char production: #x9 | #xA | #xD | [#x20-#xD7FF] | [#xE000-#xFFFD] | [#x10000-#x10FFFF].
	valid := v == 0x09 || v == 0x0A || v == 0x0D ||
		(v >= 0x20 && v <= 0xD7FF) ||
		(v >= 0xE000 && v <= 0xFFFD) ||
		(v >= 0x10000 && v <= 0x10FFFF)
	if !valid {
		return 0, false
	}
	return rune(v), true
}

// Decodes an attribute value, returning `attr.raw_val` directly when no entities or CR exist.
@(private, require_results)
xml_attr_value :: #force_inline proc(attr: Xml_Attr, scratch: ^[dynamic]u8) -> (val: string, err: tape.Error) {
	if !attr.has_amp && !attr.has_cr {
		return attr.raw_val, nil
	}
	clear(scratch)
	xml_unescape_append(scratch, attr.raw_val, false, attr.has_amp) or_return
	return string(scratch[:]), nil
}

// Validates well-formed XML to EOF (entities are already checked by `xml_next`).
@(private, require_results)
xml_validate_well_formed :: proc(
	xml_bytes: []u8,
	max_depth: u64,
	lax_utf8: bool,
	steps: ^u64,
	step_limit: u64,
	allocator: runtime.Allocator,
) -> (tolerated: bool, err: tape.Error) {
	xr: Xml_Reader
	xml_reader_init(&xr, xml_bytes, max_depth, lax_utf8, steps, step_limit, allocator) or_return
	defer xml_reader_destroy(&xr)
	for {
		tok := xml_next(&xr) or_return
		if tok.kind == .Eof {
			return xr.tolerated, nil
		}
	}
}

@(private)
xml_has_illegal_ctrl :: proc "contextless" (s: string) -> bool {
	bad_pos, _ := xml_scan_ctrl_and_high(transmute([]u8)s)
	return bad_pos >= 0
}

@(private, require_results)
xml_append_escaped :: proc(dst: ^[dynamic]u8, s: string) -> runtime.Allocator_Error {
	b := transmute([]u8)s
	start := 0
	for i := 0; i < len(b); i += 1 {
		esc: string
		switch b[i] {
		case '&':  esc = "&amp;"
		case '<':  esc = "&lt;"
		case '>':  esc = "&gt;"
		case '"':  esc = "&quot;"
		case '\'': esc = "&apos;"
		case '\r': esc = "&#13;"
		case:      continue
		}
		if i > start {
			append(dst, ..b[start:i]) or_return
		}
		append(dst, ..transmute([]u8)esc) or_return
		start = i + 1
	}
	if start < len(b) {
		append(dst, ..b[start:]) or_return
	}
	return nil
}

// Escapes XML attribute values including `\n` and `\t` so XML 1.0 §3.3.3 attribute-value
// normalization does not collapse them to ASCII space.
@(private, require_results)
xml_append_attr_escaped :: proc(dst: ^[dynamic]u8, s: string) -> runtime.Allocator_Error {
	b := transmute([]u8)s
	start := 0
	for i := 0; i < len(b); i += 1 {
		esc: string
		switch b[i] {
		case '&':  esc = "&amp;"
		case '<':  esc = "&lt;"
		case '>':  esc = "&gt;"
		case '"':  esc = "&quot;"
		case '\'': esc = "&apos;"
		case '\r': esc = "&#13;"
		case '\n': esc = "&#10;"
		case '\t': esc = "&#9;"
		case:      continue
		}
		if i > start {
			append(dst, ..b[start:i]) or_return
		}
		append(dst, ..transmute([]u8)esc) or_return
		start = i + 1
	}
	if start < len(b) {
		append(dst, ..b[start:]) or_return
	}
	return nil
}

// Cold path for elements with >32 attributes: validates remaining attributes using an O(1) hash set
// to prevent quadratic duplicate-attribute DoS without burdening the hot <32-attribute stack frame.
@(private, require_results)
xml_read_many_attrs :: #force_no_inline proc(
	r: ^Xml_Reader,
	q_in: int,
	lt: int,
	first_aname: string,
	first_aloc: u16,
	first_attr_pos: int,
) -> (q_out: int, self_closing: bool, err: tape.Error) #no_bounds_check {
	src := r.src
	n := len(src)
	cur := xml_attrs(r)
	seen, merr := make(map[string]struct{}, len(cur) * 2, r.allocator)
	if merr != nil {
		return 0, false, merr
	}
	defer delete(seen)
	for prev in cur {
		seen[prev.name] = {}
	}

	q := q_in
	aname := first_aname
	aloc := first_aloc
	attr_pos := first_attr_pos
	for {
		if aname in seen {
			return 0, false, fault_at(u64(attr_pos), .Bad_Xml)
		}
		if rerr := reserve(&seen, len(seen) + 1); rerr != nil {
			return 0, false, rerr
		}
		seen[aname] = {}

		q = xml_read_attr_rhs(r, q, attr_pos, aname, aloc) or_return

		ws_start := q
		xml_skip_ws(src, &q)
		if q >= n {
			return 0, false, fault_at(u64(lt), .Truncated)
		}
		c := src[q]
		if c == '>' {
			return q + 1, false, nil
		}
		if c == '/' {
			if q + 1 >= n || src[q + 1] != '>' {
				return 0, false, fault_at(u64(q), .Bad_Xml)
			}
			return q + 2, true, nil
		}
		if q == ws_start {
			return 0, false, fault_at(u64(q), .Bad_Xml)
		}
		if r.steps != nil && r.step_limit > 0 {
			bump_steps(r.steps, r.step_limit) or_return
		}
		attr_pos = q
		aok: bool
		aname, aloc, aok = xml_read_name(src, &q)
		if !aok {
			return 0, false, fault_at(u64(q), .Bad_Xml)
		}
	}
}
