package cli

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:io"
import "core:strings"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/schema/schema"

run_fmt :: proc(o: ^Options, stdin_override: Maybe([]u8), stdout_w, stderr_w: io.Writer, runner: ^tape.Runner, alloc: runtime.Allocator, rctx: ^Run_Ctx = nil) -> int {
	if !preflight_in_place(o, true, stderr_w, alloc) { return EXIT_USAGE }
	fast_exit := rctx_fast_exit(rctx)
	par_guard: Locked_Allocator
	lalloc := locked_allocator_of(&par_guard, alloc)
	defer if !fast_exit { locked_allocator_destroy(&par_guard) }

	sc_cache: Schema_Cache
	schema_cache_init(&sc_cache, lalloc)
	defer if !fast_exit { schema_cache_destroy(&sc_cache) }
	if o.schema_table != "" && o.schema_file == "" &&
	   !(o.project_config != nil && o.project_config.loaded && len(o.project_config.rules) > 0) {
		fmt.wprintln(stderr_w, "stury: --table requires --schema <file> with a SQL DDL schema")
		return EXIT_USAGE
	}
	if o.schema_file != "" {
		pre_o := o^
		pre_o.schema_as_array = schema_array_for_file(&pre_o, o.files[0] if len(o.files) > 0 else "-", alloc)
		if _, ok := schema_cache_get(&sc_cache, &pre_o, o.schema_file, stderr_w, stdin_override, strict_ddl_checks = .Schema in o.cli_set); !ok {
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

	if o.explain_config {
		explain_print_config_header(stderr_w, o.project_config)
	}

	osink: Out_Stream
	out_stream_init(&osink, stdout_w, o.unbuffered, false, rctx_wrote_ptr(rctx), rctx_force_regular(rctx))
	one_doc_buf: bytes.Buffer
	one_doc_osink: Out_Stream
	target_osink := &osink
	// Streaming columnar output (Parquet/Arrow) to a regular file bypasses
	// the one-doc buffer; fmt_file re-checks eligibility against the real
	// sink.
	fb := [1]string{"-"}
	paths := o.files[:] if (len(o.files) > 0 || o.walked) else fb[:]
	// Single-input runs may bypass the one-doc buffer for streaming; with
	// several inputs the buffer preserves all-or-nothing output and the
	// second-text error ordering.
	stream_to_file := false
	if to_one_doc && len(paths) == 1 && o.compress == .None {
		if te, ok := engine.entry_of_spec(o.to_spec); ok && (te.family == .Parquet || te.family == .Arrow) && out_stream_is_regular_file(&osink, alloc) {
			stream_to_file = true
		}
	}
	if to_one_doc && !stream_to_file {
		bytes.buffer_init_allocator(&one_doc_buf, 0, 256, alloc)
		out_stream_init(&one_doc_osink, bytes.buffer_to_stream(&one_doc_buf), false, false)
		target_osink = &one_doc_osink
	}
	defer if to_one_doc && !stream_to_file && !fast_exit { bytes.buffer_destroy(&one_doc_buf) }
	has_open_err, worst := false, EXIT_OK
	docs_written, changed_count := 0, 0
	has_rules := o.project_config != nil && o.project_config.loaded && len(o.project_config.rules) > 0

	can_par_files := runner != nil && runner.threads > 0 && len(paths) >= 2 &&
		!to_one_doc && !o.unbuffered && !o.explain_config &&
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
		if has_rules || o.explain_config {
			fp = resolve_file_policy(o, p, alloc, track_rules = o.explain_config)
			if o.explain_config {
				explain_print_file_policy(stderr_w, p, &fp, for_fmt = true)
			}
			file_o = options_with_policy(o, &fp)
		}
		defer file_policy_destroy(&fp)
		if schema_table_without_schema(&file_o, p, stderr_w) {
			return EXIT_USAGE
		}
		sc: ^schema.Compiled
		cli_schema := .Schema in o.cli_set
		need_xml_schema := false
		if file_o.xml_arrays == .Schema {
			fsp, _ := detect_file_spec(&file_o, p, alloc)
			if !check_xml_arrays_schema_binding(&file_o, fsp, p, stderr_w) {
				return EXIT_USAGE
			}
			if !cli_schema && file_o.schema_file != "" {
				if fe, fok := engine.entry_of_spec(fsp); fok && .Xml_Arrays in fe.caps {
					need_xml_schema = true
				}
			}
		}
		if file_o.schema_file != "" && (cli_schema || need_xml_schema) {
			file_o.schema_as_array = schema_array_for_file(&file_o, p, alloc)
			sc_ok: bool
			sc, sc_ok = schema_cache_get(&sc_cache, &file_o, file_o.schema_file, stderr_w, stdin_override, strict_ddl_checks = cli_schema)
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
		if code == EXIT_USAGE { return EXIT_USAGE }
		if to_one_doc && code != EXIT_OK { break }
	}
	}
	if to_one_doc && !stream_to_file {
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
	changed:     bool,
	local_docs:  int,
	is_yaml_out: bool,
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
	schema_shape_dep := !has_rules && cli_schema && o.schema_file != "" && (is_ddl_schema_path(o.schema_file) || o.schema_file == "-" || o.schema_table != "")
	base_sc: ^schema.Compiled
	if !has_rules && o.schema_file != "" && cli_schema && !schema_shape_dep {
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
		s.local_docs = 0
		s.is_yaml_out = false
		s.code, s.open_err, s.io_fatal = fmt_one_file(
			&s.file_o, s.sc, s.path, j.stdin_override,
			&slot_osink, strings.to_writer(&s.bufs.err_sb),
			nil, false, &s.local_docs, j.lalloc,
			skip_release = false, changed = &s.changed, ci_rep = slot_ci,
			diff_alloc = j.lalloc, validate_schema = j.cli_schema,
			out_is_yaml = &s.is_yaml_out,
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

	shared_stdout := !o.check && !o.in_place && !o.diff_preview
	par_docs_written := 0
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
				if schema_table_without_schema(&s.file_o, p, usage_w) {
					run_n = k
					usage_failed = true
					break
				}
			}
			need_xml_schema := false
			if s.file_o.xml_arrays == .Schema {
				fsp, _ := detect_file_spec(&s.file_o, p, alloc)
				if !check_xml_arrays_schema_binding(&s.file_o, fsp, p, usage_w) {
					run_n = k
					usage_failed = true
					break
				}
				if !cli_schema && s.file_o.schema_file != "" {
					if fe, fok := engine.entry_of_spec(fsp); fok && .Xml_Arrays in fe.caps {
						need_xml_schema = true
					}
				}
			}
			if s.file_o.schema_file != "" && (cli_schema || need_xml_schema) && s.sc == nil {
				s.file_o.schema_as_array = schema_array_for_file(&s.file_o, p, alloc)
				sc_ok: bool
				s.sc, sc_ok = schema_cache_get(sc_cache, &s.file_o, s.file_o.schema_file, usage_w, stdin_override, strict_ddl_checks = cli_schema)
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
			if shared_stdout && s.is_yaml_out && par_docs_written > 0 && bytes.buffer_length(&s.bufs.out_buf) > 0 && !yaml_has_doc_start(bytes.buffer_to_bytes(&s.bufs.out_buf)) {
				if !out_stream_write(osink, transmute([]u8)string("---\n")) {
					return report_stdout_error(stderr_w, osink.io_err), has_open_err, worst, changed_count, true, true
				}
			}
			if !par_file_buffers_flush_io(&s.bufs, osink, stderr_w) {
				return report_stdout_error(stderr_w, osink.io_err), has_open_err, worst, changed_count, true, true
			}
			par_docs_written += s.local_docs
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
			if s.code == EXIT_USAGE {
				return EXIT_USAGE, has_open_err, worst, changed_count, true, true
			}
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
