package cli

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:io"
import "core:slice"
import "core:strings"
import "core:sync"
import "stury:engine"
import "stury:jq"
import "stury:jsonpath"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:sql"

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
key_lt :: proc "contextless" (a, b: Order_Key) -> bool {
	if a.file_idx != b.file_idx { return a.file_idx < b.file_idx }
	if a.lo != b.lo { return a.lo < b.lo }
	return a.rec_idx < b.rec_idx
}

@(private)
order_key_of :: proc "contextless" (meta: engine.Record_Meta) -> Order_Key {
	return {file_idx = meta.file_index, lo = meta.lo, rec_idx = meta.record_index}
}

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
	// Only transfer `bytes` ownership into `doc` when `doc` actually borrows `bytes`
	// (formats like Parquet or compressed Arrow allocate their own `.Owns_Src` slab instead).
	transferred := false
	if owns_src && .Owns_Src not_in doc.flags && raw_data(doc.src) == raw_data(bytes) && len(bytes) > 0 {
		doc.flags += {.Owns_Src}
		transferred = true
	}
	dv, ds := query.document_value(h, doc, owned = true)
	if ds != .Ok {
		if transferred { doc.flags -= {.Owns_Src} }
		tape.destroy_document(&doc)
		return query.NULL, nil, false
	}
	if src_taken != nil {
		src_taken^ = transferred
	} else if owns_src && !transferred {
		delete(bytes, alloc)
	}
	return dv, nil, true
}

@(private = "file")
reset_worker_errs :: proc(w: ^Query_Worker) {
	w.out_count, w.last_falsy, w.has_halt, w.halt_code, w.nul_err = 0, false, false, 0, false
	if w.err_msg != "" { delete(w.err_msg, w.alloc); w.err_msg = "" }
	if w.halt_msg != "" { delete(w.halt_msg, w.alloc); w.halt_msg = "" }
}

@(private)
acquire_worker :: proc(sh: ^Shared_Query_State) -> (^Query_Worker, bool) {
	sync.mutex_lock(&sh.pool_lock)
	if len(sh.free_workers) > 0 {
		w := pop(&sh.free_workers)
		sync.mutex_unlock(&sh.pool_lock)
		return w, true
	}
	sync.mutex_unlock(&sh.pool_lock)
	return new_query_worker(sh, sh.locked_alloc, true)
}

@(private)
release_worker :: proc(sh: ^Shared_Query_State, w: ^Query_Worker) {
	if w == nil { return }
	if w.has_ok_rec {
		sync.mutex_lock(&sh.merge_lock)
		m := &sh.merge
		if !m.has_last_rec || !key_lt(w.max_ok_key, m.last_rec_key) {
			m.has_last_rec, m.last_rec_key, m.last_was_err = true, w.max_ok_key, false
		}
		sync.mutex_unlock(&sh.merge_lock)
		w.has_ok_rec = false
	}
	reset_worker_errs(w)
	w.file_name, w.hook_ctx.file_path, w.tw, w.tw_alloc, w.tw_stage, w.rtw, w.cw = "", "", nil, {}, nil, nil, nil
	sync.mutex_guard(&sh.pool_lock)
	append(&sh.free_workers, w)
}

@(private)
worker_hook_init :: proc(pctx: rawptr, _: int, _: runtime.Allocator) -> rawptr {
	p := (^Query_Worker)(pctx)
	if p == nil || p.shared == nil { return nil }
	c, ok := acquire_worker(p.shared)
	if !ok { return nil }
	c.file_name = p.file_name
	c.sql_framed = p.sql_framed
	return c
}

@(private)
worker_hook_fini :: proc(_: rawptr, _: int, wctx: rawptr) {
	if w := (^Query_Worker)(wctx); w != nil { release_worker(w.shared, w) }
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
	if len(sh.merge.deferred_errs) == 0 { return }
	if osink != nil { _ = out_stream_flush(osink) }
	slice.sort_by(sh.merge.deferred_errs[:], proc(a, b: Deferred_Err) -> bool { return key_lt(a.key, b.key) })
	if stderr_w.procedure != nil {
		for de in sh.merge.deferred_errs {
			_, _ = io.write_string(stderr_w, de.msg)
		}
	}
	for de in sh.merge.deferred_errs { delete(de.msg, sh.locked_alloc) }
	clear(&sh.merge.deferred_errs)
}

@(private)
merge_worker_outcome :: proc(sh: ^Shared_Query_State, w: ^Query_Worker, key: Order_Key, ee: engine.Exec_Error, count_e := true, rec_failed := false, rec_hi: u64 = 0) {
	if ee == .Tainted { return }
	sync.mutex_guard(&sh.merge_lock)
	m := &sh.merge
	if count_e {
		if !m.has_last_rec || !key_lt(key, m.last_rec_key) {
			m.has_last_rec, m.last_rec_key, m.last_rec_hi, m.last_was_err = true, key, rec_hi, rec_failed
		}
		if w.out_count > 0 {
			m.total_emitted += w.out_count
			if !m.has_last || !key_lt(key, m.last_key) {
				m.has_last, m.last_key, m.last_falsy = true, key, w.last_falsy
			}
		}
	}
	if w.nul_err { m.nul_err = true }
	if ee != .None && ee != .Stopped && (!m.has_err || key_lt(key, m.err_key)) {
		m.has_err, m.err_key, m.err_kind = true, key, ee
		if m.err_msg != "" { delete(m.err_msg, sh.locked_alloc); m.err_msg = "" }
		if w.err_msg != "" { m.err_msg = strings.clone(w.err_msg, sh.locked_alloc) }
		if m.halt_msg != "" { delete(m.halt_msg, sh.locked_alloc); m.halt_msg = "" }
		if w.halt_msg != "" { m.halt_msg = strings.clone(w.halt_msg, sh.locked_alloc) }
		if w.has_halt { m.halt_code = w.halt_code }
	}
}

format_halt_text :: proc(h: ^query.Heap, hs: jq.Halt_State, alloc: runtime.Allocator) -> string {
	if hs.value.kind == .Absent || hs.value.kind == .Null { return "" }
	if query.type_of(hs.value) == .String {
		return strings.clone(query.text_of(hs.value), alloc)
	}
	buf := make([dynamic]u8, 0, 64, alloc)
	defer delete(buf)
	_ = query.write_json(h, &buf, hs.value, {double = jq.jq_double, too_deep = TOO_DEEP_TEXT})
	append(&buf, '\n')
	return strings.clone(string(buf[:]), alloc)
}

format_halt_message :: proc(w: ^Query_Worker, hs: jq.Halt_State) {
	msg := format_halt_text(&w.h, hs, w.alloc)
	if msg == "" { return }
	if w.halt_msg != "" { delete(w.halt_msg, w.alloc) }
	w.halt_msg = msg
}

// Flushes stdout, writes any pending halt_error message to stderr once, and returns the halt exit code.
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
	if !w.pipe_tab_headed && len(w.pipe_tab_header) == 0 && query.type_of(row) == .Object {
		c, cs := query.cursor_open(&w.h, row)
		if cs != .Ok {
			drop_tab_writer(w, w.alloc)
			return .Tainted if w.h.tainted else .Write_Error
		}
		defer query.cursor_close(&c)
		if w.pipe_tab_header.allocator.procedure == nil { w.pipe_tab_header.allocator = w.alloc }
		for {
			ck, cv, more, ns := query.cursor_next(&w.h, &c)
			if ns != .Ok {
				drop_tab_writer(w, w.alloc)
				return .Tainted if w.h.tainted else .Write_Error
			}
			if !more { break }
			append(&w.pipe_tab_header, strings.clone(query.text_of(ck), w.alloc))
			query.release(&w.h, ck)
			query.release(&w.h, cv)
		}
		if sh.o.sort_keys && len(w.pipe_tab_header) > 1 {
			slice.sort(w.pipe_tab_header[:])
		}
	}
	if ok, werr := write_table_row(&w.h, row, w.tw, &w.render_scratch); !ok {
		drop_tab_writer(w, w.alloc)
		if w.h.tainted { return .Tainted }
		err := werr if werr != nil else engine.Write_Error(engine.Write_Refused{why = .Not_A_Table})
		if ioe, is_io := err.(io.Error); is_io {
			sh.osink.failed, sh.osink.io_err = true, ioe
			return .Stopped
		}
		w.err_msg = write_error_string(err, w.alloc)
		return .Write_Error
	}
	if w.tw_stage != nil && len(w.tw_stage^) > 0 {
		if !out_stream_bytes(sh.osink, w.tw_stage[:]) {
			drop_tab_writer(w, w.alloc)
			return .Stopped
		}
		clear(w.tw_stage)
	}
	w.pipe_tab_dirty = true
	return .None
}

// Unified value emitter shared by both jq and JSONPath evaluation callbacks.
@(private = "file")
emit_rendered_value :: proc(
	w: ^Query_Worker,
	v: query.Value,
	meta: engine.Record_Meta,
	emit: engine.Emitter,
	cfg: ^Render_Config,
	norm_path := "",
	allow_tabular := true,
) -> engine.Exec_Error {
	sh := w.shared
	if allow_tabular && cfg.to_tabular {
		if w.tw == nil {
			if sh == nil || w != sh.serial_worker || w.alloc.procedure == nil {
				w.err_msg = strings.clone("tabular output requires serial execution", w.alloc)
				return .Write_Error
			}
			no_hdr := sh.direct_tab_active && sh.osink.total_written > sh.direct_tab_bytes
			if !ensure_tab_writer(sh.o, cfg, w, sh.osink, w.alloc, force_no_header = no_hdr) {
				w.err_msg = strings.clone("cannot start tabular writer", w.alloc)
				return .Write_Error
			}
		}
		// Match `stury fmt --to csv|tsv|plain` and `--to table|markdown`: unwrap arrays of
		// row objects/arrays, and skip empty `[]` tables cleanly across multi-value streams.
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
		if w.rtw == nil {
			if sh == nil || w != sh.serial_worker || w.alloc.procedure == nil {
				w.err_msg = strings.clone("table/markdown output requires serial execution", w.alloc)
				return .Write_Error
			}
			if !ensure_render_writer(sh.o, cfg, w, sh.osink, w.alloc) {
				w.err_msg = strings.clone("cannot start table renderer", w.alloc)
				return .Write_Error
			}
		}
		if !render_table_writer_value(w.rtw, &w.h, v, &w.render_scratch) {
			if w.h.tainted { return .Tainted }
			err := w.rtw.err if w.rtw.err != nil else engine.Write_Error(engine.Write_Refused{why = .No_Spelling})
			if ioe, is_io := err.(io.Error); is_io {
				sh.osink.failed, sh.osink.io_err = true, ioe
				return .Stopped
			}
			w.err_msg = write_error_string(err, w.alloc)
			return .Write_Error
		}
		return .None
	}
	if allow_tabular && cfg.to_columnar {
		if w.cw == nil {
			if sh == nil || w != sh.serial_worker || w.alloc.procedure == nil {
				w.err_msg = strings.clone("columnar output requires serial execution", w.alloc)
				return .Write_Error
			}
			if !ensure_columnar_writer(sh.o, cfg, w, sh.osink, w.alloc) {
				w.err_msg = strings.clone("cannot start columnar writer", w.alloc)
				return .Write_Error
			}
		}
		if !columnar_writer_value(w.cw, &w.h, v, &w.render_scratch) {
			if w.h.tainted { return .Tainted }
			err := w.cw.err if w.cw.err != nil else engine.Write_Error(engine.Write_Refused{why = .No_Spelling})
			if ioe, is_io := err.(io.Error); is_io {
				sh.osink.failed, sh.osink.io_err = true, ioe
				return .Stopped
			}
			w.err_msg = write_error_string(err, w.alloc)
			return .Write_Error
		}
		return .None
	}
	if allow_tabular && cfg.to_non_json {
		if cfg.one_doc && sync.atomic_load(&cfg.docs_emitted) >= 1 {
			w.err_msg = fmt.aprintf("--to %s writes one document: the filter gave a second output; collect the outputs into one value with [...]", cfg.to_name, allocator = w.alloc)
			return .Write_Error
		}
		e, _ := engine.entry_of_spec(cfg.to_spec)
		clear(&w.scratch)
		ew := Emit_Writer{emit = emit}
		if e.family == .Yaml && sync.atomic_load(&cfg.docs_emitted) >= 1 {
			sep := "---\n"
			if _, werr := io.write(emit_writer_io(&ew), transmute([]u8)sep); werr != .None { return .Stopped }
		}
		ok, emsg := write_value_as_format(&w.h, v, cfg.to_spec, cfg.write_opts, &w.scratch, emit_writer_io(&ew), int(sh.budget.depth), w.alloc)
		if !ok {
			if w.h.tainted { delete(emsg, w.alloc); return .Tainted }
			if ew.stopped { delete(emsg, w.alloc); return .Stopped }
			w.err_msg = emsg
			return .Write_Error
		}
		if !e.binary && (!ew.wrote_any || ew.last_byte != '\n') {
			nl := [1]u8{'\n'}
			if _, werr := io.write(emit_writer_io(&ew), nl[:]); werr != .None { return .Stopped }
		}
		if !emit_writer_flush(&ew) { return .Stopped }
		if cfg.one_doc || e.family == .Yaml { _ = sync.atomic_add(&cfg.docs_emitted, 1) }
		return .None
	}
	prefix: []u8
	if (sh.where_mode || sh.each_join_label != "") && allow_tabular {
		strings.builder_reset(&w.where_sb)
		if sh.each_join_label != "" {
			if cfg.color {
				strings.write_string(&w.where_sb, "\e[35m")
				strings.write_string(&w.where_sb, sh.each_join_label)
				strings.write_string(&w.where_sb, "\e[0m:")
			} else {
				strings.write_string(&w.where_sb, sh.each_join_label)
				strings.write_byte(&w.where_sb, ':')
			}
		}
		if sh.where_mode {
			if pl, pok := query.value_place(&w.h, v); pok {
				where_prefix(&w.where_sb, meta.file_path if meta.file_path != "" else w.file_name, pl)
			}
			if norm_path != "" { fmt.sbprintf(&w.where_sb, "%s ", norm_path) }
		}
		prefix = transmute([]u8)strings.to_string(w.where_sb)
	}
	st, stopped := render_value_to_emitter(&w.h, v, cfg, prefix, &w.scratch, emit, allow_tabular, &w.nul_err, &w.render_scratch)
	if stopped { return .Stopped }
	if st != .Ok {
		if w.h.tainted { return .Tainted }
		if w.nul_err {
			w.err_msg = strings.clone("Cannot dump a string containing NUL with --raw-output0 option", w.alloc)
			return .Failed
		}
		if !sh.is_jp && !sh.is_sql {
			e := query.take_error(&w.h)
			w.err_msg = jq.error_message(&w.h, &e, w.alloc)
			query.destroy_error(&w.h, &e)
		}
		return .Failed
	}
	return .None
}

@(private = "file")
finish_jq_end :: proc(w: ^Query_Worker, run_ptr: ^jq.Run, end: jq.Run_End) -> engine.Exec_Error {
	if w.h.tainted || end == .Tainted { return .Tainted }
	switch end {
	case .Done:    return .None
	case .Stopped: return .Stopped
	case .Tainted: return .Tainted
	case .Halted:
		hs := jq.run_halt(run_ptr)
		w.has_halt, w.halt_code = true, hs.code
		format_halt_message(w, hs)
		return .Halted
	case .Failed:
		e := query.take_error(&w.h)
		if e.kind == .Memory || (w.shared != nil && sync.atomic_load(&w.shared.budget_guard.exceeded) != 0) {
			query.destroy_error(&w.h, &e)
			return .No_Memory
		}
		w.err_msg = jq.error_message(&w.h, &e, w.alloc)
		query.destroy_error(&w.h, &e)
		return .Failed
	}
	return .None
}

@(private)
run_prog_on_value :: proc(w: ^Query_Worker, run_ptr: ^jq.Run, inp: query.Value, meta: engine.Record_Meta, emit: engine.Emitter, cfg: ^Render_Config, allow_tabular: bool) -> engine.Exec_Error {
	reset_worker_errs(w)
	w.jq_bridge = {w = w, meta = meta, emit = emit, cfg = cfg, allow_tabular = allow_tabular}
	defer w.jq_bridge = {}
	end := jq.run_value(run_ptr, inp, proc(d: rawptr, v: query.Value, h: ^query.Heap) -> bool {
		b := (^Jq_Bridge)(d)
		defer query.release(h, v)
		vt := query.type_of(v)
		b.w.out_count += 1
		b.w.last_falsy = (vt == .Null || vt == .False || vt == .Absent)
		if err := emit_rendered_value(b.w, v, b.meta, b.emit, b.cfg, "", b.allow_tabular); err != .None {
			b.err = err
			return false
		}
		return true
	}, &w.jq_bridge)
	if w.jq_bridge.err != .None { return w.jq_bridge.err }
	return finish_jq_end(w, run_ptr, end)
}

@(private = "file")
prepare_worker_doc :: proc(w: ^Query_Worker, doc: ^tape.Document, meta: engine.Record_Meta) -> (cur_w: ^Query_Worker, acquired: bool, err: engine.Exec_Error) {
	sh := w.shared
	cur_w = w
	if !w.is_exclusive {
		cw, ok := acquire_worker(sh)
		if !ok { return nil, false, .No_Memory }
		cw.file_name = meta.file_path if meta.file_path != "" else w.file_name
		cur_w, acquired = cw, true
	}
	cur_w.hook_ctx.file_path = meta.file_path if meta.file_path != "" else cur_w.file_name
	if cur_w.has_pipe_line {
		// Streaming stdin already populated `cur_w.hook_ctx.line_number`.
	} else if len(cur_w.cur_src) > 0 && cur_w == sh.serial_worker {
		cur_w.hook_ctx.line_number = compute_input_line_number(cur_w.cur_src, meta.hi, cur_w.cur_src_last_nl, &cur_w.line_scan_pos, &cur_w.line_scan_nl)
	} else if len(meta.raw_bytes) > 0 {
		// Fallback when evaluating an isolated record slice without parent source context.
		cur_w.hook_ctx.line_number = i64(meta.record_index) + 1
	} else if doc != nil && len(doc.src) > 0 {
		last_nl := bytes.last_index_byte(doc.src, '\n')
		pos, nl := u64(0), i64(0)
		cur_w.hook_ctx.line_number = compute_input_line_number(doc.src, u64(len(doc.src)), last_nl, &pos, &nl)
	} else {
		cur_w.hook_ctx.line_number = 0
	}
	cur_w.h.tainted = false
	query.clear_error(&cur_w.h)
	reset_worker_errs(cur_w)
	if doc != nil && len(doc.nodes) > 0 && sh.xml_schema_desc != nil && doc.format != nil && doc.format.options == .Xml {
		if nerr := engine.apply_xml_arrays(doc, .Schema, sh.xml_schema_desc, cur_w.alloc); nerr != nil {
			cur_w.err_msg = strings.clone("XML array normalization failed", cur_w.alloc)
			return cur_w, acquired, .Failed
		}
	}
	return cur_w, acquired, .None
}

@(private = "file")
finish_direct_tab_if_active :: proc(sh: ^Shared_Query_State, cur_w: ^Query_Worker, was_unwritten: bool, ee: ^engine.Exec_Error) {
	if sh.direct_tab_active && cur_w == sh.serial_worker && cur_w.tw != nil {
		tcode := finish_tab_writer(cur_w, sh.osink, sh.stderr_w, cur_w.alloc)
		if tcode != EXIT_OK && (ee^ == .None || ee^ == .Stopped) {
			ee^ = .Stopped if sh.osink.failed else .Write_Error
		} else if was_unwritten && sh.osink.total_written > sh.direct_tab_bytes && !sh.o.dsv_out.no_header {
			sh.direct_tab.suppress_next_hdr = true
		}
	}
}

@(private = "file")
record_error_line_no :: proc(cur_w: ^Query_Worker, meta: engine.Record_Meta) -> i64 {
	if cur_w.has_pipe_line {
		return cur_w.hook_ctx.line_number if cur_w.hook_ctx.line_number > 0 else i64(meta.record_index) + 1
	}
	if len(cur_w.cur_src) > 0 {
		lo := min(meta.lo, u64(len(cur_w.cur_src)))
		return 1 + count_newlines(cur_w.cur_src[:lo])
	}
	if cur_w.hook_ctx.line_number > 0 {
		return cur_w.hook_ctx.line_number
	}
	return i64(meta.record_index) + 1
}

@(private)
report_jq_record_error :: proc(sh: ^Shared_Query_State, cur_w: ^Query_Worker, meta: engine.Record_Meta, count_e: bool) {
	sync.atomic_store(&sh.had_any_err, 1)
	fdisp := meta.file_path if meta.file_path != "" else cur_w.file_name
	if fdisp == "" { fdisp = "<stdin>" }
	msg := cur_w.err_msg if cur_w.err_msg != "" else "execution failed"
	loc_num := record_error_line_no(cur_w, meta)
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
		if sh.merge.deferred_errs.allocator.procedure == nil { sh.merge.deferred_errs.allocator = sh.locked_alloc }
		append(&sh.merge.deferred_errs, Deferred_Err{key = order_key_of(meta), msg = line})
		sync.mutex_unlock(&sh.merge_lock)
	}
	merge_worker_outcome(sh, cur_w, order_key_of(meta), .None, count_e, rec_failed = true, rec_hi = meta.hi)
}

@(private = "file")
eval_jq_with :: proc(w: ^Query_Worker, use_each: bool, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
	sh := w.shared
	cur_w, acquired, perr := prepare_worker_doc(w, doc, meta)
	if cur_w == nil { return perr }
	defer if acquired { release_worker(sh, cur_w) }

	count_e := !(use_each && sh.collect_each)
	if perr != .None {
		merge_worker_outcome(sh, cur_w, order_key_of(meta), perr, count_e)
		return perr
	}
	run_ptr := &cur_w.each_run if (use_each && cur_w.has_each_run) else &cur_w.run
	cfg := &sh.compact_cfg if (use_each && sh.collect_each) else sh.cfg
	was_unwritten := sh.direct_tab_active && cur_w == sh.serial_worker && sh.osink.total_written == sh.direct_tab_bytes

	ee: engine.Exec_Error
	if len(doc.nodes) == 0 {
		ee = run_prog_on_value(cur_w, run_ptr, query.NULL, meta, emit, cfg, count_e)
	} else if !use_each && sh.needs_overlay && doc.partial == nil {
		inp, _, ost := query.overlay_from_doc(&cur_w.h, doc^, doc_owned = false)
		if ost != .Ok { return .Failed }
		_ = query.retain(inp)
		ee = run_prog_on_value(cur_w, run_ptr, inp, meta, emit, cfg, count_e)
		query.release(&cur_w.h, inp)
	} else {
		inp, st := query.document_value(&cur_w.h, doc^, owned = false)
		if st != .Ok { return .Failed }
		ee = run_prog_on_value(cur_w, run_ptr, inp, meta, emit, cfg, count_e)
	}
	finish_direct_tab_if_active(sh, cur_w, was_unwritten, &ee)
	// On jq runtime error (.Failed) for record N, report the error and continue to record N+1.
	if ee == .Failed && !use_each && !sh.is_jp {
		report_jq_record_error(sh, cur_w, meta, count_e)
		return .None
	}
	if ee == .None && count_e {
		ok_key := order_key_of(meta)
		if !cur_w.has_ok_rec || !key_lt(ok_key, cur_w.max_ok_key) {
			cur_w.has_ok_rec, cur_w.max_ok_key = true, ok_key
		}
	}
	if !((ee == .None || ee == .Stopped) && !sh.o.exit_status && !cur_w.nul_err && sync.atomic_load(&sh.had_any_err) == 0) {
		merge_worker_outcome(sh, cur_w, order_key_of(meta), ee, count_e, rec_failed = false)
	}
	return ee
}

@(private)
eval_jq_doc :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
	w := (^Query_Worker)(ctx)
	return eval_jq_with(w, false, doc, meta, emit) if w != nil else .No_Memory
}

@(private)
eval_jq_each :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
	w := (^Query_Worker)(ctx)
	return eval_jq_with(w, true, doc, meta, emit) if w != nil else .No_Memory
}

@(private)
eval_jp_value :: proc(cur_w: ^Query_Worker, inp: query.Value, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
	sh := cur_w.shared
	was_unwritten := sh.direct_tab_active && cur_w == sh.serial_worker && sh.osink.total_written == sh.direct_tab_bytes
	cur_w.jp_bridge = {w = cur_w, meta = meta, emit = emit}
	defer cur_w.jp_bridge = {}
	end := jsonpath.run_value(&cur_w.jp_run, inp, proc(d: rawptr, val: query.Value, norm_path: string) -> bool {
		b := (^Jp_Bridge)(d)
		defer query.release(&b.w.h, val)
		vt := query.type_of(val)
		b.w.out_count += 1
		b.w.last_falsy = (vt == .Null || vt == .False || vt == .Absent)
		if err := emit_rendered_value(b.w, val, b.meta, b.emit, b.w.shared.cfg, norm_path, true); err != .None {
			b.err = err
			return false
		}
		return true
	}, &cur_w.jp_bridge)
	ret := cur_w.jp_bridge.err
	if ret == .None {
		switch end {
		case .Done:
		case .Stopped:          ret = .Stopped
		case .Tainted:          ret = .Tainted
		case .Exceeded, .Failed: ret = .Failed
		}
	}
	finish_direct_tab_if_active(sh, cur_w, was_unwritten, &ret)
	if ret == .None {
		ok_key := order_key_of(meta)
		if !cur_w.has_ok_rec || !key_lt(ok_key, cur_w.max_ok_key) {
			cur_w.has_ok_rec, cur_w.max_ok_key = true, ok_key
		}
	}
	if !((ret == .None || ret == .Stopped) && !sh.o.exit_status && !cur_w.nul_err && sync.atomic_load(&sh.had_any_err) == 0) {
		merge_worker_outcome(sh, cur_w, order_key_of(meta), ret, true)
	}
	return ret
}

@(private)
eval_jp_doc :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
	w := (^Query_Worker)(ctx)
	if w == nil { return .No_Memory }
	sh := w.shared
	cur_w, acquired, perr := prepare_worker_doc(w, doc, meta)
	if cur_w == nil { return perr }
	defer if acquired { release_worker(sh, cur_w) }
	if perr != .None {
		merge_worker_outcome(sh, cur_w, order_key_of(meta), perr, true)
		return perr
	}
	inp, st := query.document_value(&cur_w.h, doc^, owned = false)
	if st != .Ok { return .Failed }
	defer query.release(&cur_w.h, inp)
	return eval_jp_value(cur_w, inp, meta, emit)
}

@(private = "file")
sql_bridge_sink :: proc(d: rawptr, val: query.Value) -> bool {
	b := (^Sql_Bridge)(d)
	defer query.release(&b.w.h, val)
	vt := query.type_of(val)
	b.w.out_count += 1
	b.w.last_falsy = (vt == .Null || vt == .False || vt == .Absent)
	if err := emit_rendered_value(b.w, val, b.meta, b.emit, b.w.shared.cfg, "", true); err != .None {
		b.err = err
		return false
	}
	return true
}

@(private = "file")
finish_sql_run_end :: proc(cur_w: ^Query_Worker, end: sql.Run_End, bridge_err: engine.Exec_Error) -> engine.Exec_Error {
	if bridge_err != .None {
		return bridge_err
	}
	switch end {
	case .Done:
		return .None
	case .Stopped:
		return .Stopped
	case .Tainted:
		// Only reset pipeline state on single-document whole-file reruns (`sql_reset_on_taint`);
		// framed record reruns retry just the single tainted record without wiping prior rows.
		if cur_w.sql_reset_on_taint && cur_w.shared != nil && cur_w.shared.sql_prog != nil && cur_w.shared.sql_prog.exec_mode == .Pipeline {
			sql.run_destroy(&cur_w.sql_run)
			if iend := sql.run_init(&cur_w.sql_run, cur_w.shared.sql_prog, &cur_w.h, cur_w.sql_aux, {
				budget       = cur_w.shared.budget,
				params       = cur_w.sql_params,
				shared_joins = cur_w.shared.sql_shared_joins,
				embed_host   = &cur_w.embed_host,
			}); iend != .Done {
				if cur_w.shared != nil && sync.atomic_load(&cur_w.shared.budget_guard.exceeded) != 0 {
					return .No_Memory
				}
				if cur_w.err_msg != "" { delete(cur_w.err_msg, cur_w.alloc) }
				msg := sql.run_error_message(&cur_w.sql_run)
				cur_w.err_msg = strings.clone(msg if msg != "" else "SQL pipeline reset failed", cur_w.alloc)
				sql.run_destroy(&cur_w.sql_run)
				return .No_Memory if iend == .Exceeded else .Failed
			}
		}
		return .Tainted
	case .Exceeded:
		if cur_w.shared != nil && sync.atomic_load(&cur_w.shared.budget_guard.exceeded) != 0 {
			return .No_Memory
		}
		if cur_w.err_msg != "" { delete(cur_w.err_msg, cur_w.alloc) }
		msg := sql.run_error_message(&cur_w.sql_run)
		cur_w.err_msg = strings.clone(msg if msg != "" else "SQL budget exceeded", cur_w.alloc)
		return .Failed
	case .Failed:
		if cur_w.err_msg != "" { delete(cur_w.err_msg, cur_w.alloc) }
		msg := sql.run_error_message(&cur_w.sql_run)
		cur_w.err_msg = strings.clone(msg if msg != "" else "SQL runtime error", cur_w.alloc)
		return .Failed
	}
	return .None
}

@(private)
eval_sql_value :: proc(cur_w: ^Query_Worker, inp: query.Value, is_framed: bool, meta: engine.Record_Meta, emit: engine.Emitter, as_row := false) -> engine.Exec_Error {
	sh := cur_w.shared
	was_unwritten := sh.direct_tab_active && cur_w == sh.serial_worker && sh.osink.total_written == sh.direct_tab_bytes
	cur_w.sql_bridge = {w = cur_w, meta = meta, emit = emit}
	defer cur_w.sql_bridge = {}
	end := sql.run_row(&cur_w.sql_run, inp, sql_bridge_sink, &cur_w.sql_bridge) if as_row else sql.run_doc(&cur_w.sql_run, inp, is_framed, sql_bridge_sink, &cur_w.sql_bridge)
	ret := finish_sql_run_end(cur_w, end, cur_w.sql_bridge.err)
	finish_direct_tab_if_active(sh, cur_w, was_unwritten, &ret)
	if ret == .None {
		ok_key := order_key_of(meta)
		if !cur_w.has_ok_rec || !key_lt(ok_key, cur_w.max_ok_key) {
			cur_w.has_ok_rec, cur_w.max_ok_key = true, ok_key
		}
	}
	if !((ret == .None || ret == .Stopped) && !sh.o.exit_status && !cur_w.nul_err && sync.atomic_load(&sh.had_any_err) == 0) {
		merge_worker_outcome(sh, cur_w, order_key_of(meta), ret, true)
	}
	return ret
}

@(private = "file")
sql_doc_input :: proc(h: ^query.Heap, doc: ^tape.Document, prog: ^sql.Program) -> (inp: query.Value, err: engine.Exec_Error) {
	if doc == nil || len(doc.nodes) == 0 {
		return query.NULL, .None
	}
	// Deferred markup/facts pipelines (e.g., `WITH x AS (SELECT * FROM ~css('li')) ...`)
	// run `~css` during `run_finish`, after `engine.execute` frees `doc` and `Input_View`
	// frees `src`, so clone the document with `.Owns_Src` into `h`.
	if prog != nil && prog.exec_mode == .Pipeline && (prog.uses_facts || prog.plan.main.facts || prog.doc_plan.main.facts) {
		tmp := doc^
		tmp.flags -= {.Borrowed}
		tmp.flags += {.Owns_Src}
		cloned, cerr := tape.clone_document(&tmp, query.heap_allocator(h))
		if cerr != nil {
			return query.NULL, .No_Memory
		}
		v, st := query.document_value(h, cloned, owned = true)
		if st != .Ok {
			tape.destroy_document(&cloned)
			return query.NULL, .No_Memory if h.err.kind == .Memory else .Failed
		}
		return v, .None
	}
	v, st := query.document_value(h, doc^, owned = false)
	if st != .Ok {
		return query.NULL, .No_Memory if h.err.kind == .Memory else .Failed
	}
	return v, .None
}

@(private)
eval_sql_doc :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
	w := (^Query_Worker)(ctx)
	if w == nil { return .No_Memory }
	sh := w.shared
	cur_w, acquired, perr := prepare_worker_doc(w, doc, meta)
	if cur_w == nil { return perr }
	defer if acquired { release_worker(sh, cur_w) }
	if perr != .None {
		merge_worker_outcome(sh, cur_w, order_key_of(meta), perr, true)
		return perr
	}
	inp, ierr := sql_doc_input(&cur_w.h, doc, sh.sql_prog)
	if ierr != .None { return ierr }
	defer query.release(&cur_w.h, inp)
	return eval_sql_value(cur_w, inp, cur_w.sql_framed, meta, emit)
}

@(private)
eval_sql_each :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
	w := (^Query_Worker)(ctx)
	if w == nil { return .No_Memory }
	sh := w.shared
	cur_w, acquired, perr := prepare_worker_doc(w, doc, meta)
	if cur_w == nil { return perr }
	defer if acquired { release_worker(sh, cur_w) }
	if perr != .None {
		merge_worker_outcome(sh, cur_w, order_key_of(meta), perr, true)
		return perr
	}
	inp, ierr := sql_doc_input(&cur_w.h, doc, sh.sql_prog)
	if ierr != .None { return ierr }
	defer query.release(&cur_w.h, inp)
	return eval_sql_value(cur_w, inp, true, meta, emit, as_row = true)
}

@(private)
eval_sql_pred :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta) -> (matched: bool, err: engine.Exec_Error) {
	sh := (^Shared_Query_State)(ctx)
	if sh == nil || sh.sql_prog == nil { return false, .Unsupported }
	w, ok := acquire_worker(sh)
	if !ok { return false, .No_Memory }
	defer release_worker(sh, w)
	_, _, perr := prepare_worker_doc(w, doc, meta)
	if perr != .None {
		merge_worker_outcome(sh, w, order_key_of(meta), perr, false)
		return false, perr
	}
	inp := query.NULL
	if len(doc.nodes) > 0 {
		st: query.Status
		inp, st = query.document_value(&w.h, doc^, owned = false)
		if st != .Ok { return false, .Failed }
	}
	defer query.release(&w.h, inp)
	m, end := sql.eval_where(sh.sql_prog, &w.h, inp, {
		budget     = sh.budget,
		params     = w.sql_params,
		embed_host = &w.embed_host,
	})
	if end == .Done {
		return m, .None
	}
	ee := finish_sql_run_end(w, end, .None)
	merge_worker_outcome(sh, w, order_key_of(meta), ee, false)
	return false, ee
}

@(private)
finish_sql_pipeline :: proc(w: ^Query_Worker, emit: engine.Emitter) -> engine.Exec_Error {
	if w == nil || w.shared == nil || !w.shared.is_sql || w.shared.sql_prog.exec_mode != .Pipeline {
		return .None
	}
	sh := w.shared
	reset_worker_errs(w)
	end_meta := engine.Record_Meta{file_index = max(int), lo = max(u64), record_index = max(u64), file_path = w.file_name}
	w.sql_bridge = {w = w, meta = end_meta, emit = emit}
	defer w.sql_bridge = {}
	end := sql.run_finish(&w.sql_run, sql_bridge_sink, &w.sql_bridge)
	ret := finish_sql_run_end(w, end, w.sql_bridge.err)
	merge_worker_outcome(sh, w, order_key_of(end_meta), ret, true)
	return ret
}

@(private)
eval_jq_each_count :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta) -> (count: u64, err: engine.Exec_Error) {
	w := (^Query_Worker)(ctx)
	if w == nil { return 0, .No_Memory }
	sh := w.shared
	cur_w, acquired, perr := prepare_worker_doc(w, doc, meta)
	if cur_w == nil { return 0, perr }
	defer if acquired { release_worker(sh, cur_w) }
	if perr != .None {
		merge_worker_outcome(sh, cur_w, order_key_of(meta), perr, false)
		return 0, perr
	}
	inp := query.NULL
	if len(doc.nodes) > 0 {
		st: query.Status
		inp, st = query.document_value(&cur_w.h, doc^, owned = false)
		if st != .Ok { return 0, .Failed }
	}
	run_ptr := &cur_w.each_run if cur_w.has_each_run else &cur_w.run
	cnt, end := jq.run_count(run_ptr, inp)
	ee := finish_jq_end(cur_w, run_ptr, end)
	if ee != .None {
		merge_worker_outcome(sh, cur_w, order_key_of(meta), ee, false)
		return 0, ee
	}
	return cnt, .None
}

@(private)
emit_jq_spine_length :: proc(ctx: rawptr, total: u64, emit: engine.Emitter) -> engine.Exec_Error {
	pw := (^Query_Worker)(ctx)
	if pw == nil || pw.shared == nil { return .No_Memory }
	sh := pw.shared
	cur_w, acquired, perr := prepare_worker_doc(pw, nil, {file_path = pw.file_name})
	if cur_w == nil { return perr }
	defer if acquired { release_worker(sh, cur_w) }
	cur_w.out_count = 1
	val := query.int_value(i64(total)) if total <= u64(max(i64)) else query.double_value(f64(total))
	ee := emit_rendered_value(cur_w, val, {file_path = pw.file_name}, emit, sh.cfg)
	if !((ee == .None || ee == .Stopped) && !sh.o.exit_status && !cur_w.nul_err) {
		merge_worker_outcome(sh, cur_w, {file_idx = max(int), lo = max(u64), rec_idx = max(u64)}, ee, true)
	}
	return ee
}

@(private)
eval_jq_pred :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta) -> (matched: bool, err: engine.Exec_Error) {
	sh := (^Shared_Query_State)(ctx)
	if sh == nil || sh.pred_prog == nil { return false, .Unsupported }
	w, ok := acquire_worker(sh)
	if !ok { return false, .No_Memory }
	defer release_worker(sh, w)
	_, _, perr := prepare_worker_doc(w, doc, meta)
	if perr != .None {
		merge_worker_outcome(sh, w, order_key_of(meta), perr, false)
		return false, perr
	}
	inp, st := query.document_value(&w.h, doc^, owned = false)
	if st != .Ok { return false, .Failed }
	Pred_State :: struct { matched: bool }
	ps := Pred_State{}
	end := jq.run_value(&w.pred_run, inp, proc(d: rawptr, v: query.Value, h: ^query.Heap) -> bool {
		p := (^Pred_State)(d)
		defer query.release(h, v)
		vt := query.type_of(v)
		if vt != .Null && vt != .False && vt != .Absent { p.matched = true }
		return !p.matched
	}, &ps)
	ee := finish_jq_end(w, &w.pred_run, end)
	if ee == .None || ee == .Stopped {
		if sync.atomic_load(&sh.had_any_err) != 0 {
			merge_worker_outcome(sh, w, order_key_of(meta), .None, true, rec_failed = false, rec_hi = meta.hi)
		}
		return ps.matched, .None
	}
	if ee == .Failed && !sh.is_jp {
		report_jq_record_error(sh, w, meta, true)
		return false, .None
	}
	merge_worker_outcome(sh, w, order_key_of(meta), ee, false)
	return false, ee
}

@(private)
eval_spine_collect :: proc(ctx: rawptr, _: ^tape.Document, item_outputs: [][]u8, emit: engine.Emitter) -> engine.Exec_Error {
	pw := (^Query_Worker)(ctx)
	if pw == nil || pw.shared == nil || pw.shared.tail_prog == nil { return .Failed }
	sh := pw.shared
	balloc := sh.budget_alloc if sh.budget_alloc.procedure != nil else sh.locked_alloc
	ab := strings.builder_make(balloc)
	defer strings.builder_destroy(&ab)
	if _, werr := strings.write_byte(&ab, '['); werr != .None { return .No_Memory }
	for item, idx in item_outputs {
		if idx > 0 {
			if _, werr := strings.write_byte(&ab, ','); werr != .None { return .No_Memory }
		}
		if _, werr := strings.write_bytes(&ab, item); werr != .None { return .No_Memory }
	}
	if _, werr := strings.write_byte(&ab, ']'); werr != .None { return .No_Memory }
	ro := tape.Options{budget = sh.budget}
	if sh.budget.memory > 0 { ro.scratch = balloc }
	adoc, berr := engine.build(transmute([]u8)strings.to_string(ab), engine.spec_of_id(.Json), ro, balloc)
	if berr != nil {
		sync.mutex_lock(&sh.merge_lock)
		if sh.merge.read_err == nil { sh.merge.read_err = berr }
		sync.mutex_unlock(&sh.merge_lock)
		if sync.atomic_load(&sh.budget_guard.exceeded) != 0 { return .No_Memory }
		if _, is_a := berr.(runtime.Allocator_Error); is_a { return .No_Memory }
		if ex, is_ex := berr.(tape.Exceeded); is_ex && ex.kind == .Memory { return .No_Memory }
		return .Read_Error
	}
	defer tape.destroy_document(&adoc)

	w, ok := acquire_worker(sh)
	if !ok { return .No_Memory }
	defer { w.tw, w.tw_alloc, w.tw_stage, w.rtw, w.cw = nil, {}, nil, nil, nil; release_worker(sh, w) }
	w.file_name, w.hook_ctx.file_path = pw.file_name, pw.file_name
	w.h.tainted = false
	query.clear_error(&w.h)
	w.tw, w.tw_alloc, w.tw_stage, w.rtw, w.cw = pw.tw, pw.tw_alloc, pw.tw_stage, pw.rtw, pw.cw

	tail_run: jq.Run
	jq.run_init(&tail_run, sh.tail_prog, &w.h, w.globals, &w.hooks, jq.Run_Options{
		steps      = int(min(sh.budget.steps, u64(max(int)))),
		embed_vars = w.jq_embed_aux,
	})
	defer jq.run_destroy(&tail_run)
	inp, st := query.document_value(&w.h, adoc, owned = false)
	if st != .Ok { return .Failed }
	ee := run_prog_on_value(w, &tail_run, inp, {file_path = pw.file_name}, emit, sh.cfg, true)
	merge_worker_outcome(sh, w, {file_idx = max(int), lo = max(u64), rec_idx = max(u64)}, ee, true)
	return ee
}
