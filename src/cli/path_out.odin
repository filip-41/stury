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

@(private = "file")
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

@(private = "file")
is_xpath_name_start :: proc "contextless" (c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_' || c >= 0x80
}

@(private = "file")
is_xpath_name_char :: proc "contextless" (c: u8) -> bool {
	return is_xpath_name_start(c) || (c >= '0' && c <= '9') || c == '-' || c == '.'
}

// Reports whether `s` is a valid XPath 1.0 QName (NCName or prefix:NCName).
@(private = "file")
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

@(private = "file")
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
@(private = "file")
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

@(private)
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

@(private = "file")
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

@(private)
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

@(private)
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
) -> (prefix: []u8, oom: bool) {
	strings.builder_reset(prefix_sb)
	append_each_join_label(prefix_sb, each_join, cfg.color)
	if o.where_mode {
		disp_file := "" if (o.each && o.no_filename) else file
		if pl, pok := query.value_place(h, v); pok {
			where_prefix(prefix_sb, disp_file, pl)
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
