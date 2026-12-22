package engine

import "stury:formats/dsv"
import "stury:lib/core/tape"
import "stury:lib/query"

// Serial document/record execution (`.Whole`, `.Scan`, `.Records_Serial`, whole-record rerun helpers).

@(private)
exec_whole :: proc(dec: ^Decision, src: []u8, opts: ^Exec_Options) -> Exec_Result {
	track_stats := opts.stats != nil
	ro := build_tape_opts(opts, allow_parallel = true)
	t_parse := stats_tick_now() if track_stats else {}
	doc, err := build(src, dec.spec, ro, opts.allocator)
	if track_stats {
		opts.stats.parse_ms += stats_tick_ms(t_parse)
	}
	if err != nil {
		return {err = tape_err_kind(err), read_err = err}
	}
	defer tape.destroy(&doc)

	meta := Record_Meta{file_index = opts.file_index, file_path = opts.file_path, lo = 0, hi = u64(len(src)), raw_bytes = src}
	if track_stats {
		stats_add_nodes(opts.stats, u64(len(doc.nodes)))
	}
	if opts.eval != nil && can_fast_json_doc(dec, &doc, opts.fast_json, opts) {
		t_write := stats_tick_now() if track_stats else {}
		if fres, ok := emit_fast_json_doc(&doc, opts.fast_json, opts.emit, opts.allocator); ok {
			if track_stats {
				opts.stats.write_ms += stats_tick_ms(t_write)
				stats_add_records(opts.stats, 1, 1 if fres.emitted > 0 else 0, 0)
			}
			return fres
		}
	}
	t_eval := stats_tick_now() if track_stats else {}
	r := eval_or_emit_doc(&doc, meta, opts)
	if track_stats {
		opts.stats.eval_ms += stats_tick_ms(t_eval)
		stats_add_records(opts.stats, 1, 1 if r.emitted > 0 else 0, 0)
	}
	return r
}

@(private)
exec_scan :: proc(plan: ^query.Plan, dec: ^Decision, src: []u8, opts: ^Exec_Options) -> Exec_Result {
	main := &plan.main if plan != nil else nil
	if !dec.entry.supports_scan || (main != nil && main.mode == .Whole) || dups_needs_build(dec.entry, opts.read.dups) || opts.read.dups == .First {
		return exec_whole(dec, src, opts)
	}
	dem, dem_owned, derr := prepare_demand(main, dec.keep_facts, opts.allocator)
	if derr != nil {
		return {err = .No_Memory, read_err = derr}
	}
	defer if dem_owned {
		tape.destroy_demand(&dem)
	}

	track_stats := opts.stats != nil
	t_parse := stats_tick_now() if track_stats else {}
	doc, err := scan(src, &dem, dec.spec, {}, build_tape_opts(opts, allow_parallel = true), opts.allocator)
	if track_stats {
		opts.stats.parse_ms += stats_tick_ms(t_parse)
	}
	if err != nil {
		return {err = tape_err_kind(err), read_err = err}
	}
	if opts.eval == nil {
		tape.destroy(&doc)
		return {err = .Unsupported}
	}
	meta := Record_Meta{file_index = opts.file_index, file_path = opts.file_path, lo = 0, hi = u64(len(src)), raw_bytes = src}
	if track_stats {
		stats_add_nodes(opts.stats, u64(len(doc.nodes)))
	}
	t_eval := stats_tick_now() if track_stats else {}
	r := eval_or_emit_doc(&doc, meta, opts)
	if track_stats {
		opts.stats.eval_ms += stats_tick_ms(t_eval)
	}
	tape.destroy(&doc)

	if r.err == .Tainted {
		if r.emitted == 0 && (opts.rerun_whole_on_taint || dec.rerun_safe) {
			stats_set_fallback(opts.stats, "partial_scan_tainted")
			notify_worker_fallback(opts, opts.file_index, 0)
			wres := exec_whole(dec, src, opts)
			wres.reran_whole = true
			return wres
		}
		r.tainted = true
	}
	if track_stats {
		stats_add_records(opts.stats, 1, 1 if r.emitted > 0 else 0, 0)
	}
	return r
}

@(private)
eval_serial_batch :: proc(
	dec: ^Decision,
	src: []u8,
	out_recs: []tape.Record,
	docs: []tape.Document,
	clear_partial: bool,
	allow_fast_json: bool,
	fast_buf: ^[dynamic]u8,
	opts: ^Exec_Options,
	res: ^Exec_Result,
	rec_idx_bias: u64 = 0,
) -> bool {
	track_stats := opts.stats != nil
	batch_nodes, batch_scanned, batch_matched: u64
	defer if track_stats {
		stats_flush(opts.stats, batch_nodes, batch_scanned, batch_matched, 0)
	}
	for i in 0 ..< len(out_recs) {
		r_info := out_recs[i]
		if r_info.err != nil {
			if !handle_bad_record(opts, src, r_info, res) {
				return false
			}
			continue
		}
		raw := record_slice(src, r_info)
		meta := make_record_meta(opts, rec_idx_bias + res.records, r_info, raw)
		res.records += 1
		doc_ptr := &docs[i]
		whole_rec_doc: tape.Document
		if clear_partial && doc_ptr.partial != nil {
			whole_rec_doc = doc_ptr^
			whole_rec_doc.partial = nil
			doc_ptr = &whole_rec_doc
		}
		res.nodes += u64(len(doc_ptr.nodes))
		if track_stats {
			batch_nodes += u64(len(doc_ptr.nodes))
		}
		if opts.eval != nil && allow_fast_json && fast_buf != nil && can_fast_json_doc(dec, doc_ptr, opts.fast_json, opts) {
			clear(fast_buf)
			if append_fast_json_doc(fast_buf, doc_ptr, opts.fast_json, true) {
				if !emit_bytes(opts.emit, fast_buf[:]) {
					res.err = .Stopped
					return false
				}
				res.emitted += 1
				if track_stats {
					batch_scanned += 1
					batch_matched += 1
				}
				k := doc_ptr.nodes[0].kind
				res.has_last = true
				res.last_falsy = k == .Null || k == .False
				continue
			}
		}
		r := eval_or_emit_doc(doc_ptr, meta, opts)
		res.emitted += r.emitted
		if track_stats {
			batch_scanned += 1
			if r.emitted > 0 { batch_matched += 1 }
		}
		if r.err != .None {
			res.err = r.err
			res.tainted ||= r.err == .Tainted
			res.read_err = r.read_err
			res.write_err = r.write_err
			return false
		}
	}
	return true
}

@(private)
eval_serial_whole_batch :: proc(
	dec: ^Decision,
	src: []u8,
	out_recs: []tape.Record,
	rec_ro: tape.Options,
	opts: ^Exec_Options,
	res: ^Exec_Result,
	rec_idx_bias: u64 = 0,
	time_stages := false,
	nodes_acc: ^u64 = nil,
) -> bool {
	track_stats := opts.stats != nil
	batch_nodes, batch_scanned, batch_matched: u64
	defer if track_stats {
		stats_flush(opts.stats, batch_nodes, batch_scanned, batch_matched, 0)
	}
	cur_ro := rec_ro
	nodes_exhausted := false
	for r_info in out_recs {
		if r_info.err != nil {
			if !handle_bad_record(opts, src, r_info, res) {
				return false
			}
			continue
		}
		if nodes_exhausted {
			res.err = .Read_Error
			res.read_err = tape.Exceeded{at = r_info.lo, kind = .Nodes}
			return false
		}
		raw := record_slice(src, r_info)
		t_build := stats_tick_now() if (track_stats && time_stages) else {}
		doc, berr := build(raw, dec.spec, cur_ro, opts.allocator)
		if track_stats && time_stages {
			opts.stats.parse_ms += stats_tick_ms(t_build)
		}
		if berr != nil {
			bad := r_info
			bad.err = adjust_err_offset(berr, r_info.lo)
			if !handle_bad_record(opts, src, bad, res) {
				return false
			}
			continue
		}
		meta := make_record_meta(opts, rec_idx_bias + res.records, r_info, raw)
		res.records += 1
		dn := u64(len(doc.nodes))
		if nodes_acc != nil {
			nodes_acc^ += dn
			if cur_ro.budget.nodes > 0 {
				if dn >= u64(cur_ro.budget.nodes) {
					nodes_exhausted = true
				} else {
					cur_ro.budget.nodes -= u32(dn)
				}
			}
		}
		if track_stats {
			batch_nodes += dn
		}
		t_eval := stats_tick_now() if (track_stats && time_stages) else {}
		r := eval_or_emit_doc(&doc, meta, opts)
		if track_stats {
			if time_stages {
				opts.stats.eval_ms += stats_tick_ms(t_eval)
			}
			batch_scanned += 1
			if r.emitted > 0 { batch_matched += 1 }
		}
		tape.destroy(&doc)
		merge_result(res, r)
		if r.err != .None {
			return false
		}
	}
	return true
}

@(private = "file")
can_eval_records_parallel :: proc "contextless" (parallel: bool, ro: tape.Options, plan: ^query.Plan, opts: ^Exec_Options) -> bool {
	_, rok := tape.runner_ready(ro.runner)
	return parallel &&
		rok &&
		opts.eval != nil &&
		(plan == nil || len(plan.serial_why) == 0) &&
		can_parallel_eval(opts.workers.init != nil, opts.eval_ctx, true, opts.eval_ctx_thread_safe)
}

@(private)
exec_records :: proc(
	plan: ^query.Plan,
	dec: ^Decision,
	src: []u8,
	opts: ^Exec_Options,
	parallel: bool,
	start_pos: u64 = 0,
	force_whole := false,
) -> Exec_Result {
	tf, framed := to_tape_framing(dec.framing)
	if !framed {
		return exec_scan(plan, dec, src, opts) if dec.demand_mode == .Partial else exec_whole(dec, src, opts)
	}
	_, opt_rok := tape.runner_ready(opts.runner)
	ro := build_tape_opts(opts, allow_parallel = parallel && opt_rok)
	is_container := .Container_Records in dec.entry.caps
	force_whole_recs := force_whole
	has_rec_budget := ro.budget.depth > 0 || ro.budget.nodes > 0 || ro.budget.steps > 0 || ro.budget.expansion > 0
	if dups_needs_build(dec.entry, ro.dups) || ro.dups == .First {
		if .Tabular_Header in dec.entry.caps {
			return exec_whole(dec, src, opts)
		}
		if is_container {
			// Container rows/docs cannot be sliced into standalone buffers; stream whole records via `records_scan(..., nil)`.
			force_whole_recs = true
		} else {
			return exec_records_next_whole(plan, dec, src, tf, ro, opts, parallel)
		}
	} else if opts.skip_budget_errors && has_rec_budget && !is_container && .Tabular_Header not_in dec.entry.caps {
		return exec_records_next_whole(plan, dec, src, tf, ro, opts, parallel)
	}

	main := &plan.main if plan != nil else nil
	use_partial := !force_whole_recs && dec.demand_mode != .Whole && dec.entry.supports_scan && main != nil && (main.mode == .Partial || main.mode == .None)
	dem, dem_owned, derr := prepare_demand(main if use_partial else nil, dec.keep_facts || !use_partial, opts.allocator)
	if derr != nil {
		return {err = .No_Memory, read_err = derr}
	}
	defer if dem_owned {
		tape.destroy_demand(&dem)
	}
	scan_dem := &dem if (!is_container || use_partial) else nil

	can_eval_par := can_eval_records_parallel(parallel, ro, plan, opts)

	res: Exec_Result
	cur_start := start_pos
	if cur_start == 0 && ro.pieces == nil {
		if .Parallel_Elements in dec.entry.caps && tf == .Elements {
			cres, handled, rerun_whole := exec_columnar_records(plan, dec, src, ro, scan_dem, !use_partial, parallel, opts)
			if handled {
				return cres
			}
			if rerun_whole {
				use_partial = false
				scan_dem = nil
				res.reran_whole = true
			}
		}
		if can_eval_par && len(src) >= max(RECORDS_PARALLEL_FROM, 4096) {
			if (tf == .Lines && .Parallel_Lines in dec.entry.caps && .Tabular_Header not_in dec.entry.caps) || (tf == .Seq && .Parallel_Seq in dec.entry.caps) {
				if cres, handled := exec_records_coarse_parallel(dec, src, tf, ro, &dem, !use_partial, opts); handled {
					if cres.err == .Tainted && use_partial && cres.emitted == 0 && (opts.rerun_whole_on_taint || dec.rerun_safe) {
						stats_set_fallback(opts.stats, "partial_scan_tainted")
						notify_worker_fallback(opts, opts.file_index, 0)
						wres := exec_records(plan, dec, src, opts, parallel, start_pos, force_whole = true)
						wres.reran_whole = true
						return wres
					}
					return cres
				}
			} else if .Tabular_Header in dec.entry.caps && tf == .Lines {
				if cres, tail_pos, handled := exec_dsv_records_coarse_parallel(dec, src, ro, &dem, !use_partial, opts); handled {
					if tail_pos == 0 {
						return cres
					}
					res = cres
					cur_start = tail_pos
				}
			}
		} else if .Tabular_Header in dec.entry.caps && tf == .Lines && !use_partial && opts.fast_json != .None && !dec.keep_facts && !dec.keep_origins && opts.coalesce_emit && !opts.need_record_index && (plan == nil || len(plan.serial_why) == 0) {
			if dspec, is_dsv := dec.spec.(dsv.Spec); is_dsv {
				sro := ro
				sro.runner = nil
				if cres, tail_pos, handled := exec_dsv_fast_json_parallel(src, dspec, sro, opts); handled {
					if tail_pos == 0 {
						return cres
					}
					res = cres
					cur_start = tail_pos
				}
			}
		}
	}
	if cur_start > 0 {
		ro.runner = nil
		can_eval_par = false
	}

	recs, open_err_res, open_ok := open_framed_records(src, dec.spec, tf, ro, nil, opts)
	if !open_ok {
		merge_result(&res, open_err_res)
		return res
	}
	defer tape.destroy_records(recs)

	if cur_start > recs.pos {
		recs.pos, recs.at = cur_start, .Open
	}
	fast_buf: [dynamic]u8
	fast_buf.allocator = opts.allocator
	defer delete(fast_buf)

	out_recs: [RECORD_BATCH_SIZE]tape.Record
	docs: [RECORD_BATCH_SIZE]tape.Document
	scan_read := tape.Read_Options{keep_origins = dec.keep_origins}
	track_stats := opts.stats != nil
	node_cap := u64(ro.budget.nodes)
	nodes_used := u64(0)
	if node_cap > 0 || ro.budget.steps > 0 {
		can_eval_par = false
	}
	for {
		if exec_cancelled(opts.cancel) {
			res.err = .Stopped
			return res
		}
		t_parse := stats_tick_now() if track_stats else {}
		n := tape.records_scan(recs, scan_dem, out_recs[:], docs[:], scan_read, opts.allocator)
		if track_stats {
			opts.stats.parse_ms += stats_tick_ms(t_parse)
		}
		if n == 0 {
			break
		}
		if node_cap > 0 {
			hit_idx := -1
			for bi in 0 ..< n {
				if out_recs[bi].err != nil { continue }
				dn := u64(len(docs[bi].nodes))
				if dn > node_cap - min(nodes_used, node_cap) {
					hit_idx = bi
					break
				}
				nodes_used += dn
			}
			if hit_idx >= 0 {
				for bi in hit_idx ..< n {
					tape.destroy(&docs[bi])
				}
				if hit_idx > 0 {
					if !eval_serial_batch(dec, src, out_recs[:hit_idx], docs[:hit_idx], !use_partial, true, &fast_buf, opts, &res) {
						return res
					}
				}
				res.err = .Read_Error
				res.read_err = tape.Exceeded{at = out_recs[hit_idx].lo, kind = .Nodes}
				return res
			}
		}
		failed := false
		if can_eval_par && n > 1 {
			sub := eval_record_batch_parallel(dec, src, out_recs[:n], opts, docs = docs[:n], clear_partial = !use_partial, base_rec_idx = res.records)
			merge_result(&res, sub)
			failed = sub.err != .None
		} else {
			t_eval := stats_tick_now() if track_stats else {}
			failed = !eval_serial_batch(dec, src, out_recs[:n], docs[:n], !use_partial, true, &fast_buf, opts, &res)
			if track_stats {
				opts.stats.eval_ms += stats_tick_ms(t_eval)
			}
		}
		if failed {
			if res.err == .Tainted && use_partial && res.emitted == 0 && (opts.rerun_whole_on_taint || dec.rerun_safe) {
				stats_set_fallback(opts.stats, "partial_scan_tainted")
				notify_worker_fallback(opts, opts.file_index, 0)
				wres := exec_records(plan, dec, src, opts, parallel, start_pos, force_whole = true)
				wres.reran_whole = true
				return wres
			}
			return res
		}
	}
	if recs.err != nil {
		res.err = tape_err_kind(recs.err)
		res.read_err = recs.err
	}
	return res
}

// Whole-record framing fallback when `dups` (`All`, or `Refuse` without `.Names_Ahead`) prevents `records_scan`.
@(private = "file")
exec_records_next_whole :: proc(
	plan: ^query.Plan,
	dec: ^Decision,
	src: []u8,
	tf: tape.Framing,
	ro: tape.Options,
	opts: ^Exec_Options,
	parallel: bool,
) -> Exec_Result {
	frame_ro := ro
	frame_ro.dups = .Last
	if opts.skip_budget_errors {
		frame_ro.budget = {}
	}
	recs, open_err_res, open_ok := open_framed_records(src, dec.spec, tf, frame_ro, nil, opts)
	if !open_ok {
		return open_err_res
	}
	defer tape.destroy_records(recs)

	out_recs: [RECORD_BATCH_SIZE]tape.Record
	res: Exec_Result
	can_eval_par := can_eval_records_parallel(parallel, ro, plan, opts)

	rec_ro := ro
	rec_ro.runner = nil
	track_stats := opts.stats != nil
	node_cap := u64(ro.budget.nodes)
	nodes_used := u64(0)
	if node_cap > 0 || ro.budget.steps > 0 {
		can_eval_par = false
	}
	for {
		t_next := stats_tick_now() if track_stats else {}
		n := tape.records_next(recs, out_recs[:], opts.allocator)
		if track_stats {
			opts.stats.parse_ms += stats_tick_ms(t_next)
		}
		if n == 0 {
			break
		}
		if can_eval_par && n > 1 {
			sub := eval_record_batch_parallel(dec, src, out_recs[:n], opts, rec_ro = rec_ro, base_rec_idx = res.records)
			merge_result(&res, sub)
			if sub.err != .None {
				return res
			}
			continue
		}
		if node_cap > 0 {
			rem := node_cap - min(nodes_used, node_cap)
			rec_ro.budget.nodes = u32(min(rem, u64(max(u32))))
			if rec_ro.budget.nodes == 0 {
				res.err = .Read_Error
				res.read_err = tape.Exceeded{at = out_recs[0].lo, kind = .Nodes}
				return res
			}
		}
		if !eval_serial_whole_batch(dec, src, out_recs[:n], rec_ro, opts, &res, time_stages = true, nodes_acc = &nodes_used) {
			return res
		}
	}
	if recs.err != nil {
		res.err = tape_err_kind(recs.err)
		res.read_err = recs.err
	}
	return res
}

@(private)
can_build_single_record :: proc "contextless" (dec: ^Decision, raw: []u8) -> bool {
	return len(raw) > 0 && .Tabular_Header not_in dec.entry.caps && .Columnar_Buffered_Write not_in dec.entry.caps && .Container_Records not_in dec.entry.caps && dec.framing != .Members
}

@(private)
exec_single_record_whole :: proc(dec: ^Decision, raw: []u8, meta: Record_Meta, opts: ^Exec_Options) -> Exec_Result {
	doc, err := build(raw, dec.spec, build_tape_opts(opts, allow_parallel = false), opts.allocator)
	if err != nil {
		return {err = tape_err_kind(err), read_err = adjust_err_offset(err, meta.lo)}
	}
	defer tape.destroy(&doc)
	return eval_or_emit_doc(&doc, meta, opts)
}

// Reusable per-file DSV single-row rebuilder: opens `dsv.Records` once over `src` and scans matching rows
// directly from `src[:r_info.hi]` at `pos = r_info.lo` (reusing its header keys and `Record_Block` without
// copying `header + row` or re-parsing the header per match). Falls back to `buf` for `no_header` / `--facts`.
@(private)
Dsv_Row_Rebuilder :: struct {
	recs:    dsv.Records,
	dem:     tape.Demand,
	buf:     [dynamic]u8,
	ready:   bool,
	use_src: bool,
}

@(private)
dsv_row_rebuilder_destroy :: proc(reb: ^Dsv_Row_Rebuilder) {
	if reb.use_src {
		tape.destroy_records(&reb.recs)
	}
	if reb.ready {
		tape.destroy_demand(&reb.dem)
	}
	delete(reb.buf)
	reb^ = {}
}

@(private = "file")
scan_and_eval_dsv_row :: proc(r: ^dsv.Records, dem: ^tape.Demand, meta: Record_Meta, opts: ^Exec_Options) -> Exec_Result {
	rec: [1]tape.Record
	doc: [1]tape.Document
	n := dsv.records_scan(r, dem, rec[:], doc[:], {}, opts.allocator)
	if n == 0 || rec[0].err != nil {
		rerr := rec[0].err if n > 0 else r.err
		return {err = tape_err_kind(rerr), read_err = rerr}
	}
	row_doc := doc[0]
	row_doc.partial = nil
	return eval_or_emit_doc(&row_doc, meta, opts)
}

@(private)
exec_single_dsv_row_reused :: proc(
	reb: ^Dsv_Row_Rebuilder,
	dec: ^Decision,
	src: []u8,
	dsv_header_end: u64,
	r_info: tape.Record,
	raw: []u8,
	meta: Record_Meta,
	opts: ^Exec_Options,
) -> Exec_Result {
	if !reb.ready {
		wd, _, werr := prepare_demand(nil, dec.keep_facts, opts.allocator)
		if werr != nil {
			return {err = .No_Memory, read_err = werr}
		}
		reb.dem = wd
		reb.buf.allocator = opts.allocator
		reb.ready = true
		ro := build_tape_opts(opts, false)
		if dsv_header_end > 0 && ro.pieces == nil && !dec.keep_facts && r_info.lo >= dsv_header_end && r_info.hi <= u64(len(src)) {
			r := dsv.records_open(src, .Lines, dec.spec.(dsv.Spec), ro)
			if r.err == nil && r.at != .Done {
				reb.recs = r
				reb.use_src = true
			} else {
				tape.destroy_records(&r)
			}
		}
	}
	if reb.use_src && r_info.lo >= dsv_header_end && r_info.hi <= u64(len(src)) {
		reb.recs.src = src[:r_info.hi]
		reb.recs.pos = r_info.lo
		reb.recs.at = .Open
		reb.recs.err = nil
		reb.recs.index = 0
		return scan_and_eval_dsv_row(&reb.recs, &reb.dem, meta, opts)
	}
	return exec_single_dsv_row_from_raw(dec, src, dsv_header_end, raw, &reb.buf, meta, opts, &reb.dem)
}

@(private = "file")
exec_single_dsv_row_from_raw :: proc(
	dec: ^Decision,
	src: []u8,
	dsv_header_end: u64,
	raw: []u8,
	buf: ^[dynamic]u8,
	meta: Record_Meta,
	opts: ^Exec_Options,
	dem_ptr: ^tape.Demand,
) -> Exec_Result {
	clear(buf)
	if dsv_header_end > 0 {
		if _, aerr := append(buf, ..src[:dsv_header_end]); aerr != nil {
			return {err = .No_Memory, read_err = aerr}
		}
	}
	if _, aerr := append(buf, ..raw); aerr != nil {
		return {err = .No_Memory, read_err = aerr}
	}
	r := dsv.records_open(buf[:], .Lines, dec.spec.(dsv.Spec), build_tape_opts(opts, false))
	defer tape.destroy_records(&r)
	if r.err != nil {
		return {err = tape_err_kind(r.err), read_err = r.err}
	}
	return scan_and_eval_dsv_row(&r, dem_ptr, meta, opts)
}

// Re-builds and evaluates one record whole (handles single non-DSV records and DSV rows with header).
@(private)
rerun_record_whole :: proc(
	dec: ^Decision,
	src: []u8,
	dsv_header_end: u64,
	raw: []u8,
	meta: Record_Meta,
	opts: ^Exec_Options,
	r_info := tape.Record{},
	dsv_reb: ^Dsv_Row_Rebuilder = nil,
) -> (
	Exec_Result,
	bool,
) {
	if can_build_single_record(dec, raw) {
		return exec_single_record_whole(dec, raw, meta, opts), true
	}
	if .Tabular_Header in dec.entry.caps && len(raw) > 0 && dsv_reb != nil {
		return exec_single_dsv_row_reused(dsv_reb, dec, src, dsv_header_end, r_info, raw, meta, opts), true
	}
	return {}, false
}
