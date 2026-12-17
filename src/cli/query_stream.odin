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

// ---- Streaming stdin pipe/delimited fast path

@(private)
explain_and_pin_serial_records :: proc(
	o: ^Options, plan: ^query.Plan, sp: engine.Spec, eff_fr: engine.Framing, use_partial: bool,
	pin: ^Plan_Pin_State, stderr_w: io.Writer, alloc: runtime.Allocator,
	dec_out: ^engine.Decision = nil,
) -> int {
	if !(o.explain || o.plan_out != "" || o.plan_file != "") { return EXIT_OK }
	dec := engine.decide(plan, sp, eff_fr, {
		dups = o.dups, where_mode = needs_provenance(o),
		disable_projection_direct = true, avail_callbacks = engine.AVAIL_EVAL_ONLY,
	})
	dec.kind, dec.parallel, dec.primary_why = .Records_Serial, false, .Records_Framing
	dec.demand_mode = .Partial if use_partial else .Whole
	dec.whys -= {.Conditional_Whole_Hit, .Hint_No_Eval_Pred}
	dec.whys += {.Records_Framing}
	if dec_out != nil { dec_out^ = dec }
	if o.explain { explain_decision(stderr_w, plan, &dec, alloc) }
	return plan_pin_apply(pin, &dec, stderr_w, alloc, defer_write = dec_out != nil && o.explain_analyze && pin != nil && pin.out_path != "")
}

// Evaluates one streamed record `raw` with optional partial `demand` (staging output so `.Tainted`
// rebuilds whole without partial emission), or builds whole directly when `demand == nil`.
@(private = "file")
exec_record_staged :: proc(
	raw: []u8, spec: engine.Spec, demand: ^tape.Demand, ro: tape.Options, meta: engine.Record_Meta,
	eval: engine.Eval_Doc_Proc, eval_ctx: rawptr, emit: engine.Emitter, stage_buf: ^[dynamic]u8, alloc: runtime.Allocator,
	origin_line: u64 = 0, set_origin := false, stats: ^engine.Exec_Stats = nil,
) -> (ee: engine.Exec_Error, read_err: tape.Error) {
	if demand != nil {
		pdoc, serr := engine.scan(raw, demand, spec, {}, ro, alloc)
		if serr != nil {
			_, is_oom := serr.(runtime.Allocator_Error)
			return .No_Memory if is_oom else .Read_Error, serr
		}
		if stats != nil { stats.nodes_built += u64(len(pdoc.nodes)) }
		if set_origin && origin_line > 0 {
			set_doc_origin(&pdoc, {line = origin_line})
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
		if stats != nil && stats.fallback_reason == "" { stats.fallback_reason = "partial_scan_tainted" }
		clear(stage_buf)
	}
	doc, berr := engine.build(raw, spec, ro, alloc)
	if berr != nil {
		_, is_oom := berr.(runtime.Allocator_Error)
		return .No_Memory if is_oom else .Read_Error, berr
	}
	defer tape.destroy(&doc)
	if stats != nil { stats.nodes_built += u64(len(doc.nodes)) }
	if set_origin && origin_line > 0 {
		set_doc_origin(&doc, {line = origin_line})
	}
	return eval(eval_ctx, &doc, meta, emit), nil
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
	if !ensure_tab_writer(o, cfg, worker, alloc) { return true, false, EXIT_RUNTIME }
	if pcode := explain_and_pin_serial_records(o, plan, sp, .Lines, false, pin, stderr_w, alloc); pcode != EXIT_OK {
		return true, false, pcode
	}
	bs, ok, comp_err := open_stdin_byte_stream(o, sp, true, osink, stderr_w, alloc)
	if !ok { return true, false, EXIT_RUNTIME if comp_err else EXIT_USAGE }
	defer byte_stream_close(&bs)

	is_csv := e.id == .Csv
	row_buf := make([dynamic]u8, 0, 1024, alloc)
	defer delete(row_buf)
	hdr_buf := make([dynamic]u8, 0, 256, alloc)
	defer delete(hdr_buf)
	comb_buf := make([dynamic]u8, 0, 1024, alloc)
	defer delete(comb_buf)

	sh := sh_of(worker)
	wex := cw_extra(worker)
	lines_before := i64(0)
	hdr_start_line := i64(0)
	ro := read_opts_of(o, sp, nil, xml_transcoded = bs.transcoded)
	if o.budget.memory > 0 { ro.scratch = sh.budget_alloc }
	lazy_q := .Bare_Quote in o.dsv_tolerate
	dsv_delim := o.dsv_in.delimiter if o.dsv_in.delimiter != 0 else (u8('\t') if e.id == .Tsv else u8(','))
	need_hdr := !o.dsv_in.no_header

	rec_no := i64(0)
	last_had_err := false
	for {
		has, start_line, rerr := byte_stream_next_dsv_row(&bs, is_csv, &row_buf, &lines_before, lazy_quotes = lazy_q, delim = dsv_delim)
		if bs.budget_exceeded { return true, false, report_stream_mem_budget(osink, stderr_w) }
		if rerr != nil { return true, false, report_stdin_read_err(osink, stderr_w, rerr) }
		if !has { break }
		out_stream_note_input(osink, u64(len(row_buf)))
		if len(bytes.trim_space(row_buf[:])) == 0 { continue }
		if need_hdr {
			need_hdr = false
			hdr_start_line = start_line
			if _, aerr := append(&hdr_buf, ..row_buf[:]); aerr != nil {
				_ = out_stream_flush(osink)
				fmt.wprintln(stderr_w, "stury: error: out of memory")
				return true, false, EXIT_RUNTIME
			}
			if ro.dups == .Refuse {
				if hberr := validate_or_refuse_dups(hdr_buf[:], sp, ro, alloc); hberr != nil {
					_ = out_stream_flush(osink)
					_ = print_tape_error(stderr_w, "<stdin>", hberr, hdr_buf[:], sp, line_offset = hdr_start_line)
					return true, false, EXIT_RUNTIME
				}
			}
			continue
		}

		doc, adj_err, in_row, comb_oom := build_dsv_row_doc(&comb_buf, hdr_buf[:], row_buf[:], sp, ro, alloc)
		if comb_oom {
			_ = out_stream_flush(osink)
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			return true, false, EXIT_RUNTIME
		}
		if adj_err != nil {
			_ = out_stream_flush(osink)
			_ = print_tape_error(stderr_w, "<stdin>", adj_err, row_buf[:] if in_row else hdr_buf[:], sp, line_offset = start_line if in_row else hdr_start_line)
			return true, false, EXIT_RUNTIME
		}
		rec_no += 1
		dv, ds := query.document_value(&worker.h, doc, owned = true)
		if ds != .Ok {
			tape.destroy_document(&doc)
			_ = out_stream_flush(osink)
			if stderr_w.procedure != nil { fmt.wprintln(stderr_w, "stury: error: out of memory") }
			return true, false, EXIT_RUNTIME
		}
		row_val, has_row := take_first_row(&worker.h, dv)
		if !has_row { continue }

		meta := engine.Record_Meta{file_index = 0, file_path = "<stdin>", record_index = u64(rec_no - 1), raw_bytes = row_buf[:]}
		wex.file_name, wex.hook_ctx.file_path, wex.hook_ctx.line_number = "<stdin>", "<stdin>", start_line + 1
		ee, jq_failed := eval_session_value_owned(sh, worker, row_val, true, meta, emit)
		if jq_failed {
			if osink.failed { return true, false, report_out_stream_error(osink, stderr_w) }
			last_had_err = true
			continue
		}
		if stop, scode := handle_stream_exec_outcome(o, sh, worker, osink, ee, row_buf[:], sp, &last_had_err, stderr_w, alloc); stop {
			return true, false, scode
		}
	}
	return true, false, EXIT_RUNTIME if last_had_err else EXIT_OK
}

// One complete leading value recovered from a `--seq` pipe span, as offsets into the span.
@(private = "file")
Seq_Pipe_Val :: struct {
	lo, hi: int,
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

// Collects the complete leading values of a `--seq` span via concatenated records, stopping at the first
// fault, so a good prefix can be emitted before the bad tail is reported (jq's `--seq` behavior).
// A final cut number is dropped into the bad tail, matching the records path. Caller owns `vals`.
@(private = "file")
seq_pipe_leading_values :: proc(span: []u8, sp: engine.Spec, ro: tape.Options, alloc: runtime.Allocator) -> (vals: [dynamic]Seq_Pipe_Val, remainder_bad: bool) {
	vals = make([dynamic]Seq_Pipe_Val, 0, 4, alloc)
	it, ok := rec_loop_open(span, sp, .Concatenated, ro, false, "", io.Writer{}, alloc, allow_bom = false)
	if !ok { return vals, true }
	defer rec_loop_close(&it)
	for _, rinfo, err in rec_loop_next(&it) {
		if err != nil {
			remainder_bad = true
			break
		}
		if _, aerr := append(&vals, Seq_Pipe_Val{int(rinfo.lo), int(rinfo.hi)}); aerr != nil {
			remainder_bad = true
			break
		}
	}
	if it.tail_err != nil { remainder_bad = true }
	if len(vals) > 0 {
		last := vals[len(vals) - 1]
		if last.hi == len(span) && seq_is_cut_number(span[last.lo:last.hi], sp, ro, alloc, already_valid = true) {
			_ = pop(&vals)
			remainder_bad = true
		}
	}
	return
}

@(private)
report_stream_bad_record :: proc(
	o: ^Options,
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
	seq_out := false,
	place_src: []u8 = nil,
	place_off: u64 = 0,
	line_offset: i64 = 0,
	col_offset: i64 = 0,
	located_msg := "",
	located_off: u64 = 0,
	err_src: []u8 = nil,
	err_line_offset_override: Maybe(i64) = nil,
	flush_inband := false,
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
	if inband_stream_errors(o) {
		_ = stream_error_write_bad(osink, rec_no, disp, err, rec, sp, alloc, redact = len(o.redact_paths) > 0, seq = seq_out, place_src = place_src, place_off = place_off, line_offset = line_offset, col_offset = col_offset)
		if flush_inband && osink != nil { _ = out_stream_flush(osink) }
	}
}

@(private = "file")
handle_stream_exec_outcome :: proc(
	o: ^Options,
	sh: ^Shared_Query_State,
	worker: ^Query_Worker,
	osink: ^Out_Stream,
	ee: engine.Exec_Error,
	rec: []u8,
	sp: engine.Spec,
	last_had_err: ^bool,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> (stop: bool, exit_code: int) {
	if ee == .Halted { return true, emit_halt_outcome(sh, worker, osink, stderr_w) }
	if osink.failed { return true, report_out_stream_error(osink, stderr_w) }
	if ee == .Stopped { return true, EXIT_OK }
	if ee != .None {
		_ = out_stream_flush(osink)
		_ = handle_shared_result(o, sh, {err = ee}, "<stdin>", rec, sp, stderr_w, alloc)
		sync.mutex_lock(&sh.merge_lock)
		exceeded := sh.merge.err_query_kind == .Exceeded
		sync.mutex_unlock(&sh.merge_lock)
		if ee == .Write_Error || ee == .No_Memory || exceeded || eval_budget_exceeded(sh) {
			return true, EXIT_RUNTIME
		}
		// On runtime error on record N, print error, clear merge error, continue to record N+1.
		last_had_err^ = true
		sync.mutex_lock(&sh.merge_lock)
		sh.merge.has_err = false
		sh.merge.err_query_kind = .None
		if sh.merge.err_msg != "" { delete(sh.merge.err_msg, sh.locked_alloc); sh.merge.err_msg = "" }
		sync.mutex_unlock(&sh.merge_lock)
	} else {
		last_had_err^ = false
	}
	return false, EXIT_OK
}

@(private = "file")
PIPE_BATCH_MIN :: 64 * 1024
@(private = "file")
PIPE_BATCH_TARGET :: 4 << 20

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
	sp, fr, explicit_spec := detect_file_spec_info(o, "-", alloc)
	e, _ := engine.entry_of_spec(sp)
	is_pipe := !stdin_is_regular(alloc)
	if e.tabular {
		if !is_pipe || o.skip_bad || o.explain_analyze || needs_provenance(o) || o.dsv_in.comment != 0 { return false, false, EXIT_OK }
		return stream_stdin_dsv(o, cfg, plan, worker, osink, emit, pin, sp, e, stderr_w, alloc)
	}
	is_json_pipe := e.id == .Json && fr == .Single && is_pipe && !needs_provenance(o)
	if !(e.id == .Json && (fr == .Lines || fr == .Seq || is_json_pipe)) { return false, false, EXIT_OK }
	if sh.lang == .Sql {
		worker.sql_framed = fr == .Lines || fr == .Seq
	}
	if !ensure_tab_writer(o, cfg, worker, alloc) { return true, false, EXIT_RUNTIME }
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

	use_partial := (fr == .Lines || is_json_pipe) && plan != nil && plan.main.mode == .Partial && len(plan.main.demand.nodes) > 0 &&
		!needs_provenance(o) && o.dups != .All && o.dups != .Refuse && o.dups != .First && !sh.needs_overlay &&
		len(plan.serial_why) == 0 && !cfg.to_tabular && cfg.to_render == .None

	need_pipe_probe := is_json_pipe && !explicit_spec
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
			res, pin_code := exec_query_on_bytes(o, cfg, plan, sh, worker, osink, emit, qw, cur_runner, b, "<stdin>", probed_sp, probed_fr, 0, 1, &bad_ctx, pin, stderr_w, alloc, xml_transcoded = bs.transcoded, probed = true)
			flush_deferred_errs(sh, osink, stderr_w)
			if pin_code != EXIT_OK {
				return true, false, pin_code
			}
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
	}

	eff_fr := engine.Framing.Concatenated if is_json_pipe else fr
	stream_dec: engine.Decision
	if pcode := explain_and_pin_serial_records(o, plan, sp, eff_fr, use_partial, pin, stderr_w, alloc, dec_out = &stream_dec); pcode != EXIT_OK {
		return true, false, pcode
	}
	stream_t0: time.Tick
	stream_stats: engine.Exec_Stats
	stream_stats_ptr: ^engine.Exec_Stats = nil
	if o.explain_analyze {
		stream_t0 = time.tick_now()
		stream_stats = {source = "<stdin>"}
		stream_stats_ptr = &stream_stats
	}

	// Strip a single leading UTF-8 BOM at byte 0 of the stream (for NDJSON, --seq, and JSON pipe).
	// Any BOM appearing later in the stream is rejected as invalid JSON.
	if !need_pipe_probe {
		if dok, comp_err := byte_stream_decompress_if_needed(&bs, "<stdin>", o.budget.memory, stderr_w, "-", opts = o, spec_hint = sp); !dok {
			return true, false, EXIT_RUNTIME if comp_err else EXIT_USAGE
		}
	}
	if berr := byte_stream_strip_leading_bom(&bs); berr != nil {
		return true, false, report_stdin_read_err(osink, stderr_w, berr)
	}
	if bs.budget_exceeded { return true, false, report_stream_mem_budget(osink, stderr_w) }

	ro := read_opts_of(o, sp, nil, xml_transcoded = bs.transcoded)
	if o.budget.memory > 0 { ro.scratch = sh.budget_alloc }

	delim := u8(0x1e) if fr == .Seq else '\n'
	span_buf := make([dynamic]u8, 0, 1024, alloc)
	defer delete(span_buf)

	stage_buf: [dynamic]u8
	if use_partial { stage_buf = make([dynamic]u8, 0, 1024, alloc) }
	defer delete(stage_buf)

	rec_no, line_base, bad_cnt := i64(0), i64(1), 0
	batch_idx := 0
	ran_serial_in_batch := false
	lines_before := i64(0)
	col_before := i64(0)
	nl_inc := i64(1 if fr == .Lines else 0)
	last_had_err := false
	cur_runner := runner
	can_par_batch := fr == .Lines && (cur_runner != nil || (parallel_allowed && lazy_pool != nil)) &&
		!stury.session_needs_serial_eval(&sh.session, o.budget) &&
		!needs_provenance(o) && !o.skip_bad && !o.unbuffered &&
		o.dups != .All && o.dups != .Refuse && o.dups != .First &&
		!cfg.to_tabular && cfg.to_render == .None && !cfg.to_columnar && !cfg.one_doc && !cfg.to_non_json &&
		!o.explain && !o.explain_analyze && o.plan_out == "" && o.plan_file == "" &&
		o.budget.memory == 0 && (plan == nil || len(plan.serial_why) == 0)
	defer wex.has_pipe_line = false

	for {
		if can_par_batch {
			for !bs.eof {
				rem := byte_stream_unread(&bs)
				if len(rem) >= PIPE_BATCH_TARGET {
					break
				}
				if len(rem) > 0 && !fd_has_buffered_data(bs.file) {
					break
				}
				if !byte_stream_fill(&bs, no_flush = len(rem) > 0) {
					break
				}
			}
			if bs.err != nil {
				return true, bad_cnt > 0, report_stdin_read_err(osink, stderr_w, bs.err)
			}
			rem := byte_stream_unread(&bs)
			if len(rem) == 0 && bs.eof {
				break
			}
			if len(rem) >= PIPE_BATCH_MIN {
				slice_cap := min(len(rem), PIPE_BATCH_TARGET)
				if last_nl := bytes.last_index_byte(rem[:slice_cap], '\n'); last_nl >= 0 {
					batch := rem[:last_nl + 1]
					if !has_utf8_bom(batch) {
						if cur_runner == nil && parallel_allowed && lazy_pool != nil {
							cur_runner = ensure_lazy_pool(base_runner, lazy_pool, has_lazy_pool, o)
						}
						if cur_runner != nil && cur_runner.threads > 0 {
							if first_rec_out != nil && len(first_rec_out^) == 0 {
								for p := 0; p < len(batch); {
									nl := bytes.index_byte(batch[p:], '\n')
									end := (p + nl) if nl >= 0 else len(batch)
									line := batch[p:end]
									if len(line) > 0 && line[len(line) - 1] == '\r' {
										line = line[:len(line) - 1]
									}
									if len(bytes.trim_space(line)) > 0 {
										if len(line) <= 65536 {
											_, _ = append(first_rec_out, ..line)
										}
										break
									}
									p = (end + 1) if nl >= 0 else len(batch)
								}
							}
							if ran_serial_in_batch {
								batch_idx += 1
								ran_serial_in_batch = false
							}
							wex.has_pipe_line = false
							res, _ := exec_query_on_bytes(o, cfg, plan, sh, worker, osink, emit, qw, cur_runner, batch, "<stdin>", sp, .Lines, batch_idx, 1, nil, nil, stderr_w, alloc, line_offset = line_base - 1, xml_transcoded = bs.transcoded)
							flush_deferred_errs(sh, osink, stderr_w)
							if osink.failed {
								return true, bad_cnt > 0, report_out_stream_error(osink, stderr_w)
							}
							if res.err == .Halted {
								return true, bad_cnt > 0, emit_halt_outcome(sh, worker, osink, stderr_w)
							}
							if res.err == .Stopped || (sh.lang == .Sql && worker.sql_run.limit_reached) {
								return true, bad_cnt > 0, EXIT_OK
							}
							if res.err == .Read_Error {
								_ = out_stream_flush(osink)
								rerr := res.read_err
								if rerr == nil {
									sync.mutex_lock(&sh.merge_lock)
									rerr = sh.merge.read_err
									sync.mutex_unlock(&sh.merge_lock)
								}
								_ = print_tape_error(stderr_w, "<stdin>", rerr, batch, sp, line_offset = line_base - 1)
								return true, bad_cnt > 0, EXIT_RUNTIME
							}
							if res.err != .None {
								_ = out_stream_flush(osink)
								return true, bad_cnt > 0, handle_shared_result(o, sh, res, "<stdin>", batch, sp, stderr_w, alloc)
							}
							line_base += count_newlines(batch)
							rec_no += i64(res.records)
							batch_idx += 1
							last_had_err = false
							byte_stream_consume(&bs, len(batch))
							continue
						}
					}
				}
			}
		}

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
			has, had_delim, rerr = byte_stream_next_delim_span(&bs, delim, &span, &span_buf)
		}
		if tab_flush_ctx.err_code != EXIT_OK {
			return true, bad_cnt > 0, tab_flush_ctx.err_code
		}
		if bs.budget_exceeded {
			return true, bad_cnt > 0, report_stream_mem_budget(osink, stderr_w)
		}
		if rerr != nil {
			return true, bad_cnt > 0, report_stdin_read_err(osink, stderr_w, rerr)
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
			if !o.skip_bad {
				_ = out_stream_flush(osink)
				_ = report_seq_missing_rs(stderr_w, "<stdin>")
				return true, bad_cnt > 0, EXIT_USAGE
			}
			f := tape.Fault{at = 0, kind = .Bad_Char}
			report_stream_bad_record(o, osink, qw, stderr_w, "<stdin>", rec_no, f, span, sp, alloc, ignoring = true, seq_out = cfg.seq, line_offset = err_line_off, located_msg = "Text before the first record separator")
			bad_cnt += 1
			line_base += count_newlines(span)
			continue
		}
		if has_utf8_bom(span) {
			f := tape.Fault{at = 0, kind = .Bad_Char}
			report_stream_bad_record(o, osink, qw, stderr_w, "<stdin>", rec_no, f, span, sp, alloc, ignoring = (fr == .Seq || o.skip_bad), seq_out = cfg.seq, line_offset = err_line_off, col_offset = err_col_off, located_msg = "Expected a value")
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
		ran_serial_in_batch = true
		meta := engine.Record_Meta{file_index = batch_idx, file_path = "<stdin>", record_index = u64(rec_no - 1), raw_bytes = span}
		wex.has_pipe_line = true
		wex.file_name, wex.hook_ctx.file_path, wex.hook_ctx.line_number = "<stdin>", "<stdin>", cur_line

		if fr == .Seq && seq_is_cut_number(span, sp, ro, alloc) {
			f := tape.Fault{at = u64(len(span)), kind = .Bad_Number}
			report_stream_bad_record(o, osink, qw, stderr_w, "<stdin>", rec_no, f, span, sp, alloc, ignoring = true, seq_out = cfg.seq, line_offset = err_line_off, col_offset = err_col_off, located_msg = "Number in a text sequence has no whitespace after it", located_off = u64(len(span)))
			if o.skip_bad { bad_cnt += 1 }
			line_base += count_newlines(span)
			continue
		}

		dem_ptr := &plan.main.demand if use_partial else nil
		eval_cb :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
			return stury.session_eval_doc((^Query_Worker)(ctx), doc, meta, emit)
		}
		out_stream_note_input(osink, u64(len(span)))
		if stream_stats_ptr != nil {
			stream_stats_ptr.bytes_in += u64(len(span))
			stream_stats_ptr.bytes_scanned += u64(len(span))
			stream_stats_ptr.records_scanned += 1
		}
		ee, read_err := exec_record_staged(span, sp, dem_ptr, ro, meta, eval_cb, worker, emit, &stage_buf, alloc, origin_line = u64(max(err_line_off, 0)), set_origin = needs_provenance(o), stats = stream_stats_ptr)
		if stream_stats_ptr != nil && read_err == nil && worker.out_count > 0 {
			stream_stats_ptr.records_matched += 1
		}
		if read_err != nil {
			_ = out_stream_flush(osink)
			if ee == .No_Memory {
				fmt.wprintln(stderr_w, "stury: error: out of memory")
				return true, bad_cnt > 0, EXIT_RUNTIME
			}
			if fr == .Seq && e.id == .Json {
				// Prefix recovery: emit every complete leading value of the span (jq `--seq` behavior),
				// then report the bad tail below span as one ignored record. No leading value: fall
				// through to the whole-span error handling.
				vals, remainder_bad := seq_pipe_leading_values(span, sp, ro, alloc)
				if len(vals) > 0 {
					exit_now := false
					rec_exit := EXIT_OK
					seq_vals: for vi in 0 ..< len(vals) {
						v := vals[vi]
						if vi > 0 { rec_no += 1 }
						sub := span[v.lo:v.hi]
						sub_line_off := err_line_off + count_newlines(span[:v.lo])
						meta_v := meta
						meta_v.record_index = u64(rec_no - 1)
						meta_v.raw_bytes = sub
						wex.hook_ctx.line_number = cur_line + count_newlines(span[:v.lo])
						if stream_stats_ptr != nil && vi > 0 { stream_stats_ptr.records_scanned += 1 }
						ee_v, rerr_v := exec_record_staged(sub, sp, dem_ptr, ro, meta_v, eval_cb, worker, emit, &stage_buf, alloc, origin_line = u64(max(sub_line_off, 0)), set_origin = needs_provenance(o), stats = stream_stats_ptr)
						if rerr_v != nil {
							if ee_v == .No_Memory {
								fmt.wprintln(stderr_w, "stury: error: out of memory")
								exit_now, rec_exit = true, EXIT_RUNTIME
								break seq_vals
							}
							_ = out_stream_flush(osink)
							_ = print_tape_error(stderr_w, "<stdin>", rerr_v, sub, sp, ignoring = true, line_offset = sub_line_off, col_offset = err_col_off)
							if o.skip_bad { bad_cnt += 1 }
							continue
						}
						if stream_stats_ptr != nil && worker.out_count > 0 { stream_stats_ptr.records_matched += 1 }
						if stop, scode := handle_stream_exec_outcome(o, sh, worker, osink, ee_v, sub, sp, &last_had_err, stderr_w, alloc); stop {
							exit_now, rec_exit = true, scode
							break seq_vals
						}
					}
					rem_lo := vals[len(vals) - 1].hi
					delete(vals)
					if exit_now { return true, bad_cnt > 0, rec_exit }
					if remainder_bad {
						_ = out_stream_flush(osink)
						rec_no += 1
						qlo := rem_lo
						for qlo < len(span) && (span[qlo] == ' ' || span[qlo] == '\t' || span[qlo] == '\r' || span[qlo] == '\n') { qlo += 1 }
						tail := span[qlo:]
						tail_err := validate_or_refuse_dups(tail, sp, ro, alloc)
						if tail_err == nil && seq_is_cut_number(tail, sp, ro, alloc, already_valid = true) {
							tail_err = tape.Fault{at = u64(len(tail)), kind = .Bad_Number}
						}
						if tail_err != nil {
							report_stream_bad_record(o, osink, qw, stderr_w, "<stdin>", rec_no, tail_err, tail, sp, alloc, ignoring = true, seq_out = cfg.seq, place_src = span, place_off = u64(qlo), line_offset = err_line_off, col_offset = err_col_off)
						} else {
							report_stream_bad_record(o, osink, qw, stderr_w, "<stdin>", rec_no, read_err, tail, sp, alloc, ignoring = true, seq_out = cfg.seq, place_src = span, line_offset = err_line_off, col_offset = err_col_off, err_src = span)
						}
						if o.skip_bad { bad_cnt += 1 }
					}
					line_base += count_newlines(span)
					continue
				}
				delete(vals)
			}
			report_stream_bad_record(o, osink, qw, stderr_w, "<stdin>", rec_no, read_err, span, sp, alloc, ignoring = (fr == .Seq || o.skip_bad), seq_out = cfg.seq, line_offset = err_line_off, col_offset = err_col_off)
			if o.skip_bad { bad_cnt += 1; line_base += count_newlines(span) + nl_inc; continue }
			if fr == .Seq { line_base += count_newlines(span); continue }
			return true, bad_cnt > 0, EXIT_RUNTIME
		}
		if stop, scode := handle_stream_exec_outcome(o, sh, worker, osink, ee, span, sp, &last_had_err, stderr_w, alloc); stop {
			return true, bad_cnt > 0, scode
		}
		line_base += count_newlines(span) + nl_inc
	}
	if stream_stats_ptr != nil {
		stream_stats_ptr.elapsed_ms = time.duration_milliseconds(time.tick_since(stream_t0))
		explain_analyze_print(stderr_w, stream_stats_ptr, alloc)
		if pin != nil && pin.out_path != "" {
			if pcode := plan_pin_write(pin, &stream_dec, stream_stats_ptr, stderr_w, alloc); pcode != EXIT_OK {
				return true, bad_cnt > 0, pcode
			}
		}
	}
	if o.skip_bad { print_bad_records_skipped(osink, stderr_w, u64(bad_cnt)) }
	return true, bad_cnt > 0, EXIT_RUNTIME if last_had_err else EXIT_OK
}
