package build

import "base:runtime"
import "core:slice"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Post-build `Demand` evaluator over an existing `tape.Document` (whole or partial) through `tape.Reader`, producing
// the same per-path answers in document order as `scan` does over raw input.

// Answers the paths of `demand` over the document of `r`, returning a `.Borrowed` document holding only the answers in
// `allocator` (nodes remain owned by `r.doc`, which must outlive the result). Enforces `opts.dups` as a path read and
// honors `opts.budget` (`depth`, `steps`, `memory`) and `opts.scratch` with no native recursion.
@(require_results)
query :: proc(r: tape.Reader, demand: ^tape.Demand, opts := tape.Options{}, allocator := context.allocator) -> (result: tape.Document, err: tape.Error) {
	format := r.doc.format
	path_read_refused(format, opts) or_return
	m: hook.Read_Budget
	a := hook.read_budget(&m, opts, allocator)
	scratch_local: hook.Memory_Budget
	scratch := hook.scratch(opts, a, &scratch_local)
	room: Query_Room = ---
	dups := tape.read_dups(format, opts.dups) if format != nil else (opts.dups if opts.dups != .Default else .Last)
	q := Query{r = r, demand = demand, allocator = a, scratch = scratch, ctx = context, room = &room, most = tape.read_depth(opts), steps = opts.budget.steps, pending = -1, dups = dups}
	room_list(&q.answers, room.answers[:], scratch)
	room_list(&q.frames, room.frames[:], scratch)
	room_list(&q.live, room.live[:], scratch)
	room_list(&q.picks, room.picks[:], scratch)
	room_list(&q.pairs, room.pairs[:], scratch)
	room_list(&q.made, room.made[:], scratch)
	defer query_free(&q)
	e := query_walk(&q)
	if e == nil {
		result, e = query_document(&q)
	}
	if e != nil {
		return {}, q.over if q.over != nil else hook.memory_budget_error(&m.main, e)
	}
	result.allocator = allocator
	return
}

@(private = "file")
Query :: struct {
	r:         tape.Reader,
	demand:    ^tape.Demand,
	answers:   [dynamic]Query_Answer,
	frames:    [dynamic]Query_Frame,
	live:      [dynamic]u32,
	picks:     [dynamic]u32,
	pairs:     [dynamic]Query_Pair,
	made:      [dynamic]u32,
	allocator: runtime.Allocator,
	scratch:   runtime.Allocator,
	ctx:       runtime.Context,
	room:      ^Query_Room,
	most:      u64,
	steps:     u64,
	opened:    u64,
	pending:   int, // limited paths still below `limit` when every path is limited, else -1
	over:      tape.Error,
	dups:      tape.Duplicates,
	unsorted:  bool,
}

// Raw byte arrays keep `Query_Room` padding-free so `room: Query_Room = ---` is not zeroed on entry.
@(private = "file")
Query_Room :: struct #align (16) {
	answers: [32 * size_of(Query_Answer)]u8,
	frames:  [8 * size_of(Query_Frame)]u8,
	live:    [32 * size_of(u32)]u8,
	picks:   [32 * size_of(u32)]u8,
	pairs:   [32 * size_of(Query_Pair)]u8,
	made:    [32 * size_of(u32)]u8,
}

#assert(offset_of(Query_Room, frames) % align_of(Query_Frame) == 0 && offset_of(Query_Room, live) % align_of(u32) == 0 && offset_of(Query_Room, picks) % align_of(u32) == 0 && offset_of(Query_Room, pairs) % align_of(Query_Pair) == 0 && offset_of(Query_Room, made) % align_of(u32) == 0)

@(private = "file")
room_list :: proc "contextless" (list: ^[dynamic]$T, room: []u8, allocator: runtime.Allocator) {
	(^runtime.Raw_Dynamic_Array)(list)^ = {data = raw_data(room), len = 0, cap = len(room) / size_of(T), allocator = allocator}
}

@(private = "file")
query_in_room :: #force_inline proc "contextless" (q: ^Query, p: rawptr) -> bool {
	return uintptr(p) - uintptr(q.room) < size_of(Query_Room)
}

@(private = "file", require_results)
query_push :: #force_inline proc "contextless" (q: ^Query, list: ^[dynamic]$T, v: T) -> runtime.Allocator_Error #no_bounds_check {
	raw := (^runtime.Raw_Dynamic_Array)(list)
	if raw.len == raw.cap {
		query_grow(q, raw, size_of(T), align_of(T), raw.len + 1) or_return
	}
	([^]T)(raw.data)[raw.len] = v
	raw.len += 1
	return nil
}

@(private = "file", require_results)
query_pick :: #force_inline proc "contextless" (q: ^Query, n: u32) -> runtime.Allocator_Error {
	for p in q.picks {
		if p == n {
			return nil
		}
	}
	return query_push(q, &q.picks, n)
}

@(private = "file", cold, require_results)
query_grow :: #force_no_inline proc "contextless" (q: ^Query, list: ^runtime.Raw_Dynamic_Array, size, align, least: int) -> runtime.Allocator_Error {
	max_items := max(int) / size
	when size_of(int) > 4 {
		max_items = min(max_items, int(max(u32)))
	}
	if least > max_items || list.allocator.procedure == nil {
		return .Out_Of_Memory
	}
	context = q.ctx
	doubled := 2 * list.cap if list.cap <= max_items / 2 else max_items
	want := min(max(doubled, 8, least), max_items)
	need := want * size
	in_room := query_in_room(q, list.data)
	data, _, err := alloc_backoff(nil if in_room else list.data, list.cap, want, want, size, align, list.allocator)
	if err != nil {
		return err
	}
	if len(data) < need {
		if in_room {
			runtime.mem_free_bytes(data, list.allocator)
		} else {
			list.data, list.cap = raw_data(data), len(data) / size
		}
		return .Out_Of_Memory
	}
	if in_room {
		runtime.mem_copy_non_overlapping(raw_data(data), list.data, list.len * size)
	}
	list.data, list.cap = raw_data(data), want
	return nil
}

// Answer and its document-order key: at `place`, or just before `place` (`before = true`) for container-close misses.
@(private = "file")
Query_Answer :: struct {
	node:    tape.Node_Index,
	path:    u32,
	place:   tape.Node_Index,
	outcome: tape.Presence,
	before:  bool,
}

#assert(size_of(Query_Answer) == 16)

@(private = "file")
Query_Frame :: struct {
	walk:                    tape.Children,
	count:                   int, // array length, or -1 when unknown on a partial document
	at:                      tape.Node_Index,
	live, n_live:            u32,
	pairs, n_pairs, pair_at: u32,
	next:                    u32,
	walks:                   bool,
	deep_names:              bool, // `.Deep` `Name` edges matched inline during `walk`
	object:                  bool,
}

when size_of(int) == 8 {
	#assert(size_of(Query_Frame) == 128)
}

@(private = "file")
Query_Pair :: struct {
	child: tape.Node_Index,
	to:    u32,
}

@(private = "file", require_results)
query_walk :: proc(q: ^Query) -> runtime.Allocator_Error {
	dm := q.demand
	if len(dm.paths) == 0 {
		return nil
	}
	if dm.limited {
		query_init_limits(q) or_return
	}
	at, p := tape.root(q.r)
	if p != .Found {
		for x in 0 ..< len(dm.paths) {
			query_answer(q, tape.NO_NODE, u32(x), p, 0, 0) or_return
		}
		return nil
	}
	query_push(q, &q.picks, 0) or_return
	query_visit(q, at, tape.NO_NODE) or_return
	for len(q.frames) > 0 && q.pending != 0 {
		query_step(q) or_return
	}
	return nil
}

@(private = "file", cold, require_results)
query_init_limits :: #force_no_inline proc "contextless" (q: ^Query) -> runtime.Allocator_Error {
	paths := len(q.demand.paths)
	if paths > cap(q.made) {
		query_grow(q, (^runtime.Raw_Dynamic_Array)(&q.made), size_of(u32), align_of(u32), paths) or_return
	}
	query_cut(&q.made, u32(paths))
	runtime.mem_zero(raw_data(q.made), paths * size_of(u32))
	all_limited := true
	for p in q.demand.paths {
		if p.limit == 0 {
			all_limited = false
			break
		}
	}
	q.pending = paths if all_limited else -1
	return nil
}

@(private = "file", require_results)
query_enter :: #force_inline proc "contextless" (q: ^Query, at: tape.Node_Index, depth: u64) -> runtime.Allocator_Error {
	if depth > q.most || q.steps != 0 && q.opened >= q.steps {
		return query_spent(q, at, .Depth if depth > q.most else .Steps)
	}
	q.opened += 1
	return nil
}

// Records the budget failure in `q.over` and returns `.Out_Of_Memory` as an unwind sentinel.
@(private = "file", cold, require_results)
query_spent :: #force_no_inline proc "contextless" (q: ^Query, at: tape.Node_Index, kind: tape.Budget_Kind) -> runtime.Allocator_Error {
	q.over = tape.Exceeded{at = q.r.doc.nodes[at].lo, kind = kind}
	return .Out_Of_Memory
}

// Invariants: `at < len(q.r.doc.nodes)` and `q.picks` holds valid indices into compiled `q.demand.nodes`.
@(private = "file", require_results)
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
		}
	}
	pairs := q.pairs[f.pairs:]
	for i in 1 ..< len(pairs) {
		if pairs[i].child < pairs[i - 1].child {
			slice.stable_sort_by(pairs, query_pair_before)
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

@(private = "file")
query_cut :: #force_inline proc "contextless" (list: ^[dynamic]$T, n: u32) {
	(^runtime.Raw_Dynamic_Array)(list).len = int(n)
}

@(private = "file")
query_pair_before :: proc(a, b: Query_Pair) -> bool {
	return a.child < b.child
}

// Invariants: `len(q.frames) > 0`; top frame's `at`, `live[:n_live]`, and `pairs[:n_pairs]` are in bounds.
// `f.pairs` stays fixed for `query_close`; `f.pair_at` tracks pairs consumed while walking so `query_walked` drains any remainder.
@(private = "file", require_results)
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
		query_walked(f)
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
		for &e in dm.edges[dn.edges:][:dn.n_edges] {
			#partial switch s in e.step {
			case tape.Name:
				if !match_names || !tape.key_names(doc.format, doc.src, doc.nodes[key], string(s)) {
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
		query_walked(f)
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
query_walked :: proc(f: ^Query_Frame) {
	tape.destroy_children(&f.walk)
	f.walks, f.next = false, f.pair_at
}

@(private = "file")
query_close :: proc(q: ^Query) {
	f := pop(&q.frames)
	if f.walks {
		tape.destroy_children(&f.walk)
	}
	query_cut(&q.live, f.live)
	query_cut(&q.pairs, f.pairs)
}

// `pos` encodes document order: `2 * node` at a node, `2 * end - 1` just before `end` (`before = true`).
// Each individual path emits answers in monotonically non-decreasing `pos` order, so once a limited path reaches
// its `limit`, surplus answers are dropped immediately and `q.pending` triggers early stop when all paths settle.
@(private = "file", require_results)
query_answer :: #force_inline proc "contextless" (q: ^Query, node: tape.Node_Index, path: u32, outcome: tape.Presence, pos: u64, _: u32) -> runtime.Allocator_Error #no_bounds_check {
	if len(q.made) > 0 {
		if limit := q.demand.paths[path].limit; limit > 0 {
			if q.made[path] >= limit {
				return nil
			}
			q.made[path] += 1
			if q.made[path] == limit && q.pending > 0 {
				q.pending -= 1
			}
		}
	}
	a := Query_Answer{node, path, tape.Node_Index((pos + 1) / 2), outcome, pos & 1 != 0}
	if n := len(q.answers); n > 0 && query_answer_before(a, q.answers[n - 1]) {
		q.unsorted = true
	}
	return query_push(q, &q.answers, a)
}

@(private = "file")
query_holds :: #force_inline proc "contextless" (doc: ^tape.Document, at: tape.Node_Index, grain: tape.Grain) -> bool {
	return doc.partial == nil || query_partial_holds(doc, at, grain)
}

// Invariant: `at` is a valid node in `doc.nodes` with `at + doc.nodes[at].n <= len(doc.nodes)`.
@(private = "file", cold)
query_partial_holds :: #force_no_inline proc "contextless" (doc: ^tape.Document, at: tape.Node_Index, grain: tape.Grain) -> bool #no_bounds_check {
	node := doc.nodes[at]
	if node.kind != .Array && node.kind != .Object {
		return true
	}
	switch grain {
	case .Whole:
		for k in at ..< at + tape.Node_Index(node.n) {
			if t := doc.nodes[k]; t.kind > .Plain && t.spelling & tape.CONTAINER_PARTIAL != 0 {
				return false
			}
		}
	case .Keys:
		return node.spelling & tape.CONTAINER_PARTIAL == 0 || node.kind == .Array && tape.child_count(doc, at, node) >= 0
	case .Exists:
	}
	return true
}

@(private = "file", require_results)
query_document :: proc(q: ^Query) -> (result: tape.Document, err: runtime.Allocator_Error) {
	dm := q.demand
	doc := q.r.doc
	answers := q.answers[:]
	if q.unsorted {
		slice.stable_sort_by(answers, proc(a, b: Query_Answer) -> bool { return query_answer_before(a, b) })
	}
	paths := len(dm.paths)
	if paths > cap(q.live) {
		query_grow(q, (^runtime.Raw_Dynamic_Array)(&q.live), size_of(u32), align_of(u32), paths) or_return
	}
	query_cut(&q.live, u32(paths))
	runtime.mem_zero(raw_data(q.live), paths * size_of(u32))
	kept := q.live[:]
	live := 0
	for a in answers {
		if limit := dm.paths[a.path].limit; limit == 0 || kept[a.path] < limit {
			kept[a.path] += 1
			live += 1
		}
	}
	x := tape.partial_block(paths, live, 0, 0, 0, q.dups, q.allocator) or_return
	for p in 0 ..< paths {
		x.starts[p + 1] = x.starts[p] + kept[p]
	}
	copy(kept, x.starts[:paths])
	for a in answers {
		if kept[a.path] < x.starts[a.path + 1] {
			x.answers[kept[a.path]] = {a.node, a.outcome}
			kept[a.path] += 1
		}
	}
	if src := doc.partial; src != nil {
		x.kept, x.missing, x.names, x.dups, x.facts = src.kept, src.missing, src.names, src.dups, src.facts
	} else {
		x.facts = true
	}
	result = doc^
	result.partial = x
	result.flags = result.flags - {.Owns_Src, .Mapped_Nodes} + {.Borrowed}
	return result, nil
}

@(private = "file")
query_answer_before :: proc "contextless" (a, b: Query_Answer) -> bool {
	return a.place < b.place || a.place == b.place && a.before && !b.before
}

@(private = "file")
query_free :: proc(q: ^Query) {
	for &f in q.frames {
		if f.walks {
			tape.destroy_children(&f.walk)
		}
	}
	free_list :: #force_inline proc(q: ^Query, list: ^[dynamic]$T) {
		raw := (^runtime.Raw_Dynamic_Array)(list)
		if !query_in_room(q, raw.data) {
			runtime.mem_free_with_size(raw.data, raw.cap * size_of(T), raw.allocator)
		}
	}
	free_list(q, &q.answers)
	free_list(q, &q.frames)
	free_list(q, &q.live)
	free_list(q, &q.picks)
	free_list(q, &q.pairs)
	free_list(q, &q.made)
}
