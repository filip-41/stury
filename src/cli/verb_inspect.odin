package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "stury:engine"
import "stury:lib/core/tape"

// Metadata and schema inspection (`stury inspect [FLAGS] [FILES...]`).

@(private = "file")
emit_inspect_json :: proc(
	o: ^Options,
	json_bytes: []u8,
	disp: string,
	emitted_docs: ^int,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> (code: int, io_fatal: bool) {
	if !o.has_to && o.to_render == .None && o.compact && !o.sort_keys && !o.ascii {
		if !out_stream_bytes_nl(osink, json_bytes) {
			return EXIT_USAGE, true
		}
		emitted_docs^ += 1
		return EXIT_OK, false
	}

	json_sp := engine.spec_of_id(.Json)
	if o.to_render != .None {
		doc, berr := engine.build(json_bytes, json_sp, {}, alloc)
		if berr != nil {
			_ = print_tape_error(stderr_w, disp, berr, json_bytes, json_sp)
			return EXIT_RUNTIME, false
		}
		defer tape.destroy_document(&doc)
		if werr := write_doc_render_to(out_stream_writer(osink), &doc, o.to_render, {sort_keys = o.sort_keys, compact = o.compact, no_header = o.dsv_out.no_header}, alloc); werr != nil {
			if ioe, is_io := werr.(io.Error); is_io {
				osink.failed, osink.io_err = true, ioe
				return EXIT_USAGE, true
			}
			msg := write_error_string_ctx(werr, &doc, nil, alloc)
			fmt.wprintf(stderr_w, "stury: error (%s): %s\n", disp, msg)
			delete(msg, alloc)
			return EXIT_RUNTIME, false
		}
		emitted_docs^ += 1
		return EXIT_OK, false
	}

	to_sp := o.to_spec if o.has_to else json_sp
	to_e, _ := engine.entry_of_spec(to_sp)
	if emitted_docs^ > 0 {
		if .Single_Doc_Write in to_e.caps || .Columnar_Buffered_Write in to_e.caps {
			fmt.wprintf(stderr_w, "stury: error (%s): %s can only hold one document (cannot emit multiple inspect outputs)\n", disp, to_e.name)
			return EXIT_RUNTIME, false
		}
		if to_e.family == .Yaml {
			if !out_stream_bytes(osink, transmute([]u8)string("---\n")) {
				return EXIT_USAGE, true
			}
		}
	}
	wopts := make_write_opts(o, to_sp, 0 if o.compact else o.indent)
	before := osink.total_written
	_, ferr := engine.format_to(out_stream_writer(osink), json_bytes, json_sp, to_sp, {}, wopts, alloc)
	if ferr != nil {
		fcode := report_format_error(ferr, disp, json_bytes, json_sp, osink, stderr_w, alloc, to_sp = to_sp)
		return fcode, fcode == EXIT_USAGE && osink.failed
	}
	if !to_e.binary && (osink.total_written == before || osink.last_byte != '\n') {
		nl := [1]u8{'\n'}
		if !out_stream_write(osink, nl[:]) {
			return EXIT_USAGE, true
		}
	}
	emitted_docs^ += 1
	return EXIT_OK, false
}

@(private)
inspect_detect_spec_and_framing :: proc(o: ^Options, path: string, data: []u8, alloc: runtime.Allocator) -> (engine.Spec, engine.Framing) {
	if o.has_from {
		return o.from_spec, o.from_framing
	}
	if path != "-" {
		if e, fr, ok := engine.format_of_path(path); ok {
			return e.spec, fr
		}
	}
	if e, fr, ok := engine.detect_format(data, alloc); ok {
		return e.spec, fr
	}
	sp, fr := detect_file_spec(o, path, alloc)
	return sp, fr
}

@(private)
run_inspect :: proc(
	o: ^Options,
	stdin_override: Maybe([]u8),
	stdout_w, stderr_w: io.Writer,
	runner: ^tape.Runner,
	alloc: runtime.Allocator,
	rctx: ^Run_Ctx = nil,
) -> int {
	osink: Out_Stream
	out_stream_init(&osink, stdout_w, o.unbuffered, false, rctx_wrote_ptr(rctx))

	fb := [1]string{"-"}
	paths := o.files[:] if (len(o.files) > 0 || o.walked) else fb[:]
	multi := len(paths) > 1
	if multi && o.has_to && o.to_render == .None {
		if to_e, tok := engine.entry_of_spec(o.to_spec); tok && (.Single_Doc_Write in to_e.caps || .Columnar_Buffered_Write in to_e.caps) {
			fmt.wprintf(stderr_w, "stury: error: --to %s can only hold one document (cannot emit multiple inspect outputs)\n", to_e.name)
			return EXIT_USAGE
		}
	}
	has_cfg_rules := o.project_config != nil && o.project_config.loaded && len(o.project_config.rules) > 0

	has_open_err := false
	has_exec_err := false
	emitted_docs := 0
	for p in paths {
		if walk_report_unlisted(o, p, stderr_w) {
			has_open_err = true
			continue
		}
		fp: File_Policy
		file_o := o^
		if has_cfg_rules {
			fp = resolve_file_policy(o, p, alloc)
			file_o = options_with_policy(o, &fp)
		}
		defer file_policy_destroy(&fp)

		disp := "<stdin>" if p == "-" else p
		spec_hint: engine.Spec = nil
		if file_o.has_from {
			spec_hint = file_o.from_spec
		} else if p != "-" {
			if pe, _, pok := engine.format_of_path(p); pok {
				spec_hint = pe.spec
			}
		}
		is_bin_skip := false
		if spec_hint != nil {
			if he, ok := engine.entry_of_spec(spec_hint); ok {
				is_bin_skip = entry_skips_magic_decomp(he)
			}
		}
		v, rok := read_input_view(p, stdin_override, stderr_w, alloc, max_memory = file_o.budget.memory, is_binary = is_bin_skip, opts = &file_o, spec_hint = spec_hint)
		if !rok {
			if v.data_err {
				has_exec_err = true
			} else {
				has_open_err = true
			}
			continue
		}
		defer input_view_release(&v)

		sp, fr := inspect_detect_spec_and_framing(&file_o, p, v.data, alloc)
		ro := read_opts_of(&file_o, sp, runner, xml_transcoded = v.transcoded)
		label := disp if multi else ""
		json_bytes, ierr := engine.inspect_to_json(v.data, sp, ro, label, alloc, allow_generic = true, framing = fr)
		if ierr != nil {
			switch e in ierr {
			case engine.Inspect_Unsupported:
				fmt.wprintf(stderr_w, "stury: error (%s): inspect does not support %s\n", disp, e.format_name)
			case tape.Error:
				_ = print_tape_error(stderr_w, disp, e, v.data, sp)
			}
			has_exec_err = true
			continue
		}
		defer delete(json_bytes, alloc)

		code, io_fatal := emit_inspect_json(&file_o, json_bytes, disp, &emitted_docs, &osink, stderr_w, alloc)
		if io_fatal || osink.failed {
			return report_out_stream_error(&osink, stderr_w)
		}
		if code != EXIT_OK {
			has_exec_err = true
		}
		if file_o.unbuffered && !out_stream_flush(&osink) {
			return report_out_stream_error(&osink, stderr_w)
		}
	}

	if !out_stream_flush(&osink) {
		return report_out_stream_error(&osink, stderr_w)
	}
	if has_open_err { return EXIT_USAGE }
	if has_exec_err { return EXIT_RUNTIME }
	return EXIT_OK
}
