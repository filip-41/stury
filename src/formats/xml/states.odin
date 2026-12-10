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
			aq, ok := v[1:], false
			if intrinsics.expect(!w.xml_11, true) {
				aq, ok = attr_short(v[1:], end, '"')
			}
			r = {q = aq} if ok else run(w, aq, end, .Attr, '"')
		case '\'':
			aq, ok := v[1:], false
			if intrinsics.expect(!w.xml_11, true) {
				aq, ok = attr_short(v[1:], end, '\'')
			}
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
@(private = "file")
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
@(private = "file", cold)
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
	cap := w.table_cap
	if w.nattr * 2 >= cap {
		if cap > u64(max(int) / (2 * size_of(Name_Ref))) {
			return NO_MEMORY
		}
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

// Puts a name in `table` of capacity `cap`. Returns false when it is already there.
@(private = "file")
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
@(private = "file", enable_target_feature = STATE_FEATURES)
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
@(private = "file", cold, enable_target_feature = STATE_FEATURES)
st_unbind :: #force_no_inline proc "preserve/none" (p, end: [^]u8, e: u64, w: ^Walk($H, $LAX), s0, s1, s2: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> u64 {
	for w.ns_len > 0 && w.ns[w.ns_len - 1].depth == e {
		w.ns_len -= 1
		ungrab(walk_grab(w), w.ns[w.ns_len].uri.p, w.ns[w.ns_len].owned)
	}
	return #must_tail st_closed(p, end, e, w, s0, s1, s2, on)
}

// `p` is at the `/` of the `/>` that ends the start tag of the element with `e` open elements. The element is empty,
// so its value is a null.
@(private = "file", enable_target_feature = STATE_FEATURES)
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
