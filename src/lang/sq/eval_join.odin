package sq

import "base:runtime"
import "core:strings"
import "stury:lib/query"

// Join clauses: equality-conjunct recognition over `query.Hash_Index` with deterministic
// left-then-right output order, batched lazy persistent store hash-index probing, nested-loop
// fallback for lateral/non-equi joins, and outer-join unmatched handling (right bindings bound to absent).

@(private)
Join_Cache :: struct {
	h:                 ^query.Heap,
	clause:            ^Clause,
	hashable:          bool,
	single_eq:         bool,
	has_pattern_key:   bool,
	index:             query.Hash_Index,
	probe_key_expr:    ^Expr,
	right_key_expr:    ^Expr,
	is_store_indexed:  bool,
	store_pre_batched: bool,
	store_handle:      query.Store_Join_Index_Handle,
	store_probed:      query.Value_Set,
	store_rows:        [dynamic]query.Value,
	store_key_ords:    [dynamic][dynamic]u32, // parallel to `store_probed.entries` for O(1) lazy lookups
	store_seen_refs:   map[u32]u32,           // `record_ref` -> 0-based index in `store_rows`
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
		if c.is_store_indexed {
			query.value_set_destroy(&c.store_probed)
			for r in c.store_rows { query.release(c.h, r) }
			delete(c.store_rows)
			for &ol in c.store_key_ords { delete(ol) }
			delete(c.store_key_ords)
			delete(c.store_seen_refs)
		}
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

@(private = "file")
sq_expr_to_store_table :: proc(e: ^Expr) -> (name: string, ok: bool) {
	if e == nil || !sq_is_host_ident(e.base, .Sources) {
		return "", false
	}
	#partial switch e.kind {
	case .Member, .Opt_Member:
		if len(e.name) > 0 { return e.name, true }
	case .Index, .Opt_Index:
		if e.lo != nil && e.lo.kind == .String && len(e.lo.text) > 0 {
			return e.lo.text, true
		}
	}
	return "", false
}

// Reports whether `s` is a canonical RFC 6901 array index token (`"0"` or `[1-9][0-9]*`).
@(private = "file")
is_rfc6901_array_index :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	if s == "0" {
		return true
	}
	if s[0] < '1' || s[0] > '9' {
		return false
	}
	for i in 1 ..< len(s) {
		if s[i] < '0' || s[i] > '9' {
			return false
		}
	}
	return true
}

// Conservatively reports whether evaluating `e` can raise a runtime error in `sq`.
@(private = "file")
sq_expr_can_error :: proc(e: ^Expr) -> bool {
	if e == nil {
		return false
	}
	#partial switch e.kind {
	case .Absent, .Null, .Bool, .Int, .Float, .String, .Ident:
		return false
	case .Opt_Member:
		return sq_expr_can_error(e.base)
	case .Opt_Index:
		return sq_expr_can_error(e.base) || sq_expr_can_error(e.lo)
	}
	return true
}

@(private = "file")
sq_expr_to_store_path :: proc(e: ^Expr, right_slot: int, alloc: runtime.Allocator) -> (path_expr: string, owned: bool, strict_path: bool, ok: bool) {
	if e == nil || right_slot < 0 {
		return "", false, false, false
	}
	steps: [32]string
	n := 0
	has_strict := false
	cur := e
	for cur != nil {
		if cur.kind == .Ident {
			if !cur.is_builtin && cur.slot == right_slot && n > 0 {
				break
			}
			return "", false, false, false
		}
		if n >= len(steps) {
			return "", false, false, false
		}
		#partial switch cur.kind {
		case .Member:
			has_strict = true
			steps[n] = cur.name
			n += 1
			cur = cur.base
		case .Opt_Member:
			steps[n] = cur.name
			n += 1
			cur = cur.base
		case .Index:
			// Only object string-key indexing maps unambiguously to RFC 6901 member paths;
			// integer indexing differs between arrays and numeric-key objects in sq.
			if cur.lo == nil || cur.lo.kind != .String { return "", false, false, false }
			has_strict = true
			steps[n] = cur.lo.text
			n += 1
			cur = cur.base
		case .Opt_Index:
			if cur.lo == nil || cur.lo.kind != .String { return "", false, false, false }
			steps[n] = cur.lo.text
			n += 1
			cur = cur.base
		case:
			return "", false, false, false
		}
	}
	if n == 0 {
		return "", false, false, false
	}
	// Reject paths containing an RFC 6901 array-index token (`"0"` or `[1-9][0-9]*`),
	// which would match array elements in JSON Pointer but only object keys in `sq`.
	for i in 0 ..< n {
		if is_rfc6901_array_index(steps[i]) {
			return "", false, false, false
		}
	}
	// Single top-level member name not starting with `/` uses plain column syntax directly.
	if n == 1 && len(steps[0]) > 0 && steps[0][0] != '/' {
		return steps[0], false, has_strict, true
	}
	sb := strings.builder_make(0, 32, alloc)
	for i := n - 1; i >= 0; i -= 1 {
		strings.write_byte(&sb, '/')
		for b in transmute([]u8)steps[i] {
			if b == '~' {
				strings.write_string(&sb, "~0")
			} else if b == '/' {
				strings.write_string(&sb, "~1")
			} else {
				strings.write_byte(&sb, b)
			}
		}
	}
	return strings.to_string(sb), true, has_strict, true
}

// Inserts rows returned by `store_join.probe_batch` into `c.index` (pre-batched clause-0 path), deduplicating by `record_ref`.
@(private = "file")
sq_store_join_ingest_batch :: proc(
	ctx: ^Eval_Ctx,
	c: ^Join_Cache,
	cl: ^Clause,
	bres: query.Store_Join_Batch_Result,
) -> query.Status {
	h := ctx.h
	alloc := query.heap_allocator(h)
	defer {
		delete(bres.rows, alloc)
		delete(bres.refs, alloc)
	}
	if len(bres.rows) == 0 {
		return .Ok
	}
	bind_slot := cl.pattern.slot if cl.pattern != nil && cl.pattern.kind == .Bind else -1
	jb := Join_Build_Ctx{ctx = ctx, cl = cl, right_key = c.right_key_expr, index = &c.index, bind_slot = bind_slot}
	for elem, i in bres.rows {
		if i < len(bres.refs) {
			ref := bres.refs[i]
			if ref in c.store_seen_refs {
				query.release(h, elem)
				continue
			}
			c.store_seen_refs[ref] = u32(i)
		}
		_, bst := join_build_cb(&jb, elem)
		query.release(h, elem)
		if bst != .Ok {
			for j in i + 1 ..< len(bres.rows) {
				query.release(h, bres.rows[j])
			}
			return bst
		}
	}
	if jb.has_pattern_key {
		c.has_pattern_key = true
	}
	return .Ok
}

// O(1)-amortized lazy store join lookup for `store_key`: probes the store index once per distinct key
// and caches verified matching row ordinals in `c.store_key_ords` (no Hash_Index unseal/re-seal).
@(private = "file")
sq_store_join_lazy_lookup :: proc(
	ctx: ^Eval_Ctx,
	c: ^Join_Cache,
	cl: ^Clause,
	store_key: query.Value,
) -> (ords: []u32, status: query.Status) {
	h := ctx.h
	alloc := query.heap_allocator(h)
	if gid, already, fst := query.value_set_find(&c.store_probed, store_key); fst != .Ok {
		return nil, fst
	} else if already {
		return c.store_key_ords[gid][:], .Ok
	}

	sp := ctx.opts.store_join
	keys := [1]query.Value{store_key}
	bres, bst := sp.probe_batch(sp.ctx, c.store_handle, .Sq, h, keys[:], nil)
	if bst != .Ok {
		return nil, bst
	}
	consumed := 0
	defer {
		for ci in consumed ..< len(bres.rows) {
			query.release(h, bres.rows[ci])
		}
		delete(bres.rows, alloc)
		delete(bres.refs, alloc)
	}

	gid, _, ast := query.value_set_add(&c.store_probed, store_key, detach = true)
	if ast != .Ok {
		return nil, ast
	}
	for len(c.store_key_ords) <= gid {
		empty: [dynamic]u32
		empty.allocator = alloc
		if _, aerr := append(&c.store_key_ords, empty); aerr != nil {
			return nil, query.fail_memory(h)
		}
	}
	if len(bres.rows) == 0 {
		return nil, .Ok
	}

	bind_slot := cl.pattern.slot if cl.pattern != nil && cl.pattern.kind == .Bind else -1
	key_ords := make([dynamic]u32, 0, len(bres.rows), alloc)
	ok_ords := false
	defer if !ok_ords { delete(key_ords) }

	for elem, i in bres.rows {
		ref := bres.refs[i] if i < len(bres.refs) else u32(len(c.store_rows))
		ord: u32
		if existing_ord, seen := c.store_seen_refs[ref]; seen {
			query.release(h, elem)
			consumed = i + 1
			ord = existing_ord
		} else {
			if _, aerr := append(&c.store_rows, elem); aerr != nil {
				return nil, query.fail_memory(h)
			}
			consumed = i + 1
			ord = u32(len(c.store_rows) - 1)
			c.store_seen_refs[ref] = ord
		}

		// Verify right key matches `store_key` under `SQ_KEY_MODE`.
		row_v := c.store_rows[ord]
		if bind_slot >= 0 {
			if row_v.kind == .Absent {
				return nil, ctx_raise(ctx, "join pattern did not match a right-side row")
			}
			ctx_set_slot(ctx, bind_slot, query.retain(row_v))
		} else {
			matched, mst := match_pattern(ctx, cl.pattern, row_v, 0, true)
			if mst != .Ok { return nil, mst }
			if !matched {
				return nil, ctx_raise(ctx, "join pattern did not match a right-side row")
			}
		}
		rk, kst := eval_value_expr(ctx, c.right_key_expr)
		if kst != .Ok { return nil, kst }
		if rk.mark == SQ_PATTERN_MARK { c.has_pattern_key = true }
		eq, eqst := query.equal_with(h, rk, store_key, SQ_KEY_MODE)
		query.release(h, rk)
		if eqst != .Ok { return nil, eqst }
		if eq {
			if _, aerr := append(&key_ords, ord); aerr != nil {
				return nil, query.fail_memory(h)
			}
		}
	}
	c.store_key_ords[gid] = key_ords
	ok_ords = true
	return c.store_key_ords[gid][:], .Ok
}

// Pre-batches clause 0 store-indexed joins over a materialized outer `for` array so all matched
// right rows are fetched in ONE sorted `bstury.fetch_rows` / `fetch_documents` batch.
@(private)
try_prefetch_for_store_join :: proc(st: ^For_Row_State, left_arr: query.Value) -> query.Status {
	ctx := st.ctx
	sp := ctx.opts.store_join
	if sp == nil || sp.find_index == nil || sp.probe_batch == nil {
		return .Ok
	}
	fb := st.fb
	if len(fb.clauses) == 0 || fb.clauses[0].kind != .Join {
		return .Ok
	}
	cl := &fb.clauses[0]
	if find_join_cache(st, cl) != nil {
		return .Ok
	}
	if cl.pattern == nil || cl.pattern.kind != .Bind || fb.bind_slot < 0 {
		return .Ok
	}
	c, cst := try_build_join_cache(st, cl, allow_store_only = true)
	if cst != .Ok || c == nil || !c.is_store_indexed || c.store_pre_batched {
		return cst
	}
	// Fall back to lazy probing if `probe_key_expr` can error or the target index is empty.
	if c.store_handle.empty || sq_expr_can_error(c.probe_key_expr) {
		return .Ok
	}
	h := ctx.h
	alloc := query.heap_allocator(h)
	n := query.length_of(h, left_arr)
	if n == 0 {
		c.store_pre_batched = true
		return query.hash_index_seal(&c.index)
	}
	probe_keys := make([dynamic]query.Value, 0, n, alloc)
	defer {
		for pk in probe_keys { query.release(h, pk) }
		delete(probe_keys)
	}
	cur, cur_st := query.cursor_open(h, left_arr)
	if cur_st != .Ok { return cur_st }
	defer query.cursor_close(&cur)
	for {
		k, elem, more, nst := query.cursor_next(h, &cur)
		query.release(h, k)
		if nst != .Ok {
			query.release(h, elem)
			return nst
		}
		if !more { break }
		if elem.kind == .Absent {
			query.release(h, elem)
			return ctx_raise(ctx, "for pattern did not match row value")
		}
		ctx_set_slot(ctx, fb.bind_slot, elem) // transfers `elem` ownership to slot
		pv, pst := eval_value_expr(ctx, c.probe_key_expr)
		if pst != .Ok { return pst }
		if _, aerr := append(&probe_keys, pv); aerr != nil {
			query.release(h, pv)
			return query.fail_memory(h)
		}
	}
	bres, bst := sp.probe_batch(sp.ctx, c.store_handle, .Sq, h, probe_keys[:], nil)
	if bst != .Ok { return bst }
	if ist := sq_store_join_ingest_batch(ctx, c, cl, bres); ist != .Ok {
		return ist
	}
	c.store_pre_batched = true
	return query.hash_index_seal(&c.index)
}

@(private)
try_build_join_cache :: proc(st: ^For_Row_State, cl: ^Clause, allow_store_only := false) -> (cache: ^Join_Cache, status: query.Status) {
	ctx := st.ctx
	h := ctx.h
	alloc := query.heap_allocator(h)
	if expr_uses_slot_set(cl.expr, st.block_slots) {
		if allow_store_only { return nil, .Ok }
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
		if allow_store_only { return nil, .Ok }
		return make_join_cache_sentinel(st, cl)
	}

	// Check for an active persistent store equality hash index on `cl.expr` (`sources.<alias>` or
	// `sources["path"]`) so we avoid eagerly loading 100% of the build file.
	if sp := ctx.opts.store_join; sp != nil && sp.find_index != nil && sp.probe_batch != nil &&
	   cl.pattern != nil && cl.pattern.kind == .Bind {
		if tbl_name, tok := sq_expr_to_store_table(cl.expr); tok {
			if pexpr, powned, strict_p, pok := sq_expr_to_store_path(right_key, cl.pattern.slot, alloc); pok {
				hnd, hok := sp.find_index(sp.ctx, tbl_name, pexpr, false, strict_p, .Sq, true, nil)
				if powned { delete(pexpr, alloc) }
				if hok {
					single_eq := cl.on != nil && cl.on.kind == .Binary && cl.on.op == .Eq
					c := new(Join_Cache, alloc)
					if c == nil { return nil, query.fail_memory(h) }
					c^ = {
						h                = h,
						clause           = cl,
						hashable         = true,
						single_eq        = single_eq,
						probe_key_expr   = probe_key,
						right_key_expr   = right_key,
						is_store_indexed = true,
						store_handle     = hnd,
					}
					query.hash_index_init(&c.index, h, SQ_KEY_MODE)
					query.value_set_init(&c.store_probed, h, SQ_KEY_MODE)
					c.store_rows.allocator = alloc
					c.store_key_ords.allocator = alloc
					c.store_seen_refs = make(map[u32]u32, 16, alloc)
					if _, aerr := append(&st.join_caches, c); aerr != nil {
						join_cache_destroy(c)
						return nil, query.fail_memory(h)
					}
					return c, .Ok
				}
			}
		}
	}
	if allow_store_only {
		return nil, .Ok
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
		if (!cache.is_store_indexed || cache.store_pre_batched) && len(cache.index.groups) == 0 {
			return join_finish_row(st, cl, next_ci, false)
		}
		probe_val, probe_owned, pst := eval_borrowed_leaf(ctx, cache.probe_key_expr)
		if pst != .Ok { return false, pst }
		use_lazy_ords := cache.is_store_indexed && !cache.store_pre_batched
		lazy_ords: []u32
		matches: []query.Value
		if use_lazy_ords {
			store_key := probe_val
			if !probe_owned && store_key.kind == .Node {
				store_key.held = true
			}
			ords, lst := sq_store_join_lazy_lookup(ctx, cache, cl, store_key)
			if lst != .Ok {
				if probe_owned { query.release(h, probe_val) }
				return false, lst
			}
			lazy_ords = ords
		} else {
			m, lst := query.hash_index_lookup(&cache.index, probe_val)
			if lst != .Ok {
				if probe_owned { query.release(h, probe_val) }
				return false, lst
			}
			matches = m
		}
		skip_on := cache.single_eq && !cache.has_pattern_key && probe_val.mark != SQ_PATTERN_MARK
		if probe_owned { query.release(h, probe_val) }
		bind_slot := cl.pattern.slot if cl.pattern != nil && cl.pattern.kind == .Bind else -1
		matched_any := false
		n_cands := len(lazy_ords) if use_lazy_ords else len(matches)
		for ci in 0 ..< n_cands {
			elem := cache.store_rows[lazy_ords[ci]] if use_lazy_ords else matches[ci]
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
