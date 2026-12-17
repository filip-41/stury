package cli

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:io"
import "core:strings"
import "core:time"
import "stury:engine"
import "stury:host"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:stury"

// Routing, direct projection, writer lifecycle, and parallel file dispatch.

@(private)
explain_decision :: proc(w: io.Writer, plan: ^query.Plan, dec: ^engine.Decision, alloc: runtime.Allocator, probed := false) {
	if w.procedure == nil { return }
	eb := strings.builder_make(alloc)
	if probed && dec != nil {
		fmt.sbprintf(&eb, "detected %s (probed)\n", dec.entry.name)
	}
	engine.explain_to(&eb, plan, dec)
	_, _ = io.write_string(w, strings.to_string(eb))
	strings.builder_destroy(&eb)
}

@(private)
explain_analyze_print :: proc(w: io.Writer, stats: ^engine.Exec_Stats, alloc: runtime.Allocator) {
	if w.procedure == nil || stats == nil { return }
	eb := strings.builder_make(alloc)
	engine.explain_analyze_to(&eb, stats)
	_, _ = io.write_string(w, strings.to_string(eb))
	strings.builder_destroy(&eb)
}

@(private)
can_direct_tabular :: proc "contextless" (o: ^Options, cfg: ^Render_Config, sp: engine.Spec) -> bool {
	e, ok := engine.entry_of_spec(sp)
	return ok && cfg.to_tabular && !o.grow_header && .Ragged not_in o.dsv_tolerate && !o.sort_keys && !o.ascii && !o.dsv_out.infer && o.dsv_out.comment == 0 && !o.dsv_out.crlf && o.dsv_out.delimiter == 0 && !o.each && (e.id == .Csv || e.id == .Tsv)
}

@(private)
direct_out_of :: proc "contextless" (o: ^Options, sp: engine.Spec) -> engine.Direct_Output {
	if e, ok := engine.entry_of_spec(sp); ok {
		if e.id == .Csv { return .Csv }
		if e.id == .Tsv { return .Tsv }
	}
	if o.raw && !o.join && !o.raw0 { return .Raw }
	return .Json
}

@(private)
projection_direct_blocked :: proc "contextless" (o: ^Options, cfg: ^Render_Config, total_files: int) -> bool {
	if o.dups == .First || o.json_tolerate != {} || o.facts || o.with_attrs { return true }
	if cfg.to_tabular { return !can_direct_tabular(o, cfg, cfg.to_spec) || total_files > 1 }
	if o.color_mode == .Always || !is_plain_json_output(o, cfg) {
		return true
	}
	return !cfg.compact
}

@(private = "file")
can_direct_tabular_route :: proc "contextless" (o: ^Options, cfg: ^Render_Config, plan: ^query.Plan, sp: engine.Spec, total_files: int) -> bool {
	if total_files > 1 || !can_direct_tabular(o, cfg, cfg.to_spec) || plan == nil || len(plan.serial_why) > 0 {
		return false
	}
	if plan.hints.projection.shape != .None && !projection_direct_blocked(o, cfg, total_files) {
		return true
	}
	if e, ok := engine.entry_of_spec(sp); ok && .Tabular_Header in e.caps && plan.hints.conditional.active && !o.dsv_in.no_header && !o.dsv_in.infer && o.dsv_in.comment == 0 && !o.exit_status && !needs_provenance(o) {
		return true
	}
	return false
}

@(private = "file")
static_tab_emit :: proc(d: rawptr, b: []u8) -> bool {
	st := (^Static_Tab_Sink)(d)
	if len(b) == 0 { return true }
	if !st.header_emitted {
		st.header_emitted = true
		if len(st.header) > 0 && !out_stream_bytes(st.osink, st.header) {
			return false
		}
	}
	return out_stream_bytes(st.osink, b)
}

@(private = "file")
can_parallel_static_tab :: proc "contextless" (o: ^Options, cfg: ^Render_Config, sh: ^Shared_Query_State, total_files: int) -> bool {
	return sh != nil && len(sh.static_tab_cols) >= 2 && can_direct_tabular(o, cfg, cfg.to_spec) && total_files == 1 && !o.exit_status && !needs_provenance(o)
}

@(private)
can_compact_collect :: proc "contextless" (o: ^Options, cfg: ^Render_Config, sh: ^Shared_Query_State, plan: ^query.Plan) -> bool {
	sp_hint := &plan.hints.split if plan != nil else nil
	return sh != nil && sp_hint != nil && sp_hint.kind == .Collect && !sp_hint.has_tail && sh.collect_each && !o.raw && cfg.compact && is_plain_json_output(o, cfg)
}

@(private = "file")
route_opts_for :: proc "contextless" (
	o: ^Options,
	cfg: ^Render_Config,
	sh: ^Shared_Query_State,
	plan: ^query.Plan,
	sp: engine.Spec,
	runner: ^tape.Runner,
	file_count, input_bytes, total_files: int,
	disable_direct_extra := false,
	par_tabular_ok := false,
	slurp := false,
) -> engine.Route_Options {
	fe, ok := engine.entry_of_spec(sp)
	to_is_yaml := false
	if cfg.to_non_json {
		if te, tok := engine.entry_of_spec(cfg.to_spec); tok && te.family == .Yaml { to_is_yaml = true }
	}
	tf := target_facts_of(o, cfg)
	need_facts_whole := ok && fe.format != nil && o.facts && (fe.format.facts - tf) != {}
	need_with_attrs := ok && o.with_attrs && fe.format != nil && .Attribute in fe.format.facts
	watch_attrs := !o.with_attrs && .Attribute in watch_facts_for(o, cfg, sp)
	return stury.build_route_options({
		runner                    = runner,
		dups                      = o.dups,
		budget                    = o.budget,
		where_mode                = needs_provenance(o),
		facts                     = watch_attrs,
		force_whole               = (o.xml_arrays != .Auto && ok && .Xml_Arrays in fe.caps) || need_facts_whole || need_with_attrs,
		slurp                     = slurp,
		file_count                = file_count,
		input_bytes               = input_bytes,
		serial_eval_ctx           = cfg.one_doc || cfg.to_columnar || to_is_yaml || cfg.to_render != .None || (cfg.to_tabular && !par_tabular_ok && !can_direct_tabular_route(o, cfg, plan, sp, total_files)) || stury.session_needs_serial_eval(&sh.session, o.budget),
		disable_projection_direct = disable_direct_extra || need_facts_whole || need_with_attrs || watch_attrs || projection_direct_blocked(o, cfg, total_files),
		avail_callbacks           = stury.session_avail_callbacks(&sh.session, plan, can_compact_collect(o, cfg, sh, plan)),
	})
}

@(private)
is_bad_char_fault :: proc "contextless" (err: tape.Error) -> bool {
	f, ok := err.(tape.Fault)
	return ok && f.kind == .Bad_Char
}

@(private)
decide_file_route :: proc(
	o: ^Options,
	cfg: ^Render_Config,
	sh: ^Shared_Query_State,
	plan: ^query.Plan,
	sp: engine.Spec,
	fr: engine.Framing,
	input_bytes: int,
	runner: ^tape.Runner,
	file_count: int,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	total_files := 1,
	disable_direct_extra := false,
	par_tabular_ok := false,
	probed := false,
) -> (dec: engine.Decision, eff_fr: engine.Framing) {
	eff_fr = fr
	ropts := route_opts_for(o, cfg, sh, plan, sp, runner, file_count, input_bytes, total_files, disable_direct_extra, par_tabular_ok)
	dec = engine.decide(plan, sp, eff_fr, ropts)
	if e, ok := engine.entry_of_spec(sp); ok && eff_fr == .Single && !o.seq {
		keep_single := (.Concat_Try_Single in e.caps && !o.skip_bad) ||
			dec.kind == .Spine_Parallel ||
			dec.kind == .Conditional_Whole ||
			dec.kind == .Projection_Direct ||
			(dec.kind == .Fold && !o.skip_bad) ||
			(dec.kind == .Whole && runner != nil && runner.threads > 0 && input_bytes >= max(engine.RECORDS_PARALLEL_FROM, 4096) && !o.skip_bad)
		if !keep_single {
			if promoted := promote_single_framing(e, eff_fr); promoted != eff_fr {
				eff_fr = promoted
				dec = engine.decide(plan, sp, eff_fr, ropts)
			}
		}
	}
	if o.explain { explain_decision(stderr_w, plan, &dec, alloc, probed = probed) }
	return dec, eff_fr
}

// ---- Engine execution via `stury.Query_Session`

@(private)
make_session_exec_opts :: proc(
	o: ^Options,
	cfg: ^Render_Config,
	plan: ^query.Plan,
	sh: ^Shared_Query_State,
	emit: engine.Emitter,
	ro: tape.Options,
	runner: ^tape.Runner,
	bad_cb: engine.Bad_Record_Proc,
	bad_ctx: rawptr,
	skip_active: bool,
	fidx: int,
	disp: string,
	allow_direct_tab := true,
	release_input: proc(ctx: rawptr, upto: u64) = nil,
	release_input_ctx: rawptr = nil,
	stats: ^engine.Exec_Stats = nil,
) -> stury.Session_Exec_Options {
	direct_tab_ok := allow_direct_tab && can_direct_tabular(o, cfg, cfg.to_spec) && !o.exit_status && !needs_provenance(o)
	direct_tab_cond := direct_tab_ok && !o.dsv_in.no_header && !o.dsv_in.infer && o.dsv_in.comment == 0
	coalesce := (!cfg.to_tabular || direct_tab_ok) && !cfg.to_non_json && cfg.to_render == .None && !o.unbuffered && !o.each
	collect_compact := can_compact_collect(o, cfg, sh, plan)
	return {
		read                  = ro,
		runner                = runner,
		emit                  = emit,
		direct_out            = direct_out_of(o, o.to_spec),
		direct_csv_header     = !o.dsv_out.no_header,
		direct_append_nl      = !cfg.to_tabular if sh.lang == .Jsonpath else true,
		direct_tabular_cond   = direct_tab_cond,
		coalesce_emit         = coalesce,
		spine_collect_compact = collect_compact,
		skip_bad              = skip_active,
		skip_budget_errors    = inband_stream_errors(o),
		on_bad_record         = bad_cb if skip_active else nil,
		bad_ctx               = bad_ctx,
		file_index            = fidx,
		file_path             = disp,
		stats                 = stats,
		release_input         = release_input,
		release_input_ctx     = release_input_ctx,
		disable_workers       = stury.session_needs_serial_pipeline(&sh.session, o.budget),
	}
}

@(private)
is_record_framing :: #force_inline proc "contextless" (fr: engine.Framing) -> bool {
	return fr == .Lines || fr == .Seq || fr == .Elements || fr == .Members
}

@(private)
eval_session_value_owned :: proc(
	sh: ^Shared_Query_State,
	worker: ^Query_Worker,
	val: query.Value,
	is_framed: bool,
	meta: engine.Record_Meta,
	emit: engine.Emitter,
	keep_jq_failed := false,
) -> (ee: engine.Exec_Error, jq_failed: bool) {
	switch sh.lang {
	case .Jsonpath:
		ee = stury.session_eval_jp_value(worker, val, meta, emit)
		query.release(&worker.h, val)
	case .Sql:
		ee = stury.session_eval_sql_value(worker, val, is_framed, meta, emit)
		query.release(&worker.h, val)
	case .Jq:
		ee = stury.session_run_jq_value(worker, &worker.run, val, meta, emit, true)
		if ee == .Failed && worker.err_query_kind != .Exceeded {
			report_jq_record_error(sh, worker, meta, true)
			jq_failed = true
			if !keep_jq_failed { ee = .None }
		} else {
			stury.session_merge_outcome(&sh.session, worker, stury.order_key_of(meta), ee, true, rec_failed = false)
		}
	}
	return ee, jq_failed
}

@(private = "file")
exec_tabular_dups_whole :: proc(
	o: ^Options,
	cfg: ^Render_Config,
	sh: ^Shared_Query_State,
	worker: ^Query_Worker,
	osink: ^Out_Stream,
	emit: engine.Emitter,
	b: []u8,
	disp: string,
	sp: engine.Spec,
	ro: tape.Options,
	fidx: int,
	alloc: runtime.Allocator,
	stats: ^engine.Exec_Stats = nil,
) -> engine.Exec_Result {
	if cfg.to_tabular && !ensure_tab_writer(o, cfg, worker, alloc) {
		return {err = tab_writer_start_err(sh)}
	}
	doc, berr := engine.build(b, sp, ro, alloc)
	if berr != nil {
		return {err = .Read_Error, read_err = berr}
	}
	if stats != nil {
		stats.bytes_scanned = u64(len(b))
		stats.nodes_built += u64(len(doc.nodes))
	}
	dv, ds := query.document_value(&worker.h, doc, owned = true)
	if ds != .Ok {
		tape.destroy_document(&doc)
		return {err = .Failed}
	}
	defer query.release(&worker.h, dv)
	res: engine.Exec_Result
	if query.type_of(dv) != .Array {
		ex := cw_extra(worker)
		meta := engine.Record_Meta{file_index = fidx, file_path = disp, record_index = 0}
		ex.file_name, ex.hook_ctx.file_path, ex.hook_ctx.line_number = disp, disp, 1
		ex.rec_index, ex.rec_is_framed = 0, false
		ex.rec_place, _ = query.value_place(&worker.h, dv)
		if ex.rec_place.ok && !ex.first_rec_place.ok { ex.first_rec_place = ex.rec_place }
		ee, _ := eval_session_value_owned(sh, worker, query.retain(dv), true, meta, emit)
		res.records = 1
		res.err = ee
		if stats != nil {
			stats.records_scanned += 1
			if worker.out_count > 0 { stats.records_matched += 1 }
		}
		return res
	}
	c, cs := query.cursor_open(&worker.h, dv)
	if cs != .Ok { return {err = .Failed} }
	defer query.cursor_close(&c)
	rec_idx := u64(0)
	ex := cw_extra(worker)
	for {
		ck, row_v, more, ns := query.cursor_next(&worker.h, &c)
		if ns != .Ok || !more { break }
		query.release(&worker.h, ck)
		meta := engine.Record_Meta{file_index = fidx, file_path = disp, record_index = rec_idx}
		ex.file_name, ex.hook_ctx.file_path, ex.hook_ctx.line_number = disp, disp, i64(rec_idx) + 2
		ex.rec_index, ex.rec_is_framed = rec_idx, true
		ex.rec_place, _ = query.value_place(&worker.h, row_v)
		if ex.rec_place.ok && !ex.first_rec_place.ok { ex.first_rec_place = ex.rec_place }
		ee, _ := eval_session_value_owned(sh, worker, row_v, true, meta, emit)
		res.records += 1
		rec_idx += 1
		if stats != nil {
			stats.records_scanned += 1
			if worker.out_count > 0 { stats.records_matched += 1 }
		}
		if ee != .None {
			res.err = ee
			return res
		}
	}
	return res
}

@(private = "file")
finish_analyze_and_pin :: proc(
	stats_ptr: ^engine.Exec_Stats,
	analyze_t0: time.Tick,
	read_ms, plan_ms: f64,
	nbytes: int,
	pin: ^Plan_Pin_State,
	final_dec: ^engine.Decision,
	pin_active, pin_applied, defer_pin_write: bool,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> int {
	if stats_ptr != nil {
		stats_ptr.elapsed_ms = read_ms + plan_ms + time.duration_milliseconds(time.tick_since(analyze_t0))
		if stats_ptr.bytes_scanned == 0 && nbytes > 0 { stats_ptr.bytes_scanned = u64(nbytes) }
		explain_analyze_print(stderr_w, stats_ptr, alloc)
	}
	if pin_active && !pin_applied {
		if pcode := plan_pin_apply(pin, final_dec, stderr_w, alloc, defer_write = defer_pin_write); pcode != EXIT_OK { return pcode }
	}
	if defer_pin_write {
		if pcode := plan_pin_write(pin, final_dec, stats_ptr, stderr_w, alloc); pcode != EXIT_OK { return pcode }
	}
	return EXIT_OK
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
	releaser: ^Mmap_Releaser = nil,
	line_offset: i64 = 0,
	xml_transcoded := false,
	probed := false,
	read_ms := f64(0),
) -> (res: engine.Exec_Result, pin_code: int) {
	out_stream_note_input(osink, u64(len(b)))
	ro := read_opts_of(o, sp, runner, xml_transcoded = xml_transcoded)
	if o.budget.memory > 0 { ro.scratch = sh.budget_alloc }
	cfg.target_facts = target_facts_of(o, cfg)
	cfg.watch_dropped_facts = watch_facts_for(o, cfg, sp, aux_set_source_facts(sh))
	cfg.guard_non_finite = .Non_Finite not_in o.json_tolerate
	ex := cw_extra(worker)
	ex.file_name = disp
	ex.cur_src = b
	ex.cur_src_last_nl = bytes.last_index_byte(b, '\n') if sh.need_record_index else -1
	ex.line_scan_pos = 0
	ex.line_scan_nl = 0
	ex.line_offset = line_offset
	ex.mmap_releaser = releaser
	ex.first_rec_place = {}
	strings.builder_reset(&ex.rec_sheet_sb)
	strings.builder_reset(&ex.first_rec_sheet_sb)
	if needs_provenance(o) && len(b) > 0 {
		fe_p, fe_ok := engine.entry_of_spec(sp)
		if fe_ok && fe_p.binary {
			ex.first_rec_place = {byte = 0, line = 0, col = 0, ok = true}
		} else {
			ex.first_rec_place = {byte = 0, line = 1, col = 1, ok = true}
		}
	}
	defer {
		ex.cur_src = nil
		ex.mmap_releaser = nil
		ex.line_offset = 0
		tape.destroy_line_index(&ex.rec_lines)
		ex.rec_lines_src_ptr, ex.rec_lines_src_len = nil, 0
	}
	if sh.lang == .Jq {
		ex.hook_ctx = {o = o, file_path = disp, xml_schema_desc = sh.xml_schema_desc, stderr_w = stderr_w, alloc = sh.locked_alloc, budget_alloc = sh.budget_alloc}
	}
	eff_plan := stury.sql_plan_for_framing(sh.sql_prog, is_record_framing(fr)) if sh.lang == .Sql else plan
	tab_headed := cfg.to_tabular && ex.tw != nil && engine.dsv_writer_headed(ex.tw)
	is_par_sql_merge := sh.lang == .Sql && stury.sql_is_parallel_merge_pipeline(sh.sql_prog)
	par_tab_ok := is_par_sql_merge || (!tab_headed && can_parallel_static_tab(o, cfg, sh, total_files))
	t_plan := time.tick_now() if o.explain_analyze else {}
	dec, eff_fr := decide_file_route(o, cfg, sh, eff_plan, sp, fr, len(b), runner, 1, stderr_w, alloc, total_files = total_files, disable_direct_extra = tab_headed, par_tabular_ok = par_tab_ok, probed = probed)
	plan_ms := time.duration_milliseconds(time.tick_since(t_plan)) if o.explain_analyze else f64(0)
	if sh.lang == .Sql {
		worker.sql_framed = is_record_framing(eff_fr)
		worker.sql_reset_on_taint = eff_fr == .Single && fidx == 0
		// Avoid partial-scan taint on 2nd+ single-doc files in a multi-file SQL pipeline (never wipe file 0 rows).
		if sh.sql_prog.exec_mode == .Pipeline && eff_fr == .Single && fidx > 0 && dec.demand_mode == .Partial {
			dec.demand_mode = .Whole
		}
	}
	if dec.kind == .Conditional_Whole && dec.parallel && tab_headed {
		dec.parallel = false
	}

	decide_concat_fallback :: proc(o: ^Options, cfg: ^Render_Config, sh: ^Shared_Query_State, plan: ^query.Plan, sp: engine.Spec, runner: ^tape.Runner, nbytes, total_files: int, tab_headed, par_tab_ok: bool) -> engine.Decision {
		return engine.decide(plan, sp, .Concatenated, route_opts_for(o, cfg, sh, plan, sp, runner, 1, nbytes, total_files, tab_headed, par_tab_ok))
	}

	can_fallback_concat := eff_fr == .Single && promote_single_framing(dec.entry, eff_fr) == .Concatenated
	pin_active := pin != nil && (pin.has_expected || pin.out_path != "")
	defer_pin_write := o.explain_analyze && pin != nil && pin.out_path != ""
	pin_applied := false
	if pin_active && !can_fallback_concat {
		if pcode := plan_pin_apply(pin, &dec, stderr_w, alloc, defer_write = defer_pin_write); pcode != EXIT_OK { return {}, pcode }
		pin_applied = true
	} else if pin_active && pin.has_expected && !engine.compare_plan_pin(pin.expected, engine.plan_pin_of(&dec), ignore_parallel = true) {
		cand2 := decide_concat_fallback(o, cfg, sh, eff_plan, sp, runner, len(b), total_files, tab_headed, par_tab_ok)
		if !engine.compare_plan_pin(pin.expected, engine.plan_pin_of(&cand2), ignore_parallel = true) || engine.validate(b, sp, ro, alloc) == nil {
			if pcode := plan_pin_apply(pin, &dec, stderr_w, alloc, defer_write = defer_pin_write); pcode != EXIT_OK { return {}, pcode }
			pin_applied = true
		}
	}

	analyze_t0: time.Tick
	analyze_stats: engine.Exec_Stats
	stats_ptr: ^engine.Exec_Stats = nil
	if o.explain_analyze {
		analyze_t0 = time.tick_now()
		analyze_stats = {source = disp, bytes_in = u64(len(b)), read_ms = read_ms, plan_ms = plan_ms}
		stats_ptr = &analyze_stats
	}

	prepare_direct_or_tab_emit :: proc(
		o: ^Options, cfg: ^Render_Config, sh: ^Shared_Query_State, worker: ^Query_Worker, ex: ^Cli_Worker_Extra,
		osink: ^Out_Stream, base_emit: engine.Emitter, dec_kind: engine.Route_Kind,
		direct_tab_ok, is_par_sql_merge, tab_headed: bool, total_files: int,
		stderr_w: io.Writer, alloc: runtime.Allocator,
	) -> (eff_emit: engine.Emitter, use_direct, use_static_tab, ok: bool) {
		use_direct = dec_kind == .Projection_Direct || (dec_kind == .Conditional_Whole && direct_tab_ok)
		use_static_tab = !use_direct && !is_par_sql_merge && !tab_headed && can_parallel_static_tab(o, cfg, sh, total_files)
		if (use_direct || use_static_tab) && cfg.to_tabular && ex.tw != nil && total_files == 1 && !tab_headed {
			_ = finish_tab_writer(worker, osink, stderr_w, alloc)
		}
		if !use_direct && !use_static_tab && !is_par_sql_merge && cfg.to_tabular && !ensure_tab_writer(o, cfg, worker, alloc) {
			return {}, false, false, false
		}
		sh.direct_tab = {osink = osink}
		eff_emit = base_emit
		if use_direct && cfg.to_tabular {
			sh.direct_tab_bytes = osink.total_written
			sh.direct_tab_active = true
			eff_emit = {fn = direct_tab_nl_emit, data = &sh.direct_tab}
		} else if use_static_tab {
			sh.static_tab_sink = {osink = osink, header = sh.static_tab_header}
			sh.static_tab_active = true
			eff_emit = {fn = static_tab_emit, data = &sh.static_tab_sink}
		}
		return eff_emit, use_direct, use_static_tab, true
	}

	if (o.dups == .First || o.dups == .All) && (dec.entry.tabular || .Columnar_Buffered_Write in dec.entry.caps) {
		if pin_active && !pin_applied {
			if pcode := plan_pin_apply(pin, &dec, stderr_w, alloc, defer_write = defer_pin_write); pcode != EXIT_OK { return {}, pcode }
			pin_applied = true
		}
		res = exec_tabular_dups_whole(o, cfg, sh, worker, osink, emit, b, disp, sp, ro, fidx, alloc, stats = stats_ptr)
		pcode := finish_analyze_and_pin(stats_ptr, analyze_t0, read_ms, plan_ms, len(b), pin, &dec, pin_active, pin_applied, defer_pin_write, stderr_w, alloc)
		return res, pcode
	}

	direct_tab_ok := can_direct_tabular_route(o, cfg, eff_plan, sp, total_files) && !tab_headed
	eff_emit, use_direct, use_static_tab, emit_ok := prepare_direct_or_tab_emit(o, cfg, sh, worker, ex, osink, emit, dec.kind, direct_tab_ok, is_par_sql_merge, tab_headed, total_files, stderr_w, alloc)
	if !emit_ok {
		return {err = tab_writer_start_err(sh)}, EXIT_OK
	}

	skip_active := sh.lang != .Jsonpath && (o.skip_bad || eff_fr == .Seq)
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
		if qc.stderr_w.procedure != nil { _ = print_tape_error(qc.stderr_w, qc.display, bad.err, qc.src, qc.sp, qc.ignoring, lidx = &qc.lidx) }
		if qc.qw != nil && qc.qw.active { _ = quarantine_write_bad(qc.qw, rec_no, qc.display, bad.err, bad.text, qc.sp, qc.alloc, qc.src, lidx = &qc.lidx) }
		if qc.stream_errors { _ = stream_error_write_bad(qc.osink, rec_no, qc.display, bad.err, bad.text, qc.sp, qc.alloc, redact = qc.redact, seq = qc.seq, place_src = qc.src, lidx = &qc.lidx) }
		return qc.skip_active
	}
	if bad_ctx != nil {
		bad_ctx^ = {qw = qw, osink = osink, display = disp, src = b, sp = sp, fr = eff_fr, ignoring = true, skip_active = skip_active, stream_errors = inband_stream_errors(o), seq = cfg.seq, redact = len(o.redact_paths) > 0, lidx = {allocator = alloc}, stderr_w = stderr_w, alloc = alloc}
	}
	defer if bad_ctx != nil { tape.destroy_line_index(&bad_ctx.lidx) }
	can_release_input := releaser != nil && len(releaser.data) > 0 && !skip_active && !sh.need_record_index && !needs_provenance(o) && !can_fallback_concat
	sopts := make_session_exec_opts(o, cfg, eff_plan, sh, eff_emit, ro, runner, bad_cb, bad_ctx, skip_active, fidx, disp, allow_direct_tab = direct_tab_ok || use_static_tab, release_input = mmap_releaser_cb if can_release_input else nil, release_input_ctx = releaser if can_release_input else nil, stats = stats_ptr)
	res = stury.session_execute_bytes(&sh.session, worker, eff_plan, &dec, b, sopts)
	sh.direct_tab_active, sh.direct_tab.suppress_next_hdr = false, false
	sh.static_tab_active = false
	final_dec := dec

	if use_direct && !cfg.to_tabular && res.err == .Write_Error && res.emitted == 0 {
		if releaser != nil && releaser.released > 0 { mmap_releaser_restore(releaser) }
		if stats_ptr != nil && stats_ptr.fallback_reason == "" {
			stats_ptr.fallback_reason = "projection_direct_write_fallback"
		}
		dec_fb, _ := decide_file_route(o, cfg, sh, eff_plan, sp, eff_fr, len(b), runner, 1, io.Writer{}, alloc, total_files = total_files, disable_direct_extra = true, par_tabular_ok = par_tab_ok)
		sopts_fb := make_session_exec_opts(o, cfg, eff_plan, sh, emit, ro, runner, bad_cb, bad_ctx, skip_active, fidx, disp, allow_direct_tab = false, stats = stats_ptr)
		res = stury.session_execute_bytes(&sh.session, worker, eff_plan, &dec_fb, b, sopts_fb)
		final_dec = dec_fb
	}

	if res.err == .Read_Error && res.emitted == 0 && can_fallback_concat {
		if is_bad_char_fault(res.read_err) {
			if stats_ptr != nil && stats_ptr.fallback_reason == "" {
				stats_ptr.fallback_reason = "concatenated_framing_fallback"
			}
			if sh.lang == .Sql {
				worker.sql_reset_on_taint = false
			}
			dec2 := decide_concat_fallback(o, cfg, sh, eff_plan, sp, runner, len(b), total_files, tab_headed, par_tab_ok)
			if pin_active {
				if pcode := plan_pin_apply(pin, &dec2, stderr_w, alloc, defer_write = defer_pin_write); pcode != EXIT_OK { return {}, pcode }
				pin_applied = true
			}
			eff_emit2, _, use_static_tab2, emit_ok2 := prepare_direct_or_tab_emit(o, cfg, sh, worker, ex, osink, emit, dec2.kind, direct_tab_ok, is_par_sql_merge, tab_headed, total_files, stderr_w, alloc)
			if !emit_ok2 {
				return {err = tab_writer_start_err(sh)}, EXIT_OK
			}
			sopts2 := make_session_exec_opts(o, cfg, eff_plan, sh, eff_emit2, ro, runner, bad_cb, bad_ctx, skip_active, fidx, disp, allow_direct_tab = direct_tab_ok || use_static_tab2, stats = stats_ptr)
			res = stury.session_execute_bytes(&sh.session, worker, eff_plan, &dec2, b, sopts2)
			sh.direct_tab_active, sh.direct_tab.suppress_next_hdr = false, false
			sh.static_tab_active = false
			final_dec = dec2
		}
	}
	pcode := finish_analyze_and_pin(stats_ptr, analyze_t0, read_ms, plan_ms, len(b), pin, &final_dec, pin_active, pin_applied, defer_pin_write, stderr_w, alloc)
	return res, pcode
}

// Fast path for single-input jq `-s` structural folds (`length`, `first`, `last`, `.[i]`,
// `map(select(P)) | length`) via `engine.Route_Kind.Fold`. Returns `handled = false` without
// emitting any bytes when declined or `.Tainted` (preserving already-read stdin in `stdin_fallback`).
@(private)
try_run_slurp_fold :: proc(
	o: ^Options,
	cfg: ^Render_Config,
	plan: ^query.Plan,
	sh: ^Shared_Query_State,
	worker: ^Query_Worker,
	osink: ^Out_Stream,
	emit: engine.Emitter,
	pin: ^Plan_Pin_State,
	paths: []string,
	stdin_override: Maybe([]u8),
	runner: ^tape.Runner,
	base_runner: ^tape.Runner,
	lazy_pool: ^host.Pool,
	has_lazy_pool: ^bool,
	parallel_allowed: bool,
	parallel_min_bytes: int,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	stdin_fallback: ^Input_View,
	has_stdin_fallback: ^bool,
) -> (code: int, handled: bool) {
	if len(paths) != 1 || plan == nil || plan.hints.fold.kind == .None || plan.hints.fold.source != .Records {
		return EXIT_OK, false
	}
	p, frag_o, has_frag := resolve_file_sheet_fragment(o, paths[0])
	if has_frag || walk_report_unlisted(&frag_o, p, io.Writer{}) {
		return EXIT_OK, false
	}
	fpc := file_policy_ctx_init(&frag_o, p, alloc)
	defer file_policy_ctx_destroy(&fpc)
	file_o := fpc.opts
	if file_o.skip_bad || file_o.stream || file_o.stream_errors || file_o.raw_input || needs_provenance(&file_o) {
		return EXIT_OK, false
	}
	disp := "<stdin>" if p == "-" else p
	sp, fr, explicit_spec := detect_file_spec_info(&file_o, p, alloc)
	fe, _ := engine.entry_of_spec(sp)
	if explicit_spec && !check_xml_arrays_schema_binding(&file_o, sp, p, stderr_w) {
		return EXIT_USAGE, true
	}
	t_read := time.tick_now() if file_o.explain_analyze else {}
	v, rok := read_input_view(p, stdin_override, stderr_w, alloc, max_memory = file_o.budget.memory, is_binary = entry_skips_magic_decomp(fe), opts = &file_o, spec_hint = sp if explicit_spec else nil)
	read_ms := time.duration_milliseconds(time.tick_since(t_read)) if file_o.explain_analyze else f64(0)
	if !rok {
		return EXIT_RUNTIME if v.data_err else EXIT_USAGE, true
	}
	keep_v := false
	defer if !keep_v {
		input_view_release(&v)
	}
	b := v.data
	stash_stdin_fallback :: proc(p: string, stdin_override: Maybe([]u8), v: Input_View, keep_v: ^bool, stdin_fallback: ^Input_View, has_stdin_fallback: ^bool) {
		if p == "-" && stdin_override == nil && stdin_fallback != nil {
			stdin_fallback^ = v
			keep_v^ = true
			if has_stdin_fallback != nil {
				has_stdin_fallback^ = true
			}
		}
	}
	if !explicit_spec {
		sp, fr, _ = resolve_input_spec(&file_o, p, b, alloc)
		fe, _ = engine.entry_of_spec(sp)
		if !check_xml_arrays_schema_binding(&file_o, sp, p, stderr_w) {
			return EXIT_USAGE, true
		}
	}
	eff_fr := promote_single_framing(fe, fr)
	if eff_fr == .Seq && !seq_has_valid_leading_rs(b) {
		stash_stdin_fallback(p, stdin_override, v, &keep_v, stdin_fallback, has_stdin_fallback)
		return EXIT_OK, false
	}
	cur_runner := ensure_lazy_pool(base_runner, lazy_pool, has_lazy_pool, &file_o, i64(len(b))) if (runner == nil && parallel_allowed && len(b) >= parallel_min_bytes) else runner
	t_plan := time.tick_now() if file_o.explain_analyze else {}
	ropts := route_opts_for(&file_o, cfg, sh, plan, sp, cur_runner, 1, len(b), 1, slurp = true)
	dec := engine.decide(plan, sp, eff_fr, ropts)
	plan_ms := time.duration_milliseconds(time.tick_since(t_plan)) if file_o.explain_analyze else f64(0)
	if dec.kind != .Fold {
		stash_stdin_fallback(p, stdin_override, v, &keep_v, stdin_fallback, has_stdin_fallback)
		return EXIT_OK, false
	}
	pin_active := pin != nil && (pin.has_expected || pin.out_path != "")
	defer_pin_write := file_o.explain_analyze && pin != nil && pin.out_path != ""
	pin_checked := false
	if pin != nil && pin.has_expected {
		if pcode := plan_pin_apply(pin, &dec, stderr_w, alloc, defer_write = defer_pin_write); pcode != EXIT_OK {
			return pcode, true
		}
		pin_checked = true
	}

	out_stream_note_input(osink, u64(len(b)))
	ro := read_opts_of(&file_o, sp, cur_runner, xml_transcoded = v.transcoded)
	if file_o.budget.memory > 0 { ro.scratch = sh.budget_alloc }
	releaser := mmap_releaser_init(&v)
	ex := cw_extra(worker)
	ex.file_name, ex.cur_src, ex.mmap_releaser = disp, b, &releaser
	ex.hook_ctx = {o = &file_o, file_path = disp, xml_schema_desc = sh.xml_schema_desc, stderr_w = stderr_w, alloc = sh.locked_alloc, budget_alloc = sh.budget_alloc}
	defer { ex.cur_src = nil; ex.mmap_releaser = nil; ex.hook_ctx = {} }

	analyze_t0 := time.tick_now() if file_o.explain_analyze else {}
	analyze_stats := engine.Exec_Stats{source = disp, bytes_in = u64(len(b)), read_ms = read_ms, plan_ms = plan_ms}
	stats_ptr := &analyze_stats if file_o.explain_analyze else nil
	can_release_input := len(releaser.data) > 0 && !sh.need_record_index && !needs_provenance(&file_o)
	sopts := make_session_exec_opts(&file_o, cfg, plan, sh, emit, ro, cur_runner, nil, nil, false, 0, disp, allow_direct_tab = false, release_input = mmap_releaser_cb if can_release_input else nil, release_input_ctx = &releaser if can_release_input else nil, stats = stats_ptr)
	res := stury.session_execute_bytes(&sh.session, worker, plan, &dec, b, sopts)
	if releaser.released > 0 && res.err != .None && res.err != .Stopped {
		mmap_releaser_restore(&releaser)
	}
	// On `.Tainted`, or jq `-s --seq` parse error (where jq skips corrupt 0x1E records with a warning),
	// 0 bytes were emitted so fall back cleanly to `run_jq_special`.
	if (res.err == .Tainted || (eff_fr == .Seq && res.err == .Read_Error)) && res.emitted == 0 {
		stash_stdin_fallback(p, stdin_override, v, &keep_v, stdin_fallback, has_stdin_fallback)
		return EXIT_OK, false
	}
	if file_o.explain {
		explain_decision(stderr_w, plan, &dec, alloc)
	}
	flush_deferred_errs(sh, osink, stderr_w)
	if pcode := finish_analyze_and_pin(stats_ptr, analyze_t0, read_ms, plan_ms, len(b), pin, &dec, pin_active, pin_checked, defer_pin_write, stderr_w, alloc); pcode != EXIT_OK {
		return pcode, true
	}
	if res.err == .Halted {
		return emit_halt_outcome(sh, worker, osink, stderr_w), true
	}
	if res.err != .None && res.err != .Stopped {
		_ = out_stream_flush(osink)
		return handle_shared_result(&file_o, sh, res, disp, b, sp, stderr_w, alloc), true
	}
	return finalize_shared_status(o, sh, osink, stderr_w), true
}
