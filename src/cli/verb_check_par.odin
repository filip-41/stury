package cli

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:io"
import "core:strings"
import "core:sync"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/schema/schema"

// Parallel check execution (`stury check`).

@(private)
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
	had_records:   bool,
	oom:           bool,
}

@(private = "file")
check_slot_reset :: proc(s: ^Check_Chunk_Slot, ci: ^CI_Report) {
	bytes.buffer_reset(&s.out_buf)
	strings.builder_reset(&s.err_sb)
	if ci != nil { ci_report_reset(ci) }
	s.worst = EXIT_OK
	s.stopped_fatal = false
	s.had_records = false
	s.oom = false
}

@(private)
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
	is_mapped := false,
	line_offset: i64 = 0,
	byte_offset: u64 = 0,
	allow_bom := true,
	had_records_out: ^bool = nil,
	stopped_fatal_out: ^bool = nil,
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
	// budgeted allocator; reuse it so parallel chunks share one `--max-memory` cap instead of 2x.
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
		allow_bom:    bool,
		line_offset:  i64,
		byte_offset:  u64,
		released_val: u64,
		release_mu:   ^sync.Mutex,
		restored:     ^bool,
	}

	can_release := sc == nil && is_mapped
	released := u64(0)
	release_mu: sync.Mutex
	restored := false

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
		allow_bom    = allow_bom,
		line_offset  = line_offset,
		byte_offset  = byte_offset,
		release_mu   = &release_mu,
		restored     = &restored,
	}

	ensure_src_readable :: proc(j: ^Check_Job) {
		if j.released_val == 0 {
			return
		}
		sync.mutex_guard(j.release_mu)
		if !j.restored^ {
			restore_readonly_file_prefix(j.src, j.released_val)
			j.restored^ = true
		}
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

		no_snip := len(j.o.redact_paths) > 0
		it, ok := rec_loop_open(chunk_src, j.sp, .Lines, j.ro, j.o.skip_bad, j.disp, io.Writer{}, j.lalloc, line_offset = j.line_offset, allow_bom = j.allow_bom && c.lo == 0)
		if !ok {
			ensure_src_readable(j)
			if !report_tape_error(slot_ci, err_w, j.disp, it.open_err, chunk_src, j.sp, false, j.src, c.lo, &chunk_lidx, no_snippet = no_snip, line_offset = j.line_offset) { slot.oom = true }
			slot.worst = max(slot.worst, EXIT_RUNTIME)
			slot.stopped_fatal = !j.o.skip_bad
			return
		}
		defer rec_loop_close(&it)

		for rec, rinfo, err in rec_loop_next(&it) {
			slot.had_records = true
			if slot_ci != nil && slot_ci.oom {
				slot.oom = true
				return
			}
			if err != nil {
				ensure_src_readable(j)
				if !report_tape_error(slot_ci, err_w, j.disp, err, chunk_src, j.sp, j.o.skip_bad, j.src, c.lo, &chunk_lidx, no_snippet = no_snip, line_offset = j.line_offset) { slot.oom = true; return }
				slot.worst = max(slot.worst, EXIT_RUNTIME)
				continue
			}
			if j.sc != nil {
				// 1-based file byte offset is unique across all chunks and waves (>8 MiB files).
				rec_id := i64(j.byte_offset + c.lo + rinfo.lo) + 1
				rc := check_bytes_schema(j.o, j.sc, j.disp, rec, j.sp, rec_id, nil, &slot_osink, err_w, j.lalloc, j.src, c.lo + rinfo.lo, include_file = j.include_file, ci_rep = slot_ci, lidx = &chunk_lidx, line_offset = j.line_offset)
				slot.worst = max(slot.worst, rc)
				if slot_osink.failed || (slot_ci != nil && slot_ci.oom) {
					slot.oom = true
					return
				}
			} else if j.o.dups == .Refuse {
				if doc, berr := engine.build(rec, j.sp, j.ro, j.lalloc); berr != nil {
					ensure_src_readable(j)
					if !report_tape_error(slot_ci, err_w, j.disp, berr, rec, j.sp, false, j.src, c.lo + rinfo.lo, &chunk_lidx, no_snippet = no_snip, line_offset = j.line_offset) { slot.oom = true; return }
					slot.worst = max(slot.worst, EXIT_RUNTIME)
				} else {
					tape.destroy_document(&doc)
				}
			}
		}
		if it.tail_err != nil {
			ensure_src_readable(j)
			if !report_tape_error(slot_ci, err_w, j.disp, it.tail_err, chunk_src, j.sp, false, j.src, c.lo, &chunk_lidx, no_snippet = no_snip, line_offset = j.line_offset) { slot.oom = true }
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
		job.released_val = released if !restored else 0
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
			if slot.had_records && had_records_out != nil {
				had_records_out^ = true
			}
			worst = max(worst, slot.worst)
			if slot.stopped_fatal {
				if stopped_fatal_out != nil { stopped_fatal_out^ = true }
				return worst, true
			}
		}
		if can_release && !restored && worst == EXIT_OK && wave_n > 0 {
			release_readonly_file_prefix(src, &released, wave_chunks[wave_n - 1].hi)
		}
	}
	return worst, true
}

@(private)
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
	no_snippet := false,
	line_offset: i64 = 0,
	col_offset: i64 = 0,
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
	_ = report_tape_error(nil, stderr_w, disp, err, src, sp, ignoring = ignoring, place_src = place_src, place_off = place_off, no_snippet = no_snippet, line_offset = line_offset, col_offset = col_offset)
	return EXIT_RUNTIME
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

@(private)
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

	schema_shape_dep := !has_rules && o.schema_file != "" && (is_ddl_schema_path(o.schema_file) || o.schema_file == "-" || o.schema_table != "")
	base_sc: ^schema.Compiled
	if !has_rules && o.schema_file != "" && !schema_shape_dep {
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
					if !check_xml_arrays_schema_binding(&s.file_o, s.fp.spec, p, usage_w) {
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
				if schema_table_without_schema(&s.file_o, p, usage_w) {
					run_n = k
					usage_failed = true
					break
				}
				if s.file_o.schema_file != "" {
					s.file_o.schema_as_array = schema_array_for_file(&s.file_o, p, alloc)
					sc_ok: bool
					s.sc, sc_ok = schema_cache_get(sc_cache, &s.file_o, s.file_o.schema_file, usage_w, stdin_override)
					if !sc_ok {
						run_n = k
						usage_failed = true
						break
					}
				}
			} else if schema_shape_dep {
				// A DDL schema (including one sniffed from `--schema -`) compiles per input
				// shape (row vs array of rows), so the shared row variant cannot serve tabular files here.
				s.file_o.schema_as_array = schema_array_for_file(&s.file_o, p, alloc)
				sc_ok: bool
				s.sc, sc_ok = schema_cache_get(sc_cache, &s.file_o, s.file_o.schema_file, usage_w, stdin_override)
				if !sc_ok {
					run_n = k
					usage_failed = true
					break
				}
			} else if s.file_o.xml_arrays == .Schema && s.file_o.schema_file == "" {
				fsp, _ := detect_file_spec(&s.file_o, p, alloc)
				if !check_xml_arrays_schema_binding(&s.file_o, fsp, p, usage_w) {
					run_n = k
					usage_failed = true
					break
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
			if s.code == EXIT_USAGE {
				return EXIT_USAGE, has_open_err, worst, unrecorded_worst, total_bad, true, true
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
