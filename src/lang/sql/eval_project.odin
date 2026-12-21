package sql

import "core:fmt"
import "stury:lib/query"

// Inserts `k -> v` into `dst`, disambiguating duplicate keys with `_2`, `_3`, ... so `SELECT *`
// across joined tables or repeated columns never silently overwrites an earlier column.
// Consumes `k` and `v` on both success and failure.
@(private)
object_put_unique :: proc(h: ^query.Heap, dst: ^query.Value, k, v: query.Value) -> query.Status {
	base := query.text_of(k)
	ex, est := query.member(h, dst^, base)
	if est != .Ok {
		query.release(h, ex)
		query.release(h, k)
		query.release(h, v)
		return est
	}
	if ex.kind == .Absent {
		query.release(h, ex)
		return query.object_put(h, dst, k, v)
	}
	query.release(h, ex)
	buf: [128]u8 = ---
	for suffix := 2; ; suffix += 1 {
		cand: string
		heap_cand := false
		if len(base) + 22 <= len(buf) {
			cand = fmt.bprintf(buf[:], "%s_%d", base, suffix)
		} else {
			cand = fmt.aprintf("%s_%d", base, suffix, allocator = query.heap_allocator(h))
			if len(cand) == 0 {
				query.release(h, k)
				query.release(h, v)
				h.err = {kind = .Memory}
				return .Error
			}
			heap_cand = true
		}
		ex2, est2 := query.member(h, dst^, cand)
		if est2 != .Ok {
			if heap_cand { delete(cand, query.heap_allocator(h)) }
			query.release(h, ex2)
			query.release(h, k)
			query.release(h, v)
			return est2
		}
		free_name := ex2.kind == .Absent
		query.release(h, ex2)
		if free_name {
			nk, nst := query.text_value(h, cand)
			if heap_cand { delete(cand, query.heap_allocator(h)) }
			query.release(h, k)
			if nst != .Ok {
				query.release(h, v)
				return nst
			}
			return query.object_put(h, dst, nk, v)
		}
		if heap_cand { delete(cand, query.heap_allocator(h)) }
	}
}

// Output row projection (`build_select_row`, `SELECT *` / `table.*` expansion)
// and `Row_Capture` column-alias projection for CTEs, subqueries, and table embeds.

// Wraps `val` into a single-entry object `{col: val}`, consuming `val` on both success and failure.
@(private)
wrap_single_col_object :: proc(h: ^query.Heap, col: string, val: query.Value, copy_key := false) -> (obj: query.Value, st: query.Status) {
	obj, st = query.make_object(h, 1)
	if st != .Ok {
		query.release(h, val)
		return query.ABSENT, st
	}
	k := query.text_borrowed(col)
	if copy_key {
		kst: query.Status
		k, kst = query.text_value(h, col)
		if kst != .Ok {
			query.release(h, val)
			query.release(h, obj)
			return query.ABSENT, kst
		}
	}
	st = query.object_put(h, &obj, k, val)
	if st != .Ok {
		query.release(h, obj)
		return query.ABSENT, st
	}
	return obj, .Ok
}

// Shared capture helper for CTEs, subqueries, LATERAL derived tables, and table-valued `~<lang>` embeds.
@(private)
Row_Capture :: struct {
	h:                ^query.Heap,
	dst:              ^[dynamic]query.Value,
	col_aliases:      []string,
	copy_col_aliases: bool, // copy alias strings into `h` when caller frees alias storage before rows expire
	strict_cols:      bool, // reject rows whose column count differs from `len(col_aliases)`
	col_mismatch:     bool,
	oom:              bool,
	tainted:          bool,
}

@(private)
row_capture_emit :: proc(raw: rawptr, v: query.Value) -> bool {
	c := (^Row_Capture)(raw)
	row := v
	if len(c.col_aliases) > 0 {
		if query.type_of(v) == .Object {
			n := query.length_of(c.h, v)
			if c.h.tainted {
				query.release(c.h, v)
				c.tainted = true
				return false
			}
			if c.strict_cols && n != len(c.col_aliases) {
				query.release(c.h, v)
				c.col_mismatch = true
				return false
			}
			obj, ost := query.make_object(c.h, max(n, len(c.col_aliases)))
			if ost != .Ok {
				query.release(c.h, v)
				if c.h.tainted { c.tainted = true } else { c.oom = true }
				return false
			}
			cur, cst := query.cursor_open(c.h, v)
			if c.h.tainted || cst != .Ok {
				query.cursor_close(&cur)
				query.release(c.h, obj)
				query.release(c.h, v)
				if c.h.tainted { c.tainted = true } else { c.oom = true }
				return false
			}
			fi := 0
			for {
				fk, fv, more, nst := query.cursor_next(c.h, &cur)
				if c.h.tainted || nst != .Ok {
					query.release(c.h, fk)
					query.release(c.h, fv)
					query.cursor_close(&cur)
					query.release(c.h, obj)
					query.release(c.h, v)
					if c.h.tainted { c.tainted = true } else { c.oom = true }
					return false
				}
				if !more {
					break
				}
				put_k := fk
				if fi < len(c.col_aliases) {
					query.release(c.h, fk)
					if c.copy_col_aliases {
						kst: query.Status
						put_k, kst = query.text_value(c.h, c.col_aliases[fi])
						if kst != .Ok {
							query.release(c.h, fv)
							query.cursor_close(&cur)
							query.release(c.h, obj)
							query.release(c.h, v)
							if c.h.tainted { c.tainted = true } else { c.oom = true }
							return false
						}
					} else {
						put_k = query.text_borrowed(c.col_aliases[fi])
					}
				}
				if object_put_unique(c.h, &obj, put_k, fv) != .Ok {
					query.cursor_close(&cur)
					query.release(c.h, obj)
					query.release(c.h, v)
					if c.h.tainted { c.tainted = true } else { c.oom = true }
					return false
				}
				fi += 1
			}
			query.cursor_close(&cur)
			query.release(c.h, v)
			row = obj
		} else if c.strict_cols && len(c.col_aliases) != 1 {
			query.release(c.h, v)
			c.col_mismatch = true
			return false
		} else if len(c.col_aliases) == 1 {
			wobj, wst := wrap_single_col_object(c.h, c.col_aliases[0], v, c.copy_col_aliases)
			if wst != .Ok {
				if c.h.tainted { c.tainted = true } else { c.oom = true }
				return false
			}
			row = wobj
		}
	}
	if _, err := append(c.dst, row); err != nil {
		query.release(c.h, row)
		c.oom = true
		return false
	}
	return true
}

@(private = "file")
scalar_star_key :: proc "contextless" (tbl: Table_Ref) -> string {
	if tbl.has_alias && tbl.alias != "" {
		return tbl.alias
	}
	if tbl.source == .Unnest {
		return "unnest"
	}
	return "value"
}

// Builds the output row object for `s.items` (reusing already-populated non-`.Absent` entries in `out_select_vals`).
@(private)
build_select_row :: proc(
	run: ^Run,
	s: ^Select_Stmt,
	tuple: []query.Value,
	agg_vals: []query.Value,
	out_select_vals: []query.Value,
) -> (res: query.Value, ok: bool) {
	h := run.h
	// Zero-copy fast path for `SELECT *` with no joins.
	if len(s.items) == 1 && s.items[0].kind == .Star && len(tuple) == 1 && out_select_vals == nil {
		row := tuple[0]
		if query.type_of(row) == .Object {
			return query.retain(row), true
		}
		obj, ost := query.make_object(h, 1)
		if ost != .Ok {
			_, _ = ec_fail_heap(&run.ec)
			return query.ABSENT, false
		}
		key := scalar_star_key(s.from)
		if query.object_put(h, &obj, query.text_borrowed(key), query.retain(row)) != .Ok {
			query.release(h, obj)
			_, _ = ec_fail_heap(&run.ec)
			return query.ABSENT, false
		}
		return obj, true
	}

	run.ec.rows = tuple
	run.ec.agg_vals = agg_vals
	run.ec.select_vals = nil

	obj, ost := query.make_object(h, len(s.items))
	if ost != .Ok {
		_, _ = ec_fail_heap(&run.ec)
		return query.ABSENT, false
	}
	defer if !ok {
		query.release(h, obj)
	}

	single_from := len(s.joins) == 0
	for item, i in s.items {
		switch item.kind {
		case .Star:
			for row, ti in tuple {
				tbl := stmt_table_at(s, ti)
				using_skip: []string
				if ti > 0 && ti - 1 < len(s.joins) {
					using_skip = s.joins[ti - 1].using_cols
				}
				if !copy_table_star_members(h, &obj, row, tbl, &run.ec, using_skip, single_from) {
					return query.ABSENT, false
				}
			}
			if out_select_vals != nil {
				out_select_vals[i] = query.NULL
			}
		case .Table_Star:
			if item.table_idx >= 0 && item.table_idx < len(tuple) {
				tbl := stmt_table_at(s, item.table_idx)
				if !copy_table_star_members(h, &obj, tuple[item.table_idx], tbl, &run.ec, nil, single_from) {
					return query.ABSENT, false
				}
			}
			if out_select_vals != nil {
				out_select_vals[i] = query.NULL
			}
		case .Expr:
			v: query.Value
			if out_select_vals != nil && out_select_vals[i].kind != .Absent {
				v = query.retain(out_select_vals[i])
			} else {
				vok: bool
				e := item.expr
				if !run.ec.steps.active && e != nil && e.kind == .Path && e.table_idx >= 0 && !e.is_outer && !e.whole_row && e.alias_ref < 0 && len(e.steps) == 1 && e.table_idx < len(tuple) {
					found_col: bool
					miss_col: string
					v, found_col, miss_col, vok = eval_path_on_row(&run.ec, tuple[e.table_idx], e.steps, e.step_ci)
					if vok && !found_col && !run.ec.permissive && miss_col != "" {
						query.release(h, v)
						_, _ = ec_fail_unknown_col(&run.ec, miss_col)
						vok = false
					}
				} else {
					v, vok = eval_expr(&run.ec, e)
				}
				if !vok {
					return query.ABSENT, false
				}
				if v.kind == .Absent {
					v = query.NULL
				}
				if out_select_vals != nil {
					out_select_vals[i] = query.retain(v)
				}
			}
			// `item.alias` lives in `prog.arena` and outlives the run -> zero-alloc borrowed key.
			pst: query.Status
			if s.select_aliases_unique {
				pst = query.object_put_fresh(h, &obj, query.text_borrowed(item.alias), v)
			} else {
				pst = object_put_unique(h, &obj, query.text_borrowed(item.alias), v)
			}
			if pst != .Ok {
				_, _ = ec_fail_heap(&run.ec)
				return query.ABSENT, false
			}
		}
	}
	return obj, true
}

@(private = "file")
copy_table_star_members :: proc(
	h: ^query.Heap,
	dst: ^query.Value,
	src: query.Value,
	tbl: Table_Ref,
	ec: ^Eval_Ctx,
	skip_existing: []string = nil,
	single_from := false,
) -> bool {
	if is_sql_null(src) {
		// Preserve null scalar rows consistently with the single-table fast path (and unmatched LEFT JOIN UNNEST).
		if single_from || (tbl.source == .Unnest && len(tbl.col_aliases) == 0 && !tbl.with_ordinality) {
			if object_put_unique(h, dst, query.text_borrowed(scalar_star_key(tbl)), query.NULL) != .Ok {
				_, _ = ec_fail_heap(ec)
				return false
			}
		}
		return true
	}
	if query.type_of(src) != .Object {
		// Scalar/array row (e.g. `UNNEST(o.tags) AS tag` or scalar table embed): emit `{key: src}` instead of dropping.
		if object_put_unique(h, dst, query.text_borrowed(scalar_star_key(tbl)), query.retain(src)) != .Ok {
			_, _ = ec_fail_heap(ec)
			return false
		}
		return true
	}
	cur, cst := query.cursor_open(h, src)
	if h.tainted || cst != .Ok {
		query.cursor_close(&cur)
		_, _ = ec_fail_heap(ec)
		return false
	}
	defer query.cursor_close(&cur)
	for {
		k, v, more, nst := query.cursor_next(h, &cur)
		if h.tainted || nst != .Ok {
			query.release(h, k)
			query.release(h, v)
			_, _ = ec_fail_heap(ec)
			return false
		}
		if !more {
			break
		}
		if len(skip_existing) > 0 && in_name_list_fold(skip_existing, query.text_of(k)) {
			existing, est := query.member(h, dst^, query.text_of(k))
			if h.tainted || est != .Ok {
				query.release(h, existing)
				query.release(h, k)
				query.release(h, v)
				_, _ = ec_fail_heap(ec)
				return false
			}
			keep_existing := !is_sql_null(existing)
			query.release(h, existing)
			if keep_existing {
				query.release(h, k)
				query.release(h, v)
				continue
			}
			if query.object_put(h, dst, k, v) != .Ok {
				_, _ = ec_fail_heap(ec)
				return false
			}
			continue
		}
		if object_put_unique(h, dst, k, v) != .Ok {
			_, _ = ec_fail_heap(ec)
			return false
		}
	}
	return true
}

@(private)
eval_order_keys :: proc(
	run: ^Run,
	s: ^Select_Stmt,
	tuple: []query.Value,
	agg_vals: []query.Value,
	select_vals: []query.Value,
) -> (keys: []query.Value, ok: bool) {
	if len(s.order_by) == 0 {
		return nil, true
	}
	h := run.h
	alloc := query.heap_allocator(h)
	out, err := make([]query.Value, len(s.order_by), alloc)
	if err != nil {
		run.err_msg = "memory budget exceeded"
		run.ec.end = .Exceeded
		return nil, false
	}
	filled := 0
	defer if !ok {
		for i in 0 ..< filled { query.release(h, out[i]) }
		delete(out, alloc)
	}
	run.ec.rows = tuple
	run.ec.agg_vals = agg_vals
	run.ec.select_vals = select_vals
	for oi, i in s.order_by {
		if oi.ordinal > 0 && oi.ordinal <= len(select_vals) {
			out[i] = query.retain(select_vals[oi.ordinal - 1])
			filled = i + 1
			continue
		}
		kv, kok := eval_expr(&run.ec, oi.expr)
		if !kok {
			return nil, false
		}
		if kv.kind == .Absent {
			kv = query.NULL
		}
		out[i] = kv
		filled = i + 1
	}
	return out, true
}
