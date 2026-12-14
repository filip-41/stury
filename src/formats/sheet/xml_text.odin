package sheet

import "base:runtime"
import "core:unicode/utf8"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// XML byte validation (SIMD ASCII fast path via `spell`), entity decoding/validation, zero-copy text
// accumulation, well-formedness checking, and XML character escaping.

@(private, require_results)
xml_validate_bytes :: proc(body: []u8, bom: int, lax_utf8: bool) -> (tolerated: bool, err: tape.Error) {
	bad_pos, has_high := spell.xml_scan_ctrl_and_high(body)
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

	p := raw_data(b)
	end := p[len(b):]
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

		rn, cp, st := spell.xml_basic_ref(p[i:], end)
		if st != .Ok {
			return fault_at(u64(i), .Bad_Xml)
		}
		if cp < 0x80 {
			if _, aerr := append(dst, u8(cp)); aerr != nil {
				return aerr
			}
		} else {
			enc, enc_n := utf8.encode_rune(cp)
			if _, aerr := append(dst, ..enc[:enc_n]); aerr != nil {
				return aerr
			}
		}
		i += rn
	}
	return nil
}

@(private, require_results)
xml_validate_entities :: proc "contextless" (raw: string, base_pos: int) -> tape.Error {
	if bad := spell.xml_validate_basic_entities(transmute([]u8)raw); bad >= 0 {
		return fault_at(u64(base_pos + bad), .Bad_Xml)
	}
	return nil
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
	bad_pos, _ := spell.xml_scan_ctrl_and_high(transmute([]u8)s)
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

// Single-pass XML text escaper that also reports whether `s` contained `\n`, `\r`, or `\t`
// so `<t>` callers avoid a second pass over string bytes for `xml:space="preserve"`.
@(private, require_results)
xml_append_escaped_ws :: proc(dst: ^[dynamic]u8, s: string) -> (has_ctl_ws: bool, err: runtime.Allocator_Error) {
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
		case '\r':
			has_ctl_ws = true
			esc = "&#13;"
		case '\n', '\t':
			has_ctl_ws = true
			continue
		case:
			continue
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
	return has_ctl_ws, nil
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
