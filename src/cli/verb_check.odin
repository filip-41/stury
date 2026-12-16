package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "stury:engine"
import "stury:host"
import "stury:lib/core/tape"
import "stury:lib/schema/schema"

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

@(private = "file")
report_empty_json_check :: proc(o: ^Options, ci_rep: ^CI_Report, bl_filter: ^Baseline_Filter, disp: string, stderr_w: io.Writer, alloc: runtime.Allocator) -> int {
	if ci_rep != nil {
		_ = ci_record_empty_json(ci_rep, disp)
	} else if bl_filter != nil {
		norm, nerr := ci_normalize_path(disp, alloc, bl_filter.base_dir)
		if nerr != nil {
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			return EXIT_RUNTIME
		}
		defer delete(norm, alloc)
		fp_buf: [64]u8
		fp := ci_compute_fingerprint({code = "parse.empty_input", file = norm, detail_key = "empty_input", message = "empty input"}, &fp_buf)
		if baseline_filter_take(bl_filter, fp) { return EXIT_OK }
		fmt.wprintf(stderr_w, "stury: parse error (%s): empty input\n", disp)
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
	bl_filter: ^Baseline_Filter,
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
	if bl_filter != nil {
		rc_err := bl_filter_tape_error(bl_filter, stderr_w, disp, err, rec, sp, o.skip_bad, place_src, place_off, alloc, no_snippet = no_snip, line_offset = line_offset, col_offset = col_offset)
		st.worst = max(st.worst, rc_err)
	} else {
		prev_f := len(ci_rep.findings) if ci_rep != nil else 0
		if !report_tape_error(ci_rep, stderr_w, disp, err, rec, sp, o.skip_bad, place_src, place_off, file_lidx, cap_errs, &st.errs_shown, no_snippet = no_snip, line_offset = line_offset, col_offset = col_offset) {
			return true
		}
		note_check_unrecorded(ci_rep, cap_ci_errs, prev_f, EXIT_RUNTIME, unrecorded_worst)
		st.worst = max(st.worst, EXIT_RUNTIME)
	}
	if o.skip_bad && bad_cnt != nil { bad_cnt^ += 1 }
	if qw.active {
		qtext := quar_text if quar_text != nil else rec
		_ = quarantine_write_bad(qw, st.rec_no, disp, err, qtext, sp, alloc, place_src, place_off, line_offset = line_offset, col_offset = col_offset, lidx = file_lidx)
	}
	return false
}

@(private = "file")
check_rec_batch :: proc(
	st: ^Check_Rec_State,
	o: ^Options,
	sc: ^schema.Compiled,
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
	include_file: bool,
	cap_errs, cap_ci_errs: int,
	ci_rep: ^CI_Report,
	bl_filter: ^Baseline_Filter,
	unrecorded_worst: ^int,
	file_lidx: ^tape.Line_Index,
	line_offset: i64 = 0,
	allow_bom := true,
) -> (ret_code: int, stop: bool) {
	no_snip := len(o.redact_paths) > 0
	rec_err_w := io.Writer{} if (ci_rep != nil || bl_filter != nil || no_snip) else stderr_w
	it, ok := rec_loop_open(src, sp, eff_fr, ro, o.skip_bad, disp, rec_err_w, alloc, no_snippet = no_snip, line_offset = line_offset, allow_bom = allow_bom)
	if !ok {
		if bl_filter != nil {
			return bl_filter_tape_error(bl_filter, stderr_w, disp, it.open_err, src, sp, alloc = alloc, no_snippet = no_snip, line_offset = line_offset), true
		}
		_ = report_tape_error(ci_rep, stderr_w if (ci_rep == nil && no_snip) else io.Writer{}, disp, it.open_err, src, sp, false, nil, 0, file_lidx, no_snippet = no_snip, line_offset = line_offset)
		return EXIT_RUNTIME, true
	}
	defer rec_loop_close(&it)
	for rec, rinfo, err in rec_loop_next(&it) {
		if ci_rep != nil && ci_rep.oom { return EXIT_RUNTIME, true }
		st.had_records = true
		st.rec_no += 1
		if err != nil {
			if check_record_err(st, o, disp, err, src, sp, qw, osink, stderr_w, bad_cnt, alloc, cap_errs, cap_ci_errs, ci_rep, bl_filter, unrecorded_worst, file_lidx, place_src = src, line_offset = line_offset, quar_text = rec) {
				return EXIT_RUNTIME, true
			}
			continue
		}
		if sc != nil {
			prev_f := len(ci_rep.findings) if ci_rep != nil else 0
			rc := check_bytes_schema(o, sc, disp, rec, sp, st.rec_no, qw, osink, stderr_w, alloc, src, rinfo.lo, &st.errs_shown, &st.max_errs_noted, include_file, ci_rep, file_lidx, bl_filter, line_offset = line_offset)
			if rc == EXIT_USAGE { return EXIT_USAGE, true }
			if ci_rep != nil && ci_rep.oom { return EXIT_RUNTIME, true }
			note_check_unrecorded(ci_rep, cap_ci_errs, prev_f, rc, unrecorded_worst)
			if rc == EXIT_OK && qw.active {
				if !check_pass_through_record(osink, rec, e, eff_fr) { return EXIT_USAGE, true }
				if qw.path == "/dev/stdout" { _ = out_stream_flush(osink) }
			} else if rc == EXIT_RUNTIME && o.skip_bad && bad_cnt != nil {
				bad_cnt^ += 1
			}
			st.worst = max(st.worst, rc)
		} else if o.dups == .Refuse && !e.tabular {
			if doc, berr := engine.build(rec, sp, ro, alloc); berr != nil {
				if check_record_err(st, o, disp, berr, rec, sp, qw, osink, stderr_w, bad_cnt, alloc, cap_errs, cap_ci_errs, ci_rep, bl_filter, unrecorded_worst, file_lidx, src, rinfo.lo, line_offset = line_offset) {
					return EXIT_RUNTIME, true
				}
			} else {
				tape.destroy_document(&doc)
			}
		}
	}
	if it.tail_err != nil {
		if bl_filter != nil {
			st.worst = max(st.worst, bl_filter_tape_error(bl_filter, stderr_w, disp, it.tail_err, src, sp, alloc = alloc, no_snippet = no_snip, line_offset = line_offset))
		} else {
			prev_f := len(ci_rep.findings) if ci_rep != nil else 0
			if !report_tape_error(ci_rep, stderr_w if (ci_rep == nil && no_snip) else io.Writer{}, disp, it.tail_err, src, sp, false, nil, 0, file_lidx, cap_errs, &st.errs_shown, no_snippet = no_snip, line_offset = line_offset) {
				return EXIT_RUNTIME, true
			}
			note_check_unrecorded(ci_rep, cap_ci_errs, prev_f, EXIT_RUNTIME, unrecorded_worst)
			st.worst = max(st.worst, EXIT_RUNTIME)
		}
		return st.worst, true
	}
	return st.worst, false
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
	bl_filter: ^Baseline_Filter,
	unrecorded_worst: ^int,
) -> (code: int, open_err: bool) {
	disp := "<stdin>"
	read_suppressed := false
	bs, bok, data_err := open_stdin_byte_stream_ci(ci_rep, bl_filter, o, sp, is_pipe, osink, stderr_w, alloc, &read_suppressed)
	if !bok {
		if read_suppressed { return EXIT_OK, false }
		return EXIT_RUNTIME if data_err else EXIT_OK, !data_err
	}
	defer byte_stream_close(&bs)

	include_file := !single_file || o.walked || (o.each && !o.no_filename)
	unbounded_ci := o.baseline_file != "" || o.update_baseline_file != ""
	cap_errs := o.max_errors if !unbounded_ci else 0
	cap_ci_errs := cap_errs if ci_rep != nil else 0
	can_parallel := bl_filter == nil && .Parallel_Check_Lines in e.caps && !o.unbuffered && !qw.active && !o.skip_bad && cap_errs == 0
	cur_runner := runner
	ro := read_opts_of(o, sp, cur_runner, xml_transcoded = bs.transcoded)
	is_json_pipe := fr == .Single
	if is_json_pipe && !file_spec_is_explicit(o, "-", alloc) {
		_, _, was_probed, perr := byte_stream_probe_format(&bs, alloc)
		if perr != nil {
			_ = out_stream_flush(osink)
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: error: reading stdin: %s\n", format_os_error(perr))
			}
			return EXIT_OK, true
		}
		if was_probed {
			drained, dok, ddata := byte_stream_take_drained(&bs, disp, o.budget.memory, stderr_w, alloc)
			if !dok {
				return EXIT_RUNTIME if ddata else EXIT_OK, !ddata
			}
			defer delete(drained, alloc)
			return check_one_file(o, sc, "-", drained, qw, osink, stderr_w, runner, lazy_pool, has_lazy_pool, bad_cnt, alloc, single_file, false, ci_rep, bl_filter, unrecorded_worst)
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
			if bs.budget_exceeded { return report_stream_budget_ci(ci_rep, bl_filter, stderr_w, alloc), false }
			if bs.err != nil {
				_ = out_stream_flush(osink)
				if stderr_w.procedure != nil {
					fmt.wprintf(stderr_w, "stury: error: reading stdin: %s\n", format_os_error(bs.err))
				}
				return EXIT_OK, true
			}
			if !has { break }
			if fr == .Seq && !o.skip_bad && !seq_check_leading_rs_chunk(batch, &seen_seq_rs) {
				_ = out_stream_flush(osink)
				return report_seq_missing_rs(stderr_w, disp), false
			}

			if fr == .Lines && can_parallel && len(batch) >= CHECK_PARALLEL_MIN_BYTES && (cur_runner != nil || o.threads != 1) {
				if cur_runner == nil {
					cur_runner = ensure_lazy_pool(nil, lazy_pool, has_lazy_pool, o, 0)
					ro.runner = cur_runner
				}
				if cur_runner != nil && cur_runner.threads > 0 {
					prev_f := len(ci_rep.findings) if ci_rep != nil else 0
					batch_had_recs := false
					batch_stopped_fatal := false
					if pcode, handled := check_lines_parallel(o, sc, disp, batch, sp, ro, osink, stderr_w, cur_runner, alloc, include_file, false, ci_rep, is_mapped = false, line_offset = line_base - 1, byte_offset = byte_base, allow_bom = false, had_records_out = &batch_had_recs, stopped_fatal_out = &batch_stopped_fatal); handled {
						if batch_had_recs { st.had_records = true }
						note_check_unrecorded(ci_rep, cap_ci_errs, prev_f, pcode, unrecorded_worst)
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
			rc, stop := check_rec_batch(&st, o, sc, disp, batch, sp, e, fr, ro, qw, osink, stderr_w, bad_cnt, alloc, include_file, cap_errs, cap_ci_errs, ci_rep, bl_filter, unrecorded_worst, &batch_lidx, line_offset = line_base - 1, allow_bom = false)
			tape.destroy_line_index(&batch_lidx)
			if stop { return rc, false }
			line_base += count_newlines(batch)
			byte_base += u64(len(batch))
			byte_stream_consume(&bs, len(batch))
		}
	} else {
		for {
			has, start_line, start_col, rerr := byte_stream_next_json_value(&bs, &span_buf, &lines_before, &col_before)
			if bs.budget_exceeded { return report_stream_budget_ci(ci_rep, bl_filter, stderr_w, alloc), false }
			if rerr != nil {
				_ = out_stream_flush(osink)
				if stderr_w.procedure != nil {
					fmt.wprintf(stderr_w, "stury: error: reading stdin: %s\n", format_os_error(rerr))
				}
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
			} else if sc != nil {
				prev_f := len(ci_rep.findings) if ci_rep != nil else 0
				rc := check_bytes_schema(o, sc, disp, span, sp, st.rec_no, qw, osink, stderr_w, alloc, nil, 0, &st.errs_shown, &st.max_errs_noted, include_file, ci_rep, nil, bl_filter, line_offset = start_line, col_offset = start_col)
				if rc == EXIT_USAGE { return EXIT_USAGE, false }
				if ci_rep != nil && ci_rep.oom { return EXIT_RUNTIME, false }
				note_check_unrecorded(ci_rep, cap_ci_errs, prev_f, rc, unrecorded_worst)
				if rc == EXIT_OK && qw.active {
					if !check_pass_through_record(osink, span, e, fr) { return EXIT_USAGE, false }
					if qw.path == "/dev/stdout" { _ = out_stream_flush(osink) }
				} else if rc == EXIT_RUNTIME && o.skip_bad && bad_cnt != nil {
					bad_cnt^ += 1
				}
				st.worst = max(st.worst, rc)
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
				if check_record_err(&st, o, disp, err, span, sp, qw, osink, stderr_w, bad_cnt, alloc, cap_errs, cap_ci_errs, ci_rep, bl_filter, unrecorded_worst, nil, line_offset = start_line, col_offset = start_col) {
					return EXIT_RUNTIME, false
				}
				if !o.skip_bad { return st.worst, false }
			}
		}
	}

	if !st.had_records && st.worst == EXIT_OK {
		if fr == .Single {
			return report_empty_json_check(o, ci_rep, bl_filter, disp, stderr_w, alloc), false
		}
		if sc != nil && o.report == .Basic && ci_rep == nil {
			if !write_basic_report_line(osink, sc, nil, {file = disp if include_file else ""}, alloc) { return EXIT_USAGE, false }
		}
	}
	return st.worst, false
}

@(private)
check_one_file :: proc(
	o: ^Options,
	sc: ^schema.Compiled,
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
	bl_filter: ^Baseline_Filter = nil,
	unrecorded_worst: ^int = nil,
) -> (code: int, open_err: bool) {
	if walk_report_unlisted(o, p, stderr_w) { return EXIT_OK, true }
	explicit_spec := file_spec_is_explicit(o, p, alloc)
	sp, fr := detect_file_spec(o, p, alloc)
	e, _ := engine.entry_of_spec(sp)
	if p == "-" && stdin_override == nil && e.id == .Json && !o.canonical_jcs && !(o.schema_table != "" && o.schema_file == "") {
		is_pipe := !stdin_is_regular(alloc)
		if fr == .Lines || fr == .Seq || (fr == .Single && is_pipe) {
			return check_stream_stdin(o, sc, sp, e, fr, is_pipe, qw, osink, stderr_w, runner, lazy_pool, has_lazy_pool, bad_cnt, alloc, single_file, ci_rep, bl_filter, unrecorded_worst)
		}
	}
	disp := "<stdin>" if p == "-" else p
	read_suppressed := false
	v, rok := read_input_view_ci(ci_rep, p, stdin_override, stderr_w, alloc, max_memory = o.budget.memory, is_binary = entry_skips_magic_decomp(e), bl_filter = bl_filter, suppressed = &read_suppressed, opts = o, spec_hint = sp if explicit_spec else nil)
	if !rok {
		if read_suppressed { return EXIT_OK, false }
		return EXIT_RUNTIME if v.data_err else EXIT_OK, !v.data_err
	}
	defer if !skip_release { input_view_release(&v) }
	src := v.data
	if !explicit_spec {
		sp, fr, _ = resolve_input_spec(o, p, src, alloc)
		e, _ = engine.entry_of_spec(sp)
	}
	eff_o := o^
	if o.schema_table != "" && o.schema_file == "" && sc == nil {
		if e.family == .Sheet {
			if eff_o.sheet_in.sheet != "" && eff_o.sheet_in.selector != .Table {
				fmt.wprintln(stderr_w, "stury: --table cannot be combined with --sheet, --range, or --defined-name")
				return EXIT_USAGE, false
			}
			if eff_o.sheet_in.all_sheets {
				fmt.wprintln(stderr_w, "stury: --table and --all-sheets are mutually exclusive")
				return EXIT_USAGE, false
			}
			eff_o.sheet_in.sheet = o.schema_table
			eff_o.sheet_in.selector = .Table
			eff_o.schema_table = ""
		} else {
			fmt.wprintln(stderr_w, "stury: --table requires --schema <file> with a SQL DDL schema")
			return EXIT_USAGE, false
		}
	}

	include_file := !single_file || o.walked || (o.each && !o.no_filename)
	unbounded_ci := o.baseline_file != "" || o.update_baseline_file != ""
	cap_errs := o.max_errors if !unbounded_ci else 0
	cap_ci_errs := cap_errs if ci_rep != nil else 0
	can_parallel := bl_filter == nil && .Parallel_Check_Lines in e.caps && !o.unbuffered && !qw.active && !o.skip_bad && cap_errs == 0
	cur_runner := runner
	if cur_runner == nil && o.threads != 1 && fr == .Lines && len(src) >= CHECK_PARALLEL_MIN_BYTES && can_parallel {
		cur_runner = ensure_lazy_pool(nil, lazy_pool, has_lazy_pool, o, i64(len(src)) if single_file else 0)
	}
	ro := read_opts_of(&eff_o, sp, cur_runner, xml_transcoded = v.transcoded)

	file_lidx := tape.Line_Index{allocator = alloc}
	defer tape.destroy_line_index(&file_lidx)

	if !o.canonical_jcs && e.family == .Json && fr == .Single && is_empty_after_bom(src) {
		return report_empty_json_check(o, ci_rep, bl_filter, disp, stderr_w, alloc), false
	}
	eff_fr := promote_single_framing(e, fr)
	if !o.canonical_jcs && fr == .Single && eff_fr == .Concatenated && .Concat_Try_Single in e.caps && !o.slurp && !o.skip_bad {
		if verr := engine.validate(src, sp, ro, alloc); verr == nil || !is_bad_char_fault(verr) {
			eff_fr = .Single
		}
	}
	if !o.canonical_jcs && e.tabular && !(o.skip_bad && sc == nil) {
		eff_fr = .Single
	}
	// Plain validate only: schema, skip-bad, quarantine and dups-refuse need per-record documents, so they keep the records route (complex keys refused there). Trade-off: multi-doc YAML is validated whole-stream (first fault only, no per-record continuation).
	if e.family == .Yaml && fr == .Single && sc == nil && !o.skip_bad && !qw.active && o.dups != .Refuse {
		eff_fr = .Single
	}
	if !o.canonical_jcs && (eff_fr == .Lines || eff_fr == .Seq || eff_fr == .Concatenated) {
		if eff_fr == .Seq && !o.skip_bad && !seq_has_valid_leading_rs(src) {
			_ = out_stream_flush(osink)
			return report_seq_missing_rs(stderr_w, disp), false
		}
		if o.slurp && sc != nil {
			no_snip := len(o.redact_paths) > 0
			rec_err_w := io.Writer{} if (ci_rep != nil || bl_filter != nil || no_snip) else stderr_w
			it, ok := rec_loop_open(src, sp, eff_fr, ro, o.skip_bad, disp, rec_err_w, alloc, no_snippet = no_snip)
			if !ok {
				if bl_filter != nil {
					return bl_filter_tape_error(bl_filter, stderr_w, disp, it.open_err, src, sp, alloc = alloc, no_snippet = no_snip), false
				}
				_ = report_tape_error(ci_rep, stderr_w if (ci_rep == nil && no_snip) else io.Writer{}, disp, it.open_err, src, sp, false, nil, 0, &file_lidx, no_snippet = no_snip)
				return EXIT_RUNTIME, false
			}
			defer rec_loop_close(&it)
			tt: engine.Write_Token_Tape
			if terr := engine.token_tape_start(&tt, true, int(o.budget.depth), alloc); terr != nil {
				return EXIT_RUNTIME, false
			}
			defer engine.token_tape_drop(&tt)
			st: Check_Rec_State
			for rec, rinfo, err in rec_loop_next(&it) {
				st.had_records = true
				st.rec_no += 1
				if err != nil {
					if check_record_err(&st, o, disp, err, src, sp, qw, osink, stderr_w, bad_cnt, alloc, cap_errs, cap_ci_errs, ci_rep, bl_filter, unrecorded_worst, &file_lidx, place_src = src, quar_text = rec) {
						return EXIT_RUNTIME, false
					}
					continue
				}
				d, berr := engine.build(rec, sp, ro, alloc)
				if berr != nil {
					if check_record_err(&st, o, disp, berr, rec, sp, qw, osink, stderr_w, bad_cnt, alloc, cap_errs, cap_ci_errs, ci_rep, bl_filter, unrecorded_worst, &file_lidx, src, rinfo.lo) {
						return EXIT_RUNTIME, false
					}
					continue
				}
				terr := engine.tokens_of(&d, tape.ROOT, &tt, engine.token_tape_take, alloc)
				tape.destroy_document(&d)
				if terr != nil { return EXIT_RUNTIME, false }
			}
			if it.tail_err != nil {
				if bl_filter != nil {
					return bl_filter_tape_error(bl_filter, stderr_w, disp, it.tail_err, src, sp, alloc = alloc, no_snippet = no_snip), false
				}
				_ = report_tape_error(ci_rep, stderr_w if (ci_rep == nil && no_snip) else io.Writer{}, disp, it.tail_err, src, sp, false, nil, 0, &file_lidx, no_snippet = no_snip)
				return EXIT_RUNTIME, false
			}
			if !st.had_records && eff_fr == .Concatenated && fr == .Single && .Concat_Try_Single in e.caps {
				eof_err := tape.Fault{at = u64(len(src)), kind = .Truncated}
				if bl_filter != nil {
					return bl_filter_tape_error(bl_filter, stderr_w, disp, eof_err, src, sp, alloc = alloc, no_snippet = no_snip), false
				}
				_ = report_tape_error(ci_rep, stderr_w, disp, eof_err, src, sp, false, nil, 0, &file_lidx, no_snippet = no_snip)
				return EXIT_RUNTIME, false
			}
			if !engine.token_tape_done(&tt) { return EXIT_RUNTIME, false }
			tdoc, tderr := engine.token_tape_document(&tt)
			if tderr != nil { return EXIT_RUNTIME, false }
			prev_f := len(ci_rep.findings) if ci_rep != nil else 0
			rc := check_bytes_schema(o, sc, disp, src, sp, 1, qw, osink, stderr_w, alloc, place_src = nil, include_file = include_file, ci_rep = ci_rep, lidx = &file_lidx, bl_filter = bl_filter, pre_doc = &tdoc)
			note_check_unrecorded(ci_rep, cap_ci_errs, prev_f, rc, unrecorded_worst)
			return max(st.worst, rc), false
		}
		if eff_fr == .Lines && can_parallel && cur_runner != nil && cur_runner.threads > 0 {
			prev_f := len(ci_rep.findings) if ci_rep != nil else 0
			if pcode, handled := check_lines_parallel(o, sc, disp, src, sp, ro, osink, stderr_w, cur_runner, alloc, include_file, skip_release, ci_rep, is_mapped = v.backing == .Mapped); handled {
				note_check_unrecorded(ci_rep, cap_ci_errs, prev_f, pcode, unrecorded_worst)
				return pcode, false
			}
		}
		st: Check_Rec_State
		rc, stop := check_rec_batch(&st, o, sc, disp, src, sp, e, eff_fr, ro, qw, osink, stderr_w, bad_cnt, alloc, include_file, cap_errs, cap_ci_errs, ci_rep, bl_filter, unrecorded_worst, &file_lidx)
		if stop { return rc, false }
		if !st.had_records && eff_fr == .Concatenated && fr == .Single && .Concat_Try_Single in e.caps {
			no_snip := len(o.redact_paths) > 0
			eof_err := tape.Fault{at = u64(len(src)), kind = .Truncated}
			if bl_filter != nil {
				return bl_filter_tape_error(bl_filter, stderr_w, disp, eof_err, src, sp, alloc = alloc, no_snippet = no_snip), false
			}
			_ = report_tape_error(ci_rep, stderr_w, disp, eof_err, src, sp, false, nil, 0, &file_lidx, no_snippet = no_snip)
			return EXIT_RUNTIME, false
		}
		if st.rec_no == 0 && sc != nil && o.report == .Basic && ci_rep == nil && st.worst == EXIT_OK {
			if !write_basic_report_line(osink, sc, nil, {file = disp if include_file else ""}, alloc) { return EXIT_USAGE, false }
		}
		return st.worst, false
	}
	if sc != nil {
		if o.records {
			doc, berr := engine.build(src, sp, ro, alloc)
			if berr != nil {
				no_snip := len(o.redact_paths) > 0
				if bl_filter != nil {
					return bl_filter_tape_error(bl_filter, stderr_w, disp, berr, src, sp, alloc = alloc, no_snippet = no_snip), false
				}
				_ = report_tape_error(ci_rep, stderr_w, disp, berr, src, sp, false, nil, 0, &file_lidx, no_snippet = no_snip)
				return EXIT_RUNTIME, false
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
					rc := check_bytes_schema(o, sc, disp, src, sp, rec_no, qw, osink, stderr_w, alloc, place_src = src, errs_shown = &errs_shown, max_errs_noted = &max_errs_noted, include_file = include_file, ci_rep = ci_rep, lidx = &file_lidx, bl_filter = bl_filter, xml_transcoded = v.transcoded, pre_doc = &doc, pre_node = cur)
					note_check_unrecorded(ci_rep, cap_ci_errs, prev_f, rc, unrecorded_worst)
					if rc == EXIT_USAGE { return EXIT_USAGE, false }
					if ci_rep != nil && ci_rep.oom { return EXIT_RUNTIME, false }
					worst = max(worst, rc)
					cur = tape.node_after(&doc, cur)
				}
				if rec_no == 0 && o.report == .Basic && ci_rep == nil {
					if !write_basic_report_line(osink, sc, nil, {file = disp if include_file else ""}, alloc) { return EXIT_USAGE, false }
				}
				return worst, false
			}
		}
		prev_f := len(ci_rep.findings) if ci_rep != nil else 0
		rc := check_bytes_schema(o, sc, disp, src, sp, 1, qw, osink, stderr_w, alloc, include_file = include_file, ci_rep = ci_rep, lidx = &file_lidx, bl_filter = bl_filter, xml_transcoded = v.transcoded)
		note_check_unrecorded(ci_rep, cap_ci_errs, prev_f, rc, unrecorded_worst)
		return rc, false
	}
	err: tape.Error
	err_sp := sp
	if o.canonical_jcs {
		err_sp = engine.spec_of_id(.Json)
		err = engine.validate_jcs(src, ro, alloc)
	} else if o.dups != .Default && (e.format == nil || !tape.validate_dups(e.format, ro)) {
		doc, berr := engine.build(src, sp, ro, alloc)
		err = berr
		tape.destroy_document(&doc)
	} else {
		err = engine.validate(src, sp, ro, alloc)
	}
	if err != nil {
		no_snip := len(o.redact_paths) > 0
		if bl_filter != nil {
			return bl_filter_tape_error(bl_filter, stderr_w, disp, err, src, err_sp, alloc = alloc, no_snippet = no_snip), false
		}
		_ = report_tape_error(ci_rep, stderr_w, disp, err, src, err_sp, false, nil, 0, &file_lidx, no_snippet = no_snip)
		return EXIT_RUNTIME, false
	}
	return EXIT_OK, false
}

@(private)
run_check :: proc(o: ^Options, stdin_override: Maybe([]u8), stdout_w, stderr_w: io.Writer, runner: ^tape.Runner, alloc: runtime.Allocator, rctx: ^Run_Ctx = nil) -> int {
	if o.check_filter != nil {
		return run_check_filter(o, stdin_override, stdout_w, stderr_w, alloc, rctx)
	}
	fast_exit := rctx_fast_exit(rctx)
	paths := input_paths_or_stdin(o, allow_empty = len(o.filter_files) > 0)

	par_guard: Locked_Allocator
	lalloc := locked_allocator_of(&par_guard, alloc)
	defer if !fast_exit { locked_allocator_destroy(&par_guard) }

	sc_cache: Schema_Cache
	schema_cache_init(&sc_cache, lalloc)
	defer if !fast_exit { schema_cache_destroy(&sc_cache) }
	if !preflight_schema_cache(&sc_cache, o, paths, stdin_override, stderr_w, alloc) {
		return EXIT_USAGE
	}

	bl, bl_base_dir, bl_existed, bl_mode, bl_ok := baseline_load_opts(o, stderr_w, alloc)
	if !bl_ok { return EXIT_USAGE }
	defer if bl_mode && !fast_exit { baseline_destroy(&bl) }
	defer if bl_base_dir != "" && !fast_exit { delete(bl_base_dir, alloc) }

	report_base_dir := bl_base_dir
	report_base_owned := false
	if !bl_mode {
		rbd, rbd_ok := resolve_report_base_dir(o, "", stderr_w, alloc)
		if !rbd_ok { return EXIT_USAGE }
		report_base_dir = rbd
		report_base_owned = rbd != ""
	}
	defer if report_base_owned && !fast_exit { delete(report_base_dir, alloc) }

	use_baseline := o.baseline_file != ""
	update_baseline := o.update_baseline_file != ""
	basic_bl := use_baseline && o.report == .Basic

	bf: Baseline_Filter
	if basic_bl {
		if !baseline_filter_init(&bf, &bl, report_base_dir, alloc) {
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			return EXIT_RUNTIME
		}
	}
	defer if basic_bl && !fast_exit { baseline_filter_destroy(&bf) }
	bf_ptr := &bf if basic_bl else nil

	qw: Quarantine_Writer
	if o.quarantine != "" && !quarantine_open(&qw, o.quarantine, stderr_w, alloc, len(o.redact_paths) > 0) {
		return EXIT_USAGE
	}
	defer quarantine_close(&qw, stderr_w)

	lazy_pool: host.Pool
	has_lazy_pool := false
	defer if has_lazy_pool && !fast_exit { host.pool_destroy(&lazy_pool) }

	vb: Verb_Budget
	balloc := verb_budget_init(&vb, alloc, o.budget.memory)
	defer verb_budget_destroy(&vb, fast_exit)

	use_ci := is_ci_report(o.report)
	collect_ci := use_ci || (use_baseline && !basic_bl) || update_baseline
	ci_rep: CI_Report
	if collect_ci {
		ci_report_init(&ci_rep, balloc, "stury check", report_base_dir)
		ci_rep.keep_snippets = use_baseline && o.report == .Lines
	}
	defer if collect_ci && !fast_exit { ci_report_destroy(&ci_rep) }
	ci_ptr := &ci_rep if collect_ci else nil

	if o.explain_config {
		explain_print_config_header(stderr_w, o.project_config)
	}

	osink: Out_Stream
	out_stream_init_stdout(&osink, stdout_w, o, rctx)
	has_open_err, worst, unrecorded_worst := false, EXIT_OK, EXIT_OK
	total_bad := i64(0)
	has_rules := has_project_rules(o)

	can_par_files := runner != nil && runner.threads > 0 && len(paths) >= 2 &&
		!o.unbuffered && !o.explain_config && !qw.active && !basic_bl &&
		o.budget.memory == 0 && o.budget.steps == 0 && !paths_contain_stdin(paths)
	handled_par := false
	if can_par_files {
		pcode, popen, pworst, punrec, pbad, handled, fatal_ret := check_files_parallel(
			o, &sc_cache, paths, stdin_override, &osink, stderr_w, runner, alloc, lalloc,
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
		sc, sc_ok := check_prepare_file_schema(&fpc, o, p, &sc_cache, nil, false, true, stdin_override, stderr_w, alloc)
		if !sc_ok { return EXIT_USAGE }

		is_last := fast_exit && pidx == len(paths) - 1 && len(o.filter_files) == 0
		code, oerr := check_one_file(&fpc.opts, sc, p, stdin_override, &qw, &osink, stderr_w, runner, &lazy_pool, &has_lazy_pool, &total_bad, alloc, len(paths) == 1 && len(o.filter_files) == 0, is_last, ci_ptr, bf_ptr, &unrecorded_worst)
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

	if o.project_config != nil && o.project_config.loaded && len(o.filter_files) > 0 {
		for hit in o.filter_files {
			if ci_ptr != nil && ci_ptr.oom { break }
			fcode, foerr := check_config_filter_file(o, o.project_config, hit, &sc_cache, &osink, stderr_w, alloc, ci_ptr, bf_ptr)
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
	if basic_bl {
		if !out_stream_flush(&osink) { return report_stdout_error(stderr_w, osink.io_err) }
		return worst
	}
	if use_baseline || update_baseline {
		return baseline_finish_check(o, &ci_rep, &bl, bl_existed, false, false, unrecorded_worst, &osink, stderr_w, alloc)
	}
	if use_ci {
		if ecode, eok := ci_report_finish_emit(&ci_rep, o.report, &osink, stderr_w, alloc); !eok { return ecode }
	}
	if !out_stream_flush(&osink) { return report_stdout_error(stderr_w, osink.io_err) }
	if !use_ci && total_bad > 0 && stderr_w.procedure != nil {
		fmt.wprintf(stderr_w, "stury: %d bad record%s skipped\n", total_bad, "" if total_bad == 1 else "s")
	}
	return worst
}
