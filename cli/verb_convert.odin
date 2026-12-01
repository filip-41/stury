package cli

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:io"
import "core:slice"
import "core:strings"
import "stury:engine"
import "stury:jq"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:lib/schema/schema"

// ---- `stury fmt` ----

@(private = "file")
format_single_doc_to :: proc(
	dst_w: io.Writer,
	o: ^Options,
	sc: ^schema.Compiled,
	src: []u8,
	sp, to_sp: engine.Spec,
	ro: tape.Options,
	wopts: engine.Write_Options,
	alloc: runtime.Allocator,
) -> (dropped: tape.Facts, err: engine.Format_Error) {
	e, _ := engine.entry_of_spec(sp)
	need_xml_schema := e.family == .Xml && o.xml_arrays == .Schema && sc != nil
	if o.to_render != .None || need_xml_schema {
		doc, berr := engine.build(src, sp, ro, alloc)
		if berr != nil { return {}, berr }
		defer tape.destroy_document(&doc)
		if need_xml_schema {
			if nerr := engine.apply_xml_arrays(&doc, .Schema, sc.description, alloc); nerr != nil {
				return {}, nerr
			}
		}
		if o.to_render != .None {
			if werr := write_doc_render_to(dst_w, &doc, o.to_render, o.sort_keys, o.compact, o.dsv_out.no_header, tape.ROOT, alloc); werr != nil {
				return {}, werr
			}
			return {}, nil
		}
		wdr, werr := engine.write_to(dst_w, &doc, to_sp, wopts, alloc)
		if werr != nil { return wdr, werr }
		return wdr, nil
	}
	return engine.format_to(dst_w, src, sp, to_sp, ro, wopts, alloc)
}

@(private = "file")
fmt_one_file :: proc(
	o: ^Options,
	sc: ^schema.Compiled,
	p: string,
	stdin_override: Maybe([]u8),
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	runner: ^tape.Runner,
	alloc: runtime.Allocator,
	skip_release := false,
) -> (code: int, open_err: bool, io_fatal: bool) {
	v, rok := read_input_view(p, stdin_override, stderr_w, alloc, allow_mmap = !o.in_place)
	if !rok { return EXIT_OK, true, false }
	defer if !skip_release { input_view_release(&v) }
	src := v.data

	disp := "<stdin>" if p == "-" else p
	sp, fr := detect_file_spec(o, p)
	e, _ := engine.entry_of_spec(sp)
	ro := read_opts_of(o, sp, runner)
	to_sp := o.to_spec if o.has_to else sp
	to_e, _ := engine.entry_of_spec(to_sp)
	wopts := make_write_opts(o, to_sp, 0 if (!o.indent_set && (fr == .Lines || o.to_framing == .Lines)) else o.indent)

	if sc != nil {
		if chk := check_bytes_schema(o, sc, disp, src, sp, 1, nil, osink, stderr_w, alloc); chk != EXIT_OK {
			return chk, false, false
		}
	}

	if !o.check && !o.in_place && (e.tabular || (fr != .Lines && fr != .Seq)) {
		before_bytes := osink.total_written
		dropped, ferr := format_single_doc_to(out_stream_writer(osink), o, sc, src, sp, to_sp, ro, wopts, alloc)
		if ferr != nil {
			fcode := report_format_error(ferr, disp, src, sp, osink, stderr_w, alloc)
			return fcode, false, fcode == EXIT_USAGE
		}
		if !to_e.binary && (osink.total_written == before_bytes || osink.last_byte != '\n') {
			nl := [1]u8{'\n'}
			if !out_stream_write(osink, nl[:]) { return EXIT_USAGE, false, true }
		}
		if osink.unbuffered && !out_stream_flush(osink) { return EXIT_USAGE, false, true }
		if o.diff_facts && dropped != {} { fmt.wprintf(stderr_w, "stury: note (%s): dropped %v\n", disp, dropped) }
		return EXIT_OK, false, false
	}

	formatted: []u8
	dropped: tape.Facts
	if !e.tabular && (fr == .Lines || fr == .Seq) {
		it, ok := rec_loop_open(src, sp, fr, ro, false, disp, stderr_w, alloc)
		if !ok { return EXIT_RUNTIME, false, false }
		defer rec_loop_close(&it)

		if o.to_render != .None {
			docs, derr := make([dynamic]tape.Document, alloc)
			if derr != nil {
				fmt.wprintln(stderr_w, "stury: error: out of memory")
				return EXIT_RUNTIME, false, false
			}
			defer {
				for &d in docs { tape.destroy_document(&d) }
				delete(docs)
			}
			for rec, rinfo, err in rec_loop_next(&it) {
				if err != nil { _ = print_tape_error(stderr_w, disp, err, src, sp); return EXIT_RUNTIME, false, false }
				d, berr := engine.build(rec, sp, ro, alloc)
				if berr != nil { _ = print_tape_error(stderr_w, disp, berr, rec, sp, false, src, rinfo.lo); return EXIT_RUNTIME, false, false }
				if _, aerr := append(&docs, d); aerr != nil {
					tape.destroy_document(&d)
					fmt.wprintln(stderr_w, "stury: error: out of memory")
					return EXIT_RUNTIME, false, false
				}
			}
			if it.tail_err != nil { return EXIT_RUNTIME, false, false }
			wtxt: []u8
			werr: engine.Write_Error
			ropts := engine.Render_Options{sort_keys = o.sort_keys, compact = o.compact, no_header = o.dsv_out.no_header}
			if o.to_render == .Table {
				wtxt, werr = engine.write_table_docs(docs[:], ropts, alloc)
			} else {
				wtxt, werr = engine.write_markdown_docs(docs[:], ropts, alloc)
			}
			if werr != nil {
				fcode := report_format_error(werr, disp, src, sp, osink, stderr_w, alloc)
				return fcode, false, fcode == EXIT_USAGE
			}
			formatted = wtxt
		} else {
			fb_out, ferr0 := make([dynamic]u8, 0, len(src), alloc)
			if ferr0 != nil {
				fmt.wprintln(stderr_w, "stury: error: out of memory")
				return EXIT_RUNTIME, false, false
			}
			fb_ok := false
			defer if !fb_ok { delete(fb_out) }
			for rec, rinfo, err in rec_loop_next(&it) {
				if err != nil { _ = print_tape_error(stderr_w, disp, err, src, sp); return EXIT_RUNTIME, false, false }
				if o.to_framing == .Seq || fr == .Seq {
					if _, aerr := append(&fb_out, 0x1e); aerr != nil {
						fmt.wprintln(stderr_w, "stury: error: out of memory")
						return EXIT_RUNTIME, false, false
					}
				}
				part, dr, ferr := engine.format(rec, sp, to_sp, ro, wopts, alloc)
				if ferr != nil { _ = report_format_error(ferr, disp, rec, sp, osink, stderr_w, alloc, src, rinfo.lo); return EXIT_RUNTIME, false, false }
				dropped += dr
				_, a1 := append(&fb_out, ..part)
				delete(part, alloc)
				if a1 != nil {
					fmt.wprintln(stderr_w, "stury: error: out of memory")
					return EXIT_RUNTIME, false, false
				}
				if _, a2 := append(&fb_out, '\n'); a2 != nil {
					fmt.wprintln(stderr_w, "stury: error: out of memory")
					return EXIT_RUNTIME, false, false
				}
			}
			if it.tail_err != nil { return EXIT_RUNTIME, false, false }
			fb_ok = true
			formatted = fb_out[:]
		}
	} else {
		buf: bytes.Buffer
		bytes.buffer_init_allocator(&buf, 0, len(src), alloc)
		defer bytes.buffer_destroy(&buf)
		dr, ferr := format_single_doc_to(bytes.buffer_to_stream(&buf), o, sc, src, sp, to_sp, ro, wopts, alloc)
		if ferr != nil {
			fcode := report_format_error(ferr, disp, src, sp, osink, stderr_w, alloc)
			return fcode, false, fcode == EXIT_USAGE
		}
		dropped = dr
		if !to_e.binary && (bytes.buffer_length(&buf) == 0 || bytes.buffer_to_bytes(&buf)[bytes.buffer_length(&buf) - 1] != '\n') {
			bytes.buffer_write_byte(&buf, '\n')
		}
		cloned, cerr := slice.clone(bytes.buffer_to_bytes(&buf), alloc)
		if cerr != nil {
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			return EXIT_RUNTIME, false, false
		}
		formatted = cloned
	}
	defer delete(formatted, alloc)
	if o.diff_facts && dropped != {} { fmt.wprintf(stderr_w, "stury: note (%s): dropped %v\n", disp, dropped) }
	ccode := commit_file_output(o, p, disp, src, formatted, "is not formatted", osink, stderr_w, alloc)
	return ccode, false, ccode == EXIT_USAGE && osink.failed
}

run_fmt :: proc(o: ^Options, stdin_override: Maybe([]u8), stdout_w, stderr_w: io.Writer, runner: ^tape.Runner, alloc: runtime.Allocator, rctx: ^Run_Ctx = nil) -> int {
	if !preflight_in_place(o, true, stderr_w, alloc) { return EXIT_USAGE }
	fast_exit := rctx_fast_exit(rctx)
	sc: ^schema.Compiled
	if o.schema_file != "" {
		ok: bool
		sc, _, ok = compile_schema_file(o, o.schema_file, stderr_w, alloc)
		if !ok { return EXIT_USAGE }
	}
	defer if !fast_exit { schema.destroy(sc) }

	osink: Out_Stream
	out_stream_init(&osink, stdout_w, o.unbuffered, false, rctx_wrote_ptr(rctx))
	fb := [1]string{"-"}
	paths := o.files[:] if len(o.files) > 0 else fb[:]
	has_open_err, worst := false, EXIT_OK

	for p, pidx in paths {
		code, oerr, io_fatal := fmt_one_file(o, sc, p, stdin_override, &osink, stderr_w, runner, alloc, fast_exit && pidx == len(paths) - 1)
		if io_fatal { return report_stdout_error(stderr_w, osink.io_err) }
		if oerr { has_open_err = true; continue }
		worst = max(worst, code)
	}
	if !out_stream_flush(&osink) { return report_stdout_error(stderr_w, osink.io_err) }
	return EXIT_USAGE if has_open_err else worst
}

// ---- `stury edit` ----

@(private = "file")
Edit_Span :: struct { lo, end: u64 }
@(private = "file")
Edit_Part :: struct { span_idx: int, bytes: []u8 }

@(private = "file")
edit_run_doc :: proc(
	o: ^Options,
	sh: ^Shared_Query_State,
	worker: ^Query_Worker,
	src: []u8,
	sp: engine.Spec,
	ro: tape.Options,
	single_doc: bool,
	display: string,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	place_src: []u8 = nil,
	place_off: u64 = 0,
) -> (parts: [dynamic][]u8, last_falsy, halted: bool, code: int) {
	parts_err: runtime.Allocator_Error
	parts, parts_err = make([dynamic][]u8, alloc)
	if parts_err != nil {
		fmt.wprintln(stderr_w, "stury: error: out of memory")
		return nil, false, false, EXIT_RUNTIME
	}
	keep_parts := false
	defer if !keep_parts {
		for pt in parts { delete(pt, alloc) }
		clear(&parts)
	}

	doc, berr := engine.build(src, sp, ro, alloc)
	if berr != nil {
		_ = print_tape_error(stderr_w, display, berr, src, sp, false, place_src, place_off)
		return parts, false, false, EXIT_RUNTIME
	}
	h: query.Heap
	query.heap_init(&h, alloc, memory_limit = o.budget.memory, depth = int(o.budget.depth))
	defer query.heap_destroy(&h)
	inp, ov, ost := query.overlay_from_doc(&h, doc, doc_owned = true)
	if ost != .Ok {
		tape.destroy_document(&doc)
		return parts, false, false, EXIT_RUNTIME
	}
	_ = query.retain(inp)
	defer { query.release(&h, inp); h.write_fact, h.write_fact_data = nil, nil }

	globs, gok := build_globals_from_shared(&h, sh.main_prog, sh, alloc)
	if !gok { return parts, false, false, EXIT_RUNTIME }
	defer {
		for g in globs { query.release(&h, g) }
		delete(globs, alloc)
	}

	worker.hook_ctx.file_path = display
	jrun: jq.Run
	jq.run_init(&jrun, sh.main_prog, &h, globs, &worker.hooks, steps = int(o.budget.steps))
	defer jq.run_destroy(&jrun)

	Outs :: struct { vals: [dynamic]query.Value, oom: bool }
	outs := Outs{vals = make([dynamic]query.Value, alloc)}
	defer {
		for v in outs.vals { query.release(&h, v) }
		delete(outs.vals)
	}
	end := jq.run_value(&jrun, inp, proc(d: rawptr, v: query.Value, h_ptr: ^query.Heap) -> bool {
		os_ptr := (^Outs)(d)
		if _, aerr := append(&os_ptr.vals, v); aerr != nil {
			query.release(h_ptr, v)
			os_ptr.oom = true
			return false
		}
		return true
	}, &outs)
	if outs.oom {
		fmt.wprintln(stderr_w, "stury: error: out of memory")
		return parts, false, false, EXIT_RUNTIME
	}
	if end == .Halted {
		hs := jq.run_halt(&jrun)
		if msg := format_halt_text(&h, hs, alloc); msg != "" {
			_, _ = io.write_string(stderr_w, msg)
			delete(msg, alloc)
		}
		return parts, false, true, hs.code
	}
	if end != .Done {
		e := query.take_error(&h)
		msg := jq.error_message(&h, &e, alloc)
		query.destroy_error(&h, &e)
		fmt.wprintf(stderr_w, "jq: error (at %s): %s\n", display, msg)
		delete(msg, alloc)
		return parts, false, false, EXIT_RUNTIME
	}
	if single_doc {
		if len(outs.vals) == 0 {
			fmt.wprintf(stderr_w, "stury: edit (%s): filter produced no output\n", display)
			return parts, false, false, EXIT_RUNTIME
		}
		if len(outs.vals) > 1 {
			fmt.wprintf(stderr_w, "stury: edit (%s): filter must emit 1 output, got %d\n", display, len(outs.vals))
			return parts, false, false, EXIT_RUNTIME
		}
	}
	eopts := engine.Edit_Options{reflow = o.reflow, indent = 0 if o.compact else u8(max(o.indent, 0)), tab = o.tab && !o.compact}
	for v, i in outs.vals {
		vt := query.type_of(v)
		last_falsy = (vt == .Null || vt == .False)
		if i == 0 {
			yopts := tape.Yaml_Options{dialect = o.yaml_schema} if o.yaml_schema_set else {}
			cres, cerr := engine.reconcile_edit(&h, ov, v, sp, eopts, alloc, yopts)
			if cerr != nil {
				engine.destroy_commit_result(&cres)
				msg := edit_error_text(cerr, alloc)
				fmt.wprintf(stderr_w, "stury: edit refused (%s): %s\n", display, msg)
				delete(msg, alloc)
				return parts, false, false, EXIT_RUNTIME
			}
			cloned, cl_err := slice.clone(cres.bytes, alloc)
			engine.destroy_commit_result(&cres)
			if cl_err != nil {
				fmt.wprintln(stderr_w, "stury: error: out of memory")
				return parts, false, false, EXIT_RUNTIME
			}
			if _, aerr := append(&parts, cloned); aerr != nil {
				delete(cloned, alloc)
				fmt.wprintln(stderr_w, "stury: error: out of memory")
				return parts, false, false, EXIT_RUNTIME
			}
		} else {
			buf, berr2 := make([dynamic]u8, 0, 128, alloc)
			if berr2 != nil {
				fmt.wprintln(stderr_w, "stury: error: out of memory")
				return parts, false, false, EXIT_RUNTIME
			}
			ok, emsg := write_value_as_format(&h, v, sp, make_write_opts(o, sp, 0 if o.compact else o.indent), &buf, {}, int(o.budget.depth), alloc)
			if !ok {
				delete(buf)
				fmt.wprintf(stderr_w, "stury: edit (%s): %s\n", display, emsg)
				delete(emsg, alloc)
				return parts, false, false, EXIT_RUNTIME
			}
			if _, aerr := append(&parts, buf[:]); aerr != nil {
				delete(buf)
				fmt.wprintln(stderr_w, "stury: error: out of memory")
				return parts, false, false, EXIT_RUNTIME
			}
		}
	}
	keep_parts = true
	return parts, last_falsy, false, EXIT_OK
}

@(private = "file")
edit_join_records :: proc(src: []u8, spans: []Edit_Span, outs: []Edit_Part, fr: engine.Framing, alloc: runtime.Allocator) -> ([]u8, bool) {
	out, aerr0 := make([dynamic]u8, 0, len(src), alloc)
	if aerr0 != nil { return nil, false }
	if len(outs) == 0 || len(spans) == 0 { return out[:], true }
	keep := false
	defer if !keep { delete(out) }
	prev_span := -1
	for p in outs {
		s := spans[p.span_idx]
		if p.span_idx == prev_span {
			tail := src[s.end:]
			if _, e1 := append(&out, "\r\n" if (len(tail) >= 2 && tail[0] == '\r' && tail[1] == '\n') else "\n"); e1 != nil { return nil, false }
			if fr == .Seq {
				if _, e2 := append(&out, 0x1e); e2 != nil { return nil, false }
			}
		} else if prev_span >= 0 {
			if _, e1 := append(&out, ..src[spans[prev_span if p.span_idx == prev_span + 1 else p.span_idx - 1].end:s.lo]); e1 != nil { return nil, false }
		} else if p.span_idx == 0 {
			if _, e1 := append(&out, ..src[0:s.lo]); e1 != nil { return nil, false }
		} else if fr == .Seq {
			lead := src[spans[p.span_idx - 1].end:s.lo]
			if rs := bytes.index_byte(lead, 0x1e); rs >= 0 {
				if _, e1 := append(&out, ..lead[rs:]); e1 != nil { return nil, false }
			} else {
				if _, e1 := append(&out, 0x1e); e1 != nil { return nil, false }
			}
		} else {
			if _, e1 := append(&out, ..src[0:spans[0].lo]); e1 != nil { return nil, false }
		}
		if _, ep := append(&out, ..p.bytes); ep != nil { return nil, false }
		prev_span = p.span_idx
	}
	if _, et := append(&out, ..src[spans[len(spans) - 1].end:]); et != nil { return nil, false }
	keep = true
	return out[:], true
}

@(private = "file")
edit_one_file :: proc(
	o: ^Options,
	sh: ^Shared_Query_State,
	worker: ^Query_Worker,
	p: string,
	multi_files: bool,
	stdin_override: Maybe([]u8),
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	runner: ^tape.Runner,
	any_out, last_falsy: ^bool,
	alloc: runtime.Allocator,
	skip_release := false,
) -> (code: int, open_err, halted, io_fatal: bool) {
	v, rok := read_input_view(p, stdin_override, stderr_w, alloc, allow_mmap = !o.in_place)
	if !rok { return EXIT_OK, true, false, false }
	defer if !skip_release { input_view_release(&v) }
	src := v.data

	disp := "<stdin>" if p == "-" else p
	sp, fr := detect_file_spec(o, p)
	e, _ := engine.entry_of_spec(sp)
	ro := read_opts_of(o, sp, runner)
	edited: []u8
	defer if !skip_release { delete(edited, alloc) }

	if !e.tabular && (fr == .Lines || fr == .Seq) {
		spans := make([dynamic]Edit_Span, alloc)
		outs := make([dynamic]Edit_Part, alloc)
		defer {
			delete(spans)
			for pt in outs { delete(pt.bytes, alloc) }
			delete(outs)
		}
		it, ok := rec_loop_open(src, sp, fr, ro, false, disp, stderr_w, alloc)
		if !ok { return EXIT_RUNTIME, false, false, false }
		defer rec_loop_close(&it)
		for rec, rinfo, err in rec_loop_next(&it) {
			if err != nil { _ = print_tape_error(stderr_w, disp, err, src, sp); return EXIT_RUNTIME, false, false, false }
			end_pos := rinfo.hi
			for fr == .Seq && end_pos > rinfo.lo && (src[end_pos - 1] == ' ' || src[end_pos - 1] == '\t' || src[end_pos - 1] == '\r' || src[end_pos - 1] == '\n') {
				end_pos -= 1
			}
			span_idx := len(spans)
			if _, aerr := append(&spans, Edit_Span{lo = rinfo.lo, end = end_pos}); aerr != nil {
				fmt.wprintln(stderr_w, "stury: error: out of memory")
				return EXIT_RUNTIME, false, false, false
			}
			parts, lf, hlt, ec := edit_run_doc(o, sh, worker, rec, sp, ro, false, disp, stderr_w, alloc, src, rinfo.lo)
			defer delete(parts)
			if hlt { return ec, false, true, false }
			if ec != EXIT_OK { return EXIT_RUNTIME, false, false, false }
			for pb, pbi in parts {
				any_out^, last_falsy^ = true, lf
				if _, aerr := append(&outs, Edit_Part{span_idx = span_idx, bytes = pb}); aerr != nil {
					for rem_pb in parts[pbi:] { delete(rem_pb, alloc) }
					fmt.wprintln(stderr_w, "stury: error: out of memory")
					return EXIT_RUNTIME, false, false, false
				}
			}
		}
		if it.tail_err != nil { return EXIT_RUNTIME, false, false, false }
		joined, jok := edit_join_records(src, spans[:], outs[:], fr, alloc)
		if !jok {
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			return EXIT_RUNTIME, false, false, false
		}
		edited = joined
	} else {
		parts, lf, hlt, ec := edit_run_doc(o, sh, worker, src, sp, ro, true, disp, stderr_w, alloc)
		defer delete(parts)
		if hlt { return ec, false, true, false }
		if ec != EXIT_OK || len(parts) == 0 {
			return ec if ec != EXIT_OK else EXIT_RUNTIME, false, false, false
		}
		any_out^, last_falsy^ = true, lf
		edited = parts[0]
	}

	if o.diff_preview {
		da, ok_da := build_diff_document(o, src, disp, sp, fr, ro, stderr_w, alloc)
		defer if ok_da { diff_doc_destroy(&da) }
		db, ok_db := build_diff_document(o, edited, disp, sp, fr, ro, stderr_w, alloc)
		defer if ok_db { diff_doc_destroy(&db) }
		if ok_da && ok_db {
			if dr, derr := engine.diff_documents(&da.doc, &db.doc, {max_depth = int(o.budget.depth)}, alloc); derr == nil {
				defer engine.destroy_diff_result(&dr)
				if !print_diff_changes(osink, &da.doc, &db.doc, dr.changes, false, disp if multi_files else "", alloc) {
					return EXIT_USAGE, false, false, true
				}
			}
		}
	}
	out_code := commit_file_output(o, p, disp, src, edited, "would change", osink, stderr_w, alloc)
	return out_code, false, false, out_code == EXIT_USAGE && osink.failed
}

run_edit :: proc(o: ^Options, stdin_override: Maybe([]u8), stdout_w, stderr_w: io.Writer, runner: ^tape.Runner, alloc: runtime.Allocator, rctx: ^Run_Ctx = nil) -> int {
	if !preflight_in_place(o, false, stderr_w, alloc) { return EXIT_USAGE }
	if o.filter == nil && !o.from_file {
		fmt.wprintln(stderr_w, "stury: edit requires a jq filter")
		return EXIT_USAGE
	}
	fast_exit := rctx_fast_exit(rctx)
	prog, cok, ccode := compile_jq_cmd(o, stderr_w, alloc)
	if !cok { return ccode }
	defer if !fast_exit { jq.destroy_program(prog) }

	plan := jq.analyze(prog, {slurp = o.slurp, raw_input = o.raw_input}, alloc)
	defer if !fast_exit { jq.destroy_plan(&plan) }

	osink: Out_Stream
	out_stream_init(&osink, stdout_w, o.unbuffered, false, rctx_wrote_ptr(rctx))
	cfg := Render_Config{compact = o.compact, indent = o.indent, tab = o.tab, sort_keys = o.sort_keys, ascii = o.ascii, colors = DEFAULT_COLORS}
	sh, serr := shared_query_init_jq(o, &cfg, prog, &plan, &osink, stderr_w, alloc)
	if serr != "" {
		fmt.wprintf(stderr_w, "stury: error: %s\n", serr)
		delete(serr, alloc)
		return EXIT_USAGE
	}
	defer if !fast_exit { shared_query_destroy(sh) }

	worker, wok := new_query_worker(sh, alloc, true)
	if !wok {
		fmt.wprintln(stderr_w, "stury: error: out of memory")
		return EXIT_RUNTIME
	}
	defer if !fast_exit { free_query_worker(worker) }

	fb := [1]string{"-"}
	paths := o.files[:] if len(o.files) > 0 else fb[:]
	has_open_err, any_out, last_falsy := false, false, false
	worst := EXIT_OK

	for p, pidx in paths {
		code, oerr, hlt, io_fatal := edit_one_file(o, sh, worker, p, len(paths) > 1, stdin_override, &osink, stderr_w, runner, &any_out, &last_falsy, alloc, fast_exit && pidx == len(paths) - 1)
		if hlt { return code }
		if io_fatal { return report_stdout_error(stderr_w, osink.io_err) }
		if oerr { has_open_err = true; continue }
		worst = max(worst, code)
	}
	if !out_stream_flush(&osink) { return report_stdout_error(stderr_w, osink.io_err) }
	if has_open_err { return EXIT_USAGE }
	if worst == EXIT_OK && o.exit_status {
		if !any_out { return EXIT_NO_OUTPUT }
		if last_falsy { return EXIT_FALSY }
	}
	return worst
}

@(private = "file")
edit_error_text :: proc(err: engine.Edit_Error, alloc: runtime.Allocator) -> string {
	switch e in err {
	case engine.Edit_Refusal:
		if e.group == .Layout_Conflict { return fmt.aprintf("%s (re-run with --reflow)", e.detail, allocator = alloc) }
		return strings.clone(e.detail if e.detail != "" else "edit refused", alloc)
	case tape.Fault, tape.Exceeded, tape.Bad_Option:
		return strings.clone("invalid edit target or syntax", alloc)
	case runtime.Allocator_Error:
		return strings.clone("out of memory", alloc)
	}
	return strings.clone("edit failed", alloc)
}
