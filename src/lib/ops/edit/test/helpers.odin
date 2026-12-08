package edit_test

import "base:runtime"
import "core:math"
import "core:testing"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import mt "stury:testkit/mock_tape"

// Format-free mock formats, lightweight parsers, composers, and synthetic document builders
// for `lib/ops/edit` root unit tests (zero format-package imports).

// The spellings of a single-quoted text in a document flagged `.Styles` and of a local date in one flagged `.Dates`.
MOCK_STYLE_SINGLE :: (u16(tape.Style.Single) - u16(tape.Style.Plain)) << tape.TEXT_STYLE_SHIFT
MOCK_TAG_DATE     :: tape.STYLE_DATED | (u16(tape.Date_Kind.Local_Date) - 1) << tape.DATE_SHIFT

@(rodata)
MOCK_RULES := tape.Rules {
	format = "mock",
	details = {
		{},
		{"bad_syntax", "Bad mock syntax"},
	},
}

docs_semantically_equal :: proc(t: ^testing.T, a, b: ^tape.Document, label: string) {
	testing.expectf(t, len(a.nodes) == len(b.nodes), "%s: node count mismatch: spliced=%d fresh=%d", label, len(a.nodes), len(b.nodes))
	if len(a.nodes) != len(b.nodes) {
		return
	}
	for i in 0 ..< len(a.nodes) {
		na, nb := a.nodes[i], b.nodes[i]
		testing.expectf(t, na.kind == nb.kind && na.role == nb.role && na.lo == nb.lo && na.n == nb.n && na.spelling == nb.spelling,
			"%s: node[%d] mismatch: spliced=%v fresh=%v", label, i, na, nb)
	}
	testing.expectf(t, len(a.facts) == len(b.facts), "%s: fact count mismatch: spliced=%d fresh=%d", label, len(a.facts), len(b.facts))
	for i in 0 ..< min(len(a.facts), len(b.facts)) {
		fa, fb := a.facts[i], b.facts[i]
		testing.expectf(t, fa == fb, "%s: fact[%d] mismatch: spliced=%v fresh=%v", label, i, fa, fb)
	}
	testing.expectf(t, len(a.counts) == len(b.counts), "%s: count len mismatch: spliced=%d fresh=%d", label, len(a.counts), len(b.counts))
	for i in 0 ..< min(len(a.counts), len(b.counts)) {
		testing.expectf(t, a.counts[i] == b.counts[i], "%s: count[%d] mismatch: spliced=%v fresh=%v", label, i, a.counts[i], b.counts[i])
	}
	testing.expectf(t, a.root_close == b.root_close, "%s: root_close mismatch: spliced=%d fresh=%d", label, a.root_close, b.root_close)
}

// ---------------------------------------------------------------------------
// Mock JSON-like text format + lightweight parser (comments, escapes, close_end)
// ---------------------------------------------------------------------------

mj_bounds    :: mt.bounds_quoted
mj_number    :: mt.number_strict
mj_close_end :: mt.close_end_json

mj_room :: proc "contextless" (_: []u8, t: tape.Node, _: ^tape.Format_Ext) -> int {
	if t.spelling & tape.SPELLING_PLACED != 0 {
		return 24
	}
	return int(t.n)
}

mj_decode :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8, _: ^tape.Format_Ext) -> (string, bool) {
	if t.spelling & tape.SPELLING_PLACED != 0 {
		if len(buf) < 24 {
			return "", false
		}
		buf[0] = 'c'
		n := spell.put_u64(&buf[1], t.lo)
		return string(buf[:1 + n]), true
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

mj_key_hash :: proc "contextless" (src: []u8, t: tape.Token) -> u32 {
	return mt.key_hash_with(src, t, mj_decode, raw_if_undecoded = true)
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
		rules       = &MOCK_RULES,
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
// Synthetic Document builder (thin wrappers over `test/mock_tape`)
// ---------------------------------------------------------------------------

Doc_Builder :: mt.Doc_Builder
db_destroy  :: mt.destroy
db_scalar   :: mt.scalar
db_fact     :: mt.fact

db_init :: proc(b: ^Doc_Builder, fmt: ^tape.Format = nil, alloc := context.allocator) {
	mt.init(b, fmt if fmt != nil else &MOCK_JSON_FMT, {}, alloc)
}

db_doc :: proc(b: ^Doc_Builder) -> tape.Document {
	return mt.doc(b)
}

db_open :: proc(b: ^Doc_Builder, kind: tape.Kind, role := tape.Role.Value) -> tape.Node_Index {
	return mt.open(b, kind, role)
}

db_close :: proc(b: ^Doc_Builder, open_at: tape.Node_Index, children: int) {
	mt.close(b, open_at, children)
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
