package engine

import "base:runtime"
import "stury:formats/arrow"
import "stury:lib/base/kernel"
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
MAX_COL_PREDS :: 16

@(private = "file")
ARROW_FLAT_CHUNK_ROWS :: 1024

@(private = "file")
to_parquet_preds :: proc "contextless" (preds: []query.Column_Pred, out: []parquet.Stat_Pred) -> int {
	n := 0
	for p in preds {
		if n >= len(out) { break }
		if p.strict_columns || p.ci { continue }
		op: parquet.Stat_Op
		#partial switch p.op {
		case .Eq: op = .Eq
		case .Ne: op = .Ne
		case .Lt: op = .Lt
		case .Le: op = .Le
		case .Gt: op = .Gt
		case .Ge: op = .Ge
		case:     continue
		}
		val: parquet.Stat_Value
		#partial switch p.literal.kind {
		case .Int:    val = p.literal.i
		case .Double: val = p.literal.f
		case .True:   val = true
		case .False:  val = false
		case .String: val = query.text_of(p.literal)
		case:         continue
		}
		out[n] = {column = p.column, op = op, value = val}
		n += 1
	}
	return n
}

@(private = "file")
to_arrow_preds :: proc "contextless" (preds: []query.Column_Pred, out: []arrow.Col_Pred) -> int {
	n := 0
	for p in preds {
		if n >= len(out) { break }
		if p.strict_columns || p.ci { continue }
		op: arrow.Col_Op
		#partial switch p.op {
		case .Eq: op = .Eq
		case .Ne: op = .Ne
		case .Lt: op = .Lt
		case .Le: op = .Le
		case .Gt: op = .Gt
		case .Ge: op = .Ge
		case:     continue
		}
		val: arrow.Col_Value
		#partial switch p.literal.kind {
		case .Int:    val = p.literal.i
		case .Double: val = p.literal.f
		case .True:   val = true
		case .False:  val = false
		case .String: val = query.text_of(p.literal)
		case:         continue
		}
		out[n] = {column = p.column, op = op, value = val}
		n += 1
	}
	return n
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
format_flat_columnar_rows :: proc(
	cfg: ^Direct_Row_Cfg,
	slab: []u8,
	fmt_handle: ^tape.Format,
	cols: [][]tape.Node,
	num_rows: int,
	first_row: bool,
	buf: ^[dynamic]u8,
	scratch: ^[dynamic]u8,
	emitted_rows: ^u64,
	has_last: ^bool,
	last_falsy: ^bool,
) -> write.Error #no_bounds_check {
	if num_rows <= 0 {
		return nil
	}
	pr := cfg.pr
	mode := cfg.mode
	n_fields := len(pr.fields)
	append_nl := cfg.append_nl
	one_node: [1]tape.Node
	stub := tape.Document{
		src        = slab,
		nodes      = one_node[:],
		format     = fmt_handle,
		root_close = u64(len(slab)),
	}

	if mode == .Csv || mode == .Tsv {
		delim := u8('\t') if mode == .Tsv else u8(',')
		if pr.shape == .Object {
			base_flags := ({.Infer} if cfg.dsv_infer else Dsv_Cell_Flags{}) | ({.Single_Col} if n_fields <= 1 else {})
			for r in 0 ..< num_rows {
				at_start := first_row && r == 0
				for fi in 0 ..< n_fields {
					if fi > 0 {
						append(buf, delim) or_return
					}
					col := cols[fi]
					node_idx := tape.NO_NODE
					if len(col) > 0 {
						one_node[0] = col[r]
						node_idx = tape.Node_Index(0)
					}
					flags := base_flags | ({.At_Start} if (at_start && fi == 0) else {})
					append_node_dsv_cell(buf, &stub, node_idx, delim, flags, scratch, cfg.alloc) or_return
				}
				if append_nl {
					append(buf, '\n') or_return
				}
			}
			emitted_rows^ += u64(num_rows)
			has_last^ = true
			last_falsy^ = false
			return nil
		}
		if pr.shape == .Single || pr.shape == .Stream {
			base_flags := Dsv_Cell_Flags{.Single_Col} | ({.Infer} if cfg.dsv_infer else {})
			count := 1 if pr.shape == .Single else n_fields
			for r in 0 ..< num_rows {
				for fi in 0 ..< count {
					col := cols[fi]
					node_idx := tape.NO_NODE
					if len(col) > 0 {
						one_node[0] = col[r]
						node_idx = tape.Node_Index(0)
					} else if pr.omit_absent {
						continue
					}
					flags := base_flags | ({.At_Start} if (first_row && emitted_rows^ == 0) else {})
					append_node_dsv_cell(buf, &stub, node_idx, delim, flags, scratch, cfg.alloc) or_return
					if append_nl {
						append(buf, '\n') or_return
					}
					emitted_rows^ += 1
					has_last^ = true
					last_falsy^ = node_idx == tape.NO_NODE || one_node[0].kind == .Null || one_node[0].kind == .False
				}
			}
			return nil
		}
	}

	is_raw := mode == .Raw
	switch pr.shape {
	case .Single, .Stream:
		count := 1 if pr.shape == .Single else n_fields
		for r in 0 ..< num_rows {
			for fi in 0 ..< count {
				col := cols[fi]
				node_idx := tape.NO_NODE
				if len(col) > 0 {
					one_node[0] = col[r]
					node_idx = tape.Node_Index(0)
				} else if pr.omit_absent {
					continue
				}
				if is_raw {
					append_node_raw(buf, &stub, node_idx, scratch, cfg.alloc, cfg.dups) or_return
				} else {
					append_node_compact_json(buf, &stub, node_idx, scratch, cfg.alloc, cfg.dups) or_return
				}
				if append_nl {
					append(buf, '\n') or_return
				}
				emitted_rows^ += 1
				has_last^ = true
				last_falsy^ = node_idx == tape.NO_NODE || one_node[0].kind == .Null || one_node[0].kind == .False
			}
		}
	case .Object, .Array:
		is_obj := pr.shape == .Object
		use_prefixes := is_obj && len(cfg.obj_prefixes) == n_fields
		for r in 0 ..< num_rows {
			if use_prefixes {
				for fi in 0 ..< n_fields {
					pref := cfg.obj_prefixes[fi]
					plen := len(pref)
					buf_ensure(buf, plen) or_return
					cur := len(buf^)
					kernel.copy_short(&raw_data(buf^)[cur], raw_data(pref), plen)
					(^runtime.Raw_Dynamic_Array)(buf).len = cur + plen
					col := cols[fi]
					node_idx := tape.NO_NODE
					if len(col) > 0 {
						one_node[0] = col[r]
						node_idx = tape.Node_Index(0)
					}
					append_node_compact_json(buf, &stub, node_idx, scratch, cfg.alloc, cfg.dups) or_return
				}
				buf_ensure(buf, 2) or_return
				cur := len(buf^)
				dst := raw_data(buf^)
				dst[cur] = '}'
				if append_nl {
					dst[cur + 1] = '\n'
					(^runtime.Raw_Dynamic_Array)(buf).len = cur + 2
				} else {
					(^runtime.Raw_Dynamic_Array)(buf).len = cur + 1
				}
			} else {
				append(buf, '{' if is_obj else '[') or_return
				for f, fi in pr.fields {
					if fi > 0 {
						append(buf, ',') or_return
					}
					if is_obj {
						append_json_string(buf, f.key) or_return
						append(buf, ':') or_return
					}
					col := cols[fi]
					node_idx := tape.NO_NODE
					if len(col) > 0 {
						one_node[0] = col[r]
						node_idx = tape.Node_Index(0)
					}
					append_node_compact_json(buf, &stub, node_idx, scratch, cfg.alloc, cfg.dups) or_return
				}
				append(buf, '}' if is_obj else ']') or_return
				if append_nl {
					append(buf, '\n') or_return
				}
			}
		}
		emitted_rows^ += u64(num_rows)
		has_last^ = true
		last_falsy^ = false
	case .None:
	}
	return nil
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
	dsv_infer: bool,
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
		return {err = .No_Memory if is_alloc_err(cerr) else .Read_Error, read_err = cerr}, true
	}
	if unit_count == 0 {
		return {}, true
	}

	flat_ok := is_flat_name_projection(pr) && !dups_needs_build(dec.entry, dups)
	want_par := dec.parallel && ro.runner != nil && ro.runner.threads > 0 && unit_count >= 2
	if !flat_ok && !want_par {
		return {}, false
	}

	col_names: []string
	if flat_ok {
		cn, cnerr := make([]string, len(pr.fields), opts.allocator)
		if cnerr != nil {
			return {err = .No_Memory, read_err = cnerr}, true
		}
		for f, i in pr.fields {
			cn[i] = string(f.path[0].(tape.Name))
		}
		col_names = cn
	}
	defer delete(col_names, opts.allocator)

	Col_Direct_Slot :: struct {
		buf:          [dynamic]u8,
		scratch:      [dynamic]u8,
		records:      u64,
		emitted_rows: u64,
		has_last:     bool,
		last_falsy:   bool,
		wrong_kind:   bool,
		err:          Exec_Error,
		read_err:     tape.Error,
		write_err:    write.Error,
	}

	n_tasks := min(unit_count, max(ro.runner.threads * 2, 1)) if want_par else 1
	slots, serr := make([]Col_Direct_Slot, n_tasks, opts.allocator)
	if serr != nil {
		return {err = .No_Memory, read_err = serr}, true
	}
	defer {
		for &s in slots {
			delete(s.buf)
			delete(s.scratch)
		}
		delete(slots, opts.allocator)
	}

	Col_Direct_Job :: struct {
		src:            []u8,
		spec:           Spec,
		ro:             tape.Options,
		pr:             ^query.Projection_Template,
		dem:            ^tape.Demand,
		col_names:      []string,
		flat_ok:        bool,
		need_header:    bool,
		dsv_infer:      bool,
		dups:           tape.Duplicates,
		obj_prefixes:   [][]u8,
		direct_out:     Direct_Output,
		direct_append:  bool,
		base_alloc:     runtime.Allocator,
		unit_count:     int,
		n_tasks:        int,
		slots:          []Col_Direct_Slot,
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
		col_names     = col_names,
		flat_ok       = flat_ok,
		need_header   = need_header,
		dsv_infer     = dsv_infer,
		dups          = dups,
		obj_prefixes  = obj_prefixes,
		direct_out    = opts.direct_out,
		direct_append = opts.direct_append_nl,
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
		if lo >= hi {
			return
		}
		chunk_ro := j.ro
		chunk_ro.runner = nil
		if j.n_tasks > 1 && j.locked_scratch.procedure != nil {
			chunk_ro.scratch = j.locked_scratch
		}
		row_cfg := Direct_Row_Cfg{
			pr           = j.pr,
			mode         = j.direct_out,
			dsv_infer    = j.dsv_infer,
			dups         = j.dups,
			append_nl    = j.direct_append,
			alloc        = lalloc,
			obj_prefixes = j.obj_prefixes,
		}

		record_werr :: proc(slot: ^Col_Direct_Slot, werr: write.Error) {
			if aerr, is_a := werr.(runtime.Allocator_Error); is_a {
				slot.err, slot.read_err = .No_Memory, aerr
			} else {
				slot.err, slot.write_err = .Write_Error, werr
			}
		}

		Col_Scan_Fn :: #type proc(r: rawptr, d: ^tape.Demand, o: []tape.Record, docs: []tape.Document, a: runtime.Allocator) -> int

		scan_docs_loop :: proc(
			j: ^Col_Direct_Job,
			slot: ^Col_Direct_Slot,
			row_cfg: ^Direct_Row_Cfg,
			recs: rawptr,
			scan_fn: Col_Scan_Fn,
			k: int,
			lalloc: runtime.Allocator,
		) {
			out_recs: [RECORD_BATCH_SIZE]tape.Record = ---
			docs: [RECORD_BATCH_SIZE]tape.Document = ---
			for {
				n := scan_fn(recs, j.dem, out_recs[:], docs[:], lalloc)
				if n == 0 { break }
				for i in 0 ..< n {
					row_count := u64(0)
					row_falsy := false
					at_start := k == 0 && slot.records == 0 && !j.need_header
					wrong, werr := format_projected_row(row_cfg, &docs[i], at_start, &slot.buf, &slot.scratch, &row_count, &row_falsy)
					if wrong {
						slot.wrong_kind = true
						return
					}
					if werr != nil {
						record_werr(slot, werr)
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

		pq_scan_cb :: proc(r: rawptr, d: ^tape.Demand, o: []tape.Record, docs: []tape.Document, a: runtime.Allocator) -> int {
			return parquet.records_scan((^parquet.Records)(r), d, o, docs, {}, a)
		}
		ar_scan_cb :: proc(r: rawptr, d: ^tape.Demand, o: []tape.Record, docs: []tape.Document, a: runtime.Allocator) -> int {
			return arrow.records_scan((^arrow.Records)(r), d, o, docs, {}, a)
		}

		#partial switch s in j.spec {
		case parquet.Spec:
			pr_recs := parquet.records_open_range(j.src, lo, hi, nil, .Elements, s, chunk_ro)
			defer tape.destroy_records(&pr_recs)
			if pr_recs.err != nil {
				slot.err = .No_Memory if is_alloc_err(pr_recs.err) else .Read_Error
				slot.read_err = pr_recs.err
				return
			}
			if j.flat_ok {
				out_cols_stack: [32][]tape.Node
				out_cols, heap_oc, ocerr := stack_or_heap_slice(out_cols_stack[:], len(j.col_names), lalloc)
				if ocerr != nil {
					slot.err, slot.read_err = .No_Memory, ocerr
					return
				}
				defer delete(heap_oc, lalloc)
				fell_back := false
				for {
					view, has_rg, supported := parquet.records_next_flat_rg(&pr_recs, j.col_names, out_cols, lalloc)
					if !supported {
						fell_back = true
						break
					}
					if !has_rg {
						break
					}
					first_row := k == 0 && slot.records == 0 && !j.need_header
					if werr := format_flat_columnar_rows(&row_cfg, view.slab, view.format, view.cols, view.num_rows, first_row, &slot.buf, &slot.scratch, &slot.emitted_rows, &slot.has_last, &slot.last_falsy); werr != nil {
						record_werr(slot, werr)
						return
					}
					slot.records += u64(view.num_rows)
				}
				if fell_back {
					scan_docs_loop(j, slot, &row_cfg, &pr_recs, pq_scan_cb, k, lalloc)
				}
			} else {
				scan_docs_loop(j, slot, &row_cfg, &pr_recs, pq_scan_cb, k, lalloc)
			}
			if slot.err == .None && !slot.wrong_kind && pr_recs.err != nil {
				slot.err = .No_Memory if is_alloc_err(pr_recs.err) else .Read_Error
				slot.read_err = pr_recs.err
			}

		case arrow.Spec:
			ar_recs := arrow.records_open_range(j.src, lo, hi, nil, .Elements, s, chunk_ro)
			defer tape.destroy_records(&ar_recs)
			if ar_recs.err != nil {
				slot.err = .No_Memory if is_alloc_err(ar_recs.err) else .Read_Error
				slot.read_err = ar_recs.err
				return
			}
			if j.flat_ok {
				nf := len(j.col_names)
				node_pool, nperr := make([]tape.Node, nf * ARROW_FLAT_CHUNK_ROWS, lalloc)
				if nperr != nil {
					slot.err, slot.read_err = .No_Memory, nperr
					return
				}
				defer delete(node_pool, lalloc)
				col_bufs_stack: [32][]tape.Node
				col_bufs, heap_cb, cberr := stack_or_heap_slice(col_bufs_stack[:], nf, lalloc)
				if cberr != nil {
					slot.err, slot.read_err = .No_Memory, cberr
					return
				}
				defer delete(heap_cb, lalloc)
				out_cols_stack: [32][]tape.Node
				out_cols, heap_oc, ocerr := stack_or_heap_slice(out_cols_stack[:], nf, lalloc)
				if ocerr != nil {
					slot.err, slot.read_err = .No_Memory, ocerr
					return
				}
				defer delete(heap_oc, lalloc)
				for i in 0 ..< nf {
					col_bufs[i] = node_pool[i * ARROW_FLAT_CHUNK_ROWS:][:ARROW_FLAT_CHUNK_ROWS]
				}
				fell_back := false
				for {
					chunk, has_chunk, supported := arrow.records_next_flat_chunk(&ar_recs, j.col_names, col_bufs, out_cols, ARROW_FLAT_CHUNK_ROWS, lalloc)
					if !supported {
						fell_back = true
						break
					}
					if !has_chunk {
						break
					}
					first_row := k == 0 && slot.records == 0 && !j.need_header
					if werr := format_flat_columnar_rows(&row_cfg, chunk.backing, chunk.format, chunk.cols, chunk.num_rows, first_row, &slot.buf, &slot.scratch, &slot.emitted_rows, &slot.has_last, &slot.last_falsy); werr != nil {
						record_werr(slot, werr)
						return
					}
					slot.records += u64(chunk.num_rows)
				}
				if fell_back {
					scan_docs_loop(j, slot, &row_cfg, &ar_recs, ar_scan_cb, k, lalloc)
				}
			} else {
				scan_docs_loop(j, slot, &row_cfg, &ar_recs, ar_scan_cb, k, lalloc)
			}
			if slot.err == .None && !slot.wrong_kind && ar_recs.err != nil {
				slot.err = .No_Memory if is_alloc_err(ar_recs.err) else .Read_Error
				slot.read_err = ar_recs.err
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

	// If any task encountered `wrong_kind` or a leading BOM in a non-first headerless DSV slot, fall back cleanly to serial.
	for k in 0 ..< n_tasks {
		slot := &slots[k]
		if slot.wrong_kind {
			return {}, false
		}
		if !need_header && (opts.direct_out == .Csv || opts.direct_out == .Tsv) && k > 0 && len(slot.buf) >= 3 && spell.bom_length(slot.buf[:]) > 0 {
			return {}, false
		}
	}

	hdr_buf: [dynamic]u8
	hdr_buf.allocator = opts.allocator
	defer delete(hdr_buf)
	header_emitted := false

	for k in 0 ..< n_tasks {
		slot := &slots[k]
		if len(slot.buf) > 0 {
			hok, herr := emit_direct_header(need_header, &header_emitted, &hdr_buf, pr, opts.direct_out, opts.direct_append_nl, opts.emit, &res.emitted)
			if !hok {
				finish_projected_error(&res, herr, false)
				return res, true
			}
			if !emit_bytes(opts.emit, slot.buf[:]) {
				res.err = .Stopped
				return res, true
			}
			res.emitted += slot.emitted_rows
			if slot.has_last {
				res.has_last = true
				res.last_falsy = slot.last_falsy
			}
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
		if w == "inputs" || w == "position" || w == "messages" || w == "halts" {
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
		return {err = .No_Memory if is_alloc_err(cerr) else .Read_Error, read_err = cerr}, true, false
	}
	if unit_count == 0 {
		return {}, true, false
	}

	p_preds_buf: [MAX_COL_PREDS]parquet.Stat_Pred
	a_preds_buf: [MAX_COL_PREDS]arrow.Col_Pred
	p_filter: parquet.Stat_Filter
	a_filter: arrow.Col_Filter
	p_filter_ptr: ^parquet.Stat_Filter
	a_filter_ptr: ^arrow.Col_Filter
	has_preds := false
	if plan != nil && len(plan.hints.column_preds) > 0 && !serial_blocks_pred_pushdown(plan.serial_why) {
		#partial switch _ in dec.spec {
		case parquet.Spec:
			np := to_parquet_preds(plan.hints.column_preds, p_preds_buf[:])
			if np > 0 {
				p_filter = {preds = p_preds_buf[:np], filter_rows = true}
				p_filter_ptr = &p_filter
				has_preds = true
			}
		case arrow.Spec:
			na := to_arrow_preds(plan.hints.column_preds, a_preds_buf[:])
			if na > 0 {
				a_filter = {preds = a_preds_buf[:na], filter_rows = true}
				a_filter_ptr = &a_filter
				has_preds = true
			}
		}
	}

	can_par := parallel &&
		unit_count >= 2 &&
		ro.runner != nil &&
		ro.runner.threads > 0 &&
		opts.eval != nil &&
		(plan == nil || len(plan.serial_why) == 0) &&
		can_parallel_eval(opts.workers.init != nil, opts.eval_ctx, true, opts.eval_ctx_thread_safe)

	if !can_par && !has_preds {
		return {}, false, false
	}

	// Serial filtered scan (also accelerates `--threads 1` with Parquet zone-map pruning and row pre-filtering).
	if !can_par {
		sro := ro
		sro.runner = nil
		out_recs: [RECORD_BATCH_SIZE]tape.Record = ---
		docs: [RECORD_BATCH_SIZE]tape.Document = ---
		Count_Emit :: struct {
			inner:   Emitter,
			emitted: u64,
		}
		count_emit_fn :: proc(data: rawptr, bytes: []u8) -> bool {
			c := (^Count_Emit)(data)
			if !emit_bytes(c.inner, bytes) {
				return false
			}
			c.emitted += 1
			return true
		}
		ce := Count_Emit{inner = opts.emit}
		emit_w := Emitter{fn = count_emit_fn, data = &ce}

		pq_serial_scan :: proc(r: rawptr, d: ^tape.Demand, o: []tape.Record, docs: []tape.Document, a: runtime.Allocator) -> int {
			return parquet.records_scan((^parquet.Records)(r), d, o, docs, {}, a)
		}
		ar_serial_scan :: proc(r: rawptr, d: ^tape.Demand, o: []tape.Record, docs: []tape.Document, a: runtime.Allocator) -> int {
			return arrow.records_scan((^arrow.Records)(r), d, o, docs, {}, a)
		}
		serial_scan_loop :: proc(
			recs: rawptr,
			scan_fn: proc(r: rawptr, d: ^tape.Demand, o: []tape.Record, docs: []tape.Document, a: runtime.Allocator) -> int,
			scan_dem: ^tape.Demand,
			clear_partial: bool,
			dec: ^Decision,
			opts: ^Exec_Options,
			ce: ^Count_Emit,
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
				n := scan_fn(recs, scan_dem, out_recs, docs, opts.allocator)
				if n == 0 { return false, false }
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

		#partial switch s in dec.spec {
		case parquet.Spec:
			lr := parquet.records_open_range(src, 0, unit_count, p_filter_ptr, .Elements, s, sro)
			defer tape.destroy_records(&lr)
			if lr.err != nil {
				return {err = .No_Memory if is_alloc_err(lr.err) else .Read_Error, read_err = lr.err}, true, false
			}
			if stopped, rerun := serial_scan_loop(&lr, pq_serial_scan, scan_dem, clear_partial, dec, opts, &ce, emit_w, out_recs[:], docs[:], &res); stopped {
				if rerun {
					stats_set_fallback(opts.stats, "partial_scan_tainted")
					return {}, false, true
				}
				return res, true, false
			}
			if opts.stats != nil {
				total_rows := parquet.records_total_rows(&lr)
				pruned := total_rows - res.records if total_rows >= res.records else 0
				stats_add_records(opts.stats, total_rows if total_rows > 0 else res.records, res.records, pruned)
				opts.stats.bytes_scanned = u64(len(src)) - min(lr.bytes_pruned, u64(len(src)))
			}
			if lr.records.err != nil {
				res.err = .No_Memory if is_alloc_err(lr.records.err) else .Read_Error
				res.read_err = lr.records.err
			}
		case arrow.Spec:
			lr := arrow.records_open_range(src, 0, unit_count, a_filter_ptr, .Elements, s, sro)
			defer tape.destroy_records(&lr)
			if lr.err != nil {
				return {err = .No_Memory if is_alloc_err(lr.err) else .Read_Error, read_err = lr.err}, true, false
			}
			if stopped, rerun := serial_scan_loop(&lr, ar_serial_scan, scan_dem, clear_partial, dec, opts, &ce, emit_w, out_recs[:], docs[:], &res); stopped {
				if rerun {
					stats_set_fallback(opts.stats, "partial_scan_tainted")
					return {}, false, true
				}
				return res, true, false
			}
			if opts.stats != nil {
				total_rows := arrow.records_total_rows(&lr)
				pruned := total_rows - res.records if total_rows >= res.records else 0
				stats_add_records(opts.stats, total_rows if total_rows > 0 else res.records, res.records, pruned)
			}
			if lr.records.err != nil {
				res.err = .No_Memory if is_alloc_err(lr.records.err) else .Read_Error
				res.read_err = lr.records.err
			}
		}
		return res, true, false
	}

	n_tasks := min(unit_count, max(ro.runner.threads * 2, 1))
	slots, serr := make([]Coarse_Chunk_Slot, n_tasks, opts.allocator)
	if serr != nil {
		return {err = .No_Memory, read_err = serr}, true, false
	}
	defer {
		release_coarse_slot_workers(slots, opts)
		for &s in slots {
			coarse_chunk_slot_destroy(&s)
		}
		delete(slots, opts.allocator)
	}

	Col_Task_Stats :: struct {
		nodes_built:  u64,
		scanned:      u64,
		matched:      u64,
		pruned:       u64,
		bytes_pruned: u64,
	}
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

	Col_Rec_Job :: struct {
		src:            []u8,
		spec:           Spec,
		ro:             tape.Options,
		scan_dem:       ^tape.Demand,
		clear_partial:  bool,
		p_filter:       ^parquet.Stat_Filter,
		a_filter:       ^arrow.Col_Filter,
		eval:           Eval_Doc_Proc,
		eval_ctx:       rawptr,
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
		src           = src,
		spec          = dec.spec,
		ro            = ro,
		scan_dem      = scan_dem,
		clear_partial = clear_partial,
		p_filter      = p_filter_ptr,
		a_filter      = a_filter_ptr,
		eval          = opts.eval,
		eval_ctx      = opts.eval_ctx,
		workers       = opts.workers,
		coalesce_emit = opts.coalesce_emit,
		file_index    = opts.file_index,
		file_path     = opts.file_path,
		unit_count    = unit_count,
		n_tasks       = n_tasks,
		slots         = slots,
		task_stats    = task_stats,
	}
	hook.locked_allocator_init(&job.alloc_wrap, opts.allocator)
	job.locked_scratch = locked_scratch_init(&job.alloc_wrap, &job.scratch_wrap, ro.scratch)

	Col_Emit_Ctx :: struct {
		slot:     ^Coarse_Chunk_Slot,
		coalesce: bool,
	}

	col_emit_fn :: proc(data: rawptr, bytes: []u8) -> bool {
		ec := (^Col_Emit_Ctx)(data)
		off := len(ec.slot.out_buf)
		if _, aerr := append(&ec.slot.out_buf, ..bytes); aerr != nil {
			ec.slot.err, ec.slot.read_err = .No_Memory, aerr
			return false
		}
		ec.slot.emitted_items += 1
		if !ec.coalesce && !slot_push_slice(ec.slot, off, len(bytes)) {
			resize(&ec.slot.out_buf, off)
			return false
		}
		return true
	}

	run_col_rec_task :: proc(arg: rawptr, k: int) {
		j := (^Col_Rec_Job)(arg)
		lalloc := hook.locked_allocator(&j.alloc_wrap)
		slot := &j.slots[k]
		slot.out_buf.allocator = lalloc
		slot.offs.allocator = lalloc
		slot.lens.allocator = lalloc
		lo := (k * j.unit_count) / j.n_tasks
		hi := ((k + 1) * j.unit_count) / j.n_tasks
		if lo >= hi {
			return
		}
		chunk_ro := j.ro
		chunk_ro.runner = nil
		if j.locked_scratch.procedure != nil {
			chunk_ro.scratch = j.locked_scratch
		}

		wctx := j.eval_ctx
		has_wctx := false
		defer if has_wctx {
			if j.workers.merge != nil {
				slot.wctx = wctx
				slot.wctx_idx = k
			} else if j.workers.fini != nil {
				j.workers.fini(j.eval_ctx, k, wctx)
			}
		}

		ec := Col_Emit_Ctx{slot = slot, coalesce = j.coalesce_emit}
		out_recs: [RECORD_BATCH_SIZE]tape.Record = ---
		docs: [RECORD_BATCH_SIZE]tape.Document = ---
		track_stats := len(j.task_stats) > 0
		local_nodes: u64
		defer if track_stats {
			j.task_stats[k].nodes_built = local_nodes
		}

		#partial switch s in j.spec {
		case parquet.Spec:
			lr := parquet.records_open_range(j.src, lo, hi, j.p_filter, .Elements, s, chunk_ro)
			defer tape.destroy_records(&lr)
			if lr.err != nil {
				slot.err = .No_Memory if is_alloc_err(lr.err) else .Read_Error
				slot.read_err = lr.err
				return
			}
			for {
				n := parquet.records_scan(&lr, j.scan_dem, out_recs[:], docs[:], {}, lalloc)
				if n == 0 { break }
				for i in 0 ..< n {
					if !has_wctx {
						if j.workers.init != nil {
							wctx = j.workers.init(j.eval_ctx, k, lalloc)
						}
						has_wctx = true
					}
					doc_val := docs[i]
					if j.clear_partial && doc_val.partial != nil {
						doc_val.partial = nil
					}
					if track_stats {
						local_nodes += u64(len(doc_val.nodes))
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
						key          = r_info.key,
					}
					eval_err := j.eval(wctx, &doc_val, meta, Emitter{fn = col_emit_fn, data = &ec})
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
				total_rows := parquet.records_total_rows(&lr)
				pruned := total_rows - slot.records if total_rows >= slot.records else 0
				j.task_stats[k].scanned = total_rows if total_rows > 0 else slot.records
				j.task_stats[k].matched = slot.records
				j.task_stats[k].pruned = pruned
				j.task_stats[k].bytes_pruned = lr.bytes_pruned
			}
			if lr.err != nil {
				slot.err = .No_Memory if is_alloc_err(lr.err) else .Read_Error
				slot.read_err = lr.err
			}

		case arrow.Spec:
			lr := arrow.records_open_range(j.src, lo, hi, j.a_filter, .Elements, s, chunk_ro)
			defer tape.destroy_records(&lr)
			if lr.err != nil {
				slot.err = .No_Memory if is_alloc_err(lr.err) else .Read_Error
				slot.read_err = lr.err
				return
			}
			for {
				n := arrow.records_scan(&lr, j.scan_dem, out_recs[:], docs[:], {}, lalloc)
				if n == 0 { break }
				for i in 0 ..< n {
					if !has_wctx {
						if j.workers.init != nil {
							wctx = j.workers.init(j.eval_ctx, k, lalloc)
						}
						has_wctx = true
					}
					doc_val := docs[i]
					if j.clear_partial && doc_val.partial != nil {
						doc_val.partial = nil
					}
					if track_stats {
						local_nodes += u64(len(doc_val.nodes))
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
						key          = r_info.key,
					}
					eval_err := j.eval(wctx, &doc_val, meta, Emitter{fn = col_emit_fn, data = &ec})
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
				total_rows := arrow.records_total_rows(&lr)
				pruned := total_rows - slot.records if total_rows >= slot.records else 0
				j.task_stats[k].scanned = total_rows if total_rows > 0 else slot.records
				j.task_stats[k].matched = slot.records
				j.task_stats[k].pruned = pruned
			}
			if lr.err != nil {
				slot.err = .No_Memory if is_alloc_err(lr.err) else .Read_Error
				slot.read_err = lr.err
			}
		}
	}

	tape.fan_each(ro.runner, n_tasks, run_col_rec_task, &job)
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
		if tot_bytes_pruned > 0 {
			opts.stats.bytes_scanned = u64(len(src)) - min(tot_bytes_pruned, u64(len(src)))
		}
	}

	// If any worker tainted on partial demand before any output was emitted, rerun cleanly with whole row docs.
	for k in 0 ..< n_tasks {
		if slots[k].tainted && scan_dem != nil && (opts.rerun_whole_on_taint || dec.rerun_safe) {
			stats_set_fallback(opts.stats, "partial_scan_tainted")
			notify_worker_fallback(opts, opts.file_index, 0)
			release_coarse_slot_workers(slots, opts)
			return {}, false, true
		}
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
