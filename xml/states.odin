package xml

import "base:intrinsics"
import "stury:lib/base/kernel"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// `p` is at a `<` that starts an element, in the content of the element with `d` open elements, or at the document
// level when `d` is 0. Reads the start tag: the name, then the attributes, each given as a fact, then its `>` or
// `/>`. Gives the `Key` first.
@(private, enable_target_feature = STATE_FEATURES)
st_start :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, w: ^Walk($H, $LAX), s0, s1, s2: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> u64 {
	hs := hook.Regs{s0, s1, s2}
	q, nf, colon := name_end_colon(p[1:], end)
	if nf != .None {
		return name_fault(w, hs, q, end, nf, .Name)
	}
	name_n := intrinsics.ptr_sub(q, p[1:])
	if name_n > int(max(u16)) {
		return fault(w, hs, p, .Too_Wide)
	}
	if d >= w.depth {
		if kind := deepen(w, &hs, p); kind != .None {
			return fault(w, hs, p, kind)
		}
	}
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	muted := false
	_ = muted
	when .Skips in C && !LAX {
		muted = w.mute != 0
	}
	when H != hook.No_Hooks || LAX {
		if !muted && d > 0 {
			if r, done := open_content(w, on, &hs, &w.stack[d - 1], d, p); done {
				return r
			}
		}
	}
	fast_tag := q < end && q[0] == '>' && !w.tag_dtd && !colon
	w.stack[d] = Frame{
		tag     = p,
		text_lo = at(w, q) + 1 if fast_tag else 0,
		tag_n   = u32(name_n + 2) if fast_tag else 0,
		name_n  = u16(name_n),
	}
	if !fast_tag {
		w.nattr = 0
		w.tag_ns = colon
	}
	when H != hook.No_Hooks {
		if !muted {
			if r := emit(w, on, &hs, .String, .Key, at(w, p) + 1, name_n); r != .Next {
				return refused(w, hs, r, q)
			}
		}
	}
	if fast_tag {
		return #must_tail st_content(q[1:], end, d + 1, w, hs.a, hs.b, hs.c, on)
	}
	return #must_tail st_attributes(q, end, d + 1, w, hs.a, hs.b, hs.c, on)
}

// `p` is inside the start tag of the element with `e` open elements, after its name or an attribute. Reads the
// attributes, giving each as a `Role.Attribute` fact, to the tag's `>` or `/>`.
@(private, enable_target_feature = STATE_FEATURES)
st_attributes :: #force_no_inline proc "preserve/none" (p, end: [^]u8, e: u64, w: ^Walk($H, $LAX), s0, s1, s2: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> u64 {
	hs := hook.Regs{s0, s1, s2}
	q := p
	for {
		gap := q
		q = kernel.skip_ws(q, end)
		if q >= end {
			return fault(w, hs, end, .Truncated)
		}
		switch q[0] {
		case '>':
			return #must_tail st_open_done(q, end, e, w, hs.a, hs.b, hs.c, on)
		case '/':
			if intrinsics.ptr_sub(end, q) < 2 {
				return fault(w, hs, end, .Truncated)
			}
			if q[1] != '>' {
				return fault(w, hs, q, .Bad_Char, .Empty_Tag)
			}
			return #must_tail st_empty_done(q, end, e, w, hs.a, hs.b, hs.c, on)
		}
		if q == gap {
			return fault(w, hs, q, .Bad_Char, .Space)
		}
		name_end_at, nf, colon := name_end_colon(q, end)
		if nf != .None {
			return name_fault(w, hs, name_end_at, end, nf, .Name)
		}
		name_n := intrinsics.ptr_sub(name_end_at, q)
		if name_n > int(max(u16)) {
			return fault(w, hs, q, .Too_Wide)
		}
		eq := kernel.skip_ws(name_end_at, end)
		if eq >= end {
			return fault(w, hs, end, .Truncated)
		}
		if eq[0] != '=' {
			return fault(w, hs, eq, .Bad_Char, .Equals)
		}
		v := kernel.skip_ws(eq[1:], end)
		if v >= end {
			return fault(w, hs, end, .Truncated)
		}
		r: Run
		switch v[0] {
		case '"':
			aq, ok := attr_short(v[1:], end, '"')
			r = {q = aq} if ok else run(w, aq, end, .Attr, '"')
		case '\'':
			aq, ok := attr_short(v[1:], end, '\'')
			r = {q = aq} if ok else run(w, aq, end, .Attr, '\'')
		case:
			return fault(w, hs, v, .Bad_Char, .Quote)
		}
		if r.kind != .None {
			return run_fault(w, hs, r)
		}
		if kind := attr_repeats(w, q, u64(name_n)); kind != .None {
			return fault(w, hs, q, kind, .Duplicate_Attribute if kind == .Bad_Char else .None)
		}
		if colon || q[0] == 'x' {
			if kind, rule := attribute_scope(w, q, name_n, v[1:], r.q, e, colon); kind != .None {
				return fault(w, hs, q, kind, rule)
			}
		}
		value_end := r.q[1:]
		when H != hook.No_Hooks {
			marks: tape.Fact_Marks
			tokenized := false
			if w.attr_dtd {
				tokenized = tokenized_bit(w, e, q, name_n) != {}
			}
			if r.decode || (tokenized && !collapsed(v[1:][:intrinsics.ptr_sub(r.q, v[1:])])) {
				marks = {.Decodes} | ATTR_MARK_ATTRIBUTE
				if r.dtd {
					marks |= ATTR_MARK_DTD
				}
				if tokenized {
					marks |= ATTR_MARK_TOKENIZED
				}
			}
			if q[0] == 'x' && declares_ns(q, name_n) {
				marks |= ATTR_MARK_NS
			}
			if x := emit_attribute(w, on, &hs, at(w, q), intrinsics.ptr_sub(value_end, q), name_n, marks); x != .Next {
				return refused(w, hs, x, value_end)
			}
		}
		q = value_end
	}
}

// Whether walk `w` gives the hook no value of the element it reads: one the hook skipped at its key, or one inside an
// element it mutes.
@(private)
passing :: #force_inline proc "contextless" (w: ^Walk($H, $LAX)) -> bool {
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	when .Skips in C {
		return w.mute != 0 || w.skip_value
	} else {
		return false
	}
}

// Adds the attribute name at `name` to the tag's names. Returns `.Bad_Char` when the tag already has it, `NO_MEMORY`
// when the names cannot be held, else `.None`.
@(private)
attr_repeats :: #force_inline proc "contextless" (w: ^Walk($H, $LAX), name: [^]u8, n: u64) -> tape.Fault_Kind #no_bounds_check {
	i := w.nattr
	if i < ATTR_SLOTS {
		for j in 0 ..< i {
			if w.names[j].n == n && name[0] == w.names[j].p[0] && string(name[:n]) == string(w.names[j].p[:n]) {
				return .Bad_Char
			}
		}
		w.names[i] = Name_Ref{name, n}
		w.nattr += 1
		return .None
	}
	return attr_repeats_table(w, name, n)
}

// `attr_repeats` for a tag with more than `ATTR_SLOTS` attributes: the names are in an open-addressing table that
// doubles when half full.
@(private, cold)
attr_repeats_table :: #force_no_inline proc "contextless" (w: ^Walk($H, $LAX), name: [^]u8, n: u64) -> tape.Fault_Kind #no_bounds_check {
	if w.nattr == ATTR_SLOTS {
		w.table = ([^]Name_Ref)(grab(walk_grab(w), 64 * size_of(Name_Ref), true))
		if w.table == nil {
			return NO_MEMORY
		}
		w.table_cap = 64
		for j in 0 ..< ATTR_SLOTS {
			table_put(w.table, 64, w.names[j].p, w.names[j].n)
		}
	}
	cap := table_cap(w.nattr)
	if w.nattr * 2 >= cap {
		bigger := ([^]Name_Ref)(grab(walk_grab(w), int(cap * 2) * size_of(Name_Ref), true))
		if bigger == nil {
			return NO_MEMORY
		}
		for j in 0 ..< cap {
			if w.table[j].p != nil {
				table_put(bigger, cap * 2, w.table[j].p, w.table[j].n)
			}
		}
		table_free(w)
		w.table, w.table_cap = bigger, cap * 2
		cap *= 2
	}
	w.nattr += 1
	return .None if table_put(w.table, cap, name, n) else .Bad_Char
}

// The capacity of the table that holds `count` names, a power of two from 64.
@(private)
table_cap :: #force_inline proc "contextless" (count: u64) -> u64 {
	cap := u64(64)
	for cap < count * 2 {
		cap *= 2
	}
	return cap
}

// Puts a name in `table` of capacity `cap`. Returns false when it is already there.
@(private)
table_put :: proc "contextless" (table: [^]Name_Ref, cap: u64, name: [^]u8, n: u64) -> bool #no_bounds_check {
	h := u64(14695981039346656037)
	for b in name[:n] {
		h = (h ~ u64(b)) * 1099511628211
	}
	for i := h & (cap - 1); ; i = (i + 1) & (cap - 1) {
		if table[i].p == nil {
			table[i] = Name_Ref{name, n}
			return true
		}
		if table[i].n == n && string(table[i].p[:n]) == string(name[:n]) {
			return false
		}
	}
}

// `p` is at the `>` that ends the start tag of the element with `e` open elements. Its content follows.
@(private, enable_target_feature = STATE_FEATURES)
st_open_done :: #force_no_inline proc "preserve/none" (p, end: [^]u8, e: u64, w: ^Walk($H, $LAX), s0, s1, s2: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> u64 {
	f := &w.stack[e - 1]
	n := intrinsics.ptr_sub(p[1:], f.tag)
	if u64(n) > u64(max(u32)) {
		return fault(w, {s0, s1, s2}, p, .Too_Wide)
	}
	f.tag_n = u32(n)
	f.text_lo = at(w, p) + 1
	if w.tag_dtd {
		return #must_tail st_defaults(p, end, e, w, s0, s1, s2, on)
	}
	if w.nattr > ATTR_SLOTS {
		table_free(w)
	}
	if w.tag_ns {
		if kind, d := tag_names(w, f.tag, p); kind != .None {
			return fault(w, {s0, s1, s2}, f.tag, kind, d)
		}
	}
	return #must_tail st_content(p[1:], end, e, w, s0, s1, s2, on)
}

// Pops the declarations of the element with `e` open elements, freeing the URIs they own, and goes on as `st_closed`.
// A call in `st_closed` itself would cost every close.
@(private, cold, enable_target_feature = STATE_FEATURES)
st_unbind :: #force_no_inline proc "preserve/none" (p, end: [^]u8, e: u64, w: ^Walk($H, $LAX), s0, s1, s2: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> u64 {
	for w.ns_len > 0 && w.ns[w.ns_len - 1].depth == e {
		w.ns_len -= 1
		ungrab(walk_grab(w), w.ns[w.ns_len].uri.p, w.ns[w.ns_len].owned)
	}
	return #must_tail st_closed(p, end, e, w, s0, s1, s2, on)
}

// `p` is at the `/` of the `/>` that ends the start tag of the element with `e` open elements. The element is empty,
// so its value is a null.
@(private, enable_target_feature = STATE_FEATURES)
st_empty_done :: #force_no_inline proc "preserve/none" (p, end: [^]u8, e: u64, w: ^Walk($H, $LAX), s0, s1, s2: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> u64 {
	if w.tag_dtd {
		return #must_tail st_defaults(p, end, e, w, s0, s1, s2, on)
	}
	hs := hook.Regs{s0, s1, s2}
	if w.nattr > ATTR_SLOTS {
		table_free(w)
	}
	if w.tag_ns {
		if kind, d := tag_names(w, w.stack[e - 1].tag, p); kind != .None {
			return fault(w, hs, w.stack[e - 1].tag, kind, d)
		}
	}
	if x := emit(w, on, &hs, .Null, .Value, at(w, p), 0); x != .Next {
		return refused(w, hs, x, p[2:])
	}
	return #must_tail st_closed(p[2:], end, e, w, hs.a, hs.b, hs.c, on)
}

// An element with `e` open elements, itself included, ended with its last byte just before `p`. Hands the walk to the
// content of its parent, or to the epilog after the root.
@(private, enable_target_feature = STATE_FEATURES)
st_closed :: #force_no_inline proc "preserve/none" (p, end: [^]u8, e: u64, w: ^Walk($H, $LAX), s0, s1, s2: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> u64 {
	for w.ns_len > 0 && w.ns[w.ns_len - 1].depth == e {
		if w.ns[w.ns_len - 1].owned != 0 {
			return #must_tail st_unbind(p, end, e, w, s0, s1, s2, on)
		}
		w.ns_len -= 1
	}
	if e == 1 {
		return #must_tail st_epilog(p, end, e, w, s0, s1, s2, on)
	}
	when H != hook.No_Hooks || LAX {
		f := &w.stack[e - 2]
		f.text_lo = at(w, p)
		when H != hook.No_Hooks {
			f.flags -= {.Seen, .Decode, .Chars, .Dtd}
			f.flags += {.Prev}
		}
	}
	return #must_tail st_content(p, end, e - 1, w, s0, s1, s2, on)
}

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
		tq, ok := text_short(q, end)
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
@(private, enable_target_feature = STATE_FEATURES)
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
@(private, enable_target_feature = STATE_FEATURES)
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
@(private, cold)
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
@(private, enable_target_feature = STATE_FEATURES)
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

@(private, enable_target_feature = STATE_FEATURES)
st_end_after :: #force_inline proc "contextless" (p, end: [^]u8, n: int) -> [^]u8 #no_bounds_check {
	q := p[2 + n:]
	if q < end && q[0] == '>' {
		return q[1:]
	}
	return kernel.skip_ws(q, end)[1:]
}

@(private, cold, enable_target_feature = STATE_FEATURES)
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

@(private, enable_target_feature = STATE_FEATURES)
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
