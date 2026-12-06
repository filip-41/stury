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
import "stury:stury"

// ---- `stury fmt` ----

@(private = "file")
Zero_Indent_Writer :: struct {
	dst:           io.Writer,
	at_line_start: bool,
}

// Strips leading indentation spaces after every newline from strict JSON pretty output (`indent = 1`)
// to produce jq-compatible `--indent 0` formatting without a separate JSON tree walker.
@(private = "file")
zero_indent_writer :: proc(zw: ^Zero_Indent_Writer) -> io.Writer {
	stream_proc :: proc(data: rawptr, mode: io.Stream_Mode, p: []u8, _: i64, _: io.Seek_From) -> (i64, io.Error) {
		z := (^Zero_Indent_Writer)(data)
		#partial switch mode {
		case .Query:
			return io.query_utility({.Write})
		case .Write:
			for rem := p; len(rem) > 0; {
				if z.at_line_start {
					i := 0
					for i < len(rem) && rem[i] == ' ' { i += 1 }
					rem = rem[i:]
					if len(rem) == 0 { break }
					z.at_line_start = false
				}
				nl := bytes.index_byte(rem, '\n')
				seg := rem[:nl + 1] if nl >= 0 else rem
				for left := seg; len(left) > 0; {
					wrote, err := io.write(z.dst, left)
					if err != .None { return 0, err }
					if wrote <= 0 { return 0, .Short_Write }
					left = left[wrote:]
				}
				if nl >= 0 { z.at_line_start = true }
				rem = rem[len(seg):]
			}
			return i64(len(p)), .None
		}
		return 0, .Empty
	}
	return {procedure = stream_proc, data = zw}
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
	need_xml_schema := .Xml_Arrays in e.caps && o.xml_arrays == .Schema && sc != nil
	zw := Zero_Indent_Writer{dst = dst_w}
	eff_w, eff_wopts := dst_w, wopts
	if o.to_render == .None && !o.compact && o.indent_set && o.indent == 0 && !o.tab && to_e.id == .Json {
		eff_w = zero_indent_writer(&zw)
		eff_wopts.indent = 1
	}
	need_yaml_materialize := o.to_render == .None && e.tabular && to_e.family == .Yaml
	need_tabular_records := o.to_render == .None && (e.tabular || .Columnar_Buffered_Write in e.caps) && to_e.family == .Json && (o.to_framing == .Lines || o.to_framing == .Seq)
	if o.to_render != .None || need_xml_schema || need_yaml_materialize || need_tabular_records {
		doc, berr := engine.build(src, sp, ro, alloc)
		if berr != nil { return {}, berr }
		defer tape.destroy_document(&doc)
		if need_xml_schema {
			if nerr := engine.apply_xml_arrays(&doc, .Schema, sc.description, alloc); nerr != nil {
				return {}, nerr
			}
		}
		if o.to_render != .None {
			if werr := write_doc_render_to(dst_w, &doc, o.to_render, {sort_keys = o.sort_keys, compact = o.compact, no_header = o.dsv_out.no_header}, alloc); werr != nil {
				return {}, werr
			}
			return {}, nil
		}
		if need_yaml_materialize {
			tt: engine.Write_Token_Tape
			if terr := engine.token_tape_start(&tt, false, int(o.budget.depth), alloc); terr != nil {
				return {}, engine.Write_Error(terr)
			}
			defer engine.token_tape_drop(&tt)
			if terr := engine.tokens_of(&doc, tape.ROOT, &tt, engine.token_tape_take, alloc); terr != nil {
				return {}, terr
			}
			mdoc, derr := engine.token_tape_document(&tt)
			if derr != nil { return {}, engine.Write_Error(derr) }
			wdr, werr := engine.write_to(eff_w, &mdoc, to_sp, eff_wopts, alloc)
			if werr != nil { return wdr, werr }
			return wdr, nil
		}
		if need_tabular_records {
			if len(doc.nodes) > 0 && doc.nodes[0].kind == .Array {
				r := tape.Reader{doc = &doc}
				it, _, cerr := tape.children(r, tape.ROOT, alloc)
				if cerr != nil { return {}, engine.Write_Error(cerr) }
				defer tape.destroy_children(&it)
				row_wopts := eff_wopts
				row_wopts.indent = 0
				row_wopts.tab = false
				row_wopts.framing = .Seq if o.to_framing == .Seq else .Lines
				total_dr: tape.Facts
				for {
					_, elem, p := tape.next_child(r, &it, .All)
					if p != .Found { break }
					row_wopts.node = elem
					wdr, werr := engine.write_to(eff_w, &doc, to_sp, row_wopts, alloc)
					if werr != nil { return total_dr, werr }
					total_dr += wdr
				}
				return total_dr, nil
			}
			wdr, werr := engine.write_to(eff_w, &doc, to_sp, eff_wopts, alloc)
			if werr != nil { return wdr, werr }
			return wdr, nil
		}
		wdr, werr := engine.write_to(eff_w, &doc, to_sp, eff_wopts, alloc)
		if werr != nil { return wdr, werr }
		return wdr, nil
	}
	return engine.format_to(eff_w, src, sp, to_sp, ro, eff_wopts, alloc)
}

@(private = "file")
write_dropped_facts_note :: proc(stderr_w: io.Writer, disp: string, dropped: tape.Facts) {
	if stderr_w.procedure == nil || dropped == {} { return }
	Group :: struct {
		mask:  tape.Facts,
		label: string,
	}
	groups := [?]Group{
		{{.Comment, .Comment_Inline, .Comment_Foot}, "comments"},
		{{.Tag, .Tag_Number}, "tags"},
		{{.Anchor}, "anchors"},
		{{.Alias}, "aliases"},
		{{.Instruction, .Instruction_Foot}, "processing instructions"},
		{{.Doctype}, "doctype"},
		{{.Directive}, "directives"},
		{{.Attribute}, "attributes"},
		{{.Namespace}, "namespaces"},
		{{.Style}, "styles"},
		{{.Name}, "names"},
		{{.Content}, "content"},
		{{.Absent}, "missing fields"},
	}
	buf: [256]u8
	sb := strings.builder_from_bytes(buf[:])
	first := true
	for g in groups {
		if (dropped & g.mask) != {} {
			if !first { strings.write_string(&sb, ", ") }
			strings.write_string(&sb, g.label)
			first = false
		}
	}
	if first { return }
	fmt.wprintf(stderr_w, "stury: note (%s): dropped %s\n", disp, strings.to_string(sb))
}

@(private = "file")
fmt_docs_to_tabular :: proc(
	docs: []tape.Document,
	fr: engine.Framing,
	o: ^Options,
	to_sp: engine.Spec,
	wopts: engine.Write_Options,
	alloc: runtime.Allocator,
) -> ([]u8, engine.Write_Error) {
	buf: bytes.Buffer
	bytes.buffer_init_allocator(&buf, 0, 256, alloc)
	defer bytes.buffer_destroy(&buf)
	tw_opts := wopts
	tw_opts.framing = .Lines
	tw: engine.Dsv_Writer
	if serr := engine.dsv_writer_start(&tw, to_sp, tw_opts, bytes.buffer_to_stream(&buf), alloc); serr != nil {
		return nil, serr
	}
	for &d in docs {
		unwrap_array := false
		if len(d.nodes) > 0 && d.nodes[0].kind == .Array {
			if fr == .Single {
				unwrap_array = true
			} else if len(docs) == 1 {
				r := tape.Reader{doc = &d}
				if first, p := tape.element(r, tape.ROOT, 0); p != .Found || d.nodes[first].kind == .Object || d.nodes[first].kind == .Array {
					unwrap_array = true
				}
			}
		}
		if unwrap_array {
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
fmt_commit_output :: proc(
	o: ^Options,
	p, disp: string,
	orig, formatted: []u8,
	is_binary, diff_binary: bool,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	alloc, diff_alloc: runtime.Allocator,
	changed: ^bool,
	ci_rep: ^CI_Report,
) -> (code: int, open_err: bool, io_fatal: bool) {
	if o.diff_preview && !write_unified_diff(osink, disp, orig, formatted, diff_binary, diff_alloc, o.budget.memory) {
		if osink.failed { return EXIT_USAGE, false, true }
		fmt.wprintln(stderr_w, "stury: error: out of memory")
		return EXIT_RUNTIME, false, false
	}
	ccode := commit_file_output(o, p, disp, orig, formatted, "is not formatted", osink, stderr_w, alloc, changed, ci_rep, "fmt.unformatted", "File is not formatted", is_binary)
	return ccode, false, ccode == EXIT_USAGE && osink.failed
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
	changed: ^bool = nil,
	ci_rep: ^CI_Report = nil,
	diff_alloc: runtime.Allocator = {},
	validate_schema := true,
) -> (code: int, open_err: bool, io_fatal: bool) {
	if walk_report_unlisted(o, p, stderr_w) { return EXIT_OK, true, false }
	disp := "<stdin>" if p == "-" else p
	sp, fr := detect_file_spec(o, p, alloc)
	e, _ := engine.entry_of_spec(sp)
	v, rok := read_input_view_ci(ci_rep, p, stdin_override, stderr_w, alloc, allow_mmap = !o.in_place, max_memory = o.budget.memory, is_binary = entry_skips_magic_decomp(e))
	if !rok { return EXIT_RUNTIME if v.data_err else EXIT_OK, !v.data_err, false }
	defer if !skip_release { input_view_release(&v) }
	src := v.data
	ro := read_opts_of(o, sp, runner)
	to_sp := o.to_spec if o.has_to else sp
	to_e, _ := engine.entry_of_spec(to_sp)
	dalloc := diff_alloc if diff_alloc.procedure != nil else alloc
	want_compact_default := !o.indent_set && (o.to_framing == .Lines || (!o.has_to && fr == .Lines))
	wopts := make_write_opts(o, to_sp, 0 if want_compact_default else o.indent)

	eff_fr := promote_single_framing(e, fr)
	if eff_fr == .Concatenated && fr == .Single && e.family == .Json && len(bytes.trim_space(src)) == 0 {
		eff_fr = .Single
	}

	rec_err_w := io.Writer{} if ci_rep != nil else stderr_w

	if !e.tabular && (eff_fr == .Lines || eff_fr == .Seq || eff_fr == .Concatenated) {
		// Validate all records against schema before writing anything (keeps `--in-place` untouched on failure).
		if sc != nil && validate_schema {
			vit, vok := rec_loop_open(src, sp, eff_fr, ro, false, disp, rec_err_w, alloc)
			if !vok {
				if ci_rep != nil { _ = ci_record_tape_error(ci_rep, disp, vit.open_err, src, sp) }
				return EXIT_RUNTIME, false, false
			}
			defer rec_loop_close(&vit)
			vworst := EXIT_OK
			vrec_no := i64(0)
			errs_shown := 0
			max_errs_noted := false
			for rec, rinfo, err in rec_loop_next(&vit) {
				if ci_rep != nil && ci_rep.oom { return EXIT_RUNTIME, false, false }
				vrec_no += 1
				if err != nil {
					_ = report_tape_error(ci_rep, stderr_w, disp, err, src, sp)
					return EXIT_RUNTIME, false, false
				}
				rc := check_bytes_schema(o, sc, disp, rec, sp, vrec_no, nil, osink, stderr_w, alloc, src, rinfo.lo, &errs_shown, &max_errs_noted, ci_rep = ci_rep)
				if ci_rep != nil && ci_rep.oom { return EXIT_RUNTIME, false, false }
				vworst = max(vworst, rc)
			}
			if vit.tail_err != nil {
				if ci_rep != nil { _ = ci_record_tape_error(ci_rep, disp, vit.tail_err, src, sp) }
				return EXIT_RUNTIME, false, false
			}
			if vworst != EXIT_OK { return vworst, false, false }
		}

		it, ok := rec_loop_open(src, sp, eff_fr, ro, false, disp, rec_err_w, alloc)
		if !ok {
			if ci_rep != nil { _ = ci_record_tape_error(ci_rep, disp, it.open_err, src, sp) }
			return EXIT_RUNTIME, false, false
		}
		defer rec_loop_close(&it)

		if o.to_render != .None || to_e.tabular || .Columnar_Buffered_Write in to_e.caps {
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
				if err != nil {
					_ = report_tape_error(ci_rep, stderr_w, disp, err, src, sp)
					return EXIT_RUNTIME, false, false
				}
				d, berr := engine.build(rec, sp, ro, alloc)
				if berr != nil {
					_ = report_tape_error(ci_rep, stderr_w, disp, berr, rec, sp, false, src, rinfo.lo)
					return EXIT_RUNTIME, false, false
				}
				if _, aerr := append(&docs, d); aerr != nil {
					tape.destroy_document(&d)
					fmt.wprintln(stderr_w, "stury: error: out of memory")
					return EXIT_RUNTIME, false, false
				}
			}
			if it.tail_err != nil {
				if ci_rep != nil { _ = ci_record_tape_error(ci_rep, disp, it.tail_err, src, sp) }
				return EXIT_RUNTIME, false, false
			}
			wtxt: []u8
			werr: engine.Write_Error
			if to_e.tabular {
				wtxt, werr = fmt_docs_to_tabular(docs[:], fr, o, to_sp, wopts, alloc)
			} else if .Columnar_Buffered_Write in to_e.caps {
				if to_one_doc && docs_written^ >= 1 {
					_ = out_stream_flush(osink)
					fmt.wprintf(stderr_w, "stury: error: --to %s writes one document: the input gave a second text; --in-place writes each file as its own\n", o.to_name)
					return EXIT_RUNTIME, false, false
				}
				tt: engine.Write_Token_Tape
				if terr := engine.token_tape_start(&tt, true, int(o.budget.depth), alloc); terr != nil {
					werr = engine.Write_Error(terr)
				} else {
					defer engine.token_tape_drop(&tt)
					for &d in docs {
						if terr := engine.tokens_of(&d, tape.ROOT, &tt, engine.token_tape_take, alloc); terr != nil {
							werr = terr
							break
						}
					}
					if werr == nil {
						if !engine.token_tape_done(&tt) {
							werr = engine.Write_Refused{tape.Node_Index(tt.seq.taken), .Malformed}
						} else if tdoc, tderr := engine.token_tape_document(&tt); tderr != nil {
							werr = engine.Write_Error(tderr)
						} else {
							cwopts := wopts
							cwopts.node = tape.Node_Index(1) if len(docs) == 1 else tape.ROOT
							wtxt, _, werr = engine.write(&tdoc, to_sp, cwopts, alloc)
						}
					}
				}
				if werr == nil { docs_written^ += 1 }
			} else if len(docs) == 1 {
				wtxt, werr = write_doc_render(&docs[0], o.to_render, {sort_keys = o.sort_keys, compact = o.compact, no_header = o.dsv_out.no_header}, alloc)
			} else {
				ropts := engine.Render_Options{sort_keys = o.sort_keys, compact = o.compact, no_header = o.dsv_out.no_header}
				if o.to_render == .Table {
					wtxt, werr = engine.write_table_docs(docs[:], ropts, alloc)
				} else {
					wtxt, werr = engine.write_markdown_docs(docs[:], ropts, alloc)
				}
			}
			if werr != nil {
				fcode := report_format_error(werr, disp, src, sp, osink, stderr_w, alloc, to_sp = to_sp, ro = ro, ci_rep = ci_rep)
				return fcode, false, fcode == EXIT_USAGE
			}
			defer delete(wtxt, alloc)
			return fmt_commit_output(o, p, disp, src, wtxt, e.binary, e.binary || to_e.binary, osink, stderr_w, alloc, dalloc, changed, ci_rep)
		}

		// Stream directly to stdout when not `--check`/`--in-place`/`--diff`, so partial output flushes before a later parse error (`cli.tsv:2003, 2005`).
		stream_direct := !o.check && !o.in_place && !o.diff_preview
		fb_buf: bytes.Buffer
		if !stream_direct { bytes.buffer_init_allocator(&fb_buf, 0, len(src), alloc) }
		defer if !stream_direct { bytes.buffer_destroy(&fb_buf) }
		dst_w := out_stream_writer(osink) if stream_direct else bytes.buffer_to_stream(&fb_buf)
		dropped: tape.Facts
		rec_emitted := 0
		for rec, rinfo, err in rec_loop_next(&it) {
			if err != nil {
				if stream_direct { _ = out_stream_flush(osink) }
				_ = report_tape_error(ci_rep, stderr_w, disp, err, src, sp)
				return EXIT_RUNTIME, false, false
			}
			if to_one_doc && docs_written^ >= 1 {
				_ = out_stream_flush(osink)
				fmt.wprintf(stderr_w, "stury: error: --to %s writes one document: the input gave a second text; --in-place writes each file as its own\n", o.to_name)
				return EXIT_RUNTIME, false, false
			}
			prefix: []u8
			if o.to_framing == .Seq || eff_fr == .Seq {
				rs := [1]u8{0x1e}
				if !write_all_to(dst_w, rs[:]) {
					if stream_direct { return EXIT_USAGE, false, true }
					fmt.wprintln(stderr_w, "stury: error: out of memory")
					return EXIT_RUNTIME, false, false
				}
			} else if to_e.family == .Yaml && rec_emitted > 0 && !bytes.has_prefix(bytes.trim_left_space(rec), transmute([]u8)string("---")) {
				prefix = transmute([]u8)string("---\n")
			}
			if len(prefix) > 0 && !write_all_to(dst_w, prefix) {
				if stream_direct { return EXIT_USAGE, false, true }
				fmt.wprintln(stderr_w, "stury: error: out of memory")
				return EXIT_RUNTIME, false, false
			}
			before_bytes := osink.total_written if stream_direct else u64(bytes.buffer_length(&fb_buf))
			dr, ferr := format_single_doc_to(dst_w, o, sc, rec, sp, to_sp, ro, wopts, alloc)
			if ferr != nil {
				fcode := report_format_error(ferr, disp, rec, sp, osink, stderr_w, alloc, src, rinfo.lo, to_sp = to_sp, ro = ro, ci_rep = ci_rep)
				return fcode if stream_direct else EXIT_RUNTIME, false, stream_direct && fcode == EXIT_USAGE
			}
			dropped += dr
			after_bytes := osink.total_written if stream_direct else u64(bytes.buffer_length(&fb_buf))
			last_b := osink.last_byte if stream_direct else (bytes.buffer_to_bytes(&fb_buf)[bytes.buffer_length(&fb_buf) - 1] if bytes.buffer_length(&fb_buf) > 0 else 0)
			if !to_e.binary && (after_bytes == before_bytes || last_b != '\n') {
				nl := [1]u8{'\n'}
				if !write_all_to(dst_w, nl[:]) {
					if stream_direct { return EXIT_USAGE, false, true }
					fmt.wprintln(stderr_w, "stury: error: out of memory")
					return EXIT_RUNTIME, false, false
				}
			}
			if stream_direct && osink.unbuffered && !out_stream_flush(osink) { return EXIT_USAGE, false, true }
			rec_emitted += 1
			docs_written^ += 1
		}
		if it.tail_err != nil {
			if stream_direct { _ = out_stream_flush(osink) }
			if ci_rep != nil { _ = ci_record_tape_error(ci_rep, disp, it.tail_err, src, sp) }
			return EXIT_RUNTIME, false, false
		}
		if o.diff_facts && dropped != {} { write_dropped_facts_note(stderr_w, disp, dropped) }
		if stream_direct { return EXIT_OK, false, false }
		return fmt_commit_output(o, p, disp, src, bytes.buffer_to_bytes(&fb_buf), e.binary, e.binary || to_e.binary, osink, stderr_w, alloc, dalloc, changed, ci_rep)
	}

	if sc != nil && validate_schema {
		if chk := check_bytes_schema(o, sc, disp, src, sp, 1, nil, osink, stderr_w, alloc, ci_rep = ci_rep); chk != EXIT_OK {
			return chk, false, false
		}
	}
	if to_one_doc && docs_written^ >= 1 {
		_ = out_stream_flush(osink)
		fmt.wprintf(stderr_w, "stury: error: --to %s writes one document: the input gave a second text; --in-place writes each file as its own\n", o.to_name)
		return EXIT_RUNTIME, false, false
	}

	stream_direct := !o.check && !o.in_place && !o.diff_preview
	buf: bytes.Buffer
	if !stream_direct { bytes.buffer_init_allocator(&buf, 0, len(src), alloc) }
	defer if !stream_direct { bytes.buffer_destroy(&buf) }
	dst_w := out_stream_writer(osink) if stream_direct else bytes.buffer_to_stream(&buf)
	before_bytes := osink.total_written if stream_direct else u64(0)
	dropped, ferr := format_single_doc_to(dst_w, o, sc, src, sp, to_sp, ro, wopts, alloc)
	if ferr != nil {
		fcode := report_format_error(ferr, disp, src, sp, osink, stderr_w, alloc, to_sp = to_sp, ro = ro, ci_rep = ci_rep)
		return fcode, false, fcode == EXIT_USAGE
	}
	after_bytes := osink.total_written if stream_direct else u64(bytes.buffer_length(&buf))
	last_b := osink.last_byte if stream_direct else (bytes.buffer_to_bytes(&buf)[bytes.buffer_length(&buf) - 1] if bytes.buffer_length(&buf) > 0 else 0)
	is_tabular_records := o.to_render == .None && (e.tabular || .Columnar_Buffered_Write in e.caps) && to_e.family == .Json && (o.to_framing == .Lines || o.to_framing == .Seq)
	if !to_e.binary && !(is_tabular_records && after_bytes == before_bytes) && (after_bytes == before_bytes || last_b != '\n') {
		nl := [1]u8{'\n'}
		if !write_all_to(dst_w, nl[:]) && stream_direct { return EXIT_USAGE, false, true }
	}
	if stream_direct && osink.unbuffered && !out_stream_flush(osink) { return EXIT_USAGE, false, true }
	if o.diff_facts && dropped != {} { write_dropped_facts_note(stderr_w, disp, dropped) }
	docs_written^ += 1
	if stream_direct { return EXIT_OK, false, false }
	return fmt_commit_output(o, p, disp, src, bytes.buffer_to_bytes(&buf), e.binary, e.binary || to_e.binary, osink, stderr_w, alloc, dalloc, changed, ci_rep)
}

run_fmt :: proc(o: ^Options, stdin_override: Maybe([]u8), stdout_w, stderr_w: io.Writer, runner: ^tape.Runner, alloc: runtime.Allocator, rctx: ^Run_Ctx = nil) -> int {
	if !preflight_in_place(o, true, stderr_w, alloc) { return EXIT_USAGE }
	fast_exit := rctx_fast_exit(rctx)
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

	to_one_doc := false
	if o.has_to && !o.in_place && !o.check && !o.diff_preview && o.to_render == .None {
		if te, ok := engine.entry_of_spec(o.to_spec); ok && (.Single_Doc_Write in te.caps || .Columnar_Buffered_Write in te.caps) {
			to_one_doc = true
		}
	}

	bguard: Locked_Allocator
	balloc := locked_allocator_of(&bguard, alloc, o.budget.memory) if o.budget.memory > 0 else alloc
	defer if o.budget.memory > 0 && !fast_exit { locked_allocator_destroy(&bguard) }

	report_base_dir, bd_ok := resolve_report_base_dir(o, "", stderr_w, alloc)
	if !bd_ok { return EXIT_USAGE }
	defer if report_base_dir != "" && !fast_exit { delete(report_base_dir, alloc) }

	use_ci := o.check && is_ci_report(o.report)
	ci_rep: CI_Report
	if use_ci { ci_report_init(&ci_rep, balloc, "stury fmt --check", report_base_dir) }
	defer if use_ci && !fast_exit { ci_report_destroy(&ci_rep) }
	ci_ptr := &ci_rep if use_ci else nil

	if o.explain {
		explain_print_config_header(stderr_w, o.project_config)
	}

	osink: Out_Stream
	out_stream_init(&osink, stdout_w, o.unbuffered, false, rctx_wrote_ptr(rctx))
	one_doc_buf: bytes.Buffer
	one_doc_osink: Out_Stream
	target_osink := &osink
	if to_one_doc {
		bytes.buffer_init_allocator(&one_doc_buf, 0, 256, alloc)
		out_stream_init(&one_doc_osink, bytes.buffer_to_stream(&one_doc_buf), false, false)
		target_osink = &one_doc_osink
	}
	defer if to_one_doc && !fast_exit { bytes.buffer_destroy(&one_doc_buf) }
	fb := [1]string{"-"}
	paths := o.files[:] if (len(o.files) > 0 || o.walked) else fb[:]
	has_open_err, worst := false, EXIT_OK
	docs_written, changed_count := 0, 0
	has_rules := o.project_config != nil && o.project_config.loaded && len(o.project_config.rules) > 0

	can_par_files := runner != nil && runner.threads > 0 && len(paths) >= 2 &&
		!to_one_doc && !o.unbuffered && !o.explain &&
		o.budget.memory == 0 && o.budget.steps == 0 && !paths_contain_stdin(paths)
	if can_par_files && o.in_place && fmt_has_duplicate_targets(paths, alloc) {
		can_par_files = false
	}
	handled_par := false
	if can_par_files {
		pcode, popen, pworst, pchanged, handled, fatal_ret := fmt_files_parallel(
			o, &sc_cache, paths, stdin_override, target_osink, stderr_w, runner, alloc, lalloc,
			ci_ptr, report_base_dir, has_rules, fast_exit,
		)
		if fatal_ret { return pcode }
		if handled {
			handled_par = true
			has_open_err = popen
			worst = pworst
			changed_count = pchanged
		}
	}

	if !handled_par {
	for p, pidx in paths {
		if ci_ptr != nil && ci_ptr.oom { break }
		fp: File_Policy
		file_o := o^
		if has_rules || o.explain {
			fp = resolve_file_policy(o, p, alloc, track_rules = o.explain)
			if o.explain {
				explain_print_file_policy(stderr_w, p, &fp, for_fmt = true)
			}
			file_o = options_with_policy(o, &fp)
		}
		defer file_policy_destroy(&fp)
		sc: ^schema.Compiled
		cli_schema := .Schema in o.cli_set
		need_xml_schema := false
		if !cli_schema && file_o.schema_file != "" && file_o.xml_arrays == .Schema {
			fsp, _ := detect_file_spec(&file_o, p, alloc)
			if fe, fok := engine.entry_of_spec(fsp); fok && .Xml_Arrays in fe.caps {
				need_xml_schema = true
			}
		}
		if file_o.schema_file != "" && (cli_schema || need_xml_schema) {
			sc_ok: bool
			sc, sc_ok = schema_cache_get(&sc_cache, &file_o, file_o.schema_file, stderr_w, stdin_override)
			if !sc_ok { return EXIT_USAGE }
		}
		file_changed := false
		code, oerr, io_fatal := fmt_one_file(&file_o, sc, p, stdin_override, target_osink, stderr_w, runner, to_one_doc, &docs_written, alloc, fast_exit && pidx == len(paths) - 1, &file_changed, ci_ptr, balloc, validate_schema = cli_schema)
		if io_fatal { return report_stdout_error(stderr_w, target_osink.io_err) }
		if file_changed { changed_count += 1 }
		if oerr { has_open_err = true; continue }
		if ci_ptr != nil {
			_ = ci_report_add_target(ci_ptr, p, "<stdin>")
			if ci_ptr.oom { break }
		}
		worst = max(worst, code)
		if to_one_doc && code != EXIT_OK { break }
	}
	}
	if to_one_doc {
		if worst == EXIT_OK && !has_open_err {
			if !out_stream_flush(&one_doc_osink) { return report_stdout_error(stderr_w, one_doc_osink.io_err) }
			if bytes.buffer_length(&one_doc_buf) > 0 && !out_stream_bytes(&osink, bytes.buffer_to_bytes(&one_doc_buf)) {
				return report_stdout_error(stderr_w, osink.io_err)
			}
		}
	}
	if use_ci && !has_open_err {
		if ecode, eok := ci_report_finish_emit(&ci_rep, o.report, &osink, stderr_w, alloc); !eok { return ecode }
	}
	if !out_stream_flush(&osink) { return report_stdout_error(stderr_w, osink.io_err) }
	if !use_ci && (o.check || o.in_place) && len(paths) > 1 && stderr_w.procedure != nil {
		fmt.wprintf(stderr_w, "stury: %d of %d files %s\n", changed_count, len(paths), "would change" if o.check else "changed")
	}
	return EXIT_USAGE if has_open_err else worst
}

@(private = "file")
fmt_has_duplicate_targets :: proc(paths: []string, alloc: runtime.Allocator) -> bool {
	seen, serr := make(map[string]struct{}, len(paths), alloc)
	if serr != nil { return true }
	defer {
		for k in seen { delete(k, alloc) }
		delete(seen)
	}
	for p in paths {
		raw, ok := canonical_path_of(p, alloc)
		if !ok {
			cerr: runtime.Allocator_Error
			raw, cerr = ci_resolve_abs_clean(p, alloc)
			if cerr != nil { return true }
		}
		clean, clerr := ci_clean_slashes(raw, alloc)
		delete(raw, alloc)
		if clerr != nil { return true }
		key := clean
		when ODIN_OS == .Windows {
			lower, lerr := strings.to_lower(clean, alloc)
			delete(clean, alloc)
			if lerr != nil { return true }
			key = lower
		}
		if key in seen {
			delete(key, alloc)
			return true
		}
		seen[key] = {}
	}
	return false
}

@(private = "file")
Fmt_File_Slot :: struct {
	bufs:     Par_File_Buffers,
	file_o:   Options,
	fp:       File_Policy,
	has_fp:   bool,
	sc:       ^schema.Compiled,
	path:     string,
	code:     int,
	open_err: bool,
	io_fatal: bool,
	io_err:   io.Error,
	changed:  bool,
}

@(private = "file")
fmt_files_parallel :: proc(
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
) -> (fatal_code: int, has_open_err: bool, worst, changed_count: int, handled, fatal_ret: bool) {
	wave_cap := min(len(paths), (runner.threads + 1) * 4)
	if wave_cap < 2 { return EXIT_OK, false, EXIT_OK, 0, false, false }

	slots, serr := make([]Fmt_File_Slot, wave_cap, lalloc)
	if serr != nil { return EXIT_OK, false, EXIT_OK, 0, false, false }
	for &s in slots {
		par_file_buffers_init(&s.bufs, lalloc, ci_ptr, "stury fmt --check", report_base_dir)
	}
	defer if !fast_exit {
		for &s in slots {
			if s.has_fp { file_policy_destroy(&s.fp) }
			par_file_buffers_destroy(&s.bufs)
		}
		delete(slots, lalloc)
	}

	cli_schema := .Schema in o.cli_set
	base_sc: ^schema.Compiled
	if !has_rules && o.schema_file != "" && cli_schema {
		sc_ok: bool
		base_sc, sc_ok = schema_cache_get(sc_cache, o, o.schema_file, stderr_w, stdin_override)
		if !sc_ok { return EXIT_USAGE, false, EXIT_OK, 0, true, true }
	}

	Fmt_Files_Job :: struct {
		slots:          []Fmt_File_Slot,
		stdin_override: Maybe([]u8),
		lalloc:         runtime.Allocator,
		use_ci:         bool,
		cli_schema:     bool,
	}

	run_slot :: proc(arg: rawptr, k: int) {
		j := (^Fmt_Files_Job)(arg)
		s := &j.slots[k]
		slot_osink: Out_Stream
		out_stream_init(&slot_osink, bytes.buffer_to_stream(&s.bufs.out_buf), false, false)
		slot_ci := &s.bufs.ci if j.use_ci else nil
		local_docs := 0
		s.code, s.open_err, s.io_fatal = fmt_one_file(
			&s.file_o, s.sc, s.path, j.stdin_override,
			&slot_osink, strings.to_writer(&s.bufs.err_sb),
			nil, false, &local_docs, j.lalloc,
			skip_release = false, changed = &s.changed, ci_rep = slot_ci,
			diff_alloc = j.lalloc, validate_schema = j.cli_schema,
		)
		if !out_stream_flush(&slot_osink) {
			s.io_fatal = true
		}
		s.io_err = slot_osink.io_err
	}

	job := Fmt_Files_Job{
		slots          = slots,
		stdin_override = stdin_override,
		lalloc         = lalloc,
		use_ci         = ci_ptr != nil,
		cli_schema     = cli_schema,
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
			s.code, s.open_err, s.io_fatal, s.io_err, s.changed = EXIT_OK, false, false, .None, false
			p := paths[base + k]
			s.path = p
			s.file_o = o^
			s.sc = base_sc

			if has_rules {
				s.fp = resolve_file_policy(o, p, alloc, track_rules = false)
				s.has_fp = true
				s.file_o = options_with_policy(o, &s.fp)
				s.sc = nil
			}
			need_xml_schema := false
			if !cli_schema && s.file_o.schema_file != "" && s.file_o.xml_arrays == .Schema {
				fsp, _ := detect_file_spec(&s.file_o, p, alloc)
				if fe, fok := engine.entry_of_spec(fsp); fok && .Xml_Arrays in fe.caps {
					need_xml_schema = true
				}
			}
			if s.file_o.schema_file != "" && (cli_schema || need_xml_schema) && s.sc == nil {
				sc_ok: bool
				s.sc, sc_ok = schema_cache_get(sc_cache, &s.file_o, s.file_o.schema_file, usage_w, stdin_override)
				if !sc_ok {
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
				return report_stdout_error(stderr_w, osink.io_err), has_open_err, worst, changed_count, true, true
			}
			if s.io_fatal {
				return report_stdout_error(stderr_w, s.io_err if s.io_err != .None else osink.io_err), has_open_err, worst, changed_count, true, true
			}
			if s.changed { changed_count += 1 }
			if s.open_err {
				has_open_err = true
				continue
			}
			if !par_file_buffers_merge_ci(&s.bufs, ci_ptr, s.path) { break }
			worst = max(worst, s.code)
		}

		if usage_failed {
			if strings.builder_len(usage_sb) > 0 && stderr_w.procedure != nil {
				_, _ = io.write_string(stderr_w, strings.to_string(usage_sb))
			}
			return EXIT_USAGE, has_open_err, worst, changed_count, true, true
		}
	}
	return EXIT_OK, has_open_err, worst, changed_count, true, false
}

// ---- `stury edit` ----

@(private = "file")
Edit_Span :: struct { lo, end: u64 }
@(private = "file")
Edit_Part :: struct { span_idx: int, bytes: []u8 }

@(private = "file")
Edit_Eval_Ctx :: struct {
	h:     query.Heap,
	globs: []query.Value,
	alloc: runtime.Allocator,
}

@(private = "file")
edit_eval_ctx_init :: proc(ev: ^Edit_Eval_Ctx, o: ^Options, sh: ^Shared_Query_State, worker: ^Query_Worker, disp: string, alloc: runtime.Allocator) -> bool {
	query.heap_init(&ev.h, alloc, memory_limit = o.budget.memory, depth = int(o.budget.depth))
	globs, gok := stury.session_build_globals(&ev.h, sh.main_prog, &sh.session, alloc)
	if !gok {
		query.heap_destroy(&ev.h)
		return false
	}
	ev.globs, ev.alloc = globs, alloc
	cw_extra(worker).hook_ctx.file_path = disp
	return true
}

@(private = "file")
edit_eval_ctx_destroy :: proc(ev: ^Edit_Eval_Ctx) {
	for g in ev.globs { query.release(&ev.h, g) }
	delete(ev.globs, ev.alloc)
	query.heap_destroy(&ev.h)
}

@(private = "file")
edit_fail_msg :: proc(ci_rep: ^CI_Report, stderr_w: io.Writer, display, prefix, msg: string) {
	if ci_rep != nil {
		_ = ci_report_push(ci_rep, {
			code       = "edit.error",
			rule_name  = "Edit execution error",
			level      = .Error,
			file       = display,
			detail_key = msg,
			message    = msg,
			exit_code  = EXIT_RUNTIME,
		})
	} else {
		fmt.wprintf(stderr_w, "%s (%s): %s\n", prefix, display, msg)
	}
}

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
	ci_rep: ^CI_Report = nil,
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
		_ = report_tape_error(ci_rep, stderr_w, display, berr, src, sp, false, place_src, place_off)
		return parts, false, false, EXIT_RUNTIME
	}
	ev: Edit_Eval_Ctx
	if !edit_eval_ctx_init(&ev, o, sh, worker, display, alloc) {
		tape.destroy_document(&doc)
		return parts, false, false, EXIT_RUNTIME
	}
	defer edit_eval_ctx_destroy(&ev)
	inp, ov, ost := query.overlay_from_doc(&ev.h, doc, doc_owned = true)
	if ost != .Ok {
		tape.destroy_document(&doc)
		return parts, false, false, EXIT_RUNTIME
	}
	_ = query.retain(inp)
	defer query.release(&ev.h, inp)

	outs := make([dynamic]query.Value, alloc)
	defer {
		for v in outs { query.release(&ev.h, v) }
		delete(outs)
	}
	if hlt, ec := edit_run_jq_on_value(o, sh, &ev.h, ev.globs, &worker.hooks, inp, display, stderr_w, &outs, alloc, ci_rep); hlt || ec != EXIT_OK {
		return parts, false, hlt, ec
	}
	if single_doc {
		if len(outs) == 0 {
			edit_fail_msg(ci_rep, stderr_w, display, "stury: edit", "filter produced no output")
			return parts, false, false, EXIT_RUNTIME
		}
		if len(outs) > 1 {
			msg := fmt.aprintf("filter must emit 1 output, got %d", len(outs), allocator = alloc)
			edit_fail_msg(ci_rep, stderr_w, display, "stury: edit", msg)
			delete(msg, alloc)
			return parts, false, false, EXIT_RUNTIME
		}
	}
	eopts := engine.Edit_Options{reflow = o.reflow, indent = 0 if o.compact else u8(max(o.indent, 0)), tab = o.tab && !o.compact}
	for v, i in outs {
		vt := query.type_of(v)
		last_falsy = (vt == .Null || vt == .False)
		if i == 0 {
			yopts := tape.Yaml_Options{dialect = o.yaml_schema} if o.yaml_schema_set else {}
			cres, cerr := engine.reconcile_edit(&ev.h, ov, v, sp, eopts, alloc, yopts)
			if cerr != nil {
				engine.destroy_commit_result(&cres)
				msg := edit_error_text(cerr, alloc)
				edit_fail_msg(ci_rep, stderr_w, display, "stury: edit refused", msg)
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
			ok, emsg := write_value_as_format(&ev.h, v, sp, wopts, &buf, {}, int(o.budget.depth), alloc)
			if !ok {
				delete(buf)
				edit_fail_msg(ci_rep, stderr_w, display, "stury: edit", emsg)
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
	ci_rep: ^CI_Report = nil,
) -> (halted: bool, code: int) {
	jrun: jq.Run
	jq.run_init(&jrun, sh.main_prog, h, globs, hooks, steps = int(min(o.budget.steps, u64(max(int)))), keep_origins = true)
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
		if msg := stury.session_format_halt_text(h, hs, alloc, TOO_DEEP_TEXT); msg != "" {
			_, _ = io.write_string(stderr_w, msg)
			delete(msg, alloc)
		}
		return true, hs.code
	}
	if end != .Done {
		e := query.take_error(h)
		msg := jq.error_message(h, &e, alloc)
		query.destroy_error(h, &e)
		if ci_rep != nil {
			_ = ci_report_push(ci_rep, {
				code       = "edit.error",
				rule_name  = "Edit execution error",
				level      = .Error,
				file       = display,
				detail_key = msg,
				message    = msg,
				exit_code  = EXIT_RUNTIME,
			})
		} else {
			fmt.wprintf(stderr_w, "jq: error (at %s): %s\n", display, msg)
		}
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
	ci_rep: ^CI_Report = nil,
) -> (edited: []u8, halted: bool, code: int) {
	ev: Edit_Eval_Ctx
	if !edit_eval_ctx_init(&ev, o, sh, worker, disp, alloc) { return nil, false, EXIT_RUNTIME }
	defer edit_eval_ctx_destroy(&ev)

	out := make([dynamic]u8, 0, len(src), alloc)
	keep := false
	defer if !keep { delete(out) }

	if o.slurp {
		sv, sst := query.text_value(&ev.h, string(src))
		if sst != .Ok { return nil, false, EXIT_RUNTIME }
		defer query.release(&ev.h, sv)
		vals := make([dynamic]query.Value, alloc)
		defer {
			for v in vals { query.release(&ev.h, v) }
			delete(vals)
		}
		hlt, ec := edit_run_jq_on_value(o, sh, &ev.h, ev.globs, &worker.hooks, sv, disp, stderr_w, &vals, alloc, ci_rep)
		if hlt || ec != EXIT_OK { return nil, hlt, ec }
		if len(vals) != 1 {
			msg := fmt.aprintf("filter must emit 1 output, got %d", len(vals), allocator = alloc)
			edit_fail_msg(ci_rep, stderr_w, disp, "stury: edit", msg)
			delete(msg, alloc)
			return nil, false, EXIT_RUNTIME
		}
		v := vals[0]
		if query.type_of(v) != .String {
			msg := fmt.aprintf("-R edit expects string output, got %s", edit_val_type_name(query.type_of(v)), allocator = alloc)
			edit_fail_msg(ci_rep, stderr_w, disp, "stury: edit", msg)
			delete(msg, alloc)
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

		sv, sst := query.text_value(&ev.h, line_str)
		if sst != .Ok { return nil, false, EXIT_RUNTIME }
		vals := make([dynamic]query.Value, alloc)
		hlt, ec := edit_run_jq_on_value(o, sh, &ev.h, ev.globs, &worker.hooks, sv, disp, stderr_w, &vals, alloc, ci_rep)
		query.release(&ev.h, sv)
		if hlt || ec != EXIT_OK {
			for v in vals { query.release(&ev.h, v) }
			delete(vals)
			return nil, hlt, ec
		}
		for v in vals {
			vt := query.type_of(v)
			if vt != .String {
				for rem in vals { query.release(&ev.h, rem) }
				delete(vals)
				msg := fmt.aprintf("-R edit expects string output, got %s", edit_val_type_name(vt), allocator = alloc)
				edit_fail_msg(ci_rep, stderr_w, disp, "stury: edit", msg)
				delete(msg, alloc)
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
		for v in vals { query.release(&ev.h, v) }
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
	ci_rep: ^CI_Report = nil,
) -> (edited: []u8, halted: bool, code: int) {
	doc, berr := engine.build(src, sp, ro, alloc)
	if berr != nil {
		_ = report_tape_error(ci_rep, stderr_w, disp, berr, src, sp)
		return nil, false, EXIT_RUNTIME
	}
	ev: Edit_Eval_Ctx
	if !edit_eval_ctx_init(&ev, o, sh, worker, disp, alloc) {
		tape.destroy_document(&doc)
		return nil, false, EXIT_RUNTIME
	}
	defer edit_eval_ctx_destroy(&ev)
	h := &ev.h
	globs := ev.globs
	inp, ov, ost := query.overlay_from_doc(h, doc, doc_owned = true)
	if ost != .Ok {
		tape.destroy_document(&doc)
		return nil, false, EXIT_RUNTIME
	}
	defer query.release(h, inp)
	// Evaluate over the immutable base `.Node` view sharing `ov.base` so row reorders
	// (e.g. `sort_by(.b)`) never alias live overlay handles during `reconcile_overlay`,
	// while unchanged rows/cells keep provenance (`&d.doc == ov.base`) and fact writes still work.
	doc_inp, _ := query.overlay_base_root(inp)
	defer query.release(h, doc_inp)

	result_val := query.ABSENT
	defer if result_val.kind != .Absent { query.release(h, result_val) }

	if o.slurp {
		vals := make([dynamic]query.Value, alloc)
		defer {
			for v in vals { query.release(h, v) }
			delete(vals)
		}
		_ = query.retain(doc_inp)
		hlt, ec := edit_run_jq_on_value(o, sh, h, globs, &worker.hooks, doc_inp, disp, stderr_w, &vals, alloc, ci_rep)
		if hlt || ec != EXIT_OK { return nil, hlt, ec }
		if len(vals) != 1 {
			msg := fmt.aprintf("filter must emit 1 output, got %d", len(vals), allocator = alloc)
			edit_fail_msg(ci_rep, stderr_w, disp, "stury: edit", msg)
			delete(msg, alloc)
			return nil, false, EXIT_RUNTIME
		}
		v := vals[0]
		vt := query.type_of(v)
		if vt != .Array {
			msg := fmt.aprintf("under -s each output is an array of records, not %s", edit_val_type_name(vt), allocator = alloc)
			edit_fail_msg(ci_rep, stderr_w, disp, "stury: error", msg)
			delete(msg, alloc)
			return nil, false, EXIT_RUNTIME
		}
		any_out^, last_falsy^ = true, false
		result_val = query.retain(v)
	} else {
		in_rows := make([dynamic]query.Value, alloc)
		defer {
			for r in in_rows { query.release(h, r) }
			delete(in_rows)
		}
		if query.type_of(doc_inp) == .Array {
			if c, cs := query.cursor_open(h, doc_inp); cs == .Ok {
				for {
					ck, rv, more, ns := query.cursor_next(h, &c)
					if ns != .Ok || !more { break }
					query.release(h, ck)
					append(&in_rows, rv)
				}
				query.cursor_close(&c)
			}
		}

		out_rows, ast := query.make_array(h, len(in_rows))
		if ast != .Ok {
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			return nil, false, EXIT_RUNTIME
		}
		result_val = out_rows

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
			rv := query.retain(in_rows[rc.idx])
			rc.idx += 1
			vals := make([dynamic]query.Value, alloc)
			hlt, ec := edit_run_jq_on_value(o, sh, h, globs, &row_hooks, rv, disp, stderr_w, &vals, alloc, ci_rep)
			if hlt || ec != EXIT_OK {
				for v in vals { query.release(h, v) }
				delete(vals)
				return nil, hlt, ec
			}
			for v, vi in vals {
				vt := query.type_of(v)
				any_out^, last_falsy^ = true, (vt == .Null || vt == .False)
				if query.append_owned(h, &result_val, v) != .Ok {
					for rem in vals[vi + 1:] { query.release(h, rem) }
					delete(vals)
					fmt.wprintln(stderr_w, "stury: error: out of memory")
					return nil, false, EXIT_RUNTIME
				}
			}
			delete(vals)
		}
	}

	eopts := engine.Edit_Options{reflow = o.reflow, indent = 0 if o.compact else u8(max(o.indent, 0)), tab = o.tab && !o.compact}
	cres, cerr := engine.reconcile_edit(h, ov, result_val, sp, eopts, alloc)
	if cerr != nil {
		engine.destroy_commit_result(&cres)
		msg := edit_error_text(cerr, alloc)
		edit_fail_msg(ci_rep, stderr_w, disp, "stury: edit refused", msg)
		delete(msg, alloc)
		return nil, false, EXIT_RUNTIME
	}
	cloned, cl_err := slice.clone(cres.bytes, alloc)
	engine.destroy_commit_result(&cres)
	if cl_err != nil {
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
	ci_rep: ^CI_Report = nil,
) -> (edited: []u8, halted: bool, code: int) {
	ev: Edit_Eval_Ctx
	if !edit_eval_ctx_init(&ev, o, sh, worker, disp, alloc) { return nil, false, EXIT_RUNTIME }
	defer edit_eval_ctx_destroy(&ev)
	h := &ev.h

	arr, ast := query.make_array(h, 8)
	if ast != .Ok { return nil, false, EXIT_RUNTIME }
	defer query.release(h, arr)

	e, _ := engine.entry_of_spec(sp)
	eff_fr := promote_single_framing(e, fr)
	if eff_fr == .Lines || eff_fr == .Seq || eff_fr == .Concatenated {
		it, ok := rec_loop_open(src, sp, eff_fr, ro, false, disp, io.Writer{} if ci_rep != nil else stderr_w, alloc)
		if !ok {
			if ci_rep != nil { _ = ci_record_tape_error(ci_rep, disp, it.open_err, src, sp) }
			return nil, false, EXIT_RUNTIME
		}
		defer rec_loop_close(&it)
		for rec, rinfo, err in rec_loop_next(&it) {
			if err != nil { _ = report_tape_error(ci_rep, stderr_w, disp, err, src, sp); return nil, false, EXIT_RUNTIME }
			rec_copy := slice.clone(rec, alloc)
			dv, berr, bok := build_doc_val(h, rec_copy, sp, ro, alloc, owns_src = true)
			if berr != nil || !bok {
				delete(rec_copy, alloc)
				if berr != nil { _ = report_tape_error(ci_rep, stderr_w, disp, berr, rec, sp, false, src, rinfo.lo) }
				return nil, false, EXIT_RUNTIME
			}
			_ = query.append_owned(h, &arr, dv)
		}
		if it.tail_err != nil {
			if ci_rep != nil { _ = ci_record_tape_error(ci_rep, disp, it.tail_err, src, sp) }
			return nil, false, EXIT_RUNTIME
		}
	} else {
		dv, berr, bok := build_doc_val(h, src, sp, ro, alloc)
		if berr != nil || !bok {
			if berr != nil { _ = report_tape_error(ci_rep, stderr_w, disp, berr, src, sp) }
			return nil, false, EXIT_RUNTIME
		}
		_ = query.append_owned(h, &arr, dv)
	}

	vals := make([dynamic]query.Value, alloc)
	defer {
		for v in vals { query.release(h, v) }
		delete(vals)
	}
	hlt, ec := edit_run_jq_on_value(o, sh, h, ev.globs, &worker.hooks, arr, disp, stderr_w, &vals, alloc, ci_rep)
	if hlt || ec != EXIT_OK { return nil, hlt, ec }
	if len(vals) != 1 {
		msg := fmt.aprintf("filter must emit 1 output, got %d", len(vals), allocator = alloc)
		edit_fail_msg(ci_rep, stderr_w, disp, "stury: edit", msg)
		delete(msg, alloc)
		return nil, false, EXIT_RUNTIME
	}
	v := vals[0]
	vt := query.type_of(v)
	if vt != .Array {
		msg := fmt.aprintf("under -s each output is an array of records, not %s", edit_val_type_name(vt), allocator = alloc)
		edit_fail_msg(ci_rep, stderr_w, disp, "stury: error", msg)
		delete(msg, alloc)
		return nil, false, EXIT_RUNTIME
	}
	any_out^, last_falsy^ = true, false

	out := make([dynamic]u8, 0, len(src), alloc)
	keep := false
	defer if !keep { delete(out) }

	wopts := make_write_opts(o, sp, 0 if (o.compact || (!o.indent_set && (fr == .Lines || fr == .Seq))) else o.indent)
	wopts.framing = .None
	idx := 0
	if c, cs := query.cursor_open(h, v); cs == .Ok {
		defer query.cursor_close(&c)
		for {
			ck, elem, more, ns := query.cursor_next(h, &c)
			if ns != .Ok || !more { break }
			query.release(h, ck)
			if fr == .Seq { append(&out, 0x1e) }
			if e.family == .Yaml && idx > 0 { append(&out, "---\n") }
			buf := make([dynamic]u8, 0, 128, alloc)
			ok, emsg := write_value_as_format(h, elem, sp, wopts, &buf, {}, int(o.budget.depth), alloc)
			query.release(h, elem)
			if !ok {
				delete(buf)
				edit_fail_msg(ci_rep, stderr_w, disp, "stury: edit", emsg)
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
	changed: ^bool = nil,
	ci_rep: ^CI_Report = nil,
) -> (code: int, open_err, halted, io_fatal: bool) {
	if walk_report_unlisted(o, p, stderr_w) { return EXIT_OK, true, false, false }
	disp := "<stdin>" if p == "-" else p
	sp, fr := detect_file_spec(o, p)
	e, _ := engine.entry_of_spec(sp)
	v, rok := read_input_view_ci(ci_rep, p, stdin_override, stderr_w, alloc, allow_mmap = !o.in_place, max_memory = o.budget.memory, is_binary = entry_skips_magic_decomp(e))
	if !rok { return EXIT_RUNTIME if v.data_err else EXIT_OK, !v.data_err, false, false }
	defer if !skip_release { input_view_release(&v) }
	src := v.data
	ro := read_opts_of(o, sp, runner)
	edited: []u8
	defer if !skip_release { delete(edited, alloc) }

	need_single_doc := false
	if o.raw_input || e.tabular || o.slurp {
		ed: []u8
		hlt: bool
		ec: int
		if o.raw_input {
			ed, hlt, ec = edit_raw_file(o, sh, worker, src, disp, stderr_w, any_out, last_falsy, alloc, ci_rep)
		} else if e.tabular {
			ed, hlt, ec = edit_tabular_file(o, sh, worker, src, sp, ro, disp, stderr_w, any_out, last_falsy, alloc, ci_rep)
		} else {
			ed, hlt, ec = edit_slurp_records(o, sh, worker, src, sp, fr, ro, disp, stderr_w, any_out, last_falsy, alloc, ci_rep)
		}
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
		it, ok := rec_loop_open(src, sp, fr, ro, false, disp, io.Writer{} if ci_rep != nil else stderr_w, alloc)
		if !ok {
			if ci_rep != nil { _ = ci_record_tape_error(ci_rep, disp, it.open_err, src, sp) }
			return EXIT_RUNTIME, false, false, false
		}
		defer rec_loop_close(&it)
		for rec, rinfo, err in rec_loop_next(&it) {
			if err != nil { _ = report_tape_error(ci_rep, stderr_w, disp, err, src, sp); return EXIT_RUNTIME, false, false, false }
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
		if it.tail_err != nil {
			if ci_rep != nil { _ = ci_record_tape_error(ci_rep, disp, it.tail_err, src, sp) }
			return EXIT_RUNTIME, false, false, false
		}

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
			ci_rep:  ^CI_Report,
			alloc:   runtime.Allocator,
		}
		rc := Rec_Cursor{recs = rec_slices[:], spans = spans[:], idx = 0, sp = sp, ro = ro, disp = disp, src = src, stderr = stderr_w, ci_rep = ci_rep, alloc = alloc}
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
					if berr != nil { _ = report_tape_error(c.ci_rep, c.stderr, c.disp, berr, r, c.sp, false, c.src, s.lo) }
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
			parts, lf, hlt, ec := edit_run_doc(o, sh, worker, rec, sp, ro, false, disp, stderr_w, alloc, src, rlo, ci_rep)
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
	} else if !e.tabular && fr == .Single && .Multi_Doc_Edit in e.caps {
		// Support multi-doc YAML (`---`) and multi-item CBOR/Msgpack in `edit`.
		recs := make([dynamic]Edit_Span, alloc)
		defer delete(recs)
		it, ok := rec_loop_open(src, sp, .Concatenated, ro, false, disp, io.Writer{} if ci_rep != nil else stderr_w, alloc)
		if !ok {
			if ci_rep != nil { _ = ci_record_tape_error(ci_rep, disp, it.open_err, src, sp) }
			return EXIT_RUNTIME, false, false, false
		}
		for _, rinfo, err in rec_loop_next(&it) {
			if err != nil {
				rec_loop_close(&it)
				_ = report_tape_error(ci_rep, stderr_w, disp, err, src, sp)
				return EXIT_RUNTIME, false, false, false
			}
			append(&recs, Edit_Span{lo = rinfo.lo, end = rinfo.hi})
		}
		tail_err := it.tail_err
		rec_loop_close(&it)
		if tail_err != nil {
			if ci_rep != nil { _ = ci_record_tape_error(ci_rep, disp, tail_err, src, sp) }
			return EXIT_RUNTIME, false, false, false
		}
		if len(recs) <= 1 {
			need_single_doc = true
		} else {
			out := make([dynamic]u8, 0, len(src), alloc)
			keep := false
			defer if !keep { delete(out) }
			emitted_docs := 0
			for spn in recs {
				rec := src[spn.lo:spn.end]
				parts, lf, hlt, ec := edit_run_doc(o, sh, worker, rec, sp, ro, false, disp, stderr_w, alloc, src, spn.lo, ci_rep)
				defer delete(parts)
				if hlt { return ec, false, true, false }
				if ec != EXIT_OK { return EXIT_RUNTIME, false, false, false }
				for pb in parts {
					any_out^, last_falsy^ = true, lf
					trimmed_pb := bytes.trim_left_space(pb)
					if e.family == .Yaml && emitted_docs > 0 && !bytes.has_prefix(trimmed_pb, transmute([]u8)string("---")) && !(len(trimmed_pb) > 0 && trimmed_pb[0] == '%') {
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
		need_single_doc = true
	}
	if need_single_doc {
		parts, lf, hlt, ec := edit_run_doc(o, sh, worker, src, sp, ro, true, disp, stderr_w, alloc, ci_rep = ci_rep)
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
			if dr, derr := engine.diff_documents(&da.doc, &db.doc, {facts = true, max_depth = int(o.budget.depth)}, alloc); derr == nil {
				defer engine.destroy_diff_result(&dr)
				if !print_diff_changes(osink, &da.doc, &db.doc, dr.changes, false, disp if multi_files else "", alloc) {
					return EXIT_USAGE, false, false, true
				}
			}
		}
	}
	out_code := commit_file_output(o, p, disp, src, edited, "would change", osink, stderr_w, alloc, changed, ci_rep, "edit.changed", "File would change under edit", e.binary)
	return out_code, false, false, out_code == EXIT_USAGE && osink.failed
}

@(private = "file")
serialize_patched_value :: proc(
	o: ^Options,
	h: ^query.Heap,
	val: query.Value,
	to_sp: engine.Spec,
	disp: string,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	ci_rep: ^CI_Report = nil,
) -> (out: []u8, ok: bool) {
	if o.to_render != .None {
		buf: bytes.Buffer
		bytes.buffer_init_allocator(&buf, 0, 256, alloc)
		defer bytes.buffer_destroy(&buf)
		rtw: Render_Table_Writer
		if !render_table_writer_start(&rtw, o.to_render, o, bytes.buffer_to_stream(&buf), alloc) {
			edit_fail_msg(ci_rep, stderr_w, disp, "stury: edit", "cannot render output")
			return nil, false
		}
		if !render_table_writer_value(&rtw, h, val) {
			render_table_writer_drop(&rtw)
			edit_fail_msg(ci_rep, stderr_w, disp, "stury: edit", "cannot render patched value")
			return nil, false
		}
		if rerr := render_table_writer_end(&rtw); rerr != nil {
			msg := write_error_string(rerr, alloc)
			edit_fail_msg(ci_rep, stderr_w, disp, "stury: edit", msg)
			delete(msg, alloc)
			return nil, false
		}
		cloned, cerr := slice.clone(bytes.buffer_to_bytes(&buf), alloc)
		if cerr != nil {
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			return nil, false
		}
		return cloned, true
	}

	to_e, _ := engine.entry_of_spec(to_sp)
	wopts := make_write_opts(o, to_sp, 0 if o.compact else o.indent)
	if to_e.tabular {
		buf: bytes.Buffer
		bytes.buffer_init_allocator(&buf, 0, 256, alloc)
		defer bytes.buffer_destroy(&buf)
		tw: engine.Dsv_Writer
		if serr := engine.dsv_writer_start(&tw, to_sp, wopts, bytes.buffer_to_stream(&buf), alloc); serr != nil {
			msg := write_error_string(serr, alloc)
			edit_fail_msg(ci_rep, stderr_w, disp, "stury: edit", msg)
			delete(msg, alloc)
			return nil, false
		}
		if query.type_of(val) == .Array {
			if c, cs := query.cursor_open(h, val); cs == .Ok {
				defer query.cursor_close(&c)
				for {
					ck, rv, more, ns := query.cursor_next(h, &c)
					if ns != .Ok || !more { break }
					query.release(h, ck)
					wok, werr := write_table_row(h, rv, &tw)
					query.release(h, rv)
					if !wok {
						engine.dsv_writer_drop(&tw)
						msg := write_error_string(werr if werr != nil else engine.Write_Refused{why = .No_Spelling}, alloc)
						edit_fail_msg(ci_rep, stderr_w, disp, "stury: edit", msg)
						delete(msg, alloc)
						return nil, false
					}
				}
			}
		} else if wok, werr := write_table_row(h, val, &tw); !wok {
			engine.dsv_writer_drop(&tw)
			msg := write_error_string(werr if werr != nil else engine.Write_Refused{why = .No_Spelling}, alloc)
			edit_fail_msg(ci_rep, stderr_w, disp, "stury: edit", msg)
			delete(msg, alloc)
			return nil, false
		}
		if _, eerr := engine.dsv_writer_end(&tw); eerr != nil {
			msg := write_error_string(eerr, alloc)
			edit_fail_msg(ci_rep, stderr_w, disp, "stury: edit", msg)
			delete(msg, alloc)
			return nil, false
		}
		cloned, cerr := slice.clone(bytes.buffer_to_bytes(&buf), alloc)
		if cerr != nil {
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			return nil, false
		}
		return cloned, true
	}

	buf, berr := make([dynamic]u8, 0, 256, alloc)
	if berr != nil {
		fmt.wprintln(stderr_w, "stury: error: out of memory")
		return nil, false
	}
	wok, emsg := write_value_as_format(h, val, to_sp, wopts, &buf, {}, int(o.budget.depth), alloc)
	if !wok {
		delete(buf)
		edit_fail_msg(ci_rep, stderr_w, disp, "stury: edit", emsg)
		delete(emsg, alloc)
		return nil, false
	}
	if !to_e.binary && (len(buf) == 0 || buf[len(buf) - 1] != '\n') {
		append(&buf, '\n')
	}
	return buf[:], true
}

@(private = "file")
run_edit_patch :: proc(
	o: ^Options,
	stdin_override: Maybe([]u8),
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	runner: ^tape.Runner,
	alloc: runtime.Allocator,
	fast_exit: bool,
) -> int {
	patch_path := o.patch_file if o.patch_file != "" else o.merge_patch_file
	is_merge := o.merge_patch_file != ""
	fb := [1]string{"-"}
	paths := o.files[:] if (len(o.files) > 0 || o.walked) else fb[:]
	if patch_path == "-" {
		for p in paths {
			if p == "-" {
				fmt.wprintln(stderr_w, "stury: edit cannot read stdin (-) for both patch and input")
				return EXIT_USAGE
			}
		}
	}

	patch_sp := engine.spec_of_id(.Json)
	if dsp, _, pok := detect_path_format(patch_path); pok { patch_sp = dsp }
	pe, _ := engine.entry_of_spec(patch_sp)
	pv, pv_ok := read_input_view(patch_path, stdin_override if patch_path == "-" else nil, stderr_w, alloc, max_memory = o.budget.memory, is_binary = entry_skips_magic_decomp(pe))
	if !pv_ok { return EXIT_RUNTIME if pv.data_err else EXIT_USAGE }
	defer if !fast_exit { input_view_release(&pv) }

	patch_disp := "<stdin>" if patch_path == "-" else patch_path
	patch_doc, pberr := engine.build(pv.data, patch_sp, {budget = o.budget, dups = o.dups}, alloc)
	if pberr != nil {
		_ = print_tape_error(stderr_w, patch_disp, pberr, pv.data, patch_sp)
		return EXIT_RUNTIME
	}
	defer if !fast_exit { tape.destroy_document(&patch_doc) }

	has_open_err, any_out, last_falsy := false, false, false
	worst := EXIT_OK
	changed_count := 0
	multi_files := len(paths) > 1
	bguard: Locked_Allocator
	balloc := locked_allocator_of(&bguard, alloc, o.budget.memory) if o.budget.memory > 0 else alloc
	defer if o.budget.memory > 0 && !fast_exit { locked_allocator_destroy(&bguard) }

	report_base_dir, bd_ok := resolve_report_base_dir(o, "", stderr_w, alloc)
	if !bd_ok { return EXIT_USAGE }
	defer if report_base_dir != "" && !fast_exit { delete(report_base_dir, alloc) }

	use_ci := o.check && is_ci_report(o.report)
	ci_rep: CI_Report
	if use_ci { ci_report_init(&ci_rep, balloc, "stury edit --check", report_base_dir) }
	defer if use_ci && !fast_exit { ci_report_destroy(&ci_rep) }
	ci_ptr := &ci_rep if use_ci else nil
	has_rules := o.project_config != nil && o.project_config.loaded && len(o.project_config.rules) > 0

	for p, pidx in paths {
		if ci_ptr != nil && ci_ptr.oom { break }
		if walk_report_unlisted(o, p, stderr_w) {
			has_open_err = true
			continue
		}
		fp: File_Policy
		file_o := o^
		if has_rules {
			fp = resolve_file_policy(o, p, alloc)
			file_o = options_with_policy(o, &fp)
		}
		defer file_policy_destroy(&fp)
		file_eopts := engine.Edit_Options{reflow = file_o.reflow, indent = 0 if file_o.compact else u8(max(file_o.indent, 0)), tab = file_o.tab && !file_o.compact}
		file_yopts := tape.Yaml_Options{dialect = file_o.yaml_schema} if file_o.yaml_schema_set else {}
		disp := "<stdin>" if p == "-" else p
		sp, fr := detect_file_spec(&file_o, p, alloc)
		e, _ := engine.entry_of_spec(sp)
		ro := read_opts_of(&file_o, sp, runner)
		skip_rel := fast_exit && pidx == len(paths) - 1

		v, rok := read_input_view_ci(ci_ptr, p, stdin_override, stderr_w, alloc, allow_mmap = !o.in_place, max_memory = o.budget.memory, is_binary = entry_skips_magic_decomp(e))
		if !rok {
			if v.data_err {
				if ci_ptr != nil { _ = ci_report_add_target(ci_ptr, p, "<stdin>") }
				worst = max(worst, EXIT_RUNTIME)
			} else {
				has_open_err = true
			}
			continue
		}
		if ci_ptr != nil { _ = ci_report_add_target(ci_ptr, p, "<stdin>") }
		defer if !skip_rel { input_view_release(&v) }
		src := v.data

		doc, berr := engine.build(src, sp, ro, alloc)
		if berr != nil {
			_ = report_tape_error(ci_ptr, stderr_w, disp, berr, src, sp)
			worst = max(worst, EXIT_RUNTIME)
			continue
		}

		h: query.Heap
		query.heap_init(&h, alloc, memory_limit = o.budget.memory, depth = int(o.budget.depth))
		defer query.heap_destroy(&h)

		patch_val, pv_st := query.document_value(&h, patch_doc, owned = false)
		if pv_st != .Ok {
			tape.destroy_document(&doc)
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			return EXIT_RUNTIME
		}
		defer query.release(&h, patch_val)

		same_fmt := !o.has_to || (o.to_render == .None && o.to_spec == sp)
		edited: []u8
		defer if !skip_rel { delete(edited, alloc) }

		if same_fmt {
			inp, ov, ost := query.overlay_from_doc(&h, doc, doc_owned = true)
			if ost != .Ok {
				tape.destroy_document(&doc)
				fmt.wprintln(stderr_w, "stury: error: out of memory")
				return EXIT_RUNTIME
			}
			defer query.release(&h, inp)
			doc_inp, _ := query.overlay_base_root(inp)
			defer query.release(&h, doc_inp)

			patched: query.Value
			pst: query.Status
			if is_merge {
				patched, pst = query.apply_merge_patch(&h, doc_inp, patch_val)
			} else {
				patched, pst = query.apply_patch(&h, doc_inp, patch_val)
			}
			if pst != .Ok {
				err := query.take_error(&h)
				msg := err.detail if err.detail != "" else "patch failed"
				edit_fail_msg(ci_ptr, stderr_w, disp, "stury: edit", msg)
				query.destroy_error(&h, &err)
				worst = max(worst, EXIT_RUNTIME)
				continue
			}
			defer query.release(&h, patched)
			pt := query.type_of(patched)
			any_out, last_falsy = true, (pt == .Null || pt == .False)

			cres, cerr := engine.reconcile_edit(&h, ov, patched, sp, file_eopts, alloc, file_yopts)
			if cerr != nil {
				engine.destroy_commit_result(&cres)
				msg := edit_error_text(cerr, alloc)
				edit_fail_msg(ci_ptr, stderr_w, disp, "stury: edit refused", msg)
				delete(msg, alloc)
				worst = max(worst, EXIT_RUNTIME)
				continue
			}
			cloned, cl_err := slice.clone(cres.bytes, alloc)
			engine.destroy_commit_result(&cres)
			if cl_err != nil {
				fmt.wprintln(stderr_w, "stury: error: out of memory")
				return EXIT_RUNTIME
			}
			edited = cloned
		} else {
			inp, ist := query.document_value(&h, doc, owned = true)
			if ist != .Ok {
				tape.destroy_document(&doc)
				fmt.wprintln(stderr_w, "stury: error: out of memory")
				return EXIT_RUNTIME
			}
			defer query.release(&h, inp)

			patched: query.Value
			pst: query.Status
			if is_merge {
				patched, pst = query.apply_merge_patch(&h, inp, patch_val)
			} else {
				patched, pst = query.apply_patch(&h, inp, patch_val)
			}
			if pst != .Ok {
				err := query.take_error(&h)
				msg := err.detail if err.detail != "" else "patch failed"
				edit_fail_msg(ci_ptr, stderr_w, disp, "stury: edit", msg)
				query.destroy_error(&h, &err)
				worst = max(worst, EXIT_RUNTIME)
				continue
			}
			defer query.release(&h, patched)
			pt := query.type_of(patched)
			any_out, last_falsy = true, (pt == .Null || pt == .False)

			ser, sok := serialize_patched_value(&file_o, &h, patched, file_o.to_spec, disp, stderr_w, alloc, ci_ptr)
			if !sok {
				worst = max(worst, EXIT_RUNTIME)
				continue
			}
			edited = ser
		}

		if file_o.diff_preview && file_o.to_render == .None {
			out_sp := sp if same_fmt else file_o.to_spec
			out_fr := fr if same_fmt else file_o.to_framing
			da, ok_da := build_diff_document(&file_o, src, disp, sp, fr, ro, stderr_w, alloc)
			defer if ok_da { diff_doc_destroy(&da) }
			db, ok_db := build_diff_document(&file_o, edited, disp, out_sp, out_fr, read_opts_of(&file_o, out_sp, runner), stderr_w, alloc)
			defer if ok_db { diff_doc_destroy(&db) }
			if ok_da && ok_db {
				if dr, derr := engine.diff_documents(&da.doc, &db.doc, {facts = same_fmt, max_depth = int(o.budget.depth)}, alloc); derr == nil {
					defer engine.destroy_diff_result(&dr)
					if !print_diff_changes(osink, &da.doc, &db.doc, dr.changes, false, disp if multi_files else "", alloc) {
						return report_stdout_error(stderr_w, osink.io_err)
					}
				}
			}
		}

		file_changed := false
		out_code := commit_file_output(o, p, disp, src, edited, "would change", osink, stderr_w, alloc, &file_changed, ci_ptr, "edit.changed", "File would change under edit", e.binary)
		if file_changed { changed_count += 1 }
		if out_code == EXIT_USAGE && osink.failed {
			return report_stdout_error(stderr_w, osink.io_err)
		}
		worst = max(worst, out_code)
	}

	if use_ci && !has_open_err {
		if ecode, eok := ci_report_finish_emit(&ci_rep, o.report, osink, stderr_w, alloc); !eok { return ecode }
	}
	if !out_stream_flush(osink) { return report_stdout_error(stderr_w, osink.io_err) }
	if !use_ci && (o.check || o.in_place) && len(paths) > 1 && stderr_w.procedure != nil {
		fmt.wprintf(stderr_w, "stury: %d of %d files %s\n", changed_count, len(paths), "would change" if o.check else "changed")
	}
	if has_open_err { return EXIT_USAGE }
	if worst == EXIT_OK && o.exit_status {
		if !any_out { return EXIT_NO_OUTPUT }
		if last_falsy { return EXIT_FALSY }
	}
	return worst
}

run_edit :: proc(o: ^Options, stdin_override: Maybe([]u8), stdout_w, stderr_w: io.Writer, runner: ^tape.Runner, alloc: runtime.Allocator, rctx: ^Run_Ctx = nil) -> int {
	has_patch := o.patch_file != "" || o.merge_patch_file != ""
	if !preflight_in_place(o, has_patch, stderr_w, alloc) { return EXIT_USAGE }
	fast_exit := rctx_fast_exit(rctx)
	if has_patch {
		osink: Out_Stream
		out_stream_init(&osink, stdout_w, o.unbuffered, false, rctx_wrote_ptr(rctx))
		return run_edit_patch(o, stdin_override, &osink, stderr_w, runner, alloc, fast_exit)
	}
	if o.filter == nil && !o.from_file {
		fmt.wprintln(stderr_w, "stury: edit requires a jq filter")
		return EXIT_USAGE
	}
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

	bguard: Locked_Allocator
	balloc := locked_allocator_of(&bguard, alloc, o.budget.memory) if o.budget.memory > 0 else alloc
	defer if o.budget.memory > 0 && !fast_exit { locked_allocator_destroy(&bguard) }

	report_base_dir, bd_ok := resolve_report_base_dir(o, "", stderr_w, alloc)
	if !bd_ok { return EXIT_USAGE }
	defer if report_base_dir != "" && !fast_exit { delete(report_base_dir, alloc) }

	use_ci := o.check && is_ci_report(o.report)
	ci_rep: CI_Report
	if use_ci { ci_report_init(&ci_rep, balloc, "stury edit --check", report_base_dir) }
	defer if use_ci && !fast_exit { ci_report_destroy(&ci_rep) }
	ci_ptr := &ci_rep if use_ci else nil

	fb := [1]string{"-"}
	paths := o.files[:] if (len(o.files) > 0 || o.walked) else fb[:]
	has_open_err, any_out, last_falsy := false, false, false
	worst := EXIT_OK
	changed_count := 0
	has_rules := o.project_config != nil && o.project_config.loaded && len(o.project_config.rules) > 0

	for p, pidx in paths {
		if ci_ptr != nil && ci_ptr.oom { break }
		fp: File_Policy
		file_o := o^
		if has_rules {
			fp = resolve_file_policy(o, p, alloc)
			file_o = options_with_policy(o, &fp)
		}
		defer file_policy_destroy(&fp)
		file_changed := false
		code, oerr, hlt, io_fatal := edit_one_file(&file_o, sh, worker, p, len(paths) > 1, stdin_override, &osink, stderr_w, runner, &any_out, &last_falsy, alloc, fast_exit && pidx == len(paths) - 1, &file_changed, ci_ptr)
		if hlt { return code }
		if io_fatal { return report_stdout_error(stderr_w, osink.io_err) }
		if file_changed { changed_count += 1 }
		if oerr { has_open_err = true; continue }
		if ci_ptr != nil {
			_ = ci_report_add_target(ci_ptr, p, "<stdin>")
			if ci_ptr.oom { break }
		}
		worst = max(worst, code)
	}
	if use_ci && !has_open_err {
		if ecode, eok := ci_report_finish_emit(&ci_rep, o.report, &osink, stderr_w, alloc); !eok { return ecode }
	}
	if !out_stream_flush(&osink) { return report_stdout_error(stderr_w, osink.io_err) }
	if !use_ci && (o.check || o.in_place) && len(paths) > 1 && stderr_w.procedure != nil {
		fmt.wprintf(stderr_w, "stury: %d of %d files %s\n", changed_count, len(paths), "would change" if o.check else "changed")
	}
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
		if e.group == .Alias_Unshare { return fmt.aprintf("%s (re-run with --reflow; unshares this path only)", e.detail, allocator = alloc) }
		return strings.clone(e.detail if e.detail != "" else "edit refused", alloc)
	case tape.Fault, tape.Exceeded, tape.Bad_Option:
		return strings.clone("invalid edit target or syntax", alloc)
	case runtime.Allocator_Error:
		return strings.clone("out of memory", alloc)
	}
	return strings.clone("edit failed", alloc)
}
