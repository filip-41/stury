package edit_test

import "base:runtime"
import "core:math"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import mt "stury:testkit/mock_tape"

// Format-free mock formats, lightweight parsers, composers, and synthetic document builders
// for `lib/ops/edit` root unit tests (zero format-package imports).

// The spellings of a single-quoted text in a document flagged `.Styles` and of a local date in one flagged `.Dates`.
MOCK_STYLE_SINGLE :: (u16(tape.Style.Single) - u16(tape.Style.Plain)) << tape.TEXT_STYLE_SHIFT
MOCK_TAG_DATE     :: tape.STYLE_DATED | (u16(tape.Date_Kind.Local_Date) - 1) << tape.DATE_SHIFT

docs_semantically_equal :: mt.docs_semantically_equal

// ---------------------------------------------------------------------------
// Mock JSON-like text format + lightweight parser (comments, escapes, close_end)
// ---------------------------------------------------------------------------

mj_bounds    :: mt.bounds_quoted
mj_room      :: mt.room_placed
mj_number    :: mt.number_strict
mj_close_end :: mt.close_end_json

mj_decode :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8, _: ^tape.Format_Ext) -> (string, bool) {
	if t.spelling & tape.SPELLING_PLACED != 0 {
		return mt.decode_placed_prefixed(t.lo, 'c', buf)
	}
	raw := src[t.lo:][:t.n]
	if len(buf) < len(raw) {
		return "", false
	}
	return mt.unescape_json(raw, buf, allow_bmp = false)
}

mj_same_text :: proc "contextless" (src: []u8, t: tape.Token, other: []u8, o: tape.Token) -> bool {
	return mt.same_text_with(src, t, other, o, mj_decode, raw_if_undecoded = true, fallback_raw = false)
}

mj_key_hash :: proc "contextless" (src: []u8, t: tape.Token, seed: u64 = 0) -> u32 {
	return mt.key_hash_with(src, t, mj_decode, raw_if_undecoded = true, seed = seed)
}

@(rodata)
MOCK_JSON_FMT := tape.Format {
	name      = "mock_json",
	id        = tape.Format_Id(160),
	facts     = tape.COMMENTS + {.Style, .Tag},
	caps      = {.Json_Numbers},
	dups      = .Last,
	bounds    = mj_bounds,
	decode    = mj_decode,
	room      = mj_room,
	number    = mj_number,
	same_text = mj_same_text,
	key_hash  = mj_key_hash,
	close_end = mj_close_end,
}

@(rodata)
MOCK_JSON_ALT_FMT := tape.Format {
	name      = "mock_json_alt",
	id        = tape.Format_Id(161),
	facts     = tape.COMMENTS + {.Style, .Tag},
	caps      = {.Json_Numbers},
	dups      = .Last,
	bounds    = mj_bounds,
	decode    = mj_decode,
	room      = mj_room,
	number    = mj_number,
	same_text = mj_same_text,
	key_hash  = mj_key_hash,
	close_end = mj_close_end,
}

mj_build :: proc(src: []u8, alloc: runtime.Allocator, fmt: ^tape.Format = nil) -> (tape.Document, tape.Error) {
	return mt.parse_json_doc(src, fmt if fmt != nil else &MOCK_JSON_FMT, alloc, {
		comments    = true,
		require_eof = true,
		rules       = &mt.RULES,
	})
}

mj_walk_fragment :: proc(_: rawptr, src: []u8, r: edit.Byte_Range, _: edit.Fragment_Context, alloc: runtime.Allocator) -> (ft: edit.Fragment_Tape, err: tape.Error) {
	sub := src[r.lo:r.hi]
	d := mj_build(sub, alloc) or_return
	ft = edit.shift_fragment_tape(&d, r.lo, 0, 0, alloc) or_return
	return ft, nil
}

mj_full_build :: proc(_: rawptr, src: []u8, alloc: runtime.Allocator) -> (tape.Document, tape.Error) {
	return mj_build(src, alloc)
}

// ---------------------------------------------------------------------------
// Synthetic Document builder (thin wrappers over `testkit/mock_tape`)
// ---------------------------------------------------------------------------

Doc_Builder :: mt.Doc_Builder
db_destroy  :: mt.destroy
db_doc      :: mt.doc
db_open     :: mt.open
db_close    :: mt.close
db_scalar   :: mt.scalar
db_fact     :: mt.fact

db_init :: proc(b: ^Doc_Builder, fmt: ^tape.Format = nil, alloc := context.allocator) {
	mt.init(b, fmt if fmt != nil else &MOCK_JSON_FMT, {}, alloc)
}

db_build_table :: proc(b: ^Doc_Builder, headers: []string, rows: [][]string) {
	mt.build_table(b, headers, rows, {
		dups           = .Last,
		unique_keys    = true,
		key_kind       = .Plain,
		cell_kind      = .Plain,
		csv_separators = true,
	})
}

// Keep `math` referenced cleanly for non-finite float helpers.
mock_nan :: proc "contextless" () -> f64 { return math.nan_f64() }
mock_inf :: proc "contextless" (sign: int) -> f64 { return math.inf_f64(sign) }
