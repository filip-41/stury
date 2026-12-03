package edit

import "base:runtime"
import "core:bytes"
import "core:slice"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Generic rodata `tape.Format` attached to materialized documents when no format-specific `target_format` is passed.
@(private = "file", rodata)
MATERIALIZED_FORMAT := tape.Format {
	name      = "materialized",
	facts     = tape.COMMENTS + MAT_TEXT_FACTS + {.Tag, .Tag_Number, .Style, .Attribute, .Namespace},
	dups      = .All,
	number    = mat_number,
	same_text = proc "contextless" (src: []u8, t: tape.Token, other: []u8, o: tape.Token) -> bool {
		return t.n == o.n && string(src[t.lo:][:t.n]) == string(other[o.lo:][:o.n])
	},
	key_hash  = proc "contextless" (src: []u8, t: tape.Token) -> u32 { return tape.text_hash(src[t.lo:][:t.n]) },
}

// The fact kinds past comments a materialized document keeps as their text.
@(private = "file")
MAT_TEXT_FACTS :: tape.Facts{.Anchor, .Alias, .Instruction, .Instruction_Foot, .Doctype, .Directive}

@(private = "file")
mat_number :: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number {
	hi := t.lo + u64(t.n)
	if n, ok := spell.number_strict(src, t.lo, hi); ok {
		return n
	}
	switch string(src[t.lo:hi]) {
	case "NaN":
		return {bits = 0x7FF8_0000_0000_0000, kind = .Float}
	case "Infinity", "+Infinity":
		return {bits = 0x7FF0_0000_0000_0000, kind = .Float}
	case "-Infinity":
		return {bits = 0xFFF0_0000_0000_0000, kind = .Float}
	}
	return {kind = .Wide}
}

@(private = "file")
format_mat_float :: proc "contextless" (f: f64, buf: ^[64]u8) -> string {
	if n, ok := spell.put_f64(&buf[0], f); ok {
		return string(buf[:n])
	}
	bits := transmute(u64)f
	if (bits & 0x000F_FFFF_FFFF_FFFF) != 0 {
		return "NaN"
	}
	return "-Infinity" if (bits >> 63) != 0 else "Infinity"
}

Materialize_Flag :: enum u8 {
	Dedup_Keys,
	Attributes,
	Skip_Root_Attributes,
	Skip_Root_Tags,
	Include_Root_Comments,
	Include_Root_Foot,
	Flatten_Arrays,
}

Materialize_Flags :: bit_set[Materialize_Flag; u8]

Materialize_Options :: struct {
	wrap_key:      string,
	root_style:    tape.Style,
	track_handle:  Handle,
	tracked_node:  ^tape.Node_Index,
	target_format: ^tape.Format,
	flags:         Materialize_Flags,
}

// Ownership invariant: `elems`, `members`, and `owned_keys` are only populated and owned when
// `base_c == tape.NO_NODE`; `children` is owned only when `has_children == true`.
@(private = "file")
Mat_Frame :: struct {
	node_idx, idx, child_n:          int,
	is_obj, has_children, pending_val: bool,
	elems:                      []Effective_Element,
	members:                    []Effective_Member,
	owned_keys:                 []string,
	base_c, base_end, base_cur: tape.Node_Index,
	children:                   tape.Children,
}

@(private = "file")
Mat_Cx :: struct {
	ov:        ^Overlay,
	opts:      Materialize_Options,
	src:       [dynamic]u8,
	nodes:     [dynamic]tape.Node,
	facts:     [dynamic]tape.Fact,
	counts:    [dynamic]tape.Child_Count,
	// The numbers of the `.Wide` tag numbers, which the document keeps in `Doc_Ext.tag_numbers`.
	wide_tags: [dynamic]spell.Number,
	present:   tape.Facts,
	stack:     [dynamic]Mat_Frame,
	allocator: runtime.Allocator,
}

// The text bytes a materialized node takes on average, which sizes the output's first allocation.
@(private = "file")
MAT_BYTES_PER_NODE :: 8

// Materializes the overlay subtree rooted at `(root_h, base_node)` into a standalone `tape.Document`.
// Precondition: `opts.target_format`, if non-nil, must be a text/decimal-number format (never a `.Binary`
// format whose `Format.number` expects wire bytes rather than ASCII decimal).
@(require_results)
materialize_subtree :: proc(
	ov: ^Overlay,
	root_h: Handle,
	base_node := tape.NO_NODE,
	opts := Materialize_Options{},
	allocator := context.allocator,
) -> (doc: tape.Document, err: Error) {
	if ov == nil || ov.base == nil {
		return {}, refuse(.No_Document, "materialize_subtree requires an overlay")
	}
	if ov.unlinked_parents {
		if rn, ok := get_node(ov, root_h); !(ok && rn.state == .Replaced && rn.val.kind < .Array) {
			ensure_linked(ov) or_return
		}
	}

	cx := Mat_Cx{ov = ov, opts = opts, allocator = allocator}
	defer {
		for &fr in cx.stack {
			if fr.has_children {
				tape.destroy_children(&fr.children)
			}
			delete(fr.elems, allocator)
			destroy_effective_members(fr.members, fr.owned_keys, allocator)
		}
		delete(cx.stack)
		delete(cx.src)
		delete(cx.nodes)
		delete(cx.facts)
		delete(cx.counts)
		delete(cx.wide_tags)
	}
	cx.wide_tags.allocator = allocator
	nodes_hint := 32
	if base_node != tape.NO_NODE && uint(base_node) < uint(len(ov.base.nodes)) && ov.base.nodes[base_node].kind >= .Array {
		nodes_hint = max(nodes_hint, int(ov.base.nodes[base_node].n))
	}
	cx.src = make([dynamic]u8, 0, max(256, nodes_hint * MAT_BYTES_PER_NODE), allocator) or_return
	cx.nodes = make([dynamic]tape.Node, 0, nodes_hint, allocator) or_return
	cx.facts = make([dynamic]tape.Fact, 0, 8, allocator) or_return
	cx.counts = make([dynamic]tape.Child_Count, 0, 4, allocator) or_return
	cx.stack = make([dynamic]Mat_Frame, 0, 16, allocator) or_return

	wrapped := len(opts.wrap_key) > 0
	if wrapped {
		append(&cx.nodes, tape.Node{kind = .Object, role = .Value}) or_return
		mat_append_node(&cx, opts.wrap_key, .String, .Key) or_return
	}
	if opts.tracked_node != nil {
		opts.tracked_node^ = tape.NO_NODE
	}

	mat_emit_one(&cx, root_h, base_node, .Value, opts.root_style, true) or_return

	for len(cx.stack) > 0 {
		fr := &cx.stack[len(cx.stack) - 1]
		if fr.base_c != tape.NO_NODE && fr.has_children {
			kn, vn, np := tape.next_child(base_reader(ov), &fr.children)
			if np != .Found {
				finalize_mat_frame(&cx.nodes, &cx.counts, fr) or_return
				tape.destroy_children(&fr.children)
				fr.has_children = false
				pop(&cx.stack)
				continue
			}
			fr.child_n += 1
			if fr.is_obj {
				kt: Tmp_Text
				if kn != tape.NO_NODE {
					kt = decode_node_text_tmp(ov.base, kn, allocator) or_return
				} else if fr.children.keys_n != 0 {
					kt = decode_token_text_tmp(ov.base, tape.cell_key(base_reader(ov), fr.children), allocator) or_return
				}
				ksp := tape.SPELLING_TEXT_KEY if (.Attributes in opts.flags && kn != tape.NO_NODE && tape.is_text_key(ov.base.nodes[kn])) else u16(0)
				aerr := mat_append_node(&cx, kt.text, .String, .Key, ksp)
				free_tmp_text(kt, allocator)
				if aerr != nil {
					return {}, aerr
				}
			}
			mat_emit_one(&cx, NO_HANDLE, vn, .Value, .None, false) or_return
			continue
		}

		done := (!fr.pending_val && fr.base_cur >= fr.base_end) if fr.base_c != tape.NO_NODE else (fr.idx >= (len(fr.members) if fr.is_obj else len(fr.elems)))
		if done {
			finalize_mat_frame(&cx.nodes, &cx.counts, fr) or_return
			if fr.base_c == tape.NO_NODE {
				if fr.is_obj {
					destroy_effective_members(fr.members, fr.owned_keys, allocator)
				} else {
					delete(fr.elems, allocator)
				}
			}
			pop(&cx.stack)
			continue
		}
		if fr.base_c != tape.NO_NODE {
			if fr.pending_val {
				vn := fr.base_cur
				fr.base_cur = tape.node_after(ov.base, vn)
				fr.pending_val = false
				fr.child_n += 1
				mat_emit_one(&cx, NO_HANDLE, vn, .Value, .None, false) or_return
			} else {
				kn := fr.base_cur
				if fr.is_obj && ov.base.nodes[kn].kind >= .Array {
					fr.base_cur = tape.node_after(ov.base, kn)
					fr.pending_val = true
					mat_emit_one(&cx, NO_HANDLE, kn, .Key, .None, false) or_return
				} else {
					fr.child_n += 1
					vn := kn + 1 if fr.is_obj else kn
					fr.base_cur = tape.node_after(ov.base, vn)
					if fr.is_obj {
						kt := decode_node_text_tmp(ov.base, kn, allocator) or_return
						ksp := tape.SPELLING_TEXT_KEY if (.Attributes in opts.flags && tape.is_text_key(ov.base.nodes[kn])) else u16(0)
						aerr := mat_append_node(&cx, kt.text, .String, .Key, ksp)
						free_tmp_text(kt, allocator)
						if aerr != nil {
							return {}, aerr
						}
					}
					mat_emit_one(&cx, NO_HANDLE, vn, .Value, .None, false) or_return
				}
			}
		} else if fr.is_obj {
			fr.child_n += 1
			m := fr.members[fr.idx]
			fr.idx += 1
			ksp := tape.SPELLING_TEXT_KEY if (.Attributes in opts.flags && m.key == tape.TEXT_KEY) else u16(0)
			mat_append_node(&cx, m.key, .String, .Key, ksp) or_return
			mat_emit_one(&cx, m.handle, m.base_val, .Value, .None, false) or_return
		} else {
			fr.child_n += 1
			e := fr.elems[fr.idx]
			fr.idx += 1
			mat_emit_one(&cx, e.handle, e.base, .Value, .None, false) or_return
		}
	}

	if wrapped {
		cx.nodes[0].n, cx.nodes[0].spelling = u32(len(cx.nodes)), 1
	}
	if opts.tracked_node != nil && opts.tracked_node^ == tape.NO_NODE && opts.track_handle != NO_HANDLE {
		if rn, rok := get_node(ov, opts.track_handle); rok && rn.handle == ov.root {
			opts.tracked_node^ = 2 if wrapped else 0
		}
	}
	if len(cx.counts) > 1 {
		slice.sort_by(cx.counts[:], proc(a, b: tape.Child_Count) -> bool {
			return a.node < b.node
		})
	}

	// Transfer ownership of non-empty dynamic buffers directly (`tape.destroy_document` frees each backing
	// pointer via `free(p, allocator)`) and delete empty buffers so `nil` is stored.
	take_buf :: proc(arr: ^[dynamic]$T) -> []T {
		if len(arr^) == 0 {
			delete(arr^)
			arr^ = {}
			return nil
		}
		out := arr[:]
		arr^ = {}
		return out
	}
	out_src := take_buf(&cx.src)
	out_nodes := take_buf(&cx.nodes)
	out_facts := take_buf(&cx.facts)
	out_counts := take_buf(&cx.counts)

	// Marking `.Tolerated` when `target_format != nil` prevents format writers (notably `xml.write`)
	// from treating materialized decoded UTF-8 text as raw source bytes eligible for verbatim copying.
	flags := tape.Doc_Flags{.Owns_Src}
	if opts.target_format != nil {
		flags += {.Tolerated}
	}
	ext: ^tape.Doc_Ext
	if len(cx.wide_tags) > 0 {
		aerr: runtime.Allocator_Error
		if ext, aerr = tape.ext_make({tag_numbers = cx.wide_tags[:]}, allocator); aerr != nil {
			delete(out_src, allocator)
			delete(out_nodes, allocator)
			delete(out_facts, allocator)
			delete(out_counts, allocator)
			return {}, aerr
		}
	}
	return tape.Document{
		src        = out_src,
		nodes      = out_nodes,
		facts      = out_facts,
		counts     = out_counts,
		format     = opts.target_format if opts.target_format != nil else &MATERIALIZED_FORMAT,
		ext        = ext,
		root_close = u64(len(out_src)),
		present    = cx.present,
		flags      = flags,
		allocator  = allocator,
	}, nil
}

@(private = "file")
mat_append_node :: proc(cx: ^Mat_Cx, s: string, kind: tape.Kind, role: tape.Role, spelling: u16 = 0) -> runtime.Allocator_Error {
	lo := u64(len(cx.src))
	append(&cx.src, s) or_return
	append(&cx.nodes, tape.Node{lo = lo, n = u32(len(s)), kind = kind, role = role, spelling = spelling}) or_return
	return nil
}

@(private = "file")
mat_append_fact :: proc(cx: ^Mat_Cx, out_node: tape.Node_Index, kind: tape.Fact_Kind, raw: []u8, spelling: u16 = 0) -> runtime.Allocator_Error {
	lo := u64(len(cx.src))
	append(&cx.src, ..raw) or_return
	append(&cx.facts, tape.Fact{node = out_node, lo = lo, n = u32(len(raw)), kind = kind, spelling = spelling}) or_return
	cx.present += {kind}
	return nil
}

// Appends style `s`, which a materialized document keeps as a `.Style` fact.
@(private = "file")
mat_append_style :: proc(cx: ^Mat_Cx, out_node: tape.Node_Index, s: tape.Style) -> runtime.Allocator_Error {
	append(&cx.facts, tape.Fact{node = out_node, lo = u64(len(cx.src)), kind = .Style, value_at = u32(s)}) or_return
	cx.present += {.Style}
	return nil
}

// Appends tag number `num`, with no span.
@(private = "file")
mat_append_tag_number :: proc(cx: ^Mat_Cx, out_node: tape.Node_Index, num: spell.Number) -> runtime.Allocator_Error {
	at, marks := tape.tag_number_marks(num)
	if .Wide in marks {
		at = u32(len(cx.wide_tags))
		append(&cx.wide_tags, num) or_return
	}
	append(&cx.facts, tape.Fact{node = out_node, lo = u64(len(cx.src)), kind = .Tag_Number, value_at = at, marks = marks}) or_return
	cx.present += {.Tag_Number}
	return nil
}

// Appends attribute `name="value"` with its value as decoded text, which a materialized document reads as its bytes.
@(private = "file")
mat_append_attr :: proc(cx: ^Mat_Cx, out_node: tape.Node_Index, name: string, val: []u8) -> Error {
	if u64(len(name)) > u64(tape.ATTRIBUTE_NAME_MAX) {
		return refuse(.Bad_Name, "attribute name too long")
	}
	lo := u64(len(cx.src))
	append(&cx.src, name) or_return
	append(&cx.src, `="`) or_return
	append(&cx.src, ..val) or_return
	append(&cx.src, '"') or_return
	hi := u64(len(cx.src))
	f, _ := tape.attribute_fact(out_node, lo, u32(len(name)), hi)
	append(&cx.facts, f) or_return
	cx.present += {.Attribute}
	return nil
}

@(private = "file")
mat_emit_facts :: proc(cx: ^Mat_Cx, h: Handle, bn, out_node: tape.Node_Index, extra_style: tape.Style, is_root_val, replaced_val: bool) -> Error {
	opts, base := cx.opts, cx.ov.base
	n, has_n := get_node(cx.ov, h)
	allow_comment :: proc "contextless" (kind: tape.Fact_Kind, flags: Materialize_Flags, is_root: bool) -> bool {
		return !is_root || .Include_Root_Comments in flags || (.Include_Root_Foot in flags && kind == .Comment_Foot)
	}

	has_tag_override := false
	has_style_override := false
	if has_n {
		for fo in n.facts {
			if fo.kind == .Tag {
				has_tag_override = true
			} else if fo.kind == .Style {
				has_style_override = true
			}
		}
	}

	emitted_tag := false

	if bn != tape.NO_NODE && uint(bn) < uint(len(base.nodes)) {
		for bf in tape.facts_of(base, bn) {
			overridden := false
			if has_n {
				for fo in n.facts {
					if fo.kind != bf.kind {
						continue
					}
					if bf.kind != .Attribute {
						overridden = true
						break
					}
					kt, _ := tape.attribute(base, bf)
					atk := decode_token_text_tmp(base, kt, cx.allocator) or_return
					match := atk.text == fo.attr
					free_tmp_text(atk, cx.allocator)
					if match {
						overridden = true
						break
					}
				}
			}
			if overridden || bf.kind == .Style {
				continue
			}
			if bf.kind == .Tag && !replaced_val && !(is_root_val && .Skip_Root_Tags in opts.flags) {
				mat_append_fact(cx, out_node, .Tag, tape.span_bytes(base, bf.lo, bf.n)) or_return
				emitted_tag = true
			} else if bf.kind == .Tag_Number && !replaced_val && !(is_root_val && .Skip_Root_Tags in opts.flags) {
				if num, ok := tape.fact_number(base, bf); ok {
					mat_append_tag_number(cx, out_node, num) or_return
				}
			} else if bf.kind == .Attribute && .Attributes in opts.flags && !(is_root_val && .Skip_Root_Attributes in opts.flags) {
				if .Decodes not_in bf.marks && .Name_Decodes not_in bf.marks {
					// A name and value read as their bytes keep their fact's span as written.
					lo := u64(len(cx.src))
					append(&cx.src, ..tape.span_bytes(base, bf.lo, bf.n)) or_return
					append(&cx.facts, tape.Fact{node = out_node, lo = lo, n = bf.n, spelling = bf.spelling, kind = .Attribute}) or_return
					cx.present += {.Attribute}
					continue
				}
				kt, vt := tape.attribute(base, bf)
				tk := decode_token_text_tmp(base, vt, cx.allocator) or_return
				defer free_tmp_text(tk, cx.allocator)
				akt := decode_token_text_tmp(base, kt, cx.allocator) or_return
				defer free_tmp_text(akt, cx.allocator)
				mat_append_attr(cx, out_node, akt.text, transmute([]u8)tk.text) or_return
			} else if bf.kind == .Namespace {
				append(&cx.facts, tape.Fact{node = out_node, lo = u64(len(cx.src)), kind = .Namespace, spelling = bf.spelling}) or_return
				cx.present += {.Namespace}
			} else if bf.kind in tape.COMMENTS && allow_comment(bf.kind, opts.flags, is_root_val) || bf.kind in MAT_TEXT_FACTS && !(replaced_val && bf.kind in tape.Facts{.Anchor, .Alias}) {
				raw := tape.span_bytes(base, bf.lo, bf.n)
				lead := min(int(tape.fact_lead(bf.spelling)), len(raw))
				tail := min(int(tape.fact_tail(bf.spelling)), len(raw) - lead)
				mat_append_fact(cx, out_node, bf.kind, raw[lead : len(raw) - tail]) or_return
			}
		}

		if !replaced_val {
			if !has_style_override && extra_style == .None {
				if st := tape.style(base, bn); st != .None {
					mat_append_style(cx, out_node, st) or_return
				}
			}
			if !emitted_tag && !has_tag_override && !(is_root_val && .Skip_Root_Tags in opts.flags) {
				if date := tape.date_kind(base, bn); date != .None {
					mat_append_fact(cx, out_node, .Tag, transmute([]u8)tape.DATE_NAMES[date]) or_return
				}
			}
		}
	}

	if has_n {
		for fo in n.facts {
			if fo.deleted {
				continue
			}
			#partial switch fo.kind {
			case .Tag:
				if is_root_val && .Skip_Root_Tags in opts.flags {
					continue
				}
				if len(fo.values) > 0 {
					mat_append_fact(cx, out_node, .Tag, transmute([]u8)fo.values[0]) or_return
				}
			case .Tag_Number:
				if !(is_root_val && .Skip_Root_Tags in opts.flags) {
					mat_append_tag_number(cx, out_node, {bits = u64(fo.number), kind = .Int}) or_return
				}
			case .Attribute:
				if .Attributes in opts.flags && !(is_root_val && .Skip_Root_Attributes in opts.flags) && len(fo.values) > 0 {
					mat_append_attr(cx, out_node, fo.attr, transmute([]u8)fo.values[0]) or_return
				}
			case .Comment, .Comment_Inline, .Comment_Foot:
				if !allow_comment(fo.kind, opts.flags, is_root_val) {
					continue
				}
				for line in fo.values {
					flo, pad := u64(len(cx.src)), fo.padded && len(line) > 0
					if pad && line[0] != ' ' && line[0] != '\t' {
						append(&cx.src, ' ') or_return
					}
					append(&cx.src, line) or_return
					// Block-delimited comments (`<!-- ... -->` in markup, `/* ... */` for multiline comments when
					// targeting generic `MATERIALIZED_FORMAT`) need a trailing space before the closing delimiter;
					// single-line `#` / `//` comments must not carry trailing spaces.
					if pad && line[len(line) - 1] != ' ' && line[len(line) - 1] != '\t' {
						has_nl := .Attributes not_in opts.flags && (bytes.index_byte(transmute([]u8)line, '\n') >= 0 || bytes.index_byte(transmute([]u8)line, '\r') >= 0)
						if .Attributes in opts.flags || (opts.target_format == nil && has_nl) {
							append(&cx.src, ' ') or_return
						}
					}
					append(&cx.facts, tape.Fact{node = out_node, lo = flo, n = u32(u64(len(cx.src)) - flo), kind = fo.kind}) or_return
					cx.present += {fo.kind}
				}
			case .Anchor, .Alias, .Instruction, .Instruction_Foot, .Doctype, .Directive:
				if len(fo.values) > 0 {
					mat_append_fact(cx, out_node, fo.kind, transmute([]u8)fo.values[0]) or_return
				}
			case .Style:
				if fo.style != .None && extra_style == .None {
					mat_append_style(cx, out_node, fo.style) or_return
				}
			}
		}
	}
	if extra_style != .None {
		mat_append_style(cx, out_node, extra_style) or_return
	}
	return nil
}

@(private = "file")
mat_push_overlay_container :: proc(cx: ^Mat_Cx, eff_h: Handle, is_obj: bool, out_idx: tape.Node_Index, role: tape.Role) -> Error {
	append(&cx.nodes, tape.Node{kind = .Object if is_obj else .Array, role = role}) or_return
	if is_obj {
		ms, oks := materialize_obj_members(cx.ov, eff_h, cx.opts, cx.allocator) or_return
		if _, aerr := append(&cx.stack, Mat_Frame{node_idx = int(out_idx), is_obj = true, members = ms, owned_keys = oks, base_c = tape.NO_NODE}); aerr != nil {
			destroy_effective_members(ms, oks, cx.allocator)
			return aerr
		}
	} else {
		es := effective_elements(cx.ov, eff_h, cx.allocator) or_return
		if _, aerr := append(&cx.stack, Mat_Frame{node_idx = int(out_idx), elems = es, base_c = tape.NO_NODE}); aerr != nil {
			delete(es, cx.allocator)
			return aerr
		}
	}
	return nil
}

@(private = "file")
mat_emit_one :: proc(cx: ^Mat_Cx, h: Handle, bn: tape.Node_Index, role: tape.Role, extra_style: tape.Style, is_root_val: bool) -> Error {
	out_idx := tape.Node_Index(len(cx.nodes))
	if cx.opts.tracked_node != nil && cx.opts.track_handle != NO_HANDLE && h == cx.opts.track_handle {
		cx.opts.tracked_node^ = out_idx
	}

	eff_h, eff_bn := h, bn
	replaced_val := false
	if n, ok := get_node(cx.ov, eff_h); ok {
		if n.state == .Replaced && n.val.kind == .Base_Ref {
			eff_bn, eff_h = n.val.base_ref, NO_HANDLE
		} else if n.state == .Ancestor && !n.has_edits {
			eff_bn, eff_h = node_base_container(n), NO_HANDLE
		} else if n.state == .Container_Delta {
			if bc := node_base_container(n); bc != tape.NO_NODE {
				eff_bn = bc
			}
		} else if n.state == .Replaced {
			replaced_val = true
			if n.base != tape.NO_NODE && eff_bn == tape.NO_NODE {
				eff_bn = n.base
			}
		} else if n.base != tape.NO_NODE && eff_bn == tape.NO_NODE {
			eff_bn = n.base
		}
	}

	mat_emit_facts(cx, h, eff_bn, out_idx, extra_style, is_root_val, replaced_val) or_return

	if eff_h != NO_HANDLE {
		n, ok := get_node(cx.ov, eff_h)
		if !ok {
			return refuse(.Bad_Handle, "invalid handle in materialize_subtree")
		}
		if n.state == .Replaced {
			nbuf: [64]u8 = ---
			switch n.val.kind {
			case .None, .Null:
				append(&cx.nodes, tape.Node{kind = .Null, role = role}) or_return
			case .False:
				append(&cx.nodes, tape.Node{kind = .False, role = role}) or_return
			case .True:
				append(&cx.nodes, tape.Node{kind = .True, role = role}) or_return
			case .Int:
				ln := spell.put_i64(&nbuf[0], n.val.i)
				mat_append_node(cx, string(nbuf[:ln]), .Number, role) or_return
			case .Uint:
				ln := spell.put_u64(&nbuf[0], n.val.u)
				mat_append_node(cx, string(nbuf[:ln]), .Number, role) or_return
			case .Float:
				mat_append_node(cx, format_mat_float(n.val.f, &nbuf), .Number, role) or_return
			case .Number_Text:
				mat_append_node(cx, n.val.text, .Number, role) or_return
			case .String:
				mat_append_node(cx, n.val.text, .String, role) or_return
			case .Raw:
				mat_append_node(cx, n.val.text, .Plain, role) or_return
			case .Bytes:
				mat_append_node(cx, string(n.val.raw), .Bytes, role) or_return
			case .Base_Ref:
			case .Array, .Object:
				return mat_push_overlay_container(cx, eff_h, n.val.kind == .Object, out_idx, role)
			}
			return nil
		}
		if k := node_kind(cx.ov, eff_h); k == .Object || k == .Array {
			return mat_push_overlay_container(cx, eff_h, k == .Object, out_idx, role)
		}
	}

	base := cx.ov.base
	if eff_bn == tape.NO_NODE || uint(eff_bn) >= uint(len(base.nodes)) {
		append(&cx.nodes, tape.Node{kind = .Null, role = role}) or_return
		return nil
	}
	bt := base.nodes[eff_bn]
	#partial switch bt.kind {
	case .Null, .False, .True:
		append(&cx.nodes, tape.Node{kind = bt.kind, role = role}) or_return
	case .Number:
		if num, nok := tape.node_number(base, eff_bn); nok && num.kind != .Wide {
			nbuf: [64]u8 = ---
			s: string
			#partial switch num.kind {
			case .Int:
				ln := spell.put_i64(&nbuf[0], i64(num.bits))
				s = string(nbuf[:ln])
			case .Uint:
				ln := spell.put_u64(&nbuf[0], num.bits)
				s = string(nbuf[:ln])
			case .Float:
				s = format_mat_float(transmute(f64)num.bits, &nbuf)
			}
			mat_append_node(cx, s, .Number, role) or_return
		} else {
			tk := decode_node_text_tmp(base, eff_bn, cx.allocator) or_return
			defer free_tmp_text(tk, cx.allocator)
			mat_append_node(cx, tk.text, .Number, role) or_return
		}
	case .String, .Plain, .Bytes:
		tk := decode_node_text_tmp(base, eff_bn, cx.allocator) or_return
		defer free_tmp_text(tk, cx.allocator)
		mat_append_node(cx, tk.text, .Bytes if bt.kind == .Bytes else .String, role) or_return
	case .Array, .Object:
		append(&cx.nodes, tape.Node{kind = bt.kind, role = role}) or_return
		if bt.kind == .Object && base.ext != nil {
			if _, is_tab := base.ext.format.(tape.Tabular_Ext); is_tab {
				c, p, cerr := tape.children(tape.Reader{doc = base}, eff_bn, cx.allocator)
				if cerr != nil {
					return cerr
				}
				if p == .Found {
					if _, aerr := append(&cx.stack, Mat_Frame{
						node_idx     = int(out_idx),
						is_obj       = true,
						has_children = true,
						base_c       = eff_bn,
						children     = c,
					}); aerr != nil {
						tape.destroy_children(&c)
						return aerr
					}
					return nil
				}
				tape.destroy_children(&c)
				append(&cx.stack, Mat_Frame{node_idx = int(out_idx), is_obj = true, base_c = eff_bn}) or_return
				return nil
			}
		}
		append(&cx.stack, Mat_Frame{
			node_idx = int(out_idx),
			is_obj   = bt.kind == .Object,
			base_c   = eff_bn,
			base_cur = eff_bn + 1,
			base_end = eff_bn + tape.Node_Index(bt.n),
		}) or_return
	}
	return nil
}

@(private = "file")
finalize_mat_frame :: proc(nodes: ^[dynamic]tape.Node, counts: ^[dynamic]tape.Child_Count, fr: ^Mat_Frame) -> runtime.Allocator_Error {
	idx := fr.node_idx
	nodes[idx].n = u32(len(nodes) - idx)
	if fr.child_n < int(tape.MAX_CHILDREN) {
		nodes[idx].spelling = u16(fr.child_n)
	} else {
		nodes[idx].spelling = tape.MAX_CHILDREN
		append(counts, tape.Child_Count{node = tape.Node_Index(idx), count = u32(fr.child_n)}) or_return
	}
	return nil
}

@(private = "file")
@(require_results)
dedup_effective_members :: proc(members: []Effective_Member, allocator: runtime.Allocator) -> (out: []Effective_Member, err: runtime.Allocator_Error) {
	if len(members) <= 32 {
		w := 0
		for i in 0 ..< len(members) {
			dup_later := false
			for j in i + 1 ..< len(members) {
				if members[j].key == members[i].key {
					dup_later = true
					break
				}
			}
			if !dup_later {
				members[w] = members[i]
				w += 1
			}
		}
		return members[:w], nil
	}
	last_idx := make(map[string]int, len(members), allocator) or_return
	defer delete(last_idx)
	for m, i in members {
		if _, merr := map_insert(&last_idx, m.key, i); merr != nil {
			return nil, merr
		}
	}
	w := 0
	for m, i in members {
		if last_idx[m.key] == i {
			members[w] = m
			w += 1
		}
	}
	return members[:w], nil
}

@(private = "file")
materialize_obj_members :: proc(ov: ^Overlay, obj_h: Handle, opts: Materialize_Options, allocator: runtime.Allocator) -> (members: []Effective_Member, owned_keys: []string, err: runtime.Allocator_Error) {
	ms, oks := effective_members(ov, obj_h, allocator) or_return
	defer if err != nil {
		destroy_effective_members(ms, oks, allocator)
	}
	if .Dedup_Keys in opts.flags && len(ms) > 1 {
		ms = dedup_effective_members(ms, allocator) or_return
	}
	if .Flatten_Arrays not_in opts.flags || len(ms) == 0 {
		return ms, oks, nil
	}
	has_arr := false
	for m in ms {
		if cn, ok := get_node(ov, m.handle); ok && cn.state == .Replaced && cn.val.kind == .Array {
			has_arr = true
			break
		}
	}
	if !has_arr {
		return ms, oks, nil
	}
	flat := make([dynamic]Effective_Member, 0, len(ms) + 4, allocator) or_return
	defer if err != nil {
		delete(flat)
	}
	replaced_keys := make([dynamic]string, 0, 2, allocator) or_return
	defer delete(replaced_keys)
	for m in ms {
		if m.base_val != tape.NO_NODE && !m.is_inserted && slice.contains(replaced_keys[:], m.key) {
			continue
		}
		if cn, ok := get_node(ov, m.handle); ok && cn.state == .Replaced && cn.val.kind == .Array {
			append(&replaced_keys, m.key) or_return
			for eh in cn.elems {
				append(&flat, Effective_Member{m.key, eh, tape.NO_NODE, tape.NO_NODE, -1, -1, true, false}) or_return
			}
			continue
		}
		append(&flat, m) or_return
	}
	delete(ms, allocator)
	return flat[:], oks, nil
}
