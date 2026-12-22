package query

import "base:intrinsics"
import "core:math"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// Reads, slices, and updates at paths: steps are member keys, array indexes, slices `{"start", "end"}`, or fact steps.

@(private)
write_fact_step :: proc(h: ^Heap, t, key, x: Value, overlay_depth: int) -> (res: Value, handled: bool, status: Status) {
	kind, is_attr, unk, state := classify_fact_step(h, key)
	switch state {
	case .None:
		return ABSENT, false, .Ok
	case .Unknown:
		defer release(h, unk)
		release(h, t)
		release(h, x)
		return NULL, true, fail_unknown_fact(h, text_of(unk))
	case .Known:
		eff_depth := overlay_depth + (overlay_item_refs(x, t.p) if t.kind == .Overlay else 0)
		if is_attr {
			an, as := fact_step_attr(h, key)
			if as != .Ok {
				release(h, t)
				release(h, x)
				return NULL, true, as
			}
			defer release(h, an)
			res, status = fact_write(h, t, .Attribute, text_of(an), true, x, eff_depth)
			return res, true, status
		}
		res, status = fact_write(h, t, kind, "", false, x, eff_depth)
		return res, true, status
	}
	return ABSENT, false, .Ok
}

@(require_results)
get :: proc(h: ^Heap, t, key: Value) -> (res: Value, status: Status) {
	tt, kt := type_of(t), type_of(key)
	if kt == .Object {
		kind, is_attr, unk, state := classify_fact_step(h, key)
		switch state {
		case .None:
		case .Known:
			if is_attr {
				an := fact_step_attr(h, key) or_return
				defer release(h, an)
				return fact_read(h, t, .Attribute, text_of(an), true)
			}
			return fact_read(h, t, kind)
		case .Unknown:
			defer release(h, unk)
			return NULL, fail_unknown_fact(h, text_of(unk))
		}
	}
	switch {
	case tt == .Object && kt == .String:
		v := member(h, t, text_of(key)) or_return
		return v if v.kind != .Absent else NULL, .Ok
	case tt == .Array && kt == .Number:
		i, ok := element_index(key)
		if !ok {
			return NULL, .Ok
		}
		v := element(h, t, i) or_return
		return v if v.kind != .Absent else NULL, .Ok
	case (tt == .Null || tt == .Absent) && (kt == .String || kt == .Number || kt == .Object):
		return NULL, .Ok
	case tt == .Array && kt == .Array:
		return places_of(h, t, key)
	case (tt == .Array || tt == .String) && kt == .Object:
		from, to := slice_key(h, key) or_return
		defer release(h, from)
		defer release(h, to)
		return slice(h, t, from, to)
	}
	return NULL, fail(h, .Types, .Index, t, key)
}

@(private)
element_index :: proc(key: Value) -> (int, bool) {
	if i, ok := as_i64(key); ok {
		return int(clamp(i, max(i64(min(int)), -(1 << 53)), min(i64(max(int)), 1 << 53))), true
	}
	f := as_f64(key)
	if math.is_nan(f) || f > 1e15 || f < -1e15 || f >= f64(max(int)) || f < f64(min(int)) {
		return 0, false
	}
	return int(math.floor(f)), true
}

@(private = "file")
index_past_limit :: proc(key: Value) -> bool {
	i, ok := element_index(key)
	f := as_f64(key)
	return i > MAX_INDEX || (!ok && f > 0 && !math.is_nan(f))
}

@(private)
slice_key :: proc(h: ^Heap, key: Value) -> (Value, Value, Status) {
	from, st := member(h, key, "start")
	if st != .Ok {
		return NULL, NULL, st
	}
	to, st2 := member(h, key, "end")
	if st2 != .Ok {
		release(h, from)
		return NULL, NULL, st2
	}
	for x in ([2]Value{from, to}) {
		if t := type_of(x); t != .Number && t != .Null {
			err := fail(h, .Types, .Slice, key, x)
			release(h, from)
			release(h, to)
			return NULL, NULL, err
		}
	}
	return from, to, .Ok
}

// Returns an array of all starting indices where array `sub` occurs as a contiguous subarray of array `t`.
@(require_results)
places_of :: proc(h: ^Heap, t, sub: Value) -> (res: Value, status: Status) {
	a := built(h, t) or_return
	defer release(h, a)
	b := built(h, sub) or_return
	defer release(h, b)
	xs, ys := items_of(a), items_of(b)
	out := make_array(h, 0) or_return
	defer if status != .Ok {
		release(h, out)
	}
	if len(ys) == 0 {
		return out, .Ok
	}
	for i in 0 ..= len(xs) - len(ys) {
		same := true
		for y, j in ys {
			if !(equal(h, xs[i + j], y) or_return) {
				same = false
				break
			}
		}
		if same {
			append_owned(h, &out, int_value(i64(i))) or_return
		}
	}
	return out, .Ok
}

@(private = "file")
strict_slice_int :: proc(v: Value) -> (int, bool) {
	if i, ok := as_i64(v); ok {
		if i < i64(min(int)) { return min(int), true }
		if i > i64(max(int)) { return max(int), true }
		return int(i), true
	}
	f := as_f64(v)
	if math.is_nan(f) || math.is_inf(f, 0) || math.trunc(f) != f {
		return 0, false
	}
	if f < f64(min(int)) { return min(int), true }
	if f >= f64(max(int)) { return max(int), true }
	return int(f), true
}

@(require_results)
slice :: proc(h: ^Heap, t, from, to: Value, strict_int := false) -> (res: Value, status: Status) {
	tt := type_of(t)
	if tt == .Null || tt == .Absent {
		return NULL, .Ok
	}
	ft, tot := type_of(from), type_of(to)
	if tt != .Array && tt != .String && tt != .Bytes {
		step := make_object(h, 2) or_return
		defer release(h, step)
		object_put(h, &step, text_borrowed("start"), retain(from) if from.kind != .Absent else NULL) or_return
		object_put(h, &step, text_borrowed("end"), retain(to) if to.kind != .Absent else NULL) or_return
		return NULL, fail(h, .Types, .Index, t, step)
	}
	bad_bound :: proc(bt: Type) -> bool { return bt != .Number && bt != .Null && bt != .Absent }
	if bad_bound(ft) || bad_bound(tot) {
		return NULL, fail(h, .Types, .Slice, t, from if bad_bound(ft) else to)
	}
	n := length_of(h, t) if tt == .Array else (len(bytes_of(t)) if tt == .Bytes else codepoint_count_of(t))
	lo, hi: int
	if strict_int {
		lo, hi = 0, n
		if ft == .Number {
			i, ok := strict_slice_int(from)
			if !ok {
				return NULL, fail(h, .Types, .Slice, t, from)
			}
			if i < 0 { i = n + i }
			lo = clamp(i, 0, n)
		}
		if tot == .Number {
			i, ok := strict_slice_int(to)
			if !ok {
				return NULL, fail(h, .Types, .Slice, t, to)
			}
			if i < 0 { i = n + i }
			hi = clamp(i, 0, n)
		}
		if hi < lo {
			hi = lo
		}
	} else {
		lo, hi = slice_bounds(from, to, n)
	}
	if tt == .String {
		return text_slice(h, t, lo, hi)
	}
	if tt == .Bytes {
		return bytes_value(h, bytes_of(t)[lo:hi])
	}
	if lo == 0 && hi == n && !value_has_partial(t) {
		return retain(t), .Ok
	}
	out := make_array(h, hi - lo) or_return
	defer if status != .Ok {
		release(h, out)
	}
	for i in lo ..< hi {
		append_owned(h, &out, element(h, t, i) or_return) or_return
	}
	return out, .Ok
}

// Walks a static sequence of `tape.Name` / `tape.Index` steps from `v`, returning an owned value when every step succeeds.
// Propagates heap/budget errors in `status` without leaving `h.err` armed on `ok = false`.
@(require_results)
walk_value_steps :: proc(h: ^Heap, v: Value, steps: []tape.Step) -> (val: Value, ok: bool, status: Status) {
	cur := retain(v)
	for st in steps {
		nxt := ABSENT
		qst := Status.Ok
		#partial switch s in st {
		case tape.Name:
			if type_of(cur) != .Object {
				release(h, cur)
				return ABSENT, false, .Ok
			}
			nxt, qst = member(h, cur, string(s))
		case tape.Index:
			if type_of(cur) != .Array {
				release(h, cur)
				return ABSENT, false, .Ok
			}
			nxt, qst = element(h, cur, int(s))
		case:
			release(h, cur)
			return ABSENT, false, .Ok
		}
		release(h, cur)
		if qst != .Ok {
			release(h, nxt)
			return ABSENT, false, qst
		}
		if nxt.kind == .Absent {
			release(h, nxt)
			return ABSENT, false, .Ok
		}
		cur = nxt
	}
	return cur, true, .Ok
}

@(private)
slice_bounds :: proc(from, to: Value, n: int) -> (lo, hi: int) {
	bound :: proc(v: Value, n: int, end: bool) -> int {
		x := as_f64(v)
		if math.is_nan(x) {
			x = f64(n) if end else 0
		}
		if x < 0 {
			x += f64(n)
		}
		return int(clamp(math.ceil(x) if end else math.floor(x), 0, f64(n)))
	}
	lo = bound(from, n, false) if type_of(from) == .Number else 0
	hi = bound(to, n, true) if type_of(to) == .Number else n
	return lo, max(lo, hi)
}

@(private, require_results)
open_path :: #force_inline proc(h: ^Heap, path: Value, op: Op, detail := "") -> (keys_v: Value, status: Status) {
	if type_of(path) != .Array {
		return NULL, fail(h, .Types, op, path, detail = detail)
	}
	keys_v = built(h, path) or_return
	if len(items_of(keys_v)) > depth_limit(h) {
		release(h, keys_v)
		return NULL, fail(h, .Depth, op)
	}
	if fs := validate_path_facts(h, items_of(keys_v)); fs != .Ok {
		release(h, keys_v)
		return NULL, fs
	}
	return keys_v, .Ok
}

@(require_results)
get_path :: proc(h: ^Heap, v, path: Value) -> (res: Value, status: Status) {
	keys := open_path(h, path, .Get_Path) or_return
	defer release(h, keys)
	cur := retain(v)
	defer if status != .Ok {
		release(h, cur)
	}
	for k in items_of(keys) {
		if t := type_of(cur); t == .Null || t == .Absent {
			release(h, cur)
			return NULL, .Ok
		}
		next := get(h, cur, k) or_return
		release(h, cur)
		cur = next
	}
	return cur, .Ok
}

@(private)
overlay_item_refs :: proc "contextless" (item: Value, target_p: rawptr) -> int {
	if item.kind == .Overlay && item.p == target_p {
		return 1
	}
	if item.kind == .Array {
		count := 0
		for el in items_of(item) {
			count += int(el.kind == .Overlay && el.p == target_p)
		}
		return count
	}
	return 0
}

@(private = "file")
overlay_chain_refs :: proc "contextless" (chain: []Value, target_p: rawptr) -> int {
	if target_p == nil {
		return 0
	}
	count := 0
	for item in chain {
		count += overlay_item_refs(item, target_p)
	}
	return count
}

@(require_results)
set_path :: proc(h: ^Heap, v, path, x: Value) -> (res: Value, status: Status) {
	fail_vx :: proc(h: ^Heap, v, x: Value, s: Status) -> (Value, Status) {
		release(h, v)
		release(h, x)
		return NULL, s
	}
	keys_v, ks := open_path(h, path, .Set_Path)
	if ks != .Ok {
		return fail_vx(h, v, x, ks)
	}
	defer release(h, keys_v)
	keys := items_of(keys_v)
	if len(keys) == 0 {
		release(h, v)
		return x, .Ok
	}
	cur_root, cs := ensure_mutable_overlay(h, v, overlay_item_refs(x, v.p) if v.kind == .Overlay else 0)
	if cs != .Ok {
		release(h, x)
		return NULL, cs
	}
	if len(keys) == 1 {
		return set(h, cur_root, keys[0], x)
	}
	chain_buf: [16]Value
	chain_n := 0
	chain_dyn: [dynamic]Value
	defer delete(chain_dyn)
	cur, s := cur_root, Status.Ok
	_, _, last_is_fact := fact_step(h, keys[len(keys) - 1])
	// O(1) fast path through untouched grouped overlay containers (e.g. CSS multi-match edits
	// `(css("li") | .&class) = "x"`, `(css("li") |= "ok")`, or `(css("li") | .badge) = "new"`),
	// avoiding O(M) sibling array rebuilds per match.
	if cur.kind == .Overlay && len(keys) >= 2 {
		if ob, eh, tn, ok := resolve_overlay(cur); ok && ob.ov != nil && ob.doc_block != nil {
			cur_h := eh
			cur_b := edit.node_base_container(tn)
			cur_n := tn
			ki := 0
			stop := len(keys) - 1 if last_is_fact else len(keys)
			fast_ok := true
			for ki < stop {
				if cur_n == nil || cur_n.state != .Ancestor || cur_n.delta != nil {
					fast_ok = false
					break
				}
				bn := edit.node_base_container(cur_n)
				if bn == tape.NO_NODE || !groups_names(ob.doc_block, u32(bn)) || type_of(keys[ki]) != .String {
					fast_ok = false
					break
				}
				key := text_of(keys[ki])
				sibs, gs := overlay_group_nodes(h, ob, bn, key)
				if gs != .Ok {
					release(h, cur)
					release(h, x)
					return NULL, gs
				}
				if len(sibs) == 0 {
					fast_ok = false
					break
				}
				child_node := tape.NO_NODE
				step_n := 0
				if len(sibs) == 1 && (ki + 1 == stop || type_of(keys[ki + 1]) != .Number) {
					child_node = sibs[0]
					step_n = 1
				} else if ki + 1 < stop && type_of(keys[ki + 1]) == .Number {
					iv, iok := as_exact_i64(keys[ki + 1])
					if !iok || iv < 0 || iv >= i64(len(sibs)) {
						fast_ok = false
						break
					}
					child_node = sibs[int(iv)]
					step_n = 2
				} else {
					fast_ok = false
					break
				}
				if ch_ex, has_ch := ob.ov.by_base[child_node]; has_ch {
					if _, is_rep_arr := replaced_array_elems(ob.ov, ch_ex); is_rep_arr {
						fast_ok = false
						break
					}
				}
				nh, herr := edit.handle_for_base(ob.ov, child_node, cur_h)
				if herr != nil {
					release(h, cur)
					release(h, x)
					return NULL, overlay_fail_edit(h, herr)
				}
				cur_h = nh
				cur_b = child_node
				cur_n, _ = edit.get_node(ob.ov, cur_h)
				ki += step_n
			}
			if fast_ok && last_is_fact && ki == len(keys) - 1 {
				target_v := overlay_child_ref(ob, cur_h)
				target_v_out, _, fs := write_fact_step(h, target_v, keys[len(keys) - 1], x, overlay_depth = 1)
				if fs != .Ok {
					release(h, cur)
					return NULL, fs
				}
				release(h, target_v_out)
				return cur, .Ok
			}
			if fast_ok && !last_is_fact && ki == len(keys) && type_of(x) != .Array {
				if x.kind == .Overlay && (^Overlay_Block)(x.p).ov == ob.ov && cur_h.idx == x.n {
					release(h, x)
					return cur, .Ok
				}
				rerr := reconcile_node(h, ob.ov, cur_h, cur_b, x)
				release(h, x)
				if rerr != nil {
					release(h, cur)
					return NULL, overlay_fail_edit(h, rerr)
				}
				return cur, .Ok
			}
			if !last_is_fact && ki == len(keys) - 1 && ki > 0 && cur_n != nil && type_of(keys[len(keys) - 1]) == .String {
				target_v := overlay_child_ref(ob, cur_h)
				out_v, os := overlay_set_at(h, target_v, text_of(keys[len(keys) - 1]), 0, true, x)
				if os != .Ok {
					release(h, cur)
					return NULL, os
				}
				release(h, out_v)
				return cur, .Ok
			}
		}
	}
	for k in keys[:len(keys) - 1] {
		child: Value
		if type_of(k) == .Number && (type_of(cur) == .Array || type_of(cur) == .Null || type_of(cur) == .Absent) && index_past_limit(k) {
			s = fail(h, .Range, .Set_Path, cur, k, "Array index too large")
			break
		}
		if cur.kind == .Overlay {
			chain_so_far := chain_dyn[:] if len(chain_dyn) > 0 else chain_buf[:chain_n]
			cur, s = ensure_unique_overlay(h, cur, overlay_chain_refs(chain_so_far, cur.p))
			if s != .Ok {
				break
			}
		} else if intrinsics.expect(cur.kind == .Node && doc_has_styles((^Doc_Block)(cur.p)), false) {
			cur, s = promote_styled_node(h, cur)
			if s != .Ok {
				break
			}
		}
		child, s = get(h, cur, k)
		if s == .Ok && (!last_is_fact || child.kind == .Overlay) && cur.kind != .Overlay && type_of(k) != .Object && type_of(cur) != .Null && type_of(cur) != .Absent {
			cur, s = set(h, cur, k, NULL)
		}
		if s != .Ok {
			release(h, child)
			break
		}
		if chain_n < len(chain_buf) && len(chain_dyn) == 0 {
			chain_buf[chain_n] = cur
			chain_n += 1
		} else {
			if chain_dyn.allocator.procedure == nil {
				dyn, derr := make([dynamic]Value, 0, len(keys), heap_allocator(h))
				if derr != nil {
					release(h, child)
					s = fail_memory(h)
					break
				}
				chain_dyn = dyn
				if _, err := append(&chain_dyn, ..chain_buf[:chain_n]); err != nil {
					release(h, child)
					s = fail_memory(h)
					break
				}
				chain_n = 0
			}
			if _, err := append(&chain_dyn, cur); err != nil {
				release(h, child)
				s = fail_memory(h)
				break
			}
		}
		cur = child
	}
	chain := chain_dyn[:] if len(chain_dyn) > 0 else chain_buf[:chain_n]
	if s == .Ok && last_is_fact && cur.kind != .Overlay && len(chain) > 0 && chain[len(chain) - 1].kind == .Overlay {
		cur, s = overlay_promote_fact_target(h, chain[len(chain) - 1], keys[len(keys) - 2], cur)
	}
	if s == .Ok {
		cur, s = set(h, cur, keys[len(keys) - 1], x, overlay_chain_refs(chain, cur.p) if cur.kind == .Overlay else 0)
	} else {
		release(h, cur)
		release(h, x)
	}
	#reverse for parent, i in chain {
		if s != .Ok {
			release(h, parent)
			continue
		}
		cur, s = set(h, parent, keys[i], cur, overlay_chain_refs(chain[:i], parent.p) if parent.kind == .Overlay else 0)
	}
	if s != .Ok {
		return NULL, s
	}
	return cur, .Ok
}

@(require_results)
set_one :: proc(h: ^Heap, t, key, x: Value) -> (Value, Status) {
	return set_one_key_owned(h, t, retain(key), x)
}

@(require_results)
set_one_key_owned :: proc(h: ^Heap, t, key, x: Value) -> (res: Value, status: Status) {
	if t.kind == .Object && key.kind == .String {
		out := t
		if ps := object_put(h, &out, key, x); ps != .Ok {
			release(h, out)
			return NULL, ps
		}
		return out, .Ok
	}
	defer release(h, key)
	return set(h, t, key, x, 0)
}

@(private)
doc_has_styles :: #force_inline proc "contextless" (d: ^Doc_Block) -> bool {
	return d != nil && (.Styles in d.doc.flags || d.doc.present & {.Style, .Attribute} != {})
}

@(private, cold, require_results)
promote_styled_node :: #force_no_inline proc(h: ^Heap, v: Value) -> (Value, Status) {
	if d := (^Doc_Block)(v.p); doc_has_styles(d) && d.doc.partial == nil && .Cut not_in d.doc.flags && uint(v.n) < uint(len(d.doc.nodes)) && d.doc.nodes[v.n].kind >= .Array {
		return overlay_from_doc_origin(h, d, tape.Node_Index(v.n), v)
	}
	return v, .Ok
}

@(private)
ensure_mutable_overlay :: #force_inline proc(h: ^Heap, v: Value, extra_refs := 0) -> (Value, Status) {
	if v.kind == .Overlay {
		return ensure_unique_overlay(h, v, extra_refs)
	}
	if intrinsics.expect(v.kind == .Node && doc_has_styles((^Doc_Block)(v.p)), false) {
		return promote_styled_node(h, v)
	}
	return v, .Ok
}

@(private = "file", cold, require_results)
set_styled_node :: #force_no_inline proc(h: ^Heap, t: Value, key: string, idx: int, is_member: bool, x: Value, overlay_depth: int) -> (Value, Status) {
	ov, cs := promote_styled_node(h, t)
	if cs != .Ok {
		release(h, x)
		return NULL, cs
	}
	if ov.kind != .Overlay {
		return ov, .Ok
	}
	return set_overlay_unique(h, ov, key, idx, is_member, x, overlay_depth)
}

@(private = "file", require_results)
set_overlay_unique :: proc(h: ^Heap, t: Value, key: string, idx: int, is_member: bool, x: Value, overlay_depth: int) -> (Value, Status) {
	out_ov, cs := ensure_unique_overlay(h, t, overlay_depth + overlay_item_refs(x, t.p))
	if cs != .Ok {
		release(h, x)
		return NULL, cs
	}
	return overlay_set_at(h, out_ov, key, idx, is_member, x)
}

@(private, require_results)
set :: proc(h: ^Heap, t, key, x: Value, overlay_depth := 0) -> (res: Value, status: Status) {
	tt, kt := type_of(t), type_of(key)
	out, s := t, Status.Ok
	switch {
	case (tt == .Object || tt == .Null || tt == .Absent) && kt == .String:
		if tt != .Object {
			release(h, t)
			out, s = make_object(h, 1)
		} else if t.kind == .Overlay {
			return set_overlay_unique(h, t, text_of(key), 0, true, x, overlay_depth)
		} else if t.kind == .Node {
			if intrinsics.expect(doc_has_styles((^Doc_Block)(t.p)), false) {
				if out, s = set_styled_node(h, t, text_of(key), 0, true, x, overlay_depth); s != .Ok || out.kind == .Overlay {
					return out, s
				}
			}
			out, s = built(h, out)
			release(h, t)
		}
		if s == .Ok {
			if ps := object_put(h, &out, retain(key), x); ps != .Ok {
				release(h, out)
				return NULL, ps
			}
			return out, .Ok
		}
	case (tt == .Array || tt == .Null || tt == .Absent) && kt == .Number:
		i, iok := element_index(key)
		f := as_f64(key)
		if math.is_nan(f) {
			s = fail(h, .Range, .Set_Path, out, key, "Cannot set array element at NaN index")
		} else if !iok && f < 0 {
			s = fail(h, .Range, .Set_Path, out, key, "Out of bounds negative array index")
		} else if i < 0 {
			i += length_of(h, out)
			if i < 0 {
				s = fail(h, .Range, .Set_Path, out, key, "Out of bounds negative array index")
			}
		}
		if s == .Ok && index_past_limit(key) {
			s = fail(h, .Range, .Set_Path, out, key, "Array index too large")
		}
		if s == .Ok {
			if tt != .Array {
				release(h, t)
				out, s = make_array(h, 1)
			} else if t.kind == .Overlay {
				return set_overlay_unique(h, t, "", i, false, x, overlay_depth)
			} else if t.kind == .Node {
				if intrinsics.expect(doc_has_styles((^Doc_Block)(t.p)), false) {
					if out, s = set_styled_node(h, t, "", i, false, x, overlay_depth); s != .Ok || out.kind == .Overlay {
						return out, s
					}
				}
				out, s = built(h, out)
				release(h, t)
			}
		}
		if s == .Ok {
			if ps := array_put(h, &out, i, x); ps != .Ok {
				release(h, out)
				return NULL, ps
			}
			return out, .Ok
		}
	case kt == .Object:
		if f_res, handled, fs := write_fact_step(h, out, key, x, overlay_depth); handled {
			return f_res, fs
		}
		if tt == .Array || tt == .Null || tt == .Absent {
			return set_slice(h, t, key, x)
		}
		if tt == .String {
			if from, to, ks := slice_key(h, key); ks == .Ok {
				release(h, from)
				release(h, to)
				s = fail(h, .Types, .Set_Path, t, key, "Cannot update string slices")
			} else {
				s = ks
			}
		} else {
			s = fail(h, .Types, .Index, t, key)
		}
	case tt == .Array && kt == .Array:
		s = fail(h, .Types, .Set_Path, t, key, "Cannot update field at array index of array")
	case:
		s = fail(h, .Types, .Index, t, key)
	}
	release(h, out)
	release(h, x)
	return NULL, s
}

@(private = "file")
set_slice :: proc(h: ^Heap, t, key, x: Value) -> (res: Value, status: Status) {
	defer release(h, t)
	defer release(h, x)
	from, to := slice_key(h, key) or_return
	defer release(h, from)
	defer release(h, to)
	if type_of(x) != .Array {
		return NULL, fail(h, .Types, .Set_Path, t, x, "A slice of an array can only be assigned another array")
	}
	n := length_of(h, t) if type_of(t) == .Array else 0
	lo, hi := slice_bounds(from, to, n)
	out := make_array(h, n - (hi - lo) + length_of(h, x)) or_return
	defer if status != .Ok {
		release(h, out)
	}
	add :: proc(h: ^Heap, out: ^Value, from: Value, lo, hi: int) -> Status {
		for i in lo ..< hi {
			append_owned(h, out, element(h, from, i) or_return) or_return
		}
		return .Ok
	}
	add(h, &out, t, 0, lo) or_return
	add(h, &out, x, 0, length_of(h, x)) or_return
	add(h, &out, t, hi, n) or_return
	return out, .Ok
}

@(private = "file")
MAX_INDEX :: 1 << 29
