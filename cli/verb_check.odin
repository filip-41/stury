package cli

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:io"
import "core:strings"
import "core:sync"
import "stury:engine"
import "stury:host"
import "stury:lib/core/tape"
import "stury:lib/schema/model"
import "stury:lib/schema/schema"

// ---- `stury check` ----

@(private = "file")
CHECK_PARALLEL_MIN_BYTES :: 64 * 1024
@(private = "file")
CHECK_WAVE_BYTES :: 8 << 20
@(private = "file")
CHECK_MAX_CHUNKS :: 64

@(private = "file")
Check_Alloc_Guard :: struct {
	lock:  sync.Mutex,
	inner: runtime.Allocator,
}

@(private = "file")
check_locked_alloc_fn :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_ptr: rawptr, old_size: int, loc := #caller_location) -> ([]u8, runtime.Allocator_Error) {
	g := (^Check_Alloc_Guard)(data)
	sync.mutex_guard(&g.lock)
	return g.inner.procedure(g.inner.data, mode, size, alignment, old_ptr, old_size, loc)
}

@(private = "file")
Check_Chunk_Slot :: struct {
	out_buf:       bytes.Buffer,
	err_sb:        strings.Builder,
	worst:         int,
	stopped_fatal: bool,
	oom:           bool,
}

@(private = "file")
check_slot_reset :: proc(s: ^Check_Chunk_Slot) {
	bytes.buffer_reset(&s.out_buf)
	strings.builder_reset(&s.err_sb)
	s.worst = EXIT_OK
	s.stopped_fatal = false
	s.oom = false
}

@(private = "file")
next_line_wave :: proc "contextless" (src: []u8, lo: u64, wave_bytes: u64) -> u64 {
	n := u64(len(src))
	if lo >= n || n - lo <= wave_bytes {
		return n
	}
	target := lo + wave_bytes
	if i := bytes.index_byte(src[target:], '\n'); i >= 0 {
		return target + u64(i) + 1
	}
	return n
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
	skip_release := false,
) -> (code: int, handled: bool) {
	if runner == nil || runner.threads <= 0 || len(src) < CHECK_PARALLEL_MIN_BYTES {
		return EXIT_OK, false
	}
	bom_len := u64(3) if (len(src) >= 3 && src[0] == 0xEF && src[1] == 0xBB && src[2] == 0xBF) else u64(0)
	if bom_len >= u64(len(src)) {
		return EXIT_OK, false
	}

	chunks: [CHECK_MAX_CHUNKS]tape.Record_Chunk
	first_hi := next_line_wave(src, bom_len, CHECK_WAVE_BYTES)
	nc := tape.cut_delim_chunks(src[:first_hi], bom_len, '\n', runner, chunks[:])
	if nc < 2 {
		return EXIT_OK, false
	}

	guard := Check_Alloc_Guard{inner = alloc}
	lalloc := alloc if alloc.procedure == runtime.heap_allocator().procedure else runtime.Allocator{procedure = check_locked_alloc_fn, data = &guard}

	max_slots := min(CHECK_MAX_CHUNKS, max(nc, (runner.threads + 1) * 4))
	slots, serr := make([]Check_Chunk_Slot, max_slots, lalloc)
	if serr != nil {
		return EXIT_OK, false
	}
	for &s in slots {
		bytes.buffer_init_allocator(&s.out_buf, 0, 0, lalloc)
		s.err_sb = strings.builder_make(lalloc)
	}
	defer if !skip_release {
		for &s in slots {
			bytes.buffer_destroy(&s.out_buf)
			strings.builder_destroy(&s.err_sb)
		}
		delete(slots, lalloc)
	}

	Check_Job :: struct {
		o:      ^Options,
		sc:     ^schema.Compiled,
		disp:   string,
		src:    []u8,
		sp:     engine.Spec,
		ro:     tape.Options,
		chunks: []tape.Record_Chunk,
		slots:  []Check_Chunk_Slot,
		lalloc: runtime.Allocator,
	}

	chunk_ro := ro
	chunk_ro.runner = nil
	job := Check_Job{
		o      = o,
		sc     = sc,
		disp   = disp,
		src    = src,
		sp     = sp,
		ro     = chunk_ro,
		slots  = slots,
		lalloc = lalloc,
	}

	run_chunk :: proc(arg: rawptr, k: int) {
		j := (^Check_Job)(arg)
		c := j.chunks[k]
		slot := &j.slots[k]
		chunk_src := j.src[c.lo:c.hi]
		err_w := strings.to_writer(&slot.err_sb)
		slot_osink: Out_Stream
		out_stream_init(&slot_osink, bytes.buffer_to_stream(&slot.out_buf), false, false)

		it, ok := rec_loop_open(chunk_src, j.sp, .Lines, j.ro, j.o.skip_bad, j.disp, io.Writer{}, j.lalloc)
		if !ok {
			_ = print_tape_error(err_w, j.disp, it.open_err, chunk_src, j.sp, false, j.src, c.lo)
			slot.worst = max(slot.worst, EXIT_RUNTIME)
			slot.stopped_fatal = !j.o.skip_bad
			return
		}
		defer rec_loop_close(&it)

		for rec, rinfo, err in rec_loop_next(&it) {
			if err != nil {
				_ = print_tape_error(err_w, j.disp, err, chunk_src, j.sp, ignoring = j.o.skip_bad, place_src = j.src, place_off = c.lo)
				slot.worst = max(slot.worst, EXIT_RUNTIME)
				continue
			}
			if j.sc != nil {
				rc := check_bytes_schema(j.o, j.sc, j.disp, rec, j.sp, 0, nil, &slot_osink, err_w, j.lalloc, j.src, c.lo + rinfo.lo)
				slot.worst = max(slot.worst, rc)
				if slot_osink.failed {
					slot.oom = true
					return
				}
			} else if j.o.dups == .Refuse {
				if doc, berr := engine.build(rec, j.sp, j.ro, j.lalloc); berr != nil {
					_ = print_tape_error(err_w, j.disp, berr, rec, j.sp, false, j.src, c.lo + rinfo.lo)
					slot.worst = max(slot.worst, EXIT_RUNTIME)
				} else {
					tape.destroy_document(&doc)
				}
			}
		}
		if it.tail_err != nil {
			_ = print_tape_error(err_w, j.disp, it.tail_err, chunk_src, j.sp, false, j.src, c.lo)
			slot.worst = max(slot.worst, EXIT_RUNTIME)
			slot.stopped_fatal = !j.o.skip_bad
		}
		if !out_stream_flush(&slot_osink) {
			slot.oom = true
		}
	}

	worst := EXIT_OK
	win_lo, win_hi := bom_len, first_hi
	wave_idx := 0
	for win_lo < u64(len(src)) {
		wave_n := nc
		if wave_idx > 0 {
			win_hi = next_line_wave(src, win_lo, CHECK_WAVE_BYTES)
			wave_n = tape.cut_delim_chunks(src[:win_hi], win_lo, '\n', runner, chunks[:max_slots])
			if wave_n < 2 {
				chunks[0] = {lo = win_lo, hi = win_hi, end_pos = win_hi}
				wave_n = 1
			}
			for k in 0 ..< wave_n {
				check_slot_reset(&slots[k])
			}
		}
		job.chunks = chunks[:wave_n]
		tape.fan_each(runner, wave_n, run_chunk, &job)

		for k in 0 ..< wave_n {
			slot := &slots[k]
			if bytes.buffer_length(&slot.out_buf) > 0 {
				if !out_stream_write(osink, bytes.buffer_to_bytes(&slot.out_buf)) {
					return EXIT_USAGE, true
				}
			}
			if strings.builder_len(slot.err_sb) > 0 && stderr_w.procedure != nil {
				_, _ = io.write_string(stderr_w, strings.to_string(slot.err_sb))
			}
			if slot.oom {
				fmt.wprintln(stderr_w, "stury: error: out of memory")
				return EXIT_RUNTIME, true
			}
			worst = max(worst, slot.worst)
			if slot.stopped_fatal {
				return worst, true
			}
		}
		win_lo = win_hi
		wave_idx += 1
	}
	return worst, true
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
	alloc: runtime.Allocator,
	single_file := false,
	skip_release := false,
) -> (code: int, open_err: bool) {
	v, rok := read_input_view(p, stdin_override, stderr_w, alloc)
	if !rok { return EXIT_OK, true }
	defer if !skip_release { input_view_release(&v) }
	src := v.data

	disp := "<stdin>" if p == "-" else p
	sp, fr := detect_file_spec(o, p)
	e, _ := engine.entry_of_spec(sp)
	cur_runner := runner
	if cur_runner == nil && o.threads != 1 && !e.tabular && e.id == .Json && fr == .Lines && len(src) >= CHECK_PARALLEL_MIN_BYTES && !o.unbuffered && !qw.active {
		cur_runner = ensure_lazy_pool(nil, lazy_pool, has_lazy_pool, o, i64(len(src)) if single_file else 0)
	}
	ro := read_opts_of(o, sp, cur_runner)

	if e.family == .Json && fr == .Single && len(bytes.trim_space(src)) == 0 {
		fmt.wprintf(stderr_w, "stury: parse error (%s): No JSON text\n", disp)
		return EXIT_RUNTIME, false
	}
	if !e.tabular && (fr == .Lines || fr == .Seq) {
		if e.id == .Json && fr == .Lines && !qw.active && !o.unbuffered && cur_runner != nil && cur_runner.threads > 0 {
			if pcode, handled := check_lines_parallel(o, sc, disp, src, sp, ro, osink, stderr_w, cur_runner, alloc, skip_release); handled {
				return pcode, false
			}
		}
		it, ok := rec_loop_open(src, sp, fr, ro, o.skip_bad, disp, stderr_w, alloc)
		if !ok { return EXIT_RUNTIME, false }
		defer rec_loop_close(&it)
		worst := EXIT_OK
		rec_no := i64(0)
		for rec, rinfo, err in rec_loop_next(&it) {
			rec_no += 1
			if err != nil {
				_ = print_tape_error(stderr_w, disp, err, src, sp, ignoring = o.skip_bad)
				worst = max(worst, EXIT_RUNTIME)
				if qw.active { _ = quarantine_write_bad(qw, rec_no, disp, err, rec, sp, alloc, src) }
				continue
			}
			if sc != nil {
				worst = max(worst, check_bytes_schema(o, sc, disp, rec, sp, rec_no, qw, osink, stderr_w, alloc, src, rinfo.lo))
			} else if o.dups == .Refuse && !e.tabular {
				if doc, berr := engine.build(rec, sp, ro, alloc); berr != nil {
					_ = print_tape_error(stderr_w, disp, berr, rec, sp, false, src, rinfo.lo)
					worst = max(worst, EXIT_RUNTIME)
					if qw.active { _ = quarantine_write_bad(qw, rec_no, disp, berr, rec, sp, alloc, src, rinfo.lo) }
				} else {
					tape.destroy_document(&doc)
				}
			}
		}
		if it.tail_err != nil { worst = max(worst, EXIT_RUNTIME) }
		return worst, false
	}
	if sc != nil {
		return check_bytes_schema(o, sc, disp, src, sp, 1, qw, osink, stderr_w, alloc), false
	}
	err: tape.Error
	if o.dups == .Refuse && e.format != nil && .Names_Ahead not_in e.format.caps {
		doc, berr := engine.build(src, sp, ro, alloc)
		err = berr
		tape.destroy_document(&doc)
	} else {
		err = engine.validate(src, sp, ro, alloc)
	}
	if err != nil {
		_ = print_tape_error(stderr_w, disp, err, src, sp)
		return EXIT_RUNTIME, false
	}
	return EXIT_OK, false
}

run_check :: proc(o: ^Options, stdin_override: Maybe([]u8), stdout_w, stderr_w: io.Writer, runner: ^tape.Runner, alloc: runtime.Allocator, rctx: ^Run_Ctx = nil) -> int {
	fast_exit := rctx_fast_exit(rctx)
	sc: ^schema.Compiled
	if o.schema_file != "" {
		ok: bool
		sc, _, ok = compile_schema_file(o, o.schema_file, stderr_w, alloc)
		if !ok { return EXIT_USAGE }
	}
	defer if !fast_exit { schema.destroy(sc) }

	qw: Quarantine_Writer
	if o.quarantine != "" && !quarantine_open(&qw, o.quarantine, stderr_w, alloc) {
		return EXIT_USAGE
	}
	defer quarantine_close(&qw, stderr_w)

	lazy_pool: host.Pool
	has_lazy_pool := false
	defer if has_lazy_pool && !fast_exit { host.pool_destroy(&lazy_pool) }

	osink: Out_Stream
	out_stream_init(&osink, stdout_w, o.unbuffered, false, rctx_wrote_ptr(rctx))
	fb := [1]string{"-"}
	paths := o.files[:] if len(o.files) > 0 else fb[:]
	has_open_err, worst := false, EXIT_OK

	for p, pidx in paths {
		code, oerr := check_one_file(o, sc, p, stdin_override, &qw, &osink, stderr_w, runner, &lazy_pool, &has_lazy_pool, alloc, len(paths) == 1, fast_exit && pidx == len(paths) - 1)
		if oerr { has_open_err = true; continue }
		worst = max(worst, code)
		if osink.failed { return report_stdout_error(stderr_w, osink.io_err) }
	}
	if !out_stream_flush(&osink) { return report_stdout_error(stderr_w, osink.io_err) }
	if qw.write_failed || has_open_err { return EXIT_USAGE }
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
) -> int {
	fail_walk :: proc(err: tape.Error, display: string, src: []u8, sp: engine.Spec, rec_no: i64, qw: ^Quarantine_Writer, stderr_w: io.Writer, alloc: runtime.Allocator, place_src: []u8, place_off: u64) -> int {
		_ = print_tape_error(stderr_w, display, err, src, sp, false, place_src, place_off)
		if qw != nil && qw.active { _ = quarantine_write_bad(qw, rec_no, display, err, src, sp, alloc, place_src, place_off) }
		return EXIT_RUNTIME
	}

	sink: engine.Check_Sink
	engine.check_sink_init(&sink, alloc)
	defer engine.check_sink_destroy(&sink)

	psrc := place_src if len(place_src) > 0 else src
	e, _ := engine.entry_of_spec(sp)
	use_doc := (e.family == .Dsv && o.dsv_tolerate != {}) || (e.family == .Xml && (o.xml_tolerate != {} || o.xml_arrays != .Auto))
	res: engine.Check_Result
	if use_doc {
		doc, berr := engine.build(src, sp, read_opts_of(o, sp, nil), alloc)
		if berr != nil { return fail_walk(berr, display, src, sp, rec_no, qw, stderr_w, alloc, place_src, place_off) }
		defer tape.destroy_document(&doc)
		if e.family == .Xml && o.xml_arrays == .Schema {
			if nerr := engine.apply_xml_arrays(&doc, .Schema, sc.description, alloc); nerr != nil {
				return fail_walk(nerr, display, src, sp, rec_no, qw, stderr_w, alloc, place_src, place_off)
			}
		}
		check_dups := tape.Duplicates.All if (e.family == .Xml && o.xml_arrays != .Auto && (o.dups == .Default || o.dups == .Group)) else o.dups
		res = engine.check_document(&doc, &sc.plan, {dups = check_dups, budget = o.budget}, &sink, alloc)
	} else {
		dopts := o.dsv_in if (e.family == .Dsv && (o.dsv_in_set || o.infer)) else {}
		yopts := tape.Yaml_Options{dialect = o.yaml_schema} if (e.family == .Yaml && o.yaml_schema_set) else {}
		res = engine.check_schema(src, sp, &sc.plan, {dups = o.dups, budget = o.budget}, &sink, alloc, dopts, yopts)
	}
	defer engine.check_result_destroy(&res)

	if res.err.walk_err != nil {
		return fail_walk(res.err.walk_err, display, src, sp, rec_no, qw, stderr_w, alloc, place_src, place_off)
	}
	if res.valid {
		if o.report == .Basic && !write_basic_report_line(osink, sc, nil, {file = display}, alloc) { return EXIT_USAGE }
		return EXIT_OK
	}

	if qw != nil && qw.active {
		_ = quarantine_write_invalid(qw, rec_no, display, sink.entries[:], src, alloc, place_src, place_off, o.redact_paths[:])
	}
	entries, truncated := sink.entries[:], false
	if o.max_errors > 0 && len(entries) > o.max_errors {
		entries, truncated = entries[:o.max_errors], true
	}
	switch o.report {
	case .Lines:
		lidx := tape.Line_Index{allocator = alloc}
		defer tape.destroy_line_index(&lidx)
		snip_buf: [1024]u8
		for ce in entries {
			off := min(place_off + ce.at, u64(len(psrc)))
			pl := tape.offset_place(psrc, &lidx, off, 0, 1, alloc)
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
	case .Basic:
		if !write_basic_report_line(osink, sc, entries, {file = display, truncated = truncated}, alloc) { return EXIT_USAGE }
	case .Problem:
		me, me_ok := make_problem_entries(entries, alloc)
		if !me_ok {
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			return EXIT_RUNTIME
		}
		defer free_problem_entries(me, alloc)
		tt: engine.Write_Token_Tape
		if engine.token_tape_start(&tt, false, 0, alloc) == nil {
			defer engine.token_tape_drop(&tt)
			popts := model.Problem_Opts{redact_paths = o.redact_paths[:]}
			if model.write_problem_tokens(&tt, me, "Invalid input", 422, "", truncated, alloc, popts) == nil {
				if doc, derr := engine.token_tape_document(&tt); derr == nil {
					if !write_doc_line(osink, &doc, engine.spec_of_id(.Json), {}, alloc) { return EXIT_USAGE }
				}
			}
		}
	}
	return EXIT_FALSY
}

// Writes the Basic report of `entries` against `sc` as a line of JSON. A report that cannot be made writes nothing.
@(private = "file")
write_basic_report_line :: proc(osink: ^Out_Stream, sc: ^schema.Compiled, entries: []engine.Check_Error, ropts: schema.Report_Options, alloc: runtime.Allocator) -> bool {
	with_schema := ropts
	with_schema.schema = &sc.doc if sc.owns_doc else nil
	doc, berr := schema.write_basic_report(entries, sc.description.uri, sc.description.bases[:], with_schema, alloc)
	if berr.kind != .None {
		schema.error_destroy(&berr)
		return true
	}
	defer tape.destroy_document(&doc)
	return write_doc_line(osink, &doc, engine.spec_of_id(.Json), {}, alloc)
}
