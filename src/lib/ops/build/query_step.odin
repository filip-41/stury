package build

import "base:runtime"
import base_sort "stury:lib/base/sort"
import "stury:lib/core/tape"

// Iterative frame-step evaluation engine for `query`: leaf fast paths, container opening, child traversal, and deep matching.

@(private = "file", require_results)
query_leaf_result :: #force_inline proc(q: ^Query, at, child: tape.Node_Index, p: tape.Presence, to: u32, depth: u64) -> runtime.Allocator_Error {
	return query_ends(q, child, to) if p == .Found else query_missed(q, at, to, p, depth)
}

// Direct evaluation of a single-edge leaf step (`Name`, `Index`, or unbounded `All`) on container `at` without
// pushing a `Query_Frame` or `Query_Pair`. Returns `handled = true` when the step was fully evaluated inline.
// `#no_bounds_check` invariants: `at < len(q.r.doc.nodes)`, `dn` is a non-deep compiled `Demand_Node` with
// `dn.n_edges == 1`, and `step_enters(dm.edges[dn.edges].step, node.kind)` holds.
@(private = "file", require_results)
query_leaf_step :: #force_inline proc(q: ^Query, at: tape.Node_Index, depth: u64, dn: ^type_of(q.demand.nodes[0]), node: tape.Node) -> (handled: bool, err: runtime.Allocator_Error) #no_bounds_check {
	dm := q.demand
	e := dm.edges[dn.edges]
	to := e.to
	leaf := &dm.nodes[to]
	if leaf.n_edges != 0 || leaf.descend != 0 {
		return false, nil
	}
	#partial switch s in e.step {
	case tape.Name:
		if q.dups != .Group {
			query_enter(q, at, depth + 1) or_return
			child, p := tape.member(q.r, at, string(s), q.dups)
			return true, query_leaf_result(q, at, child, p, to, depth + 1)
		}
	case tape.Index:
		query_enter(q, at, depth + 1) or_return
		child, p := tape.element(q.r, at, int(s))
		return true, query_leaf_result(q, at, child, p, to, depth + 1)
	case tape.All:
		doc := q.r.doc
		if s.limit <= 0 && !dm.limited && doc.partial == nil && doc.ext == nil && node.spelling & tape.CONTAINER_PARTIAL == 0 && leaf.n_ends == 1 {
			query_enter(q, at, depth + 1) or_return
			return true, query_emit_all(q, at, node, dm.ends[leaf.ends])
		}
	}
	return false, nil
}

// Emits every direct child value of a whole, non-tabular container `at` for a single-end unbounded `All` leaf.
// `#no_bounds_check` invariants: `at < len(q.r.doc.nodes)`, `at + node.n <= len(q.r.doc.nodes)`, `doc.partial == nil`,
// `doc.ext == nil`, `node.spelling & CONTAINER_PARTIAL == 0`, and `node.kind` is `.Object` or `.Array`.
@(private = "file", require_results)
query_emit_all :: #force_inline proc "contextless" (q: ^Query, at: tape.Node_Index, node: tape.Node, path: u32) -> runtime.Allocator_Error #no_bounds_check {
	if q.simple_mode {
		return query_emit_all_loop(q, at, node, path, true, true) if node.kind == .Object else query_emit_all_loop(q, at, node, path, true, false)
	}
	return query_emit_all_loop(q, at, node, path, false, true) if node.kind == .Object else query_emit_all_loop(q, at, node, path, false, false)
}

@(private = "file", require_results)
query_emit_all_loop :: #force_inline proc "contextless" (q: ^Query, at: tape.Node_Index, node: tape.Node, path: u32, $SIMPLE, $OBJ: bool) -> runtime.Allocator_Error #no_bounds_check {
	STRIDE :: 2 when OBJ else 1
	nodes := raw_data(q.r.doc.nodes)
	child_n := node.spelling & tape.MAX_CHILDREN
	end := at + tape.Node_Index(node.n)
	if node.n == 1 + STRIDE * u32(child_n) {
		if child_n == 0 {
			return nil
		}
		n := int(child_n)
		v := at + STRIDE
		when SIMPLE {
			query_reserve(q, &q.simple, n) or_return
			raw := (^runtime.Raw_Dynamic_Array)(&q.simple)
			dst := ([^]Query_Simple)(raw.data)[raw.len:]
		} else {
			query_reserve(q, &q.answers, n) or_return
			if 2 * u64(v) < q.last_pos {
				q.unsorted = true
			}
			raw := (^runtime.Raw_Dynamic_Array)(&q.answers)
			dst := ([^]Query_Answer)(raw.data)[raw.len:]
		}
		for j in 0 ..< n {
			when SIMPLE {
				dst[j] = {v, .Found}
			} else {
				dst[j] = {v, path, v, .Found, false}
			}
			v += STRIDE
		}
		raw.len += n
		when !SIMPLE {
			q.last_pos = 2 * u64(v - STRIDE)
		}
		return nil
	}
	for k := at + 1; k < end; {
		when OBJ {
			kn := nodes[k]
			v := k + (tape.Node_Index(kn.n) if kn.kind > .Plain else 1)
		} else {
			v := k
		}
		when SIMPLE {
			query_push(q, &q.simple, Query_Simple{v, .Found}) or_return
		} else {
			query_answer(q, v, path, .Found, 2 * u64(v), 0) or_return
		}
		vn := nodes[v]
		k = v + (tape.Node_Index(vn.n) if vn.kind > .Plain else 1)
	}
	return nil
}

// Fast single-pick visit for non-deep demands (`!q.demand.deep`), avoiding `q.picks` clears/pushes.
// `#no_bounds_check` invariants: `at < len(q.r.doc.nodes)`, `n < len(q.demand.nodes)`, and `!q.demand.deep`.
@(private, require_results)
query_visit_one :: #force_inline proc(q: ^Query, at, owner: tape.Node_Index, n: u32) -> runtime.Allocator_Error #no_bounds_check {
	dm := q.demand
	node := q.r.doc.nodes[at]
	dn := &dm.nodes[n]
	if dn.n_ends > 0 {
		query_ends(q, at, n) or_return
	}
	if dn.n_edges == 0 {
		return nil
	}
	depth := u64(len(q.frames))
	if dn.n_edges == 1 {
		e := dm.edges[dn.edges]
		if !step_enters(e.step, node.kind) {
			return paths_fail(q, dm, e.to, tape.step_refused(node.kind), depth, at, owner, 2 * u64(at), query_answer)
		}
		if q.pending == 0 {
			return nil
		}
		if query_leaf_step(q, at, depth, dn, node) or_return {
			return nil
		}
		query_cut(&q.picks, 0)
		query_push(q, &q.picks, n) or_return
		return query_open(q, at)
	}
	// Multi-name leaf fast path on non-limited objects: look up each `Name` edge directly without pushing a frame or pairs.
	if node.kind == .Object && q.dups != .Group && !dm.limited && dn.n_edges == dn.names {
		all_leaves := true
		for &e in dm.edges[dn.edges:][:dn.n_edges] {
			if leaf := &dm.nodes[e.to]; leaf.n_edges != 0 || leaf.descend != 0 {
				all_leaves = false
				break
			}
		}
		if all_leaves {
			query_enter(q, at, depth + 1) or_return
			for &e in dm.edges[dn.edges:][:dn.n_edges] {
				if name, ok := e.step.(tape.Name); ok {
					child, p := tape.member(q.r, at, string(name), q.dups)
					query_leaf_result(q, at, child, p, e.to, depth + 1) or_return
				}
			}
			return nil
		}
	}
	enters := false
	for &e in dm.edges[dn.edges:][:dn.n_edges] {
		if step_enters(e.step, node.kind) {
			enters = true
		} else {
			paths_fail(q, dm, e.to, tape.step_refused(node.kind), depth, at, owner, 2 * u64(at), query_answer) or_return
		}
	}
	if enters && q.pending != 0 {
		query_cut(&q.picks, 0)
		query_push(q, &q.picks, n) or_return
		return query_open(q, at)
	}
	return nil
}

// Invariants: `at < len(q.r.doc.nodes)` and `q.picks` holds valid indices into compiled `q.demand.nodes`.
@(private, require_results)
query_visit :: #force_inline proc(q: ^Query, at, owner: tape.Node_Index) -> runtime.Allocator_Error #no_bounds_check {
	dm := q.demand
	node := q.r.doc.nodes[at]
	enters := false
	depth := u64(len(q.frames))
	for i := 0; i < len(q.picks); i += 1 {
		n := q.picks[i]
		dn := &dm.nodes[n]
		if dm.deep {
			if to := dn.descend; to != 0 {
				query_pick(q, to) or_return
			}
		}
		query_ends(q, at, n) or_return
		if .Deep in dn.flags {
			enters ||= (dn.names > 0 || .Alls in dn.flags) if node.kind == .Object else (dn.indexes > 0 || .Alls in dn.flags || .Sliced in dn.flags) if node.kind == .Array else false
			continue
		}
		for &e in dm.edges[dn.edges:][:dn.n_edges] {
			if _, descends := e.step.(tape.Descend); descends {
				continue
			}
			if step_enters(e.step, node.kind) {
				enters = true
			} else {
				paths_fail(q, dm, e.to, tape.step_refused(node.kind), depth, at, owner, 2 * u64(at), query_answer) or_return
			}
		}
	}
	if enters && q.pending != 0 {
		return query_open(q, at)
	}
	return nil
}

// Invariants: `at < len(q.r.doc.nodes)` and `q.picks` holds valid indices into compiled `q.demand.nodes`.
@(private = "file", require_results)
query_open :: #force_no_inline proc(q: ^Query, at: tape.Node_Index) -> runtime.Allocator_Error #no_bounds_check {
	depth := u64(len(q.frames)) + 1
	query_enter(q, at, depth) or_return
	dm := q.demand
	r := q.r
	doc := r.doc
	node := doc.nodes[at]
	live, first_pair := u32(len(q.live)), u32(len(q.pairs))
	walks, deep_names := false, false
	if dm.deep && node.kind == .Object && node.spelling & tape.CONTAINER_PARTIAL == 0 && doc.ext == nil && .Held not_in doc.flags && doc.format != nil && .Namespace not_in doc.present {
		for n in q.picks {
			if .Alls in dm.nodes[n].flags {
				walks, deep_names = true, true
				break
			}
		}
	}
	for n in q.picks {
		dn := &dm.nodes[n]
		if .Deep in dn.flags && (deep_names || node.kind == .Array && dn.indexes == 0) {
			if .Alls in dn.flags || node.kind == .Array && .Sliced in dn.flags {
				walks = true
				query_push(q, &q.live, n) or_return
			} else if deep_names && dn.names > 0 {
				query_push(q, &q.live, n) or_return
			}
			continue
		}
		walked := false
		for &e in dm.edges[dn.edges:][:dn.n_edges] {
			if !step_enters(e.step, node.kind) {
				continue
			}
			#partial switch s in e.step {
			case tape.Name:
				if .Deep not_in dn.flags && q.dups != .Group {
					child, p := tape.member(r, at, string(s), q.dups)
					query_take(q, at, child, p, e.to, depth) or_return
					continue
				}
				c, p := tape.named(r, at, string(s))
				for p == .Found {
					_, member, mp := tape.next_child(r, &c, .Group)
					if mp != .Found {
						if mp == .Not_Loaded {
							query_missed(q, at, e.to, .Not_Loaded, depth) or_return
						}
						break
					}
					query_push(q, &q.pairs, Query_Pair{member, e.to}) or_return
				}
				if p != .Found {
					query_missed(q, at, e.to, p, depth) or_return
				}
			case tape.Index:
				child, p := tape.element(r, at, int(s))
				query_take(q, at, child, p, e.to, depth) or_return
			case tape.All, tape.Slice:
				walks, walked = true, true
			}
		}
		if walked {
			query_push(q, &q.live, n) or_return
		}
	}
	f := Query_Frame{at = at, live = live, n_live = u32(len(q.live)) - live, pairs = first_pair, n_pairs = u32(len(q.pairs)) - first_pair, count = -1, walks = walks, deep_names = deep_names, object = node.kind == .Object}
	if node.kind == .Array {
		f.count = tape.child_count(doc, at, node)
	}
	if f.walks {
		c, p, cerr := tape.children(r, at, q.scratch, .Group)
		if cerr != nil {
			return cerr
		}
		if p != .Found {
			f.walks = false
			for n in q.live[f.live:] {
				dn := &dm.nodes[n]
				for &e in dm.edges[dn.edges:][:dn.n_edges] {
					if !step_enters(e.step, node.kind) {
						continue
					}
					#partial switch _ in e.step {
					case tape.All, tape.Slice:
						paths_fail(q, dm, e.to, .Not_Loaded, 0, at, at, 2 * u64(at), query_answer) or_return
					}
				}
			}
		} else {
			f.walk = c
			if !dm.deep && f.n_live == 1 && f.n_pairs == 0 {
				if dn := &dm.nodes[q.live[f.live]]; dn.n_edges == 1 && .Alls in dn.flags && .Bounded not_in dn.flags {
					f.all_only = true
					f.pair_at = dm.edges[dn.edges].to
				}
			}
		}
	}
	pairs := q.pairs[f.pairs:]
	for i in 1 ..< len(pairs) {
		if pairs[i].child < pairs[i - 1].child {
			base_sort.stable_by(pairs, proc(a, b: Query_Pair) -> bool { return a.child < b.child })
			break
		}
	}
	err := query_push(q, &q.frames, f)
	if err != nil && f.walks {
		tape.destroy_children(&f.walk)
	}
	return err
}

@(private = "file", require_results)
query_take :: #force_inline proc(q: ^Query, at, child: tape.Node_Index, p: tape.Presence, to: u32, depth: u64) -> runtime.Allocator_Error {
	if p != .Found {
		return query_missed(q, at, to, p, depth)
	}
	return query_push(q, &q.pairs, Query_Pair{child, to})
}

@(private = "file", require_results)
query_missed :: proc(q: ^Query, at: tape.Node_Index, to: u32, p: tape.Presence, depth: u64) -> runtime.Allocator_Error {
	if p == .Missing {
		return paths_fail(q, q.demand, to, .Missing, depth, at, at, 2 * u64(at + tape.Node_Index(q.r.doc.nodes[at].n)) - 1, query_answer)
	}
	return paths_fail(q, q.demand, to, p, 0, at, at, 2 * u64(at), query_answer)
}

// Invariants: `at < len(q.r.doc.nodes)` and `n < len(q.demand.nodes)` in a compiled `Demand`.
@(private = "file", require_results)
query_ends :: #force_inline proc "contextless" (q: ^Query, at: tape.Node_Index, n: u32) -> runtime.Allocator_Error #no_bounds_check {
	dm := q.demand
	dn := &dm.nodes[n]
	for p in dm.ends[dn.ends:][:dn.n_ends] {
		outcome := tape.Presence.Found if query_holds(q.r.doc, at, dm.paths[p].grain) else .Not_Loaded
		query_answer(q, at, p, outcome, 2 * u64(at), 0) or_return
	}
	return nil
}

// Tight loop over a non-deep walking frame with a single unbounded `All` edge (`f.all_only`), kept out of
// `query_step` so multi-path and deep frames stay lean in registers.
// `#no_bounds_check` invariants: `len(q.frames) > 0`, top frame has `f.all_only && f.walks`, and `!q.demand.deep`.
@(private, require_results)
query_step_all_only :: #force_no_inline proc(q: ^Query) -> runtime.Allocator_Error #no_bounds_check {
	frame_idx := len(q.frames) - 1
	f := &q.frames[frame_idx]
	at := f.at
	to := f.pair_at
	for q.pending != 0 {
		_, child, p := tape.next_child(q.r, &f.walk, .Group)
		if p == .Missing {
			query_close(q)
			return nil
		}
		if p != .Found {
			paths_fail(q, q.demand, to, .Not_Loaded, 0, at, at, 2 * u64(f.walk.next) - 1, query_answer) or_return
			if f.count < 0 {
				query_close(q)
				return nil
			}
			continue
		}
		f.next += 1
		query_visit_one(q, child, at, to) or_return
		if len(q.frames) - 1 != frame_idx {
			return nil
		}
	}
	return nil
}

// Invariants: `len(q.frames) > 0`; top frame's `at`, `live[:n_live]`, and `pairs[:n_pairs]` are in bounds.
// `f.pairs` stays fixed for `query_close`; `f.pair_at` tracks pairs consumed while walking so `query_walked` drains any remainder.
@(private, require_results)
query_step :: proc(q: ^Query) -> runtime.Allocator_Error #no_bounds_check {
	f := &q.frames[len(q.frames) - 1]
	at := f.at
	if !f.walks {
		if f.next == f.n_pairs {
			query_close(q)
			return nil
		}
		pairs := q.pairs[f.pairs:][:f.n_pairs]
		child := pairs[f.next].child
		clear(&q.picks)
		for f.next < f.n_pairs && pairs[f.next].child == child {
			query_push(q, &q.picks, pairs[f.next].to) or_return
			f.next += 1
		}
		return query_visit(q, child, at)
	}
	dm := q.demand
	doc := q.r.doc
	key, child, p := tape.next_child(q.r, &f.walk, .Group)
	past := f.count < 0 && p == .Not_Loaded
	if p == .Missing {
		query_walked(q, f)
		return nil
	}
	index := u64(f.next)
	f.next += 1
	object := f.object
	clear(&q.picks)
	pairs := q.pairs[f.pairs:][:f.n_pairs]
	for p == .Found && f.pair_at < f.n_pairs && pairs[f.pair_at].child == child {
		query_push(q, &q.picks, pairs[f.pair_at].to) or_return
		f.pair_at += 1
	}
	for n in q.live[f.live:][:f.n_live] {
		dn := &dm.nodes[n]
		match_names := f.deep_names && .Deep in dn.flags && dn.names > 0 && p == .Found && query_key_maybe(doc, key, dn.lengths, dn.heads, dn.tails)
		if !match_names && .Alls not_in dn.flags && (object || .Sliced not_in dn.flags) {
			continue
		}
		for &e in dm.edges[dn.edges:][:dn.n_edges] {
			#partial switch s in e.step {
			case tape.Name:
				if !match_names {
					continue
				}
				kt := doc.nodes[key]
				if !tape.text_decodes(kt) && kt.n <= 16 {
					name := string(s)
					if int(kt.n) != len(name) || !tape.raw_key_eq_short(raw_data(doc.src)[kt.lo:], raw_data(name), len(name)) {
						continue
					}
				} else if !tape.key_names(doc.format, doc.src, kt, string(s)) {
					continue
				}
			case tape.All:
				if !all_takes(s.limit, index, object, q.dups) {
					continue
				}
			case tape.Slice:
				if object {
					continue
				}
				if f.count < 0 {
					if index == 0 {
						paths_fail(q, dm, e.to, .Not_Loaded, 0, at, at, 2 * u64(at), query_answer) or_return
					}
					continue
				}
				if f.count == 0 || !slice_takes(s, index, u64(f.count)) {
					continue
				}
			case:
				continue
			}
			if p != .Found {
				paths_fail(q, dm, e.to, .Not_Loaded, 0, at, at, 2 * u64(f.walk.next) - 1, query_answer) or_return
			} else {
				query_pick(q, e.to) or_return
			}
		}
	}
	if past {
		query_walked(q, f)
		return nil
	}
	if p != .Found || len(q.picks) == 0 {
		return nil
	}
	return query_visit(q, child, at)
}

// Invariants: `key < len(doc.nodes)`, `.Held not_in doc.flags`, and `t.lo + u64(t.n) <= u64(len(doc.src))` when undecoded.
@(private = "file")
query_key_maybe :: #force_inline proc "contextless" (doc: ^tape.Document, key: tape.Node_Index, lengths, heads, tails: u64) -> bool #no_bounds_check {
	t := doc.nodes[key]
	if t.kind > .Plain {
		return false
	}
	if tape.text_decodes(t) {
		return true
	}
	return lengths & (u64(1) << (t.n & 63)) != 0 && (t.n == 0 || heads & (u64(1) << (doc.src[t.lo] & 63)) != 0 && tails & (u64(1) << (doc.src[t.lo + u64(t.n) - 1] & 63)) != 0)
}

@(private = "file")
query_walked :: #force_inline proc(q: ^Query, f: ^Query_Frame) {
	if f.pair_at == f.n_pairs {
		query_close(q)
		return
	}
	tape.destroy_children(&f.walk)
	f.walks, f.next = false, f.pair_at
}

@(private = "file")
query_close :: #force_inline proc(q: ^Query) #no_bounds_check {
	n := len(q.frames) - 1
	f := &q.frames[n]
	if f.walks {
		tape.destroy_children(&f.walk)
	}
	query_cut(&q.live, f.live)
	query_cut(&q.pairs, f.pairs)
	query_cut(&q.frames, u32(n))
}
