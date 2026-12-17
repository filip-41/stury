package cli

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:io"
import "core:strings"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/schema/schema"

@(private)
commit_file_output :: proc(
	o: ^Options,
	path, display: string,
	orig, data: []u8,
	check_msg: string,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	changed: ^bool = nil,
	ci_rep: ^CI_Report = nil,
	ci_rule_id := "",
	ci_rule_name := "",
	is_binary := false,
	iv: ^Input_View = nil,
	ip: In_Place_Target = {},
) -> int {
	switch {
	case o.check:
		if !bytes.equal(data, orig) {
			if changed != nil { changed^ = true }
			if ci_rep != nil {
				_ = ci_record_check_diff(ci_rep, ci_rule_id, ci_rule_name, path, display, check_msg, orig, data, is_binary, alloc)
			} else {
				fmt.wprintf(stderr_w, "stury: %s %s\n", display, check_msg)
			}
			return EXIT_FALSY
		}
	case o.in_place:
		in_comp := iv.compressed if iv != nil else .None
		in_enc := iv.orig_encoding if iv != nil else .Auto
		in_had_bom := iv.orig_had_bom if iv != nil else false
		pre_digest := iv.pre_digest if iv != nil else {}
		has_pre_digest := iv.has_pre_digest if iv != nil else false
		out_comp := compress_mode_to_kind(o.compress)
		if o.compress == .Auto && (in_comp == .Gzip || in_comp == .Zstd || in_comp == .Lz4) {
			out_comp = in_comp
		}
		if in_comp != .None && out_comp == .None && o.decompress != .None {
			fmt.wprintf(stderr_w, "stury: error: %s: refusing to overwrite compressed (%s) file with uncompressed output\n", path, engine.compression_name(in_comp))
			return EXIT_RUNTIME
		}
		need_write := !bytes.equal(data, orig) || (o.compress != .None && o.compress != .Auto && out_comp != in_comp)
		if need_write {
			payload := data
			enc_buf: []u8
			if !is_binary && in_enc != .Auto && (in_enc != .Utf_8 || in_had_bom) {
				eb, eerr := engine.transcode_from_utf8(data, in_enc, in_had_bom, alloc)
				if eerr.kind != .None {
					fmt.wprintf(stderr_w, "stury: error: %s: output cannot be encoded as %s\n", path, engine.encoding_name(in_enc))
					return EXIT_RUNTIME
				}
				enc_buf = eb
				payload = enc_buf
			}
			defer delete(enc_buf, alloc)
			write_data := payload
			comp_buf: []u8
			if out_comp != .None {
				cb, cerr := engine.compress_bytes(out_comp, payload, compress_opts_of(o, out_comp), alloc)
				if cerr != .None {
					fmt.wprintf(stderr_w, "stury: error: Could not compress %s (%s)\n", path, engine.compression_name(out_comp))
					return EXIT_RUNTIME
				}
				comp_buf = cb
				write_data = comp_buf
			}
			defer delete(comp_buf, alloc)
			if ip.batch != nil {
				if !in_place_batch_stage(ip.batch, path, write_data, pre_digest, has_pre_digest, stderr_w) {
					return EXIT_USAGE
				}
			} else if ip.stage != nil {
				if err := in_place_stage_write(ip.stage, path, write_data, pre_digest, has_pre_digest, alloc); err != nil {
					fmt.wprintf(stderr_w, "stury: error: Could not write %s: %s\n", path, format_os_error(err))
					return EXIT_USAGE
				}
			}
			if changed != nil { changed^ = true }
		} else {
			if ip.batch != nil {
				if !in_place_batch_note_unchanged(ip.batch, path, pre_digest, has_pre_digest, stderr_w) {
					return EXIT_RUNTIME
				}
			} else if ip.stage != nil {
				if !in_place_stage_unchanged(ip.stage, path, pre_digest, has_pre_digest, stderr_w, alloc) {
					return EXIT_RUNTIME
				}
			}
		}
	case !o.diff_preview:
		if !out_stream_bytes(osink, data) { return EXIT_USAGE }
	}
	return EXIT_OK
}

@(private, optimization_mode = "favor_size")
report_format_error :: proc(
	ferr: engine.Format_Error,
	display: string,
	src: []u8,
	sp: engine.Spec,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	place_src: []u8 = nil,
	place_off: u64 = 0,
	to_sp: engine.Spec = nil,
	ro: tape.Options = {},
	ci_rep: ^CI_Report = nil,
	no_snippet := false,
	ref_doc: ^tape.Document = nil,
	ref_root := tape.ROOT,
	line_offset: i64 = 0,
	col_offset: i64 = 0,
) -> int {
	switch err in ferr {
	case tape.Error:
		if ci_rep != nil {
			_ = ci_record_tape_error(ci_rep, display, err, src, sp, place_src, place_off, no_snippet = no_snippet, line_offset = line_offset, col_offset = col_offset)
			return EXIT_RUNTIME
		}
		return print_tape_error(stderr_w, display, err, src, sp, false, place_src, place_off, no_snippet = no_snippet, line_offset = line_offset, col_offset = col_offset)
	case engine.Write_Error:
		if ioe, is_io := err.(io.Error); is_io {
			if osink != nil {
				osink.failed, osink.io_err = true, ioe
				return EXIT_USAGE
			}
			fmt.wprintf(stderr_w, "stury: error (%s): I/O error: %v\n", display, ioe)
			return EXIT_RUNTIME
		}
		msg: string
		if _, is_ref := err.(engine.Write_Refused); is_ref {
			if ref_doc != nil {
				msg = write_error_string_ctx(err, ref_doc, to_sp, alloc, ref_root)
			} else if sp != nil && len(src) > 0 {
				if doc, berr := engine.build(src, sp, ro, alloc); berr == nil {
					defer tape.destroy_document(&doc)
					msg = write_error_string_ctx(err, &doc, to_sp, alloc)
				}
			}
		}
		if msg == "" {
			msg = write_error_string_ctx(err, nil, to_sp, alloc)
		}
		if ci_rep != nil {
			_ = ci_report_push(ci_rep, {
				code       = "fmt.error",
				rule_name  = "Format write error",
				level      = .Error,
				file       = display,
				detail_key = msg,
				message    = msg,
				exit_code  = EXIT_RUNTIME,
			})
		} else {
			fmt.wprintf(stderr_w, "stury: error (%s): %s\n", display, msg)
		}
		delete(msg, alloc)
		return EXIT_RUNTIME
	}
	return EXIT_RUNTIME
}

@(private)
write_doc_line :: proc(osink: ^Out_Stream, doc: ^tape.Document, sp: engine.Spec, wopts: engine.Write_Options, alloc: runtime.Allocator) -> bool {
	if _, err := engine.write_to(out_stream_writer(osink), doc, sp, wopts, alloc); err != nil {
		if ioe, is_io := err.(io.Error); is_io {
			osink.failed, osink.io_err = true, ioe
		}
		return false
	}
	nl := [1]u8{'\n'}
	return out_stream_write(osink, nl[:])
}

// ---- Multi-file parallel wave helpers

@(private)
paths_contain_stdin :: proc "contextless" (paths: []string) -> bool {
	for p in paths {
		if p == "-" { return true }
	}
	return false
}

@(private)
Par_File_Buffers :: struct {
	out_buf: bytes.Buffer,
	err_sb:  strings.Builder,
	ci:      CI_Report,
	has_ci:  bool,
}

@(private)
par_file_buffers_init :: proc(b: ^Par_File_Buffers, lalloc: runtime.Allocator, ci_proto: ^CI_Report, suite_name, base_dir: string, ci_alloc := runtime.Allocator{}) {
	bytes.buffer_init_allocator(&b.out_buf, 0, 0, lalloc)
	b.err_sb = strings.builder_make(lalloc)
	if ci_proto != nil {
		b.has_ci = true
		ci_report_init(&b.ci, ci_alloc if ci_alloc.procedure != nil else lalloc, suite_name, base_dir)
		b.ci.keep_snippets = ci_proto.keep_snippets
	}
}

@(private)
par_file_buffers_reset :: proc(b: ^Par_File_Buffers) {
	bytes.buffer_reset(&b.out_buf)
	strings.builder_reset(&b.err_sb)
	if b.has_ci { ci_report_reset(&b.ci) }
}

@(private)
par_file_buffers_destroy :: proc(b: ^Par_File_Buffers) {
	bytes.buffer_destroy(&b.out_buf)
	strings.builder_destroy(&b.err_sb)
	if b.has_ci { ci_report_destroy(&b.ci) }
}

// Flushes one wave slot's buffered stdout and stderr in order on the coordinator thread.
// Returns `false` if writing to `osink` failed.
@(private)
par_file_buffers_flush_io :: proc(b: ^Par_File_Buffers, osink: ^Out_Stream, stderr_w: io.Writer) -> bool {
	if bytes.buffer_length(&b.out_buf) > 0 {
		if !out_stream_write(osink, bytes.buffer_to_bytes(&b.out_buf)) {
			return false
		}
	}
	if strings.builder_len(b.err_sb) > 0 && stderr_w.procedure != nil {
		_, _ = io.write_string(stderr_w, strings.to_string(b.err_sb))
	}
	return true
}

@(private)
par_file_buffers_merge_ci :: proc(b: ^Par_File_Buffers, ci_ptr: ^CI_Report, path: string) -> bool {
	if ci_ptr == nil { return true }
	if len(b.ci.findings) > 0 || b.ci.oom {
		_ = ci_report_merge(ci_ptr, &b.ci)
	}
	_ = ci_report_add_target(ci_ptr, path, "<stdin>")
	return !ci_ptr.oom
}

@(private)
Par_File_Slot :: struct {
	bufs:     Par_File_Buffers,
	fpc:      File_Policy_Ctx,
	path:     string,
	code:     int,
	open_err: bool,
}

@(private)
Par_Wave_State :: struct {
	osink:           ^Out_Stream,
	stderr_w:        io.Writer,
	alloc, lalloc:   runtime.Allocator,
	ci_ptr:          ^CI_Report,
	ci_suite:        string,
	report_base_dir: string,
	skip_cleanup:    bool,
	stop_on_usage:   bool,
	fatal_code:      int,
	has_open_err:    bool,
	worst:           int,
	handled:         bool,
	fatal_ret:       bool,
}

@(private)
Par_File_Wave_Ops :: struct($Slot, $Ctx: typeid) {
	init_slot:    proc(w: ^Par_Wave_State, ctx: ^Ctx, s: ^Slot) -> bool,
	destroy_slot: proc(ctx: ^Ctx, s: ^Slot),
	prepare_slot: proc(w: ^Par_Wave_State, ctx: ^Ctx, s: ^Slot, raw_path: string, file_idx: int, usage_w: io.Writer) -> bool,
	run_slot:     proc(w: ^Par_Wave_State, ctx: ^Ctx, s: ^Slot),
	pre_flush:    proc(w: ^Par_Wave_State, ctx: ^Ctx, s: ^Slot) -> bool,
	on_drain:     proc(w: ^Par_Wave_State, ctx: ^Ctx, s: ^Slot) -> bool,
}

// Generic multi-file parallel wave driver: allocates up to `wave_cap` reusable slots,
// prepares each wave sequentially on the coordinator thread, runs `fan_each` over ready
// slots, drains outputs/CI in deterministic file order, and flushes deferred usage errors
// only after draining any preceding slots in a partial wave.
@(private)
par_file_wave_run :: proc($Slot: typeid, paths: []string, runner: ^tape.Runner, w: ^Par_Wave_State, ctx: ^$Ctx, ops: Par_File_Wave_Ops(Slot, Ctx)) {
	wave_cap := min(len(paths), (runner.threads + 1) * 4)
	if wave_cap < 2 { return }
	slots, serr := make([]Slot, wave_cap, w.lalloc)
	if serr != nil { return }

	destroy_n :: proc(slots: []Slot, n: int, ctx: ^Ctx, destroy_slot: proc(ctx: ^Ctx, s: ^Slot), lalloc: runtime.Allocator) {
		for i in 0 ..< n {
			if destroy_slot != nil { destroy_slot(ctx, &slots[i]) }
			file_policy_ctx_destroy(&slots[i].fpc)
			par_file_buffers_destroy(&slots[i].bufs)
		}
		delete(slots, lalloc)
	}

	inited := 0
	for k in 0 ..< wave_cap {
		s := &slots[k]
		par_file_buffers_init(&s.bufs, w.lalloc, w.ci_ptr, w.ci_suite, w.report_base_dir)
		if ops.init_slot != nil && !ops.init_slot(w, ctx, s) {
			par_file_buffers_destroy(&s.bufs)
			destroy_n(slots, inited, ctx, ops.destroy_slot, w.lalloc)
			return
		}
		inited += 1
	}
	defer if !w.skip_cleanup { destroy_n(slots, inited, ctx, ops.destroy_slot, w.lalloc) }

	w.handled = true
	Wave_Job :: struct { w: ^Par_Wave_State, ctx: ^Ctx, slots: []Slot, run: proc(w: ^Par_Wave_State, ctx: ^Ctx, s: ^Slot) }
	fan_cb :: proc(arg: rawptr, k: int) { j := (^Wave_Job)(arg); j.run(j.w, j.ctx, &j.slots[k]) }
	job := Wave_Job{w = w, ctx = ctx, slots = slots, run = ops.run_slot}

	usage_sb := strings.builder_make(w.alloc)
	defer strings.builder_destroy(&usage_sb)
	usage_w := strings.to_writer(&usage_sb)

	for base := 0; base < len(paths); base += wave_cap {
		if w.ci_ptr != nil && w.ci_ptr.oom { break }
		wave_n := min(len(paths) - base, wave_cap)
		run_n, usage_failed := wave_n, false
		strings.builder_reset(&usage_sb)
		for k in 0 ..< wave_n {
			s := &slots[k]
			file_policy_ctx_destroy(&s.fpc)
			par_file_buffers_reset(&s.bufs)
			s.code, s.open_err = EXIT_OK, false
			if !ops.prepare_slot(w, ctx, s, paths[base + k], base + k, usage_w) {
				run_n, usage_failed = k, true
				break
			}
		}
		if run_n > 0 { tape.fan_each(runner, run_n, fan_cb, &job) }

		for k in 0 ..< run_n {
			s := &slots[k]
			if ops.pre_flush != nil && !ops.pre_flush(w, ctx, s) { w.fatal_ret = true; return }
			if !par_file_buffers_flush_io(&s.bufs, w.osink, w.stderr_w) {
				w.fatal_code = report_out_stream_error(w.osink, w.stderr_w)
				w.fatal_ret = true
				return
			}
			if ops.on_drain != nil && !ops.on_drain(w, ctx, s) { w.fatal_ret = true; return }
			if s.open_err {
				w.has_open_err = true
				if w.stop_on_usage { continue }
			}
			if !par_file_buffers_merge_ci(&s.bufs, w.ci_ptr, s.path) { break }
			w.worst = max(w.worst, s.code)
			if w.stop_on_usage && s.code == EXIT_USAGE { w.fatal_code = EXIT_USAGE; w.fatal_ret = true; return }
		}
		if usage_failed {
			if strings.builder_len(usage_sb) > 0 && w.stderr_w.procedure != nil {
				_, _ = io.write_string(w.stderr_w, strings.to_string(usage_sb))
			}
			w.fatal_code = EXIT_USAGE
			w.fatal_ret = true
			return
		}
	}
}

// ---- Shared verb prologue helpers

@(private, rodata)
STDIN_FALLBACK_PATHS := [1]string{"-"}

@(private)
input_paths_or_stdin :: proc "contextless" (o: ^Options, allow_empty := false) -> []string {
	return o.files[:] if (len(o.files) > 0 || o.walked || allow_empty) else STDIN_FALLBACK_PATHS[:]
}

// Optional `--max-memory` wrapper around an allocator; must be initialized in place via pointer
// because `alloc.data` points to `guard`.
@(private)
Verb_Budget :: struct { guard: Locked_Allocator, alloc: runtime.Allocator, active: bool }

@(private)
verb_budget_init :: proc(vb: ^Verb_Budget, alloc: runtime.Allocator, memory_limit: u64) -> runtime.Allocator {
	vb^ = {alloc = alloc}
	if memory_limit > 0 {
		vb.alloc = locked_allocator_of(&vb.guard, alloc, memory_limit)
		vb.active = true
	}
	return vb.alloc
}

@(private)
verb_budget_destroy :: proc(vb: ^Verb_Budget, skip := false) {
	if vb != nil && vb.active && !skip { locked_allocator_destroy(&vb.guard); vb.active = false }
}

// Combined budget + report base directory + optional CI_Report prologue with exact reverse teardown.
@(private)
Verb_CI_Ctx :: struct { budget: Verb_Budget, base_dir: string, base_dir_alloc: runtime.Allocator, ci: CI_Report, use_ci: bool }

@(private)
verb_ci_ctx_init :: proc(c: ^Verb_CI_Ctx, o: ^Options, enable_ci: bool, suite_name: string, stderr_w: io.Writer, alloc: runtime.Allocator) -> (ci_ptr: ^CI_Report, ok: bool) {
	c^ = {base_dir_alloc = alloc}
	balloc := verb_budget_init(&c.budget, alloc, o.budget.memory)
	base_dir, bd_ok := resolve_report_base_dir(o, "", stderr_w, alloc)
	if !bd_ok { verb_budget_destroy(&c.budget); return nil, false }
	c.base_dir, c.use_ci = base_dir, enable_ci
	if enable_ci {
		ci_report_init(&c.ci, balloc, suite_name, c.base_dir)
		return &c.ci, true
	}
	return nil, true
}

@(private)
verb_ci_ctx_destroy :: proc(c: ^Verb_CI_Ctx, skip := false) {
	if c == nil || skip { return }
	if c.use_ci { ci_report_destroy(&c.ci) }
	if c.base_dir != "" { delete(c.base_dir, c.base_dir_alloc) }
	verb_budget_destroy(&c.budget)
	c^ = {}
}

@(private, optimization_mode = "favor_size")
apply_sheet_table_opt :: proc(eff_o: ^Options, o: ^Options, sc: ^schema.Compiled, e: engine.Format_Entry, stderr_w: io.Writer) -> bool {
	if o.schema_table == "" || o.schema_file != "" || sc != nil { return true }
	if e.family != .Sheet {
		fmt.wprintln(stderr_w, "stury: --table requires --schema <file> with a SQL DDL schema")
		return false
	}
	if eff_o.sheet_in.sheet != "" && eff_o.sheet_in.selector != .Table {
		fmt.wprintln(stderr_w, "stury: --table cannot be combined with --sheet, --range, or --defined-name")
		return false
	}
	if eff_o.sheet_in.all_sheets {
		fmt.wprintln(stderr_w, "stury: --table and --all-sheets are mutually exclusive")
		return false
	}
	eff_o.sheet_in.sheet = o.schema_table
	eff_o.sheet_in.selector = .Table
	eff_o.schema_table = ""
	return true
}

@(private, optimization_mode = "favor_size")
par_prepare_base_schema :: proc(
	o: ^Options,
	sc_cache: ^Schema_Cache,
	has_rules, enable_schema: bool,
	stdin_override: Maybe([]u8),
	stderr_w: io.Writer,
) -> (base_sc: ^schema.Compiled, ok: bool) {
	if has_rules || !enable_schema || o.schema_file == "" { return nil, true }
	if is_ddl_schema_path(o.schema_file) || o.schema_file == "-" || o.schema_table != "" { return nil, true }
	return schema_cache_get(sc_cache, o, o.schema_file, stderr_w, stdin_override)
}

@(private, optimization_mode = "favor_size")
preflight_schema_cache :: proc(sc_cache: ^Schema_Cache, o: ^Options, paths: []string, stdin_override: Maybe([]u8), stderr_w: io.Writer, alloc: runtime.Allocator, strict_ddl_checks := true) -> bool {
	if o.schema_table != "" && o.schema_file == "" && !has_project_rules(o) {
		may_probe_sheet := len(paths) == 0 && !o.has_from
		for fp in paths {
			if !file_spec_is_explicit(o, fp, alloc) { may_probe_sheet = true; break }
		}
		if !may_probe_sheet {
			fmt.wprintln(stderr_w, "stury: --table requires --schema <file> with a SQL DDL schema")
			return false
		}
	}
	if o.schema_file != "" {
		pre_o := o^
		pre_o.schema_as_array = schema_array_for_file(&pre_o, paths[0] if len(paths) > 0 else "-", alloc)
		if _, ok := schema_cache_get(sc_cache, &pre_o, o.schema_file, stderr_w, stdin_override, strict_ddl_checks = strict_ddl_checks); !ok { return false }
	}
	return true
}
