package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:strconv"
import "core:strings"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:stury"

// `sq` check finding formatting, location remapping, and per-record check execution.

@(private = "file")
scan_digits :: proc "contextless" (s: string, start := 0) -> int {
	i := start
	for i < len(s) && s[i] >= '0' && s[i] <= '9' { i += 1 }
	return i
}

// Splits a leading `<line>:<col>: ` query-position prefix produced by `sq` runtime errors.
@(private = "file")
split_sq_query_loc :: proc(msg: string) -> (q_loc, rest: string, ok: bool) {
	i := scan_digits(msg)
	if i == 0 || i >= len(msg) || msg[i] != ':' { return "", msg, false }
	col_start := i + 1
	i = scan_digits(msg, col_start)
	if i == col_start || i + 1 >= len(msg) || msg[i] != ':' || msg[i + 1] != ' ' { return "", msg, false }
	return msg[:i], msg[i + 2:], true
}

@(private = "file")
line_col_to_offset :: proc "contextless" (src: string, line, col: int) -> (off: u64, ok: bool) {
	if line <= 0 || col <= 0 || len(src) == 0 { return 0, false }
	cur_line, cur_col := 1, 1
	for i := 0; i < len(src); i += 1 {
		if cur_line == line && cur_col == col { return u64(i), true }
		b := src[i]
		if b == '\n' {
			if cur_line == line { return u64(i), true }
			cur_line += 1
			cur_col = 1
		} else if (b & 0xc0) != 0x80 {
			cur_col += 1
		}
	}
	if cur_line == line { return u64(len(src)), true }
	return 0, false
}

@(private = "file")
parse_q_loc :: proc(q_loc: string) -> (line, col: int, ok: bool) {
	sep := strings.index_byte(q_loc, ':')
	if sep <= 0 || sep + 1 >= len(q_loc) { return 0, 0, false }
	l, lok := strconv.parse_int(q_loc[:sep], 10)
	c, cok := strconv.parse_int(q_loc[sep + 1:], 10)
	if !lok || !cok || l <= 0 || c <= 0 { return 0, 0, false }
	return l, c, true
}

@(private)
write_sq_runtime_error :: proc(stderr_w: io.Writer, file, msg: string, sq_prog: ^stury.Sq_Program = nil) {
	if stderr_w.procedure == nil { return }
	if q_loc, rest, ok := split_sq_query_loc(msg); ok {
		qname, qtext, has_src := stury.sq_source_for(sq_prog, {file_id = 0})
		if has_src && qname != "" && qname != "<sq>" {
			fmt.wprintf(stderr_w, "stury: sq error (input %s, query %s:%s): %s\n", file, qname, q_loc, rest)
			if ql, qc, lok := parse_q_loc(q_loc); lok {
				if qoff, ook := line_col_to_offset(qtext, ql, qc); ook {
					snip_buf: [1024]u8
					if snip, sok := error_snippet(snip_buf[:], transmute([]u8)qtext, qoff); sok {
						_, _ = io.write_string(stderr_w, snip)
					}
				}
			}
			return
		}
		fmt.wprintf(stderr_w, "stury: sq error (input %s, query %s): %s\n", file, q_loc, rest)
	} else {
		fmt.wprintf(stderr_w, "stury: sq error (input %s): %s\n", file, msg)
	}
}

@(private = "file")
parse_peg_err_loc :: proc(msg: string) -> (line, col, loc_lo, loc_hi: int, ok: bool) {
	q_loc, body, has_q := split_sq_query_loc(msg)
	body_off := len(q_loc) + 2 if has_q else 0
	PREFIX :: "PEG parse failed at line "
	if !strings.has_prefix(body, PREFIX) { return 0, 0, 0, 0, false }
	line_lo := body_off + len(PREFIX)
	s := body[len(PREFIX):]
	i := scan_digits(s)
	if i == 0 { return 0, 0, 0, 0, false }
	l, lok := strconv.parse_int(s[:i], 10)
	if !lok || l <= 0 { return 0, 0, 0, 0, false }
	COL_PREFIX :: ", col "
	if !strings.has_prefix(s[i:], COL_PREFIX) { return 0, 0, 0, 0, false }
	col_start := i + len(COL_PREFIX)
	s2 := s[col_start:]
	j := scan_digits(s2)
	if j == 0 { return 0, 0, 0, 0, false }
	c, cok := strconv.parse_int(s2[:j], 10)
	if !cok || c <= 0 { return 0, 0, 0, 0, false }
	return l, c, line_lo, line_lo + col_start + j, true
}

@(private)
Sq_Check_State :: struct {
	prog:   ^stury.Sq_Program,
	sh:     ^Shared_Query_State,
	worker: ^Query_Worker,
}

@(private)
sq_explain_mode :: proc(
	is_update: bool,
	o: ^Options,
	prog: ^stury.Sq_Program,
	sp: engine.Spec,
	fr: engine.Framing,
	input_bytes: int,
	probed: bool,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) {
	if stderr_w.procedure == nil || prog == nil { return }
	dec := engine.decide(&prog.plan, sp, fr, {
		edit            = is_update,
		in_place        = o.in_place,
		force_whole     = true,
		dups            = o.dups,
		slurp           = o.slurp,
		input_bytes     = input_bytes,
		serial_eval_ctx = true,
	})
	eb := strings.builder_make(alloc)
	defer strings.builder_destroy(&eb)
	if probed {
		fmt.sbprintf(&eb, "detected %s (probed)\n", dec.entry.name)
	}
	fmt.sbprintf(&eb, "mode: %s\n", "update" if is_update else "check")
	engine.explain_to(&eb, &prog.plan, &dec)
	_, _ = io.write_string(stderr_w, strings.to_string(eb))
}

// Shared text formatter for `sq` check findings (used by `--report lines` and `--baseline --report lines`).
@(private)
sq_write_finding_line :: proc(
	stderr_w: io.Writer,
	file: string,
	line, col: int,
	has_offset: bool,
	offset: int,
	level: CI_Level,
	message, pointer: string,
) {
	if stderr_w.procedure == nil { return }
	sev := "error" if level == .Error else "warning"
	if line > 0 {
		fmt.wprintf(stderr_w, "%s:%d:%d: %s: %s", file, line, col, sev, message)
	} else if has_offset {
		fmt.wprintf(stderr_w, "%s:offset %d: %s: %s", file, offset, sev, message)
	} else {
		fmt.wprintf(stderr_w, "%s: %s: %s", file, sev, message)
	}
	if len(pointer) > 0 && !strings.contains(message, pointer) {
		fmt.wprintf(stderr_w, " (at %s)\n", pointer)
	} else {
		_ = io.write_byte(stderr_w, '\n')
	}
}

@(private = "file")
sq_remap_finding_loc :: proc(
	f: ^stury.Sq_Check_Finding,
	disp: string,
	full_src: []u8,
	place_off: u64,
	line_offset, col_offset: i64,
	is_binary: bool,
	file_lidx: ^tape.Line_Index,
	raw_line_fallback := false,
	raw_line_len := 0,
) {
	if f.file != "" && f.file != disp { return }
	if !f.has_loc {
		if !raw_line_fallback || len(full_src) == 0 { return }
		f.has_loc = true
		f.offset = int(place_off)
		f.length = raw_line_len
		pl := tape.offset_place(full_src, file_lidx, min(place_off, u64(len(full_src))))
		f.line, f.col = int(pl.line), int(pl.col)
	} else if place_off > 0 {
		file_off := place_off + u64(max(f.offset, 0))
		f.offset = int(file_off)
		if !is_binary && f.line > 0 && len(full_src) > 0 {
			pl := tape.offset_place(full_src, file_lidx, min(file_off, u64(len(full_src))))
			f.line, f.col = int(pl.line), int(pl.col)
		}
	}
	if !is_binary && f.line > 0 {
		if f.line == 1 && col_offset > 0 { f.col += int(col_offset) }
		if line_offset > 0 { f.line += int(line_offset) }
	}
}

@(private = "file")
sq_check_emit_findings :: proc(
	o: ^Options,
	findings: []stury.Sq_Check_Finding,
	disp: string,
	full_src: []u8,
	place_off: u64,
	line_offset, col_offset: i64,
	is_binary: bool,
	file_lidx: ^tape.Line_Index,
	record_id: i64,
	findings_shown: ^int,
	max_errs_noted: ^bool,
	worst: ^int,
	ci_rep: ^CI_Report,
	stderr_w: io.Writer,
	raw_line_fallback := false,
	raw_line_len := 0,
) -> bool {
	unbounded_ci := ci_rep != nil && (o.baseline_file != "" || o.update_baseline_file != "")
	cap := 0 if unbounded_ci else o.max_errors
	for &f in findings {
		sq_remap_finding_loc(&f, disp, full_src, place_off, line_offset, col_offset, is_binary, file_lidx, raw_line_fallback, raw_line_len)
		if f.severity == .Error { worst^ = max(worst^, EXIT_FALSY) }
		if cap > 0 && findings_shown^ >= cap {
			if ci_rep != nil {
				ci_rep.truncated = true
				if f.severity == .Error { ci_rep.omitted_errors += 1 } else { ci_rep.omitted_warnings += 1 }
			} else if !max_errs_noted^ {
				max_errs_noted^ = true
				if stderr_w.procedure != nil {
					fmt.wprintf(stderr_w, "%s: more failures past --max-errors %d\n", disp, cap)
				}
			}
			continue
		}
		findings_shown^ += 1
		if ci_rep != nil {
			if !ci_record_sq_finding(ci_rep, f, disp, record_id) {
				ci_rep.oom = true
				return false
			}
			continue
		}
		file := f.file if f.file != "" else disp
		lvl := CI_Level.Error if f.severity == .Error else CI_Level.Warning
		sq_write_finding_line(stderr_w, file, f.line if f.has_loc else 0, f.col if f.has_loc else 0, f.has_loc, f.offset, lvl, f.message, f.path)
	}
	return true
}

@(private)
check_bytes_sq :: proc(
	o: ^Options,
	sq_chk: ^Sq_Check_State,
	disp: string,
	src: []u8,
	sp: engine.Spec,
	e: engine.Format_Entry,
	rec_no: i64,
	qw: ^Quarantine_Writer,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	place_src: []u8 = nil,
	place_off: u64 = 0,
	errs_shown: ^int = nil,
	max_errs_noted: ^bool = nil,
	ci_rep: ^CI_Report = nil,
	lidx: ^tape.Line_Index = nil,
	line_offset: i64 = 0,
	col_offset: i64 = 0,
	xml_transcoded := false,
	pre_doc: ^tape.Document = nil,
	pre_node := tape.ROOT,
	raw_mode := false,
	raw_as_string := false,
) -> int {
	unbounded_ci := o.baseline_file != "" || o.update_baseline_file != ""
	cap_errs := 0 if unbounded_ci else o.max_errors
	no_snip := len(o.redact_paths) > 0
	local_shown := 0
	shown := errs_shown if errs_shown != nil else &local_shown
	local_noted := false
	noted := max_errs_noted if max_errs_noted != nil else &local_noted

	built_doc: tape.Document
	has_built := false
	defer if has_built { tape.destroy_document(&built_doc) }

	findings: []stury.Sq_Check_Finding
	res: stury.Query_Result
	if raw_mode {
		findings, res = stury.session_sq_check_raw(sq_chk.worker, string(src), source_file = disp, as_string = raw_as_string, slurp = o.slurp, allocator = alloc)
	} else {
		doc_ptr := pre_doc
		if doc_ptr == nil {
			ro := read_opts_of(o, sp, nil, xml_transcoded = xml_transcoded)
			berr: tape.Error
			built_doc, berr = engine.build(src, sp, ro, alloc)
			if berr != nil {
				if osink != nil { _ = out_stream_flush(osink) }
				_ = report_tape_error(ci_rep, stderr_w, disp, berr, src, sp, o.skip_bad, place_src, place_off, lidx, cap_errs, shown, no_snippet = no_snip, line_offset = line_offset, col_offset = col_offset)
				if qw != nil && qw.active {
					_ = quarantine_write_bad(qw, rec_no, disp, berr, src, sp, alloc, place_src, place_off, line_offset = line_offset, col_offset = col_offset, lidx = lidx)
				}
				return EXIT_RUNTIME
			}
			has_built, doc_ptr = true, &built_doc
		}

		raw_src := string(src) if pre_doc == nil else string(pre_doc.src)
		findings, res = stury.session_sq_check_doc(sq_chk.worker, doc_ptr, source_file = disp, raw_source = raw_src, slurp = o.slurp, node = pre_node, allocator = alloc)
	}
	defer stury.query_result_destroy(&res)
	full_src := place_src if len(place_src) > 0 else src
	if res.err != .None {
		if res.err == .Stopped { return EXIT_OK }
		if osink != nil { _ = out_stream_flush(osink) }
		msg := res.message if len(res.message) > 0 else ("budget exceeded" if res.err == .Exceeded else "execution failed")
		peg_line, peg_col, loc_lo, loc_hi, has_peg := parse_peg_err_loc(msg)
		remapped_msg: string
		defer if len(remapped_msg) > 0 { delete(remapped_msg, alloc) }
		if has_peg {
			orig_line, orig_col := peg_line, peg_col
			if place_off > 0 && len(full_src) > 0 {
				pl := tape.offset_place(full_src, lidx, min(place_off, u64(len(full_src))))
				if pl.line > 0 {
					if peg_line == 1 && pl.col > 1 { peg_col += int(pl.col) - 1 }
					peg_line += int(pl.line) - 1
				}
			}
			if peg_line == 1 && col_offset > 0 { peg_col += int(col_offset) }
			if line_offset > 0 { peg_line += int(line_offset) }
			if peg_line != orig_line || peg_col != orig_col {
				coord_buf: [64]u8
				coord_str := fmt.bprintf(coord_buf[:], "%d, col %d", peg_line, peg_col)
				if rm, rerr := strings.concatenate({msg[:loc_lo], coord_str, msg[loc_hi:]}, alloc); rerr == nil {
					remapped_msg = rm
					msg = remapped_msg
				}
			}
		}
		if ci_rep != nil {
			_ = ci_report_push(ci_rep, {
				code       = "sq.budget_exceeded" if res.err == .Exceeded else "sq.runtime",
				rule_name  = "sq budget exceeded" if res.err == .Exceeded else "sq runtime error",
				level      = .Error,
				file       = disp,
				line       = peg_line if has_peg else 0,
				col        = peg_col if has_peg else 0,
				format     = "peg" if has_peg else "",
				detail_key = msg,
				message    = msg,
				record_id  = rec_no,
				exit_code  = EXIT_RUNTIME,
			})
		} else if res.err == .Exceeded {
			fmt.wprintf(stderr_w, "stury: budget exceeded (%s): %s%s\n", disp, msg, budget_flag_hint(o.budget, msg))
		} else {
			write_sq_runtime_error(stderr_w, disp, msg, sq_chk.prog)
		}
		if qw != nil && qw.active {
			_ = quarantine_write_sq_invalid(qw, rec_no, disp, nil, msg, src, sp, read_opts_of(o, sp, nil, xml_transcoded = xml_transcoded), alloc, place_src, place_off, o.redact_paths[:], line_offset, col_offset, lidx)
		}
		return EXIT_RUNTIME
	}
	defer stury.sq_destroy_check_findings(findings, alloc)
	worst := EXIT_OK
	raw_line_fallback := raw_mode && raw_as_string && !o.slurp
	if !sq_check_emit_findings(o, findings, disp, full_src, place_off, line_offset, col_offset, false if raw_mode else e.binary, lidx, rec_no, shown, noted, &worst, ci_rep, stderr_w, raw_line_fallback = raw_line_fallback, raw_line_len = len(src)) {
		return EXIT_RUNTIME
	}
	if worst != EXIT_OK && qw != nil && qw.active {
		if osink != nil { _ = out_stream_flush(osink) }
		abs_loc := len(findings) > 0 && findings[0].has_loc && findings[0].offset >= 0
		q_loff := i64(0) if abs_loc else line_offset
		q_coff := i64(0) if abs_loc else col_offset
		if pre_doc != nil && pre_node != tape.ROOT {
			if row_json, _, werr := engine.write(pre_doc, engine.spec_of_id(.Json), {node = pre_node}, alloc); werr == nil {
				defer delete(row_json, alloc)
				_ = quarantine_write_sq_invalid(qw, rec_no, disp, findings, "", row_json, engine.spec_of_id(.Json), {}, alloc, nil if e.binary else place_src, 0 if (e.binary || abs_loc) else place_off, o.redact_paths[:], q_loff, q_coff, lidx)
			}
		} else {
			_ = quarantine_write_sq_invalid(qw, rec_no, disp, findings, "", src, sp, read_opts_of(o, sp, nil, xml_transcoded = xml_transcoded), alloc, place_src, 0 if abs_loc else place_off, o.redact_paths[:], q_loff, q_coff, lidx)
		}
	}
	return worst
}
