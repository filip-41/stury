package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:strings"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/schema/model"
import "stury:lib/schema/schema"
import "stury:stury"

// Rule mapping and finding recorders.

@(private = "file", rodata)
CI_SCHEMA_CODES := #partial [model.Error_Kind]string{
	.Wrong_Kind        = "schema.type",
	.Missing_Field     = "schema.required",
	.Not_Allowed       = "schema.additional_properties",
	.Not_A_Member      = "schema.enum",
	.Below_Minimum     = "schema.minimum",
	.Above_Maximum     = "schema.maximum",
	.Not_Multiple      = "schema.multiple_of",
	.Too_Short         = "schema.min_length",
	.Too_Long          = "schema.max_length",
	.No_Match          = "schema.pattern",
	.Pattern_Undecided = "schema.pattern_limit",
	.Bad_Format        = "schema.format",
	.Too_Few           = "schema.min_items",
	.Too_Many          = "schema.max_items",
	.Not_Unique        = "schema.unique_items",
	.No_Arm            = "schema.union",
	.Many_Arms         = "schema.one_of_many",
	.Duplicate_Key     = "parse.duplicate_key",
	.Foreign_Key       = "schema.foreign_key",
	.Non_Finite        = "schema.number",
}

@(private, optimization_mode = "favor_size")
ci_schema_rule :: proc(kind: model.Error_Kind, keyword: string) -> (code, rule_name: string) {
	if kind == .No_Arm {
		if keyword == "anyOf" { return "schema.any_of", "Value matches no anyOf branch" }
		if keyword == "oneOf" { return "schema.one_of", "Value matches no oneOf branch" }
	}
	if kind <= max(model.Error_Kind) && CI_SCHEMA_CODES[kind] != "" {
		return CI_SCHEMA_CODES[kind], model.error_msg(kind)
	}
	return "schema.check_failed", "Schema validation failed"
}

@(private = "file", rodata)
CI_FILTER_RULES := [engine.Filter_Error_Kind]struct{ code, rule: string }{
	.Unknown_Member      = {"filter.unknown_property", "Filter references unknown property"},
	.Wrong_Type          = {"filter.wrong_type", "Filter operation incompatible with schema type"},
	.Index_Out_Of_Bounds = {"filter.index_out_of_bounds", "Filter tuple index is out of bounds"},
}

@(private, optimization_mode = "favor_size")
ci_filter_rule :: proc "contextless" (kind: engine.Filter_Error_Kind) -> (code, rule_name: string) {
	r := CI_FILTER_RULES[kind]
	return r.code, r.rule
}

// Strips leading `"byte N: "` from binary parser messages so fingerprints stay offset-independent.
@(private = "file", optimization_mode = "favor_size")
strip_byte_offset_prefix :: proc "contextless" (s: string) -> string {
	if len(s) < 6 || s[:5] != "byte " { return s }
	i := 5
	if s[i] < '0' || s[i] > '9' { return s }
	for i < len(s) && s[i] >= '0' && s[i] <= '9' { i += 1 }
	if i + 1 < len(s) && s[i] == ':' && s[i + 1] == ' ' {
		return s[i + 2:]
	}
	return s
}

// Builds a line- and redaction-independent detail key for a schema error (never hashes instance values).
@(private, optimization_mode = "favor_size")
ci_schema_detail_key :: proc(kind: model.Error_Kind, keyword, expected: string, alloc: runtime.Allocator) -> (string, runtime.Allocator_Error) {
	rhs := expected if expected != "" else model.error_code(kind)
	if keyword == "" {
		return strings.clone(rhs, alloc)
	}
	return strings.concatenate({keyword, ":", rhs}, alloc)
}

@(private, optimization_mode = "favor_size")
ci_tape_finding_parts :: proc(
	err: tape.Error,
	src: []u8,
	sp: engine.Spec,
	place_src: []u8,
	err_buf: ^[512]u8,
	note_buf: ^[1024]u8,
	id_buf: ^[96]u8,
) -> (at: u64, has_place: bool, code, rule_name, final_msg, detail_key: string) {
	psrc := place_src if len(place_src) > 0 else src
	msg_src := src if len(src) > 0 else psrc
	msg: string
	at, msg, _, has_place = tape_error_parts(msg_src, err, sp, err_buf, note_buf)

	code, rule_name = "parse.error", "Input syntax or parse error"
	if f, is_f := err.(tape.Fault); is_f {
		if f.kind == .Duplicate_Key {
			code, rule_name = "parse.duplicate_key", "Duplicate key"
		} else {
			tr := tape.fault_rule(f)
			if tr.code != "" && tr.code != "none" {
				code = fmt.bprintf(id_buf[:], "parse.%s", tr.code)
			}
			if tr.message != "" {
				rule_name = tr.message
			}
		}
	} else if _, is_ex := err.(tape.Exceeded); is_ex {
		code, rule_name = "parse.budget_exceeded", "Input exceeded configured resource budget"
	}

	final_msg = msg if msg != "" else "parse error"
	detail_key = strip_byte_offset_prefix(final_msg)
	return
}

@(private, optimization_mode = "favor_size")
ci_record_empty_json :: proc(r: ^CI_Report, file: string) -> bool {
	return ci_report_push(r, {
		code       = "parse.empty_input",
		rule_name  = "Empty input",
		level      = .Error,
		file       = file,
		line       = 1,
		col        = 1,
		detail_key = "empty_input",
		message    = "empty input",
		exit_code  = EXIT_RUNTIME,
	})
}

@(private, optimization_mode = "favor_size")
ci_record_tape_error :: proc(
	r: ^CI_Report,
	file: string,
	err: tape.Error,
	src: []u8,
	sp: engine.Spec,
	place_src: []u8 = nil,
	place_off: u64 = 0,
	lidx: ^tape.Line_Index = nil,
	no_snippet := false,
	line_offset: i64 = 0,
	col_offset: i64 = 0,
	suggestion := "",
) -> bool {
	e, _ := engine.entry_of_spec(sp)
	psrc := place_src if len(place_src) > 0 else src
	err_buf: [512]u8
	note_buf: [1024]u8
	id_buf: [96]u8
	at, has_place, code, rule_name, final_msg, detail_key := ci_tape_finding_parts(err, src, sp, place_src, &err_buf, &note_buf, &id_buf)

	line, col := 0, 0
	snip_buf: [1024]u8
	snippet := ""
	if has_place && at != tape.NO_BYTE && !e.binary && len(psrc) > 0 {
		line, col, snippet = locate_error_snippet(psrc, lidx, place_off + at, line_offset, col_offset, r.keep_snippets && !no_snippet, snip_buf[:], r.alloc if lidx != nil else context.allocator)
	}

	return ci_report_push(r, {
		code       = code,
		rule_name  = rule_name,
		level      = .Error,
		file       = file,
		line       = line,
		col        = col,
		detail_key = detail_key,
		message    = final_msg,
		suggestion = suggestion,
		snippet    = snippet,
		exit_code  = EXIT_RUNTIME,
	})
}

@(private, optimization_mode = "favor_size")
report_tape_error :: proc(
	ci_rep: ^CI_Report,
	stderr_w: io.Writer,
	file: string,
	err: tape.Error,
	src: []u8,
	sp: engine.Spec,
	ignoring := false,
	place_src: []u8 = nil,
	place_off: u64 = 0,
	lidx: ^tape.Line_Index = nil,
	max_errors := 0,
	errs_shown: ^int = nil,
	no_snippet := false,
	line_offset: i64 = 0,
	col_offset: i64 = 0,
	suggestion := "",
) -> bool {
	if max_errors > 0 && errs_shown != nil {
		if errs_shown^ >= max_errors {
			if ci_rep != nil {
				ci_rep.truncated = true
				ci_rep.omitted_errors += 1
			}
			return true
		}
		errs_shown^ += 1
	}
	if ci_rep != nil {
		return ci_record_tape_error(ci_rep, file, err, src, sp, place_src, place_off, lidx, no_snippet = no_snippet, line_offset = line_offset, col_offset = col_offset, suggestion = suggestion)
	}
	_ = print_tape_error(stderr_w, file, err, src, sp, ignoring = ignoring, place_src = place_src, place_off = place_off, no_snippet = no_snippet, line_offset = line_offset, col_offset = col_offset)
	return true
}

@(private, optimization_mode = "favor_size")
record_input_err_ci :: proc(
	ci_rep: ^CI_Report,
	disp: string,
	captured: string,
) {
	msg := strings.trim_space(captured)
	if strings.has_prefix(msg, "stury: error: ") {
		msg = msg[len("stury: error: "):]
	} else if strings.has_prefix(msg, "stury: budget exceeded ") {
		msg = msg[len("stury: budget exceeded "):]
	}
	if msg == "" { msg = "input read or decompression error" }
	if ci_rep != nil {
		_ = ci_report_push(ci_rep, {
			code       = "io.read_error",
			rule_name  = "Input read or decompression error",
			level      = .Error,
			file       = disp,
			detail_key = msg,
			message    = msg,
			exit_code  = EXIT_RUNTIME,
		})
	}
}

@(private, optimization_mode = "favor_size")
report_stream_budget_ci :: proc(ci_rep: ^CI_Report, stderr_w: io.Writer) -> int {
	msg := "stury: budget exceeded (<stdin>): input exceeds memory limit (--max-memory)\n"
	if ci_rep != nil {
		record_input_err_ci(ci_rep, "<stdin>", msg)
		return EXIT_RUNTIME
	}
	if stderr_w.procedure != nil { _, _ = io.write_string(stderr_w, msg) }
	return EXIT_RUNTIME
}

@(private, optimization_mode = "favor_size")
open_stdin_byte_stream_ci :: proc(
	ci_rep: ^CI_Report,
	o: ^Options,
	sp: engine.Spec,
	is_pipe: bool,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	strip_bom := true,
) -> (bs: Byte_Stream, ok: bool, data_err: bool) {
	capture := ci_rep != nil
	err_sb: strings.Builder
	if capture { err_sb = strings.builder_make(0, 128, alloc) }
	defer if capture { strings.builder_destroy(&err_sb) }
	err_w := strings.to_writer(&err_sb) if capture else stderr_w

	bok: bool
	bs, bok = byte_stream_open("-", nil, err_w, alloc)
	if !bok {
		if capture && strings.builder_len(err_sb) > 0 && stderr_w.procedure != nil {
			_, _ = io.write_string(stderr_w, strings.to_string(err_sb))
		}
		return {}, false, false
	}
	if is_pipe { bs.flush_before_read = osink }
	if o.budget.memory > 0 { bs.max_buf = o.budget.memory }
	if dok, comp_err := byte_stream_decompress_if_needed(&bs, "<stdin>", o.budget.memory, err_w, "-", opts = o, spec_hint = sp); !dok {
		read_err := bs.err
		byte_stream_close(&bs)
		if capture && comp_err {
			record_input_err_ci(ci_rep, "<stdin>", strings.to_string(err_sb))
		} else if capture && strings.builder_len(err_sb) > 0 && stderr_w.procedure != nil {
			_, _ = io.write_string(stderr_w, strings.to_string(err_sb))
		} else if !comp_err && read_err != nil {
			report_stdin_read_error(nil, stderr_w, read_err)
		}
		return {}, false, comp_err
	}
	if strip_bom {
		if berr := byte_stream_strip_leading_bom(&bs); berr != nil {
			byte_stream_close(&bs)
			report_stdin_read_error(nil, stderr_w, berr)
			return {}, false, false
		}
		if bs.budget_exceeded {
			byte_stream_close(&bs)
			_ = report_stream_budget_ci(ci_rep, stderr_w)
			return {}, false, true
		}
	}
	return bs, true, false
}

@(private, optimization_mode = "favor_size")
read_input_view_ci :: proc(
	ci_rep: ^CI_Report,
	path: string,
	stdin_override: Maybe([]u8),
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	allow_mmap := true,
	max_memory: u64 = 0,
	is_binary := false,
	opts: ^Options = nil,
	spec_hint: engine.Spec = nil,
	read_path_override := "",
) -> (view: Input_View, ok: bool) {
	if ci_rep == nil {
		return read_input_view(path, stdin_override, stderr_w, alloc, allow_mmap = allow_mmap, max_memory = max_memory, is_binary = is_binary, opts = opts, spec_hint = spec_hint, read_path_override = read_path_override)
	}
	err_sb := strings.builder_make(0, 128, alloc)
	defer strings.builder_destroy(&err_sb)
	v, rok := read_input_view(path, stdin_override, strings.to_writer(&err_sb), alloc, allow_mmap = allow_mmap, max_memory = max_memory, is_binary = is_binary, opts = opts, spec_hint = spec_hint, read_path_override = read_path_override)
	if rok { return v, true }
	captured := strings.to_string(err_sb)
	if v.data_err {
		disp := "<stdin>" if path == "-" else path
		record_input_err_ci(ci_rep, disp, captured)
	} else if len(captured) > 0 && stderr_w.procedure != nil {
		_, _ = io.write_string(stderr_w, captured)
	}
	return v, false
}

@(private)
Schema_Error_Detail :: struct {
	mk:        model.Error_Kind,
	ptr:       string,
	ptr_owned: bool,
	msg:       string,
	ok:        bool,
}

@(private, optimization_mode = "favor_size")
format_schema_error_detail :: proc(
	ce: engine.Check_Error,
	redact_paths: []string,
	alloc: runtime.Allocator,
) -> (d: Schema_Error_Detail) {
	d.mk = model.map_rules_kind(ce.kind)
	ptr, ptr_owned, ptr_ok := schema_problem_pointer(ce, d.mk, alloc)
	if !ptr_ok { return {} }
	msg, mok := schema_error_msg_for(ce, d.mk, ptr, redact_paths, alloc)
	if !mok {
		if ptr_owned { delete(ptr, alloc) }
		return {}
	}
	return {mk = d.mk, ptr = ptr, ptr_owned = ptr_owned, msg = msg, ok = true}
}

@(private, optimization_mode = "favor_size")
schema_error_detail_destroy :: proc(d: ^Schema_Error_Detail, alloc: runtime.Allocator) {
	if d.msg != "" { delete(d.msg, alloc) }
	if d.ptr_owned { delete(d.ptr, alloc) }
	d^ = {}
}

@(private, optimization_mode = "favor_size")
ci_record_schema_errors :: proc(
	r: ^CI_Report,
	file: string,
	entries: []engine.Check_Error,
	psrc: []u8,
	place_off: u64,
	is_binary: bool,
	redact_paths: []string,
	alloc: runtime.Allocator,
	lidx: ^tape.Line_Index = nil,
	record_id: i64 = 0,
	redact_spans: ^Redact_Spans = nil,
	line_offset: i64 = 0,
	col_offset: i64 = 0,
) -> bool {
	if len(entries) == 0 { return true }

	local_lidx: tape.Line_Index
	use_lidx := ensure_line_index(lidx, &local_lidx, alloc)
	defer if lidx == nil { tape.destroy_line_index(&local_lidx) }

	snip_buf: [1024]u8
	for ce in entries {
		d := format_schema_error_detail(ce, redact_paths, alloc)
		if !d.ok {
			r.oom = true
			return false
		}
		inst_loc := ce.instance_location if ce.instance_location != "" else "/"
		line, col := 0, 0
		snippet := ""
		if !is_binary && len(psrc) > 0 {
			off := min(place_off + ce.at, u64(len(psrc)))
			want_snip := r.keep_snippets && !(len(redact_paths) > 0 && model.redact_pointer_matches(inst_loc, redact_paths)) && !snippet_overlaps_redacted(redact_spans, psrc, place_off, off)
			line, col, snippet = locate_error_snippet(psrc, use_lidx, off, line_offset, col_offset, want_snip, snip_buf[:], alloc)
		}
		full_msg := fmt.aprintf("%s at %s", d.msg, inst_loc, allocator = alloc)
		detail_key, dk_err := ci_schema_detail_key(d.mk, ce.keyword, ce.expected, alloc)
		if dk_err != nil {
			delete(full_msg, alloc)
			schema_error_detail_destroy(&d, alloc)
			r.oom = true
			return false
		}
		code, rule_name := ci_schema_rule(d.mk, ce.keyword)
		ok := ci_report_push(r, {
			code        = code,
			rule_name   = rule_name,
			level       = .Error,
			file        = file,
			line        = line,
			col         = col,
			pointer     = inst_loc,
			schema_path = ce.keyword_location,
			detail_key  = detail_key,
			message     = full_msg,
			snippet     = snippet,
			record_id   = record_id,
			exit_code   = EXIT_FALSY,
		})
		delete(detail_key, alloc)
		delete(full_msg, alloc)
		schema_error_detail_destroy(&d, alloc)
		if !ok { return false }
	}
	return true
}

@(private, optimization_mode = "favor_size")
ci_record_filter_errors :: proc(
	r: ^CI_Report,
	file: string,
	errors: []engine.Filter_Error,
	alloc: runtime.Allocator,
) -> bool {
	sb := strings.builder_make(0, 128, alloc)
	defer strings.builder_destroy(&sb)
	for fe in errors {
		msg, merr := engine.check_filter_error_message(fe, alloc)
		if merr != nil {
			r.oom = true
			return false
		}
		code, rule_name := ci_filter_rule(fe.kind)
		strings.builder_reset(&sb)
		switch fe.kind {
		case .Unknown_Member:
			strings.write_string(&sb, fe.step)
		case .Wrong_Type:
			fmt.sbprintf(&sb, "%s:%s:%s", fe.step, fe.actual, fe.expected)
		case .Index_Out_Of_Bounds:
			fmt.sbprintf(&sb, "[%d]/%d", fe.index, fe.tuple_len)
		}
		ok := ci_report_push(r, {
			code       = code,
			rule_name  = rule_name,
			level      = .Error,
			file       = file,
			pointer    = fe.path,
			detail_key = strings.to_string(sb),
			message    = msg,
			suggestion = fe.suggestion,
			exit_code  = EXIT_FALSY,
		})
		delete(msg, alloc)
		if !ok { return false }
	}
	return true
}

@(private, optimization_mode = "favor_size")
ci_record_compat_findings :: proc(
	r: ^CI_Report,
	o: ^Options,
	new_file: string,
	cmp: ^schema.Comparison,
	back_failed: bool,
	fwd_failed: bool,
	alloc: runtime.Allocator,
) -> bool {
	need_back := (o.compat == .Backward || o.compat == .Full) && back_failed
	need_fwd := (o.compat == .Forward || o.compat == .Full) && fwd_failed
	if !need_back && !need_fwd {
		return true
	}

	sb := strings.builder_make(alloc)
	defer strings.builder_destroy(&sb)

	for ch in cmp.changes {
		hits_back := need_back && (ch.effect == .Narrows || ch.effect == .Both || ch.effect == .Unknown)
		hits_fwd := need_fwd && (ch.effect == .Widens || ch.effect == .Both || ch.effect == .Unknown)
		if !hits_back && !hits_fwd {
			continue
		}
		os_txt, os_own, ns_txt, ns_own := schema_change_texts(ch, alloc)
		strings.builder_reset(&sb)
		write_steps(&sb, ch.path, false)
		fmt.sbprintf(&sb, " %s: %s -> %s (%v)", ch.keyword, os_txt, ns_txt, ch.effect)
		if os_own { delete(os_txt, alloc) }
		if ns_own { delete(ns_txt, alloc) }

		ptr, perr := tape.pointer_of(ch.path, alloc)
		if perr != nil {
			r.oom = true
			return false
		}
		code, rule_name: string
		lvl := CI_Level.Error
		switch {
		case hits_back && (ch.effect == .Narrows || ch.effect == .Both):
			code, rule_name = "compat.breaking_change", "Schema change breaks compatibility"
		case hits_fwd && (ch.effect == .Widens || ch.effect == .Both):
			code, rule_name = "compat.forward_change", "Schema change widens accepted values"
		case:
			code, rule_name = "compat.unproven_change", "Schema change has unproven compatibility impact"
			lvl = .Warning
		}
		msg := strings.to_string(sb)
		ok := ci_report_push(r, {
			code        = code,
			rule_name   = rule_name,
			level       = lvl,
			file        = new_file,
			pointer     = ptr,
			schema_path = ch.keyword,
			detail_key  = msg,
			message     = msg,
			exit_code   = EXIT_FALSY,
		})
		delete(ptr, alloc)
		if !ok { return false }
	}

	record_inc :: proc(
		r: ^CI_Report,
		sb: ^strings.Builder,
		new_file, dir, from, to: string,
		inc: schema.Inclusion,
		alloc: runtime.Allocator,
	) -> bool {
		strings.builder_reset(sb)
		code, rule_name: string
		if inc.verdict == .No {
			code = "compat.breaking" if dir == "backward" else "compat.forward_breaking"
			rule_name = "Backward-incompatible schema change" if dir == "backward" else "Forward-incompatible schema change"
			if w, wok := witness_json_text(inc, alloc); wok {
				fmt.sbprintf(sb, "%s compatibility broken: witness %s passes %s and fails %s", dir, w, from, to)
				delete(w, alloc)
			} else {
				fmt.sbprintf(sb, "%s compatibility broken: %s schema is not a subset of %s schema", dir, from, to)
			}
		} else {
			code = "compat.unproven" if dir == "backward" else "compat.forward_unproven"
			rule_name = "Backward schema compatibility could not be proven" if dir == "backward" else "Forward schema compatibility could not be proven"
			if inc.reason != "" {
				fmt.sbprintf(sb, "%s compatibility not proven at %s", dir, inc.reason)
			} else {
				fmt.sbprintf(sb, "%s compatibility could not be proven", dir)
			}
		}
		msg := strings.to_string(sb^)
		return ci_report_push(r, {
			code       = code,
			rule_name  = rule_name,
			level      = .Error,
			file       = new_file,
			detail_key = dir,
			message    = msg,
			exit_code  = EXIT_FALSY,
		})
	}

	if need_back && !record_inc(r, &sb, new_file, "backward", "old", "new", cmp.old_in_new, alloc) { return false }
	if need_fwd && !record_inc(r, &sb, new_file, "forward", "new", "old", cmp.new_in_old, alloc) { return false }
	return true
}

// Returns the 1-based `(line, col)` of the first byte where `orig` and `data` differ.
@(private = "file", optimization_mode = "favor_size")
ci_first_diff_pos :: proc(orig, data: []u8) -> (line, col: int) {
	n := min(len(orig), len(data))
	diff := n
	for i in 0 ..< n {
		if orig[i] != data[i] {
			diff = i
			break
		}
	}
	if len(orig) == 0 { return 1, 1 }
	pl := tape.offset_place(orig, nil, u64(diff))
	return int(pl.line), int(pl.col)
}

@(private, optimization_mode = "favor_size")
ci_record_check_diff :: proc(
	r: ^CI_Report,
	code, rule_name, file, display, check_msg: string,
	orig, data: []u8,
	is_binary: bool,
	alloc: runtime.Allocator,
) -> bool {
	line, col := 0, 0
	if !is_binary {
		line, col = ci_first_diff_pos(orig, data)
	}
	msg := fmt.aprintf("%s %s", display, check_msg, allocator = alloc)
	defer delete(msg, alloc)
	return ci_report_push(r, {
		code       = code,
		rule_name  = rule_name,
		level      = .Error,
		file       = file,
		line       = line,
		col        = col,
		detail_key = code,
		message    = msg,
		exit_code  = EXIT_FALSY,
	})
}

@(private, optimization_mode = "favor_size")
ci_record_sq_finding :: proc(
	r: ^CI_Report,
	f: stury.Sq_Check_Finding,
	disp: string,
	record_id: i64 = 0,
) -> bool {
	is_err := f.severity == .Error
	code := "sq.check" if is_err else "sq.warning"
	rule_name := "sq check assertion failed" if is_err else "sq check warning"
	file := f.file if f.file != "" else disp
	line := f.line if (f.has_loc && f.line > 0) else 0
	col := f.col if (f.has_loc && f.line > 0 && f.col > 0) else 0
	return ci_report_push(r, {
		code       = code,
		rule_name  = rule_name,
		level      = .Error if is_err else .Warning,
		file       = file,
		line       = line,
		col        = col,
		has_offset = f.has_loc,
		offset     = f.offset if f.has_loc else 0,
		length     = f.length if f.has_loc else 0,
		format     = f.format if f.has_loc else "",
		pointer    = f.path,
		detail_key = f.message,
		message    = f.message,
		record_id  = record_id,
		exit_code  = EXIT_FALSY if is_err else EXIT_OK,
	})
}
