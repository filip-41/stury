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
import "stury:stury"

// Parallel check execution (`stury check`).

@(private)
CHECK_PARALLEL_MIN_BYTES :: 64 * 1024
@(private = "file")
CHECK_WAVE_BYTES :: 8 << 20
@(private = "file")
CHECK_MAX_CHUNKS :: 64

@(private = "file")
Check_Chunk_Slot :: struct {
	bufs:          Par_File_Buffers,
	worst:         int,
	stopped_fatal: bool,
	had_records:   bool,
	oom:           bool,
}

@(private)
check_lines_parallel :: proc(
	o: ^Options,
	sc: ^schema.Compiled,
	sq_chk: ^Sq_Check_State,
	disp: string,
	src: []u8,
	sp: engine.Spec,
	ro: tape.Options,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	runner: ^tape.Runner,
	alloc: runtime.Allocator,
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
	// When `ci_rep != nil && o.budget.memory > 0`, `ci_rep.alloc` is already the caller's thread-safe
	// budgeted allocator; reuse it so parallel chunks share one `--max-memory` cap instead of 2x.
	vb: Verb_Budget
	balloc := ci_rep.alloc if (ci_rep != nil && o.budget.memory > 0) else (verb_budget_init(&vb, alloc, o.budget.memory) if o.budget.memory > 0 else lalloc)
	defer verb_budget_destroy(&vb, skip_release)

	max_slots := min(CHECK_MAX_CHUNKS, max(wave.first_nc, (runner.threads + 1) * 4))
	wave.max_chunks = max_slots
	slots, serr := make([]Check_Chunk_Slot, max_slots, lalloc)
	if serr != nil {
		return EXIT_OK, false
	}
	ci_base := ci_rep.base_dir if ci_rep != nil else ""
	for &s in slots {
		par_file_buffers_init(&s.bufs, lalloc, ci_rep, "stury check", ci_base, ci_alloc = balloc)
	}
	defer if !skip_release {
		for &s in slots { par_file_buffers_destroy(&s.bufs) }
		delete(slots, lalloc)
	}

	Check_Job :: struct {
		o:            ^Options,
		sc:           ^schema.Compiled,
		sq_chk:       ^Sq_Check_State,
		disp:         string,
		src:          []u8,
		sp:           engine.Spec,
		e:            engine.Format_Entry,
		ro:           tape.Options,
		chunks:       []tape.Record_Chunk,
		slots:        []Check_Chunk_Slot,
		lalloc:       runtime.Allocator,
		allow_bom:    bool,
		line_offset:  i64,
		byte_offset:  u64,
		released_val: u64,
		release_mu:   ^sync.Mutex,
		restored:     ^bool,
	}

	can_release := sc == nil && sq_chk == nil && is_mapped
	released := u64(0)
	release_mu: sync.Mutex
	restored := false

	chunk_ro := ro
	chunk_ro.runner = nil
	if o.budget.memory > 0 { chunk_ro.scratch = balloc }
	fe, _ := engine.entry_of_spec(sp)
	job := Check_Job{
		o            = o,
		sc           = sc,
		sq_chk       = sq_chk,
		disp         = disp,
		src          = src,
		sp           = sp,
		e            = fe,
		ro           = chunk_ro,
		slots        = slots,
		lalloc       = balloc,
		allow_bom    = allow_bom,
		line_offset  = line_offset,
		byte_offset  = byte_offset,
		release_mu   = &release_mu,
		restored     = &restored,
	}

	ensure_src_readable :: proc(j: ^Check_Job) {
		if j.released_val == 0 { return }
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
		slot_ci := &slot.bufs.ci if slot.bufs.has_ci else nil
		chunk_src := j.src[c.lo:c.hi]
		err_w := strings.to_writer(&slot.bufs.err_sb)
		slot_osink: Out_Stream
		out_stream_init(&slot_osink, bytes.buffer_to_stream(&slot.bufs.out_buf), false, false)
		chunk_lidx := tape.Line_Index{allocator = j.lalloc}
		defer tape.destroy_line_index(&chunk_lidx)

		chunk_sq: Sq_Check_State
		chunk_sq_ptr: ^Sq_Check_State
		if j.sq_chk != nil {
			w_sq, wok := stury.session_acquire_worker(&j.sq_chk.sh.session)
			if !wok {
				slot.oom = true
				return
			}
			chunk_sq = {prog = j.sq_chk.prog, sh = j.sq_chk.sh, worker = w_sq}
			chunk_sq_ptr = &chunk_sq
		}
		defer if chunk_sq.worker != nil { stury.session_release_worker(&j.sq_chk.sh.session, chunk_sq.worker) }

		no_snip := len(j.o.redact_paths) > 0
		it, ok := rec_loop_open(chunk_src, j.sp, .Lines, j.ro, false, j.disp, io.Writer{}, j.lalloc, line_offset = j.line_offset, allow_bom = j.allow_bom && c.lo == 0)
		if !ok {
			ensure_src_readable(j)
			if !report_tape_error(slot_ci, err_w, j.disp, it.open_err, chunk_src, j.sp, false, j.src, c.lo, &chunk_lidx, no_snippet = no_snip, line_offset = j.line_offset) { slot.oom = true }
			slot.worst = max(slot.worst, EXIT_RUNTIME)
			slot.stopped_fatal = true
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
				if !report_tape_error(slot_ci, err_w, j.disp, err, chunk_src, j.sp, false, j.src, c.lo, &chunk_lidx, no_snippet = no_snip, line_offset = j.line_offset) { slot.oom = true; return }
				slot.worst = max(slot.worst, EXIT_RUNTIME)
				continue
			}
			if chunk_sq_ptr != nil {
				rec_id := i64(j.byte_offset + c.lo + rinfo.lo) + 1
				rc := check_bytes_sq(j.o, chunk_sq_ptr, j.disp, rec, j.sp, j.e, rec_id, nil, &slot_osink, err_w, j.lalloc, j.src, c.lo + rinfo.lo, ci_rep = slot_ci, lidx = &chunk_lidx, line_offset = j.line_offset)
				slot.worst = max(slot.worst, rc)
				if slot_osink.failed || (slot_ci != nil && slot_ci.oom) {
					slot.oom = true
					return
				}
				if rc == EXIT_RUNTIME && !j.o.skip_bad {
					slot.stopped_fatal = true
					return
				}
			} else if j.sc != nil {
				// 1-based file byte offset is unique across all chunks and waves (>8 MiB files).
				rec_id := i64(j.byte_offset + c.lo + rinfo.lo) + 1
				rc := check_bytes_schema(j.o, j.sc, j.disp, rec, j.sp, rec_id, nil, &slot_osink, err_w, j.lalloc, j.src, c.lo + rinfo.lo, ci_rep = slot_ci, lidx = &chunk_lidx, line_offset = j.line_offset)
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
			slot.stopped_fatal = true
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
				s := &slots[k]
				par_file_buffers_reset(&s.bufs)
				s.worst, s.stopped_fatal, s.had_records, s.oom = EXIT_OK, false, false, false
			}
		}
		job.chunks = wave_chunks
		job.released_val = released if !restored else 0
		tape.fan_each(runner, wave_n, run_chunk, &job)

		for k in 0 ..< wave_n {
			slot := &slots[k]
			if !par_file_buffers_flush_io(&slot.bufs, osink, stderr_w) {
				return EXIT_USAGE, true
			}
			if ci_rep != nil && (len(slot.bufs.ci.findings) > 0 || slot.bufs.ci.oom) {
				if !ci_report_merge(ci_rep, &slot.bufs.ci) {
					slot.oom = true
				}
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
check_prepare_file_schema :: proc(
	fpc: ^File_Policy_Ctx,
	base_o: ^Options,
	path: string,
	sc_cache: ^Schema_Cache,
	base_sc: ^schema.Compiled,
	stdin_override: Maybe([]u8),
	err_w: io.Writer,
	alloc: runtime.Allocator,
) -> (sc: ^schema.Compiled, ok: bool) {
	file_o := &fpc.opts
	sc = nil if fpc.applied else base_sc
	need_check := fpc.applied || (base_o.quarantine != "" && base_o.schema_file != "") || (file_o.xml_arrays == .Schema && file_o.schema_file == "")
	if need_check {
		sp := fpc.spec
		if !fpc.applied { sp, _ = detect_file_spec(file_o, path, alloc) }
		if !check_xml_arrays_schema_binding(file_o, sp, path, err_w) { return nil, false }
		if file_o.quarantine != "" && file_o.schema_file != "" && !file_o.records {
			if e, eok := engine.entry_of_spec(sp); eok && e.tabular {
				fmt.wprintln(err_w, "stury: --quarantine splits an input into records, and a CSV or TSV table is judged as one whole against a schema (pass --records for per-row checking)")
				return nil, false
			}
		}
	}
	if file_spec_is_explicit(file_o, path, alloc) && schema_table_without_schema(file_o, path, err_w) {
		return nil, false
	}
	if file_o.schema_file != "" && sc == nil {
		file_o.schema_as_array = schema_array_for_file(file_o, path, alloc)
		sc, ok = schema_cache_get(sc_cache, file_o, file_o.schema_file, err_w, stdin_override)
		return
	}
	return sc, true
}

@(private = "file")
Check_File_Slot :: struct {
	using base:       Par_File_Slot,
	sc:               ^schema.Compiled,
	bad_cnt:          i64,
	unrecorded_worst: int,
}

@(private = "file")
Check_Wave_Ctx :: struct {
	o:                ^Options,
	sc_cache:         ^Schema_Cache,
	sq_chk:           ^Sq_Check_State,
	stdin_override:   Maybe([]u8),
	base_sc:          ^schema.Compiled,
	unrecorded_worst: int,
	total_bad:        i64,
}

@(private)
check_files_parallel :: proc(
	o: ^Options,
	sc_cache: ^Schema_Cache,
	sq_chk: ^Sq_Check_State,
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
	base_sc: ^schema.Compiled
	if sq_chk == nil {
		sc_ok: bool
		base_sc, sc_ok = par_prepare_base_schema(o, sc_cache, has_rules, true, stdin_override, stderr_w)
		if !sc_ok { return EXIT_USAGE, false, EXIT_OK, EXIT_OK, 0, true, true }
	}

	w := Par_Wave_State{
		osink = osink, stderr_w = stderr_w, alloc = alloc, lalloc = lalloc,
		ci_ptr = ci_ptr, ci_suite = "stury check", report_base_dir = report_base_dir,
		skip_cleanup = fast_exit, stop_on_usage = true,
	}
	wctx := Check_Wave_Ctx{
		o = o, sc_cache = sc_cache, sq_chk = sq_chk, stdin_override = stdin_override,
		base_sc = base_sc,
	}
	ops := Par_File_Wave_Ops(Check_File_Slot, Check_Wave_Ctx){
		prepare_slot = proc(w: ^Par_Wave_State, c: ^Check_Wave_Ctx, s: ^Check_File_Slot, raw_path: string, _: int, usage_w: io.Writer) -> bool {
			s.bad_cnt, s.unrecorded_worst = 0, EXIT_OK
			s.path, s.fpc = file_policy_ctx_resolve(c.o, raw_path, w.alloc)
			if c.sq_chk == nil {
				sc_ok: bool
				s.sc, sc_ok = check_prepare_file_schema(&s.fpc, c.o, s.path, c.sc_cache, c.base_sc, c.stdin_override, usage_w, w.alloc)
				if !sc_ok { return false }
			}
			s.fpc.opts.threads = 1
			return true
		},
		run_slot = proc(w: ^Par_Wave_State, c: ^Check_Wave_Ctx, s: ^Check_File_Slot) {
			slot_osink: Out_Stream
			out_stream_init(&slot_osink, bytes.buffer_to_stream(&s.bufs.out_buf), false, false)
			dummy_qw: Quarantine_Writer
			slot_ci := &s.bufs.ci if w.ci_ptr != nil else nil
			slot_sq: Sq_Check_State
			slot_sq_ptr: ^Sq_Check_State
			if c.sq_chk != nil {
				w_sq, wok := stury.session_acquire_worker(&c.sq_chk.sh.session)
				if !wok {
					s.code = EXIT_RUNTIME
					fmt.wprintln(strings.to_writer(&s.bufs.err_sb), "stury: error: out of memory")
					return
				}
				slot_sq = {prog = c.sq_chk.prog, sh = c.sq_chk.sh, worker = w_sq}
				slot_sq_ptr = &slot_sq
			}
			defer if slot_sq.worker != nil { stury.session_release_worker(&c.sq_chk.sh.session, slot_sq.worker) }
			s.code, s.open_err = check_one_file(
				&s.fpc.opts, s.sc, slot_sq_ptr, s.path, c.stdin_override, &dummy_qw,
				&slot_osink, strings.to_writer(&s.bufs.err_sb),
				nil, nil, nil, &s.bad_cnt, w.lalloc,
				single_file = false, skip_release = false,
				ci_rep = slot_ci, unrecorded_worst = &s.unrecorded_worst,
			)
			_ = out_stream_flush(&slot_osink)
		},
		on_drain = proc(_: ^Par_Wave_State, c: ^Check_Wave_Ctx, s: ^Check_File_Slot) -> bool {
			c.total_bad += s.bad_cnt
			c.unrecorded_worst = max(c.unrecorded_worst, s.unrecorded_worst)
			return true
		},
	}

	par_file_wave_run(Check_File_Slot, paths, runner, &w, &wctx, ops)
	return w.fatal_code, w.has_open_err, w.worst, wctx.unrecorded_worst, wctx.total_bad, w.handled, w.fatal_ret
}
