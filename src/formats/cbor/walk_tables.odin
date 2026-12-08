package cbor

import "base:intrinsics"
import "stury:lib/codec/binary"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// CBOR walk framing, token spelling bits, initial-byte dispatch table, and head-argument readers.

@(private)
DETAILS :: binary.Detail_Codes{
	no_item         = u8(Detail.No_Item),
	count_too_large = u8(Detail.Count_Too_Large),
	trailing        = u8(Detail.Trailing),
}

// Open levels a read keeps in its frame. A deeper item moves them to memory from the read's allocator, so a `validate`
// within this depth allocates nothing.
WALK_LEVELS :: 1024

// Open levels a walk read again keeps in its frame, which is small as it borrows the walk it runs in.
@(private)
REWALK_LEVELS :: 64

// The most levels a walk holds, whose bytes an `int` counts.
@(private)
MAX_LEVELS :: u64(max(int) / size_of(Level(.Length_First)))

// The stack each read needs below its caller's frame, from its entry to its deepest call, with room for an allocator's
// calls. A thread with less faults on its guard page, as a read first reads this much of it a page at a time.
READ_STACK :: 48 * 1024

// The frame of an open item: the items it still waits for in the low 56 bits, and flags. A map waits for two items per
// pair, so its key is due while the count is even. An indefinite item holds `INDEF_COUNT` and its break ends it. A tag
// waits for its one content item. In a spec that orders keys, `prev` is the span of the map's last key, zero before
// its first.
@(private)
Level :: struct($S: Spec) {
	frame: u64,
	prev:  [int(S >= .Deterministic)][2]u64,
}

// The kinds a token is cast from a head's bits: a boolean is the `Kind` its initial byte less 0xf3 names, and a map
// follows an array.
#assert(tape.Kind.False == tape.Kind(1) && tape.Kind.True == tape.Kind(2))
#assert(tape.Kind.Object == tape.Kind(u8(tape.Kind.Array) + 1))

@(private)
FLAG_OBJECT :: u64(1) << 62
@(private)
FLAG_INDEF :: u64(1) << 61
@(private)
FLAG_TAG :: u64(1) << 60
// The count of items a frame waits for, and `INDEF_COUNT` for an indefinite item, which no count reaches.
@(private)
COUNT_MASK :: u64(1) << 56 - 1
@(private)
INDEF_COUNT :: u64(1) << 55
#assert(FLAG_OBJECT & FLAG_INDEF == 0 && FLAG_INDEF & FLAG_TAG == 0)
#assert((FLAG_OBJECT | FLAG_INDEF | FLAG_TAG) & COUNT_MASK == 0)
#assert(INDEF_COUNT & COUNT_MASK == INDEF_COUNT)

// The frame of an array or map of `arg` items or pairs, `pair` for a map: it waits for `arg` items, or twice that, and
// an empty one for the one item its count supplies at once.
@(private)
frame_of :: #force_inline proc "contextless" (arg, pair: u64) -> u64 {
	return max(arg << pair, 1) | pair << 62
}

// The frame of an indefinite array or map.
@(private)
indefinite_frame :: #force_inline proc "contextless" (pair: u64) -> u64 {
	return FLAG_INDEF | INDEF_COUNT | pair << 62
}

// Whether the item that frame `top` waits for is a key of a map.
@(private)
key_is_due :: #force_inline proc "contextless" (top: u64) -> bool {
	return top & (FLAG_OBJECT | 1) == FLAG_OBJECT
}

// Whether a break may not end frame `top`: it holds no indefinite item, or a map's key has no value yet. A break ends
// an indefinite item where its next item could start, which in a map is before a key.
@(private)
break_refused :: #force_inline proc "contextless" (top: u64) -> bool {
	return top & FLAG_INDEF == 0 || top & (FLAG_OBJECT | 1) == FLAG_OBJECT | 1
}

// What an initial byte starts. `Reserved` is additional information 28 to 30, and 31 on a major type that has no
// indefinite form. Exactly 16 variants so `u8(CLASS[b]) & 15` needs no range check.
@(private)
Class :: enum u8 {
	Int,
	Bytes,
	Text,
	Array,
	Map,
	Tag,
	False,
	True,
	Null,
	Simple,
	Simple_8,
	Float,
	Indefinite_String,
	Indefinite_Container,
	Break,
	Reserved,
}

#assert(len(Class) == 16)

@(private, rodata)
CLASS := [256]Class {
	0x00 ..= 0x1b = .Int,
	0x1c ..= 0x1f = .Reserved,
	0x20 ..= 0x3b = .Int,
	0x3c ..= 0x3f = .Reserved,
	0x40 ..= 0x5b = .Bytes,
	0x5c ..= 0x5e = .Reserved,
	0x5f = .Indefinite_String,
	0x60 ..= 0x7b = .Text,
	0x7c ..= 0x7e = .Reserved,
	0x7f = .Indefinite_String,
	0x80 ..= 0x9b = .Array,
	0x9c ..= 0x9e = .Reserved,
	0x9f = .Indefinite_Container,
	0xa0 ..= 0xbb = .Map,
	0xbc ..= 0xbe = .Reserved,
	0xbf = .Indefinite_Container,
	0xc0 ..= 0xdb = .Tag,
	0xdc ..= 0xdf = .Reserved,
	0xe0 ..= 0xf3 = .Simple,
	0xf4 = .False,
	0xf5 = .True,
	0xf6 = .Null,
	0xf7 = .Simple,
	0xf8 = .Simple_8,
	0xf9 ..= 0xfb = .Float,
	0xfc ..= 0xfe = .Reserved,
	0xff = .Break,
}

// The length of an item's head and the shift that leaves its argument in a byte-swapped 8-byte load after the initial
// byte, indexed by additional information up to 27.
@(private, rodata)
HEAD_LEN := [32]u8{0 ..= 23 = 1, 24 = 2, 25 = 3, 26 = 5, 27 = 9}
@(private = "file", rodata)
ARG_SHIFT := [32]u8{24 = 56, 25 = 48, 26 = 32, 27 = 0}

// The head argument of the item at `i` whose initial byte has additional information `ai` in `24..=27`.
@(private)
read_head_wide :: #force_inline proc "contextless" (src: []u8, i: u64, ai: u8) -> (arg: u64, hl: u64, ok: bool) #no_bounds_check {
	hl = u64(HEAD_LEN[ai])
	if i + 9 <= u64(len(src)) {
		w := u64(intrinsics.unaligned_load((^u64be)(raw_data(src)[i + 1:])))
		return w >> ARG_SHIFT[ai], hl, true
	}
	if i + hl > u64(len(src)) {
		return 0, 0, false
	}
	for b in src[i + 1:i + hl] {
		arg = arg << 8 | u64(b)
	}
	return arg, hl, true
}

// The head argument of the item at `i` whose initial byte has additional information `ai` of at most 27, and the
// head's length, false when the head is cut short.
@(private)
read_head :: #force_inline proc "contextless" (src: []u8, i: u64, ai: u8) -> (arg: u64, hl: u64, ok: bool) #no_bounds_check {
	if ai < 24 {
		return u64(ai), 1, true
	}
	return read_head_wide(src, i, ai)
}

@(private)
fault :: #force_inline proc "contextless" (at: u64, kind: tape.Fault_Kind, detail := Detail.None) -> hook.Walk_Result {
	return hook.walk_result(at, u8(kind), u8(detail))
}

// Token spelling bits beyond the ones `tape` gives every format: string head length, container style,
// number kind, and simple value.

// In a string's spelling, bits 11 to 14 hold the length of its head, and `STR_INDEF` marks a span that is the chunks of
// an indefinite string, whose head is its initial byte and whose break follows the span.
@(private = "file")
HEAD_SHIFT :: 11

@(private)
STR_INDEF :: u16(1 << 15)

#assert((u16(0xF) << HEAD_SHIFT) & (tape.SPELLING_SHARED | STR_INDEF) == 0)
#assert(STR_INDEF & tape.SPELLING_SHARED == 0)

// The spelling of a string token of head length `hl`.
@(private)
head_spelling :: #force_inline proc "contextless" (hl: u64) -> u16 {
	return u16(hl) << HEAD_SHIFT
}

// The length of the head of string token `t`.
@(private)
head_of_spelling :: #force_inline proc "contextless" (spelling: u16) -> u8 {
	return u8(spelling >> HEAD_SHIFT & 0xF)
}

// In a container's spelling, an indefinite length, which ends at a break.
@(private)
STYLE_INDEFINITE :: u16(1 << 13)

#assert(STYLE_INDEFINITE & tape.CONTAINER_STYLE == STYLE_INDEFINITE)

// The `End` token of the container that ends at `end`, which an indefinite one spans its break byte of.
@(private)
end_token :: #force_inline proc "contextless" (end: u64, indefinite: bool) -> tape.Token {
	if indefinite {
		return {lo = end - 1, n = 1, kind = .End, spelling = STYLE_INDEFINITE}
	}
	return {lo = end, kind = .End}
}

// A number token's number kind, which `node_number` reads it by: an integer, a float, a bignum of tag 2 or 3, a decimal
// fraction of tag 4 and a bigfloat of tag 5. The span of a folded number is its tag's content.
@(private)
NUMBER_INT :: u16(1)

@(private)
NUMBER_FLOAT :: u16(2)

@(private)
NUMBER_BIG :: u16(3)

@(private)
NUMBER_BIG_NEGATIVE :: u16(4)

@(private)
NUMBER_DECIMAL :: u16(5)

@(private)
NUMBER_BIGFLOAT :: u16(6)

// The spelling of a simple value that is no boolean and no null, a `Null` token: the value plus one, shifted past bit 0.
@(private)
simple_spelling :: #force_inline proc "contextless" (v: u8) -> u16 {
	return (u16(v) + 1) << 1
}
