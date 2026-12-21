package cbor

import "stury:lib/base/spell"
import "stury:lib/codec/binary"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Parallel work-partition planning over CBOR headers (`plan_parts`) for multi-threaded `validate`, `build`, and `unmarshal`.

@(private = "file")
SEAM_LEVELS :: WALK_LEVELS - 1

@(private)
VAL_LEVELS :: 128

@(private)
Pass :: struct($S: Spec, $RELATIVE: bool, $VALIDATE: bool = false) {
	i, d, top: u64,
	c:         int, // Open container depth in plan mode; peak nesting depth in validate mode.
	stack:     [VAL_LEVELS when VALIDATE else SEAM_LEVELS]Level(S),
	counts:    [int(RELATIVE && !VALIDATE)]build.Part,
	runs:      [int(RELATIVE) * (VAL_LEVELS + 1)]u64,
	breaks:    [int(RELATIVE)]int,
	// In a spec that orders keys, the spans of the last two items completed in the virtual level since its last break.
	tail:      [int(RELATIVE && !VALIDATE && S >= .Deterministic)][2][2]u64,
}

#assert(size_of(Pass(.Length_First, false)) <= 32 * 1024)
#assert(size_of(Pass(.Length_First, true, false)) <= 32 * 1024)

@(private = "file")
VIRTUAL :: FLAG_INDEF | INDEF_COUNT

@(private)
pass_start :: proc "contextless" (st: ^Pass($S, $RELATIVE, $VALIDATE), i: u64) {
	st.i, st.d, st.c = i, 0, 0
	when RELATIVE {
		st.top = VIRTUAL
		when !VALIDATE {
			st.counts[0] = {}
		}
		st.breaks[0] = 0
		when !VALIDATE && S >= .Deterministic {
			st.tail[0] = {}
		}
	} else {
		st.top = 0
	}
}

@(private)
pass_head :: #force_inline proc "contextless" (src: []u8, i: u64, ai: u8, $CHECK_SHORT: bool) -> (arg, hl: u64, ok: bool) #no_bounds_check {
	if ai < 24 {
		return u64(ai), 1, true
	}
	arg, hl, ok = read_head_wide(src, i, ai)
	when CHECK_SHORT {
		ok = ok && shortest(ai, arg)
	}
	return
}

// Comptime-specialized CBOR pass over `src[st.i:stop]` for either header planning (`!VALIDATE`) or single-pass
// speculative validation (`VALIDATE`). When `VALIDATE && !RELATIVE` and `stop_below_d != 0`, stops once `d < stop_below_d`.
@(private)
pass_run :: proc(
	src: []u8,
	$S: Spec,
	$RELATIVE: bool,
	$VALIDATE: bool,
	st: ^Pass(S, RELATIVE, VALIDATE),
	stop: u64,
	plan: ^binary.Plan = nil,
	lax_utf8 := false,
	stop_below_d: u64 = 0,
	$STOP_AT_ITEM: bool,
) -> binary.Pass_End #no_bounds_check {
	STRICT :: S != .Cbor
	CHECK_SHORT :: (VALIDATE || STOP_AT_ITEM) && STRICT
	COUNT_PARTS :: !VALIDATE && !STOP_AT_ITEM
	MAX_D :: u64(VAL_LEVELS) when VALIDATE else u64(SEAM_LEVELS)
	n := u64(len(src))
	i, d, top := st.i, st.d, st.top
	when VALIDATE {
		max_d := u64(st.c)
		defer st.i, st.d, st.top, st.c = i, d, top, int(max_d)
	} else {
		c := st.c
		defer st.i, st.d, st.top, st.c = i, d, top, c
	}
	stack := &st.stack
	when COUNT_PARTS {
		part: ^build.Part
		when RELATIVE {
			part = &st.counts[0]
		} else {
			scratch_part: build.Part
			part = &plan.parts[len(plan.parts) - 1] if plan != nil else &scratch_part
			cut := binary.seam_cut(plan, n)
		}
	}
	for i < stop {
		when COUNT_PARTS && !RELATIVE {
			if i >= cut && d > 0 && top & FLAG_TAG == 0 && top & (FLAG_OBJECT | 1) != FLAG_OBJECT | 1 && src[i] != 0xff {
				part.to = int(i)
				if !binary.plan_seam(plan, i, top, c, stack[:d], FLAG_OBJECT, FLAG_TAG) {
					return .Failed
				}
				part = &plan.parts[len(plan.parts) - 1]
				cut = binary.seam_cut(plan, n)
			}
		}
		when S >= .Deterministic {
			start := i
		}
		b := src[i]
		ai := b & 31
		key_due := key_is_due(top)
		if key_due && b - 0x80 < 0x7f {
			return .Ended
		}
		switch Class(u8(CLASS[b]) & 15) {
		case .Int:
			_, hl, ok := pass_head(src, i, ai, CHECK_SHORT)
			if !ok {
				return .Ended
			}
			i += hl
			when COUNT_PARTS { part.nodes += 1 }
		case .Text:
			arg, hl, ok := pass_head(src, i, ai, CHECK_SHORT)
			if !ok || arg > n - i - hl || ((VALIDATE || STOP_AT_ITEM) && arg > u64(max(u32))) {
				return .Ended
			}
			q := i + hl
			when VALIDATE {
				if !spell.ascii_16(src, q, arg) {
					if bad, _ := spell.text_scan(src, q, arg, lax_utf8); bad >= 0 {
						return .Ended
					}
				}
			}
			i = q + arg
			when COUNT_PARTS { part.nodes += 1 }
		case .Bytes:
			arg, hl, ok := pass_head(src, i, ai, CHECK_SHORT)
			if !ok || arg > n - i - hl || ((VALIDATE || STOP_AT_ITEM) && arg > u64(max(u32))) {
				return .Ended
			}
			i += hl + arg
			when COUNT_PARTS { part.nodes += 1 }
		case .Array, .Map:
			if d == MAX_D {
				return .Failed
			}
			arg, hl, ok := pass_head(src, i, ai, CHECK_SHORT)
			pair := u64(b >> 5) & 1
			if !ok || arg > (n - i - hl) >> pair {
				return .Ended
			}
			i += hl
			when COUNT_PARTS {
				part.nodes += 1
				c += 1
				part.levels = max(part.levels, c)
			}
			stack[d] = {frame = top}
			d += 1
			when VALIDATE { max_d = max(max_d, d) }
			top = frame_of(arg, pair)
			if arg != 0 {
				continue
			}
		case .Indefinite_Container:
			when CHECK_SHORT {
				return .Ended
			} else {
				if d == MAX_D {
					return .Failed
				}
				i += 1
				when COUNT_PARTS {
					part.nodes += 1
					c += 1
					part.levels = max(part.levels, c)
				}
				stack[d] = {frame = top}
				d += 1
				when VALIDATE { max_d = max(max_d, d) }
				top = indefinite_frame(u64(b >> 5) & 1)
				continue
			}
		case .False, .True, .Null, .Simple:
			i += 1
			when COUNT_PARTS { part.nodes += 1 }
		case .Simple_8:
			if i + 2 > n || ((VALIDATE || STOP_AT_ITEM) && src[i + 1] < 32) {
				return .Ended
			}
			i += 2
			when COUNT_PARTS { part.nodes += 1 }
		case .Float:
			wide := u64(1) << (ai - 24)
			if i + 1 + wide > n {
				return .Ended
			}
			when CHECK_SHORT {
				if float_fault(src[i + 1:i + 1 + wide], S) != .None {
					return .Ended
				}
			}
			i += 1 + wide
			when COUNT_PARTS { part.nodes += 1 }
		case .Tag:
			tag, hl, ok := pass_head(src, i, ai, CHECK_SHORT)
			if !ok || i + hl >= n {
				return .Ended
			}
			i += hl
			when COUNT_PARTS { part.comments += 1 }
			if tag >= 2 && tag <= 5 {
				r := folded(src, i, tag, STRICT)
				if r.fault != 0 {
					return .Ended
				}
				i = r.end
				when COUNT_PARTS { part.nodes += 1 }
				break
			}
			when VALIDATE || (STOP_AT_ITEM && STRICT) {
				if tag_content_fault(src, i, tag) != NO_FAULT {
					return .Ended
				}
			}
			if d == MAX_D {
				return .Failed
			}
			stack[d] = {frame = top}
			d += 1
			when VALIDATE { max_d = max(max_d, d) }
			top = FLAG_TAG | 1
			continue
		case .Indefinite_String:
			when VALIDATE {
				when STRICT {
					return .Ended
				} else {
					s := string_item(src, i, b >> 5, lax_utf8)
					if s.fault != 0 {
						return .Ended
					}
					i = s.end
				}
			} else when CHECK_SHORT {
				return .Ended
			} else {
				end, ok := skip_indef_string(src, i, n, b >> 5)
				if !ok {
					return .Ended
				}
				i = end
				when COUNT_PARTS { part.nodes += 1 }
			}
		case .Break:
			when RELATIVE {
				if d == 0 {
					k := st.breaks[0]
					if k == len(st.runs) {
						return .Ended
					}
					st.runs[k] = INDEF_COUNT - (top & COUNT_MASK)
					st.breaks[0] += 1
					when !VALIDATE && S >= .Deterministic {
						st.tail[0] = {}
					}
					top = VIRTUAL
					i += 1
					continue
				}
			}
			if break_refused(top) {
				return .Ended
			}
			i += 1
			top = top & ~COUNT_MASK | 1
		case .Reserved:
			return .Ended
		}
		when S >= .Deterministic {
			if key_due && !keys_ordered(src, &stack[d - 1].prev[0], start, i, S) {
				return .Ended
			}
		}
		when !VALIDATE && RELATIVE && S >= .Deterministic {
			scalar := d == 0
		}
		for d > 0 {
			top -= 1
			if top & COUNT_MASK != 0 {
				break
			}
			when COUNT_PARTS { c -= int(top & FLAG_TAG == 0) }
			d -= 1
			top = stack[d].frame
		}
		if d == 0 {
			when RELATIVE {
				top -= 1
				when !VALIDATE && S >= .Deterministic {
					st.tail[0][0] = st.tail[0][1]
					st.tail[0][1] = {start, i} if scalar else {}
				}
			} else when STOP_AT_ITEM {
				return .Stopped
			} else {
				return .Ended
			}
		}
		when VALIDATE {
			if stop_below_d != 0 && d < stop_below_d {
				return .Stopped
			}
		}
	}
	return .Ended when STOP_AT_ITEM else .Stopped
}

@(private = "file")
plan_carry :: proc($S: Spec, st: ^Pass(S, false), sm: ^Pass(S, true)) -> bool {
	virtual := sm.top if sm.d == 0 else sm.stack[0].frame
	breaks := sm.breaks[0]
	for k in 0 ..= breaks {
		got := binary.pass_complete(st, sm.runs[k] if k < breaks else INDEF_COUNT - (virtual & COUNT_MASK), COUNT_MASK, FLAG_TAG)
		if got.closed {
			return true
		}
		if k < breaks {
			if break_refused(st.top) {
				return true
			}
			st.top = st.top & ~COUNT_MASK | 1
			if binary.pass_complete(st, 1, COUNT_MASK, FLAG_TAG).closed {
				return true
			}
		} else {
			when S >= .Deterministic {
				if st.d > 0 && st.top & FLAG_OBJECT != 0 {
					for j := got.items; j > 0 && j + 2 > got.items; j -= 1 {
						at := j + u64(got.child)
						span := sm.tail[0][1 - (got.items - j)]
						if (got.wait0 - (at - 1)) & 1 == 0 {
							if span != {} {
								st.stack[st.d - 1].prev[0] = span
							}
							break
						}
					}
				}
			}
		}
	}
	return false
}

@(private)
is_container_head :: #force_inline proc "contextless" (b: u8) -> bool {
	return b >> 5 | 1 == 5
}

@(private)
plan_parts :: proc(src: []u8, $S: Spec, want: int, plan: ^binary.Plan, runner: ^tape.Runner) -> bool {
	start_rel :: proc "contextless" (st: ^Pass(S, true), i: u64) { pass_start(st, i) }
	start_abs :: proc "contextless" (st: ^Pass(S, false), i: u64) { pass_start(st, i) }
	run_rel :: proc(src: []u8, st: ^Pass(S, true), stop: u64) -> binary.Pass_End { return pass_run(src, S, true, false, st, stop, STOP_AT_ITEM = false) }
	run_abs :: proc(src: []u8, st: ^Pass(S, false), stop: u64, plan: ^binary.Plan) -> binary.Pass_End { return pass_run(src, S, false, false, st, stop, plan, STOP_AT_ITEM = false) }
	carry :: proc(st: ^Pass(S, false), sm: ^Pass(S, true)) -> bool { return plan_carry(S, st, sm) }
	return binary.plan_chunks(src, want, plan, runner, Pass(S, true), Pass(S, false), SEAM_LEVELS, FLAG_TAG, is_container_head, start_rel, start_abs, run_rel, run_abs, carry)
}
