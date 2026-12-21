// Built-in carriers (`time.Time`, `uuid.Identifier`, `Email`, `Base64`, `Hex`, `Decimal`), `Number_Text` which is matched
// apart from them, and user-defined `Custom(T, C)` carriers.
package model

import "base:runtime"
import "core:encoding/base64"
import "core:encoding/hex"
import "core:encoding/uuid"
import "core:strconv"
import "core:time"
import "stury:lib/base/spell"
import "stury:lib/ops/typed"
import "stury:lib/schema/rules"

Number_Text :: struct { text: string, value: f64 }
Base64 :: distinct []u8
Hex :: distinct []u8
Email :: distinct string
Decimal :: distinct Number_Text

@(private)
Carrier :: struct { type: typeid, tag: string, subject: Value_Kinds }

// Padded base64 text.
@(private)
BASE64_PATTERN :: `^(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/][AQgw]==|[A-Za-z0-9+/]{2}[AEIMQUYcgkosw048]=)?$`

// In `Type_Kind` order from `.Time` to `.Decimal`. The time pattern is the years `time.Time` reaches, 1677 to 2262: an
// offset moves the instant but never across a year the range touches at its ends, and `decode_time` judges the instant.
@(private, rodata)
CARRIERS := [?]Carrier{
	{time.Time, `format=date-time,pattern=^(?![0-9]{4}-)|^(?:167[7-9]|16[89][0-9]|1[7-9][0-9]{2}|2[01][0-9]{2}|22[0-5][0-9]|226[0-2])-`, {.Text}},
	{uuid.Identifier, "format=uuid", {.Text}},
	{Email, "format=email", {.Text}},
	{Base64, "pattern=" + BASE64_PATTERN, {.Text}},
	{Hex, `pattern=^(?:[0-9a-fA-F]{2})*$`, {.Text}},
	{Decimal, `pattern=^-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?$`, {.Text, .Float}},
}

#assert(len(CARRIERS) == int(Type_Kind.Decimal) - int(Type_Kind.Time) + 1)
#assert(int(Type_Kind.Uuid) - int(Type_Kind.Time) == 1 && int(Type_Kind.Email) - int(Type_Kind.Time) == 2)
#assert(int(Type_Kind.Base64) - int(Type_Kind.Time) == 3 && int(Type_Kind.Hex) - int(Type_Kind.Time) == 4 && int(Type_Kind.Decimal) - int(Type_Kind.Time) == 5)

// Walks `ti` and any `distinct` wrappers to identify a built-in carrier or special type.
@(private)
builtin_carrier_kind :: proc(ti: ^runtime.Type_Info) -> Type_Kind {
	for cur := ti; cur != nil; {
		for c, idx in CARRIERS { if cur.id == c.type { return Type_Kind(int(Type_Kind.Time) + idx) } }
		switch cur.id {
		case Number_Text: return .Number_Text
		case typed.Raw:   return .Raw
		case rules.Value: return .Value
		}
		named, ok := cur.variant.(^runtime.Type_Info_Named); if !ok { break }
		cur = named.base
	}
	// In Odin RTTI, `distinct T` over a named struct/union points directly to `type_info_base(T)`.
	// Match unique structural bases (`time.Time`, `Number_Text`, `rules.Value`), never primitives (`string`, `[]u8`).
	if ti != nil {
		switch runtime.type_info_base(ti).id {
		case runtime.type_info_base(type_info_of(time.Time)).id:   return .Time
		case runtime.type_info_base(type_info_of(Number_Text)).id: return .Number_Text
		case runtime.type_info_base(type_info_of(rules.Value)).id: return .Value
		}
	}
	return .Invalid
}

@(private)
carried :: proc(reg: ^Registry, T: typeid) -> typeid {
	if reg != nil { for x in reg.customs { if x.type == T { return x.carrier } } }
	return T
}

// The built-in carrier `T` is, through `distinct` wrappers.
@(private)
carrier_of :: proc(T: typeid) -> (c: Carrier, ok: bool) {
	if T == nil { return }
	kind := builtin_carrier_kind(type_info_of(T))
	if kind < .Time || kind > .Decimal { return }
	return CARRIERS[int(kind) - int(Type_Kind.Time)], true
}

// The refusal of a custom whose carrier leads back to its own type, through other customs.
@(private)
custom_cycle :: proc(reg: ^Registry) -> Error {
	if reg == nil { return nil }
	for x in reg.customs {
		cur := x.carrier
		for _ in reg.customs {
			if cur == x.type { return Model_Error{kind = .Bad_Option, want = {x.type, "custom"}} }
			next := carried(reg, cur)
			if next == cur { break }
			cur = next
		}
	}
	return nil
}

Custom :: struct($T, $C: typeid) {
	from: proc(c: ^C, out: ^T, allocator: runtime.Allocator) -> Error_Kind,
	to:   proc(t: ^T, allocator: runtime.Allocator) -> (C, Error_Kind),
}

@(private)
Custom_Of :: struct {
	type, carrier: typeid, from, to: rawptr,
	convert_from: proc(fn, carrier_ptr, out_ptr: rawptr, allocator: runtime.Allocator) -> Error_Kind,
	convert_to:   proc(fn, val_ptr, carrier_out: rawptr, allocator: runtime.Allocator) -> Error_Kind,
}

// Registers how `T` is read from and written as `C`, replacing any earlier custom for `T`. Both procs are required.
register_custom :: proc(reg: ^Registry, custom: Custom($T, $C)) -> runtime.Allocator_Error {
	if reg == nil || custom.from == nil || custom.to == nil { return .Invalid_Argument }
	cfrom :: proc(fn, cp, op: rawptr, a: runtime.Allocator) -> Error_Kind { return (proc(c: ^C, out: ^T, a: runtime.Allocator) -> Error_Kind)(fn)((^C)(cp), (^T)(op), a) }
	cto :: proc(fn, vp, co: rawptr, a: runtime.Allocator) -> Error_Kind { c, k := (proc(t: ^T, a: runtime.Allocator) -> (C, Error_Kind))(fn)((^T)(vp), a); (^C)(co)^ = c; return k }
	entry := Custom_Of{T, C, rawptr(custom.from), rawptr(custom.to), cfrom, cto}
	for &x in reg.customs { if x.type == T { x = entry; return nil } }
	_, err := append(&reg.customs, entry); return err
}

@(private)
decode_time :: proc(s: string, optional_seconds := false) -> (t: time.Time, kind: Error_Kind) {
	nsec, spelled, in_range := spell.date_time_nsec(s, optional_seconds)
	if !spelled { return {}, .Bad_Format }
	if !in_range { return {}, .No_Match }
	return typed.make_time_from_nsec(nsec), .None
}

@(private)
decode_epoch_time :: proc "contextless" (n: spell.Number) -> (t: time.Time, kind: Error_Kind) {
	if nsec, ok := spell.epoch_to_nsec(n); ok {
		return typed.make_time_from_nsec(nsec), .None
	}
	return {}, .No_Match
}

@(private)
format_rfc3339_utc :: proc(t: time.Time, buf: ^[40]u8) -> (s: string, ok: bool) {
	n, fok := spell.put_rfc3339_utc(buf[:], typed.time_nsec(t))
	if !fok { return "", false }
	return string(buf[:n]), true
}

@(private)
decode_uuid :: proc(s: string) -> (uuid.Identifier, Error_Kind) {
	parsed, err := uuid.read(s)
	if err != nil { return {}, .Bad_Format }
	return parsed, .None
}
@(private)
format_uuid :: proc(id: uuid.Identifier, buf: ^[36]u8) -> string { return uuid.to_string_buffer(id, buf[:]) }

@(private)
decode_base64 :: proc(s: string, allocator: runtime.Allocator) -> (Base64, Error_Kind) {
	if len(s) == 0 { return nil, .None }
	bytes, err := base64.decode(s, allocator = allocator, options = {.Strict})
	if err == nil { return Base64(bytes), .None }
	_, oom := err.(runtime.Allocator_Error); return nil, .No_Memory if oom else .Bad_Format
}
@(private)
encode_base64 :: proc(b: []u8, allocator: runtime.Allocator) -> (s: string, err: runtime.Allocator_Error) {
	room, ok := spell.base64_room(len(b))
	if !ok { return "", .Out_Of_Memory }
	if room == 0 { return "", nil }
	dst := make([]u8, room, allocator) or_return
	return string(spell.base64_encode(dst, b)), nil
}

@(private)
decode_hex :: proc(s: string, allocator: runtime.Allocator) -> (Hex, Error_Kind) {
	if len(s) == 0 { return nil, .None }
	bytes, err := hex.decode(transmute([]u8)s, allocator)
	if err == nil { return Hex(bytes), .None }
	_, oom := err.(runtime.Allocator_Error); return nil, .No_Memory if oom else .Bad_Format
}
@(private)
encode_hex :: proc(h: Hex, allocator: runtime.Allocator) -> (s: string, err: runtime.Allocator_Error) {
	if len(h) == 0 { return "", nil }
	enc := hex.encode(([]u8)(h), allocator) or_return
	return string(enc), nil
}
@(private)
format_carrier_bytes_stack :: proc(kind: Type_Kind, b: []u8, stack_buf: ^[512]u8) -> (text: string, ok: bool) {
	if len(b) == 0 { return "", true }
	if kind == .Hex {
		if len(b) <= 256 {
			for x, i in b {
				stack_buf[2 * i] = spell.HEX_LOWER[x >> 4]
				stack_buf[2 * i + 1] = spell.HEX_LOWER[x & 0xF]
			}
			return string(stack_buf[:2 * len(b)]), true
		}
		return "", false
	}
	if room, fits := spell.base64_room(len(b)); fits && room <= len(stack_buf) {
		return string(spell.base64_encode(stack_buf[:room], b)), true
	}
	return "", false
}
@(private)
format_carrier_bytes :: proc(kind: Type_Kind, b: []u8, stack_buf: ^[512]u8, vals: ^runtime.Arena) -> (text: string, temp: runtime.Arena_Temp, has_temp: bool, err: runtime.Allocator_Error) {
	if s, ok := format_carrier_bytes_stack(kind, b, stack_buf); ok {
		return s, {}, false, nil
	}
	temp = runtime.arena_temp_begin(vals)
	va_alloc := runtime.arena_allocator(vals)
	if kind == .Hex {
		text, err = encode_hex(Hex(b), va_alloc)
	} else {
		text, err = encode_base64(b, va_alloc)
	}
	if err != nil {
		runtime.arena_temp_end(temp)
		return "", {}, false, err
	}
	return text, temp, true, nil
}
// The nearest binary64 to number text, +-Inf past its range. The caller has checked the text and keeps it.
@(private)
parse_f64_approx :: proc(s: string) -> f64 { v, _ := strconv.parse_f64(s); return v }