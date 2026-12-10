package xml

import "base:intrinsics"
import "stury:lib/base/kernel"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Content, CDATA/comment/PI (`st_bang`, `st_misc`), and end-tag (`st_end*`) walk states.

// `p` is in the content of the element with `d` open elements, at the start of a character run or a markup construct.
// Reads whitespace and then character data up to the next `<`, then branches on what the `<` opens.
@(private, enable_target_feature = STATE_FEATURES)
st_content :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, w: ^Walk($H, $LAX), s0, s1, s2: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> u64 {
	when LAX {
		if w.pause != nil && pause_due(w, p, end, d) {
			if r, stop := pause_content(w, p, end, d, {s0, s1, s2}); stop {
				return r
			}
		}
	}
	q := kernel.skip_ws(p, end)
	if q >= end {
		when H != hook.No_Hooks {
			if q > p {
				w.stack[d - 1].flags += {.Chars}
			}
		}
		w.halt = Run{q = end, decode = q > p && has_cr(p, q), kind = .Truncated}
		return #must_tail st_halt(q, end, d, w, s0, s1, s2, on)
	}
	if q[0] != '<' {
		tq, ok := q, false
		if intrinsics.expect(!w.xml_11, true) {
			tq, ok = text_short(q, end)
		}
		if ok {
			when H != hook.No_Hooks {
				if !passing(w) {
					f := &w.stack[d - 1]
					flags := f.flags + {.Seen, .Chars}
					if q > p && has_cr(p, q) {
						flags += {.Decode}
					}
					f.flags = flags
				}
			}
			q = tq
		} else {
			r := run(w, tq, end, .Text, 0)
			if r.kind != .None {
				when H != hook.No_Hooks {
					f := &w.stack[d - 1]
					if q > p {
						f.flags += {.Chars}
						if has_cr(p, q) {
							f.flags += {.Decode}
						}
					}
				}
				w.halt = r
				return #must_tail st_halt(q, end, d, w, s0, s1, s2, on)
			}
			when H != hook.No_Hooks {
				if !passing(w) {
					f := &w.stack[d - 1]
					flags := f.flags + {.Seen, .Chars}
					if r.decode || q > p && has_cr(p, q) {
						flags += {.Decode}
					}
					if r.dtd {
						flags += {.Dtd}
					}
					f.flags = flags
				}
			}
			q = r.q
		}
	} else {
		when H != hook.No_Hooks {
			if q > p && !passing(w) {
				w.stack[d - 1].flags += {.Chars}
			}
		}
	}
	if intrinsics.ptr_sub(end, q) < 2 {
		return fault(w, {s0, s1, s2}, end, .Truncated)
	}
	switch q[1] {
	case '/':
		return #must_tail st_end(q, end, d, w, s0, s1, s2, on)
	case '!':
		return #must_tail st_bang(q, end, d, w, s0, s1, s2, on)
	case '?':
		return #must_tail st_misc(q, end, d, w, s0, s1, s2, on)
	}
	when LAX {
		if w.pause != nil && w.pause.members == d && !passing(w) {
			return pause_member(w, on, q, d, {s0, s1, s2})
		}
	}
	return #must_tail st_start(q, end, d, w, s0, s1, s2, on)
}

// `p` is at `<!` in the content of the element with `d` open elements: a comment or a CDATA section.
@(private = "file", enable_target_feature = STATE_FEATURES)
st_bang :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, w: ^Walk($H, $LAX), s0, s1, s2: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> u64 {
	room := intrinsics.ptr_sub(end, p)
	if room >= 4 && p[2] == '-' && p[3] == '-' {
		return #must_tail st_misc(p, end, d, w, s0, s1, s2, on)
	}
	CDATA :: "<![CDATA["
	if !prefix_of(p, min(room, len(CDATA)), CDATA) {
		return fault(w, {s0, s1, s2}, p, .Bad_Char, .Markup)
	}
	if room < len(CDATA) {
		return fault(w, {s0, s1, s2}, end, .Truncated)
	}
	r := run(w, p[len(CDATA):], end, .Cdata, 0)
	if r.kind != .None {
		return run_fault(w, {s0, s1, s2}, r)
	}
	f := &w.stack[d - 1]
	f.flags += {.Seen, .Decode}
	if r.q > p[len(CDATA):] {
		f.flags += {.Chars}
	}
	return #must_tail st_content(r.q[3:], end, d, w, s0, s1, s2, on)
}

// `p` is at a comment or a processing instruction in the content of the element with `d` open elements. Reads the
// run of comments, instructions and whitespace up to the next byte, then gives them: those on the line where the
// element's last child ended are inline comments, and the rest are comments of what follows, or foot comments when
// the element's end tag follows a child. A run before the element's first child is held for `give_held`, except in
// a replacement text, which the end of the reference leaves.
@(private = "file", enable_target_feature = STATE_FEATURES)
st_misc :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, w: ^Walk($H, $LAX), s0, s1, s2: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> u64 {
	hs := hook.Regs{s0, s1, s2}
	q, r := misc_run(w, p, end)
	if r.kind != .None {
		return run_fault(w, hs, r)
	}
	f := &w.stack[d - 1]
	f.flags += {.Decode}
	if has_ws(p, q) {
		f.flags += {.Chars}
	}
	when H != hook.No_Hooks {
		if .Object not_in f.flags && (w.dtd == nil || w.dtd.depth == 0) {
			f.flags += {.Held}
			return #must_tail st_content(q, end, d, w, hs.a, hs.b, hs.c, on)
		}
		foot := .Object in f.flags && intrinsics.ptr_sub(end, q) >= 2 && q[0] == '<' && q[1] == '/'
		inline := .Prev in f.flags && .Seen not_in f.flags
		// The whitespace before the run, which `st_content` has passed, says whether the first comment is on the line
		// where the element before it ended.
		lead := p
		for at(w, lead) > f.text_lo && kernel.is_ws(lead[-1]) {
			lead = lead[-1:]
		}
		if x, at_ := give_misc(w, on, &hs, lead, q, end, inline, .Comment_Foot if foot else .Comment); x != .Next {
			return refused(w, hs, x, at_)
		}
	}
	return #must_tail st_content(q, end, d, w, hs.a, hs.b, hs.c, on)
}

// Whether markup whitespace stands among the comments and instructions from `p` to `q`, which `misc_run` read, so the
// text that holds them is not empty.
@(private = "file", cold)
has_ws :: #force_no_inline proc "contextless" (p, q: [^]u8) -> bool #no_bounds_check {
	for x := p; x < q; {
		if kernel.is_ws(x[0]) {
			return true
		}
		e, _ := markup_end(x, q)
		x = e if e > x else x[1:]
	}
	return false
}

// `p` is at the `</` of an end tag in the content of the element with `d` open elements. Checks that the name is the
// element's, then closes it: gives its text as the value, or the text before its end as a `#text` member and the
// `End`.
@(private = "file", enable_target_feature = STATE_FEATURES)
st_end :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, w: ^Walk($H, $LAX), s0, s1, s2: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> u64 {
	hs := hook.Regs{s0, s1, s2}
	f := &w.stack[d - 1]
	n := int(f.name_n)
	name := f.tag[1:]
	room := intrinsics.ptr_sub(end, p[2:])
	when !LAX && ODIN_ENDIAN == .Little {
		if n <= 8 && room >= 8 && (w.dtd == nil || w.dtd.depth == 0) {
			mask := ~u64(0) >> u64(64 - 8 * n)
			if (kernel.load8(p[2:]) ~ kernel.load8(name)) & mask != 0 {
				return fault(w, hs, p[2:], .Bad_Char, .Mismatched_Tag)
			}
		} else if room < n {
			if string(p[2:][:room]) != string(name[:room]) {
				return fault(w, hs, p[2:], .Bad_Char, .Mismatched_Tag)
			}
			return fault(w, hs, end, .Truncated)
		} else if string(p[2:][:n]) != string(name[:n]) {
			return fault(w, hs, p[2:], .Bad_Char, .Mismatched_Tag)
		}
	} else {
		if room < n {
			if string(p[2:][:room]) != string(name[:room]) {
				return fault(w, hs, p[2:], .Bad_Char, .Mismatched_Tag)
			}
			return fault(w, hs, end, .Truncated)
		}
		if string(p[2:][:n]) != string(name[:n]) {
			return fault(w, hs, p[2:], .Bad_Char, .Mismatched_Tag)
		}
	}
	q := p[2 + n:]
	after: [^]u8
	if q < end && q[0] == '>' {
		after = q[1:]
	} else {
		if q < end && NAME_BYTE[q[0]] != .No {
			return fault(w, hs, q, .Bad_Char, .Mismatched_Tag)
		}
		q = kernel.skip_ws(q, end)
		if q >= end {
			return fault(w, hs, end, .Truncated)
		}
		if q[0] != '>' {
			return fault(w, hs, q, .Bad_Char, .Close_Tag)
		}
		after = q[1:]
	}
	if intrinsics.expect(w.dtd != nil && w.dtd.depth > 0 && d <= w.dtd.stack[w.dtd.depth - 1].depth, false) {
		t := w.dtd
		fr := t.stack[t.depth - 1]
		w.in_stored = fr.in_stored
		when LAX {
			if w.subset != nil {
				w.in_subset = t.depth > 1 && !w.in_stored
			}
		}
		dtd_bind_hook_src(w, t)
		return fault(w, hs, fr.at, .Bad_Char, .Entity_Boundary)
	}
	when H != hook.No_Hooks {
		C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
		when .Skips in C && !LAX {
			if w.mute != 0 {
				if w.mute == d {
					w.mute = 0
					if w.mute_end {
						w.mute_end = false
					} else {
						return #must_tail st_end_mute(p, end, d, w, hs.a, hs.b, hs.c, on)
					}
				}
				if w.ns_len == 0 && d > 1 {
					pf := &w.stack[d - 2]
					pf.text_lo = at(w, after)
					pf.flags -= {.Seen, .Decode, .Chars, .Dtd}
					pf.flags += {.Prev}
					return #must_tail st_content(after, end, d - 1, w, hs.a, hs.b, hs.c, on)
				}
				return #must_tail st_closed(after, end, d, w, hs.a, hs.b, hs.c, on)
			}
			if .Object not_in f.flags && .Held not_in f.flags && passing(w) {
				// The text of an element the hook skipped at its key gives no token; finish in the fast zero-frame path.
				w.skip_value = false
				if w.ns_len == 0 && d > 1 {
					pf := &w.stack[d - 2]
					pf.text_lo = at(w, after)
					pf.flags -= {.Seen, .Decode, .Chars, .Dtd}
					pf.flags += {.Prev}
					return #must_tail st_content(after, end, d - 1, w, hs.a, hs.b, hs.c, on)
				}
				return #must_tail st_closed(after, end, d, w, hs.a, hs.b, hs.c, on)
			}
			return #must_tail st_end_emit(p, end, d, w, hs.a, hs.b, hs.c, on)
		}
		return #must_tail st_end_emit(p, end, d, w, hs.a, hs.b, hs.c, on)
	}
	if w.ns_len == 0 && d > 1 {
		when H != hook.No_Hooks || LAX {
			pf := &w.stack[d - 2]
			pf.text_lo = at(w, after)
			when H != hook.No_Hooks {
				pf.flags -= {.Seen, .Decode, .Chars, .Dtd}
				pf.flags += {.Prev}
			}
		}
		return #must_tail st_content(after, end, d - 1, w, hs.a, hs.b, hs.c, on)
	}
	return #must_tail st_closed(after, end, d, w, hs.a, hs.b, hs.c, on)
}

@(private = "file", enable_target_feature = STATE_FEATURES)
st_end_after :: #force_inline proc "contextless" (p, end: [^]u8, n: int) -> [^]u8 #no_bounds_check {
	q := p[2 + n:]
	if q < end && q[0] == '>' {
		return q[1:]
	}
	return kernel.skip_ws(q, end)[1:]
}

@(private = "file", cold, enable_target_feature = STATE_FEATURES)
st_end_mute :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, w: ^Walk($H, $LAX), s0, s1, s2: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> u64 {
	hs := hook.Regs{s0, s1, s2}
	after := st_end_after(p, end, int(w.stack[d - 1].name_n))
	if x := emit_mute_end(w, on, &hs, at(w, p), intrinsics.ptr_sub(after, p)); x != .Next {
		return refused(w, hs, x, after)
	}
	if w.ns_len == 0 && d > 1 {
		pf := &w.stack[d - 2]
		pf.text_lo = at(w, after)
		pf.flags -= {.Seen, .Decode, .Chars, .Dtd}
		pf.flags += {.Prev}
		return #must_tail st_content(after, end, d - 1, w, hs.a, hs.b, hs.c, on)
	}
	return #must_tail st_closed(after, end, d, w, hs.a, hs.b, hs.c, on)
}

@(private = "file", enable_target_feature = STATE_FEATURES)
st_end_emit :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, w: ^Walk($H, $LAX), s0, s1, s2: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> u64 {
	hs := hook.Regs{s0, s1, s2}
	f := &w.stack[d - 1]
	after := st_end_after(p, end, int(f.name_n))
	if .Object in f.flags {
		if r, done := text_member(w, on, &hs, f, p); done {
			return r
		}
		if x := emit_close(w, on, &hs, d, at(w, p), intrinsics.ptr_sub(after, p)); x != .Next {
			return refused(w, hs, x, after)
		}
	} else {
		if .Held in f.flags {
			if r, done := give_held(w, on, &hs, f, p, .Comment_Foot); done {
				return r
			}
		}
		if passing(w) {
			w.skip_value = false
		} else {
			lo := f.text_lo
			decode := .Decode in f.flags || .Seen not_in f.flags && has_cr(ptr_at(w, lo), p)
			if x := emit_text(w, on, &hs, f, lo, int(at(w, p) - lo), decode); x != .Next {
				return refused(w, hs, x, p)
			}
		}
	}
	if w.ns_len == 0 && d > 1 {
		pf := &w.stack[d - 2]
		pf.text_lo = at(w, after)
		pf.flags -= {.Seen, .Decode, .Chars, .Dtd}
		pf.flags += {.Prev}
		return #must_tail st_content(after, end, d - 1, w, hs.a, hs.b, hs.c, on)
	}
	return #must_tail st_closed(after, end, d, w, hs.a, hs.b, hs.c, on)
}
