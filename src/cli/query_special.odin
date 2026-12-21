package cli

import "base:runtime"
import "core:bytes"
import "core:io"
import "core:slice"
import "stury:engine"
import "stury:lang/jq"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:stury"

@(private)
make_stream_err_val :: proc(h: ^query.Heap, err: tape.Error, src: []u8, fmt_ptr: ^tape.Format) -> (query.Value, bool) {
	if h == nil { return query.NULL, false }
	buf: [256]u8
	arr, st := query.make_array(h, 2)
	if st != .Ok { return query.NULL, false }
	s, s1 := query.text_value(h, tape.error_message(buf[:], err, src, fmt_ptr))
	empty, s2 := query.make_array(h, 0)
	if s1 != .Ok || s2 != .Ok {
		query.release(h, s); query.release(h, empty); query.release(h, arr)
		return query.NULL, false
	}
	_ = query.append_owned(h, &arr, s)
	_ = query.append_owned(h, &arr, empty)
	return arr, true
}

@(private = "file")
emit_stream_err :: proc(w: ^Query_Worker, err: tape.Error, disp: string, src: []u8, fmt_ptr: ^tape.Format, emit: engine.Emitter, slurp_arr: ^query.Value = nil) {
	if arr, ok := make_stream_err_val(&w.h, err, src, fmt_ptr); ok {
		if slurp_arr != nil && slurp_arr.kind != .Absent {
			_ = query.append_owned(&w.h, slurp_arr, arr)
		} else {
			_, _ = eval_session_value_owned(sh_of(w), w, arr, true, {file_path = disp}, emit)
		}
	}
}

@(private)
explain_special_decision :: proc(
	o: ^Options,
	plan: ^query.Plan,
	sp: engine.Spec,
	fr: engine.Framing,
	runner: ^tape.Runner,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	null_input := false,
	slurp := false,
) {
	if !o.explain { return }
	dec := engine.decide(plan, sp, fr, {
		null_input      = null_input,
		runner          = runner,
		slurp           = slurp,
		raw_input       = o.raw_input,
		dups            = o.dups,
		where_mode      = needs_provenance(o),
		disable_fold    = true,
		avail_callbacks = engine.AVAIL_EVAL_ONLY,
	})
	explain_decision(stderr_w, plan, &dec, alloc)
}

@(private = "file")
dispatch_stream_value :: proc(
	o: ^Options,
	sh: ^Shared_Query_State,
	w: ^Query_Worker,
	osink: ^Out_Stream,
	emit: engine.Emitter,
	stderr_w: io.Writer,
	v: query.Value,
	disp: string,
	rec_idx: ^u64,
) -> (stopped, fatal: bool, code: int) {
	meta := engine.Record_Meta{file_path = disp, record_index = rec_idx^}
	ee, jq_failed := eval_session_value_owned(sh, w, v, true, meta, emit)
	rec_idx^ += 1
	if jq_failed {
		if osink.failed { return false, true, report_out_stream_error(osink, stderr_w) }
		return false, false, EXIT_OK
	}
	if ee == .Halted { return false, true, emit_halt_outcome(sh, w, osink, stderr_w) }
	if osink.failed { return false, true, report_out_stream_error(osink, stderr_w) }
	if ee == .Stopped || (sh.lang == .Sql && w.sql_run.limit_reached) { return true, false, EXIT_OK }
	if ee != .None {
		if sh.lang != .Jq {
			_ = out_stream_flush(osink)
			return false, true, handle_shared_result(o, sh, {err = ee}, disp, nil, engine.spec_of_id(.Json), stderr_w, sh.alloc)
		}
		return false, true, finalize_shared_status(o, sh, osink, stderr_w)
	}
	return false, false, EXIT_OK
}

@(private = "file")
finish_stream_status :: proc(
	o: ^Options,
	sh: ^Shared_Query_State,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	bad_cnt: i64,
	had_bad, has_open_err, halted: bool,
	stream_had_err := false,
	stream_valid_events: i64 = 0,
	rctx: ^Run_Ctx = nil,
) -> int {
	if o.skip_bad { print_bad_records_skipped(osink, stderr_w, u64(bad_cnt)) }
	if halted { return finalize_shared_status(o, sh, osink, stderr_w) }
	if has_open_err { return EXIT_USAGE }
	if had_bad && o.skip_bad {
		rctx_set_commit_on_skip_bad(rctx)
		return EXIT_RUNTIME
	}
	// `--stream --stream-errors` stays jq-compatible (exit 0) when at least
	// one valid event preceded the errors; with zero valid events it is a plain
	// parse failure (exit 5) rather than a successful empty stream.
	if stream_had_err && stream_valid_events == 0 { return EXIT_RUNTIME }
	return finalize_shared_status(o, sh, osink, stderr_w)
}

// Shared top-level + `input`/`inputs` stream loop when `!o.null_input && !o.slurp && (.Inputs in serial)`.
@(private)
run_jq_inputs_loop :: proc(
	o: ^Options,
	cfg: ^Render_Config,
	plan: ^query.Plan,
	sh: ^Shared_Query_State,
	worker: ^Query_Worker,
	osink: ^Out_Stream,
	emit: engine.Emitter,
	qw: ^Quarantine_Writer,
	paths: []string,
	stdin_override: Maybe([]u8),
	runner: ^tape.Runner,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	xml_sc_cache: ^Schema_Cache = nil,
	base_file_idx := 0,
	rctx: ^Run_Ctx = nil,
) -> int {
	if !ensure_tab_writer(o, cfg, worker, alloc) { return EXIT_RUNTIME }
	wex := cw_extra(worker)
	wex.hook_ctx = {
		o = o, paths = paths, stdin_override = stdin_override, raw_lines = o.raw_input,
		base_file_index = base_file_idx,
		stream_prog = sh.stream_prog, stream_heap = &worker.h, runner = runner,
		osink = osink, qw = qw,
		xml_schema_desc = sh.xml_schema_desc, xml_sc_cache = xml_sc_cache, stderr_w = stderr_w, alloc = sh.locked_alloc, budget_alloc = sh.budget_alloc,
	}
	defer { hook_ctx_close(&wex.hook_ctx); wex.hook_ctx.paths = nil; wex.hook_ctx.qw = nil }
	sp0, fr0 := detect_file_spec(o, paths[0] if len(paths) > 0 else "-", alloc)
	explain_special_decision(o, plan, sp0, fr0, runner, stderr_w, alloc)
	rec_idx := u64(0)
	for {
		wex.hook_ctx.quiet_parse_err = false
		inp, more, st := hook_next_input(&wex.hook_ctx, &worker.h)
		if st != .Ok {
			query.clear_error(&worker.h)
			return EXIT_USAGE if wex.hook_ctx.has_open_err else EXIT_RUNTIME
		}
		if !more { break }
		disp := wex.hook_ctx.file_path if wex.hook_ctx.file_path != "" else "<stdin>"
		wex.file_name = disp
		wex.hook_ctx.quiet_parse_err = true
		stopped, fatal, scode := dispatch_stream_value(o, sh, worker, osink, emit, stderr_w, inp, disp, &rec_idx)
		if fatal { return scode }
		if stopped { break }
	}
	bad_cnt := wex.hook_ctx.bad_cnt
	return finish_stream_status(o, sh, osink, stderr_w, bad_cnt, bad_cnt > 0, wex.hook_ctx.has_open_err, false, rctx = rctx)
}

@(private)
run_jq_special :: proc(
	o: ^Options,
	cfg: ^Render_Config,
	plan: ^query.Plan,
	sh: ^Shared_Query_State,
	w: ^Query_Worker,
	osink: ^Out_Stream,
	emit: engine.Emitter,
	qw: ^Quarantine_Writer,
	paths: []string,
	stdin_override: Maybe([]u8),
	runner: ^tape.Runner,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	xml_sc_cache: ^Schema_Cache = nil,
	base_file_idx := 0,
	rctx: ^Run_Ctx = nil,
) -> int {
	if o.raw_input && !o.slurp {
		return run_jq_inputs_loop(o, cfg, plan, sh, w, osink, emit, qw, paths, stdin_override, runner, stderr_w, alloc, xml_sc_cache, base_file_idx, rctx)
	}
	if !ensure_tab_writer(o, cfg, w, alloc) { return EXIT_RUNTIME }
	sp0, fr0 := detect_file_spec(o, paths[0] if len(paths) > 0 else "-", alloc)
	explain_special_decision(o, plan, sp0, fr0, runner, stderr_w, alloc, slurp = o.slurp)
	if o.raw_input {
		wex := cw_extra(w)
		init_disp := "<stdin>" if (len(paths) == 0 || paths[0] == "-") else paths[0]
		wex.hook_ctx = {
			o = o, paths = paths, stdin_override = stdin_override, raw_lines = true, slurp_inputs = true,
			file_path = init_disp, base_file_index = base_file_idx, cur_file_index = i64(base_file_idx),
			osink = osink, stderr_w = stderr_w, alloc = sh.locked_alloc, budget_alloc = sh.budget_alloc,
		}
		defer { hook_ctx_close(&wex.hook_ctx); wex.hook_ctx.paths = nil; wex.hook_ctx.qw = nil }
		sv, _, st := hook_next_input(&wex.hook_ctx, &w.h)
		if st != .Ok {
			query.clear_error(&w.h)
			return EXIT_RUNTIME
		}
		last_disp := wex.hook_ctx.file_path
		wex.file_name = last_disp
		if sh.lang == .Sq {
			raw_str := query.text_of(sv) if query.type_of(sv) == .String else ""
			ee := stury.session_eval_sq_value(w, sv, false, {file_path = last_disp}, emit, raw_source = raw_str, has_raw_source = true)
			query.release(&w.h, sv)
			if ee != .None && ee != .Stopped {
				_ = out_stream_flush(osink)
				fcode := handle_shared_result(o, sh, {err = ee}, last_disp, nil, engine.spec_of_id(.Json), stderr_w, alloc)
				return EXIT_USAGE if wex.hook_ctx.has_open_err else fcode
			}
			if wex.hook_ctx.has_open_err { return EXIT_USAGE }
			return finalize_shared_status(o, sh, osink, stderr_w)
		}
		ee := stury.session_run_jq_value(w, &w.run, sv, {file_path = last_disp}, emit, true)
		stury.session_merge_outcome(&sh.session, w, {}, ee, true)
		if wex.hook_ctx.has_open_err && ee != .Halted { return EXIT_USAGE }
		return finalize_shared_status(o, sh, osink, stderr_w)
	}

	srun: jq.Run
	if o.stream && sh.stream_prog != nil { jq.run_init(&srun, sh.stream_prog, &w.h, nil) }
	defer if o.stream && sh.stream_prog != nil { jq.run_destroy(&srun) }

	collect_slurp := !o.stream || o.slurp
	arr := query.ABSENT
	if collect_slurp {
		as: query.Status
		arr, as = query.make_array(&w.h, 8)
		if as != .Ok {
			disp0 := "<stdin>" if (len(paths) == 0 || paths[0] == "-") else paths[0]
			return handle_shared_result(o, sh, {err = .No_Memory}, disp0, nil, engine.spec_of_id(.Json), stderr_w, alloc)
		}
	}
	defer if arr.kind != .Absent { query.release(&w.h, arr) }

	serr_mode := o.stream && o.stream_errors
	has_open_err, had_bad := false, false
	serr_had_err := false
	serr_valid_events := i64(0)
	bad_cnt := i64(0)
	last_disp := "<stdin>" if (len(paths) == 0 || paths[0] == "-") else paths[0]
	last_fidx := i64(base_file_idx)
	last_nl := i64(0)
	ev_idx := u64(0)
	seen_non_empty_json := false

	dispatch_stream_event :: proc(
		o: ^Options, sh: ^Shared_Query_State, w: ^Query_Worker,
		osink: ^Out_Stream, emit: engine.Emitter, stderr_w: io.Writer,
		ev: query.Value, disp: string, line_no: i64, collect_slurp: bool, arr: ^query.Value, ev_idx: ^u64,
	) -> (stopped, fatal: bool, code: int) {
		if collect_slurp {
			if query.append_owned(&w.h, arr, ev) != .Ok { return false, true, EXIT_RUNTIME }
			return false, false, EXIT_OK
		}
		wex := cw_extra(w)
		wex.file_name, wex.hook_ctx.file_path, wex.hook_ctx.line_number = disp, disp, line_no
		return dispatch_stream_value(o, sh, w, osink, emit, stderr_w, ev, disp, ev_idx)
	}

	stream_doc_via_tostream :: proc(
		o: ^Options, sh: ^Shared_Query_State, w: ^Query_Worker, srun: ^jq.Run,
		osink: ^Out_Stream, emit: engine.Emitter, stderr_w: io.Writer,
		dv: query.Value, disp: string, line_no: i64, collect_slurp: bool, arr: ^query.Value, ev_idx: ^u64,
		valid_events: ^i64 = nil,
	) -> (stopped, fatal: bool, code: int) {
		SBridge2 :: struct {
			o: ^Options, sh: ^Shared_Query_State, w: ^Query_Worker,
			osink: ^Out_Stream, emit: engine.Emitter, stderr_w: io.Writer,
			disp: string, line_no: i64, collect_slurp: bool, arr: ^query.Value, ev_idx: ^u64,
			valid_events: ^i64,
			stopped, fatal: bool, code: int,
		}
		sb := SBridge2{o, sh, w, osink, emit, stderr_w, disp, line_no, collect_slurp, arr, ev_idx, valid_events, false, false, EXIT_OK}
		_ = jq.run_value(srun, dv, proc(d: rawptr, v: query.Value, _: ^query.Heap) -> bool {
			b := (^SBridge2)(d)
			if b.valid_events != nil { b.valid_events^ += 1 }
			st, ft, cd := dispatch_stream_event(b.o, b.sh, b.w, b.osink, b.emit, b.stderr_w, v, b.disp, b.line_no, b.collect_slurp, b.arr, b.ev_idx)
			if st || ft { b.stopped, b.fatal, b.code = st, ft, cd; return false }
			return true
		}, rawptr(&sb))
		return sb.stopped, sb.fatal, sb.code
	}

	base_xml_desc := sh.xml_schema_desc

	file_loop: for raw_p, pi in paths {
		p, frag_o, _ := resolve_file_sheet_fragment(o, raw_p)
		if walk_report_unlisted(&frag_o, p, stderr_w) {
			has_open_err = true
			continue
		}
		cur_fidx := i64(base_file_idx + pi)
		last_fidx = cur_fidx
		cw_extra(w).hook_ctx.cur_file_index = cur_fidx
		cw_extra(w).hook_ctx.doc_index = 0
		fpc := file_policy_ctx_init(&frag_o, p, alloc)
		defer file_policy_ctx_destroy(&fpc)
		file_o := fpc.opts
		disp := "<stdin>" if p == "-" else p
		sp, fr, explicit_spec := detect_file_spec_info(&file_o, p, alloc)
		e, _ := engine.entry_of_spec(sp)
		if explicit_spec && !check_xml_arrays_schema_binding(&file_o, sp, p, stderr_w) {
			return EXIT_USAGE
		}

		// True incremental streaming parser for JSON / NDJSON / --seq under --stream / --stream --stream-errors.
		if file_o.stream && .Fast_Json_Emit in e.caps && file_o.json_tolerate == {} && !(file_o.skip_bad && fr == .Lines) {
			js: Json_Streamer
			jok, jdata_err := open_json_streamer(&js, &file_o, p, disp, fr, stdin_override, osink, stderr_w, sh.budget_alloc)
			if !jok {
				if jdata_err { return EXIT_RUNTIME }
				has_open_err = true
				continue
			}
			defer json_streamer_destroy(&js)
			last_disp = disp
			js_prev_bytes := u64(0)
			for {
				ev, has, fatal := json_streamer_next(&js, &w.h, stderr_w, osink)
				out_stream_note_input(osink, js.bytes_read - js_prev_bytes)
				js_prev_bytes = js.bytes_read
				if fatal {
					return EXIT_USAGE if js.framing_err else EXIT_RUNTIME
				}
				if !has { break }
				if js.last_was_error { serr_had_err = true } else { serr_valid_events += 1 }
				last_nl = js.line
				stopped, s_fatal, scode := dispatch_stream_event(o, sh, w, osink, emit, stderr_w, ev, disp, js.line, collect_slurp, &arr, &ev_idx)
				if s_fatal { return scode }
				if stopped { break file_loop }
			}
			if js.had_err && file_o.skip_bad { had_bad = true; bad_cnt += i64(js.err_cnt) }
			last_nl = js.line
			continue
		}

		is_rec_table := e.tabular || .Columnar_Buffered_Write in e.caps
		single_doc_mode := is_rec_table || promote_single_framing(e, fr) == .Single
		v, rok := read_input_view(p, stdin_override, stderr_w, alloc, allow_mmap = !single_doc_mode, max_memory = file_o.budget.memory, is_binary = entry_skips_magic_decomp(e), opts = &file_o, spec_hint = sp if explicit_spec else nil)
		if !rok {
			if v.data_err { return EXIT_RUNTIME }
			has_open_err = true
			continue
		}
		b := v.data
		out_stream_note_input(osink, u64(len(b)))
		if !explicit_spec {
			sp, fr, _ = resolve_input_spec(&file_o, p, b, alloc)
			e, _ = engine.entry_of_spec(sp)
			if !check_xml_arrays_schema_binding(&file_o, sp, p, stderr_w) {
				input_view_release(&v)
				return EXIT_USAGE
			}
			is_rec_table = e.tabular || .Columnar_Buffered_Write in e.caps
			single_doc_mode = is_rec_table || promote_single_framing(e, fr) == .Single
		}
		file_xml_desc, xml_ok := resolve_file_xml_schema_desc(&file_o, o, e.caps, base_xml_desc, xml_sc_cache, stdin_override, stderr_w)
		if !xml_ok {
			input_view_release(&v)
			return EXIT_USAGE
		}
		ro := read_opts_of(&file_o, sp, nil, xml_transcoded = v.transcoded)
		last_disp = disp
		last_nl = count_newlines(b)

		if .Fast_Json_Emit in e.caps && len(b) > 0 {
			if seen_non_empty_json && has_utf8_bom(b) {
				_ = out_stream_flush(osink)
				print_located_error(stderr_w, "stury: parse error", disp, b, 0, "Expected a value")
				input_view_release(&v)
				return EXIT_RUNTIME
			}
			seen_non_empty_json = true
		}

		if single_doc_mode {
			owned := v.backing == .Heap
			src_taken := false
			if file_o.stream && ro.dups == .Default { ro.dups = .All }
			dv, berr, dok := build_doc_val(&w.h, b, sp, ro, alloc, owns_src = owned, xml_arrays = file_o.xml_arrays, xml_desc = file_xml_desc, src_taken = &src_taken, with_attrs = file_o.with_attrs)
			if berr != nil || !dok {
				if serr_mode && berr != nil {
					serr_had_err = true
					emit_stream_err(w, berr, disp, b, e.format, emit, &arr if collect_slurp else nil)
					input_view_release(&v)
					continue
				}
				code := print_tape_error(stderr_w, disp, berr, b, sp) if berr != nil else EXIT_RUNTIME
				input_view_release(&v)
				return code
			}
			if !src_taken { input_view_release(&v) }
			if is_rec_table && query.type_of(dv) == .Array {
				c, cs := query.cursor_open(&w.h, dv)
				if cs != .Ok {
					query.release(&w.h, dv)
					return EXIT_RUNTIME
				}
				row_i := i64(1)
				for {
					ck, item, more, ns := query.cursor_next(&w.h, &c)
					if ns != .Ok {
						query.cursor_close(&c)
						query.release(&w.h, dv)
						return EXIT_RUNTIME
					}
					if !more { break }
					query.release(&w.h, ck)
					row_i += 1
					if o.stream {
						stopped, s_fatal, scode := stream_doc_via_tostream(o, sh, w, &srun, osink, emit, stderr_w, item, disp, row_i, collect_slurp, &arr, &ev_idx, &serr_valid_events)
						if s_fatal { query.cursor_close(&c); query.release(&w.h, dv); return scode }
						if stopped { query.cursor_close(&c); query.release(&w.h, dv); break file_loop }
					} else if query.append_owned(&w.h, &arr, item) != .Ok {
						query.cursor_close(&c)
						query.release(&w.h, dv)
						return EXIT_RUNTIME
					}
				}
				query.cursor_close(&c)
				query.release(&w.h, dv)
			} else if o.stream {
				stopped, s_fatal, scode := stream_doc_via_tostream(o, sh, w, &srun, osink, emit, stderr_w, dv, disp, last_nl, collect_slurp, &arr, &ev_idx, &serr_valid_events)
				if s_fatal { return scode }
				if stopped { break file_loop }
			} else if query.append_owned(&w.h, &arr, dv) != .Ok {
				return EXIT_RUNTIME
			}
			continue
		}

		eff_fr := promote_single_framing(e, fr)
		if eff_fr == .Seq && !file_o.skip_bad && !serr_mode && !seq_has_valid_leading_rs(b) {
			_ = out_stream_flush(osink)
			_ = report_seq_missing_rs(stderr_w, disp)
			input_view_release(&v)
			return EXIT_USAGE
		}
		if o.slurp && !o.stream && !o.raw_input && !needs_provenance(o) && !file_o.skip_bad &&
		   .Fast_Json_Emit in e.caps && (eff_fr == .Lines || eff_fr == .Concatenated) &&
		   ro.budget == {} && len(paths) == 1 && !has_open_err && len(b) > 0 && file_o.json_tolerate == {} {
			if fit, fiok := rec_loop_open(b, sp, eff_fr, ro, false, disp, io.Writer{}, alloc); fiok {
				combined, cerr := make([dynamic]u8, 0, len(b) + 2, alloc)
				fast_ok := cerr == nil
				if fast_ok {
					if _, aerr := append(&combined, '['); aerr != nil { fast_ok = false }
				}
				n_fast := 0
				if fast_ok {
					for rec, _, rerr in rec_loop_next(&fit) {
						if rerr != nil {
							fast_ok = false
							break
						}
						if n_fast > 0 {
							if _, aerr := append(&combined, ','); aerr != nil { fast_ok = false; break }
						}
						if _, aerr := append(&combined, ..rec); aerr != nil { fast_ok = false; break }
						n_fast += 1
					}
					if fit.tail_err != nil { fast_ok = false }
				}
				rec_loop_close(&fit)
				if fast_ok {
					if _, aerr := append(&combined, ']'); aerr != nil { fast_ok = false }
				}
				src_taken := false
				if fast_ok {
					dv, berr, bok := build_doc_val(&w.h, combined[:], sp, ro, alloc, owns_src = true, src_taken = &src_taken)
					if berr == nil && bok {
						if !src_taken { delete(combined) }
						if arr.kind != .Absent { query.release(&w.h, arr) }
						arr = dv
						input_view_release(&v)
						continue
					}
				}
				if !src_taken { delete(combined) }
			}
		}

		it, iok := rec_loop_open(b, sp, eff_fr, ro, file_o.skip_bad || (eff_fr == .Seq && !serr_mode), disp, io.Writer{} if serr_mode else stderr_w, alloc)
		if !iok {
			if serr_mode { serr_had_err = true; emit_stream_err(w, it.open_err, disp, b, e.format, emit, &arr if collect_slurp else nil); input_view_release(&v); continue }
			input_view_release(&v)
			return EXIT_RUNTIME
		}

		rec_idx := i64(0)
		file_last_nl := bytes.last_index_byte(b, '\n')
		scan_pos, scan_nl := u64(0), i64(0)
		for rec, rinfo, rerr in rec_loop_next(&it) {
			rec_idx += 1
			if rerr != nil {
				if serr_mode { had_bad = true; serr_had_err = true; emit_stream_err(w, rerr, disp, b, e.format, emit, &arr if collect_slurp else nil); continue }
				if file_o.skip_bad || eff_fr == .Seq {
					if file_o.skip_bad { had_bad = true; bad_cnt += 1 }
					report_stream_bad_record(osink, qw, stderr_w, disp, rec_idx, rerr, rec, sp, alloc, ignoring = true, place_src = b, err_src = b)
					continue
				}
				rec_loop_close(&it)
				code := print_tape_error(stderr_w, disp, rerr, b, sp)
				input_view_release(&v)
				return code
			}
			dv: query.Value
			if it.is_bstury {
				bdoc, berr := rec_loop_build_doc(&it, rec, ro, alloc)
				if berr != nil {
					if serr_mode {
						had_bad = true; serr_had_err = true
						emit_stream_err(w, berr, disp, b, e.format, emit, &arr if collect_slurp else nil)
						continue
					}
					rec_loop_close(&it)
					code := print_tape_error(stderr_w, disp, berr, b, sp)
					input_view_release(&v)
					return code
				}
				vst: query.Status
				dv, vst = query.document_value(&w.h, bdoc, owned = true)
				if vst != .Ok {
					tape.destroy_document(&bdoc)
					rec_loop_close(&it)
					input_view_release(&v)
					return EXIT_RUNTIME
				}
			} else {
				rec_copy, cerr := slice.clone(rec, alloc)
				if cerr != nil {
					rec_loop_close(&it)
					input_view_release(&v)
					return EXIT_RUNTIME
				}
				berr: tape.Error
				bok: bool
				dv, berr, bok = build_doc_val(&w.h, rec_copy, sp, ro, alloc, owns_src = true, xml_arrays = file_o.xml_arrays, xml_desc = file_xml_desc, with_attrs = file_o.with_attrs)
				if berr != nil || !bok {
					delete(rec_copy, alloc)
					if serr_mode && berr != nil {
						had_bad = true; serr_had_err = true
						emit_stream_err(w, berr, disp, rec, e.format, emit, &arr if collect_slurp else nil)
						continue
					}
					rec_loop_close(&it)
					code := print_tape_error(stderr_w, disp, berr, rec, sp, false, b, rinfo.lo) if berr != nil else EXIT_RUNTIME
					input_view_release(&v)
					return code
				}
			}
			if !o.stream {
				if query.append_owned(&w.h, &arr, dv) != .Ok {
					rec_loop_close(&it)
					input_view_release(&v)
					return EXIT_RUNTIME
				}
				continue
			}
			rec_line := compute_input_line_number(b, rinfo.hi, file_last_nl, &scan_pos, &scan_nl) if !o.slurp else i64(0)
			stopped, s_fatal, scode := stream_doc_via_tostream(o, sh, w, &srun, osink, emit, stderr_w, dv, disp, rec_line, collect_slurp, &arr, &ev_idx, &serr_valid_events)
			if s_fatal {
				rec_loop_close(&it)
				input_view_release(&v)
				return scode
			}
			if stopped {
				rec_loop_close(&it)
				input_view_release(&v)
				break file_loop
			}
		}
		tail_err := it.tail_err
		rec_loop_close(&it)
		if tail_err != nil {
			if serr_mode {
				serr_had_err = true
				emit_stream_err(w, tail_err, disp, b, e.format, emit, &arr if collect_slurp else nil)
			} else {
				input_view_release(&v)
				return EXIT_RUNTIME
			}
		}
		input_view_release(&v)
	}
	halted := false
	if collect_slurp {
		run_arr := arr
		arr = query.ABSENT
		wex := cw_extra(w)
		wex.file_name, wex.hook_ctx.file_path, wex.hook_ctx.line_number = last_disp, last_disp, last_nl
		wex.hook_ctx.doc_index, wex.hook_ctx.cur_file_index = 0, last_fidx
		ee, _ := eval_session_value_owned(sh, w, run_arr, false, {file_path = last_disp}, emit)
		if sh.lang == .Sql || sh.lang == .Jsonpath || sh.lang == .Sq {
			if sh.lang == .Sql && ee == .None && sh.sql_prog != nil && sh.sql_prog.exec_mode == .Pipeline {
				_, ee = stury.session_finish_sql_pipeline(w, emit, wex.file_name)
			}
			if ee != .None && ee != .Stopped {
				_ = out_stream_flush(osink)
				fcode := handle_shared_result(o, sh, {err = ee}, last_disp, nil, engine.spec_of_id(.Json), stderr_w, alloc)
				return EXIT_USAGE if has_open_err else fcode
			}
		} else {
			halted = ee == .Halted
		}
	} else if sh.lang == .Sql && sh.sql_prog != nil && sh.sql_prog.exec_mode == .Pipeline && !osink.failed {
		if _, fee := stury.session_finish_sql_pipeline(w, emit, last_disp); fee != .None && fee != .Stopped {
			_ = out_stream_flush(osink)
			fcode := handle_shared_result(o, sh, {err = fee}, last_disp, nil, engine.spec_of_id(.Json), stderr_w, alloc)
			return EXIT_USAGE if has_open_err else fcode
		}
	}
	return finish_stream_status(o, sh, osink, stderr_w, bad_cnt, had_bad, has_open_err, halted, serr_had_err, serr_valid_events, rctx = rctx)
}
