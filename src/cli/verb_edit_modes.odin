package cli

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:io"
import "stury:engine"
import "stury:lang/jq"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:stury"

@(private = "file")
edit_slurp_expect :: proc(
	vals: []query.Value,
	want: query.Type,
	kind_err_fmt, err_prefix: string,
	disp: string,
	stderr_w: io.Writer,
	ci_rep: ^CI_Report,
	alloc: runtime.Allocator,
) -> (v: query.Value, ok: bool) {
	if len(vals) != 1 {
		msg := fmt.aprintf("filter must emit 1 output, got %d", len(vals), allocator = alloc)
		edit_fail_msg(ci_rep, stderr_w, disp, "stury: edit", msg)
		delete(msg, alloc)
		return query.ABSENT, false
	}
	vt := query.type_of(vals[0])
	if vt != want {
		msg := fmt.aprintf(kind_err_fmt, edit_val_type_name(vt), allocator = alloc)
		edit_fail_msg(ci_rep, stderr_w, disp, err_prefix, msg)
		delete(msg, alloc)
		return query.ABSENT, false
	}
	return vals[0], true
}

@(private)
edit_raw_file :: proc(
	o: ^Options,
	sh: ^Shared_Query_State,
	worker: ^Query_Worker,
	src: []u8,
	disp: string,
	stderr_w: io.Writer,
	any_out, last_falsy: ^bool,
	alloc: runtime.Allocator,
	ci_rep: ^CI_Report = nil,
	file_idx := 0,
) -> (edited: []u8, halted: bool, code: int) {
	balloc := edit_budget_alloc(sh, alloc)
	bguard := edit_bguard(sh, o)
	ev: Edit_Eval_Ctx
	if !edit_eval_ctx_init(&ev, o, sh, worker, disp, alloc, doc_idx = 0, file_idx = file_idx) {
		edit_report_oom(ci_rep, stderr_w, disp, o, bguard, true)
		return nil, false, EXIT_RUNTIME
	}
	defer edit_eval_ctx_destroy(&ev)

	out, oerr := make([dynamic]u8, 0, 0 if o.budget.memory > 0 else len(src), balloc)
	if oerr != nil {
		edit_report_oom(ci_rep, stderr_w, disp, o, bguard, true)
		return nil, false, EXIT_RUNTIME
	}
	keep := false
	defer if !keep { delete(out) }

	vals := make([dynamic]query.Value, alloc)
	defer {
		for v in vals { query.release(&ev.h, v) }
		delete(vals)
	}

	if o.slurp {
		sv, sst := query.text_value(&ev.h, string(src))
		if sst != .Ok {
			edit_report_oom(ci_rep, stderr_w, disp, o, bguard, true)
			return nil, false, EXIT_RUNTIME
		}
		defer query.release(&ev.h, sv)
		query.retain(sv)
		hlt, ec := edit_run_jq_on_value(o, sh, &ev.h, ev.globs, &worker.hooks, sv, disp, stderr_w, &vals, alloc, ci_rep)
		if hlt || ec != EXIT_OK { return nil, hlt, ec }
		v, vok := edit_slurp_expect(vals[:], .String, "-R edit expects string output, got %s", "stury: edit", disp, stderr_w, ci_rep, alloc)
		if !vok { return nil, false, EXIT_RUNTIME }
		any_out^, last_falsy^ = true, false
		if _, aerr := append(&out, query.text_of(v)); aerr != nil {
			edit_report_oom(ci_rep, stderr_w, disp, o, bguard, true)
			return nil, false, EXIT_RUNTIME
		}
		keep = true
		return out[:], false, EXIT_OK
	}

	pos, line_idx := 0, 0
	for pos < len(src) {
		cw_extra(worker).hook_ctx.doc_index = i64(line_idx)
		line_idx += 1
		nl := bytes.index_byte(src[pos:], '\n')
		line_end := (pos + nl) if nl >= 0 else len(src)
		had_nl := nl >= 0
		line_str := string(src[pos:line_end])
		pos = (line_end + 1) if had_nl else len(src)

		sv, sst := query.text_value(&ev.h, line_str)
		if sst != .Ok {
			edit_report_oom(ci_rep, stderr_w, disp, o, bguard, true)
			return nil, false, EXIT_RUNTIME
		}
		for v in vals { query.release(&ev.h, v) }
		clear(&vals)
		query.retain(sv)
		hlt, ec := edit_run_jq_on_value(o, sh, &ev.h, ev.globs, &worker.hooks, sv, disp, stderr_w, &vals, alloc, ci_rep)
		query.release(&ev.h, sv)
		if hlt || ec != EXIT_OK { return nil, hlt, ec }
		for v, vi in vals {
			vt := query.type_of(v)
			if vt != .String {
				msg := fmt.aprintf("-R edit expects string output, got %s", edit_val_type_name(vt), allocator = alloc)
				edit_fail_msg(ci_rep, stderr_w, disp, "stury: edit", msg)
				delete(msg, alloc)
				return nil, false, EXIT_RUNTIME
			}
			any_out^, last_falsy^ = true, false
			aerr: runtime.Allocator_Error
			_, aerr = append(&out, query.text_of(v))
			if aerr == nil && (had_nl || vi + 1 < len(vals)) {
				_, aerr = append(&out, '\n')
			}
			if aerr != nil {
				edit_report_oom(ci_rep, stderr_w, disp, o, bguard, true)
				return nil, false, EXIT_RUNTIME
			}
		}
	}
	keep = true
	return out[:], false, EXIT_OK
}

@(private = "file")
edit_collect_array_elems :: proc(
	h: ^query.Heap,
	arr: query.Value,
	dst: ^[dynamic]query.Value,
	o: ^Options,
	disp: string,
	stderr_w: io.Writer,
	ci_rep: ^CI_Report,
	bguard: ^Locked_Allocator,
) -> bool {
	c, cs := query.cursor_open(h, arr)
	if cs != .Ok {
		edit_report_oom(ci_rep, stderr_w, disp, o, bguard, true)
		return false
	}
	defer query.cursor_close(&c)
	for {
		ck, elem, more, ns := query.cursor_next(h, &c)
		if ns != .Ok {
			edit_report_oom(ci_rep, stderr_w, disp, o, bguard, true)
			return false
		}
		if !more { break }
		query.release(h, ck)
		if _, aerr := append(dst, elem); aerr != nil {
			query.release(h, elem)
			edit_report_oom(ci_rep, stderr_w, disp, o, bguard, true)
			return false
		}
	}
	return true
}

@(private)
edit_tabular_file :: proc(
	o: ^Options,
	sh: ^Shared_Query_State,
	worker: ^Query_Worker,
	src: []u8,
	sp: engine.Spec,
	ro: tape.Options,
	disp: string,
	stderr_w: io.Writer,
	any_out, last_falsy: ^bool,
	alloc: runtime.Allocator,
	ci_rep: ^CI_Report = nil,
	file_idx := 0,
) -> (edited: []u8, halted: bool, code: int) {
	balloc := edit_budget_alloc(sh, alloc)
	bguard := edit_bguard(sh, o)
	doc, dok := edit_build_doc(o, src, sp, ro, disp, stderr_w, ci_rep, bguard, balloc)
	if !dok { return nil, false, EXIT_RUNTIME }
	ev: Edit_Eval_Ctx
	if !edit_eval_ctx_init(&ev, o, sh, worker, disp, alloc, doc_idx = 0, file_idx = file_idx) {
		tape.destroy_document(&doc)
		edit_report_oom(ci_rep, stderr_w, disp, o, bguard, true)
		return nil, false, EXIT_RUNTIME
	}
	defer edit_eval_ctx_destroy(&ev)
	h := &ev.h
	globs := ev.globs
	inp, ov, doc_inp, ov_ok := edit_overlay_from_doc(h, doc)
	if !ov_ok {
		edit_report_oom(ci_rep, stderr_w, disp, o, bguard, true)
		return nil, false, EXIT_RUNTIME
	}
	defer query.release(h, inp)
	// Evaluate over the immutable base `.Node` view sharing `ov.base` so row reorders
	// (e.g. `sort_by(.b)`) never alias live overlay handles during `reconcile_overlay`,
	// while unchanged rows/cells keep provenance (`&d.doc == ov.base`) and fact writes still work.
	defer query.release(h, doc_inp)

	result_val := query.ABSENT
	defer if result_val.kind != .Absent { query.release(h, result_val) }

	vals := make([dynamic]query.Value, alloc)
	defer {
		for v in vals { query.release(h, v) }
		delete(vals)
	}

	if o.slurp {
		_ = query.retain(doc_inp)
		hlt, ec := edit_run_jq_on_value(o, sh, h, globs, &worker.hooks, doc_inp, disp, stderr_w, &vals, alloc, ci_rep)
		if hlt || ec != EXIT_OK { return nil, hlt, ec }
		v, vok := edit_slurp_expect(vals[:], .Array, "under -s each output is an array of records, not %s", "stury: error", disp, stderr_w, ci_rep, alloc)
		if !vok { return nil, false, EXIT_RUNTIME }
		any_out^, last_falsy^ = true, false
		result_val = query.retain(v)
	} else {
		in_rows := make([dynamic]query.Value, alloc)
		defer {
			for r in in_rows { query.release(h, r) }
			delete(in_rows)
		}
		if query.type_of(doc_inp) == .Array {
			if !edit_collect_array_elems(h, doc_inp, &in_rows, o, disp, stderr_w, ci_rep, bguard) {
				return nil, false, EXIT_RUNTIME
			}
		}

		out_rows, ast := query.make_array(h, len(in_rows))
		if ast != .Ok {
			edit_report_oom(ci_rep, stderr_w, disp, o, bguard, true)
			return nil, false, EXIT_RUNTIME
		}
		result_val = out_rows

		Row_Cursor :: struct {
			rows:     []query.Value,
			idx:      int,
			cur_doc:  int,
			file_idx: int,
			disp:     string,
			orig:     ^jq.Hooks,
		}
		rc := Row_Cursor{rows = in_rows[:], idx = 0, cur_doc = 0, file_idx = file_idx, disp = disp, orig = &worker.hooks}
		row_hooks := worker.hooks
		row_hooks.data = &rc
		row_hooks.input = proc(d: rawptr, hp: ^query.Heap) -> (query.Value, bool, query.Status) {
			c := (^Row_Cursor)(d)
			if c.idx >= len(c.rows) { return query.NULL, false, .Ok }
			c.cur_doc = c.idx
			v := query.retain(c.rows[c.idx])
			c.idx += 1
			return v, true, .Ok
		}
		row_hooks.input_filename = proc(d: rawptr, hp: ^query.Heap) -> (query.Value, query.Status) {
			return query.text_value(hp, (^Row_Cursor)(d).disp)
		}
		row_hooks.input_line_number = proc(d: rawptr) -> i64 {
			return i64((^Row_Cursor)(d).idx + 1)
		}
		row_hooks.doc_index = proc(d: rawptr) -> i64 {
			return i64((^Row_Cursor)(d).cur_doc)
		}
		row_hooks.file_index = proc(d: rawptr) -> i64 {
			return i64((^Row_Cursor)(d).file_idx)
		}
		if worker.hooks.debug != nil {
			row_hooks.debug = proc(d: rawptr, v: query.Value, hp: ^query.Heap) { orig := (^Row_Cursor)(d).orig; orig.debug(orig.data, v, hp) }
		}
		if worker.hooks.stderr != nil {
			row_hooks.stderr = proc(d: rawptr, v: query.Value, hp: ^query.Heap) { orig := (^Row_Cursor)(d).orig; orig.stderr(orig.data, v, hp) }
		}
		if worker.hooks.zone != nil {
			row_hooks.zone = proc(d: rawptr, secs: i64) -> (jq.Zone, bool) { orig := (^Row_Cursor)(d).orig; return orig.zone(orig.data, secs) }
		}
		if worker.hooks.place != nil {
			row_hooks.place = proc(d: rawptr, v: query.Value, hp: ^query.Heap) -> (string, tape.Place, bool) { orig := (^Row_Cursor)(d).orig; return orig.place(orig.data, v, hp) }
		}
		for rc.idx < len(in_rows) {
			rc.cur_doc = rc.idx
			rv := query.retain(in_rows[rc.idx])
			rc.idx += 1
			clear(&vals)
			hlt, ec := edit_run_jq_on_value(o, sh, h, globs, &row_hooks, rv, disp, stderr_w, &vals, alloc, ci_rep)
			if hlt || ec != EXIT_OK { return nil, hlt, ec }
			for v, vi in vals {
				vt := query.type_of(v)
				any_out^, last_falsy^ = true, (vt == .Null || vt == .False)
				if query.append_owned(h, &result_val, v) != .Ok {
					for rem in vals[vi + 1:] { query.release(h, rem) }
					clear(&vals)
					edit_report_oom(ci_rep, stderr_w, disp, o, bguard, true)
					return nil, false, EXIT_RUNTIME
				}
			}
			clear(&vals)
		}
	}

	eopts := edit_options_for_spec(o, sp)
	out_bytes, rok := edit_reconcile_bytes(o, h, ov, result_val, sp, eopts, disp, stderr_w, ci_rep, bguard, balloc, balloc, alloc)
	if !rok { return nil, false, EXIT_RUNTIME }
	return out_bytes, false, EXIT_OK
}

@(private = "file")
Slurp_Src :: struct {
	inp:  query.Value,
	base: ^tape.Document,
	span: Edit_Span,
	used: bool,
}

@(private = "file")
slurp_value_origin :: proc(h: ^query.Heap, v: query.Value, srcs: []Slurp_Src, depth := 0) -> (idx: int, is_exact_root: bool) {
	if d, at, ok := query.value_origin_doc(v); ok && d != nil {
		for s, i in srcs {
			if s.base == d { return i, v.kind == .Node && at == tape.ROOT }
		}
		return -1, false
	}
	if depth >= 4 { return -1, false }
	if v.kind == .Object || v.kind == .Array {
		if c, cs := query.cursor_open(h, v); cs == .Ok {
			defer query.cursor_close(&c)
			for {
				ck, cv, more, ns := query.cursor_next(h, &c)
				if ns != .Ok || !more { break }
				k_idx, _ := slurp_value_origin(h, ck, srcs, depth + 1)
				v_idx, _ := slurp_value_origin(h, cv, srcs, depth + 1)
				query.release(h, ck)
				query.release(h, cv)
				if v_idx >= 0 { return v_idx, false }
				if k_idx >= 0 { return k_idx, false }
			}
		}
	}
	return -1, false
}

@(private)
edit_slurp_records :: proc(
	o: ^Options,
	sh: ^Shared_Query_State,
	worker: ^Query_Worker,
	src: []u8,
	sp: engine.Spec,
	fr: engine.Framing,
	ro: tape.Options,
	disp: string,
	stderr_w: io.Writer,
	any_out, last_falsy: ^bool,
	alloc: runtime.Allocator,
	ci_rep: ^CI_Report = nil,
	unshared_out: ^[dynamic]engine.Edit_Unshare_Event = nil,
	in_docs_out: ^int = nil,
	out_docs_out: ^int = nil,
	file_idx := 0,
) -> (edited: []u8, halted: bool, code: int) {
	balloc := edit_budget_alloc(sh, alloc)
	bguard := edit_bguard(sh, o)
	ev: Edit_Eval_Ctx
	if !edit_eval_ctx_init(&ev, o, sh, worker, disp, alloc, doc_idx = 0, file_idx = file_idx) {
		edit_report_oom(ci_rep, stderr_w, disp, o, bguard, true)
		return nil, false, EXIT_RUNTIME
	}
	defer edit_eval_ctx_destroy(&ev)
	h := &ev.h

	arr, ast := query.make_array(h, 8)
	if ast != .Ok {
		edit_report_oom(ci_rep, stderr_w, disp, o, bguard, true)
		return nil, false, EXIT_RUNTIME
	}
	defer query.release(h, arr)

	no_snip := len(o.redact_paths) > 0
	e, _ := engine.entry_of_spec(sp)
	eff_fr := promote_single_framing(e, fr)

	spans: [dynamic]Edit_Span
	defer delete(spans)
	if eff_fr == .Lines || eff_fr == .Seq || eff_fr == .Concatenated {
		sp_ok: bool
		spans, sp_ok = edit_collect_record_spans(src, sp, eff_fr, ro, disp, stderr_w, ci_rep, alloc, no_snippet = no_snip)
		if !sp_ok { return nil, false, EXIT_RUNTIME }
	} else {
		spans_err: runtime.Allocator_Error
		spans, spans_err = make([dynamic]Edit_Span, 1, alloc)
		if spans_err != nil {
			edit_report_oom(ci_rep, stderr_w, disp, o, bguard, true)
			return nil, false, EXIT_RUNTIME
		}
		spans[0] = {0, u64(len(src))}
	}

	srcs, sr_err := make([dynamic]Slurp_Src, 0, len(spans), alloc)
	if sr_err != nil {
		edit_report_oom(ci_rep, stderr_w, disp, o, bguard, true)
		return nil, false, EXIT_RUNTIME
	}
	defer {
		for s in srcs { query.release(h, s.inp) }
		delete(srcs)
	}
	for spn in spans {
		rec := src[spn.lo:spn.end]
		doc, dok := edit_build_doc(o, rec, sp, ro, disp, stderr_w, ci_rep, bguard, balloc, src, spn.lo)
		if !dok { return nil, false, EXIT_RUNTIME }
		inp, ov, doc_inp, ov_ok := edit_overlay_from_doc(h, doc)
		if !ov_ok {
			edit_report_oom(ci_rep, stderr_w, disp, o, bguard, true)
			return nil, false, EXIT_RUNTIME
		}
		if _, aerr := append(&srcs, Slurp_Src{inp = inp, base = ov.base, span = spn}); aerr != nil {
			query.release(h, doc_inp)
			query.release(h, inp)
			edit_report_oom(ci_rep, stderr_w, disp, o, bguard, true)
			return nil, false, EXIT_RUNTIME
		}
		// `query.append_owned` takes ownership of `doc_inp` and releases it on error.
		if query.append_owned(h, &arr, doc_inp) != .Ok {
			edit_report_oom(ci_rep, stderr_w, disp, o, bguard, true)
			return nil, false, EXIT_RUNTIME
		}
	}

	vals := make([dynamic]query.Value, alloc)
	defer {
		for v in vals { query.release(h, v) }
		delete(vals)
	}
	query.retain(arr)
	hlt, ec := edit_run_jq_on_value(o, sh, h, ev.globs, &worker.hooks, arr, disp, stderr_w, &vals, alloc, ci_rep)
	if hlt || ec != EXIT_OK { return nil, hlt, ec }
	v, vok := edit_slurp_expect(vals[:], .Array, "under -s each output is an array of records, not %s", "stury: error", disp, stderr_w, ci_rep, alloc)
	if !vok { return nil, false, EXIT_RUNTIME }
	any_out^, last_falsy^ = true, false

	out_elems := make([dynamic]query.Value, 0, len(srcs), alloc)
	defer {
		for el in out_elems { query.release(h, el) }
		delete(out_elems)
	}
	if !edit_collect_array_elems(h, v, &out_elems, o, disp, stderr_w, ci_rep, bguard) {
		return nil, false, EXIT_RUNTIME
	}

	if e.family == .Sheet && len(out_elems) != 1 {
		msg := fmt.aprintf("spreadsheet edit under -s must emit exactly 1 workbook document, got %d", len(out_elems), allocator = alloc)
		edit_fail_msg(ci_rep, stderr_w, disp, "stury: edit", msg)
		delete(msg, alloc)
		return nil, false, EXIT_RUNTIME
	}

	parts := make([dynamic]Edit_Part, 0, len(out_elems), alloc)
	defer {
		for pt in parts {
			if pt.owned { delete(pt.bytes, balloc) }
		}
		delete(parts)
	}

	eopts := edit_options_for_spec(o, sp)
	wopts := make_write_opts(o, sp, 0 if (o.compact || (!o.indent_set && (fr == .Lines || fr == .Seq))) else o.indent)
	wopts.framing = .None

	for elem in out_elems {
		src_i, is_exact_root := slurp_value_origin(h, elem, srcs[:])
		if src_i >= 0 && is_exact_root {
			spn := srcs[src_i].span
			if _, aerr := append(&parts, Edit_Part{span_idx = src_i, bytes = src[spn.lo:spn.end]}); aerr != nil {
				edit_report_oom(ci_rep, stderr_w, disp, o, bguard, true)
				return nil, false, EXIT_RUNTIME
			}
			continue
		}
		if src_i >= 0 {
			use_ov, _, ov_ok := query.overlay_handle(srcs[src_i].inp)
			tmp_inp := query.ABSENT
			defer if tmp_inp.kind != .Absent { query.release(h, tmp_inp) }
			if !ov_ok || srcs[src_i].used {
				spn := srcs[src_i].span
				doc2, dok2 := edit_build_doc(o, src[spn.lo:spn.end], sp, ro, disp, stderr_w, ci_rep, bguard, balloc, src, spn.lo)
				if !dok2 { return nil, false, EXIT_RUNTIME }
				ov2_inp, ov2, ost2 := query.overlay_from_doc(h, doc2, doc_owned = true)
				if ost2 != .Ok {
					tape.destroy_document(&doc2)
					edit_report_oom(ci_rep, stderr_w, disp, o, bguard, true)
					return nil, false, EXIT_RUNTIME
				}
				tmp_inp = ov2_inp
				use_ov = ov2
			} else {
				srcs[src_i].used = true
			}
			out_bytes, rok := edit_reconcile_bytes(o, h, use_ov, elem, sp, eopts, disp, stderr_w, ci_rep, bguard, balloc, balloc, alloc, unshared_out)
			if !rok { return nil, false, EXIT_RUNTIME }
			if _, aerr := append(&parts, Edit_Part{span_idx = src_i, bytes = out_bytes, owned = true}); aerr != nil {
				delete(out_bytes, balloc)
				edit_report_oom(ci_rep, stderr_w, disp, o, bguard, true)
				return nil, false, EXIT_RUNTIME
			}
			continue
		}

		part_bytes, part_ok := edit_write_extra_value(o, h, elem, sp, wopts, !e.binary && e.family != .Yaml, disp, stderr_w, ci_rep, bguard, balloc, balloc)
		if !part_ok { return nil, false, EXIT_RUNTIME }
		if _, aerr := append(&parts, Edit_Part{span_idx = -1, bytes = part_bytes, owned = true}); aerr != nil {
			delete(part_bytes, balloc)
			edit_report_oom(ci_rep, stderr_w, disp, o, bguard, true)
			return nil, false, EXIT_RUNTIME
		}
	}

	joined, jok := edit_join_records(src, spans[:], parts[:], eff_fr, e, balloc)
	if !jok {
		edit_report_oom(ci_rep, stderr_w, disp, o, bguard, true)
		return nil, false, EXIT_RUNTIME
	}
	if in_docs_out != nil { in_docs_out^ = len(srcs) }
	if out_docs_out != nil { out_docs_out^ = len(parts) }
	return joined, false, EXIT_OK
}

// Parses a patch file into one or more patch documents. A single RFC 6902
// patch document applies to every input document; several concatenated patch
// documents (as emitted by `diff --emit-patch` for multi-document inputs) apply
// positionally, one per input document. Merge patches stay a single document.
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
	cdocs, cok := collect_record_docs(src, sp, .Concatenated, ro, alloc, no_snippet = no_snip, min_docs = 2)
	if !cok { return {}, serr, false }
	return cdocs, nil, true
}

@(private)
run_edit_compiled_sq :: proc(
	o: ^Options,
	sq_prog: ^stury.Sq_Program,
	stdin_override: Maybe([]u8),
	ext_osink: ^Out_Stream,
	stdout_w, stderr_w: io.Writer,
	runner: ^tape.Runner,
	alloc: runtime.Allocator,
	rctx: ^Run_Ctx = nil,
) -> int {
	return run_edit_inner(o, stdin_override, ext_osink, stdout_w, stderr_w, runner, alloc, rctx, pre_sq_prog = sq_prog)
}

@(private)
run_edit :: proc(o: ^Options, stdin_override: Maybe([]u8), stdout_w, stderr_w: io.Writer, runner: ^tape.Runner, alloc: runtime.Allocator, rctx: ^Run_Ctx = nil) -> int {
	return run_edit_inner(o, stdin_override, nil, stdout_w, stderr_w, runner, alloc, rctx)
}

@(private = "file")
run_edit_inner :: proc(
	o: ^Options,
	stdin_override: Maybe([]u8),
	ext_osink: ^Out_Stream,
	stdout_w, stderr_w: io.Writer,
	runner: ^tape.Runner,
	alloc: runtime.Allocator,
	rctx: ^Run_Ctx = nil,
	pre_sq_prog: ^stury.Sq_Program = nil,
) -> int {
	fast_exit := rctx_fast_exit(rctx)
	paths := input_paths_or_stdin(o)
	has_patch := o.patch_file != "" || o.merge_patch_file != ""

	sq_prog := pre_sq_prog
	sq_prog_owned := false
	if o.sq && sq_prog == nil {
		if has_patch {
			fmt.wprintln(stderr_w, "stury: --sq cannot be combined with --patch/--merge-patch")
			return EXIT_USAGE
		}
		sq_ok: bool
		sq_code: int
		sq_prog, sq_ok, sq_code = compile_sq_cmd(o, o.filter, stderr_w, alloc, default_src = "update {}", stdin_override = stdin_override)
		if !sq_ok { return sq_code }
		sq_prog_owned = true
		if !stury.sq_program_is_update(sq_prog) {
			stury.sq_destroy(sq_prog)
			fmt.wprintln(stderr_w, "stury: edit --sq requires an update { ... } program")
			return EXIT_USAGE
		}
	}
	defer if sq_prog_owned && !fast_exit { stury.sq_destroy(sq_prog) }

	if sq_prog != nil && o.in_place && (len(o.files) == 0 || paths_contain_stdin(paths)) {
		fmt.wprintln(stderr_w, "stury: error: --in-place requires regular file paths (cannot rewrite stdin)")
		return EXIT_USAGE
	}
	if !preflight_in_place(o, has_patch, stderr_w, alloc) { return EXIT_USAGE }

	patch_view: Input_View
	has_patch_view := false
	defer if has_patch_view && !fast_exit { input_view_release(&patch_view) }
	patch_docs: [dynamic]tape.Document
	defer if !fast_exit {
		for &d in patch_docs { tape.destroy_document(&d) }
		delete(patch_docs)
	}
	patch_var: [1]stury.Session_Var

	prog: ^jq.Program
	plan: jq.Plan
	has_jq_plan := false
	if sq_prog == nil {
		if has_patch {
			patch_path := o.patch_file if o.patch_file != "" else o.merge_patch_file
			is_merge := o.merge_patch_file != ""
			if patch_path == "-" && paths_contain_stdin(paths) {
				fmt.wprintln(stderr_w, "stury: edit cannot read stdin (-) for both patch and input")
				return EXIT_USAGE
			}
			patch_sp := engine.spec_of_id(.Json)
			if dsp, _, pok := detect_path_format(patch_path); pok { patch_sp = dsp }
			pe, _ := engine.entry_of_spec(patch_sp)
			patch_o := o^
			pv, pv_ok := read_input_view(patch_path, stdin_override if patch_path == "-" else nil, stderr_w, alloc, max_memory = patch_o.budget.memory, is_binary = entry_skips_magic_decomp(pe), opts = &patch_o, spec_hint = patch_sp)
			if !pv_ok { return EXIT_RUNTIME if pv.data_err else EXIT_USAGE }
			patch_view, has_patch_view = pv, true

			no_snip := len(o.redact_paths) > 0
			patch_disp := "<stdin>" if patch_path == "-" else patch_path
			pberr: tape.Error
			pok: bool
			patch_docs, pberr, pok = collect_patch_docs(patch_view.data, patch_sp, read_opts_of(&patch_o, patch_sp, nil, xml_transcoded = patch_view.transcoded), is_merge, no_snip, alloc)
			if !pok {
				_ = print_tape_error(stderr_w, patch_disp, pberr, patch_view.data, patch_sp, no_snippet = no_snip)
				return EXIT_RUNTIME
			}

			expr := "merge_patch($__stury_patch)" if is_merge else ("patch($__stury_patch)" if len(patch_docs) == 1 else "patch($__stury_patch[$DOCINDEX])")
			perrs: []jq.Compile_Error
			prog, perrs = jq.compile(expr, {variables = {"__stury_patch"}}, alloc)
			if len(perrs) > 0 || prog == nil {
				if prog != nil { jq.destroy_program(prog) }
				fmt.wprintln(stderr_w, "stury: error: out of memory")
				return EXIT_RUNTIME
			}
			if len(patch_docs) == 1 {
				patch_var[0] = {name = "__stury_patch", kind = .Document, doc = patch_docs[0], has_doc = true}
			} else {
				patch_var[0] = {name = "__stury_patch", kind = .Doc_List, doc_list = patch_docs[:], has_doc = true}
			}
		} else {
			if o.filter == nil && !o.from_file {
				fmt.wprintln(stderr_w, "stury: edit requires a jq filter")
				return EXIT_USAGE
			}
			cok: bool
			ccode: int
			prog, cok, ccode = compile_jq_cmd(o, stderr_w, alloc, stdin_override)
			if !cok { return ccode }
		}
		plan = jq.analyze(prog, {slurp = o.slurp, raw_input = o.raw_input}, alloc)
		has_jq_plan = true
	}
	defer if !fast_exit {
		if has_jq_plan { jq.destroy_plan(&plan) }
		if prog != nil { jq.destroy_program(prog) }
	}

	local_osink: Out_Stream
	osink_ptr := ext_osink
	if osink_ptr == nil {
		out_stream_init_stdout(&local_osink, stdout_w, o, rctx)
		osink_ptr = &local_osink
	}
	dw, dw_ok, dw_code := edit_doc_where_init(o, osink_ptr, stderr_w, alloc)
	if !dw_ok { return dw_code }
	defer edit_doc_where_destroy(&dw, fast_exit)

	cfg := Render_Config{compact = o.compact, indent = o.indent, tab = o.tab, sort_keys = o.sort_keys, ascii = o.ascii, colors = DEFAULT_COLORS}
	sh: ^Shared_Query_State
	serr: string
	if sq_prog != nil {
		sh, serr = shared_query_init_sq(o, &cfg, sq_prog, osink_ptr, stderr_w, alloc)
	} else {
		sh, serr = shared_query_init_jq(o, &cfg, prog, &plan, osink_ptr, stderr_w, alloc)
	}
	if serr != "" {
		fmt.wprintf(stderr_w, "stury: error: %s\n", serr)
		delete(serr, alloc)
		return EXIT_USAGE
	}
	defer if !fast_exit { shared_query_destroy(sh) }
	if has_patch {
		sh.session.vars = patch_var[:]
	}
	if sq_prog != nil && (len(o.with_sources) > 0 || plan_has_uri_aux(&sq_prog.plan)) {
		if acode := load_shared_aux(sh, o, &sq_prog.plan, stderr_w, alloc, stdin_override = stdin_override, main_reads_stdin = paths_contain_stdin(paths), base_runner = runner); acode != EXIT_OK {
			return acode
		}
		for av in sh.aux_views {
			out_stream_note_input(osink_ptr, u64(len(av.data)))
		}
	}

	worker, wok := stury.session_new_worker(&sh.session, alloc)
	if !wok {
		fmt.wprintln(stderr_w, "stury: error: out of memory")
		return EXIT_RUNTIME
	}
	defer if !fast_exit { stury.session_free_worker(worker) }

	if o.explain_config || (sq_prog != nil && o.explain && o.config_affected && o.project_config != nil && o.project_config.loaded) {
		explain_print_config_header(stderr_w, o.project_config)
	}

	vci: Verb_CI_Ctx
	ci_ptr, vci_ok := verb_ci_ctx_init(&vci, o, o.check && is_ci_report(o.report), "stury edit --check", stderr_w, alloc)
	if !vci_ok { return EXIT_USAGE }
	defer verb_ci_ctx_destroy(&vci, fast_exit)

	has_open_err, any_out, last_falsy := false, false, false
	worst := EXIT_OK
	changed_count := 0
	ip_batch: In_Place_Batch
	ip_ptr: ^In_Place_Batch = nil
	if o.in_place {
		in_place_batch_init(&ip_batch, alloc)
		ip_ptr = &ip_batch
	}
	defer if o.in_place { in_place_batch_destroy(&ip_batch) }

	for raw_p, pidx in paths {
		if ci_ptr != nil && ci_ptr.oom { break }
		p, fpc := file_policy_ctx_resolve(o, raw_p, alloc, o.explain_config, stderr_w, for_fmt = false)
		defer file_policy_ctx_destroy(&fpc)
		file_changed := false
		code, oerr, hlt, io_fatal := edit_one_file(&fpc.opts, sh, worker, p, len(paths) > 1, stdin_override, osink_ptr, stderr_w, runner, &any_out, &last_falsy, alloc, fast_exit && pidx == len(paths) - 1, &file_changed, ci_ptr, file_idx = pidx, ip_batch = ip_ptr, dw = &dw, patch_doc_count = len(patch_docs))
		if hlt { return code }
		if io_fatal { return report_out_stream_error(osink_ptr, stderr_w) }
		if file_changed { changed_count += 1 }
		if oerr { has_open_err = true; continue }
		if ci_ptr != nil {
			_ = ci_report_add_target(ci_ptr, p, "<stdin>")
			if ci_ptr.oom { break }
		}
		worst = max(worst, code)
	}
	if o.in_place {
		in_place_batch_finish(&ip_batch, !has_open_err && worst == EXIT_OK, &worst, &changed_count, stderr_w, alloc)
	}
	return edit_finish_verb(o, vci.use_ci, &vci.ci, len(paths), changed_count, has_open_err, any_out, last_falsy, worst, osink_ptr, stderr_w, alloc)
}
