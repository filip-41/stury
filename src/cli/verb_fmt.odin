package cli

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:io"
import "core:slice"
import "core:strings"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/schema/schema"

// Formatting and format conversion (`stury fmt`).

FMT_AMPLIFY_FACTOR :: u64(100)
FMT_AMPLIFY_FLOOR  :: u64(64 * 1024 * 1024)

@(private = "file")
fmt_output_cap :: proc "contextless" (o: ^Options, src_len: u64) -> (cap: u64, from_max_mem: bool) {
	amp := src_len * FMT_AMPLIFY_FACTOR if src_len <= max(u64) / FMT_AMPLIFY_FACTOR else max(u64)
	floor_cap := max(amp, FMT_AMPLIFY_FLOOR)
	if o.budget.memory > 0 && o.budget.memory < floor_cap {
		return o.budget.memory, true
	}
	return floor_cap, false
}

@(private = "file")
fmt_write_fail :: proc(cap_w: ^Fmt_Cap_Writer, stream_direct: bool, osink: ^Out_Stream, ci_rep: ^CI_Report, stderr_w: io.Writer, disp: string, cap_from_mem: bool) -> (code: int, changed: bool, io_err: bool) {
	if cap_w.exceeded {
		if stream_direct { _ = out_stream_flush(osink) }
		report_fmt_cap_exceeded(ci_rep, stderr_w, disp, cap_from_mem)
		return EXIT_RUNTIME, false, false
	}
	if stream_direct { return EXIT_USAGE, false, true }
	fmt.wprintln(stderr_w, "stury: error: out of memory")
	return EXIT_RUNTIME, false, false
}

@(private = "file")
Fmt_Cap_Writer :: struct {
	dst:      io.Writer,
	written:  u64,
	limit:    u64,
	exceeded: bool,
}

@(private = "file")
fmt_cap_writer :: proc(cw: ^Fmt_Cap_Writer) -> io.Writer {
	stream_proc :: proc(data: rawptr, mode: io.Stream_Mode, p: []u8, _: i64, _: io.Seek_From) -> (i64, io.Error) {
		c := (^Fmt_Cap_Writer)(data)
		#partial switch mode {
		case .Query:
			return io.query_utility({.Write})
		case .Write:
			if c.exceeded || u64(len(p)) > c.limit - c.written {
				c.exceeded = true
				return 0, .Short_Write
			}
			for left := p; len(left) > 0; {
				wrote, err := io.write(c.dst, left)
				if err != .None { return 0, err }
				if wrote <= 0 { return 0, .Short_Write }
				c.written += u64(wrote)
				left = left[wrote:]
			}
			return i64(len(p)), .None
		}
		return 0, .Empty
	}
	return {procedure = stream_proc, data = cw}
}

@(private = "file")
report_fmt_cap_exceeded :: proc(ci_rep: ^CI_Report, stderr_w: io.Writer, disp: string, from_max_mem: bool) {
	msg := "formatted output exceeds memory limit (--max-memory)" if from_max_mem else "formatted output exceeds amplification limit"
	if ci_rep != nil {
		_ = ci_report_push(ci_rep, {
			code       = "fmt.budget_exceeded",
			rule_name  = "Formatted output exceeded limit",
			level      = .Error,
			file       = disp,
			detail_key = "output_limit",
			message    = msg,
			exit_code  = EXIT_RUNTIME,
		})
	} else if stderr_w.procedure != nil {
		fmt.wprintf(stderr_w, "stury: budget exceeded (%s): %s\n", disp, msg)
	}
}

@(private)
maybe_write_dropped_facts :: proc(o: ^Options, ci_rep: ^CI_Report, stderr_w: io.Writer, disp: string, dropped: tape.Facts) {
	if ci_rep != nil || dropped == {} { return }
	eff := dropped - {.Attribute} if o.with_attrs else dropped
	if eff == {} { return }
	if o.diff_facts {
		write_dropped_facts_note(stderr_w, disp, eff)
	} else if !o.raw && !o.join && !o.raw0 && .Attribute in eff {
		write_dropped_facts_note(stderr_w, disp, {.Attribute})
	}
}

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
	need_with_attrs := o.with_attrs && e.format != nil && .Attribute in e.format.facts
	zw := Zero_Indent_Writer{dst = dst_w}
	eff_w, eff_wopts := dst_w, wopts
	if o.to_render == .None && !o.compact && o.indent_set && o.indent == 0 && !o.tab && to_e.id == .Json {
		eff_w = zero_indent_writer(&zw)
		eff_wopts.indent = 1
	}
	need_yaml_materialize := o.to_render == .None && e.tabular && to_e.family == .Yaml
	need_tabular_records := o.to_render == .None && (e.tabular || .Columnar_Buffered_Write in e.caps) && to_e.family == .Json && (o.to_framing == .Lines || o.to_framing == .Seq)
	need_dsv_grow := o.to_render == .None && to_e.tabular && eff_wopts.grow_header
	if need_tabular_records && e.tabular && to_e.id == .Json && o.to_framing == .Lines && !o.sort_keys && !o.ascii {
		if handled, ferr := engine.format_dsv_ndjson_to(eff_w, src, sp, ro, alloc); handled {
			return {}, ferr
		}
	}
	if o.to_render != .None || need_xml_schema || need_with_attrs || need_yaml_materialize || need_tabular_records || need_dsv_grow {
		doc, berr := engine.build(src, sp, ro, alloc)
		if berr != nil { return {}, berr }
		defer tape.destroy_document(&doc)
		if need_xml_schema {
			if nerr := engine.apply_xml_arrays(&doc, .Schema, sc.description, alloc); nerr != nil {
				return {}, nerr
			}
		}
		if need_with_attrs {
			if aerr := engine.materialize_attrs(&doc, alloc); aerr != nil {
				return {}, aerr
			}
		}
		if o.to_render != .None {
			if werr := write_doc_render_to(dst_w, &doc, o.to_render, {sort_keys = o.sort_keys, compact = o.compact, no_header = o.dsv_out.no_header}, alloc); werr != nil {
				return {}, werr
			}
			return doc_fact_kinds(&doc), nil
		}
		if need_dsv_grow {
			one_doc := [1]tape.Document{doc}
			wtxt, wdr, werr := fmt_docs_to_tabular(one_doc[:], .Single, o, to_sp, eff_wopts, alloc)
			if werr != nil { return wdr, werr }
			defer delete(wtxt, alloc)
			if !write_all_to(eff_w, wtxt) { return wdr, engine.Write_Error(io.Error.Short_Write) }
			return wdr, nil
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
				row_wopts := eff_wopts
				row_wopts.indent = 0
				row_wopts.tab = false
				row_wopts.framing = .Seq if o.to_framing == .Seq else .Lines
				wdr, werr := engine.write_json_array_records_to(eff_w, &doc, to_sp, row_wopts, alloc)
				if werr != nil { return wdr, werr }
				return wdr, nil
			}
			wdr, werr := engine.write_to(eff_w, &doc, to_sp, eff_wopts, alloc, ro.runner)
			if werr != nil { return wdr, werr }
			return wdr, nil
		}
		wdr, werr := engine.write_to(eff_w, &doc, to_sp, eff_wopts, alloc, ro.runner)
		if werr != nil { return wdr, werr }
		return wdr, nil
	}
	return engine.format_to(eff_w, src, sp, to_sp, ro, eff_wopts, alloc)
}

@(private)
doc_fact_kinds :: proc(doc: ^tape.Document) -> (kinds: tape.Facts) {
	for f in doc.facts {
		kinds += {f.kind}
	}
	return kinds
}

@(private)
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
) -> ([]u8, tape.Facts, engine.Write_Error) {
	buf: bytes.Buffer
	bytes.buffer_init_allocator(&buf, 0, 256, alloc)
	defer bytes.buffer_destroy(&buf)
	tw_opts := wopts
	tw_opts.framing = .Lines
	tw: engine.Dsv_Writer
	if serr := engine.dsv_writer_start(&tw, to_sp, tw_opts, bytes.buffer_to_stream(&buf), alloc); serr != nil {
		return nil, {}, serr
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
			it, _, cerr := tape.children(r, tape.ROOT, alloc)
			if cerr != nil {
				engine.dsv_writer_drop(&tw)
				return nil, {}, cerr
			}
			defer tape.destroy_children(&it)
			for {
				_, elem, p := tape.next_child(r, &it, .All)
				if p != .Found { break }
				if terr := engine.tokens_of(&d, elem, &tw, engine.dsv_writer_token, alloc); terr != nil {
					engine.dsv_writer_drop(&tw)
					return nil, {}, terr
				}
			}
		} else {
			if terr := engine.tokens_of(&d, tape.ROOT, &tw, engine.dsv_writer_token, alloc); terr != nil {
				engine.dsv_writer_drop(&tw)
				return nil, {}, terr
			}
		}
	}
	if _, eerr := engine.dsv_writer_end(&tw); eerr != nil {
		return nil, {}, eerr
	}
	dr: tape.Facts
	for &d in docs { dr += doc_fact_kinds(&d) }
	if o.dsv_out.comment != 0 { dr -= {.Comment} }
	cloned, cerr := slice.clone(bytes.buffer_to_bytes(&buf), alloc)
	if cerr != nil { return nil, dr, runtime.Allocator_Error.Out_Of_Memory }
	return cloned, dr, nil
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
	in_comp := engine.Compression_Kind.None,
	in_enc := engine.Encoding.Auto,
	in_had_bom := false,
) -> (code: int, open_err: bool, io_fatal: bool) {
	if o.diff_preview && !write_unified_diff(osink, disp, orig, formatted, diff_binary, diff_alloc, o.budget.memory) {
		if osink.failed { return EXIT_USAGE, false, true }
		fmt.wprintln(stderr_w, "stury: error: out of memory")
		return EXIT_RUNTIME, false, false
	}
	ccode := commit_file_output(o, p, disp, orig, formatted, "is not formatted", osink, stderr_w, alloc, changed, ci_rep, "fmt.unformatted", "File is not formatted", is_binary, in_comp = in_comp, in_enc = in_enc, in_had_bom = in_had_bom)
	return ccode, false, ccode == EXIT_USAGE && osink.failed
}

@(private = "file")
fmt_emit_record :: proc(
	dst_w: io.Writer,
	cap_w: ^Fmt_Cap_Writer,
	stream_direct: bool,
	fb_buf: ^bytes.Buffer,
	o: ^Options,
	sc: ^schema.Compiled,
	disp: string,
	rec: []u8,
	place_src: []u8,
	place_off: u64,
	sp, to_sp: engine.Spec,
	to_e: engine.Format_Entry,
	eff_fr: engine.Framing,
	ro: tape.Options,
	wopts: engine.Write_Options,
	to_one_doc: bool,
	docs_written: ^int,
	rec_emitted: ^int,
	dropped: ^tape.Facts,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	ci_rep: ^CI_Report,
	cap_from_mem, no_snip: bool,
	alloc: runtime.Allocator,
	line_offset: i64 = 0,
	col_offset: i64 = 0,
) -> (code: int, ok: bool, io_fatal: bool) {
	if to_one_doc && docs_written^ >= 1 {
		_ = out_stream_flush(osink)
		fmt.wprintf(stderr_w, "stury: error: --to %s writes one document: the input gave a second text; --in-place writes each file as its own\n", o.to_name)
		return EXIT_RUNTIME, false, false
	}
	prefix: []u8
	if (o.to_framing == .Seq || (!o.has_to && eff_fr == .Seq)) && wopts.framing != .Seq {
		rs := [1]u8{0x1e}
		if !write_all_to(dst_w, rs[:]) {
			fc, _, fio := fmt_write_fail(cap_w, stream_direct, osink, ci_rep, stderr_w, disp, cap_from_mem)
			return fc, false, fio
		}
	} else if to_e.family == .Yaml && rec_emitted^ > 0 && !yaml_has_doc_start(rec) {
		prefix = transmute([]u8)string("---\n")
	}
	if len(prefix) > 0 && !write_all_to(dst_w, prefix) {
		fc, _, fio := fmt_write_fail(cap_w, stream_direct, osink, ci_rep, stderr_w, disp, cap_from_mem)
		return fc, false, fio
	}
	before_bytes := osink.total_written if stream_direct else u64(bytes.buffer_length(fb_buf))
	dr, ferr := format_single_doc_to(dst_w, o, sc, rec, sp, to_sp, ro, wopts, alloc)
	if ferr != nil {
		if cap_w.exceeded {
			fc, _, fio := fmt_write_fail(cap_w, stream_direct, osink, ci_rep, stderr_w, disp, cap_from_mem)
			return fc, false, fio
		}
		if stream_direct { _ = out_stream_flush(osink) }
		fcode := report_format_error(ferr, disp, rec, sp, osink, stderr_w, alloc, place_src, place_off, to_sp = to_sp, ro = ro, ci_rep = ci_rep, no_snippet = no_snip, line_offset = line_offset, col_offset = col_offset)
		return fcode if stream_direct else EXIT_RUNTIME, false, stream_direct && fcode == EXIT_USAGE
	}
	dropped^ += dr
	after_bytes := osink.total_written if stream_direct else u64(bytes.buffer_length(fb_buf))
	last_b := osink.last_byte if stream_direct else (bytes.buffer_to_bytes(fb_buf)[bytes.buffer_length(fb_buf) - 1] if bytes.buffer_length(fb_buf) > 0 else 0)
	if !to_e.binary && (after_bytes == before_bytes || last_b != '\n') {
		nl := [1]u8{'\n'}
		if !write_all_to(dst_w, nl[:]) {
			fc, _, fio := fmt_write_fail(cap_w, stream_direct, osink, ci_rep, stderr_w, disp, cap_from_mem)
			return fc, false, fio
		}
	}
	if stream_direct && osink.unbuffered && !out_stream_flush(osink) { return EXIT_USAGE, false, true }
	rec_emitted^ += 1
	docs_written^ += 1
	return EXIT_OK, true, false
}

@(private = "file")
fmt_stream_stdin :: proc(
	o: ^Options,
	sc: ^schema.Compiled,
	sp, to_sp: engine.Spec,
	to_e: engine.Format_Entry,
	fr: engine.Framing,
	is_pipe: bool,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	runner: ^tape.Runner,
	to_one_doc: bool,
	docs_written: ^int,
	alloc: runtime.Allocator,
	ci_rep: ^CI_Report,
	validate_schema: bool,
) -> (code: int, open_err: bool, io_fatal: bool) {
	disp := "<stdin>"
	bs, bok, data_err := open_stdin_byte_stream_ci(ci_rep, nil, o, sp, is_pipe, osink, stderr_w, alloc)
	if !bok {
		return EXIT_RUNTIME if data_err else EXIT_OK, !data_err, false
	}
	defer byte_stream_close(&bs)

	ro := read_opts_of(o, sp, runner, xml_transcoded = bs.transcoded)
	want_compact_default := !o.indent_set && (o.to_framing == .Lines || (!o.has_to && fr == .Lines))
	wopts := make_write_opts(o, to_sp, 0 if want_compact_default else o.indent)
	no_snip := len(o.redact_paths) > 0
	eff_fr := engine.Framing.Concatenated if fr == .Single else fr
	is_json_pipe := fr == .Single
	delim := u8(0x1e) if fr == .Seq else '\n'
	rec_err_w := io.Writer{} if ci_rep != nil else stderr_w

	out_cap, cap_from_mem := fmt_output_cap(o, 0)
	if is_json_pipe && !file_spec_is_explicit(o, "-", alloc) {
		_, _, was_probed, perr := byte_stream_probe_format(&bs, alloc)
		if perr != nil {
			_ = out_stream_flush(osink)
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: error: reading stdin: %s\n", format_os_error(perr))
			}
			return EXIT_USAGE, false, false
		}
		if was_probed {
			drained, dok, ddata := byte_stream_take_drained(&bs, disp, o.budget.memory, stderr_w, alloc)
			if !dok {
				return EXIT_RUNTIME if ddata else EXIT_USAGE, false, false
			}
			defer delete(drained, alloc)
			return fmt_one_file(o, sc, "-", drained, osink, stderr_w, runner, to_one_doc, docs_written, alloc, false, nil, ci_rep, {}, validate_schema)
		}
	}
	cap_w := Fmt_Cap_Writer{dst = out_stream_writer(osink), limit = out_cap}
	dst_w := fmt_cap_writer(&cap_w)
	dropped: tape.Facts
	rec_emitted := 0
	rec_no := i64(0)
	errs_shown := 0
	max_errs_noted := false
	bytes_read := u64(0)
	line_base := i64(1)
	lines_before := i64(0)
	col_before := i64(0)
	span_buf: [dynamic]u8
	if is_json_pipe { span_buf = make([dynamic]u8, 0, 1024, alloc) }
	defer delete(span_buf)

	if !is_json_pipe {
		seen_seq_rs := false
		for {
			batch, has := byte_stream_next_delim_batch(&bs, delim)
			if bs.budget_exceeded { _ = out_stream_flush(osink); return report_stream_budget_ci(ci_rep, nil, stderr_w, alloc), false, false }
			if bs.err != nil {
				_ = out_stream_flush(osink)
				if stderr_w.procedure != nil {
					fmt.wprintf(stderr_w, "stury: error: reading stdin: %s\n", format_os_error(bs.err))
				}
				return EXIT_USAGE, false, false
			}
			if !has { break }
			if fr == .Seq && !seq_check_leading_rs_chunk(batch, &seen_seq_rs) {
				_ = out_stream_flush(osink)
				return report_seq_missing_rs(stderr_w, disp), false, false
			}
			bytes_read += u64(len(batch))
			if !cap_from_mem { cap_w.limit, _ = fmt_output_cap(o, bytes_read) }

			it, ok := rec_loop_open(batch, sp, eff_fr, ro, false, disp, rec_err_w, alloc, no_snippet = no_snip, line_offset = line_base - 1, allow_bom = false)
			if !ok {
				_ = out_stream_flush(osink)
				if ci_rep != nil { _ = ci_record_tape_error(ci_rep, disp, it.open_err, batch, sp, no_snippet = no_snip, line_offset = line_base - 1) }
				return EXIT_RUNTIME, false, false
			}
			for rec, rinfo, err in rec_loop_next(&it) {
				if err != nil {
					rec_loop_close(&it)
					_ = out_stream_flush(osink)
					_ = report_tape_error(ci_rep, stderr_w, disp, err, batch, sp, no_snippet = no_snip, line_offset = line_base - 1)
					return EXIT_RUNTIME, false, false
				}
				rec_no += 1
				if sc != nil && validate_schema {
					rc := check_bytes_schema(o, sc, disp, rec, sp, rec_no, nil, osink, stderr_w, alloc, batch, rinfo.lo, &errs_shown, &max_errs_noted, ci_rep = ci_rep, line_offset = line_base - 1)
					if rc != EXIT_OK || (ci_rep != nil && ci_rep.oom) {
						rec_loop_close(&it)
						_ = out_stream_flush(osink)
						return rc if rc != EXIT_OK else EXIT_RUNTIME, false, false
					}
				}
				if cap_from_mem && !to_one_doc { cap_w.written = 0 }
				ecode, eok, eio := fmt_emit_record(dst_w, &cap_w, true, nil, o, sc, disp, rec, batch, rinfo.lo, sp, to_sp, to_e, eff_fr, ro, wopts, to_one_doc, docs_written, &rec_emitted, &dropped, osink, stderr_w, ci_rep, cap_from_mem, no_snip, alloc, line_offset = line_base - 1)
				if !eok {
					rec_loop_close(&it)
					return ecode, false, eio
				}
			}
			tail_err := it.tail_err
			rec_loop_close(&it)
			if tail_err != nil {
				_ = out_stream_flush(osink)
				if ci_rep != nil { _ = ci_record_tape_error(ci_rep, disp, tail_err, batch, sp, no_snippet = no_snip, line_offset = line_base - 1) }
				return EXIT_RUNTIME, false, false
			}
			line_base += count_newlines(batch)
			byte_stream_consume(&bs, len(batch))
		}
	} else {
		for {
			has, start_line, start_col, rerr := byte_stream_next_json_value(&bs, &span_buf, &lines_before, &col_before)
			if bs.budget_exceeded { _ = out_stream_flush(osink); return report_stream_budget_ci(ci_rep, nil, stderr_w, alloc), false, false }
			if rerr != nil {
				_ = out_stream_flush(osink)
				if stderr_w.procedure != nil {
					fmt.wprintf(stderr_w, "stury: error: reading stdin: %s\n", format_os_error(rerr))
				}
				return EXIT_USAGE, false, false
			}
			if !has { break }
			span := span_buf[:]
			if has_utf8_bom(span) {
				_ = out_stream_flush(osink)
				_ = report_tape_error(ci_rep, stderr_w, disp, tape.Fault{at = 0, kind = .Bad_Char}, span, sp, no_snippet = no_snip, line_offset = start_line, col_offset = start_col)
				return EXIT_RUNTIME, false, false
			}
			bytes_read += u64(len(span)) + 1
			if !cap_from_mem { cap_w.limit, _ = fmt_output_cap(o, bytes_read) }
			rec_no += 1
			if sc != nil && validate_schema {
				rc := check_bytes_schema(o, sc, disp, span, sp, rec_no, nil, osink, stderr_w, alloc, nil, 0, &errs_shown, &max_errs_noted, ci_rep = ci_rep, line_offset = start_line, col_offset = start_col)
				if rc != EXIT_OK || (ci_rep != nil && ci_rep.oom) {
					_ = out_stream_flush(osink)
					return rc if rc != EXIT_OK else EXIT_RUNTIME, false, false
				}
			}
			if cap_from_mem && !to_one_doc { cap_w.written = 0 }
			ecode, eok, eio := fmt_emit_record(dst_w, &cap_w, true, nil, o, sc, disp, span, nil, 0, sp, to_sp, to_e, eff_fr, ro, wopts, to_one_doc, docs_written, &rec_emitted, &dropped, osink, stderr_w, ci_rep, cap_from_mem, no_snip, alloc, line_offset = start_line, col_offset = start_col)
			if !eok { return ecode, false, eio }
		}
	}

	if rec_emitted == 0 && fr == .Single {
		if ci_rep != nil {
			_ = ci_record_empty_json(ci_rep, disp)
		} else {
			fmt.wprintf(stderr_w, "stury: parse error (%s): empty input\n", disp)
		}
		return EXIT_RUNTIME, false, false
	}
	maybe_write_dropped_facts(o, ci_rep, stderr_w, disp, dropped)
	return EXIT_OK, false, false
}

@(private)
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
	explicit_spec := file_spec_is_explicit(o, p, alloc)
	sp, fr := detect_file_spec(o, p, alloc)
	e, _ := engine.entry_of_spec(sp)
	to_sp := o.to_spec if o.has_to else sp
	to_e, _ := engine.entry_of_spec(to_sp)
	preserve_yaml_merge := e.family == .Yaml && to_e.family == .Yaml && o.yaml_schema_set && o.yaml_schema == .Yaml_1_1
	if preserve_yaml_merge {
		sp = engine.spec_of_id(.Yaml)
		e, _ = engine.entry_of_spec(sp)
		if !o.has_to {
			to_sp = sp
			to_e = e
		}
	}
	stream_direct := !o.check && !o.in_place && !o.diff_preview
	is_xml_root := o.to_render == .None && to_e.family == .Xml && o.xml_root != ""
	if !o.has_range && p == "-" && stdin_override == nil && stream_direct && e.id == .Json &&
	   o.to_render == .None && !to_e.tabular && .Columnar_Buffered_Write not_in to_e.caps && !is_xml_root {
		is_pipe := !stdin_is_regular(alloc)
		if fr == .Lines || fr == .Seq || (fr == .Single && is_pipe) {
			return fmt_stream_stdin(o, sc, sp, to_sp, to_e, fr, is_pipe, osink, stderr_w, runner, to_one_doc, docs_written, alloc, ci_rep, validate_schema)
		}
	}
	v, rok := read_input_view_ci(ci_rep, p, stdin_override, stderr_w, alloc, allow_mmap = !o.in_place, max_memory = o.budget.memory, is_binary = entry_skips_magic_decomp(e), opts = o, spec_hint = sp if explicit_spec else nil)
	if !rok { return EXIT_RUNTIME if v.data_err else EXIT_OK, !v.data_err, false }
	defer if !skip_release { input_view_release(&v) }
	src := v.data
	if !explicit_spec {
		probed: bool
		sp, fr, probed = resolve_input_spec(o, p, src, alloc)
		if probed {
			e, _ = engine.entry_of_spec(sp)
			if !o.has_to {
				to_sp = sp
				to_e = e
			}
			preserve_yaml_merge = e.family == .Yaml && to_e.family == .Yaml && o.yaml_schema_set && o.yaml_schema == .Yaml_1_1
			if preserve_yaml_merge {
				sp = engine.spec_of_id(.Yaml)
				e, _ = engine.entry_of_spec(sp)
				if !o.has_to {
					to_sp = sp
					to_e = e
				}
			}
		}
	}
	ro := read_opts_of(o, sp, runner, xml_transcoded = v.transcoded)
	dalloc := diff_alloc if diff_alloc.procedure != nil else alloc
	want_compact_default := !o.indent_set && (o.to_framing == .Lines || (!o.has_to && fr == .Lines))
	wopts := make_write_opts(o, to_sp, 0 if want_compact_default else o.indent)
	if preserve_yaml_merge {
		ro.format = tape.Yaml_Options{dialect = .Yaml_1_1, no_merge = true}
		wopts.format = tape.Yaml_Options{dialect = .Yaml_1_1, no_merge = true}
	}
	if e.family == .Sheet && to_e.family == .Sheet && o.sheet_in.sheet == "" && !o.sheet_in.all_sheets {
		fr = .Single
		so := o.sheet_in
		so.no_header = o.dsv_in.no_header
		so.all_sheets = true
		ro.format = so
	}

	no_snip := len(o.redact_paths) > 0
	if e.family == .Json && fr == .Single && is_empty_after_bom(src) {
		if ci_rep != nil {
			_ = ci_record_empty_json(ci_rep, disp)
		} else {
			fmt.wprintf(stderr_w, "stury: parse error (%s): empty input\n", disp)
		}
		return EXIT_RUNTIME, false, false
	}

	out_cap, cap_from_mem := fmt_output_cap(o, u64(len(src)))
	if o.has_range {
		if sc != nil && validate_schema {
			if chk := check_bytes_schema(o, sc, disp, src, sp, 1, nil, osink, stderr_w, alloc, ci_rep = ci_rep, xml_transcoded = v.transcoded); chk != EXIT_OK {
				return chk, false, false
			}
		}
		rng_out, rng_drop, rng_err, ferr := engine.format_range(src, sp, o.range_spec, ro, wopts, alloc)
		if rng_err != .None {
			msg: string
			ec := EXIT_RUNTIME
			switch rng_err {
			case .None:
			case .Invalid_Range:
				msg = fmt.aprintf("invalid --range %d:%d-%d:%d", o.range_spec.start_line, o.range_spec.start_col, o.range_spec.end_line, o.range_spec.end_col, allocator = alloc)
				ec = EXIT_USAGE
			case .Out_Of_Range:
				msg = fmt.aprintf("--range %d:%d-%d:%d is out of range", o.range_spec.start_line, o.range_spec.start_col, o.range_spec.end_line, o.range_spec.end_col, allocator = alloc)
			case .Unsupported_Format:
				msg = fmt.aprintf("--range is not supported for format %s", e.name, allocator = alloc)
				ec = EXIT_USAGE
			}
			defer delete(msg, alloc)
			if ci_rep != nil {
				_ = ci_report_push(ci_rep, {
					code       = "fmt.range",
					rule_name  = "Range format error",
					level      = .Error,
					file       = disp,
					detail_key = "range",
					message    = msg,
					exit_code  = ec,
				})
			} else if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: error (%s): %s\n", disp, msg)
			}
			return ec, false, false
		}
		if ferr != nil {
			fcode := report_format_error(ferr, disp, src, sp, osink, stderr_w, alloc, to_sp = to_sp, ro = ro, ci_rep = ci_rep, no_snippet = no_snip)
			return fcode, false, fcode == EXIT_USAGE
		}
		defer delete(rng_out, alloc)
		if u64(len(rng_out)) > out_cap {
			report_fmt_cap_exceeded(ci_rep, stderr_w, disp, cap_from_mem)
			return EXIT_RUNTIME, false, false
		}
		maybe_write_dropped_facts(o, ci_rep, stderr_w, disp, rng_drop)
		docs_written^ += 1
		if stream_direct {
			if !out_stream_bytes(osink, rng_out) {
				return EXIT_USAGE, false, true
			}
			if osink.unbuffered && !out_stream_flush(osink) { return EXIT_USAGE, false, true }
			return EXIT_OK, false, false
		}
		return fmt_commit_output(o, p, disp, src, rng_out, false, false, osink, stderr_w, alloc, dalloc, changed, ci_rep, in_comp = v.compressed, in_enc = v.orig_encoding, in_had_bom = v.orig_had_bom)
	}
	eff_fr := promote_single_framing(e, fr)

	rec_err_w := io.Writer{} if ci_rep != nil else stderr_w

	if !e.tabular && (eff_fr == .Lines || eff_fr == .Seq || eff_fr == .Concatenated) {
		if eff_fr == .Seq && !seq_has_valid_leading_rs(src) {
			if stream_direct { _ = out_stream_flush(osink) }
			return report_seq_missing_rs(stderr_w, disp), false, false
		}
		// Validate all records against schema before writing anything (keeps `--in-place` untouched on failure).
		if sc != nil && validate_schema {
			vit, vok := rec_loop_open(src, sp, eff_fr, ro, false, disp, rec_err_w, alloc, no_snippet = no_snip)
			if !vok {
				if ci_rep != nil { _ = ci_record_tape_error(ci_rep, disp, vit.open_err, src, sp, no_snippet = no_snip) }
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
					_ = report_tape_error(ci_rep, stderr_w, disp, err, src, sp, no_snippet = no_snip)
					return EXIT_RUNTIME, false, false
				}
				rc := check_bytes_schema(o, sc, disp, rec, sp, vrec_no, nil, osink, stderr_w, alloc, src, rinfo.lo, &errs_shown, &max_errs_noted, ci_rep = ci_rep)
				if ci_rep != nil && ci_rep.oom { return EXIT_RUNTIME, false, false }
				vworst = max(vworst, rc)
			}
			if vit.tail_err != nil {
				if ci_rep != nil { _ = ci_record_tape_error(ci_rep, disp, vit.tail_err, src, sp, no_snippet = no_snip) }
				return EXIT_RUNTIME, false, false
			}
			if vworst != EXIT_OK { return vworst, false, false }
		}

		it, ok := rec_loop_open(src, sp, eff_fr, ro, false, disp, rec_err_w, alloc, no_snippet = no_snip)
		if !ok {
			if ci_rep != nil { _ = ci_record_tape_error(ci_rep, disp, it.open_err, src, sp, no_snippet = no_snip) }
			return EXIT_RUNTIME, false, false
		}
		defer rec_loop_close(&it)

		if o.to_render != .None || to_e.tabular || .Columnar_Buffered_Write in to_e.caps || is_xml_root {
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
					_ = report_tape_error(ci_rep, stderr_w, disp, err, src, sp, no_snippet = no_snip)
					return EXIT_RUNTIME, false, false
				}
				d, berr := engine.build(rec, sp, ro, alloc)
				if berr != nil {
					_ = report_tape_error(ci_rep, stderr_w, disp, berr, rec, sp, false, src, rinfo.lo, no_snippet = no_snip)
					return EXIT_RUNTIME, false, false
				}
				if _, aerr := append(&docs, d); aerr != nil {
					tape.destroy_document(&d)
					fmt.wprintln(stderr_w, "stury: error: out of memory")
					return EXIT_RUNTIME, false, false
				}
			}
			if it.tail_err != nil {
				if ci_rep != nil { _ = ci_record_tape_error(ci_rep, disp, it.tail_err, src, sp, no_snippet = no_snip) }
				return EXIT_RUNTIME, false, false
			}
			wtxt: []u8
			wdr: tape.Facts
			werr: engine.Write_Error
			if to_e.tabular {
				wtxt, wdr, werr = fmt_docs_to_tabular(docs[:], fr, o, to_sp, wopts, alloc)
			} else if .Columnar_Buffered_Write in to_e.caps || is_xml_root {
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
					if to_e.family == .Parquet || to_e.family == .Arrow {
						tt.allow_nonfinite = true
					}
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
							wtxt, wdr, werr = engine.write(&tdoc, to_sp, cwopts, alloc, runner)
							if werr != nil {
								fcode := report_format_error(werr, disp, src, sp, osink, stderr_w, alloc, to_sp = to_sp, ro = ro, ci_rep = ci_rep, no_snippet = no_snip, ref_doc = &tdoc, ref_root = cwopts.node)
								return fcode, false, fcode == EXIT_USAGE
							}
							if is_xml_root && (len(wtxt) == 0 || wtxt[len(wtxt) - 1] != '\n') {
								with_nl, aerr := make([]u8, len(wtxt) + 1, alloc)
								if aerr != nil {
									delete(wtxt, alloc)
									wtxt, werr = nil, runtime.Allocator_Error.Out_Of_Memory
								} else {
									copy(with_nl, wtxt)
									with_nl[len(wtxt)] = '\n'
									delete(wtxt, alloc)
									wtxt = with_nl
								}
							}
						}
					}
				}
				if werr == nil { docs_written^ += 1 }
			} else if len(docs) == 1 {
				wdr = doc_fact_kinds(&docs[0])
				wtxt, werr = write_doc_render(&docs[0], o.to_render, {sort_keys = o.sort_keys, compact = o.compact, no_header = o.dsv_out.no_header}, alloc)
			} else {
				for &d in docs { wdr += doc_fact_kinds(&d) }
				ropts := engine.Render_Options{sort_keys = o.sort_keys, compact = o.compact, no_header = o.dsv_out.no_header}
				if o.to_render == .Table {
					wtxt, werr = engine.write_table_docs(docs[:], ropts, alloc)
				} else {
					wtxt, werr = engine.write_markdown_docs(docs[:], ropts, alloc)
				}
			}
			if werr != nil {
				fcode := report_format_error(werr, disp, src, sp, osink, stderr_w, alloc, to_sp = to_sp, ro = ro, ci_rep = ci_rep, no_snippet = no_snip)
				return fcode, false, fcode == EXIT_USAGE
			}
			defer delete(wtxt, alloc)
			if u64(len(wtxt)) > out_cap {
				report_fmt_cap_exceeded(ci_rep, stderr_w, disp, cap_from_mem)
				return EXIT_RUNTIME, false, false
			}
			maybe_write_dropped_facts(o, ci_rep, stderr_w, disp, wdr)
			maybe_write_inferred_facts_note(o, ci_rep, stderr_w, disp, sp)
			return fmt_commit_output(o, p, disp, src, wtxt, to_e.binary, e.binary || to_e.binary, osink, stderr_w, alloc, dalloc, changed, ci_rep, in_comp = v.compressed, in_enc = v.orig_encoding, in_had_bom = v.orig_had_bom)
		}

		// Stream directly to stdout when not `--check`/`--in-place`/`--diff`, so partial output flushes before a later parse error.
		fb_buf: bytes.Buffer
		if !stream_direct { bytes.buffer_init_allocator(&fb_buf, 0, len(src), alloc) }
		defer if !stream_direct { bytes.buffer_destroy(&fb_buf) }
		raw_dst_w := out_stream_writer(osink) if stream_direct else bytes.buffer_to_stream(&fb_buf)
		cap_w := Fmt_Cap_Writer{dst = raw_dst_w, limit = out_cap}
		dst_w := fmt_cap_writer(&cap_w)
		dropped: tape.Facts
		rec_emitted := 0
		for rec, rinfo, err in rec_loop_next(&it) {
			if err != nil {
				if stream_direct { _ = out_stream_flush(osink) }
				_ = report_tape_error(ci_rep, stderr_w, disp, err, src, sp, no_snippet = no_snip)
				return EXIT_RUNTIME, false, false
			}
			ecode, eok, eio := fmt_emit_record(dst_w, &cap_w, stream_direct, &fb_buf, o, sc, disp, rec, src, rinfo.lo, sp, to_sp, to_e, eff_fr, ro, wopts, to_one_doc, docs_written, &rec_emitted, &dropped, osink, stderr_w, ci_rep, cap_from_mem, no_snip, alloc)
			if !eok { return ecode, false, eio }
		}
		if it.tail_err != nil {
			if stream_direct { _ = out_stream_flush(osink) }
			if ci_rep != nil { _ = ci_record_tape_error(ci_rep, disp, it.tail_err, src, sp, no_snippet = no_snip) }
			return EXIT_RUNTIME, false, false
		}
		maybe_write_dropped_facts(o, ci_rep, stderr_w, disp, dropped)
		maybe_write_inferred_facts_note(o, ci_rep, stderr_w, disp, sp)
		if stream_direct { return EXIT_OK, false, false }
		return fmt_commit_output(o, p, disp, src, bytes.buffer_to_bytes(&fb_buf), to_e.binary, e.binary || to_e.binary, osink, stderr_w, alloc, dalloc, changed, ci_rep, in_comp = v.compressed, in_enc = v.orig_encoding, in_had_bom = v.orig_had_bom)
	}

	if sc != nil && validate_schema {
		if chk := check_bytes_schema(o, sc, disp, src, sp, 1, nil, osink, stderr_w, alloc, ci_rep = ci_rep, xml_transcoded = v.transcoded); chk != EXIT_OK {
			return chk, false, false
		}
	}
	if to_one_doc && docs_written^ >= 1 {
		_ = out_stream_flush(osink)
		fmt.wprintf(stderr_w, "stury: error: --to %s writes one document: the input gave a second text; --in-place writes each file as its own\n", o.to_name)
		return EXIT_RUNTIME, false, false
	}

	buf: bytes.Buffer
	if !stream_direct { bytes.buffer_init_allocator(&buf, 0, len(src), alloc) }
	defer if !stream_direct { bytes.buffer_destroy(&buf) }
	raw_dst_w := out_stream_writer(osink) if stream_direct else bytes.buffer_to_stream(&buf)
	cap_w := Fmt_Cap_Writer{dst = raw_dst_w, limit = out_cap}
	dst_w := fmt_cap_writer(&cap_w)
	before_bytes := osink.total_written if stream_direct else u64(0)
	dropped, ferr := format_single_doc_to(dst_w, o, sc, src, sp, to_sp, ro, wopts, alloc)
	if ferr != nil {
		if cap_w.exceeded {
			return fmt_write_fail(&cap_w, stream_direct, osink, ci_rep, stderr_w, disp, cap_from_mem)
		}
		fcode := report_format_error(ferr, disp, src, sp, osink, stderr_w, alloc, to_sp = to_sp, ro = ro, ci_rep = ci_rep, no_snippet = no_snip)
		return fcode, false, fcode == EXIT_USAGE
	}
	after_bytes := osink.total_written if stream_direct else u64(bytes.buffer_length(&buf))
	last_b := osink.last_byte if stream_direct else (bytes.buffer_to_bytes(&buf)[bytes.buffer_length(&buf) - 1] if bytes.buffer_length(&buf) > 0 else 0)
	is_tabular_records := o.to_render == .None && (e.tabular || .Columnar_Buffered_Write in e.caps) && to_e.family == .Json && (o.to_framing == .Lines || o.to_framing == .Seq)
	if !to_e.binary && !(is_tabular_records && after_bytes == before_bytes) && (after_bytes == before_bytes || last_b != '\n') {
		nl := [1]u8{'\n'}
		if !write_all_to(dst_w, nl[:]) {
			if cap_w.exceeded || stream_direct {
				return fmt_write_fail(&cap_w, stream_direct, osink, ci_rep, stderr_w, disp, cap_from_mem)
			}
		}
	}
	if stream_direct && osink.unbuffered && !out_stream_flush(osink) { return EXIT_USAGE, false, true }
	maybe_write_dropped_facts(o, ci_rep, stderr_w, disp, dropped)
	maybe_write_inferred_facts_note(o, ci_rep, stderr_w, disp, sp)
	docs_written^ += 1
	if stream_direct { return EXIT_OK, false, false }
	return fmt_commit_output(o, p, disp, src, bytes.buffer_to_bytes(&buf), to_e.binary, e.binary || to_e.binary, osink, stderr_w, alloc, dalloc, changed, ci_rep, in_comp = v.compressed, in_enc = v.orig_encoding, in_had_bom = v.orig_had_bom)
}
