package msgpack

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/spell"
import "stury:lib/codec/binary"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"

// Iterative zero-recursion walk of a MessagePack item, checking wire validity, UTF-8, `.Compact` rules,
// timestamps, and depth/node/step budgets while feeding tokens to the hook.

@(private)
give :: #force_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), hs: ^hook.Regs, t: tape.Token, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), d: u64 = 0) -> hook.Action {
	when .Rooms in C {
		if t.kind != .End && t.role <= .Key && uintptr(hs.a) == w.rooms && !grow_room(w, hs, t.lo) {
			return .Stop
		}
	}
	when LAX {
		if t.kind > .Plain && t.kind != .End {
			w.steps[0] -= 1
			if w.steps[0] == 0 {
				return .Stop
			}
		}
	}
	when .Windows in C {
		if s := w.piece[0]; s != nil && !piece_track(w, s, t, d) {
			return .Stop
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

@(private = "file")
grow_room :: #force_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), hs: ^hook.Regs, at: u64) -> bool {
	r := hs^
	ok := grow_room_cold(w, &r, at)
	hs^ = r
	return ok
}

@(private = "file", cold)
grow_room_cold :: #force_no_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), hs: ^hook.Regs, at: u64) -> bool {
	when .Rooms in C {
		if !hook.rooms_grow(w.hooks, hs, at) {
			return false
		}
		w.rooms = hook.rooms_end(w.hooks)
	}
	return true
}

// Walks the item starting at `lo` iteratively. Returns one past the item's last byte, or fault/stop.
@(private)
run :: proc "contextless" (w: ^Walk($S, $H, $LAX, $C), lo, d0, top0: u64, regs: ^hook.Regs, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), passing0 := false) -> hook.Walk_Result #no_bounds_check {
	STRICT :: S == .Compact
	src := w.src
	n := u64(len(src))
	hs := regs^
	defer regs^ = hs
	i, d, top := lo, d0, top0
	when .Skips in C && .Expects not_in C {
		if intrinsics.expect(passing0, false) {
			if i >= n {
				return short(w, i, d, top, true)
			}
			r := judge_item(w, i, d, 0, 0)
			if u8(r) != 0 {
				return nested(w, r, .Pass, i, d, top)
			}
			i = u64(r) >> 16
			if end := count_down(w, &hs, i, &d, &top, on); end != 0 {
				return end
			}
		}
	}
	passing := false
	when .Skips in C && .Expects in C {
		passing = passing0
	}
	for {
		if i >= n {
			return short(w, i, d, top, passing)
		}
		when .Skips in C && .Expects in C {
			if intrinsics.expect(passing, false) {
				passing = false
				r := skip_value(w, i, d)
				if u8(r) != 0 {
					return nested(w, r, .Pass, i, d, top)
				}
				i = u64(r) >> 16
				if end := count_down(w, &hs, i, &d, &top, on); end != 0 {
					return end
				}
				continue
			}
		}
		start := i
		b := src[i]
		cls := CLASS[b]
		key_due := key_is_due(top)
		role := tape.Role.Key if key_due else .Value
		a := hook.Action.Next
		if key_due && cls & KEY_OK == 0 {
			return fault(i, .Bad_Char, .Bad_Key)
		}
		switch Class(cls & 15) {
		case .Fixint:
			i += 1
			if a = give(w, &hs, {lo = start, n = 1, kind = .Number, role = role, spelling = NUMBER_INT}, on); a == .Stop {
				return hook.walk_result(i, hook.WALK_STOPPED)
			}
		case .Uint_N:
			wlen := u8(1) << (b & 3)
			arg, ok := read_arg(src, i, wlen)
			if !ok {
				return short(w, start, d, top, false)
			}
			if STRICT && !compact_uint_ok(b, arg) {
				return fault(i, .Bad_Char, .Not_Preferred)
			}
			hl := u64(1 + wlen)
			i += hl
			if a = give(w, &hs, {lo = start, n = u32(hl), kind = .Number, role = role, spelling = NUMBER_INT}, on); a == .Stop {
				return hook.walk_result(i, hook.WALK_STOPPED)
			}
		case .Int_N:
			wlen := u8(1) << (b & 3)
			arg, ok := read_arg(src, i, wlen)
			if !ok {
				return short(w, start, d, top, false)
			}
			if STRICT && !compact_int_ok(b, typed.sign_extend(arg, int(wlen))) {
				return fault(i, .Bad_Char, .Not_Preferred)
			}
			hl := u64(1 + wlen)
			i += hl
			if a = give(w, &hs, {lo = start, n = u32(hl), kind = .Number, role = role, spelling = NUMBER_INT}, on); a == .Stop {
				return hook.walk_result(i, hook.WALK_STOPPED)
			}
		case .Fixstr:
			arg := u64(b & 0x1f)
			q := i + 1
			if arg > n - q {
				return short(w, start, d, top, false)
			}
			when .Expects in C {
				if key_due && expected_ascii_text(hs.b, src, q, arg) {
					i = q + arg
					hs.b += hook.EXPECTED_STRIDE
					break
				}
			}
			t := tape.Token{lo = q, n = u32(arg), kind = .String, role = role, spelling = head_spelling(1)}
			if !spell.ascii_16(src, q, arg) {
				bad, lax := spell.text_scan(src, q, arg, w.lax_utf8)
				if bad >= 0 {
					return fault(q + u64(bad), .Bad_Char, .Invalid_Utf8)
				}
				if lax {
					w.tolerated = true
					t.spelling |= tape.SPELLING_DECODE | tape.SPELLING_LAX
				}
			}
			i = q + arg
			if a = give(w, &hs, t, on); a == .Stop {
				return hook.walk_result(i, hook.WALK_STOPPED)
			}
		case .Str_N:
			wlen := u8(1) << (b - 0xd9)
			arg, ok := read_arg(src, i, wlen)
			hl := u64(1 + wlen)
			if !ok || arg > n - i - hl {
				return short(w, start, d, top, false)
			}
			if STRICT && !compact_str_ok(b, arg) {
				return fault(i, .Bad_Char, .Not_Preferred)
			}
			q := i + hl
			t := tape.Token{lo = q, n = u32(arg), kind = .String, role = role, spelling = head_spelling(hl)}
			if !spell.ascii_16(src, q, arg) {
				bad, lax := spell.text_scan(src, q, arg, w.lax_utf8)
				if bad >= 0 {
					return fault(q + u64(bad), .Bad_Char, .Invalid_Utf8)
				}
				if lax {
					w.tolerated = true
					t.spelling |= tape.SPELLING_DECODE | tape.SPELLING_LAX
				}
			}
			i = q + arg
			when .Expects in C {
				if key_due && binary.expected_text(hs.b, src, q, arg) {
					hs.b += hook.EXPECTED_STRIDE
					break
				}
			}
			if a = give(w, &hs, t, on); a == .Stop {
				return hook.walk_result(i, hook.WALK_STOPPED)
			}
		case .Bin_N:
			wlen := u8(1) << (b - 0xc4)
			arg, ok := read_arg(src, i, wlen)
			hl := u64(1 + wlen)
			if !ok || arg > n - i - hl {
				return short(w, start, d, top, false)
			}
			if STRICT && !compact_bin_ok(b, arg) {
				return fault(i, .Bad_Char, .Not_Preferred)
			}
			q := i + hl
			spelling := head_spelling(hl) | (tape.SPELLING_DECODE if key_due else 0)
			i = q + arg
			if a = give(w, &hs, {lo = q, n = u32(arg), kind = .Bytes, role = role, spelling = spelling}, on); a == .Stop {
				return hook.walk_result(i, hook.WALK_STOPPED)
			}
		case .Fixext, .Ext_N:
			arg, hl: u64
			if b >= 0xd4 {
				hl = 2
				arg = u64(1) << (b - 0xd4)
				if hl > n - i || arg > n - i - hl {
					return short(w, start, d, top, false)
				}
			} else {
				wlen := u8(1) << (b - 0xc7)
				ok: bool
				arg, ok = read_arg(src, i, wlen)
				hl = u64(2 + wlen)
				if !ok || hl > n - i || arg > n - i - hl {
					return short(w, start, d, top, false)
				}
				if STRICT && !compact_ext_ok(b, arg) {
					return fault(start, .Bad_Char, .Not_Preferred)
				}
			}
			q := i + hl
			ext_type := i8(src[q - 1])
			vkind := tape.Kind.Bytes
			vspell := STR_EXT
			if ext_type == -1 {
				sec, nsec, ts_ok := timestamp_decode(src[q:q + arg])
				if !ts_ok {
					return fault(start, .Bad_Char, .Bad_Timestamp)
				}
				if STRICT && !timestamp_preferred(arg, sec, nsec) {
					return fault(start, .Bad_Char, .Not_Preferred)
				}
				vkind = .String
				vspell = tape.SPELLING_DECODE | tape.SPELLING_LAX | tape.date_bits(.Datetime)
			}
			w.has_ext = true
			i = q + arg
			if give(w, &hs, {lo = start, n = u32(hl), kind = .Number, role = .Tag_Number}, on) == .Stop {
				return hook.walk_result(q, hook.WALK_STOPPED)
			}
			if give(w, &hs, {lo = q, n = u32(arg), kind = vkind, role = role, spelling = vspell}, on) == .Stop {
				return hook.walk_result(i, hook.WALK_STOPPED)
			}
		case .Fixarray, .Fixmap:
			if d >= w.depth {
				if k := binary.deepen(w, &hs, i); k != 0 {
					return hook.walk_result(i, k)
				}
			}
			arg := u64(b & 0x0f)
			pair := u64(1) if b < 0x90 else u64(0)
			if arg > (n - i - 1) >> pair {
				if k := count_short(w, i, 1, arg, pair); k != 0 {
					return k
				}
			}
			t := tape.Token{lo = i, n = 1, kind = tape.Kind(u8(tape.Kind.Array) + u8(pair)), role = role}
			i += 1
			frame := frame_of(arg, pair)
			if a = give(w, &hs, t, on); a != .Next {
				end, done := opened(w, &hs, a, start, i, d, top, on)
				if done {
					return nested(w, end, hook.nest_of(a), start, d, top)
				}
				i = u64(end) >> 16
				break
			}
			w.stack[d] = {frame = top}
			d += 1
			top = frame
			if arg != 0 {
				continue
			}
		case .Container_N:
			wlen := u8(4) if (b & 1) != 0 else u8(2)
			arg, ok := read_arg(src, i, wlen)
			if !ok {
				return short(w, start, d, top, false)
			}
			if d >= w.depth {
				if k := binary.deepen(w, &hs, i); k != 0 {
					return hook.walk_result(i, k)
				}
			}
			if STRICT && !compact_container_ok(b, arg) {
				return fault(i, .Bad_Char, .Not_Preferred)
			}
			hl := u64(1 + wlen)
			pair := u64(b >= 0xde)
			if arg > (n - i - hl) >> pair {
				if k := count_short(w, i, hl, arg, pair); k != 0 {
					return k
				}
			}
			t := tape.Token{lo = i, n = u32(hl), kind = tape.Kind(u8(tape.Kind.Array) + u8(pair)), role = role}
			i += hl
			frame := frame_of(arg, pair)
			if a = give(w, &hs, t, on); a != .Next {
				end, done := opened(w, &hs, a, start, i, d, top, on)
				if done {
					return nested(w, end, hook.nest_of(a), start, d, top)
				}
				i = u64(end) >> 16
				break
			}
			w.stack[d] = {frame = top}
			d += 1
			top = frame
			if arg != 0 {
				continue
			}
		case .Nil:
			i += 1
			if give(w, &hs, {lo = start, n = 1, kind = .Null, role = role}, on) == .Stop {
				return hook.walk_result(i, hook.WALK_STOPPED)
			}
		case .False, .True:
			i += 1
			if give(w, &hs, {lo = start, n = 1, kind = tape.Kind(b - 0xc1), role = role}, on) == .Stop {
				return hook.walk_result(i, hook.WALK_STOPPED)
			}
		case .Float:
			wide := u64(8) if b == 0xcb else u64(4)
			if wide > n - i - 1 {
				return short(w, start, d, top, false)
			}
			if STRICT && b == 0xcb {
				bits := u64(intrinsics.unaligned_load((^u64be)(raw_data(src)[i + 1:])))
				if binary.double_fits_single(bits) {
					return fault(i, .Bad_Char, .Not_Preferred)
				}
			}
			i += 1 + wide
			if give(w, &hs, {lo = start, n = u32(1 + wide), kind = .Number, role = role, spelling = NUMBER_FLOAT}, on) == .Stop {
				return hook.walk_result(i, hook.WALK_STOPPED)
			}
		case .Reserved:
			return fault(i, .Bad_Char, .Reserved_Type)
		}
		when .Skips in C {
			if a == .Skip && key_due {
				top -= 1
				when .Expects in C {
					passing = true
					continue
				} else {
					if i >= n {
						return short(w, i, d, top, true)
					}
					r := skip_value(w, i, d)
					if u8(r) != 0 {
						return nested(w, r, .Pass, i, d, top)
					}
					i = u64(r) >> 16
				}
			}
		}
		if end := count_down(w, &hs, i, &d, &top, on); end != 0 {
			return end
		}
	}
}

@(private)
count_down :: #force_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), hs: ^hook.Regs, i: u64, d, top: ^u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> hook.Walk_Result #no_bounds_check {
	for {
		if d^ == 0 {
			return hook.walk_result(i, 0)
		}
		top^ -= 1
		if top^ & COUNT_MASK != 0 {
			return 0
		}
		if give(w, hs, end_token(i), on, d^) == .Stop {
			d^ -= 1
			return hook.walk_result(i, hook.WALK_STOPPED)
		}
		d^ -= 1
		top^ = w.stack[d^].frame
	}
}

@(private)
walk_text :: #force_inline proc "contextless" (src: []u8, $S: Spec, $LAX: bool, opts: Options, h: ^$H, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> (root_close: u64, err: tape.Error, tolerated: bool) {
	hook.check(H)
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	W :: Walk(S, H, LAX, C)
	run_fn :: #force_inline proc "contextless" (w: ^W, i, d, top: u64, hs: ^hook.Regs) -> hook.Walk_Result { return run(w, i, d, top, hs, on) }
	return binary.walk_text(W, Level, WALK_LEVELS, MAX_LEVELS, LAX, src, opts, &RULES, DETAILS, h, regs, allocator, ctx, walk_init, run_fn)
}

@(private)
walk_item :: #force_inline proc "contextless" (src: []u8, lo: u64, $S: Spec, $LAX: bool, opts: Options, limit, steps: u64, h: ^$H, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> (r: hook.Walk_Result, tolerated: bool, left: u64) {
	hook.check(H)
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	W :: Walk(S, H, LAX, C)
	run_fn :: #force_inline proc "contextless" (w: ^W, i, d, top: u64, hs: ^hook.Regs) -> hook.Walk_Result { return run(w, i, d, top, hs, on) }
	return binary.walk_item(W, Level, WALK_LEVELS, MAX_LEVELS, LAX, src, lo, opts, limit, steps, h, regs, allocator, ctx, walk_init, run_fn)
}
