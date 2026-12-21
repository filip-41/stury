package toml

import "base:intrinsics"
import "stury:lib/codec/config"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Tree emission loops for `Walk`: dedicated builder emitter (`emit_builder`), incremental `run`, and skip/keep nesting.

// Direct tree emitter for `build.Builder` when the entire text is parsed (`p.done && !LAX`),
// with room and levels pre-grown to hold the tree.
@(private)
emit_builder :: proc(
	w: ^Walk(build.Builder, false, build.BUILDER_CAPS),
	hs: ^hook.Regs,
	$HAS_NOTES: bool,
	$on: proc "contextless" (h: ^build.Builder, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> hook.Walk_Result #no_bounds_check {
	p := w.p
	close_spelling :: #force_inline proc "contextless" (n: ^Table_Node) -> u16 {
		if n.meta.kind == .Table && !n.meta.header && !n.meta.dotted && !n.meta.inline && !n.meta.tables {
			return STYLE_IMPLICIT
		}
		return n.value.spelling
	}
	is_keyed :: #force_inline proc "contextless" (n: ^Table_Node) -> bool { return n.meta.kind == .Table }
	r := config.tree_emit_builder(
		raw_data(p.tree.nodes), raw_data(p.tree.notes), raw_data(p.tree.comments),
		u64(len(p.src)), p.tree.allocator, w.hooks, hs, &w.failed,
		NIL, INLINE_WALK_FRAMES, HAS_NOTES,
		on, key_token, comment_token, close_spelling, is_keyed,
	)
	if u8(r) == 0 {
		w.has_date = p.tree.has_date
	}
	return r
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
			fs.data[fs.len - 1].end = max(fs.data[fs.len - 1].end, close.lo + u64(close.n))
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
			_, tail := bounds(p.src, m.value)
			f.end = max(f.end, m.value.lo + u64(m.value.n) + u64(tail))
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
		if !config.frame_push(fs, frame) {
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
nested :: proc(w: ^Walk($H, $LAX, $C), hs: ^hook.Regs, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> (r: hook.Walk_Result, done: bool) #no_bounds_check {
	when .Skips in C {
		NW :: Walk(hook.No_Hooks, LAX, hook.NO_HOOKS_CAPS)
		run_none :: #force_inline proc(none: ^NW, floor: int, hs: ^hook.Regs) -> (hook.Walk_Result, tape.Token) { return run(none, floor, hs, hook.no_hook) }
		skip_fn :: #force_inline proc(none: ^NW) -> (hook.Walk_Result, tape.Token) {
			when LAX { return 0, {} } else { return skip_whole(none) }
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

@(private = "file")
keep_walk :: proc($Inner: typeid, $of: proc "contextless" (h: rawptr) -> rawptr, $keep: proc "contextless" (h: rawptr, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $FIRST: bool, w: ^Walk($H, $LAX, $C), hs: ^hook.Regs, t: tape.Token) -> (r: hook.Walk_Result, close: tape.Token, done: bool) {
	IC :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(Inner, hook.PROTOCOL_FIELD), 0)
	IW :: Walk(Inner, LAX, IC)
	on :: #force_inline proc "contextless" (h: ^Inner, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) { return keep(h, s, t) }
	give_fn :: #force_inline proc(inner: ^IW, hs: ^hook.Regs, tok: tape.Token) -> hook.Action { return give(inner, hs, tok, on) }
	run_fn :: #force_inline proc(inner: ^IW, floor: int, hs: ^hook.Regs) -> (hook.Walk_Result, tape.Token) { return run(inner, floor, hs, on) }
	return config.tree_keep_walk(Inner, of, LAX, FIRST, w, hs, t, IW, give_fn, run_fn)
}
