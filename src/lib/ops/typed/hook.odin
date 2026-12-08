package typed

import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Hot per-token read hook, numeric fast store, and frame/wrapper classification helpers.

// The hook. A value's open takes no call on the hot kinds, and a key takes none when it is the one the struct expects
// next. `number` is the format's reader of a number token, and `CELLS` says the format's values have no kind of their
// own, as a delimited text's cells: a cell is text for a string and read by its field otherwise, and an empty one is
// absent.
// Invariants for `#no_bounds_check`: `h.sp >= 1` at every `.End` (`close_container` restores `h.sp = 1` when `.Dead`),
// `h.sp < h.room` holds after `frames_grow`, `s.b` points into a valid plan record block (so `owner.meta` indexes
// `h.plan.meta`), and the walk guarantees `t.lo + u64(t.n) <= h.len` for plain string/number tokens.
@(private)
reader_hook :: #force_inline proc "contextless" (h: ^Reader, s: hook.Regs, t: tape.Token, $number: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number, $CELLS: bool) -> (hook.Regs, hook.Action) #no_bounds_check {
	s := s
	if t.role == .Key {
		if hook.expected_hit(h, (^Record)(uintptr(s.b)), t, h.base, h.len, key_rest) {
			s.b += size_of(Record)
			return s, .Next
		}
		return key_miss(h, {s.a, s.b, s.c}, t)
	}
	if t.role != .Value {
		return s, .Next
	}
	if t.kind == .End {
		h.sp -= 1
		f := &h.frames[h.sp]
		owner := (^Record)(uintptr(f.b) - size_of(Record))
		if f.seen & SEEN_ON == 0 && (owner.kind == .Struct || owner.kind == .Required && s.b >= u64(uintptr(owner.first)) + u64(h.plan.meta[owner.meta].required) * size_of(Record)) {
			return {f.a, f.b, f.c + u64(owner.stride)}, .Next
		}
		return close_container(h, f, {s.a, s.b, s.c}, t)
	}
	if s.c >= s.a {
		a: hook.Action
		ok: bool
		if s, a, ok = grow_list(h, {s.a, s.b, s.c}, t); !ok {
			return s, a
		}
	}
	rec := (^Record)(uintptr(s.b) - size_of(Record))
	dest := uintptr(s.c) + uintptr(rec.offset)
	value: #partial switch t.kind {
	case .String:
		if rec.kind != .String {
			if rec.kind == .Enum && t.spelling & tape.SPELLING_DECODE == 0 && h.plan.options.enums == .Name && store_enum_plain(h, t, &h.plan.meta[rec.meta], dest) {
				break value
			}
			if rec.kind == .Union && store_union_scalar(h, t, rec, dest, number, true) {
				break value
			}
			if rec.kind == .Time {
				// A refused time is read again by the cold path, which names the refusal.
				if store_time_text(h, t, dest) {
					break value
				}
			}
			when CELLS {
				// A cell of a number or boolean field is read from its text here, and one that spells neither in the
				// cold path.
				if t.spelling & tape.SPELLING_DECODE == 0 {
					if rec.kind >= .I8 && rec.kind <= .F64 {
						if n, ok := spell.number_strict(h.base[:h.len], t.lo, t.lo + u64(t.n)); ok && store_number(rec.kind, n, dest, t.n) {
							break value
						}
					} else if rec.kind == .Bool {
						if bval, bok := match_bool_word(h.base, t.lo, h.len, t.n); bok {
							(^bool)(dest)^ = bval
							break value
						}
					}
				}
			}
			return indirect(h, {s.a, s.b, s.c}, t, number, CELLS)
		}
		if _, ok := store_text(h, t, dest, false); !ok {
			return refuse_memory(h, {s.a, s.b, s.c}, t)
		}
	case .Number:
		if rec.kind < .I8 || rec.kind > .F64 {
			if rec.kind == .Maybe && store_maybe_number(rec, &h.plan.meta[rec.meta], dest, number(h.base[:h.len], t), t.n) {
				break value
			}
			if rec.kind == .Union && store_union_scalar(h, t, rec, dest, number, false) {
				break value
			}
			return indirect(h, {s.a, s.b, s.c}, t, number, CELLS)
		}
		n := number(h.base[:h.len], t)
		if !store_number(rec.kind, n, dest, t.n) {
			return number_cold(h, {s.a, s.b, s.c}, t, n)
		}
	case .True, .False:
		if rec.kind != .Bool {
			return indirect(h, {s.a, s.b, s.c}, t, number, CELLS)
		}
		(^bool)(dest)^ = t.kind == .True
	case .Object:
		if rec.kind != .Struct && rec.kind != .Required {
			return indirect(h, {s.a, s.b, s.c}, t, number, CELLS)
		}
		if h.sp == h.room && !frames_grow(h) {
			return refuse_memory(h, {s.a, s.b, s.c}, t)
		}
		// A struct in place in the bytes of the frame below takes its `SEEN_TARGET`, which a list's and a map's lack.
		held := h.frames[h.sp - 1].seen & SEEN_TARGET
		f := &h.frames[h.sp]
		h.sp += 1
		f.a, f.b, f.c, f.seen = s.a, s.b, s.c, held
		return {NO_LIMIT, u64(uintptr(rec.first)), u64(dest)}, .Next
	case .Array:
		if rec.kind != .Slice && rec.kind != .Dynamic {
			return indirect(h, {s.a, s.b, s.c}, t, number, CELLS)
		}
		if h.sp == h.room && !frames_grow(h) {
			return refuse_memory(h, {s.a, s.b, s.c}, t)
		}
		f := &h.frames[h.sp]
		h.sp += 1
		f.a, f.b, f.c, f.seen, f.data = s.a, s.b, s.c, 0, nil
		return {0, u64(uintptr(rec.first)), 0}, .Next
	case .Null:
		// A delimited text's empty cell is absent, which the cold path reads.
		if CELLS || rec.kind != .Maybe && rec.kind != .Ptr {
			return indirect(h, {s.a, s.b, s.c}, t, number, CELLS)
		}
		store_null(rec, &h.plan.meta[rec.meta], dest)
	case:
		return indirect(h, {s.a, s.b, s.c}, t, number, CELLS)
	}
	s.c += u64(rec.stride)
	return s, .Next
}

// Whether the middle bytes past the first eight and before the last eight of the `n`-byte key at `p` are those of
// record `k`'s name.
// Invariant for `#no_bounds_check`: called only after proving `n > 16`, `k.word` matched (so
// `len(h.plan.meta[k.meta].name) == n` and `k.meta < len(h.plan.meta)`), `t.lo + n <= h.len`, and both `p[:8]` and
// `p[n - 8:n]` already match `name`.
@(private, cold)
key_rest :: #force_no_inline proc "contextless" (h: ^Reader, k: ^Record, p: [^]u8, n: u64) -> bool #no_bounds_check {
	return string(p[8:n - 8]) == h.plan.meta[k.meta].name[8:n - 8]
}

// Stores number `n` (whose token has `tok_len` bytes) at `dest` as a record of `kind` reads it, false when it does not
// fit there exactly, as an integer out of range, a fraction for an integer, `-0` into a float, or a float `f32` may
// round twice.
// Invariant for `#no_bounds_check`: `kind` is a valid `Read_Kind` enum value indexing `INT_LO` and `INT_HI`.
@(private)
store_number :: #force_inline proc "contextless" (kind: Read_Kind, n: spell.Number, dest: uintptr, tok_len: u32) -> bool #no_bounds_check {
	#partial switch kind {
	case .I64:
		if n.kind == .Int {
			(^u64)(dest)^ = n.bits
			return true
		}
	case .F64:
		if n.kind == .Float {
			(^u64)(dest)^ = n.bits
			return true
		}
		// `-0` reads as the integer 0 with `tok_len >= 2`, which the cold path gives its sign; plain `0` has `tok_len == 1`.
		if n.kind == .Int && (n.bits != 0 || tok_len == 1) {
			(^f64)(dest)^ = f64(i64(n.bits))
			return true
		}
	case .F32:
		if n.kind == .Float {
			u := n.bits & 0x7FFF_FFFF_FFFF_FFFF
			if (u - F32_NORMAL_BITS <= F32_MAX_BITS - F32_NORMAL_BITS || u == 0) && u & (1 << 29 - 1) != 1 << 28 {
				(^f32)(dest)^ = f32(transmute(f64)n.bits)
				return true
			}
		} else if n.kind == .Int && (n.bits != 0 || tok_len == 1) {
			(^f32)(dest)^ = f32(i64(n.bits))
			return true
		}
	case .I8 ..= .I32, .U8 ..= .U64:
		v := i64(n.bits)
		if n.kind == .Int && v >= INT_LO[kind] && v <= INT_HI[kind] {
			write_int(dest, n.bits, (u8(kind) - u8(Read_Kind.I8)) & 3)
			return true
		}
	}
	return false
}

// Writes the low `1 << log2_size` bytes (`log2_size` in `0..=3` for 1, 2, 4, 8 bytes) of `v` at `dest`.
@(private = "file")
write_int :: #force_inline proc "contextless" (dest: uintptr, v: u64, log2_size: u8) {
	switch log2_size {
	case 0:
		(^u8)(dest)^ = u8(v)
	case 1:
		(^u16)(dest)^ = u16(v)
	case 2:
		(^u32)(dest)^ = u32(v)
	case:
		(^u64)(dest)^ = v
	}
}

@(private)
F32_NORMAL_BITS :: u64(0x3810_0000_0000_0000) // binary64 bit pattern of 2^-126 (smallest normal f32)

@(private = "file")
F32_MAX_BITS :: u64(0x47EF_FFFF_E000_0000) // binary64 bit pattern of max(f32)

// The record that reads the container a frame holds.
@(private)
frame_owner :: #force_inline proc "contextless" (f: ^Frame) -> ^Record {
	r := (^Record)(uintptr(f.b) - size_of(Record))
	return f.owner if wrapper(r.kind) else r
}

// Whether a record of `kind` wraps the record that reads its value, as a `Position` record passes each element to a
// member, so a frame it saved the registers of names its owner and destination itself.
@(private)
wrapper :: #force_inline proc "contextless" (kind: Read_Kind) -> bool {
	return kind == .Maybe || kind == .Ptr || kind == .Union || kind == .Position
}

// `true` and `false` read in one 8-byte load when at least 8 bytes remain in `src`.
// Precondition for `#no_bounds_check`: `base` holds at least `hi_len` bytes, so `lo + 8 <= hi_len` guarantees
// `kernel.load8(base[lo:])` is in bounds.
@(private)
match_bool_word :: #force_inline proc "contextless" (base: [^]u8, lo, hi_len: u64, n: u32) -> (val, ok: bool) #no_bounds_check {
	when ODIN_ENDIAN != .Little {
		#panic("match_bool_word assumes little-endian byte order")
	}
	if lo + 8 <= hi_len {
		w := kernel.load8(base[lo:])
		if n == 4 && u32(w) == 0x6575_7274 || n == 5 && w & 0xFF_FFFF_FFFF == 0x65_736C_6166 {
			return n == 4, true
		}
	}
	return false, false
}
