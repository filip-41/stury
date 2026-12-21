package toml

import base_sort "stury:lib/base/sort"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// Section header scanning, path normalization, splice helpers, and foreign-gap detection for TOML 1.0 and 1.1.

@(private)
path_matches_or_child :: proc "contextless" (sec_path, pref: string) -> bool {
	return sec_path == pref || (len(sec_path) > len(pref) && sec_path[:len(pref)] == pref && sec_path[len(pref)] == '.')
}

@(private)
skip_toml_quoted :: proc "contextless" (src: []u8, start, hi: u64, allow_multiline := false) -> u64 {
	s, i := src[:hi], int(start)
	c := s[i]
	end: int
	if allow_multiline && i + 2 < len(s) && s[i + 1] == c && s[i + 2] == c {
		if c == '\'' {
			end, _, _ = scan_multiline(s, i, true, true)
		} else {
			end, _, _ = scan_multiline(s, i, false, true)
		}
		return u64(end)
	}
	if c == '\'' {
		end, _, _, _ = scan_string(s, i, true, true)
	} else {
		end, _, _, _ = scan_string(s, i, true, false)
	}
	return u64(end)
}

@(private = "file")
is_normalized_bare_path :: #force_inline proc "contextless" (raw: []u8) -> bool #no_bounds_check {
	n := len(raw)
	if n == 0 || !bare_byte(raw[0]) || !bare_byte(raw[n - 1]) {
		return false
	}
	prev_dot := false
	for i in 1 ..< n {
		b := raw[i]
		if bare_byte(b) {
			prev_dot = false
		} else if b == '.' && !prev_dot {
			prev_dot = true
		} else {
			return false
		}
	}
	return true
}

@(private = "file")
normalize_toml_header_path :: proc(cx: ^Section_Cx, raw: []u8) -> (res: string, owned: bool, err: edit.Error) {
	if is_normalized_bare_path(raw) {
		return string(raw), false, nil
	}
	out := make([dynamic]u8, 0, len(raw) + 4, cx.allocator) or_return
	defer if err != nil {
		delete(out)
	}
	seg := make([dynamic]u8, 0, len(raw), cx.allocator) or_return
	defer delete(seg)
	n := u64(len(raw))
	for i, first := u64(0), true; i < n; {
		i = edit.skip_hws(raw, i, n)
		if i >= n {
			break
		}
		clear(&seg)
		if raw[i] == '\'' {
			i += 1
			for i < n && raw[i] != '\'' {
				append(&seg, raw[i]) or_return
				i += 1
			}
			if i < n {
				i += 1
			}
		} else if raw[i] == '"' {
			end := skip_toml_quoted(raw, i, n)
			inner_lo := i + 1
			inner_hi := end - 1 if (end > inner_lo && raw[end - 1] == '"') else end
			if inner_hi - inner_lo > u64(max(u32)) {
				return "", false, .Out_Of_Memory
			}
			resize(&seg, int(inner_hi - inner_lo)) or_return
			decoded, _ := text_decoded(raw, tape.Node{lo = inner_lo, n = u32(inner_hi - inner_lo)}, seg[:], nil)
			resize(&seg, len(decoded)) or_return
			i = end
		} else {
			start := i
			for i < n && raw[i] != '.' && raw[i] != ' ' && raw[i] != '\t' {
				i += 1
			}
			append(&seg, ..raw[start:i]) or_return
		}
		if !first {
			append(&out, '.') or_return
		}
		first = false
		toml_spell_key(string(seg[:]), &out) or_return
		i = edit.skip_hws(raw, i, n)
		if i < n && raw[i] == '.' {
			i += 1
		}
	}
	return string(out[:]), true, nil
}

@(private)
ensure_toml_sections :: proc(cx: ^Section_Cx) -> edit.Error {
	if cx.sections_ready {
		return nil
	}
	cx.sections = make([dynamic]Toml_Section, 0, 8, cx.allocator) or_return
	scan_toml_sections(cx) or_return
	cx.sections_ready = true
	return nil
}

@(private = "file")
finalize_last_section :: proc "contextless" (cx: ^Section_Cx, last_content_end, end_hi: u64) {
	if len(cx.sections) == 0 {
		return
	}
	sec := &cx.sections[len(cx.sections) - 1]
	floor := edit.next_line(cx.src, last_content_end) if last_content_end > sec.body_lo else sec.body_lo
	sec.body_hi = trim_trailing_fenced_comments(cx.src, max(sec.body_lo, floor), end_hi)
}

@(private = "file")
scan_toml_sections :: proc(cx: ^Section_Cx) -> edit.Error {
	src, n, in_bracket := cx.src, u64(len(cx.src)), 0
	root_comment_hi := u64(0)
	for f in tape.facts_of(cx.doc, tape.ROOT) {
		if f.kind == .Comment {
			root_comment_hi = max(root_comment_hi, edit.next_line(src, f.lo + u64(f.n)))
		}
	}
	last_content_end := u64(0)
	for p := u64(0); p < n; {
		ls := p
		if q := edit.skip_hws(src, ls, n); in_bracket == 0 && q < n && src[q] == '[' {
			is_arr := q + 1 < n && src[q + 1] == '['
			start := q + (2 if is_arr else 1)
			r := start
			for r < n && src[r] != '\n' && src[r] != '\r' && src[r] != ']' {
				r = skip_toml_quoted(src, r, n) if (src[r] == '"' || src[r] == '\'') else r + 1
			}
			norm, norm_owned := normalize_toml_header_path(cx, src[start:r]) or_return
			head_lo, _ := edit.comment_head(src, ls, root_comment_hi)
			finalize_last_section(cx, last_content_end, head_lo)
			nl := edit.next_line(src, r)
			if _, aerr := append(&cx.sections, Toml_Section{ls, start, r, nl, n, head_lo, norm, is_arr}); aerr != nil {
				if norm_owned {
					delete(norm, cx.allocator)
				}
				return aerr
			}
			last_content_end = nl
			p = nl
			continue
		}
		for p < n && src[p] != '\n' {
			c := src[p]
			if c == '#' {
				for p < n && src[p] != '\n' {
					p += 1
				}
				break
			}
			if c == '"' || c == '\'' {
				p = skip_toml_quoted(src, p, n, allow_multiline = true)
				last_content_end = p
				continue
			}
			if c == '[' || c == '{' {
				in_bracket += 1
			} else if (c == ']' || c == '}') && in_bracket > 0 {
				in_bracket -= 1
			}
			p += 1
			if c != ' ' && c != '\t' && c != '\r' {
				last_content_end = p
			}
		}
		if p < n && src[p] == '\n' {
			p += 1
		}
	}
	finalize_last_section(cx, last_content_end, n)
	return nil
}

@(private = "file")
trim_trailing_fenced_comments :: proc "contextless" (src: []u8, floor_lo, end_hi: u64) -> u64 #no_bounds_check {
	p := end_hi
	for p > floor_lo {
		q := edit.trim_trailing_blank_lines(src, floor_lo, p)
		c_lo, _ := edit.comment_head(src, q, floor_lo)
		_, has_bl := edit.preceded_by_blank_line(src, c_lo, floor_lo)
		if c_lo == q || c_lo <= floor_lo || !has_bl {
			break
		}
		p = c_lo
	}
	return p
}

// Binary-searches `cx.sections` (sorted by `head_lo`) for the first section with `head_lo >= span_lo`.
@(private)
sections_from_lo :: #force_inline proc "contextless" (cx: ^Section_Cx, span_lo: u64) -> int #no_bounds_check {
	lo, hi := 0, len(cx.sections)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		if cx.sections[mid].head_lo < span_lo {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo
}

// Reports whether any non-whitespace byte (such as a foreign key or blank-line-fenced comment) sits between sorted spans.
@(private)
toml_spans_have_foreign_gap :: proc "contextless" (src: []u8, sorted_spans: [][2]u64) -> bool {
	if len(sorted_spans) <= 1 {
		return false
	}
	max_hi := sorted_spans[0][1]
	for sp in sorted_spans[1:] {
		if sp[0] > max_hi {
			for b in src[max_hi:sp[0]] {
				if b != ' ' && b != '\t' && b != '\r' && b != '\n' {
					return true
				}
			}
		}
		max_hi = max(max_hi, sp[1])
	}
	return false
}

// Coalesces contiguous deleted section spans, subtracts any overlapping existing pure-deletion splices,
// drops non-move replacement splices strictly contained within a surviving deletion, and when the last
// merged span reaches EOF with `trim_tail_blank`, consumes a single preceding blank separator line.
@(private)
push_deleted_section_splices :: proc(
	cx: ^Section_Cx,
	spans: [][2]u64,
	floor: u64,
	base_node: tape.Node_Index,
	trim_tail_blank: bool,
) -> edit.Error {
	if len(spans) == 0 {
		return nil
	}
	if len(spans) > 1 {
		base_sort.by(spans, proc(a, b: [2]u64) -> bool { return a[0] < b[0] })
	}
	merged := make([dynamic][2]u64, 0, len(spans), cx.allocator) or_return
	defer delete(merged)
	for sp in spans {
		if len(merged) > 0 && sp[0] <= merged[len(merged) - 1][1] {
			merged[len(merged) - 1][1] = max(merged[len(merged) - 1][1], sp[1])
		} else {
			append(&merged, sp) or_return
		}
	}
	if trim_tail_blank {
		last := &merged[len(merged) - 1]
		if last[1] == u64(len(cx.src)) {
			if trimmed_lo, ok := edit.preceded_by_blank_line(cx.src, last[0], floor, strict_floor = true); ok {
				overlaps := false
				for s in cx.splices^ {
					if s.lo < last[0] && s.hi > trimmed_lo {
						overlaps = true
						break
					}
				}
				if !overlaps {
					last[0] = trimmed_lo
				}
			}
		}
	}
	// Subtract existing pure-deletion splices so interior/overlapping/contained deletes never clip trailing bytes.
	pieces := make([dynamic][2]u64, 0, len(merged), cx.allocator) or_return
	defer delete(pieces)
	next_pieces := make([dynamic][2]u64, 0, len(merged), cx.allocator) or_return
	defer delete(next_pieces)
	for sp in merged {
		clear(&pieces)
		append(&pieces, sp) or_return
		for s in cx.splices^ {
			if len(s.text) == 0 && len(s.moves) == 0 && s.lo < s.hi {
				clear(&next_pieces)
				for pc in pieces {
					if s.hi <= pc[0] || s.lo >= pc[1] {
						append(&next_pieces, pc) or_return
					} else {
						if pc[0] < s.lo {
							append(&next_pieces, [2]u64{pc[0], s.lo}) or_return
						}
						if s.hi < pc[1] {
							append(&next_pieces, [2]u64{s.hi, pc[1]}) or_return
						}
					}
				}
				pieces, next_pieces = next_pieces, pieces
				if len(pieces) == 0 {
					break
				}
			}
		}
		for pc in pieces {
			lo, hi := pc[0], pc[1]
			// Drop stale non-move replacement splices (e.g. header renames) strictly inside this deleted span.
			for j := len(cx.splices^) - 1; j >= 0; j -= 1 {
				s := cx.splices^[j]
				if s.lo < s.hi && s.lo >= lo && s.hi <= hi && len(s.moves) == 0 && len(s.text) > 0 {
					ordered_remove(cx.splices, j)
				}
			}
			edit.push_splice(cx.splices, lo, hi, base_node = base_node, full_rewalk = true) or_return
		}
	}
	return nil
}

@(private)
append_toml_line_splice :: proc(cx: ^Section_Cx, pos: u64, txt: []u8, base_node: tape.Node_Index, end_insert := false, lead_blank := false) -> edit.Error {
	out_txt := txt
	eols := int(edit.need_leading_eol(cx.src, cx.splices^[:], pos, 0)) + int(lead_blank)
	if eols > 0 {
		prefixed := make([dynamic]u8, 0, eols * len(cx.eol) + len(txt), cx.allocator) or_return
		for _ in 0 ..< eols {
			append(&prefixed, cx.eol) or_return
		}
		append(&prefixed, ..txt) or_return
		delete(txt, cx.allocator)
		out_txt = prefixed[:]
	}
	edit.push_splice(cx.splices, pos, pos, out_txt, base_node, full_rewalk = true, end_insert = end_insert) or_return
	return nil
}
