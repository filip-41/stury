package diff_test

import "base:runtime"
import "core:strconv"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import mt "stury:testkit/mock_tape"

// Format-free mock formats, lightweight JSON-like parser, and synthetic document builders
// for `lib/ops/diff` root unit tests (zero format-package imports).

// A date the mock read spells, and the number kinds of synthetic number decoding.
MOCK_TAG_DATE    :: tape.STYLE_DATED | (u16(tape.Date_Kind.Local_Date) - 1) << tape.DATE_SHIFT
MOCK_NUM_DECODED :: u16(1) // non-zero `tape.NUMBER_KIND`: decoded via `mock_decode`
MOCK_NUM_FAIL    :: u16(2) // non-zero `tape.NUMBER_KIND`: `mock_decode` fails -> `.Raw_Bytes`

@(rodata)
MOCK_FMT := tape.Format {
	name      = "mock",
	facts     = {.Comment, .Comment_Inline, .Comment_Foot, .Tag, .Anchor, .Attribute},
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
MOCK_STRICT_FMT := tape.Format {
	name      = "mock-strict",
	facts     = {},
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
	facts     = {.Comment, .Tag, .Attribute},
	caps      = {.Json_Numbers},
	dups      = .Group,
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
		if t.spelling & tape.NUMBER_KIND == MOCK_NUM_FAIL {
			return 0
		}
		return int(t.n) + 2
	}
	if t.spelling & tape.SPELLING_PLACED != 0 {
		return 24
	}
	return int(t.n)
}

mock_decode :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8, _: ^tape.Format_Ext) -> (string, bool) {
	if t.kind == .Number {
		if t.spelling & tape.NUMBER_KIND == MOCK_NUM_FAIL {
			return "", false
		}
		raw := src[t.lo:][:t.n]
		if len(buf) < len(raw) {
			return "", false
		}
		// Strip optional `|` block prefix for synthetic tests.
		s := raw
		if len(s) >= 2 && s[0] == '|' && s[1] == '\n' {
			s = s[2:]
			for len(s) > 0 && s[0] == ' ' { s = s[1:] }
			for len(s) > 0 && s[len(s) - 1] == '\n' { s = s[:len(s) - 1] }
		}
		n := copy(buf, s)
		return string(buf[:n]), true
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
	if t.spelling & tape.NUMBER_KIND == MOCK_NUM_FAIL {
		return {kind = .Wide}
	}
	if len(raw) >= 2 && raw[0] == '|' && raw[1] == '\n' {
		return {kind = .Wide}
	}
	if num, ok := mt.parse_special_float(string(raw)); ok {
		return num
	}
	lo := t.lo + 1 if len(raw) > 0 && raw[0] == '+' else t.lo
	if n, ok := spell.number_strict(src, lo, t.lo + u64(t.n)); ok {
		return n
	}
	return {kind = .Wide}
}

mock_same :: proc "contextless" (src: []u8, t: tape.Token, other: []u8, o: tape.Token) -> bool {
	return mt.same_text_with(src, t, other, o, mock_decode)
}

mock_hash :: proc "contextless" (src: []u8, t: tape.Token) -> u32 {
	return mt.key_hash_with(src, t, mock_decode)
}

// ---------------------------------------------------------------------------
// Synthetic document builder & parser (thin wrappers over `test/mock_tape`)
// ---------------------------------------------------------------------------

Doc_Store         :: mt.Doc_Builder
doc_store_destroy :: mt.destroy
doc_str           :: mt.str
doc_bytes         :: mt.bytes
doc_num           :: mt.num
doc_bool          :: mt.bool_val
doc_null          :: mt.null_val
doc_fact          :: mt.fact_span

doc_open :: proc(ds: ^Doc_Store, kind: tape.Kind) -> tape.Node_Index {
	return mt.open(ds, kind, write_delim = true)
}

doc_close :: proc(ds: ^Doc_Store, open_idx: tape.Node_Index, children: int, _: tape.Kind) {
	mt.close(ds, open_idx, children, write_delim = true)
}

doc_finalize :: proc(ds: ^Doc_Store, format: ^tape.Format = nil) {
	ds.flags = {.Dates}
	mt.finalize(ds, format if format != nil else &MOCK_FMT)
}

parse_mock_json :: proc(text: string, format: ^tape.Format = nil) -> (Doc_Store, bool) {
	return mt.parse_json(
		text,
		format if format != nil else &MOCK_FMT,
		{lax_numbers = true, spell_numbers = true, plus_number_spelling = MOCK_NUM_DECODED},
		{.Dates},
	)
}

build_tabular_doc :: proc(headers: []string, rows: [][]string, unique_keys := true) -> (ds: Doc_Store) {
	mt.build_table(&ds, headers, rows, {
		unique_keys   = unique_keys,
		key_kind      = .String,
		cell_kind     = .String,
		placed_ragged = true,
	})
	doc_finalize(&ds)
	return ds
}

// Formats a single `Change` path as `.a.b[0]` for readable test assertions.
format_path :: proc(steps: []tape.Step, alloc := context.temp_allocator) -> string {
	b: [dynamic]u8
	b.allocator = alloc
	for s in steps {
		#partial switch step in s {
		case tape.Name:
			append(&b, '.')
			append(&b, string(step))
		case tape.Index:
			buf: [24]u8 = ---
			append(&b, '[')
			append(&b, strconv.write_int(buf[:], i64(step), 10))
			append(&b, ']')
		}
	}
	return string(b[:])
}

// Allocator that returns `(nil, nil)` on allocation `short_at` (testing `len(out) < count` short-return guards).
Short_Alloc :: struct {
	backing:  runtime.Allocator,
	count:    int,
	short_at: int,
}

short_allocator :: proc(s: ^Short_Alloc) -> runtime.Allocator {
	return {short_alloc_proc, s}
}

@(private = "file")
short_alloc_proc :: proc(
	data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> ([]byte, runtime.Allocator_Error) {
	s := (^Short_Alloc)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		if s.count == s.short_at {
			s.count += 1
			return nil, nil
		}
		s.count += 1
	}
	return s.backing.procedure(s.backing.data, mode, size, alignment, old_memory, old_size, loc)
}
