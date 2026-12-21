package cli

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:unicode/utf8"

// Writes XML 1.0-safe UTF-8 text or attribute value, sanitizing invalid UTF-8 bytes,
// illegal XML 1.0 codepoints (`< 0x20` except `\t\n\r`, plus `U+FFFE`/`U+FFFF`), always escaping `\r`
// as `&#13;` and escaping `\n`/`\t` as character references inside attributes.
@(private = "file", optimization_mode = "favor_size")
write_xml_escaped :: proc(sb: ^strings.Builder, s: string, is_attr: bool) {
	b := transmute([]u8)s
	for i := 0; i < len(b); {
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
		case '\r': strings.write_string(sb, "&#13;")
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
	Case_List :: struct { head, tail, count, err_count: int }

	empty_target_idx := -1
	for t, idx in r.targets {
		if t == "<stdin>" || t == "<filter>" || t == "<schema>" {
			empty_target_idx = idx
			break
		}
	}

	lists, lerr := make([dynamic]Case_List, len(r.targets), max(len(r.targets), 4), alloc)
	if lerr != nil { return false }
	defer delete(lists)
	for &cl in lists { cl.head, cl.tail = -1, -1 }

	next, nerr := make([]int, len(r.findings), alloc)
	if nerr != nil { return false }
	defer delete(next, alloc)

	fail_cases := 0
	for f, fi in r.findings {
		if !finding_visible(f) { continue }
		ci: int
		if f.file != "" {
			if idx, ok := r.target_idx[f.file]; ok {
				ci = idx
			} else {
				if !ci_add_target_label(r, f.file) { return false }
				ci = len(r.targets) - 1
				if _, aerr := append(&lists, Case_List{head = -1, tail = -1}); aerr != nil { return false }
			}
		} else {
			if empty_target_idx < 0 {
				if !ci_add_target_label(r, "<stdin>") { return false }
				empty_target_idx = len(r.targets) - 1
				if _, aerr := append(&lists, Case_List{head = -1, tail = -1}); aerr != nil { return false }
			}
			ci = empty_target_idx
		}
		next[fi] = -1
		cl := &lists[ci]
		if cl.head < 0 {
			cl.head, cl.tail = fi, fi
		} else {
			next[cl.tail] = fi
			cl.tail = fi
		}
		cl.count += 1
		if f.level == .Error {
			if cl.err_count == 0 {
				fail_cases += 1
			}
			cl.err_count += 1
		}
	}

	suite := r.suite_name if r.suite_name != "" else "stury"
	sb := strings.builder_make(0, 512, alloc)
	defer strings.builder_destroy(&sb)

	strings.write_string(&sb, "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n")
	fmt.sbprintf(&sb, "<testsuites tests=\"%d\" failures=\"%d\" errors=\"0\">\n", len(r.targets), fail_cases)
	strings.write_string(&sb, "  <testsuite name=\"")
	write_xml_escaped(&sb, suite, true)
	fmt.sbprintf(&sb, "\" tests=\"%d\" failures=\"%d\" errors=\"0\">\n", len(r.targets), fail_cases)
	if !out_stream_write(osink, transmute([]u8)strings.to_string(sb)) { return false }

	write_finding_lines :: proc(sb: ^strings.Builder, r: ^CI_Report, cl: Case_List, next: []int) {
		for fi := cl.head; fi >= 0; fi = next[fi] {
			if fi != cl.head { strings.write_byte(sb, '\n') }
			f := r.findings[fi]
			if f.file != "" {
				write_xml_escaped(sb, f.file, false)
				if f.line > 0 {
					fmt.sbprintf(sb, ":%d", f.line)
					if f.col > 0 { fmt.sbprintf(sb, ":%d", f.col) }
				}
				strings.write_string(sb, ": ")
			}
			if f.level == .Warning {
				strings.write_string(sb, "warning: ")
			}
			if cl.count > 1 && f.code != "" {
				strings.write_byte(sb, '[')
				write_xml_escaped(sb, f.code, false)
				strings.write_string(sb, "] ")
			}
			write_xml_escaped(sb, f.message, false)
			if f.schema_path != "" {
				strings.write_string(sb, " (schema: ")
				write_xml_escaped(sb, f.schema_path, false)
				strings.write_byte(sb, ')')
			}
		}
	}

	for c, ci in r.targets {
		cl := lists[ci]
		strings.builder_reset(&sb)
		strings.write_string(&sb, "    <testcase classname=\"")
		write_xml_escaped(&sb, suite, true)
		strings.write_string(&sb, "\" name=\"")
		write_xml_escaped(&sb, c, true)
		if cl.head < 0 {
			strings.write_string(&sb, "\"/>\n")
			if !out_stream_write(osink, transmute([]u8)strings.to_string(sb)) { return false }
			continue
		}
		strings.write_string(&sb, "\">\n")
		if cl.err_count == 0 {
			strings.write_string(&sb, "      <system-out>")
			write_finding_lines(&sb, r, cl, next)
			strings.write_string(&sb, "</system-out>\n    </testcase>\n")
			if !out_stream_write(osink, transmute([]u8)strings.to_string(sb)) { return false }
			continue
		}
		// At most 1 `<failure>` per `<testcase>` (JUnit XSD `maxOccurs="1"`).
		first := r.findings[cl.head]
		for fi := cl.head; fi >= 0; fi = next[fi] {
			if r.findings[fi].level == .Error {
				first = r.findings[fi]
				break
			}
		}
		primary_code := first.code
		if cl.err_count > 1 {
			for fi := cl.head; fi >= 0; fi = next[fi] {
				ff := r.findings[fi]
				if ff.level == .Error && (ff.exit_code == EXIT_RUNTIME || ff.code == "compat.breaking" || ff.code == "compat.forward_breaking") {
					primary_code = ff.code
					break
				}
			}
		}
		strings.write_string(&sb, "      <failure type=\"")
		write_xml_escaped(&sb, primary_code, true)
		strings.write_string(&sb, "\" message=\"")
		if cl.err_count == 1 {
			write_xml_escaped(&sb, first.message, true)
		} else {
			fmt.sbprintf(&sb, "%d failures (first: ", cl.err_count)
			write_xml_escaped(&sb, first.message, true)
			strings.write_byte(&sb, ')')
		}
		strings.write_string(&sb, "\">")
		write_finding_lines(&sb, r, cl, next)
		strings.write_string(&sb, "</failure>\n    </testcase>\n")
		if !out_stream_write(osink, transmute([]u8)strings.to_string(sb)) { return false }
	}

	return out_stream_write(osink, transmute([]u8)string("  </testsuite>\n</testsuites>\n"))
}
