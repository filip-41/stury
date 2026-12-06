package cli

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:io"
import "core:strings"
import "stury:engine"
import "stury:host"
import "stury:lib/core/tape"
import "stury:lib/schema/schema"

// ---- `stury check` ----

@(private = "file")
CHECK_PARALLEL_MIN_BYTES :: 64 * 1024
@(private = "file")
CHECK_WAVE_BYTES :: 8 << 20
@(private = "file")
CHECK_MAX_CHUNKS :: 64

@(private = "file")
Check_Chunk_Slot :: struct {
	out_buf:       bytes.Buffer,
	err_sb:        strings.Builder,
	worst:         int,
	stopped_fatal: bool,
	oom:           bool,
}

@(private = "file")
check_slot_reset :: proc(s: ^Check_Chunk_Slot, ci: ^CI_Report) {
	bytes.buffer_reset(&s.out_buf)
	strings.builder_reset(&s.err_sb)
	if ci != nil { ci_report_reset(ci) }
	s.worst = EXIT_OK
	s.stopped_fatal = false
	s.oom = false
}

@(private = "file")
check_lines_parallel :: proc(
	o: ^Options,
	sc: ^schema.Compiled,
	disp: string,
	src: []u8,
	sp: engine.Spec,
	ro: tape.Options,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	runner: ^tape.Runner,
	alloc: runtime.Allocator,
	include_file := false,
	skip_release := false,
	ci_rep: ^CI_Report = nil,
) -> (code: int, handled: bool) {
	if len(src) < CHECK_PARALLEL_MIN_BYTES {
		return EXIT_OK, false
	}
	wave, pok := engine.delim_wave_open(src, '\n', CHECK_WAVE_BYTES, runner, CHECK_MAX_CHUNKS)
	if !pok {
		return EXIT_OK, false
	}

	guard: Locked_Allocator
	lalloc := locked_allocator_of(&guard, alloc)
	defer if !skip_release { locked_allocator_destroy(&guard) }
	// When `ci_rep != nil && o.budget.memory > 0`, `ci_rep.alloc` is already the caller's thread-safe
	// budgeted allocator — reuse it so parallel chunks share ONE `--max-memory` cap instead of 2x.
	own_bguard := o.budget.memory > 0 && ci_rep == nil
	bguard: Locked_Allocator
	balloc := ci_rep.alloc if (ci_rep != nil && o.budget.memory > 0) else (locked_allocator_of(&bguard, alloc, o.budget.memory) if own_bguard else lalloc)
	defer if own_bguard && !skip_release { locked_allocator_destroy(&bguard) }

	max_slots := min(CHECK_MAX_CHUNKS, max(wave.first_nc, (runner.threads + 1) * 4))
	wave.max_chunks = max_slots
	slots, serr := make([]Check_Chunk_Slot, max_slots, lalloc)
	if serr != nil {
		return EXIT_OK, false
	}
	ci_slots: []CI_Report
	if ci_rep != nil {
		cs, cserr := make([]CI_Report, max_slots, lalloc)
		if cserr != nil {
			delete(slots, lalloc)
			return EXIT_OK, false
		}
		ci_slots = cs
	}
	for &s, si in slots {
		bytes.buffer_init_allocator(&s.out_buf, 0, 0, lalloc)
		s.err_sb = strings.builder_make(lalloc)
		if ci_rep != nil {
			ci_report_init(&ci_slots[si], balloc, "stury check", ci_rep.base_dir)
			ci_slots[si].keep_snippets = ci_rep.keep_snippets
		}
	}
	defer if !skip_release {
		for &s, si in slots {
			bytes.buffer_destroy(&s.out_buf)
			strings.builder_destroy(&s.err_sb)
			if ci_rep != nil {
				ci_report_destroy(&ci_slots[si])
			}
		}
		delete(ci_slots, lalloc)
		delete(slots, lalloc)
	}

	Check_Job :: struct {
		o:            ^Options,
		sc:           ^schema.Compiled,
		disp:         string,
		src:          []u8,
		sp:           engine.Spec,
		ro:           tape.Options,
		chunks:       []tape.Record_Chunk,
		slots:        []Check_Chunk_Slot,
		ci_slots:     []CI_Report,
		lalloc:       runtime.Allocator,
		include_file: bool,
		use_ci:       bool,
	}

	chunk_ro := ro
	chunk_ro.runner = nil
	if o.budget.memory > 0 { chunk_ro.scratch = balloc }
	job := Check_Job{
		o            = o,
		sc           = sc,
		disp         = disp,
		src          = src,
		sp           = sp,
		ro           = chunk_ro,
		slots        = slots,
		ci_slots     = ci_slots,
		lalloc       = balloc,
		include_file = include_file,
		use_ci       = ci_rep != nil,
	}

	run_chunk :: proc(arg: rawptr, k: int) {
		j := (^Check_Job)(arg)
		c := j.chunks[k]
		slot := &j.slots[k]
		slot_ci := &j.ci_slots[k] if j.use_ci else nil
		chunk_src := j.src[c.lo:c.hi]
		err_w := strings.to_writer(&slot.err_sb)
		slot_osink: Out_Stream
		out_stream_init(&slot_osink, bytes.buffer_to_stream(&slot.out_buf), false, false)
		chunk_lidx := tape.Line_Index{allocator = j.lalloc}
		defer tape.destroy_line_index(&chunk_lidx)

		it, ok := rec_loop_open(chunk_src, j.sp, .Lines, j.ro, j.o.skip_bad, j.disp, io.Writer{}, j.lalloc)
		if !ok {
			if !report_tape_error(slot_ci, err_w, j.disp, it.open_err, chunk_src, j.sp, false, j.src, c.lo, &chunk_lidx) { slot.oom = true }
			slot.worst = max(slot.worst, EXIT_RUNTIME)
			slot.stopped_fatal = !j.o.skip_bad
			return
		}
		defer rec_loop_close(&it)

		for rec, rinfo, err in rec_loop_next(&it) {
			if slot_ci != nil && slot_ci.oom {
				slot.oom = true
				return
			}
			if err != nil {
				if !report_tape_error(slot_ci, err_w, j.disp, err, chunk_src, j.sp, j.o.skip_bad, j.src, c.lo, &chunk_lidx) { slot.oom = true; return }
				slot.worst = max(slot.worst, EXIT_RUNTIME)
				continue
			}
			if j.sc != nil {
				// 1-based file byte offset is unique across all chunks and waves (>8 MiB files).
				rec_id := i64(c.lo + rinfo.lo) + 1
				rc := check_bytes_schema(j.o, j.sc, j.disp, rec, j.sp, rec_id, nil, &slot_osink, err_w, j.lalloc, j.src, c.lo + rinfo.lo, include_file = j.include_file, ci_rep = slot_ci, lidx = &chunk_lidx)
				slot.worst = max(slot.worst, rc)
				if slot_osink.failed || (slot_ci != nil && slot_ci.oom) {
					slot.oom = true
					return
				}
			} else if j.o.dups == .Refuse {
				if doc, berr := engine.build(rec, j.sp, j.ro, j.lalloc); berr != nil {
					if !report_tape_error(slot_ci, err_w, j.disp, berr, rec, j.sp, false, j.src, c.lo + rinfo.lo, &chunk_lidx) { slot.oom = true; return }
					slot.worst = max(slot.worst, EXIT_RUNTIME)
				} else {
					tape.destroy_document(&doc)
				}
			}
		}
		if it.tail_err != nil {
			if !report_tape_error(slot_ci, err_w, j.disp, it.tail_err, chunk_src, j.sp, false, j.src, c.lo, &chunk_lidx) { slot.oom = true }
			slot.worst = max(slot.worst, EXIT_RUNTIME)
			slot.stopped_fatal = !j.o.skip_bad
		}
		if !out_stream_flush(&slot_osink) {
			slot.oom = true
		}
	}

	worst := EXIT_OK
	for wave_chunks, wave_idx, _ in engine.delim_wave_next(&wave) {
		wave_n := len(wave_chunks)
		if wave_idx > 0 {
			for k in 0 ..< wave_n {
				check_slot_reset(&slots[k], &ci_slots[k] if ci_rep != nil else nil)
			}
		}
		job.chunks = wave_chunks
		tape.fan_each(runner, wave_n, run_chunk, &job)

		for k in 0 ..< wave_n {
			slot := &slots[k]
			if bytes.buffer_length(&slot.out_buf) > 0 {
				if !out_stream_write(osink, bytes.buffer_to_bytes(&slot.out_buf)) {
					return EXIT_USAGE, true
				}
			}
			if ci_rep != nil && (len(ci_slots[k].findings) > 0 || ci_slots[k].oom) {
				if !ci_report_merge(ci_rep, &ci_slots[k]) {
					slot.oom = true
				}
			}
			if strings.builder_len(slot.err_sb) > 0 && stderr_w.procedure != nil {
				_, _ = io.write_string(stderr_w, strings.to_string(slot.err_sb))
			}
			if slot.oom {
				if ci_rep != nil {
					ci_rep.oom = true
				} else {
					fmt.wprintln(stderr_w, "stury: error: out of memory")
				}
				return EXIT_RUNTIME, true
			}
			worst = max(worst, slot.worst)
			if slot.stopped_fatal {
				return worst, true
			}
		}
	}
	return worst, true
}

@(private = "file")
bl_filter_tape_error :: proc(
	bf: ^Baseline_Filter,
	stderr_w: io.Writer,
	disp: string,
	err: tape.Error,
	src: []u8,
	sp: engine.Spec,
	ignoring := false,
	place_src: []u8 = nil,
	place_off: u64 = 0,
	alloc: runtime.Allocator = context.allocator,
) -> int {
	err_buf: [512]u8
	note_buf: [1024]u8
	id_buf: [96]u8
	_, _, code, _, final_msg, detail_key := ci_tape_finding_parts(err, src, sp, place_src, &err_buf, &note_buf, &id_buf)
	norm, nerr := ci_normalize_path(disp, alloc, bf.base_dir)
	if nerr != nil {
		fmt.wprintln(stderr_w, "stury: error: out of memory")
		return EXIT_RUNTIME
	}
	defer delete(norm, alloc)
	fp_buf: [64]u8
	fp := ci_compute_fingerprint({code = code, file = norm, detail_key = detail_key, message = final_msg}, &fp_buf)
	if baseline_filter_take(bf, fp) {
		return EXIT_OK
	}
	_ = print_tape_error(stderr_w, disp, err, src, sp, ignoring = ignoring, place_src = place_src, place_off = place_off)
	return EXIT_RUNTIME
}

@(private = "file")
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
	v, rok := read_input_view_ci(ci_rep, p, stdin_override, stderr_w, alloc, max_memory = o.budget.memory, is_binary = entry_skips_magic_decomp(e), bl_filter = bl_filter, suppressed = &read_suppressed)
	if !rok {
		if read_suppressed { return EXIT_OK, false }
		return EXIT_RUNTIME if v.data_err else EXIT_OK, !v.data_err
	}
	defer if !skip_release { input_view_release(&v) }
	src := v.data

	include_file := !single_file || o.walked || (o.each && !o.no_filename)
	unbounded_ci := o.baseline_file != "" || o.update_baseline_file != ""
	cap_ci_errs := o.max_errors if (ci_rep != nil && !unbounded_ci) else 0
	can_parallel := bl_filter == nil && .Parallel_Check_Lines in e.caps && !o.unbuffered && !qw.active && !o.skip_bad && cap_ci_errs == 0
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
			fp := ci_compute_fingerprint({code = "parse.empty_input", file = norm, detail_key = "empty_input", message = "No JSON text"}, &fp_buf)
			if baseline_filter_take(bl_filter, fp) { return EXIT_OK, false }
			fmt.wprintf(stderr_w, "stury: parse error (%s): No JSON text\n", disp)
		} else {
			if disp == "<stdin>" && o.project_config != nil && o.project_config.loaded {
				fmt.wprintf(stderr_w, "stury: parse error (%s): No JSON text (hint: pass '.' to check project files when stdin is not a terminal)\n", disp)
			} else {
				fmt.wprintf(stderr_w, "stury: parse error (%s): No JSON text\n", disp)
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
			if pcode, handled := check_lines_parallel(o, sc, disp, src, sp, ro, osink, stderr_w, cur_runner, alloc, include_file, skip_release, ci_rep); handled {
				note_unrecorded(ci_rep, cap_ci_errs, prev_f, pcode, unrecorded_worst)
				return pcode, false
			}
		}
		rec_err_w := io.Writer{} if (ci_rep != nil || bl_filter != nil) else stderr_w
		it, ok := rec_loop_open(src, sp, eff_fr, ro, o.skip_bad, disp, rec_err_w, alloc)
		if !ok {
			if bl_filter != nil {
				return bl_filter_tape_error(bl_filter, stderr_w, disp, it.open_err, src, sp, alloc = alloc), false
			}
			_ = report_tape_error(ci_rep, io.Writer{}, disp, it.open_err, src, sp, false, nil, 0, &file_lidx)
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
					rc_err := bl_filter_tape_error(bl_filter, stderr_w, disp, err, src, sp, o.skip_bad, alloc = alloc)
					worst = max(worst, rc_err)
				} else {
					prev_f := len(ci_rep.findings) if ci_rep != nil else 0
					if !report_tape_error(ci_rep, stderr_w, disp, err, src, sp, o.skip_bad, nil, 0, &file_lidx, cap_ci_errs, &errs_shown) {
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
						rc_err := bl_filter_tape_error(bl_filter, stderr_w, disp, berr, rec, sp, o.skip_bad, src, rinfo.lo, alloc)
						worst = max(worst, rc_err)
					} else {
						prev_f := len(ci_rep.findings) if ci_rep != nil else 0
						if !report_tape_error(ci_rep, stderr_w, disp, berr, rec, sp, o.skip_bad, src, rinfo.lo, &file_lidx, cap_ci_errs, &errs_shown) {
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
				worst = max(worst, bl_filter_tape_error(bl_filter, stderr_w, disp, it.tail_err, src, sp, alloc = alloc))
			} else {
				prev_f := len(ci_rep.findings) if ci_rep != nil else 0
				if !report_tape_error(ci_rep, io.Writer{}, disp, it.tail_err, src, sp, false, nil, 0, &file_lidx, cap_ci_errs, &errs_shown) {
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
		if bl_filter != nil {
			return bl_filter_tape_error(bl_filter, stderr_w, disp, err, src, sp, alloc = alloc), false
		}
		_ = report_tape_error(ci_rep, stderr_w, disp, err, src, sp, false, nil, 0, &file_lidx)
		return EXIT_RUNTIME, false
	}
	return EXIT_OK, false
}

run_check :: proc(o: ^Options, stdin_override: Maybe([]u8), stdout_w, stderr_w: io.Writer, runner: ^tape.Runner, alloc: runtime.Allocator, rctx: ^Run_Ctx = nil) -> int {
	if o.check_filter != nil {
		return run_check_filter(o, stdout_w, stderr_w, alloc, rctx)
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
	if o.quarantine != "" && !quarantine_open(&qw, o.quarantine, stderr_w, alloc) {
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
				if .Xml_Arrays in e.caps && file_o.xml_arrays == .Schema && file_o.schema_file == "" {
					file_policy_destroy(&fp)
					fmt.wprintf(stderr_w, "stury: %s: xml_arrays=schema requires a schema binding\n", p)
					return EXIT_USAGE
				}
				if file_o.quarantine != "" && file_o.schema_file != "" && e.tabular {
					file_policy_destroy(&fp)
					fmt.wprintln(stderr_w, "stury: --quarantine splits an input into records, and a CSV or TSV table is judged as one whole against a schema")
					return EXIT_USAGE
				}
			}
		} else if o.quarantine != "" && o.schema_file != "" {
			sp, _ := detect_file_spec(o, p, alloc)
			if e, ok := engine.entry_of_spec(sp); ok && e.tabular {
				fmt.wprintln(stderr_w, "stury: --quarantine splits an input into records, and a CSV or TSV table is judged as one whole against a schema")
				return EXIT_USAGE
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

@(private)
check_bytes_schema :: proc(
	o: ^Options,
	sc: ^schema.Compiled,
	display: string,
	src: []u8,
	sp: engine.Spec,
	rec_no: i64,
	qw: ^Quarantine_Writer,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	place_src: []u8 = nil,
	place_off: u64 = 0,
	errs_shown: ^int = nil,
	max_errs_noted: ^bool = nil,
	include_file := false,
	ci_rep: ^CI_Report = nil,
	lidx: ^tape.Line_Index = nil,
	bl_filter: ^Baseline_Filter = nil,
) -> int {
	cap_ci_errs := o.max_errors if (ci_rep != nil && o.baseline_file == "" && o.update_baseline_file == "") else 0
	fail_walk :: proc(err: tape.Error, display: string, src: []u8, sp: engine.Spec, rec_no: i64, qw: ^Quarantine_Writer, osink: ^Out_Stream, stderr_w: io.Writer, alloc: runtime.Allocator, place_src: []u8, place_off: u64, ignoring: bool, ci_rep: ^CI_Report, lidx: ^tape.Line_Index, bl_filter: ^Baseline_Filter, cap_ci_errs: int, errs_shown: ^int) -> int {
		if osink != nil { _ = out_stream_flush(osink) }
		if bl_filter != nil {
			return bl_filter_tape_error(bl_filter, stderr_w, display, err, src, sp, ignoring, place_src, place_off, alloc)
		}
		_ = report_tape_error(ci_rep, stderr_w, display, err, src, sp, ignoring, place_src, place_off, lidx, cap_ci_errs, errs_shown)
		if qw != nil && qw.active { _ = quarantine_write_bad(qw, rec_no, display, err, src, sp, alloc, place_src, place_off) }
		return EXIT_RUNTIME
	}

	sink: engine.Check_Sink
	engine.check_sink_init(&sink, alloc)
	defer engine.check_sink_destroy(&sink)

	psrc := place_src if len(place_src) > 0 else src
	e, _ := engine.entry_of_spec(sp)
	opt_fam := e.format.options if e.format != nil else .None
	is_xml := .Xml_Arrays in e.caps
	use_doc := (opt_fam == .Dsv && o.dsv_tolerate != {}) || (is_xml && (o.xml_tolerate != {} || o.xml_arrays != .Auto))
	res: engine.Check_Result
	if use_doc {
		doc, berr := engine.build(src, sp, read_opts_of(o, sp, nil), alloc)
		if berr != nil { return fail_walk(berr, display, src, sp, rec_no, qw, osink, stderr_w, alloc, place_src, place_off, o.skip_bad, ci_rep, lidx, bl_filter, cap_ci_errs, errs_shown) }
		defer tape.destroy_document(&doc)
		if is_xml && o.xml_arrays == .Schema {
			if nerr := engine.apply_xml_arrays(&doc, .Schema, sc.description, alloc); nerr != nil {
				return fail_walk(nerr, display, src, sp, rec_no, qw, osink, stderr_w, alloc, place_src, place_off, o.skip_bad, ci_rep, lidx, bl_filter, cap_ci_errs, errs_shown)
			}
		}
		check_dups := tape.Duplicates.All if (is_xml && o.xml_arrays != .Auto && (o.dups == .Default || o.dups == .Group)) else o.dups
		res = engine.check_document(&doc, &sc.plan, {dups = check_dups, budget = o.budget}, &sink, alloc)
	} else {
		dopts := o.dsv_in if (opt_fam == .Dsv && (o.dsv_in_set || o.infer)) else {}
		yopts := tape.Yaml_Options{dialect = o.yaml_schema} if (opt_fam == .Yaml && o.yaml_schema_set) else {}
		xopts := tape.Xml_Options{infer = o.infer} if (opt_fam == .Xml && o.infer) else {}
		sopts := tape.Sheet_Options{sheet = o.sheet_in.sheet, no_header = o.dsv_in.no_header, all_sheets = o.sheet_in.all_sheets} if opt_fam == .Sheet else {}
		res = engine.check_schema(src, sp, &sc.plan, {dups = o.dups, budget = o.budget}, &sink, alloc, dopts, yopts, xopts, sopts)
	}
	defer engine.check_result_destroy(&res)

	if res.err.walk_err != nil {
		return fail_walk(res.err.walk_err, display, src, sp, rec_no, qw, osink, stderr_w, alloc, place_src, place_off, o.skip_bad, ci_rep, lidx, bl_filter, cap_ci_errs, errs_shown)
	}
	if res.valid {
		if o.report == .Basic && ci_rep == nil && !write_basic_report_line(osink, sc, nil, {file = display if include_file else ""}, alloc) { return EXIT_USAGE }
		return EXIT_OK
	}

	if qw != nil && qw.active {
		if osink != nil { _ = out_stream_flush(osink) }
		_ = quarantine_write_invalid(qw, rec_no, display, sink.entries[:], src, sp, read_opts_of(o, sp, nil), alloc, place_src, place_off, o.redact_paths[:])
	}

	cap_check_errors :: proc(list: []engine.Check_Error, max_errors: int, shown: ^int) -> ([]engine.Check_Error, bool) {
		if max_errors <= 0 { return list, false }
		already := shown^ if shown != nil else 0
		rem := max_errors - already
		out, trunc := list, false
		if rem <= 0 {
			out, trunc = nil, true
		} else if len(out) > rem {
			out, trunc = out[:rem], true
		}
		if shown != nil { shown^ += len(out) }
		return out, trunc
	}

	// `--baseline --report basic`: filter `Check_Error` entries by line-independent fingerprint
	// BEFORE applying `--max-errors` and delegating straight to `schema.write_basic_report`.
	if bl_filter != nil {
		me, owned_ptrs, me_ok := make_problem_entries(sink.entries[:], alloc)
		if !me_ok {
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			return EXIT_RUNTIME
		}
		defer free_problem_entries(me, owned_ptrs, alloc)

		norm_file, norm_err := ci_normalize_path(display, alloc, bl_filter.base_dir)
		if norm_err != nil {
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			return EXIT_RUNTIME
		}
		defer delete(norm_file, alloc)
		kept, kerr := make([dynamic]engine.Check_Error, 0, len(sink.entries), alloc)
		if kerr != nil {
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			return EXIT_RUNTIME
		}
		defer delete(kept)
		for me_item, idx in me {
			ce := sink.entries[idx]
			code, _ := ci_schema_rule(me_item.kind, ce.keyword)
			dk, dk_err := ci_schema_detail_key(me_item.kind, ce.keyword, ce.expected, alloc)
			if dk_err != nil {
				fmt.wprintln(stderr_w, "stury: error: out of memory")
				return EXIT_RUNTIME
			}
			fp_buf: [64]u8
			inst_loc := ce.instance_location if ce.instance_location != "" else "/"
			fp := ci_compute_fingerprint({
				code        = code,
				file        = norm_file,
				pointer     = inst_loc,
				schema_path = ce.keyword_location,
				detail_key  = dk,
			}, &fp_buf)
			delete(dk, alloc)
			if !baseline_filter_take(bl_filter, fp) {
				if _, aerr := append(&kept, ce); aerr != nil {
					fmt.wprintln(stderr_w, "stury: error: out of memory")
					return EXIT_RUNTIME
				}
			}
		}
		if len(kept) == 0 {
			if !write_basic_report_line(osink, sc, nil, {file = display if include_file else ""}, alloc) { return EXIT_USAGE }
			return EXIT_OK
		}
		b_entries, b_trunc := cap_check_errors(kept[:], o.max_errors, errs_shown)
		if !write_basic_report_line(osink, sc, b_entries, {file = display if include_file else "", truncated = b_trunc}, alloc) { return EXIT_USAGE }
		return EXIT_FALSY
	}

	unbounded_ci := ci_rep != nil && (o.baseline_file != "" || o.update_baseline_file != "")
	entries, truncated := cap_check_errors(sink.entries[:], 0 if unbounded_ci else o.max_errors, errs_shown)
	if ci_rep != nil {
		if !ci_record_schema_errors(ci_rep, display, entries, psrc, place_off, e.binary, o.redact_paths[:], alloc, lidx, rec_no) {
			ci_rep.oom = true
			return EXIT_RUNTIME
		}
		return EXIT_FALSY
	}
	switch o.report {
	case .Lines:
		if len(entries) > 0 {
			local_lidx: tape.Line_Index
			use_lidx := lidx
			if use_lidx == nil {
				local_lidx = tape.Line_Index{allocator = alloc}
				use_lidx = &local_lidx
			}
			defer if lidx == nil { tape.destroy_line_index(&local_lidx) }
			snip_buf: [1024]u8
			for ce in entries {
				off := min(place_off + ce.at, u64(len(psrc)))
				pl := tape.offset_place(psrc, use_lidx, off, 0, 1, alloc)
				msg, _ := schema.error_message(ce, alloc)
				loc := ce.instance_location if ce.instance_location != "" else "/"
				if !e.binary && len(psrc) > 0 {
					if snip, has_snip := tape.error_snippet(snip_buf[:], psrc, off); has_snip {
						fmt.wprintf(stderr_w, "%s:%d:%d: %s at %s\n%s", display, pl.line, pl.col, msg, loc, snip)
						delete(msg, alloc)
						continue
					}
				}
				fmt.wprintf(stderr_w, "%s:%d:%d: %s at %s\n", display, pl.line, pl.col, msg, loc)
				delete(msg, alloc)
			}
		}
		if truncated && (max_errs_noted == nil || !max_errs_noted^) {
			if max_errs_noted != nil { max_errs_noted^ = true }
			fmt.wprintf(stderr_w, "%s: more failures past --max-errors %d\n", display, o.max_errors)
		}
	case .Basic:
		if !write_basic_report_line(osink, sc, entries, {file = display if include_file else "", truncated = truncated}, alloc) { return EXIT_USAGE }
	case .Problem:
		local_ci: CI_Report
		ci_report_init(&local_ci, alloc)
		defer ci_report_destroy(&local_ci)
		if !ci_record_schema_errors(&local_ci, display, entries, psrc, place_off, e.binary, o.redact_paths[:], alloc, lidx, rec_no) ||
		   !emit_problem_object(osink, display, local_ci.findings[:], truncated, false, alloc) {
			if osink.failed { return EXIT_USAGE }
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			return EXIT_RUNTIME
		}
	case .Json, .Sarif, .Github, .Gitlab, .Junit:
	}
	return EXIT_FALSY
}

@(private = "file")
Check_File_Slot :: struct {
	bufs:             Par_File_Buffers,
	file_o:           Options,
	fp:               File_Policy,
	has_fp:           bool,
	sc:               ^schema.Compiled,
	path:             string,
	code:             int,
	open_err:         bool,
	bad_cnt:          i64,
	unrecorded_worst: int,
}

@(private = "file")
check_files_parallel :: proc(
	o: ^Options,
	sc_cache: ^Schema_Cache,
	paths: []string,
	stdin_override: Maybe([]u8),
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	runner: ^tape.Runner,
	alloc, lalloc: runtime.Allocator,
	ci_ptr: ^CI_Report,
	report_base_dir: string,
	has_rules: bool,
	fast_exit: bool,
) -> (fatal_code: int, has_open_err: bool, worst, unrecorded_worst: int, total_bad: i64, handled, fatal_ret: bool) {
	wave_cap := min(len(paths), (runner.threads + 1) * 4)
	if wave_cap < 2 { return EXIT_OK, false, EXIT_OK, EXIT_OK, 0, false, false }

	slots, serr := make([]Check_File_Slot, wave_cap, lalloc)
	if serr != nil { return EXIT_OK, false, EXIT_OK, EXIT_OK, 0, false, false }
	for &s in slots {
		par_file_buffers_init(&s.bufs, lalloc, ci_ptr, "stury check", report_base_dir)
	}
	defer if !fast_exit {
		for &s in slots {
			if s.has_fp { file_policy_destroy(&s.fp) }
			par_file_buffers_destroy(&s.bufs)
		}
		delete(slots, lalloc)
	}

	base_sc: ^schema.Compiled
	if !has_rules && o.schema_file != "" {
		sc_ok: bool
		base_sc, sc_ok = schema_cache_get(sc_cache, o, o.schema_file, stderr_w, stdin_override)
		if !sc_ok { return EXIT_USAGE, false, EXIT_OK, EXIT_OK, 0, true, true }
	}

	Check_Files_Job :: struct {
		slots:          []Check_File_Slot,
		stdin_override: Maybe([]u8),
		lalloc:         runtime.Allocator,
		use_ci:         bool,
	}

	run_slot :: proc(arg: rawptr, k: int) {
		j := (^Check_Files_Job)(arg)
		s := &j.slots[k]
		slot_osink: Out_Stream
		out_stream_init(&slot_osink, bytes.buffer_to_stream(&s.bufs.out_buf), false, false)
		dummy_qw: Quarantine_Writer
		slot_ci := &s.bufs.ci if j.use_ci else nil
		s.code, s.open_err = check_one_file(
			&s.file_o, s.sc, s.path, j.stdin_override, &dummy_qw,
			&slot_osink, strings.to_writer(&s.bufs.err_sb),
			nil, nil, nil, &s.bad_cnt, j.lalloc,
			single_file = false, skip_release = false,
			ci_rep = slot_ci, bl_filter = nil, unrecorded_worst = &s.unrecorded_worst,
		)
		_ = out_stream_flush(&slot_osink)
	}

	job := Check_Files_Job{
		slots          = slots,
		stdin_override = stdin_override,
		lalloc         = lalloc,
		use_ci         = ci_ptr != nil,
	}

	usage_sb := strings.builder_make(alloc)
	defer strings.builder_destroy(&usage_sb)
	usage_w := strings.to_writer(&usage_sb)

	for base := 0; base < len(paths); base += wave_cap {
		if ci_ptr != nil && ci_ptr.oom { break }
		wave_n := min(len(paths) - base, wave_cap)
		run_n := wave_n
		usage_failed := false
		strings.builder_reset(&usage_sb)

		for k in 0 ..< wave_n {
			s := &slots[k]
			if s.has_fp { file_policy_destroy(&s.fp); s.has_fp = false }
			par_file_buffers_reset(&s.bufs)
			s.code, s.open_err, s.bad_cnt, s.unrecorded_worst = EXIT_OK, false, 0, EXIT_OK
			p := paths[base + k]
			s.path = p
			s.file_o = o^
			s.sc = base_sc

			if has_rules {
				s.fp = resolve_file_policy(o, p, alloc, track_rules = false)
				s.has_fp = true
				s.file_o = options_with_policy(o, &s.fp)
				if e, eok := engine.entry_of_spec(s.fp.spec); eok {
					if .Xml_Arrays in e.caps && s.file_o.xml_arrays == .Schema && s.file_o.schema_file == "" {
						fmt.wprintf(usage_w, "stury: %s: xml_arrays=schema requires a schema binding\n", p)
						run_n = k
						usage_failed = true
						break
					}
					if s.file_o.quarantine != "" && s.file_o.schema_file != "" && e.tabular {
						fmt.wprintln(usage_w, "stury: --quarantine splits an input into records, and a CSV or TSV table is judged as one whole against a schema")
						run_n = k
						usage_failed = true
						break
					}
				}
				s.sc = nil
				if s.file_o.schema_file != "" {
					sc_ok: bool
					s.sc, sc_ok = schema_cache_get(sc_cache, &s.file_o, s.file_o.schema_file, usage_w, stdin_override)
					if !sc_ok {
						run_n = k
						usage_failed = true
						break
					}
				}
			}
			// Disable nested thread pools inside each per-file worker.
			s.file_o.threads = 1
		}

		if run_n > 0 {
			tape.fan_each(runner, run_n, run_slot, &job)
		}

		for k in 0 ..< run_n {
			s := &slots[k]
			if !par_file_buffers_flush_io(&s.bufs, osink, stderr_w) {
				return report_stdout_error(stderr_w, osink.io_err), has_open_err, worst, unrecorded_worst, total_bad, true, true
			}
			total_bad += s.bad_cnt
			unrecorded_worst = max(unrecorded_worst, s.unrecorded_worst)
			if s.open_err {
				has_open_err = true
				continue
			}
			if !par_file_buffers_merge_ci(&s.bufs, ci_ptr, s.path) { break }
			worst = max(worst, s.code)
			if osink.failed {
				return report_stdout_error(stderr_w, osink.io_err), has_open_err, worst, unrecorded_worst, total_bad, true, true
			}
		}

		if usage_failed {
			if strings.builder_len(usage_sb) > 0 && stderr_w.procedure != nil {
				_, _ = io.write_string(stderr_w, strings.to_string(usage_sb))
			}
			return EXIT_USAGE, has_open_err, worst, unrecorded_worst, total_bad, true, true
		}
	}
	return EXIT_OK, has_open_err, worst, unrecorded_worst, total_bad, true, false
}

// Writes the Basic report of `entries` against `sc` as a line of JSON. A report that cannot be made writes nothing.
@(private = "file")
write_basic_report_line :: proc(osink: ^Out_Stream, sc: ^schema.Compiled, entries: []engine.Check_Error, ropts: schema.Report_Options, alloc: runtime.Allocator) -> bool {
	with_schema := ropts
	with_schema.schema = &sc.doc if sc.owns_doc else nil
	uri := "" if strings.has_prefix(sc.description.uri, "file://") else sc.description.uri
	doc, berr := schema.write_basic_report(entries, uri, sc.description.bases[:], with_schema, alloc)
	if berr.kind != .None {
		schema.error_destroy(&berr)
		return true
	}
	defer tape.destroy_document(&doc)
	return write_doc_line(osink, &doc, engine.spec_of_id(.Json), {}, alloc)
}
