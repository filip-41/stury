package sheet

import "base:intrinsics"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Freestanding Excel (`.xlsx`) and OpenDocument Spreadsheet (`.ods`) format descriptors,
// fault rules, and zero-copy numeric/text readers.

Spec :: enum u8 {
	Xlsx, // Office Open XML Workbook (`.xlsx`)
	Ods,  // OpenDocument Spreadsheet (`.ods`)
}

Options :: tape.Options
Sheet_Options :: tape.Sheet_Options

// Binary numeric kinds packed into `tape.Node.spelling & tape.NUMBER_KIND` (4 bits).
@(private) NUM_I64 :: u16(0)
@(private) NUM_F64 :: u16(1)

// Hard structural caps protecting against pathological spreadsheet expansion attacks.
@(private) MAX_SHEET_COLS      :: 16_384
@(private) MAX_SHEET_ROWS      :: 1_048_576
@(private) DEFAULT_MAX_INFLATE :: u64(256 << 20)
@(private) DEFAULT_MAX_CELLS   :: u64(8_000_000)

@(private)
Detail :: enum u8 {
	None               = 0,
	Bad_Zip            = 1,
	Bad_Crc            = 2,
	Unsupported_Method = 3,
	Truncated          = 4,
	Bad_Xml            = 5,
	Invalid_Utf8       = 6,
	Bad_Workbook       = 7,
	Bad_Mimetype       = 8,
	Sheet_Not_Found    = 9,
	Bad_Shared_String  = 10,
	Bad_Cell           = 11,
	Bad_Attribute      = 12,
	Duplicate_Key      = 13,
	Not_Addressable    = 14,
}

@(private, rodata)
RULES := tape.Rules{"sheet", {
	{},
	{"bad_zip", "Invalid or malformed ZIP archive structure"},
	{"bad_crc", "ZIP entry CRC32 checksum mismatch"},
	{"unsupported_method", "Unsupported ZIP compression method (only STORE and DEFLATE are supported)"},
	{"truncated", "Truncated ZIP archive or compressed stream"},
	{"bad_xml", "Malformed XML in spreadsheet entry"},
	{"invalid_utf8", "Invalid UTF-8 in spreadsheet XML"},
	{"bad_workbook", "Missing or malformed workbook metadata or worksheet structure"},
	{"bad_mimetype", "Invalid OpenDocument Spreadsheet mimetype"},
	{"sheet_not_found", "Requested worksheet name or index not found"},
	{"bad_shared_string", "Invalid or out-of-range shared string index"},
	{"bad_cell", "Malformed spreadsheet cell reference, type, or value"},
	{"bad_attribute", "Malformed spreadsheet XML attribute value"},
	{"duplicate_key", "Duplicate column header or sheet name"},
	{"not_addressable", "Compressed spreadsheet entry cannot return a zero-copy source span"},
}}

@(private)
fault_at :: #force_inline proc "contextless" (at: u64, d: Detail) -> tape.Fault {
	kind := tape.Fault_Kind.Truncated if d == .Truncated else .Duplicate_Key if d == .Duplicate_Key else .Bad_Char
	return {at = at, rules = &RULES, kind = kind, detail = u8(d)}
}

CAPS :: tape.Caps{.Names_Ahead, .Binary}

@(private = "file")
ID :: tape.FORMAT_ID_SHEET

@(private, rodata)
FORMATS := [Spec]tape.Format{
	.Xlsx = {
		name      = "xlsx",
		id        = tape.FORMAT_ID_XLSX,
		caps      = CAPS,
		options   = .Sheet,
		dups      = .Last,
		bounds    = bounds,
		decode    = text_decoded,
		room      = decode_room,
		number    = number_value,
		same_text = same_text,
		key_hash  = key_hash,
		close_end = close_end,
	},
	.Ods = {
		name      = "ods",
		id        = tape.FORMAT_ID_ODS,
		caps      = CAPS,
		options   = .Sheet,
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
as :: proc "contextless" (spec := Spec.Xlsx) -> ^tape.Format {
	return &FORMATS[spec] if spec <= max(Spec) else nil
}

// Returns the runtime `^tape.Reads` dispatch table for `spec`.
reads :: proc "contextless" (spec := Spec.Xlsx) -> ^tape.Reads {
	return tape.format_reads(
		Spec, ID,
		validate, build, find, scan,
		Records, records_open, records_validate, records_find, records_scan,
	) if spec <= max(Spec) else nil
}

@(private)
sheet_opts_of :: #force_inline proc "contextless" (opts: Options) -> Sheet_Options {
	if so, ok := opts.format.(Sheet_Options); ok {
		return so
	}
	return {}
}

@(private = "file")
bounds :: proc "contextless" (src: []u8, t: tape.Token) -> (head, tail: u8) {
	_, _ = src, t
	return 0, 0
}

@(private)
number_value :: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number #no_bounds_check {
	if t.lo > u64(len(src)) || u64(t.n) > u64(len(src)) - t.lo {
		return {}
	}
	p := raw_data(src)[t.lo:]
	switch t.spelling & tape.NUMBER_KIND {
	case NUM_I64:
		if t.n < 8 { return {} }
		return {u64(i64(intrinsics.unaligned_load((^i64le)(p)))), .Int}
	case NUM_F64:
		if t.n < 8 { return {} }
		return {u64(intrinsics.unaligned_load((^u64le)(p))), .Float}
	}
	return {}
}

@(private = "file")
text_decoded :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8, _: ^tape.Format_Ext) -> (s: string, ok: bool) #no_bounds_check {
	if t.kind == .Number {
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

@(private = "file")
decode_room :: proc "contextless" (src: []u8, t: tape.Node, _: ^tape.Format_Ext) -> int {
	_ = src
	if t.kind == .Number {
		return 40 if (t.spelling & tape.NUMBER_KIND) == NUM_F64 else 24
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

@(private = "file")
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

@(private = "file")
key_hash :: proc "contextless" (src: []u8, t: tape.Token) -> u32 {
	if t.lo > u64(len(src)) || u64(t.n) > u64(len(src)) - t.lo {
		return tape.text_hash(nil)
	}
	if t.spelling & tape.SPELLING_LAX == 0 {
		return tape.text_hash(src[t.lo:][:t.n])
	}
	return tape.stream_key_hash(src, t, text_run, text_next)
}

@(private = "file")
close_end :: proc "contextless" (doc: ^tape.Document, at: tape.Node_Index) -> (u64, bool) {
	if at == tape.ROOT {
		return doc.root_close, true
	}
	return 0, false
}
