package sql

import "stury:lib/core/tape"
import "stury:lib/query"

// Streaming document/row feed (`run_doc`, `run_row`, `run_finish`),
// joined-tuple processing, output row projection, and `SELECT *` expansion.

@(private)
expr_refs_local_path :: proc(e: ^Expr, max_depth: int) -> bool {
	if e == nil {
		return true
	}
	return expr_any(e, proc(n: ^Expr, _: rawptr) -> (bool, bool) {
		if n.kind == .Path {
			return !n.is_outer, true
		}
		if (n.kind == .Embed || n.kind == .Array_Embed || n.kind == .Exists_Embed) && n.a == nil {
			return true, true
		}
		return false, false
	}, nil, max_depth, on_depth = true)
}

// Feeds one document (either a framed record row, an unframed JSON/YAML/CBOR array, or a single object) into `run`.
run_doc :: proc(run: ^Run, root: query.Value, is_framed_row: bool, emit: Emit_Proc, data: rawptr) -> Run_End {
	h := run.h
	run.err_msg = ""
	eval_ctx_destroy_err(&run.ec)
	run.ec.end = .Done
	if h.tainted {
		return .Tainted
	}
	if run.limit_reached {
		return .Stopped
	}
	s := run.prog.stmt

	// Deferred CTE / self-join / FROM-aux / RIGHT-FULL join mode:
	// store detached raw root docs so every CTE/table-ref can navigate its own `tbl.path`.
	if run.deferred_main {
		if !tick_step(&run.ec) {
			return run.ec.end
		}
		run.main_is_framed = is_framed_row
		if uses_main_input(run.prog) {
			dem := plan_for_framing(run.prog, is_framed_row).main
			dv, dst := detach_row_for_pipeline(h, dem, root)
			if dst != .Ok {
				return map_heap_end(h)
			}
			if _, aerr := append(&run.main_rows, dv); aerr != nil {
				query.release(h, dv)
				run.err_msg = "memory budget exceeded"
				return .Exceeded
			}
		}
		return .Done
	}

	// Refuse partial framed records up front when one record can expand into >1 tuple inside
	// a stateful streaming pipeline, guaranteeing zero partial commits before taint fallback.
	if is_framed_row && is_stateful_multi_row_pipeline(run.prog) && query.value_has_partial(root) {
		h.tainted = true
		return .Tainted
	}

	if !s.has_from && !run.prog.reads_main {
		if run.emitted_const_row {
			return .Done
		}
		run.emitted_const_row = true
		return run_row(run, query.NULL, emit, data)
	}
	if !s.has_from && !is_framed_row {
		return run_row(run, root, emit, data)
	}

	// Table-valued `FROM ~<lang>('...' [, src])` from main input:
	// pass each root document/record directly to the embedded language without unwrapping top-level arrays.
	if s.from.source == .Embed && table_embed_uses_main(s.from) {
		target := query.retain(root)
		if s.from.embed_src != nil && len(s.from.embed_src.path) > 0 {
			next, found, _, ok := eval_path_on_row(&run.ec, root, s.from.embed_src.path)
			query.release(h, target)
			if !ok {
				return run.ec.end
			}
			if !found || is_sql_null(next) {
				query.release(h, next)
				return .Done
			}
			target = next
		}
		defer query.release(h, target)
		Stream_Embed_Ctx :: struct {
			run:      ^Run,
			emit:     Emit_Proc,
			data:     rawptr,
			wrap_col: string,
			end:      Run_End,
		}
		wrap_col := s.from.col_aliases[0] if len(s.from.col_aliases) == 1 else ""
		sctx := Stream_Embed_Ctx{run = run, emit = emit, data = data, wrap_col = wrap_col, end = .Done}
		scb :: proc(d: rawptr, v: query.Value) -> bool {
			c := (^Stream_Embed_Ctx)(d)
			row := v
			if c.wrap_col != "" {
				obj, ost := query.make_object(c.run.h, 1)
				if ost != .Ok {
					query.release(c.run.h, v)
					c.end = map_heap_end(c.run.h)
					return false
				}
				if query.object_put(c.run.h, &obj, query.text_borrowed(c.wrap_col), v) != .Ok {
					query.release(c.run.h, obj)
					c.end = map_heap_end(c.run.h)
					return false
				}
				row = obj
			}
			end := run_row(c.run, row, c.emit, c.data)
			query.release(c.run.h, row)
			if end != .Done {
				c.end = end
				return false
			}
			return true
		}
		eend := run_embed_program(&run.ec, s.from.embed_idx, target, max_outputs = 0, emit = scb, emit_data = &sctx)
		if sctx.end != .Done {
			return sctx.end
		}
		if eend != .Done && eend != .Stopped {
			return eend
		}
		return .Done
	}

	// Standalone `FROM UNNEST(expr)` streaming directly from root or top-level array rows.
	if s.from.source == .Unnest {
		feed_one_unnest :: proc(run: ^Run, tbl: Table_Ref, row_val: query.Value, emit: Emit_Proc, data: rawptr) -> Run_End {
			h := run.h
			local_row := [1]query.Value{row_val}
			prev_rows := run.ec.rows
			run.ec.rows = local_row[:]
			urows, uerr := make([dynamic]query.Value, 0, 8, query.heap_allocator(h))
			if uerr != nil {
				run.ec.rows = prev_rows
				run.err_msg = "memory budget exceeded"
				return .Exceeded
			}
			defer {
				run.ec.rows = prev_rows
				for ur in urows { query.release(h, ur) }
				delete(urows)
			}
			uend := eval_unnest_rows(&run.ec, tbl, &urows)
			if uend != .Done {
				return uend
			}
			for ur in urows {
				if rend := run_row(run, ur, emit, data); rend != .Done {
					return rend
				}
			}
			return .Done
		}
		if !is_framed_row && query.type_of(root) == .Array && expr_refs_local_path(s.from.unnest_expr, run.ec.max_depth) {
			cur, cst := query.cursor_open(h, root)
			if h.tainted || cst != .Ok {
				query.cursor_close(&cur)
				return .Tainted if h.tainted else map_heap_end(h)
			}
			defer query.cursor_close(&cur)
			for {
				if !tick_step(&run.ec) {
					return run.ec.end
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
				end := feed_one_unnest(run, s.from, elem, emit, data)
				query.release(h, elem)
				if end != .Done {
					return end
				}
			}
			return .Done
		}
		return feed_one_unnest(run, s.from, root, emit, data)
	}

	if is_framed_row && len(s.from.path) == 0 {
		return run_row(run, root, emit, data)
	}

	// Navigate optional `FROM input.path` (e.g. `FROM _.orders`).
	target := query.retain(root)
	if len(s.from.path) > 0 {
		next, found, _, ok := eval_path_on_row(&run.ec, root, s.from.path)
		query.release(h, target)
		if !ok {
			return run.ec.end
		}
		if !found || is_sql_null(next) {
			query.release(h, next)
			return .Done
		}
		target = next
	}
	defer query.release(h, target)

	if h.tainted {
		return .Tainted
	}
	vt := query.type_of(target)
	if vt == .Array {
		// Direct tape-node array walk for complete document arrays: avoids per-row `cursor_next`
		// retain/release churn and binds unique-key `Tabular_Ext` tables for O(1) cached column access.
		if target.kind == .Node {
			d := (^query.Doc_Block)(target.p)
			arr_at := tape.Node_Index(target.n)
			nodes := raw_data(d.doc.nodes)
			arr_node := nodes[arr_at]
			if arr_node.kind == .Array && arr_node.spelling & tape.CONTAINER_PARTIAL == 0 {
				start_at := arr_at + 1
				end_at := arr_at + tape.Node_Index(arr_node.n)
				prev_tab_doc := run.ec.tab_doc
				prev_tab_tbl := run.ec.tab_tbl
				prev_tab_end := run.ec.tab_end
				defer {
					run.ec.tab_doc = prev_tab_doc
					run.ec.tab_tbl = prev_tab_tbl
					run.ec.tab_end = prev_tab_end
					run.ec.tab_cache_n = 0
				}
				if d.doc.ext != nil {
					if tab_ext, is_tab := &d.doc.ext.format.(tape.Tabular_Ext); is_tab {
						for tbl in tab_ext.tables {
							if tbl.node == arr_at {
								start_at = tbl.first_row
								if bool(tbl.unique_keys) && tbl.keys_n > 0 && d.doc.partial == nil {
									run.ec.tab_doc = d
									run.ec.tab_tbl = tbl
									run.ec.tab_end = end_at
									run.ec.tab_cache_n = 0
								}
								break
							}
						}
					}
				}
				need_buf := !run.use_groups && !run.stream_limit && (s.is_distinct || len(s.order_by) > 0)
				no_joins := len(s.joins) == 0
				for at := start_at; at < end_at; {
					if run.limit_reached {
						return .Stopped
					}
					if h.tainted {
						return .Tainted
					}
					if !tick_step(&run.ec) {
						return run.ec.end
					}
					elem_node := nodes[at]
					next_at := at + (tape.Node_Index(elem_node.n) if elem_node.kind > .Plain else 1)
					end: Run_End
					if elem_node.kind >= .Array {
						// Container node: `target` already keeps `d` alive for the whole loop.
						run.row_scratch[0] = {p = d, n = u32(at), kind = .Node, held = true}
						if no_joins {
							end = process_joined_tuple(run, s, run.row_scratch[:1], need_buf, emit, data)
						} else if s.pre_where != nil {
							run.ec.rows = run.row_scratch[:1]
							run.ec.agg_vals = nil
							run.ec.select_vals = nil
							tb, pok := eval_predicate(&run.ec, s.pre_where)
							if !pok {
								return run.ec.end
							}
							if tb == .True {
								end = expand_joins(run, s, nil, run.joins, 0, run.row_scratch[:s.table_count], need_buf, emit, data)
							}
						} else {
							end = expand_joins(run, s, nil, run.joins, 0, run.row_scratch[:s.table_count], need_buf, emit, data)
						}
					} else {
						elem, est := query.node_at(h, d, at)
						if est != .Ok {
							return map_heap_end(h)
						}
						run.row_scratch[0] = elem
						if no_joins {
							end = process_joined_tuple(run, s, run.row_scratch[:1], need_buf, emit, data)
						} else if s.pre_where != nil {
							run.ec.rows = run.row_scratch[:1]
							run.ec.agg_vals = nil
							run.ec.select_vals = nil
							tb, pok := eval_predicate(&run.ec, s.pre_where)
							if !pok {
								query.release(h, elem)
								return run.ec.end
							}
							if tb == .True {
								end = expand_joins(run, s, nil, run.joins, 0, run.row_scratch[:s.table_count], need_buf, emit, data)
							}
						} else {
							end = expand_joins(run, s, nil, run.joins, 0, run.row_scratch[:s.table_count], need_buf, emit, data)
						}
						query.release(h, elem)
					}
					if end != .Done {
						return end
					}
					at = next_at
				}
				return .Done
			}
		}

		cur, cst := query.cursor_open(h, target)
		if h.tainted || cst != .Ok {
			query.cursor_close(&cur)
			return .Tainted if h.tainted else map_heap_end(h)
		}
		defer query.cursor_close(&cur)
		for {
			if !tick_step(&run.ec) {
				return run.ec.end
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
			end := run_row(run, elem, emit, data)
			query.release(h, elem)
			if end != .Done {
				return end
			}
		}
		return .Done
	}
	if vt == .Absent {
		return .Done
	}
	return run_row(run, target, emit, data)
}

// Feeds a single input row from the main source into `run`.
run_row :: proc(run: ^Run, row: query.Value, emit: Emit_Proc, data: rawptr) -> Run_End {
	h := run.h
	run.err_msg = ""
	eval_ctx_destroy_err(&run.ec)
	run.ec.end = .Done
	if h.tainted {
		return .Tainted
	}
	if run.limit_reached {
		return .Stopped
	}
	if !tick_step(&run.ec) {
		return run.ec.end
	}

	if run.deferred_main {
		run.main_is_framed = true
		if uses_main_input(run.prog) {
			dem := run.prog.plan.main
			dv, dst := detach_row_for_pipeline(h, dem, row)
			if dst != .Ok {
				return map_heap_end(h)
			}
			if _, aerr := append(&run.main_rows, dv); aerr != nil {
				query.release(h, dv)
				run.err_msg = "memory budget exceeded"
				return .Exceeded
			}
		}
		return .Done
	}

	s := run.prog.stmt
	run.row_scratch[0] = row
	need_buf := !run.use_groups && !run.stream_limit && (s.is_distinct || len(s.order_by) > 0)

	if len(s.joins) == 0 {
		return process_joined_tuple(run, s, run.row_scratch[:1], need_buf, emit, data)
	}
	if s.pre_where != nil {
		run.ec.rows = run.row_scratch[:1]
		run.ec.agg_vals = nil
		run.ec.select_vals = nil
		tb, pok := eval_predicate(&run.ec, s.pre_where)
		if !pok {
			return run.ec.end
		}
		if tb != .True {
			return .Done
		}
	}

	return expand_joins(run, s, nil, run.joins, 0, run.row_scratch[:s.table_count], need_buf, emit, data)
}

// Finalizes any grouped/sorted/distinct/CTE pipeline and emits all remaining rows.
run_finish :: proc(run: ^Run, emit: Emit_Proc, data: rawptr) -> Run_End {
	if run == nil || run.finished {
		return .Done
	}
	run.finished = true
	h := run.h
	if h.tainted {
		return .Tainted
	}
	if run.limit_reached {
		return .Done
	}
	s := run.prog.stmt

	if run.deferred_main {
		return exec_deferred_query(run, emit, data)
	}
	if run.prog.exec_mode != .Pipeline || run.stream_limit {
		return .Done
	}
	if run.use_groups {
		return finalize_groups_and_emit(run, s, &run.groups, emit, data)
	}
	return finalize_output_rows(run, s, &run.out_rows, emit, data)
}

// ---- Row and pipeline processing

@(private)
process_joined_tuple :: proc(run: ^Run, s: ^Select_Stmt, tuple: []query.Value, need_buf: bool, emit: Emit_Proc, data: rawptr) -> Run_End {
	if !tick_step(&run.ec) {
		return run.ec.end
	}
	run.ec.rows = tuple
	run.ec.agg_vals = nil
	run.ec.select_vals = nil

	if s.post_where != nil {
		tb, ok := eval_predicate(&run.ec, s.post_where)
		if !ok {
			return run.ec.end
		}
		if tb != .True {
			return .Done
		}
	}

	if run.use_groups {
		return group_table_feed(run, s, &run.groups, tuple)
	}

	if run.use_windows {
		h := run.h
		alloc := query.heap_allocator(h)
		tcopy, terr := make([]query.Value, len(tuple), alloc)
		if terr != nil {
			run.err_msg = "memory budget exceeded"
			return .Exceeded
		}
		for rv, ti in tuple {
			tcopy[ti] = query.retain(rv)
		}
		if _, aerr := append(&run.win_inputs, Win_Row_Input{tuple = tcopy}); aerr != nil {
			for rv in tcopy { query.release(h, rv) }
			delete(tcopy, alloc)
			run.err_msg = "memory budget exceeded"
			return .Exceeded
		}
		return .Done
	}

	if run.stream_limit {
		if run.parallel_limit_mode {
			if run.parallel_limit_cap > 0 && run.parallel_worker_emitted >= run.parallel_limit_cap {
				return .Stopped
			}
			out_val, ok := build_select_row(run, s, tuple, nil, nil)
			if !ok {
				return run.ec.end
			}
			if end := emit_checked(run, out_val, emit, data); end != .Done {
				return end
			}
			run.parallel_worker_emitted += 1
			if run.parallel_limit_cap > 0 && run.parallel_worker_emitted >= run.parallel_limit_cap {
				return .Stopped
			}
			return .Done
		}
		if s.has_limit && (run.eff_limit == 0 || run.emitted_count >= run.eff_limit) {
			run.limit_reached = true
			return .Stopped
		}
		if s.has_offset && run.seen_matched < run.eff_offset {
			run.seen_matched += 1
			return .Done
		}
		out_val, ok := build_select_row(run, s, tuple, nil, nil)
		if !ok {
			return run.ec.end
		}
		if end := emit_checked(run, out_val, emit, data); end != .Done {
			return end
		}
		run.seen_matched += 1
		run.emitted_count += 1
		if s.has_limit && run.emitted_count >= run.eff_limit {
			run.limit_reached = true
			return .Stopped
		}
		return .Done
	}

	if !need_buf {
		out_val, ok := build_select_row(run, s, tuple, nil, nil)
		if !ok {
			return run.ec.end
		}
		return emit_checked(run, out_val, emit, data)
	}

	return buffer_output_row(run, s, tuple, nil, &run.out_rows)
}

@(private)
emit_checked :: #force_inline proc(run: ^Run, val: query.Value, emit: Emit_Proc, data: rawptr) -> Run_End {
	h := run.h
	if h.tainted || query.value_has_partial(val) {
		query.release(h, val)
		h.tainted = true
		return .Tainted
	}
	cont := emit(data, val)
	if h.tainted {
		return .Tainted
	}
	run.total_emitted += 1
	if run.opts.max_outputs > 0 && run.total_emitted >= run.opts.max_outputs {
		return .Stopped
	}
	return .Done if cont else .Stopped
}

