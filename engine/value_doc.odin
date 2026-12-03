package engine

import "base:intrinsics"
import "base:runtime"
import "core:bytes"
import "core:encoding/base64"
import "core:math"
import "core:slice"
import "core:unicode/utf8"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import ops_write "stury:lib/ops/write"
import "stury:lib/query"

// Materializes a `query.Value` into a neutral `tape.Document` without recursion, preserving native
// `tape.Kind.Bytes` when `preserve_bytes` is true (binary targets like CBOR/MessagePack) and spelling
// `.Bytes` as RFC 4648 base64 `.String` nodes when `preserve_bytes` is false (text targets).
// Non-finite floats (`NaN`, `Infinity`, `-Infinity`), `tape.Date_Kind`, markup `#text` keys, and
// `tape.Fact`s attached to `.Node`, `.Overlay`, and document-origin values are preserved.

@(private = "file")
VD_READONLY_FACTS :: tape.Facts{.Doctype, .Instruction, .Instruction_Foot, .Directive, .Namespace}

@(private = "file", rodata)
VALUE_DOC_FORMAT := tape.Format {
	name      = "values",
	id        = 0,
	options   = .None,
	facts     = tape.COMMENTS + VD_READONLY_FACTS + {.Attribute, .Tag, .Tag_Number, .Style, .Anchor, .Alias},
	caps      = {},
	dups      = .Last,
	number    = value_doc_number,
	same_text = proc "contextless" (src: []u8, t: tape.Token, other: []u8, o: tape.Token) -> bool {
		return t.n == o.n && string(src[t.lo:][:t.n]) == string(other[o.lo:][:o.n])
	},
	key_hash  = proc "contextless" (src: []u8, t: tape.Token) -> u32 {
		return tape.text_hash(src[t.lo:][:t.n])
	},
}

@(private = "file")
value_doc_number :: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number {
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
vd_non_finite_f64 :: proc "contextless" (v: query.Value) -> (f: f64, non_finite: bool) {
	#partial switch v.kind {
	case .Double:
		if math.is_nan(v.f) || math.is_inf(v.f) {
			return v.f, true
		}
	case .Node:
		if d := (^query.Doc_Block)(v.p); d != nil {
			if n, ok := tape.node_number(&d.doc, tape.Node_Index(v.n)); ok && n.kind == .Float {
				f = transmute(f64)n.bits
				if math.is_nan(f) || math.is_inf(f) {
					return f, true
				}
			}
		}
	case .Overlay:
		if ob := (^query.Overlay_Block)(v.p); ob != nil && ob.ov != nil {
			if en, ok := edit.get_node_by_idx(ob.ov, v.n); ok {
				if en.state == .Replaced {
					if en.val.kind == .Float && (math.is_nan(en.val.f) || math.is_inf(en.val.f)) {
						return en.val.f, true
					}
				} else if bn := edit.node_base_container(en); bn != tape.NO_NODE && ob.ov.base != nil {
					if n, nok := tape.node_number(ob.ov.base, bn); nok && n.kind == .Float {
						f = transmute(f64)n.bits
						if math.is_nan(f) || math.is_inf(f) {
							return f, true
						}
					}
				}
			}
		}
	}
	return 0, false
}

@(private = "file")
vd_date_name_kind :: proc "contextless" (name: string) -> tape.Date_Kind {
	for dk in tape.Date_Kind.Datetime ..= tape.Date_Kind.Local_Time {
		if name == tape.DATE_NAMES[dk] {
			return dk
		}
	}
	return .None
}

@(private = "file")
vd_style_name_kind :: proc "contextless" (name: string) -> tape.Style {
	for st in tape.Style.Plain ..= tape.Style.Implicit {
		if name == tape.STYLE_NAMES[st] {
			return st
		}
	}
	return .None
}

@(private = "file")
vd_value_is_markup :: proc "contextless" (v: query.Value) -> bool {
	#partial switch v.kind {
	case .Node:
		if d := (^query.Doc_Block)(v.p); d != nil && d.doc.format != nil {
			return .Attribute in d.doc.format.facts
		}
	case .Overlay:
		if ob := (^query.Overlay_Block)(v.p); ob != nil && ob.ov != nil && ob.ov.base != nil && ob.ov.base.format != nil {
			return .Attribute in ob.ov.base.format.facts
		}
	}
	return false
}

@(require_results)
value_to_document :: proc(
	h: ^query.Heap,
	root: query.Value,
	preserve_bytes := true,
	max_depth := 0,
	double_fmt: proc(buf: []u8, f: f64) -> string = nil,
	allocator := context.allocator,
) -> (
	doc: tape.Document,
	err: ops_write.Error,
) {
	if allocator.procedure == nil {
		return {}, runtime.Allocator_Error.Out_Of_Memory
	}
	depth_cap := max_depth if max_depth > 0 else tape.DEFAULT_DEPTH

	Open_Cont :: struct {
		at:       tape.Node_Index,
		children: u32,
		object:   bool,
		markup:   bool,
	}
	Task :: struct {
		close: bool,
		k, v:  query.Value,
	}

	nodes := make([dynamic]tape.Node, 0, 16, allocator)
	src := make([dynamic]u8, 0, 64, allocator)
	counts := make([dynamic]tape.Child_Count, 0, 0, allocator)
	facts := make([dynamic]tape.Fact, 0, 0, allocator)
	wide_tags := make([dynamic]spell.Number, 0, 0, allocator)
	present: tape.Facts
	doc_flags := tape.Doc_Flags{.Owns_Src}
	open := make([dynamic]Open_Cont, 0, 16, allocator)
	stack := make([dynamic]Task, 0, 16, allocator)
	num_buf := make([dynamic]u8, 0, 32, allocator)
	defer {
		for item in stack {
			query.release(h, item.k)
			query.release(h, item.v)
		}
		delete(stack)
		delete(open)
		delete(num_buf)
		delete(wide_tags)
		if err != nil {
			delete(nodes)
			delete(src)
			delete(counts)
			delete(facts)
		}
	}

	note_child :: #force_inline proc(open: []Open_Cont, is_key: bool) {
		if len(open) > 0 && open[len(open) - 1].object == is_key {
			open[len(open) - 1].children += 1
		}
	}

	append(&stack, Task{v = query.retain(root)}) or_return

	for len(stack) > 0 {
		t := pop(&stack)
		if t.close {
			closed := pop(&open)
			count := closed.children
			if count >= u32(tape.MAX_CHILDREN) {
				append(&counts, tape.Child_Count{node = closed.at, count = count}) or_return
			}
			n := &nodes[closed.at]
			n.n = u32(len(nodes)) - u32(closed.at)
			n.spelling = u16(min(count, u32(tape.MAX_CHILDREN)))
			continue
		}

		v := t.v
		defer query.release(h, v)
		may_facts := query.value_may_have_facts(v)
		val_idx := tape.Node_Index(len(nodes) + (1 if t.k.kind != .Absent else 0))
		if may_facts {
			if ferr := append_value_lead_comments(h, v, val_idx, &src, &facts, &present); ferr != nil {
				query.release(h, t.k)
				return {}, ferr
			}
		}
		if t.k.kind != .Absent {
			ks := query.text_of(t.k)
			if !utf8.valid_string(ks) {
				query.release(h, t.k)
				return {}, ops_write.Refused{node = tape.Node_Index(len(nodes)), why = .No_Spelling}
			}
			when size_of(int) > size_of(u32) {
				if len(ks) > int(max(u32)) {
					query.release(h, t.k)
					return {}, runtime.Allocator_Error.Out_Of_Memory
				}
			}
			ksp: u16
			if t.k.kind == .Node {
				if kd := (^query.Doc_Block)(t.k.p); kd != nil && uint(t.k.n) < uint(len(kd.doc.nodes)) && tape.is_text_key(kd.doc.nodes[t.k.n]) {
					ksp = tape.SPELLING_TEXT_KEY
				}
			} else if len(open) > 0 && open[len(open) - 1].markup && ks == tape.TEXT_KEY {
				ksp = tape.SPELLING_TEXT_KEY
			}
			klo := u64(len(src))
			if _, aerr := append(&src, ks); aerr != nil {
				query.release(h, t.k)
				return {}, aerr
			}
			knode := tape.Node{kind = .String, role = .Key, lo = klo, n = u32(len(ks)), spelling = ksp}
			query.release(h, t.k)
			append(&nodes, knode) or_return
			note_child(open[:], true)
		}

		vt := query.type_of(v)
		dk: tape.Date_Kind
		if may_facts && vt == .String {
			dk = vd_read_date_kind(h, v)
		}
		if may_facts {
			append_value_other_facts(h, v, val_idx, dk != .None, &src, &facts, &wide_tags, &num_buf, &present) or_return
		}

		switch vt {
		case .Absent, .Null:
			append(&nodes, tape.Node{kind = .Null, role = .Value}) or_return
			note_child(open[:], false)
		case .False:
			append(&nodes, tape.Node{kind = .False, role = .Value}) or_return
			note_child(open[:], false)
		case .True:
			append(&nodes, tape.Node{kind = .True, role = .Value}) or_return
			note_child(open[:], false)
		case .String:
			s := query.text_of(v)
			if !utf8.valid_string(s) {
				return {}, ops_write.Refused{node = tape.Node_Index(len(nodes)), why = .No_Spelling}
			}
			when size_of(int) > size_of(u32) {
				if len(s) > int(max(u32)) {
					return {}, runtime.Allocator_Error.Out_Of_Memory
				}
			}
			sp: u16
			if dk != .None {
				sp = tape.date_bits(dk)
				doc_flags += {.Dates}
				present += {.Tag}
			}
			lo := u64(len(src))
			append(&src, s) or_return
			append(&nodes, tape.Node{kind = .String, role = .Value, lo = lo, n = u32(len(s)), spelling = sp}) or_return
			note_child(open[:], false)
		case .Bytes:
			raw := query.bytes_of(v)
			if preserve_bytes {
				when size_of(int) > size_of(u32) {
					if len(raw) > int(max(u32)) {
						return {}, runtime.Allocator_Error.Out_Of_Memory
					}
				}
				lo := u64(len(src))
				if len(raw) > 0 {
					append(&src, ..raw) or_return
				}
				append(&nodes, tape.Node{kind = .Bytes, role = .Value, lo = lo, n = u32(len(raw))}) or_return
			} else {
				enc_len := base64.encoded_len(raw, base64.Encode_Options{})
				when size_of(int) > size_of(u32) {
					if enc_len > int(max(u32)) {
						return {}, runtime.Allocator_Error.Out_Of_Memory
					}
				}
				lo := u64(len(src))
				if enc_len > 0 {
					old_len := len(src)
					resize(&src, old_len + enc_len) or_return
					if _, berr := base64.encode_into_buf(src[old_len : old_len + enc_len], raw, options = base64.Encode_Options{}); berr != nil {
						return {}, ops_write.Refused{node = tape.Node_Index(len(nodes)), why = .No_Spelling}
					}
				}
				append(&nodes, tape.Node{kind = .String, role = .Value, lo = lo, n = u32(enc_len)}) or_return
			}
			note_child(open[:], false)
		case .Number:
			if nf, is_nf := vd_non_finite_f64(v); is_nf {
				tok := "NaN" if math.is_nan(nf) else ("-Infinity" if nf < 0 else "Infinity")
				lo := u64(len(src))
				append(&src, tok) or_return
				append(&nodes, tape.Node{kind = .Number, role = .Value, lo = lo, n = u32(len(tok))}) or_return
				note_child(open[:], false)
			} else {
				clear(&num_buf)
				if query.write_json(h, &num_buf, v, {double = double_fmt}) != .Ok {
					return {}, ops_write.Refused{node = tape.Node_Index(len(nodes)), why = .No_Spelling}
				}
				if string(num_buf[:]) == "null" {
					append(&nodes, tape.Node{kind = .Null, role = .Value}) or_return
					note_child(open[:], false)
					continue
				}
				p := raw_data(num_buf)
				end := intrinsics.ptr_offset(p, len(num_buf))
				q, sp, nerr := tape.number_scan(p, end, true, false)
				if nerr != .None || q != end {
					return {}, ops_write.Refused{node = tape.Node_Index(len(nodes)), why = .No_Spelling}
				}
				lo := u64(len(src))
				append(&src, ..num_buf[:]) or_return
				append(&nodes, tape.Node{kind = .Number, role = .Value, lo = lo, n = u32(len(num_buf)), spelling = u16(sp)}) or_return
				note_child(open[:], false)
			}
		case .Array, .Object:
			if len(open) >= depth_cap {
				return {}, ops_write.Refused{node = tape.Node_Index(len(nodes)), why = .Malformed}
			}
			is_obj := vt == .Object
			at := tape.Node_Index(len(nodes))
			append(&nodes, tape.Node{kind = .Object if is_obj else .Array, role = .Value}) or_return
			note_child(open[:], false)
			append(&open, Open_Cont{at = at, object = is_obj, markup = is_obj && vd_value_is_markup(v)}) or_return

			c, cs := query.cursor_open(h, v)
			if cs != .Ok {
				return {}, runtime.Allocator_Error.Out_Of_Memory
			}
			defer query.cursor_close(&c)
			ch := make([dynamic]Task, 0, 8, allocator)
			defer {
				for item in ch {
					query.release(h, item.k)
					query.release(h, item.v)
				}
				delete(ch)
			}
			for {
				ck, cx, more, ns := query.cursor_next(h, &c)
				if ns != .Ok {
					return {}, runtime.Allocator_Error.Out_Of_Memory
				}
				if !more {
					break
				}
				if _, aerr := append(&ch, Task{k = ck if is_obj else query.ABSENT, v = cx}); aerr != nil {
					query.release(h, ck)
					query.release(h, cx)
					return {}, aerr
				}
				if !is_obj {
					query.release(h, ck)
				}
			}
			append(&stack, Task{close = true}) or_return
			#reverse for &item in ch {
				append(&stack, item) or_return
				item = {}
			}
		}
	}

	if len(counts) > 1 {
		slice.sort_by(counts[:], proc(a, b: tape.Child_Count) -> bool { return a.node < b.node })
	}
	ext: ^tape.Doc_Ext
	if len(wide_tags) > 0 {
		ext = tape.ext_make({tag_numbers = wide_tags[:]}, allocator) or_return
	}
	src_slice: []u8
	if len(src) > 0 {
		src_slice = src[:]
	} else {
		delete(src)
	}
	counts_slice: []tape.Child_Count
	if len(counts) > 0 {
		counts_slice = counts[:]
	} else {
		delete(counts)
	}
	facts_slice: []tape.Fact
	if len(facts) > 0 {
		facts_slice = facts[:]
	} else {
		delete(facts)
	}
	return tape.Document{
		src        = src_slice,
		nodes      = nodes[:],
		counts     = counts_slice,
		facts      = facts_slice,
		ext        = ext,
		root_close = u64(len(src_slice)),
		present    = present,
		format     = &VALUE_DOC_FORMAT,
		flags      = doc_flags,
		allocator  = allocator,
	}, nil
}

@(private = "file")
vd_read_fact_opt :: proc(h: ^query.Heap, v: query.Value, kind: tape.Fact_Kind, prev_tainted: bool) -> (res: query.Value, ok: bool, partial_skip: bool) {
	rv, st := query.fact_read(h, v, kind)
	if h.tainted && !prev_tainted {
		if st == .Ok {
			query.release(h, rv)
		}
		return query.NULL, false, true
	}
	if st != .Ok {
		query.clear_error(h)
		return query.NULL, false, false
	}
	if query.type_of(rv) == .Null {
		query.release(h, rv)
		return query.NULL, false, false
	}
	return rv, true, false
}

@(private = "file")
vd_read_date_kind :: proc(h: ^query.Heap, v: query.Value) -> tape.Date_Kind {
	prev_tainted := h.tainted
	defer if h.tainted && !prev_tainted {
		h.tainted = prev_tainted
	}
	if tv, ok, _ := vd_read_fact_opt(h, v, .Tag, prev_tainted); ok {
		defer query.release(h, tv)
		if query.is_text(tv) {
			return vd_date_name_kind(query.text_of(tv))
		}
	}
	return .None
}

@(private = "file")
append_comment_facts :: proc(
	h: ^query.Heap,
	v: query.Value,
	node: tape.Node_Index,
	kind: tape.Fact_Kind,
	src: ^[dynamic]u8,
	facts: ^[dynamic]tape.Fact,
	present: ^tape.Facts,
) -> ops_write.Error {
	prev_tainted := h.tainted
	defer if h.tainted && !prev_tainted {
		h.tainted = prev_tainted
	}
	cv, ok, _ := vd_read_fact_opt(h, v, kind, prev_tainted)
	if !ok {
		return nil
	}
	defer query.release(h, cv)
	if query.type_of(cv) != .Array {
		return nil
	}
	c, cos := query.cursor_open(h, cv)
	if cos != .Ok {
		query.clear_error(h)
		return runtime.Allocator_Error.Out_Of_Memory
	}
	defer query.cursor_close(&c)
	is_markup := vd_value_is_markup(v)
	for {
		ek, ev, more, ns := query.cursor_next(h, &c)
		query.release(h, ek)
		if ns != .Ok {
			query.clear_error(h)
			return runtime.Allocator_Error.Out_Of_Memory
		}
		if !more {
			break
		}
		defer query.release(h, ev)
		if !query.is_text(ev) {
			continue
		}
		line := query.text_of(ev)
		lo := u64(len(src^))
		append(src, '#') or_return
		if len(line) > 0 {
			append(src, ' ') or_return
			append(src, line) or_return
			if is_markup || bytes.index_byte(transmute([]u8)line, '\n') >= 0 || bytes.index_byte(transmute([]u8)line, '\r') >= 0 {
				append(src, ' ') or_return
			}
		}
		n := u64(len(src^)) - lo
		when size_of(int) > size_of(u32) {
			if n > u64(max(u32)) {
				return runtime.Allocator_Error.Out_Of_Memory
			}
		}
		append(facts, tape.Fact{lo = lo, node = node, n = u32(n), spelling = tape.fact_spelling(1, 0), kind = kind}) or_return
		present^ += {kind}
	}
	return nil
}

@(private = "file")
append_value_lead_comments :: proc(
	h: ^query.Heap,
	v: query.Value,
	node: tape.Node_Index,
	src: ^[dynamic]u8,
	facts: ^[dynamic]tape.Fact,
	present: ^tape.Facts,
) -> ops_write.Error {
	return append_comment_facts(h, v, node, .Comment, src, facts, present)
}

@(private = "file")
vd_append_tag_number :: proc(
	node: tape.Node_Index,
	num: spell.Number,
	src_len: u64,
	facts: ^[dynamic]tape.Fact,
	wide_tags: ^[dynamic]spell.Number,
	present: ^tape.Facts,
) -> runtime.Allocator_Error {
	at, marks := tape.tag_number_marks(num)
	if .Wide in marks {
		at = u32(len(wide_tags^))
		append(wide_tags, num) or_return
	}
	append(facts, tape.Fact{node = node, lo = src_len, kind = .Tag_Number, value_at = at, marks = marks}) or_return
	present^ += {.Tag_Number}
	return nil
}

@(private = "file")
append_readonly_base_facts :: proc(
	v: query.Value,
	node: tape.Node_Index,
	src: ^[dynamic]u8,
	facts: ^[dynamic]tape.Fact,
	present: ^tape.Facts,
) -> runtime.Allocator_Error {
	base: ^tape.Document
	bn := tape.NO_NODE
	#partial switch v.kind {
	case .Node:
		if d := (^query.Doc_Block)(v.p); d != nil {
			base = &d.doc
			bn = tape.Node_Index(v.n)
		}
	case .Overlay:
		if ob := (^query.Overlay_Block)(v.p); ob != nil && ob.ov != nil && ob.ov.base != nil {
			if en, ok := edit.get_node_by_idx(ob.ov, v.n); ok && en.state != .Replaced {
				base = ob.ov.base
				bn = edit.node_base_container(en)
			}
		}
	}
	if base == nil || (base.partial != nil && !base.partial.facts) || bn == tape.NO_NODE || (base.present & VD_READONLY_FACTS) == {} {
		return nil
	}
	for bf in tape.facts_of(base, bn) {
		if bf.kind not_in VD_READONLY_FACTS {
			continue
		}
		if bf.kind == .Namespace {
			append(facts, tape.Fact{node = node, lo = u64(len(src^)), kind = .Namespace, spelling = bf.spelling}) or_return
			present^ += {.Namespace}
			continue
		}
		raw := tape.span_bytes(base, bf.lo, bf.n)
		lo := u64(len(src^))
		if len(raw) > 0 {
			append(src, ..raw) or_return
		}
		append(facts, tape.Fact{node = node, lo = lo, n = u32(len(raw)), kind = bf.kind, spelling = bf.spelling}) or_return
		present^ += {bf.kind}
	}
	return nil
}

@(private = "file")
append_value_other_facts :: proc(
	h: ^query.Heap,
	v: query.Value,
	node: tape.Node_Index,
	date_emitted: bool,
	src: ^[dynamic]u8,
	facts: ^[dynamic]tape.Fact,
	wide_tags: ^[dynamic]spell.Number,
	num_buf: ^[dynamic]u8,
	present: ^tape.Facts,
) -> ops_write.Error {
	prev_tainted := h.tainted
	defer if h.tainted && !prev_tainted {
		h.tainted = prev_tainted
	}

	append_comment_facts(h, v, node, .Comment_Inline, src, facts, present) or_return
	append_comment_facts(h, v, node, .Comment_Foot, src, facts, present) or_return

	// Attributes (`.&attr` / `.@attrs`).
	if av, ok, skip := vd_read_fact_opt(h, v, .Attribute, prev_tainted); skip {
		return nil
	} else if ok {
		defer query.release(h, av)
		if query.type_of(av) == .Object {
			c, cos := query.cursor_open(h, av)
			if cos != .Ok {
				query.clear_error(h)
				return runtime.Allocator_Error.Out_Of_Memory
			}
			defer query.cursor_close(&c)
			for {
				ak, avals, more, ns := query.cursor_next(h, &c)
				if ns != .Ok {
					query.clear_error(h)
					return runtime.Allocator_Error.Out_Of_Memory
				}
				if !more {
					break
				}
				defer {
					query.release(h, ak)
					query.release(h, avals)
				}
				if !query.is_text(ak) || !query.is_text(avals) {
					continue
				}
				name := query.text_of(ak)
				val := query.text_of(avals)
				if len(name) == 0 {
					continue
				}
				if u64(len(name)) > u64(tape.ATTRIBUTE_NAME_MAX) {
					return ops_write.Refused{node = node, why = .No_Spelling}
				}
				lo := u64(len(src^))
				append(src, name) or_return
				append(src, `="`) or_return
				append(src, val) or_return
				append(src, '"') or_return
				hi := u64(len(src^))
				if af, aok := tape.attribute_fact(node, lo, u32(len(name)), hi); aok {
					append(facts, af) or_return
					present^ += {.Attribute}
				}
			}
		}
	}

	// Tag (string `.Tag` or numeric `.Tag_Number`, including wide tags via `Doc_Ext`).
	if !date_emitted {
		if tv, ok, skip := vd_read_fact_opt(h, v, .Tag, prev_tainted); skip {
			return nil
		} else if ok {
			defer query.release(h, tv)
			if query.is_text(tv) {
				s := query.text_of(tv)
				lo := u64(len(src^))
				append(src, s) or_return
				append(facts, tape.Fact{lo = lo, node = node, n = u32(len(s)), spelling = tape.fact_spelling(0, 0), kind = .Tag}) or_return
				present^ += {.Tag}
			} else if query.type_of(tv) == .Number {
				if tv.kind == .Int {
					vd_append_tag_number(node, {bits = u64(tv.i), kind = .Int}, u64(len(src^)), facts, wide_tags, present) or_return
				} else if tv.kind == .Double {
					vd_append_tag_number(node, {bits = transmute(u64)tv.f, kind = .Float}, u64(len(src^)), facts, wide_tags, present) or_return
				} else {
					clear(num_buf)
					if query.write_json(h, num_buf, tv) == .Ok {
						if sn, snok := spell.number_strict(num_buf[:], 0, u64(len(num_buf))); snok {
							vd_append_tag_number(node, sn, u64(len(src^)), facts, wide_tags, present) or_return
						}
					} else {
						query.clear_error(h)
					}
				}
			}
		}
	}

	// Scalar/container `.Style`.
	if sv, ok, skip := vd_read_fact_opt(h, v, .Style, prev_tainted); skip {
		return nil
	} else if ok {
		defer query.release(h, sv)
		if query.is_text(sv) {
			if st := vd_style_name_kind(query.text_of(sv)); st != .None {
				append(facts, tape.Fact{node = node, lo = u64(len(src^)), kind = .Style, value_at = u32(st)}) or_return
				present^ += {.Style}
			}
		}
	}

	// Anchor and Alias.
	for pk in ([2]tape.Fact_Kind{.Anchor, .Alias}) {
		if pv, ok, skip := vd_read_fact_opt(h, v, pk, prev_tainted); skip {
			return nil
		} else if ok {
			defer query.release(h, pv)
			if query.is_text(pv) {
				s := query.text_of(pv)
				lo := u64(len(src^))
				append(src, s) or_return
				append(facts, tape.Fact{lo = lo, node = node, n = u32(len(s)), spelling = tape.fact_spelling(0, 0), kind = pk}) or_return
				present^ += {pk}
			}
		}
	}

	// Read-only raw document facts (`.Doctype`, `.Instruction`, `.Instruction_Foot`, `.Directive`, `.Namespace`).
	append_readonly_base_facts(v, node, src, facts, present) or_return
	return nil
}

@(require_results)
is_binary_spec :: proc "contextless" (spec: Spec) -> bool {
	e, ok := entry_of_spec(spec)
	return ok && e.format != nil && .Binary in e.format.caps
}
