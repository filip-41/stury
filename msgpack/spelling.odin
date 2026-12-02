package msgpack

import "stury:lib/core/tape"

// Token spelling layout for MessagePack tokens beyond the shared bits in `tape`.

// In a string or binary token's spelling, bits 11..13 hold its header length (1, 2, 3, or 5 bytes).
// General `ext` payloads set `STR_EXT` (bit 14, with bits 11..13 clear so `bounds` returns 0, avoiding overlap
// with the preceding `.Tag_Number` fact). MessagePack Timestamp (`ext -1`) `.String` values set
// `tape.date_bits(.Datetime)` (`STYLE_DATED` in bits 11..13, bits 14..15 = 0).
@(private)
HEAD_SHIFT :: 11
@(private)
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
