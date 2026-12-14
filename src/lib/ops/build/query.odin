package build

import "base:runtime"
import base_sort "stury:lib/base/sort"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Post-build `Demand` evaluator over an existing `tape.Document` (whole or partial) through `tape.Reader`, producing
// the same per-path answers in document order as `scan` does over raw input.

// Answers the paths of `demand` over the document of `r`, returning a `.Borrowed` document holding only the answers in
// `allocator` (nodes remain owned by `r.doc`, which must outlive the result). Enforces `opts.dups` as a path read and
// honors `opts.budget` (`depth`, `steps`, `memory`) and `opts.scratch` with no native recursion.
@(require_results)
query :: proc(r: tape.Reader, demand: ^tape.Demand, opts := tape.Options{}, allocator := context.allocator) -> (result: tape.Document, err: tape.Error) {
	if r.doc == nil {
		return {}, tape.Bad_Option{"doc"}
	}
	if demand == nil {
		return {}, tape.Bad_Option{"demand"}
	}
	format := r.doc.format
	path_read_refused(format, opts) or_return
	m: hook.Read_Budget
	a := hook.read_budget(&m, opts, allocator)
	scratch := hook.scratch(opts, a, &m.scratch)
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

@(private)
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

@(private, require_results)
query_reserve :: #force_inline proc "contextless" (q: ^Query, list: ^[dynamic]$T, more: int) -> runtime.Allocator_Error {
	raw := (^runtime.Raw_Dynamic_Array)(list)
	if raw.cap - raw.len >= more {
		return nil
	}
	return query_grow(q, raw, size_of(T), align_of(T), raw.len + more)
}

@(private, require_results)
query_push :: #force_inline proc "contextless" (q: ^Query, list: ^[dynamic]$T, v: T) -> runtime.Allocator_Error #no_bounds_check {
	raw := (^runtime.Raw_Dynamic_Array)(list)
	if raw.len == raw.cap {
		query_grow(q, raw, size_of(T), align_of(T), raw.len + 1) or_return
	}
	([^]T)(raw.data)[raw.len] = v
	raw.len += 1
	return nil
}

@(private, require_results)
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
@(private)
Query_Simple :: struct {
	node:    tape.Node_Index,
	outcome: tape.Presence,
}

#assert(size_of(Query_Simple) == size_of(type_of(tape.Partial{}.answers[0])))
#assert(offset_of(Query_Simple, node) == offset_of(type_of(tape.Partial{}.answers[0]), node))
#assert(offset_of(Query_Simple, outcome) == offset_of(type_of(tape.Partial{}.answers[0]), outcome))

// Answer and its document-order key: at `place`, or just before `place` (`before = true`) for container-close misses.
@(private)
Query_Answer :: struct {
	node:    tape.Node_Index,
	path:    u32,
	place:   tape.Node_Index,
	outcome: tape.Presence,
	before:  bool,
}

#assert(size_of(Query_Answer) == 16)

@(private)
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
	#assert(size_of(Query_Frame) == 104)
}

@(private)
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
	query_zero_u32(q, &q.made, paths) or_return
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
query_zero_u32 :: #force_inline proc "contextless" (q: ^Query, list: ^[dynamic]u32, n: int) -> runtime.Allocator_Error {
	query_cut(list, 0)
	query_reserve(q, list, n) or_return
	query_cut(list, u32(n))
	runtime.mem_zero(raw_data(list^), n * size_of(u32))
	return nil
}

@(private)
query_cut :: #force_inline proc "contextless" (list: ^[dynamic]$T, n: u32) {
	(^runtime.Raw_Dynamic_Array)(list).len = int(n)
}

@(private, require_results)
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

// `pos` encodes document order: `2 * node` at a node, `2 * end - 1` just before `end` (`before = true`).
// Each individual path emits answers in monotonically non-decreasing `pos` order, so once a limited path reaches
// its `limit`, surplus answers are dropped immediately and `q.pending` triggers early stop when all paths settle.
@(private, require_results)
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

@(private)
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
			base_sort.stable_by(answers, query_answer_before)
		}
		paths := len(dm.paths)
		query_zero_u32(q, &q.live, paths) or_return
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
query_answer_before :: proc(a, b: Query_Answer) -> bool {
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

// Marks a pruned columnar row document (`qdoc`) as partial with full root column count `ncols_total`
// and appends any pruned-away `missing_names` to `qdoc.partial` (allocating from arena `balloc`).
@(require_results)
finalize_pruned_row :: proc(
	qdoc: ^tape.Document,
	ncols_total: int,
	missing_names: []string,
	dups: tape.Duplicates,
	balloc: runtime.Allocator,
) -> tape.Error {
	qdoc.nodes[0].spelling = (qdoc.nodes[0].spelling & tape.CONTAINER_STYLE) | tape.CONTAINER_PARTIAL | u16(min(ncols_total, int(tape.MAX_CHILDREN)))
	if ncols_total >= int(tape.MAX_CHILDREN) {
		if len(qdoc.counts) > 0 && qdoc.counts[0].node == tape.ROOT {
			qdoc.counts[0].count = u32(ncols_total)
		} else {
			need_n := len(qdoc.counts) + 1
			craw, cerr := tape.alloc_exact(need_n * size_of(tape.Child_Count), align_of(tape.Child_Count), balloc)
			if cerr != nil { return cerr }
			new_counts := ([^]tape.Child_Count)(raw_data(craw))[:need_n]
			new_counts[0] = {node = tape.ROOT, count = u32(ncols_total)}
			copy(new_counts[1:], qdoc.counts)
			qdoc.counts = new_counts
		}
	}
	if len(missing_names) > 0 {
		old := qdoc.partial
		paths := max(len(old.starts) - 1, 0) if old != nil else 0
		old_answers := old.answers if old != nil else nil
		old_kept := old.kept if old != nil else nil
		old_missing := old.missing if old != nil else nil
		old_names := old.names if old != nil else nil
		use_dups := old.dups if old != nil else dups
		facts := old.facts if old != nil else true
		max_names := int(max(u32)) when size_of(int) > 4 else max(int)
		add_bytes := 0
		for m in missing_names {
			if len(m) > max_names - add_bytes {
				return .Out_Of_Memory
			}
			add_bytes += len(m)
		}
		if len(old_names) > max_names - add_bytes {
			return .Out_Of_Memory
		}
		p, perr := tape.partial_block(
			paths,
			len(old_answers),
			len(old_kept),
			len(missing_names) + len(old_missing),
			add_bytes + len(old_names),
			use_dups,
			balloc,
		)
		if perr != nil { return perr }
		p.facts = facts
		if old != nil {
			copy(p.starts, old.starts)
			copy(p.answers, old_answers)
			copy(p.kept, old_kept)
		}
		nw := 0
		for m, i in missing_names {
			copy(p.names[nw:], m)
			p.missing[i] = {node = tape.ROOT, lo = u32(nw), n = u32(len(m))}
			nw += len(m)
		}
		if len(old_missing) > 0 {
			copy(p.names[nw:], old_names)
			for om, i in old_missing {
				p.missing[len(missing_names) + i] = {node = om.node, lo = om.lo + u32(nw), n = om.n}
			}
		}
		qdoc.partial = p
	}
	return nil
}

// Reports whether already-decoded columnar batch columns (`loaded`, nil meaning all columns) cover `want`.
keep_cols_covered :: proc "contextless" (loaded: []bool, want: []bool, want_all: bool) -> bool {
	if loaded == nil {
		return true
	}
	if want_all || len(loaded) != len(want) {
		return false
	}
	for w, i in want {
		if w && !loaded[i] {
			return false
		}
	}
	return true
}

// Projects top-level row `demand` onto a columnar schema of `len(keep_cols)` columns.
// Marks columns with invalid UTF-8 names (via `col_invalid_utf8`) and matching `tape.Name` steps (via `col_equals`)
// in `keep_cols`, collects unmatched demanded names in `missing_names`, and returns `all_cols = true` when every
// column must be kept (or when demand uses a non-Name step / deep descent).
@(require_results)
analyze_row_demand :: proc(
	demand: ^tape.Demand,
	ctx: $C,
	keep_cols: []bool,
	missing_names: ^[dynamic]string,
	$col_invalid_utf8: proc "contextless" (ctx: C, ci: int) -> bool,
	$col_equals: proc "contextless" (ctx: C, ci: int, name: string) -> bool,
) -> (all_cols: bool, err: tape.Error) {
	clear(missing_names)
	ncols := len(keep_cols)
	if demand == nil || len(demand.nodes) == 0 || demand.deep {
		for i in 0 ..< ncols { keep_cols[i] = true }
		return true, nil
	}
	root := &demand.nodes[0]
	if root.n_ends > 0 || root.descend != 0 {
		for i in 0 ..< ncols { keep_cols[i] = true }
		return true, nil
	}
	for ci in 0 ..< ncols {
		if col_invalid_utf8(ctx, ci) {
			keep_cols[ci] = true
		}
	}
	if root.n_edges == 0 {
		for k in keep_cols {
			if !k {
				return false, nil
			}
		}
		return true, nil
	}
	for ei in root.edges ..< root.edges + root.n_edges {
		e := demand.edges[ei]
		if name, is_name := e.step.(tape.Name); is_name {
			sname := string(name)
			matched := false
			for ci in 0 ..< ncols {
				if col_equals(ctx, ci, sname) {
					keep_cols[ci] = true
					matched = true
				}
			}
			if !matched {
				seen := false
				for prev in missing_names^ {
					if prev == sname {
						seen = true
						break
					}
				}
				if !seen {
					if _, aerr := append(missing_names, sname); aerr != nil {
						return false, aerr
					}
				}
			}
		} else {
			for i in 0 ..< ncols { keep_cols[i] = true }
			clear(missing_names)
			return true, nil
		}
	}
	for k in keep_cols {
		if !k {
			return false, nil
		}
	}
	clear(missing_names)
	return true, nil
}
