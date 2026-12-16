package cli

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:io"
import base_sort "stury:lib/base/sort"
import "core:strings"
import "core:sync"
import "stury:engine"
import "stury:lang/jq"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:stury"

// CLI value rendering, stderr formatting, and worker callbacks bridging `stury.Query_Session`.

// Buffered `io.Writer` adapter writing directly into any `engine.Emitter` in 32 KiB stack chunks.
@(private = "file")
Emit_Writer :: struct {
	emit:      engine.Emitter,
	buf:       [STREAM_CHUNK_FLUSH]u8,
	cursor:    int,
	last_byte: u8,
	wrote_any: bool,
	stopped:   bool,
}

@(private = "file")
emit_writer_flush :: proc(ew: ^Emit_Writer) -> bool {
	if ew.stopped { return false }
	if ew.cursor > 0 {
		n := ew.cursor
		ew.cursor = 0
		if !engine.emit_bytes(ew.emit, ew.buf[:n]) {
			ew.stopped = true
			return false
		}
	}
	return true
}

@(private = "file")
emit_writer_io :: proc(ew: ^Emit_Writer) -> io.Writer {
	stream_proc :: proc(data: rawptr, mode: io.Stream_Mode, p: []u8, _: i64, _: io.Seek_From) -> (i64, io.Error) {
		w := (^Emit_Writer)(data)
		#partial switch mode {
		case .Query: return io.query_utility({.Write, .Flush})
		case .Flush:
			if emit_writer_flush(w) { return 0, .None }
			return 0, .Unexpected_EOF
		case .Write:
			if w.stopped { return 0, .Unexpected_EOF }
			for rem := p; len(rem) > 0; {
				if w.cursor == len(w.buf) && !emit_writer_flush(w) { return 0, .Unexpected_EOF }
				if w.cursor == 0 && len(rem) >= len(w.buf) {
					w.last_byte, w.wrote_any = rem[len(rem) - 1], true
					if !engine.emit_bytes(w.emit, rem) { w.stopped = true; return 0, .Unexpected_EOF }
					return i64(len(p)), .None
				}
				take := min(len(w.buf) - w.cursor, len(rem))
				copy(w.buf[w.cursor:], rem[:take])
				w.cursor += take
				w.last_byte, w.wrote_any = rem[take - 1], true
				rem = rem[take:]
			}
			return i64(len(p)), .None
		}
		return 0, .Empty
	}
	return io.Writer{procedure = stream_proc, data = ew}
}

@(private)
eval_budget_exceeded :: proc(sh: ^Shared_Query_State) -> bool {
	return sh != nil && sync.atomic_load(&sh.budget_guard.exceeded) != 0
}

@(private)
tab_writer_start_err :: proc(sh: ^Shared_Query_State) -> engine.Exec_Error {
	return .No_Memory if eval_budget_exceeded(sh) else .Write_Error
}

@(private = "file")
eval_write_fail :: proc(w: ^Query_Worker, sh: ^Shared_Query_State, raw_err: engine.Write_Error, fallback: engine.Write_Error) -> engine.Exec_Error {
	if w.h.tainted { return .Tainted }
	if eval_budget_exceeded(sh) { return .No_Memory }
	if _, is_a := raw_err.(runtime.Allocator_Error); is_a { return .No_Memory }
	err := raw_err if raw_err != nil else fallback
	if ioe, is_io := err.(io.Error); is_io {
		sh.osink.failed, sh.osink.io_err = true, ioe
		return .Stopped
	}
	w.err_msg = write_error_string(err, w.alloc)
	return .Write_Error
}

@(private)
build_doc_val :: proc(
	h: ^query.Heap,
	bytes: []u8,
	sp: engine.Spec,
	ro: tape.Options,
	alloc: runtime.Allocator,
	owns_src := false,
	xml_arrays := tape.Xml_Arrays.Auto,
	xml_desc: ^engine.Schema_Description = nil,
	src_taken: ^bool = nil,
	with_attrs := false,
) -> (val: query.Value, berr: tape.Error, mem_ok: bool) {
	if src_taken != nil { src_taken^ = false }
	doc, err := engine.build(bytes, sp, ro, alloc)
	if err != nil { return query.NULL, err, true }
	if xml_arrays == .Schema && xml_desc != nil {
		if e, ok := engine.entry_of_spec(sp); ok && .Xml_Arrays in e.caps {
			if nerr := engine.apply_xml_arrays(&doc, .Schema, xml_desc, alloc); nerr != nil {
				tape.destroy_document(&doc)
				return query.NULL, nerr, true
			}
		}
	}
	if with_attrs && doc.format != nil && .Attribute in doc.format.facts {
		if aerr := engine.materialize_attrs(&doc, alloc); aerr != nil {
			tape.destroy_document(&doc)
			return query.NULL, aerr, true
		}
	}
	transferred := owns_src && tape.adopt_src(&doc, bytes)
	if owns_src && !transferred && src_taken == nil {
		tape.clear_borrowed_archive(&doc, bytes)
	}
	dv, ds := query.document_value(h, doc, owned = true)
	if ds != .Ok {
		if transferred { tape.unadopt_src(&doc, bytes) }
		tape.destroy_document(&doc)
		return query.NULL, nil, false
	}
	if src_taken != nil {
		src_taken^ = transferred
		if !transferred { tape.clear_borrowed_archive(&doc, bytes) }
	} else if owns_src && !transferred {
		delete(bytes, alloc)
	}
	return dv, nil, true
}

@(private)
compute_input_line_number :: proc(src: []u8, hi: u64, last_nl: int, scan_pos: ^u64, scan_nl: ^i64) -> i64 {
	if len(src) == 0 { return 0 }
	end := min(hi, u64(len(src))) if hi > 0 else u64(len(src))
	if end < scan_pos^ {
		scan_pos^ = 0
		scan_nl^ = 0
	}
	if end > scan_pos^ {
		scan_nl^ += count_newlines(src[scan_pos^:end])
		scan_pos^ = end
	}
	nl := scan_nl^
	if end > 0 && src[end - 1] != '\n' && last_nl >= 0 && end <= u64(last_nl) {
		nl += 1
	}
	return nl
}

@(private)
flush_deferred_errs :: proc(sh: ^Shared_Query_State, osink: ^Out_Stream, stderr_w: io.Writer) {
	sync.mutex_guard(&sh.merge_lock)
	if len(sh.deferred_errs) == 0 { return }
	if osink != nil { _ = out_stream_flush(osink) }
	base_sort.by(sh.deferred_errs[:], proc(a, b: Deferred_Err) -> bool { return stury.order_key_lt(a.key, b.key) })
	if stderr_w.procedure != nil {
		for de in sh.deferred_errs {
			_, _ = io.write_string(stderr_w, de.msg)
		}
	}
	for de in sh.deferred_errs { delete(de.msg, sh.locked_alloc) }
	clear(&sh.deferred_errs)
}

@(private)
emit_halt_outcome :: proc(sh: ^Shared_Query_State, w: ^Query_Worker, osink: ^Out_Stream, stderr_w: io.Writer) -> int {
	if osink != nil { _ = out_stream_flush(osink) }
	code := 0
	if sh != nil {
		sync.mutex_guard(&sh.merge_lock)
		m := &sh.merge
		if m.halt_msg != "" {
			if stderr_w.procedure != nil {
				sync.mutex_guard(&sh.stderr_lock)
				_, _ = io.write_string(stderr_w, m.halt_msg)
			}
			delete(m.halt_msg, sh.locked_alloc)
			m.halt_msg = ""
		} else if w != nil && w.halt_msg != "" {
			if stderr_w.procedure != nil {
				sync.mutex_guard(&sh.stderr_lock)
				_, _ = io.write_string(stderr_w, w.halt_msg)
			}
		}
		if w != nil && w.halt_msg != "" {
			delete(w.halt_msg, w.alloc)
			w.halt_msg = ""
		}
		code = m.halt_code if (m.has_err && m.err_kind == .Halted) else (w.halt_code if (w != nil && w.has_halt) else m.halt_code)
	} else if w != nil {
		if w.halt_msg != "" {
			if stderr_w.procedure != nil { _, _ = io.write_string(stderr_w, w.halt_msg) }
			delete(w.halt_msg, w.alloc)
			w.halt_msg = ""
		}
		code = w.halt_code
	}
	return code
}

@(private = "file")
emit_tabular_row :: proc(w: ^Query_Worker, sh: ^Shared_Query_State, row: query.Value) -> engine.Exec_Error {
	ex := cw_extra(w)
	if !ex.pipe_tab_headed && len(ex.pipe_tab_header) == 0 && query.type_of(row) == .Object {
		c, cs := query.cursor_open(&w.h, row)
		if cs != .Ok {
			drop_tab_writer(w, w.alloc)
			return .Tainted if w.h.tainted else .Write_Error
		}
		defer query.cursor_close(&c)
		if ex.pipe_tab_header.allocator.procedure == nil { ex.pipe_tab_header.allocator = w.alloc }
		for {
			ck, cv, more, ns := query.cursor_next(&w.h, &c)
			if ns != .Ok {
				drop_tab_writer(w, w.alloc)
				return .Tainted if w.h.tainted else .Write_Error
			}
			if !more { break }
			append(&ex.pipe_tab_header, strings.clone(query.text_of(ck), w.alloc))
			query.release(&w.h, ck)
			query.release(&w.h, cv)
		}
		if sh.o.sort_keys && len(ex.pipe_tab_header) > 1 {
			base_sort.ordered(ex.pipe_tab_header[:])
		}
	}
	if ok, werr := write_table_row(&w.h, row, ex.tw, &ex.render_scratch); !ok {
		drop_tab_writer(w, w.alloc)
		return eval_write_fail(w, sh, werr, engine.Write_Refused{why = .Not_A_Table})
	}
	if ex.tw_stage != nil && len(ex.tw_stage^) > 0 {
		if !out_stream_bytes(sh.osink, ex.tw_stage[:]) {
			drop_tab_writer(w, w.alloc)
			return .Stopped
		}
		clear(ex.tw_stage)
	}
	ex.pipe_tab_dirty = true
	return .None
}

@(private = "file")
emit_static_tabular_row :: proc(w: ^Query_Worker, sh: ^Shared_Query_State, row: query.Value, emit: engine.Emitter) -> engine.Exec_Error {
	if query.type_of(row) != .Object {
		w.err_msg = strings.clone("tabular output requires an array of objects or arrays", w.alloc)
		return .Write_Error
	}
	clear(&w.buf)
	delim := sh.static_tab_delim
	no_hdr := len(sh.static_tab_header) == 0
	for cname, ci in sh.static_tab_cols {
		if ci > 0 {
			if _, aerr := append(&w.buf, delim); aerr != nil { return .No_Memory }
		}
		val, st := query.member(&w.h, row, cname)
		if st != .Ok {
			return .Tainted if w.h.tainted else .Write_Error
		}
		defer query.release(&w.h, val)
		#partial switch query.type_of(val) {
		case .Absent, .Null:
		case .False:
			if _, aerr := append(&w.buf, "false"); aerr != nil { return .No_Memory }
		case .True:
			if _, aerr := append(&w.buf, "true"); aerr != nil { return .No_Memory }
		case .Number:
			if query.write_json(&w.h, &w.buf, val, {double = jq.jq_double}) != .Ok {
				return .Tainted if w.h.tainted else .Write_Error
			}
		case .String:
			if cerr := engine.append_dsv_cell_text(&w.buf, query.text_of(val), delim, is_hdr = false, at_start = ci == 0 && no_hdr); cerr != nil {
				if _, is_a := cerr.(runtime.Allocator_Error); is_a { return .No_Memory }
				w.err_msg = write_error_string(cerr, w.alloc)
				return .Write_Error
			}
		case .Bytes:
			b64, bst := query.encode_base(&w.h, string(query.bytes_of(val)), .Base64, true)
			if bst != .Ok {
				return .Tainted if w.h.tainted else .Write_Error
			}
			defer query.release(&w.h, b64)
			if cerr := engine.append_dsv_cell_text(&w.buf, query.text_of(b64), delim, is_hdr = false, at_start = ci == 0 && no_hdr); cerr != nil {
				if _, is_a := cerr.(runtime.Allocator_Error); is_a { return .No_Memory }
				w.err_msg = write_error_string(cerr, w.alloc)
				return .Write_Error
			}
		case .Array, .Object:
			w.err_msg = write_error_string(engine.Write_Refused{why = .Not_A_Table}, w.alloc)
			return .Write_Error
		}
	}
	if _, aerr := append(&w.buf, '\n'); aerr != nil { return .No_Memory }
	if !engine.emit_bytes(emit, w.buf[:]) {
		return .Stopped
	}
	return .None
}

@(private)
cli_value_emit :: proc(
	ctx: rawptr,
	w: ^Query_Worker,
	v: query.Value,
	meta: engine.Record_Meta,
	emit: engine.Emitter,
	norm_path: string,
	allow_tabular: bool,
	compact_override: bool,
) -> engine.Exec_Error {
	sh := (^Shared_Query_State)(ctx)
	cfg := &sh.compact_cfg if compact_override else sh.cfg
	ex := cw_extra(w)
	if allow_tabular && cfg.to_tabular {
		if cfg.watch_dropped_facts != {} {
			record_dropped_facts(cfg, value_dropped_facts(&w.h, v, cfg.target_facts, sh.o.facts))
		}
		if sh != nil && sh.static_tab_active {
			return emit_static_tabular_row(w, sh, v, emit)
		}
		if ex.tw == nil {
			if sh == nil || w != sh.serial_worker || w.alloc.procedure == nil {
				w.err_msg = strings.clone("tabular output requires serial execution", w.alloc)
				return .Write_Error
			}
			no_hdr := sh.direct_tab_active && sh.osink.total_written > sh.direct_tab_bytes
			if !ensure_tab_writer(sh.o, cfg, w, sh.osink, w.alloc, force_no_header = no_hdr) {
				if eval_budget_exceeded(sh) {
					return .No_Memory
				}
				w.err_msg = strings.clone("cannot start tabular writer", w.alloc)
				return .Write_Error
			}
		}
		if query.type_of(v) == .Array {
			first, es := query.element(&w.h, v, 0)
			if es != .Ok {
				drop_tab_writer(w, w.alloc)
				return .Tainted if w.h.tainted else .Write_Error
			}
			ft := query.type_of(first)
			query.release(&w.h, first)
			if ft == .Absent { return .None }
			if ft == .Object || ft == .Array {
				c, cs := query.cursor_open(&w.h, v)
				if cs != .Ok {
					drop_tab_writer(w, w.alloc)
					return .Tainted if w.h.tainted else .Write_Error
				}
				defer query.cursor_close(&c)
				for {
					ek, elem, more, ens := query.cursor_next(&w.h, &c)
					if ens != .Ok {
						drop_tab_writer(w, w.alloc)
						return .Tainted if w.h.tainted else .Write_Error
					}
					if !more { break }
					query.release(&w.h, ek)
					eerr := emit_tabular_row(w, sh, elem)
					query.release(&w.h, elem)
					if eerr != .None { return eerr }
				}
				return .None
			}
		}
		return emit_tabular_row(w, sh, v)
	}
	if allow_tabular && cfg.to_render != .None {
		if cfg.watch_dropped_facts != {} {
			record_dropped_facts(cfg, value_dropped_facts(&w.h, v, cfg.target_facts, sh.o.facts))
		}
		if ex.rtw == nil {
			if sh == nil || w != sh.serial_worker || w.alloc.procedure == nil {
				w.err_msg = strings.clone("table/markdown output requires serial execution", w.alloc)
				return .Write_Error
			}
			if !ensure_render_writer(sh.o, cfg, w, sh.osink, w.alloc) {
				if eval_budget_exceeded(sh) {
					return .No_Memory
				}
				w.err_msg = strings.clone("cannot start table renderer", w.alloc)
				return .Write_Error
			}
		}
		if !render_table_writer_value(ex.rtw, &w.h, v, &ex.render_scratch) {
			return eval_write_fail(w, sh, ex.rtw.err, engine.Write_Refused{why = .No_Spelling})
		}
		return .None
	}
	if allow_tabular && cfg.to_columnar {
		if cfg.watch_dropped_facts != {} {
			record_dropped_facts(cfg, value_dropped_facts(&w.h, v, cfg.target_facts, sh.o.facts))
		}
		if ex.cw == nil {
			if sh == nil || w != sh.serial_worker || w.alloc.procedure == nil {
				w.err_msg = strings.clone("columnar output requires serial execution", w.alloc)
				return .Write_Error
			}
			if !ensure_columnar_writer(sh.o, cfg, w, sh.osink, w.alloc) {
				if eval_budget_exceeded(sh) {
					return .No_Memory
				}
				w.err_msg = strings.clone("cannot start columnar writer", w.alloc)
				return .Write_Error
			}
		}
		if !columnar_writer_value(ex.cw, &w.h, v, &ex.render_scratch) {
			return eval_write_fail(w, sh, ex.cw.err, engine.Write_Refused{why = .No_Spelling})
		}
		return .None
	}
	if allow_tabular && cfg.to_non_json {
		if cfg.one_doc && sync.atomic_load(&cfg.docs_emitted) >= 1 {
			w.err_msg = fmt.aprintf("--to %s writes one document: the filter gave a second output; collect the outputs into one value with [...]", cfg.to_name, allocator = w.alloc)
			return .Write_Error
		}
		e, _ := engine.entry_of_spec(cfg.to_spec)
		clear(&w.buf)
		ew := Emit_Writer{emit = emit}
		val_dropped: tape.Facts
		balloc := sh.budget_alloc if sh.budget_alloc.procedure != nil else w.alloc
		if e.family == .Yaml && sync.atomic_load(&cfg.docs_emitted) >= 1 {
			ok, emsg := write_value_as_format(&w.h, v, cfg.to_spec, cfg.write_opts, &w.buf, {}, int(sh.budget.depth), balloc, no_doc_bypass = cfg.dedup_all, dropped_out = &val_dropped, to_render = cfg.to_render, render_opts = cfg.render_opts)
			if !ok {
				if w.h.tainted { delete(emsg, balloc); return .Tainted }
				if eval_budget_exceeded(sh) { delete(emsg, balloc); return .No_Memory }
				w.err_msg = strings.clone(emsg, w.alloc)
				delete(emsg, balloc)
				return .Write_Error
			}
			if !yaml_has_doc_start(w.buf[:]) {
				sep := "---\n"
				if _, werr := io.write(emit_writer_io(&ew), transmute([]u8)sep); werr != .None { return .Stopped }
			}
			if len(w.buf) > 0 {
				if _, werr := io.write(emit_writer_io(&ew), w.buf[:]); werr != .None { return .Stopped }
			}
		} else {
			ok, emsg := write_value_as_format(&w.h, v, cfg.to_spec, cfg.write_opts, &w.buf, emit_writer_io(&ew), int(sh.budget.depth), balloc, no_doc_bypass = cfg.dedup_all, dropped_out = &val_dropped, to_render = cfg.to_render, render_opts = cfg.render_opts)
			if !ok {
				if w.h.tainted { delete(emsg, balloc); return .Tainted }
				if ew.stopped { delete(emsg, balloc); return .Stopped }
				if eval_budget_exceeded(sh) { delete(emsg, balloc); return .No_Memory }
				w.err_msg = strings.clone(emsg, w.alloc)
				delete(emsg, balloc)
				return .Write_Error
			}
		}
		if val_dropped != {} && (sh.o.facts || query.type_of(v) == .Object || query.type_of(v) == .Array) {
			record_dropped_facts(cfg, val_dropped)
		}
		if !e.binary && !cfg.to_jcs && (!ew.wrote_any || ew.last_byte != '\n') {
			nl := [1]u8{'\n'}
			if _, werr := io.write(emit_writer_io(&ew), nl[:]); werr != .None { return .Stopped }
		}
		if !emit_writer_flush(&ew) { return .Stopped }
		if cfg.one_doc || e.family == .Yaml { _ = sync.atomic_add(&cfg.docs_emitted, 1) }
		return .None
	}
	if sh.o.path_out != .None && !sh.o.where_mode && allow_tabular {
		stopped, oom := emit_path_only_value(&w.h, v, sh.o.path_out, cfg, sh.each_join_label, &ex.path_scratch, &ex.path_sb, &w.buf, emit)
		if oom { return .No_Memory }
		return .Stopped if stopped else .None
	}
	prefix: []u8
	if (sh.o.where_mode || sh.each_join_label != "") && allow_tabular {
		wfile := meta.file_path if meta.file_path != "" else ex.file_name
		fb_pl: tape.Place
		fb_sheet := ""
		if sh.o.where_mode {
			if sh.lang == .Sql && !w.sql_run.finished && len(w.sql_run.ec.rows) > 0 {
				if ex.sql_sheet_sb.buf.allocator.procedure == nil {
					ex.sql_sheet_sb.buf.allocator = w.alloc
				}
				if rsc, rscok := value_sheet_coord(&w.h, w.sql_run.ec.rows[0], &ex.sql_sheet_sb); rscok {
					fb_sheet = rsc
				} else if rpl, rok := query.value_place(&w.h, w.sql_run.ec.rows[0]); rok {
					fb_pl = rpl
				}
			}
			if !fb_pl.ok && fb_sheet == "" {
				if meta.lo == max(u64) {
					fb_pl = ex.first_rec_place
					fb_sheet = strings.to_string(ex.first_rec_sheet_sb)
				} else {
					fb_pl = ex.rec_place
					fb_sheet = strings.to_string(ex.rec_sheet_sb)
				}
			}
		}
		oom: bool
		prefix, oom = build_provenance_prefix(&w.h, v, sh.o, cfg, sh.each_join_label, wfile, norm_path, fb_pl, ex.rec_index, ex.rec_is_framed, &ex.where_sb, &ex.path_sb, &ex.path_scratch, &sh.where_used_fallback, fb_sheet)
		if oom { return .No_Memory }
	}
	if allow_tabular && cfg.watch_dropped_facts != {} {
		record_dropped_facts(cfg, value_dropped_facts(&w.h, v, cfg.target_facts, sh.o.facts))
	}
	st, stopped := render_value_to_emitter(&w.h, v, cfg, prefix, &w.buf, emit, allow_tabular, &w.nul_err, &ex.render_scratch)
	if stopped {
		return .Stopped
	}
	if st != .Ok {
		if ex.render_scratch.nf_err != "" {
			w.err_msg = ex.render_scratch.nf_err
			ex.render_scratch.nf_err = ""
			return .Write_Error
		}
		if w.h.tainted { return .Tainted }
		if w.nul_err {
			w.err_msg = strings.clone("Cannot dump a string containing NUL with --raw-output0 option", w.alloc)
			return .Failed
		}
		if sh.lang == .Jq {
			e := query.take_error(&w.h)
			w.err_msg = jq.error_message(&w.h, &e, w.alloc)
			query.destroy_error(&w.h, &e)
		}
		return .Failed
	}
	return .None
}

@(private = "file")
ensure_rec_lines_for :: proc(ex: ^Cli_Worker_Extra, src: []u8) {
	ptr := rawptr(raw_data(src))
	if ex.rec_lines_src_ptr != ptr || ex.rec_lines_src_len != len(src) {
		tape.destroy_line_index(&ex.rec_lines)
		ex.rec_lines_src_ptr = ptr
		ex.rec_lines_src_len = len(src)
	}
}

@(private = "file")
record_start_place :: proc(sh: ^Shared_Query_State, ex: ^Cli_Worker_Extra, doc: ^tape.Document, meta: engine.Record_Meta, alloc: runtime.Allocator) -> tape.Place {
	if doc == nil || len(doc.nodes) == 0 {
		return {}
	}
	if (doc.format != nil && .Binary in doc.format.caps) || .Held in doc.flags {
		return tape.node_place(doc, nil, tape.ROOT)
	}
	if doc.ext != nil && (doc.ext.origin.byte != 0 || doc.ext.origin.line != 0 || doc.ext.origin.col != 0) {
		return tape.node_place(doc, nil, tape.ROOT)
	}
	full_src := ex.cur_src
	if len(full_src) == 0 && sh != nil && sh.serial_worker != nil {
		full_src = cw_extra(sh.serial_worker).cur_src
	}
	if len(full_src) > 0 && raw_data(doc.src) == raw_data(full_src) && len(doc.src) == len(full_src) {
		ensure_rec_lines_for(ex, full_src)
		di := tape.Doc_Index{lines = ex.rec_lines, allocator = alloc}
		pl := tape.node_place(doc, &di, tape.ROOT)
		ex.rec_lines = di.lines
		return pl
	}
	if len(full_src) > 0 && meta.lo > 0 && meta.lo < u64(len(full_src)) {
		local_pl := tape.node_place(doc, nil, tape.ROOT)
		if local_pl.ok {
			ensure_rec_lines_for(ex, full_src)
			return tape.offset_place(full_src, &ex.rec_lines, meta.lo + local_pl.byte, 0, 1, alloc)
		}
	}
	return tape.node_place(doc, nil, tape.ROOT)
}

@(private)
cli_worker_prep :: proc(ctx: rawptr, cur_w: ^Query_Worker, doc: ^tape.Document, meta: engine.Record_Meta) -> engine.Exec_Error {
	sh := (^Shared_Query_State)(ctx)
	ex := cw_extra(cur_w)
	if meta.file_path != "" {
		ex.file_name = meta.file_path
	} else if ex.file_name == "" && sh.serial_worker != nil {
		ex.file_name = cw_extra(sh.serial_worker).file_name
	}
	ex.hook_ctx.file_path = meta.file_path if meta.file_path != "" else ex.file_name
	ex.hook_ctx.doc_index = i64(meta.record_index)
	ex.hook_ctx.cur_file_index = 0 if ex.has_pipe_line else i64(meta.file_index)
	if needs_provenance(sh.o) {
		ex.rec_place = {}
		if ex.rec_sheet_sb.buf.allocator.procedure == nil {
			ex.rec_sheet_sb.buf.allocator = cur_w.alloc
		}
		strings.builder_reset(&ex.rec_sheet_sb)
		if sc, scok := doc_node_sheet_coord(doc, tape.ROOT, &ex.rec_sheet_sb); scok {
			if len(ex.first_rec_sheet_sb.buf) == 0 {
				if ex.first_rec_sheet_sb.buf.allocator.procedure == nil {
					ex.first_rec_sheet_sb.buf.allocator = cur_w.alloc
				}
				strings.write_string(&ex.first_rec_sheet_sb, sc)
			}
		}
		ex.rec_index = meta.record_index
		full_src := ex.cur_src
		if len(full_src) == 0 && sh.serial_worker != nil {
			full_src = cw_extra(sh.serial_worker).cur_src
		}
		ex.rec_is_framed = meta.lo > 0 || meta.record_index > 0 || (len(full_src) > 0 && len(meta.raw_bytes) > 0 && len(meta.raw_bytes) < len(full_src))
		ex.rec_place = record_start_place(sh, ex, doc, meta, cur_w.alloc)
		if ex.rec_place.ok && !ex.first_rec_place.ok {
			ex.first_rec_place = ex.rec_place
		}
	}
	if ex.has_pipe_line {
		// Streaming stdin already populated `ex.hook_ctx.line_number`.
	} else if !sh.need_record_index {
		ex.hook_ctx.line_number = 0
	} else if len(ex.cur_src) > 0 && cur_w == sh.serial_worker {
		mmap_releaser_restore(ex.mmap_releaser)
		ex.hook_ctx.line_number = compute_input_line_number(ex.cur_src, meta.hi, ex.cur_src_last_nl, &ex.line_scan_pos, &ex.line_scan_nl)
	} else if len(meta.raw_bytes) > 0 {
		ex.hook_ctx.line_number = i64(meta.record_index) + 1
	} else if doc != nil && len(doc.src) > 0 && (doc.format == nil || .Binary not_in doc.format.caps) {
		last_nl := bytes.last_index_byte(doc.src, '\n')
		pos, nl := u64(0), i64(0)
		ex.hook_ctx.line_number = compute_input_line_number(doc.src, u64(len(doc.src)), last_nl, &pos, &nl)
	} else {
		ex.hook_ctx.line_number = i64(meta.record_index) + 1 if doc != nil else 0
	}
	return .None
}

@(private)
cli_pre_eval_mark :: proc(ctx: rawptr, cur_w: ^Query_Worker) -> bool {
	sh := (^Shared_Query_State)(ctx)
	return sh.direct_tab_active && cur_w == sh.serial_worker && sh.osink.total_written == sh.direct_tab_bytes
}

@(private)
cli_post_eval :: proc(ctx: rawptr, cur_w: ^Query_Worker, was_unwritten: bool, ee: ^engine.Exec_Error) {
	sh := (^Shared_Query_State)(ctx)
	ex := cw_extra(cur_w)
	if sh.lang == .Sql && sh.cfg != nil && cur_w.sql_run.ec.saw_str_num_cmp {
		sync.atomic_store(&sh.cfg.sql_saw_str_num_cmp, 1)
	}
	if sh.direct_tab_active && cur_w == sh.serial_worker && ex.tw != nil {
		tcode := finish_tab_writer(cur_w, sh.osink, sh.stderr_w, cur_w.alloc)
		if tcode != EXIT_OK && (ee^ == .None || ee^ == .Stopped) {
			ee^ = .Stopped if sh.osink.failed else .Write_Error
		} else if was_unwritten && sh.osink.total_written > sh.direct_tab_bytes && !sh.o.dsv_out.no_header {
			sh.direct_tab.suppress_next_hdr = true
		}
	}
}

@(private = "file")
record_error_line_no :: proc(sh: ^Shared_Query_State, cur_w: ^Query_Worker, meta: engine.Record_Meta) -> i64 {
	ex := cw_extra(cur_w)
	if ex.has_pipe_line {
		return ex.hook_ctx.line_number if ex.hook_ctx.line_number > 0 else i64(meta.record_index) + 1
	}
	sex := cw_extra(sh.serial_worker) if sh != nil && sh.serial_worker != nil else ex
	if len(ex.cur_src) > 0 {
		mmap_releaser_restore(ex.mmap_releaser)
		lo := min(meta.lo, u64(len(ex.cur_src)))
		return sex.line_offset + 1 + count_newlines(ex.cur_src[:lo])
	}
	if sex.line_offset > 0 && len(sex.cur_src) > 0 && sex.mmap_releaser == nil {
		lo := min(meta.lo, u64(len(sex.cur_src)))
		return sex.line_offset + 1 + count_newlines(sex.cur_src[:lo])
	}
	if ex.hook_ctx.line_number > 0 {
		return ex.hook_ctx.line_number
	}
	return sex.line_offset + i64(meta.record_index) + 1
}

@(private)
report_jq_record_error :: proc(sh: ^Shared_Query_State, cur_w: ^Query_Worker, meta: engine.Record_Meta, count_e: bool) {
	sync.atomic_store(&sh.had_any_err, 1)
	ex := cw_extra(cur_w)
	fdisp := meta.file_path if meta.file_path != "" else ex.file_name
	if fdisp == "" { fdisp = "<stdin>" }
	msg := cur_w.err_msg if cur_w.err_msg != "" else "execution failed"
	loc_num := record_error_line_no(sh, cur_w, meta)
	if cur_w == sh.serial_worker {
		if sh.osink != nil { _ = out_stream_flush(sh.osink) }
		if sh.stderr_w.procedure != nil {
			sync.mutex_guard(&sh.stderr_lock)
			if fdisp != "<null>" && loc_num > 0 {
				fmt.wprintf(sh.stderr_w, "jq: error (at %s:%d): %s\n", fdisp, loc_num, msg)
			} else {
				fmt.wprintf(sh.stderr_w, "jq: error (at %s): %s\n", fdisp, msg)
			}
		}
	} else {
		line := fmt.aprintf("jq: error (at %s:%d): %s\n", fdisp, loc_num, msg, allocator = sh.locked_alloc) if (fdisp != "<null>" && loc_num > 0) else fmt.aprintf("jq: error (at %s): %s\n", fdisp, msg, allocator = sh.locked_alloc)
		sync.mutex_lock(&sh.merge_lock)
		if sh.deferred_errs.allocator.procedure == nil { sh.deferred_errs.allocator = sh.locked_alloc }
		append(&sh.deferred_errs, Deferred_Err{key = stury.order_key_of(meta), msg = line})
		sync.mutex_unlock(&sh.merge_lock)
	}
	stury.session_merge_outcome(&sh.session, cur_w, stury.order_key_of(meta), .None, count_e, rec_failed = true, rec_hi = meta.hi)
}

@(private)
cli_on_record_err :: proc(ctx: rawptr, cur_w: ^Query_Worker, meta: engine.Record_Meta, count_e: bool) -> bool {
	report_jq_record_error((^Shared_Query_State)(ctx), cur_w, meta, count_e)
	return true
}
