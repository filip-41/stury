package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:path/filepath"
import "core:strings"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/schema/model"
import "stury:lib/schema/schema"

@(private, optimization_mode = "favor_size")
report_schema_compare :: proc(o: ^Options, old, new: ^engine.Schema_Description, new_path: string, osink: ^Out_Stream, stderr_w: io.Writer, alloc: runtime.Allocator) -> int {
	c, err := schema.compare(old, new, {format_assert = o.format_assert}, alloc)
	if err != nil { fmt.wprintln(stderr_w, "stury: error: out of memory"); return EXIT_RUNTIME }
	defer schema.comparison_destroy(&c)

	back_ok := c.old_in_new.verdict == .Yes || (o.allow_unknown && c.old_in_new.verdict == .Unknown)
	fwd_ok := c.new_in_old.verdict == .Yes || (o.allow_unknown && c.new_in_old.verdict == .Unknown)
	proven := c.old_in_new.verdict == .Yes && c.new_in_old.verdict == .Yes
	exit_code := EXIT_FALSY
	switch o.compat {
	case .None:     exit_code = EXIT_OK if (proven && len(c.changes) == 0) else EXIT_FALSY
	case .Backward: exit_code = EXIT_OK if back_ok else EXIT_FALSY
	case .Forward:  exit_code = EXIT_OK if fwd_ok else EXIT_FALSY
	case .Full:     exit_code = EXIT_OK if (back_ok && fwd_ok) else EXIT_FALSY
	}

	as_json := o.report == .Ndjson
	if is_ci_report(o.report) {
		vb: Verb_Budget
		balloc := verb_budget_init(&vb, alloc, o.budget.memory)
		defer verb_budget_destroy(&vb)

		ci_rep: CI_Report
		ci_report_init(&ci_rep, balloc, "stury diff --compat")
		defer ci_report_destroy(&ci_rep)
		_ = ci_report_add_target(&ci_rep, new_path, "<schema>")
		if exit_code != EXIT_OK && !ci_record_compat_findings(&ci_rep, o, new_path, &c, alloc) {
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			return EXIT_RUNTIME
		}
		if ecode, eok := ci_report_finish_emit(&ci_rep, o.report, osink, stderr_w, alloc); !eok { return ecode }
		return exit_code
	}

	sb := strings.builder_make(alloc)
	defer strings.builder_destroy(&sb)
	for ch in c.changes {
		strings.builder_reset(&sb)
		os_txt, ns_txt := "none", "none"
		os_own, ns_own := false, false
		if ov, ok := ch.old.?; ok {
			if jt, jok := value_json_text(ov, alloc); jok { os_txt, os_own = jt, true }
		}
		if nv, ok := ch.new.?; ok {
			if jt, jok := value_json_text(nv, alloc); jok { ns_txt, ns_own = jt, true }
		}
		if as_json {
			strings.write_string(&sb, `{"path":`)
			write_steps(&sb, ch.path, true)
			strings.write_string(&sb, `,"keyword":`)
			write_json_escaped_string(&sb, ch.keyword)
			if os_own { fmt.sbprintf(&sb, ",\"old\":%s", os_txt) }
			if ns_own { fmt.sbprintf(&sb, ",\"new\":%s", ns_txt) }
			fmt.sbprintf(&sb, ",\"effect\":\"%v\"}\n", ch.effect)
		} else {
			write_steps(&sb, ch.path, false)
			fmt.sbprintf(&sb, "  %s: %s -> %s  %v\n", ch.keyword, os_txt, ns_txt, ch.effect)
		}
		if os_own { delete(os_txt, alloc) }
		if ns_own { delete(ns_txt, alloc) }
		if !out_stream_write(osink, transmute([]u8)strings.to_string(sb)) { return EXIT_USAGE }
	}
	if !print_inclusion(osink, &sb, as_json, "backward", c.old_in_new, "old", "new", alloc) ||
	   !print_inclusion(osink, &sb, as_json, "forward", c.new_in_old, "new", "old", alloc) {
		return EXIT_USAGE
	}
	return exit_code
}

// The compact JSON text of `v`, owned by the caller. False when `v` has no JSON spelling.
@(private, optimization_mode = "favor_size")
value_json_text :: proc(v: engine.Schema_Value, alloc: runtime.Allocator) -> (string, bool) {
	doc, ok := schema.value_document(v, alloc)
	if !ok { return "", false }
	defer tape.destroy_document(&doc)
	return json_text(&doc, alloc)
}

@(private, optimization_mode = "favor_size")
json_text :: proc(doc: ^tape.Document, alloc: runtime.Allocator) -> (string, bool) {
	text, _, err := engine.write(doc, engine.spec_of_id(.Json), {}, alloc)
	if err != nil {
		delete(text, alloc)
		return "", false
	}
	return string(text), true
}

@(private = "file", optimization_mode = "favor_size")
print_inclusion :: proc(osink: ^Out_Stream, sb: ^strings.Builder, as_json: bool, name: string, inc: schema.Inclusion, from, to: string, alloc: runtime.Allocator) -> bool {
	strings.builder_reset(sb)
	witness_doc := inc.witness
	witness, has_witness := "", len(witness_doc.nodes) > 0
	if has_witness {
		w, wok := json_text(&witness_doc, alloc)
		if !wok {
			has_witness = false
		} else {
			witness = w
		}
	}
	defer if has_witness { delete(witness, alloc) }
	if as_json {
		fmt.sbprintf(sb, "{{\"%s\":{{\"verdict\":\"%v\"", name, inc.verdict)
		if has_witness { fmt.sbprintf(sb, ",\"witness\":%s", witness) }
		if inc.reason != "" {
			strings.write_string(sb, `,"reason":`)
			write_json_escaped_string(sb, inc.reason)
		}
		strings.write_string(sb, "}}\n")
	} else {
		fmt.sbprintf(sb, "%s: %v", name, inc.verdict)
		if inc.verdict == .No {
			fmt.sbprintf(sb, ", %s passes %s and fails %s", witness, from, to)
		} else if inc.verdict == .Unknown && inc.reason != "" {
			fmt.sbprintf(sb, ", not proven at %s", inc.reason)
		}
		strings.write_byte(sb, '\n')
	}
	return out_stream_write(osink, transmute([]u8)strings.to_string(sb^))
}

// ---- `stury schema`

@(private, optimization_mode = "favor_size")
infer_one_desc :: proc(o: ^Options, path: string, stdin_override: Maybe([]u8), runner: ^tape.Runner, stderr_w: io.Writer, alloc: runtime.Allocator, xml_desc: ^engine.Schema_Description = nil, loaded_src: Maybe([]u8) = nil, xml_transcoded := false) -> (engine.Schema_Description, int) {
	inf := schema.Inferred{ranges = o.ranges}
	defer schema.inferred_destroy(&inf)
	if code := infer_file_into(&inf, o, path, stdin_override, runner, stderr_w, alloc, xml_desc, loaded_src, xml_transcoded); code != EXIT_OK {
		return {}, code
	}
	out, ierr := schema.inferred(&inf, alloc)
	return out, EXIT_OK if ierr == nil else EXIT_RUNTIME
}

@(private = "file", optimization_mode = "favor_size")
infer_file_into :: proc(inf: ^schema.Inferred, o: ^Options, raw_path: string, stdin_override: Maybe([]u8), runner: ^tape.Runner, stderr_w: io.Writer, alloc: runtime.Allocator, xml_desc: ^engine.Schema_Description = nil, loaded_src: Maybe([]u8) = nil, xml_transcoded := false, qw: ^Quarantine_Writer = nil, bad_cnt: ^int = nil) -> int {
	path, fpc := file_policy_ctx_resolve(o, raw_path, alloc)
	defer file_policy_ctx_destroy(&fpc)
	file_o := fpc.opts

	display := "<stdin>" if path == "-" else path
	explicit_spec := file_spec_is_explicit(&file_o, path, alloc)
	sp, fr := detect_file_spec(&file_o, path, alloc)
	se, ok_e := engine.entry_of_spec(sp)

	v: Input_View
	has_view := false
	src: []u8
	if ls, ok_ls := loaded_src.?; ok_ls {
		src = ls
	} else {
		rok: bool
		v, rok = read_input_view(path, stdin_override, stderr_w, alloc, max_memory = file_o.budget.memory, is_binary = entry_skips_magic_decomp(se), opts = &file_o, spec_hint = sp if explicit_spec else nil)
		if !rok { return EXIT_RUNTIME if v.data_err else EXIT_USAGE }
		has_view = true
		src = v.data
	}
	defer if has_view { input_view_release(&v) }
	if !explicit_spec {
		sp, fr, _ = resolve_input_spec(&file_o, path, src, alloc)
		se, ok_e = engine.entry_of_spec(sp)
	}

	eff_xml_desc := xml_desc
	local_xml_sc: ^schema.Compiled
	defer if local_xml_sc != nil { schema.destroy(local_xml_sc) }
	if eff_xml_desc == nil && ok_e && .Xml_Arrays in se.caps && file_o.xml_arrays == .Schema {
		if !check_xml_arrays_schema_binding(&file_o, sp, path, stderr_w) {
			return EXIT_USAGE
		}
		sc, _, sc_ok := compile_schema_file(&file_o, file_o.schema_file, stderr_w, alloc, stdin_override, strict_ddl_checks = false)
		if !sc_ok { return EXIT_USAGE }
		local_xml_sc = sc
		eff_xml_desc = sc.description
	}
	ro := read_opts_of(&file_o, sp, runner, xml_transcoded = v.transcoded if has_view else xml_transcoded)
	eff_fr := promote_single_framing(se, fr) if ok_e else fr
	if ok_e && fr == .Single && se.family == .Json {
		eff_fr = .Concatenated
	}
	no_snip := len(file_o.redact_paths) > 0
	if ok_e && !se.tabular && (eff_fr == .Lines || eff_fr == .Seq || eff_fr == .Concatenated) {
		it, ok := rec_loop_open(src, sp, eff_fr, ro, file_o.skip_bad, display, stderr_w, alloc, no_snippet = no_snip)
		if !ok { return EXIT_RUNTIME }
		defer rec_loop_close(&it)
		if file_o.slurp {
			tt: engine.Write_Token_Tape
			if terr := engine.token_tape_start(&tt, true, int(file_o.budget.depth), alloc); terr != nil {
				return EXIT_RUNTIME
			}
			defer engine.token_tape_drop(&tt)
			rec_no := i64(0)
			for rec, rinfo, err in rec_loop_next(&it) {
				rec_no += 1
				if err != nil {
					if file_o.skip_bad {
						_ = print_tape_error(stderr_w, display, err, src, sp, ignoring = true, no_snippet = no_snip)
						if qw != nil && qw.active {
							_ = quarantine_write_bad(qw, rec_no, display, err, rec, sp, alloc, src, 0)
						}
						if bad_cnt != nil { bad_cnt^ += 1 }
						continue
					}
					_ = print_tape_error(stderr_w, display, err, src, sp, no_snippet = no_snip)
					return EXIT_RUNTIME
				}
				doc, berr := engine.build(rec, sp, ro, alloc)
				if berr != nil {
					if file_o.skip_bad {
						_ = print_tape_error(stderr_w, display, berr, rec, sp, ignoring = true, place_src = src, place_off = rinfo.lo, no_snippet = no_snip)
						if qw != nil && qw.active {
							_ = quarantine_write_bad(qw, rec_no, display, berr, rec, sp, alloc, src, rinfo.lo)
						}
						if bad_cnt != nil { bad_cnt^ += 1 }
						continue
					}
					_ = print_tape_error(stderr_w, display, berr, rec, sp, false, src, rinfo.lo, no_snippet = no_snip)
					return EXIT_RUNTIME
				}
				terr := engine.tokens_of(&doc, tape.ROOT, &tt, engine.token_tape_take, alloc)
				tape.destroy_document(&doc)
				if terr != nil { return EXIT_RUNTIME }
			}
			if it.tail_err != nil { return EXIT_RUNTIME }
			if !engine.token_tape_done(&tt) { return EXIT_RUNTIME }
			tdoc, derr := engine.token_tape_document(&tt)
			if derr != nil { return EXIT_RUNTIME }
			return EXIT_OK if schema.infer_document(inf, &tdoc, tape.ROOT, alloc) == nil else EXIT_RUNTIME
		}
		rec_no := i64(0)
		for rec, rinfo, err in rec_loop_next(&it) {
			rec_no += 1
			if err != nil {
				if file_o.skip_bad {
					_ = print_tape_error(stderr_w, display, err, src, sp, ignoring = true, no_snippet = no_snip)
					if qw != nil && qw.active {
						_ = quarantine_write_bad(qw, rec_no, display, err, rec, sp, alloc, src, 0)
					}
					if bad_cnt != nil { bad_cnt^ += 1 }
					continue
				}
				_ = print_tape_error(stderr_w, display, err, src, sp, no_snippet = no_snip)
				return EXIT_RUNTIME
			}
			doc, berr := engine.build(rec, sp, ro, alloc)
			if berr != nil {
				if file_o.skip_bad {
					_ = print_tape_error(stderr_w, display, berr, rec, sp, ignoring = true, place_src = src, place_off = rinfo.lo, no_snippet = no_snip)
					if qw != nil && qw.active {
						_ = quarantine_write_bad(qw, rec_no, display, berr, rec, sp, alloc, src, rinfo.lo)
					}
					if bad_cnt != nil { bad_cnt^ += 1 }
					continue
				}
				_ = print_tape_error(stderr_w, display, berr, rec, sp, false, src, rinfo.lo, no_snippet = no_snip)
				return EXIT_RUNTIME
			}
			ierr := schema.infer_document(inf, &doc, tape.ROOT, alloc)
			tape.destroy_document(&doc)
			if ierr != nil { return EXIT_RUNTIME }
		}
		return EXIT_OK if it.tail_err == nil else EXIT_RUNTIME
	}
	doc, berr := engine.build(src, sp, ro, alloc)
	if berr != nil { _ = print_tape_error(stderr_w, display, berr, src, sp, no_snippet = no_snip); return EXIT_RUNTIME }
	defer tape.destroy_document(&doc)
	if ok_e && .Xml_Arrays in se.caps && file_o.xml_arrays == .Schema && eff_xml_desc != nil {
		if nerr := engine.apply_xml_arrays(&doc, .Schema, eff_xml_desc, alloc); nerr != nil {
			_ = print_tape_error(stderr_w, display, nerr, src, sp, no_snippet = no_snip)
			return EXIT_RUNTIME
		}
	}
	if file_o.with_attrs && doc.format != nil && .Attribute in doc.format.facts {
		if aerr := engine.materialize_attrs(&doc, alloc); aerr != nil {
			_ = print_tape_error(stderr_w, display, aerr, src, sp, no_snippet = no_snip)
			return EXIT_RUNTIME
		}
	}
	if file_o.records && len(doc.nodes) > 0 && doc.nodes[tape.ROOT].kind == .Array {
		cur := tape.Node_Index(tape.ROOT) + 1
		end := tape.node_after(&doc, tape.ROOT)
		for cur < end {
			if ierr := schema.infer_document(inf, &doc, cur, alloc); ierr != nil {
				return EXIT_RUNTIME
			}
			cur = tape.node_after(&doc, cur)
		}
		return EXIT_OK
	}
	return EXIT_OK if schema.infer_document(inf, &doc, tape.ROOT, alloc) == nil else EXIT_RUNTIME
}

// Writes schema document `doc` as the output format asks, or as JSON spelled by `json_opts` for none. `ind` is the indent
// of another format's text. `formatted_ok` is false when the document cannot be spelled that way, and `io_ok` when
// the output failed.
@(private = "file", optimization_mode = "favor_size")
emit_schema_doc :: proc(osink: ^Out_Stream, doc: ^tape.Document, o: ^Options, json_opts: engine.Write_Options, ind: i8, alloc: runtime.Allocator) -> (formatted_ok, io_ok: bool) {
	if o.to_render != .None {
		ft, werr := write_doc_render(doc, o.to_render, {sort_keys = o.sort_keys, compact = o.compact, no_header = o.dsv_out.no_header}, alloc)
		if werr != nil { return false, true }
		defer delete(ft, alloc)
		return true, out_stream_bytes_nl(osink, ft)
	}
	to, wopts := engine.spec_of_id(.Json), json_opts
	if o.has_to && !(o.to_spec == engine.spec_of_id(.Json) && o.to_framing == .Single) {
		to, wopts = o.to_spec, make_write_opts(o, o.to_spec, ind)
	}
	ft, _, ferr := engine.write(doc, to, wopts, alloc)
	if ferr != nil { return false, true }
	defer delete(ft, alloc)
	to_e, _ := engine.entry_of_spec(to)
	if to_e.binary {
		return true, out_stream_bytes(osink, ft)
	}
	if o.has_to && o.to_framing == .Seq {
		rs := [1]u8{0x1e}
		if !out_stream_write(osink, rs[:]) { return true, false }
	}
	return true, out_stream_bytes_nl(osink, ft)
}

@(private, optimization_mode = "favor_size")
run_schema :: proc(o: ^Options, stdin_override: Maybe([]u8), stdout_w, stderr_w: io.Writer, runner: ^tape.Runner, alloc: runtime.Allocator, rctx: ^Run_Ctx = nil) -> int {
	fast_exit := rctx_fast_exit(rctx)
	osink: Out_Stream
	out_stream_init_stdout(&osink, stdout_w, o, rctx)
	switch o.schema_verb {
	case .None:
		fmt.wprintln(stderr_w, "stury: schema takes infer, sample, odin, check, or diff")
		return EXIT_USAGE
	case .Check:
		return run_check(o, stdin_override, stdout_w, stderr_w, runner, alloc, rctx)
	case .Diff:
		if !o.diff_shape && o.old_schema == "" && o.new_schema == "" {
			o.schema_diff_mode = true
		}
		return run_diff(o, stdin_override, stdout_w, stderr_w, runner, alloc, rctx)
	case .Infer:
		inf := schema.Inferred{ranges = o.ranges}
		defer if !fast_exit { schema.inferred_destroy(&inf) }
		paths := input_paths_or_stdin(o)
		qw: Quarantine_Writer
		if o.quarantine != "" {
			if !quarantine_open(&qw, o.quarantine, stderr_w, alloc, redact = len(o.redact_paths) > 0) { return EXIT_USAGE }
		}
		defer if qw.active { quarantine_close(&qw, stderr_w) }
		has_open_err, has_fault := false, false
		total_bad := 0
		for p in paths {
			if walk_report_unlisted(o, p, stderr_w) {
				has_open_err = true
				continue
			}
			if code := infer_file_into(&inf, o, p, stdin_override, runner, stderr_w, alloc, qw = &qw, bad_cnt = &total_bad); code != EXIT_OK {
				if code == EXIT_USAGE {
					has_open_err = true
				} else {
					has_fault = true
				}
			}
		}
		if total_bad > 0 && stderr_w.procedure != nil {
			fmt.wprintf(stderr_w, "stury: %d bad record%s skipped\n", total_bad, "" if total_bad == 1 else "s")
		}
		if has_open_err || qw.write_failed { return EXIT_USAGE }
		if has_fault { return EXIT_RUNTIME }
		desc, ierr := schema.inferred(&inf, alloc)
		if ierr != nil { return EXIT_RUNTIME }
		defer if !fast_exit { engine.destroy_schema_description(&desc) }
		jopts := engine.Write_Options{indent = 0 if o.compact else u8(max(o.indent, 0)), tab = o.tab && !o.compact, sort_keys = o.sort_keys, ascii = o.ascii}
		sdoc, werr := schema.write_schema(&desc, alloc)
		if werr.kind != .None {
			fmt.wprintf(stderr_w, "stury: error: %s\n", werr.message)
			schema.error_destroy(&werr)
			return EXIT_RUNTIME
		}
		defer if !fast_exit { tape.destroy_document(&sdoc) }
		fok, iok := emit_schema_doc(&osink, &sdoc, o, jopts, i8(jopts.indent), alloc)
		if !fok { fmt.wprintln(stderr_w, "stury: error formatting inferred schema"); return EXIT_RUNTIME }
		if !iok || !out_stream_flush(&osink) {
			return report_stdout_error(stderr_w, osink.io_err)
		}
		if total_bad > 0 {
			rctx_set_commit_on_skip_bad(rctx)
			return EXIT_RUNTIME
		}
		return EXIT_OK
	case .Sample, .Odin:
		verb_name := "sample" if o.schema_verb == .Sample else "odin"
		if len(o.files) == 1 && o.schema_file != "" {
			fmt.wprintf(stderr_w, "stury: schema %s takes a positional schema file or --schema, not both\n", verb_name)
			return EXIT_USAGE
		}
		spath := o.files[0] if len(o.files) == 1 else o.schema_file
		if spath == "" || len(o.files) > 1 {
			fmt.wprintf(stderr_w, "stury: schema %s takes one schema file\n", verb_name)
			return EXIT_USAGE
		}
		sc, _, ok := compile_schema_file(o, spath, stderr_w, alloc, stdin_override, strict_ddl_checks = false)
		if !ok { return EXIT_USAGE }
		defer if !fast_exit { schema.destroy(sc) }

		if o.schema_verb == .Sample {
			sopts := schema.Sample_Options{seed = o.seed, count = o.count if o.count > 0 else 1, invalid = o.invalid, format_assert = o.format_assert, comments = o.comments}
			to_is_yaml := false
			if o.has_to && o.to_render == .None {
				if te, tok := engine.entry_of_spec(o.to_spec); tok {
					if te.family == .Yaml { to_is_yaml = true }
					if sopts.count > 1 && (.Single_Doc_Write in te.caps || .Columnar_Buffered_Write in te.caps || te.tabular) {
						fmt.wprintf(stderr_w, "stury: error: schema sample --count %d cannot emit multiple %s documents; use --count 1 or a multi-document format\n", sopts.count, o.to_name)
						return EXIT_USAGE
					}
				}
			}
			SOut :: struct { osink: ^Out_Stream, stderr_w: io.Writer, o: ^Options, json_opts: engine.Write_Options, alloc: runtime.Allocator, is_yaml: bool, emitted: int, fmt_failed: bool }
			sout := SOut{
				osink = &osink, stderr_w = stderr_w, o = o, alloc = alloc, is_yaml = to_is_yaml,
				json_opts = {indent = u8(max(o.indent, 0)) if o.indent_set && !o.compact else 0, tab = o.tab && !o.compact, sort_keys = o.sort_keys, ascii = o.ascii},
			}
			serr := schema.sample_each(sc.description, sopts, proc(doc: ^tape.Document, user: rawptr) {
				so := (^SOut)(user)
				if so.osink.failed || so.fmt_failed { return }
				if so.is_yaml && so.emitted > 0 {
					if !out_stream_write(so.osink, transmute([]u8)string("---\n")) { return }
				}
				if fok, _ := emit_schema_doc(so.osink, doc, so.o, so.json_opts, so.o.indent if so.o.indent_set else 0, so.alloc); !fok {
					so.fmt_failed = true
					return
				}
				so.emitted += 1
			}, &sout, alloc)
			if osink.failed || !out_stream_flush(&osink) { return report_stdout_error(stderr_w, osink.io_err) }
			if sout.fmt_failed {
				fmt.wprintf(stderr_w, "stury: error: schema sample %s: generated value cannot be formatted as %s\n", spath, o.to_name)
				return EXIT_RUNTIME
			}
			if serr.kind != .None {
				fmt.wprintf(stderr_w, "stury: error: schema sample %s: %s\n", spath, serr.message)
				schema.error_destroy(&serr)
				return EXIT_FALSY
			}
			return EXIT_OK
		}
		pkg: string
		if o.schema_package != "" {
			pkg = strings.clone(o.schema_package, alloc)
		} else {
			perr: runtime.Allocator_Error
			pkg, perr = model.default_package_name(filepath.short_stem(spath), alloc)
			if perr != nil {
				fmt.wprintln(stderr_w, "stury: error: out of memory")
				return EXIT_RUNTIME
			}
		}
		defer delete(pkg, alloc)
		src, oerr := model.write_odin(sc.description, pkg, o.format_assert, alloc)
		if oerr != nil {
			me, is_model := oerr.(model.Model_Error)
			if is_model {
				if me.operand != "" && me.want.text != "" {
					fmt.wprintf(stderr_w, "stury: error: schema odin %s: %s %s\n", spath, me.operand, me.want.text)
				} else if me.operand != "" || me.want.text != "" {
					fmt.wprintf(stderr_w, "stury: error: schema odin %s: %s\n", spath, me.operand if me.operand != "" else me.want.text)
				} else {
					fmt.wprintf(stderr_w, "stury: error: schema odin %s: %v\n", spath, me.kind)
				}
			} else {
				fmt.wprintf(stderr_w, "stury: error: schema odin %s: %v\n", spath, oerr)
			}
			model.error_destroy(oerr, alloc)
			return EXIT_FALSY
		}
		defer delete(src, alloc)
		return report_stdout_error(stderr_w, osink.io_err) if (!out_stream_bytes(&osink, transmute([]u8)src) || !out_stream_flush(&osink)) else EXIT_OK
	}
	return EXIT_USAGE
}
