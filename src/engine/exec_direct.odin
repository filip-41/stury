package engine

import "base:runtime"
import "core:strconv"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import "stury:lib/query"

// `.Projection_Direct`: scans demanded leaf fields and writes compact JSON, raw strings (`-r`),
// CSV, or TSV rows directly to `opts.emit` without invoking the evaluator.
// Defers CSV/TSV header emission until after the first valid record/document formats.
@(private)
exec_projection_direct :: proc(plan: ^query.Plan, dec: ^Decision, src: []u8, opts: ^Exec_Options) -> Exec_Result {
	pr := &plan.hints.projection if plan != nil else nil
	if pr == nil || pr.shape == .None || len(pr.fields) == 0 || dups_needs_build(dec.entry, opts.read.dups) {
		return exec_whole(dec, src, opts) if dec.framing == .Single else exec_records(plan, dec, src, opts, dec.parallel)
	}
	field_paths, fp_err := make([][]tape.Step, len(pr.fields), opts.allocator)
	if fp_err != nil {
		return {err = .No_Memory, read_err = fp_err}
	}
	defer delete(field_paths, opts.allocator)
	for f, i in pr.fields {
		field_paths[i] = f.path
	}
	dem, derr := tape.demand_of(field_paths, nil, nil, false, opts.allocator)
	if derr != nil {
		return {err = .No_Memory, read_err = derr}
	}
	defer tape.destroy_demand(&dem)

	row_buf, rerr := make([dynamic]u8, 0, 256, opts.allocator)
	if rerr != nil {
		return {err = .No_Memory, read_err = rerr}
	}
	defer delete(row_buf)
	hdr_buf: [dynamic]u8
	hdr_buf.allocator = opts.allocator
	defer delete(hdr_buf)
	scratch: [dynamic]u8
	scratch.allocator = opts.allocator
	defer delete(scratch)
	res: Exec_Result
	need_header := opts.direct_csv_header && pr.shape == .Object && (opts.direct_out == .Csv || opts.direct_out == .Tsv)
	header_emitted := false
	dsv_infer := dsv_infer_opt(opts.read)
	dups := opts.read.dups

	tf, framed := to_tape_framing(dec.framing)
	obj_prefix_buf: [dynamic]u8
	obj_prefixes: [][]u8
	defer {
		delete(obj_prefixes, opts.allocator)
		delete(obj_prefix_buf)
	}
	if opts.direct_out == .Json && pr.shape == .Object && len(pr.fields) > 0 {
		keys_stack: [32]string
		keys, heap_keys, kerr := stack_or_heap_slice(keys_stack[:], len(pr.fields), opts.allocator)
		if kerr != nil {
			return {err = .No_Memory, read_err = kerr}
		}
		defer delete(heap_keys, opts.allocator)
		for f, i in pr.fields {
			keys[i] = f.key
		}
		pb, ps, perr := build_json_obj_leads(keys, false, opts.allocator)
		if perr != nil {
			return {err = .No_Memory, read_err = perr}
		}
		obj_prefix_buf, obj_prefixes = pb, ps
	}
	emit_state := Direct_Emit_State{
		cfg = {
			pr           = pr,
			mode         = opts.direct_out,
			dsv_infer    = dsv_infer,
			dups         = dups,
			append_nl    = opts.direct_append_nl,
			alloc        = opts.allocator,
			obj_prefixes = obj_prefixes,
		},
		need_header    = need_header,
		header_emitted = &header_emitted,
		hdr_buf        = &hdr_buf,
		buf            = &row_buf,
		scratch        = &scratch,
		emit           = opts.emit,
		emitted        = &res.emitted,
		has_last       = &res.has_last,
		last_falsy     = &res.last_falsy,
	}
	track_stats := opts.stats != nil
	if !framed {
		t_parse := stats_tick_now() if track_stats else {}
		doc, serr := scan(src, &dem, dec.spec, {}, build_tape_opts(opts, allow_parallel = false), opts.allocator)
		if track_stats {
			opts.stats.parse_ms += stats_tick_ms(t_parse)
		}
		if serr != nil {
			return {err = tape_err_kind(serr), read_err = serr}
		}
		defer tape.destroy(&doc)
		if track_stats {
			stats_add_nodes(opts.stats, u64(len(doc.nodes)))
		}

		t_write := stats_tick_now() if track_stats else {}
		ok, wrong, werr := emit_projected_doc(&emit_state, &doc)
		if track_stats {
			opts.stats.write_ms += stats_tick_ms(t_write)
		}
		if !ok {
			if wrong && opts.eval != nil {
				stats_set_fallback(opts.stats, "projection_type_mismatch")
				return exec_whole(dec, src, opts)
			}
			finish_projected_error(&res, werr, wrong)
			return res
		}
		res.records = 1
		if opts.stats != nil {
			stats_add_records(opts.stats, 1, 1 if res.emitted > 0 else 0, 0)
		}
		return res
	}

	_, opt_rok := tape.runner_ready(opts.runner)
	ro := build_tape_opts(opts, allow_parallel = dec.parallel && opt_rok)
	cur_start := u64(0)
	if ro.pieces == nil {
		if .Parallel_Elements in dec.entry.caps && tf == .Elements {
			if cres, handled := exec_columnar_projection_direct(dec, src, ro, pr, &dem, need_header, dups, obj_prefixes, opts); handled {
				return cres
			}
		} else if _, rok := tape.runner_ready(ro.runner); rok && dec.parallel && len(src) >= max(RECORDS_PARALLEL_FROM, 4096) && ((tf == .Lines && .Parallel_Lines in dec.entry.caps && .Tabular_Header not_in dec.entry.caps) || (tf == .Seq && .Parallel_Seq in dec.entry.caps)) {
			if cres, handled := exec_direct_coarse_parallel(dec, src, tf, ro, pr, &dem, need_header, dups, obj_prefixes, opts); handled {
				return cres
			}
		} else if .Tabular_Header in dec.entry.caps && tf == .Lines {
			if cres, tail_pos, handled := exec_dsv_projection_direct_parallel(dec, src, ro, pr, need_header, obj_prefixes, len(obj_prefix_buf), opts); handled {
				if tail_pos == 0 {
					return cres
				}
				res = cres
				header_emitted = need_header && res.emitted > 0
				cur_start = tail_pos
			}
		}
	}
	if cur_start > 0 {
		ro.runner = nil
	}

	recs, open_err_res, open_ok := open_framed_records(src, dec.spec, tf, ro, nil, opts)
	if !open_ok {
		merge_result(&res, open_err_res)
		return res
	}
	defer tape.destroy_records(recs)
	dsv_header_end := dsv_header_end_of(dec, ro, recs)
	if cur_start > recs.pos {
		recs.pos, recs.at = cur_start, .Open
	}
	dsv_reb: Dsv_Row_Rebuilder
	defer dsv_row_rebuilder_destroy(&dsv_reb)

	out_recs: [RECORD_BATCH_SIZE]tape.Record
	docs: [RECORD_BATCH_SIZE]tape.Document
	tot_nodes, tot_scanned: u64
	defer if track_stats {
		stats_flush(opts.stats, tot_nodes, tot_scanned, tot_scanned, 0)
	}
	for {
		if exec_cancelled(opts.cancel) {
			res.err = .Stopped
			return res
		}
		t_parse := stats_tick_now() if track_stats else {}
		n := tape.records_scan(recs, &dem, out_recs[:], docs[:], {}, opts.allocator)
		if track_stats {
			opts.stats.parse_ms += stats_tick_ms(t_parse)
		}
		if n == 0 {
			break
		}
		t_write := stats_tick_now() if track_stats else {}
		for i in 0 ..< n {
			r_info := out_recs[i]
			if r_info.err != nil {
				if !handle_bad_record(opts, src, r_info, &res) {
					if track_stats { opts.stats.write_ms += stats_tick_ms(t_write) }
					return res
				}
				continue
			}
			raw := record_slice(src, r_info)
			res.records += 1
			if track_stats {
				tot_nodes += u64(len(docs[i].nodes))
			}
			ok, wrong, werr := emit_projected_doc(&emit_state, &docs[i])
			if !ok {
				if track_stats { opts.stats.write_ms += stats_tick_ms(t_write) }
				if wrong {
					stats_set_fallback(opts.stats, "projection_type_mismatch")
					if sub, fb_ok := exec_direct_wrong_kind(dec, src, dsv_header_end, &dsv_reb, r_info, raw, &docs[i], res.records - 1, opts); fb_ok {
						if sub.err == .Tainted && .Columnar_Buffered_Write in dec.entry.caps && res.emitted == 0 && (opts.rerun_whole_on_taint || dec.rerun_safe) {
							stats_set_fallback(opts.stats, "partial_scan_tainted")
							notify_worker_fallback(opts, opts.file_index, 0)
							wres := exec_records(plan, dec, src, opts, dec.parallel, 0, force_whole = true)
							wres.reran_whole = true
							return wres
						}
						merge_result(&res, sub)
						if sub.err != .None {
							return res
						}
						t_write = stats_tick_now() if track_stats else {}
						continue
					}
				}
				finish_projected_error(&res, werr, wrong)
				return res
			}
			if track_stats {
				tot_scanned += 1
			}
		}
		if track_stats {
			opts.stats.write_ms += stats_tick_ms(t_write)
		}
	}
	if recs.err != nil {
		res.err, res.read_err = tape_err_kind(recs.err), recs.err
	}
	return res
}

@(private = "file")
exec_direct_wrong_kind :: proc(
	dec: ^Decision,
	src: []u8,
	dsv_header_end: u64,
	dsv_reb: ^Dsv_Row_Rebuilder,
	r_info: tape.Record,
	raw: []u8,
	doc: ^tape.Document,
	rec_idx: u64,
	opts: ^Exec_Options,
) -> (sub: Exec_Result, handled: bool) {
	if opts.eval == nil {
		return {}, false
	}
	meta := make_record_meta(opts, rec_idx, r_info, raw)
	if rsub, rok := rerun_record_whole(dec, src, dsv_header_end, raw, meta, opts, r_info = r_info, dsv_reb = dsv_reb); rok {
		return rsub, true
	}
	if .Columnar_Buffered_Write in dec.entry.caps && doc != nil {
		return eval_or_emit_doc(doc, meta, opts), true
	}
	return {}, false
}

@(private)
classify_write_err :: proc "contextless" (werr: write.Error, dst_err: ^Exec_Error, dst_read: ^tape.Error, dst_write: ^write.Error) {
	if aerr, is_a := werr.(runtime.Allocator_Error); is_a {
		dst_err^, dst_read^ = .No_Memory, aerr
	} else {
		dst_err^, dst_write^ = .Write_Error, werr
	}
}

@(private)
finish_projected_error :: proc "contextless" (res: ^Exec_Result, werr: write.Error, wrong: bool) {
	if werr != nil {
		classify_write_err(werr, &res.err, &res.read_err, &res.write_err)
	} else {
		res.err = .Failed if wrong else .Stopped
	}
}

@(private)
emit_direct_header :: proc(
	need_header: bool,
	header_emitted: ^bool,
	hdr_buf: ^[dynamic]u8,
	pr: ^query.Projection_Template,
	mode: Direct_Output,
	append_nl: bool,
	emit: Emitter,
	emitted: ^u64,
	names: []string = nil,
) -> (ok: bool, werr: write.Error) {
	if !need_header || header_emitted^ {
		return true, nil
	}
	delim := u8('\t') if mode == .Tsv else u8(',')
	clear(hdr_buf)
	idx_buf: [24]u8
	n_cols := len(names) if len(names) > 0 else len(pr.fields)
	for i in 0 ..< n_cols {
		if i > 0 {
			if _, err := append(hdr_buf, delim); err != nil {
				return false, err
			}
		}
		name: string
		if len(names) > 0 {
			name = names[i]
		} else {
			f := pr.fields[i]
			name = f.key
			if len(name) == 0 && len(f.path) > 0 {
				#partial switch step in f.path[len(f.path) - 1] {
				case tape.Name:  name = string(step)
				case tape.Index: name = strconv.write_int(idx_buf[:], i64(step), 10)
				}
			}
		}
		flags := Dsv_Cell_Flags{.Is_Hdr} | ({.At_Start} if i == 0 else {}) | ({.Single_Col} if n_cols <= 1 else {})
		if err := append_dsv_text_cell(hdr_buf, name, delim, flags, tape.NO_NODE); err != nil {
			return false, err
		}
	}
	if append_nl {
		if _, err := append(hdr_buf, '\n'); err != nil {
			return false, err
		}
	}
	if !emit_bytes(emit, hdr_buf[:]) {
		return false, nil
	}
	emitted^ += 1
	header_emitted^ = true
	return true, nil
}

@(private)
Direct_Row_Cfg :: struct {
	pr:           ^query.Projection_Template,
	mode:         Direct_Output,
	dsv_infer:    bool,
	dups:         tape.Duplicates,
	append_nl:    bool,
	alloc:        runtime.Allocator,
	obj_prefixes: [][]u8,
}

@(private = "file")
Direct_Emit_State :: struct {
	cfg:            Direct_Row_Cfg,
	need_header:    bool,
	header_emitted: ^bool,
	hdr_buf:        ^[dynamic]u8,
	buf:            ^[dynamic]u8,
	scratch:        ^[dynamic]u8,
	emit:           Emitter,
	emitted:        ^u64,
	has_last:       ^bool,
	last_falsy:     ^bool,
}

@(private = "file")
projected_field :: #force_inline proc "contextless" (r: tape.Reader, pr: ^query.Projection_Template, i: int) -> (node: tape.Node_Index, wrong: bool) {
	n, p, has := tape.answer(r, i, 0)
	if has && (p == .Wrong_Kind || p == .Not_Loaded) {
		return tape.NO_NODE, true
	}
	if (!has || p != .Found) && (pr.strict_columns || pr.fields[i].ci) {
		return tape.NO_NODE, true
	}
	return n if (has && p == .Found) else tape.NO_NODE, false
}

@(private = "file")
has_wrong_projected_field :: proc "contextless" (r: tape.Reader, pr: ^query.Projection_Template) -> bool {
	for i in 0 ..< len(pr.fields) {
		if _, wrong := projected_field(r, pr, i); wrong {
			return true
		}
	}
	return false
}

@(private = "file")
node_is_falsy :: #force_inline proc "contextless" (doc: ^tape.Document, node: tape.Node_Index) -> bool {
	if node == tape.NO_NODE || int(node) >= len(doc.nodes) {
		return true
	}
	k := doc.nodes[node].kind
	return k == .Null || k == .False
}

@(private = "file")
answer_node :: #force_inline proc "contextless" (r: tape.Reader, idx: int) -> tape.Node_Index {
	node, p, has := tape.answer(r, idx, 0)
	return node if (has && p == .Found) else tape.NO_NODE
}

// Formats one projected row from pre-resolved `nodes` (when `use_cached`) or `tape.answer(r, i, 0)`.
@(private)
format_projected_nodes_into :: #force_inline proc(
	cfg: ^Direct_Row_Cfg,
	doc: ^tape.Document,
	nodes: []tape.Node_Index,
	use_cached: bool,
	r: tape.Reader,
	at_start: bool,
	buf: ^[dynamic]u8,
	scratch: ^[dynamic]u8,
	row_count: ^u64,
	last_falsy: ^bool,
) -> (wrong_kind: bool, werr: write.Error) #no_bounds_check {
	pr := cfg.pr
	mode := cfg.mode
	dups := cfg.dups
	alloc := cfg.alloc
	append_nl := cfg.append_nl
	n_fields := len(pr.fields)

	if (mode == .Csv || mode == .Tsv) && (pr.shape == .Object || pr.shape == .Array) {
		delim := u8('\t') if mode == .Tsv else u8(',')
		base_flags := ({.Infer} if cfg.dsv_infer else Dsv_Cell_Flags{}) | ({.Single_Col} if n_fields <= 1 else {})
		for i in 0 ..< n_fields {
			if i > 0 {
				append(buf, delim) or_return
			}
			node := nodes[i] if use_cached else answer_node(r, i)
			flags := base_flags | ({.At_Start} if (at_start && i == 0) else {})
			append_node_dsv_cell(buf, doc, node, delim, flags, scratch, alloc) or_return
		}
		if append_nl {
			append(buf, '\n') or_return
		}
		row_count^ = 1
		last_falsy^ = false
		return false, nil
	}

	switch pr.shape {
	case .Single, .Stream:
		count := 1 if pr.shape == .Single else n_fields
		emitted_here := u64(0)
		for i in 0 ..< count {
			node := nodes[i] if use_cached else answer_node(r, i)
			if pr.omit_absent && node == tape.NO_NODE {
				continue
			}
			field_start := len(buf^)
			if err := append_projected_scalar(buf, doc, node, mode, cfg.dsv_infer, at_start && emitted_here == 0, append_nl, scratch, alloc, dups); err != nil {
				resize(buf, field_start)
				row_count^ = emitted_here
				return false, err
			}
			emitted_here += 1
			last_falsy^ = node_is_falsy(doc, node)
		}
		row_count^ = emitted_here
	case .Array, .Object:
		is_obj := pr.shape == .Object
		if is_obj && len(cfg.obj_prefixes) == n_fields {
			for i in 0 ..< n_fields {
				buf_put_short(buf, cfg.obj_prefixes[i]) or_return
				node := nodes[i] if use_cached else answer_node(r, i)
				append_node_compact_json(buf, doc, node, scratch, alloc, dups) or_return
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
			for f, i in pr.fields {
				if i > 0 {
					append(buf, ',') or_return
				}
				if is_obj {
					append_json_string(buf, f.key) or_return
					append(buf, ':') or_return
				}
				node := nodes[i] if use_cached else answer_node(r, i)
				append_node_compact_json(buf, doc, node, scratch, alloc, dups) or_return
			}
			append(buf, '}' if is_obj else ']') or_return
			if append_nl {
				append(buf, '\n') or_return
			}
		}
		row_count^ = 1
		last_falsy^ = false
	case .None:
		return true, nil
	}
	return false, nil
}

// Appends one formatted row (or `.Stream` sequence of rows) directly into `buf` without calling `emit`.
@(private)
format_projected_row :: proc(
	cfg: ^Direct_Row_Cfg,
	doc: ^tape.Document,
	at_start: bool,
	buf: ^[dynamic]u8,
	scratch: ^[dynamic]u8,
	row_count: ^u64,
	last_falsy: ^bool,
) -> (wrong_kind: bool, werr: write.Error) {
	r := tape.Reader{doc = doc}
	pr := cfg.pr
	mode := cfg.mode
	dups := cfg.dups
	alloc := cfg.alloc
	append_nl := cfg.append_nl

	if pr.shape == .Single && mode == .Raw {
		node, p, has := tape.answer(r, 0, 0)
		if has && (p == .Wrong_Kind || p == .Not_Loaded) {
			return true, nil
		}
		if !has || p != .Found {
			if pr.strict_columns || pr.fields[0].ci {
				return true, nil
			}
			if pr.omit_absent {
				row_count^ = 0
				return false, nil
			}
			append(buf, "null\n" if append_nl else "null") or_return
			row_count^ = 1
			last_falsy^ = true
			return false, nil
		}
		append_node_raw(buf, doc, node, scratch, alloc, dups) or_return
		if append_nl {
			append(buf, '\n') or_return
		}
		row_count^ = 1
		last_falsy^ = node_is_falsy(doc, node)
		return false, nil
	}

	n_fields := len(pr.fields)
	nodes_buf: [16]tape.Node_Index = ---
	use_cached := n_fields <= len(nodes_buf)
	if use_cached {
		for i in 0 ..< n_fields {
			node, wrong := projected_field(r, pr, i)
			if wrong {
				return true, nil
			}
			nodes_buf[i] = node
		}
	} else if has_wrong_projected_field(r, pr) {
		return true, nil
	}
	return format_projected_nodes_into(cfg, doc, nodes_buf[:n_fields] if use_cached else nil, use_cached, r, at_start, buf, scratch, row_count, last_falsy)
}

@(private)
append_projected_scalar :: #force_inline proc(
	buf: ^[dynamic]u8,
	doc: ^tape.Document,
	node: tape.Node_Index,
	mode: Direct_Output,
	dsv_infer: bool,
	at_start: bool,
	append_nl: bool,
	scratch: ^[dynamic]u8,
	alloc: runtime.Allocator,
	dups: tape.Duplicates,
) -> write.Error {
	if mode == .Csv || mode == .Tsv {
		delim := u8('\t') if mode == .Tsv else u8(',')
		flags := Dsv_Cell_Flags{.Single_Col} | ({.Infer} if dsv_infer else {}) | ({.At_Start} if at_start else {})
		append_node_dsv_cell(buf, doc, node, delim, flags, scratch, alloc) or_return
	} else if mode == .Raw {
		append_node_raw(buf, doc, node, scratch, alloc, dups) or_return
	} else {
		append_node_compact_json(buf, doc, node, scratch, alloc, dups) or_return
	}
	if append_nl {
		append(buf, '\n') or_return
	}
	return nil
}

@(private = "file")
emit_projected_doc :: proc(
	st: ^Direct_Emit_State,
	doc: ^tape.Document,
) -> (ok: bool, wrong_kind: bool, werr: write.Error) {
	pr := st.cfg.pr
	mode := st.cfg.mode
	buf := st.buf
	if pr.shape == .Stream {
		r := tape.Reader{doc = doc}
		n_fields := len(pr.fields)
		if has_wrong_projected_field(r, pr) {
			return false, true, nil
		}
		for i in 0 ..< n_fields {
			node := answer_node(r, i)
			if pr.omit_absent && node == tape.NO_NODE {
				continue
			}
			clear(buf)
			append_projected_scalar(buf, doc, node, mode, st.cfg.dsv_infer, st.emitted^ == 0 && !st.header_emitted^, st.cfg.append_nl, st.scratch, st.cfg.alloc, st.cfg.dups) or_return
			if !emit_bytes(st.emit, buf[:]) {
				return false, false, nil
			}
			st.emitted^ += 1
			st.has_last^ = true
			st.last_falsy^ = node_is_falsy(doc, node)
		}
		return true, false, nil
	}

	clear(buf)
	row_cnt: u64
	row_falsy: bool
	at_start := st.emitted^ == 0 && !st.header_emitted^ && !st.need_header
	wrong, rerr := format_projected_row(&st.cfg, doc, at_start, buf, st.scratch, &row_cnt, &row_falsy)
	if wrong || rerr != nil {
		return false, wrong, rerr
	}
	if row_cnt == 0 {
		return true, false, nil
	}
	if mode == .Csv || mode == .Tsv {
		hok, herr := emit_direct_header(st.need_header, st.header_emitted, st.hdr_buf, pr, mode, st.cfg.append_nl, st.emit, st.emitted)
		if !hok {
			return false, false, herr
		}
	}
	if !emit_bytes(st.emit, buf[:]) {
		return false, false, nil
	}
	st.emitted^ += row_cnt
	st.has_last^ = true
	st.last_falsy^ = row_falsy
	return true, false, nil
}
