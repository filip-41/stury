package cli

import "core:bytes"
import "core:fmt"
import "core:io"
import "core:slice"
import "core:strings"
import "stury:engine"
import "stury:lang/jq"
import "stury:lib/core/tape"
import "stury:lib/query"

// `input` / `inputs` hook cursor.

@(private = "file")
hook_ctx_close_file :: proc(hc: ^Hook_Ctx) {
	if hc.recs_open { rec_loop_close(&hc.rec_loop); hc.recs_open = false }
	if hc.stream_open { byte_stream_close(&hc.raw_stream); hc.stream_open = false }
	if hc.json_streamer_open { json_streamer_destroy(&hc.json_streamer); hc.json_streamer_open = false }
	if hc.dsv_header != nil { delete(hc.dsv_header, hc.alloc); hc.dsv_header = nil }
	file_policy_ctx_destroy(&hc.cur_policy)
	hc.cur_xml_desc = nil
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
hook_open_fail_data :: proc(hc: ^Hook_Ctx) -> bool {
	hc.open_err_msg = strings.clone("compressed input error", hc.alloc)
	hook_ctx_close_file(hc)
	return false
}

@(private = "file")
hook_open_next_file :: proc(hc: ^Hook_Ctx) -> bool {
	if hc.open_err_msg != "" { delete(hc.open_err_msg, hc.alloc); hc.open_err_msg = "" }
	for hc.file_idx < len(hc.paths) {
		hook_ctx_close_file(hc)
		cur_fidx := hc.file_idx
		raw_p := hc.paths[cur_fidx]
		hc.file_idx += 1
		hc.cur_file_index = i64(hc.base_file_index + cur_fidx)
		hc.doc_index = 0
		hc.next_doc_index = 0
		p, frag_o, _ := resolve_file_sheet_fragment(hc.o, raw_p)
		if walk_report_unlisted(&frag_o, p, hc.stderr_w) {
			hc.has_open_err = true
			continue
		}
		hc.cur_policy = file_policy_ctx_init(&frag_o, p, hc.alloc)
		co := &hc.cur_policy.opts
		disp := "<stdin>" if p == "-" else p
		sp, fr := detect_file_spec(co, p, hc.alloc)
		e, _ := engine.entry_of_spec(sp)
		if hc.raw_lines {
			bs, ok := open_query_byte_stream(p, hc.stdin_override, hc.osink, hc.stderr_w, hc.alloc)
			if !ok { hc.has_open_err = true; continue }
			bs.max_buf = co.budget.memory
			if dok, comp_err := byte_stream_decompress_if_needed(&bs, disp, co.budget.memory, hc.stderr_w, p, opts = co); !dok {
				byte_stream_close(&bs)
				if comp_err { return hook_open_fail_data(hc) }
				hc.has_open_err = true
				continue
			}
			hc.raw_stream, hc.stream_open, hc.file_path, hc.line_number, hc.cur_spec, hc.cur_framing = bs, true, disp, 0, sp, fr
			return true
		}
		if !check_xml_arrays_schema_binding(co, sp, p, hc.stderr_w) {
			hc.has_open_err = true
			hook_ctx_close_file(hc)
			return false
		}
		xml_desc, xml_ok := resolve_file_xml_schema_desc(co, hc.o, e.caps, hc.xml_schema_desc, hc.xml_sc_cache, hc.stdin_override, hc.stderr_w)
		if !xml_ok {
			hc.has_open_err = true
			hook_ctx_close_file(hc)
			return false
		}
		hc.cur_xml_desc = xml_desc
		if co.stream && e.id == .Json && co.json_tolerate == {} {
			js_alloc := hc.budget_alloc if hc.budget_alloc.procedure != nil else hc.alloc
			if jok, jdata_err := open_json_streamer(&hc.json_streamer, co, p, disp, fr, hc.stdin_override, hc.osink, hc.stderr_w, js_alloc); !jok {
				if jdata_err { return hook_open_fail_data(hc) }
				hc.has_open_err = true
				continue
			}
			hc.json_streamer_open, hc.js_prev_bytes = true, 0
			hc.file_path, hc.line_number, hc.cur_spec, hc.cur_framing, hc.cur_tabular = disp, 0, sp, fr, false
			return true
		}
		if p == "-" && hc.stdin_override == nil && !stdin_is_regular(hc.alloc) && e.id == .Json && fr != .Seq && !co.stream {
			bs, ok := byte_stream_open(p, nil, hc.stderr_w, hc.alloc)
			if !ok { hc.has_open_err = true; continue }
			bs.max_buf = co.budget.memory
			bs.flush_before_read = hc.osink
			if dok, comp_err := byte_stream_decompress_if_needed(&bs, disp, co.budget.memory, hc.stderr_w, p, opts = co, spec_hint = sp); !dok {
				byte_stream_close(&bs)
				if comp_err { return hook_open_fail_data(hc) }
				hc.has_open_err = true
				continue
			}
			if berr := byte_stream_strip_leading_bom(&bs); berr != nil {
				byte_stream_close(&bs)
				_ = report_stdin_read_err(hc.osink, hc.stderr_w, berr)
				hc.has_open_err = true
				continue
			}
			if bs.budget_exceeded {
				byte_stream_close(&bs)
				if !hc.quiet_parse_err { _ = report_stream_mem_budget(hc.osink, hc.stderr_w) }
				hc.open_err_msg = strings.clone("memory limit exceeded", hc.alloc)
				hook_ctx_close_file(hc)
				return false
			}
			if hc.pipe_buf.allocator.procedure == nil { hc.pipe_buf = make([dynamic]u8, 0, 1024, hc.alloc) }
			hc.raw_stream, hc.stream_open, hc.pipe_json, hc.pipe_lines_prev, hc.pipe_col_prev = bs, true, true, 0, 0
			hc.file_path, hc.line_number, hc.cur_spec, hc.cur_framing, hc.cur_tabular = disp, 0, sp, fr, false
			return true
		}
		v, ok := read_input_view(p, hc.stdin_override, hc.stderr_w, hc.alloc, max_memory = co.budget.memory, is_binary = entry_skips_magic_decomp(e), opts = co, spec_hint = sp)
		if !ok {
			if v.data_err { return hook_open_fail_data(hc) }
			hc.has_open_err = true
			continue
		}
		buf := v.data
		hc.file_view, hc.file_buf, hc.file_path, hc.line_number, hc.cur_spec, hc.cur_framing, hc.cur_tabular, hc.single_done = v, buf, disp, 0, sp, fr, e.tabular, false
		out_stream_note_input(hc.osink, u64(len(buf)))
		hc.file_last_nl = bytes.last_index_byte(buf, '\n')
		hc.file_scan_pos, hc.file_scan_nl = 0, 0
		if promoted := promote_single_framing(e, fr); promoted != fr { fr, hc.cur_framing = promoted, promoted }
		if _, framed := engine.to_tape_framing(fr); framed && .Columnar_Buffered_Write not_in e.caps {
			serr_mode := co.stream && co.stream_errors
			if fr == .Seq && !co.skip_bad && !serr_mode && !seq_has_valid_leading_rs(buf) {
				if hc.osink != nil { _ = out_stream_flush(hc.osink) }
				_ = report_seq_missing_rs(hc.stderr_w, disp)
				hc.has_open_err = true
				hook_ctx_close_file(hc)
				return false
			}
			rec_err_w := io.Writer{} if (serr_mode || hc.quiet_parse_err) else hc.stderr_w
			it, iok := rec_loop_open(buf, sp, fr, read_opts_of(co, sp, hc.runner, xml_transcoded = v.transcoded), co.skip_bad || (fr == .Seq && !serr_mode), disp, rec_err_w, hc.alloc)
			if !iok {
				if serr_mode { hook_enqueue_stream_err(hc, hc.stream_heap, it.open_err, buf, e.format); hook_ctx_close_file(hc); return true }
				msg_buf: [640]u8
				hc.open_err_msg = strings.clone(format_tape_err_for_jq(msg_buf[:], it.open_err, buf, sp), hc.alloc)
				hook_ctx_close_file(hc)
				return false
			}
			hc.rec_loop, hc.recs_open = it, true
			if e.tabular && it.recs != nil && it.recs.pos > 0 && !co.dsv_in.no_header {
				hc.dsv_header = slice.clone(buf[:it.recs.pos], hc.alloc)
			}
		}
		return true
	}
	hook_ctx_close_file(hc)
	return false
}

@(private = "file")
hook_fail_mem_budget :: proc(hc: ^Hook_Ctx, h: ^query.Heap, disp: string, fail_heap := true) -> (query.Value, bool, query.Status) {
	if !hc.quiet_parse_err && hc.stderr_w.procedure != nil {
		d := disp if disp != "" else "<stdin>"
		fmt.wprintf(hc.stderr_w, "stury: budget exceeded (%s): input exceeds memory limit (--max-memory)\n", d)
	}
	if fail_heap {
		_ = query.fail(h, .Memory, .None)
	}
	return query.NULL, true, .Error
}

@(private = "file")
hook_raw_text_val :: proc(hc: ^Hook_Ctx, h: ^query.Heap, raw: []u8, force_budget_msg := false) -> (query.Value, bool, query.Status) {
	v, st := make_sanitized_text_val(h, raw, hc.alloc)
	if st != .Ok && (h.err.kind == .Memory || force_budget_msg) {
		_, _, _ = hook_fail_mem_budget(hc, h, hc.file_path, fail_heap = false)
	}
	return v, true, st
}

@(private)
hook_next_input :: proc(hc: ^Hook_Ctx, h: ^query.Heap) -> (query.Value, bool, query.Status) {
	if hc.slurp_inputs {
		if hc.slurp_done { return query.ABSENT, false, .Ok }
		hc.slurp_done = true
		if hc.raw_lines {
			sb := strings.builder_make(hc.alloc)
			defer strings.builder_destroy(&sb)
			max_mem := hc.o.budget.memory
			for p, pi in hc.paths {
				if walk_report_unlisted(hc.o, p, hc.stderr_w) {
					hc.has_open_err = true
					continue
				}
				disp := "<stdin>" if p == "-" else p
				rem_mem := max_mem
				if max_mem > 0 {
					used := u64(strings.builder_len(sb))
					if used >= max_mem {
						return hook_fail_mem_budget(hc, h, disp)
					}
					rem_mem = max_mem - used
				}
				v, rok := read_input_view(p, hc.stdin_override, hc.stderr_w, hc.alloc, allow_mmap = max_mem == 0, max_memory = rem_mem, opts = hc.o)
				if !rok {
					if v.data_err {
						hook_raise_msg(h, "compressed input error")
						return query.NULL, true, .Error
					}
					hc.has_open_err = true
					continue
				}
				if max_mem > 0 && u64(len(v.data)) > rem_mem {
					input_view_release(&v)
					return hook_fail_mem_budget(hc, h, disp)
				}
				out_stream_note_input(hc.osink, u64(len(v.data)))
				hc.file_path = disp
				hc.cur_file_index = i64(hc.base_file_index + pi)
				hc.doc_index = 0
				hc.line_number = count_newlines(v.data)
				_, _ = io.write(strings.to_writer(&sb), v.data)
				input_view_release(&v)
			}
			return hook_raw_text_val(hc, h, transmute([]u8)strings.to_string(sb), max_mem > 0)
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
							hc.doc_index = hc.next_doc_index
							hc.next_doc_index += 1
							v, more, st := hook_raw_text_val(hc, h, hc.pending_raw[:])
							clear(&hc.pending_raw)
							return v, more, st
						}
						return query.ABSENT, false, .Ok
					}
				}
				line: string
				has, had_nl, err := byte_stream_next_raw_line(&hc.raw_stream, &line)
				if hc.raw_stream.budget_exceeded {
					if !hc.quiet_parse_err { _ = report_stream_mem_budget(hc.osink, hc.stderr_w) }
					_ = query.fail(h, .Memory, .None)
					hook_ctx_close_file(hc)
					return query.NULL, true, .Error
				}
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
				hc.doc_index = hc.next_doc_index
				hc.next_doc_index += 1
				raw := transmute([]u8)line
				if len(hc.pending_raw) > 0 {
					append(&hc.pending_raw, line)
					raw = hc.pending_raw[:]
				}
				v, more, st := hook_raw_text_val(hc, h, raw)
				out_stream_note_input(hc.osink, u64(len(raw)))
				clear(&hc.pending_raw)
				return v, more, st
			}
		}
		if hc.json_streamer_open {
			ev, has, fatal := json_streamer_next(&hc.json_streamer, h, err_w, hc.osink)
			out_stream_note_input(hc.osink, hc.json_streamer.bytes_read - hc.js_prev_bytes)
			hc.js_prev_bytes = hc.json_streamer.bytes_read
			if fatal {
				if hc.json_streamer.oom {
					hook_ctx_close_file(hc)
					return query.NULL, true, .Error
				}
				if hc.json_streamer.framing_err {
					hc.has_open_err = true
					hook_ctx_close_file(hc)
					return query.ABSENT, false, .Ok
				}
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
			hc.doc_index = hc.next_doc_index
			hc.next_doc_index += 1
			return ev, true, .Ok
		}
		if hc.pipe_json {
			has, start_line, start_col, rerr := byte_stream_next_json_value(&hc.raw_stream, &hc.pipe_buf, &hc.pipe_lines_prev, &hc.pipe_col_prev)
			if hc.raw_stream.budget_exceeded {
				if !hc.quiet_parse_err { _ = report_stream_mem_budget(hc.osink, hc.stderr_w) }
				_ = query.fail(h, .Memory, .None)
				hook_ctx_close_file(hc)
				return query.NULL, true, .Error
			}
			if rerr != nil {
				hook_raise_msg(h, format_os_error(rerr))
				hook_ctx_close_file(hc)
				return query.NULL, true, .Error
			}
			if !has { hook_ctx_close_file(hc); continue }
			rec := hc.pipe_buf[:]
			out_stream_note_input(hc.osink, u64(len(rec)))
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
			buf_copy, cerr := slice.clone(rec, hc.alloc)
			if cerr != nil {
				_ = query.fail(h, .Memory, .None)
				hook_ctx_close_file(hc)
				return query.NULL, true, .Error
			}
			v, berr, mem_ok := build_doc_val(h, buf_copy, hc.cur_spec, read_opts_of(&hc.cur_policy.opts, hc.cur_spec, nil, xml_transcoded = hc.raw_stream.transcoded), hc.alloc, owns_src = true)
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
			hc.doc_index = hc.next_doc_index
			hc.next_doc_index += 1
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
				co := &hc.cur_policy.opts
				ignoring := co.skip_bad || hc.cur_framing == .Seq
				if ignoring || !hc.quiet_parse_err {
					if hc.osink != nil { _ = out_stream_flush(hc.osink) }
					_ = print_tape_error(hc.stderr_w if ignoring else err_w, hc.file_path, rerr, hc.file_buf, hc.cur_spec, ignoring)
				}
				if co.skip_bad { hc.bad_cnt += 1 }
				if hc.qw != nil && hc.qw.active { _ = quarantine_write_bad(hc.qw, hc.bad_cnt, hc.file_path, rerr, rec, hc.cur_spec, hc.alloc, hc.file_buf) }
				if ignoring { continue }
				hook_raise_tape_err(h, rerr, hc.file_buf, hc.cur_spec)
				hook_ctx_close_file(hc)
				return query.NULL, true, .Error
			}
			co := &hc.cur_policy.opts
			ro := read_opts_of(co, hc.cur_spec, nil, xml_transcoded = hc.file_view.transcoded)
			if hc.rec_loop.is_bstury {
				bdoc, berr := rec_loop_build_doc(&hc.rec_loop, rec, ro, hc.alloc)
				if berr != nil {
					if serr_mode {
						re, _ := engine.entry_of_spec(hc.cur_spec)
						hook_enqueue_stream_err(hc, h, berr, hc.file_buf, re.format)
						continue
					}
					if !hc.quiet_parse_err {
						_ = print_tape_error(err_w, hc.file_path, berr, hc.file_buf, hc.cur_spec)
					}
					hook_raise_tape_err(h, berr, hc.file_buf, hc.cur_spec)
					hook_ctx_close_file(hc)
					return query.NULL, true, .Error
				}
				v, vst := query.document_value(h, bdoc, owned = true)
				if vst != .Ok {
					tape.destroy_document(&bdoc)
					_ = query.fail(h, .Memory, .None)
					hook_ctx_close_file(hc)
					return query.NULL, true, .Error
				}
				dv = v
				hc.line_number = i64(hc.rec_loop.last_doc_idx) + 1
				hc.doc_index = hc.next_doc_index
				hc.next_doc_index += 1
				return dv, true, .Ok
			}
			buf_copy: []u8
			alloc_ok := false
			if hc.cur_tabular {
				if tmp, aerr := make([]u8, len(hc.dsv_header) + len(rec), hc.alloc); aerr == nil {
					buf_copy = tmp
					copy(buf_copy, hc.dsv_header)
					copy(buf_copy[len(hc.dsv_header):], rec)
					alloc_ok = true
				}
			} else {
				if tmp, aerr := slice.clone(rec, hc.alloc); aerr == nil {
					buf_copy = tmp
					alloc_ok = true
				}
			}
			if !alloc_ok {
				_ = query.fail(h, .Memory, .None)
				hook_ctx_close_file(hc)
				return query.NULL, true, .Error
			}
			v, berr, mem_ok := build_doc_val(h, buf_copy, hc.cur_spec, ro, hc.alloc, owns_src = true, xml_arrays = co.xml_arrays, xml_desc = hc.cur_xml_desc, with_attrs = co.with_attrs)
			if berr != nil || !mem_ok {
				delete(buf_copy, hc.alloc)
				if berr != nil && serr_mode {
					re, _ := engine.entry_of_spec(hc.cur_spec)
					hook_enqueue_stream_err(hc, h, berr, rec, re.format)
					continue
				}
				if berr != nil {
					if hc.cur_tabular {
						adj_err, use_row := rebase_tape_err(berr, u64(len(hc.dsv_header)))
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
			hc.doc_index = hc.next_doc_index
			hc.next_doc_index += 1
		} else {
			ce, cok := engine.entry_of_spec(hc.cur_spec)
			is_col := cok && .Columnar_Buffered_Write in ce.caps
			src_copy, cerr := slice.clone(hc.file_buf, hc.alloc)
			if cerr != nil {
				_ = query.fail(h, .Memory, .None)
				hook_ctx_close_file(hc)
				return query.NULL, true, .Error
			}
			co := &hc.cur_policy.opts
			v, berr, mem_ok := build_doc_val(h, src_copy, hc.cur_spec, read_opts_of(co, hc.cur_spec, hc.runner, xml_transcoded = hc.file_view.transcoded), hc.alloc, owns_src = true, xml_arrays = co.xml_arrays, xml_desc = hc.cur_xml_desc, with_attrs = co.with_attrs)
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
			hc.doc_index = hc.next_doc_index
			hc.next_doc_index += 1
			if is_col && query.type_of(dv) == .Array {
				if hc.stream_events.allocator.procedure == nil { hc.stream_events.allocator = hc.alloc }
				hc.stream_heap = h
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
