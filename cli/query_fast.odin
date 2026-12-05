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
import "stury:sql"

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
	if o.dups == .First { return true }
	if cfg.to_tabular { return !can_direct_tabular(o, cfg, cfg.to_spec) || total_files > 1 }
	if o.color_mode == .Always || !is_plain_json_output(o, cfg) {
		return true
	}
	return !o.compact
}

@(private = "file")
can_direct_tabular_route :: proc "contextless" (o: ^Options, cfg: ^Render_Config, plan: ^query.Plan, sp: engine.Spec, total_files: int) -> bool {
	if !cfg.to_tabular || total_files > 1 || !can_direct_tabular(o, cfg, cfg.to_spec) || plan == nil || len(plan.serial_why) > 0 {
		return false
	}
	if plan.hints.projection.shape != .None && !projection_direct_blocked(o, cfg, plan, total_files) {
		return true
	}
	if e, ok := engine.entry_of_spec(sp); ok && .Tabular_Header in e.caps && plan.hints.conditional.active && !o.dsv_in.no_header && !o.dsv_in.infer && o.dsv_in.comment == 0 && !o.exit_status && !o.where_mode {
		return true
	}
	return false
}

@(private = "file")
route_opts_for :: proc "contextless" (
	o: ^Options,
	cfg: ^Render_Config,
	plan: ^query.Plan,
	sp: engine.Spec,
	runner: ^tape.Runner,
	file_count, input_bytes, total_files: int,
	has_each_cb, has_pred_cb: bool,
	disable_direct_extra := false,
) -> engine.Route_Options {
	fe, ok := engine.entry_of_spec(sp)
	to_is_yaml := false
	if cfg.to_non_json {
		if te, tok := engine.entry_of_spec(cfg.to_spec); tok && te.family == .Yaml { to_is_yaml = true }
	}
	return {
		runner                    = runner,
		where_mode                = o.where_mode,
		force_whole               = o.xml_arrays != .Auto && ok && .Xml_Arrays in fe.caps,
		dups                      = o.dups,
		file_count                = file_count,
		input_bytes               = input_bytes,
		allow_rerun_whole         = true,
		serial_eval_ctx           = cfg.one_doc || cfg.to_columnar || to_is_yaml || cfg.to_render != .None || (cfg.to_tabular && !can_direct_tabular_route(o, cfg, plan, sp, total_files)),
		disable_projection_direct = disable_direct_extra || projection_direct_blocked(o, cfg, plan, total_files),
		disable_spine_parallel    = !has_each_cb,
		disable_conditional_whole = plan != nil && plan.hints.conditional.cmp.op == .None && !has_pred_cb,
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
	disable_direct_extra := false,
) -> (dec: engine.Decision, eff_fr: engine.Framing) {
	eff_fr = fr
	ropts := route_opts_for(o, cfg, plan, sp, runner, file_count, input_bytes, total_files, has_each_cb, has_pred_cb, disable_direct_extra)
	dec = engine.decide(plan, sp, eff_fr, ropts)
	if e, ok := engine.entry_of_spec(sp); ok && eff_fr == .Single && !o.seq {
		keep_single := dec.kind == .Spine_Parallel ||
			dec.kind == .Conditional_Whole ||
			dec.kind == .Projection_Direct ||
			(dec.kind == .Whole && runner != nil && runner.threads > 0 && input_bytes >= max(engine.RECORDS_PARALLEL_FROM, 4096) && !o.skip_bad)
		if !keep_single {
			if promoted := promote_single_framing(e, eff_fr); promoted != eff_fr {
				eff_fr = promoted
				dec = engine.decide(plan, sp, eff_fr, ropts)
			}
		}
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
	stage, serr := new([dynamic]u8, alloc)
	if serr != nil || stage == nil { return false }
	stage.allocator = alloc
	tw, terr := new(engine.Dsv_Writer, alloc)
	if terr != nil || tw == nil {
		free(stage, alloc)
		return false
	}
	if engine.dsv_writer_start(tw, o.to_spec, {framing = .Lines, sort_keys = o.sort_keys, grow_header = o.grow_header, header = hdr, format = dopts}, dyn_bytes_writer(stage), alloc) != nil {
		free(tw, alloc)
		delete(stage^)
		free(stage, alloc)
		return false
	}
	w.tw, w.tw_alloc, w.tw_stage = tw, alloc, stage
	return true
}

@(private)
drop_tab_writer :: proc(w: ^Query_Worker, fallback_alloc: runtime.Allocator) {
	if w == nil { return }
	ta := w.tw_alloc if w.tw_alloc.procedure != nil else fallback_alloc
	if w.tw != nil {
		engine.dsv_writer_drop(w.tw)
		free(w.tw, ta)
		w.tw = nil
	}
	if w.tw_stage != nil {
		delete(w.tw_stage^)
		free(w.tw_stage, ta)
		w.tw_stage = nil
	}
	w.tw_alloc = {}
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

@(private)
ensure_columnar_writer :: proc(o: ^Options, cfg: ^Render_Config, w: ^Query_Worker, osink: ^Out_Stream, alloc: runtime.Allocator) -> bool {
	if !cfg.to_columnar || w.cw != nil { return true }
	cw := new(Columnar_Writer, alloc)
	if !columnar_writer_start(cw, cfg.to_spec, cfg.write_opts, int(o.budget.depth), out_stream_writer(osink), alloc) {
		free(cw, alloc)
		return false
	}
	w.cw = cw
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
finish_tab_writer :: proc(w: ^Query_Worker, osink: ^Out_Stream, stderr_w: io.Writer, alloc: runtime.Allocator) -> int {
	if w == nil || w.tw == nil { return EXIT_OK }
	ta := w.tw_alloc if w.tw_alloc.procedure != nil else alloc
	tw := w.tw
	stage := w.tw_stage
	w.tw, w.tw_alloc, w.tw_stage = nil, {}, nil
	_, err := engine.dsv_writer_end(tw)
	free(tw, ta)
	defer if stage != nil {
		delete(stage^)
		free(stage, ta)
	}
	if err != nil {
		return report_writer_end_err(err, osink, stderr_w, alloc)
	}
	if stage != nil && len(stage^) > 0 {
		if !out_stream_bytes(osink, stage[:]) {
			return report_out_stream_error(osink, stderr_w)
		}
	}
	return EXIT_OK
}

@(private)
finish_query_writers :: proc(w: ^Query_Worker, osink: ^Out_Stream, stderr_w: io.Writer, alloc: runtime.Allocator, flush_render := true) -> int {
	code := EXIT_OK
	if w.tw != nil {
		code = finish_tab_writer(w, osink, stderr_w, alloc)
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
	flush_col := flush_render && (w.shared == nil || sync.atomic_load(&w.shared.had_any_err) == 0)
	if w.cw == nil && flush_col && w.shared != nil && w.shared.cfg != nil && w.shared.cfg.to_columnar {
		if !ensure_columnar_writer(w.shared.o, w.shared.cfg, w, osink, alloc) {
			if code == EXIT_OK { code = EXIT_RUNTIME }
		}
	}
	if w.cw != nil {
		ca := w.cw.allocator if w.cw.allocator.procedure != nil else alloc
		if flush_col {
			ccode := report_writer_end_err(columnar_writer_end(w.cw), osink, stderr_w, alloc)
			if ccode != EXIT_OK && code == EXIT_OK { code = ccode }
		} else {
			columnar_writer_drop(w.cw)
		}
		free(w.cw, ca)
		w.cw = nil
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
	allow_direct_tab := true,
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
			allocator            = sh.budget_alloc,
		}
	}
	if sh.is_sql {
		direct_tab_ok := allow_direct_tab && cfg.to_tabular && can_direct_tabular(o, cfg, cfg.to_spec) && !o.exit_status && !o.where_mode
		direct_tab_cond := direct_tab_ok && !o.dsv_in.no_header && !o.dsv_in.infer && o.dsv_in.comment == 0
		coalesce := (!cfg.to_tabular || direct_tab_ok) && !cfg.to_non_json && cfg.to_render == .None && !o.unbuffered && !o.each
		has_each := sh.sql_prog.doc_plan.hints.split.kind == .Stream
		has_pred := plan != nil && plan.hints.conditional.active && plan.hints.conditional.cmp.op == .None
		fast_main := sh.fast_json if (sh.sql_prog.is_select_star && plan != nil && plan.hints.conditional.active && plan.hints.conditional.cmp.op != .None) else .None
		return {
			eval                 = eval_sql_doc,
			eval_ctx             = worker,
			eval_each            = eval_sql_each if has_each else nil,
			eval_each_ctx        = worker if has_each else nil,
			pred_eval            = eval_sql_pred if has_pred else nil,
			pred_ctx             = sh if has_pred else nil,
			direct_tabular_cond  = direct_tab_cond,
			on_bad_record        = bad_cb if skip_active else nil,
			bad_ctx              = bad_ctx,
			workers              = {init = worker_hook_init, fini = worker_hook_fini},
			emit                 = emit,
			read                 = ro,
			runner               = runner,
			direct_out           = direct_out_of(o, o.to_spec),
			direct_csv_header    = !o.dsv_out.no_header,
			skip_bad             = skip_active,
			fast_json            = fast_main,
			coalesce_emit        = coalesce,
			direct_append_nl     = true,
			eval_ctx_thread_safe = true,
			rerun_whole_on_taint = true,
			need_record_index    = false,
			file_index           = fidx,
			file_path            = disp,
			allocator            = sh.budget_alloc,
		}
	}
	direct_tab_ok := allow_direct_tab && cfg.to_tabular && can_direct_tabular(o, cfg, cfg.to_spec) && !o.exit_status && !o.where_mode
	direct_tab_cond := direct_tab_ok && !o.dsv_in.no_header && !o.dsv_in.infer && o.dsv_in.comment == 0
	coalesce := (!cfg.to_tabular || direct_tab_ok) && !cfg.to_non_json && cfg.to_render == .None && !o.unbuffered && !o.each
	sp_hint := &plan.hints.split if plan != nil else nil
	has_count := sh.each_prog != nil && sp_hint != nil && sp_hint.kind == .Length && sp_hint.has_each
	fast_each := sh.fast_json if (sp_hint != nil && (sp_hint.kind == .Stream || (sp_hint.kind == .Collect && !sp_hint.has_tail)) && !sp_hint.has_each) else .None
	collect_compact := sp_hint != nil && sp_hint.kind == .Collect && !sp_hint.has_tail && sh.collect_each && !o.raw && o.compact && is_plain_json_output(o, cfg)
	need_idx := sh.need_record_index
	fast_main := sh.fast_json if (sh.ident_main || (plan != nil && plan.hints.conditional.active && (plan.hints.conditional.cmp.op != .None || plan.hints.conditional.num_pred.active))) else .None
	return {
		eval                  = eval_jq_doc,
		eval_ctx              = worker,
		eval_each             = eval_jq_each if sh.each_prog != nil else nil,
		eval_each_ctx         = worker if sh.each_prog != nil else nil,
		eval_each_count       = eval_jq_each_count if has_count else nil,
		emit_spine_length     = emit_jq_spine_length if has_count else nil,
		pred_eval             = eval_jq_pred if sh.pred_prog != nil else nil,
		pred_ctx              = sh if sh.pred_prog != nil else nil,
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
		allocator             = sh.budget_alloc,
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

@(private = "file")
exec_query_dups_first :: proc(
	o: ^Options,
	cfg: ^Render_Config,
	sh: ^Shared_Query_State,
	worker: ^Query_Worker,
	osink: ^Out_Stream,
	emit: engine.Emitter,
	qw: ^Quarantine_Writer,
	b: []u8,
	disp: string,
	sp: engine.Spec,
	eff_fr: engine.Framing,
	ro: tape.Options,
	fidx: int,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> engine.Exec_Result {
	if cfg.to_tabular && !ensure_tab_writer(o, cfg, worker, osink, alloc) {
		return {err = .Write_Error}
	}
	e, _ := engine.entry_of_spec(sp)
	skip_active := !sh.is_jp && (o.skip_bad || eff_fr == .Seq)
	eval_one_doc :: proc(sh: ^Shared_Query_State, worker: ^Query_Worker, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
		if sh.is_jp { return eval_jp_doc(worker, doc, meta, emit) }
		if sh.is_sql { return eval_sql_doc(worker, doc, meta, emit) }
		return eval_jq_doc(worker, doc, meta, emit)
	}

	if e.tabular || .Columnar_Buffered_Write in e.caps {
		doc, berr := engine.build(b, sp, ro, alloc)
		if berr != nil {
			return {err = .Read_Error, read_err = berr}
		}
		dv, ds := query.document_value(&worker.h, doc, owned = true)
		if ds != .Ok {
			tape.destroy_document(&doc)
			return {err = .Failed}
		}
		defer query.release(&worker.h, dv)
		res: engine.Exec_Result
		if query.type_of(dv) != .Array {
			return res
		}
		c, cs := query.cursor_open(&worker.h, dv)
		if cs != .Ok { return {err = .Failed} }
		defer query.cursor_close(&c)
		rec_idx := u64(0)
		for {
			ck, row_v, more, ns := query.cursor_next(&worker.h, &c)
			if ns != .Ok || !more { break }
			query.release(&worker.h, ck)
			meta := engine.Record_Meta{file_index = fidx, file_path = disp, record_index = rec_idx}
			worker.file_name, worker.hook_ctx.file_path, worker.hook_ctx.line_number = disp, disp, i64(rec_idx) + 2
			ee: engine.Exec_Error
			if sh.is_jp {
				ee = eval_jp_value(worker, row_v, meta, emit)
				query.release(&worker.h, row_v)
			} else if sh.is_sql {
				ee = eval_sql_value(worker, row_v, true, meta, emit)
				query.release(&worker.h, row_v)
			} else {
				ee = run_prog_on_value(worker, &worker.run, row_v, meta, emit, cfg, true)
				if ee == .Failed {
					report_jq_record_error(sh, worker, meta, true)
					ee = .None
				} else {
					merge_worker_outcome(sh, worker, order_key_of(meta), ee, true, rec_failed = false)
				}
			}
			res.records += 1
			rec_idx += 1
			if ee != .None {
				res.err = ee
				return res
			}
		}
		return res
	}

	if eff_fr == .Lines || eff_fr == .Seq || eff_fr == .Concatenated {
		it, ok := rec_loop_open(b, sp, eff_fr, ro, skip_active, disp, io.Writer{}, alloc)
		if !ok {
			return {err = .Read_Error, read_err = it.open_err}
		}
		defer rec_loop_close(&it)
		res: engine.Exec_Result
		rec_no := i64(0)
		for rec, rinfo, rerr in rec_loop_next(&it) {
			rec_no += 1
			if rerr != nil {
				res.bad_records += 1
				if skip_active {
					_ = out_stream_flush(osink)
					_ = print_tape_error(stderr_w, disp, rerr, b, sp, ignoring = true)
					if qw != nil && qw.active { _ = quarantine_write_bad(qw, rec_no, disp, rerr, rec, sp, alloc, b) }
					continue
				}
				return {err = .Read_Error, read_err = rerr, bad_records = res.bad_records}
			}
			doc, berr := engine.build(rec, sp, ro, alloc)
			if berr != nil {
				res.bad_records += 1
				if skip_active {
					_ = out_stream_flush(osink)
					_ = print_tape_error(stderr_w, disp, berr, rec, sp, ignoring = true, place_src = b, place_off = rinfo.lo)
					if qw != nil && qw.active { _ = quarantine_write_bad(qw, rec_no, disp, berr, rec, sp, alloc, b, rinfo.lo) }
					continue
				}
				if f, is_f := berr.(tape.Fault); is_f && f.at != tape.NO_BYTE {
					f.at += rinfo.lo
					berr = f
				}
				return {err = .Read_Error, read_err = berr, bad_records = res.bad_records}
			}
			meta := engine.Record_Meta{file_index = fidx, file_path = disp, lo = rinfo.lo, hi = rinfo.hi, record_index = res.records, raw_bytes = rec}
			ee := eval_one_doc(sh, worker, &doc, meta, emit)
			tape.destroy_document(&doc)
			res.records += 1
			if ee != .None {
				res.err = ee
				return res
			}
		}
		if it.tail_err != nil {
			return {err = .Read_Error, read_err = it.tail_err, bad_records = res.bad_records}
		}
		return res
	}

	doc, berr := engine.build(b, sp, ro, alloc)
	if berr != nil {
		return {err = .Read_Error, read_err = berr}
	}
	defer tape.destroy_document(&doc)
	meta := engine.Record_Meta{file_index = fidx, file_path = disp, lo = 0, hi = u64(len(b)), record_index = 0, raw_bytes = b}
	ee := eval_one_doc(sh, worker, &doc, meta, emit)
	return {err = ee, records = 1}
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
	if o.budget.memory > 0 { ro.scratch = sh.budget_alloc }
	worker.file_name = disp
	worker.cur_src = b
	worker.cur_src_last_nl = bytes.last_index_byte(b, '\n') if sh.need_record_index else -1
	worker.line_scan_pos = 0
	worker.line_scan_nl = 0
	if !sh.is_jp && !sh.is_sql {
		worker.hook_ctx = {o = o, file_path = disp, xml_schema_desc = sh.xml_schema_desc, stderr_w = stderr_w, alloc = sh.locked_alloc}
	}
	eff_plan := plan
	has_each_cb := sh.each_prog != nil
	has_pred_cb := sh.pred_prog != nil
	if sh.is_sql {
		is_rec_fr := fr == .Lines || fr == .Seq || fr == .Elements || fr == .Members
		eff_plan = sql.plan_for_framing(sh.sql_prog, is_rec_fr)
		has_each_cb = sh.sql_prog.doc_plan.hints.split.kind == .Stream
		has_pred_cb = eff_plan.hints.conditional.active && eff_plan.hints.conditional.cmp.op == .None
	}
	tab_headed := cfg.to_tabular && worker.tw != nil && engine.dsv_writer_headed(worker.tw)
	dec, eff_fr := decide_file_route(o, cfg, eff_plan, sp, fr, len(b), runner, 1, has_each_cb, has_pred_cb, stderr_w, alloc, total_files = total_files, disable_direct_extra = tab_headed)
	if sh.is_sql {
		worker.sql_framed = eff_fr == .Lines || eff_fr == .Seq || eff_fr == .Elements || eff_fr == .Members
		worker.sql_reset_on_taint = eff_fr == .Single && fidx == 0
		// Avoid partial-scan taint on 2nd+ single-doc files in a multi-file SQL pipeline (never wipe file 0 rows!).
		if sh.sql_prog.exec_mode == .Pipeline && eff_fr == .Single && fidx > 0 && dec.demand_mode == .Partial {
			dec.demand_mode = .Whole
		}
	}
	if dec.kind == .Conditional_Whole && dec.parallel && tab_headed {
		dec.parallel = false
	}

	decide_concat_fallback :: proc(o: ^Options, cfg: ^Render_Config, plan: ^query.Plan, sp: engine.Spec, runner: ^tape.Runner, nbytes, total_files: int, has_each_cb, has_pred_cb, tab_headed: bool) -> engine.Decision {
		return engine.decide(plan, sp, .Concatenated, route_opts_for(o, cfg, plan, sp, runner, 1, nbytes, total_files, has_each_cb, has_pred_cb, tab_headed))
	}

	can_fallback_concat := eff_fr == .Single && promote_single_framing(dec.entry, eff_fr) == .Concatenated
	pin_active := pin != nil && (pin.has_expected || pin.out_path != "")
	pin_applied := false
	if pin_active && !can_fallback_concat {
		if pcode := plan_pin_apply(pin, &dec, stderr_w, alloc); pcode != EXIT_OK { return {}, pcode }
		pin_applied = true
	} else if pin_active && pin.has_expected && !engine.compare_plan_pin(pin.expected, engine.plan_pin_of(&dec)) {
		cand2 := decide_concat_fallback(o, cfg, eff_plan, sp, runner, len(b), total_files, has_each_cb, has_pred_cb, tab_headed)
		if !engine.compare_plan_pin(pin.expected, engine.plan_pin_of(&cand2)) || engine.validate(b, sp, ro, alloc) == nil {
			if pcode := plan_pin_apply(pin, &dec, stderr_w, alloc); pcode != EXIT_OK { return {}, pcode }
			pin_applied = true
		}
	}

	if o.dups == .First {
		if pin_active && !pin_applied {
			if pcode := plan_pin_apply(pin, &dec, stderr_w, alloc); pcode != EXIT_OK { return {}, pcode }
		}
		return exec_query_dups_first(o, cfg, sh, worker, osink, emit, qw, b, disp, sp, eff_fr, ro, fidx, stderr_w, alloc), EXIT_OK
	}

	direct_tab_ok := can_direct_tabular_route(o, cfg, eff_plan, sp, total_files) && (worker.tw == nil || !engine.dsv_writer_headed(worker.tw))
	use_direct := dec.kind == .Projection_Direct || (dec.kind == .Conditional_Whole && direct_tab_ok)
	if use_direct && cfg.to_tabular && worker.tw != nil && total_files == 1 && !engine.dsv_writer_headed(worker.tw) {
		_ = finish_tab_writer(worker, osink, stderr_w, alloc)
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
	eopts := make_exec_opts(o, cfg, eff_plan, sh, worker, eff_emit, ro, runner, bad_cb, bad_ctx, skip_active, fidx, disp, allow_direct_tab = direct_tab_ok)
	res = engine.execute(eff_plan, &dec, b, eopts)
	sh.direct_tab_active, sh.direct_tab.suppress_next_hdr = false, false
	final_direct := dec.kind == .Projection_Direct

	if res.err == .Read_Error && res.emitted == 0 && can_fallback_concat {
		if f, is_f := res.read_err.(tape.Fault); is_f && f.kind == .Bad_Char {
			if sh.is_sql {
				worker.sql_reset_on_taint = false
			}
			dec2 := decide_concat_fallback(o, cfg, eff_plan, sp, runner, len(b), total_files, has_each_cb, has_pred_cb, tab_headed)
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
			res = engine.execute(eff_plan, &dec2, b, eopts2)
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
	if !(same_spec && parallel_allowed && o.dups != .First && len(plan_ptr.serial_why) == 0 && !cfg.to_tabular && !cfg.to_columnar && !cfg.one_doc && cfg.to_render == .None && !direct_guard && !o.skip_bad && !o.seq && !o.where_mode && o.xml_arrays == .Auto && total_regular_bytes_small(paths, alloc)) {
		return EXIT_OK, false
	}
	finputs := make([]engine.File_Input, len(paths), alloc)
	fviews := make([]Input_View, len(paths), alloc)
	loaded_n, open_failed := 0, false
	seen_non_empty_json := false
	for p, idx in paths {
		sp, fr := detect_file_spec(o, p)
		fe_p, _ := engine.entry_of_spec(sp)
		v, rok := read_input_view(p, stdin_override, io.Writer{}, alloc, max_memory = o.budget.memory, is_binary = entry_skips_magic_decomp(fe_p))
		if !rok { open_failed = true; break }
		if e, ok_e := engine.entry_of_spec(sp); ok_e && e.id == .Json && len(v.data) > 0 {
			if seen_non_empty_json && has_utf8_bom(v.data) {
				input_view_release(&v)
				open_failed = true
				break
			}
			seen_non_empty_json = true
		}
		fr = promote_single_framing(fe_p, fr)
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
		has_each_cb := sh.sql_prog.doc_plan.hints.split.kind == .Stream if sh.is_sql else (sh.each_prog != nil)
		has_pred_cb := (plan_ptr.hints.conditional.active && plan_ptr.hints.conditional.cmp.op == .None) if sh.is_sql else (sh.pred_prog != nil)
		fdec, _ := decide_file_route(o, cfg, plan_ptr, finputs[0].spec, finputs[0].framing, len(finputs[0].src), runner, len(finputs), has_each_cb, has_pred_cb, stderr_w, alloc)
		if pcode := plan_pin_apply(pin, &fdec, stderr_w, alloc); pcode != EXIT_OK { return pcode, true }
	}
	ro := read_opts_of(o, finputs[0].spec, runner)
	if o.budget.memory > 0 { ro.scratch = sh.budget_alloc }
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
