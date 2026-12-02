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

@(private)
count_skipped_children :: proc(e: ^Emitter($H, $LAX), from: u32) {
	when LAX {
		for c := from; c != 0 && !e.stopped; c = tree_node(e.t, c).next {
			if tree_node(e.t, c).kind == .Element {
				count_skipped_objects(e, c)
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
emit_levels_check :: #force_inline proc(
	e: ^Emitter($H, $LAX),
	lo: u64,
) -> bool {
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	when .Levels in C {
		if e.open_depth >= e.held_levels {
			return emit_levels_grow(e, lo)
		}
	}
	return true
}

@(private, cold)
emit_levels_grow :: #force_no_inline proc(
	e: ^Emitter($H, $LAX),
	lo: u64,
) -> bool {
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	want := max(e.held_levels * 2, e.open_depth + 1)
	when .Levels in C {
		when .Keeps in C {
			if e.keep != 0 {
				K :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 3)
				Inner :: intrinsics.type_polymorphic_record_parameter_value(K, 0)
				IC :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(Inner, hook.PROTOCOL_FIELD), 0)
				when .Levels in IC {
					inner := (^Inner)(hook.keeps_inner(e.h))
					if !hook.levels_grow(inner, want, &e.regs, lo) {
						return false
					}
					e.held_levels = hook.levels_held(inner)
					when .Rooms in IC {
						e.rooms = hook.rooms_end(inner)
					}
					return true
				}
			}
		}
		if !hook.levels_grow(e.h, want, &e.regs, lo) {
			return false
		}
		e.held_levels = hook.levels_held(e.h)
		when .Rooms in C {
			e.rooms = hook.rooms_end(e.h)
		}
	}
	return true
}

@(private)
give_fact :: #force_inline proc(
	e: ^Emitter($H, $LAX),
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
	kind: tape.Kind,
	role: tape.Role,
	lo, n: u64,
	spelling: u16 = 0,
) -> hook.Action {
	return give(e, on, kind, role, lo, n, spelling, 0)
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
			K :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 3)
			Inner :: intrinsics.type_polymorphic_record_parameter_value(K, 0)
			IC :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(Inner, hook.PROTOCOL_FIELD), 0)
			when .Rooms in IC {
				if kind != .End && role <= .Key {
					inner := (^Inner)(hook.keeps_inner(e.h))
					if uintptr(e.regs.a) == hook.rooms_end(inner) && !hook.rooms_grow(inner, &e.regs, lo) {
						e.hi = lo
						e.stopped = true
						return .Stop
					}
				}
			}
			a: hook.Action
			if e.keep_stubs {
				e.regs, a = hook.keeps_give(e.h, e.regs, tok, true)
			} else {
				e.regs, a = hook.keeps_give(e.h, e.regs, tok, false)
			}
			if a == .Stop {
				e.stopped = true
				e.hi = lo + n
				return .Stop
			}
			return a
		}
	}
	if kind == .Object {
		if !emit_levels_check(e, lo) {
			e.hi = lo
			e.no_memory = true
			e.stopped = true
			return .Stop
		}
		e.open_depth += 1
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
					K :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 3)
					Inner :: intrinsics.type_polymorphic_record_parameter_value(K, 0)
					IC :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(Inner, hook.PROTOCOL_FIELD), 0)
					when .Rooms in IC {
						inner := (^Inner)(hook.keeps_inner(e.h))
						if uintptr(e.regs.a) == hook.rooms_end(inner) && !hook.rooms_grow(inner, &e.regs, lo) {
							e.hi = lo
							e.no_memory = true
							e.stopped = true
							return .Stop
						}
					}
					ia: hook.Action
					if e.keep_stubs {
						e.regs, ia = hook.keeps_give(e.h, e.regs, tok, true)
					} else {
						e.regs, ia = hook.keeps_give(e.h, e.regs, tok, false)
					}
					if ia == .Stop {
						e.stopped = true
						e.hi = lo + n
						return .Stop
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
			return act
		}
	}
	if e.mute == 0 {
		e.open_depth -= 1
	}
	return give(e, on, .End, .Value, lo, 0, 0, open_tag)
}
