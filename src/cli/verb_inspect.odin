package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "stury:engine"
import "stury:lib/core/tape"

// Metadata and schema inspection (`stury inspect [FLAGS] [FILES...]`).

@(private = "file", optimization_mode = "favor_size")
emit_inspect_json :: proc(
	o: ^Options,
	json_bytes: []u8,
	disp: string,
	emitted_docs: ^int,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> int {
	if !o.has_to && o.to_render == .None && o.compact && !o.sort_keys && !o.ascii {
		if !out_stream_bytes_nl(osink, json_bytes) { return EXIT_USAGE }
		emitted_docs^ += 1
		return EXIT_OK
	}

	json_sp := engine.spec_of_id(.Json)
	if o.to_render != .None {
		doc, berr := engine.build(json_bytes, json_sp, {}, alloc)
		if berr != nil {
			_ = print_tape_error(stderr_w, disp, berr, json_bytes, json_sp)
			return EXIT_RUNTIME
		}
		defer tape.destroy_document(&doc)
		if werr := write_doc_render_to(out_stream_writer(osink), &doc, o.to_render, cli_render_opts(o), alloc); werr != nil {
			return report_format_error(werr, disp, json_bytes, json_sp, osink, stderr_w, alloc, ref_doc = &doc)
		}
		emitted_docs^ += 1
		return EXIT_OK
	}

	to_sp := o.to_spec if o.has_to else json_sp
	to_e, _ := engine.entry_of_spec(to_sp)
	if emitted_docs^ > 0 && to_e.family == .Yaml {
		if !out_stream_bytes(osink, transmute([]u8)string("---\n")) { return EXIT_USAGE }
	}
	use_zero_indent := !o.compact && o.indent_set && o.indent == 0 && !o.tab && to_e.id == .Json && !o.to_jcs
	wopts := make_write_opts(o, to_sp, 0 if o.compact else (1 if use_zero_indent else o.indent))
	dst_w := out_stream_writer(osink)
	zw := Zero_Indent_Writer{dst = dst_w}
	if use_zero_indent { dst_w = zero_indent_writer(&zw) }
	before := osink.total_written
	_, ferr := engine.format_to(dst_w, json_bytes, json_sp, to_sp, {}, wopts, alloc)
	if ferr != nil {
		return report_format_error(ferr, disp, json_bytes, json_sp, osink, stderr_w, alloc, to_sp = to_sp)
	}
	if !to_e.binary && !o.to_jcs && (osink.total_written == before || osink.last_byte != '\n') {
		nl := [1]u8{'\n'}
		if !out_stream_write(osink, nl[:]) { return EXIT_USAGE }
	}
	emitted_docs^ += 1
	return EXIT_OK
}

@(private, optimization_mode = "favor_size")
run_inspect :: proc(
	o: ^Options,
	stdin_override: Maybe([]u8),
	stdout_w, stderr_w: io.Writer,
	runner: ^tape.Runner,
	alloc: runtime.Allocator,
	rctx: ^Run_Ctx = nil,
) -> int {
	osink: Out_Stream
	out_stream_init_stdout(&osink, stdout_w, o, rctx)

	paths := input_paths_or_stdin(o)
	multi := len(paths) > 1
	if multi && o.has_to && o.to_render == .None {
		if to_e, tok := engine.entry_of_spec(o.to_spec); tok && is_single_doc_target(o, to_e, include_tabular = true) {
			fmt.wprintf(stderr_w, "stury: error: --to %s can only hold one document (cannot emit multiple inspect outputs)\n", "json:jcs" if o.to_jcs else to_e.name)
			return EXIT_USAGE
		}
	}

	has_open_err, has_exec_err := false, false
	emitted_docs := 0
	for raw_p in paths {
		if walk_report_unlisted(o, raw_p, stderr_w) {
			has_open_err = true
			continue
		}
		p, fpc := file_policy_ctx_resolve(o, raw_p, alloc)
		defer file_policy_ctx_destroy(&fpc)
		file_o := fpc.opts

		disp := "<stdin>" if p == "-" else p
		sp, fr, explicit_spec := detect_file_spec_info(&file_o, p, alloc)
		fe, _ := engine.entry_of_spec(sp)
		v, rok := read_input_view(p, stdin_override, stderr_w, alloc, max_memory = file_o.budget.memory, is_binary = entry_skips_magic_decomp(fe), opts = &file_o, spec_hint = sp if explicit_spec else nil)
		if !rok {
			if v.data_err { has_exec_err = true } else { has_open_err = true }
			continue
		}
		defer input_view_release(&v)

		if !explicit_spec {
			de, dfr, dok := engine.detect_format(v.data, alloc)
			if !dok && len(v.data) > 0 { de, dfr, dok = engine.probe_content_format(v.data, alloc) }
			if dok {
				sp = promote_yaml_spec(&file_o, de.spec)
				fr = .Single if (file_o.sheet_in.all_sheets && de.family == .Sheet) else dfr
			}
		}
		ro := read_opts_of(&file_o, sp, runner, xml_transcoded = v.transcoded)
		label := disp if multi else ""
		json_bytes, ierr := engine.inspect_to_json(v.data, sp, ro, label, alloc, framing = fr, path_hint = disp)
		if ierr != nil {
			_ = print_tape_error(stderr_w, disp, ierr, v.data, sp)
			has_exec_err = true
			continue
		}
		defer delete(json_bytes, alloc)

		code := emit_inspect_json(&file_o, json_bytes, disp, &emitted_docs, &osink, stderr_w, alloc)
		if osink.failed { return report_out_stream_error(&osink, stderr_w) }
		if code != EXIT_OK { has_exec_err = true }
		if file_o.unbuffered && !out_stream_flush(&osink) {
			return report_out_stream_error(&osink, stderr_w)
		}
	}

	if !out_stream_flush(&osink) { return report_out_stream_error(&osink, stderr_w) }
	if has_open_err { return EXIT_USAGE }
	if has_exec_err { return EXIT_RUNTIME }
	return EXIT_OK
}
