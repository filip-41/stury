package sql

import "base:runtime"
import "core:strconv"
import "core:strings"
import base_sort "stury:lib/base/sort"
import "stury:lib/core/tape"
import "stury:lib/query"

// Relational hash joins, ISO SQL `UNNEST`, and correlated `LATERAL` subqueries / table-valued embeds.

@(private)
Prepared_Join :: struct {
	has_index:          bool,
	swapped_left:       bool, // true when `index` is built on `left_slice` (ji == 0) instead of `rows`
	shared_index:       ^query.Hash_Index, // borrowed frozen shared index (nil if local `index` used)
	index:              query.Hash_Index,
	has_temporal_build: bool, // true when any build key had temporal `Date_Kind` facts
	has_plain_index:    bool,
	plain_index:        query.Hash_Index, // raw-text fallback index over temporal build rows (for `sql_equal` temporal-vs-plain parity)
	rows:               [dynamic]query.Value, // worker-local right rows (for shared index ordinals, RIGHT/FULL tracking, or non-equi fallback)
	right_matched:      []bool,               // matched bitset for RIGHT / FULL OUTER joins
	left_matched:       []bool,               // matched bitset for swapped LEFT join
	left_pre_ok:        []bool,               // pre_where pass bitset when `swapped_left && s.pre_where != nil`
	is_correlated:      bool,                 // true for UNNEST / LATERAL subquery / LATERAL embed (evaluated per left tuple)
	// Lazy persistent store hash-index probing (used for chained `ji > 0`, streaming, or short-circuit LIMIT).
	store_lazy:         bool,
	store_handle:       query.Store_Join_Index_Handle,
	store_key_idx:      int,
	store_proj_cols:    []string,
	store_proj_owned:   bool,
	store_probed_plain: query.Value_Set,       // non-temporal probe keys (mode = {})
	store_ords_plain:   [dynamic][dynamic]u32, // parallel to `store_probed_plain.entries`
	store_probed_temp:  query.Value_Set,       // temporal probe keys (mode = {}, separate from plain keys)
	store_ords_temp:    [dynamic][dynamic]u32, // parallel to `store_probed_temp.entries`
	store_row_refs:     [dynamic]u32,          // parallel to `rows`: persistent `record_ref` for table-order sorting
	store_seen_refs:    map[u32]u32,           // `record_ref` -> 0-based ordinal in `rows`
}

// Do NOT pre-filter UNNEST elements: dropping elements before emission shifts WITH ORDINALITY or misaligns zipped columns.
@(private)
eval_unnest_rows :: proc(ec: ^Eval_Ctx, tbl: Table_Ref, out: ^[dynamic]query.Value) -> query.Run_End {
	h := ec.h
	v, ok := eval_expr(ec, tbl.unnest_expr)
	if !ok {
		return ec.end
	}
	defer query.release(h, v)
	if is_sql_null(v) {
		return .Done
	}
	if query.type_of(v) != .Array {
		_, _ = ec_fail(ec, .Failed, "UNNEST requires an array or NULL")
		return .Failed
	}
	cur, cst := query.cursor_open(h, v)
	if h.tainted || cst != .Ok {
		query.cursor_close(&cur)
		return .Tainted if h.tainted else map_heap_end(h)
	}
	defer query.cursor_close(&cur)

	wrap_obj := tbl.with_ordinality || len(tbl.col_aliases) > 0
	val_key := tbl.col_aliases[0] if len(tbl.col_aliases) >= 1 else "unnest"
	ord_key := tbl.col_aliases[1] if len(tbl.col_aliases) >= 2 else "ordinality"

	ord := i64(1)
	for {
		if !tick_step(ec) {
			return ec.end
		}
		k, elem, more, nst := query.cursor_next(h, &cur)
		query.release(h, k)
		if h.tainted || nst != .Ok {
			query.release(h, elem)
			return .Tainted if h.tainted else map_heap_end(h)
		}
		if !more {
			break
		}
		row_val := elem
		if wrap_obj {
			obj, ost := query.make_object(h, 2 if tbl.with_ordinality else 1)
			if ost != .Ok {
				query.release(h, elem)
				return map_heap_end(h)
			}
			if query.object_put(h, &obj, query.text_borrowed(val_key), elem) != .Ok {
				query.release(h, obj)
				return map_heap_end(h)
			}
			if tbl.with_ordinality {
				if query.object_put(h, &obj, query.text_borrowed(ord_key), query.int_value(ord)) != .Ok {
					query.release(h, obj)
					return map_heap_end(h)
				}
			}
			row_val = obj
		}
		if _, aerr := append(out, row_val); aerr != nil {
			query.release(h, row_val)
			_, _ = ec_fail(ec, .Exceeded, "memory budget exceeded")
			return .Exceeded
		}
		ord += 1
	}
	return .Done
}

@(private)
eval_join_key :: proc(ec: ^Eval_Ctx, keys: []Equi_Key, use_right: bool) -> (val: query.Value, valid: bool, ok: bool) {
	h := ec.h
	if len(keys) == 1 {
		v: query.Value
		vok: bool
		if use_right {
			v, vok = eval_expr(ec, keys[0].right_expr)
		} else {
			v, vok = eval_operand_borrowed(ec, keys[0].left_expr)
		}
		if !vok {
			return query.ABSENT, false, false
		}
		// SQL NULL and IEEE NaN never match in `JOIN ON`.
		if is_sql_null(v) || (query.type_of(v) == .Number && query.is_nan_value(v)) {
			if v.held { query.release(h, v) }
			return query.ABSENT, false, true
		}
		return v, true, true
	}
	arr, ast := query.make_array(h, len(keys))
	if ast != .Ok {
		_, _ = ec_fail_heap(ec)
		return query.ABSENT, false, false
	}
	for ek in keys {
		expr := ek.right_expr if use_right else ek.left_expr
		v, vok := eval_expr(ec, expr)
		if !vok {
			query.release(h, arr)
			return query.ABSENT, false, false
		}
		if is_sql_null(v) || (query.type_of(v) == .Number && query.is_nan_value(v)) {
			query.release(h, v)
			query.release(h, arr)
			return query.ABSENT, false, true
		}
		if query.append_owned(h, &arr, v) != .Ok {
			query.release(h, arr)
			_, _ = ec_fail_heap(ec)
			return query.ABSENT, false, false
		}
	}
	return arr, true, true
}

// True when scalar or composite join key `v` carries any temporal `Date_Kind` fact.
@(private = "file")
join_key_has_temporal :: proc(h: ^query.Heap, v: query.Value) -> bool {
	t := query.type_of(v)
	if t == .String {
		return query.value_may_have_facts(v) && query.value_date_kind(h, v) != .None
	}
	if v.kind == .Array {
		for item in query.items_of(v) {
			if query.type_of(item) == .String && query.value_may_have_facts(item) && query.value_date_kind(h, item) != .None {
				return true
			}
		}
	}
	return false
}

// Clones `v` stripping temporal `Date_Kind` facts from strings so plain-text fallback matches `sql_equal`.
@(private = "file")
strip_temporal_key :: proc(h: ^query.Heap, v: query.Value) -> (out: query.Value, ok: bool) {
	if query.type_of(v) == .String {
		sv, st := query.text_value(h, query.text_of(v))
		return sv, st == .Ok
	}
	if v.kind == .Array {
		items := query.items_of(v)
		arr, ast := query.make_array(h, len(items))
		if ast != .Ok { return query.ABSENT, false }
		for item in items {
			elem := query.retain(item)
			if query.type_of(item) == .String && query.value_may_have_facts(item) {
				query.release(h, elem)
				tv, tst := query.text_value(h, query.text_of(item))
				if tst != .Ok {
					query.release(h, arr)
					return query.ABSENT, false
				}
				elem = tv
			}
			if query.append_owned(h, &arr, elem) != .Ok {
				query.release(h, arr)
				return query.ABSENT, false
			}
		}
		return arr, true
	}
	return query.retain(v), true
}

// Formats a resolved SQL `.Path` on `target_table_idx` into a store index `path_expr`
// (plain column name or RFC 6901 JSON Pointer).
@(private = "file")
sql_expr_to_store_path :: proc(
	e: ^Expr,
	target_table_idx: int,
	alloc: runtime.Allocator,
) -> (path_expr: string, owned: bool, case_fold: bool, ok: bool) {
	if e == nil || e.kind != .Path || e.table_idx != target_table_idx || e.is_outer || e.alias_ref >= 0 || e.whole_row || len(e.steps) == 0 {
		return "", false, false, false
	}
	if len(e.steps) == 1 {
		nm, is_name := e.steps[0].(tape.Name)
		if !is_name || len(nm) == 0 {
			return "", false, false, false
		}
		ci := len(e.step_ci) > 0 && e.step_ci[0]
		if nm[0] != '/' {
			return string(nm), false, ci, true
		}
	}
	sb := strings.builder_make(0, 32, alloc)
	any_ci := false
	for st, i in e.steps {
		strings.write_byte(&sb, '/')
		if i < len(e.step_ci) && e.step_ci[i] { any_ci = true }
		#partial switch s in st {
		case tape.Name:
			for b in transmute([]u8)string(s) {
				if b == '~' {
					strings.write_string(&sb, "~0")
				} else if b == '/' {
					strings.write_string(&sb, "~1")
				} else {
					strings.write_byte(&sb, b)
				}
			}
		case tape.Index:
			if s < 0 {
				strings.builder_destroy(&sb)
				return "", false, false, false
			}
			buf: [24]u8
			strings.write_string(&sb, strconv.write_int(buf[:], i64(s), 10))
		case tape.All:
			strings.builder_destroy(&sb)
			return "", false, false, false
		case:
			strings.builder_destroy(&sb)
			return "", false, false, false
		}
	}
	return strings.to_string(sb), true, any_ci, true
}

// Extracts an optional top-level column projection list for tabular `bstury.fetch_rows` from
// `s.slot_demands[slot]`. Returns `nil` (fetch all columns) whenever whole-row or dynamic access applies.
@(private = "file")
sql_slot_proj_cols :: proc(s: ^Select_Stmt, slot: int, alloc: runtime.Allocator) -> (cols: []string, owned: bool) {
	if s == nil || slot < 0 || slot >= len(s.slot_demands) {
		return nil, false
	}
	dem := s.slot_demands[slot]
	if dem.mode != .Partial || len(dem.paths) == 0 {
		return nil, false
	}
	out := make([dynamic]string, 0, len(dem.paths), alloc)
	for p in dem.paths {
		if len(p.steps) == 0 {
			delete(out)
			return nil, false
		}
		nm, is_name := p.steps[0].(tape.Name)
		if !is_name || len(nm) == 0 {
			delete(out)
			return nil, false
		}
		ns := string(nm)
		seen := false
		for prev in out {
			if prev == ns { seen = true; break }
		}
		if !seen {
			if _, aerr := append(&out, ns); aerr != nil {
				delete(out)
				return nil, false
			}
		}
	}
	if len(out) == 0 {
		delete(out)
		return nil, false
	}
	shrink(&out)
	return out[:], true
}

// Evaluates exact SQL equi-key parity (`sql_equal`) when a cross-temporal fallback candidate is matched.
@(private = "file")
verify_sql_equi_keys :: proc(run: ^Run, j: ^Join_Clause, tuple: []query.Value, right_idx: int) -> (matched: bool, ok: bool) {
	h := run.h
	run.ec.rows = tuple[:right_idx + 1]
	run.ec.agg_vals = nil
	run.ec.select_vals = nil
	for ek in j.equi_keys {
		lv, lok := eval_operand_borrowed(&run.ec, ek.left_expr)
		if !lok { return false, false }
		defer if lv.held { query.release(h, lv) }
		if is_sql_null(lv) || (query.type_of(lv) == .Number && query.is_nan_value(lv)) {
			return false, true
		}
		rv, rok := eval_operand_borrowed(&run.ec, ek.right_expr)
		if !rok { return false, false }
		defer if rv.held { query.release(h, rv) }
		if is_sql_null(rv) || (query.type_of(rv) == .Number && query.is_nan_value(rv)) {
			return false, true
		}
		eq, est := sql_equal(h, lv, rv, &run.ec.saw_str_num_cmp)
		if est != .Ok {
			_, _ = ec_fail_heap(&run.ec)
			return false, false
		}
		if !eq {
			return false, true
		}
	}
	return true, true
}

// Probes `pj`'s hash index (plus temporal/plain fallback when needed) and returns candidate ordinals.
// When `need_verify` is true, cross-temporal candidates were merged so the caller verifies `verify_sql_equi_keys`.
@(private = "file")
lookup_join_candidates :: proc(
	pj: ^Prepared_Join,
	h: ^query.Heap,
	probe_key: query.Value,
	scratch_ords: ^[dynamic]u32,
) -> (ords: []u32, need_verify: bool, status: query.Status) {
	idx_ptr := pj.shared_index if pj.shared_index != nil else &pj.index
	probe_temp := join_key_has_temporal(h, probe_key)
	if !pj.has_temporal_build && !probe_temp {
		direct := query.hash_index_lookup_indices(idx_ptr, h, probe_key) or_return
		return direct, false, .Ok
	}
	// Shared frozen index uses plain-text `Key_Mode{}` with zero temporal build rows:
	// temporal probe against plain build matches directly by raw text!
	if pj.shared_index != nil {
		direct := query.hash_index_lookup_indices(pj.shared_index, h, probe_key) or_return
		return direct, false, .Ok
	}

	clear(scratch_ords)
	// 1. Primary `.Temporal` lookup (handles `(temporal, temporal)` by instant and `(plain, plain)`).
	if m1 := query.hash_index_lookup_indices(idx_ptr, h, probe_key) or_return; len(m1) > 0 {
		if _, aerr := append(scratch_ords, ..m1); aerr != nil { return nil, false, query.fail_memory(h) }
	}
	// 2. Cross-temporal parity with `sql_equal`:
	//    - If probe is temporal, also probe plain-stripped key in `index` (finds plain-string build rows)
	//      and in `plain_index` (finds cross-Date_Kind temporal build rows with identical raw text).
	//    - If probe is plain and build had temporal rows, also probe `plain_index` (finds temporal build rows).
	if probe_temp {
		pkey, pok := strip_temporal_key(h, probe_key)
		if !pok { return nil, false, query.fail_memory(h) }
		defer query.release(h, pkey)
		if m2 := query.hash_index_lookup_indices(idx_ptr, h, pkey) or_return; len(m2) > 0 {
			if _, aerr := append(scratch_ords, ..m2); aerr != nil { return nil, false, query.fail_memory(h) }
		}
		if pj.has_plain_index {
			if m3 := query.hash_index_lookup_indices(&pj.plain_index, h, pkey) or_return; len(m3) > 0 {
				if _, aerr := append(scratch_ords, ..m3); aerr != nil { return nil, false, query.fail_memory(h) }
			}
		}
	} else if pj.has_plain_index {
		if m3 := query.hash_index_lookup_indices(&pj.plain_index, h, probe_key) or_return; len(m3) > 0 {
			if _, aerr := append(scratch_ords, ..m3); aerr != nil { return nil, false, query.fail_memory(h) }
		}
	}
	if len(scratch_ords^) > 1 {
		base_sort.by(scratch_ords^[:], proc(a, b: u32) -> bool { return a < b })
		w := 1
		for i in 1 ..< len(scratch_ords^) {
			if scratch_ords^[i] != scratch_ords^[w - 1] {
				scratch_ords^[w] = scratch_ords^[i]
				w += 1
			}
		}
		resize(scratch_ords, w)
	}
	return scratch_ords^[:], true, .Ok
}

// Returns true when `tbl_name` is explicitly bound in `run.aux` or `run.opts.params` (shadowing the store catalog).
@(private = "file")
sql_aux_is_shadowed :: proc(run: ^Run, tbl_name: string) -> bool {
	if run == nil || len(tbl_name) == 0 {
		return false
	}
	for a in run.aux {
		if strings.equal_fold(a.name, tbl_name) {
			return true
		}
	}
	for p in run.opts.params {
		if p.is_aux && strings.equal_fold(p.name, tbl_name) {
			return true
		}
	}
	return false
}

// Conservatively reports whether evaluating `e` can raise a runtime error.
@(private = "file")
sql_expr_can_error :: proc(e: ^Expr, permissive: bool) -> bool {
	if e == nil {
		return false
	}
	#partial switch e.kind {
	case .Literal, .Interval, .Param:
		return false
	case .Path:
		return !permissive
	case .Is_Null, .Is_Bool:
		return sql_expr_can_error(e.a, permissive)
	case .Unary:
		if e.unary_op == .Not {
			return sql_expr_can_error(e.a, permissive)
		}
		return true
	case .Binary:
		#partial switch e.binary_op {
		case .And, .Or, .Eq, .Ne, .Lt, .Le, .Gt, .Ge:
			return sql_expr_can_error(e.a, permissive) || sql_expr_can_error(e.b, permissive)
		}
		return true
	case .In_List:
		if sql_expr_can_error(e.a, permissive) { return true }
		for item in e.list {
			if sql_expr_can_error(item, permissive) { return true }
		}
		return false
	case .Between:
		return sql_expr_can_error(e.a, permissive) || sql_expr_can_error(e.b, permissive) || sql_expr_can_error(e.c, permissive)
	}
	return true
}

// Lazily probes the persistent store index for `pj` on the current left key in O(1) amortized time
// (no Hash_Index unseal/re-seal). Returns matched `pj.rows` ordinals sorted in original table `record_ref` order.
@(private = "file")
store_lazy_lookup_ords :: proc(
	run: ^Run,
	j: ^Join_Clause,
	pj: ^Prepared_Join,
	tuple: []query.Value,
	right_idx: int,
) -> (ords: []u32, end: query.Run_End) {
	h := run.h
	sp := run.opts.store_join
	if sp == nil || sp.probe_batch == nil {
		return nil, .Done
	}
	run.ec.rows = tuple[:right_idx]
	run.ec.agg_vals = nil
	run.ec.select_vals = nil
	// Evaluate earlier composite-ON left keys first so NULL/NaN short-circuit and error order match unindexed SQL.
	for prev_i in 0 ..< pj.store_key_idx {
		pv, pok := eval_operand_borrowed(&run.ec, j.equi_keys[prev_i].left_expr)
		if !pok { return nil, run.ec.end }
		null_or_nan := is_sql_null(pv) || (query.type_of(pv) == .Number && query.is_nan_value(pv))
		if pv.held { query.release(h, pv) }
		if null_or_nan {
			return nil, .Done
		}
	}
	ek := j.equi_keys[pj.store_key_idx]
	skey, sok := eval_expr(&run.ec, ek.left_expr)
	if !sok { return nil, run.ec.end }
	defer query.release(h, skey)
	if is_sql_null(skey) || (query.type_of(skey) == .Number && query.is_nan_value(skey)) {
		return nil, .Done
	}
	// Evaluate trailing composite-ON left keys as well so runtime errors and NULL/NaN
	// short-circuits match unindexed SQL even when the store probe matches 0 rows.
	for next_i in pj.store_key_idx + 1 ..< len(j.equi_keys) {
		nv, nok := eval_operand_borrowed(&run.ec, j.equi_keys[next_i].left_expr)
		if !nok { return nil, run.ec.end }
		null_or_nan := is_sql_null(nv) || (query.type_of(nv) == .Number && query.is_nan_value(nv))
		if nv.held { query.release(h, nv) }
		if null_or_nan {
			return nil, .Done
		}
	}

	is_temp := query.type_of(skey) == .String && query.value_date_kind(h, skey) != .None
	vs := &pj.store_probed_temp if is_temp else &pj.store_probed_plain
	ords_tbl := &pj.store_ords_temp if is_temp else &pj.store_ords_plain

	if gid, already, fst := query.value_set_find(vs, skey); fst != .Ok {
		return nil, map_heap_end(h)
	} else if already {
		return ords_tbl^[gid][:], .Done
	}

	keys := [1]query.Value{skey}
	bres, pst := sp.probe_batch(sp.ctx, pj.store_handle, .Sql, h, keys[:], pj.store_proj_cols)
	if pst != .Ok {
		return nil, map_heap_end(h)
	}
	alloc := query.heap_allocator(h)
	consumed := 0
	defer {
		for ci in consumed ..< len(bres.rows) {
			query.release(h, bres.rows[ci])
		}
		delete(bres.rows, alloc)
		delete(bres.refs, alloc)
	}

	gid, _, ast := query.value_set_add(vs, skey, detach = true)
	if ast != .Ok {
		return nil, map_heap_end(h)
	}
	for len(ords_tbl^) <= gid {
		empty: [dynamic]u32
		empty.allocator = alloc
		if _, aerr := append(ords_tbl, empty); aerr != nil {
			run.err_msg = "memory budget exceeded"
			return nil, .Exceeded
		}
	}
	if len(bres.rows) == 0 {
		return nil, .Done
	}

	key_ords := make([dynamic]u32, 0, len(bres.rows), alloc)
	ok_ords := false
	defer if !ok_ords { delete(key_ords) }

	for r, ri in bres.rows {
		ref := bres.refs[ri] if ri < len(bres.refs) else u32(len(pj.rows))
		if existing_ord, seen := pj.store_seen_refs[ref]; seen {
			query.release(h, r)
			consumed = ri + 1
			if _, aerr := append(&key_ords, existing_ord); aerr != nil {
				run.err_msg = "memory budget exceeded"
				return nil, .Exceeded
			}
			continue
		}
		if _, aerr := append(&pj.rows, r); aerr != nil {
			run.err_msg = "memory budget exceeded"
			return nil, .Exceeded
		}
		consumed = ri + 1
		if _, rerr := append(&pj.store_row_refs, ref); rerr != nil {
			run.err_msg = "memory budget exceeded"
			return nil, .Exceeded
		}
		ord := u32(len(pj.rows) - 1)
		pj.store_seen_refs[ref] = ord
		if _, aerr := append(&key_ords, ord); aerr != nil {
			run.err_msg = "memory budget exceeded"
			return nil, .Exceeded
		}
	}
	if len(key_ords) > 1 {
		// Sort by persistent `record_ref` so emission matches unindexed table order.
		for i in 1 ..< len(key_ords) {
			cur := key_ords[i]
			cur_ref := pj.store_row_refs[cur]
			k := i
			for k > 0 && pj.store_row_refs[key_ords[k - 1]] > cur_ref {
				key_ords[k] = key_ords[k - 1]
				k -= 1
			}
			key_ords[k] = cur
		}
		w := 1
		for i in 1 ..< len(key_ords) {
			if key_ords[i] != key_ords[w - 1] {
				key_ords[w] = key_ords[i]
				w += 1
			}
		}
		resize(&key_ords, w)
	}
	ords_tbl^[gid] = key_ords
	ok_ords = true
	return ords_tbl^[gid][:], .Done
}

@(private)
prepare_stmt_joins :: proc(
	run: ^Run,
	s: ^Select_Stmt,
	ctes: []Cte_Table,
	shared: ^Shared_Join_Cache,
	out_joins: ^[]Prepared_Join,
	left_slice: []query.Value = nil,
	allow_left_swap := false,
) -> query.Run_End {
	h := run.h
	alloc := query.heap_allocator(h)
	if len(s.joins) == 0 {
		out_joins^ = nil
		return .Done
	}
	pjoins, jerr := make([]Prepared_Join, len(s.joins), alloc)
	if jerr != nil {
		run.err_msg = "memory budget exceeded"
		return .Exceeded
	}
	ok := false
	defer if !ok {
		destroy_prepared_joins(h, pjoins)
	}

	tmp_tuple, terr := make([]query.Value, s.table_count, alloc)
	if terr != nil {
		run.err_msg = "memory budget exceeded"
		return .Exceeded
	}
	defer delete(tmp_tuple, alloc)

	for j, ji in s.joins {
		if j.table.source == .Unnest ||
		   (j.table.source == .Subquery && j.table.is_lateral) ||
		   (j.table.source == .Embed && j.table.is_lateral) {
			pjoins[ji] = {is_correlated = true}
			continue
		}
		right_idx := ji + 1
		pj := &pjoins[ji]
		pj.rows = make([dynamic]query.Value, 0, 32, alloc)

		// Batched lazy persistent store hash-index join acceleration (never materializes full build table).
		// Eligible for INNER, LEFT, SEMI, ANTI equi-joins on an unshadowed `.Aux` catalog table with no nested path;
		// RIGHT/FULL outer joins fall back cleanly to full table load because unmatched right rows are required.
		if sp := run.opts.store_join; sp != nil && sp.find_index != nil && sp.probe_batch != nil &&
		   j.table.source == .Aux && !j.table.is_param && !sql_aux_is_shadowed(run, j.table.name) &&
		   len(j.table.path) == 0 && len(j.equi_keys) > 0 &&
		   (j.kind == .Inner || j.kind == .Left || j.kind == .Semi || j.kind == .Anti) {
			permissive := run.prog.permissive
			req_cols: [dynamic]query.Store_Join_Col_Req
			req_cols.allocator = alloc
			defer delete(req_cols)
			all_right_cols_valid := true
			if !permissive {
				for ek in j.equi_keys {
					pexpr, powned, pfold, pok := sql_expr_to_store_path(ek.right_expr, right_idx, alloc)
					if !pok || powned || (len(pexpr) > 0 && pexpr[0] == '/') {
						if powned { delete(pexpr, alloc) }
						all_right_cols_valid = false
						break
					}
					if _, aerr := append(&req_cols, query.Store_Join_Col_Req{name = pexpr, case_fold = pfold}); aerr != nil {
						all_right_cols_valid = false
						break
					}
				}
			}
			matched_handle: query.Store_Join_Index_Handle
			matched_ek_idx := -1
			if all_right_cols_valid {
				for ek, eki in j.equi_keys {
					pexpr, powned, pfold, pok := sql_expr_to_store_path(ek.right_expr, right_idx, alloc)
					if !pok { continue }
					hnd, hok := sp.find_index(sp.ctx, j.table.name, pexpr, pfold, false, .Sql, permissive, req_cols[:])
					if powned { delete(pexpr, alloc) }
					if hok {
						matched_handle = hnd
						matched_ek_idx = eki
						break
					}
				}
			}
			if matched_ek_idx >= 0 {
				proj_cols, proj_owned := sql_slot_proj_cols(s, right_idx, alloc)
				// Skip eager full-left pre-batch when an un-ordered LIMIT, max_outputs, subquery/CTE,
				// or potentially-erroring `pre_where`/left key expression could diverge from lazy row order.
				short_circuit_limit := s.has_limit && len(s.order_by) == 0 && len(s.group_by) == 0 && !s.is_distinct && !s.has_aggregates && !s.has_windows
				must_lazy := s != run.prog.stmt || run.opts.max_outputs > 0 || short_circuit_limit || sql_expr_can_error(s.pre_where, permissive)
				if !must_lazy {
					for prev_i in 0 ..= matched_ek_idx {
						if sql_expr_can_error(j.equi_keys[prev_i].left_expr, permissive) {
							must_lazy = true
							break
						}
					}
				}
				if ji == 0 && allow_left_swap && !must_lazy {
					defer if proj_owned { delete(proj_cols, alloc) }
					// Collect all non-null, non-NaN left probe keys (respecting `s.pre_where` and earlier equi keys).
					probe_keys := make([dynamic]query.Value, 0, len(left_slice), alloc)
					defer {
						for pk in probe_keys { query.release(h, pk) }
						delete(probe_keys)
					}
					ek := j.equi_keys[matched_ek_idx]
					for lrow in left_slice {
						if !tick_step(&run.ec) { return run.ec.end }
						tmp_tuple[0] = lrow
						run.ec.rows = tmp_tuple[:1]
						run.ec.agg_vals = nil
						run.ec.select_vals = nil
						if s.pre_where != nil {
							tb, pok := eval_predicate(&run.ec, s.pre_where)
							if !pok { return run.ec.end }
							if tb != .True { continue }
						}
						skip_row := false
						for prev_i in 0 ..< matched_ek_idx {
							pv, pok := eval_operand_borrowed(&run.ec, j.equi_keys[prev_i].left_expr)
							if !pok { return run.ec.end }
							null_or_nan := is_sql_null(pv) || (query.type_of(pv) == .Number && query.is_nan_value(pv))
							if pv.held { query.release(h, pv) }
							if null_or_nan {
								skip_row = true
								break
							}
						}
						if skip_row { continue }
						kv, kok := eval_expr(&run.ec, ek.left_expr)
						if !kok { return run.ec.end }
						if is_sql_null(kv) || (query.type_of(kv) == .Number && query.is_nan_value(kv)) {
							query.release(h, kv)
							continue
						}
						if _, aerr := append(&probe_keys, kv); aerr != nil {
							query.release(h, kv)
							run.err_msg = "memory budget exceeded"
							return .Exceeded
						}
					}
					if len(probe_keys) > 0 {
						bres, pst := sp.probe_batch(sp.ctx, matched_handle, .Sql, h, probe_keys[:], proj_cols)
						if pst != .Ok {
							return map_heap_end(h)
						}
						delete(bres.refs, alloc)
						if len(bres.rows) > 0 {
							if rerr := reserve(&pj.rows, len(bres.rows)); rerr != nil {
								for r in bres.rows { query.release(h, r) }
								delete(bres.rows, alloc)
								run.err_msg = "memory budget exceeded"
								return .Exceeded
							}
							for r in bres.rows {
								append(&pj.rows, r)
							}
						}
						delete(bres.rows, alloc)
					}
					pj.has_index = true
					if iend := build_equi_index(run, &pj.index, pj.rows[:], tmp_tuple, right_idx, j.equi_keys, use_right = true, freeze = false, plain_idx_out = &pj.plain_index, has_plain_out = &pj.has_plain_index, had_temporal_out = &pj.has_temporal_build); iend != .Done {
						return iend
					}
					continue
				}
				// O(1)-amortized lazy per-key cached probe path for chained `ji > 0`, streaming, or LIMIT.
				pj.has_index = true
				pj.store_lazy = true
				pj.store_handle = matched_handle
				pj.store_key_idx = matched_ek_idx
				pj.store_proj_cols = proj_cols
				pj.store_proj_owned = proj_owned
				query.value_set_init(&pj.store_probed_plain, h)
				query.value_set_init(&pj.store_probed_temp, h)
				pj.store_ords_plain.allocator = alloc
				pj.store_ords_temp.allocator = alloc
				pj.store_row_refs.allocator = alloc
				pj.store_seen_refs = make(map[u32]u32, 16, alloc)
				continue
			}
		}

		if cend := collect_table_rows(run, j.table, ctes, &pj.rows); cend != .Done {
			return cend
		}
		need_matched := j.kind == .Right || j.kind == .Full
		if need_matched && len(pj.rows) > 0 {
			mb, merr := make([]bool, len(pj.rows), alloc)
			if merr != nil {
				run.err_msg = "memory budget exceeded"
				return .Exceeded
			}
			pj.right_matched = mb
		}

		// Reuse frozen shared read-only Hash_Index if available for this join slot.
		if shared != nil && s == run.prog.stmt && ji < len(shared.slots) && shared.slots[ji].ready {
			pj.has_index = true
			pj.shared_index = &shared.slots[ji].index
			continue
		}

		if len(j.equi_keys) == 0 || j.kind == .Cross {
			continue
		}

		// Build worker-local `query.Hash_Index` with 0-based row ordinals.
		// Swap build side onto materialized `left_slice` when strictly smaller and profitable.
		swap_left := ji == 0 && allow_left_swap && shared == nil &&
			(j.kind == .Inner || j.kind == .Left || j.kind == .Right) &&
			u64(len(left_slice)) * 2 < u64(len(pj.rows)) && len(pj.rows) > 64 &&
			u64(len(left_slice)) <= u64(max(u32)) && u64(len(pj.rows)) <= u64(max(u32))
		if swap_left {
			if j.kind == .Left && len(left_slice) > 0 {
				lm, lerr := make([]bool, len(left_slice), alloc)
				if lerr != nil {
					run.err_msg = "memory budget exceeded"
					return .Exceeded
				}
				pj.left_matched = lm
			}
			if s.pre_where != nil && len(left_slice) > 0 {
				lp, lperr := make([]bool, len(left_slice), alloc)
				if lperr != nil {
					run.err_msg = "memory budget exceeded"
					return .Exceeded
				}
				pj.left_pre_ok = lp
			}
		}

		build_rows := left_slice if swap_left else pj.rows[:]
		key_slot := 0 if swap_left else right_idx
		use_right := !swap_left
		pj.has_index = true
		pj.swapped_left = swap_left
		pre_where := s.pre_where if swap_left else nil
		pre_ok := pj.left_pre_ok if swap_left else nil
		if iend := build_equi_index(run, &pj.index, build_rows, tmp_tuple, key_slot, j.equi_keys, use_right, pre_where, pre_ok, freeze = false, plain_idx_out = &pj.plain_index, has_plain_out = &pj.has_plain_index, had_temporal_out = &pj.has_temporal_build); iend != .Done {
			return iend
		}
	}
	out_joins^ = pjoins
	ok = true
	return .Done
}

@(private)
build_equi_index :: proc(
	run: ^Run,
	idx_out: ^query.Hash_Index,
	rows: []query.Value,
	tmp_tuple: []query.Value,
	key_slot: int,
	equi_keys: []Equi_Key,
	use_right: bool,
	pre_where: ^Expr = nil,
	left_pre_ok: []bool = nil,
	freeze := false,
	plain_idx_out: ^query.Hash_Index = nil,
	has_plain_out: ^bool = nil,
	had_temporal_out: ^bool = nil,
) -> query.Run_End {
	h := run.h
	// Local indexes use `.Temporal` mode for instant equality matching `sql_equal`;
	// frozen shared indexes cannot use `.Temporal` (they bail via `had_temporal_out` if any temporal key appears).
	query.hash_index_init(idx_out, h, query.Key_Mode{} if freeze else query.Key_Mode{.Temporal})
	run.ec.rows = tmp_tuple
	run.ec.agg_vals = nil
	run.ec.select_vals = nil
	for row, idx in rows {
		if !tick_step(&run.ec) {
			return run.ec.end
		}
		tmp_tuple[key_slot] = row
		if pre_where != nil {
			tb, pok := eval_predicate(&run.ec, pre_where)
			if !pok {
				return run.ec.end
			}
			if tb != .True {
				continue
			}
			left_pre_ok[idx] = true
		}
		k, kvalid, kok := eval_join_key(&run.ec, equi_keys, use_right = use_right)
		if !kok {
			return run.ec.end
		}
		if kvalid {
			is_temp := join_key_has_temporal(h, k)
			if is_temp {
				if had_temporal_out != nil {
					had_temporal_out^ = true
				}
				if freeze {
					query.release(h, k)
					return .Done
				}
			}
			ist := query.hash_index_add_ordinal(idx_out, k, query.ABSENT, u32(idx))
			if ist == .Ok && is_temp && plain_idx_out != nil && has_plain_out != nil {
				if !has_plain_out^ {
					query.hash_index_init(plain_idx_out, h)
					has_plain_out^ = true
				}
				if pk, pok := strip_temporal_key(h, k); pok {
					ist = query.hash_index_add_ordinal(plain_idx_out, pk, query.ABSENT, u32(idx))
					query.release(h, pk)
				} else {
					ist = .Error
				}
			}
			query.release(h, k)
			if ist != .Ok {
				return map_heap_end(h)
			}
		}
	}
	res := query.hash_index_freeze(idx_out) if freeze else query.hash_index_seal(idx_out)
	if res != .Ok {
		return map_heap_end(h)
	}
	if has_plain_out != nil && has_plain_out^ && plain_idx_out != nil {
		if pres := query.hash_index_seal(plain_idx_out); pres != .Ok {
			return map_heap_end(h)
		}
	}
	return .Done
}

@(private)
exec_swapped_join_stmt :: proc(
	sub: ^Run,
	s: ^Select_Stmt,
	ctes: []Cte_Table,
	pjoins: []Prepared_Join,
	left_slice: []query.Value,
	need_buf: bool,
	emit: query.Emit_Proc,
	data: rawptr,
) -> query.Run_End {
	h := sub.h
	j := &s.joins[0]
	pj := &pjoins[0]
	if len(left_slice) == 0 && j.kind != .Right {
		return .Done
	}
	tuple := sub.row_scratch[:s.table_count]

	if len(pj.index.groups) > 0 {
		scratch_ords: [dynamic]u32
		scratch_ords.allocator = query.heap_allocator(h)
		defer delete(scratch_ords)
		for rrow, ri in pj.rows {
			if !tick_step(&sub.ec) {
				return sub.ec.end
			}
			tuple[0] = query.NULL
			tuple[1] = rrow
			sub.ec.rows = tuple[:2]
			sub.ec.agg_vals = nil
			sub.ec.select_vals = nil
			rkey, valid, ok := eval_join_key(&sub.ec, j.equi_keys, use_right = true)
			if !ok {
				return sub.ec.end
			}
			if !valid {
				continue
			}
			cand_ords, need_verify, mst := lookup_join_candidates(pj, h, rkey, &scratch_ords)
			query.release(h, rkey)
			if mst != .Ok {
				return map_heap_end(h)
			}
			for ci in 0 ..< len(cand_ords) {
				if !tick_step(&sub.ec) {
					return sub.ec.end
				}
				li := int(cand_ords[ci])
				tuple[0] = left_slice[li]
				tuple[1] = rrow
				if need_verify {
					veq, vok := verify_sql_equi_keys(sub, j, tuple, 1)
					if !vok { return sub.ec.end }
					if !veq { continue }
				}
				if j.residual != nil {
					sub.ec.rows = tuple[:2]
					tb, rok := eval_predicate(&sub.ec, j.residual)
					if !rok {
						return sub.ec.end
					}
					if tb != .True {
						continue
					}
				}
				if len(pj.left_matched) > li {
					pj.left_matched[li] = true
				}
				if len(pj.right_matched) > ri {
					pj.right_matched[ri] = true
				}
				if end := expand_joins(sub, s, ctes, pjoins, 1, tuple, need_buf, emit, data); end != .Done {
					return end
				}
			}
		}
	}

	if j.kind == .Left {
		for lrow, li in left_slice {
			if !tick_step(&sub.ec) {
				return sub.ec.end
			}
			if s.pre_where != nil && (li >= len(pj.left_pre_ok) || !pj.left_pre_ok[li]) {
				continue
			}
			if li < len(pj.left_matched) && pj.left_matched[li] {
				continue
			}
			tuple[0] = lrow
			tuple[1] = query.NULL
			if end := expand_joins(sub, s, ctes, pjoins, 1, tuple, need_buf, emit, data); end != .Done {
				return end
			}
		}
	}
	return .Done
}

@(private)
destroy_prepared_joins :: proc(h: ^query.Heap, pjoins: []Prepared_Join) {
	if len(pjoins) == 0 {
		return
	}
	alloc := query.heap_allocator(h)
	for &pj in pjoins {
		if pj.has_index && !pj.store_lazy && pj.shared_index == nil {
			query.hash_index_destroy(&pj.index)
		}
		if pj.has_plain_index {
			query.hash_index_destroy(&pj.plain_index)
		}
		if pj.store_lazy {
			query.value_set_destroy(&pj.store_probed_plain)
			for &ol in pj.store_ords_plain { delete(ol) }
			delete(pj.store_ords_plain)
			query.value_set_destroy(&pj.store_probed_temp)
			for &ol in pj.store_ords_temp { delete(ol) }
			delete(pj.store_ords_temp)
			delete(pj.store_row_refs)
			delete(pj.store_seen_refs)
			if pj.store_proj_owned {
				delete(pj.store_proj_cols, alloc)
			}
		}
		for r in pj.rows {
			query.release(h, r)
		}
		delete(pj.rows)
		delete(pj.right_matched, alloc)
		delete(pj.left_matched, alloc)
		delete(pj.left_pre_ok, alloc)
	}
	delete(pjoins, alloc)
}

@(private = "file", cold)
join_expansion_exceeded :: #force_no_inline proc(run: ^Run) -> bool {
	eval_ctx_destroy_err(&run.ec)
	run.ec.end = .Exceeded
	run.ec.err_msg = "join expansion exceeded limit"
	run.err_msg = "join expansion exceeded limit"
	return false
}

@(private = "file")
tick_join_expansion :: #force_inline proc(run: ^Run) -> bool {
	if run.opts.budget.expansion == 0 {
		return true
	}
	run.ec.join_expanded += 1
	if run.ec.join_expanded > run.opts.budget.expansion {
		return join_expansion_exceeded(run)
	}
	return true
}

@(private)
expand_joins :: proc(
	run: ^Run,
	s: ^Select_Stmt,
	ctes: []Cte_Table,
	pjoins: []Prepared_Join,
	ji: int,
	tuple: []query.Value,
	need_buf: bool,
	emit: query.Emit_Proc,
	data: rawptr,
) -> query.Run_End {
	if ji > 0 && !tick_join_expansion(run) {
		return .Exceeded
	}
	if ji >= len(s.joins) {
		return process_joined_tuple(run, s, tuple, need_buf, emit, data)
	}
	if !tick_step(&run.ec) {
		run.err_msg = ""
		return run.ec.end
	}
	h := run.h
	alloc := query.heap_allocator(h)
	j := &s.joins[ji]
	pj := &pjoins[ji]
	right_idx := ji + 1

	// Correlated per-tuple UNNEST / LATERAL subquery / LATERAL embed expansion.
	if pj.is_correlated {
		corr_rows := make([dynamic]query.Value, 0, 8, alloc)
		defer {
			for cr in corr_rows { query.release(h, cr) }
			delete(corr_rows)
		}
		if j.table.source == .Unnest {
			run.ec.rows = tuple[:right_idx]
			run.ec.agg_vals = nil
			run.ec.select_vals = nil
			if uend := eval_unnest_rows(&run.ec, j.table, &corr_rows); uend != .Done {
				return uend
			}
		} else if j.table.source == .Subquery {
			// Preserve ancestor outer rows + preceding local tuple slots for nested LATERAL.
			sub_outer := tuple[:right_idx]
			outer_heap: []query.Value
			if len(run.ec.outer_rows) > 0 {
				oh, oerr := make([]query.Value, len(run.ec.outer_rows) + right_idx, alloc)
				if oerr != nil {
					run.err_msg = "memory budget exceeded"
					return .Exceeded
				}
				copy(oh[:len(run.ec.outer_rows)], run.ec.outer_rows)
				copy(oh[len(run.ec.outer_rows):], tuple[:right_idx])
				outer_heap = oh
				sub_outer = oh
			}
			defer if outer_heap != nil {
				delete(outer_heap, alloc)
			}
			rcap := Row_Capture{h = h, dst = &corr_rows, col_aliases = j.table.col_aliases}
			cend := exec_materialized_stmt(run, j.table.subquery, ctes, sub_outer, row_capture_emit, &rcap)
			if h.tainted || rcap.tainted {
				return .Tainted
			}
			if rcap.oom {
				run.err_msg = "memory budget exceeded"
				return .Exceeded
			}
			if cend != .Done && cend != .Stopped {
				return cend
			}
		} else if j.table.source == .Embed {
			if j.table.embed_src_table >= 0 && j.table.embed_src_table < right_idx {
				if eend := run_table_embed_on_value(run, j.table, tuple[j.table.embed_src_table], &corr_rows); eend != .Done {
					return eend
				}
			} else {
				if cend := collect_table_rows(run, j.table, ctes, &corr_rows); cend != .Done {
					return cend
				}
			}
		}

		matched_any := false
		if j.kind == .Semi || j.kind == .Anti {
			for cand in corr_rows {
				if !tick_step(&run.ec) {
					return run.ec.end
				}
				tuple[right_idx] = cand
				if j.on != nil {
					run.ec.rows = tuple[:right_idx + 1]
					tb, ok := eval_predicate(&run.ec, j.on)
					if !ok { return run.ec.end }
					if tb != .True { continue }
				}
				matched_any = true
				break
			}
			tuple[right_idx] = query.NULL
			keep := matched_any if j.kind == .Semi else !matched_any
			if keep {
				return expand_joins(run, s, ctes, pjoins, ji + 1, tuple, need_buf, emit, data)
			}
			return .Done
		}

		for cand in corr_rows {
			if !tick_step(&run.ec) {
				return run.ec.end
			}
			tuple[right_idx] = cand
			if j.on != nil {
				run.ec.rows = tuple[:right_idx + 1]
				tb, ok := eval_predicate(&run.ec, j.on)
				if !ok { return run.ec.end }
				if tb != .True { continue }
			}
			matched_any = true
			if end := expand_joins(run, s, ctes, pjoins, ji + 1, tuple, need_buf, emit, data); end != .Done {
				return end
			}
		}
		if !matched_any && j.kind == .Left {
			tuple[right_idx] = query.NULL
			return expand_joins(run, s, ctes, pjoins, ji + 1, tuple, need_buf, emit, data)
		}
		return .Done
	}

	// Indexed or full-scan right candidates (all addressed by 0-based ordinal into `pj.rows`).
	use_ords := false
	need_verify := false
	cand_ords: []u32
	scratch_ords: [dynamic]u32
	scratch_ords.allocator = alloc
	defer delete(scratch_ords)
	if pj.has_index {
		use_ords = true
		if pj.store_lazy {
			ords, lend := store_lazy_lookup_ords(run, j, pj, tuple, right_idx)
			if lend != .Done {
				return lend
			}
			cand_ords = ords
			need_verify = true
		} else {
			run.ec.rows = tuple[:right_idx]
			run.ec.agg_vals = nil
			run.ec.select_vals = nil
			lkey, valid, ok := eval_join_key(&run.ec, j.equi_keys, use_right = false)
			if !ok {
				return run.ec.end
			}
			if valid {
				ords, nv, mst := lookup_join_candidates(pj, h, lkey, &scratch_ords)
				query.release(h, lkey)
				if mst != .Ok {
					return map_heap_end(h)
				}
				cand_ords = ords
				need_verify = nv
			}
		}
	}

	pred := j.residual if pj.has_index else j.on
	cand_count := len(cand_ords) if use_ords else len(pj.rows)
	matched_any := false

	is_semi_anti := j.kind == .Semi || j.kind == .Anti
	for ci in 0 ..< cand_count {
		if !tick_step(&run.ec) {
			return run.ec.end
		}
		ri := int(cand_ords[ci]) if use_ords else ci
		tuple[right_idx] = pj.rows[ri]
		if need_verify {
			veq, vok := verify_sql_equi_keys(run, j, tuple, right_idx)
			if !vok { return run.ec.end }
			if !veq { continue }
		}
		if pred != nil {
			run.ec.rows = tuple[:right_idx + 1]
			tb, ok := eval_predicate(&run.ec, pred)
			if !ok {
				return run.ec.end
			}
			if tb != .True {
				continue
			}
		}
		matched_any = true
		if is_semi_anti {
			break
		}
		if len(pj.right_matched) > ri {
			pj.right_matched[ri] = true
		}
		if end := expand_joins(run, s, ctes, pjoins, ji + 1, tuple, need_buf, emit, data); end != .Done {
			return end
		}
	}
	emit_null := (matched_any == (j.kind == .Semi)) if is_semi_anti else (!matched_any && (j.kind == .Left || j.kind == .Full))
	if emit_null {
		tuple[right_idx] = query.NULL
		return expand_joins(run, s, ctes, pjoins, ji + 1, tuple, need_buf, emit, data)
	}
	return .Done
}
