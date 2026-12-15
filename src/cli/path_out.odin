package cli

import "core:fmt"
import "core:strings"
import "core:sync"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/query"

// Formats reconstructed `tape.Node_Path` origins in copy-pasteable query dialects
// (`--path-out jq|jsonpath|xpath|css`).

@(private = "file", rodata)
PATH_OUT_HEX := "0123456789abcdef"

@(private = "file", optimization_mode = "favor_size")
write_quoted_escaped :: proc(b: ^strings.Builder, s: string, quote: u8) {
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		if c == quote {
			strings.write_byte(b, '\\')
			strings.write_byte(b, quote)
			continue
		}
		switch c {
		case '\\': strings.write_string(b, `\\`)
		case '\b': strings.write_string(b, `\b`)
		case '\f': strings.write_string(b, `\f`)
		case '\n': strings.write_string(b, `\n`)
		case '\r': strings.write_string(b, `\r`)
		case '\t': strings.write_string(b, `\t`)
		case:
			if c < 0x20 {
				esc := [6]u8{'\\', 'u', '0', '0', PATH_OUT_HEX[(c >> 4) & 0xF], PATH_OUT_HEX[c & 0xF]}
				strings.write_bytes(b, esc[:])
			} else {
				strings.write_byte(b, c)
			}
		}
	}
}

@(private = "file", optimization_mode = "favor_size")
is_xpath_name_start :: proc "contextless" (c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_' || c >= 0x80
}

@(private = "file", optimization_mode = "favor_size")
is_xpath_name_char :: proc "contextless" (c: u8) -> bool {
	return is_xpath_name_start(c) || (c >= '0' && c <= '9') || c == '-' || c == '.'
}

// Reports whether `s` is a valid XPath 1.0 QName (NCName or prefix:NCName).
@(private = "file", optimization_mode = "favor_size")
is_xpath_qname :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 || !is_xpath_name_start(s[0]) {
		return false
	}
	seen_colon := false
	for i := 1; i < len(s); i += 1 {
		c := s[i]
		if c == ':' {
			if seen_colon || i + 1 >= len(s) || !is_xpath_name_start(s[i + 1]) {
				return false
			}
			seen_colon = true
			i += 1
			continue
		}
		if !is_xpath_name_char(c) {
			return false
		}
	}
	return true
}

@(private = "file", optimization_mode = "favor_size")
write_xpath_string_lit :: proc(b: ^strings.Builder, s: string) {
	if strings.index_byte(s, '\'') < 0 {
		strings.write_byte(b, '\'')
		strings.write_string(b, s)
		strings.write_byte(b, '\'')
		return
	}
	if strings.index_byte(s, '"') < 0 {
		strings.write_byte(b, '"')
		strings.write_string(b, s)
		strings.write_byte(b, '"')
		return
	}
	strings.write_string(b, "concat(")
	first := true
	rem := s
	for len(rem) > 0 {
		if !first {
			strings.write_string(b, ", ")
		}
		first = false
		if rem[0] == '\'' {
			strings.write_string(b, `"'""`[:3])
			rem = rem[1:]
		} else {
			q := strings.index_byte(rem, '\'')
			chunk := rem[:q] if q >= 0 else rem
			strings.write_byte(b, '\'')
			strings.write_string(b, chunk)
			strings.write_byte(b, '\'')
			rem = rem[q:] if q >= 0 else ""
		}
	}
	strings.write_byte(b, ')')
}

// CSSOM `CSS.escape()` escaping for a single CSS identifier.
@(private = "file", optimization_mode = "favor_size")
write_css_ident :: proc(b: ^strings.Builder, s: string) {
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		if c == 0 {
			strings.write_string(b, "\uFFFD")
			continue
		}
		if c <= 0x1F || c == 0x7F || (i == 0 && c >= '0' && c <= '9') || (i == 1 && s[0] == '-' && c >= '0' && c <= '9') {
			fmt.sbprintf(b, "\\%x ", c)
			continue
		}
		if i == 0 && len(s) == 1 && c == '-' {
			strings.write_string(b, `\-`)
			continue
		}
		if c >= 0x80 || c == '-' || c == '_' || (c >= '0' && c <= '9') || (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') {
			strings.write_byte(b, c)
			continue
		}
		strings.write_byte(b, '\\')
		strings.write_byte(b, c)
	}
}

@(private, optimization_mode = "favor_size")
path_out_root :: proc "contextless" (dialect: Path_Out_Dialect) -> string {
	switch dialect {
	case .None:     return ""
	case .Jq:       return "."
	case .Jsonpath: return "$"
	case .Xpath:    return "/"
	case .Css:      return ":root"
	}
	return ""
}

// Formats `path` (or the record root path when `!has_origin` or `path` is empty) into `b` (cleared first).
@(optimization_mode = "favor_size")
format_path_out :: proc(b: ^strings.Builder, dialect: Path_Out_Dialect, path: ^tape.Node_Path, has_origin: bool) {
	strings.builder_reset(b)
	if dialect == .None {
		return
	}
	if !has_origin || path == nil || len(path.segs) == 0 {
		strings.write_string(b, path_out_root(dialect))
		return
	}

	switch dialect {
	case .None:
		return
	case .Jq:
		started := false
		for seg in path.segs {
			switch seg.kind {
			case .Key:
				k := tape.node_path_seg_key(path, seg)
				if is_jq_ident(k) {
					strings.write_byte(b, '.')
					strings.write_string(b, k)
				} else {
					if !started { strings.write_byte(b, '.') }
					strings.write_string(b, `["`)
					write_quoted_escaped(b, k, '"')
					strings.write_string(b, `"]`)
				}
				// Repeated keys read as arrays under `.Group`: jq indexes them from 0.
				if path.same_keys_grouped && seg.same_key_total > 1 {
					fmt.sbprintf(b, "[%d]", max(seg.same_key_index - 1, 0))
				}
				started = true
			case .Index:
				if !started { strings.write_byte(b, '.') }
				fmt.sbprintf(b, "[%d]", seg.index)
				started = true
			case .Text:
				if !started { strings.write_byte(b, '.') }
				strings.write_string(b, `["#text"]`)
				started = true
			case .Attribute:
				a := tape.node_path_seg_key(path, seg)
				strings.write_string(b, ".&")
				if is_jq_ident(a) {
					strings.write_string(b, a)
				} else {
					strings.write_string(b, `["`)
					write_quoted_escaped(b, a, '"')
					strings.write_string(b, `"]`)
				}
				started = true
			}
		}

	case .Jsonpath:
		strings.write_byte(b, '$')
		for seg in path.segs {
			switch seg.kind {
			case .Key:
				k := tape.node_path_seg_key(path, seg)
				if is_jq_ident(k) {
					strings.write_byte(b, '.')
					strings.write_string(b, k)
				} else {
					strings.write_string(b, "['")
					write_quoted_escaped(b, k, '\'')
					strings.write_string(b, "']")
				}
				// Repeated keys read as arrays under `.Group`: JSONPath indexes them from 0.
				if path.same_keys_grouped && seg.same_key_total > 1 {
					fmt.sbprintf(b, "[%d]", max(seg.same_key_index - 1, 0))
				}
			case .Index:
				fmt.sbprintf(b, "[%d]", seg.index)
			case .Text:
				strings.write_string(b, "['#text']")
			case .Attribute:
				a := tape.node_path_seg_key(path, seg)
				strings.write_string(b, "['@")
				write_quoted_escaped(b, a, '\'')
				strings.write_string(b, "']")
			}
		}

	case .Xpath:
		prev_was_key := false
		for seg in path.segs {
			switch seg.kind {
			case .Key:
				k := tape.node_path_seg_key(path, seg)
				strings.write_byte(b, '/')
				if is_xpath_qname(k) {
					strings.write_string(b, k)
				} else {
					strings.write_string(b, "*[local-name()=")
					write_xpath_string_lit(b, k)
					strings.write_byte(b, ']')
				}
				if seg.same_key_total > 1 {
					fmt.sbprintf(b, "[%d]", seg.same_key_index)
				}
				prev_was_key = true
			case .Index:
				if prev_was_key {
					fmt.sbprintf(b, "[%d]", seg.index + 1)
				} else {
					fmt.sbprintf(b, "/*[%d]", seg.index + 1)
				}
				prev_was_key = false
			case .Text:
				strings.write_string(b, "/text()")
				prev_was_key = false
			case .Attribute:
				a := tape.node_path_seg_key(path, seg)
				if is_xpath_qname(a) {
					strings.write_string(b, "/@")
					strings.write_string(b, a)
				} else {
					strings.write_string(b, "/@*[local-name()=")
					write_xpath_string_lit(b, a)
					strings.write_byte(b, ']')
				}
				prev_was_key = false
			}
		}

	case .Css:
		has_any := false
		prev_was_key := false
		for seg in path.segs {
			switch seg.kind {
			case .Key:
				k := tape.node_path_seg_key(path, seg)
				if has_any { strings.write_string(b, " > ") }
				if len(k) == 0 {
					strings.write_byte(b, '*')
				} else {
					write_css_ident(b, k)
				}
				if seg.same_key_total > 1 {
					fmt.sbprintf(b, ":nth-of-type(%d)", seg.same_key_index)
				}
				has_any = true
				prev_was_key = true
			case .Index:
				if prev_was_key {
					fmt.sbprintf(b, ":nth-of-type(%d)", seg.index + 1)
				} else {
					if has_any { strings.write_string(b, " > ") }
					fmt.sbprintf(b, ":nth-child(%d)", seg.index + 1)
				}
				has_any = true
				prev_was_key = false
			case .Text:
				// CSS selectors target elements, not text nodes; stay on the enclosing element.
			case .Attribute:
				a := tape.node_path_seg_key(path, seg)
				if !has_any { strings.write_string(b, ":root") }
				strings.write_byte(b, '[')
				write_css_ident(b, a)
				strings.write_byte(b, ']')
				has_any = true
				prev_was_key = false
			}
		}
		if !has_any {
			strings.write_string(b, ":root")
		}
	}
}

@(private)
path_out_needs_siblings :: #force_inline proc "contextless" (dialect: Path_Out_Dialect) -> bool {
	// xpath/css always carry positions; jq/jsonpath need them for repeated keys read as arrays.
	return dialect != .None
}

@(private = "file", optimization_mode = "favor_size")
append_each_join_label :: proc(b: ^strings.Builder, label: string, color: bool) {
	if label == "" { return }
	if color {
		strings.write_string(b, "\e[35m")
		strings.write_string(b, label)
		strings.write_string(b, "\e[0m:")
	} else {
		strings.write_string(b, label)
		strings.write_byte(b, ':')
	}
}

@(private, optimization_mode = "favor_size")
emit_path_only_value :: proc(
	h: ^query.Heap,
	v: query.Value,
	dialect: Path_Out_Dialect,
	cfg: ^Render_Config,
	each_join: string,
	path_scratch: ^tape.Node_Path,
	path_sb: ^strings.Builder,
	buf: ^[dynamic]u8,
	emit: engine.Emitter,
) -> (stopped: bool, oom: bool) {
	if path_sb.buf.allocator.procedure == nil {
		path_sb.buf.allocator = h.allocator
	}
	path_ok, perr := query.value_origin_path(h, v, path_scratch, count_siblings = path_out_needs_siblings(dialect))
	if perr != nil {
		return false, true
	}
	format_path_out(path_sb, dialect, path_scratch, path_ok)
	clear(buf)
	if each_join != "" {
		if cfg.color {
			append(buf, "\e[35m")
			append(buf, each_join)
			append(buf, "\e[0m:")
		} else {
			append(buf, each_join)
			append(buf, ':')
		}
	}
	append(buf, strings.to_string(path_sb^))
	if cfg.raw0 {
		append(buf, 0)
	} else if !cfg.join {
		append(buf, '\n')
	}
	if !engine.emit_bytes(emit, buf[:]) {
		return true, false
	}
	return false, false
}

@(private = "file", optimization_mode = "favor_size")
sheet_name_needs_quotes :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 { return true }
	for i in 0 ..< len(s) {
		c := s[i]
		if !((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_' || c == '.') {
			return true
		}
	}
	return false
}

@(private = "file", optimization_mode = "favor_size")
format_sheet_coord :: proc(sh_name: string, row_num: u32, phys_col: int, has_col: bool, sb: ^strings.Builder) -> (string, bool) {
	strings.builder_reset(sb)
	if sheet_name_needs_quotes(sh_name) {
		strings.write_byte(sb, '\'')
		for i in 0 ..< len(sh_name) {
			if sh_name[i] == '\'' { strings.write_byte(sb, '\'') }
			strings.write_byte(sb, sh_name[i])
		}
		strings.write_byte(sb, '\'')
	} else {
		strings.write_string(sb, sh_name)
	}
	if row_num > 0 {
		strings.write_byte(sb, '!')
		if has_col && phys_col >= 0 {
			cbuf: [8]u8
			strings.write_string(sb, engine.sheet_col_letters(phys_col, cbuf[:]))
		}
		fmt.sbprintf(sb, "%d", row_num)
	}
	s := strings.to_string(sb^)
	return s, len(s) > 0
}

// Resolves a node inside a spreadsheet `tape.Document` (full workbook or streamed single row)
// to a spreadsheet coordinate such as `Sheet1!B3`, `Sheet1!3`, or `'My Sheet'!A2`.
@(private, optimization_mode = "favor_size")
doc_node_sheet_coord :: proc(doc: ^tape.Document, at: tape.Node_Index, sb: ^strings.Builder) -> (string, bool) {
	if doc == nil || doc.ext == nil || len(doc.ext.sheet.meta) == 0 {
		return "", false
	}
	v, ok := tape.sheet_map_view(&doc.ext.sheet)
	if !ok || len(v.sheets) == 0 || int(at) >= len(doc.nodes) {
		return "", false
	}

	resolve_row_cell :: proc(
		doc: ^tape.Document,
		v: ^tape.Sheet_Map_View,
		entry: tape.Sheet_Map_Entry,
		row_node: tape.Node_Index,
		row_num: u32,
		at: tape.Node_Index,
		sb: ^strings.Builder,
	) -> (string, bool) {
		sh_name := string(v.bytes[entry.name_lo:][:entry.name_n])
		if at == row_node {
			return format_sheet_coord(sh_name, row_num, -1, false, sb)
		}
		// Locate logical column index `ci` inside `row_node`.
		rk := doc.nodes[row_node].kind
		ci := -1
		cur := row_node + 1
		end := tape.node_after(doc, row_node)
		if rk == .Object && cur < end && doc.nodes[cur].role == .Key {
			idx := 0
			for cur < end {
				// Inline key token followed by value token.
				val_n := tape.node_after(doc, cur)
				if val_n >= end { break }
				nxt := tape.node_after(doc, val_n)
				if at >= cur && at < nxt {
					ci = idx
					break
				}
				cur = nxt
				idx += 1
			}
		} else if rk == .Array || rk == .Object {
			// `.Array` rows or tabular `.Object` rows (value-only children; keys live in `Tabular_Ext`).
			idx := 0
			for cur < end {
				nxt := tape.node_after(doc, cur)
				if at >= cur && at < nxt {
					ci = idx
					break
				}
				cur = nxt
				idx += 1
			}
		}
		if ci < 0 {
			return format_sheet_coord(sh_name, row_num, -1, false, sb)
		}
		phys_col := int(v.col_map[entry.col_lo + u32(ci)]) if (entry.col_n > 0 && u32(ci) < entry.col_n) else int(entry.col_offset) + ci
		return format_sheet_coord(sh_name, row_num, phys_col, true, sb)
	}

	resolve_sheet_arr :: proc(
		doc: ^tape.Document,
		v: ^tape.Sheet_Map_View,
		entry: tape.Sheet_Map_Entry,
		arr_node: tape.Node_Index,
		at: tape.Node_Index,
		sb: ^strings.Builder,
	) -> (string, bool) {
		sh_name := string(v.bytes[entry.name_lo:][:entry.name_n])
		if at == arr_node {
			return format_sheet_coord(sh_name, 0, -1, false, sb)
		}
		cur := arr_node + 1
		end := tape.node_after(doc, arr_node)
		ri := u32(0)
		for cur < end && ri < entry.row_n {
			nxt := tape.node_after(doc, cur)
			if at >= cur && at < nxt {
				return resolve_row_cell(doc, v, entry, cur, v.row_nums[entry.row_lo + ri], at, sb)
			}
			cur = nxt
			ri += 1
		}
		return format_sheet_coord(sh_name, 0, -1, false, sb)
	}

	if .Single_Row in v.flags {
		entry := v.sheets[0]
		rnum := v.row_nums[entry.row_lo] if entry.row_n > 0 else u32(0)
		return resolve_row_cell(doc, &v, entry, tape.ROOT, rnum, at, sb)
	}
	if .All_Sheets not_in v.flags {
		return resolve_sheet_arr(doc, &v, v.sheets[0], tape.ROOT, at, sb)
	}
	// `--all-sheets`: `ROOT` is an object `{sheetName: [rows...]}`.
	if at == tape.ROOT {
		return "", false
	}
	cur := tape.Node_Index(tape.ROOT) + 1
	end := tape.node_after(doc, tape.ROOT)
	si := 0
	for cur < end && si < len(v.sheets) {
		val_n := tape.node_after(doc, cur)
		if val_n >= end { break }
		nxt := tape.node_after(doc, val_n)
		if at >= cur && at < nxt {
			if at < val_n {
				sh_name := string(v.bytes[v.sheets[si].name_lo:][:v.sheets[si].name_n])
				return format_sheet_coord(sh_name, 0, -1, false, sb)
			}
			return resolve_sheet_arr(doc, &v, v.sheets[si], val_n, at, sb)
		}
		cur = nxt
		si += 1
	}
	return "", false
}

@(private, optimization_mode = "favor_size")
value_sheet_coord :: proc(h: ^query.Heap, v: query.Value, sb: ^strings.Builder) -> (string, bool) {
	_ = h
	d, at, ok := query.value_origin_doc(v)
	if !ok || d == nil {
		return "", false
	}
	return doc_node_sheet_coord(d, at, sb)
}

@(private, optimization_mode = "favor_size")
build_provenance_prefix :: proc(
	h: ^query.Heap,
	v: query.Value,
	o: ^Options,
	cfg: ^Render_Config,
	each_join, file, norm_path: string,
	fb_pl: tape.Place,
	rec_index: u64,
	rec_is_framed: bool,
	prefix_sb, path_sb: ^strings.Builder,
	path_scratch: ^tape.Node_Path,
	used_fallback: ^i32 = nil,
	fb_sheet_coord := "",
) -> (prefix: []u8, oom: bool) {
	strings.builder_reset(prefix_sb)
	append_each_join_label(prefix_sb, each_join, cfg.color)
	if o.where_mode {
		disp_file := "" if (o.each && o.no_filename) else file
		val_coord_sb: strings.Builder
		val_coord_sb.buf.allocator = h.allocator
		defer strings.builder_destroy(&val_coord_sb)
		if coord, cok := value_sheet_coord(h, v, &val_coord_sb); cok {
			if disp_file != "" {
				fmt.sbprintf(prefix_sb, "%s:%s: ", disp_file, coord)
			} else {
				fmt.sbprintf(prefix_sb, "%s: ", coord)
			}
		} else if pl, pok := query.value_place(h, v); pok {
			where_prefix(prefix_sb, disp_file, pl)
		} else if fb_sheet_coord != "" {
			if disp_file != "" {
				fmt.sbprintf(prefix_sb, "%s:%s: ", disp_file, fb_sheet_coord)
			} else {
				fmt.sbprintf(prefix_sb, "%s: ", fb_sheet_coord)
			}
			if used_fallback != nil {
				sync.atomic_store(used_fallback, 1)
			}
		} else {
			where_computed_prefix(prefix_sb, disp_file, fb_pl, rec_index, rec_is_framed)
			if used_fallback != nil {
				sync.atomic_store(used_fallback, 1)
			}
		}
		if o.path_out != .None {
			if path_sb.buf.allocator.procedure == nil {
				path_sb.buf.allocator = h.allocator
			}
			path_ok, perr := query.value_origin_path(h, v, path_scratch, count_siblings = path_out_needs_siblings(o.path_out))
			if perr != nil {
				return nil, true
			}
			format_path_out(path_sb, o.path_out, path_scratch, path_ok)
			strings.write_string(prefix_sb, strings.to_string(path_sb^))
			strings.write_byte(prefix_sb, ' ')
		} else if norm_path != "" {
			fmt.sbprintf(prefix_sb, "%s ", norm_path)
		}
	}
	return transmute([]u8)strings.to_string(prefix_sb^), false
}
