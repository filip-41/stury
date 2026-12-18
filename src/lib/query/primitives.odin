package query

import "base:runtime"
import "core:math/big"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import schema_check "stury:lib/schema/check"
import "stury:lib/schema/rules"

// Language-neutral primitives: origin identity (`same_origin`), full document+fact equality
// (`values_same`), and the query.Value -> schema check bridge (`check_query_value`).

@(private = "file")
Origin_Kind :: enum u8 { None, Node, Fact, Overlay }

@(private = "file")
Origin_Key :: struct {
	kind:   Origin_Kind,
	doc:    ^Doc_Block,
	ov:     ^Overlay_Block,
	handle: edit.Handle,
	idx:    u32,
}

@(private = "file")
origin_key :: proc "contextless" (v: Value) -> Origin_Key {
	if value_is_synthetic(v) {
		return {}
	}
	if v.kind == .Overlay {
		ob, eh, _, ok := resolve_overlay(v)
		if !ok || ob == nil || ob.synthetic {
			return {}
		}
		return {kind = .Overlay, ov = ob, handle = eh}
	}
	if d, at, ok := value_doc_origin(v); ok && uint(at) < uint(len(d.doc.nodes)) {
		return {kind = .Node, doc = d, idx = u32(at)}
	}
	if d, fi, ok := value_fact_origin(v); ok && uint(fi) < uint(len(d.doc.facts)) {
		return {kind = .Fact, doc = d, idx = fi}
	}
	return {}
}

// O(1) origin identity: true when both values are non-synthetic views of the same document node,
// the same document fact, or the same non-synthetic overlay handle.
@(require_results)
same_origin :: proc "contextless" (a, b: Value) -> bool {
	if value_is_synthetic(a) || value_is_synthetic(b) {
		return false
	}
	ka, kb := origin_key(a), origin_key(b)
	if ka.kind == .None || ka.kind != kb.kind {
		return false
	}
	#partial switch ka.kind {
	case .Node, .Fact:
		return ka.doc == kb.doc && ka.idx == kb.idx
	case .Overlay:
		return ka.ov == kb.ov && ka.handle == kb.handle
	}
	return false
}

@(private = "file")
take_step :: proc(h: ^Heap, steps: ^Step_Budget) -> Status {
	if steps == nil {
		return .Ok
	}
	switch step_budget_take(steps) {
	case .Ok:
		return .Ok
	case .Stopped, .Exceeded:
		_ = fail(h, .Budget, .Equal)
		h.err.budget = .Steps
		return .Error
	}
	return .Ok
}

// Materializes overlay `v` into a private owned document root (including facts/attributes) for full equality.
@(private = "file", require_results)
overlay_to_doc_root :: proc(h: ^Heap, v: Value) -> (root: Value, status: Status) {
	ob, eh, _, ok := resolve_overlay(v)
	if !ok || ob == nil || ob.ov == nil {
		return NULL, fail(h, .Types, .Equal, v)
	}
	if ob.ov.base != nil && ob.ov.base.partial != nil {
		h.tainted = true
		return NULL, .Error
	}
	doc, merr := edit.materialize_subtree(ob.ov, eh, tape.NO_NODE, {
		flags = {.Attributes, .Include_Root_Comments, .Include_Root_Foot},
	}, heap_allocator(h))
	if merr != nil {
		return NULL, overlay_fail_edit(h, merr)
	}
	b, bs := alloc_block(h, size_of(Doc_Block))
	if bs != .Ok {
		tape.destroy_document(&doc)
		return NULL, bs
	}
	db := (^Doc_Block)(b)
	init_doc_block(h, db, doc, true)
	return Value{p = db, n = u32(tape.ROOT), kind = .Node, held = true}, .Ok
}

@(private = "file")
Same_Side :: struct {
	v:         Value,
	doc:       ^Doc_Block,
	at:        tape.Node_Index,
	has_doc:   bool,
	from_node: bool,
}

@(private = "file")
same_side_of :: proc (v: Value) -> Same_Side {
	if v.kind != .Overlay {
		if d, at, ok := value_doc_origin(v, allow_synthetic = true); ok && uint(at) < uint(len(d.doc.nodes)) {
			return {v = v, doc = d, at = at, has_doc = true, from_node = v.kind == .Node}
		}
	}
	return {v = v}
}

@(private = "file")
same_side_type :: proc (s: Same_Side) -> Type {
	if s.from_node {
		return TAPE_NODE_TYPE[s.doc.doc.nodes[s.at].kind]
	}
	return type_of(s.v)
}

@(private = "file")
fact_comment_body :: proc (doc: ^tape.Document, f: tape.Fact) -> []u8 {
	body := tape.fact_body(doc, f)
	// Ignore delimiter/layout padding around a comment's semantic text, in both source and
	// materialized documents (whose facts carry no delimiter spelling).
	for len(body) > 0 && (body[0] == ' ' || body[0] == '\t') {
		body = body[1:]
	}
	for len(body) > 0 && (body[len(body) - 1] == ' ' || body[len(body) - 1] == '\t') {
		body = body[:len(body) - 1]
	}
	return body
}

@(private = "file")
PRIMITIVES_MAX_DEPTH :: 512

@(private = "file")
primitives_depth_limit :: #force_inline proc "contextless" (h: ^Heap) -> int {
	return min(depth_limit(h), PRIMITIVES_MAX_DEPTH)
}

@(private = "file")
next_fact_of_kind :: #force_inline proc "contextless" (facts: []tape.Fact, idx: ^int, kind: tape.Fact_Kind) -> (tape.Fact, bool) {
	for idx^ < len(facts) {
		f := facts[idx^]
		idx^ += 1
		if f.kind == kind {
			return f, true
		}
	}
	return {}, false
}

@(private = "file")
doc_node_has_facts :: proc (doc: ^tape.Document, at: tape.Node_Index) -> bool {
	if len(tape.facts_of(doc, at)) > 0 {
		return true
	}
	return tape.spelled_facts(doc, at) != {}
}

@(private = "file", require_results)
same_token_text :: proc (
	h: ^Heap,
	da: ^tape.Document,
	ta: tape.Token,
	db: ^tape.Document,
	tb: tape.Token,
) -> (bool, Status) {
	alloc := heap_allocator(h)
	bufa, bufb: [256]u8
	sa, owna, sta := tape.decode_text(da, ta, bufa[:], alloc)
	if sta == .Out_Of_Memory {
		return false, fail_memory(h)
	}
	defer if owna != nil { delete(owna, alloc) }
	sb, ownb, stb := tape.decode_text(db, tb, bufb[:], alloc)
	if stb == .Out_Of_Memory {
		return false, fail_memory(h)
	}
	defer if ownb != nil { delete(ownb, alloc) }
	if sta != .Ok || stb != .Ok {
		return false, .Ok
	}
	return sa == sb, .Ok
}

@(private = "file", require_results)
same_fact :: proc (
	h: ^Heap,
	da: ^Doc_Block,
	fa: tape.Fact,
	db: ^Doc_Block,
	fb: tape.Fact,
) -> (bool, Status) {
	#partial switch fa.kind {
	case .Attribute:
		ka, vva := tape.attribute(&da.doc, fa)
		kb, vvb := tape.attribute(&db.doc, fb)
		eq, st := same_token_text(h, &da.doc, ka, &db.doc, kb)
		if st != .Ok || !eq {
			return eq, st
		}
		return same_token_text(h, &da.doc, vva, &db.doc, vvb)
	case .Comment, .Comment_Inline, .Comment_Foot:
		ba := fact_comment_body(&da.doc, fa)
		bb := fact_comment_body(&db.doc, fb)
		return string(ba) == string(bb), .Ok
	case .Tag_Number:
		na, oka := tape.fact_number(&da.doc, fa)
		nb, okb := tape.fact_number(&db.doc, fb)
		if oka != okb {
			return false, .Ok
		}
		if !oka {
			return string(tape.fact_body(&da.doc, fa)) == string(tape.fact_body(&db.doc, fb)), .Ok
		}
		if na.kind == .Wide || nb.kind == .Wide {
			return na.kind == nb.kind && string(tape.fact_body(&da.doc, fa)) == string(tape.fact_body(&db.doc, fb)), .Ok
		}
		return compare_spell_numbers(na, nb) == 0, .Ok
	case .Namespace:
		return fa.spelling == fb.spelling, .Ok
	case:
		ba := tape.fact_body(&da.doc, fa)
		bb := tape.fact_body(&db.doc, fb)
		return string(ba) == string(bb), .Ok
	}
}

@(private = "file", require_results)
same_doc_facts_equal :: proc (
	h: ^Heap,
	da: ^Doc_Block,
	ata: tape.Node_Index,
	db: ^Doc_Block,
	atb: tape.Node_Index,
	steps: ^Step_Budget,
) -> (bool, Status) {
	fa := tape.facts_of(&da.doc, ata)
	fb := tape.facts_of(&db.doc, atb)
	sa := tape.spelled_facts(&da.doc, ata)
	sb := tape.spelled_facts(&db.doc, atb)
	if len(fa) == 0 && len(fb) == 0 && sa == {} && sb == {} {
		return true, .Ok
	}
	ea, eb: tape.Facts
	for f in fa { ea += {f.kind} }
	for f in fb { eb += {f.kind} }
	kinds_a, kinds_b := ea | sa, eb | sb
	if kinds_a != kinds_b {
		return false, .Ok
	}
	for k in kinds_a {
		if k == .Style {
			if take_step(h, steps) != .Ok { return false, .Error }
			if tape.style(&da.doc, ata) != tape.style(&db.doc, atb) {
				return false, .Ok
			}
			continue
		}
		if k == .Template_Syntax {
			if take_step(h, steps) != .Ok { return false, .Error }
			if tape.template_syntax(&da.doc, ata) != tape.template_syntax(&db.doc, atb) {
				return false, .Ok
			}
			continue
		}
		if k == .Tag && (k not_in ea || k not_in eb) {
			if take_step(h, steps) != .Ok { return false, .Error }
			if k not_in ea && k not_in eb {
				if tape.date_kind(&da.doc, ata) != tape.date_kind(&db.doc, atb) {
					return false, .Ok
				}
				continue
			}
			exp_doc := &da.doc if k in ea else &db.doc
			exp_facts := fa if k in ea else fb
			sp_doc := &db.doc if k in ea else &da.doc
			sp_at := atb if k in ea else ata
			idx := 0
			f, _ := next_fact_of_kind(exp_facts, &idx, .Tag)
			if _, more := next_fact_of_kind(exp_facts, &idx, .Tag); more {
				return false, .Ok
			}
			dk := tape.date_kind(sp_doc, sp_at)
			if dk == .None || string(tape.fact_body(exp_doc, f)) != tape.DATE_NAMES[dk] {
				return false, .Ok
			}
			continue
		}
		ia, ib := 0, 0
		for {
			xa, ha := next_fact_of_kind(fa, &ia, k)
			xb, hb := next_fact_of_kind(fb, &ib, k)
			if ha != hb {
				return false, .Ok
			}
			if !ha {
				break
			}
			if take_step(h, steps) != .Ok {
				return false, .Error
			}
			eq, st := same_fact(h, da, xa, db, xb)
			if st != .Ok || !eq {
				return eq, st
			}
		}
	}
	return true, .Ok
}

@(private = "file")
Child_Mode :: enum u8 { Built, Doc }

@(private = "file")
Child_Iter :: struct {
	mode:   Child_Mode,
	is_obj: bool,
	h:      ^Heap,
	arr:    []Value,
	ents:   []Entry,
	i:      int,
	d:      ^Doc_Block,
	c:      tape.Children,
	opened: bool,
}

@(private = "file", require_results)
open_child_iter :: proc (h: ^Heap, s: Same_Side, is_obj: bool) -> (it: Child_Iter, status: Status) {
	it = {h = h, is_obj = is_obj}
	if s.from_node {
		c, p, err := tape.children(reader(s.doc), s.at, heap_allocator(h), .Group)
		if err != nil {
			return {}, fail_memory(h)
		}
		if p == .Not_Loaded {
			h.tainted = true
			return {}, .Error
		}
		if p != .Found {
			return {}, .Ok
		}
		it.mode, it.d, it.c, it.opened = .Doc, s.doc, c, true
		return it, .Ok
	}
	it.mode = .Built
	if is_obj {
		it.ents = entries_of(s.v)
	} else {
		it.arr = items_of(s.v)
	}
	return it, .Ok
}

@(private = "file")
close_child_iter :: proc (it: ^Child_Iter) {
	if it.opened {
		tape.destroy_children(&it.c)
		it.opened = false
	}
}

@(private = "file", require_results)
next_child_iter :: proc (h: ^Heap, it: ^Child_Iter) -> (key_text: string, key_hold: Value, child: Same_Side, more: bool, status: Status) {
	if it.mode == .Built {
		if it.is_obj {
			if it.i >= len(it.ents) {
				return "", ABSENT, {}, false, .Ok
			}
			e := it.ents[it.i]
			it.i += 1
			return text_of(e.key), ABSENT, same_side_of(retain(e.value)), true, .Ok
		}
		if it.i >= len(it.arr) {
			return "", ABSENT, {}, false, .Ok
		}
		x := it.arr[it.i]
		it.i += 1
		return "", ABSENT, same_side_of(retain(x)), true, .Ok
	}
	kn, vn, p := tape.next_child(reader(it.d), &it.c, .Group)
	if p == .Not_Loaded {
		h.tainted = true
		return "", ABSENT, {}, false, .Error
	}
	if p != .Found {
		return "", ABSENT, {}, false, .Ok
	}
	if it.is_obj {
		if kn != tape.NO_NODE {
			kt := it.d.doc.nodes[kn]
			if (kt.kind == .String || kt.kind == .Plain) && !tape.text_decodes(kt) {
				key_text = string(tape.span_bytes(&it.d.doc, kt.lo, kt.n))
			} else {
				key_hold, status = key_value(h, it.d, kn)
				if status != .Ok {
					return "", ABSENT, {}, false, status
				}
				key_text = text_of(key_hold)
			}
		} else if it.c.keys_n != 0 {
			ct := tape.cell_key(reader(it.d), it.c)
			if (ct.kind == .String || ct.kind == .Plain) && !tape.text_decodes(ct) {
				key_text = string(tape.span_bytes(&it.d.doc, ct.lo, ct.n))
			} else {
				key_hold, status = token_text_value(h, it.d, ct)
				if status != .Ok {
					return "", ABSENT, {}, false, status
				}
				key_text = text_of(key_hold)
			}
		}
	}
	return key_text, key_hold, Same_Side{doc = it.d, at = vn, has_doc = true, from_node = true}, true, .Ok
}

@(private = "file")
same_number_text_is_float :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	i := 1 if (s[0] == '+' || s[0] == '-') else 0
	if i + 1 < len(s) && s[i] == '0' {
		switch s[i + 1] {
		case 'x', 'X', 'o', 'O', 'b', 'B':
			return false
		}
	}
	for j in i ..< len(s) {
		switch s[j] {
		case '.', 'e', 'E', 'i', 'I', 'n', 'N':
			return true
		}
	}
	return false
}

@(private = "file")
same_number_is_float :: proc(v: Value) -> bool {
	#partial switch v.kind {
	case .Int, .Big:
		return false
	case .Double:
		return true
	case .Node:
		d := (^Doc_Block)(v.p)
		at := tape.Node_Index(v.n)
		if d == nil || uint(at) >= uint(len(d.doc.nodes)) {
			return false
		}
		if d.doc.format != nil && .Binary in d.doc.format.caps {
			n, _ := tape.node_number(&d.doc, at)
			return n.kind == .Float
		}
		if form, ok := tape.number_form(&d.doc, at); ok && (form.point || form.frac_digits > 0 || form.exponent) {
			return true
		}
		if n, nok := tape.node_number(&d.doc, at); nok && n.kind == .Float {
			return true
		}
		return false
	case .Overlay:
		ob := (^Overlay_Block)(v.p)
		if ob == nil || ob.ov == nil {
			return false
		}
		n, nok := edit.get_node_by_idx(ob.ov, v.n)
		if !nok {
			return false
		}
		if n.state == .Replaced {
			#partial switch n.val.kind {
			case .Int, .Uint:  return false
			case .Float:       return true
			case .Number_Text: return same_number_text_is_float(n.val.text)
			}
			return false
		}
		if n.base != tape.NO_NODE && ob.doc_block != nil {
			return same_number_is_float(Value{p = ob.doc_block, n = u32(n.base), kind = .Node})
		}
	}
	return false
}

@(private = "file")
same_raw_number_span :: proc(v: Value) -> (string, bool) {
	if v.kind == .Node {
		d := (^Doc_Block)(v.p)
		at := tape.Node_Index(v.n)
		if d == nil || uint(at) >= uint(len(d.doc.nodes)) || len(d.doc.src) == 0 || .Held in d.doc.flags {
			return "", false
		}
		if d.doc.format != nil && .Binary in d.doc.format.caps {
			return "", false
		}
		t := d.doc.nodes[at]
		if t.kind != .Number || t.n == 0 || t.lo > u64(len(d.doc.src)) || u64(t.n) > u64(len(d.doc.src)) - t.lo {
			return "", false
		}
		return string(d.doc.src[t.lo:t.lo + u64(t.n)]), true
	}
	if v.kind == .Overlay {
		ob := (^Overlay_Block)(v.p)
		if ob == nil || ob.ov == nil {
			return "", false
		}
		n, nok := edit.get_node_by_idx(ob.ov, v.n)
		if !nok {
			return "", false
		}
		if n.state == .Replaced {
			if n.val.kind == .Number_Text && len(n.val.text) > 0 {
				return n.val.text, true
			}
			return "", false
		}
		if n.base != tape.NO_NODE && ob.doc_block != nil {
			return same_raw_number_span(Value{p = ob.doc_block, n = u32(n.base), kind = .Node})
		}
	}
	return "", false
}

@(private = "file", require_results)
same_side_semantic :: proc (h: ^Heap, a, b: Same_Side, steps: ^Step_Budget, depth: int) -> (bool, Status) {
	ta, tb := same_side_type(a), same_side_type(b)
	if ta != tb {
		return false, .Ok
	}
	#partial switch ta {
	case .Absent, .Null, .False, .True:
		return true, .Ok
	case .Number:
		va: Value = a.v
		if a.from_node {
			va = Value{p = a.doc, n = u32(a.at), kind = .Node}
		}
		vb: Value = b.v
		if b.from_node {
			vb = Value{p = b.doc, n = u32(b.at), kind = .Node}
		}
		if same_number_is_float(va) != same_number_is_float(vb) {
			return false, .Ok
		}
		if ra, oka := same_raw_number_span(va); oka {
			if rb, okb := same_raw_number_span(vb); okb && ra != rb {
				return false, .Ok
			}
		}
		eq := numbers_equal(h, va, vb)
		if h.err.kind == .Memory {
			return false, .Error
		}
		return eq, .Ok
	case .String, .Bytes:
		xv, xs := func_semantic_scalar(h, a)
		if xs != .Ok {
			return false, xs
		}
		defer if a.from_node { release(h, xv) }
		yv, ys := func_semantic_scalar(h, b)
		if ys != .Ok {
			return false, ys
		}
		defer if b.from_node { release(h, yv) }
		if ta == .String {
			return text_of(xv) == text_of(yv), .Ok
		}
		xb, yb := bytes_of(xv), bytes_of(yv)
		if len(xb) != len(yb) {
			return false, .Ok
		}
		return len(xb) == 0 || runtime.memory_compare(raw_data(xb), raw_data(yb), len(xb)) == 0, .Ok
	case .Array, .Object:
		is_obj := ta == .Object
		ai, ast := open_child_iter(h, a, is_obj)
		if ast != .Ok {
			return false, ast
		}
		defer close_child_iter(&ai)
		bi, bst := open_child_iter(h, b, is_obj)
		if bst != .Ok {
			return false, bst
		}
		defer close_child_iter(&bi)
		for {
			ak, ak_hold, ach, amore, as := next_child_iter(h, &ai)
			if as != .Ok {
				if ak_hold.kind != .Absent { release(h, ak_hold) }
				return false, as
			}
			bk, bk_hold, bch, bmore, bs := next_child_iter(h, &bi)
			if bs != .Ok {
				if ak_hold.kind != .Absent { release(h, ak_hold) }
				if bk_hold.kind != .Absent { release(h, bk_hold) }
				if amore && !ach.from_node { release(h, ach.v) }
				return false, bs
			}
			if !amore || !bmore {
				if ak_hold.kind != .Absent { release(h, ak_hold) }
				if bk_hold.kind != .Absent { release(h, bk_hold) }
				if !ach.from_node { release(h, ach.v) }
				if !bch.from_node { release(h, bch.v) }
				return amore == bmore, .Ok
			}
			if is_obj {
				keq := ak == bk
				if ak_hold.kind != .Absent { release(h, ak_hold) }
				if bk_hold.kind != .Absent { release(h, bk_hold) }
				if !keq {
					if !ach.from_node { release(h, ach.v) }
					if !bch.from_node { release(h, bch.v) }
					return false, .Ok
				}
			} else {
				if ak_hold.kind != .Absent { release(h, ak_hold) }
				if bk_hold.kind != .Absent { release(h, bk_hold) }
			}
			eq, st := same_side(h, ach, bch, steps, depth + 1)
			if !ach.from_node { release(h, ach.v) }
			if !bch.from_node { release(h, bch.v) }
			if st != .Ok || !eq {
				return eq, st
			}
		}
	}
	return false, .Ok
}

// Scalar semantic view for a String/Bytes side; node sides are materialized so escapes decode.
@(private = "file", require_results)
func_semantic_scalar :: proc (h: ^Heap, s: Same_Side) -> (Value, Status) {
	if s.from_node {
		return node_value(h, s.doc, s.at)
	}
	return s.v, .Ok
}

@(private = "file", require_results)
same_side :: proc (h: ^Heap, a, b: Same_Side, steps: ^Step_Budget, depth: int) -> (bool, Status) {
	if depth > primitives_depth_limit(h) {
		return false, fail(h, .Depth, .Equal)
	}
	if take_step(h, steps) != .Ok {
		return false, .Error
	}
	hold_a, hold_b: Value
	defer if hold_a.kind != .Absent { release(h, hold_a) }
	defer if hold_b.kind != .Absent { release(h, hold_b) }
	sa, sb := a, b
	if !sa.from_node && sa.v.kind == .Overlay {
		root, st := overlay_to_doc_root(h, sa.v)
		if st != .Ok {
			return false, st
		}
		hold_a = root
		sa = Same_Side{v = root, doc = (^Doc_Block)(root.p), at = tape.ROOT, has_doc = true, from_node = true}
	}
	if !sb.from_node && sb.v.kind == .Overlay {
		root, st := overlay_to_doc_root(h, sb.v)
		if st != .Ok {
			return false, st
		}
		hold_b = root
		sb = Same_Side{v = root, doc = (^Doc_Block)(root.p), at = tape.ROOT, has_doc = true, from_node = true}
	}
	if sa.has_doc || sb.has_doc {
		if (sa.has_doc && sa.doc.doc.partial != nil && !sa.doc.doc.partial.facts) ||
		   (sb.has_doc && sb.doc.doc.partial != nil && !sb.doc.doc.partial.facts) {
			h.tainted = true
			return false, .Error
		}
		if sa.has_doc && sb.has_doc {
			eq, st := same_doc_facts_equal(h, sa.doc, sa.at, sb.doc, sb.at, steps)
			if st != .Ok || !eq {
				return eq, st
			}
		} else if sa.has_doc {
			if doc_node_has_facts(&sa.doc.doc, sa.at) {
				return false, .Ok
			}
		} else if doc_node_has_facts(&sb.doc.doc, sb.at) {
			return false, .Ok
		}
	}
	return same_side_semantic(h, sa, sb, steps, depth)
}

// Full document equality: semantic value plus attached facts/attributes, member order, duplicate
// members, content order, and fact order, ignoring source spans and layout trivia. Debits `steps`
// (when non-nil) and bounds recursion depth by `depth_limit(h)` (when non-nil).
@(require_results)
values_same :: proc (h: ^Heap, a, b: Value, steps: ^Step_Budget = nil) -> (bool, Status) {
	if h == nil {
		return false, .Error
	}
	return same_side(h, same_side_of(a), same_side_of(b), steps, 0)
}

// ---------------------------------------------------------------------------
// query.Value -> rules.Value -> schema check
// ---------------------------------------------------------------------------

@(private = "file")
Conv_Free :: struct {
	p: rawptr,
	n: int,
}

@(private = "file")
Conv_State :: struct {
	h:     ^Heap,
	frees: ^[dynamic]Conv_Free,
	held:  ^[dynamic]Value,
}

@(private = "file", require_results)
conv_make :: proc (cs: ^Conv_State, $T: typeid/[]$E, n: int) -> ([]E, Status) {
	if n <= 0 {
		return nil, .Ok
	}
	alloc := heap_allocator(cs.h)
	out, err := make([]E, n, alloc)
	if err != nil {
		return nil, fail_memory(cs.h)
	}
	if _, aerr := append(cs.frees, Conv_Free{p = rawptr(raw_data(out)), n = n * size_of(E)}); aerr != nil {
		delete(out, alloc)
		return nil, fail_memory(cs.h)
	}
	return out, .Ok
}

@(private = "file", require_results)
conv_query_value :: proc (cs: ^Conv_State, v: Value, depth: int, steps: ^Step_Budget = nil) -> (rules.Value, Status) {
	h := cs.h
	if depth > primitives_depth_limit(h) {
		return rules.Value(rules.Null{}), fail(h, .Depth, .Equal)
	}
	if st := take_step(h, steps); st != .Ok {
		return rules.Value(rules.Null{}), st
	}
	#partial switch v.kind {
	case .Node:
		d := (^Doc_Block)(v.p)
		if d == nil {
			return rules.Value(rules.Null{}), .Ok
		}
		if d.doc.partial != nil {
			h.tainted = true
			return rules.Value(rules.Null{}), .Error
		}
		return rules.Value(rules.Node_Ref{doc = &d.doc, node = tape.Node_Index(v.n)}), .Ok
	case .Int:
		return rules.Value(v.i), .Ok
	case .Double:
		return rules.Value(v.f), .Ok
	case .Big:
		s, err := big.int_itoa_string(&(^Big_Block)(v.p).value, 10, false, heap_allocator(h))
		if err != nil {
			return rules.Value(rules.Null{}), fail_memory(h)
		}
		if len(s) > 0 {
			if _, aerr := append(cs.frees, Conv_Free{p = rawptr(raw_data(s)), n = len(s)}); aerr != nil {
				delete(s, heap_allocator(h))
				return rules.Value(rules.Null{}), fail_memory(h)
			}
		}
		return rules.Value(rules.Number_Text{text = s}), .Ok
	case .String:
		return rules.Value(text_of(v)), .Ok
	case .Bytes:
		return rules.Value(rules.Bytes(bytes_of(v))), .Ok
	}
	#partial switch type_of(v) {
	case .Absent, .Null:
		return rules.Value(rules.Null{}), .Ok
	case .False:
		return rules.Value(false), .Ok
	case .True:
		return rules.Value(true), .Ok
	case .Number:
		n, st := number_of(h, v)
		if st != .Ok {
			return rules.Value(rules.Null{}), st
		}
		defer release(h, n)
		return conv_query_value(cs, n, depth, steps)
	case .String, .Bytes:
		// `.Overlay` scalar: delegate base `.Node` refs directly to `Node_Ref` so escapes and `!!binary` decode.
		u := overlay_unwrap_scalar(v)
		if u.kind == .Node && u.p != nil {
			d := (^Doc_Block)(u.p)
			if d.doc.partial != nil {
				h.tainted = true
				return rules.Value(rules.Null{}), .Error
			}
			return rules.Value(rules.Node_Ref{doc = &d.doc, node = tape.Node_Index(u.n)}), .Ok
		}
		if u.kind == .Bytes || type_of(v) == .Bytes {
			return rules.Value(rules.Bytes(bytes_of(u))), .Ok
		}
		return rules.Value(text_of(u)), .Ok
	}
	// Containers: materialize `.Overlay` once (kept alive in `cs.held`) then walk built entries/items directly.
	cur := v
	if cur.kind == .Overlay {
		built, bst := overlay_built(h, cur)
		if bst != .Ok {
			return rules.Value(rules.Null{}), bst
		}
		if _, aerr := append(cs.held, built); aerr != nil {
			release(h, built)
			return rules.Value(rules.Null{}), fail_memory(h)
		}
		cur = built
	}
	if cur.kind == .Object {
		entries := entries_of(cur)
		members, ms := conv_make(cs, []rules.Member_Value, len(entries))
		if ms != .Ok {
			return rules.Value(rules.Null{}), ms
		}
		for e, i in entries {
			xv, xst := conv_query_value(cs, e.value, depth + 1, steps)
			if xst != .Ok {
				return rules.Value(rules.Null{}), xst
			}
			members[i] = {key = text_of(e.key), value = xv}
		}
		return rules.Value(members), .Ok
	}
	if cur.kind != .Array {
		return rules.Value(rules.Null{}), .Ok
	}
	items := items_of(cur)
	vals, vs := conv_make(cs, []rules.Value, len(items))
	if vs != .Ok {
		return rules.Value(rules.Null{}), vs
	}
	for x, i in items {
		xv, xst := conv_query_value(cs, x, depth + 1, steps)
		if xst != .Ok {
			return rules.Value(rules.Null{}), xst
		}
		vals[i] = xv
	}
	return rules.Value(vals), .Ok
}

// Validates query value `v` against a compiled schema plan. Document `.Node` views pass through
// directly as `rules.Node_Ref`; other values are converted into `rules.Value` trees allocated on
// `heap_allocator(h)` and freed before returning.
@(require_results)
check_query_value :: proc (
	h: ^Heap,
	v: Value,
	plan: ^schema_check.Plan,
	opts := schema_check.Options{},
	sink: ^schema_check.Sink = nil,
	steps: ^Step_Budget = nil,
) -> (schema_check.Result, Status) {
	if h == nil || plan == nil {
		return {}, .Error
	}
	alloc := heap_allocator(h)
	frees, ferr := make([dynamic]Conv_Free, 0, 8, alloc)
	if ferr != nil {
		return {}, fail_memory(h)
	}
	held, herr := make([dynamic]Value, 0, 4, alloc)
	if herr != nil {
		delete(frees)
		return {}, fail_memory(h)
	}
	defer {
		for hv in held {
			release(h, hv)
		}
		delete(held)
		for f in frees {
			if f.p != nil && f.n > 0 {
				delete(([^]u8)(f.p)[:f.n], alloc)
			}
		}
		delete(frees)
	}
	cs := Conv_State{h = h, frees = &frees, held = &held}
	rv, vst := conv_query_value(&cs, v, 0, steps)
	if vst != .Ok {
		return {}, vst
	}
	return schema_check.check_value(rv, plan, opts, sink, alloc), .Ok
}
