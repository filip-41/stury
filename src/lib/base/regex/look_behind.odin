#+private
package regex

// Tunes a look-behind's body as Oniguruma's tune_look_behind does, and measures bodies: their fewest characters and
// their fixed length.

import "core:slice"
import "core:unicode/utf8"
import "stury:lib/base/stack"

// Returns a look-behind's body as Oniguruma's tune_look_behind leaves it, or an error message. It checks what the body
// holds, tunes nested look-behinds bottom-up, cuts the repeats that lead each alternative to their least count
// (alt_reduce_in_look_behind), and replaces by an empty node a body that Oniguruma is sure may match nothing and that
// holds no \K and no group that is read. The caller then requires the result to have a fixed length.
tune_behind :: proc(c: ^Compiler, body: ^Node, negative: bool, ancestor_neg := false, keeps: ^bool = nil) -> (^Node, string) {
	local_keeps := false
	if !behind_allows(body, negative, ancestor_neg, &local_keeps) {
		return body, "invalid pattern in look-behind"
	}
	if err := tune_nested(c, body, negative || ancestor_neg, &local_keeps); err != "" {
		return body, err
	}
	out: ^Node
	if body.kind == .Alt && !body.bag {
		branches := make([dynamic]^Node, 0, len(body.kids))
		if !gate_ok() {
			return body, MEMORY_ERROR
		}
		for k in body.kids {
			cut, ok := reduce_branch(k)
			if !ok {
				// Oniguruma returns the cut's "all removed" result as an error code.
				return body, "undefined error code"
			}
			if !gate_append(&branches, cut) {
				return body, MEMORY_ERROR
			}
		}
		ok: bool
		if out, ok = gate_new(Node); !ok {
			return body, MEMORY_ERROR
		}
		out^ = body^
		out.kids = branches
	} else {
		ok: bool
		if out, ok = reduce_branch(body); !ok {
			return body, "undefined error code"
		}
	}
	if !gate_ok() {
		return body, MEMORY_ERROR
	}
	if keeps != nil {
		keeps^ ||= local_keeps
	}
	if !local_keeps {
		if least, sure := min_length(out); least == 0 && sure {
			empty := new_node(.Empty)
			if empty == nil {
				return body, MEMORY_ERROR
			}
			return empty, ""
		}
	}
	return out, ""
}

// Tunes and fixed-length-checks nested look-behinds bottom-up in tree order, updating `c.tuned` as groups are passed.
@(private = "file")
tune_nested :: proc(c: ^Compiler, n: ^Node, ancestor_neg: bool, keeps: ^bool) -> string {
	#partial switch n.kind {
	case .Group:
		c.tuned = max(c.tuned, n.group)
	case .Look:
		if n.look == .Behind || n.look == .Not_Behind {
			tuned, err := tune_behind(c, n.kids[0], n.look == .Not_Behind, ancestor_neg, keeps)
			if err != "" {
				return err
			}
			_, ok := fixed_length(c, tuned)
			if !gate_ok() {
				return MEMORY_ERROR
			}
			if !ok {
				return "invalid pattern in look-behind"
			}
			n.kids[0] = tuned
			return ""
		}
	}
	for k in n.kids {
		if err := tune_nested(c, k, ancestor_neg, keeps); err != "" {
			return err
		}
	}
	return ""
}

// Oniguruma's check_node_in_look_behind: no end-of-text anchor or look-ahead in either kind, no negative look-behind
// in a positive one, and no capture in a negative one. `keeps` is set when the body holds \K or a group that something
// reads (Oniguruma's `used`). Nested look-behinds are checked in their own `tune_behind` pass.
@(private = "file")
behind_allows :: proc(n: ^Node, negative, ancestor_neg: bool, keeps: ^bool) -> bool {
	#partial switch n.kind {
	case .Keep:
		keeps^ = true
	case .Group:
		if negative || ancestor_neg {
			return false
		}
		keeps^ ||= n.used
	case .Assert:
		return n.assert != .End_Buf && n.assert != .Semi_End_Buf
	case .Look:
		if n.look == .Ahead || n.look == .Not_Ahead || (n.look == .Not_Behind && !negative) {
			return false
		}
		if n.look == .Behind || n.look == .Not_Behind {
			return true
		}
	case .Absent:
		if len(n.kids) < 2 { // a stopper changes where the text ends for what follows the look-behind
			return false
		}
	}
	for k in n.kids {
		if !behind_allows(k, negative, ancestor_neg, keeps) {
			return false
		}
	}
	return true
}

// Returns branch `n` with its leading repeats cut to their least count: a repeat with a minimum of 0 is dropped, and
// the first one with a larger minimum is kept at that count. Returns false when every element was cut. An option group
// `(?i:...)` is left whole.
@(private = "file")
reduce_branch :: proc(n: ^Node) -> (^Node, bool) {
	if n.bag {
		return n, true
	}
	if n.kind == .Repeat {
		return least_count(n) if reducible(n) else n, true
	}
	if n.kind != .Cat {
		return n, true
	}
	i := 0
	lead: ^Node
	for ; i < len(n.kids); i += 1 {
		k := n.kids[i]
		if !reducible(k) || (i + 1 < len(n.kids) && made_atomic(k, n.kids[i + 1])) {
			break
		}
		if k.min > 0 {
			lead = least_count(k)
			i += 1
			break
		}
	}
	if i == 0 {
		return n, true
	}
	if i == len(n.kids) && lead == nil {
		return n, false
	}
	cat, ok := gate_new(Node)
	if !ok {
		return n, true
	}
	cat^ = n^
	cat.kids = make([dynamic]^Node, 0, len(n.kids) - i + 1)
	if !gate_ok() {
		return n, true
	}
	if lead != nil {
		append(&cat.kids, lead)
	}
	append(&cat.kids, ..n.kids[i:])
	return cat, true
}

// Whether `n` is a repeat that Oniguruma's cut applies to: not possessive, of a string (`(?:)` counts as an empty one),
// a class, `.` or a backreference.
@(private = "file")
reducible :: proc(n: ^Node) -> bool {
	if n.kind != .Repeat || n.possessive {
		return false
	}
	t := n.kids[0]
	#partial switch t.kind {
	case .Char, .Str, .Class, .Any, .Backref, .Empty:
		return !t.bag
	case .Cat:
		return !t.bag && is_string(t)
	}
	return false
}

@(private = "file")
is_string :: proc(n: ^Node) -> bool {
	for k in n.kids {
		if k.kind != .Char && k.kind != .Str {
			return false
		}
	}
	return true
}

// Whether Oniguruma's tune_next makes repeat `n` atomic before `next`, as it makes `a*b` into `(?>a*)b`. That is the
// case for a greedy unbounded repeat with a minimum of at most 1 of a string or class, when `next` cannot start with
// the first character of the repeated body.
@(private = "file")
made_atomic :: proc(n, next: ^Node) -> bool {
	if !n.greedy || n.max >= 0 || n.min > 1 {
		return false
	}
	x, y := head_literal(n.kids[0]), head_literal(next)
	return x != nil && y != nil && exclusive(x, y)
}

// Oniguruma's is_exclusive on two characters or classes: whether no character starts both. Oniguruma compares strings
// as far as both go. This compares only the first characters.
@(private = "file")
exclusive :: proc(x, y: ^Node) -> bool {
	if folded_string(x) && folded_string(y) {
		// Oniguruma's is_exclusive treats two folded non-ASCII-variant heads as non-exclusive.
		return false
	}
	if x.kind != .Class && y.kind != .Class { // a Str is compared by its first character
		return fold(x.r) != fold(y.r) if x.fold || y.fold else x.r != y.r
	}
	if x.kind != .Class || y.kind != .Class {
		ch, cl := x, y
		if y.kind != .Class {
			ch, cl = y, x
		}
		for r := ch.r; !class_match_slow(cl.class, r); {
			if r = fold_next(r) if ch.fold else r; r == ch.r {
				return true
			}
		}
		return false
	}
	a, b := x.class, y.class
	if word_type(a) && word_type(b) {
		// \w and \W are Oniguruma's word type, and the other escapes are classes. Two word types exclude each other
		// when exactly one is negated.
		return a.props[0].neg != b.props[0].neg
	}
	for r in rune(0) ..< 0x80 {
		if class_match_slow(a, r) && class_match_slow(b, r) {
			return false
		}
	}
	return ascii_only(a) || ascii_only(b)
}

// Whether `n` is a (?i) character, or a (?i) class with a range holding one, that has a case variant outside ASCII.
// Oniguruma's is_exclusive cannot tell two such apart: `(?i)(?<=σ*[st])` is taken, as ſ folds with s.
@(private = "file")
folded_string :: proc(n: ^Node) -> bool {
	if n.kind == .Char && n.fold {
		return folds_outside(n.r)
	}
	if n.kind != .Class || !n.class.fold || n.class.negated || len(n.class.props) > 0 {
		return false
	}
	for x in n.class.ranges {
		if x[1] < 0 {
			continue
		}
		idx, _ := slice.binary_search_by(FOLDS, u64(u32(max(x[0], 0))), fold_order)
		for ; idx < len(FOLDS); idx += 1 {
			r := rune(FOLDS[idx] >> (2 * FOLD_BITS))
			if r > x[1] {
				break
			}
			if r >= 0x80 || r | 0x20 == 'k' || r | 0x20 == 's' {
				return true
			}
		}
	}
	return false
}

@(private = "file")
least_count :: proc(n: ^Node) -> ^Node {
	if n.min == 0 {
		empty := new_node(.Empty)
		return empty if empty != nil else n
	}
	cut, ok := gate_new(Node)
	if !ok {
		return n
	}
	cut^ = n^
	cut.max = cut.min
	return cut
}

// Returns the fewest characters `n` matches, and whether Oniguruma is sure of it (node_char_len's min_is_sure). It is
// not sure when the fewest come through a capture, a backreference, an anchor or a look-around.
@(private = "file")
min_length :: proc(n: ^Node) -> (least: int, sure: bool) {
	#partial switch n.kind {
	case .Char, .Any, .Class, .Linebreak:
		return 1, true
	case .Str:
		return utf8.rune_count_in_string(n.text), true
	case .Grapheme:
		return 1, false // Oniguruma's \X is a tree with look-arounds, so `(?<=\X*)` is not taken as empty
	case .Cat:
		sure = true
		for k in n.kids {
			l, s := min_length(k)
			least = max(int) if least > max(int) - l else least + l
			sure &&= s
		}
		return
	case .Alt:
		least = -1
		for k in n.kids {
			l, s := min_length(k)
			if least < 0 || l < least {
				least, sure = l, s
			} else if l == least {
				sure ||= s
			}
		}
		return
	case .Group:
		least, _ = min_length(n.kids[0])
		return least, false
	case .Backref, .Keep:
		return 0, false
	case .Assert:
		// A callout has length 0 and Oniguruma is sure of it. It is sure of no anchor's length.
		return 0, n.assert >= .Fail
	case .Cond:
		// Taken as an alternation. The yes branch follows the condition, so Oniguruma is not sure of its length.
		if len(n.kids) == 1 {
			return 0, false
		}
		yes, _ := min_length(n.kids[0])
		if len(n.kids) == 3 {
			ly, _ := min_length(n.kids[1])
			yes = max(int) if yes > max(int) - ly else yes + ly
		}
		no, no_sure := min_length(n.kids[len(n.kids) - 1])
		if yes < no {
			return yes, false
		}
		return no, no_sure
	case .Repeat:
		if n.max == 0 {
			return 0, true
		}
		least, sure = min_length(n.kids[0])
		return sat_mul(n.min, least), sure
	case .Look:
		#partial switch n.look {
		case .Atomic:
			return min_length(n.kids[0])
		case .Behind, .Not_Behind:
			// Already tuned bottom-up: sure only when reduced to Empty.
			return 0, n.kids[0].kind == .Empty
		}
		return 0, false
	case .Call:
		return 0, false
	case .Absent:
		// Oniguruma finds the absent with a repeat of exp's single character when exp is one (is_simple_one_char_repeat),
		// or of any. That repeat may stop at once, so the fewest is 0 for such an exp.
		e := n.kids[1]
		if e.kind == .Repeat && e.greedy && !e.bag {
			if x := e.kids[0]; !x.bag && (x.kind == .Char || x.kind == .Class && !word_type(x.class)) {
				return 0, true
			}
		}
		return min_length(e)
	}
	return 0, true
}

@(private = "file")
FIXED_WORK_LIMIT :: 1 << 18

@(private = "file")
Fixed_Kind :: enum u8 { Cat, Alt, Cond_0, Cond_1, Group, Repeat, Backref }

@(private = "file")
Fixed_Frame :: struct {
	node:    ^Node,
	index:   int,
	acc:     int,
	kind:    Fixed_Kind,
	untuned: bool,
}

// Returns the number of runes `root` always matches, as Oniguruma's node_char_len measures a tuned look-behind body,
// and whether that length is fixed. A (?i) character in a group past `c.tuned` is refused as untuned; dynamic
// backref/call cycles are rejected, while a static self-referencing backref (`cur.recursion`) has length 0.
fixed_length :: proc(c: ^Compiler, root: ^Node) -> (int, bool) {
	st: stack.Small_Stack(Fixed_Frame, 32) = ---
	st.sp, st.dyn = 0, {}
	defer delete(st.dyn)

	// Per-group memo: -1 unvisited, -2 open (cycle), >= 0 cached fixed length.
	memo_inline: [32]i32 = ---
	memo_heap: []i32
	defer delete(memo_heap)
	memo := memo_inline[:len(c.groups)] if len(c.groups) <= len(memo_inline) else nil
	if memo == nil {
		ok: bool
		if memo_heap, ok = gate_make([]i32, len(c.groups)); !ok {
			return 0, false
		}
		memo = memo_heap
	}
	slice.fill(memo, -1)

	cur, untuned := root, false
	steps := 0

	descend: for {
		val := 0
		for {
			if steps += 1; steps > FIXED_WORK_LIMIT {
				return 0, false
			}
			switch cur.kind {
			case .Empty, .Keep, .Assert:
				val = 0
			case .Char:
				if untuned && cur.fold {
					return 0, false
				}
				val = 1
			case .Str:
				val = utf8.rune_count_in_string(cur.text)
			case .Any, .Class:
				val = 1
			case .Cat, .Alt, .Cond:
				if cur.kind == .Cond && len(cur.kids) == 1 {
					val = 0
				} else if len(cur.kids) == 0 {
					if cur.kind != .Cat {
						return 0, false
					}
					val = 0
				} else {
					kind: Fixed_Kind = .Cat if cur.kind == .Cat else (.Cond_0 if cur.kind == .Cond && len(cur.kids) == 3 else .Alt)
					if !stack_push(&st, Fixed_Frame{node = cur, kind = kind, untuned = untuned, index = 1, acc = 0 if kind == .Cat else -1}) {
						return 0, false
					}
					cur = cur.kids[0]
					continue
				}
			case .Group:
				g := cur.group
				if m := memo[g]; m >= 0 {
					val = int(m)
				} else if m == -2 {
					return 0, false
				} else {
					memo[g] = -2
					if !stack_push(&st, Fixed_Frame{node = cur, kind = .Group}) {
						return 0, false
					}
					cur, untuned = cur.kids[0], g > c.tuned
					continue
				}
			case .Repeat:
				// Oniguruma measures a repeat from its least to its most count, so it has a fixed length only when they are
				// equal or the body has length 0. A repeat with no maximum has none, whatever its body.
				if cur.max == 0 {
					val = 0
				} else if cur.max < 0 {
					return 0, false
				} else {
					if !stack_push(&st, Fixed_Frame{node = cur, kind = .Repeat}) {
						return 0, false
					}
					cur = cur.kids[0]
					continue
				}
			case .Look:
				if cur.look == .Atomic {
					cur = cur.kids[0]
					continue
				}
				val = 0
			case .Backref:
				if cur.recursion {
					val = 0
				} else if len(cur.refs) == 0 {
					return 0, false
				} else {
					if !stack_push(&st, Fixed_Frame{node = cur, kind = .Backref, index = 1, acc = -1}) {
						return 0, false
					}
					cur = c.groups[cur.refs[0]]
					continue
				}
			case .Call:
				g := cur.target.group
				if c.recursive != nil && c.recursive[g] {
					return 0, false // a recursive call: Oniguruma measures it as unbounded
				}
				cur = cur.target
				continue
			case .Linebreak, .Grapheme, .Absent:
				return 0, false
			}
			break
		}

		for stack.len(&st) > 0 {
			top := stack.top(&st)
			switch top.kind {
			case .Group:
				memo[top.node.group] = i32(val)
			case .Repeat:
				rep := top.node
				if val != 0 && (rep.min != rep.max || rep.min > int(max(i32)) / val) {
					return 0, false
				}
				val *= rep.min
			case .Cat:
				if top.acc > int(max(i32)) - val {
					return 0, false
				}
				top.acc += val
				if top.index < len(top.node.kids) {
					cur, untuned = top.node.kids[top.index], top.untuned
					top.index += 1
					continue descend
				}
				val = top.acc
			case .Cond_0:
				top.acc = val
				top.kind = .Cond_1
				cur, untuned = top.node.kids[1], top.untuned
				continue descend
			case .Cond_1:
				if top.acc > int(max(i32)) - val {
					return 0, false
				}
				top.acc += val
				top.kind = .Alt
				top.index = 3
				cur, untuned = top.node.kids[2], top.untuned
				continue descend
			case .Alt, .Backref:
				if top.acc >= 0 && val != top.acc {
					return 0, false
				}
				top.acc = val
				if top.kind == .Alt {
					if top.index < len(top.node.kids) {
						cur, untuned = top.node.kids[top.index], top.untuned
						top.index += 1
						continue descend
					}
				} else if top.index < len(top.node.refs) {
					cur = c.groups[top.node.refs[top.index]]
					top.index += 1
					continue descend
				}
				val = top.acc
			}
			stack.pop(&st)
		}
		return val, true
	}
}
