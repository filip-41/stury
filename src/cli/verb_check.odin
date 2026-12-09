package cli

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:io"
import "stury:engine"
import "stury:host"
import "stury:lib/core/tape"
import "stury:lib/schema/schema"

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
	sp, fr := detect_file_spec(o, p, alloc)
	e, _ := engine.entry_of_spec(sp)
	disp := "<stdin>" if p == "-" else p
	read_suppressed := false
	v, rok := read_input_view_ci(ci_rep, p, stdin_override, stderr_w, alloc, max_memory = o.budget.memory, is_binary = entry_skips_magic_decomp(e), bl_filter = bl_filter, suppressed = &read_suppressed, opts = o, spec_hint = sp)
	if !rok {
		if read_suppressed { return EXIT_OK, false }
		return EXIT_RUNTIME if v.data_err else EXIT_OK, !v.data_err
	}
	defer if !skip_release { input_view_release(&v) }
	src := v.data

	include_file := !single_file || o.walked || (o.each && !o.no_filename)
	unbounded_ci := o.baseline_file != "" || o.update_baseline_file != ""
	cap_errs := o.max_errors if !unbounded_ci else 0
	cap_ci_errs := cap_errs if ci_rep != nil else 0
	can_parallel := bl_filter == nil && .Parallel_Check_Lines in e.caps && !o.unbuffered && !qw.active && !o.skip_bad && cap_errs == 0
	cur_runner := runner
	if cur_runner == nil && o.threads != 1 && fr == .Lines && len(src) >= CHECK_PARALLEL_MIN_BYTES && can_parallel {
		cur_runner = ensure_lazy_pool(nil, lazy_pool, has_lazy_pool, o, i64(len(src)) if single_file else 0)
	}
	ro := read_opts_of(o, sp, cur_runner)

	file_lidx := tape.Line_Index{allocator = alloc}
	defer tape.destroy_line_index(&file_lidx)

	if e.family == .Json && (fr == .Single || (fr == .Lines && sc == nil && !o.skip_bad)) && len(bytes.trim_space(src)) == 0 {
		if ci_rep != nil {
			_ = ci_record_empty_json(ci_rep, disp)
		} else if bl_filter != nil {
			norm, nerr := ci_normalize_path(disp, alloc, bl_filter.base_dir)
			if nerr != nil {
				fmt.wprintln(stderr_w, "stury: error: out of memory")
				return EXIT_RUNTIME, false
			}
			defer delete(norm, alloc)
			fp_buf: [64]u8
			fp := ci_compute_fingerprint({code = "parse.empty_input", file = norm, detail_key = "empty_input", message = "empty input"}, &fp_buf)
			if baseline_filter_take(bl_filter, fp) { return EXIT_OK, false }
			fmt.wprintf(stderr_w, "stury: parse error (%s): empty input\n", disp)
		} else {
			if disp == "<stdin>" && o.project_config != nil && o.project_config.loaded {
				fmt.wprintf(stderr_w, "stury: parse error (%s): empty input (hint: pass '.' to check project files when stdin is not a terminal)\n", disp)
			} else {
				fmt.wprintf(stderr_w, "stury: parse error (%s): empty input\n", disp)
			}
		}
		return EXIT_RUNTIME, false
	}
	eff_fr := promote_single_framing(e, fr)
	if e.tabular && !(o.skip_bad && sc == nil) {
		eff_fr = .Single
	}
	note_unrecorded :: proc(ci_rep: ^CI_Report, cap_ci_errs: int, prev_f: int, rc: int, unrecorded_worst: ^int) {
		if unrecorded_worst != nil && ci_rep != nil && !ci_rep.oom && cap_ci_errs == 0 && rc != EXIT_OK && len(ci_rep.findings) == prev_f {
			unrecorded_worst^ = max(unrecorded_worst^, rc)
		}
	}
	if eff_fr == .Lines || eff_fr == .Seq || eff_fr == .Concatenated {
		if eff_fr == .Lines && can_parallel && cur_runner != nil && cur_runner.threads > 0 {
			prev_f := len(ci_rep.findings) if ci_rep != nil else 0
			if pcode, handled := check_lines_parallel(o, sc, disp, src, sp, ro, osink, stderr_w, cur_runner, alloc, include_file, skip_release, ci_rep, is_mapped = v.backing == .Mapped); handled {
				note_unrecorded(ci_rep, cap_ci_errs, prev_f, pcode, unrecorded_worst)
				return pcode, false
			}
		}
		no_snip := len(o.redact_paths) > 0
		rec_err_w := io.Writer{} if (ci_rep != nil || bl_filter != nil || no_snip) else stderr_w
		it, ok := rec_loop_open(src, sp, eff_fr, ro, o.skip_bad, disp, rec_err_w, alloc)
		if !ok {
			if bl_filter != nil {
				return bl_filter_tape_error(bl_filter, stderr_w, disp, it.open_err, src, sp, alloc = alloc, no_snippet = no_snip), false
			}
			_ = report_tape_error(ci_rep, stderr_w if (ci_rep == nil && no_snip) else io.Writer{}, disp, it.open_err, src, sp, false, nil, 0, &file_lidx, no_snippet = no_snip)
			return EXIT_RUNTIME, false
		}
		defer rec_loop_close(&it)
		worst := EXIT_OK
		rec_no := i64(0)
		errs_shown := 0
		max_errs_noted := false
		for rec, rinfo, err in rec_loop_next(&it) {
			if ci_rep != nil && ci_rep.oom { return EXIT_RUNTIME, false }
			rec_no += 1
			if err != nil {
				_ = out_stream_flush(osink)
				if bl_filter != nil {
					rc_err := bl_filter_tape_error(bl_filter, stderr_w, disp, err, src, sp, o.skip_bad, alloc = alloc, no_snippet = no_snip)
					worst = max(worst, rc_err)
				} else {
					prev_f := len(ci_rep.findings) if ci_rep != nil else 0
					if !report_tape_error(ci_rep, stderr_w, disp, err, src, sp, o.skip_bad, nil, 0, &file_lidx, cap_errs, &errs_shown, no_snippet = no_snip) {
						return EXIT_RUNTIME, false
					}
					note_unrecorded(ci_rep, cap_ci_errs, prev_f, EXIT_RUNTIME, unrecorded_worst)
					worst = max(worst, EXIT_RUNTIME)
				}
				if o.skip_bad && bad_cnt != nil { bad_cnt^ += 1 }
				if qw.active { _ = quarantine_write_bad(qw, rec_no, disp, err, rec, sp, alloc, src) }
				continue
			}
			if sc != nil {
				prev_f := len(ci_rep.findings) if ci_rep != nil else 0
				rc := check_bytes_schema(o, sc, disp, rec, sp, rec_no, qw, osink, stderr_w, alloc, src, rinfo.lo, &errs_shown, &max_errs_noted, include_file, ci_rep, &file_lidx, bl_filter)
				if ci_rep != nil && ci_rep.oom { return EXIT_RUNTIME, false }
				note_unrecorded(ci_rep, cap_ci_errs, prev_f, rc, unrecorded_worst)
				if rc == EXIT_OK && qw.active {
					if !out_stream_bytes_nl(osink, rec) { return EXIT_USAGE, false }
					if qw.path == "/dev/stdout" { _ = out_stream_flush(osink) }
				} else if rc == EXIT_RUNTIME && o.skip_bad && bad_cnt != nil {
					bad_cnt^ += 1
				}
				worst = max(worst, rc)
			} else if o.dups == .Refuse && !e.tabular {
				if doc, berr := engine.build(rec, sp, ro, alloc); berr != nil {
					_ = out_stream_flush(osink)
					if bl_filter != nil {
						rc_err := bl_filter_tape_error(bl_filter, stderr_w, disp, berr, rec, sp, o.skip_bad, src, rinfo.lo, alloc, no_snippet = no_snip)
						worst = max(worst, rc_err)
					} else {
						prev_f := len(ci_rep.findings) if ci_rep != nil else 0
						if !report_tape_error(ci_rep, stderr_w, disp, berr, rec, sp, o.skip_bad, src, rinfo.lo, &file_lidx, cap_errs, &errs_shown, no_snippet = no_snip) {
							return EXIT_RUNTIME, false
						}
						note_unrecorded(ci_rep, cap_ci_errs, prev_f, EXIT_RUNTIME, unrecorded_worst)
						worst = max(worst, EXIT_RUNTIME)
					}
					if o.skip_bad && bad_cnt != nil { bad_cnt^ += 1 }
					if qw.active { _ = quarantine_write_bad(qw, rec_no, disp, berr, rec, sp, alloc, src, rinfo.lo) }
				} else {
					tape.destroy_document(&doc)
				}
			}
		}
		if it.tail_err != nil {
			if bl_filter != nil {
				worst = max(worst, bl_filter_tape_error(bl_filter, stderr_w, disp, it.tail_err, src, sp, alloc = alloc, no_snippet = no_snip))
			} else {
				prev_f := len(ci_rep.findings) if ci_rep != nil else 0
				if !report_tape_error(ci_rep, stderr_w if (ci_rep == nil && no_snip) else io.Writer{}, disp, it.tail_err, src, sp, false, nil, 0, &file_lidx, cap_errs, &errs_shown, no_snippet = no_snip) {
					return EXIT_RUNTIME, false
				}
				note_unrecorded(ci_rep, cap_ci_errs, prev_f, EXIT_RUNTIME, unrecorded_worst)
				worst = max(worst, EXIT_RUNTIME)
			}
		}
		if rec_no == 0 && sc != nil && o.report == .Basic && ci_rep == nil && worst == EXIT_OK {
			if !write_basic_report_line(osink, sc, nil, {file = disp if include_file else ""}, alloc) { return EXIT_USAGE, false }
		}
		return worst, false
	}
	if sc != nil {
		prev_f := len(ci_rep.findings) if ci_rep != nil else 0
		rc := check_bytes_schema(o, sc, disp, src, sp, 1, qw, osink, stderr_w, alloc, include_file = include_file, ci_rep = ci_rep, lidx = &file_lidx, bl_filter = bl_filter)
		note_unrecorded(ci_rep, cap_ci_errs, prev_f, rc, unrecorded_worst)
		return rc, false
	}
	err: tape.Error
	if o.dups != .Default && (e.format == nil || !tape.validate_dups(e.format, ro)) {
		doc, berr := engine.build(src, sp, ro, alloc)
		err = berr
		tape.destroy_document(&doc)
	} else {
		err = engine.validate(src, sp, ro, alloc)
	}
	if err != nil {
		no_snip := len(o.redact_paths) > 0
		if bl_filter != nil {
			return bl_filter_tape_error(bl_filter, stderr_w, disp, err, src, sp, alloc = alloc, no_snippet = no_snip), false
		}
		_ = report_tape_error(ci_rep, stderr_w, disp, err, src, sp, false, nil, 0, &file_lidx, no_snippet = no_snip)
		return EXIT_RUNTIME, false
	}
	return EXIT_OK, false
}

run_check :: proc(o: ^Options, stdin_override: Maybe([]u8), stdout_w, stderr_w: io.Writer, runner: ^tape.Runner, alloc: runtime.Allocator, rctx: ^Run_Ctx = nil) -> int {
	if o.check_filter != nil {
		return run_check_filter(o, stdin_override, stdout_w, stderr_w, alloc, rctx)
	}
	fast_exit := rctx_fast_exit(rctx)
	fb := [1]string{"-"}
	paths := o.files[:] if (len(o.files) > 0 || o.walked || len(o.filter_files) > 0) else fb[:]

	par_guard: Locked_Allocator
	lalloc := locked_allocator_of(&par_guard, alloc)
	defer if !fast_exit { locked_allocator_destroy(&par_guard) }

	sc_cache: Schema_Cache
	schema_cache_init(&sc_cache, lalloc)
	defer if !fast_exit { schema_cache_destroy(&sc_cache) }
	if o.schema_file != "" {
		if _, ok := schema_cache_get(&sc_cache, o, o.schema_file, stderr_w, stdin_override); !ok {
			return EXIT_USAGE
		}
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

	bguard: Locked_Allocator
	balloc := locked_allocator_of(&bguard, alloc, o.budget.memory) if o.budget.memory > 0 else alloc
	defer if o.budget.memory > 0 && !fast_exit { locked_allocator_destroy(&bguard) }

	use_ci := is_ci_report(o.report)
	collect_ci := use_ci || (use_baseline && !basic_bl) || update_baseline
	ci_rep: CI_Report
	if collect_ci {
		ci_report_init(&ci_rep, balloc, "stury check", report_base_dir)
		ci_rep.keep_snippets = use_baseline && o.report == .Lines
	}
	defer if collect_ci && !fast_exit { ci_report_destroy(&ci_rep) }
	ci_ptr := &ci_rep if collect_ci else nil

	if o.explain {
		explain_print_config_header(stderr_w, o.project_config)
	}

	osink: Out_Stream
	out_stream_init(&osink, stdout_w, o.unbuffered, false, rctx_wrote_ptr(rctx))
	has_open_err, worst, unrecorded_worst := false, EXIT_OK, EXIT_OK
	total_bad := i64(0)
	has_rules := o.project_config != nil && o.project_config.loaded && len(o.project_config.rules) > 0

	can_par_files := runner != nil && runner.threads > 0 && len(paths) >= 2 &&
		!o.unbuffered && !o.explain && !qw.active && !basic_bl &&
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
	for p, pidx in paths {
		if ci_ptr != nil && ci_ptr.oom { break }
		fp: File_Policy
		file_o := o^
		sc: ^schema.Compiled
		if has_rules || o.explain {
			fp = resolve_file_policy(o, p, alloc, track_rules = o.explain)
			if o.explain {
				explain_print_file_policy(stderr_w, p, &fp, for_fmt = false)
			}
			file_o = options_with_policy(o, &fp)
			if e, eok := engine.entry_of_spec(fp.spec); eok {
				if !check_xml_arrays_schema_binding(&file_o, fp.spec, p, stderr_w) {
					file_policy_destroy(&fp)
					return EXIT_USAGE
				}
				if file_o.quarantine != "" && file_o.schema_file != "" && e.tabular {
					file_policy_destroy(&fp)
					fmt.wprintln(stderr_w, "stury: --quarantine splits an input into records, and a CSV or TSV table is judged as one whole against a schema")
					return EXIT_USAGE
				}
			}
		} else if (o.quarantine != "" && o.schema_file != "") || (o.xml_arrays == .Schema && o.schema_file == "") {
			sp, _ := detect_file_spec(o, p, alloc)
			if !check_xml_arrays_schema_binding(o, sp, p, stderr_w) {
				return EXIT_USAGE
			}
			if o.quarantine != "" && o.schema_file != "" {
				if e, ok := engine.entry_of_spec(sp); ok && e.tabular {
					fmt.wprintln(stderr_w, "stury: --quarantine splits an input into records, and a CSV or TSV table is judged as one whole against a schema")
					return EXIT_USAGE
				}
			}
		}
		defer file_policy_destroy(&fp)
		if file_o.schema_file != "" {
			sc_ok: bool
			sc, sc_ok = schema_cache_get(&sc_cache, &file_o, file_o.schema_file, stderr_w, stdin_override)
			if !sc_ok { return EXIT_USAGE }
		}

		is_last := fast_exit && pidx == len(paths) - 1 && len(o.filter_files) == 0
		code, oerr := check_one_file(&file_o, sc, p, stdin_override, &qw, &osink, stderr_w, runner, &lazy_pool, &has_lazy_pool, &total_bad, alloc, len(paths) == 1 && len(o.filter_files) == 0, is_last, ci_ptr, bf_ptr, &unrecorded_worst)
		if oerr { has_open_err = true; continue }
		if ci_ptr != nil {
			_ = ci_report_add_target(ci_ptr, p, "<stdin>")
			if ci_ptr.oom { break }
		}
		worst = max(worst, code)
		if osink.failed { return report_stdout_error(stderr_w, osink.io_err) }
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
