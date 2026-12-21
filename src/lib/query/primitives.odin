package query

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
	arr:    []Value,
	ents:   []Entry,
	i:      int,
	d:      ^Doc_Block,
	c:      tape.Children,
	opened: bool,
}

@(private = "file", require_results)
open_child_iter :: proc (h: ^Heap, s: Same_Side, is_obj: bool) -> (it: Child_Iter, status: Status) {
	it = {is_obj = is_obj}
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
token_key_text_or_hold :: proc(h: ^Heap, d: ^Doc_Block, tok: tape.Token, kn: tape.Node_Index, has_node: bool) -> (key_text: string, key_hold: Value, status: Status) {
	if (tok.kind == .String || tok.kind == .Plain) && !tape.text_decodes(tok) {
		return string(tape.span_bytes(&d.doc, tok.lo, tok.n)), ABSENT, .Ok
	}
	hold: Value
	hs: Status
	if has_node {
		hold, hs = key_value(h, d, kn)
	} else {
		hold, hs = token_text_value(h, d, tok)
	}
	if hs != .Ok {
		return "", ABSENT, hs
	}
	return text_of(hold), hold, .Ok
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
			key_text, key_hold, status = token_key_text_or_hold(h, it.d, it.d.doc.nodes[kn], kn, true)
			if status != .Ok {
				return "", ABSENT, {}, false, status
			}
		} else if it.c.keys_n != 0 {
			key_text, key_hold, status = token_key_text_or_hold(h, it.d, tape.cell_key(reader(it.d), it.c), tape.NO_NODE, false)
			if status != .Ok {
				return "", ABSENT, {}, false, status
			}
		}
	}
	return key_text, key_hold, Same_Side{doc = it.d, at = vn, has_doc = true, from_node = true}, true, .Ok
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
	return "", false
}

@(private = "file")
Same_Frame :: struct {
	ai, bi:         Child_Iter,
	is_obj:         bool,
	hold_a, hold_b: Value,
	own_a, own_b:   Value,
}

@(private = "file")
drop_same_frame :: proc(h: ^Heap, f: ^Same_Frame) {
	close_child_iter(&f.ai)
	close_child_iter(&f.bi)
	release(h, f.hold_a)
	release(h, f.hold_b)
	release(h, f.own_a)
	release(h, f.own_b)
	f^ = {}
}

// Resolves facts and compares scalars for `(a, b)`, pushing a `Same_Frame` if both are matching containers.
// Takes ownership of `own_a` (when `!a.from_node`) and `own_b` (when `!b.from_node`).
@(private = "file", require_results)
same_step_pair :: proc(
	h: ^Heap,
	stack: ^[dynamic]Same_Frame,
	a, b: Same_Side,
	own_a, own_b: Value,
	steps: ^Step_Budget,
	limit: int,
) -> (eq: bool, pushed: bool, status: Status) {
	hold_a, hold_b := ABSENT, ABSENT
	keep_frame := false
	defer if !keep_frame {
		release(h, hold_a)
		release(h, hold_b)
		release(h, own_a)
		release(h, own_b)
	}
	if len(stack) > limit {
		return false, false, fail(h, .Depth, .Equal)
	}
	if take_step(h, steps) != .Ok {
		return false, false, .Error
	}
	sa, sb := a, b
	if !sa.from_node && sa.v.kind == .Overlay {
		hold_a = overlay_to_doc_root(h, sa.v) or_return
		sa = Same_Side{v = hold_a, doc = (^Doc_Block)(hold_a.p), at = tape.ROOT, has_doc = true, from_node = true}
	}
	if !sb.from_node && sb.v.kind == .Overlay {
		hold_b = overlay_to_doc_root(h, sb.v) or_return
		sb = Same_Side{v = hold_b, doc = (^Doc_Block)(hold_b.p), at = tape.ROOT, has_doc = true, from_node = true}
	}
	if sa.has_doc || sb.has_doc {
		if (sa.has_doc && sa.doc.doc.partial != nil && !sa.doc.doc.partial.facts) ||
		   (sb.has_doc && sb.doc.doc.partial != nil && !sb.doc.doc.partial.facts) {
			h.tainted = true
			return false, false, .Error
		}
		if sa.has_doc && sb.has_doc {
			feq, fst := same_doc_facts_equal(h, sa.doc, sa.at, sb.doc, sb.at, steps)
			if fst != .Ok || !feq {
				return feq, false, fst
			}
		} else if sa.has_doc {
			if doc_node_has_facts(&sa.doc.doc, sa.at) {
				return false, false, .Ok
			}
		} else if doc_node_has_facts(&sb.doc.doc, sb.at) {
			return false, false, .Ok
		}
	}
	ta, tb := same_side_type(sa), same_side_type(sb)
	if ta != tb {
		return false, false, .Ok
	}
	#partial switch ta {
	case .Absent, .Null, .False, .True:
		return true, false, .Ok
	case .Number:
		va := Value{p = sa.doc, n = u32(sa.at), kind = .Node} if sa.from_node else sa.v
		vb := Value{p = sb.doc, n = u32(sb.at), kind = .Node} if sb.from_node else sb.v
		if same_number_is_float(va) != same_number_is_float(vb) {
			return false, false, .Ok
		}
		if ra, oka := same_raw_number_span(va); oka {
			if rb, okb := same_raw_number_span(vb); okb && ra != rb {
				return false, false, .Ok
			}
		}
		neq := numbers_equal(h, va, vb)
		if h.err.kind == .Memory {
			return false, false, .Error
		}
		return neq, false, .Ok
	case .String, .Bytes:
		xv := node_at(h, sa.doc, sa.at) or_return if sa.from_node else sa.v
		defer if sa.from_node { release(h, xv) }
		yv := node_at(h, sb.doc, sb.at) or_return if sb.from_node else sb.v
		defer if sb.from_node { release(h, yv) }
		if ta == .String {
			return text_of(xv) == text_of(yv), false, .Ok
		}
		return compare_bytes(bytes_of(xv), bytes_of(yv)) == 0, false, .Ok
	case .Array, .Object:
		is_obj := ta == .Object
		ai := open_child_iter(h, sa, is_obj) or_return
		bi, bst := open_child_iter(h, sb, is_obj)
		if bst != .Ok {
			close_child_iter(&ai)
			return false, false, bst
		}
		fr := Same_Frame{ai = ai, bi = bi, is_obj = is_obj, hold_a = hold_a, hold_b = hold_b, own_a = own_a, own_b = own_b}
		if _, aerr := append(stack, fr); aerr != nil {
			close_child_iter(&ai)
			close_child_iter(&bi)
			return false, false, fail_memory(h)
		}
		keep_frame = true
		return true, true, .Ok
	}
	return false, false, .Ok
}

// Full document equality: semantic value plus attached facts/attributes, member order, duplicate
// members, content order, and fact order, ignoring source spans and layout trivia. Debits `steps`
// (when non-nil) and bounds depth by `depth_limit(h)`.
// Note: distinguishes `int` vs `float` and raw source numeric spellings on text-spelled formats
// (`1.0` vs `1.00`), while binary/built floats have no raw span.
@(require_results)
values_same :: proc (h: ^Heap, a, b: Value, steps: ^Step_Budget = nil) -> (bool, Status) {
	if h == nil {
		return false, .Error
	}
	limit := depth_limit(h)
	stack := make([dynamic]Same_Frame, 0, 0, heap_allocator(h))
	defer {
		for &f in stack {
			drop_same_frame(h, &f)
		}
		delete(stack)
	}
	eq, pushed, st := same_step_pair(h, &stack, same_side_of(a), same_side_of(b), ABSENT, ABSENT, steps, limit)
	if st != .Ok || !eq || !pushed {
		return eq, st
	}
	for len(stack) > 0 {
		top := &stack[len(stack) - 1]
		ak, ak_hold, ach, amore, as := next_child_iter(h, &top.ai)
		if as != .Ok {
			release(h, ak_hold)
			return false, as
		}
		bk, bk_hold, bch, bmore, bs := next_child_iter(h, &top.bi)
		if bs != .Ok {
			release(h, ak_hold)
			release(h, bk_hold)
			if amore && !ach.from_node { release(h, ach.v) }
			return false, bs
		}
		if !amore || !bmore {
			release(h, ak_hold)
			release(h, bk_hold)
			if !ach.from_node { release(h, ach.v) }
			if !bch.from_node { release(h, bch.v) }
			if amore != bmore {
				return false, .Ok
			}
			drop_same_frame(h, top)
			pop(&stack)
			continue
		}
		keq := !top.is_obj || ak == bk
		release(h, ak_hold)
		release(h, bk_hold)
		own_a := ach.v if !ach.from_node else ABSENT
		own_b := bch.v if !bch.from_node else ABSENT
		if !keq {
			release(h, own_a)
			release(h, own_b)
			return false, .Ok
		}
		ceq, _, cst := same_step_pair(h, &stack, ach, bch, own_a, own_b, steps, limit)
		if cst != .Ok || !ceq {
			return ceq, cst
		}
	}
	return true, .Ok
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

@(private = "file")
Conv_Frame :: struct {
	entries: []Entry,
	items:   []Value,
	members: []rules.Member_Value,
	vals:    []rules.Value,
	idx:     int,
	is_obj:  bool,
}

@(private = "file", require_results)
conv_push_or_leaf :: proc(cs: ^Conv_State, stack: ^[dynamic]Conv_Frame, limit: int, v: Value, dst: ^rules.Value, steps: ^Step_Budget) -> Status {
	h := cs.h
	if len(stack) > limit {
		return fail(h, .Depth, .Equal)
	}
	take_step(h, steps) or_return
	scalar := v
	hold_num := ABSENT
	defer release(h, hold_num)
	if scalar.kind != .Node && scalar.kind != .Int && scalar.kind != .Double && scalar.kind != .Big && scalar.kind != .String && scalar.kind != .Bytes {
		if type_of(scalar) == .Number {
			hold_num = number_of(h, scalar) or_return
			scalar = hold_num
		}
	}
	#partial switch scalar.kind {
	case .Node:
		d := (^Doc_Block)(scalar.p)
		if d == nil {
			dst^ = rules.Value(rules.Null{})
			return .Ok
		}
		if d.doc.partial != nil {
			h.tainted = true
			return .Error
		}
		dst^ = rules.Value(rules.Node_Ref{doc = &d.doc, node = tape.Node_Index(scalar.n)})
		return .Ok
	case .Int:
		dst^ = rules.Value(scalar.i)
		return .Ok
	case .Double:
		dst^ = rules.Value(scalar.f)
		return .Ok
	case .Big:
		s, err := big.int_itoa_string(&(^Big_Block)(scalar.p).value, 10, false, heap_allocator(h))
		if err != nil {
			return fail_memory(h)
		}
		if len(s) > 0 {
			if _, aerr := append(cs.frees, Conv_Free{p = rawptr(raw_data(s)), n = len(s)}); aerr != nil {
				delete(s, heap_allocator(h))
				return fail_memory(h)
			}
		}
		dst^ = rules.Value(rules.Number_Text{text = s})
		return .Ok
	case .String:
		dst^ = rules.Value(text_of(scalar))
		return .Ok
	case .Bytes:
		dst^ = rules.Value(rules.Bytes(bytes_of(scalar)))
		return .Ok
	}
	#partial switch type_of(v) {
	case .Absent, .Null:
		dst^ = rules.Value(rules.Null{})
		return .Ok
	case .False:
		dst^ = rules.Value(false)
		return .Ok
	case .True:
		dst^ = rules.Value(true)
		return .Ok
	case .String, .Bytes:
		// `.Overlay` scalar: delegate base `.Node` refs directly to `Node_Ref` so escapes and `!!binary` decode.
		u := overlay_unwrap_scalar(v)
		if u.kind == .Node && u.p != nil {
			d := (^Doc_Block)(u.p)
			if d.doc.partial != nil {
				h.tainted = true
				return .Error
			}
			dst^ = rules.Value(rules.Node_Ref{doc = &d.doc, node = tape.Node_Index(u.n)})
			return .Ok
		}
		if u.kind == .Bytes || type_of(v) == .Bytes {
			dst^ = rules.Value(rules.Bytes(bytes_of(u)))
			return .Ok
		}
		dst^ = rules.Value(text_of(u))
		return .Ok
	}
	// Containers: materialize `.Overlay` once (kept alive in `cs.held`) then walk built entries/items directly.
	cur := v
	if cur.kind == .Overlay {
		if ob, _, _, ok := resolve_overlay(cur); ok && ob != nil && ob.ov != nil && ob.ov.base != nil && ob.ov.base.partial != nil {
			h.tainted = true
			return .Error
		}
		built_v := overlay_built(h, cur) or_return
		if _, aerr := append(cs.held, built_v); aerr != nil {
			release(h, built_v)
			return fail_memory(h)
		}
		cur = built_v
	}
	if cur.kind == .Object {
		entries := entries_of(cur)
		members := conv_make(cs, []rules.Member_Value, len(entries)) or_return
		dst^ = rules.Value(members)
		if len(entries) == 0 {
			return .Ok
		}
		if _, aerr := append(stack, Conv_Frame{entries = entries, members = members, is_obj = true}); aerr != nil {
			return fail_memory(h)
		}
		return .Ok
	}
	if cur.kind != .Array {
		dst^ = rules.Value(rules.Null{})
		return .Ok
	}
	items := items_of(cur)
	vals := conv_make(cs, []rules.Value, len(items)) or_return
	dst^ = rules.Value(vals)
	if len(items) == 0 {
		return .Ok
	}
	if _, aerr := append(stack, Conv_Frame{items = items, vals = vals, is_obj = false}); aerr != nil {
		return fail_memory(h)
	}
	return .Ok
}

@(private = "file", require_results)
conv_query_value :: proc(cs: ^Conv_State, v: Value, steps: ^Step_Budget = nil) -> (rv: rules.Value, status: Status) {
	limit := depth_limit(cs.h)
	stack := make([dynamic]Conv_Frame, 0, 0, heap_allocator(cs.h))
	defer delete(stack)
	root_rv: rules.Value
	conv_push_or_leaf(cs, &stack, limit, v, &root_rv, steps) or_return
	for len(stack) > 0 {
		top := &stack[len(stack) - 1]
		if top.is_obj {
			if top.idx >= len(top.entries) {
				pop(&stack)
				continue
			}
			i := top.idx
			e := top.entries[i]
			members := top.members
			top.idx = i + 1
			members[i].key = text_of(e.key)
			conv_push_or_leaf(cs, &stack, limit, e.value, &members[i].value, steps) or_return
		} else {
			if top.idx >= len(top.items) {
				pop(&stack)
				continue
			}
			i := top.idx
			x := top.items[i]
			vals := top.vals
			top.idx = i + 1
			conv_push_or_leaf(cs, &stack, limit, x, &vals[i], steps) or_return
		}
	}
	return root_rv, .Ok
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
	rv, vst := conv_query_value(&cs, v, steps)
	if vst != .Ok {
		return {}, vst
	}
	return schema_check.check_value(rv, plan, opts, sink, alloc), .Ok
}
