package sq

import "stury:lib/query"

// Join clauses: equality-conjunct recognition over `query.Hash_Index` with deterministic
// left-then-right output order, nested-loop fallback for lateral/non-equi joins, and
// outer-join unmatched handling (right bindings bound to absent).

@(private)
Join_Cache :: struct {
	h:               ^query.Heap,
	clause:          ^Clause,
	hashable:        bool,
	single_eq:       bool,
	has_pattern_key: bool,
	index:           query.Hash_Index,
	probe_key_expr:  ^Expr,
}

@(private = "file")
join_cache_safe_visit :: proc(e: ^Expr, user: rawptr) -> Walk_Action {
	allowed := (^[]int)(user)^
	#partial switch e.kind {
	case .Ident:
		if e.is_builtin {
			return .Continue if (e.host == .Args || e.host == .Sources) else .Stop
		}
		return .Continue if slot_in_set(e.slot, allowed) else .Stop
	case .Call:
		if !e.call_is_builtin { return .Stop }
		#partial switch e.call_builtin {
		case .Loc, .Source_Format, .Search, .Raw, .Uuid_V7, .Invalid:
			return .Stop
		}
	}
	return .Continue
}

// True when `e` can build a per-clause join index that stays valid across record evaluations:
// no record-local slots (unless allowed) and no per-record `input`/`inputs` host reads.
@(private)
join_expr_cache_safe :: proc(e: ^Expr, allowed_slots: []int) -> bool {
	slots := allowed_slots
	return expr_walk(e, join_cache_safe_visit, &slots, 1024) == .Done
}

@(private = "file")
collect_pure_top_slots :: proc(prog: ^Program, out: ^[dynamic]int) -> bool {
	if prog == nil { return true }
	for &d in prog.decls {
		#partial switch d.kind {
		case .Source:
			if d.slot >= 0 {
				if _, err := append(out, d.slot); err != nil { return false }
			}
		case .Let:
			if !join_expr_cache_safe(d.expr, out[:]) { continue }
			if d.pattern != nil && d.pattern.kind != .Bind {
				if !collect_pattern_slots(d.pattern, out) { return false }
			} else if d.slot >= 0 {
				if _, err := append(out, d.slot); err != nil { return false }
			}
		}
	}
	return true
}

@(private)
join_cache_destroy :: proc(c: ^Join_Cache) {
	if c == nil { return }
	if c.h != nil {
		query.hash_index_destroy(&c.index)
		free(c, query.heap_allocator(c.h))
	}
}

@(private)
slot_in_set :: proc(slot: int, set: []int) -> bool {
	for s in set {
		if s == slot { return true }
	}
	return false
}

@(private = "file")
expr_uses_slot_visit :: proc(e: ^Expr, user: rawptr) -> Walk_Action {
	set := (^[]int)(user)^
	if e.kind == .Ident && !e.is_builtin && slot_in_set(e.slot, set) {
		return .Stop
	}
	return .Continue
}

@(private)
expr_uses_slot_set :: proc(e: ^Expr, set: []int) -> bool {
	if e == nil || len(set) == 0 { return false }
	s := set
	return expr_walk(e, expr_uses_slot_visit, &s, 1024) != .Done
}

@(private = "file")
join_key_expr_safe :: proc(e: ^Expr) -> bool {
	if e == nil { return false }
	#partial switch e.kind {
	case .Absent, .Null, .Bool, .Int, .Float, .String, .Ident:
		return true
	case .Opt_Member:
		return join_key_expr_safe(e.base)
	}
	return false
}

@(private)
collect_eq_conjuncts :: proc(e: ^Expr, out: ^[dynamic]^Expr, after_and := false) {
	if e == nil { return }
	if e.kind == .Binary {
		if e.op == .And {
			collect_eq_conjuncts(e.a, out, after_and)
			collect_eq_conjuncts(e.b, out, true)
			return
		}
		if e.op == .Eq {
			if !after_and || (join_key_expr_safe(e.a) && join_key_expr_safe(e.b)) {
				append(out, e)
			}
		}
	}
}

@(private)
find_join_cache :: proc(st: ^For_Row_State, cl: ^Clause) -> ^Join_Cache {
	for c in st.join_caches {
		if c.clause == cl { return c }
	}
	if st.ctx.run != nil {
		for c in st.ctx.run.join_caches {
			if c.clause == cl { return c }
		}
	}
	return nil
}

@(private)
make_join_cache_sentinel :: proc(st: ^For_Row_State, cl: ^Clause) -> (cache: ^Join_Cache, status: query.Status) {
	ctx := st.ctx
	alloc := query.heap_allocator(ctx.h)
	c := new(Join_Cache, alloc)
	if c == nil { return nil, query.fail_memory(ctx.h) }
	c^ = {h = ctx.h, clause = cl, hashable = false}
	if _, aerr := append(&st.join_caches, c); aerr != nil {
		free(c, alloc)
		return nil, query.fail_memory(ctx.h)
	}
	return c, .Ok
}

@(private = "file")
Join_Build_Ctx :: struct {
	ctx:             ^Eval_Ctx,
	cl:              ^Clause,
	right_key:       ^Expr,
	index:           ^query.Hash_Index,
	bind_slot:       int,
	has_pattern_key: bool,
}

@(private = "file")
join_build_cb :: proc(raw: rawptr, elem: query.Value) -> (bool, query.Status) {
	jb := (^Join_Build_Ctx)(raw)
	ctx := jb.ctx
	h := ctx.h
	if jb.bind_slot >= 0 {
		if elem.kind == .Absent {
			return false, ctx_raise(ctx, "join pattern did not match a right-side row")
		}
		ctx_set_slot(ctx, jb.bind_slot, query.retain(elem))
	} else {
		matched, mst := match_pattern(ctx, jb.cl.pattern, elem, 0, true)
		if mst != .Ok { return false, mst }
		if !matched {
			return false, ctx_raise(ctx, "join pattern did not match a right-side row")
		}
	}
	key_val, kst := eval_value_expr(ctx, jb.right_key)
	if kst != .Ok { return false, kst }
	if key_val.mark == SQ_PATTERN_MARK { jb.has_pattern_key = true }
	add_st := query.hash_index_add(jb.index, key_val, elem)
	query.release(h, key_val)
	if add_st != .Ok { return false, add_st }
	return true, .Ok
}

@(private)
try_build_join_cache :: proc(st: ^For_Row_State, cl: ^Clause) -> (cache: ^Join_Cache, status: query.Status) {
	ctx := st.ctx
	h := ctx.h
	alloc := query.heap_allocator(h)
	if expr_uses_slot_set(cl.expr, st.block_slots) {
		return make_join_cache_sentinel(st, cl)
	}
	right_slots: [dynamic]int
	right_slots.allocator = alloc
	if !collect_pattern_slots(cl.pattern, &right_slots) {
		delete(right_slots)
		return nil, query.fail_memory(h)
	}
	defer delete(right_slots)
	left_slots: [dynamic]int
	left_slots.allocator = alloc
	for s in st.block_slots {
		if !slot_in_set(s, right_slots[:]) { append(&left_slots, s) }
	}
	defer delete(left_slots)
	conjuncts: [dynamic]^Expr
	conjuncts.allocator = alloc
	collect_eq_conjuncts(cl.on, &conjuncts)
	defer delete(conjuncts)
	right_key: ^Expr
	probe_key: ^Expr
	for conj in conjuncts {
		if conj == nil || conj.kind != .Binary || conj.op != .Eq { continue }
		lhs, rhs := conj.a, conj.b
		l_right := expr_uses_slot_set(lhs, right_slots[:])
		l_left := expr_uses_slot_set(lhs, left_slots[:])
		r_right := expr_uses_slot_set(rhs, right_slots[:])
		r_left := expr_uses_slot_set(rhs, left_slots[:])
		if l_right && !l_left && !r_right {
			right_key, probe_key = lhs, rhs
			break
		}
		if r_right && !r_left && !l_right {
			right_key, probe_key = rhs, lhs
			break
		}
	}
	if right_key == nil || probe_key == nil {
		return make_join_cache_sentinel(st, cl)
	}
	persistent := false
	if ctx.run != nil {
		safe_slots: [dynamic]int
		safe_slots.allocator = alloc
		defer delete(safe_slots)
		if collect_pure_top_slots(ctx.prog, &safe_slots) && join_expr_cache_safe(cl.expr, safe_slots[:]) {
			if _, aerr := append(&safe_slots, ..right_slots[:]); aerr == nil {
				persistent = join_expr_cache_safe(right_key, safe_slots[:])
			}
		}
	}
	single_eq := cl.on != nil && cl.on.kind == .Binary && cl.on.op == .Eq
	c := new(Join_Cache, alloc)
	if c == nil { return nil, query.fail_memory(h) }
	c^ = {
		h              = h,
		clause         = cl,
		hashable       = true,
		single_eq      = single_eq,
		probe_key_expr = probe_key,
	}
	query.hash_index_init(&c.index, h, SQ_KEY_MODE)
	ok_done := false
	defer if !ok_done {
		query.hash_index_destroy(&c.index)
		free(c, alloc)
	}
	bind_slot := cl.pattern.slot if cl.pattern != nil && cl.pattern.kind == .Bind else -1
	jb := Join_Build_Ctx{ctx = ctx, cl = cl, right_key = right_key, index = &c.index, bind_slot = bind_slot}
	_, sst := eval_source_seq(ctx, cl.expr, join_build_cb, &jb)
	if sst != .Ok { return nil, sst }
	c.has_pattern_key = jb.has_pattern_key
	if sst2 := query.hash_index_seal(&c.index); sst2 != .Ok { return nil, sst2 }
	target := &ctx.run.join_caches if persistent else &st.join_caches
	if _, aerr := append(target, c); aerr != nil { return nil, query.fail_memory(h) }
	ok_done = true
	return c, .Ok
}

@(private)
continue_or_stop :: proc(st: ^For_Row_State, next_ci: int) -> (bool, bool, query.Status) {
	keep, cst := for_clauses_next(st, next_ci)
	if cst != .Ok { return false, true, cst }
	if !keep {
		return false, true, .Ok
	}
	return true, false, .Ok
}

@(private = "file")
join_finish_row :: proc(st: ^For_Row_State, cl: ^Clause, next_ci: int, matched_any: bool) -> (bool, query.Status) {
	#partial switch cl.join_kind {
	case .Inner:
		return true, .Ok
	case .Left:
		if matched_any { return true, .Ok }
		bind_pattern_absent(st.ctx, cl.pattern)
		keep, stopped, cst := continue_or_stop(st, next_ci)
		if cst != .Ok { return false, cst }
		return (keep if stopped else true), .Ok
	case .Semi, .Anti:
		bind_pattern_absent(st.ctx, cl.pattern)
		if matched_any == (cl.join_kind == .Semi) {
			keep, stopped, cst := continue_or_stop(st, next_ci)
			if cst != .Ok { return false, cst }
			if stopped { return keep, .Ok }
		}
		return true, .Ok
	}
	return true, .Ok
}

// Handles one join clause starting at clause `cl`; `next_ci` is the following clause index.
@(private)
for_handle_join :: proc(st: ^For_Row_State, cl: ^Clause, next_ci: int) -> (bool, query.Status) {
	ctx := st.ctx
	h := ctx.h
	cache := find_join_cache(st, cl)
	if cache == nil {
		c, cst := try_build_join_cache(st, cl)
		if cst != .Ok { return false, cst }
		cache = c
	}
	if cache != nil && cache.hashable {
		if len(cache.index.groups) == 0 {
			return join_finish_row(st, cl, next_ci, false)
		}
		probe_val, probe_owned, pst := eval_borrowed_leaf(ctx, cache.probe_key_expr)
		if pst != .Ok { return false, pst }
		matches, lst := query.hash_index_lookup(&cache.index, probe_val)
		skip_on := cache.single_eq && !cache.has_pattern_key && probe_val.mark != SQ_PATTERN_MARK
		if probe_owned { query.release(h, probe_val) }
		if lst != .Ok { return false, lst }
		bind_slot := cl.pattern.slot if cl.pattern != nil && cl.pattern.kind == .Bind else -1
		matched_any := false
		for elem in matches {
			if sst := ctx_step(ctx); sst != .Ok { return false, sst }
			if bind_slot >= 0 {
				if elem.kind == .Absent {
					return false, ctx_raise(ctx, "join pattern did not match a right-side row")
				}
				ctx_set_slot(ctx, bind_slot, query.retain(elem))
			} else {
				pm, pmst := match_pattern(ctx, cl.pattern, elem, 0, true)
				if pmst != .Ok { return false, pmst }
				if !pm {
					return false, ctx_raise(ctx, "join pattern did not match a right-side row")
				}
			}
			if !skip_on {
				cond, cst := eval_condition_value(ctx, cl.on)
				if cst != .Ok { return false, cst }
				if !cond { continue }
			}
			matched_any = true
			if cl.join_kind == .Semi || cl.join_kind == .Anti { break }
			keep, stopped, cst2 := continue_or_stop(st, next_ci)
			if cst2 != .Ok { return false, cst2 }
			if stopped { return keep, .Ok }
		}
		return join_finish_row(st, cl, next_ci, matched_any)
	}

	// Nested-loop fallback (lateral source or non-equality predicate).
	ictx := Join_Nested_Ctx{st = st, cl = cl, next_ci = next_ci}
	_, sst := eval_source_seq(ctx, cl.expr, join_nested_cb, &ictx)
	if ictx.status != .Ok { return false, ictx.status }
	if sst != .Ok { return false, sst }
	if ictx.cont_stopped { return ictx.cont_keep, .Ok }
	return join_finish_row(st, cl, next_ci, ictx.matched)
}

@(private)
Join_Nested_Ctx :: struct {
	st:           ^For_Row_State,
	cl:           ^Clause,
	next_ci:      int,
	matched:      bool,
	cont_stopped: bool,
	cont_keep:    bool,
	status:       query.Status,
}

@(private)
join_nested_cb :: proc(raw: rawptr, elem: query.Value) -> (bool, query.Status) {
	jc := (^Join_Nested_Ctx)(raw)
	ctx := jc.st.ctx
	pm, pmst := match_pattern(ctx, jc.cl.pattern, elem, 0, true)
	if pmst != .Ok {
		jc.status = pmst
		return false, pmst
	}
	if !pm {
		jc.status = ctx_raise(ctx, "join pattern did not match a right-side row")
		return false, jc.status
	}
	cond, cst := eval_condition_value(ctx, jc.cl.on)
	if cst != .Ok {
		jc.status = cst
		return false, cst
	}
	if !cond { return true, .Ok }
	jc.matched = true
	if jc.cl.join_kind == .Semi || jc.cl.join_kind == .Anti {
		return false, .Ok
	}
	keep, stopped, cst2 := continue_or_stop(jc.st, jc.next_ci)
	if cst2 != .Ok {
		jc.status = cst2
		return false, cst2
	}
	if stopped {
		jc.cont_stopped = true
		jc.cont_keep = keep
		return false, .Ok
	}
	return true, .Ok
}
