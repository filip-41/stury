package engine

import "base:runtime"
import "core:bytes"
import "core:slice"
import "stury:formats/hcl"
import "stury:lib/base/kernel"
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

@(private)
Range_Item :: edit.Style_Item

@(private) is_ascii_ws :: #force_inline proc "contextless" (b: u8) -> bool { return kernel.is_ws(b) }
@(private) is_hws :: #force_inline proc "contextless" (b: u8) -> bool { return b == ' ' || b == '\t' }

@(private = "file")
trim_eol_end :: #force_inline proc "contextless" (src: []u8, lo, hi: u64) -> u64 {
	return lo + u64(len(trim_trailing_eols(src[lo:hi])))
}

@(private = "file")
fits_inline_80 :: proc "contextless" (src: []u8, line_pos, span_lo, span_hi: u64, formatted: []u8) -> bool {
	le := trim_eol_end(src, span_hi, edit.next_line(src, span_hi))
	return bytes.index_byte(src[span_lo:span_hi], '\n') < 0 && bytes.index_byte(formatted, '\n') < 0 &&
		line_byte_col(src, line_pos) + utf8_cols(formatted) + utf8_cols(src[span_hi:le]) <= 80
}

@(private = "file")
clone_trimmed_buf :: proc(raw: []u8, scratch: runtime.Allocator) -> (out: [dynamic]u8, err: runtime.Allocator_Error) {
	trimmed := trim_trailing_eols(raw)
	out = make([dynamic]u8, len(trimmed), scratch) or_return
	copy(out[:], trimmed)
	return out, nil
}

@(private = "file")
reindent_and_push_splice :: proc(
	splices: ^[dynamic]edit.Splice,
	owned: ^[dynamic][dynamic]u8,
	lo, hi: u64,
	vn: tape.Node_Index,
	fam: Family,
	text, indent: []u8,
	style: Range_Style,
	align_eq: bool,
	scratch: runtime.Allocator,
) -> Format_Error {
	buf, buf_err := make([dynamic]u8, 0, len(text) + 32, scratch)
	if buf_err != nil { return ops_write.Error(buf_err) }
	pushed := false
	defer if !pushed { delete(buf) }
	if rerr := reindent_lines(&buf, fam, text, indent, style.eol, false); rerr != nil {
		return ops_write.Error(rerr)
	}
	if align_eq {
		if aerr := apply_member_alignment(&buf, indent, style.align_col, scratch); aerr != nil {
			return ops_write.Error(aerr)
		}
	}
	if aerr := push_owned_splice(splices, owned, lo, hi, buf, vn); aerr != nil {
		return ops_write.Error(aerr)
	}
	pushed = true
	return nil
}

@(private = "file")
col_to_offset :: proc "contextless" (src: []u8, ls, content_end: int, col: u32, clamp_past_end: bool) -> (u64, bool) {
	i, c := ls, u32(1)
	for c < col && i < content_end {
		i += 1
		for i < content_end && (src[i] & 0xc0) == 0x80 { i += 1 }
		c += 1
	}
	if c < col { return u64(content_end) if clamp_past_end else 0, clamp_past_end }
	return u64(i), true
}

// Converts a 1-based `(line, col)` range (UTF-8 codepoint columns) into half-open byte offsets `[start_off, end_off)`.
@(private = "file")
resolve_range_offsets :: proc "contextless" (src: []u8, rng: Range_Spec) -> (start_off, end_off: u64, rerr: Range_Error_Kind) {
	if rng.start_line == 0 || rng.start_col == 0 || rng.end_line == 0 || rng.end_col == 0 { return 0, 0, .Invalid_Range }
	if rng.start_line > rng.end_line || (rng.start_line == rng.end_line && rng.start_col > rng.end_col) { return 0, 0, .Invalid_Range }
	n, cur_line, ls, found_start, found_end := len(src), u32(1), 0, false, false
	for {
		le := ls
		for le < n && src[le] != '\n' { le += 1 }
		ce := le - 1 if (le > ls && src[le - 1] == '\r') else le
		if cur_line == rng.start_line {
			ok: bool
			start_off, ok = col_to_offset(src, ls, ce, rng.start_col, false)
			if !ok { return 0, 0, .Out_Of_Range }
			found_start = true
		}
		if cur_line == rng.end_line {
			end_off, _ = col_to_offset(src, ls, ce, rng.end_col, true)
			found_end = true
		}
		if (found_start && found_end) || le >= n { break }
		ls = le + 1
		cur_line += 1
	}
	if !found_start || !found_end { return 0, 0, .Out_Of_Range }
	if end_off < start_off { end_off = start_off }
	return start_off, end_off, .None
}

// Re-indents `text` lines while preserving C-style `/* ... */` continuations (JSON/HCL)
// and verbatim multiline bodies (TOML `"""`/`'''` and HCL `<<EOF`/`<<-EOF` heredocs).
@(private = "file")
reindent_lines :: proc(out: ^[dynamic]u8, fam: Family, text, base_indent: []u8, eol: string, indent_first: bool) -> runtime.Allocator_Error {
	syn := RANGE_SYNTAX[fam]
	c_comments := .C_Comments in syn
	i := 0
	line_idx := 0
	in_blk := false
	verbatim_until := -1
	for i < len(text) {
		nl := bytes.index_byte(text[i:], '\n')
		line_end := (i + nl) if nl >= 0 else len(text)
		ce := line_end - 1 if (line_end > i && text[line_end - 1] == '\r') else line_end
		line := text[i:ce]
		in_verbatim := i < verbatim_until
		if (line_idx > 0 || indent_first) && !in_blk && !in_verbatim && len(line) > 0 && len(base_indent) > 0 {
			append(out, ..base_indent) or_return
		}
		append(out, ..(text[i:line_end] if in_verbatim else line)) or_return
		if c_comments || fam == .Toml || fam == .Lua {
			j := max(0, verbatim_until - i) if in_verbatim else 0
			for j < len(line) {
				b := line[j]
				if in_blk {
					if b == '*' && j + 1 < len(line) && line[j + 1] == '/' {
						in_blk = false
						j += 1
					}
					j += 1
					continue
				}
				if .Hash_Comments in syn && b == '#' {
					break
				}
				if c_comments && b == '/' && j + 1 < len(line) {
					if line[j + 1] == '/' { break }
					if line[j + 1] == '*' {
						in_blk = true
						j += 2
						continue
					}
				}
				if fam == .Lua && b == '-' && j + 1 < len(line) && line[j + 1] == '-' {
					if j + 2 < len(line) && line[j + 2] == '[' {
						if end, matched := scan_lua_long_close(text, i + j + 2); matched {
							if end > line_end {
								verbatim_until = end
								break
							}
							j = end - i
							continue
						}
					}
					break
				}
				if fam == .Lua && b == '[' {
					if end, matched := scan_lua_long_close(text, i + j); matched {
						if end > line_end {
							verbatim_until = end
							break
						}
						j = end - i
						continue
					}
				}
				if fam == .Lua && (b == '"' || b == '\'') {
					end := scan_quote_close(text, i + j, .Lua)
					j = min(len(line), end - i + 1)
					continue
				}
				if fam == .Hcl && b == '<' && j + 1 < len(line) && line[j + 1] == '<' {
					if end, matched := hcl.skip_heredoc(text, i + j, true); matched {
						verbatim_until = end
						break
					}
				}
				if fam == .Toml && (b == '"' || b == '\'') {
					if j + 2 < len(line) && line[j + 1] == b && line[j + 2] == b {
						end := scan_toml_multiline_close(text, i + j)
						if end > line_end {
							verbatim_until = end
							break
						}
						j = end - i
						continue
					}
					end := scan_quote_close(text, i + j, .Toml)
					j = min(len(line), end - i + 1)
					continue
				}
				if c_comments && (b == '"' || (b == '\'' && fam != .Hcl)) {
					end := scan_quote_close(text, i + j, fam)
					if end > line_end {
						break
					}
					j = end - i + 1
					continue
				}
				j += 1
			}
		}
		if nl < 0 { break }
		append(out, "\n" if in_verbatim else eol) or_return
		i = line_end + 1
		line_idx += 1
	}
	return nil
}

@(private = "file")
only_colon_and_ws :: proc "contextless" (b: []u8) -> bool {
	seen_colon := false
	for c in b {
		if c == ':' && !seen_colon {
			seen_colon = true
		} else if !is_ascii_ws(c) {
			return false
		}
	}
	return true
}

@(private = "file")
is_ascii_bytes :: proc "contextless" (b: []u8) -> bool {
	for c in b {
		if c >= 0x80 { return false }
	}
	return true
}

@(private = "file")
trim_trailing_eols :: proc "contextless" (b: []u8) -> []u8 {
	end := len(b)
	for end > 0 && (b[end - 1] == '\n' || b[end - 1] == '\r') { end -= 1 }
	return b[:end]
}

@(private)
has_comment_bytes :: proc "contextless" (b: []u8, fam: Family) -> bool {
	return edit.has_comment_bytes(b, RANGE_SYNTAX[fam])
}

@(private = "file")
push_owned_splice :: proc(splices: ^[dynamic]edit.Splice, owned: ^[dynamic][dynamic]u8, lo, hi: u64, buf: [dynamic]u8, node: tape.Node_Index) -> runtime.Allocator_Error {
	append(splices, edit.Splice{lo = lo, hi = hi, text = buf[:], seq = len(splices), base_node = node}) or_return
	if _, err := append(owned, buf); err != nil { pop(splices); return err }
	return nil
}

@(private = "file")
expand_html_item_hi :: proc "contextless" (doc: ^tape.Document, it: ^Range_Item) {
	if doc.nodes[it.vn].kind != .Object { return }
	end_idx := tape.node_after(doc, it.vn)
	for idx := it.vn + 1; idx < end_idx; idx += 1 {
		if dlo, dhi, dok := edit.node_byte_span(doc, idx); dok { it.v_hi = max(it.v_hi, max(dlo, dhi)) }
	}
	if it.v_hi > it.item_hi { it.item_hi = it.v_hi }
}

@(private)
item_span_for_child :: proc(doc: ^tape.Document, fam: Family, kn, vn: tape.Node_Index) -> (Range_Item, bool) {
	return edit.item_span_for_child(doc, range_style_spec(.Json, fam), kn, vn)
}

@(private = "file")
collect_overlapping_children :: proc(doc: ^tape.Document, fam: Family, parent: tape.Node_Index, eff_lo, eff_hi: u64, allocator: runtime.Allocator) -> (all_count: int, last_child: tape.Node_Index, hits: [dynamic]Range_Item, max_before_hi, min_after_lo: u64, err: runtime.Allocator_Error) {
	hits_buf := make([dynamic]Range_Item, 0, 8, allocator) or_return
	defer if err != nil { delete(hits_buf) }
	min_after_lo = max(u64)
	rd := tape.Reader{doc = doc}
	c, p, cerr := tape.children(rd, parent, allocator, .Group)
	if cerr != nil { return 0, tape.NO_NODE, nil, 0, max(u64), .Out_Of_Memory }
	defer tape.destroy_children(&c)
	if p != .Found { return 0, tape.NO_NODE, hits_buf, 0, max(u64), nil }
	for {
		kn, vn, np := tape.next_child(rd, &c, .Group)
		if np != .Found { break }
		all_count += 1; last_child = vn
		it, ok := item_span_for_child(doc, fam, kn, vn)
		if !ok { continue }
		if it.item_lo >= eff_hi {
			if it.item_lo < min_after_lo { min_after_lo = it.item_lo }
			continue
		}
		if fam == .Html && doc.nodes[vn].kind == .Object && it.item_hi <= eff_lo {
			if end_idx := tape.node_after(doc, vn); end_idx > vn + 1 {
				last := end_idx - 1; last_pos := doc.nodes[last].lo
				if dlo, dhi, dok := edit.node_byte_span(doc, last); dok { last_pos = max(dlo, dhi) }
				if last_pos > it.v_hi { expand_html_item_hi(doc, &it) }
			}
		}
		if it.item_hi <= eff_lo {
			if it.item_hi > max_before_hi { max_before_hi = it.item_hi }
			continue
		}
		append(&hits_buf, it) or_return
	}
	return all_count, last_child, hits_buf, max_before_hi, min_after_lo, nil
}

@(private = "file")
is_strictly_inside_container :: proc "contextless" (doc: ^tape.Document, fam: Family, it: Range_Item, eff_lo, eff_hi: u64) -> bool {
	nd := doc.nodes[it.vn]
	if nd.kind < .Array { return false }
	syn := RANGE_SYNTAX[fam]
	if .Block_Section in syn && nd.kind == .Object && tape.style(doc, it.vn) == .Block {
		return eff_lo >= edit.next_line(doc.src, it.item_lo) && eff_hi <= it.item_hi
	}
	if .Markup in syn { return eff_lo > it.v_lo && eff_hi <= it.v_hi }
	if fam == .Yaml && tape.style(doc, it.vn) != .Flow {
		if it.is_member { return eff_lo >= edit.next_line(doc.src, it.k_lo) && eff_hi <= it.v_hi }
		return eff_lo >= it.v_lo && eff_hi <= it.v_hi
	}
	return eff_lo > it.v_lo && eff_hi < it.v_hi
}

// Single-line-vs-broken width check for YAML flow containers (<= 80 UTF-8 cols on enclosing line).
@(private = "file")
write_with_width_check :: proc(write_doc: ^tape.Document, sp: Spec, fam: Family, vn: tape.Node_Index, src: []u8, v_lo, v_hi: u64, sub_wopts: ops_write.Options, style: Range_Style, scratch: runtime.Allocator) -> (buf: [dynamic]u8, dropped: tape.Facts, err: Format_Error) {
	is_yaml_flow := fam == .Yaml && write_doc.nodes[vn].kind >= .Array && tape.style(write_doc, vn) == .Flow
	opts := sub_wopts
	if is_yaml_flow {
		opts.indent = 0
		opts.tab = false
	}
	raw, drop, werr := write(write_doc, sp, opts, scratch)
	if werr != nil { return nil, drop, werr }
	out, berr := clone_trimmed_buf(raw, scratch)
	delete(raw, scratch)
	if berr != nil { return nil, drop, ops_write.Error(berr) }
	if is_yaml_flow && !fits_inline_80(src, v_lo, v_lo, v_hi, out[:]) {
		if br := break_inline_container(&out, fam, style, scratch); br != nil {
			delete(out)
			return nil, drop, ops_write.Error(br)
		}
	}
	return out, drop, nil
}

@(private = "file")
make_sub_wopts :: proc "contextless" (wopts: ops_write.Options, fam: Family, node: tape.Node_Index, style: Range_Style) -> ops_write.Options {
	sub := wopts
	sub.node = node
	sub.framing = .None
	if fam == .Properties || fam == .Dotenv {
		sub.tab = false
		sub.indent = 0
	} else if style.compact {
		sub.tab = false
		sub.indent = 0
	} else {
		sub.tab = (style.indent_char == '\t')
		sub.indent = style.indent_width
	}
	return sub
}

@(private = "file")
fact_outside_value_span :: proc "contextless" (bf: tape.Fact, it: Range_Item) -> bool {
	if bf.kind == .Comment || bf.kind == .Comment_Inline || bf.kind == .Comment_Foot {
		return bf.lo < it.v_lo || bf.lo >= it.v_hi
	}
	if bf.node == it.vn && (bf.kind == .Anchor || bf.kind == .Tag || bf.kind == .Tag_Number) {
		return bf.lo < it.v_lo
	}
	return false
}

@(private = "file")
build_value_splice :: proc(doc: ^tape.Document, sp: Spec, id: Format_Id, fam: Family, it: Range_Item, eff_lo: u64, cur_in_flow: bool, wopts: ops_write.Options, style: Range_Style, splices: ^[dynamic]edit.Splice, owned: ^[dynamic][dynamic]u8, dropped: ^tape.Facts, scratch: runtime.Allocator) -> (ok: bool, err: Format_Error) {
	src := doc.src
	col_buf: [256]u8 = ---
	base_indent: []u8
	base_indent_heap: []u8
	defer if len(base_indent_heap) > 0 { delete(base_indent_heap, scratch) }
	if it.is_member {
		base_indent = transmute([]u8)edit.line_indent(src, it.k_lo)
	} else {
		col := int(it.v_lo - edit.line_start(src, it.v_lo))
		if col <= len(col_buf) {
			base_indent = col_buf[:col]
		} else {
			bi, berr := make([]u8, col, scratch)
			if berr != nil { return false, ops_write.Error(berr) }
			base_indent_heap = bi
			base_indent = bi
		}
		for &c in base_indent { c = ' ' }
	}
	sub_wopts := make_sub_wopts(wopts, fam, it.vn, style)

	// Suppress facts in `[it.vn ..< node_after(it.vn))` that lie outside `[it.v_lo, it.v_hi)` (kept in `src`).
	write_doc := doc
	sub_doc: tape.Document
	filtered_facts: [dynamic]tape.Fact
	defer delete(filtered_facts)
	if len(doc.facts) > 0 {
		end_vn := tape.node_after(doc, it.vn)
		outside := false
		for idx := it.vn; idx < end_vn && !outside; idx += 1 {
			for bf in tape.facts_of(doc, idx) {
				if fact_outside_value_span(bf, it) {
					outside = true
					break
				}
			}
		}
		if outside {
			ff_err: runtime.Allocator_Error
			filtered_facts, ff_err = make([dynamic]tape.Fact, 0, len(doc.facts), scratch)
			if ff_err != nil { return false, ops_write.Error(ff_err) }
			for bf in doc.facts {
				if bf.node >= it.vn && bf.node < end_vn && fact_outside_value_span(bf, it) { continue }
				if _, aerr := append(&filtered_facts, bf); aerr != nil { return false, ops_write.Error(aerr) }
			}
			sub_doc = doc^
			sub_doc.facts = filtered_facts[:]
			write_doc = &sub_doc
		}
	}

	fmt_buf, sub_drop, werr := write_with_width_check(write_doc, sp, fam, it.vn, src, it.v_lo, it.v_hi, sub_wopts, style, scratch)
	if werr != nil { return false, werr }
	defer delete(fmt_buf)
	dropped^ += sub_drop

	// `lua.write` always prepends `"return "` for standalone Lua chunks; strip it for in-place value splices.
	if fam == .Lua && len(fmt_buf) >= 7 && string(fmt_buf[:7]) == "return " {
		copy(fmt_buf[:], fmt_buf[7:])
		resize(&fmt_buf, len(fmt_buf) - 7)
	}

	if (id == .Json5 || fam == .Yaml || fam == .Lua) && (style.quote != .Default || style.key_quote != .Default) {
		if qerr := normalize_quotes(&fmt_buf, id, fam, style, wopts.ascii, cur_in_flow, scratch, doc.nodes[it.vn].kind < .Array); qerr != nil {
			return false, ops_write.Error(qerr)
		}
	}
	if style.trailing_comma && node_allows_trailing_comma(doc, id, fam, it.vn) {
		if terr := apply_trailing_commas(&fmt_buf, id, fam, scratch); terr != nil { return false, ops_write.Error(terr) }
	}

	trimmed := trim_trailing_eols(fmt_buf[:])
	// YAML mapping value becoming a multi-line block collection/scalar on a `key: ...` line.
	if fam == .Yaml && it.is_member && len(trimmed) > 0 && bytes.index_byte(trimmed, '\n') >= 0 &&
	   trimmed[0] != '{' && trimmed[0] != '[' && trimmed[0] != '"' && trimmed[0] != '\'' && trimmed[0] != '|' && trimmed[0] != '>' {
		colon := it.k_hi
		for colon < it.v_lo && src[colon] != ':' { colon += 1 }
		if colon < it.v_lo && src[colon] == ':' && only_colon_and_ws(src[colon + 1 : it.v_lo]) {
			step := int(sub_wopts.indent) if sub_wopts.indent > 0 else 2
			ci, cerr := make([dynamic]u8, 0, len(base_indent) + step, scratch)
			if cerr != nil { return false, ops_write.Error(cerr) }
			defer delete(ci)
			buf, berr := make([dynamic]u8, 0, len(trimmed) + (len(base_indent) + step) * 4 + 4, scratch)
			if berr != nil { return false, ops_write.Error(berr) }
			pushed := false
			defer if !pushed { delete(buf) }
			fill :: proc(ci, buf: ^[dynamic]u8, fam: Family, base_indent, trimmed: []u8, step: int, eol: string) -> runtime.Allocator_Error {
				append(ci, ..base_indent) or_return
				for _ in 0 ..< step { append(ci, ' ') or_return }
				append(buf, eol) or_return
				return reindent_lines(buf, fam, trimmed, ci[:], eol, true)
			}
			if aerr := fill(&ci, &buf, fam, base_indent, trimmed, step, style.eol); aerr != nil {
				return false, ops_write.Error(aerr)
			}
			vhi := trim_eol_end(src, colon + 1, it.v_hi)
			if aerr := push_owned_splice(splices, owned, colon + 1, vhi, buf, it.vn); aerr != nil {
				return false, ops_write.Error(aerr)
			}
			pushed = true
			return true, nil
		}
	}

	if (id == .Json5 || fam == .Yaml) && it.is_member && eff_lo <= it.k_lo && (style.key_quote != .Default || style.quote != .Default) && it.k_hi > it.k_lo {
		kbuf, kerr := make([dynamic]u8, 0, int(it.k_hi - it.k_lo) + 4, scratch)
		if kerr != nil { return false, ops_write.Error(kerr) }
		pushed_k := false
		defer if !pushed_k { delete(kbuf) }
		append_key :: proc(kbuf: ^[dynamic]u8, raw: []u8, id: Format_Id, fam: Family, style: Range_Style, ascii, in_flow: bool, scratch: runtime.Allocator) -> runtime.Allocator_Error {
			append(kbuf, ..raw) or_return
			append(kbuf, ':') or_return
			return normalize_quotes(kbuf, id, fam, style, ascii, in_flow, scratch)
		}
		if nerr := append_key(&kbuf, src[it.k_lo:it.k_hi], id, fam, style, wopts.ascii, cur_in_flow, scratch); nerr != nil {
			return false, ops_write.Error(nerr)
		}
		if len(kbuf) > 1 && kbuf[len(kbuf) - 1] == ':' {
			pop(&kbuf)
			if string(kbuf[:]) != string(src[it.k_lo:it.k_hi]) {
				if aerr := push_owned_splice(splices, owned, it.k_lo, it.k_hi, kbuf, it.kn); aerr != nil {
					return false, ops_write.Error(aerr)
				}
				pushed_k = true
			}
		}
	}

	// Colonless YAML implicit-null member (e.g. `{a}`): no `:` separator exists in source, so splicing `null` at
	// `it.v_lo` would fuse it onto the key and corrupt the mapping.
	if fam == .Yaml && it.is_member && doc.nodes[it.vn].kind == .Null && it.v_lo == it.v_hi &&
	   it.k_hi > 0 && (it.k_hi >= it.v_lo || bytes.index_byte(src[it.k_hi:it.v_lo], ':') < 0) {
		return true, nil
	}

	if it.is_member && eff_lo <= it.k_hi && it.k_hi < it.v_lo && fam == .Lua {
		sep_slice := src[it.k_hi:it.v_lo]
		seen_eq := false
		clean_eq := true
		eq_pos := u64(0)
		for b, off in sep_slice {
			if b == '=' && !seen_eq {
				seen_eq = true
				eq_pos = it.k_hi + u64(off)
			} else if !is_ascii_ws(b) {
				clean_eq = false
				break
			}
		}
		if seen_eq && clean_eq {
			if style.align_col > 0 && bytes.index_byte(src[it.k_lo:it.v_lo], '\n') < 0 {
				pad := max(1, style.align_col - line_byte_col(src, it.k_hi))
				sbuf, serr := make([dynamic]u8, 0, pad + 2, scratch)
				if serr != nil { return false, ops_write.Error(serr) }
				pushed_s := false
				defer if !pushed_s { delete(sbuf) }
				fill_eq :: proc(b: ^[dynamic]u8, pad: int) -> runtime.Allocator_Error {
					for _ in 0 ..< pad { append(b, ' ') or_return }
					append(b, "= ") or_return
					return nil
				}
				if aerr := fill_eq(&sbuf, pad); aerr != nil { return false, ops_write.Error(aerr) }
				if string(sep_slice) != string(sbuf[:]) {
					if aerr := push_owned_splice(splices, owned, it.k_hi, it.v_lo, sbuf, it.kn); aerr != nil {
						return false, ops_write.Error(aerr)
					}
					pushed_s = true
				}
			} else if want_sep := "=" if (sub_wopts.indent == 0 && !sub_wopts.tab) else " = "; string(sep_slice) != want_sep {
				if _, aerr := append(splices, edit.Splice{lo = it.k_hi, hi = it.v_lo, text = transmute([]u8)want_sep, seq = len(splices), base_node = it.kn}); aerr != nil {
					return false, ops_write.Error(aerr)
				}
			}
			_ = eq_pos
		}
	} else if it.is_member && eff_lo <= it.k_hi && it.k_hi < it.v_lo && only_colon_and_ws(src[it.k_hi:it.v_lo]) {
		sep_slice := src[it.k_hi:it.v_lo]
		if style.align_col > 0 && bytes.index_byte(src[it.k_lo:it.v_lo], '\n') < 0 {
			pad := max(1, style.align_col - (line_byte_col(src, it.k_hi) + 1))
			sbuf, serr := make([dynamic]u8, 0, pad + 1, scratch)
			if serr != nil { return false, ops_write.Error(serr) }
			pushed_s := false
			defer if !pushed_s { delete(sbuf) }
			fill_sep :: proc(b: ^[dynamic]u8, pad: int) -> runtime.Allocator_Error {
				append(b, ':') or_return
				for _ in 0 ..< pad { append(b, ' ') or_return }
				return nil
			}
			if aerr := fill_sep(&sbuf, pad); aerr != nil { return false, ops_write.Error(aerr) }
			if string(sep_slice) != string(sbuf[:]) {
				if aerr := push_owned_splice(splices, owned, it.k_hi, it.v_lo, sbuf, it.kn); aerr != nil {
					return false, ops_write.Error(aerr)
				}
				pushed_s = true
			}
		} else if want_sep := ":" if (fam == .Json && sub_wopts.indent == 0 && !sub_wopts.tab) else ": "; string(sep_slice) != want_sep {
			if _, aerr := append(splices, edit.Splice{lo = it.k_hi, hi = it.v_lo, text = transmute([]u8)want_sep, seq = len(splices), base_node = it.kn}); aerr != nil {
				return false, ops_write.Error(aerr)
			}
		}
	}

	val_indent := transmute([]u8)edit.line_indent(src, it.v_lo) if (it.is_member && it.k_hi < it.v_lo && bytes.index_byte(src[it.k_hi:it.v_lo], '\n') >= 0) else base_indent
	vhi := trim_eol_end(src, it.v_lo, it.v_hi) if fam == .Yaml else it.v_hi
	if rerr := reindent_and_push_splice(splices, owned, it.v_lo, vhi, it.vn, fam, trimmed, val_indent, style, false, scratch); rerr != nil {
		return false, rerr
	}
	return true, nil
}

@(private = "file")
build_standalone_item_splice :: proc(doc: ^tape.Document, sp: Spec, id: Format_Id, fam: Family, it: Range_Item, ro: tape.Options, wopts: ops_write.Options, style: Range_Style, splices: ^[dynamic]edit.Splice, owned: ^[dynamic][dynamic]u8, dropped: ^tape.Facts, scratch: runtime.Allocator) -> (ok: bool, err: Format_Error) {
	src := doc.src
	lo := it.item_lo
	hi := trim_eol_end(src, lo, it.item_hi)
	if hi <= lo { return false, nil }
	base_indent := transmute([]u8)edit.line_indent(src, lo)

	// Preserve untouched TOML numeric radix/case/underscores directly when key needs no `ascii` escaping.
	if fam == .Toml && it.is_member && doc.nodes[it.vn].kind == .Number && (doc.nodes[it.vn].spelling & tape.NUMBER_TEXT) == 0 &&
	   it.k_hi < it.v_lo && !has_comment_bytes(src[it.k_hi:it.v_lo], fam) && (!wopts.ascii || is_ascii_bytes(src[it.k_lo:it.k_hi])) {
		buf, berr := make([dynamic]u8, 0, int(hi - lo) + 16, scratch)
		if berr != nil { return false, ops_write.Error(berr) }
		pushed := false
		defer if !pushed { delete(buf) }
		emit_num :: proc(b: ^[dynamic]u8, k, v, base: []u8, align_col: int, s: runtime.Allocator) -> runtime.Allocator_Error {
			append(b, ..k) or_return
			append(b, " = ") or_return
			append(b, ..v) or_return
			return apply_member_alignment(b, base, align_col, s) if align_col > 0 else nil
		}
		if aerr := emit_num(&buf, src[it.k_lo:it.k_hi], src[it.v_lo:hi], base_indent, style.align_col, scratch); aerr != nil {
			return false, ops_write.Error(aerr)
		}
		if aerr := push_owned_splice(splices, owned, lo, hi, buf, it.vn); aerr != nil {
			return false, ops_write.Error(aerr)
		}
		pushed = true
		return true, nil
	}

	sub_sp := spec_of_id(.Html_Fragment) if fam == .Html else sp
	sub_doc, berr := build(src[lo:hi], sub_sp, ro, scratch)
	if berr != nil { return false, nil }
	defer tape.destroy_document(&sub_doc)

	raw_fmt, sub_drop, werr := write(&sub_doc, sub_sp, make_sub_wopts(wopts, fam, tape.ROOT, style), scratch)
	if werr != nil { return false, nil }
	defer delete(raw_fmt, scratch)
	dropped^ += sub_drop
	fmt_buf, fb_err := clone_trimmed_buf(raw_fmt, scratch)
	if fb_err != nil { return false, ops_write.Error(fb_err) }
	defer delete(fmt_buf)

	if fam == .Toml && (style.quote != .Default || style.key_quote != .Default) {
		if qerr := normalize_quotes(&fmt_buf, id, fam, style, wopts.ascii, false, scratch); qerr != nil {
			return false, ops_write.Error(qerr)
		}
	}
	if fam == .Toml && it.is_member && doc.nodes[it.vn].kind >= .Array && tape.style(doc, it.vn) != .Block {
		eq := bytes.index_byte(fmt_buf[:], '=')
		if eq >= 0 && bytes.index_byte(fmt_buf[:], '\n') < 0 {
			val_at := eq + 1
			for val_at < len(fmt_buf) && is_hws(fmt_buf[val_at]) { val_at += 1 }
			if val_at < len(fmt_buf) && (fmt_buf[val_at] == '[' || (fmt_buf[val_at] == '{' && id == .Toml_1_1)) {
				if !fits_inline_80(src, lo, it.v_lo, hi, fmt_buf[:]) {
					vs, verr := make([dynamic]u8, len(fmt_buf) - val_at, scratch)
					if verr != nil { return false, ops_write.Error(verr) }
					copy(vs[:], fmt_buf[val_at:])
					br := break_inline_container(&vs, fam, style, scratch)
					if br != nil {
						delete(vs)
						return false, ops_write.Error(br)
					}
					if rerr := resize(&fmt_buf, val_at + len(vs)); rerr != nil {
						delete(vs)
						return false, ops_write.Error(rerr)
					}
					copy(fmt_buf[val_at:], vs[:])
					delete(vs)
				}
			}
		}
	}
	if (fam == .Toml || fam == .Hcl) && style.trailing_comma {
		if terr := apply_trailing_commas(&fmt_buf, id, fam, scratch); terr != nil {
			return false, ops_write.Error(terr)
		}
	}
	align_eq := .Align_Eq in RANGE_SYNTAX[fam] && style.align_col > 0
	if rerr := reindent_and_push_splice(splices, owned, lo, hi, it.vn, fam, fmt_buf[:], base_indent, style, align_eq, scratch); rerr != nil {
		return false, rerr
	}
	return true, nil
}

@(private = "file")
format_whole_doc :: proc(doc: ^tape.Document, src: []u8, sp: Spec, wopts: ops_write.Options, eol: string, allocator: runtime.Allocator) -> ([]u8, tape.Facts, Format_Error) {
	whole := wopts
	whole.node = tape.ROOT
	wbytes, wdrop, werr := write(doc, sp, whole, allocator)
	if werr != nil { return nil, wdrop, werr }
	need_crlf := eol == "\r\n"
	need_nl := len(src) > 0 && src[len(src) - 1] == '\n' && (len(wbytes) == 0 || wbytes[len(wbytes) - 1] != '\n')
	if !need_crlf && !need_nl {
		return wbytes, wdrop, nil
	}
	defer delete(wbytes, allocator)
	extra := len(eol) if need_nl else 0
	if need_crlf {
		for ch, idx in wbytes {
			if ch == '\n' && (idx == 0 || wbytes[idx - 1] != '\r') { extra += 1 }
		}
	}
	out, aerr := make([]u8, len(wbytes) + extra, allocator)
	if aerr != nil { return nil, wdrop, ops_write.Error(aerr) }
	w := 0
	if need_crlf {
		for ch, idx in wbytes {
			if ch == '\n' && (idx == 0 || wbytes[idx - 1] != '\r') {
				out[w] = '\r'
				w += 1
			}
			out[w] = ch
			w += 1
		}
	} else {
		copy(out, wbytes)
		w = len(wbytes)
	}
	if need_nl {
		copy(out[w:], eol)
	}
	return out, wdrop, nil
}

// Formats only the minimal syntax node(s) covering the 1-based line:col range `rng`
// in `src` (of format `sp`), keeping every byte outside the target envelope untouched.
@(require_results)
format_range :: proc(src: []u8, sp: Spec, rng: Range_Spec, ro := tape.Options{}, wopts := ops_write.Options{}, allocator := context.allocator) -> (out: []u8, dropped: tape.Facts, rerr: Range_Error_Kind, err: Format_Error) {
	clone_src :: proc(s: []u8, d: tape.Facts, a: runtime.Allocator) -> ([]u8, tape.Facts, Range_Error_Kind, Format_Error) {
		cp, cerr := slice.clone(s, a)
		return cp, d, .None, ops_write.Error(cerr) if cerr != nil else nil
	}
	e, ok := entry_of_spec(sp)
	if !ok || e.binary || e.tabular || .Columnar_Buffered_Write in e.caps { return nil, {}, .Unsupported_Format, nil }
	start_off, end_off, oerr := resolve_range_offsets(src, rng)
	if oerr != .None { return nil, {}, oerr, nil }

	doc, berr := build(src, sp, ro, allocator)
	if berr != nil { return nil, {}, .None, berr }
	defer tape.destroy_document(&doc)
	if len(doc.nodes) == 0 { return clone_src(src, {}, allocator) }

	eff_lo, eff_hi := start_off, end_off
	if eff_lo == eff_hi {
		if eff_lo < u64(len(src)) && is_ascii_ws(src[eff_lo]) { return clone_src(src, {}, allocator) }
		eff_hi = min(eff_lo + 1, u64(len(src)))
	} else {
		for eff_lo < eff_hi && is_ascii_ws(src[eff_lo]) { eff_lo += 1 }
		for eff_hi > eff_lo && is_ascii_ws(src[eff_hi - 1]) { eff_hi -= 1 }
		if eff_hi > eff_lo && src[eff_hi - 1] == ',' && .Trim_Sel_Comma in RANGE_SYNTAX[e.family] {
			eff_hi -= 1
			for eff_hi > eff_lo && is_ascii_ws(src[eff_hi - 1]) { eff_hi -= 1 }
		}
	}
	if eff_lo >= eff_hi { return clone_src(src, {}, allocator) }

	root_lo, root_hi, has_root_span := edit.node_byte_span(&doc, tape.ROOT)
	if has_root_span && root_hi > root_lo && eff_lo <= root_lo && eff_hi >= root_hi {
		wbytes, wdrop, werr := format_whole_doc(&doc, src, sp, wopts, edit.detect_eol(src), allocator)
		return wbytes, wdrop, .None, werr
	}

	cur := tape.ROOT
	cur_item := Range_Item{vn = tape.ROOT, v_lo = root_lo, v_hi = root_hi, item_lo = root_lo, item_hi = root_hi}
	ancestors, anc_err := make([dynamic]tape.Node_Index, 0, 8, allocator)
	if anc_err != nil { return nil, {}, .None, ops_write.Error(anc_err) }
	defer delete(ancestors)
	targets, tgt_err := make([dynamic]Range_Item, 0, 8, allocator)
	if tgt_err != nil { return nil, {}, .None, ops_write.Error(tgt_err) }
	defer delete(targets)
	cur_last_child := tape.NO_NODE
	cur_max_before := u64(0)
	cur_min_after := max(u64)

	for {
		if doc.nodes[cur].kind < .Array {
			if cur == tape.ROOT && has_root_span && (eff_hi <= root_lo || eff_lo >= root_hi) { return clone_src(src, {}, allocator) }
			if _, aerr := append(&targets, cur_item); aerr != nil { return nil, {}, .None, ops_write.Error(aerr) }
			break
		}
		all_n, last_ch, hits, max_before, min_after, herr := collect_overlapping_children(&doc, e.family, cur, eff_lo, eff_hi, allocator)
		if herr != nil { return nil, {}, .None, ops_write.Error(herr) }
		cur_last_child = last_ch
		cur_max_before = max_before
		cur_min_after = min_after
		if len(hits) == 0 {
			delete(hits)
			return clone_src(src, {}, allocator)
		}
		if len(hits) == 1 {
			only := hits[0]
			delete(hits)
			if e.family == .Html { expand_html_item_hi(&doc, &only) }
			if is_strictly_inside_container(&doc, e.family, only, eff_lo, eff_hi) {
				if _, aerr := append(&ancestors, cur); aerr != nil { return nil, {}, .None, ops_write.Error(aerr) }
				cur = only.vn
				cur_item = only
				continue
			}
			if _, aerr := append(&targets, only); aerr != nil { return nil, {}, .None, ops_write.Error(aerr) }
			break
		}
		if cur != tape.ROOT && len(hits) == all_n && (e.family == .Json || e.family == .Yaml || e.family == .Lua) && eff_lo <= cur_item.v_lo {
			delete(hits)
			if _, aerr := append(&targets, cur_item); aerr != nil { return nil, {}, .None, ops_write.Error(aerr) }
			break
		}
		delete(targets)
		targets = hits
		if e.family == .Html { for &it in targets { expand_html_item_hi(&doc, &it) } }
		break
	}
	if len(targets) == 0 || targets[0].vn == tape.ROOT { return clone_src(src, {}, allocator) }

	// Guard against selecting only the opening header/tag line of a multi-line container.
	if len(targets) == 1 && doc.nodes[targets[0].vn].kind >= .Array {
		only := targets[0]
		if eff_hi < only.item_hi && edit.line_start(src, only.item_hi) > edit.line_start(src, eff_hi) {
			rd := tape.Reader{doc = &doc}
			if c, p, cerr := tape.children(rd, only.vn, allocator, .Group); cerr == nil {
				defer tape.destroy_children(&c)
				if p == .Found {
					if ckn, cvn, cnp := tape.next_child(rd, &c, .Group); cnp == .Found {
						if cit, cok := item_span_for_child(&doc, e.family, ckn, cvn); cok && eff_hi <= cit.item_lo { return clone_src(src, {}, allocator) }
					}
				}
			}
		}
	}

	env_lo := max(u64)
	env_hi := u64(0)
	for it in targets {
		if it.item_lo < env_lo { env_lo = it.item_lo }
		if it.item_hi > env_hi { env_hi = it.item_hi }
	}
	if cur_max_before > env_lo || cur_min_after < env_hi { return clone_src(src, {}, allocator) }

	style := edit.probe_sibling_style(&doc, range_style_spec(e.id, e.family, wopts), cur, ancestors[:], targets[:], eff_lo, eff_hi, allocator)
	splices, sp_err := make([dynamic]edit.Splice, 0, len(targets) * 2, allocator)
	if sp_err != nil { return nil, {}, .None, ops_write.Error(sp_err) }
	defer delete(splices)
	owned_bufs, ob_err := make([dynamic][dynamic]u8, 0, len(targets) * 2, allocator)
	if ob_err != nil { return nil, {}, .None, ops_write.Error(ob_err) }
	defer { for b in owned_bufs { delete(b) }; delete(owned_bufs) }

	// Inspect YAML key-fact loss ONLY on targeted nodes (never untouched parts of `doc`).
	if e.family == .Yaml && len(doc.facts) > 0 {
		KEY_FACTS :: tape.Facts{.Tag, .Tag_Number, .Anchor, .Alias}
		for it in targets {
			end_vn := tape.node_after(&doc, it.vn)
			for idx := it.vn; idx < end_vn; idx += 1 {
				if doc.nodes[idx].kind == .Object {
					rd := tape.Reader{doc = &doc}
					if cc, cp, cerr := tape.children(rd, idx, allocator, .Group); cerr == nil {
						if cp == .Found {
							for {
								ckn, _, cnp := tape.next_child(rd, &cc, .Group)
								if cnp != .Found { break }
								if ckn != tape.NO_NODE {
									for f in tape.facts_of(&doc, ckn) {
										if f.kind in KEY_FACTS { dropped += {f.kind} }
									}
								}
							}
						}
						tape.destroy_children(&cc)
					}
				}
			}
		}
	}

	cur_in_flow := e.family == .Yaml && tape.style(&doc, cur) == .Flow
	all_spliced := true
	for it in targets {
		sok: bool
		serr: Format_Error
		if .Value_Splice in RANGE_SYNTAX[e.family] {
			sok, serr = build_value_splice(&doc, sp, e.id, e.family, it, eff_lo, cur_in_flow, wopts, style, &splices, &owned_bufs, &dropped, allocator)
		} else {
			sok, serr = build_standalone_item_splice(&doc, sp, e.id, e.family, it, ro, wopts, style, &splices, &owned_bufs, &dropped, allocator)
		}
		if serr != nil { return nil, dropped, .None, serr }
		if !sok {
			all_spliced = false
			break
		}
	}
	if all_spliced && style.trailing_comma && doc.nodes[cur].kind >= .Array && targets[len(targets) - 1].vn == cur_last_child {
		if node_allows_trailing_comma(&doc, e.id, e.family, cur) {
			last_t := targets[len(targets) - 1]
			is_hcl_heredoc := e.family == .Hcl && last_t.v_lo + 1 < u64(len(src)) && src[last_t.v_lo] == '<' && src[last_t.v_lo + 1] == '<'
			if !is_hcl_heredoc {
				if c_lo, c_hi, cok := edit.node_byte_span(&doc, cur); cok && c_hi > c_lo + 1 && c_hi <= u64(len(src)) && (src[c_hi - 1] == ']' || src[c_hi - 1] == '}') && bytes.index_byte(src[c_lo:c_hi], '\n') >= 0 {
					if hc, vs := container_has_trailing_comma(&doc, e.family, cur); vs && !hc {
						last_end := trim_eol_end(src, 0, last_t.item_hi)
						if last_end <= c_hi && last_end >= env_lo {
							if _, aerr := append(&splices, edit.Splice{lo = last_end, hi = last_end, text = transmute([]u8)string(","), seq = len(splices), base_node = cur_last_child}); aerr != nil {
								return nil, dropped, .None, ops_write.Error(aerr)
							}
							if last_end > env_hi { env_hi = last_end }
						}
					}
				}
			}
		}
	}
	if !all_spliced || len(splices) == 0 { return clone_src(src, {}, allocator) }
	for s in splices { if s.lo < env_lo || s.hi > env_hi || s.lo > s.hi { return clone_src(src, {}, allocator) } }

	spliced, recs, rewr, aerr := edit.apply_splices(src, splices[:], allocator)
	if aerr != nil {
		if _, is_oom := aerr.(runtime.Allocator_Error); is_oom { return nil, dropped, .None, ops_write.Error(runtime.Allocator_Error.Out_Of_Memory) }
		return clone_src(src, {}, allocator)
	}
	delete(recs, allocator)
	delete(rewr, allocator)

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
		return nil, dropped, .None, verr
	}
	return spliced, dropped, .None, nil
}
