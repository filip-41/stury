package yaml

import "base:runtime"
import "core:bytes"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import ops_write "stury:lib/ops/write"

// YAML edit value validation, overlay scalar spelling, scalar classification, and key formatting.

@(private)
validate_raw_value :: proc(raw: []u8, spec: Spec, yaml_opts: tape.Yaml_Options, a: runtime.Allocator) -> Edit_Error {
	if len(raw) == 0 || kernel.is_ws(raw[0]) || raw[0] == '#' || raw[0] == '%' || holds_marker(raw) {
		return edit.refuse(.Unspellable_Value, "invalid raw YAML value")
	}
	doc, val, _, err := build_value(raw, spec, yaml_opts, a)
	defer tape.destroy_document(&doc)
	if err != nil { return edit.refuse(.Unspellable_Value, "raw YAML value failed parse") }
	if int(val) < len(doc.nodes) {
		n := doc.nodes[val]
		if n.kind <= .Plain && n.n == 0 && len(tape.facts_of(&doc, val)) == 0 {
			return edit.refuse(.Unspellable_Value, "raw YAML value is empty")
		}
	}
	return nil
}

@(private)
build_value :: proc(src: []u8, spec: Spec, yaml_opts: tape.Yaml_Options, a: runtime.Allocator) -> (doc: tape.Document, value: tape.Node_Index, offset: u64, err: tape.Error) {
	text := src
	anchors := make([dynamic]u8, 0, 64, a) or_return
	handles := make([dynamic]u8, 0, 64, a) or_return
	named := 0
	for tries := 0; ; tries += 1 {
		doc, err = build(text, spec, {format = yaml_opts}, a)
		if err == nil {
			if named > 0 { value, _ = tape.element(tape.Reader{doc = &doc}, tape.ROOT, named) }
			return doc, value, offset, nil
		}
		f, is_fault := err.(tape.Fault)
		if !is_fault || f.rules != &RULES || tries == 64 { return doc, 0, 0, err }
		#partial switch Detail(f.detail) {
		case .Undefined_Alias:
			rest := text[f.at + 1:]
			name := 0
			for name < len(rest) && !kernel.is_ws(rest[name]) && bytes.index_byte(transmute([]u8)string(",[]{}"), rest[name]) < 0 { name += 1 }
			append(&anchors, "- ") or_return
			append(&anchors, '&') or_return
			append(&anchors, ..rest[:name]) or_return
			append(&anchors, " ~\n") or_return
			named += 1
		case .Undeclared_Handle:
			rest := text[f.at:]
			bang := bytes.index_byte(rest[1:], '!') + 2
			append(&handles, "%TAG ") or_return
			append(&handles, ..rest[:bang]) or_return
			append(&handles, " tag:stury,0:\n") or_return
		case:
			return doc, 0, 0, err
		}
		tape.destroy_document(&doc)
		b := make([dynamic]u8, 0, len(handles) + len(anchors) + len(src) + 64, a) or_return
		if len(handles) > 0 { append(&b, ..handles[:]) or_return; append(&b, "---\n") or_return }
		if named == 0 {
			offset = u64(len(b))
			append(&b, ..src) or_return
		} else {
			append(&b, ..anchors[:]) or_return
			append(&b, "- ") or_return
			offset = u64(len(b))
			for c in src {
				append(&b, c) or_return
				if c == '\n' { append(&b, "  ") or_return }
			}
		}
		text = b[:]
	}
}

@(private)
holds_marker :: proc(src: []u8) -> bool {
	for ls := 0; ls < len(src); {
		if rest := src[ls:]; len(rest) >= 3 && (string(rest[:3]) == "---" || string(rest[:3]) == "...") && (len(rest) == 3 || kernel.is_ws(rest[3])) {
			return true
		}
		nl := bytes.index_byte(src[ls:], '\n')
		if nl < 0 { break }
		ls += nl + 1
	}
	return false
}

@(private)
spell_overlay_value :: proc(cx: ^Cx, h: Handle, n: ^edit.Edit_Node, style: tape.Style, out: ^[dynamic]u8, skip_root_tags := false) -> Edit_Error {
	if n.val.kind == .Base_Ref && len(n.facts) == 0 && !cx.opts.reflow {
		v := u32(n.val.base_ref)
		if int(v) < len(cx.doc.nodes) {
			tag_span: []u8
			if !skip_root_tags {
				for f in tape.facts_of(cx.doc, tape.Node_Index(v)) {
					if f.kind == .Tag {
						tag_span = tape.span_bytes(cx.doc, f.lo, f.n)
						break
					}
				}
			}
			if len(tag_span) == 0 || !is_block(cx, v) {
				basis := basis_of(cx, v)
				src := cx.src[cx.lo[v]:cx.hi[v]]
				if len(tag_span) > 0 {
					append(out, ..tag_span) or_return
					if len(src) > 0 { append(out, ' ') or_return }
				}
				pair := cx.doc.nodes[v].kind == .Object && (cx.flags[v] & {.Flow, .Bracket} == {.Flow})
				if pair { append(out, '{') or_return }
				for ls := 0; ls < len(src); {
					nl := bytes.index_byte(src[ls:], '\n')
					stop := len(src) if nl < 0 else ls + nl + 1
					line := src[ls:stop]
					if ls > 0 {
						cut := 0
						for cut < basis && cut < len(line) && line[cut] == ' ' { cut += 1 }
						line = line[cut:]
					}
					append(out, ..line) or_return
					ls = stop
				}
				if pair { append(out, '}') or_return }
				return nil
			}
		}
	}

	if n.val.kind == .String && style != .None {
		step_ind := int(cx.opts.indent) if cx.opts.indent > 0 else 2
		if b := spell_styled_scalar(n.val.text, style, step_ind, cx.a) or_return; b != nil {
			append(out, ..b) or_return
			return nil
		}
	}
	if prefix, _, rok := yaml_radix_spec(cx.yaml_opts.dialect, style); rok && (skip_root_tags || len(n.facts) <= 1) {
		hex_upper := false
		if style == .Hex {
			_, hex_upper = edit.base_hex_case(cx.doc, n.base)
		}
		if wrote := edit.append_radix_int(out, n.val, style, prefix if style == .Octal else "0o", hex_upper = hex_upper) or_return; wrote {
			return nil
		}
	}

	if cx.yaml_opts.dialect != .Failsafe && style == .None && len(n.facts) == 0 {
		#partial switch n.val.kind {
		case .Null:
			append(out, "null") or_return
			return nil
		case .True:
			append(out, "true") or_return
			return nil
		case .False:
			append(out, "false") or_return
			return nil
		case .Int:
			nbuf: [32]u8 = ---
			k := spell.put_i64(&nbuf[0], n.val.i)
			append(out, ..nbuf[:k]) or_return
			return nil
		case .Uint:
			nbuf: [32]u8 = ---
			k := spell.put_u64(&nbuf[0], n.val.u)
			append(out, ..nbuf[:k]) or_return
			return nil
		case .Float:
			nbuf: [32]u8 = ---
			if k, ok := spell.put_f64(&nbuf[0], n.val.f); ok {
				append(out, ..nbuf[:k]) or_return
				has_dot_or_exp := false
				for ch in nbuf[:k] {
					if ch == '.' || ch == 'e' || ch == 'E' { has_dot_or_exp = true; break }
				}
				if !has_dot_or_exp { append(out, ".0") or_return }
				return nil
			}
			if cx.yaml_opts.dialect == .Json {
				return edit.refuse(.Unspellable_Value, "value cannot be spelled in YAML")
			}
			append(out, ".nan" if n.val.f != n.val.f else ("-.inf" if n.val.f < 0 else ".inf")) or_return
			return nil
		case .String:
			s := n.val.text
			shape, valid := shape_of(s, Place{block = true})
			if !valid {
				return edit.refuse(.Unspellable_Value, "value cannot be spelled in YAML")
			}
			if shape == .Plain {
				append(out, s) or_return
				return nil
			}
			if shape == .Single {
				if spelled, ok := spell_scalar_bytes(s, Place{block = true}, cx.a); ok {
					append(out, ..spelled) or_return
					return nil
				}
			}
		}
	}

	mat_opts := edit.Materialize_Options{flags = {.Skip_Root_Tags, .Skip_Root_Directives}} if skip_root_tags else edit.Materialize_Options{flags = {.Include_Root_Comments, .Include_Root_Foot}}
	tmp_doc := edit.materialize_subtree(cx.ov, h, tape.NO_NODE, mat_opts, cx.a) or_return
	defer tape.destroy_document(&tmp_doc)
	step_ind := u8(0) if style == .Flow else (u8(cx.opts.indent) if cx.opts.indent > 0 else 2)
	encoded, _, werr := write(&tmp_doc, cx.spec, {indent = step_ind, format = cx.yaml_opts}, cx.a)
	if werr != nil { return convert_write_error(werr) }
	append(out, ..encoded) or_return
	return nil
}

@(private)
spell_styled_scalar :: proc(s: string, style: tape.Style, ind: int, a: runtime.Allocator) -> ([]u8, Edit_Error) {
	f := facts_of_text(s, false)
	if f.invalid { return nil, edit.refuse(.Unspellable_Value, "YAML string must be valid UTF-8") }
	out: ops_write.Out
	if err := ops_write.out_start(&out, a, {}, ops_write.ROOM_MAX); err != nil { return nil, err }
	wrote := false
	#partial switch style {
	case .Single:
		if !f.escapes && !f.line_ends { put_single(&out, s); wrote = true }
	case .Double:
		put_double(&out, s, false); wrote = true
	case .Literal, .Folded:
		if block_fits(s, f, Place{block = true, keeps = style}) {
			put_block(&out, s, .Folded if style == .Folded else .Literal, ind)
			wrote = true
		}
	case .Plain:
		if !f.escapes && !f.line_ends && !f.tab && plain_fits(s, false) && !reads_as_other(s) { put_str(&out, s); wrote = true }
	}
	if !wrote { ops_write.out_drop(&out); return nil, nil }
	res, werr := ops_write.out_finish(&out)
	if werr != nil { return nil, convert_write_error(werr) }
	return res, nil
}

@(private)
convert_write_error :: proc "contextless" (werr: Write_Error) -> Edit_Error {
	return edit.convert_write_error(werr, ops_write.Refused, "value cannot be spelled in YAML", "YAML write failed")
}

@(private)
trim_break :: proc "contextless" (text: []u8) -> []u8 {
	t := text
	if len(t) > 0 && t[len(t) - 1] == '\n' {
		t = t[:len(t) - 1]
		if len(t) > 0 && t[len(t) - 1] == '\r' { t = t[:len(t) - 1] }
	}
	return t
}

@(private)
may_be_block :: proc "contextless" (t: []u8) -> bool {
	if len(t) == 0 { return false }
	switch t[0] {
	case '-', '?', '|', '>', '!', '&': return true
	}
	if t[len(t) - 1] == ':' { return true }
	for i := 0; i + 1 < len(t); i += 1 {
		if t[i] == ':' && (t[i + 1] == ' ' || t[i + 1] == '\t') { return true }
	}
	return false
}

// Classifies single-line inline YAML scalars (plain, single-quoted, or double-quoted) without allocating.
@(private)
is_simple_yaml_scalar :: proc "contextless" (t: []u8) -> bool #no_bounds_check {
	n := len(t)
	if n == 0 {
		return true
	}
	if t[0] == '\'' && n >= 2 && t[n - 1] == '\'' {
		for i := 1; i < n - 1; {
			if t[i] == '\'' {
				if i + 1 < n - 1 && t[i + 1] == '\'' {
					i += 2
					continue
				}
				return false
			}
			i += 1
		}
		return true
	}
	if t[0] == '"' && n >= 2 && t[n - 1] == '"' {
		for i := 1; i < n - 1; {
			if t[i] == '\\' {
				i += 2
				if i > n - 1 {
					return false
				}
				continue
			}
			if t[i] == '"' {
				return false
			}
			i += 1
		}
		return true
	}
	if !may_be_block(t) {
		return true
	}
	if t[0] == '-' && n >= 2 && t[1] != ' ' && t[1] != '\t' {
		if t[n - 1] == ':' {
			return false
		}
		for i := 1; i + 1 < n; i += 1 {
			if t[i] == ':' && (t[i + 1] == ' ' || t[i + 1] == '\t') {
				return false
			}
		}
		return true
	}
	return false
}

// Validates single-line ASCII Core YAML scalar fragments without allocating.
@(private)
is_valid_simple_core_scalar :: proc "contextless" (t: []u8) -> bool #no_bounds_check {
	n := len(t)
	if n == 0 || n > KEY_MAX {
		return false
	}
	if t[0] == '\'' {
		if n < 2 || t[n - 1] != '\'' {
			return false
		}
		for i := 1; i < n - 1; {
			c := t[i]
			if c < 0x20 || c >= 0x7f {
				return false
			}
			if c == '\'' {
				if i + 1 < n - 1 && t[i + 1] == '\'' {
					i += 2
					continue
				}
				return false
			}
			i += 1
		}
		return true
	}
	s := string(t)
	if plainly_safe(s) {
		return true
	}
	if t[0] == '-' && n >= 2 && t[n - 1] != ' ' && ((t[1] >= '0' && t[1] <= '9') || t[1] == '.') {
		for c in t[1:] {
			if !SAFE_PLAIN[c] {
				return false
			}
		}
		return true
	}
	return false
}

@(private)
shape_text :: proc(cx: ^Cx, t: []u8) -> Text_Shape {
	nl := bytes.index_byte(t, '\n')
	if nl < 0 && is_simple_yaml_scalar(t) { return {form = .Inline} }
	doc, value, offset, err := build_value(t, cx.spec, cx.yaml_opts, cx.a)
	defer tape.destroy_document(&doc)
	if err != nil { return {form = .Inline if nl < 0 else .Lines} }
	root := doc.nodes[value]
	switch {
	case is_container(root.kind) && !is_flow(&doc, root):
		head := 0
		if start := props_lo(&doc, u32(value) + 1, root.lo) if root.kind == .Object && root.n > 1 else root.lo; nl >= 0 && u64(nl) + offset < start {
			head = len(trim_break(t[:nl + 1]))
		}
		return {form = .Block, seq = root.kind == .Array, head = head}
	case root.kind == .String && is_block_scalar_style(text_style_of(root.spelling)):
		return {form = .Literal}
	}
	return {form = .Inline if nl < 0 else .Lines}
}

@(private)
spell_scalar_bytes :: proc(s: string, at: Place, a: runtime.Allocator) -> ([]u8, bool) {
	shape, valid := shape_of(s, at)
	if !valid { return nil, false }
	if shape == .Plain {
		buf, err := make([]u8, len(s), a)
		if err != nil { return nil, false }
		copy(buf, s)
		return buf, true
	}
	if shape == .Single && bytes.index_byte(transmute([]u8)s, '\'') < 0 {
		buf, err := make([]u8, len(s) + 2, a)
		if err != nil { return nil, false }
		buf[0] = '\''
		copy(buf[1:], s)
		buf[len(s) + 1] = '\''
		return buf, true
	}
	out: ops_write.Out
	if ops_write.out_start(&out, a, {}, ops_write.ROOM_MAX) != nil { return nil, false }
	put_scalar(&out, s, shape, false)
	res, err := ops_write.out_finish(&out)
	return res, err == nil
}

@(private)
spell_key :: proc(name: string, flow: bool, a: runtime.Allocator, keeps := tape.Style.None) -> ([]u8, Edit_Error) {
	if len(name) > KEY_MAX { return nil, edit.refuse(.Bad_Name, "YAML implicit key exceeds 1024 bytes") }
	spelled, ok := spell_scalar_bytes(name, Place{flow = flow, key = true, keeps = keeps}, a)
	if !ok { return nil, edit.refuse(.Bad_Name, "YAML key is not valid UTF-8") }
	return spelled, nil
}

@(private)
set_key :: proc(cx: ^Cx, k: u32, name: string) -> Edit_Error {
	claim_seen(cx, k, 0xff, "conflicting edits on same key") or_return
	lo, hi := cx.lo[k], cx.hi[k]
	keeps := tape.Style.None
	if nd := cx.doc.nodes[k]; nd.kind == .String && .Alias not_in cx.flags[k] {
		if style := text_style_of(nd.spelling); style == .Single || style == .Double { keeps = style }
	}
	spelled := spell_key(name, .Flow in cx.flags[k], cx.a, keeps) or_return
	b := make([dynamic]u8, 0, len(spelled) + 4, cx.a) or_return
	if lo == hi && lo > 0 && !kernel.is_ws(cx.src[lo - 1]) && bytes.index_byte(transmute([]u8)string(",[{"), cx.src[lo - 1]) < 0 {
		append(&b, ' ') or_return
	}
	append(&b, ..spelled) or_return
	if hi > lo && cx.src[hi - 1] == '\n' { append(&b, cx.eol) or_return }
	return add_splice(cx, lo, hi, b[:], tape.Node_Index(k), false)
}

@(private)
spelled_as_before :: proc(cx: ^Cx, v: u32, s: string, t: []u8, style: tape.Style) -> []u8 {
	if cx.doc.nodes[v].kind != .String || len(t) == 0 || style == .None { return t }
	if (style == .Literal || style == .Folded) && .Flow not_in cx.flags[v] {
		if style == .Folded && t[0] == '|' { return folded_as_before(cx, s, t) }
		if style == .Literal && t[0] == '|' { return t }
		step_ind := int(cx.opts.indent) if cx.opts.indent > 0 else 2
		if b, err := spell_styled_scalar(s, style, step_ind, cx.a); err == nil && b != nil {
			return trim_break(b)
		}
		return t
	}
	if t[0] == '"' || (style != .Single && style != .Double) { return t }
	quote: u8 = '\'' if style == .Single else '"'
	spelled, ok := spell_scalar_bytes(s, Place{flow = .Flow in cx.flags[v], keeps = style}, cx.a)
	return spelled if ok && len(spelled) > 0 && spelled[0] == quote else t
}

@(private)
folded_as_before :: proc(cx: ^Cx, s: string, t: []u8) -> []u8 {
	body := bytes.trim_right(transmute([]u8)s, {'\n'})
	nl := bytes.index_byte(t, '\n')
	if t[0] != '|' || nl < 0 || bytes.index_byte(body, '\n') >= 0 { return t }
	shape, valid := shape_of(s, Place{block = true, keeps = .Folded})
	if !valid || shape != .Folded { return t }
	ind := 0
	for nl + 1 + ind < len(t) && t[nl + 1 + ind] == ' ' { ind += 1 }
	out: ops_write.Out
	if ops_write.out_start(&out, cx.a, {}, ops_write.ROOM_MAX) != nil { return t }
	put_block(&out, s, .Folded, ind)
	spelled, err := ops_write.out_finish(&out)
	return trim_break(spelled) if err == nil else t
}
