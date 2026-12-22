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
	if perr := engine.postprocess_xml_doc(&doc, xml_arrays, xml_desc, with_attrs, alloc); perr != nil {
		tape.destroy_document(&doc)
		return query.NULL, perr, true
	}
	transferred := owns_src && tape.adopt_src(&doc, bytes)
	if owns_src && !transferred && src_taken == nil {
		tape.clear_borrowed_archive(&doc, bytes)
	}
	dv, ds := query.document_value(h, doc, owned = true)
	if ds != .Ok {
		if transferred {
			if .Owns_Src in doc.flags && raw_data(doc.src) == raw_data(bytes) {
				doc.flags -= {.Owns_Src}
			} else if doc.ext != nil && doc.ext.sheet.archive_mode == .Heap && raw_data(doc.ext.sheet.archive) == raw_data(bytes) {
				doc.ext.sheet.archive_mode = .Borrowed
			}
		}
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
	clear_deferred_errs(sh)
}

@(private)
emit_halt_outcome :: proc(sh: ^Shared_Query_State, w: ^Query_Worker, osink: ^Out_Stream, stderr_w: io.Writer) -> int {
	if osink != nil { _ = out_stream_flush(osink) }
	sync.mutex_guard(&sh.merge_lock)
	m := &sh.merge
	msg := m.halt_msg if m.halt_msg != "" else (w.halt_msg if w != nil else "")
	if msg != "" && stderr_w.procedure != nil {
		sync.mutex_guard(&sh.stderr_lock)
		_, _ = io.write_string(stderr_w, msg)
	}
	if m.halt_msg != "" {
		delete(m.halt_msg, sh.locked_alloc)
		m.halt_msg = ""
	}
	if w != nil && w.halt_msg != "" {
		delete(w.halt_msg, w.alloc)
		w.halt_msg = ""
	}
	return m.halt_code if (m.has_err && m.err_kind == .Halted) else (w.halt_code if (w != nil && w.has_halt) else m.halt_code)
}

@(private = "file")
tab_fail :: proc(w: ^Query_Worker) -> engine.Exec_Error {
	drop_tab_writer(w)
	return .Tainted if w.h.tainted else .Write_Error
}

@(private = "file")
emit_tabular_row :: proc(w: ^Query_Worker, sh: ^Shared_Query_State, row: query.Value) -> engine.Exec_Error {
	ex := cw_extra(w)
	if !ex.pipe_tab_headed && len(ex.pipe_tab_header) == 0 && query.type_of(row) == .Object {
		c, cs := query.cursor_open(&w.h, row)
		if cs != .Ok { return tab_fail(w) }
		defer query.cursor_close(&c)
		if ex.pipe_tab_header.allocator.procedure == nil { ex.pipe_tab_header.allocator = w.alloc }
		for {
			ck, cv, more, ns := query.cursor_next(&w.h, &c)
			if ns != .Ok { return tab_fail(w) }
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
		drop_tab_writer(w)
		return eval_write_fail(w, sh, werr, engine.Write_Refused{why = .Not_A_Table})
	}
	if ex.tw_stage != nil && len(ex.tw_stage^) > 0 {
		if !out_stream_bytes(sh.osink, ex.tw_stage[:]) {
			drop_tab_writer(w)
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
		case .String, .Bytes:
			b64 := query.ABSENT
			defer if b64.kind != .Absent { query.release(&w.h, b64) }
			cell: string
			if query.type_of(val) == .Bytes {
				bst: query.Status
				b64, bst = query.encode_base(&w.h, string(query.bytes_of(val)), .Base64, true)
				if bst != .Ok { return .Tainted if w.h.tainted else .Write_Error }
				cell = query.text_of(b64)
			} else {
				cell = query.text_of(val)
			}
			if cerr := engine.append_dsv_cell_text(&w.buf, cell, delim, is_hdr = false, at_start = ci == 0 && no_hdr); cerr != nil {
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

@(private = "file")
maybe_record_dropped_facts :: #force_inline proc(cfg: ^Render_Config, o: ^Options, v: query.Value) {
	if cfg.watch_dropped_facts != {} {
		record_dropped_facts(cfg, value_dropped_facts(v, cfg.target_facts, o.facts))
	}
}

@(private = "file")
ensure_serial_buffered_writer :: proc(sh: ^Shared_Query_State, w: ^Query_Worker, serial_msg, start_msg: string, started: bool) -> engine.Exec_Error {
	if w != sh.serial_worker || w.alloc.procedure == nil {
		if w.alloc.procedure != nil { w.err_msg = strings.clone(serial_msg, w.alloc) }
		return .Write_Error
	}
	if !started {
		if eval_budget_exceeded(sh) { return .No_Memory }
		w.err_msg = strings.clone(start_msg, w.alloc)
		return .Write_Error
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
		maybe_record_dropped_facts(cfg, sh.o, v)
		if sh.static_tab_active {
			return emit_static_tabular_row(w, sh, v, emit)
		}
		if ex.tw == nil {
			no_hdr := w == sh.serial_worker && sh.direct_tab_active && (sh.osink.total_written > sh.direct_tab_bytes || sh.direct_tab.suppress_hdr)
			ok := w == sh.serial_worker && w.alloc.procedure != nil && ensure_tab_writer(sh.o, cfg, w, w.alloc, force_no_header = no_hdr)
			if ee := ensure_serial_buffered_writer(sh, w, "tabular output requires serial execution", "cannot start tabular writer", ok); ee != .None {
				return ee
			}
		}
		if query.type_of(v) == .Array {
			first, es := query.element(&w.h, v, 0)
			if es != .Ok { return tab_fail(w) }
			ft := query.type_of(first)
			query.release(&w.h, first)
			if ft == .Absent { return .None }
			if ft == .Object || ft == .Array {
				c, cs := query.cursor_open(&w.h, v)
				if cs != .Ok { return tab_fail(w) }
				defer query.cursor_close(&c)
				for {
					ek, elem, more, ens := query.cursor_next(&w.h, &c)
					if ens != .Ok { return tab_fail(w) }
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
	if allow_tabular && (cfg.to_render != .None || cfg.to_columnar) {
		maybe_record_dropped_facts(cfg, sh.o, v)
		if cfg.to_render != .None {
			if ex.rtw == nil {
				ok := w == sh.serial_worker && w.alloc.procedure != nil && ensure_render_writer(sh.o, cfg, w, sh.osink, w.alloc)
				if ee := ensure_serial_buffered_writer(sh, w, "table/markdown output requires serial execution", "cannot start table renderer", ok); ee != .None {
					return ee
				}
			}
			if !render_table_writer_value(ex.rtw, &w.h, v, &ex.render_scratch) {
				return eval_write_fail(w, sh, ex.rtw.err, engine.Write_Refused{why = .No_Spelling})
			}
		} else {
			if ex.cw == nil {
				ok := w == sh.serial_worker && w.alloc.procedure != nil && ensure_columnar_writer(sh.o, cfg, w, sh.osink, w.alloc)
				if ee := ensure_serial_buffered_writer(sh, w, "columnar output requires serial execution", "cannot start columnar writer", ok); ee != .None {
					return ee
				}
			}
			if !columnar_writer_value(ex.cw, &w.h, v, &ex.render_scratch) {
				return eval_write_fail(w, sh, ex.cw.err, engine.Write_Refused{why = .No_Spelling})
			}
		}
		return .None
	}
	if allow_tabular && cfg.to_non_json {
		if cfg.one_doc && sync.atomic_load(&cfg.docs_emitted) >= 1 {
			e_one, _ := engine.entry_of_spec(cfg.to_spec)
			if e_one.family == .Xml {
				w.err_msg = fmt.aprintf("--to %s writes one document: the filter gave a second output; pass --root NAME to wrap multiple outputs in a root element", cfg.to_name, allocator = w.alloc)
			} else {
				w.err_msg = fmt.aprintf("--to %s writes one document: the filter gave a second output; collect the outputs into one value with [...]", cfg.to_name, allocator = w.alloc)
			}
			return .Write_Error
		}
		e, _ := engine.entry_of_spec(cfg.to_spec)
		clear(&w.buf)
		ew: Emit_Writer = ---
		ew.emit, ew.cursor, ew.last_byte, ew.wrote_any, ew.stopped = emit, 0, 0, false, false
		ew_w := emit_writer_io(&ew)
		val_dropped: tape.Facts
		balloc := sh.budget_alloc if sh.budget_alloc.procedure != nil else w.alloc
		buf_yaml := e.family == .Yaml && sync.atomic_load(&cfg.yaml_docs_emitted) >= 1
		ok, emsg := write_value_as_format(&w.h, v, cfg.to_spec, cfg.write_opts, &w.buf, {} if buf_yaml else ew_w, int(sh.budget.depth), balloc, no_doc_bypass = cfg.dedup_all, dropped_out = &val_dropped)
		if !ok {
			defer delete(emsg, balloc)
			if w.h.tainted { return .Tainted }
			if ew.stopped { return .Stopped }
			if eval_budget_exceeded(sh) { return .No_Memory }
			w.err_msg = strings.clone(emsg, w.alloc)
			return .Write_Error
		}
		if buf_yaml {
			if !yaml_has_doc_start(w.buf[:]) {
				sep := "---\n"
				if _, werr := io.write(ew_w, transmute([]u8)sep); werr != .None { return .Stopped }
			}
			if len(w.buf) > 0 {
				if _, werr := io.write(ew_w, w.buf[:]); werr != .None { return .Stopped }
			}
		}
		if val_dropped != {} && (sh.o.facts || query.type_of(v) == .Object || query.type_of(v) == .Array) {
			record_dropped_facts(cfg, val_dropped)
		}
		if !e.binary && !cfg.to_jcs && (!ew.wrote_any || ew.last_byte != '\n') {
			nl := [1]u8{'\n'}
			if _, werr := io.write(ew_w, nl[:]); werr != .None { return .Stopped }
		}
		if !emit_writer_flush(&ew) { return .Stopped }
		if cfg.one_doc { _ = sync.atomic_add(&cfg.docs_emitted, 1) }
		if e.family == .Yaml { _ = sync.atomic_add(&cfg.yaml_docs_emitted, 1) }
		return .None
	}
	if sh.o.path_out != .None && !sh.o.where_mode && allow_tabular {
		stopped, oom := emit_path_only_value(&w.h, v, sh.o.path_out, cfg, sh.each_join_label, &ex.path_scratch, &ex.path_sb, &w.buf, emit)
		if oom { return .No_Memory }
		return .Stopped if stopped else .None
	}
	prefix: []u8
	if (sh.o.where_mode || sh.each_join_label != "") && allow_tabular {
		sex := cw_extra(sh.serial_worker) if sh != nil && sh.serial_worker != nil else ex
		line_off := sex.line_offset
		wfile := meta.file_path if meta.file_path != "" else ex.file_name
		fb_pl: tape.Place
		fb_sheet := ""
		if sh.o.where_mode {
			if row_v, ok := stury.worker_origin_value(w, query.ABSENT, sh.lang == .Sql); ok {
				if ex.sql_sheet_sb.buf.allocator.procedure == nil {
					ex.sql_sheet_sb.buf.allocator = w.alloc
				}
				if rsc, rscok := value_sheet_coord(row_v, &ex.sql_sheet_sb); rscok {
					fb_sheet = rsc
				} else if rpl, rok := query.value_place(row_v); rok {
					if line_off != 0 && rpl.line > 0 {
						rpl.line = u64(max(i64(rpl.line) + line_off, 1))
					}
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
		prefix, oom = build_provenance_prefix(&w.h, v, sh.o, cfg, sh.each_join_label, wfile, norm_path, fb_pl, ex.rec_index, ex.rec_is_framed, &ex.where_sb, &ex.path_sb, &ex.path_scratch, &sh.where_used_fallback, fb_sheet, line_offset = line_off, xinclude_map = sex.xinclude_map, cur_src = sex.cur_src)
		if oom { return .No_Memory }
	}
	if allow_tabular {
		maybe_record_dropped_facts(cfg, sh.o, v)
	}
	direct_sink := sh.osink != nil && emit.data == rawptr(sh.osink)
	cap_room: u64
	cap_active: bool
	if direct_sink {
		cap_room, cap_active = out_stream_cap_room(sh.osink)
	} else if sh.osink != nil && sh.osink.output_limit > 0 {
		cap_room, cap_active = sh.osink.output_limit, true
	}
	cap_exceeded := false
	st, stopped := render_value_to_emitter(&w.h, v, cfg, prefix, &w.buf, emit, allow_tabular, &w.nul_err, &ex.render_scratch, cap_room = cap_room, cap_active = cap_active, cap_exceeded = &cap_exceeded)
	if cap_exceeded {
		if direct_sink {
			out_stream_trip_cap(sh.osink)
			return .Stopped
		}
		w.err_query_kind = .Exceeded
		w.err_msg = out_stream_cap_exceeded_msg(sh.osink.output_from_mem, sh.osink.output_limit, w.alloc)
		return .Write_Error
	}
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
		if w.h.err.kind == .Depth {
			w.err_query_kind = .Exceeded
		}
		if sh.lang == .Jq {
			e := query.take_error(&w.h)
			w.err_not_string = e.kind == .Raised && e.detail == "" && !query.is_text(e.a)
			w.err_msg = jq.error_message(&w.h, &e, w.alloc)
			query.destroy_error(&w.h, &e)
		} else if w.h.err.kind != .None {
			e := query.take_error(&w.h)
			w.err_not_string = false
			w.err_msg = strings.clone(query.error_summary(&e), w.alloc)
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
	sex := cw_extra(sh.serial_worker) if sh != nil && sh.serial_worker != nil else ex
	eff_rec_index := meta.record_index + sex.rec_index_offset
	ex.hook_ctx.file_path = meta.file_path if meta.file_path != "" else ex.file_name
	ex.hook_ctx.doc_index = i64(eff_rec_index)
	ex.hook_ctx.cur_file_index = 0 if (ex.has_pipe_line || sex.stream_stdin) else i64(meta.file_index)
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
		ex.rec_index = eff_rec_index
		full_src := ex.cur_src
		if len(full_src) == 0 && sh.serial_worker != nil {
			full_src = cw_extra(sh.serial_worker).cur_src
		}
		ex.rec_is_framed = meta.lo > 0 || eff_rec_index > 0 || (len(full_src) > 0 && len(meta.raw_bytes) > 0 && len(meta.raw_bytes) < len(full_src))
		ex.rec_place = record_start_place(sh, ex, doc, meta, cur_w.alloc)
		if ex.rec_place.ok && sex.line_offset != 0 && ex.rec_place.line > 0 {
			ex.rec_place.line = u64(max(i64(ex.rec_place.line) + sex.line_offset, 1))
		}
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
		ex.hook_ctx.line_number = sex.line_offset + compute_input_line_number(ex.cur_src, meta.hi, ex.cur_src_last_nl, &ex.line_scan_pos, &ex.line_scan_nl)
	} else if len(meta.raw_bytes) > 0 {
		ex.hook_ctx.line_number = sex.line_offset + i64(meta.record_index) + 1
	} else if doc != nil && len(doc.src) > 0 && (doc.format == nil || .Binary not_in doc.format.caps) {
		last_nl := bytes.last_index_byte(doc.src, '\n')
		pos, nl := u64(0), i64(0)
		ex.hook_ctx.line_number = sex.line_offset + compute_input_line_number(doc.src, u64(len(doc.src)), last_nl, &pos, &nl)
	} else {
		ex.hook_ctx.line_number = (sex.line_offset + i64(meta.record_index) + 1) if doc != nil else 0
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
	if sh.lang == .Sql && sh.cfg != nil {
		if cur_w.sql_run.ec.saw_str_num_cmp {
			sync.atomic_store(&sh.cfg.sql_saw_str_num_cmp, 1)
		}
		if cur_w.sql_run.ec.param_str_num_mask != 0 {
			_ = sync.atomic_or(&sh.cfg.sql_param_str_num_mask, cur_w.sql_run.ec.param_str_num_mask)
		}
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
	sex := cw_extra(sh.serial_worker) if sh != nil && sh.serial_worker != nil else ex
	if ex.has_pipe_line || sex.has_pipe_line {
		ln := ex.hook_ctx.line_number if (ex.has_pipe_line && ex.hook_ctx.line_number > 0) else sex.hook_ctx.line_number
		return ln if ln > 0 else i64(meta.record_index) + i64(sex.rec_index_offset) + 1
	}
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
write_jq_error_line :: proc(w: io.Writer, disp: string, loc: i64, msg: string, not_a_string := false) {
	sep := " " if not_a_string else ": "
	if disp != "<null>" && loc > 0 {
		fmt.wprintf(w, "jq: error (at %s:%d)%s%s\n", disp, loc, sep, msg)
	} else {
		fmt.wprintf(w, "jq: error (at %s)%s%s\n", disp, sep, msg)
	}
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
			write_jq_error_line(sh.stderr_w, fdisp, loc_num, msg, cur_w.err_not_string)
		}
	} else {
		sb := strings.builder_make(sh.locked_alloc)
		write_jq_error_line(strings.to_writer(&sb), fdisp, loc_num, msg, cur_w.err_not_string)
		sync.mutex_lock(&sh.merge_lock)
		if sh.deferred_errs.allocator.procedure == nil { sh.deferred_errs.allocator = sh.locked_alloc }
		append(&sh.deferred_errs, Deferred_Err{key = stury.order_key_of(meta), msg = strings.to_string(sb)})
		sync.mutex_unlock(&sh.merge_lock)
	}
	stury.session_merge_outcome(&sh.session, cur_w, stury.order_key_of(meta), .None, count_e, rec_failed = true, rec_hi = meta.hi)
}

@(private)
cli_on_record_err :: proc(ctx: rawptr, cur_w: ^Query_Worker, meta: engine.Record_Meta, count_e: bool) -> bool {
	sh := (^Shared_Query_State)(ctx)
	if cur_w.err_query_kind == .Exceeded || eval_budget_exceeded(sh) { return false }
	report_jq_record_error(sh, cur_w, meta, count_e)
	return true
}
