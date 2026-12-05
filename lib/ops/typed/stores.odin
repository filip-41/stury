package typed

import "base:intrinsics"
import "base:runtime"
import "core:strconv"
import "core:time"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Stores of a scalar token into the bytes its type spells: text, bytes, numbers, enums, bits and times.

// Outcome of `token_text`: `.Unspellable` means `Format.room == 0` or `Format.decode` declined the token (e.g. a huge
// CBOR bignum or JSON5 hex), whereas `.OOM` means scratch allocation failed.
@(private)
Token_Text_Status :: enum u8 {
	Ok,
	OOM,
	Unspellable,
}

// Frees a block `token_text` or `store_text` allocated from `allocator`, which is `h.scratch` or `h.allocator`.
@(private)
free_block :: #force_inline proc "contextless" (h: ^Reader, block: []u8, allocator: runtime.Allocator) {
	context = h.ctx
	if block != nil {
		runtime.mem_free_with_size(raw_data(block), len(block), allocator)
	}
}

// Decodes scalar token `t` into `buf`, or into a `h.scratch` block `held` when `buf` is too short.
// Always leaves `held == nil` when `status != .Ok`.
@(private, require_results)
token_text :: proc "contextless" (h: ^Reader, t: tape.Token, buf: []u8) -> (s: string, held: []u8, status: Token_Text_Status) {
	context = h.ctx
	src := h.base[:h.len]
	if text, ok := tape.node_text(h.format, src, t, buf); ok {
		return text, nil, .Ok
	}
	room := h.format.room(src, t, nil)
	if room <= 0 {
		return "", nil, .Unspellable
	}
	err: runtime.Allocator_Error
	held, err = tape.alloc_exact(room, 1, h.scratch)
	if err != nil {
		return "", nil, .OOM
	}
	if text, ok := tape.node_text(h.format, src, t, held); ok {
		return text, held, .Ok
	}
	runtime.mem_free_with_size(raw_data(held), room, h.scratch)
	return "", nil, .Unspellable
}

// Stores the text of scalar token `t` (string, plain, or decoded key/cell) at `dest`: a span of `src` when borrowing
// and `!tape.text_decodes(t)`, else an exact-sized copy in `h.allocator` (returned too when `held` asks for it).
// False when memory or decoding is refused.
@(private, require_results)
store_text :: #force_inline proc "contextless" (h: ^Reader, t: tape.Token, dest: uintptr, $held: bool) -> ([]u8, bool) {
	if !tape.text_decodes(t) {
		if h.borrow {
			(^runtime.Raw_String)(dest)^ = {h.base[t.lo:], int(t.n)}
			return nil, true
		}
		if !copy_span(h, dest, t.lo, t.n) {
			return nil, false
		}
	} else if !store_string(h, t, dest) {
		return nil, false
	}
	when held {
		text := (^runtime.Raw_String)(dest)^
		return text.data[:text.len], true
	} else {
		return nil, true
	}
}

// Stores the `n` bytes of the text at `lo` at `dest` as a copy in the read's allocator, the zero string when `n` is 0,
// so no string points into the text. False when memory is refused, which leaves `dest` untouched.
@(private, require_results)
copy_span :: #force_no_inline proc "contextless" (h: ^Reader, dest: uintptr, lo: u64, n: u32) -> bool {
	text := (^runtime.Raw_String)(dest)
	if n == 0 {
		text^ = {}
		return true
	}
	if h.allocator.procedure == nil {
		return false
	}
	context = h.ctx
	buf, err := h.allocator.procedure(h.allocator.data, .Alloc_Non_Zeroed, int(n), 1, nil, 0)
	if err != nil || len(buf) < int(n) {
		if raw_data(buf) != nil {
			runtime.mem_free_with_size(raw_data(buf), len(buf), h.allocator)
		}
		return false
	}
	kernel.copy_short(raw_data(buf), h.base[lo:], int(n))
	text^ = {raw_data(buf), int(n)}
	return true
}

// Decodes token `t` into an exact-sized allocation in `h.allocator` at `dest` so `mem_free_with_size` / `Memory_Budget`
// sizes always match `len(text)`. Empty decoded results allocate nothing; false when memory or decoding fails.
@(private = "file", require_results)
store_string :: #force_no_inline proc "contextless" (h: ^Reader, t: tape.Token, dest: uintptr) -> bool {
	context = h.ctx
	src := h.base[:h.len]
	room := h.format.room(src, t, nil)
	if room <= 0 {
		if room == 0 {
			(^runtime.Raw_String)(dest)^ = {}
			return true
		}
		return false
	}
	if room <= 256 {
		stack_buf: [256]u8 = ---
		text, ok := h.format.decode(src, t, stack_buf[:room], nil)
		if !ok {
			return false
		}
		if len(text) == 0 {
			(^runtime.Raw_String)(dest)^ = {}
			return true
		}
		out, err := tape.alloc_exact(len(text), 1, h.allocator)
		if err != nil {
			return false
		}
		kernel.copy_short(raw_data(out), raw_data(text), len(text))
		(^runtime.Raw_String)(dest)^ = {raw_data(out), len(text)}
		return true
	}
	buf, err := tape.alloc_exact(room, 1, h.allocator)
	if err != nil {
		return false
	}
	text, ok := h.format.decode(src, t, buf, nil)
	if !ok {
		runtime.mem_free_with_size(raw_data(buf), room, h.allocator)
		return false
	}
	if len(text) == 0 {
		runtime.mem_free_with_size(raw_data(buf), room, h.allocator)
		(^runtime.Raw_String)(dest)^ = {}
		return true
	}
	if len(text) < room {
		if shrunk, serr := runtime.mem_resize(raw_data(buf), room, len(text), 1, h.allocator); serr == nil && len(shrunk) >= len(text) {
			(^runtime.Raw_String)(dest)^ = {raw_data(shrunk), len(text)}
			return true
		}
	}
	(^runtime.Raw_String)(dest)^ = transmute(runtime.Raw_String)text
	return true
}

// Whether `rec` reads a slice or dynamic array of `u8`, which takes a byte string's bytes.
@(private)
byte_list :: proc "contextless" (rec: ^Record) -> bool {
	return (rec.kind == .Slice || rec.kind == .Dynamic) && element_of(rec).kind == .U8
}

// Stores the bytes of byte string `t` as the list `rec` at `dest`: a span of `src` when borrowing a `.Slice` with
// nothing to decode, else a copy (`.Dynamic` always copies because its owner frees it). False when memory is refused.
@(private, require_results)
store_bytes :: proc "contextless" (h: ^Reader, t: tape.Token, rec: ^Record, dest: uintptr) -> bool {
	context = h.ctx
	buf: [64]u8 = ---
	text, held, status := token_text(h, t, buf[:])
	if status != .Ok {
		return false
	}
	defer free_block(h, held, h.scratch)
	data: rawptr
	if len(text) > 0 {
		// A dynamic array frees its block with its allocator, so it never borrows.
		p := raw_data(text)
		inside := uintptr(p) - uintptr(h.base) < uintptr(h.len)
		if h.borrow && inside && rec.kind == .Slice {
			data = p
		} else {
			block, err := tape.alloc_exact(len(text), 1, h.allocator)
			if err != nil {
				return false
			}
			copy(block, text)
			data = raw_data(block)
		}
	}
	write_list(dest, rec.kind, data, len(text), len(text), h.caller)
	return true
}

// Stores the span `lo` to `hi` of the text at `dest` as a `Raw`, borrowed or copied as the read keeps strings.
@(private, require_results)
store_raw :: proc "contextless" (h: ^Reader, lo, hi: u64, dest: uintptr) -> bool {
	n := hi - lo
	if n == 0 {
		(^runtime.Raw_String)(dest)^ = {}
		return true
	}
	if n > u64(max(int)) {
		return false
	}
	if h.borrow {
		(^runtime.Raw_String)(dest)^ = {h.base[lo:], int(n)}
		return true
	}
	if h.allocator.procedure == nil {
		return false
	}
	context = h.ctx
	buf, err := tape.alloc_exact(int(n), 1, h.allocator)
	if err != nil {
		return false
	}
	intrinsics.mem_copy_non_overlapping(raw_data(buf), h.base[lo:], int(n))
	(^runtime.Raw_String)(dest)^ = {raw_data(buf), int(n)}
	return true
}

// Whether an unspellable number token `t` represents a negative value. Only CBOR uses lead byte `0xC3` (tag 3) for a
// negative bignum; other binary formats must not inherit CBOR wire-byte assumptions.
@(private = "file")
unspellable_minus :: #force_inline proc "contextless" (h: ^Reader, t: tape.Token, n: spell.Number) -> bool {
	#partial switch n.kind {
	case .Int:
		return i64(n.bits) < 0
	case .Float:
		return n.bits >> 63 != 0
	}
	if t.n == 0 {
		return false
	}
	if .Binary not_in h.format.caps {
		return h.base[t.lo] == '-'
	}
	if h.format.id >= tape.FORMAT_ID_CBOR && h.format.id < tape.FORMAT_ID_CBOR + 4 {
		return h.base[t.lo] == 0xC3
	}
	return false
}

// A number the hot store did not take: an integer past `i64` or out of the field's range, a decimal for an integer,
// `-0` or `.Uint` into a float, a float `f32` may round twice, or a value past binary64.
@(private, cold)
number_cold :: #force_no_inline proc "contextless" (h: ^Reader, s: hook.Regs, t: tape.Token, n: spell.Number) -> (hook.Regs, hook.Action) {
	s := s
	rec := (^Record)(uintptr(s.b) - size_of(Record))
	dest := uintptr(s.c) + uintptr(rec.offset)
	buf: [128]u8 = ---
	text, held, status := token_text(h, t, buf[:])
	if status == .OOM {
		return refuse_memory(h, s, t)
	}
	detail: Typed_Refusal
	if status == .Unspellable {
		detail = .Below_Minimum if unspellable_minus(h, t, n) else .Above_Maximum
	} else {
		if rec.kind <= .U64 {
			detail = store_integer(n, true, text, rec.kind <= .I64, 1 << uint(u8(rec.kind - .I8) & 3), dest)
		} else {
			detail = store_float(n, text, rec.kind == .F32, .Binary in h.format.caps, dest, h.ctx)
		}
		free_block(h, held, h.scratch)
	}
	if detail != .None {
		return refuse_value(h, s, t, detail)
	}
	s.c += u64(rec.stride)
	return s, .Next
}

// Stores number `n`, spelled `text`, as a native integer of `(signed, size)` bytes at `dest`. A text that spells a
// fraction or an exponent is no integer, and one past what the type holds is refused on the side of its sign.
@(require_results)
store_integer :: proc "contextless" (n: spell.Number, ok: bool, text: string, signed: bool, size: int, dest: uintptr) -> Typed_Refusal {
	if !ok || !integer_text(text) {
		return .Expected_Integer
	}
	kind: Read_Kind
	switch size {
	case 1: kind = .I8 if signed else .U8
	case 2: kind = .I16 if signed else .U16
	case 4: kind = .I32 if signed else .U32
	case:   kind = .I64 if signed else .U64
	}
	minus := len(text) > 0 && text[0] == '-'
	switch n.kind {
	case .Int:
		v := i64(n.bits)
		if v < INT_LO[kind] {
			return .Below_Minimum
		}
		if v > INT_HI[kind] {
			return .Above_Maximum
		}
	case .Uint:
		if kind != .U64 {
			return .Above_Maximum
		}
	case .Float, .Wide:
		// A format that reads an integer of a word as a float holds it as a fraction, as CBOR's bigfloat.
		if word_digits(text, minus) {
			return .Expected_Integer
		}
		return .Below_Minimum if minus else .Above_Maximum
	}
	write_size(dest, n.bits, size)
	return .None
}

// Whether the decimal digits of `text` after its sign spell a value of `i64` or `u64`, `minus` saying its sign.
@(private = "file")
word_digits :: proc "contextless" (text: string, minus: bool) -> bool {
	t := text[1:] if len(text) > 0 && (text[0] == '-' || text[0] == '+') else text
	v: u64
	for c in transmute([]u8)t {
		if c < '0' || c > '9' || v > (max(u64) - u64(c - '0')) / 10 {
			return false
		}
		v = v * 10 + u64(c - '0')
	}
	return len(t) > 0 && (!minus || v <= 1 << 63)
}

// Whether a number's text spells an integer: digits with a sign, or a radix prefix (`0x`/`0o`/`0b`, either case).
@(private = "file")
integer_text :: proc "contextless" (text: string) -> bool {
	t := text
	if len(t) > 0 && (t[0] == '-' || t[0] == '+') {
		t = t[1:]
	}
	if len(t) > 2 && t[0] == '0' {
		r := t[1] | 0x20
		if r == 'x' || r == 'o' || r == 'b' {
			return true
		}
	}
	for c in transmute([]u8)t {
		if (c < '0' || c > '9') && c != '_' {
			return false
		}
	}
	return len(t) > 0
}

// Whether the binary64 `v` of a decimal may narrow to a different `f32` than the decimal rounds to: its low 29 bits are
// a normal `f32`'s midpoint, or it is below the normal range, where an `f32` keeps fewer bits. Otherwise a cast rounds
// once.
@(require_results)
f32_double_rounds :: #force_inline proc "contextless" (v: f64) -> bool {
	u := transmute(u64)v & 0x7FFF_FFFF_FFFF_FFFF
	return u & (1 << 29 - 1) == 1 << 28 || u - 1 < F32_NORMAL_BITS - 1
}

// Stores number `n`, spelled `text`, as an `f32` when `narrow`, else an `f64`, at `dest`. A value past binary64, or past
// `f32` for one, is refused, and a format's own infinity and NaN are taken.
@(require_results)
store_float :: proc "contextless" (n: spell.Number, text: string, narrow, is_binary: bool, dest: uintptr, ctx := runtime.Context{}) -> Typed_Refusal {
	context = ctx
	minus := len(text) > 0 && text[0] == '-'
	x: f64
	switch n.kind {
	case .Int:
		x = f64(i64(n.bits))
		// `-0` is the integer 0, and a float keeps its sign.
		if n.bits == 0 && minus {
			x = -x
		}
	case .Uint:
		x = f64(n.bits)
	case .Float:
		x = transmute(f64)n.bits
	case .Wide:
		parsed, ok := strconv.parse_f64(text)
		if !ok || !(abs(parsed) <= max(f64)) {
			return .Below_Minimum if minus else .Above_Maximum
		}
		x = parsed
	}
	if !narrow {
		(^f64)(dest)^ = x
		return .None
	}
	v := f32(x)
	// An integer rounds to `f32` once, from its own value.
	if n.kind == .Int && n.bits != 0 {
		v = f32(i64(n.bits))
	} else if n.kind == .Uint {
		v = f32(n.bits)
	}
	if (n.kind == .Float || n.kind == .Wide) && !is_binary && f32_double_rounds(x) {
		// Rounds the decimal once; guard `ok || abs(parsed) > max(f32)` so non-decimal text keeps `f32(x)` while overflow still refuses.
		if parsed, ok := strconv.parse_f32(text); ok || abs(parsed) > max(f32) {
			v = parsed
		}
	}
	if abs(v) > max(f32) && abs(x) <= max(f64) {
		return .Below_Minimum if v < 0 else .Above_Maximum
	}
	(^f32)(dest)^ = v
	return .None
}

@(require_results)
enum_lookup_by_name_info :: proc "contextless" (info: ^runtime.Type_Info_Enum, text: string) -> (u64, bool) {
	return enum_lookup_by_name_slices(info.names, info.values, text)
}

@(require_results)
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

@(require_results)
enum_lookup_by_number :: proc "contextless" (info: ^runtime.Type_Info_Enum, signed: bool, n: spell.Number) -> (u64, bool) {
	if signed {
		if n.kind != .Int {
			return 0, false
		}
		for x in info.values {
			if i64(x) == i64(n.bits) {
				return n.bits, true
			}
		}
		return 0, false
	}
	if !(n.kind == .Uint || n.kind == .Int && i64(n.bits) >= 0) {
		return 0, false
	}
	for x in info.values {
		if u64(x) == n.bits {
			return n.bits, true
		}
	}
	return 0, false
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

// Sets the `Maybe` or pointer `rec` at `dest` to nil.
@(private)
store_null :: #force_no_inline proc "contextless" (rec: ^Record, m: ^Meta, dest: uintptr) {
	if rec.kind == .Ptr {
		(^rawptr)(dest)^ = nil
		return
	}
	intrinsics.mem_zero(rawptr(dest), int(m.size))
	if m.tag_size != 0 {
		write_size(dest + uintptr(m.tag), 0, int(m.tag_size))
	}
}

// Stores number `n` (whose token has `tok_len` bytes) into the element of `Maybe` record `rec` at `dest` and sets its
// tag, when the element is a number kind and `n` fits it exactly. False leaves `dest` as it was, for the cold path to
// read or refuse.
// Invariant: a `Maybe` of a scalar has `m.size` equal to the scalar's size, so no bytes lie between it and the tag.
@(private, require_results)
store_maybe_number :: #force_no_inline proc "contextless" (rec: ^Record, m: ^Meta, dest: uintptr, n: spell.Number, tok_len: u32) -> bool {
	elem := (^Record)(uintptr(rec.first) - size_of(Record))
	if elem.kind < .I8 || elem.kind > .F64 || m.tag_size == 0 || !store_number(elem.kind, n, dest + uintptr(elem.offset), tok_len) {
		return false
	}
	if read_size(dest + uintptr(m.tag), int(m.tag_size)) == 0 {
		write_size(dest + uintptr(m.tag), 1, int(m.tag_size))
	}
	return true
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

// Stores a `time.Time` at `dest`: an RFC 3339 date-time with an offset (allowing optional `:SS` when
// `h.optional_seconds` is set, and space for `T`), or a number of seconds since the Unix epoch.
@(private, require_results)
store_time :: proc "contextless" (h: ^Reader, t: tape.Token, dest: uintptr, $number: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number) -> (Typed_Refusal, bool) {
	at: time.Time
	detail: Typed_Refusal
	oom := false
	#partial switch t.kind {
	case .Number:
		at, detail = epoch_time(number(h.base[:h.len], t))
	case .String, .Plain:
		at, detail, oom = text_time(h, t)
	case:
		return .Expected_Date_Time, false
	}
	if !oom && detail == .None {
		(^time.Time)(dest)^ = at
	}
	return detail, oom
}

@(private = "file", require_results)
epoch_time :: proc "contextless" (n: spell.Number) -> (time.Time, Typed_Refusal) {
	if nsec, ok := spell.epoch_to_nsec(n); ok {
		return make_time_from_nsec(nsec), .None
	}
	return {}, .Out_Of_Range
}

@(private = "file", require_results)
text_time :: proc "contextless" (h: ^Reader, t: tape.Token) -> (time.Time, Typed_Refusal, bool) {
	buf: [64]u8 = ---
	text, held, status := token_text(h, t, buf[:])
	if status == .OOM {
		return {}, .None, true
	}
	if status == .Unspellable {
		return {}, .Bad_Date_Time, false
	}
	defer free_block(h, held, h.scratch)
	nsec, spelled, in_range := spell.date_time_nsec(text, h.optional_seconds)
	if !spelled {
		return {}, .Bad_Date_Time, false
	}
	if !in_range {
		return {}, .Out_Of_Range, false
	}
	return make_time_from_nsec(nsec), .None, false
}
