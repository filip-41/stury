package msgpack

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/codec/binary"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// MessagePack wire-format tables, header decoders, token spelling layout, `Walk` state, and structural item skipper.

@(private)
DETAILS :: binary.Detail_Codes{
	no_item         = u8(Detail.No_Item),
	count_too_large = u8(Detail.Count_Too_Large),
	trailing        = u8(Detail.Trailing),
}

// Inline open container stack capacity in the walk's stack frame before heap spill.
WALK_LEVELS :: 1024

// Inline stack capacity for rewalks inside `find` / `scan`.
@(private)
REWALK_LEVELS :: 64

@(private)
MAX_LEVELS :: u64(max(int) / size_of(Level))

#assert(size_of(Walk(.Msgpack, hook.No_Hooks, true, hook.NO_HOOKS_CAPS)) + WALK_LEVELS * size_of(Level) <= 32 * 1024)

// Guaranteed stack budget below caller frame.
READ_STACK :: 48 * 1024

// Open container frame holding remaining item slots in bits 0..55 and `FLAG_OBJECT` in bit 62.
@(private)
Level :: struct {
	frame: u64,
}

#assert(tape.Kind.False == tape.Kind(1) && tape.Kind.True == tape.Kind(2))
#assert(tape.Kind.Object == tape.Kind(u8(tape.Kind.Array) + 1))

@(private)
FLAG_OBJECT :: u64(1) << 62
@(private)
COUNT_MASK :: u64(1) << 56 - 1
#assert(FLAG_OBJECT & COUNT_MASK == 0)

@(private)
frame_of :: #force_inline proc "contextless" (arg, pair: u64) -> u64 {
	return max(arg << pair, 1) | pair << 62
}

@(private)
key_is_due :: #force_inline proc "contextless" (top: u64) -> bool {
	return top & (FLAG_OBJECT | 1) == FLAG_OBJECT
}

// Token spelling layout for MessagePack tokens beyond the shared bits in `tape`.
// In a string or binary token's spelling, bits 11..13 hold its header length (1, 2, 3, or 5 bytes).
// General `ext` payloads set `STR_EXT` (bit 14, with bits 11..13 clear so `bounds` returns 0, avoiding overlap
// with the preceding `.Tag_Number` fact). MessagePack Timestamp (`ext -1`) `.String` values set
// `tape.date_bits(.Datetime)` (`STYLE_DATED` in bits 11..13, bits 14..15 = 0).
@(private = "file")
HEAD_SHIFT :: 11
@(private = "file")
HEAD_MASK :: u16(7)
@(private)
STR_EXT :: u16(1 << 14)

#assert(HEAD_SHIFT == tape.TEXT_STYLE_SHIFT)
#assert((HEAD_MASK << HEAD_SHIFT) == tape.TEXT_STYLE)
#assert((HEAD_MASK << HEAD_SHIFT) & (tape.SPELLING_SHARED | STR_EXT) == 0)
#assert(STR_EXT & tape.SPELLING_SHARED == 0)
#assert(tape.STYLE_DATED & (tape.SPELLING_SHARED | STR_EXT) == 0)

// Reports whether token `t` is a MessagePack Timestamp (`ext -1`) `.String` value.
@(private)
is_timestamp :: #force_inline proc "contextless" (t: tape.Token) -> bool {
	return t.kind == .String && t.role == .Value && t.spelling & tape.TEXT_STYLE == tape.STYLE_DATED
}

// The spelling of a string/bin/ext token with head length `hl`.
@(private)
head_spelling :: #force_inline proc "contextless" (hl: u64) -> u16 {
	return u16(hl & 7) << HEAD_SHIFT
}

// The length of the header before the token's payload.
@(private)
head_of_spelling :: #force_inline proc "contextless" (spelling: u16) -> u8 {
	return u8(spelling >> HEAD_SHIFT & HEAD_MASK)
}

// The `End` token of a MessagePack container ending at `end` (all MessagePack containers have definite length).
@(private)
end_token :: #force_inline proc "contextless" (end: u64) -> tape.Token {
	return {lo = end, kind = .End}
}

// A number token's number kind in bits 0..3 (`tape.NUMBER_KIND`).
@(private)
NUMBER_INT :: u16(1)
@(private)
NUMBER_FLOAT :: u16(2)

@(private)
Walk :: struct($S: Spec, $H: typeid, $LAX: bool, $C: hook.Capabilities) {
	src:       []u8,
	whole:     u64,
	hooks:     ^H,
	rooms:     uintptr,
	stack:     [^]Level,
	allocator: runtime.Allocator,
	ctx:       ^runtime.Context,
	depth:     u64,
	limit:     u64,
	room:      u64,
	owned:     bool,
	lax_utf8:  bool,
	tolerated: bool,
	has_ext:   bool,
	steps:     [int(LAX)]u64,
	piece:     [1]^Piece,
}

@(private)
walk_init :: #force_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), src: []u8, h: ^H, stack: [^]Level, limit, room: u64, opts: Options) {
	w.src, w.hooks, w.stack, w.limit, w.room = src, h, stack, limit, room
	w.lax_utf8 = .Invalid_Utf8 in opts.tolerate
}

@(private)
WINDOWS :: hook.Capabilities{.Windows}

@(private)
Class :: enum u8 {
	Fixint,      // 0x00..0x7f, 0xe0..0xff
	Fixmap,      // 0x80..0x8f
	Fixarray,    // 0x90..0x9f
	Fixstr,      // 0xa0..0xbf
	Nil,         // 0xc0
	Reserved,    // 0xc1
	False,       // 0xc2
	True,        // 0xc3
	Bin_N,       // 0xc4..0xc6
	Ext_N,       // 0xc7..0xc9
	Float,       // 0xca..0xcb
	Uint_N,      // 0xcc..0xcf
	Int_N,       // 0xd0..0xd3
	Fixext,      // 0xd4..0xd8
	Str_N,       // 0xd9..0xdb
	Container_N, // 0xdc..0xdf
}

// Bit 6 of `CLASS[b]`: allowed map key lead byte (integers, strings, binaries, plus `0xc1` so `0xc1` reaches `.Reserved`).
@(private)
KEY_OK :: u8(0x40)

// Packed 256-byte format-byte table:
// - bits 0..3: `Class` (0..15)
// - bits 4..5: `arg_width_log2` (0 -> 1 B, 1 -> 2 B, 2 -> 4 B, 3 -> 8 B)
// - bit 6: `KEY_OK`
@(private, rodata)
CLASS := [256]u8 {
	0x00 ..= 0x7f = u8(Class.Fixint) | KEY_OK,
	0x80 ..= 0x8f = u8(Class.Fixmap),
	0x90 ..= 0x9f = u8(Class.Fixarray),
	0xa0 ..= 0xbf = u8(Class.Fixstr) | KEY_OK,
	0xc0 = u8(Class.Nil),
	0xc1 = u8(Class.Reserved) | KEY_OK,
	0xc2 = u8(Class.False),
	0xc3 = u8(Class.True),
	0xc4 = u8(Class.Bin_N) | (0 << 4) | KEY_OK,
	0xc5 = u8(Class.Bin_N) | (1 << 4) | KEY_OK,
	0xc6 = u8(Class.Bin_N) | (2 << 4) | KEY_OK,
	0xc7 = u8(Class.Ext_N) | (0 << 4),
	0xc8 = u8(Class.Ext_N) | (1 << 4),
	0xc9 = u8(Class.Ext_N) | (2 << 4),
	0xca = u8(Class.Float) | (2 << 4),
	0xcb = u8(Class.Float) | (3 << 4),
	0xcc = u8(Class.Uint_N) | (0 << 4) | KEY_OK,
	0xcd = u8(Class.Uint_N) | (1 << 4) | KEY_OK,
	0xce = u8(Class.Uint_N) | (2 << 4) | KEY_OK,
	0xcf = u8(Class.Uint_N) | (3 << 4) | KEY_OK,
	0xd0 = u8(Class.Int_N) | (0 << 4) | KEY_OK,
	0xd1 = u8(Class.Int_N) | (1 << 4) | KEY_OK,
	0xd2 = u8(Class.Int_N) | (2 << 4) | KEY_OK,
	0xd3 = u8(Class.Int_N) | (3 << 4) | KEY_OK,
	0xd4 ..= 0xd8 = u8(Class.Fixext),
	0xd9 = u8(Class.Str_N) | (0 << 4) | KEY_OK,
	0xda = u8(Class.Str_N) | (1 << 4) | KEY_OK,
	0xdb = u8(Class.Str_N) | (2 << 4) | KEY_OK,
	0xdc = u8(Class.Container_N) | (1 << 4),
	0xdd = u8(Class.Container_N) | (2 << 4),
	0xde = u8(Class.Container_N) | (1 << 4),
	0xdf = u8(Class.Container_N) | (2 << 4),
	0xe0 ..= 0xff = u8(Class.Fixint) | KEY_OK,
}

@(private)
wlen_of :: #force_inline proc "contextless" (cls: u8) -> u8 {
	return u8(1) << (cls >> 4 & 3)
}

@(private)
arg_width :: #force_inline proc "contextless" (b: u8) -> u8 {
	return wlen_of(CLASS[b])
}

@(private)
container_head_len :: #force_inline proc "contextless" (b: u8) -> u8 {
	if b == 0xdc || b == 0xde {
		return 3
	}
	if b == 0xdd || b == 0xdf {
		return 5
	}
	return 1
}

// Reads `wlen` big-endian argument bytes (`1`, `2`, `4`, or `8`) at `src[i + 1:]`.
@(private)
read_arg :: #force_inline proc "contextless" (src: []u8, i: u64, wlen: u8) -> (arg: u64, ok: bool) #no_bounds_check {
	w := u64(wlen)
	if i + 9 <= u64(len(src)) {
		val := u64(intrinsics.unaligned_load((^u64be)(raw_data(src)[i + 1:])))
		return val >> (64 - (w << 3)), true
	}
	if w > u64(len(src)) - i - 1 {
		return 0, false
	}
	for k in u64(0) ..< w {
		arg = arg << 8 | u64(src[i + 1 + k])
	}
	return arg, true
}

@(private)
sign_extend :: #force_inline proc "contextless" (arg: u64, wlen: u8) -> i64 {
	switch wlen {
	case 1:
		return i64(i8(arg))
	case 2:
		return i64(i16(arg))
	case 4:
		return i64(i32(arg))
	}
	return i64(arg)
}

@(private)
fault :: #force_inline proc "contextless" (at: u64, kind: tape.Fault_Kind, detail := Detail.None) -> hook.Walk_Result {
	return hook.walk_result(at, u8(kind), u8(detail))
}

@(private)
node_bound :: #force_inline proc "contextless" (src: []u8, depth: u64) -> u64 {
	_ = depth
	return u64(len(src)) + 16
}

@(private)
expected_ascii_text :: #force_inline proc "contextless" (b: u64, src: []u8, q, n: u64) -> bool #no_bounds_check {
	e := (^hook.Expected_Key)(uintptr(b))
	if e.word != tape.key_word(n) || q + 8 > u64(len(src)) {
		return false
	}
	p := raw_data(src)[q:]
	if n <= 8 {
		return (((kernel.load8(p) ~ e.head) & e.tail) | (e.head & 0x8080_8080_8080_8080)) == 0
	}
	return n <= 16 && kernel.load8(p) == e.head && kernel.load8(p[n - 8:]) == e.tail && ((e.head | e.tail) & 0x8080_8080_8080_8080) == 0
}

// Advances structurally past one complete MessagePack item starting at `lo` within `src[:hi]` (no UTF-8 check).
// Returns `(end, true)` when valid and `end <= hi`, or `(0, false)` on truncation, reserved `0xc1`, or overshoot.
@(private)
skip_mp_item :: proc "contextless" (src: []u8, lo, hi: u64) -> (u64, bool) #no_bounds_check {
	lim := min(hi, u64(len(src)))
	i := lo
	need := u64(1)
	for need > 0 {
		if i >= lim {
			return 0, false
		}
		need -= 1
		b := src[i]
		cls := CLASS[b]
		switch Class(cls & 15) {
		case .Fixint, .Nil, .False, .True:
			i += 1
		case .Uint_N, .Int_N, .Float:
			wlen := u64(wlen_of(cls))
			if wlen > lim - i - 1 {
				return 0, false
			}
			i += 1 + wlen
		case .Fixstr:
			arg := u64(b & 0x1f)
			if arg > lim - i - 1 {
				return 0, false
			}
			i += 1 + arg
		case .Str_N, .Bin_N:
			wlen := wlen_of(cls)
			arg, ok := read_arg(src, i, wlen)
			hl := u64(1 + wlen)
			if !ok || hl > lim - i || arg > lim - i - hl {
				return 0, false
			}
			i += hl + arg
		case .Fixext:
			arg := u64(1) << (b - 0xd4)
			if 2 > lim - i || arg > lim - i - 2 {
				return 0, false
			}
			i += 2 + arg
		case .Ext_N:
			wlen := wlen_of(cls)
			arg, ok := read_arg(src, i, wlen)
			hl := u64(2 + wlen)
			if !ok || hl > lim - i || arg > lim - i - hl {
				return 0, false
			}
			i += hl + arg
		case .Fixarray, .Fixmap:
			arg := u64(b & 0x0f)
			pair := u64(b < 0x90)
			if arg > (lim - i - 1) >> pair {
				return 0, false
			}
			i += 1
			need += arg << pair
		case .Container_N:
			wlen := wlen_of(cls)
			arg, ok := read_arg(src, i, wlen)
			hl := u64(1 + wlen)
			pair := u64(b >= 0xde)
			if !ok || hl > lim - i || arg > (lim - i - hl) >> pair {
				return 0, false
			}
			i += hl
			need += arg << pair
		case .Reserved:
			return 0, false
		}
	}
	return i, true
}
