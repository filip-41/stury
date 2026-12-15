package cli

import "base:runtime"
import "core:bytes"
import cdiff "core:diff"
import "core:fmt"
import "core:io"

// Unified diff emitter (`stury fmt --diff`).

@(private = "file")
UNIFIED_CONTEXT :: 3

@(private = "file")
Diff_Line :: struct {
	text:   string,
	has_nl: bool,
}

@(private = "file", optimization_mode = "favor_size")
split_diff_lines :: proc(data: []u8, alloc: runtime.Allocator) -> ([dynamic]Diff_Line, runtime.Allocator_Error) {
	lines, err := make([dynamic]Diff_Line, 0, 16, alloc)
	if err != nil { return nil, err }
	pos := 0
	for pos < len(data) {
		nl := bytes.index_byte(data[pos:], '\n')
		if nl >= 0 {
			if _, aerr := append(&lines, Diff_Line{text = string(data[pos:pos + nl]), has_nl = true}); aerr != nil {
				delete(lines)
				return nil, aerr
			}
			pos += nl + 1
		} else {
			if _, aerr := append(&lines, Diff_Line{text = string(data[pos:]), has_nl = false}); aerr != nil {
				delete(lines)
				return nil, aerr
			}
			break
		}
	}
	return lines, nil
}

@(private = "file", optimization_mode = "favor_size")
diff_line_equal :: proc "contextless" (a, b: Diff_Line) -> bool {
	return a.has_nl == b.has_nl && a.text == b.text
}

@(private = "file", optimization_mode = "favor_size")
write_hunk_header :: proc(osink: ^Out_Stream, old_start, old_cnt, new_start, new_cnt: int) -> bool {
	buf: [96]u8
	s: string
	if old_cnt == 1 && new_cnt == 1 {
		s = fmt.bprintf(buf[:], "@@ -%d +%d @@\n", old_start, new_start)
	} else if old_cnt == 1 {
		s = fmt.bprintf(buf[:], "@@ -%d +%d,%d @@\n", old_start, new_start, new_cnt)
	} else if new_cnt == 1 {
		s = fmt.bprintf(buf[:], "@@ -%d,%d +%d @@\n", old_start, old_cnt, new_start)
	} else {
		s = fmt.bprintf(buf[:], "@@ -%d,%d +%d,%d @@\n", old_start, old_cnt, new_start, new_cnt)
	}
	return out_stream_write(osink, transmute([]u8)s)
}

@(private = "file", optimization_mode = "favor_size")
write_diff_line :: proc(osink: ^Out_Stream, tag: u8, ln: Diff_Line) -> bool {
	t := [1]u8{tag}
	nl := [1]u8{'\n'}
	if !out_stream_write(osink, t[:]) { return false }
	if len(ln.text) > 0 && !out_stream_write(osink, transmute([]u8)ln.text) { return false }
	if !out_stream_write(osink, nl[:]) { return false }
	if !ln.has_nl {
		if !out_stream_write(osink, transmute([]u8)string("\\ No newline at end of file\n")) { return false }
	}
	return true
}

@(private = "file")
Color_Diff_Stream :: struct {
	osink: ^Out_Stream,
	line:  [dynamic]u8,
}

@(private = "file", optimization_mode = "favor_size")
color_diff_emit_line :: proc(s: ^Color_Diff_Stream, line: []u8, has_nl: bool) -> bool {
	code := ""
	if len(line) >= 4 && (string(line[:4]) == "--- " || string(line[:4]) == "+++ ") {
		code = "\x1b[1m"
	} else if len(line) >= 3 && string(line[:3]) == "@@ " {
		code = "\x1b[36m"
	} else if len(line) >= 1 && line[0] == '-' {
		code = "\x1b[31m"
	} else if len(line) >= 1 && line[0] == '+' {
		code = "\x1b[32m"
	} else if len(line) >= 2 && line[0] == '\\' && line[1] == ' ' {
		code = "\x1b[2m"
	}
	if len(code) > 0 && !out_stream_write(s.osink, transmute([]u8)code) { return false }
	if len(line) > 0 && !out_stream_write(s.osink, line) { return false }
	if len(code) > 0 && !out_stream_write(s.osink, transmute([]u8)string(ANSI_RESET)) { return false }
	if has_nl {
		nl := [1]u8{'\n'}
		if !out_stream_write(s.osink, nl[:]) { return false }
	}
	return true
}

@(private = "file", optimization_mode = "favor_size")
color_diff_stream_proc :: proc(stream_data: rawptr, mode: io.Stream_Mode, p: []byte, offset: i64, whence: io.Seek_From) -> (n: i64, err: io.Error) {
	_ = offset
	_ = whence
	if mode != .Write {
		return 0, .Empty
	}
	s := (^Color_Diff_Stream)(stream_data)
	rem := p
	for len(rem) > 0 {
		nl := bytes.index_byte(rem, '\n')
		if nl < 0 {
			if _, aerr := append(&s.line, ..rem); aerr != nil { return 0, .Short_Write }
			break
		}
		if len(s.line) == 0 {
			if !color_diff_emit_line(s, rem[:nl], true) {
				return 0, s.osink.io_err if s.osink.io_err != .None else .Short_Write
			}
		} else {
			if nl > 0 {
				if _, aerr := append(&s.line, ..rem[:nl]); aerr != nil { return 0, .Short_Write }
			}
			if !color_diff_emit_line(s, s.line[:], true) {
				return 0, s.osink.io_err if s.osink.io_err != .None else .Short_Write
			}
			clear(&s.line)
		}
		rem = rem[nl + 1:]
	}
	return i64(len(p)), .None
}

// Writes a standard POSIX unified diff (`--- <display>\n+++ <display>\n@@ ... @@`) between `orig` and `data`.
// Honors `budget_bytes` (when > 0) by capping Myers trace memory and streaming directly to `osink` with zero extra line buffering.
@(optimization_mode = "favor_size")
write_unified_diff :: proc(
	osink: ^Out_Stream,
	display: string,
	orig, data: []u8,
	is_binary: bool,
	alloc: runtime.Allocator,
	budget_bytes: u64 = 0,
	color := false,
) -> bool {
	if bytes.equal(orig, data) {
		return true
	}
	if is_binary {
		return out_stream_write(osink, transmute([]u8)string("Binary files ")) &&
			out_stream_write(osink, transmute([]u8)display) &&
			out_stream_write(osink, transmute([]u8)string(" and ")) &&
			out_stream_write(osink, transmute([]u8)display) &&
			out_stream_write(osink, transmute([]u8)string(" differ\n"))
	}

	// Fast path: `core:diff` matches POSIX unified output and fits normal budgets; tight budgets or OOM
	// fall through to the streaming single-hunk fallback below.
	nt_a := cdiff.token_count(string(orig), .Line)
	nt_b := cdiff.token_count(string(data), .Line)
	est_bytes := u64(cdiff.changes_size(nt_a, nt_b)) * 8 + u64(cdiff.scratch_size_text(nt_a, nt_b))
	if budget_bytes == 0 || est_bytes <= budget_bytes {
		d, derr := cdiff.diff_text(string(orig), string(data), alloc, alloc)
		if derr == nil {
			defer cdiff.text_diff_destroy(d, alloc)
			if color {
				cs := Color_Diff_Stream{osink = osink, line = make([dynamic]u8, 0, 128, alloc)}
				defer delete(cs.line)
				cw := io.Writer{procedure = color_diff_stream_proc, data = &cs}
				werr := cdiff.write_unified(cw, d, display, display, context_len = UNIFIED_CONTEXT)
				if werr == nil && len(cs.line) > 0 {
					if !color_diff_emit_line(&cs, cs.line[:], false) { return false }
				}
				return werr == nil && !osink.failed
			}
			w := out_stream_writer(osink)
			werr := cdiff.write_unified(w, d, display, display, context_len = UNIFIED_CONTEXT)
			return werr == nil && !osink.failed
		}
	}

	// Streaming single-hunk fallback when `core:diff` exceeds `budget_bytes` or OOMs.
	a, aerr := split_diff_lines(orig, alloc)
	if aerr != nil { return false }
	defer delete(a)
	b, berr := split_diff_lines(data, alloc)
	if berr != nil { return false }
	defer delete(b)

	prefix := 0
	for prefix < len(a) && prefix < len(b) && diff_line_equal(a[prefix], b[prefix]) {
		prefix += 1
	}
	suffix := 0
	for prefix + suffix < len(a) && prefix + suffix < len(b) && diff_line_equal(a[len(a) - 1 - suffix], b[len(b) - 1 - suffix]) {
		suffix += 1
	}

	a_mid := a[prefix:len(a) - suffix]
	b_mid := b[prefix:len(b) - suffix]
	if len(a_mid) == 0 && len(b_mid) == 0 {
		return true
	}

	target_osink := osink
	color_s: Color_Diff_Stream
	color_osink: Out_Stream
	if color {
		color_s = Color_Diff_Stream{osink = osink, line = make([dynamic]u8, 0, 128, alloc)}
		out_stream_init(&color_osink, io.Writer{procedure = color_diff_stream_proc, data = &color_s}, false, false)
		target_osink = &color_osink
	}
	defer if color {
		if len(color_s.line) > 0 { _ = color_diff_emit_line(&color_s, color_s.line[:], false) }
		delete(color_s.line)
	}

	if !out_stream_write(target_osink, transmute([]u8)string("--- ")) ||
		!out_stream_write(target_osink, transmute([]u8)display) ||
		!out_stream_write(target_osink, transmute([]u8)string("\n+++ ")) ||
		!out_stream_write(target_osink, transmute([]u8)display) ||
		!out_stream_write(target_osink, transmute([]u8)string("\n")) {
		return false
	}

	pre_ctx := min(prefix, UNIFIED_CONTEXT)
	suf_ctx := min(suffix, UNIFIED_CONTEXT)
	old_cnt := pre_ctx + len(a_mid) + suf_ctx
	new_cnt := pre_ctx + len(b_mid) + suf_ctx
	old_start := (prefix - pre_ctx) + 1 if old_cnt > 0 else (prefix - pre_ctx)
	new_start := (prefix - pre_ctx) + 1 if new_cnt > 0 else (prefix - pre_ctx)

	if !write_hunk_header(target_osink, old_start, old_cnt, new_start, new_cnt) { return false }
	for k in (prefix - pre_ctx) ..< prefix {
		if !write_diff_line(target_osink, ' ', a[k]) { return false }
	}
	for ln in a_mid {
		if !write_diff_line(target_osink, '-', ln) { return false }
	}
	for ln in b_mid {
		if !write_diff_line(target_osink, '+', ln) { return false }
	}
	suf_start := len(a) - suffix
	for k in 0 ..< suf_ctx {
		if !write_diff_line(target_osink, ' ', a[suf_start + k]) { return false }
	}
	if color {
		if !out_stream_flush(&color_osink) { return false }
	}
	return !osink.failed
}
