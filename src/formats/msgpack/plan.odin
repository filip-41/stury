package msgpack

import "base:intrinsics"
import "stury:lib/base/spell"
import "stury:lib/codec/binary"
import "stury:lib/core/tape"
import "stury:lib/ops/build"
import "stury:lib/ops/typed"

// Parallel work-partition planning (`plan_parts`) and single-pass speculative validation (`pass_run`)
// over MessagePack wire bytes for multi-threaded `validate`, `build`, and root-array `unmarshal`.

@(private = "file")
SEAM_LEVELS :: WALK_LEVELS - 1

@(private)
VAL_LEVELS :: 128

@(private)
Part_Plan :: binary.Plan

@(private)
Pass_End :: binary.Pass_End

@(private)
Pass :: struct($RELATIVE: bool, $VALIDATE: bool = false) {
	i, d, top: u64,
	c:         int, // Open container depth in plan mode; peak nesting depth in validate mode.
	stack:     [VAL_LEVELS when VALIDATE else SEAM_LEVELS]Level,
	counts:    [int(RELATIVE && !VALIDATE)]build.Part,
	closed:    [int(RELATIVE)]u64, // completed items given back to the virtual parent level
}

#assert(size_of(Pass(false)) <= 32 * 1024)
#assert(size_of(Pass(true, true)) <= 2 * 1024)

@(private = "file")
VIRTUAL :: u64(1) << 55

@(private)
pass_start :: proc "contextless" (st: ^Pass($RELATIVE, $VALIDATE), i: u64) {
	st.i, st.d, st.c = i, 0, 0
	when RELATIVE {
		st.top = VIRTUAL
		when !VALIDATE {
			st.counts[0] = {}
		}
		st.closed[0] = 0
	} else {
		st.top = 0
	}
}

@(private)
is_mp_container :: #force_inline proc "contextless" (b: u8) -> bool {
	return (b >= 0x80 && b <= 0x9f) || (b >= 0xdc && b <= 0xdf)
}

// Comptime-specialized MessagePack pass over `src[st.i:stop]` for either header planning (`!VALIDATE`) or
// single-pass speculative validation (`VALIDATE`). When `VALIDATE && !RELATIVE` and `stop_below_d != 0`,
// stops once `d < stop_below_d`.
@(private)
pass_run :: proc(
	src: []u8,
	$S: Spec,
	$RELATIVE: bool,
	$VALIDATE: bool,
	st: ^Pass(RELATIVE, VALIDATE),
	stop: u64,
	plan: ^Part_Plan = nil,
	lax_utf8 := false,
	stop_below_d: u64 = 0,
) -> Pass_End #no_bounds_check {
	STRICT :: VALIDATE && S == .Compact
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
	when !VALIDATE {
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
		when !VALIDATE && !RELATIVE {
			if i >= cut && d > 0 && top & (FLAG_OBJECT | 1) != FLAG_OBJECT | 1 {
				part.to = int(i)
				if !binary.plan_seam(plan, i, top, c, stack[:d], FLAG_OBJECT, 0) {
					return .Failed
				}
				part = &plan.parts[len(plan.parts) - 1]
				cut = binary.seam_cut(plan, n)
			}
		}
		b := src[i]
		cls := CLASS[b]
		key_due := key_is_due(top)
		if key_due && cls & KEY_OK == 0 {
			return .Ended
		}
		switch Class(cls & 15) {
		case .Fixint, .Nil, .False, .True:
			i += 1
			when !VALIDATE { part.nodes += 1 }
		case .Uint_N, .Int_N:
			wlen := wlen_of(cls)
			when STRICT {
				arg, ok := read_arg(src, i, wlen)
				if !ok || !(compact_uint_ok(b, arg) if b < 0xd0 else compact_int_ok(b, typed.sign_extend(arg, int(wlen)))) {
					return .Ended
				}
			} else {
				if u64(wlen) > n - i - 1 {
					return .Ended
				}
			}
			i += 1 + u64(wlen)
			when !VALIDATE { part.nodes += 1 }
		case .Float:
			wlen := u64(8) if b == 0xcb else u64(4)
			if wlen > n - i - 1 {
				return .Ended
			}
			when STRICT {
				if b == 0xcb && binary.double_fits_single(u64(intrinsics.unaligned_load((^u64be)(raw_data(src)[i + 1:])))) {
					return .Ended
				}
			}
			i += 1 + wlen
			when !VALIDATE { part.nodes += 1 }
		case .Fixstr:
			arg := u64(b & 0x1f)
			q := i + 1
			if arg > n - q {
				return .Ended
			}
			when VALIDATE {
				if !spell.ascii_16(src, q, arg) {
					if bad, _ := spell.text_scan(src, q, arg, lax_utf8); bad >= 0 {
						return .Ended
					}
				}
			}
			i = q + arg
			when !VALIDATE { part.nodes += 1 }
		case .Str_N:
			wlen := wlen_of(cls)
			arg, ok := read_arg(src, i, wlen)
			hl := u64(1 + wlen)
			if !ok || arg > n - i - hl {
				return .Ended
			}
			when STRICT {
				if !compact_str_ok(b, arg) {
					return .Ended
				}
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
			when !VALIDATE { part.nodes += 1 }
		case .Bin_N:
			wlen := wlen_of(cls)
			arg, ok := read_arg(src, i, wlen)
			hl := u64(1 + wlen)
			if !ok || arg > n - i - hl {
				return .Ended
			}
			when STRICT {
				if !compact_bin_ok(b, arg) {
					return .Ended
				}
			}
			i += hl + arg
			when !VALIDATE { part.nodes += 1 }
		case .Fixext, .Ext_N:
			arg, hl: u64
			if b >= 0xd4 {
				hl = 2
				arg = u64(1) << (b - 0xd4)
				if hl > n - i || arg > n - i - hl {
					return .Ended
				}
			} else {
				wlen := wlen_of(cls)
				ok: bool
				arg, ok = read_arg(src, i, wlen)
				hl = u64(2 + wlen)
				if !ok || hl > n - i || arg > n - i - hl {
					return .Ended
				}
				when STRICT {
					if !compact_ext_ok(b, arg) {
						return .Ended
					}
				}
			}
			when VALIDATE {
				q := i + hl
				if i8(src[q - 1]) == -1 {
					sec, nsec, ts_ok := timestamp_decode(src[q:q + arg])
					if !ts_ok || (STRICT && !timestamp_preferred(arg, sec, nsec)) {
						return .Ended
					}
				}
			}
			i += hl + arg
			when !VALIDATE {
				part.comments += 1
				part.nodes += 1
			}
		case .Fixarray, .Fixmap, .Container_N:
			if d == MAX_D {
				return .Failed
			}
			hl, arg, pair: u64
			if b < 0xa0 {
				hl = 1
				arg = u64(b & 0x0f)
				pair = u64(b < 0x90)
			} else {
				wlen := wlen_of(cls)
				ok: bool
				arg, ok = read_arg(src, i, wlen)
				if !ok {
					return .Ended
				}
				when STRICT {
					if !compact_container_ok(b, arg) {
						return .Ended
					}
				}
				hl = u64(1 + wlen)
				pair = u64(b >= 0xde)
			}
			if arg > (n - i - hl) >> pair {
				return .Ended
			}
			i += hl
			when !VALIDATE {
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
		case .Reserved:
			return .Ended
		}
		for d > 0 {
			top -= 1
			if top & COUNT_MASK != 0 {
				break
			}
			when !VALIDATE { c -= 1 }
			d -= 1
			top = stack[d].frame
		}
		if d == 0 {
			when RELATIVE {
				if top & COUNT_MASK == 0 {
					return .Ended
				}
				top -= 1
				st.closed[0] += 1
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
	return .Stopped
}

@(private)
plan_run :: #force_inline proc(src: []u8, $RELATIVE: bool, st: ^Pass(RELATIVE), stop: u64, plan: ^Part_Plan) -> Pass_End {
	return pass_run(src, .Msgpack, RELATIVE, false, st, stop, plan)
}

@(private = "file")
plan_carry :: proc(st: ^Pass(false), sm: ^Pass(true)) -> bool {
	return binary.pass_complete(st, sm.closed[0], COUNT_MASK, 0).closed
}

@(private)
plan_parts :: proc(src: []u8, want: int, plan: ^Part_Plan, runner: ^tape.Runner) -> bool {
	start_rel :: proc "contextless" (st: ^Pass(true), i: u64) { pass_start(st, i) }
	start_abs :: proc "contextless" (st: ^Pass(false), i: u64) { pass_start(st, i) }
	run_rel :: proc(src: []u8, st: ^Pass(true), stop: u64) -> Pass_End { return plan_run(src, true, st, stop, nil) }
	run_abs :: proc(src: []u8, st: ^Pass(false), stop: u64, plan: ^Part_Plan) -> Pass_End { return plan_run(src, false, st, stop, plan) }
	return binary.plan_chunks(src, want, plan, runner, Pass(true), Pass(false), SEAM_LEVELS, 0, is_mp_container, start_rel, start_abs, run_rel, run_abs, plan_carry)
}
