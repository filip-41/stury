#+build darwin, linux, freebsd, openbsd, netbsd
package cli

import "core:fmt"
import "core:io"
import "core:os"
import "core:sys/posix"

// Lightweight raw-mode line editor for interactive POSIX TTY REPL sessions.
// Falls back cleanly to cooked line reading if termios cannot be configured.

@(private = "file", optimization_mode = "favor_size")
repl_tty_redraw :: proc(out_w: io.Writer, prompt: string, buf: []u8, cursor: int) {
	if out_w.procedure == nil { return }
	_, _ = io.write_string(out_w, "\r")
	_, _ = io.write_string(out_w, prompt)
	if len(buf) > 0 { _, _ = io.write(out_w, buf) }
	_, _ = io.write_string(out_w, "\x1b[K")
	tail_chars := 0
	for b in buf[cursor:] {
		if (b & 0xC0) != 0x80 {
			tail_chars += 1
		}
	}
	if tail_chars > 0 {
		move_buf: [32]u8
		_, _ = io.write_string(out_w, fmt.bprintf(move_buf[:], "\x1b[%dD", tail_chars))
	}
	repl_flush_writer(out_w)
}

@(private = "file", optimization_mode = "favor_size")
repl_tty_read_byte :: proc(f: ^os.File) -> (u8, bool) {
	b: [1]u8
	for {
		n, err := os.read(f, b[:])
		if n == 1 { return b[0], true }
		if err != nil && os_is_eintr(err) { continue }
		return 0, false
	}
}

@(private, optimization_mode = "favor_size")
repl_read_line_tty :: proc(
	f: ^os.File,
	out_w: io.Writer,
	prompt: string,
	history: []string,
	line_buf: ^[dynamic]u8,
) -> (line: string, st: Repl_Read_Status, used_tty: bool) {
	if f == nil || !os.is_tty(f) {
		return "", .Ok, false
	}
	fd := posix.FD(os.fd(f))
	orig: posix.termios
	if posix.tcgetattr(fd, &orig) != .OK {
		return "", .Ok, false
	}
	raw := orig
	raw.c_lflag -= {.ICANON, .ECHO, .ISIG, .IEXTEN}
	raw.c_cc[.VMIN] = 1
	raw.c_cc[.VTIME] = 0
	if posix.tcsetattr(fd, .TCSANOW, &raw) != .OK {
		return "", .Ok, false
	}
	defer _ = posix.tcsetattr(fd, .TCSANOW, &orig)

	tty_newline :: proc(out_w: io.Writer) {
		if out_w.procedure != nil { _, _ = io.write_string(out_w, "\n"); repl_flush_writer(out_w) }
	}
	utf8_next :: proc "contextless" (buf: []u8, pos: int) -> int {
		p := pos + 1
		for p < len(buf) && (buf[p] & 0xC0) == 0x80 { p += 1 }
		return p
	}
	utf8_prev :: proc "contextless" (buf: []u8, pos: int) -> int {
		p := pos - 1
		for p > 0 && (buf[p] & 0xC0) == 0x80 { p -= 1 }
		return p
	}
	del_forward :: proc(buf: ^[dynamic]u8, cursor: int) -> bool {
		if cursor >= len(buf^) { return false }
		remove_range(buf, cursor, utf8_next(buf^[:], cursor))
		return true
	}

	clear(line_buf)
	cursor := 0
	hist_idx := len(history)
	repl_tty_redraw(out_w, prompt, line_buf^[:], cursor)

	for {
		c, ok := repl_tty_read_byte(f)
		if !ok {
			if len(line_buf^) == 0 { return "", .Eof, true }
			tty_newline(out_w)
			return string(line_buf^[:]), .Ok, true
		}
		dirty := false
		switch c {
		case '\r', '\n':
			tty_newline(out_w)
			return string(line_buf^[:]), .Ok, true
		case 0x03: // Ctrl-C: clear line
			clear(line_buf)
			cursor, hist_idx, dirty = 0, len(history), true
			if out_w.procedure != nil { _, _ = io.write_string(out_w, "^C\n") }
		case 0x04: // Ctrl-D: EOF on empty line, otherwise forward-delete
			if len(line_buf^) == 0 {
				tty_newline(out_w)
				return "", .Eof, true
			}
			dirty = del_forward(line_buf, cursor)
		case 0x01: // Ctrl-A: Home
			cursor, dirty = 0, true
		case 0x05: // Ctrl-E: End
			cursor, dirty = len(line_buf^), true
		case 0x0b: // Ctrl-K: kill to end of line
			resize(line_buf, cursor)
			dirty = true
		case 0x15: // Ctrl-U: kill whole line
			clear(line_buf)
			cursor, dirty = 0, true
		case 0x08, 0x7f: // Backspace
			if cursor > 0 {
				del_lo := utf8_prev(line_buf^[:], cursor)
				remove_range(line_buf, del_lo, cursor)
				cursor, dirty = del_lo, true
			}
		case 0x1b: // Escape sequence (CSI arrows / Home / End / Delete)
			b1, ok1 := repl_tty_read_byte(f)
			if !ok1 || b1 != '[' { continue }
			// Drain CSI parameter/intermediate bytes (`0x20..0x3F`) until the final byte (`0x40..0x7E`).
			params: [16]u8
			plen := 0
			final_b := u8(0)
			for {
				bx, okx := repl_tty_read_byte(f)
				if !okx { break }
				if bx >= 0x40 && bx <= 0x7E { final_b = bx; break }
				if bx < 0x20 || bx > 0x3F { break }
				if plen < len(params) { params[plen] = bx; plen += 1 }
			}
			if final_b == 0 { continue }
			pstr := string(params[:plen])
			switch final_b {
			case 'A', 'B': // Up (older) / Down (newer) history (unmodified)
				if plen == 0 && ((final_b == 'A' && hist_idx > 0) || (final_b == 'B' && hist_idx < len(history))) {
					hist_idx += -1 if final_b == 'A' else 1
					clear(line_buf)
					if hist_idx < len(history) {
						if _, aerr := append(line_buf, ..transmute([]u8)history[hist_idx]); aerr != nil {
							clear(line_buf)
							return "", .Out_Of_Memory, true
						}
					}
					cursor, dirty = len(line_buf^), true
				}
			case 'C': // Right (unmodified)
				if plen == 0 && cursor < len(line_buf^) {
					cursor, dirty = utf8_next(line_buf^[:], cursor), true
				}
			case 'D': // Left (unmodified)
				if plen == 0 && cursor > 0 {
					cursor, dirty = utf8_prev(line_buf^[:], cursor), true
				}
			case 'H': // Home
				if plen == 0 { cursor, dirty = 0, true }
			case 'F': // End
				if plen == 0 { cursor, dirty = len(line_buf^), true }
			case '~': // VT sequence (`1~`/`7~` Home, `4~`/`8~` End, `3~` Delete)
				switch pstr {
				case "1", "7": cursor, dirty = 0, true
				case "4", "8": cursor, dirty = len(line_buf^), true
				case "3":      dirty = del_forward(line_buf, cursor)
				}
			}
		case:
			if c >= 0x20 || c == '\t' {
				if len(line_buf^) + 1 > REPL_MAX_LINE_BYTES {
					clear(line_buf)
					tty_newline(out_w)
					return "", .Too_Long, true
				}
				if _, aerr := inject_at(line_buf, cursor, c); aerr != nil {
					clear(line_buf)
					return "", .Out_Of_Memory, true
				}
				cursor += 1
				dirty = true
			}
		}
		if dirty { repl_tty_redraw(out_w, prompt, line_buf^[:], cursor) }
	}
}
