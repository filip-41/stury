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

@(private)
run_fmt :: proc(o: ^Options, stdin_override: Maybe([]u8), stdout_w, stderr_w: io.Writer, runner: ^tape.Runner, alloc: runtime.Allocator, rctx: ^Run_Ctx = nil) -> int {
	if !preflight_in_place(o, true, stderr_w, alloc) { return EXIT_USAGE }
	fast_exit := rctx_fast_exit(rctx)
	par_guard: Locked_Allocator
	lalloc := locked_allocator_of(&par_guard, alloc)
	defer if !fast_exit { locked_allocator_destroy(&par_guard) }

	ip_batch: In_Place_Batch
	ip_ptr: ^In_Place_Batch = nil
	if o.in_place {
		in_place_batch_init(&ip_batch, alloc)
		ip_ptr = &ip_batch
	}
	defer if o.in_place { in_place_batch_destroy(&ip_batch) }

	sc_cache: Schema_Cache
	schema_cache_init(&sc_cache, lalloc)
	defer if !fast_exit { schema_cache_destroy(&sc_cache) }
	if !preflight_schema_cache(&sc_cache, o, o.files[:], stdin_override, stderr_w, alloc, strict_ddl_checks = .Schema in o.cli_set) {
		return EXIT_USAGE
	}

	to_one_doc := false
	if o.has_to && !o.in_place && !o.check && !o.diff_preview && o.to_render == .None {
		if te, ok := engine.entry_of_spec(o.to_spec); ok && (o.to_jcs || .Single_Doc_Write in te.caps || .Columnar_Buffered_Write in te.caps) {
			to_one_doc = true
		}
	}

	vci: Verb_CI_Ctx
	ci_ptr, vci_ok := verb_ci_ctx_init(&vci, o, o.check && is_ci_report(o.report), "stury fmt --check", stderr_w, alloc)
	if !vci_ok { return EXIT_USAGE }
	defer verb_ci_ctx_destroy(&vci, fast_exit)

	if o.explain_config {
		explain_print_config_header(stderr_w, o.project_config)
	}

	osink: Out_Stream
	out_stream_init_stdout(&osink, stdout_w, o, rctx)
	one_doc_buf: bytes.Buffer
	one_doc_osink: Out_Stream
	target_osink := &osink
	// Streaming columnar output (Parquet/Arrow) to a regular file bypasses
	// the one-doc buffer; fmt_file re-checks eligibility against the real
	// sink.
	paths := input_paths_or_stdin(o)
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
		init_cap := int(min(u64(256), o.budget.memory)) if o.budget.memory > 0 else 256
		bytes.buffer_init_allocator(&one_doc_buf, 0, init_cap, vci.budget.alloc)
		out_stream_init(&one_doc_osink, bytes.buffer_to_stream(&one_doc_buf), false, false)
		one_doc_osink.budget_exceeded = &vci.budget.guard.exceeded if vci.budget.active else nil
		target_osink = &one_doc_osink
	}
	defer if to_one_doc && !stream_to_file && !fast_exit { bytes.buffer_destroy(&one_doc_buf) }
	has_open_err, worst := false, EXIT_OK
	docs_written, changed_count, total_bad := 0, 0, 0
	qw: Quarantine_Writer
	if o.quarantine != "" {
		if !quarantine_open(&qw, o.quarantine, stderr_w, alloc, redact = len(o.redact_paths) > 0) { return EXIT_USAGE }
	}
	defer if qw.active { quarantine_close(&qw, stderr_w) }
	has_rules := has_project_rules(o)

	can_par_files := runner != nil && runner.threads > 0 && len(paths) >= 2 &&
		!to_one_doc && !o.unbuffered && !o.explain_config && !o.skip_bad && o.quarantine == "" &&
		o.budget.memory == 0 && o.budget.steps == 0 && !paths_contain_stdin(paths)
	if can_par_files && o.in_place && fmt_has_duplicate_targets(o, paths, alloc) {
		can_par_files = false
	}
	handled_par := false
	if can_par_files {
		pcode, popen, pworst, pchanged, handled, fatal_ret := fmt_files_parallel(
			o, &sc_cache, paths, stdin_override, target_osink, stderr_w, runner, alloc, lalloc,
			ci_ptr, vci.base_dir, has_rules, fast_exit, ip_ptr,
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
	for raw_p, pidx in paths {
		if ci_ptr != nil && ci_ptr.oom { break }
		p, fpc := file_policy_ctx_resolve(o, raw_p, alloc, o.explain_config, stderr_w, for_fmt = true)
		defer file_policy_ctx_destroy(&fpc)
		file_o := &fpc.opts
		if file_spec_is_explicit(file_o, p, alloc) && schema_table_without_schema(file_o, p, stderr_w) {
			return EXIT_USAGE
		}
		cli_schema := .Schema in o.cli_set
		sc, sc_ok := fmt_resolve_file_schema(file_o, &sc_cache, p, cli_schema, nil, stdin_override, stderr_w, alloc)
		if !sc_ok { return EXIT_USAGE }
		file_changed := false
		code, oerr, io_fatal := fmt_one_file(file_o, sc, p, stdin_override, target_osink, stderr_w, runner, to_one_doc, &docs_written, alloc, fast_exit && pidx == len(paths) - 1, &file_changed, ci_ptr, vci.budget.alloc, validate_schema = cli_schema, qw = &qw, bad_cnt = &total_bad, ip_batch = ip_ptr, bguard = &vci.budget.guard if vci.budget.active else nil)
		if io_fatal { return report_out_stream_error(target_osink, stderr_w) }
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
	if o.in_place {
		in_place_batch_finish(&ip_batch, !has_open_err && worst == EXIT_OK && !qw.write_failed, &worst, &changed_count, stderr_w, alloc)
	}
	if total_bad > 0 && stderr_w.procedure != nil {
		fmt.wprintf(stderr_w, "stury: %d bad record%s skipped\n", total_bad, "" if total_bad == 1 else "s")
	}
	if to_one_doc && !stream_to_file {
		if worst == EXIT_OK && !has_open_err && !qw.write_failed {
			if !out_stream_flush(&one_doc_osink) { return report_out_stream_error(&one_doc_osink, stderr_w) }
			if bytes.buffer_length(&one_doc_buf) > 0 && !out_stream_bytes(&osink, bytes.buffer_to_bytes(&one_doc_buf)) {
				return report_stdout_error(stderr_w, osink.io_err)
			}
		} else if one_doc_osink.budget_exceeded != nil && sync.atomic_load(one_doc_osink.budget_exceeded) != 0 && worst == EXIT_OK {
			return report_out_stream_error(&one_doc_osink, stderr_w)
		}
	}
	if vci.use_ci && !has_open_err {
		if ecode, eok := ci_report_finish_emit(&vci.ci, o.report, &osink, stderr_w, alloc); !eok { return ecode }
	}
	if !out_stream_flush(&osink) { return report_stdout_error(stderr_w, osink.io_err) }
	if !vci.use_ci && (o.check || o.in_place) && len(paths) > 1 && stderr_w.procedure != nil {
		fmt.wprintf(stderr_w, "stury: %d of %d files %s\n", changed_count, len(paths), "would change" if o.check else "changed")
	}
	if has_open_err || qw.write_failed { return EXIT_USAGE }
	if worst == EXIT_OK && total_bad > 0 {
		rctx_set_commit_on_skip_bad(rctx)
		return EXIT_RUNTIME
	}
	return worst
}

@(private = "file")
fmt_has_duplicate_targets :: proc(o: ^Options, paths: []string, alloc: runtime.Allocator) -> bool {
	seen, serr := make(map[string]struct{}, len(paths), alloc)
	if serr != nil { return true }
	defer {
		for k in seen { delete(k, alloc) }
		delete(seen)
	}
	for raw_p in paths {
		p, _, _ := resolve_file_sheet_fragment(o, raw_p)
		key, ok := in_place_canon_key(p, alloc)
		if !ok { return true }
		if key in seen {
			delete(key, alloc)
			return true
		}
		seen[key] = {}
	}
	return false
}

@(private = "file")
fmt_resolve_file_schema :: proc(
	file_o: ^Options,
	sc_cache: ^Schema_Cache,
	path: string,
	cli_schema: bool,
	base_sc: ^schema.Compiled,
	stdin_override: Maybe([]u8),
	err_w: io.Writer,
	alloc: runtime.Allocator,
) -> (sc: ^schema.Compiled, ok: bool) {
	sc = base_sc
	need_xml_schema := false
	if file_o.xml_arrays == .Schema {
		fsp, _ := detect_file_spec(file_o, path, alloc)
		if !check_xml_arrays_schema_binding(file_o, fsp, path, err_w) { return nil, false }
		if !cli_schema && file_o.schema_file != "" {
			if fe, fok := engine.entry_of_spec(fsp); fok && .Xml_Arrays in fe.caps {
				need_xml_schema = true
			}
		}
	}
	if file_o.schema_file != "" && (cli_schema || need_xml_schema) && sc == nil {
		file_o.schema_as_array = schema_array_for_file(file_o, path, alloc)
		sc, ok = schema_cache_get(sc_cache, file_o, file_o.schema_file, err_w, stdin_override, strict_ddl_checks = cli_schema)
		return
	}
	return sc, true
}

@(private = "file")
Fmt_File_Slot :: struct {
	using base:  Par_File_Slot,
	sc:          ^schema.Compiled,
	io_fatal:    bool,
	io_err:      io.Error,
	changed:     bool,
	local_docs:  int,
	is_yaml_out: bool,
	stage:       In_Place_Stage,
}

@(private = "file")
Fmt_Wave_Ctx :: struct {
	o:                ^Options,
	sc_cache:         ^Schema_Cache,
	stdin_override:   Maybe([]u8),
	base_sc:          ^schema.Compiled,
	has_rules:        bool,
	cli_schema:       bool,
	shared_stdout:    bool,
	par_docs_written: int,
	changed_count:    int,
	ip_batch:         ^In_Place_Batch,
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
	ip_batch: ^In_Place_Batch,
) -> (fatal_code: int, has_open_err: bool, worst, changed_count: int, handled, fatal_ret: bool) {
	if par_file_wave_cap(len(paths), runner) < 2 { return EXIT_OK, false, EXIT_OK, 0, false, false }

	cli_schema := .Schema in o.cli_set
	schema_shape_dep := !has_rules && cli_schema && o.schema_file != "" && (is_ddl_schema_path(o.schema_file) || o.schema_file == "-" || o.schema_table != "")
	base_sc: ^schema.Compiled
	if !has_rules && o.schema_file != "" && cli_schema && !schema_shape_dep {
		sc_ok: bool
		base_sc, sc_ok = schema_cache_get(sc_cache, o, o.schema_file, stderr_w, stdin_override)
		if !sc_ok { return EXIT_USAGE, false, EXIT_OK, 0, true, true }
	}

	w := Par_Wave_State{
		osink = osink, stderr_w = stderr_w, alloc = alloc, lalloc = lalloc,
		ci_ptr = ci_ptr, ci_suite = "stury fmt --check", report_base_dir = report_base_dir,
		skip_cleanup = false if o.in_place else fast_exit, stop_on_usage = true,
	}
	wctx := Fmt_Wave_Ctx{
		o = o, sc_cache = sc_cache, stdin_override = stdin_override, base_sc = base_sc,
		has_rules = has_rules, cli_schema = cli_schema, shared_stdout = !o.check && !o.in_place && !o.diff_preview,
		ip_batch = ip_batch,
	}
	ops := Par_File_Wave_Ops(Fmt_File_Slot, Fmt_Wave_Ctx){
		destroy_slot = proc(_: ^Fmt_Wave_Ctx, s: ^Fmt_File_Slot) {
			in_place_stage_abort(&s.stage)
		},
		prepare_slot = proc(w: ^Par_Wave_State, c: ^Fmt_Wave_Ctx, s: ^Fmt_File_Slot, raw_path: string, _: int, usage_w: io.Writer) -> bool {
			s.io_fatal, s.io_err, s.changed, s.stage = false, .None, false, {}
			s.path, s.fpc = file_policy_ctx_resolve(c.o, raw_path, w.alloc)
			if c.has_rules && schema_table_without_schema(&s.fpc.opts, s.path, usage_w) { return false }
			sc_ok: bool
			s.sc, sc_ok = fmt_resolve_file_schema(&s.fpc.opts, c.sc_cache, s.path, c.cli_schema, nil if c.has_rules else c.base_sc, c.stdin_override, usage_w, w.alloc)
			if !sc_ok { return false }
			s.fpc.opts.threads = 1
			return true
		},
		run_slot = proc(w: ^Par_Wave_State, c: ^Fmt_Wave_Ctx, s: ^Fmt_File_Slot) {
			slot_osink: Out_Stream
			out_stream_init(&slot_osink, bytes.buffer_to_stream(&s.bufs.out_buf), false, false)
			slot_ci := &s.bufs.ci if w.ci_ptr != nil else nil
			s.local_docs, s.is_yaml_out = 0, false
			s.code, s.open_err, s.io_fatal = fmt_one_file(
				&s.fpc.opts, s.sc, s.path, c.stdin_override,
				&slot_osink, strings.to_writer(&s.bufs.err_sb),
				nil, false, &s.local_docs, w.lalloc,
				skip_release = false, changed = &s.changed, ci_rep = slot_ci,
				diff_alloc = w.lalloc, validate_schema = c.cli_schema,
				out_is_yaml = &s.is_yaml_out,
				ip_stage = &s.stage if c.o.in_place else nil,
			)
			if !out_stream_flush(&slot_osink) { s.io_fatal = true }
			s.io_err = slot_osink.io_err
		},
		pre_flush = proc(w: ^Par_Wave_State, c: ^Fmt_Wave_Ctx, s: ^Fmt_File_Slot) -> bool {
			if c.shared_stdout && s.is_yaml_out && c.par_docs_written > 0 && bytes.buffer_length(&s.bufs.out_buf) > 0 && !yaml_has_doc_start(bytes.buffer_to_bytes(&s.bufs.out_buf)) {
				if !out_stream_write(w.osink, transmute([]u8)string("---\n")) {
					w.fatal_code = report_stdout_error(w.stderr_w, w.osink.io_err)
					return false
				}
			}
			return true
		},
		on_drain = proc(w: ^Par_Wave_State, c: ^Fmt_Wave_Ctx, s: ^Fmt_File_Slot) -> bool {
			c.par_docs_written += s.local_docs
			if c.ip_batch != nil {
				if !in_place_batch_adopt(c.ip_batch, &s.stage) {
					w.fatal_code = EXIT_RUNTIME
					return false
				}
			}
			if s.io_fatal {
				w.fatal_code = report_stdout_error(w.stderr_w, s.io_err if s.io_err != .None else w.osink.io_err)
				return false
			}
			if s.changed { c.changed_count += 1 }
			return true
		},
	}

	par_file_wave_run(Fmt_File_Slot, paths, runner, &w, &wctx, ops)
	return w.fatal_code, w.has_open_err, w.worst, wctx.changed_count, w.handled, w.fatal_ret
}
