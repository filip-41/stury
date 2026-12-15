package cli

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:unicode/utf8"
import "stury:engine"

// Writes XML 1.0-safe UTF-8 text or attribute value, sanitizing invalid UTF-8 bytes,
// illegal XML 1.0 codepoints (`< 0x20` except `\t\n\r`, plus `U+FFFE`/`U+FFFF`), and
// escaping `\n`/`\r`/`\t` as character references inside attributes.
@(private = "file", optimization_mode = "favor_size")
write_xml_escaped :: proc(sb: ^strings.Builder, s: string, is_attr: bool) {
	b := transmute([]u8)s
	i := 0
	for i < len(b) {
		r, n := utf8.decode_rune(b[i:])
		if r == utf8.RUNE_ERROR && n == 1 {
			strings.write_rune(sb, utf8.RUNE_ERROR)
			i += 1
			continue
		}
		switch r {
		case '&':  strings.write_string(sb, "&amp;")
		case '<':  strings.write_string(sb, "&lt;")
		case '>':  strings.write_string(sb, "&gt;")
		case '"':  strings.write_string(sb, "&quot;")
		case '\'': strings.write_string(sb, "&apos;")
		case '\n': strings.write_string(sb, "&#10;" if is_attr else "\n")
		case '\r': strings.write_string(sb, "&#13;" if is_attr else "\r")
		case '\t': strings.write_string(sb, "&#9;" if is_attr else "\t")
		case:
			if r < 0x20 || r == 0xFFFE || r == 0xFFFF {
				strings.write_byte(sb, '?')
			} else {
				strings.write_bytes(sb, b[i:i + n])
			}
		}
		i += n
	}
}

@(private, optimization_mode = "favor_size")
emit_junit_report :: proc(r: ^CI_Report, osink: ^Out_Stream, alloc: runtime.Allocator) -> bool {
	// Collect unique target cases + resolve synthetic stdin/filter/schema fallback once in O(T + F).
	cases, cerr := make([dynamic]string, 0, max(len(r.targets), 4), alloc)
	if cerr != nil { return false }
	defer delete(cases)
	case_map, cmerr := make(map[string]int, max(len(r.targets), 4), alloc)
	if cmerr != nil { return false }
	defer delete(case_map)

	empty_target_idx := -1
	for t in r.targets {
		idx := len(cases)
		if _, aerr := append(&cases, t); aerr != nil { return false }
		case_map[t] = idx
		if empty_target_idx < 0 && (t == "<stdin>" || t == "<filter>" || t == "<schema>") {
			empty_target_idx = idx
		}
	}

	// Map each visible finding to its target index in O(F), chaining per-target lists in order.
	f_targets, fterr := make([]int, len(r.findings), alloc)
	if fterr != nil { return false }
	defer delete(f_targets, alloc)

	for f, fi in r.findings {
		if !finding_visible(f) {
			f_targets[fi] = -1
			continue
		}
		if f.file != "" {
			if idx, ok := case_map[f.file]; ok {
				f_targets[fi] = idx
			} else {
				idx = len(cases)
				if _, aerr := append(&cases, f.file); aerr != nil { return false }
				case_map[f.file] = idx
				f_targets[fi] = idx
			}
		} else {
			if empty_target_idx < 0 {
				empty_target_idx = len(cases)
				if _, aerr := append(&cases, "<stdin>"); aerr != nil { return false }
				case_map["<stdin>"] = empty_target_idx
			}
			f_targets[fi] = empty_target_idx
		}
	}

	head, herr := make([]int, len(cases), alloc)
	if herr != nil { return false }
	defer delete(head, alloc)
	tail, terr := make([]int, len(cases), alloc)
	if terr != nil { return false }
	defer delete(tail, alloc)
	counts, cterr := make([]int, len(cases), alloc)
	if cterr != nil { return false }
	defer delete(counts, alloc)
	next, nerr := make([]int, len(r.findings), alloc)
	if nerr != nil { return false }
	defer delete(next, alloc)
	for i in 0 ..< len(cases) { head[i] = -1; tail[i] = -1 }

	fail_cases := 0
	for fi in 0 ..< len(r.findings) {
		ci := f_targets[fi]
		if ci < 0 { continue }
		next[fi] = -1
		if head[ci] < 0 {
			head[ci] = fi
			tail[ci] = fi
			fail_cases += 1
		} else {
			next[tail[ci]] = fi
			tail[ci] = fi
		}
		counts[ci] += 1
	}

	suite := r.suite_name if r.suite_name != "" else "stury"
	sb := strings.builder_make(0, 512, alloc)
	defer strings.builder_destroy(&sb)

	strings.write_string(&sb, "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n")
	fmt.sbprintf(&sb, "<testsuites tests=\"%d\" failures=\"%d\" errors=\"0\">\n", len(cases), fail_cases)
	strings.write_string(&sb, "  <testsuite name=\"")
	write_xml_escaped(&sb, suite, true)
	fmt.sbprintf(&sb, "\" tests=\"%d\" failures=\"%d\" errors=\"0\">\n", len(cases), fail_cases)
	if !out_stream_write(osink, transmute([]u8)strings.to_string(sb)) { return false }

	for c, ci in cases {
		strings.builder_reset(&sb)
		strings.write_string(&sb, "    <testcase classname=\"")
		write_xml_escaped(&sb, suite, true)
		strings.write_string(&sb, "\" name=\"")
		write_xml_escaped(&sb, c, true)
		if head[ci] < 0 {
			strings.write_string(&sb, "\"/>\n")
			if !out_stream_write(osink, transmute([]u8)strings.to_string(sb)) { return false }
			continue
		}
		strings.write_string(&sb, "\">\n")
		// At most 1 `<failure>` per `<testcase>` (JUnit XSD `maxOccurs="1"`).
		first := r.findings[head[ci]]
		primary_code := first.code
		if counts[ci] > 1 {
			for fi := head[ci]; fi >= 0; fi = next[fi] {
				ff := r.findings[fi]
				if ff.exit_code == EXIT_RUNTIME || ff.code == "compat.breaking" || ff.code == "compat.forward_breaking" {
					primary_code = ff.code
					break
				}
			}
		}
		strings.write_string(&sb, "      <failure type=\"")
		write_xml_escaped(&sb, primary_code, true)
		strings.write_string(&sb, "\" message=\"")
		if counts[ci] == 1 {
			write_xml_escaped(&sb, first.message, true)
		} else {
			fmt.sbprintf(&sb, "%d failures (first: ", counts[ci])
			write_xml_escaped(&sb, first.message, true)
			strings.write_byte(&sb, ')')
		}
		strings.write_string(&sb, "\">")
		for fi := head[ci]; fi >= 0; fi = next[fi] {
			if fi != head[ci] { strings.write_byte(&sb, '\n') }
			f := r.findings[fi]
			if f.file != "" {
				write_xml_escaped(&sb, f.file, false)
				if f.line > 0 {
					fmt.sbprintf(&sb, ":%d", f.line)
					if f.col > 0 { fmt.sbprintf(&sb, ":%d", f.col) }
				}
				strings.write_string(&sb, ": ")
			}
			if counts[ci] > 1 && f.code != "" {
				strings.write_byte(&sb, '[')
				write_xml_escaped(&sb, f.code, false)
				strings.write_string(&sb, "] ")
			}
			write_xml_escaped(&sb, f.message, false)
			if f.schema_path != "" {
				strings.write_string(&sb, " (schema: ")
				write_xml_escaped(&sb, f.schema_path, false)
				strings.write_byte(&sb, ')')
			}
		}
		strings.write_string(&sb, "</failure>\n    </testcase>\n")
		if !out_stream_write(osink, transmute([]u8)strings.to_string(sb)) { return false }
	}

	return out_stream_write(osink, transmute([]u8)string("  </testsuite>\n</testsuites>\n"))
}

// ---- RFC 9457 Problem Details emitter (normal and baselined)

@(private, optimization_mode = "favor_size")
emit_problem_object :: proc(
	osink: ^Out_Stream,
	display: string,
	findings: []CI_Finding,
	truncated: bool,
	is_filter: bool,
	alloc: runtime.Allocator,
) -> bool {
	if len(findings) == 0 && truncated {
		return true
	}
	tt: engine.Write_Token_Tape
	if engine.token_tape_start(&tt, false, 0, alloc) != nil { return false }
	defer engine.token_tape_drop(&tt)

	detail_buf: [64]u8
	detail: string
	noun := "filter error" if is_filter else "validation error"
	if len(findings) == 0 && !is_filter {
		detail = "input failed schema validation"
	} else if truncated {
		detail = fmt.bprintf(detail_buf[:], "at least %d %s%s", len(findings), noun, "" if len(findings) == 1 else "s")
	} else {
		detail = fmt.bprintf(detail_buf[:], "%d %s%s", len(findings), noun, "" if len(findings) == 1 else "s")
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

	for f in findings {
		if !ok { break }
		pcode := f.problem_code if f.problem_code != "" else f.code
		rmsg := f.raw_message if f.raw_message != "" else f.message
		pptr := f.pointer if is_filter else (f.problem_pointer if f.has_problem_pointer else f.pointer)
		ok = tt_open(&tt, .Object) &&
			tt_kv_safe(&tt, "path" if is_filter else "pointer", pptr, alloc) &&
			tt_kv_safe(&tt, "code", pcode, alloc) &&
			tt_kv_safe(&tt, "message", rmsg, alloc)
		if ok && is_filter && f.suggestion != "" {
			ok = tt_kv_safe(&tt, "suggestion", f.suggestion, alloc)
		}
		ok = ok && tt_close(&tt)
	}
	ok = ok && tt_close(&tt)
	if ok && truncated { ok = tt_kv(&tt, "truncated", .True, "") }
	ok = ok && tt_close(&tt)
	return ok && tt_finish_json(&tt, osink, 0, alloc)
}

@(private, optimization_mode = "favor_size")
emit_problem_report :: proc(
	r: ^CI_Report,
	osink: ^Out_Stream,
	is_filter: bool,
	truncated: bool,
	alloc: runtime.Allocator,
) -> bool {
	group, gerr := make([dynamic]CI_Finding, 0, min(len(r.findings), 16), alloc)
	if gerr != nil { return false }
	defer delete(group)

	if is_filter {
		any_trunc := truncated
		for f in r.findings {
			if f.baselined { continue }
			if f.truncated_out { any_trunc = true; continue }
			if _, aerr := append(&group, f); aerr != nil { return false }
		}
		if len(group) == 0 { return true }
		return emit_problem_object(osink, "", group[:], any_trunc, true, alloc)
	}

	// Emit one Problem Details JSON line per contiguous `(file, record_id)` group of visible findings.
	i := 0
	for i < len(r.findings) {
		f0 := r.findings[i]
		if f0.baselined || f0.truncated_out {
			i += 1
			continue
		}
		clear(&group)
		file_key := f0.file
		rec_key := f0.record_id
		group_trunc := false
		for i < len(r.findings) {
			fi := r.findings[i]
			if fi.file != file_key || fi.record_id != rec_key { break }
			if !fi.baselined {
				if fi.truncated_out {
					group_trunc = true
				} else if _, aerr := append(&group, fi); aerr != nil {
					return false
				}
			}
			i += 1
		}
		disp := file_key if file_key != "" else "<stdin>"
		if !emit_problem_object(osink, disp, group[:], group_trunc, false, alloc) {
			return false
		}
	}
	return true
}
