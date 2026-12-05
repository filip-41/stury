package parquet

import "base:intrinsics"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Apache Parquet format descriptor (`Spec.Parquet`), capability metadata, fault rules,
// and zero-copy decoded-slab numeric/text readers.

Spec :: enum u8 {
	Parquet,
}

Options :: tape.Options

// Decoded scalar numeric kinds packed into `tape.Node.spelling & tape.NUMBER_KIND` (4 bits).
@(private) NUM_I32  :: u16(0)
@(private) NUM_I64  :: u16(1)
@(private) NUM_U32  :: u16(2)
@(private) NUM_U64  :: u16(3)
@(private) NUM_F32  :: u16(4)
@(private) NUM_F64  :: u16(5)
@(private) NUM_TEXT :: u16(6) // ASCII decimal number stored in decoded slab (used for Decimal logical types)

@(private)
Detail :: enum u8 {
	None                    = 0,
	Bad_Magic               = 1,
	Bad_Footer              = 2,
	Bad_Thrift              = 3,
	Bad_Schema              = 4,
	Bad_Page                = 5,
	Bad_Compression         = 6,
	Unsupported_Compression = 7,
	Unsupported_Encoding    = 8,
	Unsupported_Type        = 9,
	Bad_Rle                 = 10,
	Bad_Data                = 11,
	Invalid_Utf8            = 12,
	Duplicate_Column        = 13,
	Not_Addressable         = 14,
	Truncated               = 15,
}

@(rodata)
RULES := tape.Rules{"parquet", {
	{},
	{"bad_magic", "Invalid Parquet PAR1 magic header or trailer"},
	{"bad_footer", "Invalid Parquet footer length or bounds"},
	{"bad_thrift", "Malformed Thrift Compact Protocol structure"},
	{"bad_schema", "Invalid or malformed Parquet schema"},
	{"bad_page", "Malformed Parquet page header or page bounds"},
	{"bad_compression", "Failed to decompress Parquet page payload"},
	{"unsupported_compression", "Unsupported Parquet compression codec"},
	{"unsupported_encoding", "Unsupported Parquet page encoding"},
	{"unsupported_type", "Unsupported Parquet physical or logical type"},
	{"bad_rle", "Malformed Parquet RLE/Bit-Packed level or index stream"},
	{"bad_data", "Truncated or malformed Parquet column values"},
	{"invalid_utf8", "Invalid UTF-8 in Parquet UTF8 column"},
	{"duplicate_column", "Duplicate column name in Parquet schema"},
	{"not_addressable", "Compressed or encoded Parquet page cannot return a zero-copy source span"},
	{"truncated", "Truncated Parquet input"},
}}

@(private)
fault_at :: #force_inline proc "contextless" (at: u64, d: Detail) -> tape.Fault {
	kind := tape.Fault_Kind.Truncated if d == .Truncated else .Duplicate_Key if d == .Duplicate_Column else .Bad_Char
	return {at = at, rules = &RULES, kind = kind, detail = u8(d)}
}

CAPS :: tape.Caps{.Names_Ahead, .Binary}

@(private)
ID :: tape.FORMAT_ID_PARQUET

@(private, rodata)
FORMATS := [Spec]tape.Format{
	.Parquet = {
		name      = "parquet",
		id        = ID,
		caps      = CAPS,
		dups      = .Last,
		bounds    = bounds,
		decode    = text_decoded,
		room      = decode_room,
		number    = number_value,
		same_text = same_text,
		key_hash  = key_hash,
		close_end = close_end,
	},
}

// Returns the static `^tape.Format` handle for `spec`.
as :: proc "contextless" (spec := Spec.Parquet) -> ^tape.Format {
	return &FORMATS[spec] if spec <= max(Spec) else nil
}

// Returns the runtime `^tape.Reads` dispatch table for `spec`.
reads :: proc "contextless" (spec := Spec.Parquet) -> ^tape.Reads {
	return tape.format_reads(
		Spec, ID,
		validate, build, find, scan,
		Records, records_open, records_validate, records_find, records_scan,
	) if spec <= max(Spec) else nil
}

@(private)
bounds :: proc "contextless" (src: []u8, t: tape.Token) -> (head, tail: u8) {
	_, _ = src, t
	return 0, 0
}

// Zero-copy little-endian decode of a Parquet numeric node directly from `doc.src`.
@(private)
number_value :: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number #no_bounds_check {
	if t.lo > u64(len(src)) || u64(t.n) > u64(len(src)) - t.lo {
		return {}
	}
	p := raw_data(src)[t.lo:]
	switch t.spelling & tape.NUMBER_KIND {
	case NUM_I32:
		if t.n < 4 { return {} }
		return {u64(i64(intrinsics.unaligned_load((^i32le)(p)))), .Int}
	case NUM_I64:
		if t.n < 8 { return {} }
		return {u64(i64(intrinsics.unaligned_load((^i64le)(p)))), .Int}
	case NUM_U32:
		if t.n < 4 { return {} }
		return {u64(u32(intrinsics.unaligned_load((^u32le)(p)))), .Int}
	case NUM_U64:
		if t.n < 8 { return {} }
		u := u64(intrinsics.unaligned_load((^u64le)(p)))
		return {u, .Int if u <= u64(max(i64)) else .Uint}
	case NUM_F32:
		if t.n < 4 { return {} }
		bits := u32(intrinsics.unaligned_load((^u32le)(p)))
		return {transmute(u64)f64(transmute(f32)bits), .Float}
	case NUM_F64:
		if t.n < 8 { return {} }
		bits := u64(intrinsics.unaligned_load((^u64le)(p)))
		return {bits, .Float}
	case NUM_TEXT:
		num, _ := spell.number_strict(src, t.lo, t.lo + u64(t.n))
		return num
	}
	return {}
}

@(private)
text_decoded :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8, _: ^tape.Format_Ext) -> (s: string, ok: bool) #no_bounds_check {
	if t.kind == .Number {
		if (t.spelling & tape.NUMBER_KIND) == NUM_TEXT {
			if t.lo > u64(len(src)) || u64(t.n) > u64(len(src)) - t.lo {
				return "", false
			}
			return string(src[t.lo:][:t.n]), true
		}
		n := number_value(src, t)
		switch n.kind {
		case .Int:
			if len(buf) < 24 { return "", false }
			k := spell.put_i64(raw_data(buf), i64(n.bits))
			return string(buf[:k]), true
		case .Uint:
			if len(buf) < 24 { return "", false }
			k := spell.put_u64(raw_data(buf), n.bits)
			return string(buf[:k]), true
		case .Float:
			if len(buf) < 40 { return "", false }
			return spell.float64_text(transmute(f64)n.bits, buf)
		case .Wide:
			return "", false
		}
	}
	if t.lo > u64(len(src)) || u64(t.n) > u64(len(src)) - t.lo {
		return "", false
	}
	if t.spelling & tape.SPELLING_LAX != 0 {
		pos := t.lo
		end := t.lo + u64(t.n)
		w := 0
		scratch: [4]u8
		for pos < end {
			piece := tape.lax_utf8_piece(src, &pos, end, scratch[:])
			if w + len(piece) > len(buf) {
				return "", false
			}
			copy(buf[w:], piece)
			w += len(piece)
		}
		return string(buf[:w]), true
	}
	return string(src[t.lo:][:t.n]), true
}

@(private)
decode_room :: proc "contextless" (src: []u8, t: tape.Node, _: ^tape.Format_Ext) -> int {
	_ = src
	if t.kind == .Number {
		nk := t.spelling & tape.NUMBER_KIND
		if nk == NUM_TEXT {
			return int(t.n)
		}
		return 40 if nk >= NUM_F32 else 24
	}
	if t.spelling & tape.SPELLING_LAX != 0 {
		return max(int) if u64(t.n) > u64(max(int)) / 3 else 3 * int(t.n)
	}
	return int(t.n)
}

@(private = "file")
Text_Run :: struct {
	src:     []u8,
	pos:     u64,
	end:     u64,
	lax:     bool,
	scratch: [4]u8,
}

@(private = "file")
text_run :: proc "contextless" (src: []u8, t: tape.Token) -> Text_Run {
	if t.lo > u64(len(src)) || u64(t.n) > u64(len(src)) - t.lo {
		return {}
	}
	return Text_Run{
		src = src,
		pos = t.lo,
		end = t.lo + u64(t.n),
		lax = t.spelling & tape.SPELLING_LAX != 0,
	}
}

@(private = "file")
text_next :: proc "contextless" (r: ^Text_Run) -> ([]u8, bool) #no_bounds_check {
	if r.pos >= r.end {
		return nil, false
	}
	if r.lax {
		return tape.lax_utf8_piece(r.src, &r.pos, r.end, r.scratch[:]), true
	}
	piece := r.src[r.pos:r.end]
	r.pos = r.end
	return piece, true
}

@(private)
same_text :: proc "contextless" (src: []u8, t: tape.Token, other: []u8, o: tape.Token) -> bool {
	if t.lo > u64(len(src)) || u64(t.n) > u64(len(src)) - t.lo {
		return false
	}
	if o.lo > u64(len(other)) || u64(o.n) > u64(len(other)) - o.lo {
		return false
	}
	if (t.spelling | o.spelling) & tape.SPELLING_LAX == 0 {
		return string(src[t.lo:][:t.n]) == string(other[o.lo:][:o.n])
	}
	return tape.stream_same_text(src, t, other, o, text_run, text_next)
}

@(private)
key_hash :: proc "contextless" (src: []u8, t: tape.Token) -> u32 {
	if t.lo > u64(len(src)) || u64(t.n) > u64(len(src)) - t.lo {
		return tape.text_hash(nil)
	}
	if t.spelling & tape.SPELLING_LAX == 0 {
		return tape.text_hash(src[t.lo:][:t.n])
	}
	return tape.stream_key_hash(src, t, text_run, text_next)
}

@(private)
close_end :: proc "contextless" (doc: ^tape.Document, at: tape.Node_Index) -> (u64, bool) {
	if at == tape.ROOT {
		return doc.root_close, true
	}
	return 0, false
}
