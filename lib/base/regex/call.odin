#+private
package regex

// Subexpression calls \g<...> as Oniguruma tunes them before it compiles, each resolved to its group by the
// parser: the groups a call reaches (tune_call2), the groups whose body reaches themselves
// through calls (recursive_call_check_trav), and a recursion that never ends, in a group every path of
// which calls it again, or calls it before reading a byte (infinite_recursive_call_check_trav).

@(private = "file")
REC_WORK_LIMIT :: 1 << 19

@(private = "file")
Rec_Flag :: enum u8 { Exist, Must, Infinite }
@(private = "file")
Rec :: bit_set[Rec_Flag; u8]

@(private = "file")
Group_Flag :: enum u8 { Mark1, Mark2, Measured, Empty } // MARK1/MARK2, FIXED_MIN measured and empty

@(private = "file")
Rec_Kind :: enum u8 { Cat, Alt, Repeat_Opt, Group, Absent_0, Absent_1 }

@(private = "file")
Rec_Frame :: struct {
	node:  ^Node,
	kind:  Rec_Kind,
	head:  bool,
	out:   Rec,
	must:  Rec,
	index: int,
	dep:   int, // shallowest positive Mark2 depth hit in this subtree, 0 for none
}

@(private = "file")
Rec_Cache :: struct {
	gen: [2]u32, // rec_gen when val[0] (head=false) or val[1] (head=true) was stored
	val: [2]Rec,
}

@(private = "file")
Empty_Kind :: enum u8 { Cat, Alt, Group, Backref }

@(private = "file")
Empty_Frame :: struct {
	node:  ^Node,
	kind:  Empty_Kind,
	index: int,
	acc:   bool,
}

@(private = "file")
Calls :: struct {
	groups:      []^Node,
	called:      []bool,
	recursive:   []bool,
	state:       []bit_set[Group_Flag; u8],
	mark2_depth: []int,
	rec_cache:   []Rec_Cache,
	rec_gen:     u32,
	over_limit:  bool,
	rec_stack:   [dynamic]Rec_Frame,
	reach_stack: [dynamic]^Node,
	empty_stack: [dynamic]Empty_Frame,
}

@(private = "file")
rec_merge_dep :: #force_inline proc "contextless" (a, b: int) -> int {
	if a == 0 {
		return b
	}
	if b == 0 {
		return a
	}
	return min(a, b)
}

// Fills `called` and `recursive` by group number for the calls in `root`, each resolved to its group in `groups` by
// the parser, or Oniguruma's message.
check_calls :: proc(root: ^Node, groups: []^Node, called, recursive: []bool) -> string {
	state, ok := gate_make([]bit_set[Group_Flag; u8], len(groups))
	if !ok {
		return MEMORY_ERROR
	}
	mark2_depth, ok_depth := gate_make([]int, len(groups))
	if !ok_depth {
		delete(state)
		return MEMORY_ERROR
	}
	rec_cache, ok_cache := gate_make([]Rec_Cache, len(groups))
	if !ok_cache {
		delete(state)
		delete(mark2_depth)
		return MEMORY_ERROR
	}
	r := Calls{
		groups      = groups,
		called      = called,
		recursive   = recursive,
		state       = state,
		mark2_depth = mark2_depth,
		rec_cache   = rec_cache,
	}
	defer {
		delete(r.state)
		delete(r.mark2_depth)
		delete(r.rec_cache)
		delete(r.rec_stack)
		delete(r.reach_stack)
		delete(r.empty_stack)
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
	st: Small_Stack(Item, 32)
	stack_init(&st)
	defer stack_destroy(&st)
	stack_push(&st, Item{root, true}) or_return
	for st.len > 0 {
		it := stack_top(&st)^
		stack_pop(&st)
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
	in_rec := in_recursion
	if n.kind == .Group {
		g := n.group
		r.state[g] += {.Mark1}
		if (r.called[g] || in_rec) && !r.recursive[g] {
			r.recursive[g] = reaches_mark1(r, n.kids[0])
		}
		never_ends := r.recursive[g] && r.called[g] && recursion_of(r, n.kids[0], true) & {.Must, .Infinite} != {}
		r.state[g] -= {.Mark1}
		if never_ends || r.over_limit || !gate_ok() {
			return never_ends
		}
		in_rec ||= r.recursive[g]
	}
	for k in n.kids {
		if find_recursion(r, k, in_rec) || r.over_limit || !gate_ok() {
			return !r.over_limit && gate_ok()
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
	st: Small_Stack(^Node, 32)
	stack_init(&st, &r.reach_stack)
	if !stack_push(&st, root) {
		return false
	}
	for st.len > 0 {
		n := stack_top(&st)^
		stack_pop(&st)
		#partial switch n.kind {
		case .Cat, .Alt, .Cond, .Absent:
			#reverse for k in n.kids {
				if !stack_push(&st, k) {
					return false
				}
			}
		case .Repeat, .Look:
			if !stack_push(&st, n.kids[0]) {
				return false
			}
		case .Call:
			if !stack_push(&st, n.target) {
				return false
			}
		case .Group:
			g := n.group
			if .Mark1 in r.state[g] {
				return true
			}
			if r.rec_cache[g].gen[0] == gen {
				continue
			}
			r.rec_cache[g].gen[0] = gen
			if !stack_push(&st, n.kids[0]) {
				return false
			}
		}
	}
	return false
}

// How `root` reaches the group marked Mark1: Exist on some path, Must on every path, Infinite before a byte is
// read (`start_head`). A repeat of none reaches nothing, but `in_none` for whether a group's body calls itself.
@(private = "file")
recursion_of :: proc(r: ^Calls, root: ^Node, start_head: bool, in_none := false) -> Rec {
	r.rec_gen += 1
	gen := r.rec_gen
	st: Small_Stack(Rec_Frame, 32)
	stack_init(&st, &r.rec_stack)
	defer for i in 0 ..< st.len {
		if f := stack_at(&st, i); f.kind == .Group {
			g := f.node.group
			r.state[g] -= {.Mark2}
			r.mark2_depth[g] = 0
		}
	}
	cur, head := root, start_head
	g_depth, steps := 0, 0

	descend: for {
		val: Rec
		val_dep := 0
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
				if len(cur.kids) == 0 {
					val = {.Must}
				} else {
					if !stack_push(&st, Rec_Frame{node = cur, kind = .Alt, head = head, must = {.Must}, index = 1}) {
						return {}
					}
					cur = cur.kids[0]
					continue
				}
			case .Repeat:
				if !(cur.max == 0 && !in_none) {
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
					val_dep = r.mark2_depth[g]
				} else if .Mark1 in r.state[g] {
					val = {.Exist, .Must, .Infinite} if head else {.Exist, .Must}
				} else if hi := int(head); r.rec_cache[g].gen[hi] == gen {
					val = r.rec_cache[g].val[hi]
				} else {
					g_depth += 1
					if !stack_push(&st, Rec_Frame{node = cur, kind = .Group, head = head, index = g_depth}) {
						g_depth -= 1
						return {}
					}
					r.state[g] += {.Mark2}
					r.mark2_depth[g] = g_depth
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

		for st.len > 0 {
			top := stack_top(&st)
			switch top.kind {
			case .Group:
				g := top.node.group
				r.state[g] -= {.Mark2}
				r.mark2_depth[g] = 0
				g_depth -= 1
				my_depth := top.index
				if .Infinite not_in val {
					if val_dep == 0 || val_dep > my_depth {
						hi := int(top.head)
						r.rec_cache[g].gen[hi] = gen
						r.rec_cache[g].val[hi] = val
						val_dep = 0
					} else if val_dep == my_depth {
						val_dep = 0
					}
				}
			case .Repeat_Opt:
				val -= {.Must}
			case .Cat:
				if .Infinite not_in val {
					top.out += val
					top.dep = rec_merge_dep(top.dep, val_dep)
					top.head &&= can_be_empty(top.node.kids[top.index], r)
					if !gate_ok() {
						return {}
					}
					top.index += 1
					if top.index < len(top.node.kids) {
						cur, head = top.node.kids[top.index], top.head
						continue descend
					}
					val, val_dep = top.out, top.dep
				}
			case .Alt:
				if .Infinite not_in val {
					top.out += val & {.Exist}
					top.must &= val
					top.dep = rec_merge_dep(top.dep, val_dep)
					if top.index < len(top.node.kids) {
						cur, head = top.node.kids[top.index], top.head
						top.index += 1
						continue descend
					}
					val, val_dep = top.out | top.must, top.dep
				}
			case .Absent_0:
				if .Infinite not_in val && len(top.node.kids) > 1 {
					top.out, top.kind = val - {.Must}, .Absent_1
					top.dep = rec_merge_dep(top.dep, val_dep)
					cur, head = top.node.kids[1], top.head
					continue descend
				}
				val -= {.Must}
			case .Absent_1:
				if .Infinite not_in val {
					val |= top.out
					val_dep = rec_merge_dep(top.dep, val_dep)
				}
			}
			stack_pop(&st)
		}
		return val
	}
}

// Whether `root` can match without a byte. With `r`, as Oniguruma's node_min_byte_len counts while it checks
// recursion: an atomic group by its body, and a backreference or call by its groups, where a group being
// checked, or within its own count, counts none, and a group's count is kept once made. Without, a
// look-around, backreference or call may.
can_be_empty :: proc(root: ^Node, r: ^Calls = nil) -> bool {
	st: Small_Stack(Empty_Frame, 32) = ---
	stack_init(&st, &r.empty_stack if r != nil else nil)
	defer stack_destroy(&st)
	defer if r != nil {
		for i in 0 ..< st.len {
			if f := stack_at(&st, i); f.kind == .Group {
				r.state[f.node.group] -= {.Mark1}
			}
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
				if len(cur.kids) == 0 {
					val = is_cat
				} else {
					if !stack_push(&st, Empty_Frame{node = cur, kind = .Cat if is_cat else .Alt, index = 1, acc = is_cat}) {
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

		for st.len > 0 {
			top := stack_top(&st)
			switch top.kind {
			case .Group:
				g := top.node.group
				r.state[g] -= {.Mark1}
				r.state[g] += {.Measured, .Empty} if val else {.Measured}
			case .Cat, .Alt:
				top.acc = (val && top.acc) if top.kind == .Cat else (val || top.acc) // each kid, for `r`'s cached counts
				if top.index < len(top.node.kids) {
					cur = top.node.kids[top.index]
					top.index += 1
					continue descend
				}
				val = top.acc
			case .Backref:
				top.acc ||= val
				if top.index < len(top.node.refs) {
					cur = r.groups[top.node.refs[top.index]]
					top.index += 1
					continue descend
				}
				val = top.acc
			}
			stack_pop(&st)
		}
		return val
	}
}
