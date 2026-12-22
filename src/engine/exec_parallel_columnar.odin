package engine

import "base:runtime"
import "stury:formats/arrow"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import "stury:lib/query"
import "stury:formats/parquet"

// Parallel and filtered columnar execution across Parquet RowGroups and Arrow RecordBatches:
// - `exec_columnar_projection_direct`: direct flat-column projection formatting without per-row `tape.Document`s.
// - `exec_columnar_records`: RowGroup/RecordBatch fan-out with predicate pushdown (Parquet zone-map stats + row pre-filter).

@(private = "file")
to_col_preds :: proc "contextless" (preds: []query.Column_Pred, out: []tape.Col_Pred, allow_strict_ci := false) -> (res: []tape.Col_Pred, all_ok: bool) {
	n := 0
	all_ok = true
	for p in preds {
		if n >= len(out) {
			all_ok = false
			break
		}
		if !allow_strict_ci && (p.strict_columns || p.ci) {
			all_ok = false
			continue
		}
		op: tape.Col_Op
		#partial switch p.op {
		case .Eq: op = .Eq
		case .Ne: op = .Ne
		case .Lt: op = .Lt
		case .Le: op = .Le
		case .Gt: op = .Gt
		case .Ge: op = .Ge
		case:
			all_ok = false
			continue
		}
		val: tape.Col_Value
		#partial switch p.literal.kind {
		case .Int:    val = p.literal.i
		case .Double: val = p.literal.f
		case .True:   val = true
		case .False:  val = false
		case .String: val = query.text_of(p.literal)
		case:
			all_ok = false
			continue
		}
		out[n] = {column = p.column, op = op, value = val}
		n += 1
	}
	return out[:n], all_ok
}

@(private = "file")
count_batch_rows :: #force_inline proc "contextless" (batch: ^tape.Column_Batch) -> u64 {
	if batch.row_mask == nil {
		return u64(batch.nrows)
	}
	n := u64(0)
	for m in batch.row_mask {
		if m {
			n += 1
		}
	}
	return n
}

@(private = "file")
run_columnar_agg_range :: proc(
	src: []u8,
	spec: Spec,
	lo, hi: int,
	filter: ^tape.Col_Filter,
	ro: tape.Options,
	cols: []tape.Batch_Col,
	sink: tape.Agg_Sink_Proc,
	sink_ctx: rawptr,
	alloc: runtime.Allocator,
	scan_stats: ^tape.Agg_Scan_Stats,
) -> (handled: bool, err: tape.Error) {
	#partial switch s in spec {
	case parquet.Spec:
		return parquet.agg_scan_rgs(src, lo, hi, filter, s, ro, cols, sink, sink_ctx, alloc, scan_stats)
	case arrow.Spec:
		return arrow.agg_scan_batches(src, lo, hi, filter, s, ro, cols, sink, sink_ctx, alloc, scan_stats)
	}
	return false, nil
}

@(private = "file")
columnar_unit_count :: proc(src: []u8, spec: Spec, ro: tape.Options, alloc: runtime.Allocator) -> (count: int, ok: bool, err: tape.Error) {
	#partial switch s in spec {
	case parquet.Spec:
		n, perr := parquet.row_group_count(src, s, ro, alloc)
		return n, true, perr
	case arrow.Spec:
		n, aerr := arrow.batch_count(src, s, ro, alloc)
		return n, true, aerr
	}
	return 0, false, nil
}

@(private = "file")
is_flat_name_projection :: proc "contextless" (pr: ^query.Projection_Template) -> bool {
	if pr == nil || pr.shape == .None || len(pr.fields) == 0 || pr.strict_columns {
		return false
	}
	for f in pr.fields {
		if len(f.path) != 1 || f.ci {
			return false
		}
		if _, is_name := f.path[0].(tape.Name); !is_name {
			return false
		}
	}
	return true
}

// Formats `num_rows` of flat columnar `cols` directly into `buf`, bypassing per-row `tape.Document` allocation.
@(private = "file")
Col_Scan_Fn :: #type proc(r: rawptr, d: ^tape.Demand, o: []tape.Record, docs: []tape.Document, a: runtime.Allocator) -> int

@(private = "file")
pq_scan_cb :: proc(r: rawptr, d: ^tape.Demand, o: []tape.Record, docs: []tape.Document, a: runtime.Allocator) -> int {
	return parquet.records_scan((^parquet.Records)(r), d, o, docs, {}, a)
}

@(private = "file")
ar_scan_cb :: proc(r: rawptr, d: ^tape.Demand, o: []tape.Record, docs: []tape.Document, a: runtime.Allocator) -> int {
	return arrow.records_scan((^arrow.Records)(r), d, o, docs, {}, a)
}

@(private = "file")
format_flat_columnar_rows :: proc(
	cfg: ^Direct_Row_Cfg,
	batch: ^tape.Column_Batch,
	first_row: bool,
	buf: ^[dynamic]u8,
	scratch: ^[dynamic]u8,
	emitted_rows: ^u64,
	has_last: ^bool,
	last_falsy: ^bool,
) -> (rows_out: u64, werr: write.Error) #no_bounds_check {
	if batch.nrows <= 0 || cfg.pr.shape == .None {
		return 0, nil
	}
	n_fields := len(cfg.pr.fields)
	row_nodes_stack: [16]tape.Node = ---
	row_nodes, heap_rn := stack_or_heap_slice(row_nodes_stack[:], n_fields, cfg.alloc) or_return
	defer delete(heap_rn, cfg.alloc)
	row_idxs_stack: [16]tape.Node_Index = ---
	row_idxs, heap_ri := stack_or_heap_slice(row_idxs_stack[:], n_fields, cfg.alloc) or_return
	defer delete(heap_ri, cfg.alloc)
	dict_flag_stack: [16]bool = ---
	has_dict, heap_hd := stack_or_heap_slice(dict_flag_stack[:], n_fields, cfg.alloc) or_return
	defer delete(heap_hd, cfg.alloc)
	for fi in 0 ..< n_fields {
		hd := fi < len(batch.dicts) && len(batch.dicts[fi].nodes) > 0 && len(batch.dicts[fi].ids) >= batch.nrows
		has_dict[fi] = hd
		row_idxs[fi] = tape.Node_Index(fi) if (hd || len(batch.cols[fi]) > 0) else tape.NO_NODE
	}
	stub := tape.Document{
		src        = batch.src,
		nodes      = row_nodes,
		format     = batch.format,
		root_close = u64(len(batch.src)),
	}
	for r in 0 ..< batch.nrows {
		if len(batch.row_mask) > 0 && !batch.row_mask[r] {
			continue
		}
		for fi in 0 ..< n_fields {
			if has_dict[fi] {
				id := batch.dicts[fi].ids[r]
				row_nodes[fi] = tape.Node{kind = .Null} if id == tape.DICT_NULL_ID else batch.dicts[fi].nodes[id]
			} else if len(batch.cols[fi]) > 0 {
				row_nodes[fi] = batch.cols[fi][r]
			}
		}
		rc := u64(0)
		rf := false
		at_start := first_row && emitted_rows^ == 0
		_, err := format_projected_nodes_into(cfg, &stub, row_idxs, true, {}, at_start, buf, scratch, &rc, &rf)
		if err != nil {
			return rows_out, err
		}
		rows_out += 1
		if rc > 0 {
			emitted_rows^ += rc
			has_last^ = true
			last_falsy^ = rf
		}
	}
	return rows_out, nil
}

// Parallel and direct flat-column `.Projection_Direct` over Parquet RowGroups and Arrow RecordBatches.
@(private)
exec_columnar_projection_direct :: proc(
	dec: ^Decision,
	src: []u8,
	ro: tape.Options,
	pr: ^query.Projection_Template,
	dem: ^tape.Demand,
	need_header: bool,
	dups: tape.Duplicates,
	obj_prefixes: [][]u8,
	opts: ^Exec_Options,
) -> (res: Exec_Result, handled: bool) {
	if dec.framing != .Elements || !opts.coalesce_emit || opts.skip_bad || dec.keep_facts || dec.keep_origins {
		return {}, false
	}
	unit_count, is_col, cerr := columnar_unit_count(src, dec.spec, ro, opts.allocator)
	if !is_col {
		return {}, false
	}
	if cerr != nil {
		return {err = tape_err_kind(cerr), read_err = cerr}, true
	}
	if unit_count == 0 {
		return {}, true
	}

	flat_ok := is_flat_name_projection(pr) && !dups_needs_build(dec.entry, dups) && ro.budget.steps == 0
	r_threads, rok := tape.runner_ready(ro.runner)
	want_par := dec.parallel && rok && unit_count >= 2
	if !flat_ok && !want_par {
		return {}, false
	}

	batch_cols: []tape.Batch_Col
	if flat_ok {
		bc, bcerr := make([]tape.Batch_Col, len(pr.fields), opts.allocator)
		if bcerr != nil {
			return {err = .No_Memory, read_err = bcerr}, true
		}
		for f, i in pr.fields {
			bc[i] = {name = string(f.path[0].(tape.Name))}
		}
		batch_cols = bc
	}
	defer delete(batch_cols, opts.allocator)

	n_tasks := min(unit_count, max(r_threads * 2, 1)) if want_par else 1
	slots, serr := direct_slots_make(n_tasks, opts.allocator, {}, with_events = false)
	if serr != nil {
		return {err = .No_Memory, read_err = serr}, true
	}
	defer direct_slots_destroy(slots, opts.allocator)

	Col_Direct_Job :: struct {
		src:            []u8,
		spec:           Spec,
		ro:             tape.Options,
		pr:             ^query.Projection_Template,
		dem:            ^tape.Demand,
		batch_cols:     []tape.Batch_Col,
		flat_ok:        bool,
		need_header:    bool,
		dups:           tape.Duplicates,
		obj_prefixes:   [][]u8,
		direct_out:     Direct_Output,
		direct_append:  bool,
		cancel:         ^u32,
		base_alloc:     runtime.Allocator,
		unit_count:     int,
		n_tasks:        int,
		slots:          []Direct_Slot,
		alloc_wrap:     hook.Locked_Allocator,
		scratch_wrap:   hook.Locked_Allocator,
		locked_scratch: runtime.Allocator,
	}

	job := Col_Direct_Job{
		src           = src,
		spec          = dec.spec,
		ro            = ro,
		pr            = pr,
		dem           = dem,
		batch_cols    = batch_cols,
		flat_ok       = flat_ok,
		need_header   = need_header,
		dups          = dups,
		obj_prefixes  = obj_prefixes,
		direct_out    = opts.direct_out,
		direct_append = opts.direct_append_nl,
		cancel        = opts.cancel,
		base_alloc    = opts.allocator,
		unit_count    = unit_count,
		n_tasks       = n_tasks,
		slots         = slots,
	}
	hook.locked_allocator_init(&job.alloc_wrap, opts.allocator)
	job.locked_scratch = locked_scratch_init(&job.alloc_wrap, &job.scratch_wrap, ro.scratch)

	run_col_direct_task :: proc(j: ^Col_Direct_Job, k: int) {
		lalloc := hook.locked_allocator(&j.alloc_wrap) if j.n_tasks > 1 else j.base_alloc
		slot := &j.slots[k]
		slot.buf.allocator = lalloc
		slot.scratch.allocator = lalloc
		lo := (k * j.unit_count) / j.n_tasks
		hi := ((k + 1) * j.unit_count) / j.n_tasks
		chunk_ro := j.ro
		chunk_ro.runner = nil
		if j.n_tasks > 1 && j.locked_scratch.procedure != nil {
			chunk_ro.scratch = j.locked_scratch
		}
		row_cfg := Direct_Row_Cfg{
			pr           = j.pr,
			mode         = j.direct_out,
			dups         = j.dups,
			append_nl    = j.direct_append,
			alloc        = lalloc,
			obj_prefixes = j.obj_prefixes,
		}

		scan_docs_loop :: proc(
			j: ^Col_Direct_Job,
			slot: ^Direct_Slot,
			row_cfg: ^Direct_Row_Cfg,
			recs: rawptr,
			scan_fn: Col_Scan_Fn,
			k: int,
			lalloc: runtime.Allocator,
		) {
			out_recs: [RECORD_BATCH_SIZE]tape.Record = ---
			docs: [RECORD_BATCH_SIZE]tape.Document = ---
			for {
				if exec_cancelled(j.cancel) {
					slot.err = .Stopped
					return
				}
				n := scan_fn(recs, j.dem, out_recs[:], docs[:], lalloc)
				if n == 0 { break }
				for i in 0 ..< n {
					row_count := u64(0)
					row_falsy := false
					at_start := k == 0 && slot.emitted_rows == 0 && !j.need_header
					wrong, werr := format_projected_row(row_cfg, &docs[i], at_start, &slot.buf, &slot.scratch, &row_count, &row_falsy)
					if wrong {
						slot.wrong_kind = true
						return
					}
					if werr != nil {
						classify_write_err(werr, &slot.err, &slot.read_err, &slot.write_err)
						return
					}
					slot.records += 1
					if row_count > 0 {
						slot.emitted_rows += row_count
						slot.has_last, slot.last_falsy = true, row_falsy
					}
				}
			}
		}

		if j.flat_ok {
			Batch_Sink_State :: struct {
				row_cfg:     ^Direct_Row_Cfg,
				slot:        ^Direct_Slot,
				k:           int,
				need_header: bool,
			}
			sink_state := Batch_Sink_State{
				row_cfg     = &row_cfg,
				slot        = slot,
				k           = k,
				need_header = j.need_header,
			}
			sink :: proc(raw_ctx: rawptr, batch: ^tape.Column_Batch) -> bool {
				st := (^Batch_Sink_State)(raw_ctx)
				first_row := st.k == 0 && st.slot.emitted_rows == 0 && !st.need_header
				rows_out, werr := format_flat_columnar_rows(
					st.row_cfg,
					batch,
					first_row,
					&st.slot.buf,
					&st.slot.scratch,
					&st.slot.emitted_rows,
					&st.slot.has_last,
					&st.slot.last_falsy,
				)
				if werr != nil {
					classify_write_err(werr, &st.slot.err, &st.slot.read_err, &st.slot.write_err)
					return false
				}
				st.slot.records += rows_out
				return true
			}
			handled, aerr := run_columnar_agg_range(j.src, j.spec, lo, hi, nil, chunk_ro, j.batch_cols, sink, &sink_state, lalloc, nil)
			if aerr != nil {
				slot.err, slot.read_err = tape_err_kind(aerr), aerr
				return
			}
			if handled {
				return
			}
		}

		#partial switch s in j.spec {
		case parquet.Spec:
			pr_recs := parquet.records_open_range(j.src, lo, hi, nil, .Elements, s, chunk_ro)
			defer tape.destroy_records(&pr_recs)
			if pr_recs.err != nil {
				slot.err, slot.read_err = tape_err_kind(pr_recs.err), pr_recs.err
				return
			}
			scan_docs_loop(j, slot, &row_cfg, &pr_recs, pq_scan_cb, k, lalloc)
			if slot.err == .None && !slot.wrong_kind && pr_recs.err != nil {
				slot.err, slot.read_err = tape_err_kind(pr_recs.err), pr_recs.err
			}
		case arrow.Spec:
			ar_recs := arrow.records_open_range(j.src, lo, hi, nil, .Elements, s, chunk_ro)
			defer tape.destroy_records(&ar_recs)
			if ar_recs.err != nil {
				slot.err, slot.read_err = tape_err_kind(ar_recs.err), ar_recs.err
				return
			}
			scan_docs_loop(j, slot, &row_cfg, &ar_recs, ar_scan_cb, k, lalloc)
			if slot.err == .None && !slot.wrong_kind && ar_recs.err != nil {
				slot.err, slot.read_err = tape_err_kind(ar_recs.err), ar_recs.err
			}
		}
	}

	run_col_direct_worker :: proc(arg: rawptr, k: int) {
		run_col_direct_task((^Col_Direct_Job)(arg), k)
	}

	if n_tasks > 1 {
		tape.fan_each(ro.runner, n_tasks, run_col_direct_worker, &job)
	} else {
		run_col_direct_task(&job, 0)
	}

	// If any task encountered `wrong_kind` or a leading BOM on the first emitted headerless DSV output, fall back cleanly to serial.
	prior_emitted := u64(0)
	for k in 0 ..< n_tasks {
		slot := &slots[k]
		if slot.wrong_kind {
			return {}, false
		}
		if !need_header && (opts.direct_out == .Csv || opts.direct_out == .Tsv) && k > 0 && prior_emitted == 0 && len(slot.buf) >= 3 && spell.bom_length(slot.buf[:]) > 0 {
			return {}, false
		}
		prior_emitted += slot.emitted_rows
	}

	hdr_buf: [dynamic]u8
	hdr_buf.allocator = opts.allocator
	defer delete(hdr_buf)
	header_emitted := false

	for k in 0 ..< n_tasks {
		slot := &slots[k]
		if !emit_direct_slice(slot.buf[:], slot.emitted_rows, slot.has_last, slot.last_falsy, need_header, &header_emitted, &hdr_buf, pr, nil, opts, &res) {
			return res, true
		}
		res.records += slot.records
		if slot.err != .None {
			res.err, res.read_err, res.write_err = slot.err, slot.read_err, slot.write_err
			return res, true
		}
	}
	return res, true
}

// Serial reasons that forbid skipping rows before the VM evaluates them (I/O side effects, halting, stream position).
@(private = "file")
serial_blocks_pred_pushdown :: proc "contextless" (why: []string) -> bool {
	for w in why {
		if w == query.SERIAL_WHY_INPUTS || w == query.SERIAL_WHY_POSITION || w == query.SERIAL_WHY_MESSAGES || w == query.SERIAL_WHY_HALTS {
			return true
		}
	}
	return false
}


// Parallel and/or predicate-pushed `.Records_Parallel` / `.Records_Serial` execution for Parquet & Arrow.
@(private)
exec_columnar_records :: proc(
	plan: ^query.Plan,
	dec: ^Decision,
	src: []u8,
	ro: tape.Options,
	scan_dem: ^tape.Demand,
	clear_partial: bool,
	parallel: bool,
	opts: ^Exec_Options,
) -> (res: Exec_Result, handled: bool, rerun_whole: bool) {
	if dec.framing != .Elements || opts.skip_bad || ro.pieces != nil || dec.keep_facts || dec.keep_origins || opts.need_record_index || ro.budget.steps != 0 || opts.eval == nil {
		return {}, false, false
	}
	unit_count, is_col, cerr := columnar_unit_count(src, dec.spec, ro, opts.allocator)
	if !is_col {
		return {}, false, false
	}
	if cerr != nil {
		return {err = tape_err_kind(cerr), read_err = cerr}, true, false
	}
	if unit_count == 0 {
		return {}, true, false
	}

	preds_buf: [tape.MAX_PUSHED_PREDS]tape.Col_Pred
	col_filter: tape.Col_Filter
	col_filter_ptr: ^tape.Col_Filter
	// Fused agg filter: unlike the generic pushdown above, strict/ci preds are
	// included; the agg scan falls back unless every pred resolves exactly.
	agg_preds_buf: [tape.MAX_PUSHED_PREDS]tape.Col_Pred
	agg_filter: tape.Col_Filter
	agg_filter_ptr: ^tape.Col_Filter
	has_preds := false
	if plan != nil && len(plan.hints.column_preds) > 0 && !serial_blocks_pred_pushdown(plan.serial_why) {
		if cpreds, _ := to_col_preds(plan.hints.column_preds, preds_buf[:]); len(cpreds) > 0 {
			col_filter = {preds = cpreds, filter_rows = true}
			col_filter_ptr = &col_filter
			has_preds = true
		}
	}

	r_threads, rok := tape.runner_ready(ro.runner)
	can_par := parallel &&
		unit_count >= 2 &&
		rok &&
		(plan == nil || len(plan.serial_why) == 0) &&
		can_parallel_eval(opts.workers.init != nil, opts.eval_ctx, true, opts.eval_ctx_thread_safe)

	// Fused column-batch aggregation (Parquet and Arrow): hint-active single-table
	// grouped queries feed decoded RowGroups / RecordBatches to `opts.agg_batch`
	// instead of per-row documents. Resolution failures fall back to the generic path.
	batch_cols_dyn: [dynamic]tape.Batch_Col
	defer delete(batch_cols_dyn)
	batch_cols_req: []tape.Batch_Col
	use_agg := false
	if opts.agg_batch != nil && plan != nil && plan.hints.column_agg.active && ro.budget.nodes == 0 {
		#partial switch _ in dec.spec {
		case parquet.Spec, arrow.Spec:
			hint := &plan.hints.column_agg
			if cols_buf, cerr := make([dynamic]tape.Batch_Col, 0, len(hint.group_cols) + len(hint.aggs), opts.allocator); cerr == nil {
				batch_cols_dyn = cols_buf
				add_batch_col :: proc(cols: ^[dynamic]tape.Batch_Col, name: string, ci: bool) {
					for &c in cols^ {
						if c.name == name && c.ci == ci {
							return
						}
					}
					append(cols, tape.Batch_Col{name = name, ci = ci})
				}
				for gc in hint.group_cols {
					add_batch_col(&batch_cols_dyn, gc.name, gc.ci)
				}
				for asp in hint.aggs {
					if asp.column != "" {
						add_batch_col(&batch_cols_dyn, asp.column, asp.ci)
					}
				}
				batch_cols_req = batch_cols_dyn[:]
				// When `batch_cols_req` is empty with `len(hint.aggs) > 0`, every agg is COUNT(*);
				// with predicates, the fused mask count still beats per-row documents.
				use_agg = len(batch_cols_req) > 0 || (len(hint.aggs) > 0 && len(plan.hints.column_preds) > 0)
			}
			if use_agg {
				apreds, ok_p := to_col_preds(plan.hints.column_preds, agg_preds_buf[:], allow_strict_ci = true)
				if !ok_p || len(apreds) < len(plan.hints.column_preds) {
					// Fused filtering must serve every predicate exactly.
					use_agg = false
				} else if len(apreds) > 0 {
					agg_filter = {preds = apreds, filter_rows = true}
					agg_filter_ptr = &agg_filter
				}
			}
		}
	}
	// Fused feed mutates the worker's SQL run state, so parallel tasks need
	// per-worker contexts (`workers.init`), never a shared parent context.
	// `workers.merge` is required: the hint is a subset of the parallel
	// algebraic-group eligibility that makes sessions set it (`driver.odin`),
	// and without it per-task groups would be silently dropped.
	agg_par_ok := use_agg && can_par && opts.workers.init != nil && opts.workers.merge != nil

	if use_agg && !agg_par_ok {
		Agg_Sink_Ctx :: struct {
			batch_proc: Agg_Batch_Proc,
			ctx:        rawptr,
			err:        Exec_Error,
			records:    u64,
		}
		agg_sink :: proc(c: rawptr, batch: ^tape.Column_Batch) -> bool {
			sc := (^Agg_Sink_Ctx)(c)
			sc.records += count_batch_rows(batch)
			sc.err = sc.batch_proc(sc.ctx, batch)
			return sc.err == .None
		}
		actx := Agg_Sink_Ctx{batch_proc = opts.agg_batch, ctx = opts.eval_ctx}
		agg_scan_stats: tape.Agg_Scan_Stats
		t_agg := stats_tick_now() if opts.stats != nil else {}
		agg_handled, aerr := run_columnar_agg_range(src, dec.spec, 0, unit_count, agg_filter_ptr, ro, batch_cols_req, agg_sink, &actx, opts.allocator, &agg_scan_stats)
		if agg_handled {
			// The fused path builds no per-row documents, so the generic
			// scan accounting never runs; feed --explain-analyze from
			// the scan stats (nodes_built stays 0 by construction).
			if opts.stats != nil {
				opts.stats.parse_ms += stats_tick_ms(t_agg)
				scanned := agg_scan_stats.total_rows if agg_scan_stats.total_rows > 0 else actx.records
				pruned := scanned - actx.records if scanned >= actx.records else 0
				stats_add_records(opts.stats, scanned, actx.records, pruned)
				opts.stats.bytes_scanned = u64(len(src)) - min(agg_scan_stats.bytes_pruned, u64(len(src)))
			}
			if actx.err == .Tainted {
				return {}, false, true
			}
			if actx.err != .None {
				return {err = actx.err}, true, false
			}
			if aerr != nil {
				return {err = tape_err_kind(aerr), read_err = aerr}, true, false
			}
			res.records = actx.records
			return res, true, false
		}
	}

	if !can_par && !has_preds {
		return {}, false, false
	}

	// Serial filtered scan (also accelerates `--threads 1` with Parquet zone-map pruning and row pre-filtering).
	if !can_par {
		sro := ro
		sro.runner = nil
		out_recs: [RECORD_BATCH_SIZE]tape.Record = ---
		docs: [RECORD_BATCH_SIZE]tape.Document = ---
		ce := Guard_Emit{inner = opts.emit}
		emit_w := Emitter{fn = guard_emit_fn, data = &ce}

		serial_scan_loop :: proc(
			recs: rawptr,
			scan_fn: Col_Scan_Fn,
			scan_dem: ^tape.Demand,
			clear_partial: bool,
			dec: ^Decision,
			opts: ^Exec_Options,
			ce: ^Guard_Emit,
			emit_w: Emitter,
			out_recs: []tape.Record,
			docs: []tape.Document,
			res: ^Exec_Result,
		) -> (stopped, rerun_whole: bool) {
			track_stats := opts.stats != nil
			local_nodes: u64
			defer if track_stats {
				stats_add_nodes(opts.stats, local_nodes)
			}
			for {
				t_parse := stats_tick_now() if track_stats else {}
				n := scan_fn(recs, scan_dem, out_recs, docs, opts.allocator)
				if track_stats {
					opts.stats.parse_ms += stats_tick_ms(t_parse)
				}
				if n == 0 { return false, false }
				t_eval := stats_tick_now() if track_stats else {}
				defer if track_stats {
					opts.stats.eval_ms += stats_tick_ms(t_eval)
				}
				for i in 0 ..< n {
					r_info := out_recs[i]
					meta := make_record_meta(opts, res.records, r_info, nil)
					res.records += 1
					doc_val := docs[i]
					if clear_partial && doc_val.partial != nil {
						doc_val.partial = nil
					}
					if track_stats {
						local_nodes += u64(len(doc_val.nodes))
					}
					eval_err := opts.eval(opts.eval_ctx, &doc_val, meta, emit_w)
					res.emitted = ce.emitted
					if eval_err == .Tainted {
						if res.emitted == 0 && scan_dem != nil && (opts.rerun_whole_on_taint || dec.rerun_safe) {
							notify_worker_fallback(opts, opts.file_index, 0)
							return true, true
						}
						res.err, res.tainted = .Tainted, true
						return true, false
					}
					if eval_err != .None {
						res.err = eval_err
						return true, false
					}
				}
			}
		}

		run_serial_col :: #force_inline proc(
			lr: ^$R,
			src_len: int,
			scan_dem: ^tape.Demand,
			clear_partial: bool,
			dec: ^Decision,
			opts: ^Exec_Options,
			ce: ^Guard_Emit,
			emit_w: Emitter,
			out_recs: []tape.Record,
			docs: []tape.Document,
			res: ^Exec_Result,
		) -> (stopped, rerun: bool) {
			if lr.err != nil {
				res^ = {err = tape_err_kind(lr.err), read_err = lr.err}
				return true, false
			}
			when R == parquet.Records {
				scan_fn :: pq_scan_cb
			} else {
				scan_fn :: ar_scan_cb
			}
			if s_stop, s_rerun := serial_scan_loop(lr, scan_fn, scan_dem, clear_partial, dec, opts, ce, emit_w, out_recs, docs, res); s_stop {
				if s_rerun {
					stats_set_fallback(opts.stats, "partial_scan_tainted")
					return true, true
				}
				return true, false
			}
			if opts.stats != nil {
				when R == parquet.Records {
					total_rows := parquet.records_total_rows(lr)
					opts.stats.bytes_scanned = u64(src_len) - min(lr.bytes_pruned, u64(src_len))
				} else {
					total_rows := arrow.records_total_rows(lr)
					opts.stats.bytes_scanned = u64(src_len)
				}
				pruned := total_rows - res.records if total_rows >= res.records else 0
				stats_add_records(opts.stats, total_rows if total_rows > 0 else res.records, res.records, pruned)
			}
			if lr.records.err != nil {
				res.err, res.read_err = tape_err_kind(lr.records.err), lr.records.err
			}
			return false, false
		}

		#partial switch s in dec.spec {
		case parquet.Spec:
			lr := parquet.records_open_range(src, 0, unit_count, col_filter_ptr, .Elements, s, sro)
			defer tape.destroy_records(&lr)
			if stopped, rerun := run_serial_col(&lr, len(src), scan_dem, clear_partial, dec, opts, &ce, emit_w, out_recs[:], docs[:], &res); stopped {
				if rerun { return {}, false, true }
				return res, true, false
			}
		case arrow.Spec:
			lr := arrow.records_open_range(src, 0, unit_count, col_filter_ptr, .Elements, s, sro)
			defer tape.destroy_records(&lr)
			if stopped, rerun := run_serial_col(&lr, len(src), scan_dem, clear_partial, dec, opts, &ce, emit_w, out_recs[:], docs[:], &res); stopped {
				if rerun { return {}, false, true }
				return res, true, false
			}
		}
		return res, true, false
	}

	n_tasks := min(unit_count, max(r_threads * 2, 1))
	Col_Task_Stats :: struct #align(tape.CACHE_LINE) {
		nodes_built:  u64,
		scanned:      u64,
		matched:      u64,
		pruned:       u64,
		bytes_pruned: u64,
	}
	Col_Rec_Job :: struct {
		src:            []u8,
		spec:           Spec,
		ro:             tape.Options,
		scan_dem:       ^tape.Demand,
		clear_partial:  bool,
		col_filter:     ^tape.Col_Filter,
		eval:           Eval_Doc_Proc,
		eval_ctx:       rawptr,
		cancel:         ^u32,
		agg_batch:      Agg_Batch_Proc,
		batch_cols_req: []tape.Batch_Col,
		agg_filter:     ^tape.Col_Filter,
		use_agg:        bool,
		workers:        Worker_Hooks,
		coalesce_emit:  bool,
		file_index:     int,
		file_path:      string,
		unit_count:     int,
		n_tasks:        int,
		slots:          []Coarse_Chunk_Slot,
		task_stats:     []Col_Task_Stats,
		alloc_wrap:     hook.Locked_Allocator,
		scratch_wrap:   hook.Locked_Allocator,
		locked_scratch: runtime.Allocator,
	}

	job := Col_Rec_Job{
		src            = src,
		spec           = dec.spec,
		ro             = ro,
		scan_dem       = scan_dem,
		clear_partial  = clear_partial,
		col_filter     = col_filter_ptr,
		agg_filter     = agg_filter_ptr,
		eval           = opts.eval,
		eval_ctx       = opts.eval_ctx,
		cancel         = opts.cancel,
		agg_batch      = opts.agg_batch,
		batch_cols_req = batch_cols_req,
		use_agg        = use_agg && agg_par_ok,
		workers        = opts.workers,
		coalesce_emit  = opts.coalesce_emit,
		file_index     = opts.file_index,
		file_path      = opts.file_path,
		unit_count     = unit_count,
		n_tasks        = n_tasks,
	}
	hook.locked_allocator_init(&job.alloc_wrap, opts.allocator)
	job.locked_scratch = locked_scratch_init(&job.alloc_wrap, &job.scratch_wrap, ro.scratch)

	slots, serr := coarse_slots_make(n_tasks, opts.allocator, hook.locked_allocator(&job.alloc_wrap))
	if serr != nil {
		return {err = .No_Memory, read_err = serr}, true, false
	}
	defer coarse_slots_destroy(slots, opts.allocator, opts)
	job.slots = slots

	task_stats: []Col_Task_Stats
	if opts.stats != nil {
		tserr: runtime.Allocator_Error
		task_stats, tserr = make([]Col_Task_Stats, n_tasks, opts.allocator)
		if tserr != nil {
			return {err = .No_Memory, read_err = tserr}, true, false
		}
	}
	defer if task_stats != nil {
		delete(task_stats, opts.allocator)
	}
	job.task_stats = task_stats

	run_col_rec_task :: proc(arg: rawptr, k: int) {
		j := (^Col_Rec_Job)(arg)
		if exec_cancelled(j.cancel) {
			j.slots[k].err = .Stopped
			return
		}
		lalloc := hook.locked_allocator(&j.alloc_wrap)
		slot := &j.slots[k]
		lo := (k * j.unit_count) / j.n_tasks
		hi := ((k + 1) * j.unit_count) / j.n_tasks
		chunk_ro := j.ro
		chunk_ro.runner = nil
		if j.locked_scratch.procedure != nil {
			chunk_ro.scratch = j.locked_scratch
		}

		wctx := j.eval_ctx
		has_wctx := false
		defer handoff_worker_ctx(&slot.wctx, &slot.wctx_idx, k, wctx, has_wctx, j.workers, j.eval_ctx)

		ec := Coarse_Emit_Ctx{slot = slot, coalesce = j.coalesce_emit}
		out_recs: [RECORD_BATCH_SIZE]tape.Record = ---
		docs: [RECORD_BATCH_SIZE]tape.Document = ---
		track_stats := len(j.task_stats) > 0
		local_nodes: u64
		defer if track_stats {
			j.task_stats[k].nodes_built = local_nodes
		}

		Agg_Task_Ctx :: struct {
			job:      ^Col_Rec_Job,
			k:        int,
			wctx:     rawptr,
			has_wctx: bool,
			err:      Exec_Error,
			records:  u64,
		}
		agg_task_sink :: proc(c: rawptr, batch: ^tape.Column_Batch) -> bool {
			sc := (^Agg_Task_Ctx)(c)
			if !sc.has_wctx {
				if sc.job.workers.init != nil {
					sc.wctx = sc.job.workers.init(sc.job.eval_ctx, sc.k, hook.locked_allocator(&sc.job.alloc_wrap))
					if sc.wctx == nil {
						sc.err = .No_Memory
						return false
					}
				}
				sc.has_wctx = true
			}
			sc.records += count_batch_rows(batch)
			sc.err = sc.job.agg_batch(sc.wctx, batch)
			return sc.err == .None
		}

		if j.use_agg {
			actx := Agg_Task_Ctx{job = j, k = k}
			agg_scan_stats: tape.Agg_Scan_Stats
			handled, aerr := run_columnar_agg_range(j.src, j.spec, lo, hi, j.agg_filter, chunk_ro, j.batch_cols_req, agg_task_sink, &actx, lalloc, &agg_scan_stats)
			if handled {
				wctx = actx.wctx
				has_wctx = actx.has_wctx
				slot.records = actx.records
				if track_stats {
					scanned := agg_scan_stats.total_rows if agg_scan_stats.total_rows > 0 else actx.records
					j.task_stats[k].scanned = scanned
					j.task_stats[k].matched = actx.records
					j.task_stats[k].pruned = scanned - actx.records if scanned >= actx.records else 0
					j.task_stats[k].bytes_pruned = agg_scan_stats.bytes_pruned
				}
				if actx.err == .Tainted {
					slot.err, slot.tainted = .Tainted, true
				} else if actx.err != .None {
					slot.err = actx.err
				} else if aerr != nil {
					slot.err, slot.read_err = tape_err_kind(aerr), aerr
				}
				return
			}
			// Resolution failed before any batch was fed: generic loop below.
			has_wctx = false
			wctx = j.eval_ctx
		}

		run_columnar_range :: #force_inline proc(
			lr: ^$R,
			j: ^Col_Rec_Job,
			k: int,
			slot: ^Coarse_Chunk_Slot,
			lalloc: runtime.Allocator,
			wctx: ^rawptr,
			has_wctx: ^bool,
			ec: ^Coarse_Emit_Ctx,
			out_recs: []tape.Record,
			docs: []tape.Document,
			track_stats: bool,
			local_nodes: ^u64,
		) {
			if lr.err != nil {
				slot.err, slot.read_err = tape_err_kind(lr.err), lr.err
				return
			}
			for {
				when R == parquet.Records {
					n := parquet.records_scan(lr, j.scan_dem, out_recs, docs, {}, lalloc)
				} else {
					n := arrow.records_scan(lr, j.scan_dem, out_recs, docs, {}, lalloc)
				}
				if n == 0 { break }
				for i in 0 ..< n {
					if !has_wctx^ {
						if j.workers.init != nil {
							wctx^ = j.workers.init(j.eval_ctx, k, lalloc)
						}
						has_wctx^ = true
					}
					doc_val := docs[i]
					if j.clear_partial && doc_val.partial != nil {
						doc_val.partial = nil
					}
					if track_stats {
						local_nodes^ += u64(len(doc_val.nodes))
					}
					r_info := out_recs[i]
					rec_idx := slot.records
					slot.records += 1
					meta := Record_Meta{
						file_index   = j.file_index,
						file_path    = j.file_path,
						record_index = rec_idx,
						lo           = r_info.lo,
						hi           = r_info.hi,
					}
					eval_err := j.eval(wctx^, &doc_val, meta, Emitter{fn = coarse_emit_fn, data = ec})
					if slot.err == .No_Memory { return }
					if eval_err == .Tainted {
						slot.err, slot.tainted = .Tainted, true
						return
					}
					if eval_err != .None {
						slot.err = eval_err
						return
					}
				}
			}
			if track_stats {
				when R == parquet.Records {
					total_rows := parquet.records_total_rows(lr)
					j.task_stats[k].bytes_pruned = lr.bytes_pruned
				} else {
					total_rows := arrow.records_total_rows(lr)
				}
				pruned := total_rows - slot.records if total_rows >= slot.records else 0
				j.task_stats[k].scanned = total_rows if total_rows > 0 else slot.records
				j.task_stats[k].matched = slot.records
				j.task_stats[k].pruned = pruned
			}
			if lr.err != nil {
				slot.err, slot.read_err = tape_err_kind(lr.err), lr.err
			}
		}

		#partial switch s in j.spec {
		case parquet.Spec:
			lr := parquet.records_open_range(j.src, lo, hi, j.col_filter, .Elements, s, chunk_ro)
			defer tape.destroy_records(&lr)
			run_columnar_range(&lr, j, k, slot, lalloc, &wctx, &has_wctx, &ec, out_recs[:], docs[:], track_stats, &local_nodes)
		case arrow.Spec:
			lr := arrow.records_open_range(j.src, lo, hi, j.col_filter, .Elements, s, chunk_ro)
			defer tape.destroy_records(&lr)
			run_columnar_range(&lr, j, k, slot, lalloc, &wctx, &has_wctx, &ec, out_recs[:], docs[:], track_stats, &local_nodes)
		}
	}

	tape.fan_each(ro.runner, n_tasks, run_col_rec_task, &job)

	// If any worker tainted on partial demand before any output was emitted, rerun cleanly with whole row docs.
	for k in 0 ..< n_tasks {
		if slots[k].tainted && scan_dem != nil && (opts.rerun_whole_on_taint || dec.rerun_safe) {
			stats_set_fallback(opts.stats, "partial_scan_tainted")
			notify_worker_fallback(opts, opts.file_index, 0)
			return {}, false, true
		}
	}

	if opts.stats != nil {
		tot_nodes, tot_scanned, tot_matched, tot_pruned, tot_bytes_pruned: u64
		for ts in task_stats {
			tot_nodes += ts.nodes_built
			tot_scanned += ts.scanned
			tot_matched += ts.matched
			tot_pruned += ts.pruned
			tot_bytes_pruned += ts.bytes_pruned
		}
		stats_flush(opts.stats, tot_nodes, tot_scanned, tot_matched, tot_pruned)
		opts.stats.bytes_scanned = u64(len(src)) - min(tot_bytes_pruned, u64(len(src)))
	}

	for k in 0 ..< n_tasks {
		slot := &slots[k]
		if slot.err == .No_Memory {
			res.err, res.read_err = .No_Memory, slot.read_err
			return res, true, false
		}
		res.records += slot.records
		if !emit_coarse_slot_buf(slot, opts.coalesce_emit, opts.emit, &res) {
			return res, true, false
		}
		if slot.err != .None {
			res.err, res.read_err, res.write_err, res.tainted = slot.err, slot.read_err, slot.write_err, slot.tainted
			return res, true, false
		}
		if opts.workers.merge != nil {
			if merr := merge_coarse_slot_worker(slot, opts); merr != .None {
				res.err = merr
				return res, true, false
			}
		}
	}
	return res, true, false
}
