package toml

import "base:intrinsics"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Tree emission loops for `Walk`: dedicated builder emitter (`emit_builder`), incremental `run`, and skip/keep nesting.

@(private = "file")
Emit_Frame :: struct {
	node:  u32,
	next:  u32,
	keyed: bool,
}

// Dedicated zero-overhead tree emitter for `build.Builder` when the entire text is parsed (`p.done && !LAX`),
// room and levels are pre-grown to hold the entire tree, and `has_notes` is hoisted out of the hot loop.
@(private)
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
				n := &nodes[id]
				spelling := n.value.spelling
				if n.meta.kind == .Table && !n.meta.header && !n.meta.dotted && !n.meta.inline && !n.meta.tables {
					spelling = STYLE_IMPLICIT
				}
				close_tok = {kind = .End, spelling = spelling}
			}
			s, _ = on(h, s, close_tok)
			sp -= 1
			if sp == 0 {
				w.has_date = p.tree.has_date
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
				w.failed = true
				return stopped(m.value.lo)
			}
			intrinsics.mem_copy_non_overlapping(raw_data(grown), ef, sp * size_of(Emit_Frame))
			if ef_heap {
				delete(ef[:ef_cap], p.tree.allocator)
			}
			ef, ef_cap, ef_heap = raw_data(grown), new_cap, true
		}
		ef[sp] = {node = child, next = m.first, keyed = m.meta.kind == .Table}
		sp += 1
	}
}

// Gives the members of the containers `w.frames` holds above `floor` and their `End`s, reading statements as the
// innermost needs them, until the container at `floor` closes. Returns the walk's result, and the `End` of the
// container at `floor` once it closed, whose offset the result holds.
@(private)
run :: proc(w: ^Walk($H, $LAX, $C), floor: int, hs: ^hook.Regs, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> (r: hook.Walk_Result, close: tape.Token) #no_bounds_check {
	p := w.p
	fs := w.frames
	for {
		f := &fs.data[fs.len - 1]
		next := p.tree.nodes[f.node].first if f.last == NIL else p.tree.nodes[f.last].next
		if next == NIL {
			if !p.done && !f.sealed {
				for {
					if res, ok := read_on(w); !ok {
						return res, {}
					}
					if p.done || f.sealed || (p.tree.nodes[f.node].first if f.last == NIL else p.tree.nodes[f.last].next) != NIL {
						break
					}
				}
				continue
			}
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
			fs.data[fs.len - 1].end = close.lo + u64(close.n)
			if id_notes != 0 {
				if res, stop := give_inline(w, hs, p.tree.notes[id_notes - 1].inline, on); stop {
					return res, {}
				}
			}
			continue
		}
		f.last = next
		keyed := p.tree.nodes[f.node].meta.kind == .Table
		m := &p.tree.nodes[next]
		if intrinsics.expect(m.notes != 0, false) {
			x := p.tree.notes[m.notes - 1]
			if res, stop := give_comments(w, hs, x.head, x.heads, .Comment, on); stop {
				return res, {}
			}
		}
		// The hook passes the value of a member whose key it answered `Skip` for, which is judged and given no token.
		pass := false
		if keyed {
			if !p.done && m.meta.kind == .Table && !m.meta.header && !m.meta.dotted && !m.meta.inline && !m.meta.tables && !m.meta.given {
				m.meta.given = true
			}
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
				when H == build.Builder {
					spelled_value(w, m.value)
				}
			}
			tail := u64(0)
			if m.value.kind == .String && m.value.spelling & tape.SPELLING_QUOTED != 0 {
				tail = 3 if style_of(m.value.spelling) >= .Multiline_Double else 1
			}
			f.end = m.value.lo + u64(m.value.n) + tail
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
				// The container is not given, but it takes its step.
				w.steps[0] -= 1
				if w.steps[0] == 0 {
					return stopped(t.lo), {}
				}
			} else {
				// A walk that counts no steps closes the container unread. Its `End` is given to no hook, so the parent
				// takes its end from the tree, and the statements that later add to it are read when the walk needs the
				// next member of the parent.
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
		// Once the text is read whole no walk asks whether a frame is sealed.
		frame := Frame{node = next, last = NIL, end = t.lo}
		if !p.done {
			frame = frame_in(&p.tree, f^, next, t.lo)
		}
		if !frame_push(fs, frame) {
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

// Starts the nest the hook's answer `a` other than `Next` to container `t` asks for, whose frame the walk holds last,
// and runs it, as the value of a key the hook skipped when `pass`. Returns the walk's result with `done`, or else the
// walk is past the container, its `End` given if the hook took the container's token.
@(private)
enter :: proc(w: ^Walk($H, $LAX, $C), hs: ^hook.Regs, a: hook.Action, t: tape.Token, pass: bool, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> (r: hook.Walk_Result, done: bool) {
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

// Runs the nest `w.nest` the walk is in to the close of the container at `w.floor`, or to the end of the text for
// `Rest`, which a hook with `.Skips` and no tokens passes. Gives the container's `End` to the hook unless the container
// was the value of a key the hook skipped, and moves the walk past it. Returns the walk's result with `done`, which a
// window's end, a fault, a stop and the end of the text set.
@(private)
nested :: proc(w: ^Walk($H, $LAX, $C), hs: ^hook.Regs, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> (r: hook.Walk_Result, done: bool) #no_bounds_check {
	when .Skips in C {
		// A walk's hooks are behind a pointer, so a walk with `No_Hooks` has the same layout.
		#assert(size_of(Walk(H, LAX, C)) == size_of(Walk(hook.No_Hooks, LAX, hook.NO_HOOKS_CAPS)))
		none := (^Walk(hook.No_Hooks, LAX, hook.NO_HOOKS_CAPS))(w)
		nest := w.nest
		// A rest has no container of its own to close.
		node := w.frames.data[w.floor].node if nest != .Rest else NIL
		close: tape.Token
		regs := hs^
		#partial switch nest {
		case .Skip, .Pass:
			// Only a walk that counts steps nests a `Pass`, as `run` closes the value of a skipped key in any other.
			when LAX {
				r, close = run(none, w.floor, &regs, hook.no_hook)
			} else {
				r, close = skip_whole(none)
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
		w.frames.data[w.frames.len - 1].end = close.lo + u64(close.n)
		return give_inline(w, hs, notes_of(&w.p.tree, node).inline, on)
	} else {
		return stopped(0), true
	}
}

// Passes the container whose frame the walk holds last, which no step budget counts into: reads statements until no
// later one can add to it, and closes it where the tree says its last member ends.
@(private = "file")
skip_whole :: proc(w: ^Walk($H, false, $C)) -> (r: hook.Walk_Result, close: tape.Token) #no_bounds_check {
	p := w.p
	f := &w.frames.data[w.frames.len - 1]
	// Only a new element of an array of tables can seal what is open, so with none above the container the rest of the
	// text is read, and else statements until one does.
	if !p.done && !f.sealed && !f.tables && !parse_rest(p, false) {
		return p.fail, {}
	}
	for !p.done && !f.sealed {
		if res, ok := read_on(w); !ok {
			return res, {}
		}
	}
	f.end = end_of(&p.tree, p.src, f.node)
	close = end_token(p, f^)
	w.frames.len -= 1
	return hook.walk_result(close.lo + u64(close.n), 0), close
}

// Walks a keep through the inner hook of the hook's `Keeps`, through its `Stubs` under `STUBS` and else its `Whole`:
// under `FIRST` gives it the container `t`, whose frame the walk holds last, and else runs the walk on to the close of
// the container at `w.floor`. `done` is set once the first token stops the walk.
@(private = "file")
keep_in :: #force_inline proc(w: ^Walk($H, $LAX, $C), hs: ^hook.Regs, t: tape.Token, $STUBS, $FIRST: bool) -> (r: hook.Walk_Result, close: tape.Token, done: bool) {
	K :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 3)
	Inner :: intrinsics.type_polymorphic_record_parameter_value(K, 0)
	when STUBS {
		return keep_walk(Inner, intrinsics.type_polymorphic_record_parameter_value(K, 1), intrinsics.type_polymorphic_record_parameter_value(K, 3), FIRST, w, hs, t)
	} else {
		return keep_walk(Inner, intrinsics.type_polymorphic_record_parameter_value(K, 1), intrinsics.type_polymorphic_record_parameter_value(K, 2), FIRST, w, hs, t)
	}
}

// The inner walk reads the inner hook's room when it starts, and the walk the hook's room when it ends, as a hook with
// `.Rooms` is given a node only while its room has place for it, in every walk.
@(private = "file")
keep_walk :: proc($Inner: typeid, $of: proc "contextless" (h: rawptr) -> rawptr, $keep: proc "contextless" (h: rawptr, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $FIRST: bool, w: ^Walk($H, $LAX, $C), hs: ^hook.Regs, t: tape.Token) -> (r: hook.Walk_Result, close: tape.Token, done: bool) {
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
		// The container's step, taken again as its token is given again.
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
