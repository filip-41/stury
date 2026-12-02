package cli

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:io"
import "core:os"
import "core:strings"
import "core:sync"
import "stury:engine"
import "stury:host"
import "stury:lib/core/tape"
import "stury:lib/query"

// ---- Routing, Direct Projection, Writer Lifecycle & Parallel File Dispatch ----

@(private)
explain_decision :: proc(w: io.Writer, plan: ^query.Plan, dec: ^engine.Decision, alloc: runtime.Allocator) {
	eb := strings.builder_make(alloc)
	engine.explain_to(&eb, plan, dec)
	_, _ = io.write_string(w, strings.to_string(eb))
	strings.builder_destroy(&eb)
}

@(private)
can_direct_tabular :: proc "contextless" (o: ^Options, cfg: ^Render_Config, sp: engine.Spec) -> bool {
	e, ok := engine.entry_of_spec(sp)
	return ok && cfg.to_tabular && !o.grow_header && !o.sort_keys && !o.ascii && !o.dsv_out.infer && o.dsv_out.comment == 0 && !o.dsv_out.crlf && o.dsv_out.delimiter == 0 && !o.each && (e.id == .Csv || e.id == .Tsv)
}

@(private = "file")
direct_out_of :: proc "contextless" (o: ^Options, sp: engine.Spec) -> engine.Direct_Output {
	if e, ok := engine.entry_of_spec(sp); ok {
		if e.id == .Csv { return .Csv }
		if e.id == .Tsv { return .Tsv }
	}
	if o.raw && !o.join && !o.raw0 { return .Raw }
	return .Json
}

@(private = "file")
projection_direct_blocked :: proc "contextless" (o: ^Options, cfg: ^Render_Config, plan: ^query.Plan, total_files: int) -> bool {
	if cfg.to_tabular { return !can_direct_tabular(o, cfg, cfg.to_spec) || total_files > 1 }
	if cfg.color || o.color_mode == .Always || o.join || o.raw0 || o.sort_keys || o.ascii || o.exit_status || cfg.to_non_json || cfg.to_render != .None || o.seq || o.where_mode {
		return true
	}
	if o.raw {
		if o.compact { return false }
		return plan == nil || (plan.hints.projection.shape != .Single && plan.hints.projection.shape != .Stream)
	}
	return !o.compact
}

@(private = "file")
fallback_non_direct_route :: proc(dec: ^engine.Decision, o: ^Options, cfg: ^Render_Config, plan: ^query.Plan, runner: ^tape.Runner, input_bytes: int) {
	if dec.framing != .Single {
		rec_par := (dec.framing == .Lines || dec.framing == .Seq) && (dec.entry.family == .Json || dec.entry.family == .Dsv) &&
			runner != nil && runner.threads > 0 && (plan == nil || len(plan.serial_why) == 0) &&
			!cfg.one_doc && !cfg.to_tabular && cfg.to_render == .None && (input_bytes == 0 || input_bytes >= engine.RECORDS_PARALLEL_FROM)
		dec.kind, dec.parallel = .Records_Parallel if rec_par else .Records_Serial, rec_par
		return
	}
	dec.kind = .Scan if (dec.entry.supports_scan && !o.where_mode) else .Whole
	dec.parallel = false
}

@(private = "file")
can_direct_tabular_route :: proc "contextless" (o: ^Options, cfg: ^Render_Config, plan: ^query.Plan, sp: engine.Spec, total_files: int) -> bool {
	if !cfg.to_tabular || total_files > 1 || !can_direct_tabular(o, cfg, cfg.to_spec) || plan == nil || len(plan.serial_why) > 0 {
		return false
	}
	if plan.hints.projection.shape != .None && !projection_direct_blocked(o, cfg, plan, total_files) {
		return true
	}
	if e, ok := engine.entry_of_spec(sp); ok && e.family == .Dsv && plan.hints.conditional.active && !o.dsv_in.no_header && !o.dsv_in.infer && o.dsv_in.comment == 0 && !o.exit_status && !o.where_mode {
		return true
	}
	return false
}

@(private = "file")
route_opts_for :: proc "contextless" (o: ^Options, cfg: ^Render_Config, plan: ^query.Plan, sp: engine.Spec, runner: ^tape.Runner, file_count, input_bytes, total_files: int) -> engine.Route_Options {
	fe, ok := engine.entry_of_spec(sp)
	to_is_yaml := false
	if cfg.to_non_json {
		if te, tok := engine.entry_of_spec(cfg.to_spec); tok && te.family == .Yaml { to_is_yaml = true }
	}
	return {
		runner            = runner,
		where_mode        = o.where_mode,
		force_whole       = o.xml_arrays != .Auto && ok && fe.family == .Xml,
		dups              = o.dups,
		file_count        = file_count,
		input_bytes       = input_bytes,
		allow_rerun_whole = true,
		serial_eval_ctx   = cfg.one_doc || to_is_yaml || cfg.to_render != .None || (cfg.to_tabular && !can_direct_tabular_route(o, cfg, plan, sp, total_files)),
	}
}

@(private = "file")
decide_file_route :: proc(
	o: ^Options,
	cfg: ^Render_Config,
	plan: ^query.Plan,
	sp: engine.Spec,
	fr: engine.Framing,
	input_bytes: int,
	runner: ^tape.Runner,
	file_count: int,
	has_each_cb, has_pred_cb: bool,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	total_files := 1,
) -> (dec: engine.Decision, eff_fr: engine.Framing) {
	eff_fr = fr
	ropts := route_opts_for(o, cfg, plan, sp, runner, file_count, input_bytes, total_files)
	dec = engine.decide(plan, sp, eff_fr, ropts)
	direct_blocked := projection_direct_blocked(o, cfg, plan, total_files)
	if e, ok := engine.entry_of_spec(sp); ok && (e.id == .Json || e.family == .Yaml) && eff_fr == .Single && !o.seq {
		keep_single := (dec.kind == .Spine_Parallel && has_each_cb) ||
			(dec.kind == .Conditional_Whole && (has_pred_cb || (plan != nil && plan.hints.conditional.cmp.op != .None))) ||
			(dec.kind == .Projection_Direct && !direct_blocked) ||
			(dec.kind == .Whole && runner != nil && runner.threads > 0 && input_bytes >= max(engine.RECORDS_PARALLEL_FROM, 4096) && !o.skip_bad)
		if !keep_single {
			eff_fr = .Concatenated
			dec = engine.decide(plan, sp, eff_fr, ropts)
		}
	}
	if (dec.kind == .Projection_Direct && direct_blocked) ||
	   (dec.kind == .Spine_Parallel && !has_each_cb) ||
	   (dec.kind == .Conditional_Whole && plan != nil && plan.hints.conditional.cmp.op == .None && !has_pred_cb) {
		fallback_non_direct_route(&dec, o, cfg, plan, runner, input_bytes)
	}
	if o.explain { explain_decision(stderr_w, plan, &dec, alloc) }
	return dec, eff_fr
}

@(private = "file")
direct_tab_nl_emit :: proc(d: rawptr, b: []u8) -> bool {
	dt := (^Direct_Tab_Sink)(d)
	if dt.suppress_next_hdr { dt.suppress_next_hdr = false; return true }
	if len(b) > 0 && b[len(b) - 1] == '\n' {
		return out_stream_bytes(dt.osink, b)
	}
	return out_stream_bytes_nl(dt.osink, b)
}

@(private)
ensure_tab_writer :: proc(o: ^Options, cfg: ^Render_Config, w: ^Query_Worker, osink: ^Out_Stream, alloc: runtime.Allocator, force_no_header := false) -> bool {
	if !cfg.to_tabular || w.tw != nil { return true }
	dopts := o.dsv_out
	if force_no_header || w.pipe_tab_headed { dopts.no_header = true }
	hdr: []string = w.pipe_tab_header[:] if (w.pipe_tab_headed && len(w.pipe_tab_header) > 0) else nil
	tw := new(engine.Dsv_Writer, alloc)
	if engine.dsv_writer_start(tw, o.to_spec, {framing = .Lines, sort_keys = o.sort_keys, grow_header = o.grow_header, header = hdr, format = dopts}, out_stream_writer(osink), alloc) != nil {
		free(tw, alloc)
		return false
	}
	w.tw, w.tw_alloc = tw, alloc
	return true
}

@(private)
ensure_render_writer :: proc(o: ^Options, cfg: ^Render_Config, w: ^Query_Worker, osink: ^Out_Stream, alloc: runtime.Allocator) -> bool {
	if cfg.to_render == .None || w.rtw != nil { return true }
	rtw := new(Render_Table_Writer, alloc)
	if !render_table_writer_start(rtw, cfg.to_render, o, out_stream_writer(osink), alloc) {
		free(rtw, alloc)
		return false
	}
	w.rtw = rtw
	return true
}

@(private = "file")
report_writer_end_err :: proc(err: engine.Write_Error, osink: ^Out_Stream, stderr_w: io.Writer, alloc: runtime.Allocator) -> int {
	if err == nil { return EXIT_OK }
	if ioe, is_io := err.(io.Error); is_io {
		osink.failed, osink.io_err = true, ioe
		return report_stdout_error(stderr_w, ioe)
	}
	msg := write_error_string(err, alloc)
	fmt.wprintf(stderr_w, "stury: error: %s\n", msg)
	delete(msg, alloc)
	return EXIT_RUNTIME
}

@(private)
finish_tab_writer :: proc(tw: ^engine.Dsv_Writer, tw_alloc: runtime.Allocator, osink: ^Out_Stream, stderr_w: io.Writer, alloc: runtime.Allocator) -> int {
	if tw == nil { return EXIT_OK }
	ta := tw_alloc if tw_alloc.procedure != nil else alloc
	_, err := engine.dsv_writer_end(tw)
	free(tw, ta)
	return report_writer_end_err(err, osink, stderr_w, alloc)
}

@(private)
finish_query_writers :: proc(w: ^Query_Worker, osink: ^Out_Stream, stderr_w: io.Writer, alloc: runtime.Allocator, flush_render := true) -> int {
	code := EXIT_OK
	if w.tw != nil {
		code = finish_tab_writer(w.tw, w.tw_alloc, osink, stderr_w, alloc)
		w.tw, w.tw_alloc = nil, {}
	}
	if w.rtw != nil {
		ra := w.rtw.allocator if w.rtw.allocator.procedure != nil else alloc
		if flush_render {
			rcode := report_writer_end_err(render_table_writer_end(w.rtw), osink, stderr_w, alloc)
			if rcode != EXIT_OK && code == EXIT_OK { code = rcode }
		} else {
			render_table_writer_drop(w.rtw)
		}
		free(w.rtw, ra)
		w.rtw = nil
	}
	return code
}

@(private)
flush_and_teardown :: proc(w: ^Query_Worker, osink: ^Out_Stream, stderr_w: io.Writer, alloc: runtime.Allocator, base_code: int, flush_render: bool) -> int {
	code := base_code
	if tcode := finish_query_writers(w, osink, stderr_w, alloc, flush_render = flush_render); tcode != EXIT_OK && code == EXIT_OK {
		code = tcode
	}
	if osink.failed || !out_stream_flush(osink) {
		return report_out_stream_error(osink, stderr_w)
	}
	return code
}

// ---- Unified Engine Execution Helper (JQ & JSONPath) ----

@(private = "file")
make_exec_opts :: proc(
	o: ^Options,
	cfg: ^Render_Config,
	plan: ^query.Plan,
	sh: ^Shared_Query_State,
	worker: ^Query_Worker,
	emit: engine.Emitter,
	ro: tape.Options,
	runner: ^tape.Runner,
	bad_cb: engine.Bad_Record_Proc,
	bad_ctx: rawptr,
	skip_active: bool,
	fidx: int,
	disp: string,
) -> engine.Exec_Options {
	if sh.is_jp {
		return {
			eval                 = eval_jp_doc,
			eval_ctx             = worker,
			workers              = {init = worker_hook_init, fini = worker_hook_fini},
			emit                 = emit,
			read                 = ro,
			runner               = runner,
			direct_out           = direct_out_of(o, o.to_spec),
			direct_csv_header    = !o.dsv_out.no_header,
			direct_append_nl     = !cfg.to_tabular,
			eval_ctx_thread_safe = true,
			rerun_whole_on_taint = true,
			need_record_index    = false,
			file_index           = fidx,
			file_path            = disp,
			allocator            = sh.locked_alloc,
		}
	}
	direct_tab_ok := cfg.to_tabular && can_direct_tabular(o, cfg, cfg.to_spec) && !o.exit_status && !o.where_mode
	direct_tab_cond := direct_tab_ok && !o.dsv_in.no_header && !o.dsv_in.infer && o.dsv_in.comment == 0
	coalesce := (!cfg.to_tabular || direct_tab_ok) && !cfg.to_non_json && cfg.to_render == .None && !o.unbuffered && !o.each
	sp_hint := &plan.hints.split if plan != nil else nil
	has_count := sh.each_prog != nil && sp_hint != nil && sp_hint.kind == .Length && sp_hint.has_each
	fast_each := sh.fast_json if (sp_hint != nil && (sp_hint.kind == .Stream || (sp_hint.kind == .Collect && !sp_hint.has_tail)) && !sp_hint.has_each) else .None
	collect_compact := sp_hint != nil && sp_hint.kind == .Collect && !sp_hint.has_tail && sh.collect_each && !o.raw && !o.join && !o.raw0 && !o.sort_keys && !o.ascii && o.compact && !cfg.color && !o.seq && !cfg.to_tabular && !cfg.to_non_json && cfg.to_render == .None && !o.where_mode && !o.exit_status
	need_idx := sh.need_record_index
	fast_main := sh.fast_json if (sh.ident_main || sh.direct_num_pred.active || (plan != nil && plan.hints.conditional.active && plan.hints.conditional.cmp.op != .None)) else .None
	return {
		eval                  = eval_jq_doc,
		eval_ctx              = worker,
		eval_each             = eval_jq_each if sh.each_prog != nil else nil,
		eval_each_ctx         = worker if sh.each_prog != nil else nil,
		eval_each_count       = eval_jq_each_count if has_count else nil,
		emit_spine_length     = emit_jq_spine_length if has_count else nil,
		pred_eval             = eval_jq_pred if sh.pred_prog != nil else nil,
		pred_ctx              = sh if sh.pred_prog != nil else nil,
		direct_num_pred       = sh.direct_num_pred,
		direct_tabular_cond   = direct_tab_cond,
		spine_collect         = eval_spine_collect if sh.tail_prog != nil else nil,
		on_bad_record         = bad_cb if skip_active else nil,
		bad_ctx               = bad_ctx,
		workers               = {init = worker_hook_init, fini = worker_hook_fini},
		emit                  = emit,
		read                  = ro,
		runner                = runner,
		direct_out            = direct_out_of(o, o.to_spec),
		direct_csv_header     = !o.dsv_out.no_header,
		skip_bad              = skip_active,
		fast_json             = fast_main,
		fast_json_each        = fast_each,
		coalesce_emit         = coalesce,
		direct_append_nl      = true,
		spine_collect_compact = collect_compact,
		eval_ctx_thread_safe  = true,
		rerun_whole_on_taint  = true,
		need_record_index     = need_idx,
		file_index            = fidx,
		file_path             = disp,
		allocator             = sh.locked_alloc,
	}
}

@(private = "file")
select_direct_emit :: proc(sh: ^Shared_Query_State, cfg: ^Render_Config, osink: ^Out_Stream, base_emit: engine.Emitter, use_direct: bool) -> engine.Emitter {
	sh.direct_tab = {osink = osink}
	if !use_direct { return base_emit }
	if cfg.to_tabular {
		sh.direct_tab_bytes = osink.total_written
		sh.direct_tab_active = true
		return {fn = direct_tab_nl_emit, data = &sh.direct_tab}
	}
	return base_emit
}

@(private)
exec_query_on_bytes :: proc(
	o: ^Options,
	cfg: ^Render_Config,
	plan: ^query.Plan,
	sh: ^Shared_Query_State,
	worker: ^Query_Worker,
	osink: ^Out_Stream,
	emit: engine.Emitter,
	qw: ^Quarantine_Writer,
	runner: ^tape.Runner,
	b: []u8,
	disp: string,
	sp: engine.Spec,
	fr: engine.Framing,
	fidx: int,
	total_files: int,
	bad_ctx: ^Quarantine_Bad_Ctx,
	pin: ^Plan_Pin_State,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> (res: engine.Exec_Result, pin_code: int) {
	ro := read_opts_of(o, sp, runner)
	worker.file_name = disp
	worker.cur_src = b
	worker.cur_src_last_nl = bytes.last_index_byte(b, '\n') if sh.need_record_index else -1
	worker.line_scan_pos = 0
	worker.line_scan_nl = 0
	if !sh.is_jp {
		worker.hook_ctx = {o = o, file_path = disp, xml_schema_desc = sh.xml_schema_desc, stderr_w = stderr_w, alloc = sh.locked_alloc}
	}
	dec, eff_fr := decide_file_route(o, cfg, plan, sp, fr, len(b), runner, 1, sh.each_prog != nil, sh.pred_prog != nil, stderr_w, alloc, total_files = total_files)
	if dec.kind == .Projection_Direct && cfg.to_tabular && worker.tw != nil && engine.dsv_writer_headed(worker.tw) {
		fallback_non_direct_route(&dec, o, cfg, plan, runner, len(b))
	}
	if dec.kind == .Conditional_Whole && dec.parallel && cfg.to_tabular && worker.tw != nil && engine.dsv_writer_headed(worker.tw) {
		dec.parallel = false
	}

	decide_concat_fallback :: proc(o: ^Options, cfg: ^Render_Config, plan: ^query.Plan, sp: engine.Spec, runner: ^tape.Runner, nbytes, total_files: int, worker: ^Query_Worker) -> engine.Decision {
		d := engine.decide(plan, sp, .Concatenated, route_opts_for(o, cfg, plan, sp, runner, 1, nbytes, total_files))
		if d.kind == .Projection_Direct && (projection_direct_blocked(o, cfg, plan, total_files) || (cfg.to_tabular && worker.tw != nil && engine.dsv_writer_headed(worker.tw))) {
			fallback_non_direct_route(&d, o, cfg, plan, runner, nbytes)
		}
		return d
	}

	can_fallback_concat := eff_fr == .Single && (dec.entry.id == .Json || dec.entry.family == .Yaml)
	pin_active := pin != nil && (pin.has_expected || pin.out_path != "")
	pin_applied := false
	if pin_active && !can_fallback_concat {
		if pcode := plan_pin_apply(pin, &dec, stderr_w, alloc); pcode != EXIT_OK { return {}, pcode }
		pin_applied = true
	} else if pin_active && pin.has_expected && !engine.compare_plan_pin(pin.expected, engine.plan_pin_of(&dec)) {
		cand2 := decide_concat_fallback(o, cfg, plan, sp, runner, len(b), total_files, worker)
		if !engine.compare_plan_pin(pin.expected, engine.plan_pin_of(&cand2)) || engine.validate(b, sp, ro, alloc) == nil {
			if pcode := plan_pin_apply(pin, &dec, stderr_w, alloc); pcode != EXIT_OK { return {}, pcode }
			pin_applied = true
		}
	}

	use_direct := dec.kind == .Projection_Direct || (dec.kind == .Conditional_Whole && dec.parallel && can_direct_tabular_route(o, cfg, plan, sp, total_files))
	if use_direct && cfg.to_tabular && worker.tw != nil && total_files == 1 && !engine.dsv_writer_headed(worker.tw) {
		_ = finish_tab_writer(worker.tw, worker.tw_alloc, osink, stderr_w, alloc)
		worker.tw, worker.tw_alloc = nil, {}
	}
	if !use_direct && cfg.to_tabular && !ensure_tab_writer(o, cfg, worker, osink, alloc) {
		return {err = .Write_Error}, EXIT_OK
	}

	skip_active := !sh.is_jp && (o.skip_bad || eff_fr == .Seq)
	bad_cb :: proc(ctx: rawptr, bad: tape.Bad_Record) -> bool {
		qc := (^Quarantine_Bad_Ctx)(ctx)
		qc.bad_cnt += 1
		if qc.osink != nil { _ = out_stream_flush(qc.osink) }
		rec_no := qc.bad_cnt
		if qc.fr == .Lines && len(qc.src) > 0 {
			lo := min(bad.lo, u64(len(qc.src)))
			if lo < qc.scan_off {
				qc.scan_off, qc.rec_seen = 0, 0
			}
			// Count non-blank lines in qc.src[qc.scan_off:lo].
			p := qc.scan_off
			for p < lo {
				nl := bytes.index_byte(qc.src[p:lo], '\n')
				end := (p + u64(nl)) if nl >= 0 else lo
				if len(bytes.trim_space(qc.src[p:end])) > 0 {
					qc.rec_seen += 1
				}
				p = (end + 1) if nl >= 0 else lo
			}
			qc.scan_off = lo
			rec_no = qc.rec_seen + 1
		}
		if qc.stderr_w.procedure != nil { _ = print_tape_error(qc.stderr_w, qc.display, bad.err, qc.src, qc.sp, qc.ignoring) }
		if qc.qw != nil && qc.qw.active { _ = quarantine_write_bad(qc.qw, rec_no, qc.display, bad.err, bad.text, qc.sp, qc.alloc, qc.src) }
		return qc.skip_active
	}
	if bad_ctx != nil {
		bad_ctx^ = {qw = qw, osink = osink, display = disp, src = b, sp = sp, fr = eff_fr, ignoring = true, skip_active = skip_active, stderr_w = stderr_w, alloc = alloc}
	}
	eff_emit := select_direct_emit(sh, cfg, osink, emit, use_direct)
	eopts := make_exec_opts(o, cfg, plan, sh, worker, eff_emit, ro, runner, bad_cb, bad_ctx, skip_active, fidx, disp)
	res = engine.execute(plan, &dec, b, eopts)
	sh.direct_tab_active, sh.direct_tab.suppress_next_hdr = false, false
	final_direct := dec.kind == .Projection_Direct

	if res.err == .Read_Error && res.emitted == 0 && can_fallback_concat {
		if f, is_f := res.read_err.(tape.Fault); is_f && f.kind == .Bad_Char {
			dec2 := decide_concat_fallback(o, cfg, plan, sp, runner, len(b), total_files, worker)
			if pin_active {
				if pcode := plan_pin_apply(pin, &dec2, stderr_w, alloc); pcode != EXIT_OK { return {}, pcode }
				pin_applied = true
			}
			use_direct2 := dec2.kind == .Projection_Direct
			if !use_direct2 && cfg.to_tabular && !ensure_tab_writer(o, cfg, worker, osink, alloc) {
				return {err = .Write_Error}, EXIT_OK
			}
			eopts2 := eopts
			eopts2.emit = select_direct_emit(sh, cfg, osink, emit, use_direct2)
			res = engine.execute(plan, &dec2, b, eopts2)
			sh.direct_tab_active, sh.direct_tab.suppress_next_hdr = false, false
			final_direct = use_direct2
		}
	}
	// If `Projection_Direct` emitted later record(s) without calling `eval_jq_doc`, update exit status and clear stale `last_was_err`.
	if (res.err == .None || res.err == .Stopped) && final_direct {
		sync.mutex_lock(&sh.merge_lock)
		m := &sh.merge
		if res.emitted > 0 {
			m.total_emitted += res.emitted
		}
		if res.has_last {
			m.has_last = true
			m.last_falsy = res.last_falsy
		}
		if res.emitted > 0 && m.has_last_rec && m.last_was_err {
			if m.last_rec_key.file_idx < fidx || (m.last_rec_key.file_idx == fidx && (m.last_rec_key.rec_idx + 1 < res.records || (m.last_rec_hi > 0 && m.last_rec_hi < u64(len(b)) && len(bytes.trim_space(b[m.last_rec_hi:])) > 0))) {
				m.last_was_err = false
			}
		}
		sync.mutex_unlock(&sh.merge_lock)
	}
	if pin_active && !pin_applied {
		if pcode := plan_pin_apply(pin, &dec, stderr_w, alloc); pcode != EXIT_OK { return {}, pcode }
	}
	return res, EXIT_OK
}

// ---- Multi-File & Pool Helpers ----

@(private)
ensure_lazy_pool :: proc(base_runner: ^tape.Runner, lazy: ^host.Pool, has_lazy: ^bool, o: ^Options, input_bytes := i64(0)) -> ^tape.Runner {
	if base_runner != nil { return base_runner }
	if !has_lazy^ {
		if host.pool_init(lazy, auto_pool_workers(o.threads, input_bytes)) != nil { return nil }
		has_lazy^ = true
	}
	return &lazy.runner
}

@(private)
parallel_min_bytes_of :: #force_inline proc "contextless" (o: ^Options) -> int {
	base := min(engine.RECORDS_PARALLEL_FROM, engine.SPINE_PARALLEL_FROM)
	return max(base, 4 << 20) if (o.threads <= 0 && engine.SPINE_PARALLEL_FROM > 0) else base
}

@(private = "file")
total_regular_bytes_small :: proc(paths: []string, alloc: runtime.Allocator) -> bool {
	total := i64(0)
	for p in paths {
		if p == "-" { return false }
		fi, err := os.stat(p, alloc)
		if err != nil { return false }
		is_reg, sz := fi.type == .Regular, fi.size
		os.file_info_delete(fi, alloc)
		if !is_reg { return false }
		total += sz
		if total > MAX_FILES_PARALLEL_BYTES { return false }
	}
	return true
}

@(private = "file")
find_files_read_error :: proc(o: ^Options, plan: ^query.Plan, finputs: []engine.File_Input, ro: tape.Options, alloc: runtime.Allocator) -> int {
	nop_eval :: proc(_: rawptr, _: ^tape.Document, _: engine.Record_Meta, _: engine.Emitter) -> engine.Exec_Error { return .None }
	for fi, k in finputs {
		f_dec := engine.decide(plan, fi.spec, fi.framing, {where_mode = o.where_mode, dups = o.dups, file_count = 1, input_bytes = len(fi.src)})
		if sub := engine.execute(plan, &f_dec, fi.src, {eval = nop_eval, read = ro, direct_out = direct_out_of(o, o.to_spec), direct_csv_header = !o.dsv_out.no_header, allocator = alloc}); sub.err == .Read_Error {
			return k
		}
	}
	for fi, k in finputs {
		if _, framed := engine.to_tape_framing(fi.framing); framed {
			it, ok := rec_loop_open(fi.src, fi.spec, fi.framing, ro, false, fi.path, io.Writer{}, alloc)
			if !ok { return k }
			for rec, _, err in rec_loop_next(&it) {
				if err != nil { rec_loop_close(&it); return k }
				doc, berr := engine.build(rec, fi.spec, ro, alloc)
				if berr != nil { rec_loop_close(&it); return k }
				tape.destroy_document(&doc)
			}
			tail_err := it.tail_err
			rec_loop_close(&it)
			if tail_err != nil { return k }
		} else {
			doc, berr := engine.build(fi.src, fi.spec, ro, alloc)
			if berr != nil { return k }
			tape.destroy_document(&doc)
		}
	}
	return 0
}

@(private)
try_run_files_parallel :: proc(
	o: ^Options,
	cfg: ^Render_Config,
	plan_ptr: ^query.Plan,
	sh: ^Shared_Query_State,
	worker: ^Query_Worker,
	osink: ^Out_Stream,
	emit: engine.Emitter,
	pin: ^Plan_Pin_State,
	paths: []string,
	stdin_override: Maybe([]u8),
	base_runner: ^tape.Runner,
	lazy_pool: ^host.Pool,
	has_lazy_pool: ^bool,
	parallel_allowed: bool,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	fast_exit := false,
) -> (code: int, handled: bool) {
	same_spec := len(paths) > 1
	if same_spec {
		base_sp, _ := detect_file_spec(o, paths[0])
		for p in paths[1:] {
			if psp, _ := detect_file_spec(o, p); psp != base_sp { same_spec = false; break }
		}
	}
	direct_guard := plan_ptr.hints.projection.shape != .None && projection_direct_blocked(o, cfg, plan_ptr, 1)
	if !(same_spec && parallel_allowed && len(plan_ptr.serial_why) == 0 && !cfg.to_tabular && !cfg.one_doc && cfg.to_render == .None && !direct_guard && !o.skip_bad && !o.seq && !o.where_mode && o.xml_arrays == .Auto && total_regular_bytes_small(paths, alloc)) {
		return EXIT_OK, false
	}
	finputs := make([]engine.File_Input, len(paths), alloc)
	fviews := make([]Input_View, len(paths), alloc)
	loaded_n, open_failed := 0, false
	seen_non_empty_json := false
	for p, idx in paths {
		v, rok := read_input_view(p, stdin_override, io.Writer{}, alloc)
		if !rok { open_failed = true; break }
		sp, fr := detect_file_spec(o, p)
		if e, ok_e := engine.entry_of_spec(sp); ok_e && e.id == .Json && len(v.data) > 0 {
			if seen_non_empty_json && has_utf8_bom(v.data) {
				input_view_release(&v)
				open_failed = true
				break
			}
			seen_non_empty_json = true
		}
		if e, ok_e := engine.entry_of_spec(sp); ok_e && (e.id == .Json || e.family == .Yaml) && fr == .Single { fr = .Concatenated }
		fviews[idx] = v
		finputs[idx] = {path = p, src = v.data, spec = sp, framing = fr}
		loaded_n = idx + 1
	}
	if open_failed {
		for i in 0 ..< loaded_n { input_view_release(&fviews[i]) }
		delete(fviews, alloc)
		delete(finputs, alloc)
		return EXIT_OK, false
	}
	defer if !fast_exit {
		for i in 0 ..< len(fviews) { input_view_release(&fviews[i]) }
		delete(fviews, alloc)
		delete(finputs, alloc)
	}
	runner := ensure_lazy_pool(base_runner, lazy_pool, has_lazy_pool, o)
	if o.explain || o.plan_out != "" || o.plan_file != "" {
		fdec, _ := decide_file_route(o, cfg, plan_ptr, finputs[0].spec, finputs[0].framing, len(finputs[0].src), runner, len(finputs), sh.each_prog != nil, sh.pred_prog != nil, stderr_w, alloc)
		if pcode := plan_pin_apply(pin, &fdec, stderr_w, alloc); pcode != EXIT_OK { return pcode, true }
	}
	ro := read_opts_of(o, finputs[0].spec, runner)
	f_eopts := make_exec_opts(o, cfg, plan_ptr, sh, worker, emit, ro, runner, nil, nil, false, 0, "")
	res := engine.execute_files(plan_ptr, finputs, {runner = runner, where_mode = o.where_mode, dups = o.dups, allow_rerun_whole = true, serial_eval_ctx = cfg.one_doc}, f_eopts)
	if osink.failed || !out_stream_flush(osink) { return report_out_stream_error(osink, stderr_w), true }
	flush_deferred_errs(sh, osink, stderr_w)
	err_fi := finputs[0]
	if res.err == .Read_Error {
		err_fi = finputs[find_files_read_error(o, plan_ptr, finputs, ro, sh.locked_alloc)]
	} else if res.err != .None && res.err != .Stopped {
		sync.mutex_lock(&sh.merge_lock)
		k := sh.merge.err_key.file_idx
		sync.mutex_unlock(&sh.merge_lock)
		if k >= 0 && k < len(finputs) { err_fi = finputs[k] }
	}
	return handle_shared_result(o, sh, res, err_fi.path, err_fi.src, err_fi.spec, stderr_w, alloc), true
}
