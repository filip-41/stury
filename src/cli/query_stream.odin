package cli

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:io"
import "core:os"
import "core:sync"
import "core:time"
import "stury:engine"
import "stury:host"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:stury"

@(private)
open_query_byte_stream :: proc(p: string, stdin_override: Maybe([]u8), osink: ^Out_Stream, stderr_w: io.Writer, alloc: runtime.Allocator) -> (bs: Byte_Stream, ok: bool) {
	bs, ok = byte_stream_open(p, stdin_override, stderr_w, alloc)
	if ok && p == "-" && stdin_override == nil && !stdin_is_regular(alloc) {
		bs.flush_before_read = osink
	}
	return bs, ok
}

@(private)
open_json_streamer :: proc(js: ^Json_Streamer, o: ^Options, p, disp: string, fr: engine.Framing, stdin_override: Maybe([]u8), osink: ^Out_Stream, stderr_w: io.Writer, alloc: runtime.Allocator) -> (ok: bool, data_err: bool) {
	bs, bok := open_query_byte_stream(p, stdin_override, osink, stderr_w, alloc)
	if !bok { return false, false }
	bs.max_buf = o.budget.memory
	dok, comp_err := byte_stream_decompress_if_needed(&bs, disp, o.budget.memory, stderr_w, p, opts = o, spec_hint = engine.spec_of_id(.Json))
	if !dok {
		byte_stream_close(&bs)
		return false, comp_err
	}
	json_streamer_init(js, bs, disp, o.seq || fr == .Seq, o.stream_errors, o.skip_bad, int(o.budget.depth), alloc, refuse_dups = o.dups == .Refuse)
	return true, false
}

@(private)
make_sanitized_text_val :: proc(h: ^query.Heap, raw: []u8, alloc: runtime.Allocator) -> (query.Value, query.Status) {
	safe_s, safe_own := sanitize_utf8_text(raw, alloc)
	v, st := query.text_value(h, safe_s)
	if safe_own { delete(safe_s, alloc) }
	return v, st
}

// Rebuilds one DSV data row against its header inside reusable `comb_buf`, rebasing any tape error.
@(private, optimization_mode = "favor_size")
build_dsv_row_doc :: proc(
	comb_buf: ^[dynamic]u8, hdr, row: []u8, sp: engine.Spec, ro: tape.Options, alloc: runtime.Allocator,
) -> (doc: tape.Document, err: tape.Error, in_row, oom: bool) {
	clear(comb_buf)
	hdr_len := len(hdr)
	if hdr_len > 0 {
		if _, aerr := append(comb_buf, ..hdr); aerr != nil { return {}, nil, false, true }
		if hdr[hdr_len - 1] != '\n' {
			if _, aerr := append(comb_buf, '\n'); aerr != nil { return {}, nil, false, true }
			hdr_len += 1
		}
	}
	if _, aerr := append(comb_buf, ..row); aerr != nil { return {}, nil, false, true }
	d, berr := engine.build(comb_buf[:], sp, ro, alloc)
	if berr != nil {
		adj_err, row_hit := rebase_tape_err(berr, u64(hdr_len))
		return {}, adj_err, row_hit, false
	}
	return d, nil, false, false
}

@(private)
validate_or_refuse_dups :: proc(src: []u8, sp: engine.Spec, ro: tape.Options, alloc: runtime.Allocator) -> tape.Error {
	if ro.dups == .Refuse {
		doc, berr := engine.build(src, sp, ro, alloc)
		if berr == nil { tape.destroy_document(&doc) }
		return berr
	}
	return engine.validate(src, sp, ro, alloc)
}

@(private)
rebase_tape_err :: proc "contextless" (err: tape.Error, base: u64) -> (adj: tape.Error, in_range: bool) {
	adj = err
	at: ^u64
	#partial switch &e in adj {
	case tape.Fault:    at = &e.at
	case tape.Exceeded: at = &e.at
	}
	if at != nil && at^ != tape.NO_BYTE {
		if at^ < base { return err, false }
		at^ -= base
	}
	return adj, true
}

@(private, optimization_mode = "favor_size")
set_doc_origin :: proc(doc: ^tape.Document, origin: tape.Origin) {
	if doc.ext == nil {
		ext, err := tape.ext_make({}, doc.allocator)
		if err != nil {
			return
		}
		doc.ext = ext
	}
	doc.ext.origin = origin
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

@(private)
explain_serial_records :: proc(
	o: ^Options, plan: ^query.Plan, sp: engine.Spec, eff_fr: engine.Framing, use_partial: bool,
	stderr_w: io.Writer, alloc: runtime.Allocator,
) {
	if !o.explain { return }
	dec := engine.decide(plan, sp, eff_fr, {
		dups = o.dups, where_mode = needs_provenance(o),
		disable_projection_direct = true, avail_callbacks = engine.AVAIL_EVAL_ONLY,
	})
	dec.kind, dec.parallel, dec.primary_why = .Records_Serial, false, .Records_Framing
	dec.demand_mode = .Partial if use_partial else .Whole
	dec.whys -= {.Conditional_Whole_Hit, .Hint_No_Eval_Pred}
	dec.whys += {.Records_Framing}
	explain_decision(stderr_w, plan, &dec, alloc)
}

@(private)
report_stdin_read_err :: proc(osink: ^Out_Stream, stderr_w: io.Writer, err: os.Error) -> int {
	if osink != nil { _ = out_stream_flush(osink) }
	if stderr_w.procedure != nil {
		fmt.wprintf(stderr_w, "stury: error: reading stdin: %s\n", format_os_error(err))
	}
	return EXIT_USAGE
}

@(private)
report_stream_mem_budget :: proc(osink: ^Out_Stream, stderr_w: io.Writer) -> int {
	if osink != nil { _ = out_stream_flush(osink) }
	if stderr_w.procedure != nil {
		fmt.wprintln(stderr_w, "stury: budget exceeded: memory limit exceeded (--max-memory)")
	}
	return EXIT_RUNTIME
}

@(private)
open_stdin_byte_stream :: proc(
	o: ^Options,
	sp: engine.Spec,
	strip_bom: bool,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> (bs: Byte_Stream, ok: bool, data_err: bool) {
	bs, ok = byte_stream_open("-", nil, stderr_w, alloc)
	if !ok { return {}, false, false }
	bs.flush_before_read = osink
	bs.max_buf = o.budget.memory
	if dok, cerr := byte_stream_decompress_if_needed(&bs, "<stdin>", o.budget.memory, stderr_w, "-", opts = o, spec_hint = sp); !dok {
		byte_stream_close(&bs)
		return {}, false, cerr
	}
	if strip_bom {
		if berr := byte_stream_strip_leading_bom(&bs); berr != nil {
			byte_stream_close(&bs)
			_ = report_stdin_read_err(osink, stderr_w, berr)
			return {}, false, false
		}
		if bs.budget_exceeded {
			byte_stream_close(&bs)
			_ = report_stream_mem_budget(osink, stderr_w)
			return {}, false, true
		}
	}
	return bs, true, false
}

// Reports whether `span` ends with a bare number token (no trailing whitespace),
// which RFC 7464 treats as a possibly truncated number.
@(private)
seq_is_cut_number :: proc(span: []u8, sp: engine.Spec, ro: tape.Options, alloc: runtime.Allocator, already_valid := false) -> bool {
	if len(span) == 0 { return false }
	last_b := span[len(span) - 1]
	if last_b == ' ' || last_b == '\t' || last_b == '\r' || last_b == '\n' { return false }
	trimmed := bytes.trim_left_space(span)
	if len(trimmed) == 0 { return false }
	first := trimmed[0]
	if first != '-' && first != '+' && (first < '0' || first > '9') && first != 'N' && first != 'I' { return false }
	if already_valid { return true }
	vro := ro
	vro.dups = .Default
	return engine.validate(span, sp, vro, alloc) == nil
}

@(private)
report_stream_bad_record :: proc(
	osink: ^Out_Stream,
	qw: ^Quarantine_Writer,
	stderr_w: io.Writer,
	disp: string,
	rec_no: i64,
	err: tape.Error,
	rec: []u8,
	sp: engine.Spec,
	alloc: runtime.Allocator,
	ignoring := false,
	place_src: []u8 = nil,
	place_off: u64 = 0,
	line_offset: i64 = 0,
	col_offset: i64 = 0,
	located_msg := "",
	located_off: u64 = 0,
	err_src: []u8 = nil,
	err_line_offset_override: Maybe(i64) = nil,
) {
	if osink != nil { _ = out_stream_flush(osink) }
	psrc_print := err_src if len(err_src) > 0 else rec
	pl_line := err_line_offset_override.? or_else line_offset
	if located_msg != "" {
		prefix := "stury: ignoring parse error" if ignoring else "stury: parse error"
		print_located_error(stderr_w, prefix, disp, psrc_print, located_off, located_msg, line_offset = pl_line, col_offset = col_offset)
	} else {
		_ = print_tape_error(stderr_w, disp, err, psrc_print, sp, ignoring = ignoring, place_src = place_src, place_off = place_off, line_offset = pl_line, col_offset = col_offset)
	}
	if qw != nil && qw.active {
		_ = quarantine_write_bad(qw, rec_no, disp, err, rec, sp, alloc, place_src = place_src, place_off = place_off, line_offset = line_offset, col_offset = col_offset)
	}
}

// ---- Capability-driven streaming stdin path

@(private = "file")
PIPE_BATCH_MIN :: 64 * 1024
@(private = "file")
PIPE_BATCH_TARGET :: 4 << 20

@(private = "file")
is_dsv_blank_row :: #force_inline proc "contextless" (row: []u8) -> bool {
	return len(row) == 0 || (len(row) == 1 && row[0] == '\n') || (len(row) == 2 && row[0] == '\r' && row[1] == '\n')
}

@(private = "file")
capture_first_record :: proc(
	dst: ^[dynamic]u8,
	kind: engine.Stream_Frame_Kind,
	batch, hdr_buf: []u8,
	sp: engine.Spec,
	frame_opts: engine.Frame_Options,
) {
	if dst == nil || len(dst^) > 0 || len(batch) == 0 { return }
	if kind == .Dsv_Lines && len(hdr_buf) > 0 {
		rem := batch
		fst: engine.Record_Framer
		for len(rem) > 0 {
			rf := engine.next_record_span(rem, true, .Dsv_Lines, sp, frame_opts, &fst)
			if rf.status != .Ready { break }
			row := rem[rf.lo:rf.hi]
			rem = rem[rf.consume:]
			if is_dsv_blank_row(row) || (frame_opts.comment != 0 && row[0] == frame_opts.comment) {
				continue
			}
			if len(hdr_buf) + len(row) <= 65536 {
				_, _ = append(dst, ..hdr_buf)
				_, _ = append(dst, ..row)
			}
			return
		}
		return
	}
	if kind == .Lines {
		for p := 0; p < len(batch); {
			nl := bytes.index_byte(batch[p:], '\n')
			end := (p + nl) if nl >= 0 else len(batch)
			line := batch[p:end]
			if len(line) > 0 && line[len(line) - 1] == '\r' {
				line = line[:len(line) - 1]
			}
			if len(bytes.trim_space(line)) > 0 {
				if len(line) <= 65536 {
					_, _ = append(dst, ..line)
				}
				return
			}
			p = (end + 1) if nl >= 0 else len(batch)
		}
		return
	}
	if len(batch) <= 65536 {
		_, _ = append(dst, ..batch)
	}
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
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	first_rec_out: ^[dynamic]u8 = nil,
	runner: ^tape.Runner = nil,
	base_runner: ^tape.Runner = nil,
	lazy_pool: ^host.Pool = nil,
	has_lazy_pool: ^bool = nil,
	parallel_allowed := false,
) -> (handled, had_bad: bool, exit_code: int) {
	if o.each || o.null_input || o.raw_input || o.slurp || o.stream { return false, false, EXIT_OK }
	sh := sh_of(worker)
	wex := cw_extra(worker)
	if plan != nil && .Inputs in sh.serial_flags { return false, false, EXIT_OK }
	if sh.lang == .Sq && stury.sq_program_raw_only(sh.session.sq_prog) { return false, false, EXIT_OK }

	sp, fr, explicit_spec := detect_file_spec_info(o, "-", alloc)
	e, _ := engine.entry_of_spec(sp)
	is_pipe := !stdin_is_regular(alloc)
	kind := engine.stream_frame_kind(e, fr, is_pipe)
	if kind == .None || (kind == .Json_Values && needs_provenance(o)) {
		return false, false, EXIT_OK
	}

	bs, ok := byte_stream_open("-", nil, stderr_w, alloc)
	if !ok { return true, false, EXIT_USAGE }
	defer byte_stream_close(&bs)
	bs.max_buf = o.budget.memory

	Tab_Flush_Ctx :: struct { w: ^Query_Worker, osink: ^Out_Stream, stderr_w: io.Writer, alloc: runtime.Allocator, err_code: int }
	tab_flush_ctx := Tab_Flush_Ctx{w = worker, osink = osink, stderr_w = stderr_w, alloc = alloc}
	tab_flush_fn :: proc(d: rawptr) {
		tc := (^Tab_Flush_Ctx)(d)
		if code := flush_pipe_tab(tc.w, tc.osink, tc.stderr_w, tc.alloc); code != EXIT_OK && tc.err_code == EXIT_OK {
			tc.err_code = code
		}
	}
	if is_pipe {
		bs.flush_before_read = osink
		if cfg.to_tabular && !o.grow_header {
			bs.before_read_fn = tab_flush_fn
			bs.before_read_data = &tab_flush_ctx
		}
	}

	need_pipe_probe := kind == .Json_Values && !explicit_spec
	if need_pipe_probe {
		if dok, comp_err := byte_stream_decompress_if_needed(&bs, "<stdin>", o.budget.memory, stderr_w, "-", opts = o, spec_hint = nil); !dok {
			return true, false, EXIT_RUNTIME if comp_err else EXIT_USAGE
		}
		pe, pfr, was_probed, perr := byte_stream_probe_format(&bs, alloc)
		if bs.budget_exceeded { return true, false, report_stream_mem_budget(osink, stderr_w) }
		if perr != nil { return true, false, report_stdin_read_err(osink, stderr_w, perr) }
		if was_probed {
			b, drain_ok, drain_data_err := byte_stream_take_drained(&bs, "<stdin>", o.budget.memory, stderr_w, alloc)
			if !drain_ok {
				return true, false, EXIT_RUNTIME if drain_data_err else EXIT_USAGE
			}
			defer delete(b, alloc)
			probed_sp := promote_yaml_spec(o, pe.spec)
			probed_fr := pfr
			cur_runner := ensure_lazy_pool(base_runner, lazy_pool, has_lazy_pool, o, i64(len(b))) if (runner == nil && parallel_allowed && lazy_pool != nil && len(b) >= parallel_min_bytes_of(o)) else runner
			bad_ctx: Quarantine_Bad_Ctx
			_ = take_dropped_facts(cfg)
			res := exec_query_on_bytes(o, cfg, plan, sh, worker, osink, emit, qw, cur_runner, b, "<stdin>", probed_sp, probed_fr, 0, 1, &bad_ctx, stderr_w, alloc, xml_transcoded = bs.transcoded, probed = true)
			flush_deferred_errs(sh, osink, stderr_w)
			if res.err == .None || res.err == .Stopped {
				flush_dropped_facts(o, cfg, stderr_w, "<stdin>")
				maybe_write_inferred_facts_note(o, nil, stderr_w, "<stdin>", probed_sp)
			}
			if res.err == .Halted {
				return true, res.bad_records > 0, emit_halt_outcome(sh, worker, osink, stderr_w)
			}
			if res.err != .None && res.err != .Stopped {
				_ = out_stream_flush(osink)
				fcode := handle_shared_result(o, sh, res, "<stdin>", b, probed_sp, stderr_w, alloc)
				return true, res.bad_records > 0, fcode
			}
			if o.skip_bad { print_bad_records_skipped(osink, stderr_w, u64(res.bad_records)) }
			return true, res.bad_records > 0, EXIT_OK
		}
	} else {
		if dok, comp_err := byte_stream_decompress_if_needed(&bs, "<stdin>", o.budget.memory, stderr_w, "-", opts = o, spec_hint = sp); !dok {
			return true, false, EXIT_RUNTIME if comp_err else EXIT_USAGE
		}
	}
	if berr := byte_stream_strip_leading_bom(&bs); berr != nil {
		return true, false, report_stdin_read_err(osink, stderr_w, berr)
	}
	if bs.budget_exceeded { return true, false, report_stream_mem_budget(osink, stderr_w) }

	frame_opts := engine.Frame_Options{
		delim       = o.dsv_in.delimiter,
		comment     = o.dsv_in.comment,
		lazy_quotes = .Bare_Quote in o.dsv_tolerate,
	}
	ro := read_opts_of(o, sp, nil, xml_transcoded = bs.transcoded)
	if o.budget.memory > 0 { ro.scratch = sh.budget_alloc }

	hdr_buf: [dynamic]u8
	hdr_buf.allocator = alloc
	defer delete(hdr_buf)
	hdr_start_line, hdr_lines := i64(0), i64(0)
	hdr_input_bytes := u64(0)
	line_base := i64(1)

	if kind == .Dsv_Lines && !o.dsv_in.no_header {
		hdr_framer: engine.Record_Framer
		for {
			hspan, hfr, hhas, herr := byte_stream_next_frame(&bs, .Dsv_Lines, sp, frame_opts, &hdr_framer)
			if tab_flush_ctx.err_code != EXIT_OK { return true, false, tab_flush_ctx.err_code }
			if bs.budget_exceeded { return true, false, report_stream_mem_budget(osink, stderr_w) }
			if herr != nil { return true, false, report_stdin_read_err(osink, stderr_w, herr) }
			if !hhas { break }
			out_stream_note_input(osink, u64(len(hspan)))
			hdr_input_bytes += u64(len(hspan))
			nl_cnt := count_newlines(hspan)
			if is_dsv_blank_row(hspan) {
				line_base += nl_cnt
				continue
			}
			if frame_opts.comment != 0 && hspan[0] == frame_opts.comment {
				if cerr := engine.validate(hspan, sp, ro, alloc); cerr != nil {
					_ = out_stream_flush(osink)
					_ = print_tape_error(stderr_w, "<stdin>", cerr, hspan, sp, line_offset = hfr.start_line)
					return true, false, EXIT_RUNTIME
				}
				line_base += nl_cnt
				continue
			}
			hdr_start_line = hfr.start_line
			if _, aerr := append(&hdr_buf, ..hspan); aerr != nil {
				_ = out_stream_flush(osink)
				fmt.wprintln(stderr_w, "stury: error: out of memory")
				return true, false, EXIT_RUNTIME
			}
			if len(hdr_buf) > 0 && hdr_buf[len(hdr_buf) - 1] != '\n' {
				if _, aerr := append(&hdr_buf, '\n'); aerr != nil {
					_ = out_stream_flush(osink)
					fmt.wprintln(stderr_w, "stury: error: out of memory")
					return true, false, EXIT_RUNTIME
				}
			}
			hdr_lines = count_newlines(hdr_buf[:])
			line_base += nl_cnt
			if hberr := validate_or_refuse_dups(hdr_buf[:], sp, ro, alloc); hberr != nil {
				_ = out_stream_flush(osink)
				_ = print_tape_error(stderr_w, "<stdin>", hberr, hdr_buf[:], sp, line_offset = hdr_start_line)
				return true, false, EXIT_RUNTIME
			}
			break
		}
	}

	batch_buf: [dynamic]u8
	batch_buf.allocator = alloc
	defer delete(batch_buf)

	json_framer: engine.Record_Framer
	rec_no := i64(0)
	stream_nodes_used := u64(0)
	bad_cnt := 0
	batch_idx := 0
	cur_runner := runner
	seen_seq_rs := false
	tab_hdr_emitted := false
	has_dec := false
	stream_t0 := time.tick_now() if o.explain_analyze else {}
	stream_stats := engine.Exec_Stats{source = "<stdin>", bytes_in = hdr_input_bytes, bytes_scanned = hdr_input_bytes}
	stats_accum_ptr: ^engine.Exec_Stats = &stream_stats if o.explain_analyze else nil

	wex.stream_stdin = true
	defer {
		wex.stream_stdin = false
		wex.rec_index_offset = 0
		wex.has_pipe_line = false
	}

	for {
		if kind == .Dsv_Lines && !o.dsv_in.no_header && len(hdr_buf) == 0 {
			break
		}
		batch: []u8
		rframe: engine.Record_Frame
		has: bool
		consume_after := false
		if kind == .Json_Values {
			rerr: os.Error
			batch, rframe, has, rerr = byte_stream_next_frame(&bs, .Json_Values, sp, frame_opts, &json_framer)
			if tab_flush_ctx.err_code != EXIT_OK { return true, bad_cnt > 0, tab_flush_ctx.err_code }
			if bs.budget_exceeded { return true, bad_cnt > 0, report_stream_mem_budget(osink, stderr_w) }
			if rerr != nil { return true, bad_cnt > 0, report_stdin_read_err(osink, stderr_w, rerr) }
		} else {
			target := 1 if o.unbuffered else PIPE_BATCH_TARGET
			batch, rframe, has = byte_stream_next_engine_batch(&bs, target, kind, sp, frame_opts)
			if tab_flush_ctx.err_code != EXIT_OK { return true, bad_cnt > 0, tab_flush_ctx.err_code }
			if bs.budget_exceeded { return true, bad_cnt > 0, report_stream_mem_budget(osink, stderr_w) }
			if bs.err != nil { return true, bad_cnt > 0, report_stdin_read_err(osink, stderr_w, bs.err) }
			consume_after = true
		}
		if !has { break }

		if kind == .Seq && !o.skip_bad && !seq_check_leading_rs_chunk(batch, &seen_seq_rs) {
			_ = out_stream_flush(osink)
			_ = report_seq_missing_rs(stderr_w, "<stdin>")
			return true, bad_cnt > 0, EXIT_USAGE
		}

		// Never silently strip a mid-stream UTF-8 BOM (leading stream BOM was already stripped once).
		if kind != .Dsv_Lines && has_utf8_bom(batch) {
			if kind == .Lines {
				nl := bytes.index_byte(batch, '\n')
				line_end := (nl + 1) if nl >= 0 else len(batch)
				line := batch[:nl if nl >= 0 else len(batch)]
				if len(line) > 0 && line[len(line) - 1] == '\r' { line = line[:len(line) - 1] }
				f := tape.Fault{at = 0, kind = .Bad_Char}
				report_stream_bad_record(osink, qw, stderr_w, "<stdin>", rec_no + 1, f, line, sp, alloc, ignoring = o.skip_bad, line_offset = line_base - 1, located_msg = "Expected a value")
				if !o.skip_bad { return true, bad_cnt > 0, EXIT_RUNTIME }
				bad_cnt += 1
				rec_no += 1
				line_base += 1
				if consume_after { byte_stream_consume(&bs, line_end) }
				continue
			} else if kind == .Seq {
				rs := bytes.index_byte(batch, 0x1e)
				span_end := rs if rs >= 0 else len(batch)
				seg := batch[:span_end]
				f := tape.Fault{at = 0, kind = .Bad_Char}
				report_stream_bad_record(osink, qw, stderr_w, "<stdin>", rec_no + 1, f, seg, sp, alloc, ignoring = o.skip_bad, line_offset = line_base - 1, located_msg = "Expected a value")
				if !o.skip_bad { return true, bad_cnt > 0, EXIT_RUNTIME }
				bad_cnt += 1
				rec_no += 1
				line_base += count_newlines(seg)
				if consume_after { byte_stream_consume(&bs, span_end) }
				continue
			} else if kind == .Json_Values {
				f := tape.Fault{at = 0, kind = .Bad_Char}
				report_stream_bad_record(osink, qw, stderr_w, "<stdin>", rec_no + 1, f, batch, sp, alloc, ignoring = o.skip_bad, line_offset = rframe.start_line, col_offset = rframe.start_col, located_msg = "Expected a value")
				if !o.skip_bad { return true, bad_cnt > 0, EXIT_RUNTIME }
				bad_cnt += 1
				rec_no += 1
				continue
			}
		}

		capture_first_record(first_rec_out, kind, batch, hdr_buf[:], sp, frame_opts)

		if len(batch) >= PIPE_BATCH_MIN && cur_runner == nil && parallel_allowed && lazy_pool != nil {
			cur_runner = ensure_lazy_pool(base_runner, lazy_pool, has_lazy_pool, o)
		}

		exec_buf: []u8
		exec_fr: engine.Framing
		eff_line_off: i64
		bad_line_off: i64
		err_col_off := i64(0)
		hdr_bytes_val := u64(0)
		if kind == .Dsv_Lines && len(hdr_buf) > 0 {
			clear(&batch_buf)
			if _, aerr := append(&batch_buf, ..hdr_buf[:]); aerr != nil {
				_ = out_stream_flush(osink)
				fmt.wprintln(stderr_w, "stury: error: out of memory")
				return true, bad_cnt > 0, EXIT_RUNTIME
			}
			if _, aerr := append(&batch_buf, ..batch); aerr != nil {
				_ = out_stream_flush(osink)
				fmt.wprintln(stderr_w, "stury: error: out of memory")
				return true, bad_cnt > 0, EXIT_RUNTIME
			}
			exec_buf = batch_buf[:]
			exec_fr = .Lines
			hdr_bytes_val = u64(len(hdr_buf))
			eff_line_off = (line_base - 1) - hdr_lines
			bad_line_off = line_base - 1
		} else if kind == .Dsv_Lines && len(hdr_buf) == 0 && has_utf8_bom(batch) {
			// Leading stream BOM was already stripped once; prefix an empty line so `dsv.records_open`
			// preserves a literal mid-stream (or duplicate) UTF-8 BOM as cell bytes.
			clear(&batch_buf)
			if _, aerr := append(&batch_buf, '\n'); aerr != nil {
				_ = out_stream_flush(osink)
				fmt.wprintln(stderr_w, "stury: error: out of memory")
				return true, bad_cnt > 0, EXIT_RUNTIME
			}
			if _, aerr := append(&batch_buf, ..batch); aerr != nil {
				_ = out_stream_flush(osink)
				fmt.wprintln(stderr_w, "stury: error: out of memory")
				return true, bad_cnt > 0, EXIT_RUNTIME
			}
			exec_buf = batch_buf[:]
			exec_fr = .Lines
			hdr_bytes_val = 1
			eff_line_off = (line_base - 1) - 1
			bad_line_off = line_base - 1
		} else if kind == .Json_Values {
			exec_buf = batch
			exec_fr = .Concatenated if o.skip_bad else .Single
			eff_line_off = rframe.start_line
			bad_line_off = rframe.start_line
			err_col_off = rframe.start_col
		} else {
			exec_buf = batch
			exec_fr = .Lines if kind == .Dsv_Lines else fr
			eff_line_off = line_base - 1
			bad_line_off = line_base - 1
		}

		wex.rec_index_offset = u64(rec_no)
		if kind == .Json_Values {
			rem := byte_stream_unread(&bs)
			has_more_nl := bytes.index_byte(rem, '\n') >= 0
			wex.has_pipe_line = true
			wex.hook_ctx.line_number = (json_framer.line + 1) if (has_more_nl || (!bs.eof && len(rem) > 0)) else json_framer.line
		} else {
			wex.has_pipe_line = false
		}

		prev_written := osink.total_written
		bad_ctx: Quarantine_Bad_Ctx
		orig_nodes_budget := o.budget.nodes
		if orig_nodes_budget > 0 {
			if stream_nodes_used >= u64(orig_nodes_budget) {
				_ = out_stream_flush(osink)
				_ = print_tape_error(stderr_w, "<stdin>", tape.Exceeded{at = 0, kind = .Nodes}, exec_buf, sp, line_offset = eff_line_off, col_offset = err_col_off)
				return true, bad_cnt > 0, EXIT_RUNTIME
			}
			rem := u64(orig_nodes_budget) - stream_nodes_used
			o.budget.nodes = u32(min(rem, u64(max(u32))))
		}
		res := exec_query_on_bytes(
			o, cfg, plan, sh, worker, osink, emit, qw, cur_runner,
			exec_buf, "<stdin>", sp, exec_fr, batch_idx, 1, &bad_ctx, stderr_w, alloc,
			line_offset         = eff_line_off,
			col_offset          = err_col_off,
			rec_no_base         = rec_no,
			hdr_bytes           = hdr_bytes_val,
			hdr_src             = hdr_buf[:],
			hdr_line_offset     = hdr_start_line,
			bad_line_offset     = bad_line_off,
			suppress_tab_header = tab_hdr_emitted,
			suppress_explain    = has_dec,
			stats_accum         = stats_accum_ptr,
			xml_transcoded      = bs.transcoded,
		)
		o.budget.nodes = orig_nodes_budget
		has_dec = true
		stream_nodes_used += res.nodes
		flush_deferred_errs(sh, osink, stderr_w)
		if osink.failed {
			return true, bad_cnt > 0, report_out_stream_error(osink, stderr_w)
		}
		if res.bad_records > 0 && o.skip_bad {
			bad_cnt += int(res.bad_records)
		}
		if cfg.to_tabular && !tab_hdr_emitted && (res.emitted > 0 || osink.total_written > prev_written || (wex.tw != nil && engine.dsv_writer_headed(wex.tw))) {
			tab_hdr_emitted = true
		}
		if res.err == .Halted {
			return true, bad_cnt > 0, emit_halt_outcome(sh, worker, osink, stderr_w)
		}
		if res.err == .Stopped || (sh.lang == .Sql && worker.sql_run.limit_reached) {
			if consume_after { byte_stream_consume(&bs, len(batch)) }
			break
		}
		if res.err == .Read_Error {
			_ = out_stream_flush(osink)
			rerr := res.read_err
			if rerr == nil {
				sync.mutex_lock(&sh.merge_lock)
				rerr = sh.merge.read_err
				sync.mutex_unlock(&sh.merge_lock)
			}
			if hdr_bytes_val > 0 {
				adj_err, in_row := rebase_tape_err(rerr, hdr_bytes_val)
				_ = print_tape_error(stderr_w, "<stdin>", adj_err, batch if in_row else hdr_buf[:], sp, line_offset = bad_line_off if in_row else hdr_start_line)
			} else {
				_ = print_tape_error(stderr_w, "<stdin>", rerr, exec_buf, sp, line_offset = eff_line_off, col_offset = err_col_off)
			}
			return true, bad_cnt > 0, EXIT_RUNTIME
		}
		if res.err != .None {
			_ = out_stream_flush(osink)
			return true, bad_cnt > 0, handle_shared_result(o, sh, res, "<stdin>", exec_buf, sp, stderr_w, alloc)
		}
		if kind != .Json_Values {
			line_base += count_newlines(batch)
		}
		rec_no += i64(res.records) if res.records > 0 else (1 if kind == .Json_Values else 0)
		batch_idx += 1
		if consume_after {
			byte_stream_consume(&bs, len(batch))
		}
	}

	if !has_dec && o.explain {
		empty_fr := engine.Framing.Lines if kind == .Dsv_Lines else (engine.Framing.Concatenated if kind == .Json_Values else fr)
		eff_plan := stury.sql_plan_for_framing(sh.sql_prog, is_record_framing(empty_fr)) if sh.lang == .Sql else plan
		_, _ = decide_file_route(o, cfg, sh, eff_plan, sp, empty_fr, 0, cur_runner, 1, stderr_w, alloc)
	}
	if o.explain_analyze {
		stream_stats.elapsed_ms = time.duration_milliseconds(time.tick_since(stream_t0))
		explain_analyze_print(stderr_w, &stream_stats, alloc)
	}
	if o.skip_bad { print_bad_records_skipped(osink, stderr_w, u64(bad_cnt)) }
	return true, bad_cnt > 0, EXIT_OK
}
