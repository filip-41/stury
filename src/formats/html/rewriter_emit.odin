package html

import "base:runtime"
import "core:strings"
import "stury:lib/core/tape"
import "stury:lib/ops/css"

// Chunked boundary scanning, WHATWG §13.2.5 tokenizer integration, verbatim pass-through fast path,
// and element/text/end-tag mutation emission for `html.Rewriter`.

@(private = "file")
rw_emit_raw :: proc(r: ^Rewriter, data: []u8) -> bool {
	if len(data) == 0 || r.err.kind != .None {
		return r.err.kind == .None
	}
	if !r.sink(r.sink_ctx, data) {
		r.err = {kind = .Stopped, at = tape.NO_BYTE, message = "rewriter output sink stopped"}
		return false
	}
	return true
}

@(private = "file")
rw_put :: #force_inline proc(r: ^Rewriter, buf: ^[dynamic]u8, data: []u8) -> bool {
	if buf != nil {
		_, err := append(buf, ..data)
		return err == nil
	}
	return rw_emit_raw(r, data)
}

@(private = "file")
rw_put_escaped :: proc(r: ^Rewriter, buf: ^[dynamic]u8, s: string, attr: bool) -> bool {
	run := 0
	for i := 0; i < len(s); i += 1 {
		rep := ""
		switch s[i] {
		case '&': rep = "&amp;"
		case '<': if !attr { rep = "&lt;" }
		case '>': if !attr { rep = "&gt;" }
		case '"': if attr { rep = "&quot;" }
		}
		if len(rep) > 0 {
			if i > run && !rw_put(r, buf, transmute([]u8)s[run:i]) { return false }
			if !rw_put(r, buf, transmute([]u8)rep) { return false }
			run = i + 1
		}
	}
	return run >= len(s) || rw_put(r, buf, transmute([]u8)s[run:])
}

@(private = "file")
rw_emit_insert :: proc(r: ^Rewriter, ins: Rw_Insert) -> bool {
	if len(ins.text) == 0 {
		return true
	}
	if ins.is_html {
		return rw_emit_raw(r, transmute([]u8)ins.text)
	}
	return rw_put_escaped(r, nil, ins.text, false)
}

@(private = "file")
rw_emit_inserts :: proc(r: ^Rewriter, list: []Rw_Insert) -> bool {
	for ins in list {
		if !rw_emit_insert(r, ins) { return false }
	}
	return true
}

@(private = "file")
Rw_Close_State :: enum u8 {
	No_Match,
	Incomplete,
	Matched,
}

@(private = "file")
rw_is_tag_delim :: #force_inline proc "contextless" (c: u8) -> bool {
	return c == '>' || c == '/' || c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\f'
}

@(private = "file")
rw_is_ascii_alpha :: #force_inline proc "contextless" (c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
}

// Checks whether `buf[lt:]` starts with `</tag` followed by a tag delimiter and closing `>`
// (honoring HTML5 quoted attribute states via `rw_scan_tag_end`).
@(private = "file")
rw_match_close_tag :: proc "contextless" (buf: []u8, lt: int, tag: string) -> (after_gt: int, st: Rw_Close_State) {
	after_name := lt + 2 + len(tag)
	if after_name >= len(buf) { return 0, .Incomplete }
	if !rw_ascii_eq_ci(string(buf[lt + 2 : after_name]), tag) || !rw_is_tag_delim(buf[after_name]) {
		return 0, .No_Match
	}
	_, gt := rw_scan_tag_end(buf, lt + 2)
	if gt < 0 { return 0, .Incomplete }
	return gt, .Matched
}

@(private = "file")
rw_match_script_tag :: proc "contextless" (buf: []u8, start: int) -> (next: int, matched, incomplete: bool) {
	j := start
	for j < len(buf) && rw_is_ascii_alpha(buf[j]) { j += 1 }
	if j >= len(buf) { return j, false, true }
	if rw_is_tag_delim(buf[j]) { return j + 1, rw_ascii_eq_ci(string(buf[start:j]), "script"), false }
	return j, false, false
}

// Finds the largest byte offset `safe_hi <= len(buf)` that ends cleanly on a complete HTML token boundary
// (never splitting a tag, quoted attribute, comment, CDATA, DOCTYPE, entity reference, UTF-8 rune, or rawtext/script close tag).
@(private = "file")
rw_safe_boundary :: proc "contextless" (buf: []u8, content: Content, raw_tag: string) -> int {
	n := len(buf)
	if n == 0 {
		return 0
	}
	if content == .Plaintext {
		// In plaintext mode everything is text; hold back only a trailing truncated UTF-8 sequence.
		return rw_trim_tail_utf8(buf, 0, n)
	}

	// Scan forward from the active tokenizer mode so transitions out of rawtext/RCDATA/script,
	// comments (`<!-- ... -->`, `<!-->`, `<!--->`, `--!>`), and quoted/unquoted attributes
	// are never mis-split across chunk boundaries.
	p := 0
	safe := 0
	in_raw := content
	cur_raw_tag := raw_tag
	for p < n {
		if in_raw == .Plaintext {
			return rw_trim_tail_utf8(buf, p, n)
		}
		if in_raw == .Script_Data {
			lt := -1
			for i := p; i < n; i += 1 {
				if buf[i] == '<' { lt = i; break }
			}
			if lt < 0 { return rw_trim_tail_utf8(buf, p, n) }
			if lt + 1 >= n { return lt }
			if buf[lt + 1] == '/' {
				after_gt, st := rw_match_close_tag(buf, lt, cur_raw_tag)
				if st == .Incomplete { return lt }
				if st == .Matched { p, safe, in_raw, cur_raw_tag = after_gt, after_gt, .Data, ""; continue }
				p = lt + 2
				continue
			}
			if buf[lt + 1] == '!' {
				if lt + 4 > n {
					if lt + 2 == n || (buf[lt + 2] == '-' && (lt + 3 == n || buf[lt + 3] == '-')) { return lt }
					p = lt + 2
					continue
				}
				if buf[lt + 2] == '-' && buf[lt + 3] == '-' {
					// WHATWG §13.2.5.17–13.2.5.31 script-data-escaped / double-escaped:
					// hold from `lt` (`<!--`) until `-->` returns to normal script data or an unescaped `</script>` closes it.
					q := lt + 4
					for q < n && buf[q] == '-' { q += 1 }
					if q >= n { return lt }
					if buf[q] == '>' { p, safe = q + 1, q + 1; continue }
					dbl, exited := false, false
					for j := q; j < n; {
						if buf[j] == '-' {
							j += 1
							if j >= n { return lt }
							if buf[j] == '-' {
								for j < n && buf[j] == '-' { j += 1 }
								if j >= n { return lt }
								if buf[j] == '>' { p, safe, exited = j + 1, j + 1, true; break }
							}
							continue
						}
						if buf[j] == '<' {
							j += 1
							if j >= n { return lt }
							if !dbl {
								if buf[j] == '/' {
									after_gt, st := rw_match_close_tag(buf, j - 1, cur_raw_tag)
									if st == .Incomplete { return lt }
									if st == .Matched { p, safe, in_raw, cur_raw_tag, exited = after_gt, after_gt, .Data, "", true; break }
									j += 1
								} else if rw_is_ascii_alpha(buf[j]) {
									next_j, is_scr, inc := rw_match_script_tag(buf, j)
									if inc { return lt }
									if is_scr { dbl = true }
									j = next_j
								}
							} else if buf[j] == '/' {
								j += 1
								if j >= n { return lt }
								next_j, is_scr, inc := rw_match_script_tag(buf, j)
								if inc { return lt }
								if is_scr { dbl = false }
								j = next_j
							}
							continue
						}
						j += 1
					}
					if !exited { return lt }
					continue
				}
			}
			p = lt + 1
			continue
		}
		if in_raw != .Data {
			// Scan for matching `</cur_raw_tag...>`
			lt := -1
			for i := p; i < n; i += 1 {
				if buf[i] == '<' && i + 1 < n && buf[i + 1] == '/' { lt = i; break }
			}
			if lt < 0 {
				cut := n
				if cut > p && buf[cut - 1] == '<' { cut -= 1 }
				if in_raw == .Rcdata { cut = rw_trim_tail_ref(buf, p, cut) }
				return rw_trim_tail_utf8(buf, p, cut)
			}
			after_gt, st := rw_match_close_tag(buf, lt, cur_raw_tag)
			if st == .Incomplete { return lt }
			if st == .Matched { p, safe, in_raw, cur_raw_tag = after_gt, after_gt, .Data, ""; continue }
			p = lt + 2
			continue
		}

		// `.Data` mode text scan until `<`.
		lt := -1
		for i := p; i < n; i += 1 {
			if buf[i] == '<' {
				lt = i
				break
			}
		}
		if lt < 0 {
			cut := rw_trim_tail_ref(buf, p, n)
			return rw_trim_tail_utf8(buf, p, cut)
		}
		if lt > p {
			safe = lt
		}
		if lt + 1 >= n {
			return safe
		}
		next_c := buf[lt + 1]
		if next_c == '!' {
			if lt + 4 <= n && string(buf[lt : lt + 4]) == "<!--" {
				// HTML5 comments: handle abruptly closed `<!-->` / `<!--->` and `--!>` as well as `-->`.
				end_c := -1
				if lt + 4 < n && buf[lt + 4] == '>' {
					end_c = lt + 5
				} else if lt + 5 < n && buf[lt + 4] == '-' && buf[lt + 5] == '>' {
					end_c = lt + 6
				} else if lt + 4 == n || (lt + 5 == n && buf[lt + 4] == '-') {
					return safe
				} else {
					for j := lt + 4; j < n; j += 1 {
						if buf[j] == '-' && j + 1 < n && buf[j + 1] == '-' {
							if j + 2 < n && buf[j + 2] == '>' {
								end_c = j + 3
								break
							}
							if j + 3 < n && buf[j + 2] == '!' && buf[j + 3] == '>' {
								end_c = j + 4
								break
							}
						}
					}
				}
				if end_c < 0 { return safe }
				p = end_c
				safe = p
				continue
			}
			if lt + 4 > n && (lt + 2 == n || buf[lt + 2] == '-') {
				return safe
			}
			// DOCTYPE / bogus comment: scan to `>`.
			gt := -1
			for j := lt + 2; j < n; j += 1 {
				if buf[j] == '>' { gt = j + 1; break }
			}
			if gt < 0 { return safe }
			p = gt
			safe = p
			continue
		}
		if next_c == '?' {
			gt := -1
			for j := lt + 2; j < n; j += 1 {
				if buf[j] == '>' { gt = j + 1; break }
			}
			if gt < 0 { return safe }
			p = gt
			safe = p
			continue
		}
		if next_c == '/' {
			if lt + 2 >= n {
				return safe
			}
			gt := -1
			if rw_is_ascii_alpha(buf[lt + 2]) {
				_, gt = rw_scan_tag_end(buf, lt + 2)
			} else {
				for j := lt + 2; j < n; j += 1 {
					if buf[j] == '>' { gt = j + 1; break }
				}
			}
			if gt < 0 { return safe }
			p = gt
			safe = p
			continue
		}
		if !rw_is_ascii_alpha(next_c) {
			// Literal `<` in text (not a tag).
			p = lt + 1
			safe = p
			continue
		}
		tname, gt := rw_scan_tag_end(buf, lt + 1)
		if gt < 0 {
			return safe
		}
		p = gt
		safe = p
		mode := rw_content_mode_for_tag(tname)
		if mode != .Data {
			in_raw = mode
			cur_raw_tag = tname
		}
	}
	return safe
}

// Scans an HTML5 start or end tag from `name_start` through its closing `>`, respecting quoted
// and unquoted attribute value states so `>` inside a quoted attribute never splits the tag.
@(private = "file")
rw_scan_tag_end :: proc "contextless" (buf: []u8, name_start: int) -> (tname: string, gt: int) {
	n := len(buf)
	q := name_start
	for q < n && !rw_is_tag_delim(buf[q]) {
		q += 1
	}
	tname = string(buf[name_start:q])
	Attr_Scan :: enum u8 { Before_Name, In_Name, After_Name, Before_Val, Unquoted, Quoted }
	st := Attr_Scan.Before_Name
	quote := u8(0)
	gt = -1
	for j := q; j < n; j += 1 {
		c := buf[j]
		ws := c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\f'
		switch st {
		case .Before_Name:
			if c == '>' {
				gt = j + 1
			} else if !ws && c != '/' {
				st = .In_Name
			}
		case .In_Name:
			if c == '>' {
				gt = j + 1
			} else if c == '=' {
				st = .Before_Val
			} else if ws {
				st = .After_Name
			} else if c == '/' {
				st = .Before_Name
			}
		case .After_Name:
			if c == '>' {
				gt = j + 1
			} else if c == '=' {
				st = .Before_Val
			} else if c == '/' {
				st = .Before_Name
			} else if !ws {
				st = .In_Name
			}
		case .Before_Val:
			if c == '>' {
				gt = j + 1
			} else if c == '"' || c == '\'' {
				quote = c
				st = .Quoted
			} else if !ws {
				st = .Unquoted
			}
		case .Unquoted:
			if c == '>' {
				gt = j + 1
			} else if ws {
				st = .Before_Name
			}
		case .Quoted:
			if c == quote {
				st = .Before_Name
			}
		}
		if gt >= 0 {
			break
		}
	}
	return tname, gt
}

@(private = "file")
rw_trim_tail_utf8 :: proc "contextless" (buf: []u8, floor, cut: int) -> int {
	if cut <= floor { return floor }
	lo := max(floor, cut - 3)
	for i := cut - 1; i >= lo; i -= 1 {
		b := buf[i]
		if b < 0x80 { return cut }
		if b >= 0xC0 {
			avail := cut - i
			need := 2
			if b >= 0xF0 { need = 4 } else if b >= 0xE0 { need = 3 }
			if avail < need {
				return i
			}
			return cut
		}
	}
	return cut
}

@(private = "file")
rw_trim_tail_ref :: proc "contextless" (buf: []u8, floor, cut: int) -> int {
	if cut <= floor { return floor }
	lo := max(floor, cut - 36)
	for i := cut - 1; i >= lo; i -= 1 {
		if buf[i] == ';' || buf[i] == '<' || buf[i] == '>' || buf[i] == ' ' || buf[i] == '\n' || buf[i] == '\t' {
			return cut
		}
		if buf[i] == '&' {
			return i
		}
	}
	return cut
}

@(private = "file")
rw_decode_span :: proc(r: ^Rewriter, src: []u8, sp: Span) -> (s: string, ok: bool) {
	if sp.flags & ~{.Missing, .Owned} == {} {
		cl, err := strings.clone(string(src[sp.lo : sp.lo + u64(sp.n)]), r.alloc)
		return cl, err == nil
	}
	room := decode_room(sp)
	if resize(&r.scratch_decode, room) != nil {
		return "", false
	}
	decoded_s, _ := decode(src, sp, r.scratch_decode[:room])
	cl, cerr := strings.clone(decoded_s, r.alloc)
	return cl, cerr == nil
}

// Flushes a final empty `is_last = true` text chunk to active text handlers on the top open element
// when a text run ends (before a tag/comment/EOF).
@(private = "file")
rw_finish_text_run :: proc(r: ^Rewriter) -> bool {
	if len(r.stack) == 0 {
		return true
	}
	top := &r.stack[len(r.stack) - 1]
	if .In_Text_Run not_in top.flags {
		return true
	}
	top.flags -= {.In_Text_Run}
	if r.suppress_depth > 0 || len(top.active_text_handlers) == 0 {
		return true
	}
	return rw_dispatch_text(r, top.active_text_handlers[:], nil, true)
}

@(private = "file")
rw_dispatch_text :: proc(r: ^Rewriter, handler_ids: []int, raw: []u8, is_last: bool) -> bool {
	tc := Rewriter_Text{r = r, raw = raw, last = is_last}
	tc.before_list.allocator = r.alloc
	tc.after_list.allocator = r.alloc
	defer {
		for ins in tc.before_list { delete(ins.text, r.alloc) }
		delete(tc.before_list)
		for ins in tc.after_list { delete(ins.text, r.alloc) }
		delete(tc.after_list)
		delete(tc.replace_val.text, r.alloc)
	}

	for hid in handler_ids {
		h := &r.text_handlers[hid]
		if !h.fn(h.ctx, &tc) {
			if r.err.kind == .None {
				r.err = {kind = .Handler_Failed, at = tape.NO_BYTE, message = "text handler returned error"}
			}
			return false
		}
		if r.err.kind != .None {
			return false
		}
	}

	if !rw_emit_inserts(r, tc.before_list[:]) { return false }
	if tc.has_replace {
		if !rw_emit_insert(r, tc.replace_val) { return false }
	} else if !tc.removed {
		if !rw_emit_raw(r, raw) { return false }
	}
	if !rw_emit_inserts(r, tc.after_list[:]) { return false }
	return true
}

@(private = "file")
rw_write_start_tag :: proc(r: ^Rewriter, el: ^Rewriter_Element, buf: ^[dynamic]u8) -> bool {
	if !rw_put(r, buf, []u8{'<'}) || !rw_put(r, buf, transmute([]u8)el.tag) {
		return false
	}
	for a in el.attrs {
		if !rw_put(r, buf, []u8{' '}) || !rw_put(r, buf, transmute([]u8)a.name) ||
		   !rw_put(r, buf, transmute([]u8)string(`="`)) ||
		   !rw_put_escaped(r, buf, a.value, true) || !rw_put(r, buf, []u8{'"'}) {
			return false
		}
	}
	if .Self_Closing in el.flags && .Void_Elem not_in el.flags {
		return rw_put(r, buf, transmute([]u8)string("/>"))
	}
	return rw_put(r, buf, []u8{'>'})
}

@(private = "file")
rw_emit_start_tag_mutated :: proc(r: ^Rewriter, el: ^Rewriter_Element) -> bool {
	clear(&r.scratch_emit)
	if rw_write_start_tag(r, el, &r.scratch_emit) {
		return rw_emit_raw(r, r.scratch_emit[:])
	}
	// Fallback to unbuffered sink writes if scratch buffer hits `max_memory`.
	r.mem.limit_hit = false
	return rw_write_start_tag(r, el, nil)
}

@(private = "file")
rw_handle_start_tag :: proc(r: ^Rewriter, tok: ^Html_Token) -> Token_Action {
	if !rw_finish_text_run(r) {
		return .Stop
	}

	src := r.active_src
	raw_tag_span := src[tok.lo:tok.hi]
	orig_name, nok := rw_decode_span(r, src, tok.name)
	if !nok {
		r.err = rw_oom_err(r)
		return .Stop
	}
	lower_tag, lok := rw_clone_tag_lower(r, orig_name)
	if !lok {
		delete(orig_name, r.alloc)
		r.err = rw_oom_err(r)
		return .Stop
	}
	lower_moved := false
	defer if !lower_moved {
		delete(lower_tag, r.alloc)
	}

	is_void := rw_is_void_tag(lower_tag)
	self_closing := .Self_Closing in tok.flags
	next_mode := rw_content_mode_for_tag(lower_tag)
	action := Token_Action.Next
	#partial switch next_mode {
	case .Rcdata:      action = .Rcdata
	case .Rawtext:     action = .Rawtext
	case .Script_Data: action = .Script_Data
	case .Plaintext:   action = .Plaintext
	}
	if next_mode != .Data {
		r.content = next_mode
		rn := min(len(lower_tag), len(r.last_raw_tag))
		copy(r.last_raw_tag[:rn], lower_tag[:rn])
		r.last_raw_tag_n = u8(rn)
	}

	// Fast path when suppressed inside `set_inner`/`replace`/`remove`, or when no handlers are registered.
	if r.suppress_depth > 0 || (len(r.elem_handlers) == 0 && len(r.text_handlers) == 0) {
		delete(orig_name, r.alloc)
		if r.suppress_depth == 0 {
			if !rw_emit_raw(r, raw_tag_span) {
				return .Stop
			}
		}
		if is_void {
			return action
		}
		if len(r.stack) >= r.max_depth {
			r.err = {kind = .Depth_Exceeded, at = tok.lo, message = "HTML rewriter max_depth exceeded"}
			return .Stop
		}
		if _, aerr := append(&r.stack, Rw_Frame{tag = lower_tag}); aerr != nil {
			r.err = rw_oom_err(r)
			return .Stop
		}
		lower_moved = true
		return action
	}

	// Decode attributes for CSS matching and handler inspection.
	el := Rewriter_Element{
		r   = r,
		tag = orig_name,
	}
	if self_closing { el.flags += {.Self_Closing} }
	if is_void { el.flags += {.Void_Elem} }
	el.attrs.allocator = r.alloc
	el.before_list.allocator = r.alloc
	el.after_list.allocator = r.alloc
	el.prepend_list.allocator = r.alloc
	el.append_list.allocator = r.alloc
	el.end_handlers.allocator = r.alloc
	defer {
		delete(el.tag, r.alloc)
		for a in el.attrs {
			delete(a.name, r.alloc)
			delete(a.value, r.alloc)
		}
		delete(el.attrs)
		for ins in el.before_list { delete(ins.text, r.alloc) }
		delete(el.before_list)
		for ins in el.after_list { delete(ins.text, r.alloc) }
		delete(el.after_list)
		for ins in el.prepend_list { delete(ins.text, r.alloc) }
		delete(el.prepend_list)
		for ins in el.append_list { delete(ins.text, r.alloc) }
		delete(el.append_list)
		rw_drop_end_handlers(&el.end_handlers)
		delete(el.inner_val.text, r.alloc)
		delete(el.replace_val.text, r.alloc)
	}

	for a in tok.attrs {
		an, anok := rw_decode_span(r, src, a.name)
		if !anok {
			r.err = rw_oom_err(r)
			return .Stop
		}
		av, avok := rw_decode_span(r, src, a.value)
		if !avok {
			delete(an, r.alloc)
			r.err = rw_oom_err(r)
			return .Stop
		}
		if _, aerr := append(&el.attrs, Rw_Attr{name = an, value = av}); aerr != nil {
			delete(an, r.alloc)
			delete(av, r.alloc)
			r.err = rw_oom_err(r)
			return .Stop
		}
	}

	// Compute sibling indices and match ALL element & text selectors against original attributes
	// BEFORE invoking any mutating handler (prevents UAF when a handler mutates/removes attributes).
	idx, of_type, pos_ok := rw_next_child_pos(r, lower_tag)
	if !pos_ok {
		r.err = rw_oom_err(r)
		return .Stop
	}

	clear(&r.scratch_attrs)
	for a in el.attrs {
		if _, aerr := append(&r.scratch_attrs, css.Stream_Attr{name = a.name, value = a.value}); aerr != nil {
			r.err = rw_oom_err(r)
			return .Stop
		}
	}

	if !rw_build_match_stack(r, lower_tag, r.scratch_attrs[:], idx, of_type, &r.scratch_mstack) {
		r.err = rw_oom_err(r)
		return .Stop
	}

	clear(&r.scratch_elem_hits)
	for &h, hid in r.elem_handlers {
		if css.match_stream(&h.sel, r.scratch_mstack[:], true) {
			if _, aerr := append(&r.scratch_elem_hits, hid); aerr != nil {
				r.err = rw_oom_err(r)
				return .Stop
			}
		}
	}

	// Inherit parent's active text handlers (deduplicated) so `on_text("div", ...)` covers descendant text.
	clear(&r.scratch_text_hits)
	if len(r.stack) > 0 {
		for hid in r.stack[len(r.stack) - 1].active_text_handlers {
			if _, aerr := append(&r.scratch_text_hits, hid); aerr != nil {
				r.err = rw_oom_err(r)
				return .Stop
			}
		}
	}
	for &h, hid in r.text_handlers {
		if css.match_stream(&h.sel, r.scratch_mstack[:], true) {
			dup := false
			for existing in r.scratch_text_hits {
				if existing == hid { dup = true; break }
			}
			if !dup {
				if _, aerr := append(&r.scratch_text_hits, hid); aerr != nil {
					r.err = rw_oom_err(r)
					return .Stop
				}
			}
		}
	}

	// Record original sibling snapshot for subsequent `+`/`~` matching before mutations.
	if !rw_record_sibling(r, lower_tag, el.attrs[:], idx, of_type) {
		r.err = rw_oom_err(r)
		return .Stop
	}

	// Run matched element handlers (`scratch_mstack`/`scratch_attrs` are no longer read).
	for hid in r.scratch_elem_hits {
		h := &r.elem_handlers[hid]
		if !h.fn(h.ctx, &el) {
			if r.err.kind == .None {
				r.err = {kind = .Handler_Failed, at = tok.lo, message = "element handler returned error"}
			}
			return .Stop
		}
		if r.err.kind != .None {
			return .Stop
		}
	}

	// Emit `before` insertions.
	if !rw_emit_inserts(r, el.before_list[:]) {
		return .Stop
	}

	// Emit start tag (verbatim fast path when untouched!).
	if .Removed in el.flags {
		if .Has_Replace in el.flags && !rw_emit_insert(r, el.replace_val) {
			return .Stop
		}
	} else {
		if .Remove_Keep not_in el.flags {
			if .Dirty_Tag in el.flags {
				if !rw_emit_start_tag_mutated(r, &el) { return .Stop }
			} else if !rw_emit_raw(r, raw_tag_span) {
				return .Stop
			}
		}
		if !is_void {
			if !rw_emit_inserts(r, el.prepend_list[:]) { return .Stop }
			if .Has_Inner in el.flags && !rw_emit_insert(r, el.inner_val) { return .Stop }
		}
	}

	// For void elements (no closing tag), emit `after` immediately and do not push onto open stack!
	if is_void {
		if !rw_emit_inserts(r, el.after_list[:]) {
			return .Stop
		}
		return action
	}

	// Push frame onto open-element stack (bounded by `max_depth`).
	if len(r.stack) >= r.max_depth {
		r.err = {kind = .Depth_Exceeded, at = tok.lo, message = "HTML rewriter max_depth exceeded"}
		return .Stop
	}

	frame_attrs, faok := rw_clone_stream_attrs(r, el.attrs[:])
	if !faok {
		r.err = rw_oom_err(r)
		return .Stop
	}
	new_tag := ""
	if .Tag_Renamed in el.flags {
		nt, nterr := strings.clone(el.tag, r.alloc)
		if nterr != nil {
			for a in frame_attrs { delete(a.name, r.alloc); delete(a.value, r.alloc) }
			delete(frame_attrs, r.alloc)
			r.err = rw_oom_err(r)
			return .Stop
		}
		new_tag = nt
	}

	fflags: bit_set[Rw_Frame_Flag; u8]
	if .Removed in el.flags || .Has_Inner in el.flags {
		fflags += {.Suppress_Inner}
	}
	if .Removed in el.flags || .Remove_Keep in el.flags {
		fflags += {.Suppress_End_Tag}
	}
	if .Removed in el.flags {
		fflags += {.Suppress_Append}
	}

	frame := Rw_Frame{
		tag                  = lower_tag,
		new_tag              = new_tag,
		attrs                = frame_attrs,
		index                = idx,
		of_type              = of_type,
		child_type_counts    = make(map[string]u32, r.alloc),
		prev_siblings        = make([dynamic]css.Stream_Sibling, r.alloc),
		active_text_handlers = make([dynamic]int, r.alloc),
		append_list          = el.append_list,
		after_list           = el.after_list,
		flags                = fflags,
	}
	// Ownership of lower_tag/append_list/after_list moved to `frame`.
	// Keep `end_handlers` on `el` when the end tag is suppressed so `defer` drops them immediately.
	lower_moved = true
	el.append_list = {}
	el.after_list = {}
	if .Suppress_End_Tag not_in fflags {
		frame.end_handlers = el.end_handlers
		el.end_handlers = {}
	}

	if len(r.scratch_text_hits) > 0 {
		if _, aerr := append(&frame.active_text_handlers, ..r.scratch_text_hits[:]); aerr != nil {
			rw_frame_destroy(r, &frame)
			r.err = rw_oom_err(r)
			return .Stop
		}
	}

	if .Suppress_Inner in frame.flags {
		r.suppress_depth += 1
	}
	if _, aerr := append(&r.stack, frame); aerr != nil {
		if .Suppress_Inner in frame.flags { r.suppress_depth -= 1 }
		rw_frame_destroy(r, &frame)
		r.err = rw_oom_err(r)
		return .Stop
	}
	return action
}

@(private = "file")
rw_close_frame :: proc(r: ^Rewriter, raw_end_tag: []u8, has_raw: bool) -> bool {
	if len(r.stack) == 0 {
		if has_raw && r.suppress_depth == 0 {
			return rw_emit_raw(r, raw_end_tag)
		}
		return true
	}
	if !rw_finish_text_run(r) {
		return false
	}

	frame := pop(&r.stack)
	defer rw_frame_destroy(r, &frame)

	if .Suppress_Inner in frame.flags && r.suppress_depth > 0 {
		r.suppress_depth -= 1
	}
	if r.suppress_depth > 0 {
		return true
	}

	if .Suppress_Append not_in frame.flags {
		if !rw_emit_inserts(r, frame.append_list[:]) { return false }
	}

	if .Suppress_End_Tag not_in frame.flags {
		et := Rewriter_End_Tag{
			r   = r,
			tag = frame.new_tag if len(frame.new_tag) > 0 else frame.tag,
		}
		et.before_list.allocator = r.alloc
		et.after_list.allocator = r.alloc
		defer {
			for ins in et.before_list { delete(ins.text, r.alloc) }
			delete(et.before_list)
			for ins in et.after_list { delete(ins.text, r.alloc) }
			delete(et.after_list)
		}

		for &eh in frame.end_handlers {
			fn, ctx := eh.fn, eh.ctx
			eh.drop = nil
			if !fn(ctx, &et) {
				if r.err.kind == .None {
					r.err = {kind = .Handler_Failed, at = tape.NO_BYTE, message = "end-tag handler returned error"}
				}
				return false
			}
			if r.err.kind != .None {
				return false
			}
		}

		if !rw_emit_inserts(r, et.before_list[:]) { return false }
		if !et.removed && has_raw {
			if len(frame.new_tag) > 0 {
				if !rw_emit_raw(r, transmute([]u8)string("</")) { return false }
				if !rw_emit_raw(r, transmute([]u8)frame.new_tag) { return false }
				if !rw_emit_raw(r, []u8{'>'}) { return false }
			} else {
				if !rw_emit_raw(r, raw_end_tag) { return false }
			}
		}
		if !rw_emit_inserts(r, et.after_list[:]) { return false }
	}

	return rw_emit_inserts(r, frame.after_list[:])
}

@(private = "file")
rw_handle_end_tag :: proc(r: ^Rewriter, tok: ^Html_Token) -> Token_Action {
	src := r.active_src
	raw_span := src[tok.lo:tok.hi]
	ename, ok := rw_decode_span(r, src, tok.name)
	if !ok {
		r.err = rw_oom_err(r)
		return .Stop
	}
	defer delete(ename, r.alloc)

	if r.content != .Data && r.content != .Plaintext {
		if rw_ascii_eq_ci(ename, string(r.last_raw_tag[:r.last_raw_tag_n])) {
			r.content = .Data
			r.last_raw_tag_n = 0
		}
	}

	// Find matching open element on `r.stack`.
	match_idx := -1
	for i := len(r.stack) - 1; i >= 0; i -= 1 {
		if rw_ascii_eq_ci(r.stack[i].tag, ename) {
			match_idx = i
			break
		}
	}
	if match_idx < 0 {
		// Unmatched stray end tag: pass through verbatim when not suppressed.
		if r.suppress_depth == 0 {
			if !rw_finish_text_run(r) { return .Stop }
			if !rw_emit_raw(r, raw_span) { return .Stop }
		}
		return .Next
	}

	// Close implicitly unclosed inner tags first (without fabricating raw end tags), then close the matched tag!
	for len(r.stack) - 1 > match_idx {
		if !rw_close_frame(r, nil, false) { return .Stop }
	}
	if !rw_close_frame(r, raw_span, true) { return .Stop }
	return .Next
}

@(private = "file")
rw_handle_text :: proc(r: ^Rewriter, tok: ^Html_Token) -> Token_Action {
	if r.suppress_depth > 0 {
		return .Next
	}
	raw := r.active_src[tok.lo:tok.hi]
	if len(raw) == 0 {
		return .Next
	}
	if len(r.stack) == 0 || len(r.stack[len(r.stack) - 1].active_text_handlers) == 0 {
		if !rw_emit_raw(r, raw) { return .Stop }
		return .Next
	}
	top := &r.stack[len(r.stack) - 1]
	// If this text token reaches the end of the current chunk buffer and `r.ended` is false,
	// more text bytes may arrive in the next `write()` call, so `is_last = false` and mark `In_Text_Run`.
	at_end_of_buf := int(tok.hi) >= len(r.active_src)
	is_last := !at_end_of_buf || r.ended
	if is_last {
		top.flags -= {.In_Text_Run}
	} else {
		top.flags += {.In_Text_Run}
	}
	if !rw_dispatch_text(r, top.active_text_handlers[:], raw, is_last) {
		return .Stop
	}
	return .Next
}

@(private = "file")
rw_on_token :: proc "contextless" (r: ^Rewriter, tok: ^Html_Token) -> Token_Action {
	context = r.ctx_cache
	if r.err.kind != .None {
		return .Stop
	}
	switch tok.kind {
	case .Start_Tag:
		return rw_handle_start_tag(r, tok)
	case .End_Tag:
		return rw_handle_end_tag(r, tok)
	case .Text:
		return rw_handle_text(r, tok)
	case .Comment, .Doctype, .Instruction:
		if r.suppress_depth == 0 {
			if !rw_finish_text_run(r) { return .Stop }
			if !rw_emit_raw(r, r.active_src[tok.lo:tok.hi]) { return .Stop }
		}
		return .Next
	case .Error:
		return .Next
	}
	return .Next
}

@(private = "file")
rw_tokenize_slice :: proc(r: ^Rewriter, slice: []u8) -> bool {
	r.active_src = slice
	_, terr, _ := tokenize(
		slice,
		r,
		rw_on_token,
		start = r.content,
		last_start_tag = string(r.last_raw_tag[:r.last_raw_tag_n]),
		allocator = r.alloc,
		ctx = &r.ctx_cache,
	)
	r.active_src = nil
	if r.err.kind != .None {
		return false
	}
	if terr != nil {
		if _, is_oom := terr.(runtime.Allocator_Error); is_oom {
			r.err = rw_oom_err(r)
		} else if f, is_fault := terr.(tape.Fault); is_fault {
			r.err = {kind = .Syntax, at = f.at, message = tape.fault_rule(f).message}
		} else {
			r.err = {kind = .Buffer_Exceeded, at = tape.NO_BYTE, message = "HTML tokenizer limit exceeded"}
		}
		return false
	}
	return true
}

@(private)
rw_process_chunk :: proc(r: ^Rewriter, chunk: []u8, eof: bool) -> Rewriter_Error {
	r.ctx_cache = context
	r.ctx_cache.allocator = r.alloc

	rem_chunk := chunk
	for len(r.carry) > 0 && len(rem_chunk) > 0 {
		if len(r.carry) >= r.max_buffer_bytes {
			r.err = {kind = .Buffer_Exceeded, at = tape.NO_BYTE, message = "HTML rewriter max_buffer_bytes exceeded"}
			return r.err
		}
		orig_carry := len(r.carry)
		take := min(len(rem_chunk), r.max_buffer_bytes - orig_carry)
		if _, aerr := append(&r.carry, ..rem_chunk[:take]); aerr != nil {
			r.err = rw_oom_err(r)
			return r.err
		}
		safe := rw_safe_boundary(r.carry[:], r.content, string(r.last_raw_tag[:r.last_raw_tag_n]))
		if safe == 0 {
			if take < len(rem_chunk) {
				r.err = {kind = .Buffer_Exceeded, at = tape.NO_BYTE, message = "HTML rewriter max_buffer_bytes exceeded"}
				return r.err
			}
			rem_chunk = nil
			break
		}
		if !rw_tokenize_slice(r, r.carry[:safe]) {
			return r.err
		}
		if safe >= orig_carry {
			used := safe - orig_carry
			clear(&r.carry)
			rem_chunk = rem_chunk[used:]
		} else {
			left := orig_carry - safe
			copy(r.carry[:left], r.carry[safe:orig_carry])
			(^runtime.Raw_Dynamic_Array)(&r.carry).len = left
		}
	}

	if len(r.carry) == 0 && len(rem_chunk) > 0 {
		safe := len(rem_chunk) if eof else rw_safe_boundary(rem_chunk, r.content, string(r.last_raw_tag[:r.last_raw_tag_n]))
		if safe > 0 {
			if !rw_tokenize_slice(r, rem_chunk[:safe]) {
				return r.err
			}
		}
		tail := rem_chunk[safe:]
		if len(tail) > 0 {
			if len(tail) > r.max_buffer_bytes {
				r.err = {kind = .Buffer_Exceeded, at = tape.NO_BYTE, message = "HTML rewriter max_buffer_bytes exceeded"}
				return r.err
			}
			if _, aerr := append(&r.carry, ..tail); aerr != nil {
				r.err = rw_oom_err(r)
				return r.err
			}
		}
	}

	if eof {
		if len(r.carry) > 0 {
			if !rw_tokenize_slice(r, r.carry[:]) {
				return r.err
			}
			clear(&r.carry)
		}
		return rw_finalize(r)
	}
	return {}
}

@(private = "file")
rw_finalize :: proc(r: ^Rewriter) -> Rewriter_Error {
	if !rw_finish_text_run(r) {
		return r.err
	}
	for len(r.stack) > 0 {
		if !rw_close_frame(r, nil, false) {
			return r.err
		}
	}
	return r.err
}
