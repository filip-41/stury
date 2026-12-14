package engine

import "base:runtime"
import "core:bytes"
import "core:slice"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import ops_write "stury:lib/ops/write"

// 1-based line:column range `[start_line:start_col, end_line:end_col)` for range formatting.
Range_Spec :: struct {
	start_line: u32,
	start_col:  u32,
	end_line:   u32,
	end_col:    u32,
}

Range_Error_Kind :: enum u8 {
	None,
	Invalid_Range,
	Out_Of_Range,
	Unsupported_Format,
}

@(private = "file")
Range_Item :: struct {
	kn, vn:         tape.Node_Index,
	k_lo, k_hi:     u64,
	v_lo, v_hi:     u64,
	item_lo:        u64,
	item_hi:        u64,
	is_member:      bool,
}

@(private = "file")
is_ascii_ws :: #force_inline proc "contextless" (b: u8) -> bool {
	return b == ' ' || b == '\t' || b == '\r' || b == '\n'
}

@(private = "file")
is_hws :: #force_inline proc "contextless" (b: u8) -> bool {
	return b == ' ' || b == '\t'
}

// Converts a 1-based `(line, col)` range (UTF-8 codepoint columns, matching `tape.offset_place`)
// into half-open byte offsets `[start_off, end_off)` in `src`.
@(private = "file")
resolve_range_offsets :: proc "contextless" (src: []u8, rng: Range_Spec) -> (start_off, end_off: u64, rerr: Range_Error_Kind) {
	if rng.start_line == 0 || rng.start_col == 0 || rng.end_line == 0 || rng.end_col == 0 {
		return 0, 0, .Invalid_Range
	}
	if rng.start_line > rng.end_line || (rng.start_line == rng.end_line && rng.start_col > rng.end_col) {
		return 0, 0, .Invalid_Range
	}

	n := len(src)
	cur_line := u32(1)
	ls := 0
	found_start := false
	found_end := false

	for {
		le := ls
		for le < n && src[le] != '\n' {
			le += 1
		}
		content_end := le
		if content_end > ls && src[content_end - 1] == '\r' {
			content_end -= 1
		}

		if cur_line == rng.start_line {
			off, ok := col_to_offset(src, ls, content_end, rng.start_col, clamp_past_end = false)
			if !ok {
				return 0, 0, .Out_Of_Range
			}
			start_off = off
			found_start = true
		}
		if cur_line == rng.end_line {
			off, _ := col_to_offset(src, ls, content_end, rng.end_col, clamp_past_end = true)
			end_off = off
			found_end = true
		}
		if found_start && found_end {
			break
		}
		if le >= n {
			break
		}
		ls = le + 1
		cur_line += 1
	}

	if !found_start || !found_end {
		return 0, 0, .Out_Of_Range
	}
	if end_off < start_off {
		end_off = start_off
	}
	return start_off, end_off, .None
}

// Maps 1-based UTF-8 codepoint column `col` on line `src[ls:content_end]` to a byte offset.
// Column `line_chars + 1` (the end-of-line position) is always valid.
@(private = "file")
col_to_offset :: proc "contextless" (src: []u8, ls, content_end: int, col: u32, clamp_past_end: bool) -> (off: u64, ok: bool) {
	target := col - 1
	seen := u32(0)
	i := ls
	for i < content_end && seen < target {
		// Advance one UTF-8 codepoint (1 lead byte + continuation bytes 0b10xxxxxx).
		i += 1
		for i < content_end && (src[i] & 0xc0) == 0x80 {
			i += 1
		}
		seen += 1
	}
	if seen < target && !clamp_past_end {
		return 0, false
	}
	return u64(i), true
}

@(private = "file")
range_line_indent :: proc "contextless" (src: []u8, pos: u64) -> []u8 {
	ls := edit.line_start(src, pos)
	p := ls
	for p < u64(len(src)) && is_hws(src[p]) {
		p += 1
	}
	return src[ls:p]
}

@(private = "file")
reindent_lines :: proc(out: ^[dynamic]u8, text: []u8, base_indent: []u8, eol: string, indent_first_line: bool) -> runtime.Allocator_Error {
	i := 0
	line_idx := 0
	for i < len(text) {
		nl := bytes.index_byte(text[i:], '\n')
		line_end := (i + nl) if nl >= 0 else len(text)
		content_end := line_end
		if content_end > i && text[content_end - 1] == '\r' {
			content_end -= 1
		}
		line := text[i:content_end]
		if (line_idx > 0 || indent_first_line) && len(line) > 0 && len(base_indent) > 0 {
			append(out, ..base_indent) or_return
		}
		append(out, ..line) or_return
		if nl >= 0 {
			append(out, eol) or_return
			i = line_end + 1
		} else {
			break
		}
		line_idx += 1
	}
	return nil
}

@(private = "file")
trim_trailing_eols :: proc "contextless" (b: []u8) -> []u8 {
	end := len(b)
	for end > 0 && (b[end - 1] == '\n' || b[end - 1] == '\r') {
		end -= 1
	}
	return b[:end]
}

@(private = "file")
has_comment_bytes :: proc "contextless" (b: []u8, fam: Family) -> bool {
	#partial switch fam {
	case .Json:
		return bytes.index_byte(b, '/') >= 0
	case .Yaml, .Toml, .Dotenv:
		return bytes.index_byte(b, '#') >= 0
	case .Ini:
		return bytes.index_byte(b, '#') >= 0 || bytes.index_byte(b, ';') >= 0
	case .Hcl:
		return bytes.index_byte(b, '#') >= 0 || bytes.index_byte(b, '/') >= 0
	}
	return false
}

@(private = "file")
expand_html_item_hi :: proc "contextless" (doc: ^tape.Document, it: ^Range_Item) {
	if doc.nodes[it.vn].kind != .Object {
		return
	}
	// HTML5 containers like `<html>` and `<body>` may record `close_end` at the open tag;
	// expand `v_hi`/`item_hi` to cover all descendant spans inside `it.vn`.
	end_idx := tape.node_after(doc, it.vn)
	for idx := it.vn + 1; idx < end_idx; idx += 1 {
		if dlo, dhi, dok := edit.node_byte_span(doc, idx); dok {
			if dhi > it.v_hi { it.v_hi = dhi }
			if dlo > it.v_hi { it.v_hi = dlo }
		}
	}
	if it.v_hi > it.item_hi {
		it.item_hi = it.v_hi
	}
}

@(private = "file")
item_span_for_child :: proc(doc: ^tape.Document, fam: Family, kn, vn: tape.Node_Index) -> (it: Range_Item, ok: bool) {
	vlo, vhi, vok := edit.node_byte_span(doc, vn)
	if !vok {
		if fam == .Html && doc.nodes[vn].kind == .Object && tape.child_count(doc, vn, doc.nodes[vn]) > 0 {
			vlo, vhi, vok = 0, u64(len(doc.src)), true
		} else {
			return {}, false
		}
	}
	it = Range_Item{
		kn        = kn,
		vn        = vn,
		v_lo      = vlo,
		v_hi      = vhi,
		item_lo   = vlo,
		item_hi   = vhi,
		is_member = kn != tape.NO_NODE,
	}
	if kn != tape.NO_NODE && !tape.is_text_key(doc.nodes[kn]) {
		klo, khi, kok := edit.node_byte_span(doc, kn)
		if kok && khi > klo {
			it.k_lo, it.k_hi = klo, khi
			it.item_lo = min(klo, vlo)
			it.item_hi = max(khi, vhi)
		}
	}
	// For HTML/XML elements, `k.lo`/`v.lo` may point at the tag name right after `<`; include the `<`.
	if (fam == .Html || fam == .Xml) && it.item_lo > 0 && doc.src[it.item_lo - 1] == '<' {
		it.item_lo -= 1
	}
	// For TOML/INI `[section]` headers, include the `[` header line start when `v_lo` points inside/after `[header]`.
	if (fam == .Toml || fam == .Ini) && doc.nodes[vn].kind == .Object && tape.style(doc, vn) == .Block {
		ls := edit.line_start(doc.src, it.item_lo)
		p := ls
		for p < u64(len(doc.src)) && is_hws(doc.src[p]) { p += 1 }
		if p < u64(len(doc.src)) && doc.src[p] == '[' {
			it.item_lo = p
		}
	}
	return it, true
}

@(private = "file")
collect_overlapping_children :: proc(
	doc: ^tape.Document,
	fam: Family,
	parent: tape.Node_Index,
	eff_lo, eff_hi: u64,
	allocator: runtime.Allocator,
) -> (all_count: int, hits: [dynamic]Range_Item, err: runtime.Allocator_Error) {
	hits_buf := make([dynamic]Range_Item, 0, 8, allocator) or_return
	defer if err != nil { delete(hits_buf) }
	rd := tape.Reader{doc = doc}
	c, p, cerr := tape.children(rd, parent, allocator)
	if cerr != nil {
		return 0, nil, .Out_Of_Memory
	}
	defer tape.destroy_children(&c)
	if p != .Found {
		return 0, hits_buf, nil
	}
	for {
		kn, vn, np := tape.next_child(rd, &c)
		if np != .Found { break }
		all_count += 1
		it, ok := item_span_for_child(doc, fam, kn, vn)
		if !ok { continue }
		if it.item_lo >= eff_hi { continue }
		if fam == .Html && doc.nodes[vn].kind == .Object && it.item_hi <= eff_lo {
			if end_idx := tape.node_after(doc, vn); end_idx > vn + 1 {
				last := end_idx - 1
				last_pos := doc.nodes[last].lo
				if dlo, dhi, dok := edit.node_byte_span(doc, last); dok {
					last_pos = max(dlo, dhi)
				}
				if last_pos > it.v_hi {
					expand_html_item_hi(doc, &it)
				}
			}
		}
		if it.item_lo < eff_hi && it.item_hi > eff_lo {
			append(&hits_buf, it) or_return
		}
	}
	return all_count, hits_buf, nil
}

@(private = "file")
is_strictly_inside_container :: proc "contextless" (doc: ^tape.Document, fam: Family, it: Range_Item, eff_lo, eff_hi: u64) -> bool {
	nd := doc.nodes[it.vn]
	if nd.kind < .Array { return false }
	// For TOML/INI `[section]` tables, always descend when the selection lies after the header line.
	if (fam == .Toml || fam == .Ini) && nd.kind == .Object && tape.style(doc, it.vn) == .Block {
		hdr_nl := edit.next_line(doc.src, it.item_lo)
		return eff_lo >= hdr_nl && eff_hi <= it.item_hi
	}
	// For XML/HTML elements, descend if selection starts past the open tag name and stays within `v_hi`.
	if fam == .Xml || fam == .Html {
		return eff_lo > it.v_lo && eff_hi <= it.v_hi
	}
	// For JSON/YAML/HCL/TOML-inline containers, descend if selection is strictly inside the container bounds.
	if fam == .Yaml && tape.style(doc, it.vn) != .Flow {
		// Block YAML mapping/sequence: descend if the selection starts at or after the first child (past the key line).
		if it.is_member {
			key_nl := edit.next_line(doc.src, it.k_lo)
			return eff_lo >= key_nl && eff_hi <= it.v_hi
		}
		return eff_lo >= it.v_lo && eff_hi <= it.v_hi
	}
	return eff_lo > it.v_lo && eff_hi < it.v_hi
}

@(private = "file")
build_value_splice :: proc(
	doc: ^tape.Document,
	sp: Spec,
	fam: Family,
	it: Range_Item,
	eff_lo: u64,
	wopts: ops_write.Options,
	eol: string,
	splices: ^[dynamic]edit.Splice,
	owned_bufs: ^[dynamic][dynamic]u8,
	dropped: ^tape.Facts,
	scratch: runtime.Allocator,
) -> (ok: bool, err: Format_Error) {
	src := doc.src
	anchor_lo := it.k_lo if it.is_member else it.v_lo
	base_indent := range_line_indent(src, anchor_lo)

	sub_wopts := wopts
	sub_wopts.node = it.vn
	sub_wopts.framing = .None

	// Suppress comment facts attached to `it.vn` that lie before `it.v_lo` (e.g. a head comment before the key
	// or an inline `# keep` on `a: # keep\n  x: 1`), since bytes before `it.v_lo` remain untouched in `src`.
	write_doc := doc
	sub_doc: tape.Document
	filtered_facts: [dynamic]tape.Fact
	defer delete(filtered_facts)
	if it.is_member && len(doc.facts) > 0 {
		has_outside_fact := false
		for bf in tape.facts_of(doc, it.vn) {
			if (bf.kind == .Comment || bf.kind == .Comment_Inline || bf.kind == .Comment_Foot) && bf.lo < it.v_lo {
				has_outside_fact = true
				break
			}
		}
		if has_outside_fact {
			ff_err: runtime.Allocator_Error
			filtered_facts, ff_err = make([dynamic]tape.Fact, 0, len(doc.facts), scratch)
			if ff_err != nil {
				return false, ops_write.Error(ff_err)
			}
			for bf in doc.facts {
				if bf.node == it.vn && (bf.kind == .Comment || bf.kind == .Comment_Inline || bf.kind == .Comment_Foot) && bf.lo < it.v_lo {
					continue
				}
				if _, aerr := append(&filtered_facts, bf); aerr != nil {
					return false, ops_write.Error(aerr)
				}
			}
			sub_doc = doc^
			sub_doc.facts = filtered_facts[:]
			write_doc = &sub_doc
		}
	}

	raw_fmt, sub_drop, werr := write(write_doc, sp, sub_wopts, scratch)
	if werr != nil {
		return false, werr
	}
	defer delete(raw_fmt, scratch)
	dropped^ += sub_drop
	trimmed := trim_trailing_eols(raw_fmt)

	// YAML mapping value becoming a multi-line block collection/scalar on a `key: ...` line.
	if fam == .Yaml && it.is_member && len(trimmed) > 0 {
		is_multiline := bytes.index_byte(trimmed, '\n') >= 0
		starts_block := is_multiline && trimmed[0] != '{' && trimmed[0] != '[' && trimmed[0] != '"' && trimmed[0] != '\'' && trimmed[0] != '|' && trimmed[0] != '>'
		if starts_block {
			// Find the `:` after key `it.k_hi` on the key line.
			colon := it.k_hi
			for colon < it.v_lo && src[colon] != ':' { colon += 1 }
			if colon < it.v_lo && src[colon] == ':' {
				between := src[colon + 1 : it.v_lo]
				if !has_comment_bytes(between, fam) {
					ind_step := int(wopts.indent) if wopts.indent > 0 else 2
					child_indent, ci_err := make([dynamic]u8, 0, len(base_indent) + ind_step, scratch)
					if ci_err != nil {
						return false, ops_write.Error(ci_err)
					}
					defer delete(child_indent)
					if _, aerr := append(&child_indent, ..base_indent); aerr != nil {
						return false, ops_write.Error(aerr)
					}
					if wopts.tab {
						if _, aerr := append(&child_indent, '\t'); aerr != nil {
							return false, ops_write.Error(aerr)
						}
					} else {
						for _ in 0 ..< ind_step {
							if _, aerr := append(&child_indent, ' '); aerr != nil {
								return false, ops_write.Error(aerr)
							}
						}
					}
					buf, buf_err := make([dynamic]u8, 0, len(trimmed) + len(child_indent) * 4 + 4, scratch)
					if buf_err != nil {
						return false, ops_write.Error(buf_err)
					}
					pushed := false
					defer if !pushed { delete(buf) }
					if _, aerr := append(&buf, eol); aerr != nil {
						return false, ops_write.Error(aerr)
					}
					if rerr := reindent_lines(&buf, trimmed, child_indent[:], eol, indent_first_line = true); rerr != nil {
						return false, ops_write.Error(rerr)
					}
					vhi := it.v_hi
					for vhi > colon + 1 && (src[vhi - 1] == '\n' || src[vhi - 1] == '\r') {
						vhi -= 1
					}
					if _, aerr := append(splices, edit.Splice{lo = colon + 1, hi = vhi, text = buf[:], seq = len(splices), base_node = it.vn}); aerr != nil {
						return false, ops_write.Error(aerr)
					}
					if _, aerr := append(owned_bufs, buf); aerr != nil {
						pop(splices)
						return false, ops_write.Error(aerr)
					}
					pushed = true
					return true, nil
				}
			}
		}
	}

	// Normalize key-value separator for JSON/JSONC/JSON5/YAML when the range covers the key too.
	if it.is_member && eff_lo <= it.k_hi && it.k_hi < it.v_lo {
		if fam == .Json || fam == .Yaml {
			sep_slice := src[it.k_hi:it.v_lo]
			if !has_comment_bytes(sep_slice, fam) {
				want_sep := ":" if (fam == .Json && wopts.indent == 0 && !wopts.tab) else ": "
				if string(sep_slice) != want_sep {
					if _, aerr := append(splices, edit.Splice{lo = it.k_hi, hi = it.v_lo, text = transmute([]u8)want_sep, seq = len(splices), base_node = it.kn}); aerr != nil {
						return false, ops_write.Error(aerr)
					}
				}
			}
		}
	}

	val_indent := base_indent
	if it.is_member && it.k_hi < it.v_lo && bytes.index_byte(src[it.k_hi:it.v_lo], '\n') >= 0 {
		val_indent = range_line_indent(src, it.v_lo)
	}
	buf, buf_err := make([dynamic]u8, 0, len(trimmed) + 32, scratch)
	if buf_err != nil {
		return false, ops_write.Error(buf_err)
	}
	pushed := false
	defer if !pushed { delete(buf) }
	if rerr := reindent_lines(&buf, trimmed, val_indent, eol, indent_first_line = false); rerr != nil {
		return false, ops_write.Error(rerr)
	}
	vhi := it.v_hi
	if fam == .Yaml {
		for vhi > it.v_lo && (src[vhi - 1] == '\n' || src[vhi - 1] == '\r') {
			vhi -= 1
		}
	}
	if _, aerr := append(splices, edit.Splice{lo = it.v_lo, hi = vhi, text = buf[:], seq = len(splices), base_node = it.vn}); aerr != nil {
		return false, ops_write.Error(aerr)
	}
	if _, aerr := append(owned_bufs, buf); aerr != nil {
		pop(splices)
		return false, ops_write.Error(aerr)
	}
	pushed = true
	return true, nil
}

@(private = "file")
build_standalone_item_splice :: proc(
	doc: ^tape.Document,
	sp: Spec,
	fam: Family,
	it: Range_Item,
	ro: tape.Options,
	wopts: ops_write.Options,
	eol: string,
	splices: ^[dynamic]edit.Splice,
	owned_bufs: ^[dynamic][dynamic]u8,
	dropped: ^tape.Facts,
	scratch: runtime.Allocator,
) -> (ok: bool, err: Format_Error) {
	src := doc.src
	lo := it.item_lo
	hi := it.item_hi
	for hi > lo && (src[hi - 1] == '\n' || src[hi - 1] == '\r') {
		hi -= 1
	}
	if hi <= lo {
		return false, nil
	}
	sub_src := src[lo:hi]
	sub_sp := spec_of_id(.Html_Fragment) if fam == .Html else sp
	sub_doc, berr := build(sub_src, sub_sp, ro, scratch)
	if berr != nil {
		return false, nil
	}
	defer tape.destroy_document(&sub_doc)

	sub_wopts := wopts
	sub_wopts.node = tape.ROOT
	sub_wopts.framing = .None
	raw_fmt, sub_drop, werr := write(&sub_doc, sub_sp, sub_wopts, scratch)
	if werr != nil {
		return false, nil
	}
	defer delete(raw_fmt, scratch)
	dropped^ += sub_drop
	trimmed := trim_trailing_eols(raw_fmt)

	base_indent := range_line_indent(src, lo)
	buf, buf_err := make([dynamic]u8, 0, len(trimmed) + 32, scratch)
	if buf_err != nil {
		return false, ops_write.Error(buf_err)
	}
	pushed := false
	defer if !pushed { delete(buf) }
	if rerr := reindent_lines(&buf, trimmed, base_indent, eol, indent_first_line = false); rerr != nil {
		return false, ops_write.Error(rerr)
	}
	if _, aerr := append(splices, edit.Splice{lo = lo, hi = hi, text = buf[:], seq = len(splices), base_node = it.vn}); aerr != nil {
		return false, ops_write.Error(aerr)
	}
	if _, aerr := append(owned_bufs, buf); aerr != nil {
		pop(splices)
		return false, ops_write.Error(aerr)
	}
	pushed = true
	return true, nil
}

// Formats only the minimal syntax node(s) covering the 1-based line:col range `rng`
// in `src` (of format `sp`) and splices the formatted bytes back into `src`, keeping
// every byte outside the formatted node(s) 100% untouched.
@(require_results)
format_range :: proc(
	src: []u8,
	sp: Spec,
	rng: Range_Spec,
	ro := tape.Options{},
	wopts := ops_write.Options{},
	allocator := context.allocator,
) -> (out: []u8, dropped: tape.Facts, rerr: Range_Error_Kind, err: Format_Error) {
	e, ok := entry_of_spec(sp)
	if !ok || e.binary || e.tabular || .Columnar_Buffered_Write in e.caps {
		return nil, {}, .Unsupported_Format, nil
	}

	start_off, end_off, oerr := resolve_range_offsets(src, rng)
	if oerr != .None {
		return nil, {}, oerr, nil
	}

	doc, berr := build(src, sp, ro, allocator)
	if berr != nil {
		return nil, {}, .None, berr
	}
	defer tape.destroy_document(&doc)

	if len(doc.nodes) == 0 {
		cp, cerr := slice.clone(src, allocator)
		if cerr != nil { return nil, {}, .None, ops_write.Error(cerr) }
		return cp, {}, .None, nil
	}

	eff_lo, eff_hi := start_off, end_off
	if eff_lo == eff_hi {
		if eff_lo < u64(len(src)) && is_ascii_ws(src[eff_lo]) {
			cp, cerr := slice.clone(src, allocator)
			if cerr != nil { return nil, {}, .None, ops_write.Error(cerr) }
			return cp, {}, .None, nil
		}
		eff_hi = min(eff_lo + 1, u64(len(src)))
	} else {
		for eff_lo < eff_hi && is_ascii_ws(src[eff_lo]) {
			eff_lo += 1
		}
		for eff_hi > eff_lo && is_ascii_ws(src[eff_hi - 1]) {
			eff_hi -= 1
		}
		if eff_hi > eff_lo && src[eff_hi - 1] == ',' && (e.family == .Json || e.family == .Toml || e.family == .Hcl) {
			eff_hi -= 1
			for eff_hi > eff_lo && is_ascii_ws(src[eff_hi - 1]) {
				eff_hi -= 1
			}
		}
	}
	if eff_lo >= eff_hi {
		cp, cerr := slice.clone(src, allocator)
		if cerr != nil { return nil, {}, .None, ops_write.Error(cerr) }
		return cp, {}, .None, nil
	}

	// Format entire document helper (used when range covers root or as safe syntax fallback).
	format_whole_doc :: proc(
		doc: ^tape.Document,
		src: []u8,
		sp: Spec,
		wopts: ops_write.Options,
		allocator: runtime.Allocator,
	) -> (res: []u8, drop: tape.Facts, ferr: Format_Error) {
		whole_wopts := wopts
		whole_wopts.node = tape.ROOT
		wbytes, wdrop, werr := write(doc, sp, whole_wopts, allocator)
		if werr != nil {
			return nil, wdrop, werr
		}
		had_trailing_nl := len(src) > 0 && src[len(src) - 1] == '\n'
		if had_trailing_nl && (len(wbytes) == 0 || wbytes[len(wbytes) - 1] != '\n') {
			eol := edit.detect_eol(src)
			with_nl, aerr := make([]u8, len(wbytes) + len(eol), allocator)
			if aerr != nil {
				delete(wbytes, allocator)
				return nil, wdrop, ops_write.Error(aerr)
			}
			copy(with_nl, wbytes)
			copy(with_nl[len(wbytes):], eol)
			delete(wbytes, allocator)
			wbytes = with_nl
		}
		return wbytes, wdrop, nil
	}

	root_lo, root_hi, has_root_span := edit.node_byte_span(&doc, tape.ROOT)
	if has_root_span && root_hi > root_lo && eff_lo <= root_lo && eff_hi >= root_hi {
		wbytes, wdrop, werr := format_whole_doc(&doc, src, sp, wopts, allocator)
		return wbytes, wdrop, .None, werr
	}

	eol := edit.detect_eol(src)
	use_value_writer := e.family == .Json || e.family == .Yaml

	// Descend to the smallest enclosing container whose children overlap `[eff_lo, eff_hi)`.
	cur := tape.ROOT
	cur_item := Range_Item{vn = tape.ROOT, v_lo = root_lo, v_hi = root_hi, item_lo = root_lo, item_hi = root_hi}
	targets: [dynamic]Range_Item
	targets.allocator = allocator
	defer delete(targets)

	for {
		if doc.nodes[cur].kind < .Array {
			if cur == tape.ROOT && has_root_span && (eff_hi <= root_lo || eff_lo >= root_hi) {
				cp, cerr := slice.clone(src, allocator)
				if cerr != nil { return nil, {}, .None, ops_write.Error(cerr) }
				return cp, {}, .None, nil
			}
			if _, aerr := append(&targets, cur_item); aerr != nil {
				return nil, {}, .None, ops_write.Error(aerr)
			}
			break
		}
		all_n, hits, herr := collect_overlapping_children(&doc, e.family, cur, eff_lo, eff_hi, allocator)
		if herr != nil {
			return nil, {}, .None, ops_write.Error(herr)
		}
		if len(hits) == 0 {
			delete(hits)
			if cur == tape.ROOT {
				cp, cerr := slice.clone(src, allocator)
				if cerr != nil { return nil, {}, .None, ops_write.Error(cerr) }
				return cp, {}, .None, nil
			}
			if _, aerr := append(&targets, cur_item); aerr != nil {
				return nil, {}, .None, ops_write.Error(aerr)
			}
			break
		}
		if len(hits) == 1 {
			only := hits[0]
			delete(hits)
			if e.family == .Html {
				expand_html_item_hi(&doc, &only)
			}
			if is_strictly_inside_container(&doc, e.family, only, eff_lo, eff_hi) {
				cur = only.vn
				cur_item = only
				continue
			}
			// For TOML/INI block sections where the user selected lines inside the section, descend if header not selected;
			// if header IS selected, formatting standalone section works cleanly.
			if _, aerr := append(&targets, only); aerr != nil {
				return nil, {}, .None, ops_write.Error(aerr)
			}
			break
		}
		// Multiple children overlap `[eff_lo, eff_hi)`.
		if cur != tape.ROOT && len(hits) == all_n && use_value_writer {
			delete(hits)
			if _, aerr := append(&targets, cur_item); aerr != nil {
				return nil, {}, .None, ops_write.Error(aerr)
			}
			break
		}
		targets = hits
		if e.family == .Html {
			for &it in targets {
				expand_html_item_hi(&doc, &it)
			}
		}
		break
	}

	splices, sp_err := make([dynamic]edit.Splice, 0, len(targets) * 2, allocator)
	if sp_err != nil {
		return nil, {}, .None, ops_write.Error(sp_err)
	}
	defer delete(splices)
	owned_bufs, ob_err := make([dynamic][dynamic]u8, 0, len(targets) * 2, allocator)
	if ob_err != nil {
		return nil, {}, .None, ops_write.Error(ob_err)
	}
	defer {
		for b in owned_bufs { delete(b) }
		delete(owned_bufs)
	}

	all_spliced := true
	for it in targets {
		if it.vn == tape.ROOT {
			all_spliced = false
			break
		}
		if use_value_writer {
			sok, serr := build_value_splice(&doc, sp, e.family, it, eff_lo, wopts, eol, &splices, &owned_bufs, &dropped, allocator)
			if serr != nil { return nil, dropped, .None, serr }
			if !sok { all_spliced = false; break }
		} else {
			sok, serr := build_standalone_item_splice(&doc, sp, e.family, it, ro, wopts, eol, &splices, &owned_bufs, &dropped, allocator)
			if serr != nil { return nil, dropped, .None, serr }
			if !sok { all_spliced = false; break }
		}
	}

	if e.family == .Yaml && len(doc.facts) > 0 {
		for f in doc.facts {
			if f.kind in (tape.Facts{.Tag, .Tag_Number, .Anchor, .Alias}) && uint(f.node) < uint(len(doc.nodes)) && doc.nodes[f.node].role == .Key {
				dropped += {f.kind}
			}
		}
	}

	if !all_spliced || len(splices) == 0 {
		wbytes, wdrop, werr := format_whole_doc(&doc, src, sp, wopts, allocator)
		return wbytes, wdrop + dropped, .None, werr
	}

	spliced, recs, rewr, aerr := edit.apply_splices(src, splices[:], allocator)
	if aerr != nil {
		// Fall back cleanly to whole-document format on overlapping splice edge cases.
		if _, is_oom := aerr.(runtime.Allocator_Error); is_oom {
			return nil, dropped, .None, ops_write.Error(runtime.Allocator_Error.Out_Of_Memory)
		}
		wbytes, wdrop, werr := format_whole_doc(&doc, src, sp, wopts, allocator)
		return wbytes, wdrop, .None, werr
	}
	delete(recs, allocator)
	delete(rewr, allocator)

	// Validate spliced output to guarantee syntactic soundness across every format.
	// HTML `validate` is strict (e.g. rejects missing `<!DOCTYPE html>`), whereas `build` matches
	// the exact acceptance rules used when parsing `src`.
	verr: tape.Error
	if e.family == .Html {
		chk: tape.Document
		chk, verr = build(spliced, sp, ro, allocator)
		if verr == nil {
			tape.destroy_document(&chk)
		}
	} else {
		verr = validate(spliced, sp, ro, allocator)
	}
	if verr != nil {
		delete(spliced, allocator)
		wbytes, wdrop, werr := format_whole_doc(&doc, src, sp, wopts, allocator)
		return wbytes, wdrop, .None, werr
	}

	return spliced, dropped, .None, nil
}
