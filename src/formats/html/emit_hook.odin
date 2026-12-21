package html

import "base:intrinsics"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Hook transport layer for `Emitter`: level/room growth, skip/keep delegation, step accounting, and close tracking.

@(private)
flush_kept_open :: proc(e: ^Emitter($H, $LAX)) {
	if e.keep_state == nil {
		return
	}
	for len(e.keep_state.open) > 0 {
		entry := pop(&e.keep_state.open)
		if entry.tag != CONTAINER_ROOT {
			if _, err := append(&e.keep_state.ends, tape.Html_End{node = entry.node, end = tree_node(e.t, u32(entry.tag)).end}); err != nil {
				e.keep_state.oom = true
				e.no_memory = true
				e.stopped = true
				return
			}
		}
	}
}

// Counts skipped nested `.Object` containers under element `n` (inclusive) against `e.steps` when `$LAX`.
@(private, cold)
count_skipped_objects :: proc(e: ^Emitter($H, $LAX), root: u32) {
	t := e.t
	cur := root
	for cur != 0 {
		cn := tree_node(t, cur)
		if .Has_Elem in cn.flags {
			e.steps -= 1
			if e.steps == 0 {
				e.hi = cn.lo
				e.stopped = true
				return
			}
			first_elem := cn.first
			for first_elem != 0 && tree_node(t, first_elem).kind != .Element {
				first_elem = tree_node(t, first_elem).next
			}
			cur = first_elem
			continue
		}
		if cur == root {
			return
		}
		for {
			nxt := tree_node(t, cur).next
			for nxt != 0 && tree_node(t, nxt).kind != .Element {
				nxt = tree_node(t, nxt).next
			}
			if nxt != 0 {
				cur = nxt
				break
			}
			cur = tree_node(t, cur).parent
			if cur == root || cur == 0 {
				return
			}
		}
	}
}

@(private)
ensure_levels :: #force_inline proc(
	h: ^$H,
	regs: ^hook.Regs,
	open_depth: int,
	held_levels: ^int,
	rooms: ^uintptr,
	keeping: bool,
	lo: u64,
) -> bool {
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	when .Levels in C {
		if open_depth >= held_levels^ {
			return levels_grow_for(h, regs, open_depth, held_levels, rooms, keeping, lo)
		}
	}
	return true
}

@(private, cold)
levels_grow_for :: #force_no_inline proc(
	h: ^$H,
	regs: ^hook.Regs,
	open_depth: int,
	held_levels: ^int,
	rooms: ^uintptr,
	keeping: bool,
	lo: u64,
) -> bool {
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	want := max(held_levels^ * 2, open_depth + 1)
	when .Keeps in C {
		if keeping {
			K :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 3)
			Inner :: intrinsics.type_polymorphic_record_parameter_value(K, 0)
			IC :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(Inner, hook.PROTOCOL_FIELD), 0)
			when .Levels in IC {
				inner := (^Inner)(hook.keeps_inner(h))
				if !hook.levels_grow(inner, want, regs, lo) {
					return false
				}
				held_levels^ = hook.levels_held(inner)
				when .Rooms in IC {
					rooms^ = hook.rooms_end(inner)
				}
			}
			return true
		}
	}
	if !hook.levels_grow(h, want, regs, lo) {
		return false
	}
	held_levels^ = hook.levels_held(h)
	when .Rooms in C {
		rooms^ = hook.rooms_end(h)
	}
	return true
}

@(private = "file")
emit_levels_check :: #force_inline proc(
	e: ^Emitter($H, $LAX),
	lo: u64,
) -> bool {
	return ensure_levels(e.h, &e.regs, e.open_depth, &e.held_levels, &e.rooms, e.keep != 0, lo)
}

// Delivers `tok` to `h`'s inner keep hook after growing its room if needed; returns `(action, no_memory)`.
@(private)
keeps_deliver :: #force_inline proc(
	h: ^$H,
	regs: ^hook.Regs,
	tok: tape.Token,
	keep_stubs: bool,
) -> (act: hook.Action, no_memory: bool) {
	K :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 3)
	Inner :: intrinsics.type_polymorphic_record_parameter_value(K, 0)
	IC :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(Inner, hook.PROTOCOL_FIELD), 0)
	when .Rooms in IC {
		if tok.kind != .End && tok.role <= .Key {
			inner := (^Inner)(hook.keeps_inner(h))
			if uintptr(regs.a) == hook.rooms_end(inner) && !hook.rooms_grow(inner, regs, tok.lo) {
				return .Stop, true
			}
		}
	}
	if keep_stubs {
		regs^, act = hook.keeps_give(h, regs^, tok, true)
	} else {
		regs^, act = hook.keeps_give(h, regs^, tok, false)
	}
	return act, false
}

@(private)
give :: proc(
	e: ^Emitter($H, $LAX),
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
	kind: tape.Kind,
	role: tape.Role,
	lo, n: u64,
	spelling: u16 = 0,
	open_tag: u64 = 0,
) -> hook.Action {
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	if e.stopped {
		return .Stop
	}
	when LAX {
		if kind == .Object {
			e.steps -= 1
			if e.steps == 0 {
				e.hi = lo
				e.stopped = true
				return .Stop
			}
		}
	}
	when .Skips in C {
		if e.mute != 0 {
			return .Next
		}
		if e.skip_value && role == .Value && kind != .End {
			e.skip_value = false
			if kind == .Object {
				e.mute = open_tag
				e.mute_end = true
			}
			return .Next
		}
	}
	if n > u64(max(u32)) {
		e.fault_at = lo
		e.wide = true
		e.stopped = true
		return .Stop
	}
	tok := tape.Token{lo = lo, n = u32(n), kind = kind, role = role, spelling = spelling}
	when .Keeps in C {
		if e.keep != 0 {
			if kind == .Object {
				if !emit_levels_check(e, lo) {
					e.hi = lo
					e.no_memory = true
					e.stopped = true
					return .Stop
				}
				e.open_depth += 1
			}
			a, oom := keeps_deliver(e.h, &e.regs, tok, e.keep_stubs)
			if oom {
				e.hi = lo
				e.stopped = true
				return .Stop
			}
			if a == .Stop {
				e.stopped = true
				e.hi = lo + n
				return .Stop
			}
			return a
		}
	}
	when .Levels in C {
		if kind == .Object {
			if !emit_levels_check(e, lo) {
				e.hi = lo
				e.no_memory = true
				e.stopped = true
				return .Stop
			}
			e.open_depth += 1
		}
	}
	when .Rooms in C {
		if kind != .End && role <= .Key && uintptr(e.regs.a) == e.rooms {
			if !hook.rooms_grow(e.h, &e.regs, lo) {
				e.hi = lo
				e.stopped = true
				return .Stop
			}
			e.rooms = hook.rooms_end(e.h)
		}
	}
	a: hook.Action
	e.regs, a = on(e.h, e.regs, tok)
	if a == .Next {
		return .Next
	}
	if a == .Stop {
		e.stopped = true
		e.hi = lo + n
		return .Stop
	}
	when .Skips in C {
		if role == .Key && a == .Skip {
			e.skip_value = true
			return .Next
		}
		if open_tag != 0 {
			#partial switch a {
			case .Skip:
				e.mute = open_tag
				return .Next
			case .Rest:
				e.mute = max(u64)
				return .Next
			case .Keep, .Keep_Stubs:
				when .Keeps in C {
					e.keep = open_tag
					e.keep_stubs = a == .Keep_Stubs
					// `open_depth` already accounted for the outer `.Object`; inner hook also receives this `.Object` as its root.
					ia, oom := keeps_deliver(e.h, &e.regs, tok, e.keep_stubs)
					if oom {
						e.hi = lo
						e.no_memory = true
						e.stopped = true
						return .Stop
					}
					if ia == .Stop {
						e.stopped = true
						e.hi = lo + n
						return .Stop
					}
					// Refresh `held_levels`/`rooms` from the inner hook (matching `records.odin`).
					K :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 3)
					Inner :: intrinsics.type_polymorphic_record_parameter_value(K, 0)
					IC :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(Inner, hook.PROTOCOL_FIELD), 0)
					when .Levels in IC || .Rooms in IC {
						inner := (^Inner)(hook.keeps_inner(e.h))
						when .Levels in IC { e.held_levels = hook.levels_held(inner) }
						when .Rooms in IC { e.rooms = hook.rooms_end(inner) }
					}
					return .Next
				}
			}
		}
	}
	return a
}

@(private)
emit_close :: proc(
	e: ^Emitter($H, $LAX),
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
	open_tag: u64,
	lo: u64,
) -> hook.Action {
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	when .Skips in C {
		if e.mute == open_tag {
			e.mute = 0
			if e.mute_end {
				e.mute_end = false
				return .Next
			}
		}
	}
	when .Keeps in C {
		if e.keep == open_tag {
			if give(e, on, .End, .Value, lo, 0, 0, open_tag) == .Stop {
				return .Stop
			}
			e.keep = 0
			e.keep_stubs = false
			// Refresh outer rooms/levels after finishing inner keep.
			when .Rooms in C {
				e.rooms = hook.rooms_end(e.h)
			}
			when .Levels in C {
				e.held_levels = hook.levels_held(e.h)
			}
			// Outer hook closes its container frame too (`e.open_depth` popped once here).
			e.open_depth -= 1
			if e.mute == max(u64) {
				return .Next
			}
			act: hook.Action
			e.regs, act = on(e.h, e.regs, tape.Token{lo = lo, kind = .End, role = .Value})
			if act == .Stop {
				e.stopped = true
				e.hi = lo
			} else if act == .Rest {
				when .Skips in C {
					e.mute = max(u64)
				}
			}
			return act
		}
	}
	when .Levels in C {
		if e.mute == 0 {
			e.open_depth -= 1
		}
	}
	return give(e, on, .End, .Value, lo, 0, 0, open_tag)
}
