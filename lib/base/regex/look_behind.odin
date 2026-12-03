#+private
package regex

// Tunes a look-behind's body as Oniguruma's tune_look_behind does, and measures bodies: their fewest characters and
// their fixed length.

import "core:slice"
import "core:unicode/utf8"

// Returns a look-behind's body as Oniguruma's tune_look_behind leaves it, or an error message. It checks what the body
// holds, cuts the repeats that lead each alternative to their least count (alt_reduce_in_look_behind), and replaces by
// an empty node a body that Oniguruma is sure may match nothing and that holds no \K, no group that is read and no
// look-behind. The caller then requires the result to have a fixed length.
tune_behind :: proc(body: ^Node, negative: bool) -> (^Node, string) {
	keeps := false
	if !behind_allows(body, negative, &keeps) {
		return body, "invalid pattern in look-behind"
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
		if !gate_ok() {
			return body, MEMORY_ERROR
		}
	}
	// Oniguruma tunes the body before checking it, so a look-behind inside the body is measured here too, and one of no
	// fixed length fails.
	if least, sure := min_length(out); least == 0 && sure && !keeps {
		empty := new_node(.Empty)
		if empty == nil {
			return body, MEMORY_ERROR
		}
		return empty, ""
	}
	return out, ""
}

// Oniguruma's check_node_in_look_behind: no end-of-text anchor or look-ahead in either kind, no negative look-behind
// in a positive one, and no capture in a negative one. `keeps` is set when the body holds \K, a group that something
// reads (Oniguruma's `used`), or a nested look-behind.
@(private = "file")
behind_allows :: proc(n: ^Node, negative: bool, keeps: ^bool) -> bool {
	#partial switch n.kind {
	case .Keep:
		keeps^ = true
	case .Group:
		if negative {
			return false
		}
		keeps^ ||= n.used
	case .Assert:
		return n.assert != .End_Buf && n.assert != .Semi_End_Buf
	case .Look:
		if n.look == .Ahead || n.look == .Not_Ahead || (n.look == .Not_Behind && !negative) {
			return false
		}
		keeps^ ||= n.look == .Behind || n.look == .Not_Behind
	case .Absent:
		if len(n.kids) < 2 { // a stopper changes where the text ends for what follows the look-behind
			return false
		}
	}
	for k in n.kids {
		if !behind_allows(k, negative, keeps) {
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
	cat := new(Node)
	if cat == nil {
		return n, true
	}
	cat^ = n^
	cat.kids = make([dynamic]^Node, 0, len(n.kids) - i + 1)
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
	t := n.kids[0]
	if t.kind != .Char && t.kind != .Str && t.kind != .Class && !(t.kind == .Cat && is_string(t)) {
		return false
	}
	x, y := head_literal(t), head_literal(next)
	return x != nil && y != nil && exclusive(x, y)
}

// Returns the character or class every match of `root` starts with, as Oniguruma's get_tree_head_literal finds it, or nil.
head_literal :: proc(root: ^Node) -> ^Node {
	n := root
	for n != nil {
		#partial switch n.kind {
		case .Char, .Str, .Class:
			return n
		case .Cat:
			n = n.kids[0] if len(n.kids) > 0 else nil
		case .Repeat:
			n = n.kids[0] if n.min > 0 else nil
		case .Group:
			n = n.kids[0]
		case .Look:
			n = n.kids[0] if n.look == .Ahead || n.look == .Atomic else nil
		case:
			return nil
		}
	}
	return nil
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
			if folds_outside(r) {
				return true
			}
		}
	}
	return false
}

@(private = "file")
least_count :: proc(n: ^Node) -> ^Node {
	if n.min == 0 {
		return new_node(.Empty)
	}
	cut := new(Node)
	if cut == nil {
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
		yes, _ := min_length(n.kids[0])
		no, no_sure := min_length(n.kids[1])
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
			// Sure only when tune_behind reduces the body to Empty, which Oniguruma takes as always holding or failing.
			body, err := tune_behind(n.kids[0], n.look == .Not_Behind)
			return 0, err == "" && body.kind == .Empty
		}
		return 0, false
	case .Call:
		return 0, false
	case .Absent:
		// Oniguruma finds the absent with a repeat of exp's single character when exp is one (is_simple_one_char_repeat),
		// or of any. That repeat may stop at once, so the fewest is 0 for a stopper and for such an exp.
		if len(n.kids) < 2 {
			return 0, true
		}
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
Fixed_Kind :: enum u8 { Cat, Alt, Group, Repeat, Backref }

@(private = "file")
Fixed_Frame :: struct {
	node:     ^Node,
	kind:     Fixed_Kind,
	referred: bool,
	untuned:  bool,
	index:    int,
	acc:      int,
	dep:      int, // shallowest positive dynamic open depth hit in this subtree, 0 for none
}

@(private = "file")
Fixed_Cache :: struct {
	mask: u8, // bit (int(referred) << 1 | int(untuned)) set when cached
	val:  [4]int,
}

@(private = "file")
merge_dep :: #force_inline proc "contextless" (a, b: int) -> int {
	if a == 0 {
		return b
	}
	if b == 0 {
		return a
	}
	return min(a, b)
}

// Returns the number of runes `root` always matches, as a look-behind needs it, and whether that is fixed. A group that a
// backreference names is only measured (`start_referred`), as Oniguruma's node_char_len measures it. There an end anchor or
// look-ahead has length 0, because check_node_in_look_behind refuses them only in the look-behind's own body. A (?i)
// character in a group past the look-behind is refused when tune_tree has not yet unravelled it (`start_untuned`), as
// node_char_len refuses it.
fixed_length :: proc(c: ^Compiler, root: ^Node, start_referred := false, start_untuned := false) -> (int, bool) {
	st: Small_Stack(Fixed_Frame, 32)
	stack_init(&st)
	defer stack_destroy(&st)

	// Per-group open depth: 0 not open, -1 in `c.open` (fixed for this call), > 0 dynamic nesting depth on `st`.
	open_inline: [32]int
	open_heap: []int
	defer delete(open_heap)
	open_depth := open_inline[:len(c.groups)] if len(c.groups) <= len(open_inline) else nil
	if open_depth == nil {
		ok: bool
		if open_heap, ok = gate_make([]int, len(c.groups)); !ok {
			return 0, false
		}
		open_depth = open_heap
	}
	for g in c.open {
		open_depth[g] = -1
	}

	// Memoized per-group results keyed by `(referred, untuned)` when independent of dynamically opened groups.
	cache_inline: [32]Fixed_Cache
	cache_heap: []Fixed_Cache
	defer delete(cache_heap)
	cache := cache_inline[:len(c.groups)] if len(c.groups) <= len(cache_inline) else nil
	if cache == nil {
		ok: bool
		if cache_heap, ok = gate_make([]Fixed_Cache, len(c.groups)); !ok {
			return 0, false
		}
		cache = cache_heap
	}

	cur, referred, untuned := root, start_referred, start_untuned
	g_depth, steps := 0, 0

	descend: for {
		val, val_dep := 0, 0
		for {
			if steps += 1; steps > FIXED_WORK_LIMIT {
				return 0, false
			}
			switch cur.kind {
			case .Empty, .Keep:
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
				is_cat := cur.kind == .Cat
				if len(cur.kids) == 0 {
					val = 0 if is_cat else -1
				} else {
					f := Fixed_Frame{cur, .Cat if is_cat else .Alt, referred, untuned, 1, 0 if is_cat else -1, 0}
					if !stack_push(&st, f) {
						return 0, false
					}
					cur = cur.kids[0]
					continue
				}
			case .Group:
				g := cur.group
				prev := open_depth[g]
				key := (int(referred) << 1) | int(untuned)
				if prev == 0 && (cache[g].mask & (1 << uint(key))) != 0 {
					val = cache[g].val[key]
				} else {
					my_depth := 0
					if prev == 0 {
						g_depth += 1
						my_depth = g_depth
						open_depth[g] = my_depth
					}
					f := Fixed_Frame{
						node     = cur,
						kind     = .Group,
						referred = referred,
						untuned  = untuned,
						index    = prev,
						acc      = my_depth,
						dep      = prev if prev > 0 else 0,
					}
					if !stack_push(&st, f) {
						return 0, false
					}
					cur = cur.kids[0]
					continue
				}
			case .Repeat:
				// Oniguruma measures a repeat from its least to its most count, so it has a fixed length only when they are
				// equal or the body has length 0. A repeat with no maximum has none, whatever its body.
				if cur.max == 0 {
					val = 0
				} else {
					if !stack_push(&st, Fixed_Frame{node = cur, kind = .Repeat}) {
						return 0, false
					}
					cur = cur.kids[0]
					continue
				}
			case .Assert:
				if !referred && (cur.assert == .End_Buf || cur.assert == .Semi_End_Buf) {
					return 0, false
				}
				val = 0
			case .Look:
				if cur.look == .Atomic {
					cur = cur.kids[0]
					continue
				}
				if !referred && (cur.look == .Ahead || cur.look == .Not_Ahead) {
					return 0, false
				}
				val = 0
			case .Backref:
				in_self := false
				self_dep := 0
				for g in cur.refs {
					if d := open_depth[g]; d != 0 {
						// Oniguruma takes a backreference inside its own group as matching nothing. This also ends the
						// measuring of a group that refers to itself.
						in_self = true
						if d < 0 {
							self_dep = -1
							break
						}
						if d > self_dep {
							self_dep = d
						}
					}
				}
				if in_self {
					val = 0
					val_dep = 0 if self_dep < 0 else self_dep
				} else if len(cur.refs) == 0 {
					val = -1
				} else {
					if !stack_push(&st, Fixed_Frame{node = cur, kind = .Backref, untuned = untuned, index = 1, acc = -1}) {
						return 0, false
					}
					g0 := cur.refs[0]
					cur, referred, untuned = c.groups[g0], true, untuned || g0 > c.tuned
					continue
				}
			case .Call:
				g := cur.target.group
				if open_depth[g] != 0 {
					return 0, false // a call inside its own group: Oniguruma measures it as unbounded
				}
				cur, untuned = cur.target, untuned || g > c.tuned
				continue
			case .Linebreak, .Grapheme, .Absent:
				return 0, false
			}
			break
		}

		for st.len > 0 {
			top := stack_top(&st)
			switch top.kind {
			case .Group:
				g := top.node.group
				prev := top.index
				d := merge_dep(top.dep, val_dep)
				if prev == 0 {
					open_depth[g] = 0
					g_depth -= 1
					my_depth := top.acc
					if d == 0 || d > my_depth {
						key := (int(top.referred) << 1) | int(top.untuned)
						cache[g].mask |= 1 << uint(key)
						cache[g].val[key] = val
						val_dep = 0
					} else if d == my_depth {
						val_dep = 0
					} else {
						val_dep = d
					}
				} else {
					val_dep = d
				}
			case .Repeat:
				rep := top.node
				if rep.max <= 0 || (val != 0 && (rep.min != rep.max || rep.min > int(max(i32)) / val)) {
					return 0, false
				}
				val *= rep.min
			case .Cat:
				if top.acc > int(max(i32)) - val {
					return 0, false
				}
				top.acc += val
				top.dep = merge_dep(top.dep, val_dep)
				if top.index < len(top.node.kids) {
					cur, referred, untuned = top.node.kids[top.index], top.referred, top.untuned
					top.index += 1
					continue descend
				}
				val, val_dep = top.acc, top.dep
			case .Alt, .Backref:
				if top.acc >= 0 && val != top.acc {
					return 0, false
				}
				top.acc = val
				top.dep = merge_dep(top.dep, val_dep)
				if top.kind == .Alt {
					if top.index < len(top.node.kids) {
						cur, referred, untuned = top.node.kids[top.index], top.referred, top.untuned
						top.index += 1
						continue descend
					}
				} else if top.index < len(top.node.refs) {
					g := top.node.refs[top.index]
					cur, referred, untuned = c.groups[g], true, top.untuned || g > c.tuned
					top.index += 1
					continue descend
				}
				val, val_dep = top.acc, top.dep
			}
			stack_pop(&st)
		}
		return val, true
	}
}
