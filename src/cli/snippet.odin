package cli

import "core:unicode/utf8"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

@(private = "file")
SNIPPET_TAB_SPACES :: "    "
@(private = "file")
SNIPPET_TAB_WIDTH :: len(SNIPPET_TAB_SPACES)

// Formats a bounded two-line source snippet with a column-aligned `^` caret pointing at byte offset `at` in `src`:
//   <source line>
//   <spaces>^
// Expands tabs to 4 spaces, strips `\r\n`/`\n`, windows long lines around `at` with `...`, handles EOF
// (`at == u64(len(src))`), and returns `ok = false` for empty, binary, or non-UTF8 inputs (or if `buf` is too small).
@(cold, require_results)
error_snippet :: #force_no_inline proc "contextless" (buf: []u8, src: []u8, at: u64, max_cols := 120, end_at: u64 = 0) -> (snippet: string, ok: bool) {
	if len(src) == 0 || at == tape.NO_BYTE || len(buf) < 7 {
		return "", false
	}
	cap_cols := clamp(max_cols, 16, 4096) if max_cols > 0 else 120
	scan_limit := cap_cols * 4 + 32

	pos := int(min(at, u64(len(src))))
	if pos == len(src) && pos > 0 && src[pos - 1] == '\n' {
		pos -= 1
		if pos > 0 && src[pos - 1] == '\r' {
			pos -= 1
		}
	}

	scan_lo := pos
	for scan_lo > 0 && src[scan_lo - 1] != '\n' && pos - scan_lo < scan_limit {
		scan_lo -= 1
	}
	left_cut := scan_lo > 0 && src[scan_lo - 1] != '\n'
	if left_cut {
		for skipped := 0; skipped < 3 && scan_lo < pos && spell.is_continuation(src[scan_lo]); skipped += 1 {
			scan_lo += 1
		}
	}

	scan_hi := pos
	for scan_hi < len(src) && src[scan_hi] != '\n' && scan_hi - pos < scan_limit {
		scan_hi += 1
	}
	right_cut := scan_hi < len(src) && src[scan_hi] != '\n'
	if right_cut {
		scan_hi = trim_trailing_partial_utf8(src, scan_lo, scan_hi)
	}
	if !right_cut && scan_hi > scan_lo && scan_hi < len(src) && src[scan_hi] == '\n' && src[scan_hi - 1] == '\r' {
		scan_hi -= 1
	}
	if pos > scan_hi {
		pos = scan_hi
	}
	// Snap `pos` onto a UTF-8 codepoint boundary when it falls inside a multi-byte sequence.
	for pos > scan_lo && pos < scan_hi && spell.is_continuation(src[pos]) {
		pos -= 1
	}

	line := src[scan_lo:scan_hi]
	if !utf8.valid_string(string(line)) {
		return "", false
	}

	rel_pos := pos - scan_lo
	has_span := end_at != tape.NO_BYTE && end_at > at
	end_rel := rel_pos
	if has_span {
		end_pos := int(min(end_at, u64(scan_hi)))
		if end_pos < pos { end_pos = pos }
		for end_pos > pos && end_pos < scan_hi && spell.is_continuation(src[end_pos]) {
			end_pos += 1
		}
		end_rel = end_pos - scan_lo
	}
	ctrl_cnt, char_cnt, pre_cols, end_cols, total_cols := 0, 0, 0, 0, 0
	for i := 0; i < len(line); {
		b := line[i]
		if b == 0 {
			return "", false
		}
		step, w := 1, 1
		if b < 0x80 {
			if b == '\t' {
				w = SNIPPET_TAB_WIDTH
			} else if b < 0x20 || b == 0x7f {
				ctrl_cnt += 1
			}
		} else {
			step = spell.lead_width(b)
		}
		if i < rel_pos {
			pre_cols += w
		}
		if i < end_rel {
			end_cols += w
		}
		total_cols += w
		char_cnt += 1
		i += step
	}
	if ctrl_cnt >= 2 && ctrl_cnt * 4 >= char_cnt {
		return "", false
	}

	has_left := left_cut
	has_right := right_cut
	win_lo := 0
	win_hi := total_cols
	if !left_cut && !right_cut && total_cols <= cap_cols {
		// Entire line fits cleanly within `cap_cols`.
	} else if !left_cut && pre_cols <= cap_cols - 4 {
		has_left = false
		has_right = true
		win_lo = 0
		win_hi = min(total_cols, cap_cols - 3)
	} else if !right_cut && total_cols - pre_cols <= cap_cols - 4 {
		has_left = true
		has_right = false
		win_hi = total_cols
		win_lo = max(0, total_cols - (cap_cols - 3))
	} else {
		has_left = true
		has_right = true
		avail := max(cap_cols - 6, 4)
		win_lo = max(0, pre_cols - avail / 2)
		win_hi = min(total_cols, win_lo + avail)
		if win_hi - win_lo < avail && win_lo > 0 {
			win_lo = max(0, win_hi - avail)
		}
	}

	caret_col := (3 if has_left else 0) + clamp(pre_cols - win_lo, 0, win_hi - win_lo)
	tildes := 0
	if has_span && end_cols > pre_cols {
		caret_end_col := (3 if has_left else 0) + clamp(end_cols - win_lo, 0, win_hi - win_lo)
		if caret_end_col > caret_col + 1 {
			tildes = caret_end_col - caret_col - 1
		}
	}

	n := 0
	if !buf_put(buf, &n, "  ") || (has_left && !buf_put(buf, &n, "...")) {
		return "", false
	}

	col := 0
	for i := 0; i < len(line); {
		step := spell.lead_width(line[i])
		if line[i] == '\t' {
			lo_k := max(win_lo - col, 0)
			hi_k := min(win_hi - col, SNIPPET_TAB_WIDTH)
			spaces := SNIPPET_TAB_SPACES
			if hi_k > lo_k && !buf_put(buf, &n, spaces[:hi_k - lo_k]) {
				return "", false
			}
			col += SNIPPET_TAB_WIDTH
		} else {
			if col >= win_lo && col < win_hi {
				b := line[i]
				s := "?" if step == 1 && (b < 0x20 || b == 0x7f) else string(line[i:i + step])
				if !buf_put(buf, &n, s) {
					return "", false
				}
			}
			col += 1
		}
		i += step
	}

	if has_right && !buf_put(buf, &n, "...") {
		return "", false
	}
	if caret_col + tildes + 5 > len(buf) - n {
		return "", false
	}
	buf[n], buf[n + 1], buf[n + 2] = '\n', ' ', ' '
	n += 3
	for k in 0 ..< caret_col {
		buf[n + k] = ' '
	}
	n += caret_col
	buf[n] = '^'
	n += 1
	for k in 0 ..< tildes {
		buf[n + k] = '~'
	}
	n += tildes
	buf[n] = '\n'
	n += 1
	return string(buf[:n]), true
}

@(private = "file", cold)
buf_put :: proc "contextless" (buf: []u8, n: ^int, s: string) -> bool {
	if len(s) > len(buf) - n^ {
		return false
	}
	copy(buf[n^:], s)
	n^ += len(s)
	return true
}

@(private, cold)
trim_trailing_partial_utf8 :: proc "contextless" (src: []u8, lo, hi: int) -> int {
	// Walk back at most 3 bytes from `hi` to find any multi-byte leader cut short by the scan cap.
	k := hi
	back := 0
	for k > lo && back < 3 {
		k -= 1
		back += 1
		b := src[k]
		if !spell.is_continuation(b) {
			// A lead byte no character starts with is left in, so the snippet is refused.
			need := spell.lead_width(b) if b >= 0xC2 && b <= 0xF4 else 0
			if need > 0 && k + need > hi {
				return k
			}
			break
		}
	}
	return hi
}
