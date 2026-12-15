package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import base_sort "stury:lib/base/sort"
import "core:strings"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:lib/schema/schema"

// Structural and schema diffing (`stury diff`).

@(private, rodata)
DIFF_OP_NAMES := [engine.Diff_Op]string{.Added = "added", .Removed = "removed", .Changed = "changed", .Fact = "fact"}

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

@(private = "file", optimization_mode = "favor_size")
build_diff_array_doc :: proc(
	src: []u8, display: string, sp: engine.Spec, fr: engine.Framing, ro: tape.Options,
	max_depth: int, stderr_w: io.Writer, alloc: runtime.Allocator, no_snip: bool, min_docs := 0,
) -> (Diff_Doc, bool) {
	it, iok := rec_loop_open(src, sp, fr, ro, false, display, stderr_w, alloc, no_snippet = no_snip)
	if !iok { return {}, false }
	defer rec_loop_close(&it)
	out: Diff_Doc
	if engine.token_tape_start(&out.tt, false, max_depth, alloc) != nil { return {}, false }
	keep := false
	defer if !keep { engine.token_tape_drop(&out.tt) }
	if engine.token_tape_take(&out.tt, .Array, "") != nil { return {}, false }
	cnt := 0
	for rec, rinfo, err in rec_loop_next(&it) {
		if err != nil {
			if stderr_w.procedure != nil { _ = print_tape_error(stderr_w, display, err, src, sp, no_snippet = no_snip) }
			return {}, false
		}
		rdoc, berr := engine.build(rec, sp, ro, alloc)
		if berr != nil {
			if stderr_w.procedure != nil { _ = print_tape_error(stderr_w, display, berr, rec, sp, false, src, rinfo.lo, no_snippet = no_snip) }
			return {}, false
		}
		werr := engine.tokens_of(&rdoc, tape.ROOT, &out.tt, engine.token_tape_take, alloc)
		tape.destroy_document(&rdoc)
		if werr != nil { return {}, false }
		cnt += 1
	}
	if it.tail_err != nil || cnt < min_docs || engine.token_tape_take(&out.tt, .Close, "") != nil { return {}, false }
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
	if promote_single_framing(e, fr) == .Concatenated || (fr == .Single && e.family == .Json) {
		if arr, aok := build_diff_array_doc(src, display, sp, .Concatenated, ro, int(o.budget.depth), io.Writer{}, alloc, no_snip, min_docs = 2); aok {
			return arr, true
		}
	}
	_ = print_tape_error(stderr_w, display, berr, src, sp, no_snippet = no_snip)
	return {}, false
}

// Parses a multi-document stream into per-document `tape.Document`s in document order.
// Shared by `diff --emit-patch` and `edit --patch`.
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
) -> (docs: [dynamic]tape.Document, ok: bool) {
	docs.allocator = alloc
	it, iok := rec_loop_open(src, sp, fr, ro, false, display, stderr_w, alloc, no_snippet = no_snippet)
	if !iok { delete(docs); return {}, false }
	defer rec_loop_close(&it)
	good := true
	for rec, rinfo, err in rec_loop_next(&it) {
		if err != nil {
			if stderr_w.procedure != nil { _ = print_tape_error(stderr_w, display, err, src, sp, no_snippet = no_snippet) }
			good = false
			break
		}
		rdoc, berr := engine.build(rec, sp, ro, alloc)
		if berr != nil {
			if stderr_w.procedure != nil { _ = print_tape_error(stderr_w, display, berr, rec, sp, false, src, rinfo.lo, no_snippet = no_snippet) }
			good = false
			break
		}
		if _, aerr := append(&docs, rdoc); aerr != nil {
			tape.destroy_document(&rdoc)
			good = false
			break
		}
	}
	if good && it.tail_err == nil { return docs, true }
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
	if promote_single_framing(e, fr) == .Concatenated || (fr == .Single && e.family == .Json) {
		if cdocs, cok := collect_record_docs(src, sp, .Concatenated, ro, alloc, no_snippet = no_snip); cok {
			if len(cdocs) > 1 { return cdocs, true }
			for &d in cdocs { tape.destroy_document(&d) }
			delete(cdocs)
		}
	}
	_ = print_tape_error(stderr_w, display, berr, src, sp, no_snippet = no_snip)
	return {}, false
}

@(private, optimization_mode = "favor_size")
run_diff :: proc(o: ^Options, stdin_override: Maybe([]u8), stdout_w, stderr_w: io.Writer, runner: ^tape.Runner, alloc: runtime.Allocator, rctx: ^Run_Ctx = nil) -> int {
	fast_exit := rctx_fast_exit(rctx)
	osink: Out_Stream
	out_stream_init_stdout(&osink, stdout_w, o, rctx)

	two_named := o.old_schema != "" && o.new_schema != ""
	schema_two := o.schema_diff_mode && len(o.files) == 2 && o.old_schema == "" && o.new_schema == ""
	if two_named || schema_two {
		pa := o.old_schema if two_named else o.files[0]
		pb := o.new_schema if two_named else o.files[1]
		if pa == "-" && pb == "-" {
			fmt.wprintln(stderr_w, "stury: diff cannot read stdin (-) twice")
			return EXIT_USAGE
		}
		sa, _, oka := compile_schema_file(o, pa, stderr_w, alloc, stdin_override, strict_ddl_checks = false)
		sb, _, okb := compile_schema_file(o, pb, stderr_w, alloc, stdin_override, strict_ddl_checks = false)
		defer if !fast_exit { schema.destroy(sa) }
		defer if !fast_exit { schema.destroy(sb) }
		if !oka || !okb { return EXIT_USAGE }
		new_path := pb
		code := report_schema_compare(o, sa.description, sb.description, new_path, &osink, stderr_w, alloc)
		return report_stdout_error(stderr_w, osink.io_err) if !out_stream_flush(&osink) else code
	}

	if (o.old_schema != "" || o.new_schema != "") && len(o.files) == 1 {
		sp_file := o.old_schema if o.old_schema != "" else o.new_schema
		if sp_file == "-" && o.files[0] == "-" {
			fmt.wprintln(stderr_w, "stury: diff cannot read stdin (-) twice")
			return EXIT_USAGE
		}
		open_p, frag_o, has_frag := resolve_file_sheet_fragment(o, o.files[0])
		if has_frag && (o.sheet_in.sheet != "" || o.sheet_in.all_sheets || (o.schema_table != "" && !is_ddl_schema_path(sp_file))) {
			fmt.wprintln(stderr_w, "stury: cannot combine a path#sheet fragment with --sheet, --all-sheets, --table, --range, or --defined-name")
			return EXIT_USAGE
		}
		fpc := file_policy_ctx_init(&frag_o, open_p, alloc)
		defer file_policy_ctx_destroy(&fpc)
		file_o := fpc.opts
		sc_o := file_o
		sc_o.schema_as_array = schema_array_for_file(&sc_o, open_p, alloc)
		sc, _, ok := compile_schema_file(&sc_o, sp_file, stderr_w, alloc, stdin_override, strict_ddl_checks = false)
		defer if !fast_exit { schema.destroy(sc) }
		if !ok { return EXIT_USAGE }
		explicit_spec := file_spec_is_explicit(&file_o, open_p, alloc)
		sp, fr := detect_file_spec(&file_o, open_p, alloc)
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
		if o.files[0] == "-" && o.files[1] == "-" { fmt.wprintln(stderr_w, "stury: diff cannot read stdin (-) twice"); return EXIT_USAGE }
		_, _, hfa := resolve_file_sheet_fragment(o, o.files[0])
		_, _, hfb := resolve_file_sheet_fragment(o, o.files[1])
		if (hfa || hfb) && (o.sheet_in.sheet != "" || o.sheet_in.all_sheets || o.schema_table != "") {
			fmt.wprintln(stderr_w, "stury: cannot combine a path#sheet fragment with --sheet, --all-sheets, --table, --range, or --defined-name")
			return EXIT_USAGE
		}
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
	if o.files[0] == "-" && o.files[1] == "-" { fmt.wprintln(stderr_w, "stury: diff cannot read stdin (-) twice"); return EXIT_USAGE }

	path_a, frag_a, has_frag_a := split_sheet_fragment_for_spec(o.files[0], o.has_from, o.from_spec)
	path_b, frag_b, has_frag_b := split_sheet_fragment_for_spec(o.files[1], o.has_from, o.from_spec)
	if (has_frag_a || has_frag_b) && (o.sheet_in.sheet != "" || o.sheet_in.all_sheets || o.schema_table != "") {
		fmt.wprintln(stderr_w, "stury: cannot combine a path#sheet fragment with --sheet, --all-sheets, --table, --range, or --defined-name")
		return EXIT_USAGE
	}

	fpc_a := file_policy_ctx_init(o, path_a, alloc)
	defer file_policy_ctx_destroy(&fpc_a)
	fpc_b := file_policy_ctx_init(o, path_b, alloc)
	defer file_policy_ctx_destroy(&fpc_b)
	file_oa, file_ob := fpc_a.opts, fpc_b.opts

	if has_frag_a {
		fso := sheet_opts_from_fragment(frag_a)
		file_oa.sheet_in.sheet = fso.sheet
		file_oa.sheet_in.selector = fso.selector
		file_oa.sheet_in.all_sheets = false
	}
	if has_frag_b {
		fso := sheet_opts_from_fragment(frag_b)
		file_ob.sheet_in.sheet = fso.sheet
		file_ob.sheet_in.selector = fso.selector
		file_ob.sheet_in.all_sheets = false
	}

	explicit_a := file_spec_is_explicit(&file_oa, path_a, alloc)
	explicit_b := file_spec_is_explicit(&file_ob, path_b, alloc)
	sp_a, fr_a := detect_file_spec(&file_oa, path_a, alloc)
	sp_b, fr_b := detect_file_spec(&file_ob, path_b, alloc)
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
	if o.emit_patch {
		// Parse per-document directly so multi-document streams never build a
		// synthetic wrapping array only to discard and re-parse it.
		ads, ok_da := collect_diff_patch_docs(&file_oa, src_a, "<stdin>" if o.files[0] == "-" else o.files[0], sp_a, fr_a, read_opts_of(&file_oa, sp_a, runner, xml_transcoded = va.transcoded), stderr_w, alloc)
		if !ok_da { return EXIT_RUNTIME }
		defer if !fast_exit {
			for &d in ads { tape.destroy_document(&d) }
			delete(ads)
		}
		bds, ok_db := collect_diff_patch_docs(&file_ob, src_b, "<stdin>" if o.files[1] == "-" else o.files[1], sp_b, fr_b, read_opts_of(&file_ob, sp_b, runner, xml_transcoded = vb.transcoded), stderr_w, alloc)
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
			if len(o.diff_ignore_paths) > 0 {
				for po in patch.ops {
					if !patch_op_ignored(po.path, po.from, po.op == .Move || po.op == .Copy, o.diff_ignore_paths[:]) {
						any_ops = true
						break
					}
				}
			} else if len(patch.ops) > 0 {
				any_ops = true
			}
			pcode := print_rfc6902_patch(&osink, &patch, stderr_w, alloc, compact = len(ads) > 1, o = o)
			if !fast_exit { engine.destroy_diff_patch(&patch) }
			if pcode != EXIT_OK { return pcode }
		}
		if !out_stream_flush(&osink) { return report_stdout_error(stderr_w, osink.io_err) }
		return EXIT_FALSY if any_ops else EXIT_OK
	}

	da, build_a := build_diff_document(&file_oa, src_a, "<stdin>" if o.files[0] == "-" else o.files[0], sp_a, fr_a, read_opts_of(&file_oa, sp_a, runner, xml_transcoded = va.transcoded), stderr_w, alloc)
	if !build_a { return EXIT_RUNTIME }
	defer if !fast_exit { diff_doc_destroy(&da) }
	db, build_b := build_diff_document(&file_ob, src_b, "<stdin>" if o.files[1] == "-" else o.files[1], sp_b, fr_b, read_opts_of(&file_ob, sp_b, runner, xml_transcoded = vb.transcoded), stderr_w, alloc)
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
			if !pointer_matches_redact(ptr, o.diff_ignore_paths[:]) {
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
	if len(steps) == 0 { return "" }
	for s in steps {
		if v, ok := s.(tape.Name); ok {
			_ = append_pointer_seg(sb, string(v))
		} else if iv, iok := s.(tape.Index); iok {
			fmt.sbprintf(sb, "/%d", int(iv))
		}
	}
	return strings.to_string(sb^)
}

@(private = "file", optimization_mode = "favor_size")
patch_op_ignored :: proc(path, from: string, has_from: bool, ignore_paths: []string) -> bool {
	if len(ignore_paths) == 0 { return false }
	if pointer_matches_redact(path, ignore_paths) { return true }
	return has_from && pointer_matches_redact(from, ignore_paths)
}

@(private, optimization_mode = "favor_size")
build_rfc6902_patch_json :: proc(patch: ^engine.Diff_Patch, ignore_paths: []string, wopts: engine.Write_Options, alloc: runtime.Allocator) -> (txt: []u8, op_count: int, werr: engine.Write_Error, ok: bool) {
	tt: engine.Write_Token_Tape
	if engine.token_tape_start(&tt, false, 0, alloc) != nil { return nil, 0, nil, false }
	defer engine.token_tape_drop(&tt)
	if engine.token_tape_take(&tt, .Array, "") != nil { return nil, 0, nil, false }
	for po in patch.ops {
		if patch_op_ignored(po.path, po.from, po.op == .Move || po.op == .Copy, ignore_paths) {
			continue
		}
		op_name: string
		switch po.op {
		case .Add:     op_name = "add"
		case .Remove:  op_name = "remove"
		case .Replace: op_name = "replace"
		case .Move:    op_name = "move"
		case .Copy:    op_name = "copy"
		case .Test:    op_name = "test"
		}
		if engine.token_tape_take(&tt, .Object, "") != nil { return nil, 0, nil, false }
		if !tt_kv(&tt, "op", .String, op_name) { return nil, 0, nil, false }
		if po.op == .Move || po.op == .Copy {
			if !tt_kv(&tt, "from", .String, po.from) { return nil, 0, nil, false }
		}
		if !tt_kv(&tt, "path", .String, po.path) { return nil, 0, nil, false }
		if po.op == .Add || po.op == .Replace || po.op == .Test {
			if engine.token_tape_take(&tt, .Key, "value") != nil { return nil, 0, nil, false }
			if po.doc != nil && po.node != tape.NO_NODE {
				if engine.tokens_of(po.doc, po.node, &tt, engine.token_tape_take, alloc) != nil { return nil, 0, nil, false }
			} else if po.doc != nil && len(po.nodes) > 0 {
				if engine.token_tape_take(&tt, .Array, "") != nil { return nil, 0, nil, false }
				for n in po.nodes {
					if engine.tokens_of(po.doc, n, &tt, engine.token_tape_take, alloc) != nil { return nil, 0, nil, false }
				}
				if engine.token_tape_take(&tt, .Close, "") != nil { return nil, 0, nil, false }
			} else {
				if engine.token_tape_take(&tt, .Null, "") != nil { return nil, 0, nil, false }
			}
		}
		if engine.token_tape_take(&tt, .Close, "") != nil { return nil, 0, nil, false }
		op_count += 1
	}
	if engine.token_tape_take(&tt, .Close, "") != nil { return nil, 0, nil, false }
	doc, derr := engine.token_tape_document(&tt)
	if derr != nil { return nil, 0, nil, false }
	out, _, err := engine.write(&doc, engine.spec_of_id(.Json), wopts, alloc)
	if err != nil { return nil, 0, err, false }
	return out, op_count, nil, true
}

@(private = "file", optimization_mode = "favor_size")
print_rfc6902_patch :: proc(osink: ^Out_Stream, patch: ^engine.Diff_Patch, stderr_w: io.Writer, alloc: runtime.Allocator, compact := false, o: ^Options = nil) -> int {
	wopts := engine.Write_Options{indent = 0 if compact else 2}
	ignore_paths: []string
	if o != nil {
		ignore_paths = o.diff_ignore_paths[:]
		wopts = make_write_opts(o, engine.spec_of_id(.Json), 0 if (compact || o.compact) else o.indent)
		if compact {
			wopts.indent = 0
			wopts.tab = false
		}
	}
	txt, _, werr, ok := build_rfc6902_patch_json(patch, ignore_paths, wopts, alloc)
	if !ok {
		if werr != nil {
			emsg := write_error_string(werr, alloc)
			fmt.wprintf(stderr_w, "stury: error: %s\n", emsg)
			delete(emsg, alloc)
		}
		return EXIT_RUNTIME
	}
	defer delete(txt, alloc)
	if !out_stream_bytes_nl(osink, txt) {
		return report_stdout_error(stderr_w, osink.io_err)
	}
	return EXIT_OK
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

@(private, rodata)
FACT_JSON_NAMES := #partial [tape.Fact_Kind]string{
	.Comment        = "comment",
	.Comment_Inline = "comment_inline",
	.Comment_Foot   = "comment_foot",
	.Tag            = "tag",
	.Tag_Number     = "tag_number",
	.Anchor         = "anchor",
	.Attribute      = "attribute",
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

@(private = "file")
Attr_KV :: struct {
	k, v: string,
}

@(private = "file", optimization_mode = "favor_size")
free_attr_kvs :: proc(attrs: ^[dynamic]Attr_KV, alloc: runtime.Allocator) {
	for kv in attrs^ {
		delete(kv.k, alloc)
		delete(kv.v, alloc)
	}
	clear(attrs)
}

@(private = "file", optimization_mode = "favor_size")
collect_node_attrs :: proc(doc: ^tape.Document, node: tape.Node_Index, out: ^[dynamic]Attr_KV, alloc: runtime.Allocator) {
	free_attr_kvs(out, alloc)
	if doc == nil || node == tape.NO_NODE || len(doc.facts) == 0 { return }
	kstack, vstack: [128]u8
	for f in tape.facts_of(doc, node) {
		if f.kind != .Attribute { continue }
		kt, vt := tape.attribute(doc, f)
		ks, kown, kst := tape.decode_text(doc, kt, kstack[:], alloc)
		defer if kown != nil { delete(kown, alloc) }
		vs, vown, vst := tape.decode_text(doc, vt, vstack[:], alloc)
		defer if vown != nil { delete(vown, alloc) }
		if kst == .Ok && vst == .Ok {
			append(out, Attr_KV{k = strings.clone(ks, alloc), v = strings.clone(vs, alloc)})
		}
	}
	base_sort.by(out[:], proc(a, b: Attr_KV) -> bool {
		return a.k < b.k if a.k != b.k else a.v < b.v
	})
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
	is_inf := c.op != .Fact && ((inferred_a && c.op != .Added && node_is_inferred_scalar(doc_a, c.old_node)) || (inferred_b && c.op != .Removed && node_is_inferred_scalar(doc_b, c.new_node)))
	strings.write_string(sb, `{"path":`)
	write_steps(sb, c.path, true)
	fmt.sbprintf(sb, `,"op":"%s"`, DIFF_OP_NAMES[c.op])
	if c.op == .Fact {
		jname := FACT_JSON_NAMES[c.fact_kind]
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
print_diff_changes :: proc(osink: ^Out_Stream, doc_a, doc_b: ^tape.Document, changes: []engine.Diff_Change, as_json: bool, file: string, alloc: runtime.Allocator, inferred_a := false, inferred_b := false, color := false) -> bool {
	sb := strings.builder_make(alloc)
	defer strings.builder_destroy(&sb)
	old_attrs, new_attrs: [dynamic]Attr_KV
	old_attrs.allocator, new_attrs.allocator = alloc, alloc
	defer {
		free_attr_kvs(&old_attrs, alloc); delete(old_attrs)
		free_attr_kvs(&new_attrs, alloc); delete(new_attrs)
	}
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
		ot, ow := c.old_text, false
		nt, nw := c.new_text, false
		if c.op != .Fact {
			if c.op != .Added { ot, ow = node_json_text(doc_a, c.old_node, c.old_text, alloc) }
			if c.op != .Removed { nt, nw = node_json_text(doc_b, c.new_node, c.new_text, alloc) }
		}
		defer {
			if ow { delete(ot, alloc) }
			if nw { delete(nt, alloc) }
		}
		if as_json {
			write_diff_change_json(&sb, doc_a, doc_b, c, ot, nt, inferred_a, inferred_b)
			strings.write_byte(&sb, '\n')
		} else if c.op == .Fact && c.fact_kind == .Attribute {
			collect_node_attrs(doc_a, c.old_node, &old_attrs, alloc)
			collect_node_attrs(doc_b, c.new_node, &new_attrs, alloc)
			ia, ib := 0, 0
			for ia < len(old_attrs) || ib < len(new_attrs) {
				if ia < len(old_attrs) && ib < len(new_attrs) && old_attrs[ia].k == new_attrs[ib].k {
					key := old_attrs[ia].k
					end_a, end_b := ia + 1, ib + 1
					for end_a < len(old_attrs) && old_attrs[end_a].k == key { end_a += 1 }
					for end_b < len(new_attrs) && new_attrs[end_b].k == key { end_b += 1 }
					if end_a - ia == 1 && end_b - ib == 1 {
						if old_attrs[ia].v != new_attrs[ib].v {
							write_fact_diff_line(&sb, c.path, "&", key, old_attrs[ia].v, new_attrs[ib].v, true, true, color)
						}
					} else {
						pa, pb := ia, ib
						for pa < end_a || pb < end_b {
							if pa < end_a && pb < end_b && old_attrs[pa].v == new_attrs[pb].v {
								pa += 1; pb += 1
							} else if pb >= end_b || (pa < end_a && old_attrs[pa].v < new_attrs[pb].v) {
								write_fact_diff_line(&sb, c.path, "&", key, old_attrs[pa].v, "", true, false, color)
								pa += 1
							} else {
								write_fact_diff_line(&sb, c.path, "&", key, "", new_attrs[pb].v, false, true, color)
								pb += 1
							}
						}
					}
					ia, ib = end_a, end_b
				} else if ib >= len(new_attrs) || (ia < len(old_attrs) && old_attrs[ia].k < new_attrs[ib].k) {
					write_fact_diff_line(&sb, c.path, "&", old_attrs[ia].k, old_attrs[ia].v, "", true, false, color)
					ia += 1
				} else {
					write_fact_diff_line(&sb, c.path, "&", new_attrs[ib].k, "", new_attrs[ib].v, false, true, color)
					ib += 1
				}
			}
		} else if c.op == .Fact {
			step := FACT_STEP_NAMES[c.fact_kind]
			write_fact_diff_line(&sb, c.path, "", step if step != "" else "@fact", ot, nt, ot != "", nt != "" || ot == "", color)
		} else {
			is_inf := (inferred_a && c.op != .Added && node_is_inferred_scalar(doc_a, c.old_node)) || (inferred_b && c.op != .Removed && node_is_inferred_scalar(doc_b, c.new_node))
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
	strings.write_byte(sb, '[' if as_json else '.')
	for s, i in steps {
		if as_json && i > 0 { strings.write_byte(sb, ',') }
		if v, ok := s.(tape.Name); ok {
			if as_json {
				write_json_escaped_string(sb, string(v))
			} else {
				fmt.sbprintf(sb, ".%s" if i > 0 else "%s", string(v))
			}
		} else if iv, iok := s.(tape.Index); iok {
			fmt.sbprintf(sb, "%d" if as_json else "[%d]", int(iv))
		} else if as_json {
			strings.write_string(sb, "null")
		}
	}
	if as_json { strings.write_byte(sb, ']') }
}
