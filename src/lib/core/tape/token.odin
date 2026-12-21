package tape

import "base:intrinsics"
import "stury:lib/base/spell"

// A token represents one event emitted by a format walk (a value, key, metadata fact, or container end).
// Walks stream tokens to hooks in source order, and `Document` stores them flat in preorder as its nodes.

// Value or structural kind of a token.
Kind :: enum u8 {
	Null,
	False,
	True,
	Number,
	Bytes,
	String,
	Plain,
	Array,
	Object,
	End, // closes the innermost open container; never stored in a `Document`
}

// Ordering invariant: scalars < containers < `End`, with `.String`/`.Plain` adjacent so hot key checks use one mask.
#assert(Kind.True < Kind.Number && Kind.Number < Kind.Bytes && Kind.Bytes < Kind.String)
#assert(u8(Kind.Plain) - u8(Kind.String) == 1 && u8(Kind.Array) == u8(Kind.Plain) + 1)
#assert(Kind.Array < Kind.Object && Kind.Object < Kind.End)

// Semantic role of a token inside its parent container. All metadata roles follow `Key`.
Role :: enum u8 {
	Value,
	Key,
	Comment,          // precedes the next value
	Comment_Inline,   // on the same line after the preceding value
	Comment_Foot,     // after the last child (or inside an empty container), attached to the container
	Tag,
	Tag_Number,
	Anchor,
	Alias,
	Instruction,      // precedes the next value
	Instruction_Foot, // after the last child (or inside an empty container), attached to the container
	Doctype,
	Directive,
	Attribute,        // its `kind` byte holds its `Fact_Marks` (see `attribute_token`)
	Namespace,        // no span: the namespace a read gives the next element, a `Known_Namespace` in its `spelling`
}

// Ordering invariant: metadata facts immediately follow `Key`, so hooks tell values/keys apart from facts in one comparison.
#assert(Role.Value < Role.Key && u8(Role.Comment) == u8(Role.Key) + 1)

// A 16-byte walk event, stored directly as a node in `Document.nodes`.
Token :: struct {
	// Source byte offset (or original input offset under `.Held`); 1-based column/index on `SPELLING_PLACED` synthetic
	// keys (`n == 0`); opening delimiter offset on containers; unused on `.Namespace`.
	lo:       u64,
	// Byte length for scalars; for containers in a `Document`, total node count of the subtree (so next sibling is `i + n`).
	n:        u32,
	kind:     Kind,
	role:     Role,
	// Format-specific flags for scalars; for containers in a `Document`, direct child count saturated at
	// `MAX_CHILDREN`, combined with `CONTAINER_STYLE` and `CONTAINER_PARTIAL`.
	spelling: u16,
}

Node :: Token

// Reports whether token `t`'s byte span `(lo, n)` fits within `src` without overflow.
@(require_results)
token_in_bounds :: #force_inline proc "contextless" (src: []u8, t: Token) -> bool {
	return t.lo <= u64(len(src)) && u64(t.n) <= u64(len(src)) - t.lo
}

#assert(size_of(Token) == 16 && offset_of(Token, n) == 8)
#assert(offset_of(Token, kind) == 12 && offset_of(Token, role) == 13 && offset_of(Token, spelling) == 14)

// Packs the upper 64-bit word (`n`, `.String`, `.Key`, `spelling = 0`) of an unescaped key token.
// XOR (`~`) is bijective on all `u64`s so lengths past `max(u32)` never alias valid key lengths.
@(require_results)
key_word :: #force_inline proc "contextless" (n: u64) -> u64 {
	when ODIN_ENDIAN != .Little {
		#panic("tape.key_word assumes little-endian Token layout")
	}
	return n ~ (u64(Kind.String) << 32 | u64(Role.Key) << 40)
}

// Returns 0 when `t` is an unescaped `.String` or `.Plain` token (`SPELLING_DECODE == 0`), or non-zero otherwise.
@(require_results)
plain_key_fail :: #force_inline proc "contextless" (t: ^Token) -> u32 {
	#assert(offset_of(Token, kind) == 12 && offset_of(Token, spelling) == 14 && SPELLING_DECODE == 1)
	when ODIN_ENDIAN == .Little {
		w := (^u32)(uintptr(t) + 12)^
		return (w - u32(Kind.String)) & 0x0001_00FE
	} else {
		return 0 if u8(t.kind) - u8(Kind.String) <= 1 && t.spelling & SPELLING_DECODE == 0 else 1
	}
}

// Reads key token `kp` in one 64-bit header load on little-endian targets, returning its byte length, raw kind, and
// `ok = true` when it is an unescaped `.String` or `.Plain` key (otherwise `ok = false`).
// Precondition: `kp` points to a `.Key` token.
@(private, require_results)
plain_key_hdr :: #force_inline proc "contextless" (kp: ^Token) -> (key_n: u32, key_kind: u8, ok: bool) {
	#assert(SPELLING_DECODE == 1)
	when ODIN_ENDIAN == .Little {
		hdr := (^u64)(uintptr(kp) + 8)^
		hi := u32(hdr >> 32)
		// `(kind - .String) & 0xFE == 0` accepts only `{.String, .Plain}` with no borrow into `spelling` bit 0.
		if intrinsics.expect(((hi - u32(Kind.String)) & (u32(SPELLING_DECODE) << 16 | 0xFE)) != 0, false) {
			return 0, 0, false
		}
		return u32(hdr), u8(hi), true
	} else {
		t := kp^
		if intrinsics.expect(u8(t.kind) - u8(Kind.String) <= 1 && t.spelling & SPELLING_DECODE == 0, true) {
			return t.n, u8(t.kind), true
		}
		return 0, 0, false
	}
}

// Convenience wrapper around `plain_key_hdr` for callers that only need the unescaped key's byte length.
@(private, require_results)
plain_key_len :: #force_inline proc "contextless" (kp: ^Token) -> (key_n: u32, ok: bool) {
	n, _, plain := plain_key_hdr(kp)
	return n, plain
}

// Index into `Document.nodes`. Builds refuse inputs that would reach `NO_NODE` nodes.
Node_Index :: distinct u32

ROOT :: Node_Index(0)
NO_NODE :: Node_Index(max(u32))

MAX_CHILDREN :: u16(0x1FFF)

// Container syntax style bits (e.g. CBOR definite/indefinite, YAML flow/block, TOML inline table).
// Walks set these on both the opening container token and its closing `End` token so builders can copy them from `End`
// without re-reading the opening node.
CONTAINER_STYLE :: u16(0x6000)

// Marks a container in a partial document that retained only a subset of its children.
// Its `n` spans only kept nodes, while its child count reflects the full container; if the count is saturated with no
// entry in `Document.counts`, the true count is unknown (e.g. skipped unread or cut short by early stop).
CONTAINER_PARTIAL :: u16(0x8000)
#assert((MAX_CHILDREN | CONTAINER_STYLE | CONTAINER_PARTIAL) == max(u16))
#assert(MAX_CHILDREN & CONTAINER_STYLE == 0 && MAX_CHILDREN & CONTAINER_PARTIAL == 0 && CONTAINER_STYLE & CONTAINER_PARTIAL == 0)

// Exact child count for a container whose 13-bit inline count in `spelling` saturated at `MAX_CHILDREN`.
Child_Count :: struct {
	node:  Node_Index,
	count: u32,
}

// Hard bit-budget rule for `Token.spelling` (16 bits on every scalar node in `Document.nodes`):
// - Only hot-path decode, bounds, or iteration flags belong in `Token.spelling`.
// - Transient walk-time hints (such as `.Credits` escape-length credits) live on the hook, never in `Token.spelling`.
// - Rare semantic metadata belongs in `Document.facts` or `Doc_Ext`, not in scalar spelling bits.
// - Bits 0..4 (`SPELLING_SHARED = 0x001F`) are shared across all formats.
// - Bits 5..10 (6 bits) are free reserve, unreserved across formats.
// - Bits 11..15 are format-defined (`SPELLING_TEXT_KEY` = bit 11, `TEXT_STYLE` = bits 11..13, binary headers, etc.).
SPELLING_DECODE :: u16(1)
SPELLING_QUOTED :: u16(2)
// Combined with `SPELLING_DECODE` when a tolerated rule was triggered (e.g. ill-formed UTF-8 replaced by U+FFFD),
// so decoded text may be longer than the raw source span (`text_room` returns the true bound).
// Invariant, whatever the format: a `.String` or `.Plain` node with no `SPELLING_LAX` holds valid UTF-8 text, as its
// bytes or once decoded. A read refuses ill-formed text or sets this flag, so a reader of node text may skip validating.
SPELLING_LAX :: u16(4)
// Combined with `SPELLING_DECODE` on synthetic positional keys: `n == 0` and `lo` is the 1-based column/index
// formatted on decode (e.g. ragged DSV cells beyond the header).
SPELLING_PLACED :: u16(8)
// Set on `.String`/`.Plain` scalars known to be pure unescaped ASCII (< 0x80). Advisory: absence does not prove non-ASCII.
SPELLING_ASCII :: u16(16)
// Set on `.Number` nodes of `.Binary` formats (Parquet, Arrow) whose `src[lo:][:n]` holds exact ASCII decimal text
// rather than binary-encoded bytes (reuses bit 4, outside `NUMBER_KIND = 0x000F`).
BINARY_NUM_TEXT :: u16(1 << 4)
SPELLING_SHARED :: u16(0x001F) // bits 0..4 reserved across formats; bits 5..10 free reserve; bits 11..15 format-defined
#assert((SPELLING_DECODE | SPELLING_QUOTED | SPELLING_LAX | SPELLING_PLACED | SPELLING_ASCII) == SPELLING_SHARED)

// Set on a `.String` scalar whose text contains live template/interpolation syntax (`${...}` / `%{...}`), not the
// escaped literal spelling (`$${...}` / `%%{...}`). A document that reads it sets `.Templates` and exposes the fact as
// `@template_syntax`; a format that does not spell the bit may carry a `.Template_Syntax` fact instead.
SPELLING_TEMPLATE :: u16(1 << 6)
#assert(SPELLING_TEMPLATE & SPELLING_SHARED == 0)

// Synthetic member key for character data between child elements in markup formats (`#` cannot start a markup name).
TEXT_KEY :: "#text"

// Marks synthetic `#text` keys in markup documents (combined with `SPELLING_DECODE` on zero-byte walk tokens, or set
// alone on materialized `"#text"` spans). Bit 11 is format-defined and shared with `TEXT_STYLE` in `.Styles` documents.
SPELLING_TEXT_KEY :: u16(1 << 11)
#assert(SPELLING_TEXT_KEY & SPELLING_SHARED == 0)

// Reports whether `t` is a synthetic markup `#text` key. Format-agnostic callers over arbitrary documents must use
// `is_doc_text_key` because `.Styles` documents (YAML/TOML) share bit 11 with `TEXT_STYLE`.
@(require_results)
is_text_key :: #force_inline proc "contextless" (t: Token) -> bool {
	return t.kind == .String && t.role == .Key && t.spelling & SPELLING_TEXT_KEY != 0
}

// Reports whether `t` in `doc` is a synthetic markup `#text` key (false for `.Styles` documents and non-markup formats
// that repurpose bit 11 of `Token.spelling`).
@(require_results)
is_doc_text_key :: #force_inline proc "contextless" (doc: ^Document, t: Token) -> bool {
	return doc != nil && .Styles not_in doc.flags && (doc.format == nil || .Attribute in doc.format.facts) && is_text_key(t)
}

// Reports whether scalar `t` must be decoded via `Format.decode` / `Format.same_text` rather than read as raw bytes.
// Numbers reuse bit 0 for `NUMBER_KIND`, so number values read as raw bytes here (always false for `.Binary` `.Number`
// values too — callers reading binary numbers must use `needs_decode` or `node_text`), while number keys always go through the format.
@(require_results)
text_decodes :: #force_inline proc "contextless" (t: Token) -> bool {
	return t.spelling & SPELLING_DECODE != 0 if t.kind != .Number else t.role == .Key
}

// Grammar relaxations a read may allow, each with one deterministic meaning across formats.
Tolerance :: enum u8 {
	// Replace each maximal ill-formed UTF-8 subpart in strings and keys with U+FFFD.
	Invalid_Utf8,
	// Accept `NaN`, `Infinity`, and signed variants as IEEE floats in formats that normally forbid them.
	Non_Finite,
	// Replace unpaired `\u` UTF-16 surrogate escapes with U+FFFD.
	Lone_Surrogate,
	// Allow DSV rows with more or fewer cells than the header (extra cells get 1-based column keys; missing cells are absent).
	Ragged,
	// Treat unescaped quotes inside unquoted DSV cells as literal bytes.
	Bare_Quote,
	// Keep unread XML external or undeclared entity references verbatim as `&name;`.
	Unread_Entity,
}

Tolerances :: bit_set[Tolerance; u16]

NUMBER_KIND :: u16(0xF) // format-specific number kind (0 = plain decimal)
NUMBER_FRAC :: u16(31 << 9) // saturated fraction digit count mask (bits 9..13)
NUMBER_EXP :: u16(1 << 14) // number contains an exponent
NUMBER_POINT :: u16(1 << 15) // trailing decimal point with no fraction digits (e.g. `5.`), marking it as a float
#assert((NUMBER_KIND | (31 << 4) | NUMBER_FRAC | NUMBER_EXP | NUMBER_POINT) == max(u16))
#assert(NUMBER_KIND & (31 << 4) == 0 && (31 << 4) & NUMBER_FRAC == 0 && NUMBER_FRAC & (NUMBER_EXP | NUMBER_POINT) == 0 && NUMBER_EXP & NUMBER_POINT == 0)

// Packs a number's format kind (bits 0..3) and integer/fraction digit counts (bits 4..8 and 9..13, saturated at 31).
@(require_results)
number_spelling :: #force_inline proc "contextless" (kind: u16, int_digits, frac_digits: u64) -> u16 {
	return (kind & NUMBER_KIND) | u16(min(int_digits, 31)) << 4 | u16(min(frac_digits, 31)) << 9
}

// Unpacks the integer and fraction digit counts (each saturated at 31) from a number token's spelling.
@(require_results)
number_digits :: #force_inline proc "contextless" (spelling: u16) -> (int_digits, frac_digits: int) {
	return int(spelling >> 4 & 31), int(spelling >> 9 & 31)
}

// Scans an RFC 8259 number starting at `p` (`p < end`). Returns the first byte past the number, its spelling
// (0 unless `SPELLED`), and any fault. With `HEX_REFUSED`, rejects `0x`/`0X` so callers can hand hex numbers to a
// dedicated parser. `spelling` is `u64` (not `u16`) so the 3-value return exceeds 16 bytes and avoids word-packing
// `(spelling, kind)` on arm64/amd64 hot paths.
@(require_results)
number_scan :: #force_inline proc "contextless" (p, end: [^]u8, $SPELLED, $HEX_REFUSED: bool) -> (q: [^]u8, spelling: u64, kind: Fault_Kind) #no_bounds_check {
	q = p
	if q[0] == '-' {
		q = q[1:]
		if q >= end {
			return end, 0, .Truncated
		}
	}
	int_at := q
	if q[0] == '0' {
		q = q[1:]
		if q < end {
			bad := q[0] - '0' < 10
			when HEX_REFUSED {
				bad = bad || q[0] | 0x20 == 'x'
			}
			if bad {
				return q, 0, .Bad_Number
			}
		}
	} else {
		r := spell.digit_end(q, end)
		if r == q {
			return q, 0, .Bad_Number
		}
		q = r
	}
	int_digits := u64(intrinsics.ptr_sub(q, int_at))
	if q >= end {
		return q, u64(digit_spelling(int_digits, 0, SPELLED)), .None
	}
	frac_digits: u64
	c := q[0]
	if c == '.' {
		r := spell.digit_end(q[1:], end)
		if r == q[1:] {
			q, kind = number_fault(r, end)
			return q, 0, kind
		}
		frac_digits = u64(intrinsics.ptr_sub(r, q[1:]))
		q = r
		if q >= end {
			return q, u64(digit_spelling(int_digits, frac_digits, SPELLED)), .None
		}
		c = q[0]
	}
	if c | 0x20 == 'e' {
		q = q[1:]
		if q < end && (q[0] == '+' || q[0] == '-') {
			q = q[1:]
		}
		r := spell.digit_end(q, end)
		if r == q {
			q, kind = number_fault(r, end)
			return q, 0, kind
		}
		return r, u64(digit_spelling(int_digits, frac_digits, SPELLED) | (NUMBER_EXP when SPELLED else 0)), .None
	}
	return q, u64(digit_spelling(int_digits, frac_digits, SPELLED)), .None
}

// Out-of-line number scan for `infer_token(..., INLINE_NUM = false)` so callers avoid duplicating `number_scan`.
@(require_results)
infer_number_out :: #force_no_inline proc "contextless" (base: [^]u8, lo: u64, n: u32) -> Token #no_bounds_check {
	end := base[lo + u64(n):]
	if q, spelling, kind := number_scan(base[lo:], end, true, false); kind == .None && q == end {
		return {lo, n, .Number, .Value, u16(spelling)}
	}
	return {lo, n, .String, .Value, 0}
}

// Infers a scalar token kind for an unescaped text span (`base[lo:][:n]`, `n > 0`): `true`/`false` become booleans,
// strict RFC 8259 numbers become `.Number` with digit spellings, and everything else stays `.String`.
@(require_results)
infer_token :: #force_inline proc "contextless" (base: [^]u8, lo: u64, n: u32) -> Token #no_bounds_check {
	return infer_token_in(true, base, lo, n)
}

// Like `infer_token`, keeping RFC 8259 number scanning out of line (`infer_number_out`).
@(require_results)
infer_token_out :: #force_inline proc "contextless" (base: [^]u8, lo: u64, n: u32) -> Token #no_bounds_check {
	return infer_token_in(false, base, lo, n)
}

@(private = "file", require_results)
infer_token_in :: #force_inline proc "contextless" ($INLINE_NUM: bool, base: [^]u8, lo: u64, n: u32) -> Token #no_bounds_check {
	c := base[lo]
	if c - '0' <= 9 || c == '-' {
		when INLINE_NUM {
			end := base[lo + u64(n):]
			if q, spelling, kind := number_scan(base[lo:], end, true, false); kind == .None && q == end {
				return {lo, n, .Number, .Value, u16(spelling)}
			}
			return {lo, n, .String, .Value, 0}
		} else {
			return infer_number_out(base, lo, n)
		}
	}
	if c == 't' && n == 4 && intrinsics.unaligned_load((^u32le)(base[lo:])) == 0x65757274 {
		return {lo, 4, .True, .Value, 0}
	}
	if c == 'f' && n == 5 && intrinsics.unaligned_load((^u32le)(base[lo:])) == 0x736c6166 && base[lo + 4] == 'e' {
		return {lo, 5, .False, .Value, 0}
	}
	return {lo, n, .String, .Value, 0}
}

// Classifies a missing digit after `.` or `e` as `.Truncated` at `end` or `.Bad_Number` at `q`.
@(require_results)
number_fault :: #force_inline proc "contextless" (q, end: [^]u8) -> ([^]u8, Fault_Kind) {
	if q >= end {
		return end, .Truncated
	}
	return q, .Bad_Number
}

// Packs a plain decimal spelling when `SPELLED` is true, or 0 otherwise.
@(private = "file")
digit_spelling :: #force_inline proc "contextless" (int_digits, frac_digits: u64, $SPELLED: bool) -> u16 {
	when SPELLED {
		return number_spelling(0, int_digits, frac_digits)
	} else {
		return 0
	}
}

// Streaming writer token kinds used by callers and typed marshalers to emit values incrementally.
Token_Kind :: enum u8 {
	Object, // opens an object
	Array,  // opens an array
	Key,    // object key; the next token is its value
	String, // UTF-8 string payload
	Number, // decimal number text
	True,
	False,
	Null,
	Close,  // closes the innermost container
}

// Scans `b` as one RFC 8259 number, and gives its packed `Node.spelling` when `SPELLED`.
@(require_results)
scan_json_number :: #force_inline proc "contextless" (b: []u8, $SPELLED: bool) -> (u16, bool) #no_bounds_check {
	if len(b) == 0 || (b[0] != '-' && b[0] - '0' >= 10) {
		return 0, false
	}
	p, end := raw_data(b), intrinsics.ptr_offset(raw_data(b), len(b))
	q, sp, kind := number_scan(p, end, SPELLED, false)
	return u16(sp), kind == .None && q == end
}

// Whether `b` is one exact RFC 8259 number.
@(require_results)
is_json_number :: #force_inline proc "contextless" (b: []u8) -> bool #no_bounds_check {
	_, ok := scan_json_number(b, false)
	return ok
}
