package cli

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:io"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "stury:engine"
import "stury:host"
import "stury:jq"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:stury"

// ---- `input` / `inputs` Hook Cursor ----

@(private = "file")
hook_ctx_close_file :: proc(hc: ^Hook_Ctx) {
	if hc.recs_open { rec_loop_close(&hc.rec_loop); hc.recs_open = false }
	if hc.stream_open { byte_stream_close(&hc.raw_stream); hc.stream_open = false }
	if hc.json_streamer_open { json_streamer_destroy(&hc.json_streamer); hc.json_streamer_open = false }
	if hc.dsv_header != nil { delete(hc.dsv_header, hc.alloc); hc.dsv_header = nil }
	input_view_release(&hc.file_view)
	hc.file_buf, hc.single_done, hc.pipe_json = nil, false, false
}

@(private)
hook_ctx_close :: proc(hc: ^Hook_Ctx) {
	hook_ctx_close_file(hc)
	delete(hc.pipe_buf)
	hc.pipe_buf = nil
	delete(hc.pending_raw)
	hc.pending_raw = nil
	if hc.open_err_msg != "" { delete(hc.open_err_msg, hc.alloc); hc.open_err_msg = "" }
	if hc.stream_heap != nil {
		for i := hc.stream_idx; i < len(hc.stream_events); i += 1 { query.release(hc.stream_heap, hc.stream_events[i]) }
	}
	delete(hc.stream_events)
	hc.stream_events, hc.stream_idx, hc.stream_heap = nil, 0, nil
}

@(private = "file")
hook_raise_msg :: proc(h: ^query.Heap, msg: string) {
	if h == nil { return }
	text := msg if msg != "" else "parse error"
	if sv, st := query.text_value(h, text); st == .Ok {
		_ = query.fail(h, .Raised, .None, sv)
		query.release(h, sv)
	} else {
		_ = query.fail(h, .Memory, .None)
	}
}

@(private = "file")
format_tape_err_for_jq :: proc(
	buf: []u8,
	err: tape.Error,
	src: []u8,
	sp: engine.Spec,
	place_src: []u8 = nil,
	place_off: u64 = 0,
	line_offset: i64 = 0,
	col_offset: i64 = 0,
) -> string {
	err_buf: [512]u8
	note_buf: [1024]u8
	psrc := place_src if len(place_src) > 0 else src
	msg_src := src if len(src) > 0 else psrc
	e, _ := engine.entry_of_spec(sp)
	at, sent, _, has_place := tape_error_parts(msg_src, err, sp, &err_buf, &note_buf)
	if has_place && !e.binary && len(psrc) > 0 {
		pl := tape.offset_place(psrc, nil, min(place_off + at, u64(len(psrc))))
		line := i64(pl.line) + line_offset
		col := i64(pl.col) + (col_offset if pl.line == 1 else 0)
		return fmt.bprintf(buf, "%s at line %d, column %d", sent, line, col)
	}
	msg := tape.error_message(err_buf[:], err, msg_src, e.format)
	return fmt.bprintf(buf, "%s", msg if msg != "" else "parse error")
}

@(private = "file")
hook_raise_tape_err :: proc(
	h: ^query.Heap,
	err: tape.Error,
	src: []u8,
	sp: engine.Spec,
	place_src: []u8 = nil,
	place_off: u64 = 0,
	line_offset: i64 = 0,
	col_offset: i64 = 0,
) {
	if h == nil { return }
	msg_buf: [640]u8
	msg := format_tape_err_for_jq(msg_buf[:], err, src, sp, place_src, place_off, line_offset, col_offset)
	hook_raise_msg(h, msg)
}

@(private = "file")
make_stream_err_val :: proc(h: ^query.Heap, err: tape.Error, src: []u8, fmt_ptr: ^tape.Format) -> (query.Value, bool) {
	if h == nil { return query.NULL, false }
	buf: [256]u8
	arr, st := query.make_array(h, 2)
	if st != .Ok { return query.NULL, false }
	s, s1 := query.text_value(h, tape.error_message(buf[:], err, src, fmt_ptr))
	empty, s2 := query.make_array(h, 0)
	if s1 != .Ok || s2 != .Ok {
		query.release(h, s); query.release(h, empty); query.release(h, arr)
		return query.NULL, false
	}
	_ = query.append_owned(h, &arr, s)
	_ = query.append_owned(h, &arr, empty)
	return arr, true
}

@(private = "file")
hook_enqueue_stream_err :: proc(hc: ^Hook_Ctx, h: ^query.Heap, err: tape.Error, src: []u8, fmt_ptr: ^tape.Format) {
	if arr, ok := make_stream_err_val(h, err, src, fmt_ptr); ok {
		if hc.stream_events.allocator.procedure == nil { hc.stream_events.allocator = hc.alloc }
		append(&hc.stream_events, arr)
		hc.stream_heap = h
	}
}

@(private = "file")
hook_enqueue_stream_doc :: proc(hc: ^Hook_Ctx, h: ^query.Heap, dv: query.Value) -> bool {
	if hc.stream_prog == nil { query.release(h, dv); return false }
	if hc.stream_events.allocator.procedure == nil { hc.stream_events.allocator = hc.alloc }
	hc.stream_heap = h
	srun: jq.Run
	jq.run_init(&srun, hc.stream_prog, h, nil)
	defer jq.run_destroy(&srun)
	return jq.run_value(&srun, dv, proc(d: rawptr, v: query.Value, hh: ^query.Heap) -> bool {
		if _, aerr := append(&(^Hook_Ctx)(d).stream_events, v); aerr != nil {
			query.release(hh, v)
			return false
		}
		return true
	}, hc) == .Done
}

@(private = "file")
open_query_byte_stream :: proc(p: string, stdin_override: Maybe([]u8), osink: ^Out_Stream, stderr_w: io.Writer, alloc: runtime.Allocator) -> (bs: Byte_Stream, ok: bool) {
	bs, ok = byte_stream_open(p, stdin_override, stderr_w, alloc)
	if ok && p == "-" && stdin_override == nil && !stdin_is_regular(alloc) {
		bs.flush_before_read = osink
	}
	return bs, ok
}

@(private = "file")
open_json_streamer :: proc(js: ^Json_Streamer, o: ^Options, p, disp: string, fr: engine.Framing, stdin_override: Maybe([]u8), osink: ^Out_Stream, stderr_w: io.Writer, alloc: runtime.Allocator) -> (ok: bool, data_err: bool) {
	bs, bok := open_query_byte_stream(p, stdin_override, osink, stderr_w, alloc)
	if !bok { return false, false }
	dok, comp_err := byte_stream_decompress_if_needed(&bs, disp, o.budget.memory, stderr_w, false, p)
	if !dok {
		byte_stream_close(&bs)
		return false, comp_err
	}
	json_streamer_init(js, bs, disp, o.seq || fr == .Seq, o.stream_errors, o.skip_bad, int(o.budget.depth), alloc)
	return true, false
}

@(private)
make_sanitized_text_val :: proc(h: ^query.Heap, raw: []u8, alloc: runtime.Allocator) -> (query.Value, query.Status) {
	safe_s, safe_own := sanitize_utf8_text(raw, alloc)
	v, st := query.text_value(h, safe_s)
	if safe_own { delete(safe_s, alloc) }
	return v, st
}

@(private)
adjust_dsv_hdr_err :: proc "contextless" (err: tape.Error, hdr_len: u64) -> (adj: tape.Error, in_row: bool) {
	if f, is_f := err.(tape.Fault); is_f && f.at != tape.NO_BYTE {
		if f.at < hdr_len { return err, false }
		f.at -= hdr_len
		return f, true
	}
	if ex, is_ex := err.(tape.Exceeded); is_ex && ex.at != tape.NO_BYTE {
		if ex.at < hdr_len { return err, false }
		ex.at -= hdr_len
		return ex, true
	}
	return err, true
}

@(private)
take_first_row :: proc(h: ^query.Heap, arr: query.Value) -> (elem: query.Value, ok: bool) {
	defer query.release(h, arr)
	c, cs := query.cursor_open(h, arr)
	if cs != .Ok { return query.ABSENT, false }
	ck, v, more, ns := query.cursor_next(h, &c)
	query.cursor_close(&c)
	query.release(h, ck)
	if ns != .Ok || !more {
		query.release(h, v)
		return query.ABSENT, false
	}
	return v, true
}

@(private = "file")
hook_open_next_file :: proc(hc: ^Hook_Ctx) -> bool {
	if hc.open_err_msg != "" { delete(hc.open_err_msg, hc.alloc); hc.open_err_msg = "" }
	for hc.file_idx < len(hc.paths) {
		p := hc.paths[hc.file_idx]
		hc.file_idx += 1
		if walk_report_unlisted(hc.o, p, hc.stderr_w) {
			hc.has_open_err = true
			continue
		}
		disp := "<stdin>" if p == "-" else p
		sp, fr := detect_file_spec(hc.o, p, hc.alloc)
		e, _ := engine.entry_of_spec(sp)
		if hc.raw_lines {
			bs, ok := open_query_byte_stream(p, hc.stdin_override, hc.osink, hc.stderr_w, hc.alloc)
			if !ok { hc.has_open_err = true; continue }
			dok, comp_err := byte_stream_decompress_if_needed(&bs, disp, hc.o.budget.memory, hc.stderr_w, false, p)
			if !dok {
				byte_stream_close(&bs)
				if comp_err {
					hc.has_data_err = true
					hc.open_err_msg = strings.clone("compressed input error", hc.alloc)
					return false
				}
				hc.has_open_err = true
				continue
			}
			hc.raw_stream, hc.stream_open, hc.file_path, hc.line_number, hc.cur_spec, hc.cur_framing = bs, true, disp, 0, sp, fr
			return true
		}
		if hc.o.stream && e.id == .Json {
			jok, jdata_err := open_json_streamer(&hc.json_streamer, hc.o, p, disp, fr, hc.stdin_override, hc.osink, hc.stderr_w, hc.alloc)
			if !jok {
				if jdata_err {
					hc.has_data_err = true
					hc.open_err_msg = strings.clone("compressed input error", hc.alloc)
					return false
				}
				hc.has_open_err = true
				continue
			}
			hc.json_streamer_open = true
			hc.file_path, hc.line_number, hc.cur_spec, hc.cur_framing, hc.cur_tabular = disp, 0, sp, fr, false
			return true
		}
		if p == "-" && hc.stdin_override == nil && !stdin_is_regular(hc.alloc) && e.id == .Json && fr != .Seq && !hc.o.stream {
			bs, ok := byte_stream_open(p, nil, hc.stderr_w, hc.alloc)
			if !ok { hc.has_open_err = true; continue }
			bs.flush_before_read = hc.osink
			dok, comp_err := byte_stream_decompress_if_needed(&bs, disp, hc.o.budget.memory, hc.stderr_w, false, p)
			if !dok {
				byte_stream_close(&bs)
				if comp_err {
					hc.has_data_err = true
					hc.open_err_msg = strings.clone("compressed input error", hc.alloc)
					return false
				}
				hc.has_open_err = true
				continue
			}
			_ = byte_stream_strip_leading_bom(&bs)
			if hc.pipe_buf.allocator.procedure == nil { hc.pipe_buf = make([dynamic]u8, 0, 1024, hc.alloc) }
			hc.raw_stream, hc.stream_open, hc.pipe_json, hc.pipe_lines_prev, hc.pipe_col_prev = bs, true, true, 0, 0
			hc.file_path, hc.line_number, hc.cur_spec, hc.cur_framing, hc.cur_tabular = disp, 0, sp, fr, false
			return true
		}
		v, ok := read_input_view(p, hc.stdin_override, hc.stderr_w, hc.alloc, max_memory = hc.o.budget.memory, is_binary = entry_skips_magic_decomp(e))
		if !ok {
			if v.data_err {
				hc.has_data_err = true
				hc.open_err_msg = strings.clone("compressed input error", hc.alloc)
				return false
			}
			hc.has_open_err = true
			continue
		}
		buf := v.data
		hc.file_view, hc.file_buf, hc.file_path, hc.line_number, hc.cur_spec, hc.cur_framing, hc.cur_tabular, hc.single_done = v, buf, disp, 0, sp, fr, e.tabular, false
		hc.file_last_nl = bytes.last_index_byte(buf, '\n')
		hc.file_scan_pos, hc.file_scan_nl = 0, 0
		if promoted := promote_single_framing(e, fr); promoted != fr { fr, hc.cur_framing = promoted, promoted }
		if _, framed := engine.to_tape_framing(fr); framed && .Columnar_Buffered_Write not_in e.caps {
			serr_mode := hc.o.stream && hc.o.stream_errors
			rec_err_w := io.Writer{} if (serr_mode || hc.quiet_parse_err) else hc.stderr_w
			it, iok := rec_loop_open(buf, sp, fr, read_opts_of(hc.o, sp, hc.runner), hc.o.skip_bad || (fr == .Seq && !serr_mode), disp, rec_err_w, hc.alloc)
			if !iok {
				if serr_mode { hook_enqueue_stream_err(hc, hc.stream_heap, it.open_err, buf, e.format); hook_ctx_close_file(hc); return true }
				msg_buf: [640]u8
				hc.open_err_msg = strings.clone(format_tape_err_for_jq(msg_buf[:], it.open_err, buf, sp), hc.alloc)
				hook_ctx_close_file(hc)
				return false
			}
			hc.rec_loop, hc.recs_open = it, true
			if e.tabular && it.recs != nil && it.recs.pos > 0 && !hc.o.dsv_in.no_header {
				hc.dsv_header = slice.clone(buf[:it.recs.pos], hc.alloc)
			}
		}
		return true
	}
	return false
}

@(private)
hook_next_input :: proc(hc: ^Hook_Ctx, h: ^query.Heap) -> (query.Value, bool, query.Status) {
	if hc.slurp_inputs {
		if hc.slurp_done { return query.ABSENT, false, .Ok }
		hc.slurp_done = true
		if hc.raw_lines {
			sb := strings.builder_make(hc.alloc)
			defer strings.builder_destroy(&sb)
			for p in hc.paths {
				if walk_report_unlisted(hc.o, p, hc.stderr_w) {
					hc.has_open_err = true
					continue
				}
				disp := "<stdin>" if p == "-" else p
				v, rok := read_input_view(p, hc.stdin_override, hc.stderr_w, hc.alloc, max_memory = hc.o.budget.memory)
				if !rok {
					if v.data_err {
						hc.has_data_err = true
						hook_raise_msg(h, "compressed input error")
						return query.NULL, true, .Error
					}
					hc.has_open_err = true
					continue
				}
				hc.file_path = disp
				hc.line_number = count_newlines(v.data)
				_, _ = io.write(strings.to_writer(&sb), v.data)
				input_view_release(&v)
			}
			v, st := make_sanitized_text_val(h, transmute([]u8)strings.to_string(sb), hc.alloc)
			return v, true, st
		}
		arr, ast := query.make_array(h, 8)
		if ast != .Ok { return query.NULL, true, ast }
		hc.slurp_inputs = false
		defer hc.slurp_inputs = true
		for {
			item, more, ist := hook_next_input(hc, h)
			if ist != .Ok {
				query.release(h, arr)
				return query.NULL, true, ist
			}
			if !more { break }
			if query.append_owned(h, &arr, item) != .Ok {
				query.release(h, arr)
				return query.NULL, true, .Error
			}
		}
		return arr, true, .Ok
	}

	serr_mode := hc.o.stream && hc.o.stream_errors
	err_w := io.Writer{} if hc.quiet_parse_err else hc.stderr_w
	for {
		if hc.stream_idx < len(hc.stream_events) {
			ev := hc.stream_events[hc.stream_idx]
			hc.stream_idx += 1
			if hc.stream_idx >= len(hc.stream_events) { clear(&hc.stream_events); hc.stream_idx = 0 }
			return ev, true, .Ok
		}
		if hc.raw_lines {
			for {
				if !hc.stream_open {
					if !hook_open_next_file(hc) {
						if hc.open_err_msg != "" {
							hook_raise_msg(h, hc.open_err_msg)
							return query.NULL, true, .Error
						}
						if len(hc.pending_raw) > 0 {
							hc.file_path, hc.line_number = hc.pending_raw_file, hc.pending_raw_line
							v, st := make_sanitized_text_val(h, hc.pending_raw[:], hc.alloc)
							clear(&hc.pending_raw)
							return v, true, st
						}
						return query.ABSENT, false, .Ok
					}
				}
				line: string
				has, had_nl, err := byte_stream_next_raw_line(&hc.raw_stream, &line)
				if err != nil {
					raw_p := hc.paths[hc.file_idx - 1] if hc.file_idx > 0 && hc.file_idx <= len(hc.paths) else hc.file_path
					emsg := format_os_error(err)
					if err_w.procedure != nil {
						fmt.wprintf(err_w, "stury: error: Could not read %s: %s\n", raw_p, emsg)
					}
					hc.has_open_err = true
					hook_raise_msg(h, emsg)
					hook_ctx_close_file(hc)
					return query.NULL, true, .Error
				}
				if !has { hook_ctx_close_file(hc); continue }
				if !had_nl && hc.file_idx < len(hc.paths) {
					if hc.pending_raw.allocator.procedure == nil { hc.pending_raw.allocator = hc.alloc }
					append(&hc.pending_raw, line)
					hc.pending_raw_file, hc.pending_raw_line = hc.file_path, hc.line_number
					continue
				}
				if had_nl { hc.line_number += 1 }
				raw := transmute([]u8)line
				if len(hc.pending_raw) > 0 {
					append(&hc.pending_raw, line)
					raw = hc.pending_raw[:]
				}
				v, st := make_sanitized_text_val(h, raw, hc.alloc)
				clear(&hc.pending_raw)
				return v, true, st
			}
		}
		if hc.json_streamer_open {
			ev, has, fatal := json_streamer_next(&hc.json_streamer, h, err_w, hc.osink)
			if fatal {
				msg := hc.json_streamer.err_msg if hc.json_streamer.err_msg != "" else "parse error"
				hook_raise_msg(h, msg)
				hook_ctx_close_file(hc)
				return query.NULL, true, .Error
			}
			if !has {
				hook_ctx_close_file(hc)
				continue
			}
			hc.line_number = hc.json_streamer.line
			return ev, true, .Ok
		}
		if hc.pipe_json {
			has, start_line, start_col, rerr := byte_stream_next_json_value(&hc.raw_stream, &hc.pipe_buf, &hc.pipe_lines_prev, &hc.pipe_col_prev)
			if rerr != nil {
				hook_raise_msg(h, format_os_error(rerr))
				hook_ctx_close_file(hc)
				return query.NULL, true, .Error
			}
			if !has { hook_ctx_close_file(hc); continue }
			rec := hc.pipe_buf[:]
			if has_utf8_bom(rec) {
				if !hc.quiet_parse_err {
					if hc.osink != nil { _ = out_stream_flush(hc.osink) }
					print_located_error(err_w, "stury: parse error", hc.file_path, rec, 0, "Expected a value", line_offset = start_line, col_offset = start_col)
				}
				msg_buf: [128]u8
				hook_raise_msg(h, fmt.bprintf(msg_buf[:], "Expected a value at line %d, column %d", start_line + 1, start_col + 1))
				hook_ctx_close_file(hc)
				return query.NULL, true, .Error
			}
			buf_copy := slice.clone(rec, hc.alloc)
			v, berr, mem_ok := build_doc_val(h, buf_copy, hc.cur_spec, read_opts_of(hc.o, hc.cur_spec, nil), hc.alloc, owns_src = true)
			if berr != nil || !mem_ok {
				delete(buf_copy, hc.alloc)
				if berr != nil {
					if !hc.quiet_parse_err {
						if hc.osink != nil { _ = out_stream_flush(hc.osink) }
						_ = print_tape_error(err_w, hc.file_path, berr, rec, hc.cur_spec, line_offset = start_line, col_offset = start_col)
					}
					hook_raise_tape_err(h, berr, rec, hc.cur_spec, line_offset = start_line, col_offset = start_col)
				} else {
					_ = query.fail(h, .Memory, .None)
				}
				hook_ctx_close_file(hc)
				return query.NULL, true, .Error
			}
			hc.line_number = hc.pipe_lines_prev
			return v, true, .Ok
		}
		if !hc.recs_open && hc.single_done { hook_ctx_close_file(hc) }
		if hc.file_buf == nil && !hc.recs_open && !hc.pipe_json && !hc.json_streamer_open {
			hc.stream_heap = h
			if !hook_open_next_file(hc) {
				if hc.open_err_msg != "" {
					hook_raise_msg(h, hc.open_err_msg)
					return query.NULL, true, .Error
				}
				return query.ABSENT, false, .Ok
			}
			if hc.stream_idx < len(hc.stream_events) { continue }
			if hc.pipe_json || hc.json_streamer_open { continue }
		}

		dv: query.Value
		if hc.recs_open {
			rec, rinfo, rerr, has := rec_loop_next(&hc.rec_loop)
			if !has {
				tail_err := hc.rec_loop.tail_err
				if tail_err != nil && serr_mode {
					re, _ := engine.entry_of_spec(hc.cur_spec)
					hook_enqueue_stream_err(hc, h, tail_err, hc.file_buf, re.format)
				}
				if tail_err != nil && !serr_mode {
					hook_raise_tape_err(h, tail_err, hc.file_buf, hc.cur_spec)
				}
				hook_ctx_close_file(hc)
				if tail_err != nil && !serr_mode { return query.NULL, true, .Error }
				continue
			}
			if rerr != nil {
				if serr_mode {
					re, _ := engine.entry_of_spec(hc.cur_spec)
					hook_enqueue_stream_err(hc, h, rerr, hc.file_buf, re.format)
					continue
				}
				ignoring := hc.o.skip_bad || hc.cur_framing == .Seq
				if ignoring || !hc.quiet_parse_err {
					if hc.osink != nil { _ = out_stream_flush(hc.osink) }
					_ = print_tape_error(hc.stderr_w if ignoring else err_w, hc.file_path, rerr, hc.file_buf, hc.cur_spec, ignoring)
				}
				if hc.o.skip_bad { hc.bad_cnt += 1 }
				if ignoring { continue }
				hook_raise_tape_err(h, rerr, hc.file_buf, hc.cur_spec)
				hook_ctx_close_file(hc)
				return query.NULL, true, .Error
			}
			ro := read_opts_of(hc.o, hc.cur_spec, nil)
			buf_copy: []u8
			if hc.cur_tabular {
				buf_copy = make([]u8, len(hc.dsv_header) + len(rec), hc.alloc)
				copy(buf_copy, hc.dsv_header)
				copy(buf_copy[len(hc.dsv_header):], rec)
			} else {
				buf_copy = slice.clone(rec, hc.alloc)
			}
			v, berr, mem_ok := build_doc_val(h, buf_copy, hc.cur_spec, ro, hc.alloc, owns_src = true, xml_arrays = hc.o.xml_arrays, xml_desc = hc.xml_schema_desc)
			if berr != nil || !mem_ok {
				delete(buf_copy, hc.alloc)
				if berr != nil && serr_mode {
					re, _ := engine.entry_of_spec(hc.cur_spec)
					hook_enqueue_stream_err(hc, h, berr, rec, re.format)
					continue
				}
				if berr != nil {
					if hc.cur_tabular {
						adj_err, use_row := adjust_dsv_hdr_err(berr, u64(len(hc.dsv_header)))
						if !hc.quiet_parse_err {
							_ = print_tape_error(err_w, hc.file_path, adj_err, rec if use_row else hc.dsv_header, hc.cur_spec, false, hc.file_buf, rinfo.lo if use_row else 0)
						}
						hook_raise_tape_err(h, adj_err, rec if use_row else hc.dsv_header, hc.cur_spec, hc.file_buf, rinfo.lo if use_row else 0)
					} else {
						if !hc.quiet_parse_err {
							_ = print_tape_error(err_w, hc.file_path, berr, rec, hc.cur_spec, false, hc.file_buf, rinfo.lo)
						}
						hook_raise_tape_err(h, berr, rec, hc.cur_spec, hc.file_buf, rinfo.lo)
					}
				} else {
					_ = query.fail(h, .Memory, .None)
				}
				hook_ctx_close_file(hc)
				return query.NULL, true, .Error
			}
			if hc.cur_tabular {
				elem, ok := take_first_row(h, v)
				if !ok {
					hook_raise_msg(h, "empty tabular record")
					hook_ctx_close_file(hc)
					return query.NULL, true, .Error
				}
				dv = elem
			} else {
				dv = v
			}
			hc.line_number = compute_input_line_number(hc.file_buf, rinfo.hi, hc.file_last_nl, &hc.file_scan_pos, &hc.file_scan_nl)
		} else {
			ce, cok := engine.entry_of_spec(hc.cur_spec)
			is_col := cok && .Columnar_Buffered_Write in ce.caps
			src_copy, cerr := slice.clone(hc.file_buf, hc.alloc)
			if cerr != nil {
				_ = query.fail(h, .Memory, .None)
				hook_ctx_close_file(hc)
				return query.NULL, true, .Error
			}
			v, berr, mem_ok := build_doc_val(h, src_copy, hc.cur_spec, read_opts_of(hc.o, hc.cur_spec, hc.runner), hc.alloc, owns_src = true, xml_arrays = hc.o.xml_arrays, xml_desc = hc.xml_schema_desc)
			hc.single_done = true
			if berr != nil || !mem_ok {
				delete(src_copy, hc.alloc)
				if berr != nil && serr_mode {
					re, _ := engine.entry_of_spec(hc.cur_spec)
					hook_enqueue_stream_err(hc, h, berr, hc.file_buf, re.format)
					hook_ctx_close_file(hc)
					continue
				}
				if berr != nil {
					if !hc.quiet_parse_err {
						_ = print_tape_error(err_w, hc.file_path, berr, hc.file_buf, hc.cur_spec)
					}
					hook_raise_tape_err(h, berr, hc.file_buf, hc.cur_spec)
				} else {
					_ = query.fail(h, .Memory, .None)
				}
				hook_ctx_close_file(hc)
				return query.NULL, true, .Error
			}
			dv = v
			hc.line_number = compute_input_line_number(hc.file_buf, u64(len(hc.file_buf)), hc.file_last_nl, &hc.file_scan_pos, &hc.file_scan_nl)
			if is_col && query.type_of(dv) == .Array {
				if hc.stream_events.allocator.procedure == nil { hc.stream_events.allocator = hc.alloc }
				c, cs := query.cursor_open(h, dv)
				if cs != .Ok {
					query.release(h, dv)
					hook_ctx_close_file(hc)
					return query.NULL, true, cs
				}
				enqueue_ok := true
				for {
					ck, item, more, ns := query.cursor_next(h, &c)
					if ns != .Ok {
						enqueue_ok = false
						break
					}
					if !more { break }
					query.release(h, ck)
					if hc.o.stream && hc.stream_prog != nil {
						if !hook_enqueue_stream_doc(hc, h, item) {
							hook_raise_msg(h, "stream conversion failed")
							enqueue_ok = false
							break
						}
					} else if _, aerr := append(&hc.stream_events, item); aerr != nil {
						query.release(h, item)
						_ = query.fail(h, .Memory, .None)
						enqueue_ok = false
						break
					}
				}
				query.cursor_close(&c)
				query.release(h, dv)
				if !enqueue_ok {
					hook_ctx_close_file(hc)
					return query.NULL, true, .Error
				}
				continue
			}
		}
		if hc.o.stream && hc.stream_prog != nil {
			if !hook_enqueue_stream_doc(hc, h, dv) {
				hook_raise_msg(h, "stream conversion failed")
				hook_ctx_close_file(hc)
				return query.NULL, true, .Error
			}
			continue
		}
		return dv, true, .Ok
	}
}

// ---- Streaming Stdin Pipe/Delimited Fast Path ----

@(private)
explain_and_pin_serial_records :: proc(
	o: ^Options, plan: ^query.Plan, sp: engine.Spec, eff_fr: engine.Framing, use_partial: bool,
	pin: ^Plan_Pin_State, stderr_w: io.Writer, alloc: runtime.Allocator,
) -> int {
	if !(o.explain || o.plan_out != "" || o.plan_file != "") { return EXIT_OK }
	dec := engine.decide(plan, sp, eff_fr, {
		dups = o.dups, where_mode = o.where_mode,
		disable_projection_direct = true, disable_conditional_whole = true, disable_spine_parallel = true,
	})
	dec.kind, dec.active_hint, dec.parallel, dec.primary_why = .Records_Serial, .None, false, .Records_Framing
	dec.demand_mode = .Partial if use_partial else .Whole
	dec.whys += {.Records_Framing}
	if o.explain { explain_decision(stderr_w, plan, &dec, alloc) }
	return plan_pin_apply(pin, &dec, stderr_w, alloc)
}

// Evaluates one streamed record `raw` with optional partial `demand` (staging output so `.Tainted`
// rebuilds whole without partial emission), or builds whole directly when `demand == nil`.
@(private = "file")
exec_record_staged :: proc(
	raw: []u8, spec: engine.Spec, demand: ^tape.Demand, ro: tape.Options, meta: engine.Record_Meta,
	eval: engine.Eval_Doc_Proc, eval_ctx: rawptr, emit: engine.Emitter, stage_buf: ^[dynamic]u8, alloc: runtime.Allocator,
) -> (ee: engine.Exec_Error, read_err: tape.Error) {
	if demand != nil {
		pdoc, serr := engine.scan(raw, demand, spec, {}, ro, alloc)
		if serr != nil {
			_, is_oom := serr.(runtime.Allocator_Error)
			return .No_Memory if is_oom else .Read_Error, serr
		}
		Stage_Sink :: struct { buf: ^[dynamic]u8, oom: bool }
		sink := Stage_Sink{buf = stage_buf}
		clear(stage_buf)
		stage_emit :: proc(d: rawptr, b: []u8) -> bool {
			s := (^Stage_Sink)(d)
			if _, aerr := append(s.buf, ..b); aerr != nil { s.oom = true; return false }
			return true
		}
		ee = eval(eval_ctx, &pdoc, meta, {fn = stage_emit, data = &sink})
		tape.destroy(&pdoc)
		if sink.oom { return .No_Memory, runtime.Allocator_Error.Out_Of_Memory }
		if ee != .Tainted {
			if len(stage_buf^) > 0 && !engine.emit_bytes(emit, stage_buf[:]) && ee == .None { ee = .Stopped }
			return ee, nil
		}
		clear(stage_buf)
	}
	doc, berr := engine.build(raw, spec, ro, alloc)
	if berr != nil {
		_, is_oom := berr.(runtime.Allocator_Error)
		return .No_Memory if is_oom else .Read_Error, berr
	}
	defer tape.destroy(&doc)
	return eval(eval_ctx, &doc, meta, emit), nil
}

@(private = "file")
stream_stdin_dsv :: proc(
	o: ^Options,
	cfg: ^Render_Config,
	plan: ^query.Plan,
	worker: ^Query_Worker,
	osink: ^Out_Stream,
	emit: engine.Emitter,
	pin: ^Plan_Pin_State,
	sp: engine.Spec,
	e: engine.Format_Entry,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> (handled, had_bad: bool, exit_code: int) {
	if !ensure_tab_writer(o, cfg, worker, osink, alloc) { return true, false, EXIT_RUNTIME }
	bs, ok := byte_stream_open("-", nil, stderr_w, alloc)
	if !ok { return true, false, EXIT_USAGE }
	defer byte_stream_close(&bs)
	bs.flush_before_read = osink

	if pcode := explain_and_pin_serial_records(o, plan, sp, .Lines, false, pin, stderr_w, alloc); pcode != EXIT_OK {
		return true, false, pcode
	}

	if dok, comp_err := byte_stream_decompress_if_needed(&bs, "<stdin>", o.budget.memory, stderr_w, false, "-"); !dok {
		return true, false, EXIT_RUNTIME if comp_err else EXIT_USAGE
	}
	if berr := byte_stream_strip_leading_bom(&bs); berr != nil {
		fmt.wprintf(stderr_w, "stury: error: reading stdin: %s\n", format_os_error(berr))
		return true, false, EXIT_USAGE
	}

	is_csv := e.id == .Csv
	row_buf := make([dynamic]u8, 0, 1024, alloc)
	defer delete(row_buf)
	hdr_buf := make([dynamic]u8, 0, 256, alloc)
	defer delete(hdr_buf)
	comb_buf := make([dynamic]u8, 0, 1024, alloc)
	defer delete(comb_buf)

	lines_before := i64(0)
	hdr_start_line := i64(0)
	ro := read_opts_of(o, sp, nil)
	if !o.dsv_in.no_header {
		for {
			has, hstart, rerr := byte_stream_next_dsv_row(&bs, is_csv, &row_buf, &lines_before)
			if rerr != nil {
				fmt.wprintf(stderr_w, "stury: error: reading stdin: %s\n", format_os_error(rerr))
				return true, false, EXIT_USAGE
			}
			if !has { return true, false, EXIT_OK }
			if o.dsv_in.comment != 0 && len(row_buf) > 0 && row_buf[0] == o.dsv_in.comment {
				continue
			}
			hdr_start_line = hstart
			append(&hdr_buf, ..row_buf[:])
			if len(hdr_buf) == 0 || hdr_buf[len(hdr_buf) - 1] != '\n' {
				append(&hdr_buf, '\n')
			}
			if ro.dups == .Refuse {
				hdoc, hberr := engine.build(hdr_buf[:], sp, ro, alloc)
				if hberr != nil {
					_ = out_stream_flush(osink)
					_ = print_tape_error(stderr_w, "<stdin>", hberr, hdr_buf[:], sp, line_offset = hdr_start_line)
					return true, false, EXIT_RUNTIME
				}
				tape.destroy_document(&hdoc)
			}
			break
		}
	}

	rec_no := i64(0)
	had_runtime_err := false
	for {
		has, start_line, rerr := byte_stream_next_dsv_row(&bs, is_csv, &row_buf, &lines_before)
		if rerr != nil {
			_ = out_stream_flush(osink)
			fmt.wprintf(stderr_w, "stury: error: reading stdin: %s\n", format_os_error(rerr))
			return true, false, EXIT_USAGE
		}
		if !has { break }
		if len(bytes.trim_space(row_buf[:])) == 0 { continue }
		if o.dsv_in.comment != 0 && row_buf[0] == o.dsv_in.comment { continue }

		clear(&comb_buf)
		if len(hdr_buf) > 0 { append(&comb_buf, ..hdr_buf[:]) }
		append(&comb_buf, ..row_buf[:])
		doc, berr := engine.build(comb_buf[:], sp, ro, alloc)
		if berr != nil {
			_ = out_stream_flush(osink)
			adj_err, in_row := adjust_dsv_hdr_err(berr, u64(len(hdr_buf)))
			_ = print_tape_error(stderr_w, "<stdin>", adj_err, row_buf[:] if in_row else hdr_buf[:], sp, line_offset = start_line if in_row else hdr_start_line)
			return true, false, EXIT_RUNTIME
		}
		rec_no += 1
		dv, ds := query.document_value(&worker.h, doc, owned = true)
		if ds != .Ok {
			tape.destroy_document(&doc)
			return true, false, EXIT_RUNTIME
		}
		row_val, has_row := take_first_row(&worker.h, dv)
		if !has_row { continue }

		sh := sh_of(worker)
		wex := cw_extra(worker)
		meta := engine.Record_Meta{file_index = 0, file_path = "<stdin>", record_index = u64(rec_no - 1), raw_bytes = row_buf[:]}
		wex.file_name, wex.hook_ctx.file_path, wex.hook_ctx.line_number = "<stdin>", "<stdin>", start_line + 1
		ee := stury.session_run_jq_value(worker, &worker.run, row_val, meta, emit, true)
		stury.session_merge_outcome(&sh.session, worker, stury.order_key_of(meta), ee, true)
		if ee == .Halted { return true, false, emit_halt_outcome(sh, worker, osink, stderr_w) }
		if osink.failed { return true, false, report_out_stream_error(osink, stderr_w) }
		if ee == .Stopped { return true, false, EXIT_OK }
		if ee != .None {
			_ = out_stream_flush(osink)
			_ = handle_shared_result(o, sh, {err = ee}, "<stdin>", row_buf[:], sp, stderr_w, alloc)
			if ee == .Write_Error || ee == .No_Memory {
				return true, false, EXIT_RUNTIME
			}
			had_runtime_err = true
		}
	}
	return true, false, EXIT_RUNTIME if had_runtime_err else EXIT_OK
}

@(private)
stream_stdin_delim :: proc(
	o: ^Options,
	cfg: ^Render_Config,
	plan: ^query.Plan,
	worker: ^Query_Worker,
	osink: ^Out_Stream,
	emit: engine.Emitter,
	qw: ^Quarantine_Writer,
	pin: ^Plan_Pin_State,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	first_rec_out: ^[dynamic]u8 = nil,
) -> (handled, had_bad: bool, exit_code: int) {
	if o.each || o.null_input || o.raw_input || o.slurp || o.stream { return false, false, EXIT_OK }
	sh := sh_of(worker)
	wex := cw_extra(worker)
	if plan != nil && .Inputs in sh.serial_flags { return false, false, EXIT_OK }
	sp, fr := detect_file_spec(o, "-")
	e, _ := engine.entry_of_spec(sp)
	is_pipe := !stdin_is_regular(alloc)
	if e.tabular {
		if !is_pipe || o.skip_bad || o.where_mode || o.dsv_in.comment != 0 { return false, false, EXIT_OK }
		return stream_stdin_dsv(o, cfg, plan, worker, osink, emit, pin, sp, e, stderr_w, alloc)
	}
	is_json_pipe := e.id == .Json && fr == .Single && is_pipe && !o.where_mode
	if !(e.id == .Json && (fr == .Lines || fr == .Seq || is_json_pipe)) { return false, false, EXIT_OK }
	if !ensure_tab_writer(o, cfg, worker, osink, alloc) { return true, false, EXIT_RUNTIME }
	bs, ok := byte_stream_open("-", nil, stderr_w, alloc)
	if !ok { return true, false, EXIT_USAGE }
	defer byte_stream_close(&bs)
	Tab_Flush_Ctx :: struct { w: ^Query_Worker, osink: ^Out_Stream, stderr_w: io.Writer, alloc: runtime.Allocator, err_code: int }
	tab_flush_ctx := Tab_Flush_Ctx{w = worker, osink = osink, stderr_w = stderr_w, alloc = alloc}
	tab_flush_fn :: proc(d: rawptr) {
		tc := (^Tab_Flush_Ctx)(d)
		tex := cw_extra(tc.w)
		if tex.tw != nil && tex.pipe_tab_dirty {
			code := finish_tab_writer(tc.w, tc.osink, tc.stderr_w, tc.alloc)
			tex.pipe_tab_dirty = false
			if code != EXIT_OK {
				if tc.err_code == EXIT_OK { tc.err_code = code }
			} else {
				tex.pipe_tab_headed = true
			}
		}
	}
	if is_pipe {
		bs.flush_before_read = osink
		if cfg.to_tabular && !o.grow_header {
			bs.before_read_fn = tab_flush_fn
			bs.before_read_data = &tab_flush_ctx
		}
	}

	use_partial := (fr == .Lines || is_json_pipe) && plan != nil && plan.main.mode == .Partial && len(plan.main.demand.nodes) > 0 &&
		!o.where_mode && o.dups != .All && o.dups != .Refuse && o.dups != .First && !sh.needs_overlay &&
		len(plan.serial_why) == 0 && !cfg.to_tabular && cfg.to_render == .None

	eff_fr := engine.Framing.Concatenated if is_json_pipe else fr
	if pcode := explain_and_pin_serial_records(o, plan, sp, eff_fr, use_partial, pin, stderr_w, alloc); pcode != EXIT_OK {
		return true, false, pcode
	}

	// Strip a single leading UTF-8 BOM at byte 0 of the stream (for NDJSON, --seq, and JSON pipe).
	// Any BOM appearing later in the stream is rejected as invalid JSON.
	if dok, comp_err := byte_stream_decompress_if_needed(&bs, "<stdin>", o.budget.memory, stderr_w, false, "-"); !dok {
		return true, false, EXIT_RUNTIME if comp_err else EXIT_USAGE
	}
	if berr := byte_stream_strip_leading_bom(&bs); berr != nil {
		fmt.wprintf(stderr_w, "stury: error: reading stdin: %s\n", format_os_error(berr))
		return true, false, EXIT_USAGE
	}

	delim := u8(0x1e) if fr == .Seq else '\n'
	span_buf := make([dynamic]u8, 0, 1024, alloc)
	defer delete(span_buf)

	stage_buf: [dynamic]u8
	if use_partial { stage_buf = make([dynamic]u8, 0, 1024, alloc) }
	defer delete(stage_buf)

	rec_no, line_base, bad_cnt := i64(0), i64(1), 0
	lines_before := i64(0)
	col_before := i64(0)
	nl_inc := i64(1 if fr == .Lines else 0)
	last_had_err := false
	wex.has_pipe_line = true
	defer wex.has_pipe_line = false

	for {
		span: []u8
		has, had_delim: bool
		rerr: os.Error
		start_line := i64(0)
		start_col := i64(0)
		if is_json_pipe {
			has, start_line, start_col, rerr = byte_stream_next_json_value(&bs, &span_buf, &lines_before, &col_before)
			span = span_buf[:]
			had_delim = true
		} else {
			has, had_delim, rerr = byte_stream_next_delim_span(&bs, delim, &span, &span_buf, false)
		}
		if tab_flush_ctx.err_code != EXIT_OK {
			return true, bad_cnt > 0, tab_flush_ctx.err_code
		}
		if rerr != nil {
			_ = out_stream_flush(osink)
			fmt.wprintf(stderr_w, "stury: error: reading stdin: %s\n", format_os_error(rerr))
			return true, bad_cnt > 0, EXIT_USAGE
		}
		if !has { break }
		if !is_json_pipe && len(bytes.trim_space(span)) == 0 && (fr == .Lines || !had_delim) {
			line_base += count_newlines(span) + nl_inc
			continue
		}
		rec_no += 1
		if first_rec_out != nil && len(first_rec_out^) == 0 && len(span) > 0 && len(span) <= 65536 {
			_, _ = append(first_rec_out, ..span)
		}
		err_line_off := start_line if is_json_pipe else (line_base - 1)
		err_col_off := start_col if is_json_pipe else i64(0)
		if fr == .Seq && !had_delim {
			_ = out_stream_flush(osink)
			f := tape.Fault{at = 0, kind = .Bad_Char}
			print_located_error(stderr_w, "stury: ignoring parse error", "<stdin>", span, 0, "Text before the first record separator", line_offset = err_line_off)
			if qw != nil && qw.active { _ = quarantine_write_bad(qw, rec_no, "<stdin>", f, span, sp, alloc, line_offset = err_line_off) }
			if o.skip_bad { bad_cnt += 1 }
			line_base += count_newlines(span)
			continue
		}
		if has_utf8_bom(span) {
			_ = out_stream_flush(osink)
			f := tape.Fault{at = 0, kind = .Bad_Char}
			prefix := "stury: ignoring parse error" if (fr == .Seq || o.skip_bad) else "stury: parse error"
			print_located_error(stderr_w, prefix, "<stdin>", span, 0, "Expected a value", line_offset = err_line_off, col_offset = err_col_off)
			if qw != nil && qw.active { _ = quarantine_write_bad(qw, rec_no, "<stdin>", f, span, sp, alloc, line_offset = err_line_off, col_offset = err_col_off) }
			if o.skip_bad { bad_cnt += 1; line_base += count_newlines(span) + nl_inc; continue }
			if fr == .Seq { line_base += count_newlines(span); continue }
			return true, bad_cnt > 0, EXIT_RUNTIME
		}

		cur_line: i64
		if is_json_pipe {
			rem := byte_stream_unread(&bs)
			has_more_nl := bytes.index_byte(rem, '\n') >= 0
			cur_line = (lines_before + 1) if (has_more_nl || (!bs.eof && len(rem) > 0)) else lines_before
		} else {
			cur_line = line_base if had_delim else (line_base - 1)
		}
		meta := engine.Record_Meta{file_index = 0, file_path = "<stdin>", record_index = u64(rec_no - 1), raw_bytes = span}
		wex.file_name, wex.hook_ctx.file_path, wex.hook_ctx.line_number = "<stdin>", "<stdin>", cur_line

		if fr == .Seq && len(span) > 0 {
			last_b := span[len(span) - 1]
			if last_b != ' ' && last_b != '\t' && last_b != '\r' && last_b != '\n' {
				trimmed := bytes.trim_left_space(span)
				if len(trimmed) > 0 && (trimmed[0] == '-' || (trimmed[0] >= '0' && trimmed[0] <= '9')) &&
				   engine.validate(span, sp, {budget = o.budget, dups = o.dups}, alloc) == nil {
					_ = out_stream_flush(osink)
					f := tape.Fault{at = u64(len(span)), kind = .Bad_Number}
					print_located_error(stderr_w, "stury: ignoring parse error", "<stdin>", span, u64(len(span)), "Number in a text sequence has no whitespace after it", line_offset = err_line_off, col_offset = err_col_off)
					if qw != nil && qw.active { _ = quarantine_write_bad(qw, rec_no, "<stdin>", f, span, sp, alloc, line_offset = err_line_off) }
					if o.skip_bad { bad_cnt += 1 }
					line_base += count_newlines(span)
					continue
				}
			}
		}

		dem_ptr := &plan.main.demand if use_partial else nil
		eval_cb :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
			return stury.session_eval_doc((^Query_Worker)(ctx), doc, meta, emit)
		}
		ee, read_err := exec_record_staged(span, sp, dem_ptr, {budget = o.budget, dups = o.dups}, meta, eval_cb, worker, emit, &stage_buf, alloc)
		if read_err != nil {
			_ = out_stream_flush(osink)
			if ee == .No_Memory {
				fmt.wprintln(stderr_w, "stury: error: out of memory")
				return true, bad_cnt > 0, EXIT_RUNTIME
			}
			_ = print_tape_error(stderr_w, "<stdin>", read_err, span, sp, ignoring = (fr == .Seq || o.skip_bad), line_offset = err_line_off, col_offset = err_col_off)
			if qw != nil && qw.active { _ = quarantine_write_bad(qw, rec_no, "<stdin>", read_err, span, sp, alloc, line_offset = err_line_off, col_offset = err_col_off) }
			if o.skip_bad { bad_cnt += 1; line_base += count_newlines(span) + nl_inc; continue }
			if fr == .Seq { line_base += count_newlines(span); continue }
			return true, bad_cnt > 0, EXIT_RUNTIME
		}
		if ee == .Halted { return true, bad_cnt > 0, emit_halt_outcome(sh, worker, osink, stderr_w) }
		if osink.failed { return true, bad_cnt > 0, report_out_stream_error(osink, stderr_w) }
		if ee == .Stopped { return true, bad_cnt > 0, EXIT_OK }
		if ee != .None {
			_ = out_stream_flush(osink)
			_ = handle_shared_result(o, sh, {err = ee}, "<stdin>", span, sp, stderr_w, alloc)
			if ee == .Write_Error || ee == .No_Memory {
				return true, bad_cnt > 0, EXIT_RUNTIME
			}
			// On runtime error on record N, print error, clear merge error, continue to record N+1.
			last_had_err = true
			sync.mutex_lock(&sh.merge_lock)
			sh.merge.has_err = false
			if sh.merge.err_msg != "" { delete(sh.merge.err_msg, sh.locked_alloc); sh.merge.err_msg = "" }
			sync.mutex_unlock(&sh.merge_lock)
		} else {
			last_had_err = false
		}
		line_base += count_newlines(span) + nl_inc
	}
	if bad_cnt > 0 && o.skip_bad && stderr_w.procedure != nil {
		fmt.wprintf(stderr_w, "stury: %d bad record%s skipped\n", bad_cnt, "" if bad_cnt == 1 else "s")
	}
	return true, bad_cnt > 0, EXIT_RUNTIME if last_had_err else EXIT_OK
}

// ---- Null Input, Each-Files, Special Modes (`-R`, `-s`, `--stream`) ----

@(private)
run_null_input :: proc(
	o: ^Options,
	cfg: ^Render_Config,
	plan: ^query.Plan,
	sh: ^Shared_Query_State,
	worker: ^Query_Worker,
	osink: ^Out_Stream,
	emit: engine.Emitter,
	pin: ^Plan_Pin_State,
	hook_paths: []string,
	stdin_override: Maybe([]u8),
	runner: ^tape.Runner,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> (ee: engine.Exec_Error, code: int, open_err: bool, pin_failed: bool) {
	if !ensure_tab_writer(o, cfg, worker, osink, alloc) { return .Write_Error, EXIT_RUNTIME, false, false }
	wex := cw_extra(worker)
	wex.hook_ctx = {
		o = o, paths = hook_paths, stdin_override = stdin_override, raw_lines = o.raw_input,
		slurp_inputs = o.slurp, quiet_parse_err = true,
		stream_prog = sh.stream_prog, stream_heap = &worker.h, runner = runner,
		osink = osink,
		xml_schema_desc = sh.xml_schema_desc, stderr_w = stderr_w, alloc = sh.locked_alloc,
	}
	defer { hook_ctx_close(&wex.hook_ctx); wex.hook_ctx.paths = nil }
	if o.explain || o.plan_out != "" || o.plan_file != "" {
		dec := engine.decide(plan, o.from_spec, .Single, {null_input = true, runner = runner, dups = o.dups, where_mode = o.where_mode})
		if o.explain { explain_decision(stderr_w, plan, &dec, alloc) }
		if pcode := plan_pin_apply(pin, &dec, stderr_w, alloc); pcode != EXIT_OK {
			return .None, pcode, false, true
		}
	}
	wex.file_name = "<null>"
	ee = stury.session_run_jq_value(worker, &worker.run, query.NULL, {file_path = "<null>"}, emit, true)
	stury.session_merge_outcome(&sh.session, worker, {}, ee, true)
	return ee, finalize_shared_status(o, sh, osink, stderr_w), wex.hook_ctx.has_open_err, false
}

@(private = "file")
Each_File_Slot :: struct {
	file_o:   Options,
	path:     string,
	out_buf:  bytes.Buffer,
	err_sb:   strings.Builder,
	osink:    Out_Stream,
	sh:       ^Shared_Query_State,
	worker:   ^Query_Worker,
	fcode:    int,
	open_err: bool,
	halted:   bool,
	io_fatal: bool,
}

@(private = "file")
run_jq_each_one_file :: proc(
	o: ^Options,
	cfg: ^Render_Config,
	plan: ^query.Plan,
	sh: ^Shared_Query_State,
	worker: ^Query_Worker,
	osink: ^Out_Stream,
	emit: engine.Emitter,
	qw: ^Quarantine_Writer,
	pin: ^Plan_Pin_State,
	p: string,
	show_labels: bool,
	stdin_override: Maybe([]u8),
	runner: ^tape.Runner,
	base_runner: ^tape.Runner,
	lazy_pool: ^host.Pool,
	has_lazy_pool: ^bool,
	parallel_allowed: bool,
	parallel_min_bytes: int,
	single_total_paths: bool,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> (fcode: int, file_open_err, halted, pin_failed: bool) {
	single_path := [1]string{p}
	if show_labels && o.join {
		sh.each_join_label = p
		osink.file_label, osink.open_line = "", false
	} else {
		sh.each_join_label = ""
		osink.file_label, osink.open_line = p if show_labels else "", false
	}

	sync.mutex_lock(&sh.merge_lock)
	if sh.merge.err_msg != "" { delete(sh.merge.err_msg, sh.locked_alloc) }
	if sh.merge.halt_msg != "" { delete(sh.merge.halt_msg, sh.locked_alloc) }
	for d in sh.deferred_errs { delete(d.msg, sh.locked_alloc) }
	clear(&sh.deferred_errs)
	sh.merge = {}
	sync.atomic_store(&sh.had_any_err, 0)
	sync.mutex_unlock(&sh.merge_lock)
	worker.has_ok_rec = false

	fcode = EXIT_OK
	if o.null_input {
		ee, ncode, oerr, pfail := run_null_input(o, cfg, plan, sh, worker, osink, emit, pin, single_path[:], stdin_override, runner, stderr_w, alloc)
		if pfail {
			_ = finish_query_writers(worker, osink, stderr_w, alloc, flush_render = false)
			return ncode, false, false, true
		}
		file_open_err = oerr
		fcode = ncode
		if ee == .Halted {
			_ = finish_query_writers(worker, osink, stderr_w, alloc, flush_render = (fcode == EXIT_OK && !oerr))
			return fcode, file_open_err, true, false
		}
	} else if !o.slurp && (.Inputs in sh.serial_flags) {
		fcode = run_jq_inputs_loop(o, cfg, plan, sh, worker, osink, emit, pin, single_path[:], stdin_override, runner, stderr_w, alloc)
		if sh.merge.has_err && sh.merge.err_kind == .Halted {
			_ = finish_query_writers(worker, osink, stderr_w, alloc, flush_render = (fcode == EXIT_OK))
			return fcode, false, true, false
		}
		if fcode == EXIT_USAGE { file_open_err = true }
	} else if o.raw_input || o.slurp || o.stream {
		fcode = run_jq_special(o, cfg, plan, sh, worker, osink, emit, qw, pin, single_path[:], stdin_override, runner, stderr_w, alloc)
		if sh.merge.has_err && sh.merge.err_kind == .Halted {
			_ = finish_query_writers(worker, osink, stderr_w, alloc, flush_render = (fcode == EXIT_OK))
			return fcode, false, true, false
		}
		if fcode == EXIT_USAGE { file_open_err = true }
	} else {
		if walk_report_unlisted(o, p, stderr_w) {
			_ = finish_query_writers(worker, osink, stderr_w, alloc, flush_render = false)
			return EXIT_OK, true, false, false
		}
		disp := "<stdin>" if p == "-" else p
		sp, fr := detect_file_spec(o, p, alloc)
		fe, _ := engine.entry_of_spec(sp)
		v, rok := read_input_view(p, stdin_override, stderr_w, alloc, max_memory = o.budget.memory, is_binary = entry_skips_magic_decomp(fe))
		if !rok {
			_ = finish_query_writers(worker, osink, stderr_w, alloc, flush_render = false)
			return EXIT_RUNTIME if v.data_err else EXIT_OK, !v.data_err, false, false
		}
		b := v.data
		size_hint := i64(len(b)) if single_total_paths else i64(0)
		cur_runner := ensure_lazy_pool(base_runner, lazy_pool, has_lazy_pool, o, size_hint) if (runner == nil && parallel_allowed && lazy_pool != nil && len(b) >= parallel_min_bytes) else runner
		bad_ctx: Quarantine_Bad_Ctx
		res, pcode := exec_query_on_bytes(o, cfg, plan, sh, worker, osink, emit, qw, cur_runner, b, disp, sp, fr, 0, 1, &bad_ctx, pin, stderr_w, alloc)
		if pcode != EXIT_OK {
			input_view_release(&v)
			_ = finish_query_writers(worker, osink, stderr_w, alloc, flush_render = false)
			return pcode, false, false, true
		}
		fcode = handle_shared_result(o, sh, res, disp, b, sp, stderr_w, alloc)
		input_view_release(&v)
		if res.err == .Halted {
			_ = finish_query_writers(worker, osink, stderr_w, alloc, flush_render = (fcode == EXIT_OK))
			return fcode, false, true, false
		}
		if res.bad_records > 0 && o.skip_bad {
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: %s: %d bad record%s skipped\n", disp, res.bad_records, "" if res.bad_records == 1 else "s")
			}
			if fcode < EXIT_RUNTIME { fcode = EXIT_RUNTIME }
		}
	}

	flush_file := (fcode == EXIT_OK || (o.exit_status && fcode == EXIT_FALSY)) && !file_open_err
	if tcode := finish_query_writers(worker, osink, stderr_w, alloc, flush_render = flush_file); tcode != EXIT_OK && fcode == EXIT_OK {
		fcode = tcode
	}
	return fcode, file_open_err, false, false
}

@(private = "file")
run_jq_each_files_parallel :: proc(
	o: ^Options,
	cfg: ^Render_Config,
	plan: ^query.Plan,
	jq_plan: ^jq.Plan,
	sh: ^Shared_Query_State,
	osink: ^Out_Stream,
	paths: []string,
	stdin_override: Maybe([]u8),
	runner: ^tape.Runner,
	show_labels: bool,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> (code: int, handled: bool) {
	wave_cap := min(len(paths), (runner.threads + 1) * 4)
	if wave_cap < 2 { return EXIT_OK, false }

	guard: Locked_Allocator
	lalloc := locked_allocator_of(&guard, alloc)
	defer locked_allocator_destroy(&guard)

	slots, serr := make([]Each_File_Slot, wave_cap, lalloc)
	if serr != nil { return EXIT_OK, false }
	inited := 0
	cleanup_slots :: proc(slots: []Each_File_Slot, count: int, lalloc: runtime.Allocator) {
		for i in 0 ..< count {
			s := &slots[i]
			if s.worker != nil { free_query_worker(s.worker) }
			if s.sh != nil { shared_query_destroy(s.sh) }
			bytes.buffer_destroy(&s.out_buf)
			strings.builder_destroy(&s.err_sb)
		}
		delete(slots, lalloc)
	}
	for k in 0 ..< wave_cap {
		s := &slots[k]
		s.file_o = o^
		s.file_o.threads = 1
		bytes.buffer_init_allocator(&s.out_buf, 0, 0, lalloc)
		s.err_sb = strings.builder_make(lalloc)
		out_stream_init(&s.osink, bytes.buffer_to_stream(&s.out_buf), false, cfg.color)
		slot_sh := shared_query_init_jq_borrowed(sh, &s.file_o, cfg, jq_plan, &s.osink, strings.to_writer(&s.err_sb), lalloc)
		if slot_sh == nil || slot_sh.init_oom {
			if slot_sh != nil { shared_query_destroy(slot_sh) }
			bytes.buffer_destroy(&s.out_buf)
			strings.builder_destroy(&s.err_sb)
			cleanup_slots(slots, inited, lalloc)
			return EXIT_OK, false
		}
		slot_w, wok := new_query_worker(slot_sh, slot_sh.locked_alloc, true)
		if !wok || slot_w == nil {
			shared_query_destroy(slot_sh)
			bytes.buffer_destroy(&s.out_buf)
			strings.builder_destroy(&s.err_sb)
			cleanup_slots(slots, inited, lalloc)
			return EXIT_OK, false
		}
		slot_sh.serial_worker = slot_w
		s.sh = slot_sh
		s.worker = slot_w
		inited += 1
	}
	defer cleanup_slots(slots, inited, lalloc)

	Each_Files_Job :: struct {
		cfg:            ^Render_Config,
		plan:           ^query.Plan,
		slots:          []Each_File_Slot,
		stdin_override: Maybe([]u8),
		show_labels:    bool,
		lalloc:         runtime.Allocator,
	}

	run_slot :: proc(arg: rawptr, k: int) {
		j := (^Each_Files_Job)(arg)
		s := &j.slots[k]
		err_w := strings.to_writer(&s.err_sb)
		emit := engine.Emitter{fn = out_sink_emit, data = &s.osink}
		dummy_qw: Quarantine_Writer
		dummy_pin: Plan_Pin_State
		s.fcode, s.open_err, s.halted, _ = run_jq_each_one_file(
			&s.file_o, j.cfg, j.plan, s.sh, s.worker, &s.osink, emit, &dummy_qw, &dummy_pin,
			s.path, j.show_labels, j.stdin_override, nil, nil, nil, nil, false, 0, false, err_w, j.lalloc,
		)
		if !out_stream_flush(&s.osink) || s.osink.failed {
			s.io_fatal = true
		}
	}

	job := Each_Files_Job{
		cfg            = cfg,
		plan           = plan,
		slots          = slots,
		stdin_override = stdin_override,
		show_labels    = show_labels,
		lalloc         = lalloc,
	}

	has_open_err, worst := false, EXIT_OK
	for base := 0; base < len(paths); base += wave_cap {
		wave_n := min(len(paths) - base, wave_cap)
		for k in 0 ..< wave_n {
			s := &slots[k]
			bytes.buffer_reset(&s.out_buf)
			strings.builder_reset(&s.err_sb)
			s.osink.failed, s.osink.io_err, s.osink.cursor, s.osink.total_written, s.osink.open_line, s.osink.last_byte = false, .None, 0, 0, false, 0
			s.path = paths[base + k]
			s.fcode, s.open_err, s.halted, s.io_fatal = EXIT_OK, false, false, false
		}

		tape.fan_each(runner, wave_n, run_slot, &job)

		for k in 0 ..< wave_n {
			s := &slots[k]
			if bytes.buffer_length(&s.out_buf) > 0 {
				if !out_stream_write(osink, bytes.buffer_to_bytes(&s.out_buf)) {
					return report_out_stream_error(osink, stderr_w), true
				}
			}
			if strings.builder_len(s.err_sb) > 0 && stderr_w.procedure != nil {
				_, _ = io.write_string(stderr_w, strings.to_string(s.err_sb))
			}
			if s.io_fatal || osink.failed {
				return report_out_stream_error(osink, stderr_w), true
			}
			if s.halted {
				return s.fcode, true
			}
			if s.open_err { has_open_err = true }
			worst = max(worst, s.fcode)
		}
	}
	return EXIT_USAGE if has_open_err else worst, true
}

@(private)
run_jq_each_files :: proc(
	o: ^Options,
	cfg: ^Render_Config,
	plan: ^query.Plan,
	jq_plan: ^jq.Plan,
	sh: ^Shared_Query_State,
	worker: ^Query_Worker,
	osink: ^Out_Stream,
	emit: engine.Emitter,
	qw: ^Quarantine_Writer,
	pin: ^Plan_Pin_State,
	paths: []string,
	stdin_override: Maybe([]u8),
	base_runner: ^tape.Runner,
	lazy_pool: ^host.Pool,
	has_lazy_pool: ^bool,
	parallel_allowed: bool,
	parallel_min_bytes: int,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> int {
	show_labels := !o.no_filename && (len(paths) > 1 || o.walked)
	can_par_each := jq_plan != nil && len(paths) >= 2 && o.threads != 1 &&
		!o.unbuffered && !o.explain && o.plan_out == "" && o.plan_file == "" &&
		o.budget.memory == 0 && o.budget.steps == 0 &&
		!sh.has_aux && len(o.with_sources) == 0 && !plan_has_uri_aux(plan) &&
		(qw == nil || !qw.active) && !paths_contain_stdin(paths) &&
		(base_runner != nil || o.threads > 1 || len(paths) >= 4)
	if can_par_each {
		par_runner := ensure_lazy_pool(base_runner, lazy_pool, has_lazy_pool, o)
		if par_runner != nil && par_runner.threads > 0 {
			if pcode, handled := run_jq_each_files_parallel(o, cfg, plan, jq_plan, sh, osink, paths, stdin_override, par_runner, show_labels, stderr_w, alloc); handled {
				return pcode
			}
		}
	}

	has_open_err, worst := false, EXIT_OK
	runner := ensure_lazy_pool(base_runner, lazy_pool, has_lazy_pool, o) if (parallel_allowed && (base_runner != nil || (o.threads > 1 && (o.explain || o.plan_out != "" || o.plan_file != "")))) else nil

	for p in paths {
		fcode, file_open_err, halted, pin_failed := run_jq_each_one_file(
			o, cfg, plan, sh, worker, osink, emit, qw, pin,
			p, show_labels, stdin_override, runner, base_runner, lazy_pool, has_lazy_pool,
			parallel_allowed, parallel_min_bytes, len(paths) == 1, stderr_w, alloc,
		)
		if pin_failed {
			return EXIT_USAGE if has_open_err else fcode
		}
		if halted {
			return fcode
		}
		if file_open_err { has_open_err = true }
		worst = max(worst, fcode)
		if osink.failed { return report_out_stream_error(osink, stderr_w) }
	}
	osink.file_label = ""
	sh.each_join_label = ""
	return EXIT_USAGE if has_open_err else worst
}

@(private = "file")
emit_stream_err :: proc(w: ^Query_Worker, err: tape.Error, disp: string, src: []u8, fmt_ptr: ^tape.Format, emit: engine.Emitter, cfg: ^Render_Config, slurp_arr: ^query.Value = nil) {
	if arr, ok := make_stream_err_val(&w.h, err, src, fmt_ptr); ok {
		if slurp_arr != nil && slurp_arr.kind != .Absent {
			_ = query.append_owned(&w.h, slurp_arr, arr)
		} else {
			_ = stury.session_run_jq_value(w, &w.run, arr, {file_path = disp}, emit, true)
		}
	}
}

@(private = "file")
dispatch_stream_value :: proc(
	o: ^Options,
	cfg: ^Render_Config,
	sh: ^Shared_Query_State,
	w: ^Query_Worker,
	osink: ^Out_Stream,
	emit: engine.Emitter,
	stderr_w: io.Writer,
	v: query.Value,
	disp: string,
	rec_idx: ^u64,
) -> (stop: bool, code: int) {
	ee := stury.session_run_jq_value(w, &w.run, v, {file_path = disp, record_index = rec_idx^}, emit, true)
	if ee == .Failed {
		if osink != nil { _ = out_stream_flush(osink) }
		if stderr_w.procedure != nil {
			msg := w.err_msg if w.err_msg != "" else "execution failed"
			wex := cw_extra(w)
			loc := wex.hook_ctx.line_number if wex.hook_ctx.line_number > 0 else i64(rec_idx^) + 1
			if disp != "<null>" && loc > 0 {
				fmt.wprintf(stderr_w, "jq: error (at %s:%d): %s\n", disp, loc, msg)
			} else {
				fmt.wprintf(stderr_w, "jq: error (at %s): %s\n", disp, msg)
			}
		}
		stury.session_merge_outcome(&sh.session, w, {rec_idx = rec_idx^}, .None, true, rec_failed = true)
		rec_idx^ += 1
		return false, EXIT_OK
	}
	stury.session_merge_outcome(&sh.session, w, {rec_idx = rec_idx^}, ee, true, rec_failed = false)
	rec_idx^ += 1
	if ee == .Halted { return true, emit_halt_outcome(sh, w, osink, stderr_w) }
	if osink.failed { return true, report_out_stream_error(osink, stderr_w) }
	if ee == .Stopped { return true, EXIT_OK }
	if ee != .None { return true, finalize_shared_status(o, sh, osink, stderr_w) }
	return false, EXIT_OK
}

@(private = "file")
finish_stream_status :: proc(
	o: ^Options,
	sh: ^Shared_Query_State,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	bad_cnt: i64,
	had_bad, has_open_err, halted: bool,
) -> int {
	if bad_cnt > 0 && o.skip_bad && stderr_w.procedure != nil {
		_ = out_stream_flush(osink)
		fmt.wprintf(stderr_w, "stury: %d bad record%s skipped\n", bad_cnt, "" if bad_cnt == 1 else "s")
	}
	if halted { return finalize_shared_status(o, sh, osink, stderr_w) }
	if has_open_err { return EXIT_USAGE }
	if had_bad && o.skip_bad { return EXIT_RUNTIME }
	return finalize_shared_status(o, sh, osink, stderr_w)
}

// Shared top-level + `input`/`inputs` stream loop when `!o.null_input && !o.slurp && (.Inputs in serial)`.
@(private)
run_jq_inputs_loop :: proc(
	o: ^Options,
	cfg: ^Render_Config,
	plan: ^query.Plan,
	sh: ^Shared_Query_State,
	worker: ^Query_Worker,
	osink: ^Out_Stream,
	emit: engine.Emitter,
	pin: ^Plan_Pin_State,
	paths: []string,
	stdin_override: Maybe([]u8),
	runner: ^tape.Runner,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> int {
	if !ensure_tab_writer(o, cfg, worker, osink, alloc) { return EXIT_RUNTIME }
	wex := cw_extra(worker)
	wex.hook_ctx = {
		o = o, paths = paths, stdin_override = stdin_override, raw_lines = o.raw_input,
		stream_prog = sh.stream_prog, stream_heap = &worker.h, runner = runner,
		osink = osink,
		xml_schema_desc = sh.xml_schema_desc, stderr_w = stderr_w, alloc = sh.locked_alloc,
	}
	defer { hook_ctx_close(&wex.hook_ctx); wex.hook_ctx.paths = nil }
	if o.explain || o.plan_out != "" || o.plan_file != "" {
		sp, fr := detect_file_spec(o, paths[0] if len(paths) > 0 else "-", alloc)
		dec := engine.decide(plan, sp, fr, {runner = runner, raw_input = o.raw_input, dups = o.dups, where_mode = o.where_mode})
		if o.explain { explain_decision(stderr_w, plan, &dec, alloc) }
		if pcode := plan_pin_apply(pin, &dec, stderr_w, alloc); pcode != EXIT_OK { return pcode }
	}
	rec_idx := u64(0)
	for {
		wex.hook_ctx.quiet_parse_err = false
		inp, more, st := hook_next_input(&wex.hook_ctx, &worker.h)
		if st != .Ok {
			query.clear_error(&worker.h)
			return EXIT_RUNTIME
		}
		if !more { break }
		disp := wex.hook_ctx.file_path if wex.hook_ctx.file_path != "" else "<stdin>"
		wex.file_name = disp
		wex.hook_ctx.quiet_parse_err = true
		if stop, scode := dispatch_stream_value(o, cfg, sh, worker, osink, emit, stderr_w, inp, disp, &rec_idx); stop {
			return scode
		}
	}
	bad_cnt := wex.hook_ctx.bad_cnt
	return finish_stream_status(o, sh, osink, stderr_w, bad_cnt, bad_cnt > 0, wex.hook_ctx.has_open_err, false)
}

@(private)
run_jq_special :: proc(
	o: ^Options,
	cfg: ^Render_Config,
	plan: ^query.Plan,
	sh: ^Shared_Query_State,
	w: ^Query_Worker,
	osink: ^Out_Stream,
	emit: engine.Emitter,
	qw: ^Quarantine_Writer,
	pin: ^Plan_Pin_State,
	paths: []string,
	stdin_override: Maybe([]u8),
	runner: ^tape.Runner,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> int {
	if !ensure_tab_writer(o, cfg, w, osink, alloc) { return EXIT_RUNTIME }
	if o.explain || o.plan_out != "" || o.plan_file != "" {
		sp, fr := detect_file_spec(o, paths[0] if len(paths) > 0 else "-", alloc)
		dec := engine.decide(plan, sp, fr, {runner = runner, slurp = o.slurp, raw_input = o.raw_input, dups = o.dups, where_mode = o.where_mode})
		if o.explain { explain_decision(stderr_w, plan, &dec, alloc) }
		if pcode := plan_pin_apply(pin, &dec, stderr_w, alloc); pcode != EXIT_OK { return pcode }
	}
	if o.raw_input {
		if o.slurp {
			has_open_err := false
			sb := strings.builder_make(alloc)
			defer strings.builder_destroy(&sb)
			last_disp := "<stdin>" if (len(paths) == 0 || paths[0] == "-") else paths[0]
			last_nl := i64(0)
			for p in paths {
				if walk_report_unlisted(o, p, stderr_w) {
					has_open_err = true
					continue
				}
				v, rok := read_input_view(p, stdin_override, stderr_w, alloc, max_memory = o.budget.memory)
				if !rok {
					if v.data_err { return EXIT_RUNTIME }
					has_open_err = true
					continue
				}
				last_disp = "<stdin>" if p == "-" else p
				last_nl = count_newlines(v.data)
				_, _ = io.write(strings.to_writer(&sb), v.data)
				input_view_release(&v)
			}
			sv, st := make_sanitized_text_val(&w.h, transmute([]u8)strings.to_string(sb), alloc)
			if st != .Ok { return EXIT_RUNTIME }
			wex := cw_extra(w)
			wex.file_name, wex.hook_ctx.file_path, wex.hook_ctx.line_number = last_disp, last_disp, last_nl
			ee := stury.session_run_jq_value(w, &w.run, sv, {file_path = last_disp}, emit, true)
			stury.session_merge_outcome(&sh.session, w, {}, ee, true)
			if has_open_err && ee != .Halted { return EXIT_USAGE }
			return finalize_shared_status(o, sh, osink, stderr_w)
		}
		wex := cw_extra(w)
		wex.hook_ctx = {o = o, paths = paths, stdin_override = stdin_override, raw_lines = true, osink = osink, stderr_w = stderr_w, alloc = sh.locked_alloc}
		defer { hook_ctx_close(&wex.hook_ctx); wex.hook_ctx.paths = nil }
		idx := u64(0)
		for {
			sv, more, st := hook_next_input(&wex.hook_ctx, &w.h)
			if st != .Ok { return EXIT_USAGE if wex.hook_ctx.has_open_err else EXIT_RUNTIME }
			if !more { break }
			disp := wex.hook_ctx.file_path if wex.hook_ctx.file_path != "" else "<stdin>"
			wex.file_name = disp
			if stop, scode := dispatch_stream_value(o, cfg, sh, w, osink, emit, stderr_w, sv, disp, &idx); stop {
				return scode
			}
		}
		return EXIT_USAGE if wex.hook_ctx.has_open_err else finalize_shared_status(o, sh, osink, stderr_w)
	}

	srun: jq.Run
	if o.stream && sh.stream_prog != nil { jq.run_init(&srun, sh.stream_prog, &w.h, nil) }
	defer if o.stream && sh.stream_prog != nil { jq.run_destroy(&srun) }

	collect_slurp := !o.stream || o.slurp
	arr := query.ABSENT
	if collect_slurp {
		as: query.Status
		arr, as = query.make_array(&w.h, 8)
		if as != .Ok { return EXIT_RUNTIME }
	}
	defer if arr.kind != .Absent { query.release(&w.h, arr) }

	serr_mode := o.stream && o.stream_errors
	has_open_err, had_bad := false, false
	bad_cnt := i64(0)
	last_disp := "<stdin>" if (len(paths) == 0 || paths[0] == "-") else paths[0]
	last_nl := i64(0)
	ev_idx := u64(0)
	seen_non_empty_json := false

	dispatch_stream_event :: proc(
		o: ^Options, cfg: ^Render_Config, sh: ^Shared_Query_State, w: ^Query_Worker,
		osink: ^Out_Stream, emit: engine.Emitter, stderr_w: io.Writer,
		ev: query.Value, disp: string, line_no: i64, collect_slurp: bool, arr: ^query.Value, ev_idx: ^u64,
	) -> (stop: bool, code: int) {
		if collect_slurp {
			if query.append_owned(&w.h, arr, ev) != .Ok { return true, EXIT_RUNTIME }
			return false, EXIT_OK
		}
		wex := cw_extra(w)
		wex.file_name, wex.hook_ctx.file_path, wex.hook_ctx.line_number = disp, disp, line_no
		return dispatch_stream_value(o, cfg, sh, w, osink, emit, stderr_w, ev, disp, ev_idx)
	}

	stream_doc_via_tostream :: proc(
		o: ^Options, cfg: ^Render_Config, sh: ^Shared_Query_State, w: ^Query_Worker, srun: ^jq.Run,
		osink: ^Out_Stream, emit: engine.Emitter, stderr_w: io.Writer,
		dv: query.Value, disp: string, line_no: i64, collect_slurp: bool, arr: ^query.Value, ev_idx: ^u64,
	) -> (stop: bool, code: int) {
		SBridge2 :: struct {
			o: ^Options, cfg: ^Render_Config, sh: ^Shared_Query_State, w: ^Query_Worker,
			osink: ^Out_Stream, emit: engine.Emitter, stderr_w: io.Writer,
			disp: string, line_no: i64, collect_slurp: bool, arr: ^query.Value, ev_idx: ^u64,
			stop: bool, code: int,
		}
		sb := SBridge2{o, cfg, sh, w, osink, emit, stderr_w, disp, line_no, collect_slurp, arr, ev_idx, false, EXIT_OK}
		_ = jq.run_value(srun, dv, proc(d: rawptr, v: query.Value, _: ^query.Heap) -> bool {
			b := (^SBridge2)(d)
			st, cd := dispatch_stream_event(b.o, b.cfg, b.sh, b.w, b.osink, b.emit, b.stderr_w, v, b.disp, b.line_no, b.collect_slurp, b.arr, b.ev_idx)
			if st { b.stop, b.code = true, cd; return false }
			return true
		}, rawptr(&sb))
		return sb.stop, sb.code
	}

	for p in paths {
		if walk_report_unlisted(o, p, stderr_w) {
			has_open_err = true
			continue
		}
		disp := "<stdin>" if p == "-" else p
		sp, fr := detect_file_spec(o, p, alloc)
		e, _ := engine.entry_of_spec(sp)
		ro := read_opts_of(o, sp, nil)

		// True incremental streaming parser for JSON / NDJSON / --seq under --stream / --stream-errors.
		if o.stream && e.id == .Json && !(o.skip_bad && fr == .Lines) {
			js: Json_Streamer
			jok, jdata_err := open_json_streamer(&js, o, p, disp, fr, stdin_override, osink, stderr_w, alloc)
			if !jok {
				if jdata_err { return EXIT_RUNTIME }
				has_open_err = true
				continue
			}
			defer json_streamer_destroy(&js)
			last_disp = disp
			for {
				ev, has, fatal := json_streamer_next(&js, &w.h, stderr_w, osink)
				if fatal {
					return EXIT_RUNTIME
				}
				if !has { break }
				last_nl = js.line
				stop, scode := dispatch_stream_event(o, cfg, sh, w, osink, emit, stderr_w, ev, disp, js.line, collect_slurp, &arr, &ev_idx)
				if stop { return scode }
			}
			if js.had_err && o.skip_bad { had_bad = true }
			last_nl = js.line
			continue
		}

		is_rec_table := e.tabular || .Columnar_Buffered_Write in e.caps
		single_doc_mode := is_rec_table || promote_single_framing(e, fr) == .Single
		v, rok := read_input_view(p, stdin_override, stderr_w, alloc, allow_mmap = !single_doc_mode, max_memory = o.budget.memory, is_binary = entry_skips_magic_decomp(e))
		if !rok {
			if v.data_err { return EXIT_RUNTIME }
			has_open_err = true
			continue
		}
		b := v.data
		last_disp = disp
		last_nl = count_newlines(b)

		if e.id == .Json && len(b) > 0 {
			if seen_non_empty_json && has_utf8_bom(b) {
				_ = out_stream_flush(osink)
				print_located_error(stderr_w, "stury: parse error", disp, b, 0, "Expected a value")
				input_view_release(&v)
				return EXIT_RUNTIME
			}
			seen_non_empty_json = true
		}

		if single_doc_mode {
			owned := v.backing == .Heap
			src_taken := false
			if o.stream && ro.dups == .Default { ro.dups = .All }
			dv, berr, dok := build_doc_val(&w.h, b, sp, ro, alloc, owns_src = owned, xml_arrays = o.xml_arrays, xml_desc = sh.xml_schema_desc, src_taken = &src_taken)
			if berr != nil || !dok {
				if serr_mode && berr != nil {
					emit_stream_err(w, berr, disp, b, e.format, emit, cfg, &arr if collect_slurp else nil)
					input_view_release(&v)
					continue
				}
				code := print_tape_error(stderr_w, disp, berr, b, sp) if berr != nil else EXIT_RUNTIME
				input_view_release(&v)
				return code
			}
			if !src_taken { input_view_release(&v) }
			if is_rec_table && query.type_of(dv) == .Array {
				if c, cs := query.cursor_open(&w.h, dv); cs == .Ok {
					row_i := i64(1)
					for {
						ck, item, more, ns := query.cursor_next(&w.h, &c)
						if ns != .Ok || !more { break }
						query.release(&w.h, ck)
						row_i += 1
						if o.stream {
							stop, scode := stream_doc_via_tostream(o, cfg, sh, w, &srun, osink, emit, stderr_w, item, disp, row_i, collect_slurp, &arr, &ev_idx)
							if stop { query.cursor_close(&c); query.release(&w.h, dv); return scode }
						} else {
							_ = query.append_owned(&w.h, &arr, item)
						}
					}
					query.cursor_close(&c)
				}
				query.release(&w.h, dv)
			} else if o.stream {
				stop, scode := stream_doc_via_tostream(o, cfg, sh, w, &srun, osink, emit, stderr_w, dv, disp, last_nl, collect_slurp, &arr, &ev_idx)
				if stop { return scode }
			} else {
				_ = query.append_owned(&w.h, &arr, dv)
			}
			continue
		}

		eff_fr := promote_single_framing(e, fr)
		it, iok := rec_loop_open(b, sp, eff_fr, ro, o.skip_bad || (eff_fr == .Seq && !serr_mode), disp, io.Writer{} if serr_mode else stderr_w, alloc)
		if !iok {
			if serr_mode { emit_stream_err(w, it.open_err, disp, b, e.format, emit, cfg, &arr if collect_slurp else nil); input_view_release(&v); continue }
			input_view_release(&v)
			return EXIT_RUNTIME
		}

		rec_idx := i64(0)
		file_last_nl := bytes.last_index_byte(b, '\n')
		scan_pos, scan_nl := u64(0), i64(0)
		for rec, rinfo, rerr in rec_loop_next(&it) {
			rec_idx += 1
			if rerr != nil {
				if serr_mode { had_bad = true; emit_stream_err(w, rerr, disp, b, e.format, emit, cfg, &arr if collect_slurp else nil); continue }
				if o.skip_bad || eff_fr == .Seq {
					if o.skip_bad { had_bad = true; bad_cnt += 1 }
					_ = out_stream_flush(osink)
					_ = print_tape_error(stderr_w, disp, rerr, b, sp, ignoring = true)
					if qw != nil && qw.active { _ = quarantine_write_bad(qw, rec_idx, disp, rerr, rec, sp, alloc, b) }
					continue
				}
				rec_loop_close(&it)
				code := print_tape_error(stderr_w, disp, rerr, b, sp)
				input_view_release(&v)
				return code
			}
			rec_copy := slice.clone(rec, alloc)
			dv, berr, bok := build_doc_val(&w.h, rec_copy, sp, ro, alloc, owns_src = true, xml_arrays = o.xml_arrays, xml_desc = sh.xml_schema_desc)
			if berr != nil || !bok {
				delete(rec_copy, alloc)
				rec_loop_close(&it)
				code := print_tape_error(stderr_w, disp, berr, rec, sp, false, b, rinfo.lo) if berr != nil else EXIT_RUNTIME
				input_view_release(&v)
				return code
			}
			rec_line := compute_input_line_number(b, rinfo.hi, file_last_nl, &scan_pos, &scan_nl)
			if !o.stream { _ = query.append_owned(&w.h, &arr, dv); continue }
			stop, scode := stream_doc_via_tostream(o, cfg, sh, w, &srun, osink, emit, stderr_w, dv, disp, rec_line, collect_slurp, &arr, &ev_idx)
			if stop {
				rec_loop_close(&it)
				input_view_release(&v)
				return scode
			}
		}
		tail_err := it.tail_err
		rec_loop_close(&it)
		if tail_err != nil {
			if serr_mode {
				emit_stream_err(w, tail_err, disp, b, e.format, emit, cfg, &arr if collect_slurp else nil)
			} else {
				input_view_release(&v)
				return EXIT_RUNTIME
			}
		}
		input_view_release(&v)
	}
	halted := false
	if collect_slurp {
		run_arr := arr
		arr = query.ABSENT
		wex := cw_extra(w)
		wex.file_name, wex.hook_ctx.file_path, wex.hook_ctx.line_number = last_disp, last_disp, last_nl
		if sh.lang == .Sql {
			defer query.release(&w.h, run_arr)
			ee := stury.session_eval_sql_value(w, run_arr, false, {file_path = last_disp}, emit)
			if ee == .None && sh.sql_prog.exec_mode == .Pipeline {
				ex := cw_extra(w)
				_, ee = stury.session_finish_sql_pipeline(w, emit, ex.file_name if ex != nil else "")
			}
			if ee != .None && ee != .Stopped {
				_ = out_stream_flush(osink)
				fcode := handle_shared_result(o, sh, {err = ee}, last_disp, nil, engine.spec_of_id(.Json), stderr_w, alloc)
				return EXIT_USAGE if has_open_err else fcode
			}
		} else {
			ee := stury.session_run_jq_value(w, &w.run, run_arr, {file_path = last_disp}, emit, true)
			stury.session_merge_outcome(&sh.session, w, {}, ee, true)
			halted = ee == .Halted
		}
	}
	return finish_stream_status(o, sh, osink, stderr_w, bad_cnt, had_bad, has_open_err, halted)
}
