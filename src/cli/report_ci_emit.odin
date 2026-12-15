package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:strings"
import "stury:engine"

// CI report output serializers.

@(private = "file", rodata)
CI_LEVEL_NAMES := [CI_Level]string{
	.Error   = "error",
	.Warning = "warning",
	.Note    = "note",
}

@(private = "file", rodata)
CI_GITHUB_CMDS := [CI_Level]string{
	.Error   = "::error",
	.Warning = "::warning",
	.Note    = "::notice",
}

@(private = "file", rodata)
CI_GITLAB_SEVERITIES := [CI_Level]string{
	.Error   = "major",
	.Warning = "minor",
	.Note    = "info",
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
	any_trunc := r.truncated
	for f in r.findings {
		if f.baselined { continue }
		if f.truncated_out { any_trunc = true }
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
	if ok && any_trunc {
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
		ok = tt_open(&tt, .Object) && tt_kv_safe(&tt, "ruleId", f.code, alloc)
		if ok {
			if ridx, found := rule_idx[f.code]; found {
				ok = tt_kv_int(&tt, "ruleIndex", ridx)
			}
		}
		ok = ok &&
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
	visible := 0
	for f in r.findings {
		if finding_visible(f) { visible += 1 }
	}
	if visible == 0 {
		return out_stream_write(osink, transmute([]u8)string("[]\n"))
	}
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

@(optimization_mode = "favor_size")
ci_report_emit :: proc(r: ^CI_Report, kind: Report_Kind, osink: ^Out_Stream, alloc: runtime.Allocator) -> bool {
	if r == nil || r.oom { return false }
	#partial switch kind {
	case .Json:   return emit_json_report(r, osink, alloc)
	case .Sarif:  return emit_sarif_report(r, osink, alloc)
	case .Github: return emit_github_report(r, osink, alloc)
	case .Gitlab: return emit_gitlab_report(r, osink, alloc)
	case .Junit:  return emit_junit_report(r, osink, alloc)
	case .Ndjson: return true // diff payload format, never emitted as a CI report
	}
	return true
}

@(private, optimization_mode = "favor_size")
ci_report_finish_emit :: proc(
	r: ^CI_Report,
	kind: Report_Kind,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> (code: int, ok: bool) {
	if r.oom || !ci_report_emit(r, kind, osink, alloc) {
		if osink.failed { return report_stdout_error(stderr_w, osink.io_err), false }
		fmt.wprintln(stderr_w, "stury: error: out of memory")
		return EXIT_RUNTIME, false
	}
	return EXIT_OK, true
}
