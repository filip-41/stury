#+vet !unused-imports
package html

import "base:intrinsics"
import "base:runtime"
import "core:simd"
import "stury:lib/base/kernel"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// HTML5 tokenizer (section 13.2.5 and character references).
// Reads UTF-8 from byte `from`, returning a `hook.Walk_Result` offset/fault. Allocates nothing until an element
// exceeds `ATTRS_INLINE` (16) attributes, then uses the passed `allocator` via `ctx` (never `default_context`).

@(private)
Content :: enum u8 {
	Data,
	Rcdata,
	Rawtext,
	Script_Data,
	Plaintext,
	Cdata_Section,
}

@(private)
Html_Token_Kind :: enum u8 {
	Text,
	Start_Tag,
	End_Tag,
	Comment,
	Doctype,
	Instruction,
	Error,
}

@(private)
Token_Flag :: enum u8 {
	Self_Closing,
	Force_Quirks,
}

@(private)
Mode :: enum u8 {
	Data,
	Text,
	Rcdata,
	Raw,
	Verbatim,
	Name,
	Value,
}

@(private)
Span_Flag :: enum u8 {
	Ref,
	Nul,
	Upper,
	Cr,
	Invalid,
	Missing,
	Owned,
}

@(private)
Span_Flags :: bit_set[Span_Flag; u8]

@(private)
Span :: struct {
	lo:    u64,
	n:     u32,
	mode:  Mode,
	flags: Span_Flags,
}

@(private)
Attribute :: struct {
	name, value: Span,
}

@(private)
Html_Token :: struct {
	lo, hi:               u64,
	name, data:           Span,
	public_id, system_id: Span,
	attrs:                []Attribute,
	kind:                 Html_Token_Kind,
	flags:                bit_set[Token_Flag; u8],
	detail:               Detail,
}

@(private)
Token_Action :: enum u8 {
	Next,
	Stop,
	Rcdata,
	Rawtext,
	Script_Data,
	Plaintext,
	Foreign,
	Html,
}

@(private)
tokenizer_run :: #force_inline proc(
	t: ^Tokenizer($H, $STREAM),
	src: []u8,
	h: ^H,
	ctx: runtime.Context,
	start_at, end_at: u64,
	judged: u64,
	in_foreign: bool,
	last: []u8,
	last_set, last_plain: bool,
	start: Content,
	allocator: runtime.Allocator,
	$on: proc "contextless" (h: ^H, tok: ^Html_Token) -> Token_Action,
) -> u64 {
	t.ctx = ctx
	t.h = h
	t.base = raw_data(src)
	t.text_lo = start_at
	t.judged = judged
	t.in_foreign = in_foreign
	t.attrs = t.inline[:]
	t.allocator = allocator
	t.last = last
	t.last_set = last_set
	t.last_plain = last_plain
	t.content = start
	t.text_mode = content_mode(start)
	t.tier = kernel.tier()
	p := t.base[start_at:]
	end := t.base[end_at:]
	r: u64
	switch start {
	case .Data:          r = st_data(p, end, t, on)
	case .Rcdata:        r = st_rcdata(p, end, t, on)
	case .Rawtext:       r = st_rawtext(p, end, t, on)
	case .Script_Data:   r = st_script(p, end, t, on)
	case .Plaintext:     r = st_plaintext(p, end, t, on)
	case .Cdata_Section: r = st_cdata(p, end, t, on)
	}
	delete(t.heap, t.allocator)
	delete(t.hash, t.allocator)
	return r
}

@(private)
tokenize_raw :: proc(
	src: []u8,
	h: ^$H,
	$on: proc "contextless" (h: ^H, t: ^Html_Token) -> Token_Action,
	start := Content.Data,
	last_start_tag := "",
	from := u64(0),
	in_foreign := false,
	allocator := context.allocator,
	ctx: ^runtime.Context = nil,
) -> hook.Walk_Result {
	t: Tokenizer(H, false)
	start_at := min(from, u64(len(src)))
	r := tokenizer_run(&t, src, h, ctx^ if ctx != nil else context, start_at, u64(len(src)), start_at, in_foreign, transmute([]u8)last_start_tag, len(last_start_tag) > 0, true, start, allocator, on)
	return hook.Walk_Result(r)
}

@(private)
tokenize :: proc(
	src: []u8,
	h: ^$H,
	$on: proc "contextless" (h: ^H, t: ^Html_Token) -> Token_Action,
	start := Content.Data,
	last_start_tag := "",
	from := u64(0),
	in_foreign := false,
	allocator := context.allocator,
	ctx: ^runtime.Context = nil,
) -> tape.Error {
	_, err, _ := hook.walk_error(tokenize_raw(src, h, on, start, last_start_tag, from, in_foreign, allocator, ctx), &RULES)
	return err
}

@(private)
decode_room :: proc "contextless" (s: Span) -> int {
	room := u64(s.n) * 3
	if room > u64(max(int)) {
		return -1
	}
	return int(room)
}

@(private)
Tokenizer :: struct($H: typeid, $STREAM: bool = false) {
	h:            ^H,
	base:         [^]u8,
	tok:          Html_Token,
	text_lo:      u64,
	text_hi:      u64,
	lo:           u64,
	mark:         u64,
	judged:       u64,
	text_flags:   Span_Flags,
	flags:        Span_Flags,
	text_mode:    Mode,
	content:      Content,
	tier:         kernel.Tier,
	back:         Back,
	ret:          Return,
	quote:        u8,
	system:       bool,
	in_foreign:   bool,
	kept:         bool,
	wide:         bool,
	oom:          bool,
	last_set:     bool,
	last_plain:   bool,
	need_more:    bool,
	last:         []u8,
	attr_n:       int,
	attrs:        []Attribute,
	heap:         []Attribute,
	hash:         []u32,
	allocator:    runtime.Allocator,
	ctx:          runtime.Context,
	stream:       ^Stream_Pause,
	save_err_len: int,
	save_judged:  u64,
	text_err_len: int,
	text_judged:  u64,
	esc_lo:       u64,
	esc_err_len:  int,
	esc_judged:   u64,
	inline:       [ATTRS_INLINE]Attribute,
}

@(private)
ATTRS_INLINE :: 16

@(private)
Back :: enum u8 {
	Rcdata,
	Rawtext,
	Script,
	Escaped,
}

@(private)
Return :: enum u8 {
	Data,
	Rcdata,
	Double,
	Single,
	Unquoted,
}

@(private)
STATE_TIER :: kernel.Tier(0)
@(private)
STATE_FEATURES :: kernel.FEATURES[STATE_TIER]

@(private)
C_WS :: 0x01
@(private)
C_UPPER :: 0x02
@(private)
C_LOWER :: 0x04
@(private)
C_DIGIT :: 0x08
@(private)
C_JUDGE :: 0x20
@(private)
C_TAG_END :: 0x40
@(private)
C_ATTR_END :: 0x80

@(private)
C_ALPHA :: C_UPPER | C_LOWER
@(private)
C_ALNUM :: C_ALPHA | C_DIGIT

@(private, rodata)
CLASS := [256]u8 {
	0x00          = C_TAG_END,
	0x01 ..= 0x08 = C_JUDGE,
	'\t'          = C_WS,
	'\n'          = C_WS,
	0x0B          = C_JUDGE,
	0x0C          = C_WS,
	'\r'          = C_WS | C_JUDGE,
	0x0E ..= 0x1F = C_JUDGE,
	' '           = C_WS,
	'"'           = C_ATTR_END,
	'\''          = C_ATTR_END,
	'/'           = C_TAG_END,
	'0' ..= '9'   = C_DIGIT,
	'<'           = C_ATTR_END,
	'='           = C_ATTR_END,
	'>'           = C_TAG_END,
	'A' ..= 'Z'   = C_UPPER,
	'a' ..= 'z'   = C_LOWER,
	0x7F          = C_JUDGE,
	0x80 ..= 0xFF = C_JUDGE,
}

@(private, rodata)
STOP_DATA := kernel.Nibble_Table {
	lo = {0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x07, 0x03, 0x03, 0x02, 0x02, 0x03, 0x0a, 0x03, 0x03, 0x13},
	hi = {0x01, 0x02, 0x04, 0x08, 0x00, 0x00, 0x00, 0x10, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02},
}
@(private, rodata)
STOP_RAW := kernel.Nibble_Table {
	lo = {0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x02, 0x02, 0x03, 0x06, 0x03, 0x03, 0x0b},
	hi = {0x01, 0x02, 0x00, 0x04, 0x00, 0x00, 0x00, 0x08, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02},
}
@(private, rodata)
STOP_PLAIN := kernel.Nibble_Table {
	lo = {0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x02, 0x02, 0x03, 0x02, 0x03, 0x03, 0x07},
	hi = {0x01, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x04, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02},
}
@(private, rodata)
STOP_DASH := kernel.Nibble_Table {
	lo = {0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x02, 0x02, 0x03, 0x0a, 0x07, 0x03, 0x13},
	hi = {0x01, 0x02, 0x04, 0x08, 0x00, 0x00, 0x00, 0x10, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02},
}
@(private, rodata)
STOP_CDATA := kernel.Nibble_Table {
	lo = {0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x02, 0x02, 0x03, 0x02, 0x07, 0x03, 0x0b},
	hi = {0x01, 0x02, 0x00, 0x00, 0x00, 0x04, 0x00, 0x08, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02},
}
@(private, rodata)
STOP_BOGUS := kernel.Nibble_Table {
	lo = {0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x02, 0x02, 0x03, 0x02, 0x03, 0x07, 0x0b},
	hi = {0x01, 0x02, 0x00, 0x04, 0x00, 0x00, 0x00, 0x08, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02},
}
@(private, rodata)
STOP_DOUBLE := kernel.Nibble_Table {
	lo = {0x03, 0x03, 0x07, 0x03, 0x03, 0x03, 0x07, 0x03, 0x03, 0x02, 0x02, 0x03, 0x02, 0x03, 0x03, 0x0b},
	hi = {0x01, 0x02, 0x04, 0x00, 0x00, 0x00, 0x00, 0x08, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02},
}
@(private, rodata)
STOP_SINGLE := kernel.Nibble_Table {
	lo = {0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x07, 0x07, 0x03, 0x02, 0x02, 0x03, 0x02, 0x03, 0x03, 0x0b},
	hi = {0x01, 0x02, 0x04, 0x00, 0x00, 0x00, 0x00, 0x08, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02},
}
@(private, rodata)
STOP_PI := kernel.Nibble_Table {
	lo = {0x02, 0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x02, 0x02, 0x03, 0x02, 0x03, 0x07, 0x0f},
	hi = {0x01, 0x02, 0x00, 0x04, 0x00, 0x00, 0x00, 0x08, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02},
}

when !kernel.NO_SIMD {
	@(private, require_results, enable_target_feature = STATE_FEATURES)
	stop_mask16 :: #force_inline proc "contextless" (v: #simd[16]u8, table: kernel.Nibble_Table) -> #simd[16]u8 {
		V :: #simd[16]u8
		lo := kernel.lookup16(STATE_TIER, table.lo, simd.bit_and(v, V(0x0f)))
		hi := kernel.lookup16(STATE_TIER, table.hi, simd.shr(v, V(4)))
		return simd.lanes_ne(simd.bit_and(lo, hi), V(0))
	}

	@(private, require_results)
	stop_loop :: #force_inline proc "contextless" (p, end: [^]u8, table: kernel.Nibble_Table, $T: kernel.Tier) -> [^]u8 #no_bounds_check {
		q := p
		for {
			live := int(intrinsics.ptr_sub(end, q))
			if live >= 64 {
				m := kernel.pack(kernel.has(kernel.classes(T, kernel.load(q), table), 0xFF))
				if m != 0 {
					return q[intrinsics.count_trailing_zeros(m):]
				}
				q = q[64:]
				continue
			}
			if live <= 0 {
				return end
			}
			b := kernel.load_padded(q[:live], 0)
			m := kernel.pack(kernel.has(kernel.classes(T, b, table), 0xFF)) & (u64(1) << uint(live) - 1)
			return q[intrinsics.count_trailing_zeros(m):] if m != 0 else end
		}
	}

	@(private, require_results, enable_target_feature = STATE_FEATURES)
	stop_at_bulk :: #force_no_inline proc "contextless" (p, end: [^]u8, table: kernel.Nibble_Table) -> [^]u8 #no_bounds_check {
		return stop_loop(p, end, table, STATE_TIER)
	}
}

@(private, require_results, enable_target_feature = STATE_FEATURES)
stop_at :: #force_inline proc "contextless" (p, end: [^]u8, table: kernel.Nibble_Table, tier: kernel.Tier) -> [^]u8 #no_bounds_check {
	when kernel.NO_SIMD {
		_ = tier
		lo := transmute([16]u8)table.lo
		hi := transmute([16]u8)table.hi
		q := p
		for q < end {
			c := q[0]
			if lo[c & 15] & hi[c >> 4] != 0 {
				return q
			}
			q = q[1:]
		}
		return end
	} else {
		q := p
		live := int(intrinsics.ptr_sub(end, q))
		if live >= 16 {
			k := kernel.first_lane16(stop_mask16(kernel.load16(q), table))
			if k < 16 {
				return q[k:]
			}
			q = q[16:]
			live -= 16
		}
		if live >= 64 {
			when ODIN_ARCH == .amd64 {
				if tier == .V3 {
					return stop_at_v3(q, end, table)
				}
			} else {
				_ = tier
			}
			return stop_at_bulk(q, end, table)
		}
		for live >= 16 {
			k := kernel.first_lane16(stop_mask16(kernel.load16(q), table))
			if k < 16 {
				return q[k:]
			}
			q = q[16:]
			live -= 16
		}
		if live <= 0 {
			return end
		}
		if v, mask, ok := kernel.head16(q, live); ok {
			k := kernel.first_lane16(simd.bit_and(stop_mask16(v, table), mask))
			return q[k:] if k < 16 else end
		}
		lo := transmute([16]u8)table.lo
		hi := transmute([16]u8)table.hi
		for q < end {
			c := q[0]
			if lo[c & 15] & hi[c >> 4] != 0 {
				return q
			}
			q = q[1:]
		}
		return end
	}
}

@(private)
at :: #force_inline proc "contextless" (t: ^Tokenizer($H, $STREAM), p: [^]u8) -> u64 {
	return u64(intrinsics.ptr_sub(p, t.base))
}

@(private)
content_mode :: #force_inline proc "contextless" (c: Content) -> Mode {
	switch c {
	case .Data:                              return .Data
	case .Rcdata:                            return .Rcdata
	case .Rawtext, .Script_Data, .Plaintext: return .Raw
	case .Cdata_Section:                     return .Verbatim
	}
	return .Data
}

@(private)
span_of :: #force_inline proc "contextless" (t: ^Tokenizer($H, $STREAM), lo, hi: u64, mode: Mode, flags: Span_Flags) -> Span {
	t.wide ||= hi - lo > u64(max(u32))
	return {lo = lo, n = u32(hi - lo), mode = mode, flags = flags}
}

