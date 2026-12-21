package cli

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:io"
import "core:slice"
import "core:strings"
import "stury:engine"
import "stury:lang/jq"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:stury"

// Format-preserving document editing (`stury edit`).

@(private)
Edit_Span :: struct { lo, end: u64 }
@(private)
Edit_Part :: struct { span_idx: int, bytes: []u8, passthrough: bool, owned: bool }

@(private = "file", optimization_mode = "favor_size")
edit_record_slice :: proc(
	o: ^Options, sh: ^Shared_Query_State, worker: ^Query_Worker,
	dw: ^Edit_Doc_Where_State,
	rec: []u8, span_idx: int, rlo: u64, strict_one, same_fmt: bool,
	sp: engine.Spec, ro: tape.Options, disp: string, osink: ^Out_Stream, stderr_w: io.Writer,
	alloc: runtime.Allocator, src: []u8, ci_rep: ^CI_Report, file_idx: int,
	bguard: ^Locked_Allocator,
	outs: ^[dynamic]Edit_Part, any_out, last_falsy: ^bool,
	dropped_out: ^tape.Facts, unshared: ^[dynamic]engine.Edit_Unshare_Event,
) -> (exit_code: int, halted: bool) {
	skip_doc, dw_hlt, dw_ec := edit_should_skip_doc(dw, o, span_idx, rec, sp, ro, disp, stderr_w, alloc, src, rlo, ci_rep, file_idx, bguard)
	if dw_hlt || dw_ec != EXIT_OK { return dw_ec, dw_hlt }
	if skip_doc {
		cloned: []u8
		if same_fmt {
			cl_err: runtime.Allocator_Error
			cloned, cl_err = slice.clone(rec, alloc)
			if cl_err != nil {
				edit_report_oom(ci_rep, stderr_w, disp, o, bguard, true)
				return EXIT_RUNTIME, false
			}
		} else {
			uok: bool
			cloned, uok = edit_format_unpatched_doc(o, rec, sp, ro, disp, osink, stderr_w, ci_rep, edit_budget_alloc(sh, alloc), alloc, src, rlo, dropped_out, bguard)
			if !uok { return EXIT_RUNTIME, false }
		}
		any_out^ = true
		if _, aerr := append(outs, Edit_Part{span_idx = span_idx, bytes = cloned, passthrough = true}); aerr != nil {
			delete(cloned, alloc)
			edit_report_oom(ci_rep, stderr_w, disp, o, bguard, true)
			return EXIT_RUNTIME, false
		}
		return EXIT_OK, false
	}
	parts, lf, hlt, ec := edit_run_doc(o, sh, worker, rec, sp, ro, strict_one, disp, stderr_w, alloc, src, rlo, ci_rep, doc_index = span_idx, unshared_out = unshared, file_idx = file_idx, same_fmt = same_fmt, dropped_out = dropped_out)
	defer delete(parts)
	if hlt { return ec, true }
	if ec != EXIT_OK { return EXIT_RUNTIME, false }
	for pb, pbi in parts {
		any_out^, last_falsy^ = true, lf
		if _, aerr := append(outs, Edit_Part{span_idx = span_idx, bytes = pb}); aerr != nil {
			for rem_pb in parts[pbi:] { delete(rem_pb, alloc) }
			edit_report_oom(ci_rep, stderr_w, disp, o, bguard, true)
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
edit_options_of :: proc "contextless" (o: ^Options) -> engine.Edit_Options {
	return {
		budget             = o.budget,
		reflow             = o.reflow,
		edit_anchors       = o.edit_anchors,
		overwrite_formulas = o.overwrite_formulas,
		indent             = 0 if o.compact else u8(max(o.indent, 0)),
		tab                = o.tab && !o.compact,
	}
}

@(private)
edit_is_empty_json :: proc(src: []u8, e: engine.Format_Entry, fr: engine.Framing, disp: string, ci_rep: ^CI_Report, stderr_w: io.Writer) -> bool {
	if !(e.family == .Json && fr == .Single && is_empty_after_bom(src)) { return false }
	if ci_rep != nil {
		_ = ci_record_empty_json(ci_rep, disp)
	} else {
		fmt.wprintf(stderr_w, "stury: parse error (%s): empty input\n", disp)
	}
	return true
}

@(private)
edit_overlay_from_doc :: proc(h: ^query.Heap, doc: tape.Document) -> (inp: query.Value, ov: ^stury.Overlay, doc_inp: query.Value, ok: bool) {
	d := doc
	ost: query.Status
	inp, ov, ost = query.overlay_from_doc(h, d, doc_owned = true)
	if ost != .Ok {
		tape.destroy_document(&d)
		return query.ABSENT, nil, query.ABSENT, false
	}
	dok: bool
	doc_inp, dok = query.overlay_base_root(inp)
	if !dok {
		query.release(h, inp)
		return query.ABSENT, nil, query.ABSENT, false
	}
	return inp, ov, doc_inp, true
}

@(private)
edit_budget_alloc :: proc "contextless" (sh: ^Shared_Query_State, fallback: runtime.Allocator) -> runtime.Allocator {
	return sh.budget_alloc if (sh != nil && sh.budget_alloc.procedure != nil) else fallback
}

@(private)
edit_bguard :: proc "contextless" (sh: ^Shared_Query_State, o: ^Options) -> ^Locked_Allocator {
	return &sh.budget_guard if (sh != nil && o != nil && o.budget.memory > 0) else nil
}

@(private)
edit_budget_exceeded :: proc(bguard: ^Locked_Allocator, o: ^Options, is_alloc := false) -> bool {
	if locked_allocator_exceeded(bguard) {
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
edit_build_doc :: proc(
	o: ^Options,
	src: []u8,
	sp: engine.Spec,
	ro: tape.Options,
	disp: string,
	stderr_w: io.Writer,
	ci_rep: ^CI_Report,
	bguard: ^Locked_Allocator,
	alloc: runtime.Allocator,
	place_src: []u8 = nil,
	place_off: u64 = 0,
	bstury_doc_idx := -1,
) -> (doc: tape.Document, ok: bool) {
	berr: tape.Error
	if bstury_doc_idx >= 0 {
		doc, berr = engine.bstury_build_at(src, u32(bstury_doc_idx), ro, alloc)
	} else {
		doc, berr = engine.build(src, sp, ro, alloc)
	}
	if berr != nil {
		is_a := tape_err_is_alloc(berr)
		if edit_budget_exceeded(bguard, o, is_a) {
			edit_report_oom(ci_rep, stderr_w, disp, o, bguard, is_a)
		} else {
			_ = report_tape_error(ci_rep, stderr_w, disp, berr, src, sp, false, place_src, place_off, no_snippet = len(o.redact_paths) > 0)
		}
		return {}, false
	}
	return doc, true
}

@(private)
edit_options_for_spec :: proc "contextless" (o: ^Options, sp: engine.Spec) -> engine.Edit_Options {
	eopts := edit_options_of(o)
	if es, ok_e := engine.entry_of_spec(sp); ok_e {
		if es.family == .Yaml {
			if out_ydialect, out_yset := effective_out_yaml_schema(o); out_yset {
				eopts.format = tape.Yaml_Options{dialect = out_ydialect}
			}
		} else if es.family == .Xml {
			eopts.tolerate = o.xml_tolerate
		} else if es.family == .Json {
			eopts.tolerate = o.json_tolerate
		} else if es.family == .Dsv {
			eopts.tolerate = o.dsv_tolerate
		}
	}
	return eopts
}

@(private)
edit_reconcile_bytes :: proc(
	o: ^Options,
	h: ^query.Heap,
	ov: ^stury.Overlay,
	val: query.Value,
	sp: engine.Spec,
	eopts: engine.Edit_Options,
	disp: string,
	stderr_w: io.Writer,
	ci_rep: ^CI_Report,
	bguard: ^Locked_Allocator,
	balloc, dst_alloc, err_alloc: runtime.Allocator,
	unshared_out: ^[dynamic]engine.Edit_Unshare_Event = nil,
) -> (out: []u8, ok: bool) {
	cres, cerr := engine.reconcile_edit(h, ov, val, sp, eopts, balloc)
	if cerr != nil {
		engine.destroy_commit_result(&cres)
		is_a := edit_err_is_alloc(cerr)
		if edit_budget_exceeded(bguard, o, is_a) {
			edit_report_oom(ci_rep, stderr_w, disp, o, bguard, is_a)
		} else {
			msg := stury.edit_format_error(cerr, err_alloc)
			edit_fail_msg(ci_rep, stderr_w, disp, "stury: edit refused", msg)
			delete(msg, err_alloc)
		}
		return nil, false
	}
	edit_append_unshared(unshared_out, cres.unshared, err_alloc)
	if balloc == dst_alloc {
		out = cres.bytes
		cres.bytes = nil
		engine.destroy_commit_result(&cres)
		return out, true
	}
	cloned, cl_err := slice.clone(cres.bytes, dst_alloc)
	engine.destroy_commit_result(&cres)
	if cl_err != nil {
		edit_report_oom(ci_rep, stderr_w, disp, o, bguard, cl_err != .None)
		return nil, false
	}
	return cloned, true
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
	sh.compact_cfg = {}
	sh.cfg = &sh.compact_cfg
	if sh.init_oom {
		fmt.wprintln(stderr_w, "stury: error: out of memory")
		shared_query_destroy(sh)
		jq.destroy_plan(&plan)
		jq.destroy_program(prog)
		return {}, false, EXIT_RUNTIME
	}
	worker, wok := stury.session_new_worker(&sh.session, alloc)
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
	stury.session_free_worker(dw.worker)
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
	bstury_doc_idx := -1,
) -> (matched, halted: bool, code: int) {
	if dw == nil || !dw.active { return true, false, EXIT_OK }
	balloc := edit_budget_alloc(dw.sh, alloc)
	dw_bguard := &dw.sh.budget_guard if (dw.sh != nil && o.budget.memory > 0) else bguard
	doc, dok := edit_build_doc(o, src, sp, ro, display, stderr_w, ci_rep, dw_bguard, balloc, place_src, place_off, bstury_doc_idx = bstury_doc_idx)
	if !dok { return false, false, EXIT_RUNTIME }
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
	jq.run_init(&jrun, dw.sh.main_prog, &ev.h, ev.globs, jq.Run_Options{
		hooks = &dw.worker.hooks,
		steps = int(min(o.budget.steps, u64(max(int)))),
	})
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

	if hlt, ec := edit_handle_jq_end(o, &jrun, end, &ev.h, dw_bguard, display, stderr_w, ci_rep, alloc, allow_stopped = ps.matched); hlt || ec != EXIT_OK {
		return false, hlt, ec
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
	bstury_doc_idx := -1,
) -> (skip, halted: bool, code: int) {
	if dw == nil || !dw.active {
		return false, false, EXIT_OK
	}
	matched, hlt, ec := edit_eval_doc_where(dw, o, rec, sp, ro, disp, stderr_w, alloc, place_src, place_off, ci_rep, doc_index = doc_idx, file_idx = file_idx, bguard = bguard, bstury_doc_idx = bstury_doc_idx)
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
	cloned, cerr := engine.clone_unshare_events(src, alloc)
	if cerr != nil { return }
	if _, err := append(dst, ..cloned); err != nil {
		engine.destroy_unshare_events(cloned, alloc)
		return
	}
	delete(cloned, alloc)
}

@(private)
edit_destroy_unshared :: proc(events: ^[dynamic]engine.Edit_Unshare_Event, alloc: runtime.Allocator) {
	for u in events^ {
		delete(u.anchor, alloc)
		delete(u.path, alloc)
		delete(u.detail, alloc)
	}
	delete(events^)
	events^ = nil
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
	same_fmt := true,
	dropped_out: ^tape.Facts = nil,
	bstury_doc_idx := -1,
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

	balloc := edit_budget_alloc(sh, alloc)
	bguard := edit_bguard(sh, o)
	doc, dok := edit_build_doc(o, src, sp, ro, display, stderr_w, ci_rep, bguard, balloc, place_src, place_off, bstury_doc_idx = bstury_doc_idx)
	if !dok { return parts, false, false, EXIT_RUNTIME }
	root_is_flow := tape.style(&doc, tape.ROOT) == .Flow
	has_alias := .Alias in doc.present
	in_facts := doc_fact_kinds(&doc) if !same_fmt else {}
	if sh.lang == .Sq {
		defer tape.destroy_document(&doc)
		out_sp := sp if same_fmt else o.to_spec
		need_render_ser := false
		if !same_fmt {
			if o.to_render != .None {
				need_render_ser = true
			} else if te, tok := engine.entry_of_spec(o.to_spec); tok && te.tabular {
				need_render_ser = true
			}
		}
		commit_sp := sp if need_render_ser else out_sp
		eopts := edit_options_for_spec(o, commit_sp)
		cres, sq_res := stury.session_sq_edit_doc(worker, &doc, commit_sp, eopts, source_file = display, raw_source = string(src), allocator = balloc)
		defer stury.query_result_destroy(&sq_res)
		if sq_res.err != .None {
			engine.destroy_commit_result(&cres)
			is_a := sq_res.err == .No_Memory || (sq_res.edit_err != nil && edit_err_is_alloc(sq_res.edit_err))
			if edit_budget_exceeded(bguard, o, is_a) {
				edit_report_oom(ci_rep, stderr_w, display, o, bguard, is_a)
			} else if sq_res.err == .Exceeded {
				msg := sq_res.message if len(sq_res.message) > 0 else "budget exceeded"
				if ci_rep != nil {
					edit_fail_msg(ci_rep, stderr_w, display, "stury: budget exceeded", msg)
				} else {
					fmt.wprintf(stderr_w, "stury: budget exceeded (%s): %s%s\n", display, msg, budget_flag_hint(o.budget, msg))
				}
			} else if sq_res.edit_err != nil {
				msg := sq_res.message if len(sq_res.message) > 0 else "edit refused"
				edit_fail_msg(ci_rep, stderr_w, display, "stury: edit refused", msg)
			} else {
				msg := sq_res.message if len(sq_res.message) > 0 else "execution failed"
				if ci_rep == nil {
					write_sq_runtime_error(stderr_w, display, msg)
				} else {
					edit_fail_msg(ci_rep, stderr_w, display, "stury: sq error", msg)
				}
			}
			return parts, false, false, EXIT_RUNTIME
		}
		defer engine.destroy_commit_result(&cres)
		edit_append_unshared(unshared_out, cres.unshared, alloc)
		out_bytes: []u8
		if need_render_ser {
			doc2, d2ok := edit_build_doc(o, cres.bytes, sp, ro, display, stderr_w, ci_rep, bguard, balloc)
			if !d2ok { return parts, false, false, EXIT_RUNTIME }
			uh: query.Heap
			query.heap_init(&uh, balloc, memory_limit = o.budget.memory, depth = int(o.budget.depth))
			defer query.heap_destroy(&uh)
			uval, ust := query.document_value(&uh, doc2, owned = true)
			if ust != .Ok {
				tape.destroy_document(&doc2)
				edit_report_oom(ci_rep, stderr_w, display, o, bguard, true)
				return parts, false, false, EXIT_RUNTIME
			}
			defer query.release(&uh, uval)
			sok: bool
			out_bytes, sok = edit_serialize_to_format(o, &uh, uval, o.to_spec, display, stderr_w, balloc, alloc, alloc, ci_rep, bguard)
			if !sok { return parts, false, false, EXIT_RUNTIME }
			edit_note_dropped_facts(o, ci_rep, in_facts, dropped_out)
		} else {
			if !same_fmt {
				if dropped_out != nil { dropped_out^ += cres.dropped }
				edit_note_dropped_facts(o, ci_rep, in_facts, dropped_out)
			}
			need_nl := false
			if !same_fmt {
				if te, tok := engine.entry_of_spec(out_sp); tok && !te.binary && (len(cres.bytes) == 0 || cres.bytes[len(cres.bytes) - 1] != '\n') {
					need_nl = true
				}
			}
			if need_nl {
				nb, nerr := make([]u8, len(cres.bytes) + 1, alloc)
				if nerr != nil {
					edit_report_oom(ci_rep, stderr_w, display, o, bguard, true)
					return parts, false, false, EXIT_RUNTIME
				}
				copy(nb, cres.bytes)
				nb[len(cres.bytes)] = '\n'
				out_bytes = nb
			} else {
				raw := cres.bytes
				cres.bytes = nil
				tx_ok: bool
				out_bytes, tx_ok = edit_transfer_bytes(raw, balloc, alloc, o, display, stderr_w, ci_rep, bguard)
				if !tx_ok { return parts, false, false, EXIT_RUNTIME }
			}
		}
		if _, aerr := append(&parts, out_bytes); aerr != nil {
			delete(out_bytes, alloc)
			edit_report_oom(ci_rep, stderr_w, display, o, bguard, aerr != .None)
			return parts, false, false, EXIT_RUNTIME
		}
		keep_parts = true
		return parts, false, false, EXIT_OK
	}
	ev: Edit_Eval_Ctx
	if !edit_eval_ctx_init(&ev, o, sh, worker, display, alloc, doc_idx = max(doc_index, 0), file_idx = file_idx) {
		tape.destroy_document(&doc)
		return parts, false, false, EXIT_RUNTIME
	}
	defer edit_eval_ctx_destroy(&ev)
	inp, ov, doc_inp, ov_ok := edit_overlay_from_doc(&ev.h, doc)
	if !ov_ok {
		edit_report_oom(ci_rep, stderr_w, display, o, bguard, true)
		return parts, false, false, EXIT_RUNTIME
	}
	defer query.release(&ev.h, inp)
	// Evaluate over the immutable base `.Node` view sharing `ov.base` so reorders/copies
	// never alias live overlay handles during `reconcile_overlay`, while keeping provenance and fact writes.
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
				msg := fmt.aprintf("document %d produced no output (refusing to drop documents)", doc_index, allocator = alloc)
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
				msg = fmt.aprintf("document %d produced %d outputs, expected 1", doc_index, len(outs), allocator = alloc)
			} else {
				msg = fmt.aprintf("filter must emit 1 output, got %d", len(outs), allocator = alloc)
			}
			edit_fail_msg(ci_rep, stderr_w, display, "stury: edit", msg)
			delete(msg, alloc)
			return parts, false, false, EXIT_RUNTIME
		}
	}
	eopts := edit_options_for_spec(o, sp)
	for v, i in outs {
		vt := query.type_of(v)
		last_falsy = (vt == .Null || vt == .False)
		if i == 0 && same_fmt {
			cloned, rok := edit_reconcile_bytes(o, &ev.h, ov, v, sp, eopts, display, stderr_w, ci_rep, bguard, balloc, alloc, alloc, unshared_out)
			if !rok { return parts, false, false, EXIT_RUNTIME }
			if _, aerr := append(&parts, cloned); aerr != nil {
				delete(cloned, alloc)
				edit_report_oom(ci_rep, stderr_w, display, o, bguard, aerr != .None)
				return parts, false, false, EXIT_RUNTIME
			}
		} else if i == 0 {
			ser_val := v
			anchor_src: []u8
			defer delete(anchor_src, balloc)
			v2 := query.ABSENT
			defer if v2.kind != .Absent { query.release(&ev.h, v2) }
			if eopts.edit_anchors && has_alias {
				rec_bytes, rok := edit_reconcile_bytes(o, &ev.h, ov, v, sp, eopts, display, stderr_w, ci_rep, bguard, balloc, balloc, alloc, unshared_out)
				if !rok { return parts, false, false, EXIT_RUNTIME }
				anchor_src = rec_bytes
				doc2, d2ok := edit_build_doc(o, anchor_src, sp, ro, display, stderr_w, ci_rep, bguard, balloc)
				if !d2ok { return parts, false, false, EXIT_RUNTIME }
				v2_val, v2st := query.document_value(&ev.h, doc2, owned = true)
				if v2st != .Ok {
					tape.destroy_document(&doc2)
					edit_report_oom(ci_rep, stderr_w, display, o, bguard, true)
					return parts, false, false, EXIT_RUNTIME
				}
				v2 = v2_val
				ser_val = v2
			}
			ser, sok := edit_serialize_to_format(o, &ev.h, ser_val, o.to_spec, display, stderr_w, balloc, alloc, alloc, ci_rep, bguard)
			if !sok { return parts, false, false, EXIT_RUNTIME }
			edit_note_dropped_facts(o, ci_rep, in_facts, dropped_out)
			if _, aerr := append(&parts, ser); aerr != nil {
				delete(ser, alloc)
				edit_report_oom(ci_rep, stderr_w, display, o, bguard, aerr != .None)
				return parts, false, false, EXIT_RUNTIME
			}
		} else {
			e_sp, ok_e := engine.entry_of_spec(sp)
			indent_val := o.indent
			if o.compact {
				indent_val = 0
			} else if !single_doc && !o.indent_set {
				indent_val = (0 if root_is_flow else o.indent) if (ok_e && e_sp.family == .Yaml) else 0
			}
			wopts := make_write_opts(o, sp, indent_val)
			if !single_doc { wopts.framing = .None }
			part_bytes, part_ok := edit_write_extra_value(o, &ev.h, v, sp, wopts, !single_doc && (!ok_e || !e_sp.binary), display, stderr_w, ci_rep, bguard, balloc, alloc)
			if !part_ok { return parts, false, false, EXIT_RUNTIME }
			if _, aerr := append(&parts, part_bytes); aerr != nil {
				delete(part_bytes, alloc)
				edit_report_oom(ci_rep, stderr_w, display, o, bguard, true)
				return parts, false, false, EXIT_RUNTIME
			}
		}
	}
	keep_parts = true
	return parts, last_falsy, false, EXIT_OK
}

@(private = "file")
edit_note_dropped_facts :: proc(o: ^Options, ci_rep: ^CI_Report, in_facts: tape.Facts, dropped_out: ^tape.Facts) {
	if ci_rep != nil || in_facts == {} || dropped_out == nil { return }
	comment_mask :: tape.Facts{.Comment, .Comment_Inline, .Comment_Foot}
	keeps_comments, keeps_attrs := false, false
	if o.to_render == .None {
		if te, tok := engine.entry_of_spec(o.to_spec); tok && te.format != nil {
			keeps_comments = (.Comment in te.format.facts) if !te.tabular else (o.dsv_out.comment != 0)
			keeps_attrs = .Attribute in te.format.facts
		}
	}
	if (in_facts & comment_mask) != {} && !keeps_comments { dropped_out^ += {.Comment} }
	if .Attribute in in_facts && !keeps_attrs { dropped_out^ += {.Attribute} }
}

@(private = "file")
write_err_is_alloc :: proc "contextless" (err: engine.Write_Error) -> bool {
	if err == nil { return false }
	_, is_a := err.(runtime.Allocator_Error)
	return is_a
}

@(private = "file")
edit_report_write_fail :: proc(
	ci_rep: ^CI_Report, stderr_w: io.Writer, disp: string, o: ^Options, bguard: ^Locked_Allocator,
	werr: engine.Write_Error, fallback: string, alloc: runtime.Allocator,
) {
	is_a := write_err_is_alloc(werr)
	if edit_budget_exceeded(bguard, o, is_a) {
		edit_report_oom(ci_rep, stderr_w, disp, o, bguard, is_a)
		return
	}
	if werr != nil {
		msg := write_error_string(werr, alloc)
		edit_fail_msg(ci_rep, stderr_w, disp, "stury: edit", msg)
		delete(msg, alloc)
		return
	}
	edit_fail_msg(ci_rep, stderr_w, disp, "stury: edit", fallback)
}

@(private = "file")
edit_transfer_bytes :: proc(
	src: []u8, src_alloc, dst_alloc: runtime.Allocator,
	o: ^Options, disp: string, stderr_w: io.Writer, ci_rep: ^CI_Report, bguard: ^Locked_Allocator,
) -> (out: []u8, ok: bool) {
	if src_alloc == dst_alloc { return src, true }
	cloned, cerr := slice.clone(src, dst_alloc)
	delete(src, src_alloc)
	if cerr != nil {
		edit_report_oom(ci_rep, stderr_w, disp, o, bguard, true)
		return nil, false
	}
	return cloned, true
}

@(private = "file")
edit_serialize_to_format :: proc(
	o: ^Options,
	h: ^query.Heap,
	val: query.Value,
	to_sp: engine.Spec,
	disp: string,
	stderr_w: io.Writer,
	balloc, dst_alloc, err_alloc: runtime.Allocator,
	ci_rep: ^CI_Report = nil,
	bguard: ^Locked_Allocator = nil,
) -> (out: []u8, ok: bool) {
	if o.to_render != .None {
		buf: bytes.Buffer
		bytes.buffer_init_allocator(&buf, 0, 256, balloc)
		keep := false
		defer if !keep { bytes.buffer_destroy(&buf) }
		rtw: Render_Table_Writer
		if !render_table_writer_start(&rtw, o.to_render, o, bytes.buffer_to_stream(&buf), balloc) {
			edit_report_write_fail(ci_rep, stderr_w, disp, o, bguard, nil, "cannot render output", err_alloc)
			return nil, false
		}
		if !render_table_writer_value(&rtw, h, val) {
			werr := rtw.err
			render_table_writer_drop(&rtw)
			edit_report_write_fail(ci_rep, stderr_w, disp, o, bguard, werr, "cannot render edited value", err_alloc)
			return nil, false
		}
		if rerr, rmsg := render_table_writer_end(&rtw); rerr != nil {
			if rmsg != "" && !edit_budget_exceeded(bguard, o, write_err_is_alloc(rerr)) {
				edit_fail_msg(ci_rep, stderr_w, disp, "stury: edit", rmsg)
			} else {
				edit_report_write_fail(ci_rep, stderr_w, disp, o, bguard, rerr, "cannot render output", err_alloc)
			}
			delete(rmsg, balloc)
			return nil, false
		}
		keep = true
		return edit_transfer_bytes(buf.buf[:], balloc, dst_alloc, o, disp, stderr_w, ci_rep, bguard)
	}

	to_e, _ := engine.entry_of_spec(to_sp)
	wopts := make_write_opts(o, to_sp, 0 if o.compact else o.indent)
	if to_e.tabular {
		buf: bytes.Buffer
		bytes.buffer_init_allocator(&buf, 0, 256, balloc)
		keep := false
		defer if !keep { bytes.buffer_destroy(&buf) }
		tw: engine.Dsv_Writer
		if serr := engine.dsv_writer_start(&tw, to_sp, wopts, bytes.buffer_to_stream(&buf), balloc); serr != nil {
			edit_report_write_fail(ci_rep, stderr_w, disp, o, bguard, serr, "", err_alloc)
			return nil, false
		}
		row_ok := true
		row_err: engine.Write_Error
		if query.type_of(val) == .Array {
			if c, cs := query.cursor_open(h, val); cs != .Ok {
				row_ok = false
			} else {
				defer query.cursor_close(&c)
				for {
					ck, rv, more, ns := query.cursor_next(h, &c)
					if ns != .Ok { row_ok = false; break }
					if !more { break }
					query.release(h, ck)
					row_ok, row_err = write_table_row(h, rv, &tw)
					query.release(h, rv)
					if !row_ok { break }
				}
			}
		} else {
			row_ok, row_err = write_table_row(h, val, &tw)
		}
		if !row_ok {
			engine.dsv_writer_drop(&tw)
			edit_report_write_fail(ci_rep, stderr_w, disp, o, bguard, row_err if row_err != nil else engine.Write_Refused{why = .No_Spelling}, "", err_alloc)
			return nil, false
		}
		if _, eerr := engine.dsv_writer_end(&tw); eerr != nil {
			edit_report_write_fail(ci_rep, stderr_w, disp, o, bguard, eerr, "", err_alloc)
			return nil, false
		}
		keep = true
		return edit_transfer_bytes(buf.buf[:], balloc, dst_alloc, o, disp, stderr_w, ci_rep, bguard)
	}

	buf, berr := make([dynamic]u8, 0, 0 if o.budget.memory > 0 else 256, balloc)
	if berr != nil {
		edit_report_oom(ci_rep, stderr_w, disp, o, bguard, true)
		return nil, false
	}
	wok, emsg := write_value_as_format(h, val, to_sp, wopts, &buf, {}, int(o.budget.depth), balloc)
	if !wok {
		delete(buf)
		if edit_budget_exceeded(bguard, o, false) {
			edit_report_oom(ci_rep, stderr_w, disp, o, bguard, true)
		} else {
			edit_fail_msg(ci_rep, stderr_w, disp, "stury: edit", emsg)
		}
		delete(emsg, balloc)
		return nil, false
	}
	if !to_e.binary && (len(buf) == 0 || buf[len(buf) - 1] != '\n') {
		if _, aerr := append(&buf, '\n'); aerr != nil {
			delete(buf)
			edit_report_oom(ci_rep, stderr_w, disp, o, bguard, true)
			return nil, false
		}
	}
	return edit_transfer_bytes(buf[:], balloc, dst_alloc, o, disp, stderr_w, ci_rep, bguard)
}

@(private = "file")
edit_format_unpatched_doc :: proc(
	o: ^Options,
	src: []u8,
	sp: engine.Spec,
	ro: tape.Options,
	disp: string,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	ci_rep: ^CI_Report,
	balloc, dst_alloc: runtime.Allocator,
	place_src: []u8 = nil,
	place_off: u64 = 0,
	dropped_out: ^tape.Facts = nil,
	bguard: ^Locked_Allocator = nil,
) -> (out: []u8, ok: bool) {
	no_snip := len(o.redact_paths) > 0
	if o.to_render != .None {
		udoc, uok := edit_build_doc(o, src, sp, ro, disp, stderr_w, ci_rep, bguard, balloc, place_src, place_off)
		if !uok { return nil, false }
		uh: query.Heap
		query.heap_init(&uh, balloc, memory_limit = o.budget.memory, depth = int(o.budget.depth))
		defer query.heap_destroy(&uh)
		uval, ust := query.document_value(&uh, udoc, owned = true)
		if ust != .Ok {
			tape.destroy_document(&udoc)
			edit_report_oom(ci_rep, stderr_w, disp, o, bguard, true)
			return nil, false
		}
		defer query.release(&uh, uval)
		return edit_serialize_to_format(o, &uh, uval, o.to_spec, disp, stderr_w, balloc, dst_alloc, dst_alloc, ci_rep, bguard)
	}
	to_sp := o.to_spec
	wopts := make_write_opts(o, to_sp, 0 if o.compact else o.indent)
	ubuf: bytes.Buffer
	bytes.buffer_init_allocator(&ubuf, 0, 0 if o.budget.memory > 0 else len(src), balloc)
	udr, uerr := engine.format_to(bytes.buffer_to_stream(&ubuf), src, sp, to_sp, ro, wopts, balloc)
	if uerr != nil {
		bytes.buffer_destroy(&ubuf)
		is_alloc := false
		if we, is_w := uerr.(engine.Write_Error); is_w {
			_, is_alloc = we.(runtime.Allocator_Error)
		} else if te, is_t := uerr.(tape.Error); is_t {
			_, is_alloc = te.(runtime.Allocator_Error)
		}
		if edit_budget_exceeded(bguard, o, is_alloc) {
			edit_report_oom(ci_rep, stderr_w, disp, o, bguard, is_alloc)
		} else {
			_ = report_format_error(uerr, disp, src, sp, osink, stderr_w, dst_alloc, place_src, place_off, to_sp = to_sp, ro = ro, ci_rep = ci_rep, no_snippet = no_snip)
		}
		return nil, false
	}
	if dropped_out != nil { dropped_out^ += udr }
	return edit_transfer_bytes(bytes.buffer_to_bytes(&ubuf), balloc, dst_alloc, o, disp, stderr_w, ci_rep, bguard)
}

@(private = "file")
check_patch_doc_bounds :: proc(patch_n, doc_n: int, ci_rep: ^CI_Report, stderr_w: io.Writer, disp: string, alloc: runtime.Allocator) -> bool {
	if patch_n <= 1 || patch_n == doc_n { return true }
	msg := fmt.aprintf("patch has %d documents but input has %d %s", patch_n, doc_n, "document" if doc_n == 1 else "documents", allocator = alloc)
	edit_fail_msg(ci_rep, stderr_w, disp, "stury: edit", msg)
	delete(msg, alloc)
	return false
}

@(private)
edit_write_extra_value :: proc(
	o: ^Options,
	h: ^query.Heap,
	v: query.Value,
	sp: engine.Spec,
	wopts: engine.Write_Options,
	trim_nl: bool,
	display: string,
	stderr_w: io.Writer,
	ci_rep: ^CI_Report,
	bguard: ^Locked_Allocator,
	balloc, dst_alloc: runtime.Allocator,
) -> (out: []u8, ok: bool) {
	buf, berr := make([dynamic]u8, 0, 0 if o.budget.memory > 0 else 128, balloc)
	if berr != nil {
		edit_report_oom(ci_rep, stderr_w, display, o, bguard, true)
		return nil, false
	}
	wok, emsg := write_value_as_format(h, v, sp, wopts, &buf, {}, int(o.budget.depth), balloc)
	if !wok {
		delete(buf)
		if edit_budget_exceeded(bguard, o, false) {
			delete(emsg, balloc)
			edit_report_oom(ci_rep, stderr_w, display, o, bguard, true)
		} else {
			edit_fail_msg(ci_rep, stderr_w, display, "stury: edit", emsg)
			delete(emsg, balloc)
		}
		return nil, false
	}
	if trim_nl {
		for len(buf) > 0 && (buf[len(buf) - 1] == '\n' || buf[len(buf) - 1] == '\r') {
			pop(&buf)
		}
	}
	return edit_transfer_bytes(buf[:], balloc, dst_alloc, o, display, stderr_w, ci_rep, bguard)
}

@(private = "file")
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
edit_join_records :: proc(src: []u8, spans: []Edit_Span, outs: []Edit_Part, fr: engine.Framing, e: engine.Format_Entry, alloc: runtime.Allocator) -> ([]u8, bool) {
	out, aerr0 := make([dynamic]u8, 0, len(src), alloc)
	if aerr0 != nil { return nil, false }
	if len(outs) == 0 { return out[:], true }
	keep := false
	defer if !keep { delete(out) }

	sep_nl := "\n"
	if len(spans) > 0 {
		tail0 := src[spans[0].end:]
		if len(tail0) >= 2 && tail0[0] == '\r' && tail0[1] == '\n' { sep_nl = "\r\n" }
	}
	prev_span := -1
	for p, pi in outs {
		if pi == 0 {
			if len(spans) == 0 {
				if fr == .Seq {
					if _, e1 := append(&out, 0x1e); e1 != nil { return nil, false }
				}
			} else if p.span_idx == 0 {
				if _, e1 := append(&out, ..src[0:spans[0].lo]); e1 != nil { return nil, false }
			} else if fr == .Seq {
				if p.span_idx > 0 {
					lead := src[spans[p.span_idx - 1].end:spans[p.span_idx].lo]
					if rs := bytes.index_byte(lead, 0x1e); rs >= 0 {
						if _, e1 := append(&out, ..lead[rs:]); e1 != nil { return nil, false }
					} else if _, e1 := append(&out, 0x1e); e1 != nil { return nil, false }
				} else if _, e1 := append(&out, 0x1e); e1 != nil { return nil, false }
			} else {
				if _, e1 := append(&out, ..src[0:spans[0].lo]); e1 != nil { return nil, false }
			}
		} else if p.span_idx >= 0 && p.span_idx == prev_span {
			tail := src[spans[p.span_idx].end:]
			if _, e1 := append(&out, "\r\n" if (len(tail) >= 2 && tail[0] == '\r' && tail[1] == '\n') else "\n"); e1 != nil { return nil, false }
			if fr == .Seq {
				if _, e2 := append(&out, 0x1e); e2 != nil { return nil, false }
			}
		} else if p.span_idx >= 0 && prev_span >= 0 && (p.span_idx == prev_span + 1 || (p.span_idx > prev_span && e.family != .Yaml)) {
			gap := src[spans[prev_span if p.span_idx == prev_span + 1 else p.span_idx - 1].end:spans[p.span_idx].lo]
			if len(gap) > 0 {
				if _, e1 := append(&out, ..gap); e1 != nil { return nil, false }
			} else if e.family == .Yaml {
				if append_yaml_doc_sep(&out, p.bytes, check_end = false) != nil { return nil, false }
			} else if fr == .Concatenated && e.family == .Json && json_needs_sep(out[:], p.bytes) {
				if _, e1 := append(&out, ' '); e1 != nil { return nil, false }
			}
		} else {
			if fr == .Seq {
				if len(out) > 0 && out[len(out) - 1] != '\n' {
					if _, e1 := append(&out, '\n'); e1 != nil { return nil, false }
				}
				if _, e2 := append(&out, 0x1e); e2 != nil { return nil, false }
			} else if e.family == .Yaml {
				if append_yaml_doc_sep(&out, p.bytes, check_end = false) != nil { return nil, false }
			} else if !e.binary && len(out) > 0 && out[len(out) - 1] != '\n' {
				if _, e1 := append(&out, sep_nl); e1 != nil { return nil, false }
			}
		}
		if _, ep := append(&out, ..p.bytes); ep != nil { return nil, false }
		prev_span = p.span_idx
	}
	if len(spans) > 0 {
		tail := src[spans[len(spans) - 1].end:]
		if len(tail) > 0 && !(outs[len(outs) - 1].span_idx < 0 && len(out) > 0 && out[len(out) - 1] == '\n' && len(tail) == 1 && tail[0] == '\n') {
			if _, et := append(&out, ..tail); et != nil { return nil, false }
		}
	} else if !e.binary && (len(out) == 0 || out[len(out) - 1] != '\n') {
		if _, en := append(&out, '\n'); en != nil { return nil, false }
	}
	keep = true
	return out[:], true
}

@(private, optimization_mode = "favor_size")
jq_run_value_collect :: proc(jrun: ^jq.Run, inp: query.Value, out_vals: ^[dynamic]query.Value) -> (end: jq.Run_End, oom: bool) {
	Outs :: struct { vals: ^[dynamic]query.Value, oom: bool }
	outs := Outs{vals = out_vals}
	end = jq.run_value(jrun, inp, proc(d: rawptr, v: query.Value, h_ptr: ^query.Heap) -> bool {
		os_ptr := (^Outs)(d)
		if _, aerr := append(os_ptr.vals, v); aerr != nil {
			query.release(h_ptr, v)
			os_ptr.oom = true
			return false
		}
		return true
	}, rawptr(&outs))
	return end, outs.oom
}

@(private = "file")
edit_handle_jq_end :: proc(
	o: ^Options,
	jrun: ^jq.Run,
	end: jq.Run_End,
	h: ^query.Heap,
	bguard: ^Locked_Allocator,
	display: string,
	stderr_w: io.Writer,
	ci_rep: ^CI_Report,
	alloc: runtime.Allocator,
	allow_stopped := false,
) -> (halted: bool, code: int) {
	if end == .Halted {
		hs := jq.run_halt(jrun)
		if msg := stury.session_format_halt_text(h, hs, alloc, TOO_DEEP_TEXT); msg != "" {
			_, _ = io.write_string(stderr_w, msg)
			delete(msg, alloc)
		}
		return true, hs.code
	}
	if end != .Done && !(allow_stopped && end == .Stopped) {
		e := query.take_error(h)
		if e.kind == .None && edit_budget_exceeded(bguard, o, h.tainted) {
			query.destroy_error(h, &e)
			edit_report_oom(ci_rep, stderr_w, display, o, bguard, true)
			return false, EXIT_RUNTIME
		}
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
		} else if o.patch_file != "" || o.merge_patch_file != "" {
			fmt.wprintf(stderr_w, "stury: patch error (at %s): %s\n", display, msg)
		} else {
			fmt.wprintf(stderr_w, "jq: error (at %s): %s\n", display, msg)
		}
		delete(msg, alloc)
		return false, EXIT_RUNTIME
	}
	return false, EXIT_OK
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
	jq.run_init(&jrun, sh.main_prog, h, globs, jq.Run_Options{
		hooks        = hooks,
		steps        = int(min(o.budget.steps, u64(max(int)))),
		keep_origins = true,
	})
	defer jq.run_destroy(&jrun)

	bguard := edit_bguard(sh, o)
	end, oom := jq_run_value_collect(&jrun, inp, out_vals)
	if oom {
		edit_report_oom(ci_rep, stderr_w, display, o, bguard, true)
		return false, EXIT_RUNTIME
	}
	return edit_handle_jq_end(o, &jrun, end, h, bguard, display, stderr_w, ci_rep, alloc)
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
	if has_utf8_bom(src) { pos = 3 }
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

// Finishes a Markdown frontmatter edit (strip synthetic YAML header, rejoin body, emit notes/diff, commit).
@(private)
edit_markdown_finish :: proc(
	base_o, file_o: ^Options,
	p, disp: string,
	src, fm_eff, edited_fm: []u8,
	fm: Frontmatter_Split,
	fm_sp: engine.Spec,
	fm_ro: tape.Options,
	fm_synth_prefix: string,
	fm_same_fmt, skipped, multi_files, skip_release: bool,
	dropped: tape.Facts,
	unshared: []engine.Edit_Unshare_Event,
	iv: ^Input_View,
	ip_batch: ^In_Place_Batch,
	runner: ^tape.Runner,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	ci_rep: ^CI_Report,
	changed: ^bool,
	bguard: ^Locked_Allocator,
	balloc, alloc: runtime.Allocator,
) -> (code: int, io_fatal: bool) {
	if base_o.in_place && !fm_same_fmt {
		msg := "in-place edit (-i) of markdown frontmatter cannot convert format with --to (would discard body)"
		if ci_rep != nil {
			_ = ci_report_push(ci_rep, {code = "edit.error", rule_name = "Edit execution error", level = .Error, file = disp, detail_key = msg, message = msg, exit_code = EXIT_USAGE})
		} else {
			fmt.wprintf(stderr_w, "stury: error: %s\n", msg)
		}
		return EXIT_USAGE, false
	}
	stripped_fm: []u8
	stripped_owned := false
	defer if stripped_owned { delete(stripped_fm, balloc) }
	out_bytes: []u8
	out_owned := false
	defer if out_owned && !skip_release { delete(out_bytes, balloc) }

	if skipped {
		out_bytes = src if fm_same_fmt else edited_fm
	} else {
		st_err: runtime.Allocator_Error
		stripped_fm, st_err = markdown_fm_strip_synth(edited_fm, fm_synth_prefix if fm_same_fmt else "", balloc)
		if st_err != nil {
			edit_report_oom(ci_rep, stderr_w, disp, file_o, bguard, st_err != .None)
			return EXIT_RUNTIME, false
		}
		stripped_owned = fm_same_fmt && fm_synth_prefix != ""
		if fm_same_fmt {
			jerr: runtime.Allocator_Error
			out_bytes, jerr = markdown_frontmatter_rejoin(src, fm, stripped_fm, balloc)
			if jerr != nil {
				edit_report_oom(ci_rep, stderr_w, disp, file_o, bguard, jerr != .None)
				return EXIT_RUNTIME, false
			}
			out_owned = true
		} else {
			out_bytes = edited_fm
		}
	}

	if ci_rep == nil && dropped != {} {
		write_dropped_facts_note(stderr_w, disp, dropped)
	}
	maybe_write_inferred_facts_note(file_o, ci_rep, stderr_w, disp, fm_sp)
	edit_emit_unshare_notes(unshared, disp, stderr_w, ci_rep, alloc)
	if file_o.diff_preview && !(skipped && fm_same_fmt) {
		out_sp := fm_sp if fm_same_fmt else file_o.to_spec
		out_fr := engine.Framing.Single if fm_same_fmt else file_o.to_framing
		db_eff: []u8
		db_owned := false
		if file_o.to_render == .None {
			db_eff, _, db_owned, _ = markdown_fm_build_bytes(fm.kind if fm_same_fmt else .None, fm.eol, stripped_fm if fm_same_fmt else edited_fm, alloc)
		}
		defer if db_owned { delete(db_eff, alloc) }
		diff_a := src if file_o.to_render != .None else fm_eff
		diff_b := out_bytes if file_o.to_render != .None else db_eff
		if !edit_emit_diff_preview(file_o, diff_a, diff_b, disp, fm_sp, .Single, out_sp, out_fr, fm_ro, runner, unshared, multi_files, file_o.to_render != .None, false, fm_same_fmt, false, 1, 1, osink, stderr_w, alloc) {
			if osink.failed { return EXIT_USAGE, true }
			edit_report_oom(ci_rep, stderr_w, disp, file_o, bguard, true)
			return EXIT_RUNTIME, false
		}
	}
	out_e, _ := engine.entry_of_spec(fm_sp if fm_same_fmt else file_o.to_spec)
	out_bin := out_e.binary if (!fm_same_fmt && file_o.to_render == .None) else false
	out_code := commit_file_output(base_o, p, disp, src, out_bytes, "would change", osink, stderr_w, alloc, changed, ci_rep, "edit.changed", "File would change under edit", out_bin, iv = iv, ip = {batch = ip_batch})
	return out_code, out_code == EXIT_USAGE && osink.failed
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
	patch_doc_count := 0,
) -> (code: int, open_err, halted, io_fatal: bool) {
	if walk_report_unlisted(o, p, stderr_w) { return EXIT_OK, true, false, false }
	is_patch := patch_doc_count > 0
	disp := "<stdin>" if p == "-" else p
	sp, fr, explicit_spec := detect_file_spec_info(o, p, alloc)
	e, _ := engine.entry_of_spec(sp)
	read_override := in_place_batch_staged_path(ip_batch, p, alloc) if o.in_place else ""
	v, rok := read_input_view_ci(ci_rep, p, stdin_override, stderr_w, alloc, allow_mmap = !o.in_place, max_memory = o.budget.memory, is_binary = entry_skips_magic_decomp(e), opts = o, spec_hint = sp if explicit_spec else nil, read_path_override = read_override)
	if !rok { return EXIT_RUNTIME if v.data_err else EXIT_OK, !v.data_err, false, false }
	defer if !skip_release { input_view_release(&v) }
	src := v.data
	probed := false
	if !explicit_spec {
		sp, fr, probed = resolve_input_spec(o, p, src, alloc)
		e, _ = engine.entry_of_spec(sp)
	}
	if sh.lang == .Sq && o.explain {
		sq_explain_mode(true, o, sh.sq_prog, sp, fr, len(src), probed, stderr_w, alloc)
	}
	if osink != nil {
		out_stream_note_input(osink, u64(len(src)))
	}
	no_snip := len(o.redact_paths) > 0
	balloc := edit_budget_alloc(sh, alloc)
	bguard := edit_bguard(sh, o)
	unshared := make([dynamic]engine.Edit_Unshare_Event, alloc)
	defer if !skip_release { edit_destroy_unshared(&unshared, alloc) }

	// Markdown frontmatter lossless edit passthrough for `.md` / `.markdown` files.
	if !o.raw_input && is_markdown_path(p) {
		fm, fm_sp, fm_ok := markdown_frontmatter_prepare(o, src, sp, e, disp, stderr_w, ci_rep)
		if !fm_ok {
			return EXIT_RUNTIME, false, false, false
		}
		if !check_patch_doc_bounds(patch_doc_count, 1, ci_rep, stderr_w, disp, alloc) {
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
		fm_same_fmt := !o.has_to || (o.to_render == .None && o.to_spec == fm_sp && o.to_framing == .Single)
		fm_dropped: tape.Facts
		skip_fm, dw_hlt, dw_ec := edit_should_skip_doc(dw, o, 0, fm_eff, fm_sp, fm_ro, disp, stderr_w, alloc, nil if fm_eff_owned else src, 0 if fm_eff_owned else u64(fm.fm_lo), ci_rep, file_idx, bguard)
		if dw_hlt || dw_ec != EXIT_OK { return dw_ec, false, dw_hlt, false }
		if skip_fm {
			any_out^ = true
			if fm_same_fmt {
				out_code := commit_file_output(o, p, disp, src, src, "would change", osink, stderr_w, alloc, changed, ci_rep, "edit.changed", "File would change under edit", false, iv = &v, ip = {batch = ip_batch})
				return out_code, false, false, out_code == EXIT_USAGE && osink.failed
			}
			edited_fm, uok := edit_format_unpatched_doc(o, fm_eff, fm_sp, fm_ro, disp, osink, stderr_w, ci_rep, balloc, alloc, nil if fm_eff_owned else src, 0 if fm_eff_owned else u64(fm.fm_lo), &fm_dropped, bguard)
			if !uok { return EXIT_RUNTIME, false, false, false }
			defer delete(edited_fm, alloc)
			out_code, io_f := edit_markdown_finish(o, o, p, disp, src, fm_eff, edited_fm, fm, fm_sp, fm_ro, fm_synth_prefix, false, true, multi_files, skip_release, fm_dropped, unshared[:], &v, ip_batch, runner, osink, stderr_w, ci_rep, changed, bguard, balloc, alloc)
			return out_code, false, false, io_f
		}
		parts, lf, hlt, ec := edit_run_doc(o, sh, worker, fm_eff, fm_sp, fm_ro, true, disp, stderr_w, alloc, nil if fm_eff_owned else src, 0 if fm_eff_owned else u64(fm.fm_lo), ci_rep, doc_index = 0, unshared_out = &unshared, file_idx = file_idx, same_fmt = fm_same_fmt, dropped_out = &fm_dropped)
		defer {
			for pt in parts { delete(pt, alloc) }
			delete(parts)
		}
		if hlt { return ec, false, true, false }
		if ec != EXIT_OK || len(parts) == 0 {
			return ec if ec != EXIT_OK else EXIT_RUNTIME, false, false, false
		}
		any_out^, last_falsy^ = true, lf
		out_code, io_f := edit_markdown_finish(o, o, p, disp, src, fm_eff, parts[0], fm, fm_sp, fm_ro, fm_synth_prefix, fm_same_fmt, false, multi_files, skip_release, fm_dropped, unshared[:], &v, ip_batch, runner, osink, stderr_w, ci_rep, changed, bguard, balloc, alloc)
		return out_code, false, false, io_f
	}

	if !o.raw_input && !e.tabular && fr == .Seq && !seq_has_valid_leading_rs(src) {
		return report_seq_missing_rs(stderr_w, disp), false, false, false
	}

	if !o.raw_input && !o.slurp && edit_is_empty_json(src, e, fr, disp, ci_rep, stderr_w) {
		return EXIT_RUNTIME, false, false, false
	}
	ro := read_opts_of(o, sp, runner, xml_transcoded = v.transcoded)
	if o.budget.memory > 0 { ro.scratch = balloc }
	same_fmt := !o.has_to || (o.to_render == .None && o.to_spec == sp && o.to_framing == fr)
	out_e := e
	if !same_fmt && o.to_render == .None {
		out_e, _ = engine.entry_of_spec(o.to_spec)
	}
	file_dropped: tape.Facts
	edited: []u8
	edited_alloc := alloc
	defer if !skip_release { delete(edited, edited_alloc) }
	in_doc_count := 1
	out_doc_count := 1

	need_single_doc := false
	is_sq := sh.lang == .Sq
	use_tabular_edit := !is_patch && !is_sq && (e.tabular || (e.family == .Sheet && !o.sheet_in.all_sheets))
	if !is_sq && (o.raw_input || use_tabular_edit || o.slurp) {
		ed: []u8
		hlt: bool
		ec: int
		if o.raw_input {
			ed, hlt, ec = edit_raw_file(o, sh, worker, src, disp, stderr_w, any_out, last_falsy, alloc, ci_rep, file_idx = file_idx)
		} else if use_tabular_edit {
			skip_tab, dw_hlt, dw_ec := edit_should_skip_doc(dw, o, 0, src, sp, ro, disp, stderr_w, alloc, ci_rep = ci_rep, file_idx = file_idx, bguard = bguard)
			if dw_hlt || dw_ec != EXIT_OK { return dw_ec, false, dw_hlt, false }
			if skip_tab {
				any_out^ = true
				cl_ed, cl_err := slice.clone(src, balloc)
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
		edited, edited_alloc = ed, balloc
	} else if !e.tabular && (fr == .Lines || fr == .Seq) {
		spans, sp_ok := edit_collect_record_spans(src, sp, fr, ro, disp, stderr_w, ci_rep, alloc, no_snippet = no_snip)
		if !sp_ok { return EXIT_RUNTIME, false, false, false }
		defer delete(spans)
		if !check_patch_doc_bounds(patch_doc_count, len(spans), ci_rep, stderr_w, disp, alloc) {
			return EXIT_RUNTIME, false, false, false
		}
		outs := make([dynamic]Edit_Part, alloc)
		defer {
			for pt in outs { delete(pt.bytes, alloc) }
			delete(outs)
		}
		in_doc_count = len(spans)

		use_inputs := .Inputs in sh.serial_flags
		Rec_Cursor :: struct {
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
		rc := Rec_Cursor{spans = spans[:], idx = 0, cur_doc = 0, file_idx = file_idx, sp = sp, ro = ro, disp = disp, src = src, stderr = stderr_w, ci_rep = ci_rep, no_snip = no_snip, alloc = alloc}
		saved_hooks := worker.hooks
		if use_inputs {
			worker.hooks.data = &rc
			worker.hooks.input = proc(d: rawptr, hp: ^query.Heap) -> (query.Value, bool, query.Status) {
				c := (^Rec_Cursor)(d)
				if c.idx >= len(c.spans) { return query.NULL, false, .Ok }
				c.cur_doc = c.idx
				s := c.spans[c.idx]
				r := c.src[s.lo:s.end]
				c.idx += 1
				rcopy, cl_err := slice.clone(r, c.alloc)
				if cl_err != nil { hp.tainted = true; return query.NULL, true, .Error }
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

		for rc.idx < len(spans) {
			span_idx := rc.idx
			rc.cur_doc = span_idx
			s := spans[span_idx]
			rc.idx += 1
			ec, hlt := edit_record_slice(o, sh, worker, dw, src[s.lo:s.end], span_idx, s.lo, is_patch, same_fmt, sp, ro, disp, osink, stderr_w, alloc, src, ci_rep, file_idx, bguard, &outs, any_out, last_falsy, &file_dropped, &unshared)
			if hlt { return ec, false, true, false }
			if ec != EXIT_OK { return ec, false, false, false }
		}
		out_doc_count = len(outs)
		joined: []u8
		jok: bool
		if same_fmt {
			joined, jok = edit_join_records(src, spans[:], outs[:], fr, e, balloc)
		} else {
			joined, jok = edit_join_multidoc_non_json(src, spans[:], outs[:], out_e, o.budget.memory > 0, balloc, same_fmt = false, compress_zstd = o.compress == .Zstd, bstury_framing = engine.bstury_framing_of(fr))
		}
		if !jok {
			edit_report_oom(ci_rep, stderr_w, disp, o, bguard, true)
			return EXIT_RUNTIME, false, false, false
		}
		edited, edited_alloc = joined, balloc
	} else if e.family == .Bstury {
		info, perr := stury.peek_bstury(src)
		if perr.kind != .None || info.doc_count <= 1 {
			need_single_doc = true
		} else {
			if !check_patch_doc_bounds(patch_doc_count, int(info.doc_count), ci_rep, stderr_w, disp, alloc) {
				return EXIT_RUNTIME, false, false, false
			}
			in_doc_count = int(info.doc_count)
			outs := make([dynamic]Edit_Part, 0, int(info.doc_count), alloc)
			defer {
				for pt in outs { delete(pt.bytes, alloc) }
				delete(outs)
			}
			for doc_i in 0 ..< int(info.doc_count) {
				skip_doc, dw_hlt, dw_ec := edit_should_skip_doc(dw, o, doc_i, src, sp, ro, disp, stderr_w, alloc, ci_rep = ci_rep, file_idx = file_idx, bguard = bguard, bstury_doc_idx = doc_i)
				if dw_hlt { return dw_ec, false, true, false }
				if dw_ec != EXIT_OK { return dw_ec, false, false, false }
				if skip_doc {
					bdoc, bok := edit_build_doc(o, src, sp, ro, disp, stderr_w, ci_rep, bguard, balloc, bstury_doc_idx = doc_i)
					if !bok { return EXIT_RUNTIME, false, false, false }
					if same_fmt {
						blob, _, werr := engine.bstury_write(&bdoc, allocator = alloc)
						tape.destroy_document(&bdoc)
						if werr != nil {
							edit_report_oom(ci_rep, stderr_w, disp, o, bguard, true)
							return EXIT_RUNTIME, false, false, false
						}
						any_out^ = true
						if _, aerr := append(&outs, Edit_Part{span_idx = doc_i, bytes = blob, passthrough = true}); aerr != nil {
							delete(blob, alloc)
							edit_report_oom(ci_rep, stderr_w, disp, o, bguard, true)
							return EXIT_RUNTIME, false, false, false
						}
					} else {
						uh: query.Heap
						query.heap_init(&uh, balloc, memory_limit = o.budget.memory, depth = int(o.budget.depth))
						uval, ust := query.document_value(&uh, bdoc, owned = true)
						if ust != .Ok {
							tape.destroy_document(&bdoc)
							query.heap_destroy(&uh)
							edit_report_oom(ci_rep, stderr_w, disp, o, bguard, true)
							return EXIT_RUNTIME, false, false, false
						}
						ser, sok := edit_serialize_to_format(o, &uh, uval, o.to_spec, disp, stderr_w, balloc, alloc, alloc, ci_rep, bguard)
						query.release(&uh, uval)
						query.heap_destroy(&uh)
						if !sok { return EXIT_RUNTIME, false, false, false }
						any_out^ = true
						if _, aerr := append(&outs, Edit_Part{span_idx = doc_i, bytes = ser, passthrough = true}); aerr != nil {
							delete(ser, alloc)
							edit_report_oom(ci_rep, stderr_w, disp, o, bguard, true)
							return EXIT_RUNTIME, false, false, false
						}
					}
					continue
				}
				parts, lf, hlt, ec := edit_run_doc(o, sh, worker, src, sp, ro, true, disp, stderr_w, alloc, ci_rep = ci_rep, doc_index = doc_i, unshared_out = &unshared, file_idx = file_idx, same_fmt = same_fmt, dropped_out = &file_dropped, bstury_doc_idx = doc_i)
				defer delete(parts)
				if hlt { return ec, false, true, false }
				if ec != EXIT_OK { return EXIT_RUNTIME, false, false, false }
				for pb, pbi in parts {
					any_out^, last_falsy^ = true, lf
					if _, aerr := append(&outs, Edit_Part{span_idx = doc_i, bytes = pb}); aerr != nil {
						for rem_pb in parts[pbi:] { delete(rem_pb, alloc) }
						edit_report_oom(ci_rep, stderr_w, disp, o, bguard, true)
						return EXIT_RUNTIME, false, false, false
					}
				}
			}
			out_doc_count = len(outs)
			joined, jok := edit_join_multidoc_non_json(src, nil, outs[:], out_e, o.budget.memory > 0, balloc, same_fmt = same_fmt, compress_zstd = o.compress == .Zstd, bstury_framing = info.origin_framing, bstury_origin_fmt_id = info.origin_format_id)
			if !jok {
				edit_report_oom(ci_rep, stderr_w, disp, o, bguard, true)
				return EXIT_RUNTIME, false, false, false
			}
			edited, edited_alloc = joined, balloc
		}
	} else if edit_can_multi_doc(e, fr) {
		// Support multi-doc YAML (`---`), concatenated JSON/JSONC/JSON5, and multi-item CBOR/Msgpack in `edit`.
		recs, recs_ok := edit_collect_record_spans(src, sp, .Concatenated, ro, disp, stderr_w, ci_rep, alloc, no_snippet = no_snip)
		if !recs_ok { return EXIT_RUNTIME, false, false, false }
		defer delete(recs)
		if !check_patch_doc_bounds(patch_doc_count, max(len(recs), 1), ci_rep, stderr_w, disp, alloc) {
			return EXIT_RUNTIME, false, false, false
		}
		if len(recs) == 0 && !(e.family == .Json && fr == .Single && is_empty_after_bom(src)) {
			// Valid zero-doc stream (comment-only YAML, empty CBOR, etc.): emit empty output, or keep unchanged under -i.
			in_doc_count, out_doc_count = 0, 0
			if o.in_place && same_fmt {
				cl_ed, cl_err := slice.clone(src, alloc)
				if cl_err != nil {
					edit_report_oom(ci_rep, stderr_w, disp, o, bguard, true)
					return EXIT_RUNTIME, false, false, false
				}
				edited = cl_ed
			}
		} else if len(recs) <= 1 {
			need_single_doc = true
		} else {
			in_doc_count = len(recs)
			outs := make([dynamic]Edit_Part, 0, len(recs), alloc)
			defer {
				for pt in outs { delete(pt.bytes, alloc) }
				delete(outs)
			}
			for spn, sp_idx in recs {
				ec, hlt := edit_record_slice(o, sh, worker, dw, src[spn.lo:spn.end], sp_idx, spn.lo, true, same_fmt, sp, ro, disp, osink, stderr_w, alloc, src, ci_rep, file_idx, bguard, &outs, any_out, last_falsy, &file_dropped, &unshared)
				if hlt { return ec, false, true, false }
				if ec != EXIT_OK { return ec, false, false, false }
			}
			out_doc_count = len(outs)
			joined: []u8
			jok: bool
			if same_fmt && e.family == .Json {
				joined, jok = edit_join_records(src, recs[:], outs[:], .Concatenated, e, balloc)
			} else {
				joined, jok = edit_join_multidoc_non_json(src, recs[:], outs[:], out_e, o.budget.memory > 0, balloc, same_fmt = same_fmt, compress_zstd = o.compress == .Zstd, bstury_framing = engine.bstury_framing_of(fr))
			}
			if !jok {
				edit_report_oom(ci_rep, stderr_w, disp, o, bguard, true)
				return EXIT_RUNTIME, false, false, false
			}
			edited, edited_alloc = joined, balloc
		}
	} else {
		need_single_doc = true
	}
	if need_single_doc {
		if !check_patch_doc_bounds(patch_doc_count, 1, ci_rep, stderr_w, disp, alloc) {
			return EXIT_RUNTIME, false, false, false
		}
		skip_single, dw_hlt, dw_ec := edit_should_skip_doc(dw, o, 0, src, sp, ro, disp, stderr_w, alloc, ci_rep = ci_rep, file_idx = file_idx, bguard = bguard)
		if dw_hlt || dw_ec != EXIT_OK { return dw_ec, false, dw_hlt, false }
		if skip_single {
			any_out^ = true
			if same_fmt {
				cl_ed, cl_err := slice.clone(src, alloc)
				if cl_err != nil {
					edit_report_oom(ci_rep, stderr_w, disp, o, bguard, true)
					return EXIT_RUNTIME, false, false, false
				}
				edited = cl_ed
			} else {
				uok: bool
				edited, uok = edit_format_unpatched_doc(o, src, sp, ro, disp, osink, stderr_w, ci_rep, balloc, alloc, dropped_out = &file_dropped, bguard = bguard)
				if !uok { return EXIT_RUNTIME, false, false, false }
			}
		} else {
			parts, lf, hlt, ec := edit_run_doc(o, sh, worker, src, sp, ro, true, disp, stderr_w, alloc, ci_rep = ci_rep, unshared_out = &unshared, file_idx = file_idx, same_fmt = same_fmt, dropped_out = &file_dropped)
			defer delete(parts)
			if hlt { return ec, false, true, false }
			if ec != EXIT_OK || len(parts) == 0 {
				return ec if ec != EXIT_OK else EXIT_RUNTIME, false, false, false
			}
			any_out^, last_falsy^ = true, lf
			edited = parts[0]
		}
	}

	if ci_rep == nil && file_dropped != {} {
		write_dropped_facts_note(stderr_w, disp, file_dropped)
	}
	maybe_write_inferred_facts_note(o, ci_rep, stderr_w, disp, sp)
	edit_emit_unshare_notes(unshared[:], disp, stderr_w, ci_rep, alloc)

	if o.diff_preview {
		out_sp := sp if same_fmt else o.to_spec
		out_fr := fr if same_fmt else o.to_framing
		diff_as_array := !is_patch && !e.tabular && fr != .Lines && fr != .Seq && (in_doc_count != out_doc_count || in_doc_count > 1 || out_doc_count > 1)
		if !edit_emit_diff_preview(o, src, edited, disp, sp, fr, out_sp, out_fr, ro, runner, unshared[:], multi_files, o.raw_input || o.to_render != .None, e.binary, same_fmt, diff_as_array, in_doc_count, out_doc_count, osink, stderr_w, alloc) {
			if osink.failed { return EXIT_USAGE, false, false, true }
			edit_report_oom(ci_rep, stderr_w, disp, o, bguard, true)
			return EXIT_RUNTIME, false, false, false
		}
	}
	out_code := commit_file_output(o, p, disp, src, edited, "would change", osink, stderr_w, alloc, changed, ci_rep, "edit.changed", "File would change under edit", out_e.binary, iv = &v, ip = {batch = ip_batch})
	return out_code, false, false, out_code == EXIT_USAGE && osink.failed
}

@(private)
edit_join_multidoc_non_json :: proc(
	src: []u8,
	recs: []Edit_Span,
	outs: []Edit_Part,
	e: engine.Format_Entry,
	budgeted: bool,
	alloc: runtime.Allocator,
	same_fmt := true,
	compress_zstd := false,
	bstury_framing: stury.Bstury_Framing = .Lines,
	bstury_origin_fmt_id: tape.Format_Id = 0,
) -> ([]u8, bool) {
	if e.family == .Bstury {
		docs, derr := make([dynamic]tape.Document, 0, len(outs), alloc)
		if derr != nil { return nil, false }
		defer {
			for &d in docs { tape.destroy_document(&d) }
			delete(docs)
		}
		for pt in outs {
			d, berr := engine.bstury_build_at(pt.bytes, 0, {}, alloc)
			if berr != nil { return nil, false }
			if _, aerr := append(&docs, d); aerr != nil {
				tape.destroy_document(&d)
				return nil, false
			}
		}
		blob, werr := engine.bstury_write_documents(docs[:], {
			compression      = .Zstd if compress_zstd else .None,
			origin_framing   = bstury_framing,
			origin_format_id = bstury_origin_fmt_id,
			preserve_styles  = true,
			preserve_archive = true,
		}, alloc)
		if werr != nil { return nil, false }
		return blob, true
	}
	out, oerr := make([dynamic]u8, 0, 0 if budgeted else len(src), alloc)
	if oerr != nil { return nil, false }
	keep := false
	defer if !keep { delete(out) }
	for pt, idx in outs {
		if idx == 0 && same_fmt && len(recs) > 0 && recs[0].lo > 0 {
			if _, aerr := append(&out, ..src[:recs[0].lo]); aerr != nil { return nil, false }
		}
		if e.family == .Yaml && idx > 0 {
			if append_yaml_doc_sep(&out, pt.bytes) != nil { return nil, false }
		}
		if _, aerr := append(&out, ..pt.bytes); aerr != nil { return nil, false }
		need_nl := (!e.binary && (pt.span_idx + 1 < len(recs) || !same_fmt) && len(pt.bytes) > 0 && pt.bytes[len(pt.bytes) - 1] != '\n') if pt.passthrough else (!e.binary && (len(pt.bytes) == 0 || pt.bytes[len(pt.bytes) - 1] != '\n'))
		if need_nl {
			if _, aerr := append(&out, '\n'); aerr != nil { return nil, false }
		}
	}
	if same_fmt && len(outs) > 0 && len(recs) > 0 && recs[len(recs) - 1].end < u64(len(src)) {
		if _, aerr := append(&out, ..src[recs[len(recs) - 1].end:]); aerr != nil { return nil, false }
	}
	keep = true
	return out[:], true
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
		if dr, derr := engine.diff_documents(&da.doc, &db.doc, {facts = include_facts, max_depth = int(o.budget.depth), seed = tape.random_seed()}, alloc); derr == nil {
			defer engine.destroy_diff_result(&dr)
			if !print_diff_changes(osink, &da.doc, &db.doc, dr.changes, false, disp if multi_files else "", alloc, color = o.color_mode == .Always) {
				return false
			}
		}
	}
	return true
}

// Epilogue for `run_edit`: CI report flush, stdout flush, multi-file summary, and exit status.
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
		if ecode := ci_report_finish_emit(ci_rep, o.report, osink, stderr_w, alloc); ecode != EXIT_OK { return ecode }
	}
	if !out_stream_flush(osink) { return report_out_stream_error(osink, stderr_w) }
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
