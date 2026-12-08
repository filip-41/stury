#+private
package regex

// Group references and calls, read with the pattern and resolved once all of it is read.

import "core:slice"
import "core:strings"

// Resolves a named backref or condition against groups defined so far. Oniguruma requires a prior
// definition at parse time; `.Cond` snapshots these groups, while `.Backref` adds later ones in `resolve_refs`.
@(private = "file")
resolve_name :: proc(p: ^Parser, n: ^Node) -> bool {
	for g in 1 ..< len(p.names) {
		if p.names[g] == n.name && !gate_append(&n.refs, g) {
			fail(p, MEMORY_ERROR)
			return false
		}
	}
	if len(n.refs) == 0 {
		fail(p, strings.concatenate({"undefined name <", n.name, "> reference"}))
		return false
	}
	return true
}

// A backreference or condition, checked once every group is known (`resolve_refs`). A backreference within a
// group it names is marked, as Oniguruma's parser marks one to a group not yet closed.
add_ref :: proc(p: ^Parser, n: ^Node) {
	for g in n.refs {
		n.recursion ||= slice.contains(p.open[:], g)
	}
	append(&p.refs, n)
}

// Validates numbered backreferences and conditions once every group is known, resolves ECMA named
// backreferences and later Oniguruma multiplex backref groups, and marks every referenced group.
resolve_refs :: proc(p: ^Parser, referenced: []bool) {
	for n in p.refs {
		if !gate_ok() { fail(p, MEMORY_ERROR); return }
		if n.name == "" {
			if g := n.refs[0]; g <= 0 || g >= len(p.names) {
				fail(p, "invalid backref number/name")
				return
			}
		} else if p.flags.ecma {
			g, found := slice.linear_search(p.names[1:], n.name)
			if !found {
				fail(p, "invalid named reference")
				return
			}
			if !gate_append(&n.refs, g + 1) { fail(p, MEMORY_ERROR); return }
		} else if n.kind == .Backref {
			for g in n.refs[len(n.refs) - 1] + 1 ..< len(p.names) {
				if p.names[g] == n.name && !gate_append(&n.refs, g) { fail(p, MEMORY_ERROR); return }
			}
		}
		for g in n.refs { referenced[g] = true }
	}
}

// Each call's group (check_call_reference). A call of the whole pattern puts it under a group 0 of its own.
resolve_calls :: proc(p: ^Parser) {
	for n in p.calls {
		g := n.group
		if g < 0 {
			for k in 1 ..< len(p.names) {
				if p.names[k] == n.name {
					if g >= 0 {
						fail(p, strings.concatenate({"multiplex definition name <", n.name, "> call"}))
						return
					}
					g = k
				}
			}
			if g < 0 {
				fail(p, strings.concatenate({"undefined name <", n.name, "> reference"}))
				return
			}
		} else if g >= len(p.names) {
			fail(p, strings.concatenate({"undefined group <", n.name, "> reference"}))
			return
		}
		if g == 0 && p.groups[0] == nil {
			if p.groups[0] = make_node(p, .Group); p.groups[0] == nil { return }
		}
		n.target = p.groups[g]
	}
}

// Resolves a signed (`-`/`+`) or absolute group number against `opened` groups; returns <= 0 on overflow/underflow.
relative_group :: proc "contextless" (opened: int, first: byte, num: int) -> int {
	switch first {
	case '-':
		return opened + 1 - num
	case '+':
		return opened + num if num <= int(max(i32)) - opened else -1
	}
	return num
}

// Resolves a numeric or signed relative group reference (`n`, `-n`, `+n`). `allow_zero` distinguishes
// calls (group 0 allowed; negative offset reports "undefined group") from backrefs and conditions (<= 0 invalid).
@(private = "file")
resolve_group_num :: proc(p: ^Parser, name: string, allow_zero: bool) -> (group: int, ok: bool) {
	sign := name[0] == '-' || name[0] == '+'
	j := int(sign)
	num, digits := number(name, &j, max(int))
	if digits == 0 || j < len(name) || sign && num == 0 {
		fail(p, strings.concatenate({"invalid group name <", name, ">"}))
		return
	}
	// A number past an i32 is too big. Where an int is 32 bits, a number held at the largest int is taken as one.
	if num > int(max(i32)) || size_of(int) < 8 && num == max(int) {
		fail(p, "too big number")
		return
	}
	group = relative_group(len(p.names) - 1, name[0], num)
	if allow_zero && group < 0 {
		fail(p, strings.concatenate({"undefined group <", name, "> reference"}))
		return
	}
	if !allow_zero && group <= 0 {
		fail(p, "invalid backref number/name")
		return
	}
	return group, true
}

// Reads a bracketed or quoted backref/condition target (`name`, `n`, `-n`, `+n`) up to `close`,
// populating `n.refs` (and `n.name` for a named target).
read_ref_target :: proc(p: ^Parser, n: ^Node, close: byte) -> bool {
	name := read_name(p, close) or_return
	switch name[0] {
	case '0' ..= '9', '-', '+':
		group := resolve_group_num(p, name, allow_zero = false) or_return
		if !gate_append(&n.refs, group) { fail(p, MEMORY_ERROR); return false }
	case:
		for r in name {
			if !is_word(r) {
				fail(p, strings.concatenate({"invalid char in group name <", name, ">"}))
				return false
			}
		}
		n.name = name
		return resolve_name(p, n)
	}
	return true
}

// At `<` or `'` after `\k`: `\k<name>`, `\k<n>`, `\k<-n>`, or `\k<+n>`.
parse_backref_name :: proc(p: ^Parser) -> ^Node {
	close: byte = '>' if peek(p) == '<' else '\''
	p.i += 1
	n := make_node(p, .Backref)
	if n == nil { return nil }
	n.fold = p.flags.fold
	if !read_ref_target(p, n, close) { return nil }
	add_ref(p, n)
	return n
}

// A call's name up to `close`, after `\g<`, `\g'` or `(?&`, or at the number of `(?1)`: a group by number, by
// number relative to the groups opened so far (`-1` the last, `+1` the next), or by name, read as Oniguruma's
// fetch_name reads one, with its messages. A name of odd characters is still a name, which no group has.
parse_call :: proc(p: ^Parser, close: rune) -> ^Node {
	start := p.i
	if at_end(p) || rune(peek(p)) == close { return fail(p, "group name is empty") }
	c := next_rune(p)
	numeric, sign := c >= '0' && c <= '9', c == '-' || c == '+'
	if !numeric && !sign && !is_word(c) { return refuse_name(p, start, close, "invalid char in group name <") }
	numeric ||= sign
	name_end := len(p.src)
	for !at_end(p) {
		name_end = p.i
		if c = next_rune(p); c == close || c == ')' { break }
		numeric &&= c >= '0' && c <= '9'
	}
	name := p.src[start:name_end]
	if c != close { return fail(p, strings.concatenate({"invalid group name <", name, ">"})) }
	if close == ')' && !numeric && name[0] <= '9' {
		return fail(p, "invalid group name <>") // `(?1x)`, a number of (?n) that runs on, as Oniguruma words it
	}
	group := -1
	if numeric {
		ok: bool
		if group, ok = resolve_group_num(p, name, allow_zero = true); !ok { return nil }
	}
	n := make_node(p, .Call)
	if n == nil { return nil }
	n.name, n.group = name, group
	if !gate_append(&p.calls, n) { return fail(p, MEMORY_ERROR) }
	return n
}

// Fails with `msg` and the name from `start`, read up to `close` or `)`, or to the pattern's end when that comes
// first or right after, as Oniguruma words a name it refuses.
refuse_name :: proc(p: ^Parser, start: int, close: rune, msg: string) -> ^Node {
	name_end := len(p.src)
	for !at_end(p) {
		name_end = p.i
		if c := next_rune(p); c == close || c == ')' {
			break
		}
	}
	if at_end(p) {
		name_end = len(p.src)
	}
	return fail(p, strings.concatenate({msg, p.src[start:name_end], ">"}))
}
