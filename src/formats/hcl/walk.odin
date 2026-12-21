package hcl

import "base:intrinsics"
import "base:runtime"
import "stury:lib/codec/config"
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
Walk :: struct($H: typeid, $LAX: bool, $C: hook.Capabilities) {
	p:      ^Parser,
	hooks:  ^H,
	rooms:  uintptr,
	frames: ^config.Frame_Stack(Walk_Frame),
	levels: int,
	floor:  int,
	nest:   hook.Nest,
	failed: bool,
	steps:  [int(LAX)]u64,
}

@(private)
walk_text :: proc "contextless" (
	src: []u8,
	$LAX: bool,
	opts: Options,
	h: ^$H,
	regs: ^hook.Regs,
	allocator: runtime.Allocator,
	ctx: ^runtime.Context,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> (root_close: u64, err: tape.Error, tolerated: bool) {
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
	if !parser_init(&p, src, max_depth, max_nodes, opts.seed, tree_allocator, pre_size = (H != hook.No_Hooks && opts.budget.memory == 0)) {
		return hook.walk_result(0, hook.WALK_NO_MEMORY)
	}
	if !parse_all(&p, VALIDATE) {
		return p.fail
	}
	when VALIDATE {
		return 0
	}
	frames_buf: [INLINE_WALK_FRAMES]Walk_Frame = ---
	frames := config.frame_stack_inline(frames_buf[:], tree_allocator)
	defer config.frame_stack_destroy(&frames)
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
	return hook.walk_finish(r, w.failed, w.steps[0] when LAX else 0, LAX)
}

@(private)
spelled_into :: #force_inline proc "contextless" (w: ^Walk($H, $LAX, $C)) {
	when H == build.Builder {
		mark_hcl_facts(&w.hooks.doc, w.p.templates)
	}
}

@(private)
stopped :: #force_inline proc "contextless" (at: u64) -> hook.Walk_Result {
	return hook.walk_result(at, hook.WALK_STOPPED)
}

@(private)
comment_token :: #force_inline proc "contextless" (c: Comment, role: tape.Role) -> tape.Token {
	return {lo = u64(c.lo), n = c.n, kind = .Plain, role = role, spelling = c.spelling}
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
			return stopped(u64(c.lo) + u64(c.n)), true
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
		return stopped(u64(c.lo) + u64(c.n)), true
	}
	return 0, false
}

@(private = "file")
container_close :: #force_inline proc "contextless" (nd: ^Hcl_Node) -> (lo: u64, n: u32, exact: bool) {
	v := nd.value
	st := v.spelling & tape.CONTAINER_STYLE
	if st == STYLE_LITERAL || st == STYLE_BLOCK {
		return v.lo + u64(v.n), 1, true
	}
	return v.lo, 0, false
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
	if lo, n, exact := container_close(nd); exact {
		return lo + u64(n)
	}
	// Implicit wrapper: siblings may be interleaved in source, so walk iteratively via `parent`/`next`
	// and take the max end across all descendants (zero stack recursion, zero allocation).
	max_hi := nd.value.lo
	cur := nd.first
	for cur != NIL {
		cn := &t.nodes[cur]
		if cn.meta.kind == .Scalar {
			_, hi := hcl_value_span(src, cn.value)
			max_hi = max(max_hi, hi)
		} else if lo, n, exact := container_close(cn); exact {
			max_hi = max(max_hi, lo + u64(n))
		} else {
			max_hi = max(max_hi, cn.value.lo)
			if cn.first != NIL {
				cur = cn.first
				continue
			}
		}
		for cur != id && t.nodes[cur].next == NIL {
			cur = t.nodes[cur].parent
		}
		if cur == id {
			break
		}
		cur = t.nodes[cur].next
	}
	return max_hi
}

@(private)
end_token :: #force_inline proc "contextless" (p: ^Parser, f: Walk_Frame) -> tape.Token #no_bounds_check {
	if f.node == 0 {
		return {lo = u64(len(p.src)), kind = .End}
	}
	nd := &p.tree.nodes[f.node]
	if lo, n, exact := container_close(nd); exact {
		return {lo = lo, n = n, kind = .End, spelling = nd.value.spelling}
	}
	end := end_of(&p.tree, p.src, f.node) if f.end == max(u64) else f.end
	return {lo = end, kind = .End, spelling = nd.value.spelling}
}

@(private)
give :: #force_inline proc(
	w: ^Walk($H, $LAX, $C),
	hs: ^hook.Regs,
	t: tape.Token,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> hook.Action {
	when .Rooms in C {
		if t.kind != .End && t.role <= .Key && uintptr(hs.a) == w.rooms && !hook.rooms_need(w, hs, t.lo) {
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

// Fast-path tree emitter for `build.Builder` when room and levels are pre-grown to hold the full tree.
@(private = "file")
emit_builder :: proc(
	w: ^Walk(build.Builder, false, build.BUILDER_CAPS),
	hs: ^hook.Regs,
	$HAS_NOTES: bool,
	$on: proc "contextless" (h: ^build.Builder, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> hook.Walk_Result #no_bounds_check {
	p := w.p
	close_spelling :: #force_inline proc "contextless" (n: ^Hcl_Node) -> u16 { return n.value.spelling }
	is_keyed :: #force_inline proc "contextless" (n: ^Hcl_Node) -> bool { return n.meta.kind == .Object }
	return config.tree_emit_builder(
		raw_data(p.tree.nodes), raw_data(p.tree.notes), raw_data(p.tree.comments),
		u64(len(p.src)), p.tree.allocator, w.hooks, hs, &w.failed,
		NIL, INLINE_WALK_FRAMES, HAS_NOTES,
		on, key_token, comment_token, close_spelling, is_keyed,
	)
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
			if len(w.hooks.stack) < w.levels && !deepen(w, hs, 0) {
				return hook.walk_result(0, hook.WALK_NO_MEMORY)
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
	if a == .Stop {
		return stopped(t.lo)
	}
	if !config.frame_push(w.frames, Walk_Frame{node = 0, last = NIL}) {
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
		if !config.frame_push(fs, Walk_Frame{node = next, last = NIL, end = t.lo}) {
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
		keep_fn :: #force_inline proc(w: ^Walk(H, LAX, C), hs: ^hook.Regs, t: tape.Token, stubs, first: bool) -> (hook.Walk_Result, tape.Token, bool) {
			when .Keeps in C {
				if stubs {
					if first { return keep_in(w, hs, t, true, true) }
					return keep_in(w, hs, t, true, false)
				}
				if first { return keep_in(w, hs, t, false, true) }
				return keep_in(w, hs, t, false, false)
			} else {
				return 0, {}, false
			}
		}
		nested_fn :: #force_inline proc(w: ^Walk(H, LAX, C), hs: ^hook.Regs) -> (hook.Walk_Result, bool) { return nested(w, hs, on) }
		return config.tree_enter(w, hs, a, t, pass, C, keep_fn, nested_fn)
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
		NW :: Walk(hook.No_Hooks, LAX, hook.NO_HOOKS_CAPS)
		run_none :: #force_inline proc(none: ^NW, floor: int, hs: ^hook.Regs) -> (hook.Walk_Result, tape.Token) { return run(none, floor, hs, hook.no_hook) }
		skip_fn :: #force_inline proc(none: ^NW) -> (hook.Walk_Result, tape.Token) {
			when LAX {
				return 0, {}
			} else {
				f := &none.frames.data[none.frames.len - 1]
				f.end = end_of(&none.p.tree, none.p.src, f.node)
				close := end_token(none.p, f^)
				none.frames.len -= 1
				return hook.walk_result(close.lo + u64(close.n), 0), close
			}
		}
		keep_fn :: #force_inline proc(w: ^Walk(H, LAX, C), hs: ^hook.Regs, t: tape.Token, stubs, first: bool) -> (hook.Walk_Result, tape.Token, bool) {
			when .Keeps in C {
				if stubs {
					return keep_in(w, hs, t, true, false)
				}
				return keep_in(w, hs, t, false, false)
			} else {
				return 0, {}, false
			}
		}
		give_fn :: #force_inline proc(w: ^Walk(H, LAX, C), hs: ^hook.Regs, tok: tape.Token) -> hook.Action { return give(w, hs, tok, on) }
		inline_fn :: #force_inline proc(w: ^Walk(H, LAX, C), hs: ^hook.Regs, node: u32) -> (hook.Walk_Result, bool) {
			return give_inline(w, hs, notes_of(&w.p.tree, node).inline, on)
		}
		return config.tree_nested(w, hs, LAX, C, NIL, NW, run_none, skip_fn, keep_fn, give_fn, inline_fn)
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
keep_walk :: proc($Inner: typeid, $of: proc "contextless" (h: rawptr) -> rawptr, $keep: proc "contextless" (h: rawptr, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $FIRST: bool, w: ^Walk($H, $LAX, $C), hs: ^hook.Regs, t: tape.Token) -> (r: hook.Walk_Result, close: tape.Token, done: bool) {
	IC :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(Inner, hook.PROTOCOL_FIELD), 0)
	IW :: Walk(Inner, LAX, IC)
	on :: #force_inline proc "contextless" (h: ^Inner, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) { return keep(h, s, t) }
	give_fn :: #force_inline proc(inner: ^IW, hs: ^hook.Regs, tok: tape.Token) -> hook.Action { return give(inner, hs, tok, on) }
	run_fn :: #force_inline proc(inner: ^IW, floor: int, hs: ^hook.Regs) -> (hook.Walk_Result, tape.Token) { return run(inner, floor, hs, on) }
	return config.tree_keep_walk(Inner, of, LAX, FIRST, w, hs, t, IW, give_fn, run_fn)
}
