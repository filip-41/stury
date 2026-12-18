package sq

import "base:intrinsics"
import "base:runtime"
import "core:strings"
import "core:unicode/utf8"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/query"

// Decoded-string provenance projection (`Origin_Span` builders and format-specific scanners)
// mapping decoded byte offsets in JSON, JSON5, TOML, YAML, XML, HTML, and chained PEG documents
// back to exact source `(byte, line, col)` positions.

@(private = "file")
skip_break_rel :: #force_inline proc "contextless" (s: []u8, i: int) -> int {
	return i + 2 if s[i] == '\r' && i + 1 < len(s) && s[i + 1] == '\n' else i + 1
}

@(private = "file")
yaml_block_content_lo :: proc "contextless" (src: []u8, lo, hi: u64, decoded: string) -> u64 {
	n := min(hi, u64(len(src)))
	if lo >= n || (src[lo] != '|' && src[lo] != '>') { return lo }
	s := src[:n]
	i := int(lo + 1)
	for i < len(s) && s[i] != '\n' && s[i] != '\r' { i += 1 }
	if i >= len(s) { return lo }
	i = skip_break_rel(s, i)
	src_spaces := 0
	for i + src_spaces < len(s) && s[i + src_spaces] == ' ' { src_spaces += 1 }
	dec_spaces := 0
	for dec_spaces < len(decoded) && decoded[dec_spaces] == ' ' { dec_spaces += 1 }
	if src_spaces > dec_spaces && (dec_spaces > 0 || (i + src_spaces < len(s) && s[i + src_spaces] != '\n' && s[i + src_spaces] != '\r')) {
		i += src_spaces - dec_spaces
	}
	return u64(i)
}

@(private)
doc_index_of :: #force_inline proc "contextless" (doc: ^tape.Document) -> ^tape.Doc_Index {
	return &container_of(doc, query.Doc_Block, "doc").index
}

@(private)
peg_value_has_source :: proc(ctx: ^Eval_Ctx, v: query.Value) -> bool {
	if doc, at, dok := query.value_origin_doc(v); dok && doc != nil {
		if doc.format == &query.PEG_FORMAT && uint(at) < uint(len(doc.nodes)) && doc.nodes[at].lo > doc.root_close {
			return false
		}
		return true
	}
	if query.has_doc_origin(v) {
		return true
	}
	if v.kind == .String && v.mark == SQ_RAW_INPUT_MARK {
		return ctx.opts.source_file != "<null>"
	}
	if _, raw_doc, is_raw := raw_source_of(ctx, v); is_raw {
		return raw_doc != nil || ctx.opts.source_file != "<null>"
	}
	return false
}

@(private = "file")
place_to_origin :: #force_inline proc "contextless" (p: tape.Place) -> tape.Origin {
	return {
		byte = p.byte,
		line = p.line - 1 if p.line > 0 else 0,
		col  = p.col - 1 if p.col > 0 else 0,
	}
}

@(private = "file")
spans_origin :: #force_inline proc "contextless" (spans: []tape.Origin_Span) -> Maybe(tape.Origin) {
	if len(spans) == 0 { return nil }
	s := spans[0]
	return tape.Origin{
		byte = s.byte,
		line = u64(s.line - 1) if s.line > 0 else 0,
		col  = u64(s.col - 1) if s.col > 0 else 0,
	}
}

@(private = "file")
doc_raw_place :: proc(ctx: ^Eval_Ctx, doc: ^tape.Document, idx: ^tape.Doc_Index, raw_off: u64) -> tape.Place {
	if doc == nil || raw_off == tape.NO_BYTE { return {} }
	if doc.ext != nil && len(doc.ext.origin_spans) > 0 {
		return tape.origin_map_place(doc.ext.origin_spans, doc.src, raw_off)
	}
	if ctx != nil && ctx.run != nil && (idx == nil || len(idx.lines.blocks) == 0) &&
	   len(doc.src) > 0 && .Held not_in doc.flags && !(doc.format != nil && .Binary in doc.format.caps) {
		run := ctx.run
		src_ptr := rawptr(raw_data(doc.src))
		if run.origin_src_ptr != src_ptr || run.origin_src_len != len(doc.src) {
			tape.destroy_line_index(&run.origin_lines)
			run.origin_src_ptr = src_ptr
			run.origin_src_len = len(doc.src)
		}
		orig := doc.ext.origin if doc.ext != nil else {}
		place := tape.offset_place(doc.src, &run.origin_lines, raw_off, orig.byte, orig.line + 1, query.heap_allocator(ctx.h))
		if place.ok && place.line == orig.line + 1 {
			place.col += orig.col
		}
		return place
	}
	return tape.place_at(doc, idx, raw_off)
}

@(private = "file")
Origin_Span_Builder :: struct {
	ctx:              ^Eval_Ctx,
	doc:              ^tape.Document,
	idx:              ^tape.Doc_Index,
	spans:            [dynamic]tape.Origin_Span,
	dec:              u64,
	open_run:         bool,
	open_run_raw_end: u64,
	last_raw_end:     u64,
	oom:              bool,
}

@(private = "file")
osb_push :: proc(b: ^Origin_Span_Builder, raw_off: u64, fixed: bool) {
	pl := doc_raw_place(b.ctx, b.doc, b.idx, raw_off)
	if fixed && len(b.spans) > 0 {
		last := b.spans[len(b.spans) - 1]
		if last.fixed && last.byte == pl.byte && u64(last.line) == pl.line && u64(last.col) == pl.col {
			return
		}
	}
	if _, err := append(&b.spans, tape.Origin_Span{
		dec_lo = b.dec,
		byte   = pl.byte,
		line   = u32(pl.line),
		col    = u32(pl.col),
		fixed  = fixed,
	}); err != nil {
		b.oom = true
	}
}

@(private = "file")
osb_emit_run :: proc(b: ^Origin_Span_Builder, raw_lo, count: u64) {
	if count == 0 || b.oom { return }
	src := b.doc.src
	p := raw_lo
	end := min(raw_lo + count, u64(len(src)))
	for p < end {
		// Split right after any `\n` so no non-fixed span ever crosses a source line break.
		q := p
		for q < end {
			if src[q] == '\n' {
				q += 1
				break
			}
			q += 1
		}
		seg_n := q - p
		if b.open_run && p == b.open_run_raw_end {
			b.open_run_raw_end += seg_n
			b.dec += seg_n
		} else {
			osb_push(b, p, false)
			if b.oom { return }
			b.open_run_raw_end = q
			b.dec += seg_n
		}
		b.open_run = src[q - 1] != '\n'
		b.last_raw_end = q
		p = q
	}
}

@(private = "file")
osb_emit_fixed :: proc(b: ^Origin_Span_Builder, raw_lo, raw_end, dec_count: u64) {
	if b.oom { return }
	b.open_run = false
	b.last_raw_end = raw_end
	if dec_count == 0 { return }
	osb_push(b, raw_lo, true)
	if !b.oom {
		b.dec += dec_count
	}
}

@(private = "file")
osb_finish :: proc(b: ^Origin_Span_Builder, fallback_raw_lo: u64) {
	if b.oom { return }
	if len(b.spans) == 0 {
		osb_push(b, fallback_raw_lo, true)
	} else if !b.open_run {
		end_raw := b.last_raw_end if b.last_raw_end > 0 else fallback_raw_lo
		osb_push(b, end_raw, true)
	}
}

@(private = "file")
parse_hex_run :: proc "contextless" (raw: []u8, pos, count: int) -> (u32, bool) {
	if pos < 0 || pos + count > len(raw) { return 0, false }
	val: u32
	for i in 0 ..< count {
		d := spell.HEX_NIBBLE[raw[pos + i]]
		if d >= 16 { return 0, false }
		val = (val << 4) | u32(d)
	}
	return val, true
}

@(private = "file")
codepoint_utf8_len :: #force_inline proc "contextless" (cp: u32) -> int {
	return 1 if cp <= 0x7F else 2 if cp <= 0x7FF else 4 if cp > 0xFFFF && cp <= 0x10FFFF else 3
}

@(private = "file")
osb_emit_utf8_lax :: proc(b: ^Origin_Span_Builder, raw_pos, raw_hi: u64) -> u64 {
	src := b.doc.src
	tmp: [4]u8
	p := raw_data(src)[raw_pos:]
	endp := raw_data(src)[raw_hi:]
	out_n, nextp := spell.utf8_lax(p, endp, raw_data(tmp[:]))
	step := u64(intrinsics.ptr_sub(nextp, p))
	if step == u64(out_n) && tmp[0] == src[raw_pos] {
		osb_emit_run(b, raw_pos, step)
	} else {
		osb_emit_fixed(b, raw_pos, raw_pos + step, u64(out_n))
	}
	return step
}

@(private = "file")
osb_emit_hex_escape :: proc(b: ^Origin_Span_Builder, esc_start, hex_pos, raw_hi: u64, digits: int, allow_surrogate := false) -> (next: u64, ok: bool) {
	src := b.doc.src
	if hex_pos + u64(digits) > raw_hi { return 0, false }
	cp := parse_hex_run(src, int(hex_pos), digits) or_return
	next = hex_pos + u64(digits)
	if allow_surrogate && cp >= 0xD800 && cp <= 0xDBFF && next + 6 <= raw_hi && src[next] == '\\' && src[next + 1] == 'u' {
		if lo_cp, lok := parse_hex_run(src, int(next + 2), 4); lok && lo_cp >= 0xDC00 && lo_cp <= 0xDFFF {
			cp = 0x10000 + ((cp - 0xD800) << 10) + (lo_cp - 0xDC00)
			next += 6
		}
	}
	osb_emit_fixed(b, esc_start, next, u64(codepoint_utf8_len(cp)))
	return next, true
}

@(private = "file")
Escaped_Scan_Kind :: enum u8 { Json, Json5, Toml }

// Builds origin spans for backslash-escaped JSON / JSONC / JSON5 / TOML strings.
@(private = "file")
scan_escaped_spans :: proc(b: ^Origin_Span_Builder, raw_lo, raw_hi: u64, kind: Escaped_Scan_Kind, is_lax: bool) -> bool {
	src := b.doc.src
	i := raw_lo
	for i < raw_hi && !b.oom {
		c := src[i]
		if is_lax && c >= 0x80 {
			i += osb_emit_utf8_lax(b, i, raw_hi)
			continue
		}
		if c != '\\' {
			j := i + 1
			for j < raw_hi && src[j] != '\\' && (!is_lax || src[j] < 0x80) { j += 1 }
			osb_emit_run(b, i, j - i)
			i = j
			continue
		}
		if i + 1 >= raw_hi { return false }
		esc_start, esc := i, src[i + 1]
		switch esc {
		case '"', '\\', 'b', 'f', 'n', 'r', 't':
			osb_emit_fixed(b, esc_start, i + 2, 1)
			i += 2
		case '\'', '/', 'v', '0':
			if kind == .Toml { return false }
			osb_emit_fixed(b, esc_start, i + 2, 1)
			i += 2
		case 'e':
			if kind == .Json { return false }
			osb_emit_fixed(b, esc_start, i + 2, 1)
			i += 2
		case 'x':
			if kind == .Json { return false }
			i = osb_emit_hex_escape(b, esc_start, i + 2, raw_hi, 2) or_return
		case 'u':
			i = osb_emit_hex_escape(b, esc_start, i + 2, raw_hi, 4, allow_surrogate = kind != .Toml) or_return
		case 'U':
			if kind == .Toml {
				i = osb_emit_hex_escape(b, esc_start, i + 2, raw_hi, 8) or_return
			} else if kind == .Json5 {
				osb_emit_fixed(b, esc_start, i + 2, 1)
				i += 2
			} else {
				return false
			}
		case ' ', '\t', '\r', '\n':
			if kind == .Toml {
				k := i + 1
				for k < raw_hi && (src[k] == ' ' || src[k] == '\t' || src[k] == '\r' || src[k] == '\n') { k += 1 }
				osb_emit_fixed(b, esc_start, k, 0)
				i = k
			} else if kind == .Json5 {
				if esc == '\r' || esc == '\n' {
					next := u64(skip_break_rel(src[:raw_hi], int(i + 1)))
					osb_emit_fixed(b, esc_start, next, 0)
					i = next
				} else {
					osb_emit_fixed(b, esc_start, i + 2, 1)
					i += 2
				}
			} else {
				return false
			}
		case:
			if kind != .Json5 { return false }
			if esc == 0xE2 && i + 3 < raw_hi && src[i + 2] == 0x80 && (src[i + 3] == 0xA8 || src[i + 3] == 0xA9) {
				osb_emit_fixed(b, esc_start, i + 4, 0)
				i += 4
			} else {
				_, sz := utf8.decode_rune(src[i + 1 : raw_hi])
				step := u64(sz) if sz > 0 else u64(1)
				osb_emit_fixed(b, esc_start, i + 1 + step, step)
				i += 1 + step
			}
		}
	}
	osb_finish(b, raw_lo)
	return !b.oom
}

@(private = "file")
yaml_line_bounds :: #force_inline proc "contextless" (s: []u8, j: int) -> (m, e, next_j: int) {
	m = j
	for m < len(s) && s[m] == ' ' { m += 1 }
	e = m
	for e < len(s) && s[e] != '\n' && s[e] != '\r' { e += 1 }
	next_j = skip_break_rel(s, e) if e < len(s) else e
	return
}

// Builds origin spans for YAML block scalars (`|` literal and `>` folded), matching `formats/yaml/decode.odin`.
@(private = "file")
scan_yaml_block_spans :: proc(b: ^Origin_Span_Builder, raw_lo, raw_hi: u64, spelling: u16) -> bool {
	s := b.doc.src[raw_lo:raw_hi]
	if len(s) == 0 {
		osb_finish(b, raw_lo)
		return !b.oom
	}
	folded := s[0] == '>'
	keep, strip := false, false
	i := 1
	for i < len(s) && s[i] != '\n' && s[i] != '\r' && s[i] != ' ' && s[i] != '\t' {
		keep ||= s[i] == '+'
		strip ||= s[i] == '-'
		i += 1
	}
	for i < len(s) && s[i] != '\n' && s[i] != '\r' { i += 1 }
	if i >= len(s) {
		osb_finish(b, raw_lo + u64(i))
		return !b.oom
	}
	i = skip_break_rel(s, i)
	// Explicit block indentation stored by YAML parser in bits 6..10 + 14..15 (0 = auto-detect).
	explicit := int(((spelling >> 6) & 0x1F) | (((spelling >> 14) & 0x3) << 5))
	ci := explicit if explicit != 0 else -1
	if ci < 0 {
		ci = max(int)
		for j := i; j < len(s); {
			m, e, next_j := yaml_line_bounds(s, j)
			if m < e { ci = m - j; break }
			j = next_j
		}
	}
	last := -1
	for j := i; j < len(s); {
		m, e, next_j := yaml_line_bounds(s, j)
		if !(m == e && m - j <= ci) { last = j }
		j = next_j
	}

	first, prev_spaced := true, false
	empties, empty_start := 0, i
	prev_line_end := raw_lo + u64(i)
	for j := i; j < len(s) && !b.oom; {
		m, e, next_j := yaml_line_bounds(s, j)
		if m == e && m - j <= ci {
			if last >= 0 && j < last {
				if empties == 0 { empty_start = j }
				empties += 1
			} else if keep {
				osb_emit_fixed(b, raw_lo + u64(e), raw_lo + u64(next_j), 1)
			}
		} else {
			lo := min(j + ci, e)
			spaced := lo < e && (s[lo] == ' ' || s[lo] == '\t')
			if !first && (!folded || prev_spaced || spaced || empties == 0) {
				osb_emit_fixed(b, prev_line_end, prev_line_end + 1, 1)
			}
			if empties > 0 {
				for k := empty_start; k < j; {
					_, ke, next_k := yaml_line_bounds(s, k)
					eb := raw_lo + u64(ke)
					osb_emit_fixed(b, eb, eb + 1, 1)
					k = next_k
				}
			}
			if e > lo {
				osb_emit_run(b, raw_lo + u64(lo), u64(e - lo))
			}
			first, prev_spaced, empties = false, spaced, 0
			prev_line_end = raw_lo + u64(e)
			if j == last && !strip {
				osb_emit_fixed(b, raw_lo + u64(e), raw_lo + u64(next_j), 1)
			}
		}
		j = next_j
	}
	osb_finish(b, raw_lo + u64(i))
	return !b.oom
}

// Builds origin spans for YAML flow scalars (`"..."`, `'...'`, plain), matching `formats/yaml/decode.odin`.
@(private = "file")
scan_yaml_flow_spans :: proc(b: ^Origin_Span_Builder, raw_lo, raw_hi: u64, style: tape.Style) -> bool {
	s := b.doc.src[raw_lo:raw_hi]
	ws_lo, ws_hi, i := 0, 0, 0

	flush_ws := proc(b: ^Origin_Span_Builder, raw_lo: u64, ws_lo, ws_hi: ^int) {
		if ws_hi^ > ws_lo^ {
			osb_emit_run(b, raw_lo + u64(ws_lo^), u64(ws_hi^ - ws_lo^))
			ws_lo^, ws_hi^ = 0, 0
		}
	}

	skip_empties := proc(s: []u8, at_in: int, raw_lo: u64, b: ^Origin_Span_Builder) -> (at, empties: int) {
		at = at_in
		for {
			for at < len(s) && (s[at] == ' ' || s[at] == '\t') { at += 1 }
			if at < len(s) && (s[at] == '\n' || s[at] == '\r') {
				eb := raw_lo + u64(at)
				at = skip_break_rel(s, at)
				osb_emit_fixed(b, eb, raw_lo + u64(at), 1)
				empties += 1
				continue
			}
			return
		}
	}

	for i < len(s) && !b.oom {
		c := s[i]
		switch {
		case c == '\n' || c == '\r':
			ws_lo, ws_hi = 0, 0
			brk := raw_lo + u64(i)
			empties: int
			i, empties = skip_empties(s, skip_break_rel(s, i), raw_lo, b)
			if empties == 0 {
				osb_emit_fixed(b, brk, raw_lo + u64(i), 1)
			}
		case style == .Double && c == '\\':
			flush_ws(b, raw_lo, &ws_lo, &ws_hi)
			esc_start := raw_lo + u64(i)
			i += 1
			if i >= len(s) { break }
			e := s[i]
			if e == '\n' || e == '\r' {
				empties: int
				i, empties = skip_empties(s, skip_break_rel(s, i), raw_lo, b)
				if empties == 0 {
					osb_emit_fixed(b, esc_start, raw_lo + u64(i), 0)
				}
				continue
			}
			i += 1
			switch e {
			case '0', 'a', 'b', 't', '\t', 'n', 'v', 'f', 'r', 'e', ' ', '"', '/', '\\':
				osb_emit_fixed(b, esc_start, raw_lo + u64(i), 1)
			case 'N', '_':
				osb_emit_fixed(b, esc_start, raw_lo + u64(i), 2)
			case 'L', 'P':
				osb_emit_fixed(b, esc_start, raw_lo + u64(i), 3)
			case 'x', 'u', 'U':
				digits := 2 if e == 'x' else 4 if e == 'u' else 8
				next := osb_emit_hex_escape(b, esc_start, raw_lo + u64(i), raw_hi, digits) or_return
				i = int(next - raw_lo)
			case:
				return false
			}
		case style == .Single && c == '\'':
			flush_ws(b, raw_lo, &ws_lo, &ws_hi)
			if i + 1 >= len(s) || s[i + 1] != '\'' { return false }
			osb_emit_fixed(b, raw_lo + u64(i), raw_lo + u64(i + 2), 1)
			i += 2
		case c == ' ' || c == '\t':
			if ws_hi == ws_lo { ws_lo = i }
			ws_hi = i + 1
			i += 1
		case:
			flush_ws(b, raw_lo, &ws_lo, &ws_hi)
			osb_emit_run(b, raw_lo + u64(i), 1)
			i += 1
		}
	}
	flush_ws(b, raw_lo, &ws_lo, &ws_hi)
	osb_finish(b, raw_lo)
	return !b.oom
}

// Builds origin spans for XML element text (`is_attr = false`) and attributes (`is_attr = true`).
@(private = "file")
scan_xml_spans :: proc(b: ^Origin_Span_Builder, raw_lo, raw_hi: u64, is_attr: bool) -> bool {
	span := b.doc.src[raw_lo:raw_hi]
	i := 0
	for i < len(span) && !b.oom {
		c := span[i]
		switch c {
		case '&':
			if rn, r, st := spell.xml_basic_ref(raw_data(span)[i:], raw_data(span)[len(span):], xml_11 = true); st == .Ok {
				osb_emit_fixed(b, raw_lo + u64(i), raw_lo + u64(i + rn), u64(codepoint_utf8_len(u32(r))))
				i += rn
			} else if i + 1 < len(span) && span[i + 1] == '#' {
				return false
			} else {
				rel := strings.index_byte(string(span[i + 1:]), ';')
				if rel < 0 { return false }
				ref_end := i + 2 + rel
				handled := false
				if b.doc.ext != nil {
					if m, ok := &b.doc.ext.format.(tape.Markup_Ext); ok && .Html in m.dtd.flags {
						if val, vok := spell.entity_named(span[i + 1 : ref_end - 1]); vok {
							osb_emit_fixed(b, raw_lo + u64(i), raw_lo + u64(ref_end), u64(len(val)))
							handled = true
						}
					}
				}
				if !handled {
					osb_emit_run(b, raw_lo + u64(i), u64(ref_end - i))
				}
				i = ref_end
			}
		case '\r':
			next := skip_break_rel(span, i)
			osb_emit_fixed(b, raw_lo + u64(i), raw_lo + u64(next), 1)
			i = next
		case '\n', '\t':
			if is_attr {
				osb_emit_fixed(b, raw_lo + u64(i), raw_lo + u64(i + 1), 1)
			} else {
				osb_emit_run(b, raw_lo + u64(i), 1)
			}
			i += 1
		case '<':
			if is_attr {
				osb_emit_run(b, raw_lo + u64(i), 1)
				i += 1
				continue
			}
			rest := string(span[i:])
			if strings.has_prefix(rest, "<![CDATA[") {
				j := i + 9
				b.open_run = false
				for j + 2 < len(span) {
					if span[j] == ']' && span[j + 1] == ']' && span[j + 2] == '>' {
						b.open_run = false
						b.last_raw_end = raw_lo + u64(j + 3)
						i = j + 3
						break
					}
					if span[j] == '\r' {
						next := skip_break_rel(span, j)
						osb_emit_fixed(b, raw_lo + u64(j), raw_lo + u64(next), 1)
						j = next
					} else {
						osb_emit_run(b, raw_lo + u64(j), 1)
						j += 1
					}
				}
				if i != j + 3 { return false }
			} else if strings.has_prefix(rest, "<!--") {
				rel := strings.index(rest[4:], "-->")
				if rel < 0 { return false }
				end := i + 4 + rel + 3
				osb_emit_fixed(b, raw_lo + u64(i), raw_lo + u64(end), 0)
				i = end
			} else if len(rest) >= 2 && rest[1] == '?' {
				rel := strings.index(rest[2:], "?>")
				if rel < 0 { return false }
				end := i + 2 + rel + 2
				osb_emit_fixed(b, raw_lo + u64(i), raw_lo + u64(end), 0)
				i = end
			} else {
				return false
			}
		case:
			osb_emit_run(b, raw_lo + u64(i), 1)
			i += 1
		}
	}
	osb_finish(b, raw_lo)
	return !b.oom
}

@(private = "file", rodata)
HTML_C1_REMAP := [32]u16 {
	0x20AC, 0, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021, 0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0, 0x017D, 0,
	0, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014, 0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0, 0x017E, 0x0178,
}

// Scans one HTML5 span `(sp_lo, sp_n, mode)` into `b`, matching `formats/html/refs.odin`.
@(private = "file")
scan_html_piece :: proc(b: ^Origin_Span_Builder, sp_lo: u64, sp_n: u32, mode: u8) {
	src := b.doc.src
	if sp_lo > u64(len(src)) || u64(sp_n) > u64(len(src)) - sp_lo { return }
	span := src[sp_lo : sp_lo + u64(sp_n)]
	// HTML modes: Data=0, Text=1, Rcdata=2, Raw=3, Verbatim=4, Name=5, Value=6.
	refs := mode == 0 || mode == 1 || mode == 2 || mode == 6
	is_attr := mode == 6
	keep_nul := mode == 0 || mode == 4
	i := 0
	for i < len(span) && !b.oom {
		c := span[i]
		switch {
		case c == '\r':
			next := skip_break_rel(span, i)
			osb_emit_fixed(b, sp_lo + u64(i), sp_lo + u64(next), 1)
			i = next
		case c == 0 && mode == 1:
			osb_emit_fixed(b, sp_lo + u64(i), sp_lo + u64(i + 1), 0)
			i += 1
		case c == 0 && !keep_nul:
			osb_emit_fixed(b, sp_lo + u64(i), sp_lo + u64(i + 1), 3)
			i += 1
		case c == '&' && refs:
			q := i + 1
			if q < len(span) && span[q] == '#' {
				q += 1
				hex := q < len(span) && (span[q] | 0x20 == 'x')
				if hex { q += 1 }
				digits := q
				code: u32
				for q < len(span) {
					d := u32(spell.HEX_NIBBLE[span[q]])
					if d >= (16 if hex else 10) { break }
					code = min(code * (16 if hex else 10) + d, 0x110000)
					q += 1
				}
				if q > digits {
					if q < len(span) && span[q] == ';' { q += 1 }
					switch {
					case code == 0, code > 0x10FFFF, code >= 0xD800 && code <= 0xDFFF:
						code = 0xFFFD
					case code >= 0x80 && code <= 0x9F:
						if rem := HTML_C1_REMAP[code - 0x80]; rem != 0 { code = u32(rem) }
					}
					osb_emit_fixed(b, sp_lo + u64(i), sp_lo + u64(q), u64(codepoint_utf8_len(code)))
					i = q
					continue
				}
			} else if q < len(span) && (is_alpha(span[q]) || is_digit(span[q])) {
				p := raw_data(span)[q:]
				text, best_q := spell.entity_prefix(p, raw_data(span)[len(span):])
				if len(text) == 0 {
					for q < len(span) && (is_alpha(span[q]) || is_digit(span[q])) { q += 1 }
				} else {
					ref_end := q + int(intrinsics.ptr_sub(best_q, p))
					if !(span[ref_end - 1] != ';' && is_attr && ref_end < len(span) && (span[ref_end] == '=' || is_alpha(span[ref_end]) || is_digit(span[ref_end]))) {
						osb_emit_fixed(b, sp_lo + u64(i), sp_lo + u64(ref_end), u64(len(text)))
						i = ref_end
						continue
					}
					q = ref_end
				}
			}
			osb_emit_run(b, sp_lo + u64(i), u64(q - i))
			i = q
		case c >= 0x80:
			i += int(osb_emit_utf8_lax(b, sp_lo + u64(i), sp_lo + u64(len(span))))
		case:
			osb_emit_run(b, sp_lo + u64(i), 1)
			i += 1
		}
	}
}

@(private = "file")
HTML_TEXT_MODE_SHIFT :: 11
@(private = "file")
HTML_TEXT_PIECES :: u16(1 << 14)

// Builds origin spans for an HTML text or attribute token (including multi-piece `Html_Ext` text nodes).
@(private = "file")
scan_html_spans :: proc(b: ^Origin_Span_Builder, t: tape.Node, is_attr: bool) -> bool {
	if is_attr || t.kind == .String {
		scan_html_piece(b, t.lo, t.n, 6)
		osb_finish(b, t.lo)
		return !b.oom
	}
	if t.spelling & HTML_TEXT_PIECES != 0 && b.doc.ext != nil {
		if he, ok := &b.doc.ext.format.(tape.Html_Ext); ok {
			lo, hi := 0, len(he.texts)
			for lo < hi {
				mid := lo + (hi - lo) >> 1
				if he.texts[mid].lo < t.lo { lo = mid + 1 } else { hi = mid }
			}
			if lo < len(he.texts) && he.texts[lo].lo == t.lo {
				entry := he.texts[lo]
				for k in 0 ..< entry.count {
					p := he.pieces[entry.first + k]
					scan_html_piece(b, p.lo, p.n, p.mode)
					b.open_run = false
				}
				osb_finish(b, t.lo)
				return !b.oom
			}
		}
	}
	mode := u8((t.spelling >> HTML_TEXT_MODE_SHIFT) & 7)
	scan_html_piece(b, t.lo, t.n, mode)
	osb_finish(b, t.lo)
	return !b.oom
}

// Dispatches format-specific decoded-string span scanning for token `t`, verifying `b.dec == len(decoded)`.
@(private = "file")
build_origin_spans_for_token :: proc(
	ctx: ^Eval_Ctx,
	doc: ^tape.Document,
	idx: ^tape.Doc_Index,
	t: tape.Node,
	style: tape.Style,
	fmt_name: string,
	decoded: string,
	is_attr: bool,
	alloc: runtime.Allocator,
) -> (spans: []tape.Origin_Span, ok: bool) {
	if t.lo > u64(len(doc.src)) || u64(t.n) > u64(len(doc.src)) - t.lo {
		return nil, false
	}
	raw_lo, raw_hi := t.lo, t.lo + u64(t.n)
	b := Origin_Span_Builder{ctx = ctx, doc = doc, idx = idx}
	b.spans.allocator = alloc
	scanned := false
	switch fmt_name {
	case "json", "jsonc", "json5":
		scanned = scan_escaped_spans(&b, raw_lo, raw_hi, .Json5 if fmt_name == "json5" else .Json, t.spelling & tape.SPELLING_LAX != 0)
	case "toml", "toml-1.1":
		scanned = scan_escaped_spans(&b, raw_lo, raw_hi, .Toml, false)
	case "yaml", "yaml-1.1", "yaml-merge":
		if style == .Literal || style == .Folded {
			scanned = scan_yaml_block_spans(&b, raw_lo, raw_hi, t.spelling)
		} else {
			scanned = scan_yaml_flow_spans(&b, raw_lo, raw_hi, style)
		}
	case "xml":
		// XML attribute token spelling bit 15 marks DTD tokenized whitespace-collapsing attributes;
		// bit 14 marks attributes.
		attr := is_attr || (t.spelling & u16(1 << 14) != 0)
		if !(attr && (t.spelling & u16(1 << 15) != 0)) {
			scanned = scan_xml_spans(&b, raw_lo, raw_hi, attr)
		}
	case "html", "html-infer":
		scanned = scan_html_spans(&b, t, is_attr)
	}
	if !scanned || b.oom || b.dec != u64(len(decoded)) || len(b.spans) == 0 {
		delete(b.spans)
		return nil, false
	}
	return b.spans[:], true
}

@(private = "file")
resolve_token_origin_spans :: proc(
	ctx: ^Eval_Ctx,
	doc: ^tape.Document,
	idx: ^tape.Doc_Index,
	t: tape.Node,
	style: tape.Style,
	decoded: string,
	is_attr: bool,
	alloc: runtime.Allocator,
) -> (origin: Maybe(tape.Origin), spans: []tape.Origin_Span, ok: bool) {
	if doc.format == nil || .Binary in doc.format.caps || .Held in doc.flags {
		return nil, nil, false
	}
	// Chained `parse(parse(v, g1), g2)`: rebase parent document's `origin_spans`.
	if !is_attr && doc.ext != nil && len(doc.ext.origin_spans) > 0 && (doc.format == &query.PEG_FORMAT || !tape.text_decodes(t)) {
		if rebased, rerr := tape.rebase_origin_spans(doc.ext.origin_spans, doc.src, t.lo, t.lo + u64(t.n), alloc); rerr == nil && len(rebased) > 0 {
			return spans_origin(rebased), rebased, true
		}
	}
	fmt_name := doc.format.name
	is_yaml_block := !is_attr && (fmt_name == "yaml" || fmt_name == "yaml-1.1" || fmt_name == "yaml-merge") && (style == .Literal || style == .Folded)
	is_html_pieces := !is_attr && (fmt_name == "html" || fmt_name == "html-infer") && (t.spelling & HTML_TEXT_PIECES != 0)
	in_bounds := t.lo <= u64(len(doc.src)) && u64(t.n) <= u64(len(doc.src)) - t.lo
	// Fast path: raw content slice matches decoded text verbatim (zero allocation, zero scanning).
	if !is_yaml_block && !is_html_pieces && in_bounds && (!tape.text_decodes(t) || string(doc.src[t.lo : t.lo + u64(t.n)]) == decoded) {
		pl := doc_raw_place(ctx, doc, idx, t.lo)
		if pl.ok { return place_to_origin(pl), nil, true }
	}
	// Slow path: decoded text differs from raw source bytes (escapes, indentation, folding, entities, CDATA).
	if built, bok := build_origin_spans_for_token(ctx, doc, idx, t, style, fmt_name, decoded, is_attr, alloc); bok {
		return spans_origin(built), built, true
	}
	if is_attr {
		return nil, nil, false
	}
	// Fallback: anchor at content start (handles YAML block header even on unexpected edge cases).
	content_lo := yaml_block_content_lo(doc.src, t.lo, t.lo + u64(t.n), decoded) if is_yaml_block else t.lo
	pl := doc_raw_place(ctx, doc, idx, content_lo)
	if pl.ok { return place_to_origin(pl), nil, true }
	return nil, nil, false
}

// Resolves origin and optional exact decoded->source projection `spans` for `v`.
// Fast path (99% of strings where decoded bytes match raw source bytes verbatim): returns `spans = nil` with ZERO
// allocation and ZERO scanning. Slow path (YAML `|`/`>` block scalars, JSON/TOML/YAML escapes, XML/HTML entities &
// CDATA, or chained PEG sub-documents): allocates `spans` from `alloc` (caller frees with `delete(spans, alloc)`).
@(private)
peg_origin_spans_for_value :: proc(
	ctx: ^Eval_Ctx,
	v: query.Value,
	alloc: runtime.Allocator,
) -> (origin: Maybe(tape.Origin), spans: []tape.Origin_Span, has_source: bool) {
	if doc, idx, at, dok := value_doc_and_index(v); dok && uint(at) < uint(len(doc.nodes)) {
		t := doc.nodes[at]
		if doc.format == &query.PEG_FORMAT && t.lo > doc.root_close {
			return nil, nil, false
		}
		if (t.kind == .String || t.kind == .Plain) && t.spelling & tape.SPELLING_PLACED == 0 {
			if orig, sp, ok := resolve_token_origin_spans(ctx, doc, idx, t, tape.style(doc, at), query.text_of(v), false, alloc); ok {
				return orig, sp, true
			}
		}
	}
	// Fact-backed string values (e.g. XML/HTML `.&attr` attributes).
	if doc, fi, fok := query.value_origin_fact(v); fok && doc != nil && u64(fi) < u64(len(doc.facts)) {
		f := doc.facts[fi]
		if f.kind == .Attribute {
			_, vt := tape.attribute(doc, f)
			if orig, sp, ok := resolve_token_origin_spans(ctx, doc, doc_index_of(doc), vt, .Plain, query.text_of(v), true, alloc); ok {
				return orig, sp, true
			}
		}
	}
	if place, ok := query.value_place(ctx.h, v); ok && place.ok {
		return place_to_origin(place), nil, true
	}
	if v.kind == .String && v.mark == SQ_RAW_INPUT_MARK {
		return nil, nil, ctx.opts.source_file != "<null>"
	}
	if _, raw_doc, is_raw := raw_source_of(ctx, v); is_raw {
		if raw_doc != nil && raw_doc.ext != nil {
			if len(raw_doc.ext.origin_spans) > 0 {
				hi := min(raw_doc.root_close, u64(len(raw_doc.src)))
				if rebased, rerr := tape.rebase_origin_spans(raw_doc.ext.origin_spans, raw_doc.src, 0, hi, alloc); rerr == nil && len(rebased) > 0 {
					return spans_origin(rebased), rebased, true
				}
			}
			orig := raw_doc.ext.origin
			if orig.byte != 0 || orig.line != 0 || orig.col != 0 {
				return orig, nil, true
			}
		}
		return nil, nil, raw_doc != nil || ctx.opts.source_file != "<null>"
	}
	return nil, nil, false
}

@(private)
peg_provenance_for_value :: proc(
	ctx: ^Eval_Ctx,
	v: query.Value,
	force := false,
) -> (origin: Maybe(tape.Origin), spans: []tape.Origin_Span, has_source: bool) {
	if force || ctx.prog.uses_provenance || ctx.opts.need_provenance {
		return peg_origin_spans_for_value(ctx, v, query.heap_allocator(ctx.h))
	}
	return nil, nil, peg_value_has_source(ctx, v)
}
