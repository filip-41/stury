package config

import "base:intrinsics"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Shared tree-walk emitters and skip/keep dispatch for configuration codecs (`toml`, `hcl`).

@(private = "file")
Emit_Frame :: struct {
	node:  u32,
	next:  u32,
	keyed: bool,
}

// Fast-path tree emitter for `build.Builder` when room and levels are pre-grown to hold the full tree.
tree_emit_builder :: #force_inline proc(
	nodes: [^]$N,
	notes: [^]$NT,
	comments: [^]$CM,
	src_len: u64,
	alloc: runtime_allocator_alias,
	h: ^build.Builder,
	hs: ^hook.Regs,
	failed: ^bool,
	$NIL: u32,
	$INLINE_FRAMES: int,
	$HAS_NOTES: bool,
	$on: proc "contextless" (h: ^build.Builder, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
	$key_token_fn: proc "contextless" (n: ^N) -> tape.Token,
	$comment_token_fn: proc "contextless" (c: CM, role: tape.Role) -> tape.Token,
	$close_spelling_fn: proc "contextless" (n: ^N) -> u16,
	$is_keyed_fn: proc "contextless" (n: ^N) -> bool,
) -> hook.Walk_Result #no_bounds_check {
	emit_range :: #force_inline proc "contextless" (
		h: ^build.Builder, s: ^hook.Regs, comments: [^]CM, from, count: u32, role: tape.Role,
	) -> (hook.Walk_Result, bool) #no_bounds_check {
		for k in 0 ..< count {
			c := comments[from + k]
			a: hook.Action
			s^, a = on(h, s^, comment_token_fn(c, role))
			if a == .Stop {
				return hook.walk_result(u64(c.lo) + u64(c.n), hook.WALK_STOPPED), true
			}
		}
		return 0, false
	}
	emit_inline :: #force_inline proc "contextless" (
		h: ^build.Builder, s: ^hook.Regs, ic: CM,
	) -> (hook.Walk_Result, bool) #no_bounds_check {
		if ic.n != 0 {
			a: hook.Action
			s^, a = on(h, s^, comment_token_fn(ic, .Comment_Inline))
			if a == .Stop {
				return hook.walk_result(u64(ic.lo) + u64(ic.n), hook.WALK_STOPPED), true
			}
		}
		return 0, false
	}

	s := hs^
	defer hs^ = s

	when HAS_NOTES {
		if rn := nodes[0].notes; rn != 0 {
			x := notes[rn - 1]
			if r, stop := emit_range(h, &s, comments, x.head, x.heads, .Comment); stop {
				return r
			}
		}
	}
	s, _ = on(h, s, tape.Token{kind = .Object})

	inline_ef: [INLINE_FRAMES]Emit_Frame = ---
	ef := raw_data(inline_ef[:])
	ef_cap := INLINE_FRAMES
	ef_heap := false
	defer if ef_heap {
		delete(ef[:ef_cap], alloc)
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
					if r, stop := emit_range(h, &s, comments, x.foot, x.foots, .Comment_Foot); stop {
						return r
					}
				}
			}
			close_tok := tape.Token{lo = src_len, kind = .End} if id == 0 else tape.Token{kind = .End, spelling = close_spelling_fn(&nodes[id])}
			s, _ = on(h, s, close_tok)
			sp -= 1
			if sp == 0 {
				return 0
			}
			when HAS_NOTES {
				if id_notes != 0 {
					if r, stop := emit_inline(h, &s, notes[id_notes - 1].inline); stop {
						return r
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
				if r, stop := emit_range(h, &s, comments, x.head, x.heads, .Comment); stop {
					return r
				}
			}
		}
		if f.keyed {
			s, _ = on(h, s, key_token_fn(m))
		}
		if m.meta.kind == .Scalar {
			s, _ = on(h, s, m.value)
			when HAS_NOTES {
				if m_notes != 0 {
					if r, stop := emit_inline(h, &s, notes[m_notes - 1].inline); stop {
						return r
					}
				}
			}
			continue
		}
		s, _ = on(h, s, tape.Token{lo = m.value.lo, kind = m.value.kind, spelling = m.value.spelling})
		if intrinsics.expect(sp == ef_cap, false) {
			if !stack_grow(&ef, &ef_cap, &ef_heap, sp, alloc) {
				failed^ = true
				return hook.walk_result(m.value.lo, hook.WALK_STOPPED)
			}
		}
		ef[sp] = {node = child, next = m.first, keyed = is_keyed_fn(m)}
		sp += 1
	}
}

@(private = "file")
runtime_allocator_alias :: type_of(build.Builder{}.doc.allocator)

// Starts the nest requested by hook action `a` (other than `.Next`) for container `t` and runs it through `nested`.
tree_enter :: #force_inline proc(
	w: ^$W,
	hs: ^hook.Regs,
	a: hook.Action,
	t: tape.Token,
	pass: bool,
	$C: hook.Capabilities,
	$keep_fn: proc(w: ^W, hs: ^hook.Regs, t: tape.Token, stubs, first: bool) -> (hook.Walk_Result, tape.Token, bool),
	$nested_fn: proc(w: ^W, hs: ^hook.Regs) -> (hook.Walk_Result, bool),
) -> (r: hook.Walk_Result, done: bool) {
	when .Skips in C {
		w.floor = w.frames.len - 1
		#partial switch a {
		case .Skip:       w.nest = .Pass if pass else .Skip
		case .Rest:       w.nest = .Rest
		case .Keep:       w.nest = .Keep
		case .Keep_Stubs: w.nest = .Keep_Stubs
		case:             return hook.walk_result(t.lo, hook.WALK_STOPPED), true
		}
		when .Keeps in C {
			if w.nest == .Keep {
				if r, _, done = keep_fn(w, hs, t, false, true); done {
					return
				}
			} else if w.nest == .Keep_Stubs {
				if r, _, done = keep_fn(w, hs, t, true, true); done {
					return
				}
			}
		} else {
			if w.nest == .Keep || w.nest == .Keep_Stubs {
				return hook.walk_result(t.lo, hook.WALK_STOPPED), true
			}
		}
		return nested_fn(w, hs)
	} else {
		return hook.walk_result(t.lo, hook.WALK_STOPPED), true
	}
}

// Runs `w.nest` to the close of `w.floor` (or end of text for `.Rest`), delivers the closing `.End` unless `.Pass`,
// updates the parent frame's `end` monotonically, and emits any inline comment on the closed container.
tree_nested :: #force_inline proc(
	w: ^$W,
	hs: ^hook.Regs,
	$LAX: bool,
	$C: hook.Capabilities,
	$NIL: u32,
	$NW: typeid,
	$run_none_fn: proc(none: ^NW, floor: int, hs: ^hook.Regs) -> (hook.Walk_Result, tape.Token),
	$skip_whole_fn: proc(none: ^NW) -> (hook.Walk_Result, tape.Token),
	$keep_fn: proc(w: ^W, hs: ^hook.Regs, t: tape.Token, stubs, first: bool) -> (hook.Walk_Result, tape.Token, bool),
	$give_fn: proc(w: ^W, hs: ^hook.Regs, t: tape.Token) -> hook.Action,
	$inline_fn: proc(w: ^W, hs: ^hook.Regs, node: u32) -> (hook.Walk_Result, bool),
) -> (r: hook.Walk_Result, done: bool) #no_bounds_check {
	when .Skips in C {
		#assert(size_of(W) == size_of(NW))
		none := (^NW)(w)
		nest := w.nest
		node := w.frames.data[w.floor].node if nest != .Rest else NIL
		close: tape.Token
		regs := hs^
		#partial switch nest {
		case .Skip, .Pass:
			when LAX {
				r, close = run_none_fn(none, w.floor, &regs)
			} else {
				r, close = skip_whole_fn(none)
			}
		case .Rest:
			r, close = run_none_fn(none, 0, &regs)
			if u8(r) == 0 {
				w.nest = .None
			}
			return r, true
		case .Keep, .Keep_Stubs:
			when .Keeps in C {
				if nest == .Keep {
					r, close, _ = keep_fn(w, hs, {}, false, false)
				} else {
					r, close, _ = keep_fn(w, hs, {}, true, false)
				}
			}
		}
		if u8(r) != 0 {
			return r, true
		}
		w.nest = .None
		if nest != .Pass && give_fn(w, hs, close) == .Stop {
			return hook.walk_result(close.lo + u64(close.n), hook.WALK_STOPPED), true
		}
		if w.frames.len == 0 {
			return hook.walk_result(close.lo + u64(close.n), 0), true
		}
		w.frames.data[w.frames.len - 1].end = max(w.frames.data[w.frames.len - 1].end, close.lo + u64(close.n))
		return inline_fn(w, hs, node)
	} else {
		return hook.walk_result(0, hook.WALK_STOPPED), true
	}
}

// Switches `w.hooks` to the inner keep hook `Inner` for a subtree walk, updating `rooms` and `steps` and restoring on return.
tree_keep_walk :: #force_inline proc(
	$Inner: typeid,
	$of: proc "contextless" (h: rawptr) -> rawptr,
	$LAX, $FIRST: bool,
	w: ^$W,
	hs: ^hook.Regs,
	t: tape.Token,
	$IW: typeid,
	$give_fn: proc(inner: ^IW, hs: ^hook.Regs, tok: tape.Token) -> hook.Action,
	$run_fn: proc(inner: ^IW, floor: int, hs: ^hook.Regs) -> (hook.Walk_Result, tape.Token),
) -> (r: hook.Walk_Result, close: tape.Token, done: bool) {
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(type_of(w.hooks^), hook.PROTOCOL_FIELD), 0)
	IC :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(Inner, hook.PROTOCOL_FIELD), 0)
	#assert(size_of(W) == size_of(IW))
	inner := (^IW)(w)
	hooks := w.hooks
	inner.hooks = (^Inner)(of(hooks))
	when .Rooms in IC {
		inner.rooms = hook.rooms_end(inner.hooks)
	}
	when FIRST {
		when LAX {
			w.steps[0] += 1
		}
		if give_fn(inner, hs, t) == .Stop {
			r, done = hook.walk_result(t.lo, hook.WALK_STOPPED), true
		}
	} else {
		r, close = run_fn(inner, w.floor, hs)
	}
	w.hooks = hooks
	when .Rooms in C {
		w.rooms = hook.rooms_end(hooks)
	}
	return
}
