package rules_test

import "stury:lib/base/spell"
import "stury:lib/core/tape"
import mt "stury:testkit/mock_tape"

// Format-free mock formats, lightweight JSON-like parser, and synthetic document builders
// for `lib/schema/rules` root unit tests (zero format-package imports).

// Custom `tape.NUMBER_KIND` values for synthetic numeric nodes.
MOCK_NUM_DECODED   :: u16(1) // decoded text via `mock_decode` (e.g. quoted `"1.5"` or underscored `"1_000.25"`)
MOCK_NUM_INT       :: u16(2) // binary-like signed integer (`spell.Number{kind = .Int}`)
MOCK_NUM_UINT      :: u16(3) // binary-like unsigned integer (`spell.Number{kind = .Uint}`)
MOCK_NUM_FLOAT_BIN :: u16(4) // binary-like float whose `mock_decode` fails, exercising `format_f64_num` fallback
MOCK_NUM_WIDE      :: u16(5) // wide number returning `.Wide` from `number`, decoded via `mock_decode`
MOCK_NUM_FAIL      :: u16(6) // undecodable number (both `number` -> `.Wide` and `decode` -> false)

// High format-defined spelling bit: key/string is formatted right-aligned into `buf[at:]`
// (simulating MsgPack/CBOR integer map keys that return an interior subslice of `buf`).
MOCK_INTERIOR_KEY :: u16(1 << 12)

@(rodata)
MOCK_FMT := tape.Format {
	name      = "mock",
	caps      = {.Json_Numbers},
	dups      = .Last,
	bounds    = mock_bounds,
	decode    = mock_decode,
	room      = mock_room,
	number    = mock_number,
	same_text = mock_same,
	key_hash  = mock_hash,
}

@(rodata)
MOCK_GROUP_FMT := tape.Format {
	name      = "mock-group",
	caps      = {.Json_Numbers},
	dups      = .Group,
	bounds    = mock_bounds,
	decode    = mock_decode,
	room      = mock_room,
	number    = mock_number,
	same_text = mock_same,
	key_hash  = mock_hash,
}

@(rodata)
MOCK_FIRST_FMT := tape.Format {
	name      = "mock-first",
	caps      = {.Json_Numbers},
	dups      = .First,
	bounds    = mock_bounds,
	decode    = mock_decode,
	room      = mock_room,
	number    = mock_number,
	same_text = mock_same,
	key_hash  = mock_hash,
}

mock_bounds :: mt.bounds_quoted

mock_room :: proc "contextless" (_: []u8, t: tape.Node, _: ^tape.Format_Ext) -> int {
	if t.kind == .Number {
		switch t.spelling & tape.NUMBER_KIND {
		case MOCK_NUM_FAIL, MOCK_NUM_FLOAT_BIN:
			return 0
		}
		return int(t.n) + 2
	}
	if t.spelling & MOCK_INTERIOR_KEY != 0 {
		// Deliberately over-report room so `own_decoded_bytes` exercises shrinking when heap-allocated.
		return int(t.n) + 16
	}
	if t.spelling & tape.SPELLING_PLACED != 0 {
		return 24
	}
	return int(t.n)
}

mock_decode :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8, _: ^tape.Format_Ext) -> (string, bool) {
	if t.kind == .Number {
		switch t.spelling & tape.NUMBER_KIND {
		case MOCK_NUM_FAIL, MOCK_NUM_FLOAT_BIN:
			return "", false
		}
		raw := src[t.lo:][:t.n]
		// Strip optional surrounding quotes (simulating YAML `!!float "1.5"`).
		if len(raw) >= 2 && raw[0] == '"' && raw[len(raw) - 1] == '"' {
			raw = raw[1:len(raw) - 1]
		}
		if len(buf) < len(raw) {
			return "", false
		}
		return string(buf[:copy(buf, raw)]), true
	}
	if t.spelling & MOCK_INTERIOR_KEY != 0 {
		raw := src[t.lo:][:t.n]
		// Write right-aligned inside `buf` so `raw_data(decoded) != raw_data(buf)`.
		if len(buf) < len(raw) + 4 {
			return "", false
		}
		at := len(buf) - len(raw)
		copy(buf[at:], raw)
		return string(buf[at:]), true
	}
	if t.spelling & tape.SPELLING_PLACED != 0 {
		return mt.decode_placed_decimal(t.lo, buf)
	}
	raw := src[t.lo:][:t.n]
	if t.spelling & tape.SPELLING_DECODE == 0 {
		return string(raw), true
	}
	if len(buf) < len(raw) {
		return "", false
	}
	return mt.unescape_json(raw, buf)
}

mock_number :: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number {
	raw := src[t.lo:][:t.n]
	switch t.spelling & tape.NUMBER_KIND {
	case MOCK_NUM_FAIL, MOCK_NUM_WIDE:
		return {kind = .Wide}
	case MOCK_NUM_INT, MOCK_NUM_UINT:
		return mt.number_strict(src, t)
	case MOCK_NUM_FLOAT_BIN:
		if num, ok := mt.parse_special_float(string(raw)); ok {
			return num
		}
		return mt.number_strict(src, t)
	}
	lo, hi := t.lo, t.lo + u64(t.n)
	s := string(raw)
	if len(s) >= 2 && s[0] == '"' && s[len(s) - 1] == '"' {
		s = s[1:len(s) - 1]
		lo += 1
		hi -= 1
	}
	if num, ok := mt.parse_special_float(s); ok {
		return num
	}
	if hi > lo && src[lo] == '+' {
		lo += 1
	}
	if n, ok := spell.number_strict(src, lo, hi); ok {
		return n
	}
	return {kind = .Wide}
}

mock_same :: proc "contextless" (src: []u8, t: tape.Token, other: []u8, o: tape.Token) -> bool {
	return mt.same_text_with(src, t, other, o, mock_decode)
}

mock_hash :: proc "contextless" (src: []u8, t: tape.Token, seed: u64 = 0) -> u32 {
	return mt.key_hash_with(src, t, mock_decode, seed = seed)
}

// ---------------------------------------------------------------------------
// Synthetic document builder & parser (thin wrappers over `testkit/mock_tape`)
// ---------------------------------------------------------------------------

Doc_Store         :: mt.Doc_Builder
doc_store_destroy :: mt.destroy
doc_str           :: mt.str
doc_plain         :: mt.plain
doc_bytes         :: mt.bytes
doc_num           :: mt.num
doc_bool          :: mt.bool_val
doc_null          :: mt.null_val

doc_open :: proc(ds: ^Doc_Store, kind: tape.Kind) -> tape.Node_Index {
	return mt.open(ds, kind, write_delim = true)
}

doc_close :: proc(ds: ^Doc_Store, open_idx: tape.Node_Index, children: int, _: tape.Kind) {
	mt.close(ds, open_idx, children, write_delim = true)
}

doc_finalize :: proc(ds: ^Doc_Store, format: ^tape.Format = nil) {
	mt.finalize(ds, format if format != nil else &MOCK_FMT)
}

parse_mock_json :: proc(text: string, format: ^tape.Format = nil) -> (Doc_Store, bool) {
	return mt.parse_json(text, format if format != nil else &MOCK_FMT)
}

build_tabular_doc :: proc(headers: []string, rows: [][]string) -> (ds: Doc_Store) {
	mt.build_table(&ds, headers, rows, {
		unique_keys   = true,
		key_kind      = .String,
		cell_kind     = .String,
		placed_ragged = true,
	})
	doc_finalize(&ds)
	return ds
}
