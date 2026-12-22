package engine

import "base:runtime"
import "core:bytes"
import "stury:formats/hcl"
import "stury:formats/yaml"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import ops_write "stury:lib/ops/write"

// Sibling style spec adapter and compact post-`write()` quote / trailing-comma / inline-wrap passes.
// Core probing (`probe_sibling_style`, `container_has_trailing_comma`, `detect_alignment_run`, `item_span_for_child`)
// lives in `stury:lib/ops/edit`.

@(private)
Range_Syntax_Flag :: edit.Style_Syntax_Flag
@(private)
Range_Syntax :: edit.Style_Syntax

@(private, rodata)
RANGE_SYNTAX := #partial [Family]Range_Syntax{
	.Json   = {.C_Comments, .Quote_Styles, .Align_Colon, .Trim_Sel_Comma, .Value_Splice},
	.Yaml   = {.Hash_Comments, .Quote_Styles, .Align_Colon, .Value_Splice},
	.Toml   = {.Hash_Comments, .Quote_Styles, .Align_Eq, .Default_No_Indent, .Trim_Sel_Comma, .Block_Section},
	.Hcl    = {.C_Comments, .Hash_Comments, .Align_Eq, .Trim_Sel_Comma},
	.Ini    = {.Hash_Comments, .Semi_Comments, .Align_Eq, .Default_No_Indent, .Block_Section},
	.Dotenv     = {.Hash_Comments, .Default_No_Indent},
	.Properties = {.Hash_Comments, .Bang_Comments, .Default_No_Indent},
	.Lua        = {.Dash_Comments, .Quote_Styles, .Align_Eq, .Trim_Sel_Comma, .Value_Splice},
	.Xml        = {.Markup},
	.Html   = {.Markup},
}

@(private)
Range_Quote_Style :: edit.Quote_Style
@(private)
Range_Style :: edit.Sibling_Style

utf8_cols :: edit.utf8_cols
line_byte_col :: edit.line_byte_col

@(private)
range_style_spec :: proc "contextless" (id: Format_Id, fam: Family, wopts := ops_write.Options{}) -> edit.Style_Spec {
	return {
		syntax          = RANGE_SYNTAX[fam],
		json_rules      = fam == .Json,
		yaml_rules      = fam == .Yaml,
		toml_rules      = fam == .Toml,
		hcl_rules       = fam == .Hcl,
		html_rules      = fam == .Html,
		trail_comma_all = (fam == .Json && (id == .Jsonc || id == .Json5)) || fam == .Lua,
		trail_comma_fn  = (proc "contextless" (doc: ^tape.Document, vn: tape.Node_Index) -> bool {
			return doc.nodes[vn].kind == .Array || (doc.format != nil && doc.format.id == tape.FORMAT_ID_TOML + 1)
		}) if fam == .Toml else nil,
		indent_override = wopts.indent,
		tab_override    = wopts.tab,
	}
}

// Advances past a quoted token at `pos` (`src[pos]` is `"` or `'`), returning the index of the closing quote (or `len(src)`).
@(private)
scan_quote_close :: proc "contextless" (src: []u8, pos: int, fam: Family) -> int {
	q := src[pos]
	j := pos + 1
	for j < len(src) {
		if src[j] == '\\' && (q == '"' || fam == .Json || fam == .Lua) && j + 1 < len(src) {
			j += 2
			continue
		}
		if q == '\'' && fam == .Yaml && j + 1 < len(src) && src[j] == '\'' && src[j + 1] == '\'' {
			j += 2
			continue
		}
		if fam == .Hcl && q == '"' && (src[j] == '$' || src[j] == '%') && j + 1 < len(src) {
			if src[j + 1] == src[j] && j + 2 < len(src) && src[j + 2] == '{' {
				j += 2
				continue
			}
			if end, ok := hcl.skip_template_span(src, j); ok {
				j = end
				continue
			}
		}
		if src[j] == q {
			return j
		}
		j += 1
	}
	return len(src)
}

// Advances past a TOML `"""..."""` or `'''...'''` multiline literal (handling 4/5-quote closing runs).
@(private)
scan_toml_multiline_close :: proc "contextless" (src: []u8, pos: int) -> int {
	q := src[pos]
	j := pos + 3
	for j < len(src) {
		if q == '"' && src[j] == '\\' && j + 1 < len(src) {
			j += 2
			continue
		}
		if j + 2 < len(src) && src[j] == q && src[j + 1] == q && src[j + 2] == q {
			j += 3
			extra := 0
			for extra < 2 && j < len(src) && src[j] == q {
				j += 1
				extra += 1
			}
			return j
		}
		j += 1
	}
	return len(src)
}

@(private = "file")
can_start_quote :: proc "contextless" (src: []u8, pos: int, fam: Family, in_flow: bool) -> bool {
	if pos == 0 {
		return true
	}
	prev := src[pos - 1]
	if fam == .Yaml {
		if prev == '\n' || prev == '\r' {
			return true
		}
		if is_hws(prev) {
			k := pos - 1
			for k > 0 && is_hws(src[k - 1]) {
				k -= 1
			}
			if k == 0 || src[k - 1] == '\n' || src[k - 1] == '\r' {
				return true
			}
			ch := src[k - 1]
			if ch == ':' || ch == ',' || ch == '[' || ch == '{' || ch == '?' {
				return true
			}
			if ch == '-' {
				return k == 1 || is_ascii_ws(src[k - 2]) || src[k - 2] == '[' || src[k - 2] == ',' || src[k - 2] == '?' || src[k - 2] == ':'
			}
			// Allow YAML `&anchor` / `!tag` property tokens before a quoted scalar.
			t := k - 1
			for t > 0 && !is_ascii_ws(src[t - 1]) && src[t - 1] != '[' && src[t - 1] != '{' && src[t - 1] != ',' {
				t -= 1
			}
			tok := src[t:k]
			if (tok[0] == '&' && len(tok) >= 2) || tok[0] == '!' {
				return t == 0 || is_ascii_ws(src[t - 1]) || src[t - 1] == '[' || src[t - 1] == '{' || src[t - 1] == ',' || src[t - 1] == ':'
			}
			return false
		}
		if !in_flow {
			return false
		}
		return prev == '[' || prev == '{' || prev == ',' || prev == ':'
	}
	if is_ascii_ws(prev) {
		return true
	}
	return prev == '[' || prev == '{' || prev == ',' || prev == ':' || ((fam == .Toml || fam == .Lua) && prev == '=') || (fam == .Toml && prev == '.')
}

@(private = "file")
skip_comment_in_buf :: proc "contextless" (src: []u8, i: int, fam: Family) -> (next: int, skipped: bool) {
	syn := RANGE_SYNTAX[fam]
	b := src[i]
	if .C_Comments in syn && i + 1 < len(src) && b == '/' {
		if src[i + 1] == '/' {
			nl := bytes.index_byte(src[i:], '\n')
			return (i + nl) if nl >= 0 else len(src), true
		}
		if src[i + 1] == '*' {
			for j := i + 2; j + 1 < len(src); j += 1 {
				if src[j] == '*' && src[j + 1] == '/' {
					return j + 2, true
				}
			}
			return len(src), true
		}
	}
	if .Hash_Comments in syn && b == '#' {
		nl := bytes.index_byte(src[i:], '\n')
		return (i + nl) if nl >= 0 else len(src), true
	}
	if .Bang_Comments in syn && b == '!' {
		nl := bytes.index_byte(src[i:], '\n')
		return (i + nl) if nl >= 0 else len(src), true
	}
	if .Dash_Comments in syn && i + 1 < len(src) && b == '-' && src[i + 1] == '-' {
		if i + 2 < len(src) && src[i + 2] == '[' {
			if end, matched := scan_lua_long_close(src, i + 2); matched {
				return end, true
			}
		}
		nl := bytes.index_byte(src[i:], '\n')
		return (i + nl) if nl >= 0 else len(src), true
	}
	return i, false
}

// Advances past a Lua `[=[...]=]` long bracket starting at `pos` (`src[pos] == '['`).
// Returns `(end_after_close, true)` when `pos` opens a valid long bracket.
@(private)
scan_lua_long_close :: proc "contextless" (src: []u8, pos: int) -> (end: int, matched: bool) {
	n := len(src)
	if pos >= n || src[pos] != '[' {
		return pos, false
	}
	p := pos + 1
	for p < n && src[p] == '=' {
		p += 1
	}
	if p >= n || src[p] != '[' {
		return pos, false
	}
	eq := p - pos - 1
	p += 1
	for p < n {
		if src[p] == ']' && p + eq + 1 < n {
			ok := true
			for k in 0 ..< eq {
				if src[p + 1 + k] != '=' { ok = false; break }
			}
			if ok && src[p + eq + 1] == ']' {
				return p + eq + 2, true
			}
		}
		p += 1
	}
	return n, true
}

// Skips a YAML `|` / `>` block scalar header and its entire indented body cleanly.
@(private = "file")
skip_yaml_block_scalar :: proc "contextless" (src: []u8, i: int) -> (next: int, matched: bool) {
	if i > 0 && !is_ascii_ws(src[i - 1]) {
		return i, false
	}
	nl := bytes.index_byte(src[i:], '\n')
	if nl < 0 {
		return i, false
	}
	hdr_end := i + nl
	ce := hdr_end - 1 if (hdr_end > i && src[hdr_end - 1] == '\r') else hdr_end
	p := i + 1
	for p < ce && ((src[p] >= '0' && src[p] <= '9') || src[p] == '+' || src[p] == '-') {
		p += 1
	}
	for p < ce && is_hws(src[p]) {
		p += 1
	}
	if p < ce && src[p] != '#' {
		return i, false
	}
	if i == 0 {
		return len(src), true
	}
	hdr_ind := len(edit.line_indent(src, u64(i)))
	last_end := hdr_end + 1
	pos := hdr_end + 1
	for pos < len(src) {
		nl2 := bytes.index_byte(src[pos:], '\n')
		le := (pos + nl2) if nl2 >= 0 else len(src)
		ce2 := le - 1 if (le > pos && src[le - 1] == '\r') else le
		sp := 0
		for pos + sp < ce2 && src[pos + sp] == ' ' {
			sp += 1
		}
		if pos + sp < ce2 {
			if sp <= hdr_ind {
				break
			}
			last_end = (le + 1) if nl2 >= 0 else le
		}
		if nl2 < 0 {
			break
		}
		pos = le + 1
	}
	return last_end, true
}

@(private)
node_allows_trailing_comma :: proc "contextless" (doc: ^tape.Document, id: Format_Id, fam: Family, node: tape.Node_Index) -> bool {
	nd := doc.nodes[node]
	st := tape.style(doc, node)
	#partial switch fam {
	case .Json: return id == .Jsonc || id == .Json5
	case .Yaml: return st == .Flow
	case .Toml: return nd.kind == .Array || id == .Toml_1_1
	case .Hcl:  return st == .Flow
	case .Lua:  return nd.kind >= .Array
	}
	return false
}

@(private)
container_has_trailing_comma :: proc "contextless" (doc: ^tape.Document, fam: Family, vn: tape.Node_Index) -> (has_comma, valid_sample: bool) {
	return edit.container_has_trailing_comma(doc, range_style_spec(.Json, fam), vn)
}

// ============================================================================
// Post-`write()` style transforms (trailing commas, safe quotes, wrap, alignment)
// ============================================================================

@(private = "file")
is_bare_ident :: proc "contextless" (s: []u8, allow_dollar: bool) -> bool #no_bounds_check {
	if len(s) == 0 {
		return false
	}
	for b, idx in s {
		if !((b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || b == '_' || (allow_dollar && b == '$') || (idx > 0 && b >= '0' && b <= '9')) {
			return false
		}
	}
	return true
}

@(private)
apply_trailing_commas :: proc(buf: ^[dynamic]u8, id: Format_Id, fam: Family, allocator: runtime.Allocator) -> runtime.Allocator_Error {
	src := buf^[:]
	if bytes.index_byte(src, '\n') < 0 {
		return nil
	}
	stack := make([dynamic]bool, 0, 16, allocator) or_return
	defer delete(stack)
	out := make([dynamic]u8, 0, len(src) + 16, allocator) or_return
	defer delete(out)

	last_tok_end := -1
	last_tok_ch := u8(0)
	copied := 0
	i := 0
	for i < len(src) {
		b := src[i]
		if fam == .Hcl && b == '<' && i + 1 < len(src) && src[i + 1] == '<' {
			if nxt, matched := hcl.skip_heredoc(src, i, true); matched {
				last_tok_end = nxt
				last_tok_ch = ',' // Never append `,` directly after a heredoc closing `EOF` marker.
				i = nxt
				continue
			}
		}
		if fam == .Lua && b == '[' {
			if nxt, matched := scan_lua_long_close(src, i); matched {
				last_tok_end = nxt
				last_tok_ch = ']'
				i = nxt
				continue
			}
		}
		if (b == '"' || b == '\'') && can_start_quote(src, i, fam, len(stack) > 0) {
			if fam == .Toml && i + 2 < len(src) && src[i + 1] == b && src[i + 2] == b {
				stop := scan_toml_multiline_close(src, i)
				last_tok_end = stop
				last_tok_ch = b
				i = stop
				continue
			}
			end := scan_quote_close(src, i, fam)
			if end >= len(src) {
				break
			}
			last_tok_end = end + 1
			last_tok_ch = b
			i = end + 1
			continue
		}
		if nxt, sk := skip_comment_in_buf(src, i, fam); sk {
			i = nxt
			continue
		}
		if is_ascii_ws(b) {
			i += 1
			continue
		}
		if b == '[' || b == '{' {
			is_blk := fam == .Hcl && b == '{' && last_tok_ch != '=' && last_tok_ch != '[' && last_tok_ch != ',' && last_tok_ch != ':'
			append(&stack, is_blk) or_return
		} else if b == ']' || b == '}' {
			allow := len(stack) > 0
			if allow {
				is_hcl_block := pop(&stack)
				if b == '}' && (is_hcl_block || id == .Toml_1_0) {
					allow = false
				}
			}
			if allow && last_tok_end > copied && last_tok_ch != ',' && last_tok_ch != '[' && last_tok_ch != '{' && bytes.index_byte(src[last_tok_end:i], '\n') >= 0 {
				append(&out, ..src[copied:last_tok_end]) or_return
				append(&out, ',') or_return
				copied = last_tok_end
			}
		}
		last_tok_end = i + 1
		last_tok_ch = b
		i += 1
	}
	if copied == 0 {
		return nil
	}
	append(&out, ..src[copied:]) or_return
	resize(buf, len(out)) or_return
	copy(buf^[:], out[:])
	return nil
}

@(private)
normalize_quotes :: proc(buf: ^[dynamic]u8, id: Format_Id, fam: Family, style: Range_Style, ascii, root_in_flow: bool, allocator: runtime.Allocator, yaml_in_value := false) -> runtime.Allocator_Error {
	if (style.quote == .Default && style.key_quote == .Default) || (fam == .Json && id != .Json5) || .Quote_Styles not_in RANGE_SYNTAX[fam] {
		return nil
	}
	src := buf^[:]
	out := make([dynamic]u8, 0, len(src) + 16, allocator) or_return
	defer delete(out)

	flow_depth := 1 if root_in_flow else 0
	yaml_expect_val := true
	yaml_line_value := yaml_in_value
	yaml_in_plain := false
	i := 0
	for i < len(src) {
		b := src[i]
		if nxt, sk := skip_comment_in_buf(src, i, fam); sk {
			append(&out, ..src[i:nxt]) or_return
			i = nxt
			continue
		}
		if fam == .Yaml && flow_depth == 0 {
			if b == '\n' || b == '\r' {
				yaml_expect_val, yaml_line_value, yaml_in_plain = true, false, false
				append(&out, b) or_return
				i += 1
				continue
			}
			if yaml_in_plain {
				append(&out, b) or_return
				i += 1
				continue
			}
			if is_hws(b) {
				append(&out, b) or_return
				i += 1
				continue
			}
			if yaml_expect_val {
				if (b == '-' || b == '?') && !yaml_line_value && (i + 1 >= len(src) || is_ascii_ws(src[i + 1])) {
					append(&out, b) or_return
					i += 1
					continue
				}
				if b == '&' || b == '!' {
					t := i + 1
					for t < len(src) && !is_ascii_ws(src[t]) { t += 1 }
					append(&out, ..src[i:t]) or_return
					i = t
					continue
				}
				if b == '|' || b == '>' {
					if nxt, matched := skip_yaml_block_scalar(src, i); matched {
						append(&out, ..src[i:nxt]) or_return
						i = nxt
						continue
					}
				}
				if b != '"' && b != '\'' && b != '[' && b != '{' {
					if yaml_line_value {
						yaml_in_plain = true
						append(&out, b) or_return
						i += 1
						continue
					}
					yaml_expect_val = false
				}
			} else if !yaml_line_value && b == ':' && (i + 1 >= len(src) || is_ascii_ws(src[i + 1])) {
				yaml_line_value, yaml_expect_val = true, true
			}
		}
		if b == '[' || b == '{' {
			flow_depth += 1
		} else if (b == ']' || b == '}') && flow_depth > 0 {
			flow_depth -= 1
		}
		if fam == .Lua && b == '[' {
			if nxt, matched := scan_lua_long_close(src, i); matched {
				append(&out, ..src[i:nxt]) or_return
				i = nxt
				continue
			}
		}
		if (b != '"' && b != '\'') || !can_start_quote(src, i, fam, flow_depth > 0) {
			append(&out, b) or_return
			i += 1
			continue
		}
		if fam == .Yaml && flow_depth == 0 {
			yaml_expect_val = false
		}
		if fam == .Toml && i + 2 < len(src) && src[i + 1] == b && src[i + 2] == b {
			stop := scan_toml_multiline_close(src, i)
			append(&out, ..src[i:stop]) or_return
			i = stop
			continue
		}
		j := scan_quote_close(src, i, fam)
		if j >= len(src) {
			append(&out, ..src[i:]) or_return
			break
		}
		inner := src[i + 1 : j]
		q := b
		k := j + 1
		for k < len(src) && is_hws(src[k]) {
			k += 1
		}
		is_key := k < len(src) && src[k] == (u8('=') if (fam == .Toml || fam == .Lua) else u8(':'))
		want := style.key_quote if is_key else style.quote
		has_bs := bytes.index_byte(inner, '\\') >= 0
		handled := true
		if fam == .Json {
			if is_key && want == .Plain && is_bare_ident(inner, true) {
				append(&out, ..inner) or_return
			} else if want == .Single || want == .Double {
				tq := u8('\'') if want == .Single else u8('"')
				append(&out, tq) or_return
				for p := 0; p < len(inner); {
					if inner[p] == '\\' && p + 1 < len(inner) {
						if inner[p + 1] == q && q != tq {
							append(&out, inner[p + 1]) or_return
						} else {
							append(&out, '\\', inner[p + 1]) or_return
						}
						p += 2
					} else if inner[p] == tq {
						append(&out, '\\', tq) or_return
						p += 1
					} else {
						append(&out, inner[p]) or_return
						p += 1
					}
				}
				append(&out, tq) or_return
			} else {
				handled = false
			}
		} else if fam == .Yaml {
			if want == .Plain && !has_bs && yaml.plain_safe_bytes(inner, flow_depth > 0, is_key, ascii) {
				for p := 0; p < len(inner); p += 1 {
					append(&out, inner[p]) or_return
					if q == '\'' && inner[p] == '\'' && p + 1 < len(inner) && inner[p + 1] == '\'' {
						p += 1
					}
				}
			} else if want == .Single && q == '"' && !has_bs && yaml.text_printable(inner, ascii) {
				append(&out, '\'') or_return
				for c in inner {
					if c == '\'' { append(&out, `''`) or_return } else { append(&out, c) or_return }
				}
				append(&out, '\'') or_return
			} else if want == .Double && q == '\'' {
				append(&out, '"') or_return
				for p := 0; p < len(inner); p += 1 {
					c := inner[p]
					if c == '\'' && p + 1 < len(inner) && inner[p + 1] == '\'' {
						append(&out, '\'') or_return
						p += 1
					} else if c == '"' || c == '\\' {
						append(&out, '\\', c) or_return
					} else {
						append(&out, c) or_return
					}
				}
				append(&out, '"') or_return
			} else {
				handled = false
			}
		} else {
			if want == .Single && q == '"' && !has_bs {
				can_s := true
				for c in inner {
					if c == '\'' || c == '\r' || c == '\n' || (c < 0x20 && c != '\t') || c == 0x7f || (ascii && c >= 0x80) {
						can_s = false
						break
					}
				}
				if can_s {
					append(&out, '\'') or_return
					append(&out, ..inner) or_return
					append(&out, '\'') or_return
				} else {
					handled = false
				}
			} else if want == .Double && q == '\'' {
				append(&out, '"') or_return
				for c in inner {
					if c == '"' || c == '\\' {
						append(&out, '\\', c) or_return
					} else if c == '\t' {
						append(&out, `\t`) or_return
					} else {
						append(&out, c) or_return
					}
				}
				append(&out, '"') or_return
			} else {
				handled = false
			}
		}
		if !handled {
			append(&out, ..src[i : j + 1]) or_return
		}
		i = j + 1
	}
	resize(buf, len(out)) or_return
	copy(buf^[:], out[:])
	return nil
}

@(private)
break_inline_container :: proc(buf: ^[dynamic]u8, fam: Family, style: Range_Style, allocator: runtime.Allocator) -> runtime.Allocator_Error {
	src := buf^[:]
	if len(src) < 2 || bytes.index_byte(src, '\n') >= 0 {
		return nil
	}
	open_b := src[0]
	close_b := src[len(src) - 1]
	if !((open_b == '[' && close_b == ']') || (open_b == '{' && close_b == '}')) {
		return nil
	}
	inner := bytes.trim_space(src[1 : len(src) - 1])
	if len(inner) == 0 {
		return nil
	}

	step := int(style.indent_width) if style.indent_width > 0 else (1 if style.indent_char == '\t' else 2)
	out := make([dynamic]u8, 0, len(src) + 32, allocator) or_return
	defer delete(out)
	append(&out, open_b, '\n') or_return
	for _ in 0 ..< step {
		append(&out, style.indent_char) or_return
	}

	depth := 0
	i := 0
	for i < len(inner) {
		b := inner[i]
		if (b == '"' || b == '\'') && can_start_quote(inner, i, fam, true) {
			stop := min(len(inner), scan_quote_close(inner, i, fam) + 1)
			append(&out, ..inner[i:stop]) or_return
			i = stop
			continue
		}
		if b == '[' || b == '{' {
			depth += 1
		} else if b == ']' || b == '}' {
			depth -= 1
		}
		if b == ',' && depth == 0 {
			append(&out, ',', '\n') or_return
			for _ in 0 ..< step {
				append(&out, style.indent_char) or_return
			}
			i += 1
			for i < len(inner) && is_hws(inner[i]) {
				i += 1
			}
			continue
		}
		append(&out, b) or_return
		i += 1
	}
	if style.trailing_comma {
		append(&out, ',') or_return
	}
	append(&out, '\n', close_b) or_return
	resize(buf, len(out)) or_return
	copy(buf^[:], out[:])
	return nil
}

@(private)
apply_member_alignment :: proc(buf: ^[dynamic]u8, base_indent: []u8, align_col: int, allocator: runtime.Allocator) -> runtime.Allocator_Error {
	if align_col <= 0 || len(buf^) == 0 || bytes.index_byte(buf^[:], '\n') >= 0 {
		return nil
	}
	s := buf^[:]
	i := 0
	for i < len(s) && is_hws(s[i]) {
		i += 1
	}
	key_start := i
	for i < len(s) && !is_hws(s[i]) && s[i] != '=' {
		i = min(len(s), scan_quote_close(s, i, .Toml) + 1) if (s[i] == '"' || s[i] == '\'') else (i + 1)
	}
	key_end := i
	for i < len(s) && is_hws(s[i]) {
		i += 1
	}
	if i >= len(s) || s[i] != '=' {
		return nil
	}
	val_start := i + 1
	for val_start < len(s) && is_hws(s[val_start]) {
		val_start += 1
	}
	key_cols := utf8_cols(base_indent) + utf8_cols(s[key_start:key_end])
	out := make([dynamic]u8, 0, len(s) + 16, allocator) or_return
	defer delete(out)
	append(&out, ..s[:key_end]) or_return
	for _ in 0 ..< max(1, align_col - key_cols) {
		append(&out, ' ') or_return
	}
	append(&out, "= ") or_return
	append(&out, ..s[val_start:]) or_return
	resize(buf, len(out)) or_return
	copy(buf^[:], out[:])
	return nil
}
