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
	simple_mode := len(demand.paths) == 1 && !demand.deep
	q := Query{
		r           = r,
		demand      = demand,
		allocator   = a,
		scratch     = scratch,
		ctx         = context,
		room        = &room,
		budget      = &m.main if opts.budget.memory != 0 else nil,
		most        = tape.read_depth(opts),
		steps       = opts.budget.steps,
		pending     = -1,
		dups        = dups,
		simple_mode = simple_mode,
	}
	if simple_mode {
		room_list(&q.simple, room.answers[:], scratch)
	} else {
		room_list(&q.answers, room.answers[:], scratch)
	}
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
	r:           tape.Reader,
	demand:      ^tape.Demand,
	answers:     [dynamic]Query_Answer,
	simple:      [dynamic]Query_Simple, // used instead of `answers` when `simple_mode`
	frames:      [dynamic]Query_Frame,
	live:        [dynamic]u32,
	picks:       [dynamic]u32,
	pairs:       [dynamic]Query_Pair,
	made:        [dynamic]u32,
	allocator:   runtime.Allocator,
	scratch:     runtime.Allocator,
	ctx:         runtime.Context,
	room:        ^Query_Room,
	budget:      ^hook.Memory_Budget,
	most:        u64,
	steps:       u64,
	opened:      u64,
	last_pos:    u64,
	pending:     int, // limited paths still below `limit` when every path is limited, else -1
	over:        tape.Error,
	dups:        tape.Duplicates,
	unsorted:    bool,
	simple_mode: bool, // `len(demand.paths) == 1 && !demand.deep`
}

// Raw byte arrays keep `Query_Room` padding-free so `room: Query_Room = ---` is not zeroed on entry.
@(private = "file")
Query_Room :: struct #align (16) {
	answers: [256 * size_of(Query_Answer)]u8,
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
query_reserve :: #force_inline proc "contextless" (q: ^Query, list: ^[dynamic]$T, more: int) -> runtime.Allocator_Error {
	raw := (^runtime.Raw_Dynamic_Array)(list)
	if raw.cap - raw.len >= more {
		return nil
	}
	return query_grow(q, raw, size_of(T), align_of(T), raw.len + more)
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
	cur_cap := list.cap
	in_room := query_in_room(q, list.data)
	doubled := 2 * cur_cap if cur_cap <= max_items / 2 else max_items
	want := min(max(doubled, 8, least), max_items)
	if q.budget == nil && (size == size_of(Query_Answer) || size == size_of(Query_Simple)) && cur_cap < 65_536 && cur_cap <= max_items / 4 {
		want = min(max(4 * cur_cap, want), max_items)
	}
	want = budget_grow_cap(q.budget, want, least, 0 if in_room else cur_cap, max_items, size)
	data, got, err := alloc_backoff(nil if in_room else list.data, cur_cap, want, least, size, align, list.allocator)
	if err != nil {
		return err
	}
	if len(data) < got * size {
		if in_room {
			runtime.mem_free_bytes(data, list.allocator)
		} else {
			list.data, list.cap = raw_data(data), len(data) / size
		}
		return .Out_Of_Memory
	}
	if in_room && list.len > 0 {
		runtime.mem_copy_non_overlapping(raw_data(data), list.data, list.len * size)
	}
	list.data, list.cap = raw_data(data), got
	return nil
}

// Direct 8-byte answer layout for single-path non-deep queries (`simple_mode`), matching `tape.Partial.answers`.
@(private = "file")
Query_Simple :: struct {
	node:    tape.Node_Index,
	outcome: tape.Presence,
}

#assert(size_of(Query_Simple) == size_of(type_of(tape.Partial{}.answers[0])))
#assert(offset_of(Query_Simple, node) == offset_of(type_of(tape.Partial{}.answers[0]), node))
#assert(offset_of(Query_Simple, outcome) == offset_of(type_of(tape.Partial{}.answers[0]), outcome))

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
	pairs, n_pairs, pair_at: u32, // when `all_only`, `n_pairs == 0` and `pair_at` holds the single unbounded `All` target
	next:                    u32,
	walks:                   bool,
	deep_names:              bool, // `.Deep` `Name` edges matched inline during `walk`
	object:                  bool,
	all_only:                bool, // `!dm.deep && walks && n_live == 1 && n_pairs == 0` with one unbounded `All` edge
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
	if !dm.deep {
		query_root_fast(q, at) or_return
	} else {
		query_push(q, &q.picks, 0) or_return
		query_visit(q, at, tape.NO_NODE) or_return
	}
	for len(q.frames) > 0 && q.pending != 0 {
		if !dm.deep && q.frames[len(q.frames) - 1].all_only {
			query_step_all_only(q) or_return
		} else {
			query_step(q) or_return
		}
	}
	return nil
}

@(private = "file", require_results)
query_root_fast :: #force_no_inline proc(q: ^Query, at: tape.Node_Index) -> runtime.Allocator_Error {
	return query_visit_one(q, at, tape.NO_NODE, 0)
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
			if p == .Found {
				return true, query_ends(q, child, to)
			}
			return true, query_missed(q, at, to, p, depth + 1)
		}
	case tape.Index:
		query_enter(q, at, depth + 1) or_return
		child, p := tape.element(q.r, at, int(s))
		if p == .Found {
			return true, query_ends(q, child, to)
		}
		return true, query_missed(q, at, to, p, depth + 1)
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
	nodes := raw_data(q.r.doc.nodes)
	child_n := node.spelling & tape.MAX_CHILDREN
	end := at + tape.Node_Index(node.n)
	if q.simple_mode {
		if node.kind == .Object {
			if node.n == 1 + 2 * u32(child_n) {
				if child_n == 0 {
					return nil
				}
				n := int(child_n)
				query_reserve(q, &q.simple, n) or_return
				raw := (^runtime.Raw_Dynamic_Array)(&q.simple)
				dst := ([^]Query_Simple)(raw.data)[raw.len:]
				v := at + 2
				for j in 0 ..< n {
					dst[j] = {v, .Found}
					v += 2
				}
				raw.len += n
				return nil
			}
			for k := at + 1; k < end; {
				v := k + 1
				query_push(q, &q.simple, Query_Simple{v, .Found}) or_return
				vn := nodes[v]
				k = v + (tape.Node_Index(vn.n) if vn.kind > .Plain else 1)
			}
			return nil
		}
		if node.n == 1 + u32(child_n) {
			if child_n == 0 {
				return nil
			}
			n := int(child_n)
			query_reserve(q, &q.simple, n) or_return
			raw := (^runtime.Raw_Dynamic_Array)(&q.simple)
			dst := ([^]Query_Simple)(raw.data)[raw.len:]
			v := at + 1
			for j in 0 ..< n {
				dst[j] = {v, .Found}
				v += 1
			}
			raw.len += n
			return nil
		}
		for v := at + 1; v < end; {
			query_push(q, &q.simple, Query_Simple{v, .Found}) or_return
			vn := nodes[v]
			v += tape.Node_Index(vn.n) if vn.kind > .Plain else 1
		}
		return nil
	}
	if node.kind == .Object {
		if node.n == 1 + 2 * u32(child_n) {
			if child_n == 0 {
				return nil
			}
			n := int(child_n)
			query_reserve(q, &q.answers, n) or_return
			first_pos := 2 * u64(at + 2)
			if first_pos < q.last_pos {
				q.unsorted = true
			}
			raw := (^runtime.Raw_Dynamic_Array)(&q.answers)
			dst := ([^]Query_Answer)(raw.data)[raw.len:]
			v := at + 2
			for j in 0 ..< n {
				dst[j] = {v, path, v, .Found, false}
				v += 2
			}
			raw.len += n
			q.last_pos = 2 * u64(v - 2)
			return nil
		}
		for k := at + 1; k < end; {
			v := k + 1
			query_answer(q, v, path, .Found, 2 * u64(v), 0) or_return
			vn := nodes[v]
			k = v + (tape.Node_Index(vn.n) if vn.kind > .Plain else 1)
		}
		return nil
	}
	if node.n == 1 + u32(child_n) {
		if child_n == 0 {
			return nil
		}
		n := int(child_n)
		query_reserve(q, &q.answers, n) or_return
		first_pos := 2 * u64(at + 1)
		if first_pos < q.last_pos {
			q.unsorted = true
		}
		raw := (^runtime.Raw_Dynamic_Array)(&q.answers)
		dst := ([^]Query_Answer)(raw.data)[raw.len:]
		v := at + 1
		for j in 0 ..< n {
			dst[j] = {v, path, v, .Found, false}
			v += 1
		}
		raw.len += n
		q.last_pos = 2 * u64(v - 1)
		return nil
	}
	for v := at + 1; v < end; {
		query_answer(q, v, path, .Found, 2 * u64(v), 0) or_return
		vn := nodes[v]
		v += tape.Node_Index(vn.n) if vn.kind > .Plain else 1
	}
	return nil
}

// Fast single-pick visit for non-deep demands (`!q.demand.deep`), avoiding `q.picks` clears/pushes.
// `#no_bounds_check` invariants: `at < len(q.r.doc.nodes)`, `n < len(q.demand.nodes)`, and `!q.demand.deep`.
@(private = "file", require_results)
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
					if p == .Found {
						query_ends(q, child, e.to) or_return
					} else {
						query_missed(q, at, e.to, p, depth + 1) or_return
					}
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

// Tight loop over a non-deep walking frame with a single unbounded `All` edge (`f.all_only`), kept out of
// `query_step` so multi-path and deep frames stay lean in registers.
// `#no_bounds_check` invariants: `len(q.frames) > 0`, top frame has `f.all_only && f.walks`, and `!q.demand.deep`.
@(private = "file", require_results)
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
	if q.simple_mode {
		return query_push(q, &q.simple, Query_Simple{node, outcome})
	}
	if q.demand.deep {
		if pos < q.last_pos {
			q.unsorted = true
		}
		q.last_pos = pos
	}
	return query_push(q, &q.answers, Query_Answer{node, path, tape.Node_Index((pos + 1) / 2), outcome, pos & 1 != 0})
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
	doc := q.r.doc
	x: ^tape.Partial
	if q.simple_mode {
		live := len(q.simple)
		x = tape.partial_block(1, live, 0, 0, 0, q.dups, q.allocator) or_return
		x.starts[1] = u32(live)
		if live > 0 {
			runtime.mem_copy_non_overlapping(raw_data(x.answers), raw_data(q.simple), live * size_of(Query_Simple))
		}
	} else {
		dm := q.demand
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
		x = tape.partial_block(paths, live, 0, 0, 0, q.dups, q.allocator) or_return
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
		if raw.data != nil && !query_in_room(q, raw.data) {
			runtime.mem_free_with_size(raw.data, raw.cap * size_of(T), raw.allocator)
		}
	}
	free_list(q, &q.answers)
	free_list(q, &q.simple)
	free_list(q, &q.frames)
	free_list(q, &q.live)
	free_list(q, &q.picks)
	free_list(q, &q.pairs)
	free_list(q, &q.made)
}
