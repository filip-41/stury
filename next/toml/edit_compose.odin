package toml

import "base:runtime"
import "core:bytes"
import "core:container/handle_map"
import "core:slice"
import "core:unicode/utf8"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// Section-tree composer for TOML 1.0 and TOML 1.1.
// Preserves untargeted sections, inline containers, comments, key quoting, and number spellings verbatim.

@(private = "file")
Toml_Section :: struct {
	header_lo, header_key_lo, header_key_hi, body_lo, body_hi, head_lo: u64,
	path:                                                               string,
	is_array:                                                           bool,
}

@(private = "file")
Section_Cx :: struct {
	ov:             ^edit.Overlay,
	doc:            ^tape.Document,
	src:            []u8,
	spec:           Spec,
	opts:           edit.Options,
	eol:            string,
	sections:       [dynamic]Toml_Section,
	sections_ready: bool,
	splices:        ^[dynamic]edit.Splice,
	dropped:        tape.Facts,
	reflowed:       bool,
	allocator:      runtime.Allocator,
}

// Walk frame for structural TOML edits:
// - `path_pref`: canonical dotted path in `cx.src` (used to match existing `cx.sections`).
// - `out_path_pref`: canonical dotted path in the emitted output (tracks ancestor renames for new headers).
// - `owner_sec`: enclosing `[header]` / `[[aot]]` source path in `cx.src`.
// - `dot_pref`: relative dotted prefix inside `owner_sec` (tracks ancestor renames for new dotted keys).
// - `span_lo..span_hi`: byte window isolating a single `[[aot]]` element and its subtables.
// - `in_inline`: true inside any bracketed `[...]` array or braced `{...}` inline table.
@(private = "file")
Section_Frame :: struct {
	h:                                             edit.Handle,
	path_pref, out_path_pref, owner_sec, dot_pref: string,
	span_lo, span_hi:                              u64,
	in_inline, inline_multiline, inline_is_obj:    bool,
}

@(private = "file")
Aot_Item :: struct {
	lo, hi:  u64,
	deleted: bool,
}

@(private = "file")
Member_Range :: struct {
	lo, hi:     u64,
	key_lo:     u64,
	is_section: bool,
}

@(private = "file")
Toml_Inline_Item :: struct {
	kn, vn:                      tape.Node_Index,
	head_lo, lo, hi:             u64,
	key_lo, key_hi:              u64,
	renamed_to:                  string,
	deleted, has_head:           bool,
}

@(private = "file")
Toml_Table_Member :: struct {
	kn, vn:                         tape.Node_Index,
	full_path, renamed_to:          string,
	ranges:                         [dynamic]Member_Range,
	is_section, is_dotted, deleted: bool,
}

@(private)
commit_section :: proc(ov: ^edit.Overlay, spec: Spec, opts := edit.Options{}, allocator := context.allocator) -> (edit.Commit_Result, edit.Error) {
	cx := Section_Cx {
		ov   = ov,
		doc  = ov.base if ov != nil else nil,
		src  = ov.base.src if ov != nil && ov.base != nil else nil,
		spec = spec,
		opts = opts,
	}
	tc := edit.Text_Composer {
		target        = as(spec),
		extra_clean   = true,
		req_root      = .Object,
		root_msg      = "TOML document root must be a table (object)",
		validate      = toml_edit_validate,
		validate_data = &cx.spec,
		fast_emit     = section_fast_emit,
		struct_emit   = section_struct_emit,
		frag_check    = section_frag_check,
		user          = &cx,
	}
	return edit.run_text_commit(ov, &tc, opts, allocator)
}

@(private = "file")
is_toml_doc :: #force_inline proc "contextless" (doc: ^tape.Document) -> bool {
	return doc.format == as(.Toml_1_0) || doc.format == as(.Toml_1_1)
}

@(private = "file")
toml_container_style :: #force_inline proc "contextless" (doc: ^tape.Document, at: tape.Node_Index) -> u16 {
	if at == tape.ROOT {
		return 0
	}
	if is_toml_doc(doc) {
		return doc.nodes[at].spelling & tape.CONTAINER_STYLE
	}
	name, _ := tape.fact_name(doc, at, .Style)
	switch name {
	case "inline":   return STYLE_INLINE
	case "dotted":   return STYLE_DOTTED
	case "implicit": return STYLE_IMPLICIT
	}
	return 0
}

@(private = "file")
section_fast_emit :: proc(user: rawptr, ov: ^edit.Overlay, doc: ^tape.Document, splices: ^[dynamic]edit.Splice, scratch: runtime.Allocator) -> (ok: bool, err: edit.Error) {
	cx := (^Section_Cx)(user)
	cx.allocator, cx.splices = scratch, splices
	it := handle_map.dynamic_iterator_make(&ov.nodes)
	for n in edit.dynamic_iter_next(&it) {
		if n.state == .Replaced && n.has_edits && n.base != tape.NO_NODE && doc.nodes[n.base].role == .Value {
			if n.base == tape.ROOT {
				return false, nil
			}
			if n.val.kind == .Null || n.val.kind == .None {
				return false, edit.refuse(.Unspellable_Value, "TOML has no null value", n.base)
			}
			if n.val.kind == .Raw {
				base_kind := doc.nodes[n.base].kind
				if (base_kind == .Object || base_kind == .Array) && toml_container_style(doc, n.base) != STYLE_INLINE {
					msg := "replacing a TOML array of tables requires reflow" if base_kind == .Array else "replacing a TOML header table requires reflow"
					reflow_or_refuse(cx, msg, n.base) or_return
					if cx.reflowed {
						return true, nil
					}
				}
				lo, hi, lok := edit.node_byte_span(doc, n.base)
				if !lok {
					return false, edit.refuse(.Bad_Handle, "cannot locate base value span", n.base)
				}
				edit.push_splice(cx.splices, lo, hi, transmute([]u8)n.val.text, n.base, subtree_only = true) or_return
			} else {
				emit_section_replace(cx, n.handle, n, {}) or_return
				if cx.reflowed {
					return true, nil
				}
			}
		}
	}
	return true, nil
}

@(private = "file")
section_struct_emit :: proc(user: rawptr, ov: ^edit.Overlay, doc: ^tape.Document, eol: string, splices: ^[dynamic]edit.Splice, dropped: ^tape.Facts, scratch: runtime.Allocator) -> edit.Error {
	_ = doc
	cx := (^Section_Cx)(user)
	cx.allocator, cx.splices, cx.eol = scratch, splices, eol
	if ov.root != edit.NO_HANDLE {
		compose_section_walk(cx, ov.root) or_return
	}
	dropped^ = cx.dropped
	return nil
}

@(private = "file")
is_simple_toml_scalar :: proc "contextless" (frag: []u8) -> bool {
	if len(frag) == 0 {
		return false
	}
	switch frag[0] {
	case '0' ..= '9', '-':
		sn, ok := spell.number_strict(frag, 0, u64(len(frag)))
		if !ok {
			return false
		}
		if sn.kind == .Int {
			return true
		}
		if sn.kind == .Float {
			for b in frag {
				if b == '.' || b == 'e' || b == 'E' {
					return true
				}
			}
		}
		return false
	case 't': return string(frag) == "true"
	case 'f': return string(frag) == "false"
	case '"':
		if len(frag) < 2 || frag[len(frag) - 1] != '"' {
			return false
		}
		for b in frag[1 : len(frag) - 1] {
			if b < 0x20 || b >= 0x7F || b == '"' || b == '\\' {
				return false
			}
		}
		return true
	}
	return false
}

@(private = "file")
section_frag_check :: proc(user: rawptr, out: []u8, recs: []edit.Splice_Record, scratch: runtime.Allocator) -> (bool, edit.Error) {
	cx := (^Section_Cx)(user)
	chk: [256]u8
	chk[0], chk[1], chk[2], chk[3] = 'v', ' ', '=', ' '
	for rec in recs {
		if !rec.subtree_only || rec.full_rewalk {
			return true, nil
		}
		frag := out[rec.dst_lo:rec.dst_hi]
		if is_simple_toml_scalar(frag) {
			continue
		}
		if len(frag) > len(chk) - 4 || bytes.index_byte(frag, '#') >= 0 || bytes.index_byte(frag, '\n') >= 0 || bytes.index_byte(frag, '\r') >= 0 || bytes.index_byte(frag, '[') >= 0 || bytes.index_byte(frag, '{') >= 0 {
			return true, nil
		}
		copy(chk[4:], frag)
		if verr := validate(chk[:4 + len(frag)], cx.spec, {}, scratch); verr != nil {
			return false, edit.convert_tape_error(verr)
		}
	}
	return false, nil
}

@(private = "file")
section_in_span :: #force_inline proc "contextless" (sec: Toml_Section, lo, hi: u64) -> bool {
	return sec.head_lo >= lo && sec.body_hi <= hi
}

@(private = "file")
path_matches_or_child :: proc "contextless" (sec_path, pref: string) -> bool {
	return sec_path == pref || (len(sec_path) > len(pref) && sec_path[:len(pref)] == pref && sec_path[len(pref)] == '.')
}

@(private = "file")
skip_toml_quoted :: proc "contextless" (src: []u8, start, hi: u64, allow_multiline := false) -> u64 {
	c, p := src[start], start
	if allow_multiline && p + 2 < hi && src[p + 1] == c && src[p + 2] == c {
		p += 3
		for p + 2 < hi {
			if c == '"' && src[p] == '\\' {
				p += 2
				continue
			}
			if src[p] == c && src[p + 1] == c && src[p + 2] == c {
				p += 3
				for p < hi && src[p] == c {
					p += 1
				}
				return p
			}
			p += 1
		}
		return p
	}
	p += 1
	for p < hi && src[p] != '\n' {
		if c == '"' && src[p] == '\\' && p + 1 < hi {
			p += 2
			continue
		}
		if src[p] == c {
			return p + 1
		}
		p += 1
	}
	return p
}

@(private = "file")
normalize_toml_header_path :: proc(cx: ^Section_Cx, raw: []u8) -> (res: string, err: edit.Error) {
	out := make([dynamic]u8, 0, len(raw) + 4, cx.allocator) or_return
	defer if err != nil {
		delete(out)
	}
	seg := make([dynamic]u8, 0, len(raw), cx.allocator) or_return
	defer delete(seg)
	n := u64(len(raw))
	for i, first := u64(0), true; i < n; {
		i = edit.skip_hws(raw, i, n)
		if i >= n {
			break
		}
		clear(&seg)
		if raw[i] == '\'' {
			i += 1
			for i < n && raw[i] != '\'' {
				append(&seg, raw[i]) or_return
				i += 1
			}
			if i < n {
				i += 1
			}
		} else if raw[i] == '"' {
			i += 1
			for i < n && raw[i] != '"' {
				if raw[i] == '\\' && i + 1 < n {
					i += 1
					switch raw[i] {
					case 'b': append(&seg, '\b') or_return
					case 't': append(&seg, '\t') or_return
					case 'n': append(&seg, '\n') or_return
					case 'f': append(&seg, '\f') or_return
					case 'r': append(&seg, '\r') or_return
					case 'e': append(&seg, 0x1B) or_return
					case 'x', 'u', 'U':
						digits := 2 if raw[i] == 'x' else (4 if raw[i] == 'u' else 8)
						if r, _, ok := hex_run(raw, int(i + 1), digits); ok {
							enc, en := utf8.encode_rune(rune(r))
							append(&seg, ..enc[:en]) or_return
							i += u64(digits)
						}
					case:
						append(&seg, raw[i]) or_return
					}
					i += 1
					continue
				}
				append(&seg, raw[i]) or_return
				i += 1
			}
			if i < n {
				i += 1
			}
		} else {
			start := i
			for i < n && raw[i] != '.' && raw[i] != ' ' && raw[i] != '\t' {
				i += 1
			}
			append(&seg, ..raw[start:i]) or_return
		}
		if !first {
			append(&out, '.') or_return
		}
		first = false
		toml_spell_key(string(seg[:]), &out) or_return
		i = edit.skip_hws(raw, i, n)
		if i < n && raw[i] == '.' {
			i += 1
		}
	}
	return string(out[:]), nil
}

@(private = "file")
ensure_toml_sections :: proc(cx: ^Section_Cx) -> edit.Error {
	if cx.sections_ready {
		return nil
	}
	cx.sections = make([dynamic]Toml_Section, 0, 8, cx.allocator) or_return
	scan_toml_sections(cx) or_return
	cx.sections_ready = true
	return nil
}

@(private = "file")
scan_toml_sections :: proc(cx: ^Section_Cx) -> edit.Error {
	src, n, in_bracket := cx.src, u64(len(cx.src)), 0
	for p := u64(0); p < n; {
		ls := p
		if q := edit.skip_hws(src, ls, n); in_bracket == 0 && q < n && src[q] == '[' {
			is_arr := q + 1 < n && src[q + 1] == '['
			start := q + (2 if is_arr else 1)
			r := start
			for r < n && src[r] != '\n' && src[r] != '\r' && src[r] != ']' {
				r = skip_toml_quoted(src, r, n) if (src[r] == '"' || src[r] == '\'') else r + 1
			}
			norm := normalize_toml_header_path(cx, src[start:r]) or_return
			head_lo := ls
			for head_lo > 0 {
				prev_ls := edit.line_start(src, head_lo - 1)
				if pq := edit.skip_hws(src, prev_ls, head_lo); pq < head_lo && src[pq] == '#' {
					head_lo = prev_ls
				} else {
					break
				}
			}
			if len(cx.sections) > 0 {
				cx.sections[len(cx.sections) - 1].body_hi = head_lo
			}
			nl := edit.next_line(src, r)
			if _, aerr := append(&cx.sections, Toml_Section{ls, start, r, nl, n, head_lo, norm, is_arr}); aerr != nil {
				delete(norm, cx.allocator)
				return aerr
			}
			p = nl
			continue
		}
		for p < n && src[p] != '\n' {
			c := src[p]
			if c == '#' {
				for p < n && src[p] != '\n' {
					p += 1
				}
				break
			}
			if c == '"' || c == '\'' {
				p = skip_toml_quoted(src, p, n, allow_multiline = true)
				continue
			}
			if c == '[' || c == '{' {
				in_bracket += 1
			} else if (c == ']' || c == '}') && in_bracket > 0 {
				in_bracket -= 1
			}
			p += 1
		}
		if p < n && src[p] == '\n' {
			p += 1
		}
	}
	return nil
}

@(private = "file")
append_toml_comments :: proc(cx: ^Section_Cx, values: []string, padded, inline: bool, out: ^[dynamic]u8, node: tape.Node_Index, lo: u64 = 0) -> edit.Error {
	if inline && len(values) > 1 {
		return edit.refuse(.Fact_No_Place, "a TOML line holds at most one inline comment", node, lo)
	}
	for line in values {
		for c in transmute([]u8)line {
			if (c < 0x20 && c != '\t') || c == 0x7F {
				return edit.refuse(.Fact_No_Place, "TOML comment contains disallowed control byte", node, lo)
			}
		}
		append(out, " #" if inline else "#") or_return
		if padded && len(line) > 0 {
			append(out, ' ') or_return
		}
		append(out, line) or_return
		if !inline {
			append(out, cx.eol) or_return
		}
	}
	return nil
}

@(private = "file")
emit_inserted_head_comments :: proc(cx: ^Section_Cx, vn: ^edit.Edit_Node, out: ^[dynamic]u8) -> edit.Error {
	for f in vn.facts {
		if f.deleted {
			continue
		}
		if f.kind == .Comment {
			append_toml_comments(cx, f.values, f.padded, false, out, tape.NO_NODE) or_return
		} else if f.kind != .Comment_Inline && f.kind != .Style && f.kind != .Tag {
			cx.dropped += {f.kind}
		}
	}
	return nil
}

@(private = "file")
emit_inserted_inline_comments :: proc(cx: ^Section_Cx, vn: ^edit.Edit_Node, out: ^[dynamic]u8) -> edit.Error {
	for f in vn.facts {
		if f.kind == .Comment_Inline && !f.deleted && len(f.values) > 0 {
			append_toml_comments(cx, f.values, f.padded, true, out, tape.NO_NODE) or_return
		}
	}
	return nil
}

@(private = "file")
spell_toml_val :: proc(cx: ^Section_Cx, h: edit.Handle, out: ^[dynamic]u8, base_node := tape.NO_NODE) -> edit.Error {
	style, tag := "", ""
	if h != edit.NO_HANDLE {
		if n, ok := edit.get_node(cx.ov, h); ok {
			for f in n.facts {
				if f.deleted || len(f.values) == 0 {
					continue
				}
				if f.kind == .Style {
					style = f.values[0]
				} else if f.kind == .Tag {
					tag = f.values[0]
				}
			}
		}
	}
	return toml_spell_value(cx.spec, cx.ov, h, out, style, tag, cx.allocator, base_node)
}

@(private = "file")
append_toml_header :: proc(out: ^[dynamic]u8, path: string, is_aot: bool, eol: string) -> runtime.Allocator_Error {
	append(out, "[[" if is_aot else "[") or_return
	append(out, path) or_return
	append(out, "]]" if is_aot else "]") or_return
	append(out, eol) or_return
	return nil
}

@(private = "file")
emit_section_full_reflow :: proc(cx: ^Section_Cx) -> edit.Error {
	edit.drop_splices_in_range(cx.splices, 0, u64(len(cx.src)) + 1)
	buf := make([dynamic]u8, 0, 128, cx.allocator) or_return
	toml_spell_document(cx.spec, cx.ov, &buf, cx.allocator) or_return
	edit.push_splice(cx.splices, 0, u64(len(cx.src)), buf[:], tape.ROOT, full_rewalk = true, rewritten = true) or_return
	cx.reflowed = true
	return nil
}

@(private = "file")
reflow_or_refuse :: proc(cx: ^Section_Cx, msg: string, node: tape.Node_Index) -> edit.Error {
	return emit_section_full_reflow(cx) if cx.opts.reflow else edit.refuse(.Layout_Reflow_Needed, msg, node)
}

@(private = "file")
collect_aot_items :: proc(cx: ^Section_Cx, path_pref: string, span_lo, span_hi: u64, deleted_indices: []u32) -> (items: [dynamic]Aot_Item, err: runtime.Allocator_Error) {
	items = make([dynamic]Aot_Item, 0, 4, cx.allocator) or_return
	defer if err != nil {
		delete(items)
	}
	for sec, si in cx.sections {
		if !section_in_span(sec, span_lo, span_hi) || !sec.is_array || sec.path != path_pref {
			continue
		}
		hi := sec.body_hi
		for sub in cx.sections[si + 1:] {
			if sub.body_hi > span_hi || sub.path == path_pref || !path_matches_or_child(sub.path, path_pref) {
				break
			}
			hi = sub.body_hi
		}
		append(&items, Aot_Item{lo = sec.head_lo, hi = hi}) or_return
	}
	for di in deleted_indices {
		if u64(di) < u64(len(items)) {
			items[di].deleted = true
		}
	}
	return items, nil
}

@(private = "file")
join_dotted_path :: proc(cx: ^Section_Cx, pref, raw_key: string) -> (res: string, err: edit.Error) {
	kb := make([dynamic]u8, 0, len(pref) + len(raw_key) + 4, cx.allocator) or_return
	defer if err != nil {
		delete(kb)
	}
	if len(pref) > 0 {
		append(&kb, pref) or_return
		append(&kb, '.') or_return
	}
	toml_spell_key(raw_key, &kb) or_return
	return string(kb[:]), nil
}

@(private = "file")
compose_section_walk :: proc(cx: ^Section_Cx, root: edit.Handle) -> edit.Error {
	stack := make([dynamic]Section_Frame, 0, 32, cx.allocator) or_return
	defer delete(stack)
	append(&stack, Section_Frame{h = root, span_hi = u64(len(cx.src))}) or_return
	for len(stack) > 0 && !cx.reflowed {
		fr := pop(&stack)
		n, ok := edit.get_node(cx.ov, fr.h)
		if !ok || !n.has_edits {
			continue
		}
		if n.state == .Replaced {
			if n.base == tape.ROOT {
				return emit_section_full_reflow(cx)
			}
			emit_section_replace(cx, fr.h, n, fr) or_return
			continue
		}
		if len(n.facts) > 0 {
			emit_section_facts(cx, fr.h, n, fr) or_return
		}
		if n.state == .Container_Delta {
			node := cx.doc.nodes[n.base]
			st := toml_container_style(cx.doc, n.base)
			if (node.kind == .Array || node.kind == .Object) && st == STYLE_INLINE {
				emit_toml_inline_delta(cx, n, fr, &stack) or_return
			} else if fr.in_inline {
				reflow_or_refuse(cx, "editing a dotted table inside a TOML inline table requires reflow", n.base) or_return
			} else if node.kind == .Object {
				emit_toml_table_delta(cx, n, fr, &stack) or_return
			} else if node.kind == .Array {
				emit_toml_aot_delta(cx, n, fr, &stack) or_return
			}
			continue
		}
		if n.base != tape.NO_NODE {
			push_section_children(cx, n.base, fr, &stack) or_return
		}
	}
	return nil
}

@(private = "file")
push_section_child_frame :: proc(
	cx: ^Section_Cx,
	fr: Section_Frame,
	ch: edit.Handle,
	kn, vn: tape.Node_Index,
	is_obj_parent: bool,
	idx: int,
	aot_items: []Aot_Item,
	stack: ^[dynamic]Section_Frame,
	renamed_to := "",
) -> edit.Error {
	child := fr
	child.h = ch
	if is_obj_parent && kn != tape.NO_NODE {
		k := edit.decode_node_text_tmp(cx.doc, kn, cx.allocator) or_return
		defer edit.free_tmp_text(k, cx.allocator)
		child.path_pref = join_dotted_path(cx, fr.path_pref, k.text) or_return
		out_key := renamed_to if len(renamed_to) > 0 else k.text
		if len(renamed_to) > 0 || fr.out_path_pref != fr.path_pref {
			child.out_path_pref = join_dotted_path(cx, fr.out_path_pref, out_key) or_return
		} else {
			child.out_path_pref = child.path_pref
		}
		if toml_container_style(cx.doc, vn) == STYLE_DOTTED {
			child.dot_pref = join_dotted_path(cx, fr.dot_pref, out_key) or_return
		} else {
			child.owner_sec, child.dot_pref = child.path_pref, ""
		}
	} else if !is_obj_parent && idx >= 0 && idx < len(aot_items) {
		child.span_lo, child.span_hi, child.owner_sec, child.dot_pref = aot_items[idx].lo, aot_items[idx].hi, fr.path_pref, ""
	}
	append(stack, child) or_return
	return nil
}

// Checks whether an inline container `[c_lo, c_hi)` has any structural newline outside item spans.
// TOML 1.0 forbids newlines inside inline tables (`is_obj`) outside multiline strings.
@(private = "file")
detect_inline_multiline_spans :: proc(cx: ^Section_Cx, c_lo, c_hi: u64, is_obj: bool, base_c: tape.Node_Index) -> (multiline: bool, err: edit.Error) {
	if is_obj && cx.spec != .Toml_1_1 {
		return false, nil
	}
	c, p, cerr := tape.children(tape.Reader{doc = cx.doc}, base_c, cx.allocator)
	if cerr != nil {
		return false, cerr
	}
	defer tape.destroy_children(&c)
	if p != .Found {
		return false, nil
	}
	prev_hi := c_lo + 1
	has_any := false
	for {
		kn, vn, np := tape.next_child(tape.Reader{doc = cx.doc}, &c)
		if np != .Found {
			break
		}
		vlo, vhi, vok := edit.node_byte_span(cx.doc, vn)
		if !vok {
			return false, nil
		}
		ilo := vlo
		if is_obj && kn != tape.NO_NODE {
			if lo_k, _, kok := edit.node_byte_span(cx.doc, kn); kok {
				ilo = lo_k
			}
		}
		if ilo > prev_hi && bytes.index_byte(cx.src[prev_hi:ilo], '\n') >= 0 {
			return true, nil
		}
		prev_hi = vhi
		has_any = true
	}
	if has_any && c_hi > 1 && prev_hi < c_hi - 1 && bytes.index_byte(cx.src[prev_hi : c_hi - 1], '\n') >= 0 {
		return true, nil
	}
	return false, nil
}

@(private = "file")
push_section_children :: proc(cx: ^Section_Cx, base_c: tape.Node_Index, fr: Section_Frame, stack: ^[dynamic]Section_Frame) -> edit.Error {
	node := cx.doc.nodes[base_c]
	if node.kind < .Array {
		return nil
	}
	st := toml_container_style(cx.doc, base_c)
	is_inline := st == STYLE_INLINE
	aot_items: [dynamic]Aot_Item
	defer delete(aot_items)
	if node.kind == .Array && !is_inline {
		ensure_toml_sections(cx) or_return
		aot_items = collect_aot_items(cx, fr.path_pref, fr.span_lo, fr.span_hi, nil) or_return
	}
	c, p, cerr := tape.children(tape.Reader{doc = cx.doc}, base_c, cx.allocator)
	if cerr != nil {
		return cerr
	}
	defer tape.destroy_children(&c)
	if p != .Found {
		return nil
	}
	child_base := fr
	checked_inline := false
	for idx := 0; ; idx += 1 {
		kn, vn, np := tape.next_child(tape.Reader{doc = cx.doc}, &c)
		if np != .Found {
			break
		}
		if ch, _, ed := edit.find_edited_child(cx.ov, vn); ed {
			if is_inline && !checked_inline {
				checked_inline = true
				child_base.in_inline = true
				child_base.inline_is_obj = node.kind == .Object
				if c_lo, c_hi, cok := edit.node_byte_span(cx.doc, base_c); cok && c_hi >= c_lo + 2 {
					child_base.inline_multiline = detect_inline_multiline_spans(cx, c_lo, c_hi, node.kind == .Object, base_c) or_return
				}
			}
			push_section_child_frame(cx, child_base, ch, kn, vn, node.kind == .Object, idx, aot_items[:], stack) or_return
		}
	}
	return nil
}

@(private = "file")
emit_section_replace :: proc(cx: ^Section_Cx, h: edit.Handle, n: ^edit.Edit_Node, fr: Section_Frame) -> edit.Error {
	if n.base == tape.NO_NODE {
		return nil
	}
	if n.val.kind == .Null || n.val.kind == .None {
		return edit.refuse(.Unspellable_Value, "TOML has no null value", n.base)
	}
	base_kind := cx.doc.nodes[n.base].kind
	if (base_kind == .Object || base_kind == .Array) && toml_container_style(cx.doc, n.base) != STYLE_INLINE {
		msg := "replacing a TOML array of tables requires reflow" if base_kind == .Array else "replacing a TOML header table requires reflow"
		return reflow_or_refuse(cx, msg, n.base)
	}
	lo, hi, ok := edit.node_byte_span(cx.doc, n.base)
	if !ok {
		return edit.refuse(.Bad_Handle, "cannot locate base value span", n.base)
	}
	buf := make([dynamic]u8, 0, 64, cx.allocator) or_return
	spell_toml_val(cx, h, &buf) or_return
	edit.push_splice(cx.splices, lo, hi, buf[:], n.base, subtree_only = true) or_return
	if len(n.facts) > 0 {
		emit_section_facts(cx, h, n, fr) or_return
	}
	return nil
}

@(private = "file")
emit_section_facts :: proc(cx: ^Section_Cx, h: edit.Handle, n: ^edit.Edit_Node, fr: Section_Frame) -> edit.Error {
	if n.base == tape.NO_NODE {
		return nil
	}
	lo, hi, ok := edit.node_byte_span(cx.doc, n.base)
	if !ok {
		return nil
	}
	stmt_ls := edit.line_start(cx.src, lo)
	need_respell := false
	style_override, tag_override := "", ""
	for f in n.facts {
		#partial switch f.kind {
		case .Comment, .Comment_Inline:
			emit_toml_comment(cx, n.base, f, stmt_ls, lo, hi, fr) or_return
		case .Comment_Foot:
			if n.base != tape.ROOT {
				return edit.refuse(.Fact_No_Place, "TOML table has no foot comment", n.base, lo)
			}
			emit_toml_foot_comment(cx, f) or_return
		case .Tag:
			if f.deleted {
				if n.state != .Replaced {
					need_respell = true
				}
				continue
			}
			if len(f.values) == 0 {
				return edit.refuse(.Fact_No_Place, "TOML tag requires a datetime type name", n.base, lo)
			}
			if edit.node_kind(cx.ov, h) != .String {
				return edit.refuse(.Fact_No_Place, "TOML tag applies only to a datetime string", n.base, lo)
			}
			tag_override = f.values[0]
			if n.state != .Replaced {
				need_respell = true
			}
		case .Style:
			if !f.deleted && len(f.values) > 0 {
				style_override = f.values[0]
				if n.state != .Replaced {
					need_respell = true
				}
			}
		case:
			if !f.deleted {
				cx.dropped += {f.kind}
			}
		}
	}
	if need_respell {
		buf := make([dynamic]u8, 0, 32, cx.allocator) or_return
		toml_spell_value(cx.spec, cx.ov, h, &buf, style_override, tag_override, cx.allocator) or_return
		edit.push_splice(cx.splices, lo, hi, buf[:], n.base, subtree_only = true) or_return
	}
	return nil
}

@(private = "file")
emit_toml_comment :: proc(cx: ^Section_Cx, node: tape.Node_Index, f: edit.Fact_Override, stmt_ls, val_lo, val_hi: u64, fr: Section_Frame) -> edit.Error {
	existing := edit.collect_base_facts(cx.doc, node, f.kind, cx.allocator) or_return
	defer delete(existing)
	inline := f.kind == .Comment_Inline
	if f.deleted || len(f.values) == 0 {
		for bf in existing {
			lo, hi := edit.comment_delete_span(cx.src, bf.lo, bf.lo + u64(bf.n), inline)
			edit.push_splice(cx.splices, lo, hi, base_node = node, full_rewalk = true) or_return
		}
		return nil
	}
	anchor := val_hi if inline else stmt_ls
	if fr.in_inline {
		if !fr.inline_multiline || (fr.inline_is_obj && cx.spec != .Toml_1_1) {
			return edit.refuse(.Fact_No_Place, "cannot place comment inside single-line TOML inline container", node, val_lo)
		}
		if !inline {
			if !fr.inline_is_obj && !edit.first_on_line(cx.src, val_lo) {
				return edit.refuse(.Fact_No_Place, "cannot place head comment mid-line inside TOML inline container", node, val_lo)
			}
		} else {
			q := edit.skip_hws(cx.src, val_hi, u64(len(cx.src)))
			if q < u64(len(cx.src)) && cx.src[q] == ',' {
				anchor = q + 1
				q = edit.skip_hws(cx.src, anchor, u64(len(cx.src)))
			}
			if q < u64(len(cx.src)) && cx.src[q] != '\n' && cx.src[q] != '\r' && cx.src[q] != '#' {
				return edit.refuse(.Fact_No_Place, "cannot place inline comment before another item on the same line", node, val_hi)
			}
		}
	}
	buf := make([dynamic]u8, 0, 64, cx.allocator) or_return
	append_toml_comments(cx, f.values, f.padded, inline, &buf, node, anchor) or_return
	lo, hi := anchor, anchor
	if len(existing) > 0 {
		last := existing[len(existing) - 1]
		lo = edit.trim_left_hws(cx.src, existing[0].lo) if inline else edit.line_start(cx.src, existing[0].lo)
		hi = last.lo + u64(last.n) if inline else edit.next_line(cx.src, last.lo + u64(last.n))
	}
	edit.push_splice(cx.splices, lo, hi, buf[:], node, full_rewalk = true) or_return
	return nil
}

@(private = "file")
emit_toml_foot_comment :: proc(cx: ^Section_Cx, f: edit.Fact_Override) -> edit.Error {
	existing := edit.collect_base_facts(cx.doc, tape.ROOT, .Comment_Foot, cx.allocator) or_return
	defer delete(existing)
	if f.deleted || len(f.values) == 0 {
		for bf in existing {
			edit.push_splice(cx.splices, edit.line_start(cx.src, bf.lo), edit.next_line(cx.src, bf.lo + u64(bf.n)), base_node = tape.ROOT, full_rewalk = true) or_return
		}
		return nil
	}
	buf := make([dynamic]u8, 0, 64, cx.allocator) or_return
	if len(existing) > 0 {
		last := existing[len(existing) - 1]
		lo := edit.line_start(cx.src, existing[0].lo)
		hi := edit.next_line(cx.src, last.lo + u64(last.n))
		append_toml_comments(cx, f.values, f.padded, false, &buf, tape.ROOT, lo) or_return
		edit.push_splice(cx.splices, lo, hi, buf[:], tape.ROOT, full_rewalk = true) or_return
		return nil
	}
	eof := u64(len(cx.src))
	if eof > 0 && cx.src[eof - 1] != '\n' {
		append(&buf, cx.eol) or_return
	}
	append_toml_comments(cx, f.values, f.padded, false, &buf, tape.ROOT, eof) or_return
	edit.push_splice(cx.splices, eof, eof, buf[:], tape.ROOT, full_rewalk = true) or_return
	return nil
}

@(private = "file")
collect_toml_inline_items :: proc(cx: ^Section_Cx, base_c: tape.Node_Index, d: ^edit.Container_Delta, is_obj: bool) -> (items: [dynamic]Toml_Inline_Item, err: edit.Error) {
	items = make([dynamic]Toml_Inline_Item, 0, 8, cx.allocator) or_return
	defer if err != nil {
		delete(items)
	}
	c, p, cerr := tape.children(tape.Reader{doc = cx.doc}, base_c, cx.allocator)
	if cerr != nil {
		return nil, cerr
	}
	defer tape.destroy_children(&c)
	if p != .Found {
		return items, nil
	}
	for idx := u32(0); ; idx += 1 {
		kn, vn, np := tape.next_child(tape.Reader{doc = cx.doc}, &c)
		if np != .Found {
			break
		}
		vlo, vhi, vok := edit.node_byte_span(cx.doc, vn)
		if !vok {
			return nil, edit.refuse(.Bad_Handle, "cannot locate inline item span", vn)
		}
		ilo, klo, khi := vlo, u64(0), u64(0)
		if is_obj && kn != tape.NO_NODE {
			if lo_k, hi_k, kok := edit.node_byte_span(cx.doc, kn); kok {
				ilo, klo, khi = lo_k, lo_k, hi_k
			}
		}
		is_del, ren_to := false, ""
		if is_obj {
			k := edit.decode_node_text_tmp(cx.doc, kn, cx.allocator) or_return
			is_del, ren_to, _ = edit.base_delta_status(d, k.text, idx, true)
			edit.free_tmp_text(k, cx.allocator)
		} else {
			is_del, _, _ = edit.base_delta_status(d, "", idx, false)
		}
		append(&items, Toml_Inline_Item{kn = kn, vn = vn, head_lo = ilo, lo = ilo, hi = vhi, key_lo = klo, key_hi = khi, renamed_to = ren_to, deleted = is_del}) or_return
	}
	return items, nil
}

// Detects multiline layout from structural gaps outside item spans (so multiline strings inside
// single-line `{ a = """\nhi\n""", b = 2 }` stay single-line) and attaches leading `#` comment lines.
@(private = "file")
detect_toml_inline_layout :: proc(cx: ^Section_Cx, c_lo, c_hi: u64, is_obj: bool, items: []Toml_Inline_Item) -> (multiline: bool, item_indent: string, splice_lo, foot_lo, foot_hi: u64) {
	splice_lo = c_lo + 1
	if len(items) == 0 || (is_obj && cx.spec != .Toml_1_1) {
		return false, "", splice_lo, 0, 0
	}
	prev_hi := c_lo + 1
	for it in items {
		if it.lo > prev_hi && bytes.index_byte(cx.src[prev_hi:it.lo], '\n') >= 0 {
			multiline = true
			if len(item_indent) == 0 && edit.first_on_line(cx.src, it.lo) {
				item_indent = edit.line_indent(cx.src, it.lo)
			}
		}
		prev_hi = it.hi
	}
	if !multiline && c_hi > 1 && prev_hi < c_hi - 1 && bytes.index_byte(cx.src[prev_hi : c_hi - 1], '\n') >= 0 {
		multiline = true
	}
	if !multiline {
		return false, "", splice_lo, 0, 0
	}
	if len(item_indent) == 0 {
		item_indent = edit.line_indent(cx.src, items[0].lo) if edit.first_on_line(cx.src, items[0].lo) else edit.line_indent(cx.src, c_hi - 1)
	}
	// Preserve any inline `#` comment sitting on the opening `[` / `{` line.
	q := edit.skip_hws(cx.src, splice_lo, c_hi - 1)
	if q < c_hi - 1 && cx.src[q] == '#' {
		for q < c_hi - 1 && cx.src[q] != '\n' && cx.src[q] != '\r' {
			q += 1
		}
		splice_lo = q
	}
	// Attach preceding `#` comment lines to each item that starts its own line.
	open_next := edit.next_line(cx.src, c_lo)
	for &it, idx in items {
		if !edit.first_on_line(cx.src, it.lo) {
			continue
		}
		bound := edit.next_line(cx.src, items[idx - 1].hi) if idx > 0 else open_next
		item_ls := edit.line_start(cx.src, it.lo)
		head_lo := item_ls
		for head_lo > bound {
			prev_ls := edit.line_start(cx.src, head_lo - 1)
			if prev_ls < bound {
				break
			}
			if pq := edit.skip_hws(cx.src, prev_ls, head_lo); pq < head_lo && cx.src[pq] == '#' {
				head_lo = prev_ls
			} else {
				break
			}
		}
		if head_lo < item_ls {
			it.head_lo = head_lo
			it.has_head = true
		}
	}
	// Preserve trailing `#` foot comment lines between the last item and the closing `]` / `}`.
	after_last := edit.next_line(cx.src, items[len(items) - 1].hi)
	close_ls := edit.line_start(cx.src, c_hi - 1)
	if after_last < close_ls {
		p := after_last
		for p < close_ls {
			nl := edit.next_line(cx.src, p)
			if pq := edit.skip_hws(cx.src, p, nl); pq < nl && cx.src[pq] == '#' {
				if foot_hi == 0 {
					foot_lo = p
				}
				foot_hi = min(nl, close_ls)
			}
			if nl <= p {
				break
			}
			p = nl
		}
	}
	return true, item_indent, splice_lo, foot_lo, foot_hi
}

@(private = "file")
spell_toml_inline_inserts :: proc(cx: ^Section_Cx, d: ^edit.Container_Delta, is_obj: bool, ins_count: int) -> (ins_texts: [][]u8, err: edit.Error) {
	if ins_count == 0 {
		return nil, nil
	}
	ins_texts = make([][]u8, ins_count, cx.allocator) or_return
	defer if err != nil {
		delete(ins_texts, cx.allocator)
	}
	for i in 0 ..< ins_count {
		b := make([dynamic]u8, 0, 32, cx.allocator) or_return
		vh: edit.Handle
		if is_obj {
			toml_spell_key(d.inserted_members[i].key, &b) or_return
			append(&b, " = ") or_return
			vh = d.inserted_members[i].value
		} else {
			vh = d.inserted_elems[i].value
		}
		spell_toml_val(cx, vh, &b) or_return
		ins_texts[i] = b[:]
	}
	return ins_texts, nil
}

@(private = "file")
make_sep_bytes :: proc(parts: []string, allocator: runtime.Allocator) -> (out: []u8, err: runtime.Allocator_Error) {
	total := 0
	for p in parts {
		total += len(p)
	}
	b := make([]u8, total, allocator) or_return
	w := 0
	for p in parts {
		w += copy(b[w:], p)
	}
	return b, nil
}

@(private = "file")
emit_toml_inline_delta :: proc(cx: ^Section_Cx, n: ^edit.Edit_Node, fr: Section_Frame, stack: ^[dynamic]Section_Frame) -> edit.Error {
	d := n.delta
	if d == nil {
		return nil
	}
	base_c := n.base
	is_obj := cx.doc.nodes[base_c].kind == .Object
	c_lo, c_hi, cok := edit.node_byte_span(cx.doc, base_c)
	if !cok || c_hi < c_lo + 2 {
		return edit.refuse(.Bad_Handle, "cannot locate inline TOML container span", base_c)
	}

	items := collect_toml_inline_items(cx, base_c, d, is_obj) or_return
	defer delete(items)

	multiline, item_indent, splice_lo, foot_lo, foot_hi := detect_toml_inline_layout(cx, c_lo, c_hi, is_obj, items[:])

	for it in items {
		if !it.deleted {
			if ch, _, ed := edit.find_edited_child(cx.ov, it.vn); ed {
				append(stack, Section_Frame{
					h                = ch,
					span_lo          = fr.span_lo,
					span_hi          = fr.span_hi,
					in_inline        = true,
					inline_multiline = multiline,
					inline_is_obj    = is_obj,
				}) or_return
			}
		}
	}

	ins_count := len(d.inserted_members) if is_obj else len(d.inserted_elems)
	ins_texts := spell_toml_inline_inserts(cx, d, is_obj, ins_count) or_return
	defer delete(ins_texts, cx.allocator)

	deleted_flags := edit.make_deleted_flags(items[:], cx.allocator) or_return
	defer delete(deleted_flags, cx.allocator)
	if len(d.order) > 0 {
		edit.validate_order(d.order[:], deleted_flags, ins_count, cx.allocator) or_return
	}
	order: [dynamic]int
	if is_obj {
		order = edit.build_effective_slots(len(items), deleted_flags, d.inserted_members[:], d.order[:], cx.allocator) or_return
	} else {
		order = edit.build_effective_slots(len(items), deleted_flags, d.inserted_elems[:], d.order[:], cx.allocator) or_return
	}
	defer delete(order)

	// Hoist constant separator slices out of the item loop (all live in `cx.allocator` scratch arena).
	nl_only, comma_nl, nl_indent, comma_nl_indent, inline_sep, comma_tok: []u8
	if multiline {
		nl_only = make_sep_bytes({cx.eol}, cx.allocator) or_return
		comma_nl = make_sep_bytes({",", cx.eol}, cx.allocator) or_return
		nl_indent = make_sep_bytes({cx.eol, item_indent}, cx.allocator) or_return
		comma_nl_indent = make_sep_bytes({",", cx.eol, item_indent}, cx.allocator) or_return
		comma_tok = make_sep_bytes({","}, cx.allocator) or_return
	} else {
		inline_sep = make_sep_bytes({", "}, cx.allocator) or_return
	}

	moves := make([dynamic]edit.Move, 0, len(order) * 4 + 4, cx.allocator) or_return
	if is_obj && len(order) > 0 && !multiline {
		edit.push_move_str(&moves, " ", cx.allocator) or_return
	}
	prev_had_comma := false
	for k, pos in order {
		item_has_head := k < len(items) && items[k].has_head
		if pos > 0 {
			if multiline {
				if item_has_head {
					append(&moves, edit.Move{text = nl_only if prev_had_comma else comma_nl, written = true}) or_return
				} else {
					append(&moves, edit.Move{text = nl_indent if prev_had_comma else comma_nl_indent, written = true}) or_return
				}
			} else {
				append(&moves, edit.Move{text = inline_sep, written = true}) or_return
			}
		} else if multiline {
			append(&moves, edit.Move{text = nl_only if item_has_head else nl_indent, written = true}) or_return
		}
		prev_had_comma = false
		if k < len(items) {
			it := items[k]
			if len(it.renamed_to) > 0 && it.key_hi > it.key_lo {
				if it.has_head {
					append(&moves, edit.Move{lo = it.head_lo, hi = it.key_lo}) or_return
				}
				kb := make([dynamic]u8, 0, len(it.renamed_to) + 2, cx.allocator) or_return
				toml_spell_key(it.renamed_to, &kb) or_return
				append(&moves, edit.Move{text = kb[:], written = true}) or_return
				append(&moves, edit.Move{lo = it.key_hi, hi = it.hi}) or_return
			} else {
				append(&moves, edit.Move{lo = it.head_lo if it.has_head else it.lo, hi = it.hi}) or_return
			}
			if multiline {
				next_b := items[k + 1].head_lo if k + 1 < len(items) else c_hi - 1
				q := it.hi
				for q < next_b && (cx.src[q] == ' ' || cx.src[q] == '\t' || cx.src[q] == ',') {
					q += 1
				}
				if q < next_b && cx.src[q] == '#' {
					end_c := q
					for end_c < next_b && cx.src[end_c] != '\n' && cx.src[end_c] != '\r' {
						end_c += 1
					}
					if pos + 1 < len(order) {
						append(&moves, edit.Move{text = comma_tok, written = true}) or_return
						prev_had_comma = true
					}
					// Clamp to `it.hi` so `trim_left_hws` never reaches back onto the value or comma.
					ws_lo := max(it.hi, edit.trim_left_hws(cx.src, q))
					append(&moves, edit.Move{lo = ws_lo, hi = end_c}) or_return
				}
			}
		} else {
			append(&moves, edit.Move{text = ins_texts[k - len(items)], written = true}) or_return
		}
	}
	if is_obj && len(order) > 0 && !multiline {
		edit.push_move_str(&moves, " ", cx.allocator) or_return
	} else if multiline && (len(order) > 0 || foot_hi > foot_lo) {
		if foot_hi > foot_lo {
			append(&moves, edit.Move{text = nl_only, written = true}) or_return
			append(&moves, edit.Move{lo = foot_lo, hi = foot_hi}) or_return
			close_indent := edit.line_indent(cx.src, c_hi - 1)
			if len(close_indent) > 0 {
				edit.push_move_str(&moves, close_indent, cx.allocator) or_return
			}
		} else {
			edit.push_move_nl_indent(&moves, cx.eol, edit.line_indent(cx.src, c_hi - 1), false, cx.allocator) or_return
		}
	}
	edit.push_splice(cx.splices, splice_lo, c_hi - 1, base_node = base_c, moves = moves[:]) or_return
	return nil
}

@(private = "file")
leaf_line_range :: proc(cx: ^Section_Cx, kn, vn: tape.Node_Index) -> (Member_Range, bool) {
	klo, _, kok := edit.node_byte_span(cx.doc, kn)
	_, vhi, vok := edit.node_byte_span(cx.doc, vn)
	if !kok || !vok {
		return {}, false
	}
	ls := edit.line_start(cx.src, klo)
	for f in tape.facts_of(cx.doc, vn) {
		if f.kind == .Comment {
			ls = min(ls, edit.line_start(cx.src, f.lo))
		}
	}
	return {lo = ls, hi = edit.next_line(cx.src, vhi), key_lo = klo, is_section = false}, true
}

@(private = "file")
collect_dotted_member_ranges :: proc(cx: ^Section_Cx, base_d: tape.Node_Index, base_path: string, span_lo, span_hi: u64, ranges: ^[dynamic]Member_Range) -> edit.Error {
	Frame :: struct {
		node: tape.Node_Index,
		path: string,
	}
	stack := make([dynamic]Frame, 0, 4, cx.allocator) or_return
	defer delete(stack)
	append(&stack, Frame{base_d, base_path}) or_return
	for len(stack) > 0 {
		fr := pop(&stack)
		c, p, cerr := tape.children(tape.Reader{doc = cx.doc}, fr.node, cx.allocator)
		if cerr != nil {
			return cerr
		}
		if p == .Found {
			for {
				kn, vn, np := tape.next_child(tape.Reader{doc = cx.doc}, &c)
				if np != .Found {
					break
				}
				vnode := cx.doc.nodes[vn]
				st := toml_container_style(cx.doc, vn)
				if (vnode.kind == .Object || vnode.kind == .Array) && (st == 0 || st == STYLE_IMPLICIT || (vnode.kind == .Object && st == STYLE_DOTTED)) {
					tk, derr := edit.decode_node_text_tmp(cx.doc, kn, cx.allocator)
					if derr != nil {
						tape.destroy_children(&c)
						return derr
					}
					cp, jerr := join_dotted_path(cx, fr.path, tk.text)
					edit.free_tmp_text(tk, cx.allocator)
					if jerr != nil {
						tape.destroy_children(&c)
						return jerr
					}
					if st == STYLE_DOTTED {
						if _, aerr := append(&stack, Frame{vn, cp}); aerr != nil {
							tape.destroy_children(&c)
							return aerr
						}
					} else {
						for sec in cx.sections {
							if section_in_span(sec, span_lo, span_hi) && path_matches_or_child(sec.path, cp) {
								if _, aerr := append(ranges, Member_Range{lo = sec.head_lo, hi = sec.body_hi, key_lo = sec.header_lo, is_section = true}); aerr != nil {
									tape.destroy_children(&c)
									return aerr
								}
							}
						}
					}
					continue
				}
				if kn != tape.NO_NODE {
					if r, rok := leaf_line_range(cx, kn, vn); rok {
						if _, aerr := append(ranges, r); aerr != nil {
							tape.destroy_children(&c)
							return aerr
						}
					}
				}
			}
		}
		tape.destroy_children(&c)
	}
	return nil
}

// Locates the `seg_idx`-th dotted key segment on the line containing `key_token_lo`.
// Precondition: `key_token_lo` must lie on the `k1.k2 = v` assignment line itself, never on a leading `#` comment line.
@(private = "file")
toml_dotted_segment_span :: proc "contextless" (src: []u8, key_token_lo: u64, seg_idx: int) -> (lo, hi: u64, ok: bool) {
	p, n := edit.line_start(src, key_token_lo), u64(len(src))
	for s := 0; s <= seg_idx; s += 1 {
		p = edit.skip_hws(src, p, n)
		if p >= n || src[p] == '=' || src[p] == '\n' || src[p] == '\r' || src[p] == '#' {
			return 0, 0, false
		}
		seg_lo := p
		if src[p] == '\'' || src[p] == '"' {
			p = skip_toml_quoted(src, p, n)
		} else {
			for p < n && src[p] != '.' && src[p] != '=' && src[p] != ' ' && src[p] != '\t' && src[p] != '\n' && src[p] != '\r' {
				p += 1
			}
		}
		if s == seg_idx {
			return seg_lo, p, p > seg_lo
		}
		p = edit.skip_hws(src, p, n)
		if p >= n || src[p] != '.' {
			return 0, 0, false
		}
		p += 1
	}
	return 0, 0, false
}

@(private = "file")
toml_dotted_depth :: proc "contextless" (dot_pref: string) -> int {
	if len(dot_pref) == 0 {
		return 0
	}
	count := 1
	b := transmute([]u8)dot_pref
	for i, n := u64(0), u64(len(b)); i < n; {
		if b[i] == '"' || b[i] == '\'' {
			i = skip_toml_quoted(b, i, n)
		} else {
			if b[i] == '.' {
				count += 1
			}
			i += 1
		}
	}
	return count
}

@(private = "file")
toml_member_ranges :: proc(
	cx: ^Section_Cx,
	kn, vn: tape.Node_Index,
	full_path: string,
	span_lo, span_hi: u64,
	allocator: runtime.Allocator,
) -> (
	ranges: [dynamic]Member_Range,
	is_section, is_dotted: bool,
	err: edit.Error,
) {
	ranges = make([dynamic]Member_Range, 0, 2, allocator) or_return
	defer if err != nil {
		delete(ranges)
	}
	vnode, st := cx.doc.nodes[vn], toml_container_style(cx.doc, vn)
	if (vnode.kind == .Object || vnode.kind == .Array) && (st == 0 || st == STYLE_IMPLICIT) {
		for sec in cx.sections {
			if section_in_span(sec, span_lo, span_hi) && path_matches_or_child(sec.path, full_path) {
				append(&ranges, Member_Range{lo = sec.head_lo, hi = sec.body_hi, key_lo = sec.header_lo, is_section = true}) or_return
			}
		}
		if len(ranges) > 0 {
			return ranges, true, false, nil
		}
	}
	if vnode.kind == .Object && st == STYLE_DOTTED {
		collect_dotted_member_ranges(cx, vn, full_path, span_lo, span_hi, &ranges) or_return
		return ranges, false, true, nil
	}
	if r, rok := leaf_line_range(cx, kn, vn); rok {
		append(&ranges, r) or_return
	}
	return ranges, false, false, nil
}

@(private = "file")
toml_table_insert_pos_ex :: proc(cx: ^Section_Cx, sec_path: string, span_lo, span_hi: u64, allow_array := false) -> (u64, bool) {
	if len(sec_path) == 0 {
		for sec in cx.sections {
			if section_in_span(sec, span_lo, span_hi) {
				return sec.head_lo, true
			}
		}
		return span_hi, true
	}
	for sec in cx.sections {
		if section_in_span(sec, span_lo, span_hi) && sec.path == sec_path && (!sec.is_array || allow_array) {
			return sec.body_hi, true
		}
	}
	return span_hi, false
}

@(private = "file")
toml_implicit_insert_pos :: proc(cx: ^Section_Cx, path_pref: string, span_lo, span_hi: u64) -> u64 {
	best, has_best := span_hi, false
	for sec in cx.sections {
		if section_in_span(sec, span_lo, span_hi) && path_matches_or_child(sec.path, path_pref) {
			best, has_best = sec.body_hi, true
		}
	}
	return best if has_best else span_hi
}

@(private = "file")
emit_toml_header_renames :: proc(cx: ^Section_Cx, out_path_pref, old_full, renamed_to: string, base_c: tape.Node_Index, span_lo, span_hi: u64) -> edit.Error {
	new_pref := join_dotted_path(cx, out_path_pref, renamed_to) or_return
	defer delete(new_pref, cx.allocator)
	for sec in cx.sections {
		if !section_in_span(sec, span_lo, span_hi) || !path_matches_or_child(sec.path, old_full) {
			continue
		}
		nb := make([dynamic]u8, 0, len(new_pref) + len(sec.path), cx.allocator) or_return
		append(&nb, new_pref) or_return
		if len(sec.path) > len(old_full) {
			append(&nb, sec.path[len(old_full):]) or_return
		}
		// Replace any less-specific ancestor header rename covering the exact same header key span.
		edit.drop_splices_in_range(cx.splices, sec.header_key_lo, sec.header_key_hi)
		edit.push_splice(cx.splices, sec.header_key_lo, sec.header_key_hi, nb[:], base_c, full_rewalk = true) or_return
	}
	return nil
}

@(private = "file")
is_insert_target :: proc "contextless" (ins: []edit.Member_Insert, idx: int) -> bool {
	for it in ins {
		if it.at == idx {
			return true
		}
	}
	return false
}

@(private = "file")
collect_toml_table_members :: proc(cx: ^Section_Cx, base_c: tape.Node_Index, d: ^edit.Container_Delta, fr: Section_Frame) -> (members: [dynamic]Toml_Table_Member, err: edit.Error) {
	members = make([dynamic]Toml_Table_Member, 0, 8, cx.allocator) or_return
	defer if err != nil {
		for m in members {
			delete(m.ranges)
		}
		delete(members)
	}
	c, p, cerr := tape.children(tape.Reader{doc = cx.doc}, base_c, cx.allocator)
	if cerr != nil {
		return nil, cerr
	}
	defer tape.destroy_children(&c)
	if p != .Found {
		return members, nil
	}
	need_all_ranges := len(d.order) > 0 || (len(fr.dot_pref) > 0 && len(d.inserted_members) > 0)
	check_delta_keys := len(d.deleted_keys) > 0 || len(d.renamed_members) > 0
	for idx := 0; ; idx += 1 {
		kn, vn, np := tape.next_child(tape.Reader{doc = cx.doc}, &c)
		if np != .Found {
			break
		}
		is_del, ren_to := false, ""
		k_tmp: edit.Tmp_Text
		has_k := false
		if check_delta_keys {
			k_tmp = edit.decode_node_text_tmp(cx.doc, kn, cx.allocator) or_return
			has_k = true
			is_del, ren_to, _ = edit.base_delta_status(d, k_tmp.text, 0, true)
		}
		vnode := cx.doc.nodes[vn]
		st := toml_container_style(cx.doc, vn)
		is_sec_or_dot := (vnode.kind == .Object || vnode.kind == .Array) && (st == 0 || st == STYLE_IMPLICIT || (vnode.kind == .Object && st == STYLE_DOTTED))
		need_ranges := need_all_ranges || is_del || is_insert_target(d.inserted_members[:], idx) || (len(ren_to) > 0 && is_sec_or_dot)
		fp := ""
		ranges: [dynamic]Member_Range
		is_sec, is_dot := false, false
		if need_ranges {
			if is_sec_or_dot {
				if !has_k {
					k_tmp = edit.decode_node_text_tmp(cx.doc, kn, cx.allocator) or_return
					has_k = true
				}
				fp_res, jerr := join_dotted_path(cx, fr.path_pref, k_tmp.text)
				if jerr != nil {
					edit.free_tmp_text(k_tmp, cx.allocator)
					return nil, jerr
				}
				fp = fp_res
			}
			r_res, r_sec, r_dot, rerr := toml_member_ranges(cx, kn, vn, fp, fr.span_lo, fr.span_hi, cx.allocator)
			if has_k {
				edit.free_tmp_text(k_tmp, cx.allocator)
				has_k = false
			}
			if rerr != nil {
				return nil, rerr
			}
			ranges, is_sec, is_dot = r_res, r_sec, r_dot
		} else if has_k {
			edit.free_tmp_text(k_tmp, cx.allocator)
		}
		append(&members, Toml_Table_Member{
			kn         = kn,
			vn         = vn,
			full_path  = fp,
			renamed_to = ren_to,
			ranges     = ranges,
			is_section = is_sec,
			is_dotted  = is_dot,
			deleted    = is_del,
		}) or_return
	}
	return members, nil
}

@(private = "file")
emit_toml_table_renames :: proc(cx: ^Section_Cx, base_c: tape.Node_Index, fr: Section_Frame, members: []Toml_Table_Member, stack: ^[dynamic]Section_Frame) -> edit.Error {
	for m in members {
		if m.deleted {
			continue
		}
		if ch, _, ed := edit.find_edited_child(cx.ov, m.vn); ed {
			push_section_child_frame(cx, fr, ch, m.kn, m.vn, true, -1, nil, stack, m.renamed_to) or_return
		}
		if len(m.renamed_to) == 0 {
			continue
		}
		if m.is_section {
			emit_toml_header_renames(cx, fr.out_path_pref, m.full_path, m.renamed_to, base_c, fr.span_lo, fr.span_hi) or_return
		} else if m.is_dotted {
			seg_idx := toml_dotted_depth(fr.dot_pref)
			new_seg := make([dynamic]u8, 0, len(m.renamed_to) + 2, cx.allocator) or_return
			defer delete(new_seg)
			toml_spell_key(m.renamed_to, &new_seg) or_return
			for r in m.ranges {
				if r.is_section {
					continue
				}
				if slo, shi, sok := toml_dotted_segment_span(cx.src, r.key_lo, seg_idx); sok {
					seg_copy := slice.clone(new_seg[:], cx.allocator) or_return
					edit.push_splice(cx.splices, slo, shi, seg_copy, base_c, full_rewalk = true) or_return
				}
			}
			emit_toml_header_renames(cx, fr.out_path_pref, m.full_path, m.renamed_to, base_c, fr.span_lo, fr.span_hi) or_return
		} else if klo, khi, kok := edit.node_byte_span(cx.doc, m.kn); kok {
			kb := make([dynamic]u8, 0, len(m.renamed_to) + 2, cx.allocator) or_return
			toml_spell_key(m.renamed_to, &kb) or_return
			edit.push_splice(cx.splices, klo, khi, kb[:], base_c, full_rewalk = true) or_return
		}
	}
	return nil
}

@(private = "file")
emit_toml_table_reorder :: proc(
	cx: ^Section_Cx,
	base_c: tape.Node_Index,
	d: ^edit.Container_Delta,
	fr: Section_Frame,
	members: []Toml_Table_Member,
	allow_arr_owner: bool,
) -> (handled: bool, err: edit.Error) {
	deleted_flags := edit.make_deleted_flags(members, cx.allocator) or_return
	defer delete(deleted_flags, cx.allocator)
	edit.validate_order(d.order[:], deleted_flags, len(d.inserted_members), cx.allocator) or_return

	span_lo, span_hi := fr.span_hi, fr.span_lo
	for m in members {
		for r in m.ranges {
			span_lo, span_hi = min(span_lo, r.lo), max(span_hi, r.hi)
		}
	}
	if span_lo >= span_hi {
		return false, nil
	}
	for sec in cx.sections {
		if sec.head_lo < span_lo || sec.head_lo >= span_hi {
			continue
		}
		owned := false
		outer: for m in members {
			for r in m.ranges {
				if sec.head_lo >= r.lo && sec.body_hi <= r.hi {
					owned = true
					break outer
				}
			}
		}
		if !owned {
			return true, reflow_or_refuse(cx, "TOML table reorder spans a foreign section; pass reflow=true", base_c)
		}
	}
	_, found_sec := toml_table_insert_pos_ex(cx, fr.path_pref, fr.span_lo, fr.span_hi, allow_array = allow_arr_owner)
	need_implicit_hdr := len(fr.dot_pref) == 0 && len(fr.path_pref) > 0 && !found_sec
	if need_implicit_hdr {
		has_base_nonsec, has_ins_scalar := false, false
		for raw in d.order {
			k := int(raw)
			if k < len(members) {
				if !members[k].is_section {
					has_base_nonsec = true
				}
			} else if edit.node_kind(cx.ov, d.inserted_members[k - len(members)].value) != .Object {
				has_ins_scalar = true
			}
		}
		if has_base_nonsec && has_ins_scalar {
			return true, reflow_or_refuse(cx, "TOML table reorder with dotted keys and implicit header requires reflow=true", base_c)
		}
	}
	moves := make([dynamic]edit.Move, 0, len(d.order) * 2 + 1, cx.allocator) or_return
	emitted_implicit_hdr := false
	// Two-pass scoping invariant: `pass == 0` emits non-section keys before `pass == 1` emits
	// `[section]` headers so TOML section scoping never swallows sibling keys into a preceding header.
	for pass in 0 ..< (1 if len(fr.dot_pref) > 0 else 2) {
		want_sec := pass == 1
		for raw in d.order {
			k := int(raw)
			if k < len(members) {
				if members[k].is_section == want_sec {
					for r in members[k].ranges {
						append(&moves, edit.Move{lo = r.lo, hi = r.hi}) or_return
					}
				}
			} else {
				ins := d.inserted_members[k - len(members)]
				if (len(fr.dot_pref) == 0 && edit.node_kind(cx.ov, ins.value) == .Object) != want_sec {
					continue
				}
				if !want_sec && need_implicit_hdr && !emitted_implicit_hdr {
					emitted_implicit_hdr = true
					hb := make([dynamic]u8, 0, len(fr.out_path_pref) + 4, cx.allocator) or_return
					append_toml_header(&hb, fr.out_path_pref, false, cx.eol) or_return
					append(&moves, edit.Move{text = hb[:], written = true}) or_return
				}
				line := spell_toml_member_line(cx, ins.key, ins.value, fr.out_path_pref, fr.dot_pref) or_return
				append(&moves, edit.Move{text = line, written = true}) or_return
			}
		}
	}
	edit.push_splice(cx.splices, span_lo, span_hi, base_node = base_c, full_rewalk = true, moves = moves[:]) or_return
	return true, nil
}

@(private = "file")
emit_toml_table_inserts :: proc(
	cx: ^Section_Cx,
	base_c: tape.Node_Index,
	d: ^edit.Container_Delta,
	fr: Section_Frame,
	members: []Toml_Table_Member,
	allow_arr_owner: bool,
) -> edit.Error {
	if len(fr.dot_pref) == 0 {
		ins_pos, found_sec := toml_table_insert_pos_ex(cx, fr.path_pref, fr.span_lo, fr.span_hi, allow_array = allow_arr_owner)
		if !found_sec && len(fr.path_pref) > 0 {
			impl_pos := toml_implicit_insert_pos(cx, fr.path_pref, fr.span_lo, fr.span_hi)
			scalar_batch := make([dynamic]u8, 0, 64, cx.allocator) or_return
			for ins in d.inserted_members {
				if edit.node_kind(cx.ov, ins.value) == .Object {
					line := spell_toml_member_line(cx, ins.key, ins.value, fr.out_path_pref, "") or_return
					append_toml_line_splice(cx, impl_pos, line, base_c) or_return
					continue
				}
				if len(scalar_batch) == 0 {
					append_toml_header(&scalar_batch, fr.out_path_pref, false, cx.eol) or_return
				}
				line := spell_toml_member_line(cx, ins.key, ins.value, fr.out_path_pref, "") or_return
				append(&scalar_batch, ..line) or_return
				delete(line, cx.allocator)
			}
			if len(scalar_batch) > 0 {
				append_toml_line_splice(cx, impl_pos, scalar_batch[:], base_c) or_return
			} else {
				delete(scalar_batch)
			}
			return nil
		}
		for ins in d.inserted_members {
			is_obj_val := edit.node_kind(cx.ov, ins.value) == .Object
			pos := fr.span_hi if is_obj_val else ins_pos
			if ins.at >= 0 && ins.at < len(members) && len(members[ins.at].ranges) > 0 && is_obj_val == members[ins.at].is_section {
				pos = members[ins.at].ranges[0].lo
			}
			line := spell_toml_member_line(cx, ins.key, ins.value, fr.out_path_pref, "") or_return
			append_toml_line_splice(cx, pos, line, base_c) or_return
		}
		return nil
	}

	dot_ins_pos, has_non_sec := u64(0), false
	for m in members {
		if m.is_section {
			continue
		}
		for r in m.ranges {
			if !has_non_sec || r.hi > dot_ins_pos {
				dot_ins_pos, has_non_sec = r.hi, true
			}
		}
	}
	if !has_non_sec {
		dot_ins_pos, _ = toml_table_insert_pos_ex(cx, fr.owner_sec, fr.span_lo, fr.span_hi, allow_array = allow_arr_owner)
	}
	for ins in d.inserted_members {
		pos := dot_ins_pos
		if ins.at >= 0 && ins.at < len(members) && !members[ins.at].is_section && len(members[ins.at].ranges) > 0 {
			pos = members[ins.at].ranges[0].lo
		}
		line := spell_toml_member_line(cx, ins.key, ins.value, fr.out_path_pref, fr.dot_pref) or_return
		append_toml_line_splice(cx, pos, line, base_c) or_return
	}
	return nil
}

@(private = "file")
emit_toml_table_delta :: proc(cx: ^Section_Cx, n: ^edit.Edit_Node, fr: Section_Frame, stack: ^[dynamic]Section_Frame) -> edit.Error {
	d := n.delta
	if d == nil {
		return nil
	}
	ensure_toml_sections(cx) or_return
	base_c := n.base
	members := collect_toml_table_members(cx, base_c, d, fr) or_return
	defer {
		for m in members {
			delete(m.ranges)
		}
		delete(members)
	}

	emit_toml_table_renames(cx, base_c, fr, members[:], stack) or_return

	for ins in d.inserted_members {
		if edit.node_kind(cx.ov, ins.value) == .Null {
			return edit.refuse(.Unspellable_Value, "TOML has no null value", base_c)
		}
	}

	allow_arr_owner := len(fr.owner_sec) > 0 && n.base != tape.NO_NODE && n.base != tape.ROOT
	if len(d.order) > 0 {
		if handled := emit_toml_table_reorder(cx, base_c, d, fr, members[:], allow_arr_owner) or_return; handled {
			return nil
		}
	}

	for m in members {
		if !m.deleted {
			continue
		}
		for r in m.ranges {
			edit.push_splice(cx.splices, r.lo, r.hi, base_node = base_c, full_rewalk = true) or_return
		}
	}
	if len(d.inserted_members) == 0 {
		return nil
	}
	return emit_toml_table_inserts(cx, base_c, d, fr, members[:], allow_arr_owner)
}

@(private = "file")
append_toml_line_splice :: proc(cx: ^Section_Cx, pos: u64, txt: []u8, base_node: tape.Node_Index) -> edit.Error {
	out_txt := txt
	if pos > 0 && pos <= u64(len(cx.src)) && cx.src[pos - 1] != '\n' {
		prefixed := make([dynamic]u8, 0, len(cx.eol) + len(txt), cx.allocator) or_return
		append(&prefixed, cx.eol) or_return
		append(&prefixed, ..txt) or_return
		delete(txt, cx.allocator)
		out_txt = prefixed[:]
	}
	edit.push_splice(cx.splices, pos, pos, out_txt, base_node, full_rewalk = true) or_return
	return nil
}

@(private = "file")
spell_toml_table_body :: proc(cx: ^Section_Cx, obj_h: edit.Handle, out: ^[dynamic]u8) -> edit.Error {
	mems, owned := edit.effective_members(cx.ov, obj_h, cx.allocator) or_return
	defer edit.destroy_effective_members(mems, owned, cx.allocator)
	for m in mems {
		mn: ^edit.Edit_Node
		has_mn := false
		if m.handle != edit.NO_HANDLE {
			mn, has_mn = edit.get_node(cx.ov, m.handle)
		}
		if has_mn {
			emit_inserted_head_comments(cx, mn, out) or_return
		}
		toml_spell_key(m.key, out) or_return
		append(out, " = ") or_return
		spell_toml_val(cx, m.handle, out, m.base_val) or_return
		if has_mn {
			emit_inserted_inline_comments(cx, mn, out) or_return
		}
		append(out, cx.eol) or_return
	}
	return nil
}

@(private = "file")
spell_toml_member_line :: proc(cx: ^Section_Cx, key: string, val_h: edit.Handle, out_path_pref, dot_pref: string) -> (out: []u8, err: edit.Error) {
	b := make([dynamic]u8, 0, 64, cx.allocator) or_return
	defer if err != nil {
		delete(b)
	}
	vn, vok := edit.get_node(cx.ov, val_h)
	if edit.node_kind(cx.ov, val_h) == .Object && len(dot_pref) == 0 {
		append(&b, cx.eol) or_return
		if vok {
			emit_inserted_head_comments(cx, vn, &b) or_return
		}
		append(&b, '[') or_return
		if len(out_path_pref) > 0 {
			append(&b, out_path_pref) or_return
			append(&b, '.') or_return
		}
		toml_spell_key(key, &b) or_return
		append(&b, ']') or_return
		if vok {
			emit_inserted_inline_comments(cx, vn, &b) or_return
		}
		append(&b, cx.eol) or_return
		spell_toml_table_body(cx, val_h, &b) or_return
		return b[:], nil
	}
	if vok {
		emit_inserted_head_comments(cx, vn, &b) or_return
	}
	if len(dot_pref) > 0 {
		append(&b, dot_pref) or_return
		append(&b, '.') or_return
	}
	toml_spell_key(key, &b) or_return
	append(&b, " = ") or_return
	spell_toml_val(cx, val_h, &b) or_return
	if vok {
		emit_inserted_inline_comments(cx, vn, &b) or_return
	}
	append(&b, cx.eol) or_return
	return b[:], nil
}

@(private = "file")
emit_toml_aot_delta :: proc(cx: ^Section_Cx, n: ^edit.Edit_Node, fr: Section_Frame, stack: ^[dynamic]Section_Frame) -> edit.Error {
	d := n.delta
	if d == nil {
		return nil
	}
	ensure_toml_sections(cx) or_return
	path_pref := fr.path_pref
	out_path := fr.out_path_pref if len(fr.out_path_pref) > 0 else path_pref
	aot_items := collect_aot_items(cx, path_pref, fr.span_lo, fr.span_hi, d.deleted_indices[:]) or_return
	defer delete(aot_items)

	c, p, cerr := tape.children(tape.Reader{doc = cx.doc}, n.base, cx.allocator)
	if cerr != nil {
		return cerr
	}
	defer tape.destroy_children(&c)
	if p == .Found {
		for idx := 0; ; idx += 1 {
			kn, vn, np := tape.next_child(tape.Reader{doc = cx.doc}, &c)
			if np != .Found {
				break
			}
			if idx < len(aot_items) && aot_items[idx].deleted {
				continue
			}
			if ch, _, ed := edit.find_edited_child(cx.ov, vn); ed {
				push_section_child_frame(cx, fr, ch, kn, vn, false, idx, aot_items[:], stack) or_return
			}
		}
	}

	ins_texts: [][]u8
	if len(d.inserted_elems) > 0 {
		ins_texts = make([][]u8, len(d.inserted_elems), cx.allocator) or_return
	}
	defer delete(ins_texts, cx.allocator)
	for ins, i in d.inserted_elems {
		if edit.node_kind(cx.ov, ins.value) != .Object {
			return edit.refuse(.Unspellable_Value, "TOML array of tables requires table elements", n.base)
		}
		b := make([dynamic]u8, 0, 64, cx.allocator) or_return
		vn, vok := edit.get_node(cx.ov, ins.value)
		if vok {
			emit_inserted_head_comments(cx, vn, &b) or_return
		}
		append(&b, "[[") or_return
		append(&b, out_path) or_return
		append(&b, "]]") or_return
		if vok {
			emit_inserted_inline_comments(cx, vn, &b) or_return
		}
		append(&b, cx.eol) or_return
		spell_toml_table_body(cx, ins.value, &b) or_return
		ins_texts[i] = b[:]
	}

	if len(d.order) > 0 {
		deleted_flags := edit.make_deleted_flags(aot_items[:], cx.allocator) or_return
		defer delete(deleted_flags, cx.allocator)
		edit.validate_order(d.order[:], deleted_flags, len(d.inserted_elems), cx.allocator) or_return
		if len(aot_items) > 0 {
			span_lo, span_hi := aot_items[0].lo, aot_items[len(aot_items) - 1].hi
			for sec in cx.sections {
				if sec.head_lo >= span_lo && sec.head_lo < span_hi && !path_matches_or_child(sec.path, path_pref) {
					return reflow_or_refuse(cx, "TOML array-of-tables reorder spans a foreign section; pass reflow=true", n.base)
				}
			}
			moves := make([dynamic]edit.Move, 0, len(d.order), cx.allocator) or_return
			for raw in d.order {
				k := int(raw)
				if k < len(aot_items) {
					append(&moves, edit.Move{lo = aot_items[k].lo, hi = aot_items[k].hi}) or_return
				} else {
					append(&moves, edit.Move{text = ins_texts[k - len(aot_items)], written = true}) or_return
				}
			}
			edit.push_splice(cx.splices, span_lo, span_hi, base_node = n.base, full_rewalk = true, moves = moves[:]) or_return
			return nil
		}
	}

	for it in aot_items {
		if it.deleted {
			edit.push_splice(cx.splices, it.lo, it.hi, base_node = n.base, full_rewalk = true) or_return
		}
	}
	for ins, i in d.inserted_elems {
		pos := fr.span_hi
		if ins.at >= 0 && ins.at < len(aot_items) {
			pos = aot_items[ins.at].lo
		} else if len(aot_items) > 0 {
			pos = aot_items[len(aot_items) - 1].hi
		}
		append_toml_line_splice(cx, pos, ins_texts[i], n.base) or_return
	}
	return nil
}
