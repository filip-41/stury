package cli

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:io"
import "stury:engine"
import "stury:lang/jq"
import "stury:lib/core/tape"
import "stury:lib/query"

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
	ev: Edit_Eval_Ctx
	if !edit_eval_ctx_init(&ev, o, sh, worker, disp, alloc, doc_idx = 0, file_idx = file_idx) { return nil, false, EXIT_RUNTIME }
	defer edit_eval_ctx_destroy(&ev)

	out := make([dynamic]u8, 0, len(src), alloc)
	keep := false
	defer if !keep { delete(out) }

	if o.slurp {
		sv, sst := query.text_value(&ev.h, string(src))
		if sst != .Ok { return nil, false, EXIT_RUNTIME }
		defer query.release(&ev.h, sv)
		vals := make([dynamic]query.Value, alloc)
		defer {
			for v in vals { query.release(&ev.h, v) }
			delete(vals)
		}
		query.retain(sv)
		hlt, ec := edit_run_jq_on_value(o, sh, &ev.h, ev.globs, &worker.hooks, sv, disp, stderr_w, &vals, alloc, ci_rep)
		if hlt || ec != EXIT_OK { return nil, hlt, ec }
		if len(vals) != 1 {
			msg := fmt.aprintf("filter must emit 1 output, got %d", len(vals), allocator = alloc)
			edit_fail_msg(ci_rep, stderr_w, disp, "stury: edit", msg)
			delete(msg, alloc)
			return nil, false, EXIT_RUNTIME
		}
		v := vals[0]
		if query.type_of(v) != .String {
			msg := fmt.aprintf("-R edit expects string output, got %s", edit_val_type_name(query.type_of(v)), allocator = alloc)
			edit_fail_msg(ci_rep, stderr_w, disp, "stury: edit", msg)
			delete(msg, alloc)
			return nil, false, EXIT_RUNTIME
		}
		any_out^, last_falsy^ = true, false
		append(&out, query.text_of(v))
		keep = true
		return out[:], false, EXIT_OK
	}

	pos := 0
	line_idx := 0
	for pos < len(src) {
		cw_extra(worker).hook_ctx.doc_index = i64(line_idx)
		line_idx += 1
		nl := bytes.index_byte(src[pos:], '\n')
		line_end := (pos + nl) if nl >= 0 else len(src)
		had_nl := nl >= 0
		had_crlf := had_nl && line_end > pos && src[line_end - 1] == '\r'
		text_end := (line_end - 1) if had_crlf else line_end
		line_str := string(src[pos:text_end])
		pos = (line_end + 1) if had_nl else len(src)

		sv, sst := query.text_value(&ev.h, line_str)
		if sst != .Ok { return nil, false, EXIT_RUNTIME }
		vals := make([dynamic]query.Value, alloc)
		query.retain(sv)
		hlt, ec := edit_run_jq_on_value(o, sh, &ev.h, ev.globs, &worker.hooks, sv, disp, stderr_w, &vals, alloc, ci_rep)
		query.release(&ev.h, sv)
		if hlt || ec != EXIT_OK {
			for v in vals { query.release(&ev.h, v) }
			delete(vals)
			return nil, hlt, ec
		}
		for v, vi in vals {
			vt := query.type_of(v)
			if vt != .String {
				for rem in vals { query.release(&ev.h, rem) }
				delete(vals)
				msg := fmt.aprintf("-R edit expects string output, got %s", edit_val_type_name(vt), allocator = alloc)
				edit_fail_msg(ci_rep, stderr_w, disp, "stury: edit", msg)
				delete(msg, alloc)
				return nil, false, EXIT_RUNTIME
			}
			any_out^, last_falsy^ = true, false
			append(&out, query.text_of(v))
			if had_crlf {
				append(&out, "\r\n")
			} else if had_nl || vi + 1 < len(vals) {
				append(&out, '\n')
			}
		}
		for v in vals { query.release(&ev.h, v) }
		delete(vals)
	}
	keep = true
	return out[:], false, EXIT_OK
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
	no_snip := len(o.redact_paths) > 0
	doc, berr := engine.build(src, sp, ro, alloc)
	if berr != nil {
		_ = report_tape_error(ci_rep, stderr_w, disp, berr, src, sp, no_snippet = no_snip)
		return nil, false, EXIT_RUNTIME
	}
	ev: Edit_Eval_Ctx
	if !edit_eval_ctx_init(&ev, o, sh, worker, disp, alloc, doc_idx = 0, file_idx = file_idx) {
		tape.destroy_document(&doc)
		return nil, false, EXIT_RUNTIME
	}
	defer edit_eval_ctx_destroy(&ev)
	h := &ev.h
	globs := ev.globs
	inp, ov, ost := query.overlay_from_doc(h, doc, doc_owned = true)
	if ost != .Ok {
		tape.destroy_document(&doc)
		return nil, false, EXIT_RUNTIME
	}
	defer query.release(h, inp)
	// Evaluate over the immutable base `.Node` view sharing `ov.base` so row reorders
	// (e.g. `sort_by(.b)`) never alias live overlay handles during `reconcile_overlay`,
	// while unchanged rows/cells keep provenance (`&d.doc == ov.base`) and fact writes still work.
	doc_inp, _ := query.overlay_base_root(inp)
	defer query.release(h, doc_inp)

	result_val := query.ABSENT
	defer if result_val.kind != .Absent { query.release(h, result_val) }

	if o.slurp {
		vals := make([dynamic]query.Value, alloc)
		defer {
			for v in vals { query.release(h, v) }
			delete(vals)
		}
		_ = query.retain(doc_inp)
		hlt, ec := edit_run_jq_on_value(o, sh, h, globs, &worker.hooks, doc_inp, disp, stderr_w, &vals, alloc, ci_rep)
		if hlt || ec != EXIT_OK { return nil, hlt, ec }
		if len(vals) != 1 {
			msg := fmt.aprintf("filter must emit 1 output, got %d", len(vals), allocator = alloc)
			edit_fail_msg(ci_rep, stderr_w, disp, "stury: edit", msg)
			delete(msg, alloc)
			return nil, false, EXIT_RUNTIME
		}
		v := vals[0]
		vt := query.type_of(v)
		if vt != .Array {
			msg := fmt.aprintf("under -s each output is an array of records, not %s", edit_val_type_name(vt), allocator = alloc)
			edit_fail_msg(ci_rep, stderr_w, disp, "stury: error", msg)
			delete(msg, alloc)
			return nil, false, EXIT_RUNTIME
		}
		any_out^, last_falsy^ = true, false
		result_val = query.retain(v)
	} else {
		in_rows := make([dynamic]query.Value, alloc)
		defer {
			for r in in_rows { query.release(h, r) }
			delete(in_rows)
		}
		if query.type_of(doc_inp) == .Array {
			if c, cs := query.cursor_open(h, doc_inp); cs == .Ok {
				for {
					ck, rv, more, ns := query.cursor_next(h, &c)
					if ns != .Ok || !more { break }
					query.release(h, ck)
					append(&in_rows, rv)
				}
				query.cursor_close(&c)
			}
		}

		out_rows, ast := query.make_array(h, len(in_rows))
		if ast != .Ok {
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			return nil, false, EXIT_RUNTIME
		}
		result_val = out_rows

		Row_Cursor :: struct {
			rows:     []query.Value,
			idx:      int,
			cur_doc:  int,
			file_idx: int,
			disp:     string,
		}
		rc := Row_Cursor{rows = in_rows[:], idx = 0, cur_doc = 0, file_idx = file_idx, disp = disp}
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
			c := (^Row_Cursor)(d)
			return query.text_value(hp, c.disp)
		}
		row_hooks.input_line_number = proc(d: rawptr) -> i64 {
			c := (^Row_Cursor)(d)
			return i64(c.idx + 1)
		}
		row_hooks.doc_index = proc(d: rawptr) -> i64 {
			return i64((^Row_Cursor)(d).cur_doc)
		}
		row_hooks.file_index = proc(d: rawptr) -> i64 {
			return i64((^Row_Cursor)(d).file_idx)
		}
		for rc.idx < len(in_rows) {
			rc.cur_doc = rc.idx
			rv := query.retain(in_rows[rc.idx])
			rc.idx += 1
			vals := make([dynamic]query.Value, alloc)
			hlt, ec := edit_run_jq_on_value(o, sh, h, globs, &row_hooks, rv, disp, stderr_w, &vals, alloc, ci_rep)
			if hlt || ec != EXIT_OK {
				for v in vals { query.release(h, v) }
				delete(vals)
				return nil, hlt, ec
			}
			for v, vi in vals {
				vt := query.type_of(v)
				any_out^, last_falsy^ = true, (vt == .Null || vt == .False)
				if query.append_owned(h, &result_val, v) != .Ok {
					for rem in vals[vi + 1:] { query.release(h, rem) }
					delete(vals)
					fmt.wprintln(stderr_w, "stury: error: out of memory")
					return nil, false, EXIT_RUNTIME
				}
			}
			delete(vals)
		}
	}

	eopts := engine.Edit_Options{budget = o.budget, reflow = o.reflow, edit_anchors = o.edit_anchors, overwrite_formulas = o.overwrite_formulas, indent = 0 if o.compact else u8(max(o.indent, 0)), tab = o.tab && !o.compact}
	cres, cerr := engine.reconcile_edit(h, ov, result_val, sp, eopts, alloc)
	if cerr != nil {
		engine.destroy_commit_result(&cres)
		msg := edit_error_text(cerr, alloc)
		edit_fail_msg(ci_rep, stderr_w, disp, "stury: edit refused", msg)
		delete(msg, alloc)
		return nil, false, EXIT_RUNTIME
	}
	out_bytes := cres.bytes
	cres.bytes = nil
	engine.destroy_commit_result(&cres)
	return out_bytes, false, EXIT_OK
}

@(private)
// Reports whether YAML bytes already start with a directive (`%...`) or document-start marker (`---`),
// skipping an optional UTF-8 BOM, whitespace, and leading `# ...` comment lines.
yaml_has_doc_start :: proc(b: []u8) -> bool {
	i := 0
	if len(b) >= 3 && b[0] == 0xef && b[1] == 0xbb && b[2] == 0xbf { i = 3 }
	for i < len(b) {
		for i < len(b) && (b[i] == ' ' || b[i] == '\t' || b[i] == '\r' || b[i] == '\n') { i += 1 }
		if i < len(b) && b[i] == '#' {
			for i < len(b) && b[i] != '\n' { i += 1 }
			continue
		}
		break
	}
	if i >= len(b) { return false }
	if b[i] == '%' { return true }
	if i + 3 <= len(b) && b[i] == '-' && b[i + 1] == '-' && b[i + 2] == '-' {
		return i + 3 == len(b) || b[i + 3] == ' ' || b[i + 3] == '\t' || b[i + 3] == '\r' || b[i + 3] == '\n'
	}
	return false
}

@(private)
// Reports whether YAML bytes end with an explicit document-end marker (`...`), ignoring trailing whitespace/comments.
yaml_ends_with_doc_end :: proc(b: []u8) -> bool {
	end := len(b)
	for end > 0 {
		ls := bytes.last_index_byte(b[:end], '\n') + 1
		line := b[ls:end]
		if len(line) > 0 && line[len(line) - 1] == '\r' { line = line[:len(line) - 1] }
		if len(line) == 0 {
			if ls == 0 { break }
			end = ls - 1
			continue
		}
		i := 0
		for i < len(line) && (line[i] == ' ' || line[i] == '\t') { i += 1 }
		if i == len(line) || line[i] == '#' {
			if ls == 0 { break }
			end = ls - 1
			continue
		}
		if len(line) >= 3 && line[0] == '.' && line[1] == '.' && line[2] == '.' {
			return len(line) == 3 || line[3] == ' ' || line[3] == '\t'
		}
		return false
	}
	return false
}

@(private = "file")
Slurp_Src :: struct {
	inp:  query.Value,
	base: ^tape.Document,
	span: Edit_Span,
	used: bool,
}

@(private = "file")
Slurp_Part :: struct {
	span_idx: int,
	bytes:    []u8,
	owned:    bool,
}

@(private = "file")
slurp_value_origin :: proc(h: ^query.Heap, v: query.Value, srcs: []Slurp_Src, depth := 0) -> (idx: int, is_exact_root: bool) {
	if v.kind == .Node && v.p != nil {
		doc_ptr := &((^query.Doc_Block)(v.p)).doc
		for s, i in srcs {
			if s.base == doc_ptr {
				return i, tape.Node_Index(v.n) == tape.ROOT
			}
		}
		return -1, false
	}
	if v.kind == .Overlay {
		if eov, ok := query.value_overlay(v); ok && eov != nil && eov.base != nil {
			for s, i in srcs {
				if s.base == eov.base {
					return i, false
				}
			}
		}
		return -1, false
	}
	if depth >= 4 {
		return -1, false
	}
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
	ev: Edit_Eval_Ctx
	if !edit_eval_ctx_init(&ev, o, sh, worker, disp, alloc, doc_idx = 0, file_idx = file_idx) { return nil, false, EXIT_RUNTIME }
	defer edit_eval_ctx_destroy(&ev)
	h := &ev.h

	arr, ast := query.make_array(h, 8)
	if ast != .Ok { return nil, false, EXIT_RUNTIME }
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
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			return nil, false, EXIT_RUNTIME
		}
		spans[0] = {0, u64(len(src))}
	}

	srcs := make([dynamic]Slurp_Src, 0, len(spans), alloc)
	defer {
		for s in srcs { query.release(h, s.inp) }
		delete(srcs)
	}
	for spn in spans {
		rec := src[spn.lo:spn.end]
		doc, berr := engine.build(rec, sp, ro, alloc)
		if berr != nil {
			_ = report_tape_error(ci_rep, stderr_w, disp, berr, rec, sp, false, src, spn.lo, no_snippet = no_snip)
			return nil, false, EXIT_RUNTIME
		}
		inp, ov, ost := query.overlay_from_doc(h, doc, doc_owned = true)
		if ost != .Ok {
			tape.destroy_document(&doc)
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			return nil, false, EXIT_RUNTIME
		}
		doc_inp, dok := query.overlay_base_root(inp)
		if !dok {
			query.release(h, inp)
			return nil, false, EXIT_RUNTIME
		}
		append(&srcs, Slurp_Src{inp = inp, base = ov.base, span = spn})
		if query.append_owned(h, &arr, doc_inp) != .Ok {
			query.release(h, doc_inp)
			fmt.wprintln(stderr_w, "stury: error: out of memory")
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
	if len(vals) != 1 {
		msg := fmt.aprintf("filter must emit 1 output, got %d", len(vals), allocator = alloc)
		edit_fail_msg(ci_rep, stderr_w, disp, "stury: edit", msg)
		delete(msg, alloc)
		return nil, false, EXIT_RUNTIME
	}
	v := vals[0]
	vt := query.type_of(v)
	if vt != .Array {
		msg := fmt.aprintf("under -s each output is an array of records, not %s", edit_val_type_name(vt), allocator = alloc)
		edit_fail_msg(ci_rep, stderr_w, disp, "stury: error", msg)
		delete(msg, alloc)
		return nil, false, EXIT_RUNTIME
	}
	any_out^, last_falsy^ = true, false

	out_elems := make([dynamic]query.Value, 0, len(srcs), alloc)
	defer {
		for el in out_elems { query.release(h, el) }
		delete(out_elems)
	}
	if c, cs := query.cursor_open(h, v); cs == .Ok {
		defer query.cursor_close(&c)
		for {
			ck, elem, more, ns := query.cursor_next(h, &c)
			if ns != .Ok || !more { break }
			query.release(h, ck)
			append(&out_elems, elem)
		}
	}

	if e.family == .Sheet && len(out_elems) != 1 {
		msg := fmt.aprintf("spreadsheet edit under -s must emit exactly 1 workbook document, got %d", len(out_elems), allocator = alloc)
		edit_fail_msg(ci_rep, stderr_w, disp, "stury: edit", msg)
		delete(msg, alloc)
		return nil, false, EXIT_RUNTIME
	}

	parts := make([dynamic]Slurp_Part, 0, len(out_elems), alloc)
	defer {
		for pt in parts {
			if pt.owned { delete(pt.bytes, alloc) }
		}
		delete(parts)
	}

	eopts := engine.Edit_Options{budget = o.budget, reflow = o.reflow, edit_anchors = o.edit_anchors, overwrite_formulas = o.overwrite_formulas, indent = 0 if o.compact else u8(max(o.indent, 0)), tab = o.tab && !o.compact}
	yopts := tape.Yaml_Options{dialect = o.yaml_schema} if o.yaml_schema_set else {}
	wopts := make_write_opts(o, sp, 0 if (o.compact || (!o.indent_set && (fr == .Lines || fr == .Seq))) else o.indent)
	wopts.framing = .None

	for elem in out_elems {
		src_i, is_exact_root := slurp_value_origin(h, elem, srcs[:])
		if src_i >= 0 && is_exact_root {
			spn := srcs[src_i].span
			append(&parts, Slurp_Part{span_idx = src_i, bytes = src[spn.lo:spn.end], owned = false})
			continue
		}
		if src_i >= 0 {
			use_ov, ov_ok := query.value_overlay(srcs[src_i].inp)
			tmp_inp := query.ABSENT
			defer if tmp_inp.kind != .Absent { query.release(h, tmp_inp) }
			if !ov_ok || srcs[src_i].used {
				spn := srcs[src_i].span
				doc2, berr2 := engine.build(src[spn.lo:spn.end], sp, ro, alloc)
				if berr2 != nil {
					_ = report_tape_error(ci_rep, stderr_w, disp, berr2, src[spn.lo:spn.end], sp, false, src, spn.lo, no_snippet = no_snip)
					return nil, false, EXIT_RUNTIME
				}
				ov2_inp, ov2, ost2 := query.overlay_from_doc(h, doc2, doc_owned = true)
				if ost2 != .Ok {
					tape.destroy_document(&doc2)
					fmt.wprintln(stderr_w, "stury: error: out of memory")
					return nil, false, EXIT_RUNTIME
				}
				tmp_inp = ov2_inp
				use_ov = ov2
			} else {
				srcs[src_i].used = true
			}
			cres, cerr := engine.reconcile_edit(h, use_ov, elem, sp, eopts, alloc, yopts)
			if cerr != nil {
				engine.destroy_commit_result(&cres)
				msg := edit_error_text(cerr, alloc)
				edit_fail_msg(ci_rep, stderr_w, disp, "stury: edit refused", msg)
				delete(msg, alloc)
				return nil, false, EXIT_RUNTIME
			}
			edit_append_unshared(unshared_out, cres.unshared, alloc)
			out_bytes := cres.bytes
			cres.bytes = nil
			engine.destroy_commit_result(&cres)
			append(&parts, Slurp_Part{span_idx = src_i, bytes = out_bytes, owned = true})
			continue
		}

		buf := make([dynamic]u8, 0, 128, alloc)
		ok, emsg := write_value_as_format(h, elem, sp, wopts, &buf, {}, int(o.budget.depth), alloc)
		if !ok {
			delete(buf)
			edit_fail_msg(ci_rep, stderr_w, disp, "stury: edit", emsg)
			delete(emsg, alloc)
			return nil, false, EXIT_RUNTIME
		}
		if !e.binary && e.family != .Yaml {
			for len(buf) > 0 && (buf[len(buf) - 1] == '\n' || buf[len(buf) - 1] == '\r') {
				pop(&buf)
			}
		}
		append(&parts, Slurp_Part{span_idx = -1, bytes = buf[:], owned = true})
	}

	out := make([dynamic]u8, 0, len(src), alloc)
	keep := false
	defer if !keep { delete(out) }

	if len(parts) > 0 {
		sep_nl := "\n"
		if len(spans) > 0 {
			tail0 := src[spans[0].end:]
			if len(tail0) >= 2 && tail0[0] == '\r' && tail0[1] == '\n' { sep_nl = "\r\n" }
		}
		prev_span := -1
		for pt, pi in parts {
			if pi == 0 {
				if pt.span_idx == 0 {
					append(&out, ..src[0:spans[0].lo])
				} else if len(spans) > 0 {
					if fr == .Seq {
						if pt.span_idx > 0 {
							lead := src[spans[pt.span_idx - 1].end:spans[pt.span_idx].lo]
							if rs := bytes.index_byte(lead, 0x1e); rs >= 0 {
								append(&out, ..lead[rs:])
							} else {
								append(&out, 0x1e)
							}
						} else {
							append(&out, 0x1e)
						}
					} else {
						append(&out, ..src[0:spans[0].lo])
					}
				} else if fr == .Seq {
					append(&out, 0x1e)
				}
			} else if pt.span_idx >= 0 && prev_span >= 0 && pt.span_idx == prev_span + 1 {
				gap := src[spans[prev_span].end:spans[pt.span_idx].lo]
				if len(gap) > 0 {
					append(&out, ..gap)
				} else if e.family == .Yaml {
					if len(out) > 0 && out[len(out) - 1] != '\n' { append(&out, '\n') }
					if !yaml_has_doc_start(pt.bytes) { append(&out, "---\n") }
				} else if eff_fr == .Concatenated && e.family == .Json && json_needs_sep(out[:], pt.bytes) {
					append(&out, ' ')
				}
			} else if pt.span_idx > 0 && prev_span >= 0 && pt.span_idx > prev_span && e.family != .Yaml {
				gap := src[spans[pt.span_idx - 1].end:spans[pt.span_idx].lo]
				if len(gap) > 0 {
					append(&out, ..gap)
				} else if eff_fr == .Concatenated && e.family == .Json && json_needs_sep(out[:], pt.bytes) {
					append(&out, ' ')
				}
			} else {
				if fr == .Seq {
					if len(out) > 0 && out[len(out) - 1] != '\n' { append(&out, '\n') }
					append(&out, 0x1e)
				} else if e.family == .Yaml {
					if len(out) > 0 && out[len(out) - 1] != '\n' { append(&out, '\n') }
					if !yaml_has_doc_start(pt.bytes) { append(&out, "---\n") }
				} else if !e.binary {
					if len(out) > 0 && out[len(out) - 1] != '\n' { append(&out, sep_nl) }
				}
			}
			append(&out, ..pt.bytes)
			prev_span = pt.span_idx
		}
		if len(spans) > 0 {
			tail := src[spans[len(spans) - 1].end:]
			if len(tail) > 0 {
				if !(parts[len(parts) - 1].span_idx < 0 && len(out) > 0 && out[len(out) - 1] == '\n' && len(tail) == 1 && tail[0] == '\n') {
					append(&out, ..tail)
				}
			}
		} else if !e.binary && (len(out) == 0 || out[len(out) - 1] != '\n') {
			append(&out, '\n')
		}
	}

	if in_docs_out != nil { in_docs_out^ = len(srcs) }
	if out_docs_out != nil { out_docs_out^ = len(parts) }
	keep = true
	return out[:], false, EXIT_OK
}

run_edit :: proc(o: ^Options, stdin_override: Maybe([]u8), stdout_w, stderr_w: io.Writer, runner: ^tape.Runner, alloc: runtime.Allocator, rctx: ^Run_Ctx = nil) -> int {
	has_patch := o.patch_file != "" || o.merge_patch_file != ""
	if !preflight_in_place(o, has_patch, stderr_w, alloc) { return EXIT_USAGE }
	fast_exit := rctx_fast_exit(rctx)
	if has_patch {
		osink: Out_Stream
		out_stream_init(&osink, stdout_w, o.unbuffered, false, rctx_wrote_ptr(rctx))
		return run_edit_patch(o, stdin_override, &osink, stderr_w, runner, alloc, fast_exit)
	}
	if o.filter == nil && !o.from_file {
		fmt.wprintln(stderr_w, "stury: edit requires a jq filter")
		return EXIT_USAGE
	}
	prog, cok, ccode := compile_jq_cmd(o, stderr_w, alloc, stdin_override)
	if !cok { return ccode }
	defer if !fast_exit { jq.destroy_program(prog) }

	plan := jq.analyze(prog, {slurp = o.slurp, raw_input = o.raw_input}, alloc)
	defer if !fast_exit { jq.destroy_plan(&plan) }

	osink: Out_Stream
	out_stream_init(&osink, stdout_w, o.unbuffered, false, rctx_wrote_ptr(rctx))
	cfg := Render_Config{compact = o.compact, indent = o.indent, tab = o.tab, sort_keys = o.sort_keys, ascii = o.ascii, colors = DEFAULT_COLORS}
	sh, serr := shared_query_init_jq(o, &cfg, prog, &plan, &osink, stderr_w, alloc)
	if serr != "" {
		fmt.wprintf(stderr_w, "stury: error: %s\n", serr)
		delete(serr, alloc)
		return EXIT_USAGE
	}
	defer if !fast_exit { shared_query_destroy(sh) }

	worker, wok := new_query_worker(sh, alloc, true)
	if !wok {
		fmt.wprintln(stderr_w, "stury: error: out of memory")
		return EXIT_RUNTIME
	}
	defer if !fast_exit { free_query_worker(worker) }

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

	fb := [1]string{"-"}
	paths := o.files[:] if (len(o.files) > 0 || o.walked) else fb[:]
	has_open_err, any_out, last_falsy := false, false, false
	worst := EXIT_OK
	changed_count := 0
	has_rules := o.project_config != nil && o.project_config.loaded && len(o.project_config.rules) > 0

	for p, pidx in paths {
		if ci_ptr != nil && ci_ptr.oom { break }
		fp: File_Policy
		file_o := o^
		if has_rules {
			fp = resolve_file_policy(o, p, alloc)
			file_o = options_with_policy(o, &fp)
		}
		defer file_policy_destroy(&fp)
		file_changed := false
		code, oerr, hlt, io_fatal := edit_one_file(&file_o, sh, worker, p, len(paths) > 1, stdin_override, &osink, stderr_w, runner, &any_out, &last_falsy, alloc, fast_exit && pidx == len(paths) - 1, &file_changed, ci_ptr, file_idx = pidx)
		if hlt { return code }
		if io_fatal { return report_stdout_error(stderr_w, osink.io_err) }
		if file_changed { changed_count += 1 }
		if oerr { has_open_err = true; continue }
		if ci_ptr != nil {
			_ = ci_report_add_target(ci_ptr, p, "<stdin>")
			if ci_ptr.oom { break }
		}
		worst = max(worst, code)
	}
	if use_ci && !has_open_err {
		if ecode, eok := ci_report_finish_emit(&ci_rep, o.report, &osink, stderr_w, alloc); !eok { return ecode }
	}
	if !out_stream_flush(&osink) { return report_stdout_error(stderr_w, osink.io_err) }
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
