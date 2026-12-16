package cli

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:io"
import "core:slice"
import "core:strings"
import "core:sync"
import "stury:engine"
import "stury:lang/jq"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:stury"

// Format-preserving document editing (`stury edit`).

@(private)
Edit_Span :: struct { lo, end: u64 }
@(private)
Edit_Part :: struct { span_idx: int, bytes: []u8, passthrough: bool }

@(private = "file", optimization_mode = "favor_size")
edit_record_slice :: proc(
	o: ^Options, sh: ^Shared_Query_State, worker: ^Query_Worker,
	dw: ^Edit_Doc_Where_State,
	rec: []u8, span_idx: int, rlo: u64, strict_one: bool,
	sp: engine.Spec, ro: tape.Options, disp: string, stderr_w: io.Writer,
	alloc: runtime.Allocator, src: []u8, ci_rep: ^CI_Report, file_idx: int,
	bguard: ^Locked_Allocator,
	outs: ^[dynamic]Edit_Part, any_out, last_falsy: ^bool, unshared: ^[dynamic]engine.Edit_Unshare_Event,
) -> (exit_code: int, halted: bool) {
	skip_doc, dw_hlt, dw_ec := edit_should_skip_doc(dw, o, span_idx, rec, sp, ro, disp, stderr_w, alloc, src, rlo, ci_rep, file_idx, bguard)
	if dw_hlt || dw_ec != EXIT_OK { return dw_ec, dw_hlt }
	if skip_doc {
		cloned, cl_err := slice.clone(rec, alloc)
		if cl_err != nil {
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			return EXIT_RUNTIME, false
		}
		any_out^ = true
		if _, aerr := append(outs, Edit_Part{span_idx = span_idx, bytes = cloned, passthrough = true}); aerr != nil {
			delete(cloned, alloc)
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			return EXIT_RUNTIME, false
		}
		return EXIT_OK, false
	}
	parts, lf, hlt, ec := edit_run_doc(o, sh, worker, rec, sp, ro, strict_one, disp, stderr_w, alloc, src, rlo, ci_rep, doc_index = span_idx, unshared_out = unshared, file_idx = file_idx)
	defer delete(parts)
	if hlt { return ec, true }
	if ec != EXIT_OK { return EXIT_RUNTIME, false }
	for pb, pbi in parts {
		any_out^, last_falsy^ = true, lf
		if _, aerr := append(outs, Edit_Part{span_idx = span_idx, bytes = pb}); aerr != nil {
			for rem_pb in parts[pbi:] { delete(rem_pb, alloc) }
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			return EXIT_RUNTIME, false
		}
	}
	return EXIT_OK, false
}

@(private)
edit_can_multi_doc :: proc "contextless" (e: engine.Format_Entry, fr: engine.Framing) -> bool {
	return !e.tabular && ((fr == .Single && (.Multi_Doc_Edit in e.caps || .Concat_Promote in e.caps)) || fr == .Concatenated)
}

@(private)
edit_budget_alloc :: proc "contextless" (sh: ^Shared_Query_State, fallback: runtime.Allocator) -> runtime.Allocator {
	return sh.budget_alloc if (sh != nil && sh.budget_alloc.procedure != nil) else fallback
}

@(private)
edit_budget_exceeded :: proc(bguard: ^Locked_Allocator, o: ^Options, is_alloc := false) -> bool {
	if bguard != nil && sync.atomic_load(&bguard.exceeded) != 0 {
		return true
	}
	return is_alloc && o != nil && o.budget.memory > 0
}

@(private)
edit_err_is_alloc :: proc "contextless" (err: engine.Edit_Error) -> bool {
	_, ok := err.(runtime.Allocator_Error)
	return ok
}

@(private)
tape_err_is_alloc :: proc "contextless" (err: tape.Error) -> bool {
	_, ok := err.(runtime.Allocator_Error)
	return ok
}

@(private)
edit_report_oom :: proc(ci_rep: ^CI_Report, stderr_w: io.Writer, disp: string, o: ^Options, bguard: ^Locked_Allocator, is_alloc := true) {
	if edit_budget_exceeded(bguard, o, is_alloc) {
		if ci_rep != nil {
			_ = ci_record_tape_error(ci_rep, disp, tape.Exceeded{at = tape.NO_BYTE, kind = .Memory}, nil, nil)
		} else {
			_ = print_tape_error(stderr_w, disp, tape.Exceeded{at = tape.NO_BYTE, kind = .Memory}, nil, nil)
		}
		return
	}
	fmt.wprintln(stderr_w, "stury: error: out of memory")
}

@(private)
edit_collect_record_spans :: proc(
	src: []u8,
	sp: engine.Spec,
	fr: engine.Framing,
	ro: tape.Options,
	disp: string,
	stderr_w: io.Writer,
	ci_rep: ^CI_Report,
	alloc: runtime.Allocator,
	no_snippet := false,
) -> (spans: [dynamic]Edit_Span, ok: bool) {
	spans, _ = make([dynamic]Edit_Span, alloc)
	it, open_ok := rec_loop_open(src, sp, fr, ro, false, disp, io.Writer{} if ci_rep != nil else stderr_w, alloc, no_snippet = no_snippet)
	if !open_ok {
		if ci_rep != nil { _ = ci_record_tape_error(ci_rep, disp, it.open_err, src, sp, no_snippet = no_snippet) }
		delete(spans)
		return nil, false
	}
	defer rec_loop_close(&it)
	for _, rinfo, err in rec_loop_next(&it) {
		if err != nil {
			_ = report_tape_error(ci_rep, stderr_w, disp, err, src, sp, no_snippet = no_snippet)
			delete(spans)
			return nil, false
		}
		end_pos := rinfo.hi
		for fr == .Seq && end_pos > rinfo.lo && (src[end_pos - 1] == ' ' || src[end_pos - 1] == '\t' || src[end_pos - 1] == '\r' || src[end_pos - 1] == '\n') {
			end_pos -= 1
		}
		if _, aerr := append(&spans, Edit_Span{lo = rinfo.lo, end = end_pos}); aerr != nil {
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			delete(spans)
			return nil, false
		}
	}
	if it.tail_err != nil {
		if ci_rep != nil { _ = ci_record_tape_error(ci_rep, disp, it.tail_err, src, sp, no_snippet = no_snippet) }
		delete(spans)
		return nil, false
	}
	return spans, true
}

@(private)
Edit_Doc_Where_State :: struct {
	active: bool,
	prog:   ^jq.Program,
	plan:   jq.Plan,
	sh:     ^Shared_Query_State,
	worker: ^Query_Worker,
}

@(private = "file")
edit_compile_doc_where :: proc(o: ^Options, stderr_w: io.Writer, alloc: runtime.Allocator) -> (prog: ^jq.Program, ok: bool, code: int) {
	dw_expr, has_dw := o.doc_where.?
	if !has_dw { return nil, true, EXIT_OK }
	dw_o := o^
	dw_o.filter = dw_expr
	dw_o.from_file = false
	return compile_jq_cmd(&dw_o, stderr_w, alloc)
}

@(private)
edit_doc_where_init :: proc(o: ^Options, osink: ^Out_Stream, stderr_w: io.Writer, alloc: runtime.Allocator) -> (dw: Edit_Doc_Where_State, ok: bool, code: int) {
	if o.doc_where == nil { return {}, true, EXIT_OK }
	prog, cok, ccode := edit_compile_doc_where(o, stderr_w, alloc)
	if !cok { return {}, false, ccode }
	plan := jq.analyze(prog, {}, alloc)
	cfg := Render_Config{}
	sh, serr := shared_query_init_jq(o, &cfg, prog, &plan, osink, stderr_w, alloc)
	if serr != "" {
		fmt.wprintf(stderr_w, "stury: error: %s\n", serr)
		delete(serr, alloc)
		jq.destroy_plan(&plan)
		jq.destroy_program(prog)
		return {}, false, EXIT_USAGE
	}
	worker, wok := new_query_worker(sh, alloc, true)
	if !wok {
		fmt.wprintln(stderr_w, "stury: error: out of memory")
		shared_query_destroy(sh)
		jq.destroy_plan(&plan)
		jq.destroy_program(prog)
		return {}, false, EXIT_RUNTIME
	}
	return Edit_Doc_Where_State{active = true, prog = prog, plan = plan, sh = sh, worker = worker}, true, EXIT_OK
}

@(private)
edit_doc_where_destroy :: proc(dw: ^Edit_Doc_Where_State, fast_exit := false) {
	if dw == nil || !dw.active || fast_exit { return }
	free_query_worker(dw.worker)
	shared_query_destroy(dw.sh)
	jq.destroy_plan(&dw.plan)
	jq.destroy_program(dw.prog)
	dw^ = {}
}

@(private)
edit_eval_doc_where :: proc(
	dw: ^Edit_Doc_Where_State,
	o: ^Options,
	src: []u8,
	sp: engine.Spec,
	ro: tape.Options,
	display: string,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	place_src: []u8 = nil,
	place_off: u64 = 0,
	ci_rep: ^CI_Report = nil,
	doc_index := 0,
	file_idx := 0,
	bguard: ^Locked_Allocator = nil,
) -> (matched, halted: bool, code: int) {
	if dw == nil || !dw.active { return true, false, EXIT_OK }
	no_snip := len(o.redact_paths) > 0
	balloc := edit_budget_alloc(dw.sh, alloc)
	dw_bguard := &dw.sh.budget_guard if (dw.sh != nil && o.budget.memory > 0) else bguard
	doc, berr := engine.build(src, sp, ro, balloc)
	if berr != nil {
		if edit_budget_exceeded(dw_bguard, o, tape_err_is_alloc(berr)) {
			edit_report_oom(ci_rep, stderr_w, display, o, dw_bguard, tape_err_is_alloc(berr))
		} else {
			_ = report_tape_error(ci_rep, stderr_w, display, berr, src, sp, false, place_src, place_off, no_snippet = no_snip)
		}
		return false, false, EXIT_RUNTIME
	}
	ev: Edit_Eval_Ctx
	if !edit_eval_ctx_init(&ev, o, dw.sh, dw.worker, display, alloc, doc_idx = max(doc_index, 0), file_idx = file_idx) {
		tape.destroy_document(&doc)
		return false, false, EXIT_RUNTIME
	}
	defer edit_eval_ctx_destroy(&ev)

	inp := query.NULL
	if len(doc.nodes) > 0 {
		st: query.Status
		inp, st = query.document_value(&ev.h, doc, owned = true)
		if st != .Ok {
			tape.destroy_document(&doc)
			edit_report_oom(ci_rep, stderr_w, display, o, dw_bguard, true)
			return false, false, EXIT_RUNTIME
		}
	} else {
		tape.destroy_document(&doc)
	}

	jrun: jq.Run
	jq.run_init(&jrun, dw.sh.main_prog, &ev.h, ev.globs, &dw.worker.hooks, steps = int(min(o.budget.steps, u64(max(int)))))
	defer jq.run_destroy(&jrun)

	Pred_State :: struct { matched: bool }
	ps := Pred_State{}
	end := jq.run_value(&jrun, inp, proc(d: rawptr, v: query.Value, h_ptr: ^query.Heap) -> bool {
		p := (^Pred_State)(d)
		defer query.release(h_ptr, v)
		vt := query.type_of(v)
		if vt != .Null && vt != .False && vt != .Absent {
			p.matched = true
		}
		return !p.matched
	}, &ps)

	if end == .Halted {
		hs := jq.run_halt(&jrun)
		if msg := stury.session_format_halt_text(&ev.h, hs, alloc, TOO_DEEP_TEXT); msg != "" {
			_, _ = io.write_string(stderr_w, msg)
			delete(msg, alloc)
		}
		return false, true, hs.code
	}
	if end != .Done && !(end == .Stopped && ps.matched) {
		e := query.take_error(&ev.h)
		if e.kind == .None && edit_budget_exceeded(dw_bguard, o, ev.h.tainted) {
			query.destroy_error(&ev.h, &e)
			edit_report_oom(ci_rep, stderr_w, display, o, dw_bguard, true)
			return false, false, EXIT_RUNTIME
		}
		is_budget := e.kind == .Budget || e.kind == .Depth || (e.kind == .Memory && o.budget.memory > 0)
		msg := jq.error_message(&ev.h, &e, alloc)
		query.destroy_error(&ev.h, &e)
		if ci_rep != nil {
			_ = ci_report_push(ci_rep, {
				code       = "edit.budget_exceeded" if is_budget else "edit.error",
				rule_name  = "Edit budget exceeded" if is_budget else "Edit execution error",
				level      = .Error,
				file       = display,
				detail_key = msg,
				message    = msg,
				exit_code  = EXIT_RUNTIME,
			})
		} else if is_budget {
			fmt.wprintf(stderr_w, "stury: budget exceeded (%s): %s%s\n", display, msg, budget_flag_hint(o.budget, msg))
		} else {
			fmt.wprintf(stderr_w, "jq: error (at %s): %s\n", display, msg)
		}
		delete(msg, alloc)
		return false, false, EXIT_RUNTIME
	}
	return ps.matched, false, EXIT_OK
}

@(private)
edit_should_skip_doc :: proc(
	dw: ^Edit_Doc_Where_State,
	o: ^Options,
	doc_idx: int,
	rec: []u8,
	sp: engine.Spec,
	ro: tape.Options,
	disp: string,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	place_src: []u8 = nil,
	place_off: u64 = 0,
	ci_rep: ^CI_Report = nil,
	file_idx := 0,
	bguard: ^Locked_Allocator = nil,
	check_edit_docs := true,
) -> (skip, halted: bool, code: int) {
	if check_edit_docs && !edit_docs_includes(o, doc_idx) {
		return true, false, EXIT_OK
	}
	if dw == nil || !dw.active {
		return false, false, EXIT_OK
	}
	matched, hlt, ec := edit_eval_doc_where(dw, o, rec, sp, ro, disp, stderr_w, alloc, place_src, place_off, ci_rep, doc_index = doc_idx, file_idx = file_idx, bguard = bguard)
	if hlt || ec != EXIT_OK {
		return false, hlt, ec
	}
	return !matched, false, EXIT_OK
}

@(private)
edit_diff_read_opts :: proc(o: ^Options, out_sp: engine.Spec, runner: ^tape.Runner) -> tape.Options {
	out_ro := read_opts_of(o, out_sp, runner)
	if out_e, ok_oe := engine.entry_of_spec(out_sp); ok_oe && out_e.family == .Yaml && o.out_yaml_schema_set {
		out_ro.format = tape.Yaml_Options{dialect = o.out_yaml_schema}
	}
	return out_ro
}

@(private)
Edit_Eval_Ctx :: struct {
	h:     query.Heap,
	globs: []query.Value,
	alloc: runtime.Allocator,
}

@(private)
edit_eval_ctx_init :: proc(ev: ^Edit_Eval_Ctx, o: ^Options, sh: ^Shared_Query_State, worker: ^Query_Worker, disp: string, alloc: runtime.Allocator, doc_idx := 0, file_idx := 0) -> bool {
	query.heap_init(&ev.h, alloc, memory_limit = o.budget.memory, depth = int(o.budget.depth), seed = tape.random_seed())
	globs, gok := stury.session_build_globals(&ev.h, sh.main_prog, &sh.session, alloc)
	if !gok {
		query.heap_destroy(&ev.h)
		return false
	}
	ev.globs, ev.alloc = globs, alloc
	ex := cw_extra(worker)
	ex.hook_ctx.file_path = disp
	ex.hook_ctx.doc_index = i64(max(doc_idx, 0))
	ex.hook_ctx.cur_file_index = i64(max(file_idx, 0))
	return true
}

@(private)
edit_eval_ctx_destroy :: proc(ev: ^Edit_Eval_Ctx) {
	for g in ev.globs { query.release(&ev.h, g) }
	delete(ev.globs, ev.alloc)
	query.heap_destroy(&ev.h)
}

@(private)
edit_fail_msg :: proc(ci_rep: ^CI_Report, stderr_w: io.Writer, display, prefix, msg: string) {
	if ci_rep != nil {
		_ = ci_report_push(ci_rep, {
			code       = "edit.error",
			rule_name  = "Edit execution error",
			level      = .Error,
			file       = display,
			detail_key = msg,
			message    = msg,
			exit_code  = EXIT_RUNTIME,
		})
	} else {
		fmt.wprintf(stderr_w, "%s (%s): %s\n", prefix, display, msg)
	}
}

@(private)
edit_append_unshared :: proc(dst: ^[dynamic]engine.Edit_Unshare_Event, src: []engine.Edit_Unshare_Event, alloc: runtime.Allocator) {
	if dst == nil || len(src) == 0 { return }
	for u in src {
		a, aerr := strings.clone(u.anchor, alloc)
		if aerr != nil { return }
		p, perr := strings.clone(u.path, alloc)
		if perr != nil { delete(a, alloc); return }
		d, derr := strings.clone(u.detail, alloc)
		if derr != nil { delete(a, alloc); delete(p, alloc); return }
		if _, err := append(dst, engine.Edit_Unshare_Event{anchor = a, path = p, detail = d}); err != nil {
			delete(a, alloc); delete(p, alloc); delete(d, alloc)
			return
		}
	}
}

@(private)
edit_destroy_unshared :: proc(events: ^[dynamic]engine.Edit_Unshare_Event, alloc: runtime.Allocator) {
	for u in events^ {
		delete(u.anchor, alloc)
		delete(u.path, alloc)
		delete(u.detail, alloc)
	}
	delete(events^)
}

@(private)
edit_format_unshare :: proc(u: engine.Edit_Unshare_Event, alloc: runtime.Allocator) -> string {
	if u.anchor == "<<" {
		return fmt.aprintf("unshared merge key << at %s (%s)", u.path, u.detail, allocator = alloc)
	}
	if strings.has_prefix(u.detail, "unshared alias") {
		if len(u.anchor) > 0 {
			return fmt.aprintf("unshared alias *%s at %s into standalone node", u.anchor, u.path, allocator = alloc)
		}
		return fmt.aprintf("unshared alias at %s into standalone node", u.path, allocator = alloc)
	}
	return fmt.aprintf("unshared anchor &%s at %s (%s)", u.anchor, u.path, u.detail, allocator = alloc)
}

@(private)
edit_emit_unshare_notes :: proc(events: []engine.Edit_Unshare_Event, disp: string, stderr_w: io.Writer, ci_rep: ^CI_Report, alloc: runtime.Allocator) {
	if ci_rep != nil || len(events) == 0 || stderr_w.procedure == nil { return }
	for u in events {
		msg := edit_format_unshare(u, alloc)
		fmt.wprintf(stderr_w, "stury: note (%s): %s\n", disp, msg)
		delete(msg, alloc)
	}
}

@(private)
edit_emit_unshare_diff :: proc(events: []engine.Edit_Unshare_Event, osink: ^Out_Stream, alloc: runtime.Allocator) -> bool {
	for u in events {
		msg := edit_format_unshare(u, alloc)
		line := fmt.aprintf("# %s\n", msg, allocator = alloc)
		delete(msg, alloc)
		ok := out_stream_write(osink, transmute([]u8)line)
		delete(line, alloc)
		if !ok { return false }
	}
	return true
}

@(private = "file")
edit_run_doc :: proc(
	o: ^Options,
	sh: ^Shared_Query_State,
	worker: ^Query_Worker,
	src: []u8,
	sp: engine.Spec,
	ro: tape.Options,
	single_doc: bool,
	display: string,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	place_src: []u8 = nil,
	place_off: u64 = 0,
	ci_rep: ^CI_Report = nil,
	doc_index := -1,
	unshared_out: ^[dynamic]engine.Edit_Unshare_Event = nil,
	file_idx := 0,
) -> (parts: [dynamic][]u8, last_falsy, halted: bool, code: int) {
	parts_err: runtime.Allocator_Error
	parts, parts_err = make([dynamic][]u8, alloc)
	if parts_err != nil {
		fmt.wprintln(stderr_w, "stury: error: out of memory")
		return nil, false, false, EXIT_RUNTIME
	}
	keep_parts := false
	defer if !keep_parts {
		for pt in parts { delete(pt, alloc) }
		clear(&parts)
	}

	no_snip := len(o.redact_paths) > 0
	balloc := edit_budget_alloc(sh, alloc)
	bguard := &sh.budget_guard if (sh != nil && o.budget.memory > 0) else nil
	doc, berr := engine.build(src, sp, ro, balloc)
	if berr != nil {
		if edit_budget_exceeded(bguard, o, tape_err_is_alloc(berr)) {
			edit_report_oom(ci_rep, stderr_w, display, o, bguard, tape_err_is_alloc(berr))
		} else {
			_ = report_tape_error(ci_rep, stderr_w, display, berr, src, sp, false, place_src, place_off, no_snippet = no_snip)
		}
		return parts, false, false, EXIT_RUNTIME
	}
	root_is_flow := tape.style(&doc, tape.ROOT) == .Flow
	ev: Edit_Eval_Ctx
	if !edit_eval_ctx_init(&ev, o, sh, worker, display, alloc, doc_idx = max(doc_index, 0), file_idx = file_idx) {
		tape.destroy_document(&doc)
		return parts, false, false, EXIT_RUNTIME
	}
	defer edit_eval_ctx_destroy(&ev)
	inp, ov, ost := query.overlay_from_doc(&ev.h, doc, doc_owned = true)
	if ost != .Ok {
		tape.destroy_document(&doc)
		return parts, false, false, EXIT_RUNTIME
	}
	defer query.release(&ev.h, inp)
	// Evaluate over the immutable base `.Node` view sharing `ov.base` so reorders/copies
	// never alias live overlay handles during `reconcile_overlay`, while keeping provenance and fact writes.
	doc_inp, _ := query.overlay_base_root(inp)
	_ = query.retain(doc_inp)
	defer query.release(&ev.h, doc_inp)

	outs := make([dynamic]query.Value, alloc)
	defer {
		for v in outs { query.release(&ev.h, v) }
		delete(outs)
	}
	if hlt, ec := edit_run_jq_on_value(o, sh, &ev.h, ev.globs, &worker.hooks, doc_inp, display, stderr_w, &outs, alloc, ci_rep); hlt || ec != EXIT_OK {
		return parts, false, hlt, ec
	}
	if single_doc {
		if len(outs) == 0 {
			if doc_index >= 0 {
				msg := fmt.aprintf("document %d produced no output (refusing to drop documents; re-run with --edit-docs all to allow document-count changes, or --edit-docs N to edit specific documents)", doc_index, allocator = alloc)
				edit_fail_msg(ci_rep, stderr_w, display, "stury: edit", msg)
				delete(msg, alloc)
			} else {
				edit_fail_msg(ci_rep, stderr_w, display, "stury: edit", "filter produced no output")
			}
			return parts, false, false, EXIT_RUNTIME
		}
		if len(outs) > 1 {
			msg: string
			if doc_index >= 0 {
				msg = fmt.aprintf("document %d produced %d outputs, expected 1 (re-run with --edit-docs all to allow document-count changes)", doc_index, len(outs), allocator = alloc)
			} else {
				msg = fmt.aprintf("filter must emit 1 output, got %d", len(outs), allocator = alloc)
			}
			edit_fail_msg(ci_rep, stderr_w, display, "stury: edit", msg)
			delete(msg, alloc)
			return parts, false, false, EXIT_RUNTIME
		}
	}
	eopts := engine.Edit_Options{budget = o.budget, reflow = o.reflow, edit_anchors = o.edit_anchors, overwrite_formulas = o.overwrite_formulas, indent = 0 if o.compact else u8(max(o.indent, 0)), tab = o.tab && !o.compact}
	for v, i in outs {
		vt := query.type_of(v)
		last_falsy = (vt == .Null || vt == .False)
		if i == 0 {
			out_ydialect, out_yset := effective_out_yaml_schema(o)
			yopts := tape.Yaml_Options{dialect = out_ydialect} if out_yset else {}
			cres, cerr := engine.reconcile_edit(&ev.h, ov, v, sp, eopts, balloc, yopts)
			if cerr != nil {
				engine.destroy_commit_result(&cres)
				if edit_budget_exceeded(bguard, o, edit_err_is_alloc(cerr)) {
					edit_report_oom(ci_rep, stderr_w, display, o, bguard, edit_err_is_alloc(cerr))
				} else {
					msg := edit_error_text(cerr, alloc)
					edit_fail_msg(ci_rep, stderr_w, display, "stury: edit refused", msg)
					delete(msg, alloc)
				}
				return parts, false, false, EXIT_RUNTIME
			}
			edit_append_unshared(unshared_out, cres.unshared, alloc)
			cloned, cl_err := slice.clone(cres.bytes, alloc)
			engine.destroy_commit_result(&cres)
			if cl_err != nil {
				edit_report_oom(ci_rep, stderr_w, display, o, bguard, cl_err != .None)
				return parts, false, false, EXIT_RUNTIME
			}
			if _, aerr := append(&parts, cloned); aerr != nil {
				delete(cloned, alloc)
				edit_report_oom(ci_rep, stderr_w, display, o, bguard, aerr != .None)
				return parts, false, false, EXIT_RUNTIME
			}
		} else {
			buf, berr2 := make([dynamic]u8, 0, 0 if o.budget.memory > 0 else 128, balloc)
			if berr2 != nil {
				edit_report_oom(ci_rep, stderr_w, display, o, bguard, berr2 != .None)
				return parts, false, false, EXIT_RUNTIME
			}
			e_sp, ok_e := engine.entry_of_spec(sp)
			indent_val := o.indent
			if o.compact {
				indent_val = 0
			} else if !single_doc && !o.indent_set {
				if ok_e && e_sp.family == .Yaml {
					indent_val = 0 if root_is_flow else o.indent
				} else {
					indent_val = 0
				}
			}
			wopts := make_write_opts(o, sp, indent_val)
			if !single_doc { wopts.framing = .None }
			ok, emsg := write_value_as_format(&ev.h, v, sp, wopts, &buf, {}, int(o.budget.depth), balloc)
			if !ok {
				delete(buf)
				if edit_budget_exceeded(bguard, o, false) {
					delete(emsg, balloc)
					edit_report_oom(ci_rep, stderr_w, display, o, bguard, true)
				} else {
					edit_fail_msg(ci_rep, stderr_w, display, "stury: edit", emsg)
					delete(emsg, balloc)
				}
				return parts, false, false, EXIT_RUNTIME
			}
			if !single_doc {
				if !ok_e || !e_sp.binary {
					for len(buf) > 0 && (buf[len(buf) - 1] == '\n' || buf[len(buf) - 1] == '\r') {
						pop(&buf)
					}
				}
			}
			cloned_part, cl2_err := slice.clone(buf[:], alloc)
			delete(buf)
			if cl2_err != nil {
				edit_report_oom(ci_rep, stderr_w, display, o, bguard, cl2_err != .None)
				return parts, false, false, EXIT_RUNTIME
			}
			if _, aerr := append(&parts, cloned_part); aerr != nil {
				delete(cloned_part, alloc)
				edit_report_oom(ci_rep, stderr_w, display, o, bguard, aerr != .None)
				return parts, false, false, EXIT_RUNTIME
			}
		}
	}
	keep_parts = true
	return parts, last_falsy, false, EXIT_OK
}

@(private)
json_needs_sep :: #force_inline proc "contextless" (prev, next: []u8) -> bool {
	if len(prev) == 0 || len(next) == 0 { return false }
	a := prev[len(prev) - 1]
	b := next[0]
	if a == '}' || a == ']' || a == '"' || a == '\'' || a == ' ' || a == '\t' || a == '\n' || a == '\r' ||
	   b == '{' || b == '[' || b == '"' || b == '\'' || b == ' ' || b == '\t' || b == '\r' || b == '\n' {
		return false
	}
	return true
}

@(private)
edit_join_records :: proc(src: []u8, spans: []Edit_Span, outs: []Edit_Part, fr: engine.Framing, alloc: runtime.Allocator) -> ([]u8, bool) {
	out, aerr0 := make([dynamic]u8, 0, len(src), alloc)
	if aerr0 != nil { return nil, false }
	if len(outs) == 0 || len(spans) == 0 { return out[:], true }
	keep := false
	defer if !keep { delete(out) }
	prev_span := -1
	for p in outs {
		s := spans[p.span_idx]
		if p.span_idx == prev_span {
			tail := src[s.end:]
			if _, e1 := append(&out, "\r\n" if (len(tail) >= 2 && tail[0] == '\r' && tail[1] == '\n') else "\n"); e1 != nil { return nil, false }
			if fr == .Seq {
				if _, e2 := append(&out, 0x1e); e2 != nil { return nil, false }
			}
		} else if prev_span >= 0 {
			gap := src[spans[prev_span if p.span_idx == prev_span + 1 else p.span_idx - 1].end:s.lo]
			if len(gap) > 0 {
				if _, e1 := append(&out, ..gap); e1 != nil { return nil, false }
			} else if fr == .Concatenated && json_needs_sep(out[:], p.bytes) {
				if _, e1 := append(&out, ' '); e1 != nil { return nil, false }
			}
		} else if p.span_idx == 0 {
			if _, e1 := append(&out, ..src[0:s.lo]); e1 != nil { return nil, false }
		} else if fr == .Seq {
			lead := src[spans[p.span_idx - 1].end:s.lo]
			if rs := bytes.index_byte(lead, 0x1e); rs >= 0 {
				if _, e1 := append(&out, ..lead[rs:]); e1 != nil { return nil, false }
			} else {
				if _, e1 := append(&out, 0x1e); e1 != nil { return nil, false }
			}
		} else {
			if _, e1 := append(&out, ..src[0:spans[0].lo]); e1 != nil { return nil, false }
		}
		if _, ep := append(&out, ..p.bytes); ep != nil { return nil, false }
		prev_span = p.span_idx
	}
	if _, et := append(&out, ..src[spans[len(spans) - 1].end:]); et != nil { return nil, false }
	keep = true
	return out[:], true
}

@(private)
edit_run_jq_on_value :: proc(
	o: ^Options,
	sh: ^Shared_Query_State,
	h: ^query.Heap,
	globs: []query.Value,
	hooks: ^jq.Hooks,
	inp: query.Value,
	display: string,
	stderr_w: io.Writer,
	out_vals: ^[dynamic]query.Value,
	alloc: runtime.Allocator,
	ci_rep: ^CI_Report = nil,
) -> (halted: bool, code: int) {
	jrun: jq.Run
	jq.run_init(&jrun, sh.main_prog, h, globs, hooks, steps = int(min(o.budget.steps, u64(max(int)))), keep_origins = true)
	defer jq.run_destroy(&jrun)

	Outs :: struct { vals: ^[dynamic]query.Value, oom: bool }
	outs := Outs{vals = out_vals}
	end := jq.run_value(&jrun, inp, proc(d: rawptr, v: query.Value, h_ptr: ^query.Heap) -> bool {
		os_ptr := (^Outs)(d)
		if _, aerr := append(os_ptr.vals, v); aerr != nil {
			query.release(h_ptr, v)
			os_ptr.oom = true
			return false
		}
		return true
	}, rawptr(&outs))
	if outs.oom {
		fmt.wprintln(stderr_w, "stury: error: out of memory")
		return false, EXIT_RUNTIME
	}
	if end == .Halted {
		hs := jq.run_halt(&jrun)
		if msg := stury.session_format_halt_text(h, hs, alloc, TOO_DEEP_TEXT); msg != "" {
			_, _ = io.write_string(stderr_w, msg)
			delete(msg, alloc)
		}
		return true, hs.code
	}
	if end != .Done {
		e := query.take_error(h)
		is_budget := e.kind == .Budget || e.kind == .Depth || (e.kind == .Memory && o.budget.memory > 0)
		msg := jq.error_message(h, &e, alloc)
		query.destroy_error(h, &e)
		if ci_rep != nil {
			_ = ci_report_push(ci_rep, {
				code       = "edit.budget_exceeded" if is_budget else "edit.error",
				rule_name  = "Edit budget exceeded" if is_budget else "Edit execution error",
				level      = .Error,
				file       = display,
				detail_key = msg,
				message    = msg,
				exit_code  = EXIT_RUNTIME,
			})
		} else if is_budget {
			fmt.wprintf(stderr_w, "stury: budget exceeded (%s): %s%s\n", display, msg, budget_flag_hint(o.budget, msg))
		} else {
			fmt.wprintf(stderr_w, "jq: error (at %s): %s\n", display, msg)
		}
		delete(msg, alloc)
		return false, EXIT_RUNTIME
	}
	return false, EXIT_OK
}

@(private)
edit_val_type_name :: proc "contextless" (t: query.Type) -> string {
	#partial switch t {
	case .Null:   return "null"
	case .False, .True: return "boolean"
	case .Number: return "number"
	case .String: return "string"
	case .Bytes:  return "bytes"
	case .Array:  return "array"
	case .Object: return "object"
	}
	return "value"
}

@(private)
Frontmatter_Kind :: enum u8 {
	None,
	Yaml,
	Toml,
}

@(private)
Frontmatter_Split :: struct {
	kind:  Frontmatter_Kind,
	fm_lo: int,
	fm_hi: int,
	eol:   string,
}

@(private)
is_markdown_path :: proc(p: string) -> bool {
	if p == "" || p == "-" { return false }
	s, _ := engine.strip_compression_suffix(p)
	if len(s) >= 3 && strings.equal_fold(s[len(s) - 3:], ".md") { return true }
	if len(s) >= 9 && strings.equal_fold(s[len(s) - 9:], ".markdown") { return true }
	return false
}

@(private)
detect_markdown_frontmatter :: proc(src: []u8) -> (split: Frontmatter_Split, ok: bool) {
	pos := 0
	if len(src) >= 3 && src[0] == 0xef && src[1] == 0xbb && src[2] == 0xbf { pos = 3 }
	if pos + 3 > len(src) { return {}, false }
	kind := Frontmatter_Kind.None
	delim := u8(0)
	if src[pos] == '-' && src[pos + 1] == '-' && src[pos + 2] == '-' {
		kind, delim = .Yaml, '-'
	} else if src[pos] == '+' && src[pos + 1] == '+' && src[pos + 2] == '+' {
		kind, delim = .Toml, '+'
	} else {
		return {}, false
	}
	i := pos + 3
	for i < len(src) && (src[i] == ' ' || src[i] == '\t') { i += 1 }
	eol := "\n"
	fm_lo := 0
	if i + 1 < len(src) && src[i] == '\r' && src[i + 1] == '\n' {
		eol = "\r\n"
		fm_lo = i + 2
	} else if i < len(src) && src[i] == '\n' {
		eol = "\n"
		fm_lo = i + 1
	} else {
		return {}, false
	}
	for ls := fm_lo; ls <= len(src); {
		nl := bytes.index_byte(src[ls:], '\n')
		line_end := (ls + nl) if nl >= 0 else len(src)
		content_end := line_end
		if content_end > ls && src[content_end - 1] == '\r' { content_end -= 1 }
		line := src[ls:content_end]
		is_close := len(line) >= 3 && line[0] == delim && line[1] == delim && line[2] == delim
		if !is_close && kind == .Yaml && len(line) >= 3 && line[0] == '.' && line[1] == '.' && line[2] == '.' {
			is_close = true
		}
		if is_close {
			rest_ws := true
			for b in line[3:] {
				if b != ' ' && b != '\t' { rest_ws = false; break }
			}
			if rest_ws {
				return Frontmatter_Split{kind = kind, fm_lo = fm_lo, fm_hi = ls, eol = eol}, true
			}
		}
		if nl < 0 { break }
		ls = line_end + 1
	}
	return {}, false
}

@(private)
markdown_frontmatter_prepare :: proc(
	o: ^Options,
	src: []u8,
	sp: engine.Spec,
	e: engine.Format_Entry,
	disp: string,
	stderr_w: io.Writer,
	ci_rep: ^CI_Report,
) -> (fm: Frontmatter_Split, fm_sp: engine.Spec, ok: bool) {
	fm_ok: bool
	fm, fm_ok = detect_markdown_frontmatter(src)
	if !fm_ok {
		edit_fail_msg(ci_rep, stderr_w, disp, "stury: edit", "markdown file has no valid YAML (---) or TOML (+++) frontmatter block")
		return {}, {}, false
	}
	if o.has_from {
		if fm.kind == .Yaml && e.family != .Yaml {
			edit_fail_msg(ci_rep, stderr_w, disp, "stury: edit", "markdown file has YAML (---) frontmatter, which does not match --from")
			return {}, {}, false
		}
		if fm.kind == .Toml && e.family != .Toml {
			edit_fail_msg(ci_rep, stderr_w, disp, "stury: edit", "markdown file has TOML (+++) frontmatter, which does not match --from")
			return {}, {}, false
		}
		fm_sp = sp
	} else if fm.kind == .Yaml {
		fm_sp = promote_yaml_spec(o, engine.spec_of_id(.Yaml))
	} else {
		fm_sp = engine.spec_of_id(.Toml_1_1)
	}
	return fm, fm_sp, true
}

@(private)
yaml_is_empty_or_comments :: proc "contextless" (src: []u8) -> bool {
	i := 0
	if len(src) >= 3 && src[0] == 0xEF && src[1] == 0xBB && src[2] == 0xBF {
		i = 3
	}
	for i < len(src) {
		switch src[i] {
		case ' ', '\t', '\n', '\r':
			i += 1
		case '#':
			for i < len(src) && src[i] != '\n' && src[i] != '\r' {
				i += 1
			}
		case:
			return false
		}
	}
	return true
}

@(private)
markdown_fm_build_bytes :: proc(
	fm_kind: Frontmatter_Kind,
	eol: string,
	fm_src: []u8,
	alloc: runtime.Allocator,
) -> (eff_src: []u8, synth_prefix: string, owned: bool, err: runtime.Allocator_Error) {
	if fm_kind != .Yaml || !yaml_is_empty_or_comments(fm_src) {
		return fm_src, "", false, nil
	}
	prefix := "---\r\n" if eol == "\r\n" else "---\n"
	buf := make([]u8, len(prefix) + len(fm_src), alloc) or_return
	copy(buf[:len(prefix)], prefix)
	if len(fm_src) > 0 {
		copy(buf[len(prefix):], fm_src)
	}
	return buf, prefix, true, nil
}

@(private)
markdown_fm_strip_synth :: proc(
	edited: []u8,
	synth_prefix: string,
	alloc: runtime.Allocator,
) -> (out: []u8, err: runtime.Allocator_Error) {
	if synth_prefix == "" {
		return edited, nil
	}
	start := 0
	if len(edited) >= len(synth_prefix) && string(edited[:len(synth_prefix)]) == synth_prefix {
		start = len(synth_prefix)
	} else if len(edited) >= 4 && string(edited[:4]) == "--- " {
		start = 4
	} else if len(edited) >= 5 && string(edited[:5]) == "---\r\n" {
		start = 5
	} else if len(edited) >= 4 && string(edited[:4]) == "---\n" {
		start = 4
	}
	return slice.clone(edited[start:], alloc)
}

@(private)
markdown_frontmatter_rejoin :: proc(
	src: []u8,
	fm: Frontmatter_Split,
	edited_fm: []u8,
	alloc: runtime.Allocator,
) -> (out: []u8, err: runtime.Allocator_Error) {
	need_eol := len(edited_fm) > 0 && edited_fm[len(edited_fm) - 1] != '\n'
	out_buf := make([dynamic]u8, 0, fm.fm_lo + len(edited_fm) + (len(fm.eol) if need_eol else 0) + (len(src) - fm.fm_hi), alloc) or_return
	defer if err != nil { delete(out_buf) }
	append(&out_buf, ..src[:fm.fm_lo]) or_return
	append(&out_buf, ..edited_fm) or_return
	if need_eol { append(&out_buf, fm.eol) or_return }
	append(&out_buf, ..src[fm.fm_hi:]) or_return
	return out_buf[:], nil
}

@(private)
edit_one_file :: proc(
	o: ^Options,
	sh: ^Shared_Query_State,
	worker: ^Query_Worker,
	p: string,
	multi_files: bool,
	stdin_override: Maybe([]u8),
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	runner: ^tape.Runner,
	any_out, last_falsy: ^bool,
	alloc: runtime.Allocator,
	skip_release := false,
	changed: ^bool = nil,
	ci_rep: ^CI_Report = nil,
	file_idx := 0,
	ip_batch: ^In_Place_Batch = nil,
	dw: ^Edit_Doc_Where_State = nil,
) -> (code: int, open_err, halted, io_fatal: bool) {
	if walk_report_unlisted(o, p, stderr_w) { return EXIT_OK, true, false, false }
	disp := "<stdin>" if p == "-" else p
	explicit_spec := file_spec_is_explicit(o, p, alloc)
	sp, fr := detect_file_spec(o, p, alloc)
	e, _ := engine.entry_of_spec(sp)
	read_override := in_place_batch_staged_path(ip_batch, p, alloc) if o.in_place else ""
	v, rok := read_input_view_ci(ci_rep, p, stdin_override, stderr_w, alloc, allow_mmap = !o.in_place, max_memory = o.budget.memory, is_binary = entry_skips_magic_decomp(e), opts = o, spec_hint = sp if explicit_spec else nil, read_path_override = read_override)
	if !rok { return EXIT_RUNTIME if v.data_err else EXIT_OK, !v.data_err, false, false }
	defer if !skip_release { input_view_release(&v) }
	src := v.data
	if !explicit_spec {
		sp, fr, _ = resolve_input_spec(o, p, src, alloc)
		e, _ = engine.entry_of_spec(sp)
	}
	no_snip := len(o.redact_paths) > 0
	balloc := edit_budget_alloc(sh, alloc)
	bguard := &sh.budget_guard if (sh != nil && o.budget.memory > 0) else nil
	unshared := make([dynamic]engine.Edit_Unshare_Event, alloc)
	defer if !skip_release { edit_destroy_unshared(&unshared, alloc) }

	// Markdown frontmatter lossless edit passthrough for `.md` / `.markdown` files.
	if !o.raw_input && is_markdown_path(p) {
		fm, fm_sp, fm_ok := markdown_frontmatter_prepare(o, src, sp, e, disp, stderr_w, ci_rep)
		if !fm_ok {
			return EXIT_RUNTIME, false, false, false
		}
		if bad_idx, ok_b := edit_docs_check_bounds(o, 1); !ok_b {
			msg := fmt.aprintf("document index %d out of range (file has 1 document)", bad_idx, allocator = alloc)
			edit_fail_msg(ci_rep, stderr_w, disp, "stury: edit", msg)
			delete(msg, alloc)
			return EXIT_RUNTIME, false, false, false
		}
		fm_ro := read_opts_of(o, fm_sp, runner, xml_transcoded = v.transcoded)
		if o.budget.memory > 0 { fm_ro.scratch = balloc }
		fm_src := src[fm.fm_lo:fm.fm_hi]
		fm_eff, fm_synth_prefix, fm_eff_owned, fm_serr := markdown_fm_build_bytes(fm.kind, fm.eol, fm_src, balloc)
		if fm_serr != nil {
			edit_report_oom(ci_rep, stderr_w, disp, o, bguard, fm_serr != .None)
			return EXIT_RUNTIME, false, false, false
		}
		defer if fm_eff_owned { delete(fm_eff, balloc) }
		skip_fm, dw_hlt, dw_ec := edit_should_skip_doc(dw, o, 0, fm_eff, fm_sp, fm_ro, disp, stderr_w, alloc, nil if fm_eff_owned else src, 0 if fm_eff_owned else u64(fm.fm_lo), ci_rep, file_idx, bguard, check_edit_docs = false)
		if dw_hlt || dw_ec != EXIT_OK { return dw_ec, false, dw_hlt, false }
		if skip_fm {
			any_out^ = true
			out_code := commit_file_output(o, p, disp, src, src, "would change", osink, stderr_w, alloc, changed, ci_rep, "edit.changed", "File would change under edit", false, iv = &v, ip = {batch = ip_batch})
			return out_code, false, false, out_code == EXIT_USAGE && osink.failed
		}
		parts, lf, hlt, ec := edit_run_doc(o, sh, worker, fm_eff, fm_sp, fm_ro, true, disp, stderr_w, alloc, nil if fm_eff_owned else src, 0 if fm_eff_owned else u64(fm.fm_lo), ci_rep, doc_index = 0, unshared_out = &unshared, file_idx = file_idx)
		defer {
			for pt in parts { delete(pt, alloc) }
			delete(parts)
		}
		if hlt { return ec, false, true, false }
		if ec != EXIT_OK || len(parts) == 0 {
			return ec if ec != EXIT_OK else EXIT_RUNTIME, false, false, false
		}
		any_out^, last_falsy^ = true, lf
		edited_fm := parts[0]
		stripped_fm, st_err := markdown_fm_strip_synth(edited_fm, fm_synth_prefix, balloc)
		if st_err != nil {
			edit_report_oom(ci_rep, stderr_w, disp, o, bguard, st_err != .None)
			return EXIT_RUNTIME, false, false, false
		}
		defer if fm_synth_prefix != "" { delete(stripped_fm, balloc) }
		out_bytes, berr := markdown_frontmatter_rejoin(src, fm, stripped_fm, balloc)
		if berr != nil {
			edit_report_oom(ci_rep, stderr_w, disp, o, bguard, berr != .None)
			return EXIT_RUNTIME, false, false, false
		}
		defer if !skip_release { delete(out_bytes, balloc) }
		edit_emit_unshare_notes(unshared[:], disp, stderr_w, ci_rep, alloc)
		if o.diff_preview {
			if !edit_emit_unshare_diff(unshared[:], osink, alloc) {
				return EXIT_USAGE, false, false, true
			}
			db_eff, db_prefix, db_owned, _ := markdown_fm_build_bytes(fm.kind, fm.eol, stripped_fm, alloc)
			defer if db_owned { delete(db_eff, alloc) }
			_ = db_prefix
			da, ok_da := build_diff_document(o, fm_eff, disp, fm_sp, .Single, fm_ro, stderr_w, alloc)
			defer if ok_da { diff_doc_destroy(&da) }
			db, ok_db := build_diff_document(o, db_eff, disp, fm_sp, .Single, fm_ro, stderr_w, alloc)
			defer if ok_db { diff_doc_destroy(&db) }
			if ok_da && ok_db {
				if dr, derr := engine.diff_documents(&da.doc, &db.doc, {facts = true, max_depth = int(o.budget.depth), seed = tape.random_seed()}, alloc); derr == nil {
					defer engine.destroy_diff_result(&dr)
					if !print_diff_changes(osink, &da.doc, &db.doc, dr.changes, false, disp if multi_files else "", alloc, color = o.color_mode == .Always) {
						return EXIT_USAGE, false, false, true
					}
				}
			}
		}
		out_code := commit_file_output(o, p, disp, src, out_bytes, "would change", osink, stderr_w, alloc, changed, ci_rep, "edit.changed", "File would change under edit", false, iv = &v, ip = {batch = ip_batch})
		return out_code, false, false, out_code == EXIT_USAGE && osink.failed
	}

	if !o.raw_input && !e.tabular && fr == .Seq && !seq_has_valid_leading_rs(src) {
		return report_seq_missing_rs(stderr_w, disp), false, false, false
	}

	if !o.raw_input && !o.slurp && e.family == .Json && fr == .Single && is_empty_after_bom(src) {
		if ci_rep != nil {
			_ = ci_record_empty_json(ci_rep, disp)
		} else {
			fmt.wprintf(stderr_w, "stury: parse error (%s): empty input\n", disp)
		}
		return EXIT_RUNTIME, false, false, false
	}
	ro := read_opts_of(o, sp, runner, xml_transcoded = v.transcoded)
	if o.budget.memory > 0 { ro.scratch = balloc }
	edited: []u8
	edited_alloc := alloc
	defer if !skip_release { delete(edited, edited_alloc) }
	in_doc_count := 1
	out_doc_count := 1

	need_single_doc := false
	use_tabular_edit := e.tabular || (e.family == .Sheet && !o.sheet_in.all_sheets)
	if o.raw_input || use_tabular_edit || o.slurp {
		ed: []u8
		hlt: bool
		ec: int
		if o.raw_input {
			ed, hlt, ec = edit_raw_file(o, sh, worker, src, disp, stderr_w, any_out, last_falsy, alloc, ci_rep, file_idx = file_idx)
		} else if use_tabular_edit {
			skip_tab, dw_hlt, dw_ec := edit_should_skip_doc(dw, o, 0, src, sp, ro, disp, stderr_w, alloc, ci_rep = ci_rep, file_idx = file_idx, bguard = bguard, check_edit_docs = false)
			if dw_hlt || dw_ec != EXIT_OK { return dw_ec, false, dw_hlt, false }
			if skip_tab {
				any_out^ = true
				cl_ed, cl_err := slice.clone(src, alloc)
				if cl_err != nil {
					edit_report_oom(ci_rep, stderr_w, disp, o, bguard, true)
					return EXIT_RUNTIME, false, false, false
				}
				ed, hlt, ec = cl_ed, false, EXIT_OK
			} else {
				ed, hlt, ec = edit_tabular_file(o, sh, worker, src, sp, ro, disp, stderr_w, any_out, last_falsy, alloc, ci_rep, file_idx = file_idx)
			}
		} else {
			ed, hlt, ec = edit_slurp_records(o, sh, worker, src, sp, fr, ro, disp, stderr_w, any_out, last_falsy, alloc, ci_rep, &unshared, &in_doc_count, &out_doc_count, file_idx = file_idx)
		}
		if hlt { return ec, false, true, false }
		if ec != EXIT_OK { return ec, false, false, false }
		edited = ed
	} else if !e.tabular && (fr == .Lines || fr == .Seq) {
		spans, sp_ok := edit_collect_record_spans(src, sp, fr, ro, disp, stderr_w, ci_rep, alloc, no_snippet = no_snip)
		if !sp_ok { return EXIT_RUNTIME, false, false, false }
		rec_slices := make([dynamic][]u8, 0, len(spans), alloc)
		outs := make([dynamic]Edit_Part, alloc)
		defer {
			delete(spans)
			delete(rec_slices)
			for pt in outs { delete(pt.bytes, alloc) }
			delete(outs)
		}
		if bad_idx, ok_b := edit_docs_check_bounds(o, len(spans)); !ok_b {
			msg := fmt.aprintf("document index %d out of range (file has %d %s)", bad_idx, len(spans), "document" if len(spans) == 1 else "documents", allocator = alloc)
			edit_fail_msg(ci_rep, stderr_w, disp, "stury: edit", msg)
			delete(msg, alloc)
			return EXIT_RUNTIME, false, false, false
		}
		in_doc_count = len(spans)
		for spn in spans {
			append(&rec_slices, src[spn.lo:spn.end])
		}

		use_inputs := .Inputs in sh.serial_flags
		Rec_Cursor :: struct {
			recs:     [][]u8,
			spans:    []Edit_Span,
			idx:      int,
			cur_doc:  int,
			file_idx: int,
			sp:       engine.Spec,
			ro:       tape.Options,
			disp:     string,
			src:      []u8,
			stderr:   io.Writer,
			ci_rep:   ^CI_Report,
			no_snip:  bool,
			alloc:    runtime.Allocator,
		}
		rc := Rec_Cursor{recs = rec_slices[:], spans = spans[:], idx = 0, cur_doc = 0, file_idx = file_idx, sp = sp, ro = ro, disp = disp, src = src, stderr = stderr_w, ci_rep = ci_rep, no_snip = no_snip, alloc = alloc}
		saved_hooks := worker.hooks
		if use_inputs {
			worker.hooks.data = &rc
			worker.hooks.input = proc(d: rawptr, hp: ^query.Heap) -> (query.Value, bool, query.Status) {
				c := (^Rec_Cursor)(d)
				if c.idx >= len(c.recs) { return query.NULL, false, .Ok }
				c.cur_doc = c.idx
				r := c.recs[c.idx]
				s := c.spans[c.idx]
				c.idx += 1
				rcopy := slice.clone(r, c.alloc)
				dv, berr, bok := build_doc_val(hp, rcopy, c.sp, c.ro, c.alloc, owns_src = true)
				if berr != nil || !bok {
					delete(rcopy, c.alloc)
					if berr != nil { _ = report_tape_error(c.ci_rep, c.stderr, c.disp, berr, r, c.sp, false, c.src, s.lo, no_snippet = c.no_snip) }
					return query.NULL, true, .Error
				}
				return dv, true, .Ok
			}
			worker.hooks.input_filename = proc(d: rawptr, hp: ^query.Heap) -> (query.Value, query.Status) {
				c := (^Rec_Cursor)(d)
				return query.text_value(hp, c.disp)
			}
			worker.hooks.doc_index = proc(d: rawptr) -> i64 {
				return i64((^Rec_Cursor)(d).cur_doc)
			}
			worker.hooks.file_index = proc(d: rawptr) -> i64 {
				return i64((^Rec_Cursor)(d).file_idx)
			}
		}
		defer worker.hooks = saved_hooks

		for rc.idx < len(rec_slices) {
			span_idx := rc.idx
			rc.cur_doc = span_idx
			rec := rec_slices[span_idx]
			rlo := spans[span_idx].lo
			rc.idx += 1
			ec, hlt := edit_record_slice(o, sh, worker, dw, rec, span_idx, rlo, o.edit_docs_mode == .Selected, sp, ro, disp, stderr_w, alloc, src, ci_rep, file_idx, bguard, &outs, any_out, last_falsy, &unshared)
			if hlt { return ec, false, true, false }
			if ec != EXIT_OK { return ec, false, false, false }
		}
		out_doc_count = len(outs)
		joined, jok := edit_join_records(src, spans[:], outs[:], fr, balloc)
		if !jok {
			edit_report_oom(ci_rep, stderr_w, disp, o, bguard, true)
			return EXIT_RUNTIME, false, false, false
		}
		edited, edited_alloc = joined, balloc
	} else if edit_can_multi_doc(e, fr) {
		// Support multi-doc YAML (`---`), concatenated JSON/JSONC/JSON5, and multi-item CBOR/Msgpack in `edit`.
		recs, recs_ok := edit_collect_record_spans(src, sp, .Concatenated, ro, disp, stderr_w, ci_rep, alloc, no_snippet = no_snip)
		if !recs_ok { return EXIT_RUNTIME, false, false, false }
		defer delete(recs)
		if bad_idx, ok_b := edit_docs_check_bounds(o, len(recs)); !ok_b {
			msg := fmt.aprintf("document index %d out of range (file has %d %s)", bad_idx, len(recs), "document" if len(recs) == 1 else "documents", allocator = alloc)
			edit_fail_msg(ci_rep, stderr_w, disp, "stury: edit", msg)
			delete(msg, alloc)
			return EXIT_RUNTIME, false, false, false
		}
		if len(recs) <= 1 && o.edit_docs_mode != .All {
			need_single_doc = true
		} else {
			in_doc_count = len(recs)
			strict_one := o.edit_docs_mode != .All
			outs := make([dynamic]Edit_Part, 0, len(recs), alloc)
			defer {
				for pt in outs { delete(pt.bytes, alloc) }
				delete(outs)
			}
			for spn, sp_idx in recs {
				ec, hlt := edit_record_slice(o, sh, worker, dw, src[spn.lo:spn.end], sp_idx, spn.lo, strict_one, sp, ro, disp, stderr_w, alloc, src, ci_rep, file_idx, bguard, &outs, any_out, last_falsy, &unshared)
				if hlt { return ec, false, true, false }
				if ec != EXIT_OK { return ec, false, false, false }
			}
			out_doc_count = len(outs)
			if e.family == .Json {
				joined, jok := edit_join_records(src, recs[:], outs[:], .Concatenated, balloc)
				if !jok {
					edit_report_oom(ci_rep, stderr_w, disp, o, bguard, true)
					return EXIT_RUNTIME, false, false, false
				}
				edited, edited_alloc = joined, balloc
			} else {
				out, oerr := make([dynamic]u8, 0, 0 if o.budget.memory > 0 else len(src), balloc)
				if oerr != nil {
					edit_report_oom(ci_rep, stderr_w, disp, o, bguard, oerr != .None)
					return EXIT_RUNTIME, false, false, false
				}
				keep := false
				defer if !keep { delete(out) }
				for pt, idx in outs {
					if idx == 0 && recs[0].lo > 0 { append(&out, ..src[:recs[0].lo]) }
					if e.family == .Yaml && idx > 0 {
						if len(out) > 0 && out[len(out) - 1] != '\n' { append(&out, '\n') }
						if !yaml_has_doc_start(pt.bytes) && !yaml_ends_with_doc_end(out[:]) { append(&out, "---\n") }
					}
					append(&out, ..pt.bytes)
					if pt.passthrough {
						if !e.binary && pt.span_idx + 1 < len(recs) && len(pt.bytes) > 0 && pt.bytes[len(pt.bytes) - 1] != '\n' { append(&out, '\n') }
					} else if !e.binary && (len(pt.bytes) == 0 || pt.bytes[len(pt.bytes) - 1] != '\n') {
						append(&out, '\n')
					}
				}
				if len(outs) > 0 && len(recs) > 0 && recs[len(recs) - 1].end < u64(len(src)) {
					append(&out, ..src[recs[len(recs) - 1].end:])
				}
				keep = true
				edited, edited_alloc = out[:], balloc
			}
		}
	} else {
		need_single_doc = true
	}
	if need_single_doc {
		if bad_idx, ok_b := edit_docs_check_bounds(o, 1); !ok_b {
			msg := fmt.aprintf("document index %d out of range (file has 1 document)", bad_idx, allocator = alloc)
			edit_fail_msg(ci_rep, stderr_w, disp, "stury: edit", msg)
			delete(msg, alloc)
			return EXIT_RUNTIME, false, false, false
		}
		skip_single, dw_hlt, dw_ec := edit_should_skip_doc(dw, o, 0, src, sp, ro, disp, stderr_w, alloc, ci_rep = ci_rep, file_idx = file_idx, bguard = bguard, check_edit_docs = false)
		if dw_hlt || dw_ec != EXIT_OK { return dw_ec, false, dw_hlt, false }
		if skip_single {
			cl_ed, cl_err := slice.clone(src, alloc)
			if cl_err != nil {
				edit_report_oom(ci_rep, stderr_w, disp, o, bguard, true)
				return EXIT_RUNTIME, false, false, false
			}
			any_out^ = true
			edited = cl_ed
		} else {
			parts, lf, hlt, ec := edit_run_doc(o, sh, worker, src, sp, ro, true, disp, stderr_w, alloc, ci_rep = ci_rep, unshared_out = &unshared, file_idx = file_idx)
			defer delete(parts)
			if hlt { return ec, false, true, false }
			if ec != EXIT_OK || len(parts) == 0 {
				return ec if ec != EXIT_OK else EXIT_RUNTIME, false, false, false
			}
			any_out^, last_falsy^ = true, lf
			edited = parts[0]
		}
	}

	edit_emit_unshare_notes(unshared[:], disp, stderr_w, ci_rep, alloc)

	if o.diff_preview {
		diff_as_array := !e.tabular && fr != .Lines && fr != .Seq && (in_doc_count != out_doc_count || in_doc_count > 1 || out_doc_count > 1)
		if !edit_emit_diff_preview(o, src, edited, disp, sp, fr, sp, fr, ro, runner, unshared[:], multi_files, o.raw_input, false, true, diff_as_array, in_doc_count, out_doc_count, osink, stderr_w, alloc) {
			return EXIT_USAGE, false, false, true
		}
	}
	out_code := commit_file_output(o, p, disp, src, edited, "would change", osink, stderr_w, alloc, changed, ci_rep, "edit.changed", "File would change under edit", e.binary, iv = &v, ip = {batch = ip_batch})
	return out_code, false, false, out_code == EXIT_USAGE && osink.failed
}

// Emits `--diff` preview output for `edit` (filter and patch modes). Returns false on stdout write failure or OOM.
@(private)
edit_emit_diff_preview :: proc(
	o: ^Options,
	src, edited: []u8,
	disp: string,
	in_sp: engine.Spec,
	in_fr: engine.Framing,
	out_sp: engine.Spec,
	out_fr: engine.Framing,
	ro: tape.Options,
	runner: ^tape.Runner,
	unshared: []engine.Edit_Unshare_Event,
	multi_files: bool,
	use_unified: bool,
	is_binary: bool,
	include_facts: bool,
	force_array: bool,
	in_doc_count, out_doc_count: int,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> bool {
	if !edit_emit_unshare_diff(unshared, osink, alloc) {
		return false
	}
	if in_doc_count != out_doc_count {
		if stderr_w.procedure != nil {
			fmt.wprintf(stderr_w, "stury: warning (%s): document count changed (documents: %d -> %d)\n", disp, in_doc_count, out_doc_count)
		}
		hdr := fmt.aprintf("! documents: %d -> %d\n", in_doc_count, out_doc_count, allocator = alloc)
		ok_hdr := out_stream_write(osink, transmute([]u8)hdr)
		delete(hdr, alloc)
		if !ok_hdr { return false }
	}
	if use_unified {
		return write_unified_diff(osink, disp, src, edited, is_binary, alloc, o.budget.memory, color = o.color_mode == .Always)
	}
	da, ok_da := build_diff_document(o, src, disp, in_sp, in_fr, ro, stderr_w, alloc, force_array = force_array)
	defer if ok_da { diff_doc_destroy(&da) }
	db, ok_db := build_diff_document(o, edited, disp, out_sp, out_fr, edit_diff_read_opts(o, out_sp, runner), stderr_w, alloc, force_array = force_array)
	defer if ok_db { diff_doc_destroy(&db) }
	if ok_da && ok_db {
		if dr, derr := engine.diff_documents(&da.doc, &db.doc, {facts = include_facts, max_depth = int(o.budget.depth)}, alloc); derr == nil {
			defer engine.destroy_diff_result(&dr)
			if !print_diff_changes(osink, &da.doc, &db.doc, dr.changes, false, disp if multi_files else "", alloc, color = o.color_mode == .Always) {
				return false
			}
		}
	}
	return true
}

// Shared epilogue for `run_edit` and `run_edit_patch`: CI report flush, stdout flush, multi-file summary, and exit status.
@(private)
edit_finish_verb :: proc(
	o: ^Options,
	use_ci: bool,
	ci_rep: ^CI_Report,
	n_paths, changed_count: int,
	has_open_err, any_out, last_falsy: bool,
	worst: int,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> int {
	if use_ci && !has_open_err {
		if ecode, eok := ci_report_finish_emit(ci_rep, o.report, osink, stderr_w, alloc); !eok { return ecode }
	}
	if !out_stream_flush(osink) { return report_stdout_error(stderr_w, osink.io_err) }
	if !use_ci && (o.check || o.in_place) && n_paths > 1 && stderr_w.procedure != nil {
		fmt.wprintf(stderr_w, "stury: %d of %d files %s\n", changed_count, n_paths, "would change" if o.check else "changed")
	}
	if has_open_err { return EXIT_USAGE }
	if worst == EXIT_OK && o.exit_status {
		if !any_out { return EXIT_NO_OUTPUT }
		if last_falsy { return EXIT_FALSY }
	}
	return worst
}

@(private)
edit_error_text :: proc(err: engine.Edit_Error, alloc: runtime.Allocator) -> string {
	switch e in err {
	case engine.Edit_Refusal:
		if e.group == .Layout_Conflict { return fmt.aprintf("%s (re-run with --reflow)", e.detail, allocator = alloc) }
		if e.group == .Alias_Unshare {
			if strings.contains(e.detail, "editing an anchored node") || strings.contains(e.detail, "renaming an anchored YAML key") {
				return fmt.aprintf("%s (re-run with --reflow to unshare, or --edit-anchors to update aliases too)", e.detail, allocator = alloc)
			}
			return fmt.aprintf("%s (re-run with --reflow; unshares this path only)", e.detail, allocator = alloc)
		}
		if e.group == .Formula_Protected { return fmt.aprintf("%s (re-run with --overwrite-formulas)", e.detail, allocator = alloc) }
		return strings.clone(e.detail if e.detail != "" else "edit refused", alloc)
	case tape.Exceeded:
		return fmt.aprintf("budget exceeded: %s", exceeded_message(e.kind), allocator = alloc)
	case tape.Fault, tape.Bad_Option:
		return strings.clone("invalid edit target or syntax", alloc)
	case runtime.Allocator_Error:
		return strings.clone("out of memory", alloc)
	}
	return strings.clone("edit failed", alloc)
}
