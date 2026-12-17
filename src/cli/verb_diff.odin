package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import base_sort "stury:lib/base/sort"
import "core:strings"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:lib/schema/model"
import "stury:lib/schema/schema"

// Structural and schema diffing (`stury diff`).

@(private)
Diff_Doc :: struct {
	doc:      tape.Document,
	tt:       engine.Write_Token_Tape,
	using_tt: bool,
}

@(private, optimization_mode = "favor_size")
diff_doc_destroy :: proc(d: ^Diff_Doc) {
	if d.using_tt { engine.token_tape_drop(&d.tt) } else { tape.destroy_document(&d.doc) }
}

@(private)
SHEET_FRAG_CONFLICT_MSG :: "cannot combine a path#sheet fragment with --sheet, --all-sheets, --table, --range, or --defined-name"

@(private = "file", optimization_mode = "favor_size")
collect_record_stream :: proc(
	src: []u8,
	sp: engine.Spec,
	fr: engine.Framing,
	ro: tape.Options,
	alloc: runtime.Allocator,
	tt: ^engine.Write_Token_Tape,
	docs: ^[dynamic]tape.Document,
	display := "",
	stderr_w: io.Writer = {},
	no_snippet := false,
	min_docs := 0,
	err_out: ^tape.Error = nil,
	err_src_out: ^[]u8 = nil,
) -> (cnt: int, ok: bool) {
	it, iok := rec_loop_open(src, sp, fr, ro, false, display, stderr_w, alloc, no_snippet = no_snippet)
	if !iok {
		if err_out != nil { err_out^ = it.open_err }
		if err_src_out != nil { err_src_out^ = src }
		return 0, false
	}
	defer rec_loop_close(&it)
	for rec, rinfo, err in rec_loop_next(&it) {
		if err != nil {
			if stderr_w.procedure != nil { _ = print_tape_error(stderr_w, display, err, src, sp, no_snippet = no_snippet) }
			if err_out != nil { err_out^ = err }
			if err_src_out != nil { err_src_out^ = src }
			return 0, false
		}
		rdoc, berr := engine.build(rec, sp, ro, alloc)
		if berr != nil {
			if stderr_w.procedure != nil { _ = print_tape_error(stderr_w, display, berr, rec, sp, false, src, rinfo.lo, no_snippet = no_snippet) }
			if err_out != nil { err_out^ = berr }
			if err_src_out != nil { err_src_out^ = rec }
			return 0, false
		}
		if tt != nil {
			werr := engine.tokens_of(&rdoc, tape.ROOT, tt, engine.token_tape_take, alloc)
			tape.destroy_document(&rdoc)
			if werr != nil { return 0, false }
		} else {
			if _, aerr := append(docs, rdoc); aerr != nil {
				tape.destroy_document(&rdoc)
				if err_out != nil { err_out^ = aerr }
				if err_src_out != nil { err_src_out^ = src }
				return 0, false
			}
		}
		cnt += 1
	}
	if it.tail_err != nil {
		if err_out != nil { err_out^ = it.tail_err }
		if err_src_out != nil { err_src_out^ = src }
		return 0, false
	}
	return cnt, cnt >= min_docs
}

@(private = "file", optimization_mode = "favor_size")
build_diff_array_doc :: proc(
	src: []u8, display: string, sp: engine.Spec, fr: engine.Framing, ro: tape.Options,
	max_depth: int, stderr_w: io.Writer, alloc: runtime.Allocator, no_snip: bool, min_docs := 0,
) -> (Diff_Doc, bool) {
	out: Diff_Doc
	if engine.token_tape_start(&out.tt, false, max_depth, alloc) != nil { return {}, false }
	keep := false
	defer if !keep { engine.token_tape_drop(&out.tt) }
	if engine.token_tape_take(&out.tt, .Array, "") != nil { return {}, false }
	if _, ok := collect_record_stream(src, sp, fr, ro, alloc, &out.tt, nil, display, stderr_w, no_snip, min_docs); !ok {
		return {}, false
	}
	if engine.token_tape_take(&out.tt, .Close, "") != nil { return {}, false }
	tdoc, derr := engine.token_tape_document(&out.tt)
	if derr != nil { return {}, false }
	out.doc, out.using_tt, keep = tdoc, true, true
	return out, true
}

@(private, optimization_mode = "favor_size")
build_diff_document :: proc(o: ^Options, src: []u8, display: string, sp: engine.Spec, fr: engine.Framing, ro: tape.Options, stderr_w: io.Writer, alloc: runtime.Allocator, force_array := false) -> (res: Diff_Doc, ok: bool) {
	no_snip := len(o.redact_paths) > 0
	e, _ := engine.entry_of_spec(sp)
	if !e.tabular && (fr == .Lines || fr == .Seq) {
		return build_diff_array_doc(src, display, sp, fr, ro, int(o.budget.depth), stderr_w, alloc, no_snip)
	}
	if force_array {
		return build_diff_array_doc(src, display, sp, .Concatenated, ro, int(o.budget.depth), stderr_w, alloc, no_snip)
	}
	bdoc, berr := engine.build(src, sp, ro, alloc)
	if berr == nil {
		return {doc = bdoc}, true
	}
	// Multi-doc YAML, multi-item CBOR, or concatenated JSON fallback for diff.
	if promote_single_framing(e, fr) == .Concatenated {
		if arr, aok := build_diff_array_doc(src, display, sp, .Concatenated, ro, int(o.budget.depth), io.Writer{}, alloc, no_snip, min_docs = 2); aok {
			return arr, true
		}
	}
	_ = print_tape_error(stderr_w, display, berr, src, sp, no_snippet = no_snip)
	return {}, false
}

// Parses a multi-document stream into per-document `tape.Document`s in document order.
// Shared by `diff --emit-patch`, `edit --patch`, and `--slurpfile`.
@(private, optimization_mode = "favor_size")
collect_record_docs :: proc(
	src: []u8,
	sp: engine.Spec,
	fr: engine.Framing,
	ro: tape.Options,
	alloc: runtime.Allocator,
	display := "",
	stderr_w: io.Writer = {},
	no_snippet := false,
	err_out: ^tape.Error = nil,
	err_src_out: ^[]u8 = nil,
	min_docs := 0,
) -> (docs: [dynamic]tape.Document, ok: bool) {
	docs.allocator = alloc
	if _, rok := collect_record_stream(src, sp, fr, ro, alloc, nil, &docs, display, stderr_w, no_snippet, min_docs, err_out, err_src_out); rok {
		return docs, true
	}
	for &d in docs { tape.destroy_document(&d) }
	delete(docs)
	return {}, false
}

@(private = "file", optimization_mode = "favor_size")
collect_diff_patch_docs :: proc(
	o: ^Options,
	src: []u8,
	display: string,
	sp: engine.Spec,
	fr: engine.Framing,
	ro: tape.Options,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> (docs: [dynamic]tape.Document, ok: bool) {
	no_snip := len(o.redact_paths) > 0
	e, _ := engine.entry_of_spec(sp)
	if !e.tabular && (fr == .Lines || fr == .Seq) {
		return collect_record_docs(src, sp, fr, ro, alloc, display, stderr_w, no_snip)
	}
	bdoc, berr := engine.build(src, sp, ro, alloc)
	if berr == nil {
		docs.allocator = alloc
		if _, aerr := append(&docs, bdoc); aerr != nil {
			tape.destroy_document(&bdoc)
			delete(docs)
			return {}, false
		}
		return docs, true
	}
	if promote_single_framing(e, fr) == .Concatenated {
		if cdocs, cok := collect_record_docs(src, sp, .Concatenated, ro, alloc, no_snippet = no_snip, min_docs = 2); cok {
			return cdocs, true
		}
	}
	_ = print_tape_error(stderr_w, display, berr, src, sp, no_snippet = no_snip)
	return {}, false
}

@(private = "file", optimization_mode = "favor_size")
diff_reject_double_stdin :: proc(a, b: string, stderr_w: io.Writer) -> bool {
	if a == "-" && b == "-" {
		fmt.wprintln(stderr_w, "stury: diff cannot read stdin (-) twice")
		return true
	}
	return false
}

@(private = "file", optimization_mode = "favor_size")
check_diff_sheet_frag_conflict :: proc(o: ^Options, has_frag: bool, allow_ddl_table: bool, stderr_w: io.Writer) -> bool {
	if has_frag && (o.sheet_in.sheet != "" || o.sheet_in.all_sheets || (o.schema_table != "" && !allow_ddl_table)) {
		fmt.wprintf(stderr_w, "stury: %s\n", SHEET_FRAG_CONFLICT_MSG)
		return true
	}
	return false
}

@(private, optimization_mode = "favor_size")
run_diff :: proc(o: ^Options, stdin_override: Maybe([]u8), stdout_w, stderr_w: io.Writer, runner: ^tape.Runner, alloc: runtime.Allocator, rctx: ^Run_Ctx = nil) -> int {
	fast_exit := rctx_fast_exit(rctx)
	osink: Out_Stream
	out_stream_init_stdout(&osink, stdout_w, o, rctx)

	two_named := o.old_schema != "" && o.new_schema != ""
	schema_two := o.command == .Schema && o.schema_verb == .Diff && !o.diff_shape && len(o.files) == 2 && o.old_schema == "" && o.new_schema == ""
	if two_named || schema_two {
		pa := o.old_schema if two_named else o.files[0]
		pb := o.new_schema if two_named else o.files[1]
		if diff_reject_double_stdin(pa, pb, stderr_w) { return EXIT_USAGE }
		sa, oka := compile_schema_file(o, pa, stderr_w, alloc, stdin_override, strict_ddl_checks = false)
		sb, okb := compile_schema_file(o, pb, stderr_w, alloc, stdin_override, strict_ddl_checks = false)
		defer if !fast_exit { schema.destroy(sa) }
		defer if !fast_exit { schema.destroy(sb) }
		if !oka || !okb { return EXIT_USAGE }
		new_path := pb
		code := report_schema_compare(o, sa.description, sb.description, new_path, &osink, stderr_w, alloc)
		return report_stdout_error(stderr_w, osink.io_err) if !out_stream_flush(&osink) else code
	}

	if (o.old_schema != "" || o.new_schema != "") && len(o.files) == 1 {
		sp_file := o.old_schema if o.old_schema != "" else o.new_schema
		if diff_reject_double_stdin(sp_file, o.files[0], stderr_w) { return EXIT_USAGE }
		open_p, frag_o, has_frag := resolve_file_sheet_fragment(o, o.files[0])
		if check_diff_sheet_frag_conflict(o, has_frag, is_ddl_schema_path(sp_file), stderr_w) { return EXIT_USAGE }
		fpc := file_policy_ctx_init(&frag_o, open_p, alloc)
		defer file_policy_ctx_destroy(&fpc)
		file_o := fpc.opts
		sc_o := file_o
		sc_o.schema_as_array = schema_array_for_file(&sc_o, open_p, alloc)
		sc, ok := compile_schema_file(&sc_o, sp_file, stderr_w, alloc, stdin_override, strict_ddl_checks = false)
		defer if !fast_exit { schema.destroy(sc) }
		if !ok { return EXIT_USAGE }
		sp, fr, explicit_spec := detect_file_spec_info(&file_o, open_p, alloc)
		e_f, _ := engine.entry_of_spec(sp)
		v, rok := read_input_view(open_p, stdin_override, stderr_w, alloc, max_memory = file_o.budget.memory, is_binary = entry_skips_magic_decomp(e_f), opts = &file_o, spec_hint = sp if explicit_spec else nil)
		if !rok { return EXIT_RUNTIME if v.data_err else EXIT_USAGE }
		defer if !fast_exit { input_view_release(&v) }
		src := v.data
		if !explicit_spec {
			sp, fr, _ = resolve_input_spec(&file_o, open_p, src, alloc)
			e_f, _ = engine.entry_of_spec(sp)
		}
		disp := "<stdin>" if open_p == "-" else open_p
		eff_fr := promote_single_framing(e_f, fr)
		chk := EXIT_OK
		if !e_f.tabular && (eff_fr == .Lines || eff_fr == .Seq || eff_fr == .Concatenated) {
			ro_f := read_opts_of(&file_o, sp, runner, xml_transcoded = v.transcoded)
			it, iok := rec_loop_open(src, sp, eff_fr, ro_f, false, disp, stderr_w, alloc)
			if !iok { return EXIT_RUNTIME }
			defer rec_loop_close(&it)
			rec_no := i64(0)
			for rec, rinfo, rerr in rec_loop_next(&it) {
				rec_no += 1
				if rerr != nil {
					_ = print_tape_error(stderr_w, disp, rerr, src, sp)
					return EXIT_RUNTIME
				}
				rc := check_bytes_schema(&file_o, sc, disp, rec, sp, rec_no, nil, &osink, stderr_w, alloc, src, rinfo.lo, xml_transcoded = v.transcoded)
				if rc == EXIT_RUNTIME || rc == EXIT_USAGE {
					return report_stdout_error(stderr_w, osink.io_err) if rc == EXIT_USAGE else EXIT_RUNTIME
				}
				chk = max(chk, rc)
			}
			if it.tail_err != nil { return EXIT_RUNTIME }
		} else {
			chk = check_bytes_schema(&file_o, sc, disp, src, sp, 1, nil, &osink, stderr_w, alloc, xml_transcoded = v.transcoded)
			if chk == EXIT_RUNTIME || chk == EXIT_USAGE {
				return report_stdout_error(stderr_w, osink.io_err) if chk == EXIT_USAGE else EXIT_RUNTIME
			}
		}
		seen, scode := infer_one_desc(&file_o, open_p, stdin_override, runner, stderr_w, alloc, sc.description, loaded_src = src, xml_transcoded = v.transcoded)
		defer if !fast_exit { engine.destroy_schema_description(&seen) }
		if scode != EXIT_OK { return scode }
		cmp, cerr := schema.compare(sc.description, &seen, {format_assert = o.format_assert}, alloc)
		if cerr != nil { return EXIT_RUNTIME }
		defer if !fast_exit { schema.comparison_destroy(&cmp) }

		drifted := false
		sb := strings.builder_make(alloc)
		defer if !fast_exit { strings.builder_destroy(&sb) }
		for ch in cmp.changes {
			if ch.keyword == "properties" && ch.old == nil && ch.effect != .Unknown {
				drifted = true
				strings.builder_reset(&sb)
				if o.report == .Ndjson {
					strings.write_string(&sb, `{"path":`)
					write_steps(&sb, ch.path, true)
					strings.write_string(&sb, ",\"undescribed\":true}\n")
				} else {
					strings.write_string(&sb, "+ ")
					write_steps(&sb, ch.path, false)
					strings.write_string(&sb, "  not described by schema\n")
				}
				if !out_stream_bytes(&osink, transmute([]u8)strings.to_string(sb)) {
					return report_stdout_error(stderr_w, osink.io_err)
				}
			}
		}
		if !out_stream_flush(&osink) { return report_stdout_error(stderr_w, osink.io_err) }
		return EXIT_FALSY if (chk != EXIT_OK || drifted) else EXIT_OK
	}

	if o.diff_shape {
		if len(o.files) != 2 { fmt.wprintln(stderr_w, "stury: --shape requires two files"); return EXIT_USAGE }
		if diff_reject_double_stdin(o.files[0], o.files[1], stderr_w) { return EXIT_USAGE }
		_, _, hfa := resolve_file_sheet_fragment(o, o.files[0])
		_, _, hfb := resolve_file_sheet_fragment(o, o.files[1])
		if check_diff_sheet_frag_conflict(o, hfa || hfb, false, stderr_w) { return EXIT_USAGE }
		da, code_a := infer_one_desc(o, o.files[0], stdin_override, runner, stderr_w, alloc)
		defer if !fast_exit { engine.destroy_schema_description(&da) }
		if code_a != EXIT_OK { return code_a }
		db, code_b := infer_one_desc(o, o.files[1], stdin_override, runner, stderr_w, alloc)
		defer if !fast_exit { engine.destroy_schema_description(&db) }
		if code_b != EXIT_OK { return code_b }
		code := report_schema_compare(o, &da, &db, o.files[1], &osink, stderr_w, alloc)
		return report_stdout_error(stderr_w, osink.io_err) if !out_stream_flush(&osink) else code
	}

	if len(o.files) != 2 { fmt.wprintln(stderr_w, "stury: diff takes two files, OLD and NEW"); return EXIT_USAGE }
	if diff_reject_double_stdin(o.files[0], o.files[1], stderr_w) { return EXIT_USAGE }

	path_a, frag_oa, has_frag_a := resolve_file_sheet_fragment(o, o.files[0])
	path_b, frag_ob, has_frag_b := resolve_file_sheet_fragment(o, o.files[1])
	if check_diff_sheet_frag_conflict(o, has_frag_a || has_frag_b, false, stderr_w) { return EXIT_USAGE }

	fpc_a := file_policy_ctx_init(&frag_oa, path_a, alloc)
	defer file_policy_ctx_destroy(&fpc_a)
	fpc_b := file_policy_ctx_init(&frag_ob, path_b, alloc)
	defer file_policy_ctx_destroy(&fpc_b)
	file_oa, file_ob := fpc_a.opts, fpc_b.opts

	sp_a, fr_a, explicit_a := detect_file_spec_info(&file_oa, path_a, alloc)
	sp_b, fr_b, explicit_b := detect_file_spec_info(&file_ob, path_b, alloc)
	ea, _ := engine.entry_of_spec(sp_a)
	eb, _ := engine.entry_of_spec(sp_b)
	va, ok_a := read_input_view(path_a, stdin_override, stderr_w, alloc, max_memory = file_oa.budget.memory, is_binary = entry_skips_magic_decomp(ea), opts = &file_oa, spec_hint = sp_a if explicit_a else nil)
	if !ok_a { return EXIT_RUNTIME if va.data_err else EXIT_USAGE }
	defer if !fast_exit { input_view_release(&va) }
	vb, ok_b := read_input_view(path_b, stdin_override, stderr_w, alloc, max_memory = file_ob.budget.memory, is_binary = entry_skips_magic_decomp(eb), opts = &file_ob, spec_hint = sp_b if explicit_b else nil)
	if !ok_b { return EXIT_RUNTIME if vb.data_err else EXIT_USAGE }
	defer if !fast_exit { input_view_release(&vb) }
	src_a, src_b := va.data, vb.data
	if !explicit_a {
		sp_a, fr_a, _ = resolve_input_spec(&file_oa, path_a, src_a, alloc)
		ea, _ = engine.entry_of_spec(sp_a)
	}
	if !explicit_b {
		sp_b, fr_b, _ = resolve_input_spec(&file_ob, path_b, src_b, alloc)
		eb, _ = engine.entry_of_spec(sp_b)
	}

	// Sheet-to-sheet diff without an explicit per-side sheet selector diffs all worksheets
	// (matching sheet-to-sheet `fmt`), rather than silently ignoring Sheet2+.
	if ea.family == .Sheet && eb.family == .Sheet &&
	   file_oa.sheet_in.sheet == "" && !file_oa.sheet_in.all_sheets &&
	   file_ob.sheet_in.sheet == "" && !file_ob.sheet_in.all_sheets {
		file_oa.sheet_in.all_sheets = true
		file_ob.sheet_in.all_sheets = true
		fr_a = .Single
		fr_b = .Single
	}

	markup_attrs := ea.family == .Html || ea.family == .Xml || eb.family == .Html || eb.family == .Xml
	dopts := engine.Diff_Options{
		arrays     = o.diff_arrays,
		keys       = o.diff_keys[:],
		facts      = o.facts,
		attributes = markup_attrs && !o.emit_patch && !o.emit_merge_patch,
		max_depth  = int(o.budget.depth),
		seed       = tape.random_seed(),
	}
	disp_a := "<stdin>" if o.files[0] == "-" else o.files[0]
	disp_b := "<stdin>" if o.files[1] == "-" else o.files[1]
	if o.emit_patch {
		// Parse per-document directly so multi-document streams never build a
		// synthetic wrapping array only to discard and re-parse it.
		ads, ok_da := collect_diff_patch_docs(&file_oa, src_a, disp_a, sp_a, fr_a, read_opts_of(&file_oa, sp_a, runner, xml_transcoded = va.transcoded), stderr_w, alloc)
		if !ok_da { return EXIT_RUNTIME }
		defer if !fast_exit {
			for &d in ads { tape.destroy_document(&d) }
			delete(ads)
		}
		bds, ok_db := collect_diff_patch_docs(&file_ob, src_b, disp_b, sp_b, fr_b, read_opts_of(&file_ob, sp_b, runner, xml_transcoded = vb.transcoded), stderr_w, alloc)
		if !ok_db { return EXIT_RUNTIME }
		defer if !fast_exit {
			for &d in bds { tape.destroy_document(&d) }
			delete(bds)
		}
		if len(ads) != len(bds) {
			fmt.wprintf(stderr_w, "stury: --emit-patch requires both inputs to have the same number of documents (OLD has %d, NEW has %d)\n", len(ads), len(bds))
			return EXIT_USAGE
		}
		if len(ads) == 0 {
			if !out_stream_bytes_nl(&osink, transmute([]u8)string("[]")) || !out_stream_flush(&osink) { return report_stdout_error(stderr_w, osink.io_err) }
			return EXIT_OK
		}
		any_ops := false
		for i in 0 ..< len(ads) {
			patch, perr := engine.diff_to_patch(&ads[i], &bds[i], dopts, alloc)
			if perr != nil { return EXIT_RUNTIME }
			if patch.too_deep {
				if !fast_exit { engine.destroy_diff_patch(&patch) }
				fmt.wprintln(stderr_w, "stury: budget exceeded: value nests past --max-depth")
				return EXIT_RUNTIME
			}
			pcode, op_cnt := print_rfc6902_patch(&osink, &patch, o, stderr_w, alloc, compact = len(ads) > 1)
			if !fast_exit { engine.destroy_diff_patch(&patch) }
			if pcode != EXIT_OK { return pcode }
			if op_cnt > 0 { any_ops = true }
		}
		if !out_stream_flush(&osink) { return report_stdout_error(stderr_w, osink.io_err) }
		return EXIT_FALSY if any_ops else EXIT_OK
	}

	da, build_a := build_diff_document(&file_oa, src_a, disp_a, sp_a, fr_a, read_opts_of(&file_oa, sp_a, runner, xml_transcoded = va.transcoded), stderr_w, alloc)
	if !build_a { return EXIT_RUNTIME }
	defer if !fast_exit { diff_doc_destroy(&da) }
	db, build_b := build_diff_document(&file_ob, src_b, disp_b, sp_b, fr_b, read_opts_of(&file_ob, sp_b, runner, xml_transcoded = vb.transcoded), stderr_w, alloc)
	if !build_b { return EXIT_RUNTIME }
	defer if !fast_exit { diff_doc_destroy(&db) }
	if o.emit_merge_patch {
		wopts := make_write_opts(o, engine.spec_of_id(.Json), 0 if o.compact else o.indent)
		mp_bytes, eq, emsg, is_oom := build_merge_patch_bytes(da.doc, db.doc, o.budget, wopts, alloc)
		if emsg != "" || is_oom {
			fmt.wprintf(stderr_w, "stury: error: %s\n", "out of memory" if is_oom else emsg)
			delete(emsg, alloc)
			return EXIT_RUNTIME
		}
		defer delete(mp_bytes, alloc)
		if !out_stream_bytes_nl(&osink, mp_bytes) || !out_stream_flush(&osink) {
			return report_stdout_error(stderr_w, osink.io_err)
		}
		return EXIT_OK if eq else EXIT_FALSY
	}

	res, derr := engine.diff_documents(&da.doc, &db.doc, dopts, alloc)
	if derr != nil { return EXIT_RUNTIME }
	defer if !fast_exit { engine.destroy_diff_result(&res) }
	if res.too_deep { fmt.wprintln(stderr_w, "stury: budget exceeded: value nests past --max-depth"); return EXIT_RUNTIME }
	if len(res.unused_keys) > 0 {
		idx := res.unused_keys[0]
		fmt.wprintf(stderr_w, "stury: --key %s matched no array element\n", o.diff_keys_raw[idx] if (idx >= 0 && idx < len(o.diff_keys_raw)) else "?")
		return EXIT_USAGE
	}
	inferred_a := file_oa.infer && o.facts && format_supports_infer(sp_a)
	inferred_b := file_ob.infer && o.facts && format_supports_infer(sp_b)
	changes := res.changes
	filtered_changes: [dynamic]engine.Diff_Change
	if len(o.diff_ignore_paths) > 0 && len(res.changes) > 0 {
		filtered_changes = make([dynamic]engine.Diff_Change, 0, len(res.changes), alloc)
		ptr_sb := strings.builder_make(0, 64, alloc)
		defer strings.builder_destroy(&ptr_sb)
		for ch in res.changes {
			strings.builder_reset(&ptr_sb)
			ptr := steps_to_rfc6901_ptr(&ptr_sb, ch.path)
			if !model.redact_pointer_matches(ptr, o.diff_ignore_paths[:]) {
				append(&filtered_changes, ch)
			}
		}
		changes = filtered_changes[:]
	}
	defer delete(filtered_changes)
	use_color := o.color_mode == .Always && o.report != .Ndjson
	if !print_diff_changes(&osink, &da.doc, &db.doc, changes, o.report == .Ndjson, "", alloc, inferred_a = inferred_a, inferred_b = inferred_b, color = use_color) || !out_stream_flush(&osink) {
		return report_stdout_error(stderr_w, osink.io_err)
	}
	return EXIT_FALSY if len(changes) > 0 else EXIT_OK
}

@(private, optimization_mode = "favor_size")
steps_to_rfc6901_ptr :: proc(sb: ^strings.Builder, steps: []tape.Step) -> string {
	_ = tape.append_pointer(&sb.buf, steps)
	return strings.to_string(sb^)
}

@(private = "file", optimization_mode = "favor_size")
patch_op_ignored :: proc(path, from: string, has_from: bool, ctx: rawptr) -> bool {
	ignore_paths := (^[]string)(ctx)^
	if len(ignore_paths) == 0 { return false }
	if model.redact_pointer_matches(path, ignore_paths) { return true }
	return has_from && model.redact_pointer_matches(from, ignore_paths)
}

@(private, optimization_mode = "favor_size")
build_rfc6902_patch_json :: proc(patch: ^engine.Diff_Patch, ignore_paths: []string, wopts: engine.Write_Options, alloc: runtime.Allocator) -> (txt: []u8, op_count: int, werr: engine.Write_Error, ok: bool) {
	ip := ignore_paths
	return engine.write_rfc6902_patch_json(patch, wopts, alloc, patch_op_ignored if len(ip) > 0 else nil, &ip)
}

@(private = "file", optimization_mode = "favor_size")
print_rfc6902_patch :: proc(osink: ^Out_Stream, patch: ^engine.Diff_Patch, o: ^Options, stderr_w: io.Writer, alloc: runtime.Allocator, compact := false) -> (int, int) {
	wopts := make_write_opts(o, engine.spec_of_id(.Json), 0 if (compact || o.compact) else o.indent)
	if compact {
		wopts.indent = 0
		wopts.tab = false
	}
	txt, op_cnt, werr, ok := build_rfc6902_patch_json(patch, o.diff_ignore_paths[:], wopts, alloc)
	if !ok {
		if werr != nil {
			emsg := write_error_string(werr, alloc)
			fmt.wprintf(stderr_w, "stury: error: %s\n", emsg)
			delete(emsg, alloc)
		}
		return EXIT_RUNTIME, 0
	}
	defer delete(txt, alloc)
	if !out_stream_bytes_nl(osink, txt) {
		return report_stdout_error(stderr_w, osink.io_err), 0
	}
	return EXIT_OK, op_cnt
}

@(private, optimization_mode = "favor_size")
node_json_text :: proc(doc: ^tape.Document, node: tape.Node_Index, fallback: string, alloc: runtime.Allocator) -> (string, bool) {
	if doc == nil || node == tape.NO_NODE { return fallback if fallback != "" else "null", false }
	if txt, _, werr := engine.write(doc, engine.spec_of_id(.Json), {node = node}, alloc); werr == nil {
		return string(txt), true
	}
	if txt, _, werr := engine.write(doc, engine.spec_of_id(.Json5), {node = node}, alloc); werr == nil {
		return string(txt), true
	}
	return "null", false
}

@(private = "file", rodata)
FACT_STEP_NAMES := #partial [tape.Fact_Kind]string{
	.Comment        = "@comment",
	.Comment_Inline = "@comment_inline",
	.Comment_Foot   = "@comment_foot",
	.Tag            = "@tag",
	.Tag_Number     = "@tag",
	.Anchor         = "@anchor",
}

@(private = "file", optimization_mode = "favor_size")
collect_sorted_node_attrs :: proc(doc: ^tape.Document, node: tape.Node_Index, dec_buf: ^[dynamic]u8, alloc: runtime.Allocator) -> [dynamic]tape.Attr_KV {
	if doc == nil || node == tape.NO_NODE || len(doc.facts) == 0 { return nil }
	out, _ := tape.collect_doc_attrs(doc, node, dec_buf, alloc)
	base_sort.by(out[:], proc(a, b: tape.Attr_KV) -> bool {
		return a.name < b.name if a.name != b.name else a.val < b.val
	})
	return out
}

@(private = "file", optimization_mode = "favor_size")
write_fact_diff_line :: proc(sb: ^strings.Builder, steps: []tape.Step, prefix, name, old_v, new_v: string, has_old, has_new: bool, color := false) {
	if color {
		strings.write_string(sb, "\x1b[33m" if (has_old && has_new) else "\x1b[31m" if has_old else "\x1b[32m")
	}
	strings.write_string(sb, "~ " if (has_old && has_new) else "- " if has_old else "+ ")
	write_steps(sb, steps, false)
	if len(steps) > 0 { strings.write_byte(sb, '.') }
	strings.write_string(sb, prefix)
	strings.write_string(sb, name)
	strings.write_string(sb, ": ")
	if has_old {
		write_json_escaped_string(sb, old_v)
		if has_new {
			strings.write_string(sb, " -> ")
			write_json_escaped_string(sb, new_v)
		}
	} else {
		write_json_escaped_string(sb, new_v)
	}
	if color { strings.write_string(sb, ANSI_RESET) }
	strings.write_byte(sb, '\n')
}

@(private = "file", optimization_mode = "favor_size")
node_is_inferred_scalar :: proc "contextless" (doc: ^tape.Document, node: tape.Node_Index) -> bool {
	if doc == nil || node == tape.NO_NODE || int(node) >= len(doc.nodes) { return false }
	k := doc.nodes[node].kind
	return k == .Number || k == .True || k == .False || k == .Null
}

// Computes an RFC 7396 JSON Merge Patch between `da` and `db` and serializes it as JSON.
@(private, optimization_mode = "favor_size")
build_merge_patch_bytes :: proc(
	da, db: tape.Document,
	budget: tape.Budget,
	wopts: engine.Write_Options,
	alloc: runtime.Allocator,
) -> (out: []u8, equal: bool, err_msg: string, is_oom: bool) {
	h: query.Heap
	query.heap_init(&h, alloc, memory_limit = budget.memory, depth = int(budget.depth), seed = tape.random_seed())
	defer query.heap_destroy(&h)
	va, sa := query.document_value(&h, da, owned = false)
	vb, sb := query.document_value(&h, db, owned = false)
	if sa != .Ok || sb != .Ok {
		query.release(&h, va)
		query.release(&h, vb)
		return nil, false, "", true
	}
	defer query.release(&h, va)
	defer query.release(&h, vb)
	mp, mps := query.diff_merge_patch(&h, va, vb)
	if mps != .Ok {
		e := query.take_error(&h)
		msg := strings.clone(e.detail if e.detail != "" else "cannot compute merge patch", alloc)
		query.destroy_error(&h, &e)
		return nil, false, msg, false
	}
	defer query.release(&h, mp)
	eq, eqs := query.equal(&h, va, vb)
	if eqs != .Ok {
		return nil, false, strings.clone("diff comparison failed", alloc), false
	}
	buf := make([dynamic]u8, 0, 128, alloc)
	ok_w, emsg := write_value_as_format(&h, mp, engine.spec_of_id(.Json), wopts, &buf, {}, int(budget.depth), alloc)
	if !ok_w {
		delete(buf)
		return nil, false, emsg, false
	}
	return buf[:], eq, "", false
}

@(private = "file", optimization_mode = "favor_size")
diff_change_is_inferred :: proc "contextless" (doc_a, doc_b: ^tape.Document, c: engine.Diff_Change, inferred_a, inferred_b: bool) -> bool {
	return c.op != .Fact && ((inferred_a && c.op != .Added && node_is_inferred_scalar(doc_a, c.old_node)) || (inferred_b && c.op != .Removed && node_is_inferred_scalar(doc_b, c.new_node)))
}

// Writes one `engine.Diff_Change` entry as a JSON object (no trailing newline).
@(private, optimization_mode = "favor_size")
write_diff_change_json :: proc(
	sb: ^strings.Builder,
	doc_a, doc_b: ^tape.Document,
	c: engine.Diff_Change,
	ot, nt: string,
	inferred_a := false,
	inferred_b := false,
) {
	is_inf := diff_change_is_inferred(doc_a, doc_b, c, inferred_a, inferred_b)
	strings.write_string(sb, `{"path":`)
	write_steps(sb, c.path, true)
	fmt.sbprintf(sb, `,"op":"%s"`, engine.DIFF_OP_NAMES[c.op])
	if c.op == .Fact {
		jname := engine.FACT_NAMES[c.fact_kind]
		fmt.sbprintf(sb, `,"fact":"%s"`, jname if jname != "" else "fact")
	}
	if c.op != .Added {
		strings.write_string(sb, `,"old":`)
		if c.op == .Fact { write_json_escaped_string(sb, ot) } else { strings.write_string(sb, ot if ot != "" else "null") }
	}
	if c.op != .Removed {
		strings.write_string(sb, `,"new":`)
		if c.op == .Fact { write_json_escaped_string(sb, nt) } else { strings.write_string(sb, nt if nt != "" else "null") }
	}
	if is_inf {
		strings.write_string(sb, `,"inferred":true`)
	}
	strings.write_byte(sb, '}')
}

@(private, optimization_mode = "favor_size")
diff_change_texts :: proc(doc_a, doc_b: ^tape.Document, c: engine.Diff_Change, alloc: runtime.Allocator) -> (ot: string, ow: bool, nt: string, nw: bool) {
	ot, nt = c.old_text, c.new_text
	if c.op != .Fact {
		if c.op != .Added { ot, ow = node_json_text(doc_a, c.old_node, c.old_text, alloc) }
		if c.op != .Removed { nt, nw = node_json_text(doc_b, c.new_node, c.new_text, alloc) }
	}
	return
}

@(private, optimization_mode = "favor_size")
print_diff_changes :: proc(osink: ^Out_Stream, doc_a, doc_b: ^tape.Document, changes: []engine.Diff_Change, as_json: bool, file: string, alloc: runtime.Allocator, inferred_a := false, inferred_b := false, color := false) -> bool {
	sb := strings.builder_make(alloc)
	defer strings.builder_destroy(&sb)
	dec_buf: [dynamic]u8
	dec_buf.allocator = alloc
	defer delete(dec_buf)
	if file != "" && len(changes) > 0 && !as_json {
		if color {
			fmt.sbprintf(&sb, "\x1b[1m--- %s\x1b[0m\n", file)
		} else {
			fmt.sbprintf(&sb, "--- %s\n", file)
		}
		if !out_stream_write(osink, transmute([]u8)strings.to_string(sb)) { return false }
	}
	for c in changes {
		strings.builder_reset(&sb)
		ot, ow, nt, nw := diff_change_texts(doc_a, doc_b, c, alloc)
		defer {
			if ow { delete(ot, alloc) }
			if nw { delete(nt, alloc) }
		}
		if as_json {
			write_diff_change_json(&sb, doc_a, doc_b, c, ot, nt, inferred_a, inferred_b)
			strings.write_byte(&sb, '\n')
		} else if c.op == .Fact && c.fact_kind == .Attribute {
			old_attrs := collect_sorted_node_attrs(doc_a, c.old_node, &dec_buf, alloc)
			defer tape.destroy_attr_kvs(&old_attrs, alloc)
			new_attrs := collect_sorted_node_attrs(doc_b, c.new_node, &dec_buf, alloc)
			defer tape.destroy_attr_kvs(&new_attrs, alloc)
			ia, ib := 0, 0
			for ia < len(old_attrs) || ib < len(new_attrs) {
				if ia < len(old_attrs) && ib < len(new_attrs) && old_attrs[ia].name == new_attrs[ib].name {
					key := old_attrs[ia].name
					end_a, end_b := ia + 1, ib + 1
					for end_a < len(old_attrs) && old_attrs[end_a].name == key { end_a += 1 }
					for end_b < len(new_attrs) && new_attrs[end_b].name == key { end_b += 1 }
					if end_a - ia == 1 && end_b - ib == 1 {
						if old_attrs[ia].val != new_attrs[ib].val {
							write_fact_diff_line(&sb, c.path, "&", key, old_attrs[ia].val, new_attrs[ib].val, true, true, color)
						}
					} else {
						pa, pb := ia, ib
						for pa < end_a || pb < end_b {
							if pa < end_a && pb < end_b && old_attrs[pa].val == new_attrs[pb].val {
								pa += 1; pb += 1
							} else if pb >= end_b || (pa < end_a && old_attrs[pa].val < new_attrs[pb].val) {
								write_fact_diff_line(&sb, c.path, "&", key, old_attrs[pa].val, "", true, false, color)
								pa += 1
							} else {
								write_fact_diff_line(&sb, c.path, "&", key, "", new_attrs[pb].val, false, true, color)
								pb += 1
							}
						}
					}
					ia, ib = end_a, end_b
				} else if ib >= len(new_attrs) || (ia < len(old_attrs) && old_attrs[ia].name < new_attrs[ib].name) {
					write_fact_diff_line(&sb, c.path, "&", old_attrs[ia].name, old_attrs[ia].val, "", true, false, color)
					ia += 1
				} else {
					write_fact_diff_line(&sb, c.path, "&", new_attrs[ib].name, "", new_attrs[ib].val, false, true, color)
					ib += 1
				}
			}
		} else if c.op == .Fact {
			step := FACT_STEP_NAMES[c.fact_kind]
			write_fact_diff_line(&sb, c.path, "", step if step != "" else "@fact", ot, nt, ot != "", nt != "" || ot == "", color)
		} else {
			is_inf := diff_change_is_inferred(doc_a, doc_b, c, inferred_a, inferred_b)
			inf_sfx := " (inferred)" if is_inf else ""
			if color {
				strings.write_string(&sb, "\x1b[32m" if c.op == .Added else "\x1b[31m" if c.op == .Removed else "\x1b[33m")
			}
			fmt.sbprintf(&sb, "%c ", '+' if c.op == .Added else '-' if c.op == .Removed else '~')
			write_steps(&sb, c.path, false)
			#partial switch c.op {
			case .Added:   fmt.sbprintf(&sb, ": %s%s", nt, inf_sfx)
			case .Removed: fmt.sbprintf(&sb, ": %s%s", ot, inf_sfx)
			case .Changed: fmt.sbprintf(&sb, ": %s -> %s%s", ot, nt, inf_sfx)
			}
			if color { strings.write_string(&sb, ANSI_RESET) }
			strings.write_byte(&sb, '\n')
		}
		if strings.builder_len(sb) > 0 && !out_stream_write(osink, transmute([]u8)strings.to_string(sb)) { return false }
	}
	return true
}

@(private, optimization_mode = "favor_size")
write_json_escaped_string :: proc(sb: ^strings.Builder, s: string) {
	h: query.Heap
	_ = query.write_text(&h, &sb.buf, s)
}

@(private, optimization_mode = "favor_size")
write_steps :: proc(sb: ^strings.Builder, steps: []tape.Step, as_json: bool) {
	if as_json {
		_ = engine.jb_steps(&sb.buf, steps)
		return
	}
	strings.write_byte(sb, '.')
	for s, i in steps {
		if v, ok := s.(tape.Name); ok {
			fmt.sbprintf(sb, ".%s" if i > 0 else "%s", string(v))
		} else if iv, iok := s.(tape.Index); iok {
			fmt.sbprintf(sb, "[%d]", int(iv))
		}
	}
}
