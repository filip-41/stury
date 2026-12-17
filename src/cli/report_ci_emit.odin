package cli

import "base:intrinsics"
import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:io"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"
import "stury:engine"

// CI report output serializers and shared token-tape JSON helpers.

@(private, optimization_mode = "favor_size")
tt_kv :: proc(tt: ^engine.Write_Token_Tape, k: string, kind: engine.Write_Token_Kind, v: string) -> bool {
	return engine.token_tape_take(tt, .Key, k) == nil && engine.token_tape_take(tt, kind, v) == nil
}

@(private, optimization_mode = "favor_size")
tt_open :: proc(tt: ^engine.Write_Token_Tape, kind: engine.Write_Token_Kind) -> bool {
	return engine.token_tape_take(tt, kind, "") == nil
}

@(private, optimization_mode = "favor_size")
tt_key_open :: proc(tt: ^engine.Write_Token_Tape, k: string, kind: engine.Write_Token_Kind) -> bool {
	return engine.token_tape_take(tt, .Key, k) == nil && engine.token_tape_take(tt, kind, "") == nil
}

@(private, optimization_mode = "favor_size")
tt_close :: proc(tt: ^engine.Write_Token_Tape) -> bool {
	return engine.token_tape_take(tt, .Close, "") == nil
}

@(private, optimization_mode = "favor_size")
sanitize_utf8_text :: proc(text: []u8, alloc: runtime.Allocator) -> (s: string, owned: bool) {
	raw := string(text)
	if utf8.valid_string(raw) { return raw, false }
	sb := strings.builder_make(0, len(text) + 16, alloc)
	for i := 0; i < len(text); {
		r, n := utf8.decode_rune(text[i:])
		if r == utf8.RUNE_ERROR && n == 1 {
			strings.write_rune(&sb, utf8.RUNE_ERROR)
			i += 1
		} else {
			strings.write_bytes(&sb, text[i:i + n])
			i += n
		}
	}
	return strings.to_string(sb), true
}

@(private, optimization_mode = "favor_size")
tt_kv_safe :: proc(tt: ^engine.Write_Token_Tape, k, v: string, alloc: runtime.Allocator) -> bool {
	s, owned := sanitize_utf8_text(transmute([]u8)v, alloc)
	defer if owned { delete(s, alloc) }
	return tt_kv(tt, k, .String, s)
}

@(private, optimization_mode = "favor_size")
tt_kv_int :: proc(tt: ^engine.Write_Token_Tape, k: string, v: $T) -> bool where intrinsics.type_is_integer(T) {
	num_buf: [24]u8
	return tt_kv(tt, k, .Number, strconv.write_int(num_buf[:], i64(v), 10))
}

@(private, optimization_mode = "favor_size")
tt_to_json_bytes :: proc(tt: ^engine.Write_Token_Tape, indent: u8, alloc: runtime.Allocator) -> (out: []u8, ok: bool) {
	doc, derr := engine.token_tape_document(tt)
	if derr != nil { return nil, false }
	buf: bytes.Buffer
	bytes.buffer_init_allocator(&buf, 0, 256, alloc)
	if _, werr := engine.write_to(bytes.buffer_to_stream(&buf), &doc, engine.spec_of_id(.Json), {indent = indent}, alloc); werr != nil {
		bytes.buffer_destroy(&buf)
		return nil, false
	}
	if bytes.buffer_write_byte(&buf, '\n') != nil {
		bytes.buffer_destroy(&buf)
		return nil, false
	}
	return bytes.buffer_to_bytes(&buf), true
}

@(private, optimization_mode = "favor_size")
tt_finish_json :: proc(tt: ^engine.Write_Token_Tape, osink: ^Out_Stream, indent: u8, alloc: runtime.Allocator) -> bool {
	doc, derr := engine.token_tape_document(tt)
	if derr != nil { return false }
	return write_doc_line(osink, &doc, engine.spec_of_id(.Json), {indent = indent}, alloc)
}

@(private = "file", rodata)
CI_LEVEL_NAMES := [CI_Level]string{
	.Error   = "error",
	.Warning = "warning",
}

@(private = "file", rodata)
CI_GITHUB_CMDS := [CI_Level]string{
	.Error   = "::error",
	.Warning = "::warning",
}

@(private = "file", rodata)
CI_GITLAB_SEVERITIES := [CI_Level]string{
	.Error   = "major",
	.Warning = "minor",
}

@(private = "file", optimization_mode = "favor_size")
is_rfc3986_path_safe :: proc "contextless" (c: u8) -> bool {
	if (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') { return true }
	switch c {
	case '-', '.', '_', '~', '!', '$', '&', '\'', '(', ')', '*', '+', ',', ';', '=', '@', '/', ':':
		return true
	}
	return false
}

@(private = "file", optimization_mode = "favor_size")
ci_sarif_uri :: proc(path: string, alloc: runtime.Allocator) -> (s: string, owned: bool, ok: bool) {
	is_win_drive := len(path) >= 3 && ((path[0] >= 'A' && path[0] <= 'Z') || (path[0] >= 'a' && path[0] <= 'z')) && path[1] == ':' && path[2] == '/'
	first_slash := strings.index_byte(path, '/')
	needs_esc := is_win_drive
	if !needs_esc {
		for i in 0 ..< len(path) {
			c := path[i]
			if !is_rfc3986_path_safe(c) || (c == ':' && (first_slash < 0 || i < first_slash)) {
				needs_esc = true
				break
			}
		}
	}
	if !needs_esc { return path, false, true }

	hex := "0123456789ABCDEF"
	sb, serr := strings.builder_make(0, len(path) + 16, alloc)
	if serr != nil { return "", false, false }
	start := 0
	if is_win_drive {
		if _, werr := strings.write_string(&sb, "file:///"); werr != nil { strings.builder_destroy(&sb); return "", false, false }
		if _, werr := strings.write_string(&sb, path[:2]); werr != nil { strings.builder_destroy(&sb); return "", false, false }
		start = 2
	}
	for i := start; i < len(path); i += 1 {
		c := path[i]
		colon_in_first_rel := !is_win_drive && c == ':' && (first_slash < 0 || i < first_slash)
		if !is_rfc3986_path_safe(c) || colon_in_first_rel {
			buf := [3]u8{'%', hex[c >> 4], hex[c & 0x0f]}
			if _, werr := strings.write_bytes(&sb, buf[:]); werr != nil {
				strings.builder_destroy(&sb)
				return "", false, false
			}
		} else {
			if _, werr := strings.write_byte(&sb, c); werr != nil {
				strings.builder_destroy(&sb)
				return "", false, false
			}
		}
	}
	return strings.to_string(sb), true, true
}

@(private, optimization_mode = "favor_size")
finding_visible :: proc "contextless" (f: CI_Finding) -> bool {
	return !f.baselined && !f.truncated_out
}

@(private = "file", optimization_mode = "favor_size")
emit_json_report :: proc(r: ^CI_Report, osink: ^Out_Stream, alloc: runtime.Allocator) -> bool {
	err_cnt, warn_cnt, new_cnt := 0, 0, 0
	for f in r.findings {
		if f.baselined { continue }
		new_cnt += 1
		if f.level == .Error {
			err_cnt += 1
		} else if f.level == .Warning {
			warn_cnt += 1
		}
	}
	err_cnt += r.omitted_errors
	new_cnt += r.omitted_errors
	total_cnt := new_cnt + r.baselined_count

	tt: engine.Write_Token_Tape
	if engine.token_tape_start(&tt, false, 0, alloc) != nil { return false }
	defer engine.token_tape_drop(&tt)

	ok := tt_open(&tt, .Object) &&
		tt_kv_int(&tt, "version", JSON_REPORT_VERSION) &&
		tt_key_open(&tt, "summary", .Object) &&
		tt_kv_int(&tt, "total", total_cnt) &&
		tt_kv_int(&tt, "errors", err_cnt) &&
		tt_kv_int(&tt, "warnings", warn_cnt) &&
		tt_kv_int(&tt, "baselined", r.baselined_count) &&
		tt_kv_int(&tt, "new", new_cnt)
	if ok && r.truncated {
		ok = tt_kv(&tt, "truncated", .True, "")
	}
	ok = ok &&
		tt_close(&tt) &&
		tt_key_open(&tt, "diagnostics", .Array)

	for f in r.findings {
		if !ok { break }
		if !finding_visible(f) { continue }
		ok = tt_open(&tt, .Object) &&
			tt_kv_safe(&tt, "code", f.code, alloc) &&
			tt_kv(&tt, "severity", .String, CI_LEVEL_NAMES[f.level]) &&
			tt_kv_safe(&tt, "message", f.message, alloc) &&
			tt_kv_safe(&tt, "file", f.file, alloc) &&
			tt_kv_int(&tt, "line", f.line) &&
			tt_kv_int(&tt, "column", f.col) &&
			tt_kv_safe(&tt, "pointer", f.pointer, alloc) &&
			tt_kv_safe(&tt, "schema_path", f.schema_path, alloc) &&
			tt_kv(&tt, "fingerprint", .String, f.fingerprint)
		if ok && f.suggestion != "" {
			ok = tt_kv_safe(&tt, "suggestion", f.suggestion, alloc)
		}
		ok = ok && tt_close(&tt)
	}

	ok = ok && tt_close(&tt) && tt_close(&tt)
	return ok && tt_finish_json(&tt, osink, 2, alloc)
}

@(private = "file", optimization_mode = "favor_size")
emit_sarif_report :: proc(r: ^CI_Report, osink: ^Out_Stream, alloc: runtime.Allocator) -> bool {
	CI_Rule :: struct { id, desc: string }
	rules, rerr := make([dynamic]CI_Rule, 0, min(len(r.findings), 16), alloc)
	if rerr != nil { return false }
	defer delete(rules)
	rule_idx, merr := make(map[string]int, min(len(r.findings), 16), alloc)
	if merr != nil { return false }
	defer delete(rule_idx)

	for f in r.findings {
		if !finding_visible(f) { continue }
		if f.code not_in rule_idx {
			if reserve(&rule_idx, len(rule_idx) + 1) != nil { return false }
			rule_idx[f.code] = len(rules)
			if _, aerr := append(&rules, CI_Rule{id = f.code, desc = f.rule_name if f.rule_name != "" else f.code}); aerr != nil {
				return false
			}
		}
	}

	tt: engine.Write_Token_Tape
	if engine.token_tape_start(&tt, false, 0, alloc) != nil { return false }
	defer engine.token_tape_drop(&tt)

	ok := tt_open(&tt, .Object) &&
		tt_kv(&tt, "$schema", .String, SARIF_SCHEMA_URI) &&
		tt_kv(&tt, "version", .String, SARIF_VERSION) &&
		tt_key_open(&tt, "runs", .Array) &&
		tt_open(&tt, .Object) &&
		tt_key_open(&tt, "tool", .Object) &&
		tt_key_open(&tt, "driver", .Object) &&
		tt_kv(&tt, "name", .String, "stury") &&
		tt_kv(&tt, "version", .String, VERSION) &&
		tt_kv(&tt, "informationUri", .String, STURY_INFO_URI) &&
		tt_key_open(&tt, "rules", .Array)

	for rl in rules {
		if !ok { break }
		ok = tt_open(&tt, .Object) &&
			tt_kv_safe(&tt, "id", rl.id, alloc) &&
			tt_key_open(&tt, "shortDescription", .Object) &&
			tt_kv_safe(&tt, "text", rl.desc, alloc) &&
			tt_close(&tt) &&
			tt_close(&tt)
	}
	ok = ok && tt_close(&tt) && tt_close(&tt) && tt_close(&tt) && tt_key_open(&tt, "results", .Array)

	for f in r.findings {
		if !ok { break }
		if !finding_visible(f) { continue }
		ok = tt_open(&tt, .Object) &&
			tt_kv_safe(&tt, "ruleId", f.code, alloc) &&
			tt_kv_int(&tt, "ruleIndex", rule_idx[f.code]) &&
			tt_kv(&tt, "level", .String, CI_LEVEL_NAMES[f.level]) &&
			tt_key_open(&tt, "message", .Object) &&
			tt_kv_safe(&tt, "text", f.message, alloc) &&
			tt_close(&tt)

		if ok && f.fingerprint != "" {
			ok = tt_key_open(&tt, "partialFingerprints", .Object) &&
				tt_kv(&tt, "primaryLocationLineHash", .String, f.fingerprint) &&
				tt_kv(&tt, "stury/v1", .String, f.fingerprint) &&
				tt_close(&tt)
		}

		if ok && f.file != "" {
			uri, uri_owned, uri_ok := ci_sarif_uri(f.file, alloc)
			if !uri_ok { return false }
			ok = tt_key_open(&tt, "locations", .Array) &&
				tt_open(&tt, .Object) &&
				tt_key_open(&tt, "physicalLocation", .Object) &&
				tt_key_open(&tt, "artifactLocation", .Object) &&
				tt_kv_safe(&tt, "uri", uri, alloc) &&
				tt_close(&tt)
			if uri_owned { delete(uri, alloc) }
			if ok && f.line > 0 {
				ok = tt_key_open(&tt, "region", .Object) && tt_kv_int(&tt, "startLine", f.line)
				if ok && f.col > 0 { ok = tt_kv_int(&tt, "startColumn", f.col) }
				ok = ok && tt_close(&tt)
			}
			ok = ok && tt_close(&tt) && tt_close(&tt) && tt_close(&tt)
		}

		if ok && (f.pointer != "" || f.schema_path != "" || f.suggestion != "") {
			ok = tt_key_open(&tt, "properties", .Object)
			if ok && f.pointer != "" { ok = tt_kv_safe(&tt, "pointer", f.pointer, alloc) }
			if ok && f.schema_path != "" { ok = tt_kv_safe(&tt, "schemaPath", f.schema_path, alloc) }
			if ok && f.suggestion != "" { ok = tt_kv_safe(&tt, "suggestion", f.suggestion, alloc) }
			ok = ok && tt_close(&tt)
		}
		ok = ok && tt_close(&tt)
	}

	ok = ok && tt_close(&tt) && tt_close(&tt) && tt_close(&tt) && tt_close(&tt)
	return ok && tt_finish_json(&tt, osink, 2, alloc)
}

@(private = "file", optimization_mode = "favor_size")
write_github_escaped :: proc(sb: ^strings.Builder, s: string, is_prop: bool) {
	for i in 0 ..< len(s) {
		switch s[i] {
		case '%':  strings.write_string(sb, "%25")
		case '\r': strings.write_string(sb, "%0D")
		case '\n': strings.write_string(sb, "%0A")
		case ':':
			if is_prop { strings.write_string(sb, "%3A") } else { strings.write_byte(sb, ':') }
		case ',':
			if is_prop { strings.write_string(sb, "%2C") } else { strings.write_byte(sb, ',') }
		case:
			strings.write_byte(sb, s[i])
		}
	}
}

@(private = "file", optimization_mode = "favor_size")
emit_github_report :: proc(r: ^CI_Report, osink: ^Out_Stream, alloc: runtime.Allocator) -> bool {
	sb := strings.builder_make(0, 256, alloc)
	defer strings.builder_destroy(&sb)
	for f in r.findings {
		if !finding_visible(f) { continue }
		strings.builder_reset(&sb)
		strings.write_string(&sb, CI_GITHUB_CMDS[f.level])
		has_param := false
		if f.file != "" {
			strings.write_string(&sb, " file=")
			write_github_escaped(&sb, f.file, true)
			has_param = true
			if f.line > 0 {
				fmt.sbprintf(&sb, ",line=%d", f.line)
				if f.col > 0 { fmt.sbprintf(&sb, ",col=%d", f.col) }
			}
		}
		if f.code != "" {
			strings.write_string(&sb, ",title=" if has_param else " title=")
			write_github_escaped(&sb, f.code, true)
		}
		strings.write_string(&sb, "::")
		write_github_escaped(&sb, f.message, false)
		strings.write_byte(&sb, '\n')
		if !out_stream_write(osink, transmute([]u8)strings.to_string(sb)) { return false }
	}
	return true
}

@(private = "file", optimization_mode = "favor_size")
emit_gitlab_report :: proc(r: ^CI_Report, osink: ^Out_Stream, alloc: runtime.Allocator) -> bool {
	tt: engine.Write_Token_Tape
	if engine.token_tape_start(&tt, false, 0, alloc) != nil { return false }
	defer engine.token_tape_drop(&tt)

	ok := tt_open(&tt, .Array)
	for f in r.findings {
		if !ok { break }
		if !finding_visible(f) { continue }
		loc_path := f.file if f.file != "" else "<stdin>"
		begin_line := f.line if f.line > 0 else 1
		ok = tt_open(&tt, .Object) &&
			tt_kv_safe(&tt, "description", f.message, alloc) &&
			tt_kv_safe(&tt, "check_name", f.code, alloc) &&
			tt_kv(&tt, "fingerprint", .String, f.fingerprint) &&
			tt_kv(&tt, "severity", .String, CI_GITLAB_SEVERITIES[f.level]) &&
			tt_key_open(&tt, "location", .Object) &&
			tt_kv_safe(&tt, "path", loc_path, alloc) &&
			tt_key_open(&tt, "lines", .Object) &&
			tt_kv_int(&tt, "begin", begin_line) &&
			tt_close(&tt) &&
			tt_close(&tt) &&
			tt_close(&tt)
	}
	ok = ok && tt_close(&tt)
	return ok && tt_finish_json(&tt, osink, 2, alloc)
}

// ---- RFC 9457 Problem Details emitter (normal and baselined)

@(private)
Problem_Item :: struct {
	pointer:    string,
	code:       string,
	message:    string,
	suggestion: string,
}

@(private, optimization_mode = "favor_size")
emit_problem_items :: proc(
	osink: ^Out_Stream,
	display: string,
	items: []Problem_Item,
	truncated: bool,
	is_filter: bool,
	alloc: runtime.Allocator,
) -> bool {
	if len(items) == 0 && truncated { return true }
	tt: engine.Write_Token_Tape
	if engine.token_tape_start(&tt, false, 0, alloc) != nil { return false }
	defer engine.token_tape_drop(&tt)

	detail_buf: [64]u8
	detail: string
	noun := "filter error" if is_filter else "validation error"
	if len(items) == 0 && !is_filter {
		detail = "input failed schema validation"
	} else {
		pfx := "at least " if truncated else ""
		detail = fmt.bprintf(detail_buf[:], "%s%d %s%s", pfx, len(items), noun, "" if len(items) == 1 else "s")
	}

	ok := tt_open(&tt, .Object) &&
		tt_kv(&tt, "type", .String, "about:blank") &&
		tt_kv(&tt, "title", .String, "Invalid filter" if is_filter else "Invalid input") &&
		tt_kv(&tt, "status", .Number, "422") &&
		tt_kv(&tt, "detail", .String, detail)
	if !is_filter {
		if ok && display != "" && display != "<stdin>" { ok = tt_kv_safe(&tt, "instance", display, alloc) }
		if ok && display != "" { ok = tt_kv_safe(&tt, "file", display, alloc) }
	}
	ok = ok && tt_key_open(&tt, "errors", .Array)

	for it in items {
		if !ok { break }
		ok = tt_open(&tt, .Object) &&
			tt_kv_safe(&tt, "path" if is_filter else "pointer", it.pointer, alloc) &&
			tt_kv_safe(&tt, "code", it.code, alloc) &&
			tt_kv_safe(&tt, "message", it.message, alloc)
		if ok && is_filter && it.suggestion != "" {
			ok = tt_kv_safe(&tt, "suggestion", it.suggestion, alloc)
		}
		ok = ok && tt_close(&tt)
	}
	ok = ok && tt_close(&tt)
	if ok && truncated { ok = tt_kv(&tt, "truncated", .True, "") }
	ok = ok && tt_close(&tt)
	return ok && tt_finish_json(&tt, osink, 0, alloc)
}

@(private = "file", optimization_mode = "favor_size")
finding_to_problem_item :: proc "contextless" (f: CI_Finding, is_filter: bool) -> Problem_Item {
	return {
		pointer    = f.pointer if is_filter else (f.problem_pointer if f.has_problem_pointer else f.pointer),
		code       = f.problem_code,
		message    = f.raw_message,
		suggestion = f.suggestion,
	}
}

@(private, optimization_mode = "favor_size")
emit_problem_report :: proc(
	r: ^CI_Report,
	osink: ^Out_Stream,
	is_filter: bool,
	truncated: bool,
	alloc: runtime.Allocator,
) -> bool {
	group, gerr := make([dynamic]Problem_Item, 0, min(len(r.findings), 16), alloc)
	if gerr != nil { return false }
	defer delete(group)

	if is_filter {
		any_trunc := truncated
		for f in r.findings {
			if f.baselined { continue }
			if f.truncated_out { any_trunc = true; continue }
			if _, aerr := append(&group, finding_to_problem_item(f, true)); aerr != nil { return false }
		}
		if len(group) == 0 { return true }
		return emit_problem_items(osink, "", group[:], any_trunc, true, alloc)
	}

	// Emit one Problem Details JSON line per contiguous `(file, record_id)` group of visible findings.
	i := 0
	for i < len(r.findings) {
		f0 := r.findings[i]
		if !finding_visible(f0) {
			i += 1
			continue
		}
		clear(&group)
		file_key, rec_key := f0.file, f0.record_id
		group_trunc := false
		for i < len(r.findings) {
			fi := r.findings[i]
			if fi.file != file_key || fi.record_id != rec_key { break }
			if !fi.baselined {
				if fi.truncated_out {
					group_trunc = true
				} else if _, aerr := append(&group, finding_to_problem_item(fi, false)); aerr != nil {
					return false
				}
			}
			i += 1
		}
		disp := file_key if file_key != "" else "<stdin>"
		if !emit_problem_items(osink, disp, group[:], group_trunc, false, alloc) {
			return false
		}
	}
	return true
}

@(optimization_mode = "favor_size")
ci_report_emit :: proc(r: ^CI_Report, kind: Report_Kind, osink: ^Out_Stream, alloc: runtime.Allocator) -> bool {
	if r == nil || r.oom { return false }
	#partial switch kind {
	case .Json:   return emit_json_report(r, osink, alloc)
	case .Sarif:  return emit_sarif_report(r, osink, alloc)
	case .Github: return emit_github_report(r, osink, alloc)
	case .Gitlab: return emit_gitlab_report(r, osink, alloc)
	case .Junit:  return emit_junit_report(r, osink, alloc)
	}
	return true
}

@(private, optimization_mode = "favor_size")
ci_emit_failure_code :: proc(osink: ^Out_Stream, stderr_w: io.Writer) -> int {
	if osink.failed { return report_stdout_error(stderr_w, osink.io_err) }
	if stderr_w.procedure != nil { fmt.wprintln(stderr_w, "stury: error: out of memory") }
	return EXIT_RUNTIME
}

@(private, optimization_mode = "favor_size")
ci_report_finish_emit :: proc(
	r: ^CI_Report,
	kind: Report_Kind,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> int {
	if r.oom || !ci_report_emit(r, kind, osink, alloc) {
		return ci_emit_failure_code(osink, stderr_w)
	}
	return EXIT_OK
}
