package typed

import "base:runtime"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Enum lookups and stores (by name or integer value) and bit-set element stores.

@(private, require_results)
enum_lookup_by_name_info :: proc "contextless" (info: ^runtime.Type_Info_Enum, text: string) -> (u64, bool) {
	return enum_lookup_by_name_slices(info.names, info.values, text)
}

@(private, require_results)
enum_lookup_by_name_slices :: proc "contextless" (names: []string, values: []$V, text: string) -> (u64, bool) {
	for name, i in names {
		if name == text {
			return u64(values[i]), true
		}
	}
	return 0, false
}

enum_lookup_by_name :: proc {
	enum_lookup_by_name_info,
	enum_lookup_by_name_slices,
}

@(private, require_results)
enum_lookup_by_number_info :: proc "contextless" (info: ^runtime.Type_Info_Enum, signed: bool, n: spell.Number) -> (u64, bool) {
	return enum_lookup_by_number_slices(info.values, signed, n)
}

@(private, require_results)
enum_lookup_by_number_slices :: proc "contextless" (values: []$V, signed: bool, n: spell.Number) -> (u64, bool) {
	if signed {
		if n.kind != .Int {
			return 0, false
		}
		for x in values {
			if i64(x) == i64(n.bits) {
				return n.bits, true
			}
		}
		return 0, false
	}
	if !(n.kind == .Uint || n.kind == .Int && i64(n.bits) >= 0) {
		return 0, false
	}
	for x in values {
		if u64(x) == n.bits {
			return n.bits, true
		}
	}
	return 0, false
}

enum_lookup_by_number :: proc {
	enum_lookup_by_number_info,
	enum_lookup_by_number_slices,
}

// Stores the member of enum `m.enum_info` that plain string token `t` names, for a read of enums by name. False when the
// token spells no member, which the caller leaves to `store_enum` for the refusal.
@(private, require_results)
store_enum_plain :: #force_no_inline proc "contextless" (h: ^Reader, t: tape.Token, m: ^Meta, dest: uintptr) -> bool #no_bounds_check {
	info := m.enum_info
	n := int(t.n)
	text := h.base[t.lo:]
	for name, i in info.names {
		if len(name) == n && string(text[:n]) == name {
			write_size(dest, u64(info.values[i]), int(m.size))
			return true
		}
	}
	return false
}

// Stores an enum value of `m`'s type at `dest`: a member's name, or under `Plan_Options.enums` `.Int` a member's value.
@(private, require_results)
store_enum :: proc "contextless" (h: ^Reader, t: tape.Token, m: ^Meta, dest: uintptr, $number: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number) -> (Typed_Refusal, bool) {
	v, detail, oom := enum_value(h, t, m, number)
	if !oom && detail == .None {
		write_size(dest, v, int(m.size))
	}
	return detail, oom
}

// The value of the member of enum `m.enum_info` that token `t` names, by name or under `.Int` by value.
@(private = "file", require_results)
enum_value :: proc "contextless" (h: ^Reader, t: tape.Token, m: ^Meta, $number: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number) -> (u64, Typed_Refusal, bool) {
	if h.plan.options.enums == .Int {
		if t.kind != .Number {
			return 0, .Expected_Integer, false
		}
		n := number(h.base[:h.len], t)
		if v, ok := enum_lookup_by_number(m.enum_info, .Signed in m.flags, n); ok {
			return v, .None, false
		}
		return 0, .Not_A_Member, false
	}
	if t.kind != .String && t.kind != .Plain {
		return 0, .Expected_Name, false
	}
	buf: [128]u8 = ---
	text, held, status := token_text(h, t, buf[:])
	if status == .OOM {
		return 0, .None, true
	}
	if status == .Unspellable {
		return 0, .Not_A_Member, false
	}
	defer free_block(h, held, h.scratch)
	if v, ok := enum_lookup_by_name(m.enum_info, text); ok {
		return v, .None, false
	}
	return 0, .Not_A_Member, false
}

// Stores enum `m.enum_info`'s member matching map-key `text` (by name under `.Name`, or parsed integer under `.Int`)
// as `size` bytes at `dest`.
@(private, require_results)
store_enum_name :: proc "contextless" (h: ^Reader, m: ^Meta, text: string, dest: uintptr, size: int) -> Typed_Refusal {
	v: u64
	ok: bool
	if h.plan.options.enums == .Int {
		if n, nok := spell.number_strict(transmute([]u8)text, 0, u64(len(text))); nok {
			v, ok = enum_lookup_by_number(m.enum_info, .Signed in m.flags, n)
		}
	} else {
		v, ok = enum_lookup_by_name(m.enum_info, text)
	}
	if !ok {
		return .Not_A_Member
	}
	write_size(dest, v, size)
	return .None
}

// Sets the element token `t` names in the bit set at `dest`: a member's name or value, or an integer of its range.
@(private, require_results)
store_bit :: proc "contextless" (h: ^Reader, t: tape.Token, m: ^Meta, dest: uintptr, $number: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number) -> (Typed_Refusal, bool) {
	when ODIN_ENDIAN != .Little {
		#panic("store_bit assumes little-endian bit_set layout")
	}
	v: i64
	if m.enum_info != nil {
		uv, detail, oom := enum_value(h, t, m, number)
		if oom || detail != .None {
			return detail, oom
		}
		v = i64(uv)
	} else {
		if t.kind != .Number {
			return .Expected_Integer, false
		}
		n := number(h.base[:h.len], t)
		v = i64(n.bits)
		if n.kind != .Int {
			// The number's text tells an integer past `i64` from a fraction.
			buf: [128]u8 = ---
			text, held, status := token_text(h, t, buf[:])
			if status == .OOM {
				return .None, true
			}
			if status == .Unspellable {
				return .Below_Minimum if unspellable_minus(h, t, n) else .Above_Maximum, false
			}
			detail := store_integer(n, true, text, true, 8, uintptr(&v))
			free_block(h, held, h.scratch)
			if detail != .None {
				return detail, false
			}
		}
	}
	if v < m.lower {
		return .Below_Minimum, false
	}
	bit := u64(v) - u64(m.lower)
	if bit >= u64(m.count) {
		return .Above_Maximum, false
	}
	(^u8)(dest + uintptr(bit / 8))^ |= 1 << uint(bit % 8)
	return .None, false
}
