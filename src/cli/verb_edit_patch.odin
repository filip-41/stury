package cli

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:io"
import "core:slice"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/query"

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
		if rerr, rmsg := render_table_writer_end(&rtw); rerr != nil {
			msg := rmsg if rmsg != "" else write_error_string(rerr, alloc)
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
apply_patch_to_value :: proc(
	h: ^query.Heap,
	inp, patch_val: query.Value,
	is_merge: bool,
	disp: string,
	stderr_w: io.Writer,
	ci_ptr: ^CI_Report,
	any_out, last_falsy: ^bool,
) -> (patched: query.Value, ok: bool) {
	pst: query.Status
	if is_merge {
		patched, pst = query.apply_merge_patch(h, inp, patch_val)
	} else {
		patched, pst = query.apply_patch(h, inp, patch_val)
	}
	if pst != .Ok {
		err := query.take_error(h)
		msg := err.detail if err.detail != "" else "patch failed"
		edit_fail_msg(ci_ptr, stderr_w, disp, "stury: edit", msg)
		query.destroy_error(h, &err)
		return query.ABSENT, false
	}
	pt := query.type_of(patched)
	any_out^, last_falsy^ = true, (pt == .Null || pt == .False)
	return patched, true
}

@(private = "file")
patch_one_doc :: proc(
	o: ^Options,
	file_o: ^Options,
	src: []u8,
	sp: engine.Spec,
	ro: tape.Options,
	patch_doc: tape.Document,
	is_merge, same_fmt: bool,
	file_eopts: engine.Edit_Options,
	file_yopts: tape.Yaml_Options,
	disp: string,
	stderr_w: io.Writer,
	ci_ptr: ^CI_Report,
	any_out, last_falsy: ^bool,
	alloc: runtime.Allocator,
	place_src: []u8 = nil,
	place_off: u64 = 0,
	dropped_out: ^tape.Facts = nil,
	unshared_out: ^[dynamic]engine.Edit_Unshare_Event = nil,
) -> (out: []u8, code: int) {
	no_snip := len(file_o.redact_paths) > 0
	doc, berr := engine.build(src, sp, ro, alloc)
	if berr != nil {
		_ = report_tape_error(ci_ptr, stderr_w, disp, berr, src, sp, false, place_src, place_off, no_snippet = no_snip)
		return nil, EXIT_RUNTIME
	}

	h: query.Heap
	query.heap_init(&h, alloc, memory_limit = o.budget.memory, depth = int(o.budget.depth))
	defer query.heap_destroy(&h)

	patch_val, pv_st := query.document_value(&h, patch_doc, owned = false)
	if pv_st != .Ok {
		tape.destroy_document(&doc)
		fmt.wprintln(stderr_w, "stury: error: out of memory")
		return nil, EXIT_RUNTIME
	}
	defer query.release(&h, patch_val)

	in_facts := doc_fact_kinds(&doc) if !same_fmt else {}
	anchor_src: []u8
	defer delete(anchor_src, alloc)
	out_val: query.Value
	defer if out_val.kind != .Absent { query.release(&h, out_val) }

	if same_fmt || (file_eopts.edit_anchors && .Alias in doc.present) {
		inp, ov, ost := query.overlay_from_doc(&h, doc, doc_owned = true)
		if ost != .Ok {
			tape.destroy_document(&doc)
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			return nil, EXIT_RUNTIME
		}
		defer query.release(&h, inp)
		doc_inp, _ := query.overlay_base_root(inp)
		defer query.release(&h, doc_inp)

		patched, pok := apply_patch_to_value(&h, doc_inp, patch_val, is_merge, disp, stderr_w, ci_ptr, any_out, last_falsy)
		if !pok {
			return nil, EXIT_RUNTIME
		}
		defer query.release(&h, patched)

		cres, cerr := engine.reconcile_edit(&h, ov, patched, sp, file_eopts, alloc, file_yopts)
		if cerr != nil {
			engine.destroy_commit_result(&cres)
			msg := edit_error_text(cerr, alloc)
			edit_fail_msg(ci_ptr, stderr_w, disp, "stury: edit refused", msg)
			delete(msg, alloc)
			return nil, EXIT_RUNTIME
		}
		edit_append_unshared(unshared_out, cres.unshared, alloc)
		cloned, cl_err := slice.clone(cres.bytes, alloc)
		engine.destroy_commit_result(&cres)
		if cl_err != nil {
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			return nil, EXIT_RUNTIME
		}
		if same_fmt {
			return cloned, EXIT_OK
		}
		anchor_src = cloned
		doc2, berr2 := engine.build(anchor_src, sp, ro, alloc)
		if berr2 != nil {
			_ = report_tape_error(ci_ptr, stderr_w, disp, berr2, anchor_src, sp, false, no_snippet = no_snip)
			return nil, EXIT_RUNTIME
		}
		v2, v2st := query.document_value(&h, doc2, owned = true)
		if v2st != .Ok {
			tape.destroy_document(&doc2)
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			return nil, EXIT_RUNTIME
		}
		out_val = v2
	} else {
		inp, ist := query.document_value(&h, doc, owned = true)
		if ist != .Ok {
			tape.destroy_document(&doc)
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			return nil, EXIT_RUNTIME
		}
		defer query.release(&h, inp)

		patched, pok := apply_patch_to_value(&h, inp, patch_val, is_merge, disp, stderr_w, ci_ptr, any_out, last_falsy)
		if !pok {
			return nil, EXIT_RUNTIME
		}
		out_val = patched
	}

	ser, sok := serialize_patched_value(file_o, &h, out_val, file_o.to_spec, disp, stderr_w, alloc, ci_ptr)
	if !sok {
		return nil, EXIT_RUNTIME
	}
	if ci_ptr == nil && in_facts != {} && dropped_out != nil {
		comment_mask :: tape.Facts{.Comment, .Comment_Inline, .Comment_Foot}
		if (in_facts & comment_mask) != {} {
			keeps_comments := false
			if file_o.to_render == .None {
				if te, tok := engine.entry_of_spec(file_o.to_spec); tok && te.format != nil {
					keeps_comments = (.Comment in te.format.facts) if !te.tabular else (file_o.dsv_out.comment != 0)
				}
			}
			if !keeps_comments {
				dropped_out^ += {.Comment}
			}
		}
		if .Attribute in in_facts {
			keeps_attrs := false
			if file_o.to_render == .None {
				if te, tok := engine.entry_of_spec(file_o.to_spec); tok && te.format != nil {
					keeps_attrs = .Attribute in te.format.facts
				}
			}
			if !keeps_attrs {
				dropped_out^ += {.Attribute}
			}
		}
	}
	return ser, EXIT_OK
}

// Parses a patch file into one or more patch documents. A single RFC 6902
// patch document keeps the legacy meaning (the same patch applies to every
// input document); several concatenated patch documents (as emitted by
// `diff --emit-patch` for multi-document inputs) apply positionally, one
// per input document. Merge patches are never split: they stay a single
// document applied to every input document.
@(private = "file")
collect_patch_docs :: proc(src: []u8, sp: engine.Spec, ro: tape.Options, is_merge, no_snip: bool, alloc: runtime.Allocator) -> (docs: [dynamic]tape.Document, err: tape.Error, ok: bool) {
	single, serr := engine.build(src, sp, ro, alloc)
	if serr == nil {
		docs.allocator = alloc
		if _, aerr := append(&docs, single); aerr != nil {
			tape.destroy_document(&single)
			delete(docs)
			return {}, aerr, false
		}
		return docs, nil, true
	}
	e, _ := engine.entry_of_spec(sp)
	if is_merge || e.family != .Json { return {}, serr, false }
	cdocs, cok := collect_record_docs(src, sp, .Concatenated, ro, alloc, no_snippet = no_snip)
	if !cok || len(cdocs) <= 1 {
		for &d in cdocs { tape.destroy_document(&d) }
		delete(cdocs)
		return {}, serr, false
	}
	return cdocs, nil, true
}

@(private = "file")
check_patch_doc_count :: proc(patch_n, doc_n: int, ci_ptr: ^CI_Report, stderr_w: io.Writer, disp: string, alloc: runtime.Allocator) -> bool {
	if patch_n == 1 || patch_n == doc_n { return true }
	msg := fmt.aprintf("patch has %d documents but input has %d %s", patch_n, doc_n, "document" if doc_n == 1 else "documents", allocator = alloc)
	edit_fail_msg(ci_ptr, stderr_w, disp, "stury: edit", msg)
	delete(msg, alloc)
	return false
}

@(private)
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
	patch_o := o^
	pv, pv_ok := read_input_view(patch_path, stdin_override if patch_path == "-" else nil, stderr_w, alloc, max_memory = patch_o.budget.memory, is_binary = entry_skips_magic_decomp(pe), opts = &patch_o, spec_hint = patch_sp)
	if !pv_ok { return EXIT_RUNTIME if pv.data_err else EXIT_USAGE }
	defer if !fast_exit { input_view_release(&pv) }

	no_snip := len(o.redact_paths) > 0
	patch_disp := "<stdin>" if patch_path == "-" else patch_path
	patch_docs, pberr, pok := collect_patch_docs(pv.data, patch_sp, read_opts_of(&patch_o, patch_sp, nil, xml_transcoded = pv.transcoded), is_merge, no_snip, alloc)
	if !pok {
		_ = print_tape_error(stderr_w, patch_disp, pberr, pv.data, patch_sp, no_snippet = no_snip)
		return EXIT_RUNTIME
	}
	defer if !fast_exit {
		for &d in patch_docs { tape.destroy_document(&d) }
		delete(patch_docs)
	}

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
		file_eopts := engine.Edit_Options{budget = file_o.budget, reflow = file_o.reflow, edit_anchors = file_o.edit_anchors, overwrite_formulas = file_o.overwrite_formulas, indent = 0 if file_o.compact else u8(max(file_o.indent, 0)), tab = file_o.tab && !file_o.compact}
		file_yopts := tape.Yaml_Options{dialect = file_o.yaml_schema} if file_o.yaml_schema_set else {}
		disp := "<stdin>" if p == "-" else p
		explicit_spec := file_spec_is_explicit(&file_o, p, alloc)
		sp, fr := detect_file_spec(&file_o, p, alloc)
		e, _ := engine.entry_of_spec(sp)
		skip_rel := fast_exit && pidx == len(paths) - 1

		v, rok := read_input_view_ci(ci_ptr, p, stdin_override, stderr_w, alloc, allow_mmap = !o.in_place, max_memory = o.budget.memory, is_binary = entry_skips_magic_decomp(e), opts = &file_o, spec_hint = sp if explicit_spec else nil)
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
		if !explicit_spec {
			sp, fr, _ = resolve_input_spec(&file_o, p, src, alloc)
			e, _ = engine.entry_of_spec(sp)
		}
		if is_markdown_path(p) {
			fm, fm_sp, fm_ok := markdown_frontmatter_prepare(&file_o, src, sp, e, disp, stderr_w, ci_ptr)
			if !fm_ok {
				worst = max(worst, EXIT_RUNTIME)
				continue
			}
			if bad_idx, ok_b := edit_docs_check_bounds(&file_o, 1); !ok_b {
				msg := fmt.aprintf("document index %d out of range (file has 1 document)", bad_idx, allocator = alloc)
				edit_fail_msg(ci_ptr, stderr_w, disp, "stury: edit", msg)
				delete(msg, alloc)
				worst = max(worst, EXIT_RUNTIME)
				continue
			}
			if !check_patch_doc_count(len(patch_docs), 1, ci_ptr, stderr_w, disp, alloc) {
				worst = max(worst, EXIT_RUNTIME)
				continue
			}
			fm_ro := read_opts_of(&file_o, fm_sp, runner, xml_transcoded = v.transcoded)
			fm_src := src[fm.fm_lo:fm.fm_hi]
			fm_same_fmt := !file_o.has_to || (file_o.to_render == .None && file_o.to_spec == fm_sp && file_o.to_framing == .Single)
			fm_dropped: tape.Facts
			fm_unshared := make([dynamic]engine.Edit_Unshare_Event, alloc)
			defer if !skip_rel { edit_destroy_unshared(&fm_unshared, alloc) }
			edited_fm, pcode := patch_one_doc(o, &file_o, fm_src, fm_sp, fm_ro, patch_docs[0], is_merge, fm_same_fmt, file_eopts, file_yopts, disp, stderr_w, ci_ptr, &any_out, &last_falsy, alloc, src, u64(fm.fm_lo), &fm_dropped, &fm_unshared)
			if pcode != EXIT_OK {
				worst = max(worst, pcode)
				continue
			}
			defer if !skip_rel { delete(edited_fm, alloc) }
			out_bytes: []u8
			out_owned := false
			if fm_same_fmt {
				jerr: runtime.Allocator_Error
				out_bytes, jerr = markdown_frontmatter_rejoin(src, fm, edited_fm, alloc)
				if jerr != nil {
					fmt.wprintln(stderr_w, "stury: error: out of memory")
					worst = max(worst, EXIT_RUNTIME)
					continue
				}
				out_owned = true
			} else {
				out_bytes = edited_fm
			}
			defer if out_owned && !skip_rel { delete(out_bytes, alloc) }
			if ci_ptr == nil && fm_dropped != {} {
				write_dropped_facts_note(stderr_w, disp, fm_dropped)
			}
			maybe_write_inferred_facts_note(&file_o, ci_ptr, stderr_w, disp, fm_sp)
			edit_emit_unshare_notes(fm_unshared[:], disp, stderr_w, ci_ptr, alloc)
			if file_o.diff_preview {
				if !edit_emit_unshare_diff(fm_unshared[:], osink, alloc) {
					return report_stdout_error(stderr_w, osink.io_err)
				}
				if file_o.to_render != .None {
					if !write_unified_diff(osink, disp, src, out_bytes, false, alloc, o.budget.memory, color = o.color_mode == .Always) {
						if osink.failed { return report_stdout_error(stderr_w, osink.io_err) }
						fmt.wprintln(stderr_w, "stury: error: out of memory")
						return EXIT_RUNTIME
					}
				} else {
					out_sp := fm_sp if fm_same_fmt else file_o.to_spec
					out_fr := engine.Framing.Single if fm_same_fmt else file_o.to_framing
					da, ok_da := build_diff_document(&file_o, fm_src, disp, fm_sp, .Single, fm_ro, stderr_w, alloc)
					defer if ok_da { diff_doc_destroy(&da) }
					db, ok_db := build_diff_document(&file_o, edited_fm, disp, out_sp, out_fr, read_opts_of(&file_o, out_sp, runner), stderr_w, alloc)
					defer if ok_db { diff_doc_destroy(&db) }
					if ok_da && ok_db {
						if dr, derr := engine.diff_documents(&da.doc, &db.doc, {facts = fm_same_fmt, max_depth = int(o.budget.depth)}, alloc); derr == nil {
							defer engine.destroy_diff_result(&dr)
							if !print_diff_changes(osink, &da.doc, &db.doc, dr.changes, false, disp if multi_files else "", alloc, color = o.color_mode == .Always) {
								return report_stdout_error(stderr_w, osink.io_err)
							}
						}
					}
				}
			}
			file_changed := false
			out_e, _ := engine.entry_of_spec(fm_sp if fm_same_fmt else file_o.to_spec)
			out_bin := out_e.binary if (!fm_same_fmt && file_o.to_render == .None) else false
			out_code := commit_file_output(o, p, disp, src, out_bytes, "would change", osink, stderr_w, alloc, &file_changed, ci_ptr, "edit.changed", "File would change under edit", out_bin, in_comp = v.compressed, in_enc = v.orig_encoding, in_had_bom = v.orig_had_bom)
			if file_changed { changed_count += 1 }
			if out_code == EXIT_USAGE && osink.failed {
				return report_stdout_error(stderr_w, osink.io_err)
			}
			worst = max(worst, out_code)
			continue
		}
		if !e.tabular && fr == .Seq && !seq_has_valid_leading_rs(src) {
			worst = max(worst, report_seq_missing_rs(stderr_w, disp))
			continue
		}
		ro := read_opts_of(&file_o, sp, runner, xml_transcoded = v.transcoded)
		if e.family == .Json && fr == .Single && is_empty_after_bom(src) {
			if ci_ptr != nil {
				_ = ci_record_empty_json(ci_ptr, disp)
			} else {
				fmt.wprintf(stderr_w, "stury: parse error (%s): empty input\n", disp)
			}
			worst = max(worst, EXIT_RUNTIME)
			continue
		}

		same_fmt := !file_o.has_to || (file_o.to_render == .None && file_o.to_spec == sp && file_o.to_framing == fr)
		file_no_snip := len(file_o.redact_paths) > 0
		file_dropped: tape.Facts
		edited: []u8
		defer if !skip_rel { delete(edited, alloc) }
		unshared := make([dynamic]engine.Edit_Unshare_Event, alloc)
		defer if !skip_rel { edit_destroy_unshared(&unshared, alloc) }

		need_single_doc := true
		is_rec_stream := !e.tabular && (fr == .Lines || fr == .Seq)
		if is_rec_stream || edit_can_multi_doc(e, fr) {
			rec_fr := fr if is_rec_stream else engine.Framing.Concatenated
			recs, recs_ok := edit_collect_record_spans(src, sp, rec_fr, ro, disp, stderr_w, ci_ptr, alloc, no_snippet = file_no_snip)
			if !recs_ok {
				worst = max(worst, EXIT_RUNTIME)
				continue
			}
			defer delete(recs)
			if bad_idx, ok_b := edit_docs_check_bounds(&file_o, len(recs)); !ok_b {
				msg := fmt.aprintf("document index %d out of range (file has %d %s)", bad_idx, len(recs), "document" if len(recs) == 1 else "documents", allocator = alloc)
				edit_fail_msg(ci_ptr, stderr_w, disp, "stury: edit", msg)
				delete(msg, alloc)
				worst = max(worst, EXIT_RUNTIME)
				continue
			}
			if !check_patch_doc_count(len(patch_docs), len(recs), ci_ptr, stderr_w, disp, alloc) {
				worst = max(worst, EXIT_RUNTIME)
				continue
			}
			if is_rec_stream || len(recs) > 1 {
				need_single_doc = false
				out_e := e
				if !same_fmt && file_o.to_render == .None {
					out_e, _ = engine.entry_of_spec(file_o.to_spec)
				}
				if same_fmt && (is_rec_stream || e.family == .Json) {
					outs := make([dynamic]Edit_Part, 0, len(recs), alloc)
					defer {
						for pt in outs { delete(pt.bytes, alloc) }
						delete(outs)
					}
					doc_failed := false
					for spn, doc_idx in recs {
						rec := src[spn.lo:spn.end]
						pb: []u8
						if !edit_docs_includes(&file_o, doc_idx) {
							cl_err: runtime.Allocator_Error
							pb, cl_err = slice.clone(rec, alloc)
							if cl_err != nil {
								fmt.wprintln(stderr_w, "stury: error: out of memory")
								doc_failed = true
								worst = max(worst, EXIT_RUNTIME)
								break
							}
							any_out = true
						} else {
							pd := patch_docs[0] if len(patch_docs) == 1 else patch_docs[doc_idx]
							pcode: int
							pb, pcode = patch_one_doc(o, &file_o, rec, sp, ro, pd, is_merge, same_fmt, file_eopts, file_yopts, disp, stderr_w, ci_ptr, &any_out, &last_falsy, alloc, src, spn.lo, &file_dropped, &unshared)
							if pcode != EXIT_OK {
								doc_failed = true
								worst = max(worst, pcode)
								break
							}
						}
						if _, aerr := append(&outs, Edit_Part{span_idx = doc_idx, bytes = pb}); aerr != nil {
							delete(pb, alloc)
							fmt.wprintln(stderr_w, "stury: error: out of memory")
							doc_failed = true
							worst = max(worst, EXIT_RUNTIME)
							break
						}
					}
					if doc_failed { continue }
					joined, jok := edit_join_records(src, recs[:], outs[:], rec_fr, alloc)
					if !jok {
						fmt.wprintln(stderr_w, "stury: error: out of memory")
						worst = max(worst, EXIT_RUNTIME)
						continue
					}
					edited = joined
				} else {
					out := make([dynamic]u8, 0, len(src), alloc)
					keep := false
					defer if !keep { delete(out) }
					if same_fmt && len(recs) > 0 && recs[0].lo > 0 {
						append(&out, ..src[:recs[0].lo])
					}
					doc_failed := false
					for spn, doc_idx in recs {
						rec := src[spn.lo:spn.end]
						if !edit_docs_includes(&file_o, doc_idx) {
							any_out = true
							unpatched: []u8
							unpatched_owned := false
							if same_fmt {
								unpatched = rec
							} else {
								to_sp := file_o.to_spec
								wopts := make_write_opts(&file_o, to_sp, 0 if file_o.compact else file_o.indent)
								ubuf: bytes.Buffer
								bytes.buffer_init_allocator(&ubuf, 0, len(rec), alloc)
								udr, uerr := engine.format_to(bytes.buffer_to_stream(&ubuf), rec, sp, to_sp, ro, wopts, alloc)
								if uerr != nil {
									bytes.buffer_destroy(&ubuf)
									_ = report_format_error(uerr, disp, rec, sp, osink, stderr_w, alloc, src, spn.lo, to_sp = to_sp, ro = ro, ci_rep = ci_ptr, no_snippet = no_snip)
									doc_failed = true
									worst = max(worst, EXIT_RUNTIME)
									break
								}
								file_dropped += udr
								unpatched = bytes.buffer_to_bytes(&ubuf)
								unpatched_owned = true
							}
							defer if unpatched_owned { delete(unpatched, alloc) }
							if out_e.family == .Yaml && doc_idx > 0 {
								if len(out) > 0 && out[len(out) - 1] != '\n' { append(&out, '\n') }
								if !yaml_has_doc_start(unpatched) && !yaml_ends_with_doc_end(out[:]) {
									append(&out, "---\n")
								}
							}
							append(&out, ..unpatched)
							if !out_e.binary && (doc_idx + 1 < len(recs) || !same_fmt) && len(unpatched) > 0 && unpatched[len(unpatched) - 1] != '\n' {
								append(&out, '\n')
							}
							continue
						}
						pd := patch_docs[0] if len(patch_docs) == 1 else patch_docs[doc_idx]
						pb, pcode := patch_one_doc(o, &file_o, rec, sp, ro, pd, is_merge, same_fmt, file_eopts, file_yopts, disp, stderr_w, ci_ptr, &any_out, &last_falsy, alloc, src, spn.lo, &file_dropped, &unshared)
						if pcode != EXIT_OK {
							doc_failed = true
							worst = max(worst, pcode)
							break
						}
						if out_e.family == .Yaml && doc_idx > 0 {
							if len(out) > 0 && out[len(out) - 1] != '\n' { append(&out, '\n') }
							if !yaml_has_doc_start(pb) && !yaml_ends_with_doc_end(out[:]) {
								append(&out, "---\n")
							}
						}
						append(&out, ..pb)
						need_nl := !out_e.binary && (len(pb) == 0 || pb[len(pb) - 1] != '\n')
						delete(pb, alloc)
						if need_nl { append(&out, '\n') }
					}
					if doc_failed { continue }
					if same_fmt && len(recs) > 0 && recs[len(recs) - 1].end < u64(len(src)) {
						append(&out, ..src[recs[len(recs) - 1].end:])
					}
					keep = true
					edited = out[:]
				}
			}
		}
		if need_single_doc {
			if bad_idx, ok_b := edit_docs_check_bounds(&file_o, 1); !ok_b {
				msg := fmt.aprintf("document index %d out of range (file has 1 document)", bad_idx, allocator = alloc)
				edit_fail_msg(ci_ptr, stderr_w, disp, "stury: edit", msg)
				delete(msg, alloc)
				worst = max(worst, EXIT_RUNTIME)
				continue
			}
			if !check_patch_doc_count(len(patch_docs), 1, ci_ptr, stderr_w, disp, alloc) {
				worst = max(worst, EXIT_RUNTIME)
				continue
			}
			ed, pcode := patch_one_doc(o, &file_o, src, sp, ro, patch_docs[0], is_merge, same_fmt, file_eopts, file_yopts, disp, stderr_w, ci_ptr, &any_out, &last_falsy, alloc, dropped_out = &file_dropped, unshared_out = &unshared)
			if pcode != EXIT_OK {
				worst = max(worst, pcode)
				continue
			}
			edited = ed
		}
		if ci_ptr == nil && file_dropped != {} {
			write_dropped_facts_note(stderr_w, disp, file_dropped)
		}
		maybe_write_inferred_facts_note(&file_o, ci_ptr, stderr_w, disp, sp)
		edit_emit_unshare_notes(unshared[:], disp, stderr_w, ci_ptr, alloc)

		if file_o.diff_preview {
			if !edit_emit_unshare_diff(unshared[:], osink, alloc) {
				return report_stdout_error(stderr_w, osink.io_err)
			}
			if file_o.to_render != .None {
				if !write_unified_diff(osink, disp, src, edited, e.binary, alloc, o.budget.memory, color = o.color_mode == .Always) {
					if osink.failed { return report_stdout_error(stderr_w, osink.io_err) }
					fmt.wprintln(stderr_w, "stury: error: out of memory")
					return EXIT_RUNTIME
				}
			} else {
				out_sp := sp if same_fmt else file_o.to_spec
				out_fr := fr if same_fmt else file_o.to_framing
				da, ok_da := build_diff_document(&file_o, src, disp, sp, fr, ro, stderr_w, alloc)
				defer if ok_da { diff_doc_destroy(&da) }
				db, ok_db := build_diff_document(&file_o, edited, disp, out_sp, out_fr, read_opts_of(&file_o, out_sp, runner), stderr_w, alloc)
				defer if ok_db { diff_doc_destroy(&db) }
				if ok_da && ok_db {
					if dr, derr := engine.diff_documents(&da.doc, &db.doc, {facts = same_fmt, max_depth = int(o.budget.depth)}, alloc); derr == nil {
						defer engine.destroy_diff_result(&dr)
						if !print_diff_changes(osink, &da.doc, &db.doc, dr.changes, false, disp if multi_files else "", alloc, color = o.color_mode == .Always) {
							return report_stdout_error(stderr_w, osink.io_err)
						}
					}
				}
			}
		}

		file_changed := false
		out_e := e
		if !same_fmt && file_o.to_render == .None {
			out_e, _ = engine.entry_of_spec(file_o.to_spec)
		}
		out_code := commit_file_output(o, p, disp, src, edited, "would change", osink, stderr_w, alloc, &file_changed, ci_ptr, "edit.changed", "File would change under edit", out_e.binary, in_comp = v.compressed, in_enc = v.orig_encoding, in_had_bom = v.orig_had_bom)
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
