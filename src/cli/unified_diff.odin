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
diff_count_lines :: proc "contextless" (data: []u8) -> int {
	if len(data) == 0 { return 0 }
	cnt := 0
	for b in data { if b == '\n' { cnt += 1 } }
	return cnt if data[len(data) - 1] == '\n' else cnt + 1
}

@(private = "file", optimization_mode = "favor_size")
diff_next_line :: proc "contextless" (data: []u8, pos: ^int) -> (ln: Diff_Line, ok: bool) {
	p := pos^
	if p >= len(data) { return {}, false }
	nl := bytes.index_byte(data[p:], '\n')
	if nl >= 0 {
		pos^ = p + nl + 1
		return {text = string(data[p:p + nl]), has_nl = true}, true
	}
	pos^ = len(data)
	return {text = string(data[p:]), has_nl = false}, true
}

@(private = "file", optimization_mode = "favor_size")
write_hunk_header :: proc(w: io.Writer, old_start, old_cnt, new_start, new_cnt: int) -> bool {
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
	return write_all_to(w, transmute([]u8)s)
}

@(private = "file", optimization_mode = "favor_size")
write_diff_line :: proc(w: io.Writer, tag: u8, ln: Diff_Line) -> bool {
	t := [1]u8{tag}
	nl := [1]u8{'\n'}
	if !write_all_to(w, t[:]) { return false }
	if len(ln.text) > 0 && !write_all_to(w, transmute([]u8)ln.text) { return false }
	if !write_all_to(w, nl[:]) { return false }
	if !ln.has_nl && !write_all_to(w, transmute([]u8)string("\\ No newline at end of file\n")) { return false }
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

@(private = "file", optimization_mode = "favor_size")
color_diff_finish :: proc(cs: ^Color_Diff_Stream, ok: bool) -> bool {
	if !ok { return false }
	if len(cs.line) > 0 && !color_diff_emit_line(cs, cs.line[:], false) { return false }
	return !cs.osink.failed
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

	cs: Color_Diff_Stream
	if color {
		cs = {osink = osink, line = make([dynamic]u8, 0, 128, alloc)}
	}
	defer delete(cs.line)
	w := io.Writer{procedure = color_diff_stream_proc, data = &cs} if color else out_stream_writer(osink)

	// Fast path: `core:diff` matches POSIX unified output and fits normal budgets; tight budgets or OOM
	// fall through to the streaming single-hunk fallback below.
	fits_budget := true
	if budget_bytes > 0 {
		nt_a := cdiff.token_count(string(orig), .Line)
		nt_b := cdiff.token_count(string(data), .Line)
		est_bytes := u64(cdiff.changes_size(nt_a, nt_b)) * 8 + u64(cdiff.scratch_size_text(nt_a, nt_b))
		fits_budget = est_bytes <= budget_bytes
	}
	if fits_budget {
		d, derr := cdiff.diff_text(string(orig), string(data), alloc, alloc)
		if derr == nil {
			defer cdiff.text_diff_destroy(d, alloc)
			werr := cdiff.write_unified(w, d, display, display, context_len = UNIFIED_CONTEXT)
			return color_diff_finish(&cs, werr == nil) if color else (werr == nil && !osink.failed)
		}
	}

	// Streaming O(1)-memory single-hunk fallback when `core:diff` exceeds `budget_bytes` or OOMs.
	prefix_bytes, prefix_lines := 0, 0
	common := min(len(orig), len(data))
	for i := 0; i < common && orig[i] == data[i]; i += 1 {
		if orig[i] == '\n' {
			prefix_bytes = i + 1
			prefix_lines += 1
		}
	}
	suf_max := min(len(orig) - prefix_bytes, len(data) - prefix_bytes)
	suf_bytes := 0
	for k := 0; k < suf_max && orig[len(orig) - 1 - k] == data[len(data) - 1 - k]; k += 1 {
		ai, bi := len(orig) - 1 - k, len(data) - 1 - k
		if (ai == prefix_bytes || orig[ai - 1] == '\n') && (bi == prefix_bytes || data[bi - 1] == '\n') {
			suf_bytes = k + 1
		}
	}
	a_mid := orig[prefix_bytes : len(orig) - suf_bytes]
	b_mid := data[prefix_bytes : len(data) - suf_bytes]
	suf_slice := orig[len(orig) - suf_bytes:]

	if !write_all_to(w, transmute([]u8)string("--- ")) ||
		!write_all_to(w, transmute([]u8)display) ||
		!write_all_to(w, transmute([]u8)string("\n+++ ")) ||
		!write_all_to(w, transmute([]u8)display) ||
		!write_all_to(w, transmute([]u8)string("\n")) {
		return false
	}

	pre_ctx := min(prefix_lines, UNIFIED_CONTEXT)
	pre_off := prefix_bytes
	if pre_ctx > 0 {
		seen_nl := 0
		for pre_off > 0 {
			pre_off -= 1
			if orig[pre_off] == '\n' {
				seen_nl += 1
				if seen_nl > pre_ctx {
					pre_off += 1
					break
				}
			}
		}
	}
	a_mid_cnt := diff_count_lines(a_mid)
	b_mid_cnt := diff_count_lines(b_mid)
	suf_ctx := min(diff_count_lines(suf_slice), UNIFIED_CONTEXT)
	old_cnt := pre_ctx + a_mid_cnt + suf_ctx
	new_cnt := pre_ctx + b_mid_cnt + suf_ctx
	old_start := (prefix_lines - pre_ctx) + 1 if old_cnt > 0 else (prefix_lines - pre_ctx)
	new_start := (prefix_lines - pre_ctx) + 1 if new_cnt > 0 else (prefix_lines - pre_ctx)

	if !write_hunk_header(w, old_start, old_cnt, new_start, new_cnt) { return false }
	for p := pre_off; p < prefix_bytes; {
		ln, ok := diff_next_line(orig[:prefix_bytes], &p)
		if !ok || !write_diff_line(w, ' ', ln) { return false }
	}
	for p := 0; p < len(a_mid); {
		ln, ok := diff_next_line(a_mid, &p)
		if !ok || !write_diff_line(w, '-', ln) { return false }
	}
	for p := 0; p < len(b_mid); {
		ln, ok := diff_next_line(b_mid, &p)
		if !ok || !write_diff_line(w, '+', ln) { return false }
	}
	for p, emitted := 0, 0; emitted < suf_ctx && p < len(suf_slice); emitted += 1 {
		ln, ok := diff_next_line(suf_slice, &p)
		if !ok || !write_diff_line(w, ' ', ln) { return false }
	}
	return color_diff_finish(&cs, true) if color else !osink.failed
}
