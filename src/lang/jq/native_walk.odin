package jq

import "base:intrinsics"
import "stury:lib/core/tape"
import "stury:lib/query"

// Native iterative implementations of prelude `walk(f)`, `paths`, and `paths(f)`.

@(private = "file")
ALL_QUERY_TYPES :: bit_set[query.Type]{.Absent, .Null, .False, .True, .Number, .String, .Bytes, .Array, .Object}

@(private = "file")
ret_sig :: #force_inline proc "contextless" (r: ^Regs, sig: Signal) -> bool {
	r.sig, r.mode = sig, .Ret
	return true
}

@(private = "file")
type_name_mask :: proc "contextless" (name: string) -> bit_set[query.Type] {
	switch name {
	case "null":    return {.Absent, .Null}
	case "boolean": return {.False, .True}
	case "number":  return {.Number}
	case "string":  return {.String}
	case "bytes":   return {.Bytes}
	case "array":   return {.Array}
	case "object":  return {.Object}
	}
	return {}
}

@(private = "file")
query_types_to_tape_kinds :: proc "contextless" (mask: bit_set[query.Type]) -> (out: bit_set[tape.Kind]) {
	if .Null in mask || .Absent in mask { out += {.Null} }
	if .False in mask                   { out += {.False} }
	if .True in mask                    { out += {.True} }
	if .Number in mask                  { out += {.Number} }
	if .Bytes in mask                   { out += {.Bytes} }
	if .String in mask                  { out += {.String, .Plain} }
	if .Array in mask                   { out += {.Array} }
	if .Object in mask                  { out += {.Object} }
	return
}

@(private = "file")
is_type_call :: proc "contextless" (n: ^Node) -> bool {
	return n != nil && n.kind == .Call && n.ref.kind == .None && n.builtin != nil && n.builtin.fn == v_type && len(n.args) == 0
}

// Pure side-effect-free type predicates (`type == "T"`, `type != "T"`, and boolean combinations).
@(private = "file")
type_eq_mask :: proc "contextless" (n: ^Node, depth := 0) -> (mask: bit_set[query.Type], ok: bool) {
	if n == nil || depth > 16 {
		return {}, false
	}
	#partial switch n.kind {
	case .Binary:
		if n.op != .Eq && n.op != .Ne {
			return {}, false
		}
		lit: ^Node
		if is_type_call(n.a) && n.b != nil && n.b.kind == .Literal {
			lit = n.b
		} else if is_type_call(n.b) && n.a != nil && n.a.kind == .Literal {
			lit = n.a
		} else {
			return {}, false
		}
		eq := type_name_mask(query.text_of(lit.value)) if query.type_of(lit.value) == .String else {}
		return (eq if n.op == .Eq else ALL_QUERY_TYPES - eq), true
	case .Or:
		ma, oka := type_eq_mask(n.a, depth + 1)
		if !oka { return {}, false }
		mb, okb := type_eq_mask(n.b, depth + 1)
		if !okb { return {}, false }
		return ma + mb, true
	case .And:
		ma, oka := type_eq_mask(n.a, depth + 1)
		if !oka { return {}, false }
		mb, okb := type_eq_mask(n.b, depth + 1)
		if !okb { return {}, false }
		return ma & mb, true
	case .Pipe:
		if n.b != nil && n.b.kind == .Call && n.b.ref.kind == .None && n.b.builtin != nil && n.b.builtin.fn == v_not && len(n.b.args) == 0 {
			ma, oka := type_eq_mask(n.a, depth + 1)
			if !oka { return {}, false }
			return ALL_QUERY_TYPES - ma, true
		}
	}
	return {}, false
}

// Types for which `n` is provably the identity `.` with zero side effects or errors.
@(private = "file")
walk_skip_mask :: proc "contextless" (n: ^Node, depth := 0) -> bit_set[query.Type] {
	if n == nil || n.kind == .Identity {
		return ALL_QUERY_TYPES
	}
	if depth <= 16 && n.kind == .If {
		if cm, ok := type_eq_mask(n.a); ok {
			then_skip := walk_skip_mask(n.b, depth + 1)
			else_skip := ALL_QUERY_TYPES if n.c == nil else walk_skip_mask(n.c, depth + 1)
			return (cm & then_skip) + ((ALL_QUERY_TYPES - cm) & else_skip)
		}
	}
	return {}
}

@(private = "file")
Walk_Rule :: struct {
	skip_mask:    bit_set[query.Type],
	active_kinds: bit_set[tape.Kind],
	body:         ^Node,
}

@(private = "file")
analyze_walk_rule :: proc "contextless" (f_node: ^Node) -> Walk_Rule {
	skip := walk_skip_mask(f_node)
	body := f_node
	if f_node != nil && f_node.kind == .If {
		if cm, ok := type_eq_mask(f_node.a); ok {
			if (f_node.c == nil || f_node.c.kind == .Identity) && (ALL_QUERY_TYPES - cm <= skip) {
				body = f_node.b
			} else if f_node.b != nil && f_node.b.kind == .Identity && (cm <= skip) && f_node.c != nil {
				body = f_node.c
			}
		}
	}
	return {skip_mask = skip, active_kinds = query_types_to_tape_kinds(ALL_QUERY_TYPES - skip), body = body}
}

@(private = "file")
can_walk_doc_fast :: #force_inline proc "contextless" (d: ^query.Doc_Block) -> bool {
	return d.doc.partial == nil && d.doc.ext == nil && (d.doc.format == nil || (d.doc.format.dups != .Group && .Binary not_in d.doc.format.caps))
}

@(private = "file")
fast_node_key :: #force_inline proc(h: ^query.Heap, d: ^query.Doc_Block, at: tape.Node_Index) -> (query.Value, query.Status) #no_bounds_check {
	kt := d.doc.nodes[at]
	if intrinsics.expect(kt.role == .Key && u8(kt.kind) - u8(tape.Kind.String) <= 1 && kt.n > 0 && kt.spelling & tape.SPELLING_DECODE == 0, true) {
		d.rc += 1
		return {p = d, n = u32(at), kind = .Node, held = true}, .Ok
	}
	return query.key_value(h, d, at)
}

// Monotonic O(N) pre-order scanner: true iff `[at ..< end)` has zero value tokens in `active`.
@(private = "file")
node_subtree_skippable :: #force_inline proc "contextless" (
	d: ^query.Doc_Block,
	at, end: tape.Node_Index,
	active: bit_set[tape.Kind],
	scan_doc: ^query.Doc_Block,
	scan_at: ^tape.Node_Index,
	scan_end: tape.Node_Index,
) -> bool #no_bounds_check {
	if scan_doc != d {
		return false
	}
	pos := max(scan_at^, at)
	nodes := raw_data(d.doc.nodes)
	for pos < scan_end {
		tok := nodes[pos]
		if tok.role == .Value && tok.kind in active {
			break
		}
		pos += 1
	}
	scan_at^ = pos
	return pos >= end
}

@(private = "file")
node_object_is_once :: #force_inline proc(h: ^query.Heap, d: ^query.Doc_Block, at: tape.Node_Index) -> (once: bool, status: query.Status) #no_bounds_check {
	node := d.doc.nodes[at]
	idx := &d.index if (d.index.examined != nil || int(node.spelling & tape.MAX_CHILDREN) > 16) else nil
	c, p, err := tape.children(tape.Reader{doc = &d.doc, index = idx}, at, h.allocator)
	if err != nil {
		return false, query.fail_memory(h)
	}
	ok := p == .Found && c.once && c.keys_n == 0
	tape.destroy_children(&c)
	return ok, .Ok
}

// ---- Native iterative `walk(f)`

@(private = "file")
Walk_Frame_Kind :: enum u8 { Node_Arr, Node_Obj, Cur_Arr, Cur_Obj }

@(private = "file")
Walk_Frame :: struct {
	kind:    Walk_Frame_Kind,
	dirty:   bool,
	src:     query.Value,
	out:     query.Value,
	d:       ^query.Doc_Block,
	start:   tape.Node_Index,
	cur_at:  tape.Node_Index,
	next_at: tape.Node_Index,
	end:     tape.Node_Index,
	cur:     query.Cursor,
	cur_key: query.Value,
}

@(private = "file")
drop_walk_frame :: proc(h: ^query.Heap, fr: ^Walk_Frame) {
	if fr.kind == .Cur_Arr || fr.kind == .Cur_Obj {
		query.cursor_close(&fr.cur)
		query.release(h, fr.cur_key)
	}
	query.release(h, fr.src)
	query.release(h, fr.out)
}

@(private = "file")
walk_ensure_dirty :: proc(h: ^query.Heap, fr: ^Walk_Frame) -> bool #no_bounds_check {
	if fr.dirty {
		return true
	}
	at := tape.Node_Index(fr.src.n)
	cap_hint := tape.child_count(&fr.d.doc, at, fr.d.doc.nodes[at])
	nodes := raw_data(fr.d.doc.nodes)
	out: query.Value
	s: query.Status
	if fr.kind == .Node_Arr {
		out, s = query.make_array(h, cap_hint)
		if s != .Ok { return false }
		for p := fr.start; p < fr.cur_at; {
			pt := nodes[p]
			v, vs := fast_node_at(h, fr.d, p)
			if vs != .Ok || query.append_owned(h, &out, v) != .Ok {
				query.release(h, out)
				return false
			}
			p += tape.Node_Index(pt.n) if pt.kind > .Plain else 1
		}
	} else {
		out, s = query.make_object(h, cap_hint)
		if s != .Ok { return false }
		for p := fr.start; p < fr.cur_at; {
			vt := nodes[p + 1]
			kv, ks := fast_node_key(h, fr.d, p)
			if ks != .Ok { query.release(h, out); return false }
			vv, vs := fast_node_at(h, fr.d, p + 1)
			if vs != .Ok { query.release(h, kv); query.release(h, out); return false }
			if query.object_put_fresh(h, &out, kv, vv) != .Ok { query.release(h, out); return false }
			p = (p + 1) + (tape.Node_Index(vt.n) if vt.kind > .Plain else 1)
		}
	}
	fr.out = out
	fr.dirty = true
	return true
}

// Records child result `(w_val, w_got, w_changed)` (taking `w_val`) into `fr` and advances `fr`.
@(private = "file")
walk_record_child :: #force_inline proc(h: ^query.Heap, fr: ^Walk_Frame, w_val: query.Value, w_got: Got, w_changed: bool) -> bool #no_bounds_check {
	if fr.kind == .Cur_Arr {
		return w_got != .Value || query.append_owned(h, &fr.out, w_val) == .Ok
	}
	if fr.kind == .Cur_Obj {
		k := fr.cur_key
		fr.cur_key = query.ABSENT
		if w_got == .Value {
			return query.object_put(h, &fr.out, k, w_val) == .Ok
		}
		query.release(h, k)
		return true
	}
	if w_got == .None {
		if !walk_ensure_dirty(h, fr) { return false }
	} else if w_changed || fr.dirty {
		if !walk_ensure_dirty(h, fr) {
			query.release(h, w_val)
			return false
		}
		if fr.kind == .Node_Arr {
			if query.append_owned(h, &fr.out, w_val) != .Ok { return false }
		} else {
			kv, ks := fast_node_key(h, fr.d, fr.cur_at)
			if ks != .Ok { query.release(h, w_val); return false }
			if query.object_put_fresh(h, &fr.out, kv, w_val) != .Ok { return false }
		}
	} else {
		query.release(h, w_val)
	}
	fr.cur_at = fr.next_at
	return true
}

@(private = "file")
walk_apply_rule :: #force_inline proc(
	m: ^Machine,
	rule: Walk_Rule,
	f_env: ^Env,
	v: query.Value,
	already_dirty: bool,
) -> (res: query.Value, got: Got, changed: bool) {
	if query.type_of(v) in rule.skip_mask {
		return v, .Value, already_dirty
	}
	inline_kind, inline_i := v.kind, v.i
	out, og := native_maybe_origin(m, rule.body, v, f_env)
	if m.h.tainted {
		if og == .Value { query.release(m.h, out) }
		return query.ABSENT, .None, false
	}
	if og != .Value {
		return out, og, true
	}
	if !already_dirty && inline_kind <= .Int && out.kind == inline_kind && (inline_kind <= .True || out.i == inline_i) {
		return out, .Value, false
	}
	return out, .Value, true
}

@(private = "file")
walk_push_cursor :: proc(
	h: ^query.Heap,
	stack: ^[dynamic]Walk_Frame,
	cur: query.Value,
	ct: query.Type,
	d: ^query.Doc_Block,
	end_idx: tape.Node_Index,
	unordered_depth: ^int,
) -> Signal {
	c, cs := query.cursor_open(h, cur)
	if cs != .Ok { return .Fail }
	if h.tainted { query.cursor_close(&c); return .Taint }
	out: query.Value
	os: query.Status
	if ct == .Array {
		out, os = query.make_array(h, 4)
	} else {
		out, os = query.make_object(h, 4)
	}
	if os != .Ok { query.cursor_close(&c); return .Fail }
	if _, aerr := append(stack, Walk_Frame{
		kind = .Cur_Arr if ct == .Array else .Cur_Obj,
		dirty = true, src = cur, out = out, d = d, end = end_idx, cur = c,
	}); aerr != nil {
		query.cursor_close(&c)
		query.release(h, out)
		_ = query.fail_memory(h)
		return .Fail
	}
	if ct == .Object { unordered_depth^ += 1 }
	return .Go
}

// Fast native iterative `walk(f)` when `walk` is prelude, `!r.track`, and `f` is `.Native`.
@(private)
eval_walk_fast :: proc(m: ^Machine, r: ^Regs, n: ^Node) -> bool #no_bounds_check {
	f_node, f_env := closure_target(n.args[0], r.env)
	if .Native not_in f_node.flags {
		return false
	}
	h := m.h
	rule := analyze_walk_rule(f_node)

	cur := r.input
	r.input = query.ABSENT
	query.release(h, r.path)
	r.path = query.ABSENT
	orig_env := r.env
	r.env = nil
	defer env_release(m, orig_env)

	scan_doc: ^query.Doc_Block
	scan_at, scan_end: tape.Node_Index
	unordered_depth := 0
	if m.steps < 0 && cur.kind == .Node {
		d := (^query.Doc_Block)(cur.p)
		if can_walk_doc_fast(d) {
			rt_idx := tape.Node_Index(cur.n)
			rt := d.doc.nodes[rt_idx]
			scan_doc, scan_at = d, rt_idx
			scan_end = rt_idx + (tape.Node_Index(rt.n) if rt.kind > .Plain else 1)
			if node_subtree_skippable(d, rt_idx, scan_end, rule.active_kinds, scan_doc, &scan_at, scan_end) {
				r.v, r.mode = cur, .Emit
				return true
			}
		}
	}

	stack := make([dynamic]Walk_Frame, 0, 16, h.allocator)
	defer {
		query.release(h, cur)
		for &fr in stack { drop_walk_frame(h, &fr) }
		delete(stack)
	}

	descend: for {
		if intrinsics.expect(m.steps >= 0, false) && !step_tick(m) { return ret_sig(r, .Halt) }

		ct := query.type_of(cur)
		pushed := false
		if ct == .Array || ct == .Object {
			if cur.kind == .Node {
				d := (^query.Doc_Block)(cur.p)
				at := tape.Node_Index(cur.n)
				node := d.doc.nodes[at]
				fast := can_walk_doc_fast(d)
				if fast && node.n > 1 {
					end := at + tape.Node_Index(node.n)
					once := node.kind == .Array
					if !once {
						os: query.Status
						once, os = node_object_is_once(h, d, at)
						if os != .Ok { return ret_sig(r, .Fail) }
					}
					if once {
						if _, aerr := append(&stack, Walk_Frame{
							kind = .Node_Arr if node.kind == .Array else .Node_Obj,
							src = cur, d = d, start = at + 1, cur_at = at + 1, end = end,
						}); aerr != nil {
							_ = query.fail_memory(h)
							return ret_sig(r, .Fail)
						}
						cur, pushed = query.ABSENT, true
					}
				}
				if !pushed && (!fast || node.n > 1) {
					end_idx := at + (tape.Node_Index(node.n) if node.kind > .Plain else 1)
					if psig := walk_push_cursor(h, &stack, cur, ct, d, end_idx, &unordered_depth); psig != .Go {
						return ret_sig(r, psig)
					}
					cur, pushed = query.ABSENT, true
				}
			} else if cur.kind == .Overlay || (cur.kind == .Array && len(query.items_of(cur)) > 0) || (cur.kind == .Object && len(query.entries_of(cur)) > 0) {
				if psig := walk_push_cursor(h, &stack, cur, ct, nil, 0, &unordered_depth); psig != .Go {
					return ret_sig(r, psig)
				}
				cur, pushed = query.ABSENT, true
			}
		}

		w_val: query.Value
		w_got: Got
		w_changed: bool
		if !pushed {
			v := cur
			cur = query.ABSENT
			w_val, w_got, w_changed = walk_apply_rule(m, rule, f_env, v, false)
			if h.tainted { return ret_sig(r, .Taint) }
			if w_got == .Failed { return ret_sig(r, .Fail) }
		}

		has_result := !pushed
		for {
			if len(stack) == 0 {
				if w_got == .Value { r.v, r.mode = w_val, .Emit; return true }
				return ret_sig(r, .Go)
			}
			fr := &stack[len(stack) - 1]
			if has_result {
				has_result = false
				if !walk_record_child(h, fr, w_val, w_got, w_changed) { return ret_sig(r, .Fail) }
			}

			next_child := query.ABSENT
			have_child := false
			if fr.kind == .Node_Arr || fr.kind == .Node_Obj {
				nodes := raw_data(fr.d.doc.nodes)
				is_obj := fr.kind == .Node_Obj
				for fr.cur_at < fr.end {
					if intrinsics.expect(m.steps >= 0, false) && !step_tick(m) { return ret_sig(r, .Halt) }
					val_at := fr.cur_at + 1 if is_obj else fr.cur_at
					vt := nodes[val_at]
					val_end := val_at + (tape.Node_Index(vt.n) if vt.kind > .Plain else 1)
					fr.next_at = val_end
					if vt.kind < .Array {
						if vt.kind not_in rule.active_kinds {
							if fr.dirty {
								vv, vs := fast_node_at(h, fr.d, val_at)
								if vs != .Ok || !walk_record_child(h, fr, vv, .Value, false) { return ret_sig(r, .Fail) }
							} else {
								fr.cur_at = val_end
							}
							continue
						}
						vv, vs := fast_node_at(h, fr.d, val_at)
						if vs != .Ok { return ret_sig(r, .Fail) }
						ov, og, ch := walk_apply_rule(m, rule, f_env, vv, false)
						if h.tainted { return ret_sig(r, .Taint) }
						if og == .Failed || !walk_record_child(h, fr, ov, og, ch) { return ret_sig(r, .Fail) }
						continue
					}
					if unordered_depth == 0 && node_subtree_skippable(fr.d, val_at, val_end, rule.active_kinds, scan_doc, &scan_at, scan_end) {
						if fr.dirty {
							fr.d.rc += 1
							if !walk_record_child(h, fr, query.Value{p = fr.d, n = u32(val_at), kind = .Node, held = true}, .Value, false) {
								return ret_sig(r, .Fail)
							}
						} else {
							fr.cur_at = val_end
						}
						continue
					}
					fr.d.rc += 1
					next_child, have_child = query.Value{p = fr.d, n = u32(val_at), kind = .Node, held = true}, true
					break
				}
			} else {
				if intrinsics.expect(m.steps >= 0, false) && !step_tick(m) { return ret_sig(r, .Halt) }
				k, v, more, ns := query.cursor_next(h, &fr.cur)
				if ns != .Ok || h.tainted {
					query.release(h, k)
					query.release(h, v)
					return ret_sig(r, .Taint if h.tainted else .Fail)
				}
				if more {
					if fr.kind == .Cur_Obj { fr.cur_key = k } else { query.release(h, k) }
					next_child, have_child = v, true
				}
			}

			if have_child {
				cur = next_child
				continue descend
			}

			done_val := fr.out if fr.dirty else fr.src
			done_dirty := fr.dirty
			if fr.dirty {
				fr.out = query.ABSENT
				query.release(h, fr.src)
			}
			fr.src = query.ABSENT
			if fr.kind == .Cur_Arr || fr.kind == .Cur_Obj {
				query.cursor_close(&fr.cur)
				if fr.kind == .Cur_Obj {
					unordered_depth -= 1
					if unordered_depth == 0 && scan_doc != nil && fr.d == scan_doc && fr.end > scan_at {
						scan_at = fr.end
					}
				}
			}
			pop(&stack)

			w_val, w_got, w_changed = walk_apply_rule(m, rule, f_env, done_val, done_dirty)
			if h.tainted { return ret_sig(r, .Taint) }
			if w_got == .Failed { return ret_sig(r, .Fail) }
			has_result = true
		}
	}
}

// ---- Native iterative `paths` and `paths(f)`

@(private = "file")
Paths_Filter_Kind :: enum u8 { All, Type_Mask, Native_Expr }

@(private = "file")
Paths_Filter :: struct {
	kind:      Paths_Filter_Kind,
	mask:      bit_set[query.Type],
	tape_mask: bit_set[tape.Kind],
	node:      ^Node,
	env:       ^Env,
}

@(private = "file")
analyze_paths_filter :: proc "contextless" (f_node: ^Node, f_env: ^Env) -> (pf: Paths_Filter, ok: bool) {
	if f_node == nil {
		return {kind = .All}, true
	}
	if .Native not_in f_node.flags {
		return {}, false
	}
	// Kind_Filter builtins (`scalars`, `arrays`, ...): output is `.`, so `select(f)` drops `null`/`false`.
	if f_node.kind == .Call && f_node.ref.kind == .None && f_node.builtin != nil && f_node.builtin.op == .Kind_Filter && len(f_node.args) == 0 {
		m := f_node.builtin.types - {.Absent, .Null, .False}
		return {kind = .Type_Mask, mask = m, tape_mask = query_types_to_tape_kinds(m)}, true
	}
	if cm, cok := type_eq_mask(f_node); cok {
		return {kind = .Type_Mask, mask = cm, tape_mask = query_types_to_tape_kinds(cm)}, true
	}
	return {kind = .Native_Expr, node = f_node, env = f_env}, true
}

@(private = "file")
paths_value_matches :: #force_inline proc(m: ^Machine, pf: Paths_Filter, v: query.Value) -> (matched: bool, sig: Signal) {
	switch pf.kind {
	case .All:       return true, .Go
	case .Type_Mask: return query.type_of(v) in pf.mask, .Go
	case .Native_Expr:
		res, rg := native_maybe_origin(m, pf.node, query.retain(v), pf.env)
		if m.h.tainted {
			if rg == .Value { query.release(m.h, res) }
			return false, .Taint
		}
		if rg != .Value { return false, .Fail if rg == .Failed else .Go }
		t := truthy(res)
		query.release(m.h, res)
		return t, .Go
	}
	return false, .Go
}

@(private = "file")
paths_node_matches :: #force_inline proc(m: ^Machine, pf: Paths_Filter, d: ^query.Doc_Block, at: tape.Node_Index, vt: tape.Token) -> (matched: bool, sig: Signal) {
	if pf.kind == .All { return true, .Go }
	if pf.kind == .Type_Mask { return vt.kind in pf.tape_mask, .Go }
	nv, ns := fast_node_at(m.h, d, at)
	if ns != .Ok { return false, .Fail }
	defer query.release(m.h, nv)
	return paths_value_matches(m, pf, nv)
}

@(private = "file")
paths_tally_hit :: #force_inline proc(m: ^Machine, sink: ^Frame, limit_frame: ^Count_Frame, tally_acc: ^int) -> (sig: Signal, stop: bool) {
	tally_acc^ += 1
	if limit_frame != nil {
		limit_frame.left -= 1
		if limit_frame.left <= 0 {
			add_tally_count(m, sink, tally_acc^)
			tally_acc^ = 0
			m.brk = limit_frame
			return .Break, true
		}
	}
	return .Go, false
}

@(private = "file")
paths_emit_current :: proc(m: ^Machine, sink: ^Frame, limit_frame: ^Count_Frame, path_keys: []query.Value) -> (sig: Signal, stop: bool) {
	h := m.h
	arr, as := query.make_array(h, len(path_keys))
	if as != .Ok { return .Fail, true }
	for pk in path_keys {
		if query.append_owned(h, &arr, query.retain(pk)) != .Ok {
			query.release(h, arr)
			return .Fail, true
		}
	}
	if sink == nil {
		if !m.out(m.out_data, arr, h) {
			m.brk = nil
			return .Break, true
		}
	} else if query.append_owned(h, &((^Collect_Frame)(sink)).arr, arr) != .Ok {
		return .Fail, true
	}
	if limit_frame != nil {
		limit_frame.left -= 1
		if limit_frame.left <= 0 {
			m.brk = limit_frame
			return .Break, true
		}
	}
	return .Go, false
}

@(private = "file")
Paths_Frame_Kind :: enum u8 { Node_Arr, Node_Obj, Cur_Arr, Cur_Obj }

@(private = "file")
Paths_Frame :: struct {
	kind:    Paths_Frame_Kind,
	src:     query.Value,
	idx:     int,
	d:       ^query.Doc_Block,
	next_at: tape.Node_Index,
	end:     tape.Node_Index,
	cur:     query.Cursor,
}

@(private = "file")
drop_paths_frame :: proc(h: ^query.Heap, fr: ^Paths_Frame) {
	if fr.kind == .Cur_Arr || fr.kind == .Cur_Obj {
		query.cursor_close(&fr.cur)
	}
	query.release(h, fr.src)
}

@(private = "file")
paths_push_cursor :: proc(h: ^query.Heap, stack: ^[dynamic]Paths_Frame, v: query.Value, ct: query.Type) -> (pushed: bool, sig: Signal) {
	c, cs := query.cursor_open(h, v)
	if cs != .Ok { query.release(h, v); return false, .Fail }
	if h.tainted { query.cursor_close(&c); query.release(h, v); return false, .Taint }
	if _, aerr := append(stack, Paths_Frame{kind = .Cur_Arr if ct == .Array else .Cur_Obj, src = v, cur = c}); aerr != nil {
		query.cursor_close(&c)
		query.release(h, v)
		_ = query.fail_memory(h)
		return false, .Fail
	}
	return true, .Go
}

@(private = "file")
paths_push_node_container :: proc(h: ^query.Heap, stack: ^[dynamic]Paths_Frame, d: ^query.Doc_Block, at: tape.Node_Index, owned_src := query.ABSENT) -> (pushed: bool, sig: Signal) #no_bounds_check {
	node := d.doc.nodes[at]
	if node.n <= 1 {
		query.release(h, owned_src)
		return false, .Go
	}
	end := at + tape.Node_Index(node.n)
	once := node.kind == .Array
	if !once {
		os: query.Status
		once, os = node_object_is_once(h, d, at)
		if os != .Ok { query.release(h, owned_src); return false, .Fail }
	}
	if once {
		if _, aerr := append(stack, Paths_Frame{
			kind = .Node_Arr if node.kind == .Array else .Node_Obj,
			src = owned_src, d = d, next_at = at + 1, end = end,
		}); aerr != nil {
			query.release(h, owned_src)
			_ = query.fail_memory(h)
			return false, .Fail
		}
		return true, .Go
	}
	v := owned_src
	if v.kind == .Absent {
		d.rc += 1
		v = {p = d, n = u32(at), kind = .Node, held = true}
	}
	return paths_push_cursor(h, stack, v, .Object)
}

@(private = "file")
paths_push_container :: proc(h: ^query.Heap, stack: ^[dynamic]Paths_Frame, v: query.Value) -> (pushed: bool, sig: Signal) #no_bounds_check {
	ct := query.type_of(v)
	if ct != .Array && ct != .Object {
		query.release(h, v)
		return false, .Go
	}
	if v.kind == .Node {
		d := (^query.Doc_Block)(v.p)
		if can_walk_doc_fast(d) {
			return paths_push_node_container(h, stack, d, tape.Node_Index(v.n), v)
		}
	}
	if (v.kind == .Array && len(query.items_of(v)) == 0) || (v.kind == .Object && len(query.entries_of(v)) == 0) {
		query.release(h, v)
		return false, .Go
	}
	return paths_push_cursor(h, stack, v, ct)
}

// Fast native iterative `paths` / `paths(f)` when `paths` is prelude, `!r.track`, and `r.k` is
// `nil`, `.Collect`, `.Tally`, or `.Limit` over one of those.
@(private)
eval_paths_fast :: proc(m: ^Machine, r: ^Regs, n: ^Node) -> bool #no_bounds_check {
	sink := r.k
	limit_frame: ^Count_Frame
	if sink != nil && sink.kind == .Limit {
		limit_frame = (^Count_Frame)(sink)
		sink = sink.k
	}
	if sink != nil && sink.kind != .Collect && sink.kind != .Tally {
		return false
	}

	f_node: ^Node
	f_env: ^Env
	if len(n.args) == 1 {
		f_node, f_env = closure_target(n.args[0], r.env)
	}
	pf, pf_ok := analyze_paths_filter(f_node, f_env)
	if !pf_ok {
		return false
	}

	h := m.h
	root := r.input
	r.input = query.ABSENT
	query.release(h, r.path)
	r.path = query.ABSENT
	orig_env := r.env
	r.env = nil
	defer env_release(m, orig_env)
	defer query.release(h, root)

	// Run arbitrary native filter on the root first so errors on root surface with exact jq semantics.
	if pf.kind == .Native_Expr {
		if _, rsig := paths_value_matches(m, pf, root); rsig != .Go {
			return ret_sig(r, rsig)
		}
	}

	tally_only := (sink != nil && sink.kind == .Tally) || (sink == nil && m.count_mode)
	tally_acc := 0
	// Flush partial `m.out_count` in top-level `count_mode` if traversal stops early on error/budget/taint.
	defer if sink == nil && tally_only && tally_acc > 0 {
		m.out_count += u64(tally_acc)
	}

	stack := make([dynamic]Paths_Frame, 0, 16, h.allocator)
	path_keys: [dynamic]query.Value
	if !tally_only {
		path_keys = make([dynamic]query.Value, 0, 16, h.allocator)
	}
	defer {
		for &fr in stack { drop_paths_frame(h, &fr) }
		delete(stack)
		for pk in path_keys { query.release(h, pk) }
		delete(path_keys)
	}

	if _, psig := paths_push_container(h, &stack, query.retain(root)); psig != .Go {
		return ret_sig(r, psig)
	}

	for len(stack) > 0 {
		fr := &stack[len(stack) - 1]
		is_node := fr.kind == .Node_Arr || fr.kind == .Node_Obj
		done := false
		matched := false
		child_key := query.ABSENT
		child_val := query.ABSENT
		node_d: ^query.Doc_Block
		node_at: tape.Node_Index
		node_container := false

		if is_node {
			if fr.next_at >= fr.end {
				done = true
			} else {
				if intrinsics.expect(m.steps >= 0, false) && !step_tick(m) { return ret_sig(r, .Halt) }
				is_obj := fr.kind == .Node_Obj
				key_at := fr.next_at
				val_at := key_at + 1 if is_obj else key_at
				idx := fr.idx
				d := fr.d
				vt := d.doc.nodes[val_at]
				fr.next_at = val_at + (tape.Node_Index(vt.n) if vt.kind > .Plain else 1)
				fr.idx = idx + 1

				msig: Signal
				matched, msig = paths_node_matches(m, pf, d, val_at, vt)
				if msig != .Go { return ret_sig(r, msig) }

				node_d, node_at = d, val_at
				node_container = vt.kind >= .Array && vt.n > 1
				if !tally_only {
					if is_obj {
						ks: query.Status
						child_key, ks = fast_node_key(h, d, key_at)
						if ks != .Ok { return ret_sig(r, .Fail) }
					} else {
						child_key = query.int_value(i64(idx))
					}
				}
			}
		} else {
			if intrinsics.expect(m.steps >= 0, false) && !step_tick(m) { return ret_sig(r, .Halt) }
			k, v, more, ns := query.cursor_next(h, &fr.cur)
			if ns != .Ok || h.tainted {
				query.release(h, k)
				query.release(h, v)
				return ret_sig(r, .Taint if h.tainted else .Fail)
			}
			if !more {
				done = true
			} else {
				idx := fr.idx
				fr.idx = idx + 1
				child_val = v
				if tally_only {
					query.release(h, k)
				} else if fr.kind == .Cur_Arr {
					query.release(h, k)
					child_key = query.int_value(i64(idx))
				} else {
					child_key = k
				}
				msig: Signal
				matched, msig = paths_value_matches(m, pf, child_val)
				if msig != .Go {
					query.release(h, child_key)
					query.release(h, child_val)
					return ret_sig(r, msig)
				}
			}
		}

		if done {
			drop_paths_frame(h, fr)
			pop(&stack)
			if !tally_only && len(path_keys) > 0 { query.release(h, pop(&path_keys)) }
			continue
		}

		if tally_only {
			if matched {
				if tsig, stop := paths_tally_hit(m, sink, limit_frame, &tally_acc); stop {
					query.release(h, child_val)
					return ret_sig(r, tsig)
				}
			}
			if is_node {
				if node_container {
					if _, psig := paths_push_node_container(h, &stack, node_d, node_at); psig != .Go {
						return ret_sig(r, psig)
					}
				}
			} else if _, psig := paths_push_container(h, &stack, child_val); psig != .Go {
				return ret_sig(r, psig)
			}
			continue
		}

		if _, aerr := append(&path_keys, child_key); aerr != nil {
			query.release(h, child_key)
			query.release(h, child_val)
			_ = query.fail_memory(h)
			return ret_sig(r, .Fail)
		}
		if matched {
			if esig, stop := paths_emit_current(m, sink, limit_frame, path_keys[:]); stop {
				query.release(h, child_val)
				return ret_sig(r, esig)
			}
		}
		pushed := false
		psig := Signal.Go
		if is_node {
			if node_container {
				pushed, psig = paths_push_node_container(h, &stack, node_d, node_at)
			}
		} else {
			pushed, psig = paths_push_container(h, &stack, child_val)
		}
		if psig != .Go { return ret_sig(r, psig) }
		if !pushed { query.release(h, pop(&path_keys)) }
	}

	if tally_only && tally_acc > 0 {
		add_tally_count(m, sink, tally_acc)
		tally_acc = 0
	}
	return ret_sig(r, .Go)
}

// ---- Native streaming VM frame for `tostream` (O(D) memory)

@(private = "file")
Tostream_Level_Kind :: enum u8 { Node_Arr, Node_Obj, Cur_Arr, Cur_Obj }

@(private = "file")
Tostream_Level :: struct {
	kind:    Tostream_Level_Kind,
	started: bool,
	src:     query.Value,
	idx:     int,
	d:       ^query.Doc_Block,
	next_at: tape.Node_Index,
	end:     tape.Node_Index,
	cur:     query.Cursor,
}

@(private)
Tostream_Frame :: struct {
	using frame: Frame,
	stepped:     bool,
	tally_only:  bool,
	length_only: bool,
	levels:      [dynamic]Tostream_Level,
	path_keys:   [dynamic]query.Value,
}

@(private = "file")
drop_tostream_level :: proc(h: ^query.Heap, lvl: ^Tostream_Level) {
	if lvl.kind == .Cur_Arr || lvl.kind == .Cur_Obj {
		query.cursor_close(&lvl.cur)
	}
	query.release(h, lvl.src)
	lvl.src = query.ABSENT
}

@(private)
drop_tostream :: proc(m: ^Machine, f: ^Tostream_Frame) {
	h := m.h
	for &lvl in f.levels {
		drop_tostream_level(h, &lvl)
	}
	delete(f.levels)
	f.levels = nil
	for pk in f.path_keys {
		query.release(h, pk)
	}
	delete(f.path_keys)
	f.path_keys = nil
}

@(private = "file")
tostream_keys_set_len :: proc(h: ^query.Heap, path_keys: ^[dynamic]query.Value, target_len: int) #no_bounds_check {
	for len(path_keys^) > target_len {
		query.release(h, pop(path_keys))
	}
}

@(private = "file")
make_tostream_event_from_keys :: proc(m: ^Machine, path_keys: []query.Value, has_val: bool, val: query.Value) -> (ev: query.Value, status: query.Status) {
	h := m.h
	path_arr: query.Value
	if len(path_keys) == 0 {
		path_arr = m.empty
	} else {
		path_arr, status = query.make_array(h, len(path_keys))
		if status != .Ok {
			if has_val { query.release(h, val) }
			return query.NULL, status
		}
		for pk in path_keys {
			if s := query.append_owned(h, &path_arr, query.retain(pk)); s != .Ok {
				query.release(h, path_arr)
				if has_val { query.release(h, val) }
				return query.NULL, s
			}
		}
	}
	defer if len(path_keys) > 0 { query.release(h, path_arr) }

	ev, status = query.make_array(h, 2 if has_val else 1)
	if status != .Ok {
		if has_val { query.release(h, val) }
		return query.NULL, status
	}
	if s := query.append_owned(h, &ev, query.retain(path_arr)); s != .Ok {
		if has_val { query.release(h, val) }
		query.release(h, ev)
		return query.NULL, s
	}
	if has_val {
		if s := query.append_owned(h, &ev, val); s != .Ok {
			query.release(h, ev)
			return query.NULL, s
		}
	}
	return ev, .Ok
}

@(private = "file")
make_tostream_length_stub :: proc(m: ^Machine, has_val: bool, val: query.Value) -> (ev: query.Value, status: query.Status) {
	h := m.h
	if has_val {
		query.release(h, val)
	}
	ev, status = query.make_array(h, 2 if has_val else 1)
	if status != .Ok {
		return query.NULL, status
	}
	if s := query.append_owned(h, &ev, m.empty); s != .Ok {
		query.release(h, ev)
		return query.NULL, s
	}
	if has_val {
		if s := query.append_owned(h, &ev, query.NULL); s != .Ok {
			query.release(h, ev)
			return query.NULL, s
		}
	}
	return ev, .Ok
}

@(private = "file")
tostream_push_cursor :: proc(h: ^query.Heap, levels: ^[dynamic]Tostream_Level, v: query.Value, ct: query.Type) -> (pushed: bool, sig: Signal) {
	c, cs := query.cursor_open(h, v)
	if cs != .Ok {
		query.release(h, v)
		return false, .Fail
	}
	if h.tainted {
		query.cursor_close(&c)
		query.release(h, v)
		return false, .Taint
	}
	if _, aerr := append(levels, Tostream_Level{
		kind = .Cur_Arr if ct == .Array else .Cur_Obj,
		src = v, cur = c,
	}); aerr != nil {
		query.cursor_close(&c)
		query.release(h, v)
		_ = query.fail_memory(h)
		return false, .Fail
	}
	return true, .Go
}

@(private = "file")
tostream_is_leaf_or_empty :: #force_inline proc(h: ^query.Heap, v: query.Value) -> bool #no_bounds_check {
	ct := query.type_of(v)
	if ct != .Array && ct != .Object {
		return true
	}
	if v.kind == .Node {
		d := (^query.Doc_Block)(v.p)
		if can_walk_doc_fast(d) {
			return d.doc.nodes[tape.Node_Index(v.n)].n <= 1
		}
		return d.doc.partial == nil && query.length_of(h, v) == 0
	}
	return (v.kind == .Array && len(query.items_of(v)) == 0) || (v.kind == .Object && len(query.entries_of(v)) == 0)
}

// Pushes `v` onto `levels` if it is a container to descend into (taking ownership of `v` iff `pushed || sig != .Go`).
@(private = "file")
tostream_push_container :: proc(h: ^query.Heap, levels: ^[dynamic]Tostream_Level, v: query.Value) -> (pushed: bool, sig: Signal) #no_bounds_check {
	if tostream_is_leaf_or_empty(h, v) {
		return false, .Go
	}
	ct := query.type_of(v)
	if v.kind == .Node {
		d := (^query.Doc_Block)(v.p)
		at := tape.Node_Index(v.n)
		if can_walk_doc_fast(d) {
			node := d.doc.nodes[at]
			end := at + tape.Node_Index(node.n)
			once := node.kind == .Array
			if !once {
				os: query.Status
				once, os = node_object_is_once(h, d, at)
				if os != .Ok {
					query.release(h, v)
					return false, .Fail
				}
			}
			if once {
				if _, aerr := append(levels, Tostream_Level{
					kind = .Node_Arr if node.kind == .Array else .Node_Obj,
					src = v, d = d, next_at = at + 1, end = end,
				}); aerr != nil {
					query.release(h, v)
					_ = query.fail_memory(h)
					return false, .Fail
				}
				return true, .Go
			}
			return tostream_push_cursor(h, levels, v, .Object)
		}
	}
	return tostream_push_cursor(h, levels, v, ct)
}

@(private = "file")
tostream_vpath :: #force_inline proc(m: ^Machine, ev: query.Value, track, stepped: bool) -> query.Value {
	if !track {
		return query.ABSENT
	}
	xm := query.retain(ev)
	xm.mark = NOT_PATH_STEPPED if stepped else NOT_PATH
	return xm
}

@(private)
start_tostream :: proc(m: ^Machine, r: ^Regs) #no_bounds_check {
	h := m.h
	root := r.input
	track := r.track
	prev_stepped := track && (r.path.mark == NOT_PATH_STEPPED || path_len(r.path) > 0)
	r.input = query.ABSENT
	path_release(m, r.path)
	r.path = query.ABSENT
	env_release(m, r.env)
	r.env = nil

	if h.tainted {
		query.release(h, root)
		r.sig, r.mode = .Taint, .Ret
		return
	}

	if tostream_is_leaf_or_empty(h, root) {
		ev, es := make_tostream_event_from_keys(m, nil, true, root)
		if es != .Ok {
			r.sig, r.mode = .Taint if h.tainted else .Fail, .Ret
			return
		}
		r.v, r.vpath, r.mode = ev, tostream_vpath(m, ev, track, prev_stepped), .Emit
		return
	}

	sink := r.k
	tally_only := !track && ((sink != nil && sink.kind == .Tally) || (sink == nil && m.count_mode))
	length_only := !track && !tally_only && sink != nil && sink.kind == .Pipe && !sink.track && counts_outputs((^Input_Frame)(sink).n)

	f := push_or_fail(m, r, Tostream_Frame, .Tostream)
	if f == nil {
		query.release(h, root)
		return
	}
	f.stepped = prev_stepped
	f.tally_only = tally_only
	f.length_only = length_only
	alloc := query.heap_allocator(h)
	levels, lerr := make([dynamic]Tostream_Level, 0, 16, alloc)
	if lerr != nil {
		query.release(h, root)
		pop_frame(m)
		_ = query.fail_memory(h)
		r.sig, r.mode = .Fail, .Ret
		return
	}
	f.levels = levels
	if !tally_only && !length_only {
		keys, kerr := make([dynamic]query.Value, 0, 16, alloc)
		if kerr != nil {
			query.release(h, root)
			drop_tostream(m, f)
			pop_frame(m)
			_ = query.fail_memory(h)
			r.sig, r.mode = .Fail, .Ret
			return
		}
		f.path_keys = keys
	}

	pushed, psig := tostream_push_container(h, &f.levels, root)
	if psig != .Go || !pushed {
		if !pushed && psig == .Go {
			query.release(h, root)
		}
		drop_tostream(m, f)
		pop_frame(m)
		r.sig, r.mode = psig, .Ret
		return
	}

	r.sig = .Go
	steps := m.steps
	resume_tostream(m, r, f, &steps)
	m.steps = steps
}

@(private)
resume_tostream :: proc(m: ^Machine, r: ^Regs, f: ^Tostream_Frame, steps: ^int) #no_bounds_check {
	h := m.h
	if r.sig != .Go || len(f.levels) == 0 {
		drop_tostream(m, f)
		pop_frame(m)
		return
	}
	m.steps = steps^
	defer if steps^ >= 0 { steps^ = m.steps }

	need_keys := !f.tally_only && !f.length_only

	for len(f.levels) > 0 {
		depth := len(f.levels) - 1
		lvl := &f.levels[depth]

		child_key := query.ABSENT
		child_val := query.ABSENT
		has_child := false

		if lvl.kind == .Node_Arr || lvl.kind == .Node_Obj {
			if lvl.next_at < lvl.end {
				if intrinsics.expect(m.steps >= 0, false) && !step_tick(m) {
					drop_tostream(m, f)
					pop_frame(m)
					r.sig, r.mode = .Halt, .Ret
					return
				}
				is_obj := lvl.kind == .Node_Obj
				key_at := lvl.next_at
				val_at := key_at + 1 if is_obj else key_at
				idx := lvl.idx
				d := lvl.d
				vt := d.doc.nodes[val_at]
				lvl.next_at = val_at + (tape.Node_Index(vt.n) if vt.kind > .Plain else 1)
				lvl.idx = idx + 1

				if need_keys {
					if is_obj {
						ks: query.Status
						child_key, ks = fast_node_key(h, d, key_at)
						if ks != .Ok {
							drop_tostream(m, f)
							pop_frame(m)
							r.sig, r.mode = .Fail, .Ret
							return
						}
					} else {
						child_key = query.int_value(i64(idx))
					}
				}

				if vt.kind >= .Array {
					d.rc += 1
					child_val = {p = d, n = u32(val_at), kind = .Node, held = true}
				} else if need_keys {
					vs: query.Status
					child_val, vs = fast_node_at(h, d, val_at)
					if vs != .Ok {
						query.release(h, child_key)
						drop_tostream(m, f)
						pop_frame(m)
						r.sig, r.mode = .Fail, .Ret
						return
					}
				}
				has_child = true
			}
		} else {
			if intrinsics.expect(m.steps >= 0, false) && !step_tick(m) {
				drop_tostream(m, f)
				pop_frame(m)
				r.sig, r.mode = .Halt, .Ret
				return
			}
			k, v, more, ns := query.cursor_next(h, &lvl.cur)
			if ns != .Ok || h.tainted {
				query.release(h, k)
				query.release(h, v)
				drop_tostream(m, f)
				pop_frame(m)
				r.sig, r.mode = .Taint if h.tainted else .Fail, .Ret
				return
			}
			if more {
				idx := lvl.idx
				lvl.idx = idx + 1
				if need_keys && lvl.kind == .Cur_Obj {
					child_key = k
				} else {
					query.release(h, k)
					if need_keys {
						child_key = query.int_value(i64(idx))
					}
				}
				child_val = v
				has_child = true
			}
		}

		if !has_child {
			was_started := lvl.started
			empty_src := query.ABSENT
			if !was_started {
				empty_src = lvl.src
				lvl.src = query.ABSENT
			}
			drop_tostream_level(h, lvl)
			pop(&f.levels)

			ev := query.NULL
			es := query.Status.Ok
			if f.tally_only {
				query.release(h, empty_src)
			} else if f.length_only {
				ev, es = make_tostream_length_stub(m, !was_started, empty_src)
			} else {
				target_len := depth + 1 if was_started else depth
				tostream_keys_set_len(h, &f.path_keys, target_len)
				ev, es = make_tostream_event_from_keys(m, f.path_keys[:], !was_started, empty_src)
			}
			if es != .Ok {
				drop_tostream(m, f)
				pop_frame(m)
				r.sig, r.mode = .Taint if h.tainted else .Fail, .Ret
				return
			}
			fk, ftrack, fstep := f.k, f.track, f.stepped
			if len(f.levels) == 0 {
				drop_tostream(m, f)
				pop_frame(m)
			}
			r.v, r.vpath, r.k, r.mode = ev, tostream_vpath(m, ev, ftrack, fstep), fk, .Emit
			return
		}

		lvl.started = true
		if need_keys {
			tostream_keys_set_len(h, &f.path_keys, depth)
			if _, aerr := append(&f.path_keys, child_key); aerr != nil {
				query.release(h, child_key)
				query.release(h, child_val)
				drop_tostream(m, f)
				pop_frame(m)
				_ = query.fail_memory(h)
				r.sig, r.mode = .Fail, .Ret
				return
			}
		}

		pushed, psig := tostream_push_container(h, &f.levels, child_val)
		if psig != .Go {
			drop_tostream(m, f)
			pop_frame(m)
			r.sig, r.mode = psig, .Ret
			return
		}
		if pushed {
			continue
		}

		ev := query.NULL
		es := query.Status.Ok
		if f.tally_only {
			query.release(h, child_val)
		} else if f.length_only {
			ev, es = make_tostream_length_stub(m, true, child_val)
		} else {
			ev, es = make_tostream_event_from_keys(m, f.path_keys[:], true, child_val)
		}
		if es != .Ok {
			drop_tostream(m, f)
			pop_frame(m)
			r.sig, r.mode = .Taint if h.tainted else .Fail, .Ret
			return
		}
		r.v, r.vpath, r.k, r.mode = ev, tostream_vpath(m, ev, f.track, f.stepped), f.k, .Emit
		return
	}
}
