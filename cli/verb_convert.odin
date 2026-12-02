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
write_json_zero_indent :: proc(
	dst_w: io.Writer,
	doc: ^tape.Document,
	root: tape.Node_Index,
	sort_keys: bool,
	ascii: bool,
	alloc: runtime.Allocator,
) -> engine.Write_Error {
	if int(root) >= len(doc.nodes) { return nil }
	Frame :: struct {
		idx:    tape.Node_Index,
		is_obj: bool,
		key:    tape.Node_Index,
		close:  u8,
		sep:    bool,
	}
	stack := make([dynamic]Frame, 0, 16, alloc)
	defer delete(stack)
	ch := make([dynamic]Frame, 0, 16, alloc)
	defer delete(ch)
	append(&stack, Frame{idx = root, key = tape.NO_NODE})

	write_str :: proc(w: io.Writer, s: string) -> engine.Write_Error {
		_, err := io.write_string(w, s)
		if err != .None { return err }
		return nil
	}
	write_key :: proc(w: io.Writer, doc: ^tape.Document, idx: tape.Node_Index, ascii: bool, alloc: runtime.Allocator) -> engine.Write_Error {
		nd := doc.nodes[idx]
		if !ascii && doc.format != nil && doc.format.name == "json" && nd.lo + u64(nd.n) <= u64(len(doc.src)) && nd.n >= 2 && doc.src[nd.lo] == '"' {
			_, ierr := io.write(w, doc.src[nd.lo:nd.lo + u64(nd.n)])
			if ierr != .None { return ierr }
			return nil
		}
		room := tape.text_room(doc, idx)
		tbuf := make([]u8, max(room, 1), alloc)
		defer delete(tbuf, alloc)
		s, ok := tape.node_text(doc, idx, tbuf)
		if !ok { s = "" }
		h: query.Heap
		query.heap_init(&h, alloc)
		defer query.heap_destroy(&h)
		out := make([dynamic]u8, 0, len(s) + 4, alloc)
		defer delete(out)
		_ = query.write_text(&h, &out, s, ascii = ascii)
		_, ierr := io.write(w, out[:])
		if ierr != .None { return ierr }
		return nil
	}
	write_scalar :: proc(w: io.Writer, doc: ^tape.Document, idx: tape.Node_Index, ascii: bool, alloc: runtime.Allocator) -> engine.Write_Error {
		txt, _, werr := engine.write(doc, engine.spec_of_id(.Json), {node = idx, ascii = ascii}, alloc)
		if werr != nil { return werr }
		defer delete(txt, alloc)
		_, ierr := io.write(w, txt)
		if ierr != .None { return ierr }
		return nil
	}

	for len(stack) > 0 {
		f := pop(&stack)
		if f.close != 0 {
			write_str(dst_w, "\n]" if f.close == ']' else "\n}") or_return
			continue
		}
		if f.sep {
			write_str(dst_w, ",\n") or_return
		}
		if f.key != tape.NO_NODE {
			write_key(dst_w, doc, f.key, ascii, alloc) or_return
			write_str(dst_w, ": ") or_return
		}
		nd := doc.nodes[f.idx]
		#partial switch nd.kind {
		case .Array, .Object:
			is_obj := nd.kind == .Object
			clear(&ch)
			r := tape.Reader{doc = doc}
			if is_obj {
				it, _, _ := tape.children(r, f.idx, alloc)
				defer tape.destroy_children(&it)
				for {
					k, v, p := tape.next_child(r, &it, .All)
					if p != .Found { break }
					append(&ch, Frame{idx = v, key = k})
				}
				if sort_keys && len(ch) > 1 {
					keys := make([]string, len(ch), alloc)
					defer {
						for ks in keys { delete(ks, alloc) }
						delete(keys)
					}
					for item, i in ch {
						if txt, _, werr := engine.write(doc, engine.spec_of_id(.Json), {node = item.key}, alloc); werr == nil {
							keys[i] = string(txt)
						}
					}
					for i := 1; i < len(ch); i += 1 {
						j := i
						for j > 0 && keys[j - 1] > keys[j] {
							keys[j - 1], keys[j] = keys[j], keys[j - 1]
							ch[j - 1], ch[j] = ch[j], ch[j - 1]
							j -= 1
						}
					}
				}
			} else {
				it, _, _ := tape.children(r, f.idx, alloc)
				defer tape.destroy_children(&it)
				for {
					_, elem, p := tape.next_child(r, &it, .All)
					if p != .Found { break }
					append(&ch, Frame{idx = elem, key = tape.NO_NODE})
				}
			}
			if len(ch) == 0 {
				write_str(dst_w, "{}" if is_obj else "[]") or_return
			} else {
				write_str(dst_w, "{\n" if is_obj else "[\n") or_return
				append(&stack, Frame{close = '}' if is_obj else ']'})
				#reverse for item, i in ch {
					it2 := item
					it2.sep = i > 0
					append(&stack, it2)
				}
			}
		case:
			write_scalar(dst_w, doc, f.idx, ascii, alloc) or_return
		}
	}
	return nil
}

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
	to_e, _ := engine.entry_of_spec(to_sp)
	need_xml_schema := e.family == .Xml && o.xml_arrays == .Schema && sc != nil
	zero_ind := o.to_render == .None && !o.compact && o.indent_set && o.indent == 0 && !o.tab && to_e.id == .Json
	if o.to_render != .None || need_xml_schema || zero_ind {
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
		if zero_ind {
			if werr := write_json_zero_indent(dst_w, &doc, tape.ROOT, o.sort_keys, o.ascii, alloc); werr != nil {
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
fmt_docs_to_tabular :: proc(
	docs: []tape.Document,
	o: ^Options,
	to_sp: engine.Spec,
	wopts: engine.Write_Options,
	alloc: runtime.Allocator,
) -> ([]u8, engine.Write_Error) {
	buf: bytes.Buffer
	bytes.buffer_init_allocator(&buf, 0, 256, alloc)
	defer bytes.buffer_destroy(&buf)
	tw: engine.Dsv_Writer
	if serr := engine.dsv_writer_start(&tw, to_sp, wopts, bytes.buffer_to_stream(&buf), alloc); serr != nil {
		return nil, serr
	}
	for &d in docs {
		if len(d.nodes) > 0 && d.nodes[0].kind == .Array {
			r := tape.Reader{doc = &d}
			it, _, _ := tape.children(r, tape.ROOT, alloc)
			defer tape.destroy_children(&it)
			for {
				_, elem, p := tape.next_child(r, &it, .All)
				if p != .Found { break }
				if terr := engine.tokens_of(&d, elem, &tw, engine.dsv_writer_token, alloc); terr != nil {
					engine.dsv_writer_drop(&tw)
					return nil, terr
				}
			}
		} else {
			if terr := engine.tokens_of(&d, tape.ROOT, &tw, engine.dsv_writer_token, alloc); terr != nil {
				engine.dsv_writer_drop(&tw)
				return nil, terr
			}
		}
	}
	if _, eerr := engine.dsv_writer_end(&tw); eerr != nil {
		return nil, eerr
	}
	cloned, cerr := slice.clone(bytes.buffer_to_bytes(&buf), alloc)
	if cerr != nil { return nil, runtime.Allocator_Error.Out_Of_Memory }
	return cloned, nil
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
	to_one_doc: bool,
	docs_written: ^int,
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

	eff_fr := fr
	if !e.tabular && fr == .Single && (e.id == .Json || e.family == .Yaml || e.family == .Cbor || e.family == .Msgpack) {
		if e.family == .Json && len(bytes.trim_space(src)) == 0 {
			eff_fr = .Single
		} else {
			eff_fr = .Concatenated
		}
	}

	if !e.tabular && (eff_fr == .Lines || eff_fr == .Seq || eff_fr == .Concatenated) {
		// Validate all records against schema before writing anything (keeps `--in-place` untouched on failure).
		if sc != nil {
			vit, vok := rec_loop_open(src, sp, eff_fr, ro, false, disp, stderr_w, alloc)
			if !vok { return EXIT_RUNTIME, false, false }
			defer rec_loop_close(&vit)
			vworst := EXIT_OK
			vrec_no := i64(0)
			errs_shown := 0
			max_errs_noted := false
			for rec, rinfo, err in rec_loop_next(&vit) {
				vrec_no += 1
				if err != nil {
					_ = print_tape_error(stderr_w, disp, err, src, sp)
					return EXIT_RUNTIME, false, false
				}
				rc := check_bytes_schema(o, sc, disp, rec, sp, vrec_no, nil, osink, stderr_w, alloc, src, rinfo.lo, &errs_shown, &max_errs_noted)
				vworst = max(vworst, rc)
			}
			if vit.tail_err != nil { return EXIT_RUNTIME, false, false }
			if vworst != EXIT_OK { return vworst, false, false }
		}

		it, ok := rec_loop_open(src, sp, eff_fr, ro, false, disp, stderr_w, alloc)
		if !ok { return EXIT_RUNTIME, false, false }
		defer rec_loop_close(&it)

		if o.to_render != .None || to_e.tabular {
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
			if to_e.tabular {
				wtxt, werr = fmt_docs_to_tabular(docs[:], o, to_sp, wopts, alloc)
			} else if len(docs) == 1 {
				wtxt, werr = write_doc_render(&docs[0], o.to_render, o.sort_keys, o.compact, o.dsv_out.no_header, tape.ROOT, alloc)
			} else {
				ropts := engine.Render_Options{sort_keys = o.sort_keys, compact = o.compact, no_header = o.dsv_out.no_header}
				if o.to_render == .Table {
					wtxt, werr = engine.write_table_docs(docs[:], ropts, alloc)
				} else {
					wtxt, werr = engine.write_markdown_docs(docs[:], ropts, alloc)
				}
			}
			if werr != nil {
				fcode := report_format_error(werr, disp, src, sp, osink, stderr_w, alloc)
				return fcode, false, fcode == EXIT_USAGE
			}
			defer delete(wtxt, alloc)
			ccode := commit_file_output(o, p, disp, src, wtxt, "is not formatted", osink, stderr_w, alloc)
			return ccode, false, ccode == EXIT_USAGE && osink.failed
		}

		// Stream directly to stdout when not `--check`/`--in-place`, so partial output flushes before a later parse error (`cli.tsv:2003, 2005`).
		stream_direct := !o.check && !o.in_place
		fb_out: [dynamic]u8
		if !stream_direct {
			ferr0: runtime.Allocator_Error
			fb_out, ferr0 = make([dynamic]u8, 0, len(src), alloc)
			if ferr0 != nil {
				fmt.wprintln(stderr_w, "stury: error: out of memory")
				return EXIT_RUNTIME, false, false
			}
		}
		defer if !stream_direct { delete(fb_out) }
		dropped: tape.Facts
		rec_emitted := 0
		for rec, rinfo, err in rec_loop_next(&it) {
			if err != nil {
				if stream_direct { _ = out_stream_flush(osink) }
				_ = print_tape_error(stderr_w, disp, err, src, sp)
				return EXIT_RUNTIME, false, false
			}
			if to_one_doc && docs_written^ >= 1 {
				_ = out_stream_flush(osink)
				fmt.wprintf(stderr_w, "stury: error: --to %s writes one document: the input gave a second text; --in-place writes each file as its own\n", o.to_name)
				return EXIT_RUNTIME, false, false
			}
			if stream_direct {
				if o.to_framing == .Seq || eff_fr == .Seq {
					rs := [1]u8{0x1e}
					if !out_stream_write(osink, rs[:]) { return EXIT_USAGE, false, true }
				} else if to_e.family == .Yaml && rec_emitted > 0 && !bytes.has_prefix(bytes.trim_left_space(rec), transmute([]u8)string("---")) {
					if !out_stream_write(osink, transmute([]u8)string("---\n")) { return EXIT_USAGE, false, true }
				}
				before_bytes := osink.total_written
				dr, ferr := format_single_doc_to(out_stream_writer(osink), o, sc, rec, sp, to_sp, ro, wopts, alloc)
				if ferr != nil {
					fcode := report_format_error(ferr, disp, rec, sp, osink, stderr_w, alloc, src, rinfo.lo)
					return fcode, false, fcode == EXIT_USAGE
				}
				dropped += dr
				if !to_e.binary && (osink.total_written == before_bytes || osink.last_byte != '\n') {
					nl := [1]u8{'\n'}
					if !out_stream_write(osink, nl[:]) { return EXIT_USAGE, false, true }
				}
				if osink.unbuffered && !out_stream_flush(osink) { return EXIT_USAGE, false, true }
			} else {
				if o.to_framing == .Seq || eff_fr == .Seq {
					if _, aerr := append(&fb_out, 0x1e); aerr != nil {
						fmt.wprintln(stderr_w, "stury: error: out of memory")
						return EXIT_RUNTIME, false, false
					}
				} else if to_e.family == .Yaml && rec_emitted > 0 && !bytes.has_prefix(bytes.trim_left_space(rec), transmute([]u8)string("---")) {
					if _, aerr := append(&fb_out, "---\n"); aerr != nil {
						fmt.wprintln(stderr_w, "stury: error: out of memory")
						return EXIT_RUNTIME, false, false
					}
				}
				buf: bytes.Buffer
				bytes.buffer_init_allocator(&buf, 0, len(rec) + 16, alloc)
				dr, ferr := format_single_doc_to(bytes.buffer_to_stream(&buf), o, sc, rec, sp, to_sp, ro, wopts, alloc)
				if ferr != nil {
					bytes.buffer_destroy(&buf)
					_ = report_format_error(ferr, disp, rec, sp, osink, stderr_w, alloc, src, rinfo.lo)
					return EXIT_RUNTIME, false, false
				}
				dropped += dr
				part := bytes.buffer_to_bytes(&buf)
				_, a1 := append(&fb_out, ..part)
				need_nl := !to_e.binary && (len(part) == 0 || part[len(part) - 1] != '\n')
				bytes.buffer_destroy(&buf)
				if a1 != nil {
					fmt.wprintln(stderr_w, "stury: error: out of memory")
					return EXIT_RUNTIME, false, false
				}
				if need_nl {
					if _, a2 := append(&fb_out, '\n'); a2 != nil {
						fmt.wprintln(stderr_w, "stury: error: out of memory")
						return EXIT_RUNTIME, false, false
					}
				}
			}
			rec_emitted += 1
			docs_written^ += 1
		}
		if it.tail_err != nil {
			if stream_direct { _ = out_stream_flush(osink) }
			return EXIT_RUNTIME, false, false
		}
		if o.diff_facts && dropped != {} { fmt.wprintf(stderr_w, "stury: note (%s): dropped %v\n", disp, dropped) }
		if stream_direct { return EXIT_OK, false, false }
		ccode := commit_file_output(o, p, disp, src, fb_out[:], "is not formatted", osink, stderr_w, alloc)
		return ccode, false, ccode == EXIT_USAGE && osink.failed
	}

	if sc != nil {
		if chk := check_bytes_schema(o, sc, disp, src, sp, 1, nil, osink, stderr_w, alloc); chk != EXIT_OK {
			return chk, false, false
		}
	}
	if to_one_doc && docs_written^ >= 1 {
		_ = out_stream_flush(osink)
		fmt.wprintf(stderr_w, "stury: error: --to %s writes one document: the input gave a second text; --in-place writes each file as its own\n", o.to_name)
		return EXIT_RUNTIME, false, false
	}

	if !o.check && !o.in_place {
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
		docs_written^ += 1
		return EXIT_OK, false, false
	}

	buf: bytes.Buffer
	bytes.buffer_init_allocator(&buf, 0, len(src), alloc)
	defer bytes.buffer_destroy(&buf)
	dropped, ferr := format_single_doc_to(bytes.buffer_to_stream(&buf), o, sc, src, sp, to_sp, ro, wopts, alloc)
	if ferr != nil {
		fcode := report_format_error(ferr, disp, src, sp, osink, stderr_w, alloc)
		return fcode, false, fcode == EXIT_USAGE
	}
	if !to_e.binary && (bytes.buffer_length(&buf) == 0 || bytes.buffer_to_bytes(&buf)[bytes.buffer_length(&buf) - 1] != '\n') {
		bytes.buffer_write_byte(&buf, '\n')
	}
	if o.diff_facts && dropped != {} { fmt.wprintf(stderr_w, "stury: note (%s): dropped %v\n", disp, dropped) }
	docs_written^ += 1
	ccode := commit_file_output(o, p, disp, src, bytes.buffer_to_bytes(&buf), "is not formatted", osink, stderr_w, alloc)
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

	to_one_doc := false
	if o.has_to && !o.in_place && !o.check && o.to_render == .None {
		if te, ok := engine.entry_of_spec(o.to_spec); ok && (te.family == .Toml || te.family == .Xml || te.family == .Html) {
			to_one_doc = true
		}
	}

	osink: Out_Stream
	out_stream_init(&osink, stdout_w, o.unbuffered, false, rctx_wrote_ptr(rctx))
	fb := [1]string{"-"}
	paths := o.files[:] if len(o.files) > 0 else fb[:]
	has_open_err, worst := false, EXIT_OK
	docs_written := 0

	for p, pidx in paths {
		code, oerr, io_fatal := fmt_one_file(o, sc, p, stdin_override, &osink, stderr_w, runner, to_one_doc, &docs_written, alloc, fast_exit && pidx == len(paths) - 1)
		if io_fatal { return report_stdout_error(stderr_w, osink.io_err) }
		if oerr { has_open_err = true; continue }
		worst = max(worst, code)
		if to_one_doc && code != EXIT_OK { break }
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
			wopts := make_write_opts(o, sp, 0 if (o.compact || (!single_doc && !o.indent_set)) else o.indent)
			if !single_doc { wopts.framing = .None }
			ok, emsg := write_value_as_format(&h, v, sp, wopts, &buf, {}, int(o.budget.depth), alloc)
			if !ok {
				delete(buf)
				fmt.wprintf(stderr_w, "stury: edit (%s): %s\n", display, emsg)
				delete(emsg, alloc)
				return parts, false, false, EXIT_RUNTIME
			}
			if !single_doc {
				for len(buf) > 0 && (buf[len(buf) - 1] == '\n' || buf[len(buf) - 1] == '\r') {
					pop(&buf)
				}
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
edit_run_jq_on_value :: proc(
	o: ^Options,
	sh: ^Shared_Query_State,
	h: ^query.Heap,
	globs: []query.Value,
	hooks: ^jq.Hooks,
	inp: query.Value,
	display: string,
	stderr_w: io.Writer,
	out_vals: ^[dynamic]query.Value,
	alloc: runtime.Allocator,
) -> (halted: bool, code: int) {
	jrun: jq.Run
	jq.run_init(&jrun, sh.main_prog, h, globs, hooks, steps = int(o.budget.steps))
	defer jq.run_destroy(&jrun)

	Outs :: struct { vals: ^[dynamic]query.Value, oom: bool }
	outs := Outs{vals = out_vals}
	end := jq.run_value(&jrun, inp, proc(d: rawptr, v: query.Value, h_ptr: ^query.Heap) -> bool {
		os_ptr := (^Outs)(d)
		if _, aerr := append(os_ptr.vals, v); aerr != nil {
			query.release(h_ptr, v)
			os_ptr.oom = true
			return false
		}
		return true
	}, rawptr(&outs))
	if outs.oom {
		fmt.wprintln(stderr_w, "stury: error: out of memory")
		return false, EXIT_RUNTIME
	}
	if end == .Halted {
		hs := jq.run_halt(&jrun)
		if msg := format_halt_text(h, hs, alloc); msg != "" {
			_, _ = io.write_string(stderr_w, msg)
			delete(msg, alloc)
		}
		return true, hs.code
	}
	if end != .Done {
		e := query.take_error(h)
		msg := jq.error_message(h, &e, alloc)
		query.destroy_error(h, &e)
		fmt.wprintf(stderr_w, "jq: error (at %s): %s\n", display, msg)
		delete(msg, alloc)
		return false, EXIT_RUNTIME
	}
	return false, EXIT_OK
}

@(private = "file")
edit_val_type_name :: proc "contextless" (t: query.Type) -> string {
	#partial switch t {
	case .Null:   return "null"
	case .False, .True: return "boolean"
	case .Number: return "number"
	case .String: return "string"
	case .Bytes:  return "bytes"
	case .Array:  return "array"
	case .Object: return "object"
	}
	return "value"
}

@(private = "file")
edit_raw_file :: proc(
	o: ^Options,
	sh: ^Shared_Query_State,
	worker: ^Query_Worker,
	src: []u8,
	disp: string,
	stderr_w: io.Writer,
	any_out, last_falsy: ^bool,
	alloc: runtime.Allocator,
) -> (edited: []u8, halted: bool, code: int) {
	h: query.Heap
	query.heap_init(&h, alloc, memory_limit = o.budget.memory, depth = int(o.budget.depth))
	defer query.heap_destroy(&h)

	globs, gok := build_globals_from_shared(&h, sh.main_prog, sh, alloc)
	if !gok { return nil, false, EXIT_RUNTIME }
	defer {
		for g in globs { query.release(&h, g) }
		delete(globs, alloc)
	}
	worker.hook_ctx.file_path = disp

	out := make([dynamic]u8, 0, len(src), alloc)
	keep := false
	defer if !keep { delete(out) }

	if o.slurp {
		sv, sst := query.text_value(&h, string(src))
		if sst != .Ok { return nil, false, EXIT_RUNTIME }
		defer query.release(&h, sv)
		vals := make([dynamic]query.Value, alloc)
		defer {
			for v in vals { query.release(&h, v) }
			delete(vals)
		}
		hlt, ec := edit_run_jq_on_value(o, sh, &h, globs, &worker.hooks, sv, disp, stderr_w, &vals, alloc)
		if hlt || ec != EXIT_OK { return nil, hlt, ec }
		if len(vals) != 1 {
			fmt.wprintf(stderr_w, "stury: edit (%s): filter must emit 1 output, got %d\n", disp, len(vals))
			return nil, false, EXIT_RUNTIME
		}
		v := vals[0]
		if query.type_of(v) != .String {
			fmt.wprintf(stderr_w, "stury: edit (%s): -R edit expects string output, got %s\n", disp, edit_val_type_name(query.type_of(v)))
			return nil, false, EXIT_RUNTIME
		}
		any_out^, last_falsy^ = true, false
		append(&out, query.text_of(v))
		keep = true
		return out[:], false, EXIT_OK
	}

	pos := 0
	for pos < len(src) {
		nl := bytes.index_byte(src[pos:], '\n')
		line_end := (pos + nl) if nl >= 0 else len(src)
		had_nl := nl >= 0
		had_crlf := had_nl && line_end > pos && src[line_end - 1] == '\r'
		text_end := (line_end - 1) if had_crlf else line_end
		line_str := string(src[pos:text_end])
		pos = (line_end + 1) if had_nl else len(src)

		sv, sst := query.text_value(&h, line_str)
		if sst != .Ok { return nil, false, EXIT_RUNTIME }
		vals := make([dynamic]query.Value, alloc)
		hlt, ec := edit_run_jq_on_value(o, sh, &h, globs, &worker.hooks, sv, disp, stderr_w, &vals, alloc)
		query.release(&h, sv)
		if hlt || ec != EXIT_OK {
			for v in vals { query.release(&h, v) }
			delete(vals)
			return nil, hlt, ec
		}
		for v in vals {
			vt := query.type_of(v)
			if vt != .String {
				for rem in vals { query.release(&h, rem) }
				delete(vals)
				fmt.wprintf(stderr_w, "stury: edit (%s): -R edit expects string output, got %s\n", disp, edit_val_type_name(vt))
				return nil, false, EXIT_RUNTIME
			}
			any_out^, last_falsy^ = true, false
			append(&out, query.text_of(v))
			if had_crlf {
				append(&out, "\r\n")
			} else if had_nl {
				append(&out, '\n')
			}
		}
		for v in vals { query.release(&h, v) }
		delete(vals)
	}
	keep = true
	return out[:], false, EXIT_OK
}

@(private = "file")
edit_tabular_file :: proc(
	o: ^Options,
	sh: ^Shared_Query_State,
	worker: ^Query_Worker,
	src: []u8,
	sp: engine.Spec,
	ro: tape.Options,
	disp: string,
	stderr_w: io.Writer,
	any_out, last_falsy: ^bool,
	alloc: runtime.Allocator,
) -> (edited: []u8, halted: bool, code: int) {
	doc, berr := engine.build(src, sp, ro, alloc)
	if berr != nil {
		_ = print_tape_error(stderr_w, disp, berr, src, sp)
		return nil, false, EXIT_RUNTIME
	}
	h: query.Heap
	query.heap_init(&h, alloc, memory_limit = o.budget.memory, depth = int(o.budget.depth))
	defer query.heap_destroy(&h)
	inp, ds := query.document_value(&h, doc, owned = true)
	if ds != .Ok {
		tape.destroy_document(&doc)
		return nil, false, EXIT_RUNTIME
	}
	defer query.release(&h, inp)

	globs, gok := build_globals_from_shared(&h, sh.main_prog, sh, alloc)
	if !gok { return nil, false, EXIT_RUNTIME }
	defer {
		for g in globs { query.release(&h, g) }
		delete(globs, alloc)
	}

	// Capture original header columns (when header is present) so `[.b, .a]` or empty outputs preserve them.
	orig_header := make([dynamic]string, alloc)
	defer {
		for col in orig_header { delete(col, alloc) }
		delete(orig_header)
	}
	in_rows := make([dynamic]query.Value, alloc)
	defer {
		for r in in_rows { query.release(&h, r) }
		delete(in_rows)
	}
	if query.type_of(inp) == .Array {
		if c, cs := query.cursor_open(&h, inp); cs == .Ok {
			for {
				ck, rv, more, ns := query.cursor_next(&h, &c)
				if ns != .Ok || !more { break }
				query.release(&h, ck)
				append(&in_rows, rv)
			}
			query.cursor_close(&c)
		}
	}
	if !o.dsv_in.no_header && len(in_rows) > 0 && query.type_of(in_rows[0]) == .Object {
		if c, cs := query.cursor_open(&h, in_rows[0]); cs == .Ok {
			for {
				ck, cv, more, ns := query.cursor_next(&h, &c)
				if ns != .Ok || !more { break }
				append(&orig_header, strings.clone(query.text_of(ck), alloc))
				query.release(&h, ck)
				query.release(&h, cv)
			}
			query.cursor_close(&c)
		}
	}

	out_rows := make([dynamic]query.Value, alloc)
	defer {
		for r in out_rows { query.release(&h, r) }
		delete(out_rows)
	}

	worker.hook_ctx.file_path = disp
	if o.slurp {
		vals := make([dynamic]query.Value, alloc)
		defer {
			for v in vals { query.release(&h, v) }
			delete(vals)
		}
		hlt, ec := edit_run_jq_on_value(o, sh, &h, globs, &worker.hooks, inp, disp, stderr_w, &vals, alloc)
		if hlt || ec != EXIT_OK { return nil, hlt, ec }
		if len(vals) != 1 {
			fmt.wprintf(stderr_w, "stury: edit (%s): filter must emit 1 output, got %d\n", disp, len(vals))
			return nil, false, EXIT_RUNTIME
		}
		v := vals[0]
		vt := query.type_of(v)
		if vt != .Array {
			fmt.wprintf(stderr_w, "stury: error: %s: under -s each output is an array of records, not %s\n", disp, edit_val_type_name(vt))
			return nil, false, EXIT_RUNTIME
		}
		any_out^, last_falsy^ = true, false
		if c, cs := query.cursor_open(&h, v); cs == .Ok {
			for {
				ck, rv, more, ns := query.cursor_next(&h, &c)
				if ns != .Ok || !more { break }
				query.release(&h, ck)
				append(&out_rows, rv)
			}
			query.cursor_close(&c)
		}
	} else {
		Row_Cursor :: struct {
			rows: []query.Value,
			idx:  int,
			disp: string,
		}
		rc := Row_Cursor{rows = in_rows[:], idx = 0, disp = disp}
		row_hooks := worker.hooks
		row_hooks.data = &rc
		row_hooks.input = proc(d: rawptr, hp: ^query.Heap) -> (query.Value, bool, query.Status) {
			c := (^Row_Cursor)(d)
			if c.idx >= len(c.rows) { return query.NULL, false, .Ok }
			v := query.retain(c.rows[c.idx])
			c.idx += 1
			return v, true, .Ok
		}
		row_hooks.input_filename = proc(d: rawptr, hp: ^query.Heap) -> (query.Value, query.Status) {
			c := (^Row_Cursor)(d)
			return query.text_value(hp, c.disp)
		}
		row_hooks.input_line_number = proc(d: rawptr) -> i64 {
			c := (^Row_Cursor)(d)
			return i64(c.idx + 1)
		}
		for rc.idx < len(in_rows) {
			rv := in_rows[rc.idx]
			rc.idx += 1
			vals := make([dynamic]query.Value, alloc)
			hlt, ec := edit_run_jq_on_value(o, sh, &h, globs, &row_hooks, rv, disp, stderr_w, &vals, alloc)
			if hlt || ec != EXIT_OK {
				for v in vals { query.release(&h, v) }
				delete(vals)
				return nil, hlt, ec
			}
			for v in vals {
				vt := query.type_of(v)
				any_out^, last_falsy^ = true, (vt == .Null || vt == .False)
				append(&out_rows, v)
			}
			delete(vals)
		}
	}

	crlf := bytes.contains(src, transmute([]u8)string("\r\n"))
	dopts := tape.Dsv_Options{
		delimiter = o.dsv_in.delimiter,
		no_header = o.dsv_in.no_header,
		crlf      = crlf,
		infer     = o.infer,
		comment   = o.dsv_in.comment,
	}
	wopts := engine.Write_Options{
		framing     = .Lines,
		sort_keys   = o.sort_keys,
		grow_header = true,
		format      = dopts,
	}
	buf: bytes.Buffer
	bytes.buffer_init_allocator(&buf, 0, len(src) + 32, alloc)
	defer bytes.buffer_destroy(&buf)

	if len(out_rows) == 0 {
		if !o.dsv_in.no_header && len(orig_header) > 0 {
			wopts.header = orig_header[:]
			wopts.grow_header = false
			tw: engine.Dsv_Writer
			if serr := engine.dsv_writer_start(&tw, sp, wopts, bytes.buffer_to_stream(&buf), alloc); serr == nil {
				_, _ = engine.dsv_writer_end(&tw)
			}
		}
	} else {
		emit_array_header := !o.dsv_in.no_header && len(orig_header) > 0 && query.type_of(out_rows[0]) == .Array
		if emit_array_header {
			dopts.no_header = true
			wopts.format = dopts
			wopts.grow_header = false
		}
		tw: engine.Dsv_Writer
		if serr := engine.dsv_writer_start(&tw, sp, wopts, bytes.buffer_to_stream(&buf), alloc); serr != nil {
			msg := write_error_string(serr, alloc)
			fmt.wprintf(stderr_w, "stury: error: %s: %s\n", disp, msg)
			delete(msg, alloc)
			return nil, false, EXIT_RUNTIME
		}
		if emit_array_header {
			hdr_ok := engine.dsv_writer_token(&tw, .Array, "") == nil
			for col in orig_header {
				if !hdr_ok { break }
				hdr_ok = engine.dsv_writer_token(&tw, .String, col) == nil
			}
			if hdr_ok { hdr_ok = engine.dsv_writer_token(&tw, .Close, "") == nil }
			if !hdr_ok {
				engine.dsv_writer_drop(&tw)
				fmt.wprintf(stderr_w, "stury: error: %s: cannot write table header\n", disp)
				return nil, false, EXIT_RUNTIME
			}
		}
		for row in out_rows {
			if ok, werr := write_table_row(&h, row, &tw); !ok {
				engine.dsv_writer_drop(&tw)
				msg := write_error_string(werr if werr != nil else engine.Write_Refused{why = .No_Spelling}, alloc)
				fmt.wprintf(stderr_w, "stury: error: %s: %s\n", disp, msg)
				delete(msg, alloc)
				return nil, false, EXIT_RUNTIME
			}
		}
		if _, eerr := engine.dsv_writer_end(&tw); eerr != nil {
			msg := write_error_string(eerr, alloc)
			fmt.wprintf(stderr_w, "stury: error: %s: %s\n", disp, msg)
			delete(msg, alloc)
			return nil, false, EXIT_RUNTIME
		}
	}
	res_bytes := bytes.buffer_to_bytes(&buf)
	// For CSV/TSV with UTF-8 BOM in first header cell: CSV quotes the cell; TSV cannot hold leading BOM cleanly.
	if has_utf8_bom(res_bytes) {
		if sp == engine.spec_of_id(.Tsv) {
			fmt.wprintf(stderr_w, "stury: error: %s: TSV cannot encode a UTF-8 BOM at the start of the first field\n", disp)
			return nil, false, EXIT_RUNTIME
		}
		// Quote the first CSV header field so a BOM at byte 0 is data, not a file BOM.
		delim_b := o.dsv_in.delimiter if o.dsv_in.delimiter != 0 else u8(',')
		first_end := len(res_bytes)
		for i := 0; i < len(res_bytes); i += 1 {
			if res_bytes[i] == delim_b || res_bytes[i] == '\n' || res_bytes[i] == '\r' {
				first_end = i
				break
			}
		}
		quoted := make([dynamic]u8, 0, len(res_bytes) + 2, alloc)
		append(&quoted, '"')
		append(&quoted, ..res_bytes[:first_end])
		append(&quoted, '"')
		append(&quoted, ..res_bytes[first_end:])
		return quoted[:], false, EXIT_OK
	}
	cloned, cerr := slice.clone(res_bytes, alloc)
	if cerr != nil {
		fmt.wprintln(stderr_w, "stury: error: out of memory")
		return nil, false, EXIT_RUNTIME
	}
	return cloned, false, EXIT_OK
}

@(private = "file")
edit_slurp_records :: proc(
	o: ^Options,
	sh: ^Shared_Query_State,
	worker: ^Query_Worker,
	src: []u8,
	sp: engine.Spec,
	fr: engine.Framing,
	ro: tape.Options,
	disp: string,
	stderr_w: io.Writer,
	any_out, last_falsy: ^bool,
	alloc: runtime.Allocator,
) -> (edited: []u8, halted: bool, code: int) {
	h: query.Heap
	query.heap_init(&h, alloc, memory_limit = o.budget.memory, depth = int(o.budget.depth))
	defer query.heap_destroy(&h)

	arr, ast := query.make_array(&h, 8)
	if ast != .Ok { return nil, false, EXIT_RUNTIME }
	defer query.release(&h, arr)

	e, _ := engine.entry_of_spec(sp)
	eff_fr := fr
	if !e.tabular && fr == .Single && (e.id == .Json || e.family == .Yaml || e.family == .Cbor || e.family == .Msgpack) {
		eff_fr = .Concatenated
	}
	if eff_fr == .Lines || eff_fr == .Seq || eff_fr == .Concatenated {
		it, ok := rec_loop_open(src, sp, eff_fr, ro, false, disp, stderr_w, alloc)
		if !ok { return nil, false, EXIT_RUNTIME }
		defer rec_loop_close(&it)
		for rec, rinfo, err in rec_loop_next(&it) {
			if err != nil { _ = print_tape_error(stderr_w, disp, err, src, sp); return nil, false, EXIT_RUNTIME }
			rec_copy := slice.clone(rec, alloc)
			dv, berr, bok := build_doc_val(&h, rec_copy, sp, ro, alloc, owns_src = true)
			if berr != nil || !bok {
				delete(rec_copy, alloc)
				if berr != nil { _ = print_tape_error(stderr_w, disp, berr, rec, sp, false, src, rinfo.lo) }
				return nil, false, EXIT_RUNTIME
			}
			_ = query.append_owned(&h, &arr, dv)
		}
		if it.tail_err != nil { return nil, false, EXIT_RUNTIME }
	} else {
		dv, berr, bok := build_doc_val(&h, src, sp, ro, alloc)
		if berr != nil || !bok {
			if berr != nil { _ = print_tape_error(stderr_w, disp, berr, src, sp) }
			return nil, false, EXIT_RUNTIME
		}
		_ = query.append_owned(&h, &arr, dv)
	}

	globs, gok := build_globals_from_shared(&h, sh.main_prog, sh, alloc)
	if !gok { return nil, false, EXIT_RUNTIME }
	defer {
		for g in globs { query.release(&h, g) }
		delete(globs, alloc)
	}
	worker.hook_ctx.file_path = disp

	vals := make([dynamic]query.Value, alloc)
	defer {
		for v in vals { query.release(&h, v) }
		delete(vals)
	}
	hlt, ec := edit_run_jq_on_value(o, sh, &h, globs, &worker.hooks, arr, disp, stderr_w, &vals, alloc)
	if hlt || ec != EXIT_OK { return nil, hlt, ec }
	if len(vals) != 1 {
		fmt.wprintf(stderr_w, "stury: edit (%s): filter must emit 1 output, got %d\n", disp, len(vals))
		return nil, false, EXIT_RUNTIME
	}
	v := vals[0]
	vt := query.type_of(v)
	if vt != .Array {
		fmt.wprintf(stderr_w, "stury: error: %s: under -s each output is an array of records, not %s\n", disp, edit_val_type_name(vt))
		return nil, false, EXIT_RUNTIME
	}
	any_out^, last_falsy^ = true, false

	out := make([dynamic]u8, 0, len(src), alloc)
	keep := false
	defer if !keep { delete(out) }

	wopts := make_write_opts(o, sp, 0 if (o.compact || (!o.indent_set && (fr == .Lines || fr == .Seq))) else o.indent)
	wopts.framing = .None
	idx := 0
	if c, cs := query.cursor_open(&h, v); cs == .Ok {
		defer query.cursor_close(&c)
		for {
			ck, elem, more, ns := query.cursor_next(&h, &c)
			if ns != .Ok || !more { break }
			query.release(&h, ck)
			if fr == .Seq { append(&out, 0x1e) }
			if e.family == .Yaml && idx > 0 { append(&out, "---\n") }
			buf := make([dynamic]u8, 0, 128, alloc)
			ok, emsg := write_value_as_format(&h, elem, sp, wopts, &buf, {}, int(o.budget.depth), alloc)
			query.release(&h, elem)
			if !ok {
				delete(buf)
				fmt.wprintf(stderr_w, "stury: edit (%s): %s\n", disp, emsg)
				delete(emsg, alloc)
				return nil, false, EXIT_RUNTIME
			}
			append(&out, ..buf[:])
			need_nl := !e.binary && (len(buf) == 0 || buf[len(buf) - 1] != '\n')
			delete(buf)
			if need_nl { append(&out, '\n') }
			idx += 1
		}
	}
	keep = true
	return out[:], false, EXIT_OK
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

	if o.raw_input {
		ed, hlt, ec := edit_raw_file(o, sh, worker, src, disp, stderr_w, any_out, last_falsy, alloc)
		if hlt { return ec, false, true, false }
		if ec != EXIT_OK { return ec, false, false, false }
		edited = ed
	} else if e.tabular {
		ed, hlt, ec := edit_tabular_file(o, sh, worker, src, sp, ro, disp, stderr_w, any_out, last_falsy, alloc)
		if hlt { return ec, false, true, false }
		if ec != EXIT_OK { return ec, false, false, false }
		edited = ed
	} else if o.slurp {
		ed, hlt, ec := edit_slurp_records(o, sh, worker, src, sp, fr, ro, disp, stderr_w, any_out, last_falsy, alloc)
		if hlt { return ec, false, true, false }
		if ec != EXIT_OK { return ec, false, false, false }
		edited = ed
	} else if !e.tabular && (fr == .Lines || fr == .Seq) {
		spans := make([dynamic]Edit_Span, alloc)
		rec_slices := make([dynamic][]u8, alloc)
		outs := make([dynamic]Edit_Part, alloc)
		defer {
			delete(spans)
			delete(rec_slices)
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
			if _, aerr := append(&spans, Edit_Span{lo = rinfo.lo, end = end_pos}); aerr != nil {
				fmt.wprintln(stderr_w, "stury: error: out of memory")
				return EXIT_RUNTIME, false, false, false
			}
			rec_trimmed := src[rinfo.lo:end_pos] if fr == .Seq else rec
			append(&rec_slices, rec_trimmed)
		}
		if it.tail_err != nil { return EXIT_RUNTIME, false, false, false }

		use_inputs := .Inputs in sh.serial_flags
		Rec_Cursor :: struct {
			recs:    [][]u8,
			spans:   []Edit_Span,
			idx:     int,
			sp:      engine.Spec,
			ro:      tape.Options,
			disp:    string,
			src:     []u8,
			stderr:  io.Writer,
			alloc:   runtime.Allocator,
		}
		rc := Rec_Cursor{recs = rec_slices[:], spans = spans[:], idx = 0, sp = sp, ro = ro, disp = disp, src = src, stderr = stderr_w, alloc = alloc}
		saved_hooks := worker.hooks
		if use_inputs {
			worker.hooks.data = &rc
			worker.hooks.input = proc(d: rawptr, hp: ^query.Heap) -> (query.Value, bool, query.Status) {
				c := (^Rec_Cursor)(d)
				if c.idx >= len(c.recs) { return query.NULL, false, .Ok }
				r := c.recs[c.idx]
				s := c.spans[c.idx]
				c.idx += 1
				rcopy := slice.clone(r, c.alloc)
				dv, berr, bok := build_doc_val(hp, rcopy, c.sp, c.ro, c.alloc, owns_src = true)
				if berr != nil || !bok {
					delete(rcopy, c.alloc)
					if berr != nil { _ = print_tape_error(c.stderr, c.disp, berr, r, c.sp, false, c.src, s.lo) }
					return query.NULL, true, .Error
				}
				return dv, true, .Ok
			}
		}
		defer worker.hooks = saved_hooks

		for rc.idx < len(rec_slices) {
			span_idx := rc.idx
			rec := rec_slices[span_idx]
			rlo := spans[span_idx].lo
			rc.idx += 1
			parts, lf, hlt, ec := edit_run_doc(o, sh, worker, rec, sp, ro, false, disp, stderr_w, alloc, src, rlo)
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
		joined, jok := edit_join_records(src, spans[:], outs[:], fr, alloc)
		if !jok {
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			return EXIT_RUNTIME, false, false, false
		}
		edited = joined
	} else if !e.tabular && fr == .Single && (e.family == .Yaml || e.family == .Cbor || e.family == .Msgpack) {
		// Support multi-doc YAML (`---`) and multi-item CBOR/Msgpack in `edit`.
		recs := make([dynamic]Edit_Span, alloc)
		defer delete(recs)
		it, ok := rec_loop_open(src, sp, .Concatenated, ro, false, disp, stderr_w, alloc)
		if !ok { return EXIT_RUNTIME, false, false, false }
		for _, rinfo, err in rec_loop_next(&it) {
			if err != nil {
				rec_loop_close(&it)
				_ = print_tape_error(stderr_w, disp, err, src, sp)
				return EXIT_RUNTIME, false, false, false
			}
			append(&recs, Edit_Span{lo = rinfo.lo, end = rinfo.hi})
		}
		tail_err := it.tail_err
		rec_loop_close(&it)
		if tail_err != nil { return EXIT_RUNTIME, false, false, false }
		if len(recs) <= 1 {
			parts, lf, hlt, ec := edit_run_doc(o, sh, worker, src, sp, ro, true, disp, stderr_w, alloc)
			defer delete(parts)
			if hlt { return ec, false, true, false }
			if ec != EXIT_OK || len(parts) == 0 {
				return ec if ec != EXIT_OK else EXIT_RUNTIME, false, false, false
			}
			any_out^, last_falsy^ = true, lf
			edited = parts[0]
		} else {
			out := make([dynamic]u8, 0, len(src), alloc)
			keep := false
			defer if !keep { delete(out) }
			emitted_docs := 0
			for spn in recs {
				rec := src[spn.lo:spn.end]
				parts, lf, hlt, ec := edit_run_doc(o, sh, worker, rec, sp, ro, false, disp, stderr_w, alloc, src, spn.lo)
				defer delete(parts)
				if hlt { return ec, false, true, false }
				if ec != EXIT_OK { return EXIT_RUNTIME, false, false, false }
				for pb in parts {
					any_out^, last_falsy^ = true, lf
					if e.family == .Yaml && emitted_docs > 0 && !bytes.has_prefix(bytes.trim_left_space(pb), transmute([]u8)string("---")) {
						append(&out, "---\n")
					}
					append(&out, ..pb)
					need_nl := !e.binary && (len(pb) == 0 || pb[len(pb) - 1] != '\n')
					delete(pb, alloc)
					if need_nl { append(&out, '\n') }
					emitted_docs += 1
				}
			}
			keep = true
			edited = out[:]
		}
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
