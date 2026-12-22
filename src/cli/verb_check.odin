package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "stury:engine"
import "stury:host"
import "stury:lib/core/tape"
import "stury:lib/schema/schema"
import "stury:lib/schema/xsd"
import "stury:stury"

@(private = "file")
Check_Rec_State :: struct {
	rec_no:         i64,
	errs_shown:     int,
	max_errs_noted: bool,
	worst:          int,
	had_records:    bool,
}

@(private = "file")
note_check_unrecorded :: proc(ci_rep: ^CI_Report, cap_ci_errs: int, prev_f: int, rc: int, unrecorded_worst: ^int) {
	if unrecorded_worst != nil && ci_rep != nil && !ci_rep.oom && cap_ci_errs == 0 && rc != EXIT_OK && len(ci_rep.findings) == prev_f {
		unrecorded_worst^ = max(unrecorded_worst^, rc)
	}
}

@(private)
report_empty_json_check :: proc(o: ^Options, ci_rep: ^CI_Report, disp: string, stderr_w: io.Writer) -> int {
	if ci_rep != nil {
		_ = ci_record_empty_json(ci_rep, disp)
	} else {
		if disp == "<stdin>" && o.project_config != nil && o.project_config.loaded {
			fmt.wprintf(stderr_w, "stury: parse error (%s): empty input (hint: pass '.' to check project files when stdin is not a terminal)\n", disp)
		} else {
			fmt.wprintf(stderr_w, "stury: parse error (%s): empty input\n", disp)
		}
	}
	return EXIT_RUNTIME
}

@(private = "file")
check_record_err :: proc(
	st: ^Check_Rec_State,
	o: ^Options,
	disp: string,
	err: tape.Error,
	rec: []u8,
	sp: engine.Spec,
	qw: ^Quarantine_Writer,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	bad_cnt: ^i64,
	alloc: runtime.Allocator,
	cap_errs, cap_ci_errs: int,
	ci_rep: ^CI_Report,
	unrecorded_worst: ^int,
	file_lidx: ^tape.Line_Index,
	place_src: []u8 = nil,
	place_off: u64 = 0,
	line_offset: i64 = 0,
	col_offset: i64 = 0,
	quar_text: []u8 = nil,
) -> (oom: bool) {
	no_snip := len(o.redact_paths) > 0
	_ = out_stream_flush(osink)
	prev_f := len(ci_rep.findings) if ci_rep != nil else 0
	if !report_tape_error(ci_rep, stderr_w, disp, err, rec, sp, o.skip_bad, place_src, place_off, file_lidx, cap_errs, &st.errs_shown, no_snippet = no_snip, line_offset = line_offset, col_offset = col_offset) {
		return true
	}
	note_check_unrecorded(ci_rep, cap_ci_errs, prev_f, EXIT_RUNTIME, unrecorded_worst)
	st.worst = max(st.worst, EXIT_RUNTIME)
	if o.skip_bad && bad_cnt != nil { bad_cnt^ += 1 }
	if qw.active {
		qtext := quar_text if quar_text != nil else rec
		_ = quarantine_write_bad(qw, st.rec_no, disp, err, qtext, sp, alloc, place_src, place_off, line_offset = line_offset, col_offset = col_offset, lidx = file_lidx)
	}
	return false
}

@(private = "file")
Check_Caps :: struct {
	cap_errs:     int,
	cap_ci_errs:  int,
	can_parallel: bool,
}

@(private = "file")
check_caps_of :: proc "contextless" (o: ^Options, e: engine.Format_Entry, qw: ^Quarantine_Writer, ci_rep: ^CI_Report) -> Check_Caps {
	unbounded_ci := o.baseline_file != "" || o.update_baseline_file != ""
	cap_errs := o.max_errors if !unbounded_ci else 0
	return {
		cap_errs     = cap_errs,
		cap_ci_errs  = cap_errs if ci_rep != nil else 0,
		can_parallel = .Parallel_Check_Lines in e.caps && !o.unbuffered && !qw.active && !o.skip_bad && cap_errs == 0,
	}
}

@(private = "file")
check_report_fatal_err :: proc(
	o: ^Options,
	ci_rep: ^CI_Report,
	stderr_w: io.Writer,
	disp: string,
	err: tape.Error,
	src: []u8,
	sp: engine.Spec,
	file_lidx: ^tape.Line_Index,
	cap_errs := 0,
	cap_ci_errs := 0,
	errs_shown: ^int = nil,
	unrecorded_worst: ^int = nil,
	line_offset: i64 = 0,
	already_printed := false,
	suggestion := "",
) -> int {
	no_snip := len(o.redact_paths) > 0
	prev_f := len(ci_rep.findings) if ci_rep != nil else 0
	rep_w := (stderr_w if (ci_rep == nil && no_snip) else io.Writer{}) if already_printed else stderr_w
	if !report_tape_error(ci_rep, rep_w, disp, err, src, sp, false, nil, 0, file_lidx, cap_errs, errs_shown, no_snippet = no_snip, line_offset = line_offset, suggestion = suggestion) {
		return EXIT_RUNTIME
	}
	note_check_unrecorded(ci_rep, cap_ci_errs, prev_f, EXIT_RUNTIME, unrecorded_worst)
	return EXIT_RUNTIME
}

@(private = "file")
check_schema_record :: proc(
	st: ^Check_Rec_State,
	o: ^Options,
	sc: ^schema.Compiled,
	sq_chk: ^Sq_Check_State,
	disp: string,
	rec: []u8,
	sp: engine.Spec,
	e: engine.Format_Entry,
	fr: engine.Framing,
	qw: ^Quarantine_Writer,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	bad_cnt: ^i64,
	alloc: runtime.Allocator,
	cap_ci_errs: int,
	ci_rep: ^CI_Report,
	unrecorded_worst: ^int,
	file_lidx: ^tape.Line_Index,
	place_src: []u8 = nil,
	place_off: u64 = 0,
	line_offset: i64 = 0,
	col_offset: i64 = 0,
) -> (rc: int, stop: bool) {
	prev_f := len(ci_rep.findings) if ci_rep != nil else 0
	if sq_chk != nil {
		rc = check_bytes_sq(o, sq_chk, disp, rec, sp, e, st.rec_no, qw, osink, stderr_w, alloc, place_src, place_off, &st.errs_shown, &st.max_errs_noted, ci_rep, file_lidx, line_offset = line_offset, col_offset = col_offset)
	} else {
		rc = check_bytes_schema(o, sc, disp, rec, sp, st.rec_no, qw, osink, stderr_w, alloc, place_src, place_off, &st.errs_shown, &st.max_errs_noted, ci_rep, file_lidx, line_offset = line_offset, col_offset = col_offset)
	}
	if rc == EXIT_USAGE { return EXIT_USAGE, true }
	if ci_rep != nil && ci_rep.oom { return EXIT_RUNTIME, true }
	note_check_unrecorded(ci_rep, cap_ci_errs, prev_f, rc, unrecorded_worst)
	if rc == EXIT_OK && qw.active {
		if !check_pass_through_record(osink, rec, e, fr) { return EXIT_USAGE, true }
		if qw.path == "/dev/stdout" { _ = out_stream_flush(osink) }
	} else if rc == EXIT_RUNTIME && o.skip_bad && bad_cnt != nil {
		bad_cnt^ += 1
	}
	st.worst = max(st.worst, rc)
	if sq_chk != nil && rc == EXIT_RUNTIME && !o.skip_bad { return st.worst, true }
	return rc, false
}

@(private = "file")
check_rec_batch :: proc(
	st: ^Check_Rec_State,
	o: ^Options,
	sc: ^schema.Compiled,
	sq_chk: ^Sq_Check_State,
	disp: string,
	src: []u8,
	sp: engine.Spec,
	e: engine.Format_Entry,
	eff_fr: engine.Framing,
	ro: tape.Options,
	qw: ^Quarantine_Writer,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	bad_cnt: ^i64,
	alloc: runtime.Allocator,
	cap_errs, cap_ci_errs: int,
	ci_rep: ^CI_Report,
	unrecorded_worst: ^int,
	file_lidx: ^tape.Line_Index,
	line_offset: i64 = 0,
	allow_bom := true,
) -> (ret_code: int, stop: bool) {
	no_snip := len(o.redact_paths) > 0
	rec_err_w := io.Writer{} if (ci_rep != nil || no_snip) else stderr_w
	it, ok := rec_loop_open(src, sp, eff_fr, ro, o.skip_bad, disp, rec_err_w, alloc, no_snippet = no_snip, line_offset = line_offset, allow_bom = allow_bom)
	if !ok {
		return check_report_fatal_err(o, ci_rep, stderr_w, disp, it.open_err, src, sp, file_lidx, line_offset = line_offset, already_printed = true), true
	}
	defer rec_loop_close(&it)
	for rec, rinfo, err in rec_loop_next(&it) {
		if ci_rep != nil && ci_rep.oom { return EXIT_RUNTIME, true }
		st.had_records = true
		st.rec_no += 1
		if err != nil {
			if check_record_err(st, o, disp, err, src, sp, qw, osink, stderr_w, bad_cnt, alloc, cap_errs, cap_ci_errs, ci_rep, unrecorded_worst, file_lidx, place_src = src, line_offset = line_offset, quar_text = rec) {
				return EXIT_RUNTIME, true
			}
			continue
		}
		if it.is_bstury {
			doc, berr := rec_loop_build_doc(&it, rec, ro, alloc)
			if berr != nil {
				if check_record_err(st, o, disp, berr, src, sp, qw, osink, stderr_w, bad_cnt, alloc, cap_errs, cap_ci_errs, ci_rep, unrecorded_worst, file_lidx, src, rinfo.lo, line_offset = line_offset) {
					return EXIT_RUNTIME, true
				}
				continue
			}
			defer tape.destroy_document(&doc)
			if sc != nil || sq_chk != nil {
				prev_f := len(ci_rep.findings) if ci_rep != nil else 0
				rc: int
				if sq_chk != nil {
					rc = check_bytes_sq(o, sq_chk, disp, src, sp, e, st.rec_no, qw, osink, stderr_w, alloc, src, rinfo.lo, &st.errs_shown, &st.max_errs_noted, ci_rep, file_lidx, line_offset = line_offset, pre_doc = &doc)
				} else {
					rc = check_bytes_schema(o, sc, disp, src, sp, st.rec_no, qw, osink, stderr_w, alloc, src, rinfo.lo, &st.errs_shown, &st.max_errs_noted, ci_rep, file_lidx, line_offset = line_offset, pre_doc = &doc)
				}
				if rc == EXIT_USAGE { return EXIT_USAGE, true }
				if ci_rep != nil && ci_rep.oom { return EXIT_RUNTIME, true }
				note_check_unrecorded(ci_rep, cap_ci_errs, prev_f, rc, unrecorded_worst)
				if rc == EXIT_RUNTIME && o.skip_bad && bad_cnt != nil { bad_cnt^ += 1 }
				st.worst = max(st.worst, rc)
				if sq_chk != nil && rc == EXIT_RUNTIME && !o.skip_bad { return st.worst, true }
			}
			continue
		}
		if sc != nil || sq_chk != nil {
			if rc, sstop := check_schema_record(st, o, sc, sq_chk, disp, rec, sp, e, eff_fr, qw, osink, stderr_w, bad_cnt, alloc, cap_ci_errs, ci_rep, unrecorded_worst, file_lidx, src, rinfo.lo, line_offset = line_offset); sstop {
				return rc, true
			}
		} else if o.dups == .Refuse && !e.tabular {
			if doc, berr := engine.build(rec, sp, ro, alloc); berr != nil {
				if check_record_err(st, o, disp, berr, rec, sp, qw, osink, stderr_w, bad_cnt, alloc, cap_errs, cap_ci_errs, ci_rep, unrecorded_worst, file_lidx, src, rinfo.lo, line_offset = line_offset) {
					return EXIT_RUNTIME, true
				}
			} else {
				tape.destroy_document(&doc)
			}
		}
	}
	if it.tail_err != nil {
		st.worst = max(st.worst, check_report_fatal_err(o, ci_rep, stderr_w, disp, it.tail_err, src, sp, file_lidx, cap_errs, cap_ci_errs, &st.errs_shown, unrecorded_worst, line_offset = line_offset, already_printed = true))
		return st.worst, true
	}
	return st.worst, false
}

@(private = "file")
check_slurp_build_doc :: proc(
	tt: ^engine.Write_Token_Tape,
	o: ^Options,
	disp: string,
	src: []u8,
	sp: engine.Spec,
	e: engine.Format_Entry,
	fr, eff_fr: engine.Framing,
	ro: tape.Options,
	qw: ^Quarantine_Writer,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	bad_cnt: ^i64,
	caps: Check_Caps,
	ci_rep: ^CI_Report,
	unrecorded_worst: ^int,
	file_lidx: ^tape.Line_Index,
	alloc: runtime.Allocator,
) -> (tdoc: tape.Document, worst: int, ok: bool) {
	no_snip := len(o.redact_paths) > 0
	rec_err_w := io.Writer{} if (ci_rep != nil || no_snip) else stderr_w
	it, open_ok := rec_loop_open(src, sp, eff_fr, ro, o.skip_bad, disp, rec_err_w, alloc, no_snippet = no_snip)
	if !open_ok {
		return {}, check_report_fatal_err(o, ci_rep, stderr_w, disp, it.open_err, src, sp, file_lidx, already_printed = true), false
	}
	defer rec_loop_close(&it)
	if terr := engine.token_tape_start(tt, true, int(o.budget.depth), alloc); terr != nil {
		return {}, EXIT_RUNTIME, false
	}
	st: Check_Rec_State
	for rec, rinfo, err in rec_loop_next(&it) {
		st.had_records = true
		st.rec_no += 1
		if err != nil {
			if check_record_err(&st, o, disp, err, src, sp, qw, osink, stderr_w, bad_cnt, alloc, caps.cap_errs, caps.cap_ci_errs, ci_rep, unrecorded_worst, file_lidx, place_src = src, quar_text = rec) {
				return {}, EXIT_RUNTIME, false
			}
			continue
		}
		d, berr := rec_loop_build_doc(&it, rec, ro, alloc)
		if berr != nil {
			if check_record_err(&st, o, disp, berr, rec, sp, qw, osink, stderr_w, bad_cnt, alloc, caps.cap_errs, caps.cap_ci_errs, ci_rep, unrecorded_worst, file_lidx, src, rinfo.lo) {
				return {}, EXIT_RUNTIME, false
			}
			continue
		}
		terr := engine.tokens_of(&d, tape.ROOT, tt, engine.token_tape_take, alloc)
		tape.destroy_document(&d)
		if terr != nil { return {}, EXIT_RUNTIME, false }
	}
	if it.tail_err != nil {
		return {}, check_report_fatal_err(o, ci_rep, stderr_w, disp, it.tail_err, src, sp, file_lidx, cap_ci_errs = caps.cap_ci_errs, unrecorded_worst = unrecorded_worst, already_printed = true), false
	}
	if !st.had_records && eff_fr == .Concatenated && fr == .Single && .Concat_Try_Single in e.caps {
		return {}, check_report_fatal_err(o, ci_rep, stderr_w, disp, tape.Fault{at = u64(len(src)), kind = .Truncated}, src, sp, file_lidx), false
	}
	if !engine.token_tape_done(tt) { return {}, EXIT_RUNTIME, false }
	doc, tderr := engine.token_tape_document(tt)
	if tderr != nil { return {}, EXIT_RUNTIME, false }
	return doc, st.worst, true
}

@(private = "file")
check_pass_through_record :: proc(osink: ^Out_Stream, rec: []u8, e: engine.Format_Entry, fr: engine.Framing) -> bool {
	if fr == .Seq {
		rs := [1]u8{0x1e}
		if !out_stream_write(osink, rs[:]) { return false }
		return out_stream_bytes_nl(osink, rec)
	}
	if e.binary {
		return out_stream_bytes(osink, rec)
	}
	return out_stream_bytes_nl(osink, rec)
}

@(private = "file")
check_stream_stdin :: proc(
	o: ^Options,
	sc: ^schema.Compiled,
	sq_chk: ^Sq_Check_State,
	sp: engine.Spec,
	e: engine.Format_Entry,
	fr: engine.Framing,
	is_pipe: bool,
	qw: ^Quarantine_Writer,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	runner: ^tape.Runner,
	lazy_pool: ^host.Pool,
	has_lazy_pool: ^bool,
	bad_cnt: ^i64,
	alloc: runtime.Allocator,
	single_file: bool,
	ci_rep: ^CI_Report,
	unrecorded_worst: ^int,
) -> (code: int, open_err: bool) {
	disp := "<stdin>"
	bs, bok, data_err := open_stdin_byte_stream_ci(ci_rep, o, sp, is_pipe, osink, stderr_w, alloc)
	if !bok {
		return EXIT_RUNTIME if data_err else EXIT_OK, !data_err
	}
	defer byte_stream_close(&bs)

	caps := check_caps_of(o, e, qw, ci_rep)
	cur_runner := runner
	ro := read_opts_of(o, sp, cur_runner, xml_transcoded = bs.transcoded)
	is_json_pipe := fr == .Single
	if is_json_pipe && !file_spec_is_explicit(o, "-", alloc) {
		_, _, was_probed, perr := byte_stream_probe_format(&bs, alloc)
		if perr != nil {
			report_stdin_read_error(osink, stderr_w, perr)
			return EXIT_OK, true
		}
		if was_probed {
			drained, dok, ddata := byte_stream_take_drained(&bs, disp, o.budget.memory, stderr_w, alloc)
			if !dok {
				return EXIT_RUNTIME if ddata else EXIT_OK, !ddata
			}
			defer delete(drained, alloc)
			return check_one_file(o, sc, sq_chk, "-", drained, qw, osink, stderr_w, runner, lazy_pool, has_lazy_pool, bad_cnt, alloc, single_file, false, ci_rep, unrecorded_worst)
		}
	}
	delim := u8(0x1e) if fr == .Seq else '\n'

	st: Check_Rec_State
	line_base := i64(1)
	byte_base := u64(0)
	lines_before := i64(0)
	col_before := i64(0)
	span_buf: [dynamic]u8
	if is_json_pipe { span_buf = make([dynamic]u8, 0, 1024, alloc) }
	defer delete(span_buf)

	if !is_json_pipe {
		seen_seq_rs := false
		for {
			batch, has := byte_stream_next_delim_batch(&bs, delim)
			if bs.budget_exceeded { return report_stream_budget_ci(ci_rep, stderr_w), false }
			if bs.err != nil {
				report_stdin_read_error(osink, stderr_w, bs.err)
				return EXIT_OK, true
			}
			if !has { break }
			if fr == .Seq && !o.skip_bad && !seq_check_leading_rs_chunk(batch, &seen_seq_rs) {
				_ = out_stream_flush(osink)
				return report_seq_missing_rs(stderr_w, disp), false
			}

			if fr == .Lines && caps.can_parallel && len(batch) >= CHECK_PARALLEL_MIN_BYTES && (cur_runner != nil || o.threads != 1) {
				if cur_runner == nil {
					cur_runner = ensure_lazy_pool(nil, lazy_pool, has_lazy_pool, o, 0)
					ro.runner = cur_runner
				}
				if cur_runner != nil && cur_runner.threads > 0 {
					prev_f := len(ci_rep.findings) if ci_rep != nil else 0
					batch_had_recs := false
					batch_stopped_fatal := false
					if pcode, handled := check_lines_parallel(o, sc, sq_chk, disp, batch, sp, ro, osink, stderr_w, cur_runner, alloc, false, ci_rep, is_mapped = false, line_offset = line_base - 1, byte_offset = byte_base, allow_bom = false, had_records_out = &batch_had_recs, stopped_fatal_out = &batch_stopped_fatal); handled {
						if batch_had_recs { st.had_records = true }
						note_check_unrecorded(ci_rep, caps.cap_ci_errs, prev_f, pcode, unrecorded_worst)
						st.worst = max(st.worst, pcode)
						if pcode == EXIT_USAGE || (ci_rep != nil && ci_rep.oom) { return pcode, false }
						if batch_stopped_fatal { return st.worst, false }
						line_base += count_newlines(batch)
						byte_base += u64(len(batch))
						st.rec_no = max(st.rec_no, i64(byte_base))
						byte_stream_consume(&bs, len(batch))
						continue
					}
				}
			}

			batch_lidx := tape.Line_Index{allocator = alloc}
			rc, stop := check_rec_batch(&st, o, sc, sq_chk, disp, batch, sp, e, fr, ro, qw, osink, stderr_w, bad_cnt, alloc, caps.cap_errs, caps.cap_ci_errs, ci_rep, unrecorded_worst, &batch_lidx, line_offset = line_base - 1, allow_bom = false)
			tape.destroy_line_index(&batch_lidx)
			if stop { return rc, false }
			line_base += count_newlines(batch)
			byte_base += u64(len(batch))
			byte_stream_consume(&bs, len(batch))
		}
	} else {
		for {
			has, start_line, start_col, rerr := byte_stream_next_json_value(&bs, &span_buf, &lines_before, &col_before)
			if bs.budget_exceeded { return report_stream_budget_ci(ci_rep, stderr_w), false }
			if rerr != nil {
				report_stdin_read_error(osink, stderr_w, rerr)
				return EXIT_OK, true
			}
			if !has { break }
			if ci_rep != nil && ci_rep.oom { return EXIT_RUNTIME, false }
			st.had_records = true
			st.rec_no += 1
			span := span_buf[:]

			err: tape.Error
			if has_utf8_bom(span) {
				err = tape.Fault{at = 0, kind = .Bad_Char}
			} else if sc != nil || sq_chk != nil {
				rc, sstop := check_schema_record(&st, o, sc, sq_chk, disp, span, sp, e, fr, qw, osink, stderr_w, bad_cnt, alloc, caps.cap_ci_errs, ci_rep, unrecorded_worst, nil, line_offset = start_line, col_offset = start_col)
				if sstop { return rc, false }
				if rc == EXIT_RUNTIME && !o.skip_bad { return st.worst, false }
				continue
			} else if o.dups == .Refuse {
				doc, berr := engine.build(span, sp, ro, alloc)
				err = berr
				tape.destroy_document(&doc)
			} else {
				err = engine.validate(span, sp, ro, alloc)
			}
			if err != nil {
				if check_record_err(&st, o, disp, err, span, sp, qw, osink, stderr_w, bad_cnt, alloc, caps.cap_errs, caps.cap_ci_errs, ci_rep, unrecorded_worst, nil, line_offset = start_line, col_offset = start_col) {
					return EXIT_RUNTIME, false
				}
				if !o.skip_bad { return st.worst, false }
			}
		}
	}

	if !st.had_records && st.worst == EXIT_OK && fr == .Single {
		return report_empty_json_check(o, ci_rep, disp, stderr_w), false
	}
	return st.worst, false
}

@(private)
check_one_file :: proc(
	o: ^Options,
	sc: ^schema.Compiled,
	sq_chk: ^Sq_Check_State,
	p: string,
	stdin_override: Maybe([]u8),
	qw: ^Quarantine_Writer,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	runner: ^tape.Runner,
	lazy_pool: ^host.Pool,
	has_lazy_pool: ^bool,
	bad_cnt: ^i64,
	alloc: runtime.Allocator,
	single_file := false,
	skip_release := false,
	ci_rep: ^CI_Report = nil,
	unrecorded_worst: ^int = nil,
) -> (code: int, open_err: bool) {
	if walk_report_unlisted(o, p, stderr_w) { return EXIT_OK, true }
	sp, fr, explicit_spec := detect_file_spec_info(o, p, alloc)
	e, _ := engine.entry_of_spec(sp)
	if p == "-" && stdin_override == nil && e.id == .Json && !o.canonical_jcs && !o.records && !(o.schema_table != "" && o.schema_file == "") && !(sq_chk != nil && (o.slurp || o.explain || o.raw_input || sq_chk.prog.raw_only)) {
		is_pipe := !stdin_is_regular(alloc)
		if fr == .Lines || fr == .Seq || (fr == .Single && is_pipe) {
			return check_stream_stdin(o, sc, sq_chk, sp, e, fr, is_pipe, qw, osink, stderr_w, runner, lazy_pool, has_lazy_pool, bad_cnt, alloc, single_file, ci_rep, unrecorded_worst)
		}
	}
	disp := "<stdin>" if p == "-" else p
	v, rok := read_input_view_ci(ci_rep, p, stdin_override, stderr_w, alloc, max_memory = o.budget.memory, is_binary = entry_skips_magic_decomp(e), opts = o, spec_hint = sp if explicit_spec else nil)
	if !rok {
		return EXIT_RUNTIME if v.data_err else EXIT_OK, !v.data_err
	}
	defer if !skip_release { input_view_release(&v) }
	src := v.data
	sq_raw_mode := sq_chk != nil && (o.raw_input || sq_chk.prog.raw_only)
	probed := false
	if !explicit_spec && !sq_raw_mode {
		sp, fr, probed = resolve_input_spec(o, p, src, alloc)
		e, _ = engine.entry_of_spec(sp)
	}
	if sq_chk != nil && o.explain {
		sq_explain_mode(false, o, sq_chk.prog, sp, fr, len(src), probed, stderr_w, alloc)
	}
	if sq_chk == nil && !require_schema_for_table(o, sc, stderr_w) { return EXIT_USAGE, false }

	caps := check_caps_of(o, e, qw, ci_rep)
	file_lidx := tape.Line_Index{allocator = alloc}
	defer tape.destroy_line_index(&file_lidx)

	if sq_raw_mode {
		prev_f := len(ci_rep.findings) if ci_rep != nil else 0
		rc: int
		if o.raw_input && !o.slurp {
			errs_shown := 0
			max_errs_noted := false
			rec_no := i64(0)
			pos := 0
			for pos < len(src) {
				line_lo := pos
				for pos < len(src) && src[pos] != '\n' { pos += 1 }
				line_hi := pos
				if line_hi > line_lo && src[line_hi - 1] == '\r' { line_hi -= 1 }
				if pos < len(src) && src[pos] == '\n' { pos += 1 }
				rec_no += 1
				lrc := check_bytes_sq(o, sq_chk, disp, src[line_lo:line_hi], sp, e, rec_no, qw, osink, stderr_w, alloc, place_src = src, place_off = u64(line_lo), errs_shown = &errs_shown, max_errs_noted = &max_errs_noted, ci_rep = ci_rep, lidx = &file_lidx, raw_mode = true, raw_as_string = true)
				if ci_rep != nil && ci_rep.oom { return EXIT_RUNTIME, false }
				rc = max(rc, lrc)
				if lrc == EXIT_RUNTIME && !o.skip_bad { break }
			}
		} else {
			rc = check_bytes_sq(o, sq_chk, disp, src, sp, e, 0, qw, osink, stderr_w, alloc, place_src = src, ci_rep = ci_rep, lidx = &file_lidx, raw_mode = true, raw_as_string = o.raw_input)
		}
		note_check_unrecorded(ci_rep, caps.cap_ci_errs, prev_f, rc, unrecorded_worst)
		return rc, false
	}

	cur_runner := runner
	if cur_runner == nil && o.threads != 1 && fr == .Lines && len(src) >= CHECK_PARALLEL_MIN_BYTES && caps.can_parallel {
		cur_runner = ensure_lazy_pool(nil, lazy_pool, has_lazy_pool, o, i64(len(src)) if single_file else 0)
	}
	ro := read_opts_of(o, sp, cur_runner, xml_transcoded = v.transcoded)

	if !o.canonical_jcs && e.family == .Json && fr == .Single && is_empty_after_bom(src) {
		return report_empty_json_check(o, ci_rep, disp, stderr_w), false
	}
	eff_fr := fr if (o.records && fr == .Single && (e.family != .Yaml || !yaml_has_multiple_docs(src, sp, ro, alloc))) else promote_single_framing(e, fr)
	if !o.canonical_jcs && fr == .Single && eff_fr == .Concatenated && .Concat_Try_Single in e.caps && !o.slurp && !o.skip_bad {
		if verr := engine.validate(src, sp, ro, alloc); verr == nil || !is_bad_char_fault(verr) {
			eff_fr = .Single
		}
	}
	if !o.canonical_jcs && e.tabular && !(o.skip_bad && sc == nil && sq_chk == nil) {
		eff_fr = .Single
	}
	// Plain single-stream validate when no schema, sq check, skip-bad, quarantine, or dups-refuse needs per-record framing.
	if (e.family == .Yaml && fr == .Single || e.family == .Bstury) && sc == nil && sq_chk == nil && !o.skip_bad && !qw.active && o.dups != .Refuse {
		eff_fr = .Single
	}
	if !o.canonical_jcs && (eff_fr == .Lines || eff_fr == .Seq || eff_fr == .Concatenated) {
		if eff_fr == .Seq && !o.skip_bad && !seq_has_valid_leading_rs(src) {
			_ = out_stream_flush(osink)
			return report_seq_missing_rs(stderr_w, disp), false
		}
		if o.slurp && (sc != nil || sq_chk != nil) {
			tt: engine.Write_Token_Tape
			defer engine.token_tape_drop(&tt)
			tdoc, slurp_worst, slurp_ok := check_slurp_build_doc(&tt, o, disp, src, sp, e, fr, eff_fr, ro, qw, osink, stderr_w, bad_cnt, caps, ci_rep, unrecorded_worst, &file_lidx, alloc)
			if !slurp_ok { return slurp_worst, false }
			prev_f := len(ci_rep.findings) if ci_rep != nil else 0
			rc: int
			if sq_chk != nil {
				rc = check_bytes_sq(o, sq_chk, disp, src, sp, e, 1, qw, osink, stderr_w, alloc, place_src = src, ci_rep = ci_rep, lidx = &file_lidx, pre_doc = &tdoc)
			} else {
				rc = check_bytes_schema(o, sc, disp, src, sp, 1, qw, osink, stderr_w, alloc, place_src = nil, ci_rep = ci_rep, lidx = &file_lidx, pre_doc = &tdoc)
			}
			note_check_unrecorded(ci_rep, caps.cap_ci_errs, prev_f, rc, unrecorded_worst)
			return max(slurp_worst, rc), false
		}
		if eff_fr == .Lines && caps.can_parallel && cur_runner != nil && cur_runner.threads > 0 {
			prev_f := len(ci_rep.findings) if ci_rep != nil else 0
			if pcode, handled := check_lines_parallel(o, sc, sq_chk, disp, src, sp, ro, osink, stderr_w, cur_runner, alloc, skip_release, ci_rep, is_mapped = v.backing == .Mapped); handled {
				note_check_unrecorded(ci_rep, caps.cap_ci_errs, prev_f, pcode, unrecorded_worst)
				return pcode, false
			}
		}
		st: Check_Rec_State
		rc, stop := check_rec_batch(&st, o, sc, sq_chk, disp, src, sp, e, eff_fr, ro, qw, osink, stderr_w, bad_cnt, alloc, caps.cap_errs, caps.cap_ci_errs, ci_rep, unrecorded_worst, &file_lidx)
		if stop { return rc, false }
		if !st.had_records && eff_fr == .Concatenated && fr == .Single && .Concat_Try_Single in e.caps {
			return check_report_fatal_err(o, ci_rep, stderr_w, disp, tape.Fault{at = u64(len(src)), kind = .Truncated}, src, sp, &file_lidx), false
		}
		return st.worst, false
	}
	if sc != nil || sq_chk != nil {
		if o.records {
			doc, berr := engine.build(src, sp, ro, alloc)
			if berr != nil {
				return check_report_fatal_err(o, ci_rep, stderr_w, disp, berr, src, sp, &file_lidx), false
			}
			defer tape.destroy_document(&doc)
			if e.family == .Sheet {
				maybe_warn_missing_cached_formulas(stderr_w, disp, doc.flags)
			}
			if len(doc.nodes) > 0 && doc.nodes[tape.ROOT].kind == .Array {
				worst := EXIT_OK
				rec_no := i64(0)
				errs_shown := 0
				max_errs_noted := false
				cur := tape.Node_Index(tape.ROOT) + 1
				end := tape.node_after(&doc, tape.ROOT)
				for cur < end {
					rec_no += 1
					prev_f := len(ci_rep.findings) if ci_rep != nil else 0
					elem_bytes: []u8
					has_elem_bytes := false
					if qw.active {
						if eb, _, eerr := engine.write(&doc, sp, {node = cur}, alloc); eerr == nil {
							elem_bytes = eb
							has_elem_bytes = true
						}
					}
					rec_src := elem_bytes if has_elem_bytes else src
					rc: int
					if sq_chk != nil {
						rc = check_bytes_sq(o, sq_chk, disp, rec_src, sp, e, rec_no, qw, osink, stderr_w, alloc, place_src = src, errs_shown = &errs_shown, max_errs_noted = &max_errs_noted, ci_rep = ci_rep, lidx = &file_lidx, xml_transcoded = v.transcoded, pre_doc = &doc, pre_node = cur)
					} else {
						rc = check_bytes_schema(o, sc, disp, rec_src, sp, rec_no, qw, osink, stderr_w, alloc, place_src = src, errs_shown = &errs_shown, max_errs_noted = &max_errs_noted, ci_rep = ci_rep, lidx = &file_lidx, xml_transcoded = v.transcoded, pre_doc = &doc, pre_node = cur)
					}
					note_check_unrecorded(ci_rep, caps.cap_ci_errs, prev_f, rc, unrecorded_worst)
					if rc == EXIT_OK && qw.active && has_elem_bytes {
						if !check_pass_through_record(osink, elem_bytes, e, .Lines) {
							delete(elem_bytes, alloc)
							return EXIT_USAGE, false
						}
						if qw.path == "/dev/stdout" { _ = out_stream_flush(osink) }
					} else if rc == EXIT_RUNTIME && o.skip_bad && bad_cnt != nil {
						bad_cnt^ += 1
					}
					if has_elem_bytes { delete(elem_bytes, alloc) }
					if rc == EXIT_USAGE { return EXIT_USAGE, false }
					if ci_rep != nil && ci_rep.oom { return EXIT_RUNTIME, false }
					worst = max(worst, rc)
					cur = tape.node_after(&doc, cur)
				}
				return worst, false
			}
		}
		prev_f := len(ci_rep.findings) if ci_rep != nil else 0
		rc: int
		if sq_chk != nil {
			rc = check_bytes_sq(o, sq_chk, disp, src, sp, e, 0, qw, osink, stderr_w, alloc, place_src = src, ci_rep = ci_rep, lidx = &file_lidx, xml_transcoded = v.transcoded)
		} else {
			rc = check_bytes_schema(o, sc, disp, src, sp, 1, qw, osink, stderr_w, alloc, ci_rep = ci_rep, lidx = &file_lidx, xml_transcoded = v.transcoded)
		}
		note_check_unrecorded(ci_rep, caps.cap_ci_errs, prev_f, rc, unrecorded_worst)
		return rc, false
	}
	err: tape.Error
	err_sp := sp
	if o.canonical_jcs {
		err_sp = engine.spec_of_id(.Json)
		err = engine.validate_jcs(src, ro, alloc)
	} else if o.warn && e.family == .Html {
		ws, is_html, herr := engine.validate_html_warnings(src, sp, ro, alloc)
		if is_html {
			if herr != nil {
				return check_report_fatal_err(o, ci_rep, stderr_w, disp, herr, src, sp, &file_lidx), false
			}
			defer delete(ws, alloc)
			no_snip := len(o.redact_paths) > 0
			for wf in ws {
				err_buf: [512]u8
				note_buf: [1024]u8
				id_buf: [96]u8
				at, has_place, code, rule_name, final_msg, detail_key := ci_tape_finding_parts(tape.Error(wf), src, sp, src, &err_buf, &note_buf, &id_buf)
				line, col := 0, 0
				snip_buf: [1024]u8
				snippet := ""
				if has_place && at != tape.NO_BYTE && len(src) > 0 {
					keep_snip := ci_rep != nil && ci_rep.keep_snippets && !no_snip
					line, col, snippet = locate_error_snippet(src, &file_lidx, at, 0, 0, keep_snip, snip_buf[:], alloc)
				}
				if ci_rep != nil {
					_ = ci_report_push(ci_rep, {
						code       = code,
						rule_name  = rule_name,
						level      = .Warning,
						file       = disp,
						line       = line,
						col        = col,
						detail_key = detail_key,
						message    = final_msg,
						snippet    = snippet,
						exit_code  = EXIT_OK,
					})
				} else if stderr_w.procedure != nil {
					if has_place && line > 0 {
						fmt.wprintf(stderr_w, "stury: warning (%s:%d:%d): %s\n", disp, line, col, final_msg)
					} else {
						fmt.wprintf(stderr_w, "stury: warning (%s): %s\n", disp, final_msg)
					}
				}
			}
			return EXIT_OK, false
		}
	} else if o.dups != .Default && (e.format == nil || !tape.validate_dups(e.format, ro)) {
		doc, berr := engine.build(src, sp, ro, alloc)
		err = berr
		tape.destroy_document(&doc)
	} else {
		err = engine.validate(src, sp, ro, alloc)
	}
	if err != nil {
		jcs_ws_hint := ""
		if o.canonical_jcs && len(src) > 0 {
			end := len(src)
			for end > 0 && (src[end - 1] == '\n' || src[end - 1] == '\r' || src[end - 1] == ' ' || src[end - 1] == '\t') {
				end -= 1
			}
			if f, is_f := err.(tape.Fault); is_f && end > 0 && end < len(src) && f.at == u64(end) {
				jcs_ws_hint = "RFC 8785 JCS forbids trailing whitespace including a final newline"
			}
		}
		rc := check_report_fatal_err(o, ci_rep, stderr_w, disp, err, src, err_sp, &file_lidx, suggestion = jcs_ws_hint)
		if jcs_ws_hint != "" && ci_rep == nil && stderr_w.procedure != nil {
			fmt.wprintfln(stderr_w, "hint: %s", jcs_ws_hint)
		}
		return rc, false
	}
	if !o.canonical_jcs && e.id == .Xml && has_internal_doctype_subset(src) {
		dtd_sc, derr := stury.schema_compile_dtd(src, {budget = o.budget}, alloc)
		if derr.kind == .No_Schema {
			xsd.error_destroy(&derr)
			if dtd_sc != nil { stury.schema_destroy(dtd_sc) }
			return EXIT_OK, false
		}
		if derr.kind != .None || dtd_sc == nil {
			defer xsd.error_destroy(&derr)
			if dtd_sc != nil { stury.schema_destroy(dtd_sc) }
			msg := derr.message if derr.message != "" else "DTD compilation failed"
			if ci_rep != nil {
				_ = ci_report_push(ci_rep, {
					code       = "dtd.error",
					rule_name  = "DTD error",
					level      = .Error,
					file       = disp,
					line       = int(derr.line),
					col        = int(derr.col),
					detail_key = "dtd",
					message    = msg,
					exit_code  = EXIT_RUNTIME,
				})
			} else if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: error (%s): %s\n", disp, msg)
			}
			return EXIT_RUNTIME, false
		}
		defer stury.schema_destroy(dtd_sc)
		prev_f := len(ci_rep.findings) if ci_rep != nil else 0
		rc := check_bytes_schema(o, dtd_sc, disp, src, sp, 1, qw, osink, stderr_w, alloc, ci_rep = ci_rep, lidx = &file_lidx, xml_transcoded = v.transcoded)
		note_check_unrecorded(ci_rep, caps.cap_ci_errs, prev_f, rc, unrecorded_worst)
		return rc, false
	}
	return EXIT_OK, false
}

@(private)
run_check_compiled_sq :: proc(
	o: ^Options,
	sq_prog: ^stury.Sq_Program,
	stdin_override: Maybe([]u8),
	stdout_w, stderr_w: io.Writer,
	runner: ^tape.Runner,
	alloc: runtime.Allocator,
	rctx: ^Run_Ctx = nil,
) -> int {
	return run_check_inner(o, stdin_override, stdout_w, stderr_w, runner, alloc, rctx, pre_sq_prog = sq_prog)
}

@(private)
run_check :: proc(o: ^Options, stdin_override: Maybe([]u8), stdout_w, stderr_w: io.Writer, runner: ^tape.Runner, alloc: runtime.Allocator, rctx: ^Run_Ctx = nil) -> int {
	return run_check_inner(o, stdin_override, stdout_w, stderr_w, runner, alloc, rctx)
}

@(private = "file")
run_check_inner :: proc(
	o: ^Options,
	stdin_override: Maybe([]u8),
	stdout_w, stderr_w: io.Writer,
	runner: ^tape.Runner,
	alloc: runtime.Allocator,
	rctx: ^Run_Ctx = nil,
	pre_sq_prog: ^stury.Sq_Program = nil,
) -> int {
	if o.check_filter != nil {
		return run_check_filter(o, stdin_override, stdout_w, stderr_w, alloc, rctx)
	}
	fast_exit := rctx_fast_exit(rctx)

	sq_prog := pre_sq_prog
	sq_prog_owned := false
	if o.sq && sq_prog == nil {
		sq_ok: bool
		sq_code: int
		sq_prog, sq_ok, sq_code = compile_sq_cmd(o, o.filter, stderr_w, alloc, default_src = "check { assert true }", stdin_override = stdin_override)
		if !sq_ok { return sq_code }
		sq_prog_owned = true
		if !stury.sq_program_is_check(sq_prog) {
			stury.sq_destroy(sq_prog)
			fmt.wprintln(stderr_w, "stury: --sq with check requires a check { ... } program")
			return EXIT_USAGE
		}
	}
	defer if sq_prog_owned && !fast_exit { stury.sq_destroy(sq_prog) }

	paths := input_paths_or_stdin(o, allow_empty = sq_prog == nil && len(o.filter_files) > 0)

	sq_cfg := Render_Config{colors = DEFAULT_COLORS}
	sq_chk: Sq_Check_State
	sq_chk_ptr: ^Sq_Check_State
	if sq_prog != nil {
		sh, serr := shared_query_init_sq(o, &sq_cfg, sq_prog, nil, stderr_w, alloc)
		if serr != "" {
			fmt.wprintf(stderr_w, "stury: error: %s\n", serr)
			delete(serr, alloc)
			return EXIT_USAGE
		}
		sq_chk.prog, sq_chk.sh = sq_prog, sh
		if len(o.with_sources) > 0 || plan_has_uri_aux(&sq_prog.plan) {
			if acode := load_shared_aux(sh, o, &sq_prog.plan, stderr_w, alloc, stdin_override = stdin_override, main_reads_stdin = paths_contain_stdin(paths), base_runner = runner); acode != EXIT_OK {
				shared_query_destroy(sh)
				return acode
			}
		}
		w, wok := stury.session_new_worker(&sh.session, sh.locked_alloc)
		if !wok {
			shared_query_destroy(sh)
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			return EXIT_RUNTIME
		}
		sq_chk.worker = w
		sq_chk_ptr = &sq_chk
	}
	defer if sq_chk_ptr != nil && !fast_exit {
		stury.session_free_worker(sq_chk.worker)
		shared_query_destroy(sq_chk.sh)
	}

	par_guard: Locked_Allocator
	lalloc := locked_allocator_of(&par_guard, alloc)

	sc_cache: Schema_Cache
	schema_cache_init(&sc_cache, lalloc)
	defer if !fast_exit { schema_cache_destroy(&sc_cache) }
	if sq_chk_ptr == nil && !preflight_schema_cache(&sc_cache, o, paths, stdin_override, stderr_w, alloc) {
		return EXIT_USAGE
	}

	bl, report_base_dir, bl_existed, bl_mode, bl_ok := baseline_load_opts(o, stderr_w, alloc)
	if !bl_ok { return EXIT_USAGE }
	defer if bl_mode && !fast_exit { baseline_destroy(&bl) }
	defer if report_base_dir != "" && !fast_exit { delete(report_base_dir, alloc) }

	use_baseline := o.baseline_file != ""
	update_baseline := o.update_baseline_file != ""

	qw: Quarantine_Writer
	if o.quarantine != "" && !quarantine_open(&qw, o.quarantine, stderr_w, len(o.redact_paths) > 0) {
		return EXIT_USAGE
	}
	defer quarantine_close(&qw, stderr_w)

	lazy_pool: host.Pool
	has_lazy_pool := false
	defer if has_lazy_pool { host.pool_destroy(&lazy_pool) }

	vb: Verb_Budget
	balloc := verb_budget_init(&vb, alloc, o.budget.memory)
	defer verb_budget_destroy(&vb, fast_exit)

	use_ci := is_ci_report(o.report)
	collect_ci := use_ci || use_baseline || update_baseline
	ci_rep: CI_Report
	if collect_ci {
		ci_report_init(&ci_rep, balloc, "stury check", report_base_dir)
		ci_rep.keep_snippets = use_baseline && o.report == .Lines
	}
	defer if collect_ci && !fast_exit { ci_report_destroy(&ci_rep) }
	ci_ptr := &ci_rep if collect_ci else nil

	if o.explain_config || (sq_chk_ptr != nil && o.explain && o.config_affected && o.project_config != nil && o.project_config.loaded) {
		explain_print_config_header(stderr_w, o.project_config)
	}

	osink: Out_Stream
	out_stream_init_stdout(&osink, stdout_w, o, rctx)
	has_open_err, worst, unrecorded_worst := false, EXIT_OK, EXIT_OK
	total_bad := i64(0)
	has_rules := has_project_rules(o)

	can_par_files := runner != nil && runner.threads > 0 && len(paths) >= 2 &&
		!o.unbuffered && !o.explain_config && !o.explain && !qw.active &&
		o.budget.memory == 0 && o.budget.steps == 0 && !paths_contain_stdin(paths)
	handled_par := false
	if can_par_files {
		pcode, popen, pworst, punrec, pbad, handled, fatal_ret := check_files_parallel(
			o, &sc_cache, sq_chk_ptr, paths, stdin_override, &osink, stderr_w, runner, alloc, lalloc,
			ci_ptr, report_base_dir, has_rules, fast_exit,
		)
		if fatal_ret { return pcode }
		if handled {
			handled_par = true
			has_open_err = popen
			worst = pworst
			unrecorded_worst = punrec
			total_bad = pbad
		}
	}

	if !handled_par {
	for raw_p, pidx in paths {
		if ci_ptr != nil && ci_ptr.oom { break }
		p, fpc := file_policy_ctx_resolve(o, raw_p, alloc, o.explain_config, stderr_w, for_fmt = false)
		defer file_policy_ctx_destroy(&fpc)
		sc: ^schema.Compiled
		if sq_chk_ptr == nil {
			sc_ok: bool
			sc, sc_ok = check_prepare_file_schema(&fpc, o, p, &sc_cache, nil, stdin_override, stderr_w, alloc)
			if !sc_ok { return EXIT_USAGE }
		}

		is_last := fast_exit && pidx == len(paths) - 1 && (sq_chk_ptr != nil || len(o.filter_files) == 0)
		code, oerr := check_one_file(&fpc.opts, sc, sq_chk_ptr, p, stdin_override, &qw, &osink, stderr_w, runner, &lazy_pool, &has_lazy_pool, &total_bad, alloc, len(paths) == 1 && (sq_chk_ptr != nil || len(o.filter_files) == 0), is_last, ci_ptr, &unrecorded_worst)
		if oerr { has_open_err = true; continue }
		if ci_ptr != nil {
			_ = ci_report_add_target(ci_ptr, p, "<stdin>")
			if ci_ptr.oom { break }
		}
		worst = max(worst, code)
		if osink.failed { return report_stdout_error(stderr_w, osink.io_err) }
		if code == EXIT_USAGE { return EXIT_USAGE }
	}
	}

	if sq_chk_ptr == nil && o.project_config != nil && o.project_config.loaded && len(o.filter_files) > 0 {
		for hit in o.filter_files {
			if ci_ptr != nil && ci_ptr.oom { break }
			fcode, foerr := check_config_filter_file(o, o.project_config, hit, &sc_cache, stderr_w, alloc, ci_ptr)
			if foerr { has_open_err = true; continue }
			if ci_ptr != nil {
				_ = ci_report_add_target(ci_ptr, hit.path, "<filter>")
				if ci_ptr.oom { break }
			}
			worst = max(worst, fcode)
			if osink.failed { return report_stdout_error(stderr_w, osink.io_err) }
		}
	}

	if qw.write_failed || has_open_err { return EXIT_USAGE }
	if use_baseline || update_baseline {
		return baseline_finish_check(o, &ci_rep, &bl, bl_existed, false, false, unrecorded_worst, &osink, stderr_w, alloc)
	}
	if use_ci {
		if ecode := ci_report_finish_emit(&ci_rep, o.report, &osink, stderr_w, alloc); ecode != EXIT_OK { return ecode }
	}
	if !out_stream_flush(&osink) { return report_stdout_error(stderr_w, osink.io_err) }
	if !use_ci { print_bad_records_skipped(nil, stderr_w, u64(total_bad)) }
	return worst
}
