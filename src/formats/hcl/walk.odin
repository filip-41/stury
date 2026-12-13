package hcl

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Tree walker delivering `Hcl_Tree` tokens to any stury hook (`No_Hooks`, `Builder`, `Finder`, `Scanner`,
// `typed.Text_Reader`, `schema_check.Checker`, `model.*Loader`), with a dedicated fast path for `build.Builder`
// and full `.Skips` / `.Keeps` / `.Rooms` / `.Levels` protocol support.

@(private)
INLINE_WALK_FRAMES :: 64

@(private)
Walk_Frame :: struct {
	node, last: u32,
	end:        u64,
}

@(private)
Frame_Stack :: struct {
	data:  [^]Walk_Frame,
	len:   int,
	cap:   int,
	heap:  bool,
	alloc: runtime.Allocator,
}

@(private)
frame_stack_inline :: #force_inline proc "contextless" (buf: []Walk_Frame, alloc: runtime.Allocator) -> Frame_Stack {
	return {data = raw_data(buf), len = 0, cap = len(buf), alloc = alloc}
}

@(private)
frame_stack_destroy :: proc(fs: ^Frame_Stack) {
	if fs.heap {
		delete(fs.data[:fs.cap], fs.alloc)
	}
}

@(private)
frame_push :: #force_inline proc(fs: ^Frame_Stack, f: Walk_Frame) -> bool #no_bounds_check {
	if intrinsics.expect(fs.len < fs.cap, true) {
		fs.data[fs.len] = f
		fs.len += 1
		return true
	}
	return frame_push_grow(fs, f)
}

@(private = "file", cold)
frame_push_grow :: #force_no_inline proc(fs: ^Frame_Stack, f: Walk_Frame) -> bool #no_bounds_check {
	new_cap := max(fs.cap * 2, 128)
	grown, err := make([]Walk_Frame, new_cap, fs.alloc)
	if err != nil || len(grown) < new_cap {
		delete(grown, fs.alloc)
		return false
	}
	intrinsics.mem_copy_non_overlapping(raw_data(grown), fs.data, fs.len * size_of(Walk_Frame))
	if fs.heap {
		delete(fs.data[:fs.cap], fs.alloc)
	}
	fs.data, fs.cap, fs.heap = raw_data(grown), new_cap, true
	fs.data[fs.len] = f
	fs.len += 1
	return true
}

@(private)
Walk :: struct($H: typeid, $LAX: bool, $C: hook.Capabilities) {
	p:      ^Parser,
	hooks:  ^H,
	rooms:  uintptr,
	frames: ^Frame_Stack,
	levels: int,
	floor:  int,
	nest:   hook.Nest,
	failed: bool,
	steps:  [int(LAX)]u64,
}

@(private)
walk_text :: proc "contextless" (
	src: []u8,
	$S: Spec,
	$LAX: bool,
	opts: Options,
	h: ^$H,
	regs: ^hook.Regs,
	allocator: runtime.Allocator,
	ctx: ^runtime.Context,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> (root_close: u64, err: tape.Error, tolerated: bool) {
	_ = S
	hook.check(H)
	context = ctx^
	context.allocator = allocator
	local: hook.Memory_Budget
	tree_allocator := hook.scratch(opts, allocator, &local)
	r := walk_tree(src, LAX, opts, h, regs, tree_allocator, on)
	if u8(r) == 0 {
		return u64(len(src)), nil, false
	}
	at: u64
	at, err, _ = hook.walk_error(r, &RULES)
	return at, hook.memory_budget_error(&local, err), false
}

@(private = "file")
walk_tree :: proc(
	src: []u8,
	$LAX: bool,
	opts: Options,
	h: ^$H,
	regs: ^hook.Regs,
	tree_allocator: runtime.Allocator,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> hook.Walk_Result {
	when size_of(int) > size_of(u32) {
		if u64(len(src)) > u64(max(u32)) {
			return hook.walk_result(u64(max(u32)), hook.WALK_NO_MEMORY)
		}
	}
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	VALIDATE :: H == hook.No_Hooks && !LAX
	p: Parser
	defer parser_destroy(&p)
	max_depth := tape.read_depth(opts)
	max_nodes := u64(opts.budget.nodes)
	if !parser_init(&p, src, max_depth, max_nodes, tree_allocator, pre_size = (H != hook.No_Hooks && opts.budget.memory == 0)) {
		return hook.walk_result(0, hook.WALK_NO_MEMORY)
	}
	if !parse_all(&p, VALIDATE) {
		return p.fail
	}
	when VALIDATE {
		return 0
	}
	frames_buf: [INLINE_WALK_FRAMES]Walk_Frame = ---
	frames := frame_stack_inline(frames_buf[:], tree_allocator)
	defer frame_stack_destroy(&frames)
	w := Walk(H, LAX, C){
		p      = &p,
		hooks  = h,
		frames = &frames,
	}
	when LAX {
		w.steps[0] = tape.read_steps(opts)
	}
	when .Rooms in C {
		w.rooms = hook.rooms_end(h)
	}
	hs := regs^
	defer regs^ = hs
	r := walk_root(&w, &hs, on)
	spelled_into(&w)
	return walk_end(&w, r)
}

@(private)
walk_end :: proc "contextless" (w: ^Walk($H, $LAX, $C), r: hook.Walk_Result) -> hook.Walk_Result {
	r := r
	when LAX {
		r = hook.steps_result(r, w.steps[0])
	}
	if u8(r) == hook.WALK_STOPPED && w.failed {
		return hook.walk_result(u64(r) >> 16, hook.WALK_NO_MEMORY)
	}
	return r
}

@(private)
spelled_into :: #force_inline proc "contextless" (w: ^Walk($H, $LAX, $C)) {
	when H == build.Builder {
		w.hooks.doc.flags += {.Styles}
		if len(w.hooks.doc.nodes) > 0 {
			w.hooks.doc.present += {.Style}
		}
		if w.p.templates {
			w.hooks.doc.flags += {.Templates}
			w.hooks.doc.present += {.Template_Syntax}
		}
	}
}

@(private)
stopped :: #force_inline proc "contextless" (at: u64) -> hook.Walk_Result {
	return hook.walk_result(at, hook.WALK_STOPPED)
}

@(private)
comment_token :: #force_inline proc "contextless" (c: Comment, role: tape.Role) -> tape.Token {
	return {lo = c.lo, n = c.n, kind = .Plain, role = role, spelling = c.spelling}
}

@(private)
give_comments :: #force_inline proc(
	w: ^Walk($H, $LAX, $C),
	hs: ^hook.Regs,
	from, count: u32,
	role: tape.Role,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> (hook.Walk_Result, bool) #no_bounds_check {
	for k in 0 ..< count {
		c := w.p.tree.comments[from + k]
		if give(w, hs, comment_token(c, role), on) == .Stop {
			return stopped(c.lo + u64(c.n)), true
		}
	}
	return 0, false
}

@(private)
give_inline :: #force_inline proc(
	w: ^Walk($H, $LAX, $C),
	hs: ^hook.Regs,
	c: Comment,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> (hook.Walk_Result, bool) {
	if c.n != 0 && give(w, hs, comment_token(c, .Comment_Inline), on) == .Stop {
		return stopped(c.lo + u64(c.n)), true
	}
	return 0, false
}

@(private)
end_of :: proc "contextless" (t: ^Hcl_Tree, src: []u8, id: u32) -> u64 #no_bounds_check {
	if id == 0 {
		return u64(len(src))
	}
	nd := &t.nodes[id]
	if nd.meta.kind == .Scalar {
		_, hi := hcl_value_span(src, nd.value)
		return hi
	}
	st := nd.value.spelling & tape.CONTAINER_STYLE
	if st == STYLE_LITERAL || st == STYLE_BLOCK {
		return nd.value.lo + u64(nd.value.n) + 1
	}
	// Implicit wrapper: siblings may be interleaved in source, so take the max across all children.
	max_hi := nd.value.lo
	for child := nd.first; child != NIL; child = t.nodes[child].next {
		if ce := end_of(t, src, child); ce > max_hi {
			max_hi = ce
		}
	}
	return max_hi
}

@(private)
end_token :: #force_inline proc "contextless" (p: ^Parser, f: Walk_Frame) -> tape.Token #no_bounds_check {
	if f.node == 0 {
		return {lo = u64(len(p.src)), kind = .End}
	}
	nd := &p.tree.nodes[f.node]
	v := nd.value
	st := v.spelling & tape.CONTAINER_STYLE
	if st == STYLE_LITERAL || st == STYLE_BLOCK {
		return {lo = v.lo + u64(v.n), n = 1, kind = .End, spelling = v.spelling}
	}
	end := end_of(&p.tree, p.src, f.node) if f.end == max(u64) else f.end
	return {lo = end, kind = .End, spelling = v.spelling}
}

@(private)
give :: #force_inline proc(
	w: ^Walk($H, $LAX, $C),
	hs: ^hook.Regs,
	t: tape.Token,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> hook.Action {
	when .Rooms in C {
		if t.kind != .End && t.role <= .Key && uintptr(hs.a) == w.rooms && !grow_room(w, hs, t.lo) {
			return .Stop
		}
	}
	if t.kind > .Plain && t.kind != .End {
		when .Levels in C {
			if hook.levels_held(w.hooks) <= int(hs.c) && !deepen(w, hs, t.lo) {
				return .Stop
			}
		}
		when LAX {
			w.steps[0] -= 1
			if w.steps[0] == 0 {
				return .Stop
			}
		}
	}
	when H == hook.No_Hooks {
		return .Next
	} else {
		a: hook.Action
		hs^, a = on(w.hooks, hs^, t)
		return a
	}
}

@(private = "file", cold)
grow_room :: #force_no_inline proc "contextless" (w: ^Walk($H, $LAX, $C), hs: ^hook.Regs, at: u64) -> bool {
	when .Rooms in C {
		if !hook.rooms_grow(w.hooks, hs, at) {
			return false
		}
		w.rooms = hook.rooms_end(w.hooks)
	}
	return true
}

@(private = "file", cold)
deepen :: #force_no_inline proc "contextless" (w: ^Walk($H, $LAX, $C), hs: ^hook.Regs, at: u64) -> bool {
	when .Levels in C {
		held := hook.levels_held(w.hooks)
		want := max(w.levels, int(hs.c) + 1)
		if held >= want {
			return true
		}
		if !hook.levels_grow(w.hooks, want, hs, at) {
			w.failed = true
			return false
		}
		when .Rooms in C {
			w.rooms = hook.rooms_end(w.hooks)
		}
	}
	return true
}

@(private = "file")
Emit_Frame :: struct {
	node:  u32,
	next:  u32,
	keyed: bool,
}

// Fast-path tree emitter for `build.Builder` when room and levels are pre-grown to hold the full tree.
@(private = "file")
emit_builder :: proc(
	w: ^Walk(build.Builder, false, build.BUILDER_CAPS),
	hs: ^hook.Regs,
	$HAS_NOTES: bool,
	$on: proc "contextless" (h: ^build.Builder, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> hook.Walk_Result #no_bounds_check {
	p := w.p
	h := w.hooks
	nodes := raw_data(p.tree.nodes)
	when HAS_NOTES {
		notes := raw_data(p.tree.notes)
		comments := raw_data(p.tree.comments)
	}
	s := hs^
	defer hs^ = s

	when HAS_NOTES {
		if rn := nodes[0].notes; rn != 0 {
			x := notes[rn - 1]
			for k in 0 ..< x.heads {
				c := comments[x.head + k]
				a: hook.Action
				s, a = on(h, s, comment_token(c, .Comment))
				if a == .Stop {
					return stopped(c.lo + u64(c.n))
				}
			}
		}
	}
	s, _ = on(h, s, tape.Token{kind = .Object})

	inline_ef: [INLINE_WALK_FRAMES]Emit_Frame = ---
	ef := raw_data(inline_ef[:])
	ef_cap := INLINE_WALK_FRAMES
	ef_heap := false
	defer if ef_heap {
		delete(ef[:ef_cap], p.tree.allocator)
	}
	ef[0] = {node = 0, next = nodes[0].first, keyed = true}
	sp := 1

	for {
		f := &ef[sp - 1]
		child := f.next
		if child == NIL {
			id := f.node
			when HAS_NOTES {
				id_notes := nodes[id].notes
				if id_notes != 0 {
					x := notes[id_notes - 1]
					for k in 0 ..< x.foots {
						c := comments[x.foot + k]
						a: hook.Action
						s, a = on(h, s, comment_token(c, .Comment_Foot))
						if a == .Stop {
							return stopped(c.lo + u64(c.n))
						}
					}
				}
			}
			close_tok: tape.Token
			if id == 0 {
				close_tok = {lo = u64(len(p.src)), kind = .End}
			} else {
				nd := &nodes[id]
				close_tok = {kind = .End, spelling = nd.value.spelling}
			}
			s, _ = on(h, s, close_tok)
			sp -= 1
			if sp == 0 {
				return 0
			}
			when HAS_NOTES {
				if id_notes != 0 {
					ic := notes[id_notes - 1].inline
					if ic.n != 0 {
						a: hook.Action
						s, a = on(h, s, comment_token(ic, .Comment_Inline))
						if a == .Stop {
							return stopped(ic.lo + u64(ic.n))
						}
					}
				}
			}
			continue
		}
		m := &nodes[child]
		f.next = m.next
		when HAS_NOTES {
			m_notes := m.notes
			if m_notes != 0 {
				x := notes[m_notes - 1]
				for k in 0 ..< x.heads {
					c := comments[x.head + k]
					a: hook.Action
					s, a = on(h, s, comment_token(c, .Comment))
					if a == .Stop {
						return stopped(c.lo + u64(c.n))
					}
				}
			}
		}
		if f.keyed {
			s, _ = on(h, s, key_token(m))
		}
		if m.meta.kind == .Scalar {
			s, _ = on(h, s, m.value)
			when HAS_NOTES {
				if m_notes != 0 {
					ic := notes[m_notes - 1].inline
					if ic.n != 0 {
						a: hook.Action
						s, a = on(h, s, comment_token(ic, .Comment_Inline))
						if a == .Stop {
							return stopped(ic.lo + u64(ic.n))
						}
					}
				}
			}
			continue
		}
		s, _ = on(h, s, tape.Token{lo = m.value.lo, kind = m.value.kind, spelling = m.value.spelling})
		if intrinsics.expect(sp == ef_cap, false) {
			new_cap := ef_cap * 2
			grown, err := make([]Emit_Frame, new_cap, p.tree.allocator)
			if err != nil || len(grown) < new_cap {
				delete(grown, p.tree.allocator)
				w.failed = true
				return stopped(m.value.lo)
			}
			intrinsics.mem_copy_non_overlapping(raw_data(grown), ef, sp * size_of(Emit_Frame))
			if ef_heap {
				delete(ef[:ef_cap], p.tree.allocator)
			}
			ef, ef_cap, ef_heap = raw_data(grown), new_cap, true
		}
		ef[sp] = {node = child, next = m.first, keyed = m.meta.kind == .Object}
		sp += 1
	}
}

@(private)
walk_root :: proc(
	w: ^Walk($H, $LAX, $C),
	hs: ^hook.Regs,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> hook.Walk_Result #no_bounds_check {
	p := w.p
	w.levels = int(hs.c) + int(p.tree.deepest) + 1
	when H == build.Builder {
		total_nodes := len(p.tree.nodes) + p.tree.keyed
		hs^ = build.builder_room(w.hooks, hs^, total_nodes)
		when .Rooms in C {
			w.rooms = hook.rooms_end(w.hooks)
		}
		when !LAX {
			if len(w.hooks.stack) < w.levels {
				_ = deepen(w, hs, 0)
			}
			have_nodes := int((uintptr(w.hooks.end) - uintptr(hs.a)) / size_of(tape.Node))
			if have_nodes >= total_nodes && len(w.hooks.stack) >= w.levels && w.hooks.err == nil {
				if len(p.tree.notes) == 0 {
					return emit_builder(w, hs, false, on)
				}
				return emit_builder(w, hs, true, on)
			}
		}
	}
	x := notes_of(&p.tree, 0)
	if r, stop := give_comments(w, hs, x.head, x.heads, .Comment, on); stop {
		return r
	}
	t := tape.Token{kind = .Object}
	a := give(w, hs, t, on)
	if !frame_push(w.frames, Walk_Frame{node = 0, last = NIL}) {
		return hook.walk_result(0, hook.WALK_NO_MEMORY)
	}
	if a != .Next {
		if r, done := enter(w, hs, a, t, false, on); done {
			return r
		}
	}
	r, _ := run(w, 0, hs, on)
	return r
}

@(private)
run :: proc(
	w: ^Walk($H, $LAX, $C),
	floor: int,
	hs: ^hook.Regs,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> (r: hook.Walk_Result, close: tape.Token) #no_bounds_check {
	p := w.p
	fs := w.frames
	for {
		f := &fs.data[fs.len - 1]
		next := p.tree.nodes[f.node].first if f.last == NIL else p.tree.nodes[f.last].next
		if next == NIL {
			id := f.node
			id_notes := p.tree.nodes[id].notes
			if id_notes != 0 {
				x := p.tree.notes[id_notes - 1]
				if res, stop := give_comments(w, hs, x.foot, x.foots, .Comment_Foot, on); stop {
					return res, {}
				}
			}
			close = end_token(p, f^)
			fs.len -= 1
			if give(w, hs, close, on) == .Stop {
				return stopped(close.lo + u64(close.n)), close
			}
			if fs.len == floor {
				return hook.walk_result(close.lo + u64(close.n), 0), close
			}
			fs.data[fs.len - 1].end = max(fs.data[fs.len - 1].end, close.lo + u64(close.n))
			if id_notes != 0 {
				if res, stop := give_inline(w, hs, p.tree.notes[id_notes - 1].inline, on); stop {
					return res, {}
				}
			}
			continue
		}
		f.last = next
		keyed := p.tree.nodes[f.node].meta.kind == .Object
		m := &p.tree.nodes[next]
		if intrinsics.expect(m.notes != 0, false) {
			x := p.tree.notes[m.notes - 1]
			if res, stop := give_comments(w, hs, x.head, x.heads, .Comment, on); stop {
				return res, {}
			}
		}
		pass := false
		if keyed {
			kt := key_token(m)
			switch give(w, hs, kt, on) {
			case .Stop: return stopped(kt.lo + u64(kt.n)), {}
			case .Skip: pass = true
			case .Next, .Rest, .Keep, .Keep_Stubs, .Grow:
			}
		}
		if m.meta.kind == .Scalar {
			if !pass {
				if give(w, hs, m.value, on) == .Stop {
					return stopped(m.value.lo + u64(m.value.n)), {}
				}
			}
			_, hi := hcl_value_span(p.src, m.value)
			f.end = max(f.end, hi)
			if intrinsics.expect(m.notes != 0, false) {
				if res, stop := give_inline(w, hs, p.tree.notes[m.notes - 1].inline, on); stop {
					return res, {}
				}
			}
			continue
		}
		t := tape.Token{lo = m.value.lo, kind = m.value.kind, spelling = m.value.spelling}
		a := hook.Action.Skip
		if pass {
			when LAX {
				w.steps[0] -= 1
				if w.steps[0] == 0 {
					return stopped(t.lo), {}
				}
			} else {
				f.end = max(u64)
				if intrinsics.expect(m.notes != 0, false) {
					if res, stop := give_inline(w, hs, p.tree.notes[m.notes - 1].inline, on); stop {
						return res, {}
					}
				}
				continue
			}
		} else {
			a = give(w, hs, t, on)
		}
		if !frame_push(fs, Walk_Frame{node = next, last = NIL, end = t.lo}) {
			w.failed = true
			return stopped(t.lo), {}
		}
		if a == .Next {
			continue
		}
		if res, done := enter(w, hs, a, t, pass, on); done {
			return res, {}
		}
	}
}

@(private)
enter :: proc(
	w: ^Walk($H, $LAX, $C),
	hs: ^hook.Regs,
	a: hook.Action,
	t: tape.Token,
	pass: bool,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> (r: hook.Walk_Result, done: bool) {
	when .Skips in C {
		w.floor = w.frames.len - 1
		#partial switch a {
		case .Skip:       w.nest = .Pass if pass else .Skip
		case .Rest:       w.nest = .Rest
		case .Keep:       w.nest = .Keep
		case .Keep_Stubs: w.nest = .Keep_Stubs
		case:             return stopped(t.lo), true
		}
		when .Keeps in C {
			if w.nest == .Keep {
				if r, _, done = keep_in(w, hs, t, false, true); done {
					return
				}
			} else if w.nest == .Keep_Stubs {
				if r, _, done = keep_in(w, hs, t, true, true); done {
					return
				}
			}
		} else {
			if w.nest == .Keep || w.nest == .Keep_Stubs {
				return stopped(t.lo), true
			}
		}
		return nested(w, hs, on)
	} else {
		return stopped(t.lo), true
	}
}

@(private)
nested :: proc(
	w: ^Walk($H, $LAX, $C),
	hs: ^hook.Regs,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> (r: hook.Walk_Result, done: bool) #no_bounds_check {
	when .Skips in C {
		#assert(size_of(Walk(H, LAX, C)) == size_of(Walk(hook.No_Hooks, LAX, hook.NO_HOOKS_CAPS)))
		none := (^Walk(hook.No_Hooks, LAX, hook.NO_HOOKS_CAPS))(w)
		nest := w.nest
		node := w.frames.data[w.floor].node if nest != .Rest else NIL
		close: tape.Token
		regs := hs^
		#partial switch nest {
		case .Skip, .Pass:
			when LAX {
				r, close = run(none, w.floor, &regs, hook.no_hook)
			} else {
				f := &w.frames.data[w.frames.len - 1]
				f.end = end_of(&w.p.tree, w.p.src, f.node)
				close = end_token(w.p, f^)
				w.frames.len -= 1
				r = hook.walk_result(close.lo + u64(close.n), 0)
			}
		case .Rest:
			r, close = run(none, 0, &regs, hook.no_hook)
			if u8(r) == 0 {
				w.nest = .None
			}
			return r, true
		case .Keep, .Keep_Stubs:
			when .Keeps in C {
				if nest == .Keep {
					r, close, _ = keep_in(w, hs, {}, false, false)
				} else {
					r, close, _ = keep_in(w, hs, {}, true, false)
				}
			}
		}
		if u8(r) != 0 {
			return r, true
		}
		w.nest = .None
		if nest != .Pass && give(w, hs, close, on) == .Stop {
			return stopped(close.lo + u64(close.n)), true
		}
		if w.frames.len == 0 {
			return hook.walk_result(close.lo + u64(close.n), 0), true
		}
		w.frames.data[w.frames.len - 1].end = max(w.frames.data[w.frames.len - 1].end, close.lo + u64(close.n))
		return give_inline(w, hs, notes_of(&w.p.tree, node).inline, on)
	} else {
		return stopped(0), true
	}
}

@(private = "file")
keep_in :: #force_inline proc(
	w: ^Walk($H, $LAX, $C),
	hs: ^hook.Regs,
	t: tape.Token,
	$STUBS, $FIRST: bool,
) -> (r: hook.Walk_Result, close: tape.Token, done: bool) {
	K :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 3)
	Inner :: intrinsics.type_polymorphic_record_parameter_value(K, 0)
	when STUBS {
		return keep_walk(Inner, intrinsics.type_polymorphic_record_parameter_value(K, 1), intrinsics.type_polymorphic_record_parameter_value(K, 3), FIRST, w, hs, t)
	} else {
		return keep_walk(Inner, intrinsics.type_polymorphic_record_parameter_value(K, 1), intrinsics.type_polymorphic_record_parameter_value(K, 2), FIRST, w, hs, t)
	}
}

@(private = "file")
keep_walk :: proc(
	$Inner: typeid,
	$of: proc "contextless" (h: rawptr) -> rawptr,
	$keep: proc "contextless" (h: rawptr, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
	$FIRST: bool,
	w: ^Walk($H, $LAX, $C),
	hs: ^hook.Regs,
	t: tape.Token,
) -> (r: hook.Walk_Result, close: tape.Token, done: bool) {
	IC :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(Inner, hook.PROTOCOL_FIELD), 0)
	#assert(size_of(Walk(H, LAX, C)) == size_of(Walk(Inner, LAX, IC)))
	on :: #force_inline proc "contextless" (h: ^Inner, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
		return keep(h, s, t)
	}
	inner := (^Walk(Inner, LAX, IC))(w)
	hooks := w.hooks
	inner.hooks = (^Inner)(of(hooks))
	when .Rooms in IC {
		inner.rooms = hook.rooms_end(inner.hooks)
	}
	when FIRST {
		when LAX {
			w.steps[0] += 1
		}
		if give(inner, hs, t, on) == .Stop {
			r, done = stopped(t.lo), true
		}
	} else {
		r, close = run(inner, w.floor, hs, on)
	}
	w.hooks = hooks
	when .Rooms in C {
		w.rooms = hook.rooms_end(hooks)
	}
	return
}
