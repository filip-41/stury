package toml

import "base:runtime"
import base_sort "stury:lib/base/sort"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// Member, dotted-key table, inline container (`[...]`, `{...}`), and child collection helpers for `toml.write`.

// An open dotted-key table walked iteratively by `put_member`.
@(private = "file")
Dotted_Frame :: struct {
	lo, cur, hi: int,
	dots_len:    int,
}

@(private)
Inline_Frame :: struct {
	lo, cur, hi: int,
	node:        tape.Node_Index,
	last:        tape.Node_Index, // the element of a broken array written last, whose comma and comment are still to come
	level:       int, // the indent of the line the container opens on
	object:      bool,
	first:       bool,
	broken:      bool, // an array with comments, one element a line
	dotted:      bool, // the members of a table of dotted keys, written in the table around it
	dots_len:    int, // the length of `Writing.dots` before its key
	// The dotted keys around a container in braces or brackets, which are its line's and not its members', while it is
	// open.
	outer:       [dynamic]u8,
}

// Opens the children of container `at` as written (`.Group`), refusing partial containers.
@(private)
open_children :: proc(t: ^Writing, at: tape.Node_Index) -> (c: tape.Children, ok: bool) {
	if t.w.nodes[at].kind >= .Array && t.w.nodes[at].spelling & tape.CONTAINER_PARTIAL != 0 {
		t.w.err = write.Refused{at, .Partial}
		return {}, false
	}
	p: tape.Presence
	aerr: runtime.Allocator_Error
	c, p, aerr = tape.children(t.w.reader, at, t.w.allocator, .Group)
	if aerr != nil {
		t.w.err = aerr
		return {}, false
	}
	if p != .Found {
		tape.destroy_children(&c)
		if p == .Not_Loaded {
			t.w.err = write.Refused{at, .Partial}
		} else {
			t.w.err = write.Refused{at, .Malformed}
		}
		return {}, false
	}
	return c, true
}

// Whether the array at `at` holds objects and nothing else, at least one.
@(private)
all_tables :: proc(t: ^Writing, at: tape.Node_Index) -> bool #no_bounds_check {
	n := &t.w.nodes[at]
	if t.toml && n.spelling & tape.CONTAINER_PARTIAL == 0 {
		end := at + tape.Node_Index(n.n)
		if at + 1 >= end {
			return false
		}
		for e := at + 1; e < end; e = tape.node_after(t.w.doc, e) {
			if t.w.nodes[e].kind != .Object {
				return false
			}
		}
		return true
	}
	c, ok_c := open_children(t, at)
	if !ok_c {
		return false
	}
	defer tape.destroy_children(&c)
	any := false
	for {
		_, value, p := tape.next_child(t.w.reader, &c, .Group)
		if p != .Found {
			return any
		}
		if t.w.nodes[value].kind != .Object {
			return false
		}
		any = true
	}
}

// Whether the value at `at` is written under a table header (non-flow/non-dotted object or non-flow array of tables).
@(private)
is_header_table :: proc(t: ^Writing, at: tape.Node_Index) -> (header, ok: bool) {
	kind := t.w.nodes[at].kind
	if kind < .Array {
		return false, true
	}
	st := tape.style(t.w.doc, at) if t.styled else .None
	if kind == .Object && st != .Flow && st != .Dotted {
		return true, true
	}
	if kind == .Array && st != .Flow && all_tables(t, at) {
		return true, true
	}
	return false, t.w.err == nil
}

// Whether every member of the table at `at` is itself written under a header, so that a header of the table says
// nothing its subtables' do not.
@(private)
only_tables :: proc(t: ^Writing, at: tape.Node_Index) -> bool {
	lo, hi, ok := collect(t, at, false)
	if !ok {
		return false
	}
	defer release(t, lo)
	for m in t.members[lo:hi] {
		header, hok := is_header_table(t, m.value)
		if !hok || !header {
			return false
		}
	}
	return true
}

// Appends the children of the container at `at` to `members`, `lo` to `hi`, and under `sort_keys` orders those of an
// object by their keys' texts, which it holds as copies. Refuses duplicate keys in non-TOML objects.
@(private)
collect :: proc(t: ^Writing, at: tape.Node_Index, object: bool) -> (lo, hi: int, ok: bool) #no_bounds_check {
	lo = len(t.members)
	if t.toml && t.w.nodes[at].spelling & tape.CONTAINER_PARTIAL == 0 {
		end := at + tape.Node_Index(t.w.nodes[at].n)
		if t.w.nodes[at].kind == .Object {
			for k := at + 1; k < end; {
				key := k
				val := tape.node_after(t.w.doc, key)
				k = tape.node_after(t.w.doc, val)
				if !push_val(t, &t.members, Member{key = key, value = val}) {
					return lo, lo, false
				}
			}
		} else {
			for e := at + 1; e < end; e = tape.node_after(t.w.doc, e) {
				if !push_val(t, &t.members, Member{key = tape.NO_NODE, value = e}) {
					return lo, lo, false
				}
			}
		}
	} else {
		c, ok_c := open_children(t, at)
		if !ok_c {
			return lo, lo, false
		}
		defer tape.destroy_children(&c)
		for {
			key, value, p := tape.next_child(t.w.reader, &c, .Group)
			if p != .Found {
				break
			}
			if !push_val(t, &t.members, Member{key = key, value = value}) {
				return lo, lo, false
			}
		}
	}
	hi = len(t.members)
	if object && t.sort {
		key_buf := &t.w.key_buf
		clear(key_buf)
		buf_refs: [dynamic][3]int
		buf_refs.allocator = t.w.allocator
		defer delete(buf_refs)
		for &m, idx in t.members[lo:hi] {
			if m.key == tape.NO_NODE || t.w.nodes[m.key].kind > .Plain {
				refuse(t, m.key if m.key != tape.NO_NODE else at)
				return lo, hi, false
			}
			s, good := write.text_of(&t.w, m.key)
			if !good {
				return lo, hi, false
			}
			if write.in_scratch(&t.w, s) {
				off := len(key_buf)
				if !push_slice(t, key_buf, transmute([]u8)s) || !push_val(t, &buf_refs, [3]int{lo + idx, off, len(s)}) {
					return lo, hi, false
				}
			} else {
				m.name = s
			}
		}
		for r in buf_refs {
			t.members[r[0]].name = string(key_buf^[r[1]:][:r[2]])
		}
		base_sort.stable_by(t.members[lo:hi], proc(a, b: Member) -> bool {return a.name < b.name})
		if !t.toml {
			for i in lo + 1 ..< hi {
				if t.members[i].name == t.members[i - 1].name {
					refuse(t, t.members[i].key)
					return lo, hi, false
				}
			}
		}
	} else if object && !t.toml && hi - lo > 1 && !check_no_dups(t, at, lo, hi) {
		return lo, hi, false
	}
	return lo, hi, true
}

// Drops the members from `lo` on.
@(private)
release :: proc(t: ^Writing, lo: int) {
	resize(&t.members, lo)
}

// Writes member `m` of a table as a line at indent `level`: its comments, its key, its value in line, or for a table of
// dotted keys each of its members iteratively on a heap stack so deep dotted keys never recurse on the call stack.
@(private)
put_member :: proc(t: ^Writing, m: Member, level: int) -> bool {
	if is_dotted(t, m.value) {
		return put_dotted_member(t, m, level)
	}
	put_comments(t, m.value, .Comment, level)
	put_indent(t, level)
	if len(t.dots) > 0 {
		write.put(t.out, t.dots[:])
	}
	if !spell_key(t, m.key) {
		return false
	}
	write.put(t.out, t.key)
	put_str(t, " = ")
	// A scalar opens no container, so it takes no walk of its own.
	if !(put_scalar(t, m.value) if t.w.nodes[m.value].kind < .Array else put_inline(t, m.value, level)) {
		return false
	}
	put_tail(t, m.value)
	write.put_byte(t.out, '\n')
	t.wrote = true
	return true
}

// Writes a dotted-key table member `m` iteratively on a heap stack so deep dotted keys never recurse on the call stack.
@(private = "file")
put_dotted_member :: proc(t: ^Writing, m: Member, level: int) -> bool {
	dstack: [dynamic]Dotted_Frame
	dstack.allocator = t.w.allocator
	dots_base, members_base := len(t.dots), len(t.members)
	defer {
		delete(dstack)
		release(t, members_base)
		resize(&t.dots, dots_base)
	}
	cur := m
	for {
		if !spell_key(t, cur.key) {
			return false
		}
		put_comments(t, cur.value, .Comment, level)
		skip_comment_kinds(t, cur.value, {.Comment_Inline, .Comment_Foot})
		dots_len := len(t.dots)
		if !push_slice(t, &t.dots, t.key) || !push_val(t, &t.dots, u8('.')) {
			return false
		}
		lo, hi, ok := collect(t, cur.value, true)
		if !ok || !push_val(t, &dstack, Dotted_Frame{lo = lo, cur = lo, hi = hi, dots_len = dots_len}) {
			return false
		}
		for len(dstack) > 0 {
			f := &dstack[len(dstack) - 1]
			if f.cur == f.hi {
				resize(&t.dots, f.dots_len)
				release(t, f.lo)
				pop(&dstack)
				continue
			}
			inner := t.members[f.cur]
			f.cur += 1
			deferred, listed := defer_table(t, inner)
			if !listed {
				return false
			}
			if deferred {
				continue
			}
			if is_dotted(t, inner.value) {
				cur = inner
				break
			}
			if !put_member(t, inner, level) {
				return false
			}
		}
		if len(dstack) == 0 {
			return true
		}
	}
}

// Writes the value at `at` in line: a scalar, a table in braces or an array in brackets, reusing `t.inline_stack`.
@(private = "file")
put_inline :: proc(t: ^Writing, at: tape.Node_Index, level: int) -> bool #no_bounds_check {
	// Fast path for flat inline arrays of scalars (e.g. `dependencies = ["a", "b"]`) with no comments/dotted prefix.
	if t.toml && !t.sort && !t.comments && !t.has_fact_tags && .Held not_in t.w.doc.flags && len(t.dots) == 0 && t.out.buf != nil && t.w.nodes[at].kind == .Array && t.w.nodes[at].spelling & tape.CONTAINER_PARTIAL == 0 && is_flat_array(t.w.doc, t.w.nodes, at) {
		oom_buf: [WRITE_SLOP]u8 = ---
		oom := &oom_buf[0]
		buf, p, limit := write.fast_buf_reload(t.out, oom)
		ok: bool
		buf, p, _, ok = put_flat_array_fast(t, t.out, oom, t.w.doc, t.w.nodes, raw_data(t.w.doc.src), at, buf, p, limit)
		write.fast_buf_sync(t.out, buf, p)
		return ok
	}

	stack := &t.inline_stack
	stack_base := len(stack^)
	base := len(t.members)
	defer {
		release(t, base)
		for f in stack^[stack_base:] {
			delete(f.outer)
		}
		resize(stack, stack_base)
	}
	next := at
	for {
		kind := t.w.nodes[next].kind
		inside, in_broken := level, false
		if len(stack^) > stack_base {
			up := stack^[len(stack^) - 1]
			in_broken = up.broken
			inside = up.level + 1 if in_broken else up.level
		}
		if next != at && !in_broken {
			skip_comments(t, next)
		}
		if kind >= .Array {
			lo, hi, ok := collect(t, next, kind == .Object)
			if !ok {
				return false
			}
			// A table in braces holds a comment between its members in a text of TOML 1.1, which has a line for each.
			broken := (kind == .Array || kind == .Object && t.v11) && has_notes(t, next, lo, hi)
			frame := Inline_Frame{lo = lo, cur = lo, hi = hi, node = next, last = tape.NO_NODE, level = inside, object = kind == .Object, first = true, broken = broken}
			if !push_val(t, stack, frame) {
				return false
			}
			if len(t.dots) > 0 {
				stack^[len(stack^) - 1].outer = t.dots
				t.dots = make([dynamic]u8, t.w.allocator)
			}
			write.put_byte(t.out, '{' if kind == .Object else '[')
			if broken {
				write.put_byte(t.out, '\n')
			}
		} else if !put_scalar(t, next) {
			return false
		}
		// The next value of the innermost container that has one, or the end of the value.
		for {
			if len(stack^) == stack_base {
				return true
			}
			f := &stack^[len(stack^) - 1]
			if f.last != tape.NO_NODE {
				write.put_byte(t.out, ',')
				put_tail(t, f.last)
				write.put_byte(t.out, '\n')
				f.last = tape.NO_NODE
			}
			if f.cur == f.hi {
				if f.broken {
					put_comments(t, f.node, .Comment_Foot, f.level + 1)
					put_indent(t, f.level)
				} else if t.comments {
					skip_comment_kinds(t, f.node, {.Comment_Foot})
				}
				if f.dotted {
					resize(&t.dots, f.dots_len)
				} else {
					write.put_byte(t.out, '}' if f.object else ']')
					if f.outer != nil {
						delete(t.dots)
						t.dots = f.outer
					}
				}
				release(t, f.lo)
				pop(stack)
				continue
			}
			m := t.members[f.cur]
			f.cur += 1
			if f.broken {
				put_comments(t, m.value, .Comment, f.level + 1)
				put_indent(t, f.level + 1)
				f.last = m.value
			} else if !f.first {
				put_str(t, ", ")
			}
			f.first = false
			if f.object {
				if !spell_key(t, m.key) {
					return false
				}
				if is_dotted(t, m.value) {
					// The members of a table of dotted keys stand in this one's, each under the key and a point.
					dots_len := len(t.dots)
					if !push_slice(t, &t.dots, t.key) || !push_val(t, &t.dots, u8('.')) {
						return false
					}
					lo, hi, ok := collect(t, m.value, true)
					if !ok || !push_val(t, stack, Inline_Frame{lo = lo, cur = lo, hi = hi, node = m.value, last = tape.NO_NODE, level = f.level, object = true, first = true, dotted = true, dots_len = dots_len}) {
						return false
					}
					// The separator before the first of them is written, so each after it takes its own.
					continue
				}
				if len(t.dots) > 0 {
					write.put(t.out, t.dots[:])
				}
				write.put(t.out, t.key)
				put_str(t, " = ")
			}
			next = m.value
			break
		}
	}
}

// Whether the object at `at` is written as dotted keys: it was, and it holds more than itself.
@(private = "file")
is_dotted :: proc(t: ^Writing, at: tape.Node_Index) -> bool {
	return t.styled && t.w.nodes[at].kind == .Object && t.w.nodes[at].n > 1 && tape.style(t.w.doc, at) == .Dotted
}
