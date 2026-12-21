#+private
package regex

// Subexpression calls \g<...> as Oniguruma tunes them before it compiles, each resolved to its group by the
// parser: the groups a call reaches (tune_call2), the groups whose body reaches themselves
// through calls (recursive_call_check_trav), and a recursion that never ends, in a group every path of
// which calls it again, or calls it before reading a byte (infinite_recursive_call_check_trav).

import "stury:lib/base/stack"

@(private = "file")
REC_WORK_LIMIT :: 1 << 19

@(private = "file")
Rec_Flag :: enum u8 { Must, Infinite }
@(private = "file")
Rec :: bit_set[Rec_Flag; u8]

@(private = "file")
Group_Flag :: enum u8 { Mark1, Mark2, Measured, Empty } // MARK1/MARK2, FIXED_MIN measured and empty

@(private = "file")
Rec_Kind :: enum u8 { Cat, Alt, Cond_Cond, Cond_Yes, Repeat_Opt, Group, Absent_0, Absent_1 }

@(private = "file")
Rec_Frame :: struct {
	node:  ^Node,
	index: i32,
	dep:   i32, // shallowest positive Mark2 depth hit in this subtree, 0 for none
	kind:  Rec_Kind,
	head:  bool,
	out:   Rec,
}

@(private = "file")
Rec_Cache :: struct {
	gen:         [2]u32, // rec_gen when val[0] (head=false) or val[1] (head=true) was stored
	val:         [2]Rec,
	mark2_depth: u16, // packed into trailing pad; bounded by MAX_CAPTURES + 1 <= max(u16)
}

@(private = "file")
Empty_Kind :: enum u8 { Cat, Alt, Cond_Cond, Cond_Yes, Group, Backref }

@(private = "file")
Empty_Frame :: struct {
	node:  ^Node,
	index: i32,
	kind:  Empty_Kind,
	acc:   bool,
}

// Combines two positive cycle-dependency depths (0 means no dependency), keeping the shallowest.
@(private = "file")
merge_dep :: #force_inline proc "contextless" (a, b: i32) -> i32 {
	return a | b if a == 0 || b == 0 else min(a, b)
}

@(private = "file")
Calls :: struct {
	groups:      []^Node,
	called:      []bool,
	recursive:   []bool,
	state:       []bit_set[Group_Flag; u8],
	rec_cache:   []Rec_Cache,
	rec_gen:     u32,
	over_limit:  bool,
	rec_stack:   [dynamic]Rec_Frame,
	reach_stack: [dynamic]^Node,
	empty_stack: [dynamic]Empty_Frame,
}

// Fills `called` and `recursive` by group number for the calls in `root`, each resolved to its group in `groups` by
// the parser, or Oniguruma's message.
check_calls :: proc(root: ^Node, groups: []^Node, called, recursive: []bool) -> string {
	r := Calls{groups = groups, called = called, recursive = recursive}
	defer {
		delete(r.state)
		delete(r.rec_cache)
		delete(r.rec_stack)
		delete(r.reach_stack)
		delete(r.empty_stack)
	}
	ok: bool
	if r.state, ok = gate_make([]bit_set[Group_Flag; u8], len(groups)); !ok {
		return MEMORY_ERROR
	}
	if r.rec_cache, ok = gate_make([]Rec_Cache, len(groups)); !ok {
		return MEMORY_ERROR
	}
	if !reach(&r, root) {
		return MEMORY_ERROR
	}
	never_ends := find_recursion(&r, root, false)
	if !gate_ok() {
		return MEMORY_ERROR
	}
	return "never ending recursion" if never_ends || r.over_limit else ""
}

// Marks the groups a call reaches, from the pattern outside repeats of none (`top`) and from the groups they
// call, whatever those hold. Uses an explicit stack because call chains can span up to `MAX_CAPTURES` groups.
@(private = "file")
reach :: proc(r: ^Calls, root: ^Node) -> bool {
	Item :: struct {
		node: ^Node,
		top:  bool,
	}
	st: stack.Small_Stack(Item, 32) = ---
	st.sp, st.dyn = 0, {}
	defer delete(st.dyn)
	stack_push(&st, Item{root, true}) or_return
	for stack.len(&st) > 0 {
		it := stack.top(&st)^
		stack.pop(&st)
		n := it.node
		if it.top && n.kind == .Repeat && n.max == 0 {
			continue
		}
		if n.kind == .Call && !r.called[n.target.group] {
			r.called[n.target.group] = true
			stack_push(&st, Item{n.target, false}) or_return
		}
		#reverse for k in n.kids {
			stack_push(&st, Item{k, it.top}) or_return
		}
	}
	return true
}

// Marks the groups whose body reaches themselves, in the pattern's order, and whether a called one of them
// never ends. Recurses over the AST only (bounded by `MAX_PARSE_DEPTH`); call-following uses `reaches_mark1` and
// `recursion_of`.
@(private = "file")
find_recursion :: proc(r: ^Calls, n: ^Node, in_recursion: bool) -> bool {
	in_recursion := in_recursion
	if n.kind == .Group {
		g := n.group
		r.state[g] += {.Mark1}
		if (r.called[g] || in_recursion) && !r.recursive[g] {
			r.recursive[g] = reaches_mark1(r, n.kids[0])
		}
		never_ends := r.recursive[g] && r.called[g] && recursion_of(r, n.kids[0]) != {}
		r.state[g] -= {.Mark1}
		if never_ends || r.over_limit || !gate_ok() {
			return never_ends
		}
		in_recursion ||= r.recursive[g]
	}
	for k in n.kids {
		if find_recursion(r, k, in_recursion) {
			return true
		}
		if r.over_limit || !gate_ok() {
			return false
		}
	}
	return false
}

// Whether `root` reaches the group marked Mark1 on any path (including through repeats of none). Because reachability
// is monotonic, each group is explored at most once per call even over call DAGs and cycles.
@(private = "file")
reaches_mark1 :: proc(r: ^Calls, root: ^Node) -> bool {
	r.rec_gen += 1
	gen := r.rec_gen
	st: stack.Small_Stack(^Node, 32) = ---
	st.sp, st.dyn = 0, r.reach_stack
	defer { clear(&st.dyn); r.reach_stack = st.dyn }
	stack_push(&st, root) or_return
	for stack.len(&st) > 0 {
		n := stack.top(&st)^
		stack.pop(&st)
		#partial switch n.kind {
		case .Call:
			stack_push(&st, n.target) or_return
		case .Group:
			g := n.group
			if .Mark1 in r.state[g] {
				return true
			}
			if r.rec_cache[g].gen[0] == gen {
				continue
			}
			r.rec_cache[g].gen[0] = gen
			stack_push(&st, n.kids[0]) or_return
		case:
			#reverse for k in n.kids {
				stack_push(&st, k) or_return
			}
		}
	}
	return false
}

// Whether `root` reaches the group marked Mark1 on every path (`Must`) or before reading a byte (`Infinite`).
// Repeats of none reach nothing; work is capped at `REC_WORK_LIMIT`.
@(private = "file")
recursion_of :: proc(r: ^Calls, root: ^Node) -> Rec {
	r.rec_gen += 1
	gen := r.rec_gen
	st: stack.Small_Stack(Rec_Frame, 32) = ---
	st.sp, st.dyn = 0, r.rec_stack
	defer { clear(&st.dyn); r.rec_stack = st.dyn }
	defer for stack.len(&st) > 0 {
		if f := stack.top(&st); f.kind == .Group {
			g := f.node.group
			r.state[g] -= {.Mark2}
			r.rec_cache[g].mark2_depth = 0
		}
		stack.pop(&st)
	}
	cur, head := root, true
	g_depth := u16(0)
	steps := 0

	descend: for {
		val: Rec
		val_dep := i32(0)
		for {
			if steps += 1; steps > REC_WORK_LIMIT {
				r.over_limit = true
				return {}
			}
			#partial switch cur.kind {
			case .Cat:
				if len(cur.kids) > 0 {
					if !stack_push(&st, Rec_Frame{node = cur, kind = .Cat, head = head}) {
						return {}
					}
					cur = cur.kids[0]
					continue
				}
			case .Alt, .Cond:
				kind: Rec_Kind = .Cond_Cond if cur.kind == .Cond && len(cur.kids) == 3 else .Alt
				out: Rec = {} if kind == .Cond_Cond else {.Must}
				if !stack_push(&st, Rec_Frame{node = cur, kind = kind, head = head, out = out, index = 1}) {
					return {}
				}
				cur = cur.kids[0]
				continue
			case .Repeat:
				if cur.max != 0 {
					if cur.min == 0 && !stack_push(&st, Rec_Frame{node = cur, kind = .Repeat_Opt}) {
						return {}
					}
					cur = cur.kids[0]
					continue
				}
			case .Look:
				cur = cur.kids[0]
				continue
			case .Call:
				cur = cur.target
				continue
			case .Group:
				g := cur.group
				if .Mark2 in r.state[g] {
					val = {}
					val_dep = i32(r.rec_cache[g].mark2_depth)
				} else if .Mark1 in r.state[g] {
					val = {.Must, .Infinite} if head else {.Must}
				} else if hi := int(head); r.rec_cache[g].gen[hi] == gen {
					val = r.rec_cache[g].val[hi]
				} else {
					if !stack_push(&st, Rec_Frame{node = cur, kind = .Group, head = head, index = i32(g_depth) + 1}) {
						return {}
					}
					g_depth += 1
					r.state[g] += {.Mark2}
					r.rec_cache[g].mark2_depth = g_depth
					cur = cur.kids[0]
					continue
				}
			case .Absent:
				// Oniguruma looks for the absent in a repeat that may stop at once, and runs exp after it.
				if len(cur.kids) > 0 {
					if !stack_push(&st, Rec_Frame{node = cur, kind = .Absent_0, head = head}) {
						return {}
					}
					cur = cur.kids[0]
					continue
				}
			}
			break
		}

		for stack.len(&st) > 0 {
			top := stack.top(&st)
			switch top.kind {
			case .Group:
				g := top.node.group
				r.state[g] -= {.Mark2}
				r.rec_cache[g].mark2_depth = 0
				g_depth -= 1
				my_depth := top.index
				if .Infinite not_in val {
					if val_dep == 0 {
						hi := int(top.head)
						r.rec_cache[g].gen[hi] = gen
						r.rec_cache[g].val[hi] = val
					} else if val_dep == my_depth {
						val_dep = 0
					}
				}
			case .Repeat_Opt:
				val -= {.Must}
			case .Cat:
				if .Infinite not_in val {
					top.out += val
					top.dep = merge_dep(top.dep, val_dep)
					top.index += 1
					if int(top.index) < len(top.node.kids) {
						top.head &&= can_be_empty(top.node.kids[top.index - 1], r)
						if !gate_ok() {
							return {}
						}
						cur, head = top.node.kids[top.index], top.head
						continue descend
					}
					val, val_dep = top.out, top.dep
				}
			case .Alt:
				if .Infinite not_in val {
					top.out &= val
					top.dep = merge_dep(top.dep, val_dep)
					if int(top.index) < len(top.node.kids) {
						cur, head = top.node.kids[top.index], top.head
						top.index += 1
						continue descend
					}
					val, val_dep = top.out, top.dep
				}
			case .Cond_Cond:
				if .Infinite not_in val {
					top.out, top.dep = val, val_dep
					yes_head := top.head && can_be_empty(top.node.kids[0], r)
					if !gate_ok() {
						return {}
					}
					top.kind = .Cond_Yes
					cur, head = top.node.kids[1], yes_head
					continue descend
				}
			case .Cond_Yes:
				if .Infinite not_in val {
					top.out |= val
					top.dep = merge_dep(top.dep, val_dep)
					top.kind, top.index = .Alt, 3
					cur, head = top.node.kids[2], top.head
					continue descend
				}
			case .Absent_0:
				if .Infinite not_in val && len(top.node.kids) > 1 {
					top.kind = .Absent_1
					top.dep = val_dep
					cur, head = top.node.kids[1], top.head
					continue descend
				}
				val -= {.Must}
			case .Absent_1:
				if .Infinite not_in val {
					val_dep = merge_dep(top.dep, val_dep)
				}
			}
			stack.pop(&st)
		}
		return val
	}
}

// Whether `root` can match without a byte. With `r`, as Oniguruma's node_min_byte_len counts while it checks
// recursion: an atomic group by its body, and a backreference or call by its groups, where a group being
// checked, or within its own count, counts none, and a group's count is kept once made. Intentionally shares
// `.Mark1` with `find_recursion` and caches `.Measured`/`.Empty` matching Oniguruma/`jq-1.8.2`. Without `r`, a
// look-around, backreference or call may.
can_be_empty :: proc(root: ^Node, r: ^Calls = nil) -> bool {
	st: stack.Small_Stack(Empty_Frame, 32) = ---
	st.sp, st.dyn = 0, r.empty_stack if r != nil else {}
	defer if r != nil { clear(&st.dyn); r.empty_stack = st.dyn } else { delete(st.dyn) }
	defer if r != nil {
		for stack.len(&st) > 0 {
			if f := stack.top(&st); f.kind == .Group {
				r.state[f.node.group] -= {.Mark1}
			}
			stack.pop(&st)
		}
	}

	cur := root
	descend: for {
		val: bool
		for {
			switch cur.kind {
			case .Empty, .Assert, .Keep:
				val = true
			case .Char, .Str, .Any, .Class, .Linebreak, .Grapheme:
				val = false
			case .Look:
				if r == nil || cur.look != .Atomic {
					val = true
				} else {
					cur = cur.kids[0]
					continue
				}
			case .Repeat:
				if cur.min == 0 {
					val = true
				} else {
					cur = cur.kids[0]
					continue
				}
			case .Absent:
				if len(cur.kids) < 2 {
					val = true
				} else {
					cur = cur.kids[1]
					continue
				}
			case .Call:
				if r == nil {
					val = true
				} else {
					cur = cur.target
					continue
				}
			case .Group:
				if r == nil {
					cur = cur.kids[0]
					continue
				}
				g := cur.group
				if .Measured in r.state[g] {
					val = .Empty in r.state[g]
				} else if .Mark1 in r.state[g] {
					val = true
				} else {
					if !stack_push(&st, Empty_Frame{node = cur, kind = .Group}) {
						return true
					}
					r.state[g] += {.Mark1}
					cur = cur.kids[0]
					continue
				}
			case .Cat, .Alt, .Cond:
				is_cat := cur.kind == .Cat
				if cur.kind == .Cond && len(cur.kids) == 1 {
					val = true
				} else if len(cur.kids) == 0 {
					val = is_cat
				} else {
					kind: Empty_Kind = .Cond_Cond if cur.kind == .Cond && len(cur.kids) == 3 else (.Cat if is_cat else .Alt)
					if !stack_push(&st, Empty_Frame{node = cur, kind = kind, index = 1, acc = is_cat}) {
						return true
					}
					cur = cur.kids[0]
					continue
				}
			case .Backref:
				if r == nil || cur.recursion {
					val = true
				} else if len(cur.refs) == 0 {
					val = false
				} else {
					if !stack_push(&st, Empty_Frame{node = cur, kind = .Backref, index = 1}) {
						return true
					}
					cur = r.groups[cur.refs[0]]
					continue
				}
			}
			break
		}

		for stack.len(&st) > 0 {
			top := stack.top(&st)
			switch top.kind {
			case .Group:
				g := top.node.group
				r.state[g] -= {.Mark1}
				r.state[g] += {.Measured, .Empty} if val else {.Measured}
			case .Cat, .Alt:
				top.acc = (val && top.acc) if top.kind == .Cat else (val || top.acc) // each kid, for `r`'s cached counts
				if int(top.index) < len(top.node.kids) && (r != nil || top.acc == (top.kind == .Cat)) {
					cur = top.node.kids[top.index]
					top.index += 1
					continue descend
				}
				val = top.acc
			case .Cond_Cond:
				top.acc = val
				top.kind = .Cond_Yes
				cur = top.node.kids[1]
				continue descend
			case .Cond_Yes:
				top.acc &&= val
				top.kind = .Alt
				top.index = 3
				cur = top.node.kids[2]
				continue descend
			case .Backref:
				top.acc ||= val
				if int(top.index) < len(top.node.refs) {
					cur = r.groups[top.node.refs[top.index]]
					top.index += 1
					continue descend
				}
				val = top.acc
			}
			stack.pop(&st)
		}
		return val
	}
}
