package css

import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Selector evaluation over the open-element frame stack. Each complex selector is evaluated
// iteratively from its last compound leftward using `m.choices` for `.Descendant`/`.Subsequent` backtracking.
// Syntax nesting is bounded by `MAX_NESTING` (32), and cumulative recursion across complex selectors and nested
// `:is`/`:where`/`:not`/`:has`/`:nth-child(of S)` is bounded by `MAX_COMPOUNDS` (256) via `m.match_depth`.

@(private)
match_list :: proc(m: ^Matcher, list: Run, f: i32, anchor: i32) -> bool {
	for c in m.sel.complexes[list.lo:][:list.n] {
		if match_at(m, c, int(c.compounds.n) - 1, f, anchor) {
			return true
		}
		if m.err != nil {
			return false
		}
	}
	return false
}

@(private = "file")
is_anchor :: #force_inline proc "contextless" (m: ^Matcher, g, anchor: i32) -> bool {
	return anchor >= 0 && m.frames[g].parent == m.frames[anchor].parent && m.frames[g].index == m.frames[anchor].index
}

// Whether compound `start_j` of `c` matches frame `start_f` and what stands left of it matches the frames its
// combinators reach. `anchor` is the frame of the element `:has` tests, which the first compound of a relative
// selector relates to, or -1.
@(private = "file")
match_at :: proc(m: ^Matcher, c: Complex, start_j: int, start_f: i32, anchor: i32) -> bool {
	if m.err != nil {
		return false
	}
	if m.match_depth >= MAX_COMPOUNDS {
		m.err = tape.Exceeded{at = tape.NO_BYTE, kind = .Depth}
		return false
	}
	m.match_depth += 1
	defer m.match_depth -= 1

	choice_base := -1
	frame_base := -1
	defer if choice_base >= 0 {
		shrink_to(&m.choices, choice_base)
	}
	defer if frame_base >= 0 {
		shrink_to(&m.frames, frame_base)
	}

	j, f := start_j, start_f
	for {
		if !take_step(m) {
			return false
		}
		compound := m.sel.compounds[int(c.compounds.lo) + j]
		matched := true
		for &t in m.sel.tests[compound.tests.lo:][:compound.tests.n] {
			if !test(m, &t, f) {
				if m.err != nil {
					return false
				}
				matched = false
				break
			}
		}
		if matched {
			if j == 0 && !c.relative {
				return true
			}
			switch compound.combinator {
			case .Child:
				parent := m.frames[f].parent
				if parent >= 0 {
					if j == 0 {
						if is_anchor(m, parent, anchor) {
							return true
						}
					} else {
						// Post-match dominance for `.Subsequent` (oldest -> newest in `match_backtrack`).
						if choice_base >= 0 && len(m.choices) > choice_base {
							if ch := &m.choices[len(m.choices) - 1]; int(ch.j) == j && ch.next_up < 0 {
								pop(&m.choices)
							}
						}
						j -= 1
						f = parent
						continue
					}
				}
			case .Descendant:
				up := m.frames[f].parent
				if j == 0 {
					for ; up >= 0; up = m.frames[up].parent {
						if is_anchor(m, up, anchor) {
							return true
						}
					}
				} else if up >= 0 {
					if next_up := m.frames[up].parent; next_up >= 0 {
						if choice_base >= 0 && len(m.choices) > choice_base {
							if ch := &m.choices[len(m.choices) - 1]; int(ch.j) == j {
								// Overwrite superseded `.Descendant` / `.Subsequent` choice in place (no pop/append).
								ch.frame_mark = i32(len(m.frames))
								ch.next_up = next_up
								ch.j = u16(j - 1)
								j -= 1
								f = up
								continue
							}
						}
						if choice_base < 0 {
							choice_base = len(m.choices)
						}
						if _, err := append(&m.choices, Match_Choice{frame_mark = i32(len(m.frames)), next_up = next_up, j = u16(j - 1)}); err != nil {
							m.err = err
							return false
						}
					} else if choice_base >= 0 && len(m.choices) > choice_base {
						if ch := &m.choices[len(m.choices) - 1]; int(ch.j) == j {
							pop(&m.choices)
						}
					}
					j -= 1
					f = up
					continue
				}
			case .Next:
				at := m.frames[f]
				if at.index > 1 {
					if j == 0 {
						if anchor >= 0 && at.parent == m.frames[anchor].parent && at.index - 1 == m.frames[anchor].index {
							return true
						}
					} else {
						before: Frame
						if at.prev_key != tape.NO_NODE {
							before = {
								key        = at.prev_key,
								value      = at.prev_value,
								prev_key   = tape.NO_NODE,
								prev_value = tape.NO_NODE,
								parent     = at.parent,
								index      = at.index - 1,
								depth      = at.depth,
							}
						} else {
							before = find_prev_sibling(m, at)
							if m.err != nil {
								return false
							}
						}
						if before.index > 0 {
							if frame_base < 0 {
								frame_base = len(m.frames)
							}
							if !push_frame(m, before) {
								return false
							}
							j -= 1
							f = i32(len(m.frames) - 1)
							continue
						}
					}
				}
			case .Subsequent:
				at := m.frames[f]
				if at.index > 1 {
					if j == 0 {
						if anchor >= 0 && at.parent == m.frames[anchor].parent && m.frames[anchor].index < at.index {
							return true
						}
					} else {
						if choice_base < 0 {
							choice_base = len(m.choices)
						}
						if frame_base < 0 {
							frame_base = len(m.frames)
						}
						ch := Match_Choice {
							it         = children_at(m.doc, parent_node(m, at)),
							prev_key   = tape.NO_NODE,
							prev_value = tape.NO_NODE,
							frame_mark = i32(len(m.frames)),
							next_up    = -1,
							parent     = at.parent,
							at_index   = at.index,
							depth      = at.depth,
							j          = u16(j - 1),
						}
						if _, err := append(&m.choices, ch); err != nil {
							m.err = err
							return false
						}
					}
				}
			}
		}

		if choice_base < 0 || len(m.choices) == choice_base {
			return false
		}
		nf, nj, ok := match_backtrack(m, choice_base)
		if !ok {
			return false
		}
		f, j = nf, nj
	}
}

// Fallback for chained `+` (`a + b + c`) where `at` is a temporary sibling frame without a cached predecessor.
@(private = "file", cold)
find_prev_sibling :: #force_no_inline proc(m: ^Matcher, at: Frame) -> Frame {
	it := children_at(m.doc, parent_node(m, at))
	before := Frame{prev_key = tape.NO_NODE, prev_value = tape.NO_NODE, parent = at.parent, depth = at.depth}
	prev_k, prev_v := tape.NO_NODE, tape.NO_NODE
	for g in next_element(m.doc, &it) {
		if !take_step(m) {
			return {}
		}
		if before.index + 1 == at.index {
			break
		}
		before = {key = g.key, value = g.value, prev_key = prev_k, prev_value = prev_v, parent = at.parent, index = before.index + 1, depth = at.depth}
		prev_k, prev_v = g.key, g.value
	}
	return before
}

// Pops or advances the most recent `.Descendant` or `.Subsequent` choice in `m.choices[choice_base:]`.
@(private = "file")
match_backtrack :: #force_no_inline proc(m: ^Matcher, choice_base: int) -> (f: i32, j: int, ok: bool) {
	for len(m.choices) > choice_base {
		ch := &m.choices[len(m.choices) - 1]
		shrink_to(&m.frames, int(ch.frame_mark))
		if ch.next_up >= 0 {
			f = ch.next_up
			j = int(ch.j)
			if next_up := m.frames[f].parent; next_up >= 0 {
				ch.next_up = next_up
			} else {
				pop(&m.choices)
			}
			return f, j, true
		}
		if ch.cur_index + 1 >= ch.at_index {
			pop(&m.choices)
			continue
		}
		g, more := next_element(m.doc, &ch.it)
		if !more {
			pop(&m.choices)
			continue
		}
		if !take_step(m) {
			return -1, 0, false
		}
		ch.cur_index += 1
		sib := Frame {
			key        = g.key,
			value      = g.value,
			prev_key   = ch.prev_key,
			prev_value = ch.prev_value,
			parent     = ch.parent,
			index      = ch.cur_index,
			depth      = ch.depth,
		}
		ch.prev_key, ch.prev_value = g.key, g.value
		if !push_frame(m, sib) {
			return -1, 0, false
		}
		f = i32(len(m.frames) - 1)
		j = int(ch.j)
		if ch.cur_index + 1 >= ch.at_index {
			pop(&m.choices)
		}
		return f, j, true
	}
	return -1, 0, false
}

@(private)
resolve_selector_ns :: proc "contextless" (prefix: string) -> (uri: string, ok: bool) {
	switch prefix {
	case "xml":   return tape.XML_NAMESPACE, true
	case "html":  return tape.KNOWN_NAMESPACES[.Html], true
	case "svg":   return tape.KNOWN_NAMESPACES[.Svg], true
	case "math":  return tape.KNOWN_NAMESPACES[.Mathml], true
	case "xlink": return tape.XLINK_NAMESPACE, true
	}
	return "", false
}

@(private = "file")
test :: proc(m: ^Matcher, t: ^Test, f: i32) -> bool {
	if t.kind == .Type {
		at := m.frames[f]
		tok := m.doc.nodes[at.key]
		if s, ok := node_string_plain(m, tok); ok {
			return type_named(m, t, tok, s, at)
		}
		return type_named_slow(m, t, tok, at)
	}
	#partial switch t.kind {
	case .Attribute:
		return attribute(m, t^, f)
	case .Is:
		return match_list(m, t.list, f, -1)
	case .Not:
		ok := match_list(m, t.list, f, -1)
		return !ok && m.err == nil
	case .Has:
		return has(m, t.list, f)
	case .Root:
		at := m.frames[f]
		if at.parent >= 0 || at.index != 1 {
			return false
		}
		it := children_from(m.doc, tape.ROOT, at.value)
		_, more := next_element(m.doc, &it)
		return !more
	case .Empty:
		return is_empty(m, m.doc.nodes[m.frames[f].value])
	case .Nth:
		return nth(t.payload.nth.a, t.payload.nth.b, position(m, t^, f))
	case .Type_Ns:
		return match_type_ns(m, t, m.frames[f])
	case .Attribute_Ns:
		return attribute_ns(m, t^, f)
	}
	return false
}

@(private = "file", cold)
match_type_ns :: #force_no_inline proc(m: ^Matcher, t: ^Test, at: Frame) -> bool {
	tok := m.doc.nodes[at.key]
	buf: [64]u8 = ---
	s, ok := read_node_string(m, tok, buf[:])
	if !ok {
		return false
	}
	epfx, elocal := tape.split_qname(s)
	if t.payload.named.name.n > 0 {
		want := text(m, t.payload.named.name)
		if elocal != want && !(m.opts.fold && spell.ascii_eq_fold(elocal, want) && frame_known_ns(m, at) == 0) {
			return false
		}
	}
	if .Ns_Any in t.flags {
		return true
	}
	if .Ns_None in t.flags {
		if .Namespace in m.doc.present {
			uri, p := tape.namespace(m.doc, at.value)
			return p != .Found || len(uri) == 0
		}
		return len(epfx) == 0
	}
	want_pfx := text(m, t.list)
	if want_uri, has_uri := resolve_selector_ns(want_pfx); has_uri && .Namespace in m.doc.present {
		if uri, p := tape.namespace(m.doc, at.value); p == .Found {
			return uri == want_uri
		}
	}
	return len(epfx) > 0 && epfx == want_pfx
}

// Whether the plain element name `s`, the text of `tok`, is the name of `.Type` test `t`: its length, then its first
// eight bytes as one word when they lie inside the source, and the rest. Under `opts.fold`, an exact match succeeds
// in every namespace, and a case-folded match succeeds only in HTML (non-foreign) elements.
@(private = "file")
type_named :: #force_inline proc(m: ^Matcher, t: ^Test, tok: tape.Token, s: string, at: Frame) -> bool #no_bounds_check {
	when ODIN_ENDIAN != .Little {
		#panic("type_named assumes a little-endian word")
	}
	name := t.payload.named.name
	if len(s) != int(name.n) {
		return false
	}
	exact: bool
	if tok.lo + 8 > u64(len(m.doc.src)) {
		exact = s == text(m, name)
	} else {
		mask := ~u64(0) if name.n >= 8 else 1 << (8 * u64(name.n)) - 1
		exact = (kernel.load8(raw_data(m.doc.src[tok.lo:])) ~ t.payload.named.word) & mask == 0 && (name.n <= 8 || s[8:] == text(m, name)[8:])
	}
	if exact {
		return true
	}
	return m.opts.fold && spell.ascii_eq_fold(s, text(m, name)) && frame_known_ns(m, at) == 0
}

@(private = "file", cold)
type_named_slow :: #force_no_inline proc(m: ^Matcher, t: ^Test, tok: tape.Token, at: Frame) -> bool {
	buf: [64]u8 = ---
	s := node_string(m, tok, buf[:])
	if m.err != nil {
		return false
	}
	want := text(m, t.payload.named.name)
	return s == want || (m.opts.fold && spell.ascii_eq_fold(s, want) && frame_known_ns(m, at) == 0)
}

// Whether the element whose value is `v` holds no child element and no text.
@(private = "file")
is_empty :: #force_no_inline proc(m: ^Matcher, v: tape.Node) -> bool {
	#partial switch v.kind {
	case .Null:
		return true
	case .Object:
		return v.n <= 1
	case .String, .Plain:
		if v.spelling & tape.SPELLING_DECODE == 0 {
			return v.n == 0
		}
		buf: [256]u8 = ---
		s := node_string(m, v, buf[:])
		return m.err == nil && len(s) == 0
	}
	return false
}

// The position of frame `f`'s element among its siblings as `:nth` test `t` counts them, from 1: from the first or
// the last, among those of its name or those that match `t.list`. An element `t.list` does not match has none (0). The
// count stops past `b` when no larger position can match.
@(private = "file")
position :: #force_no_inline proc(m: ^Matcher, t: Test, f: i32) -> i64 {
	a, b := t.payload.nth.a, t.payload.nth.b
	if a <= 0 && b <= 0 {
		return 0
	}
	at := m.frames[f]
	last := .Last in t.flags
	of_type := .Of_Type in t.flags
	if !last && !of_type && t.list.n == 0 {
		return i64(at.index)
	}
	if t.list.n > 0 && !match_list(m, t.list, f, -1) {
		return 0
	}
	parent := parent_node(m, at)
	p := i64(1)
	if last && !of_type && t.list.n == 0 {
		it := children_from(m.doc, parent, at.value)
		for _ in next_element(m.doc, &it) {
			if !take_step(m) {
				return 0
			}
			p += 1
			if a <= 0 && p > b {
				break
			}
		}
		return p
	}
	it := children_from(m.doc, parent, at.value) if last else children_at(m.doc, parent)
	index := at.index if last else u32(0)
	prev_k := at.key if last else tape.NO_NODE
	prev_v := at.value if last else tape.NO_NODE
	for g in next_element(m.doc, &it) {
		if !take_step(m) {
			return 0
		}
		index += 1
		if !last && index == at.index {
			break
		}
		sib := Frame{key = g.key, value = g.value, prev_key = prev_k, prev_value = prev_v, parent = at.parent, index = index, depth = at.depth}
		prev_k, prev_v = g.key, g.value
		if of_type && !same_element_type(m, at, sib) {
			if m.err != nil {
				return 0
			}
			continue
		}
		if t.list.n > 0 {
			n := len(m.frames)
			if !push_frame(m, sib) {
				return 0
			}
			ok := match_list(m, t.list, i32(n), -1)
			shrink_to(&m.frames, n)
			if !ok {
				if m.err != nil {
					return 0
				}
				continue
			}
		}
		p += 1
		if a <= 0 && p > b {
			break
		}
	}
	return p
}

// Whether a relative selector of `list` matches from frame `f`'s element: an element of its subtree (or a direct child
// for 1-compound `>`), or for one that starts with `+` or `~`, a following sibling or an element of their subtrees.
@(private = "file")
has :: #force_no_inline proc(m: ^Matcher, list: Run, f: i32) -> bool {
	at := m.frames[f]
	for c in m.sel.complexes[list.lo:][:list.n] {
		first_comb := m.sel.compounds[c.compounds.lo].combinator
		switch first_comb {
		case .Child:
			if c.compounds.n == 1 {
				if m.doc.nodes[at.value].kind != .Object {
					continue
				}
				it := children_at(m.doc, at.value)
				index := u32(0)
				prev_k, prev_v := tape.NO_NODE, tape.NO_NODE
				for g in next_element(m.doc, &it) {
					if !take_step(m) {
						return false
					}
					index += 1
					n := len(m.frames)
					push_frame(m, {key = g.key, value = g.value, prev_key = prev_k, prev_value = prev_v, parent = f, index = index, depth = at.depth + 1}) or_return
					prev_k, prev_v = g.key, g.value
					ok := match_at(m, c, 0, i32(n), f)
					shrink_to(&m.frames, n)
					if ok {
						return true
					}
					if m.err != nil {
						return false
					}
				}
				continue
			}
			if subtree_matches(m, c, f, f) {
				return true
			}
		case .Descendant:
			if subtree_matches(m, c, f, f) {
				return true
			}
		case .Next, .Subsequent:
			need_subtree := false
			for k in 1 ..< int(c.compounds.n) {
				if m.sel.compounds[int(c.compounds.lo) + k].combinator <= .Child {
					need_subtree = true
					break
				}
			}
			// For `+`, only break after the first following sibling when every subsequent compound stays inside it.
			stop_after_first := first_comb == .Next && (c.compounds.n == 1 || m.sel.compounds[c.compounds.lo + 1].combinator <= .Child)
			check_first_next := first_comb == .Next && !stop_after_first
			it := children_from(m.doc, parent_node(m, at), at.value)
			index := at.index
			prev_k, prev_v := at.key, at.value
			for g in next_element(m.doc, &it) {
				if !take_step(m) {
					return false
				}
				index += 1
				n := len(m.frames)
				push_frame(m, {key = g.key, value = g.value, prev_key = prev_k, prev_value = prev_v, parent = at.parent, index = index, depth = at.depth}) or_return
				prev_k, prev_v = g.key, g.value
				if check_first_next {
					check_first_next = false
					if !match_at(m, c, 0, i32(n), f) {
						shrink_to(&m.frames, n)
						break
					}
				}
				ok := match_at(m, c, int(c.compounds.n) - 1, i32(n), f) || (need_subtree && m.err == nil && subtree_matches(m, c, i32(n), f))
				shrink_to(&m.frames, n)
				if ok {
					return true
				}
				if m.err != nil {
					return false
				}
				if stop_after_first {
					break
				}
			}
		}
		if m.err != nil {
			return false
		}
	}
	return false
}

// Whether relative selector `c` matches an element in the subtree of frame `g`'s element, walked past the levels
// open now.
@(private = "file")
subtree_matches :: proc(m: ^Matcher, c: Complex, g: i32, anchor: i32) -> bool {
	if m.doc.nodes[m.frames[g].value].kind != .Object {
		return false
	}
	base, frames := len(m.levels), len(m.frames)
	if !open_level(m, m.frames[g].value, g) {
		return false
	}
	found := false
	for d in walk_next(m, base) {
		if match_at(m, c, int(c.compounds.n) - 1, d, anchor) {
			found = true
			break
		}
		if m.err != nil {
			break
		}
	}
	shrink_to(&m.levels, base)
	shrink_to(&m.frames, frames)
	return found
}
