package sheet

import "base:intrinsics"
import "base:runtime"
import "core:math"
import "core:strconv"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Freestanding Excel (`.xlsx`) and OpenDocument Spreadsheet (`.ods`) format descriptors,
// fault rules, zero-copy numeric/text readers, and shared workbook data structures.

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
@(private) MAX_SHEET_COLS        :: 16_384
@(private) MAX_SHEET_ROWS        :: 1_048_576
@(private) DEFAULT_MAX_INFLATE   :: u64(256 << 20)
@(private) DEFAULT_MAX_CELLS     :: u64(8_000_000)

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

@(rodata)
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

@(private)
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

@(private)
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

@(private)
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

@(private)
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

// ============================================================================
// Shared Parsed Workbook Intermediate Representation
// ============================================================================

@(private)
Cell_Kind :: enum u8 {
	Empty,
	Bool,
	Int,
	Float,
	String,
}

@(private)
Cell :: struct {
	kind: Cell_Kind,
	b:    bool,
	i:    i64,
	f:    f64,
	lo:   u32,
	n:    u32,
}

@(private)
Parsed_Row :: struct {
	cell_lo: u32,
	cell_n:  u32,
}

@(private)
Parsed_Sheet :: struct {
	name_lo:  u32,
	name_n:   u32,
	rows:     [dynamic]Parsed_Row,
	cells:    [dynamic]Cell,
	max_cols: int,
}

@(private)
Parsed_Workbook :: struct {
	sheets:    [dynamic]Parsed_Sheet,
	strings:   [dynamic]u8,
	tolerated: bool,
	allocator: runtime.Allocator,
}

@(private)
workbook_init :: proc(wb: ^Parsed_Workbook, allocator: runtime.Allocator) {
	wb^ = {
		sheets    = make([dynamic]Parsed_Sheet, allocator),
		strings   = make([dynamic]u8, allocator),
		allocator = allocator,
	}
}

@(private)
workbook_destroy :: proc(wb: ^Parsed_Workbook) {
	if wb == nil {
		return
	}
	for &s in wb.sheets {
		delete(s.rows)
		delete(s.cells)
	}
	delete(wb.sheets)
	delete(wb.strings)
	wb^ = {}
}

@(private, require_results)
wb_intern :: proc(wb: ^Parsed_Workbook, text: string, budget: tape.Budget) -> (lo, n: u32, err: tape.Error) {
	limit := budget.memory if budget.memory > 0 else DEFAULT_MAX_INFLATE
	if u64(len(text)) > u64(max(u32)) || u64(len(wb.strings)) + u64(len(text)) > u64(max(u32)) {
		return 0, 0, tape.Exceeded{at = 0, kind = .Memory}
	}
	if u64(len(wb.strings)) + u64(len(text)) > limit {
		return 0, 0, tape.Exceeded{at = 0, kind = .Memory}
	}
	lo = u32(len(wb.strings))
	n = u32(len(text))
	if len(text) > 0 {
		if _, aerr := append(&wb.strings, ..transmute([]u8)text); aerr != nil {
			return 0, 0, aerr
		}
	}
	return lo, n, nil
}

@(private)
wb_str :: #force_inline proc "contextless" (wb: ^Parsed_Workbook, lo, n: u32) -> string #no_bounds_check {
	if n == 0 {
		return ""
	}
	return string(wb.strings[lo:][:n])
}

// Encodes 0-based column index to Excel column letters (0 -> "A", 25 -> "Z", 26 -> "AA").
@(private)
col_index_to_letters :: proc "contextless" (col: int, buf: []u8) -> string {
	tmp: [8]u8
	k := 0
	v := col + 1
	for v > 0 && k < len(tmp) {
		rem := (v - 1) % 26
		tmp[k] = u8('A' + rem)
		k += 1
		v = (v - 1) / 26
	}
	if k > len(buf) {
		return ""
	}
	for i in 0 ..< k {
		buf[i] = tmp[k - 1 - i]
	}
	return string(buf[:k])
}

// Decodes an Excel cell reference like "C2" or "AA15" into 0-based column index.
@(private)
parse_col_ref :: proc "contextless" (ref: string) -> (col: int, ok: bool) {
	if len(ref) < 2 {
		return 0, false
	}
	i := 0
	acc := 0
	for i < len(ref) {
		c := ref[i]
		if c >= 'a' && c <= 'z' {
			c -= 'a' - 'A'
		}
		if c < 'A' || c > 'Z' {
			break
		}
		if i >= 4 {
			return 0, false
		}
		acc = acc * 26 + int(c - 'A' + 1)
		i += 1
	}
	if i == 0 || i >= len(ref) {
		return 0, false
	}
	// Verify remaining bytes are a positive base-10 row number.
	row_nz := false
	for j in i ..< len(ref) {
		c := ref[j]
		if c < '0' || c > '9' {
			return 0, false
		}
		if c != '0' {
			row_nz = true
		}
	}
	if !row_nz {
		return 0, false
	}
	col = acc - 1
	if col < 0 || col >= MAX_SHEET_COLS {
		return 0, false
	}
	return col, true
}

// Parses a decimal string as exact `i64` (when integral) or finite `f64`.
@(private)
parse_sheet_number :: proc(raw: string) -> (cell: Cell, ok: bool) {
	// Trim optional ASCII whitespace around numeric text.
	lo := 0
	hi := len(raw)
	for lo < hi && (raw[lo] == ' ' || raw[lo] == '\t' || raw[lo] == '\r' || raw[lo] == '\n') {
		lo += 1
	}
	for hi > lo && (raw[hi - 1] == ' ' || raw[hi - 1] == '\t' || raw[hi - 1] == '\r' || raw[hi - 1] == '\n') {
		hi -= 1
	}
	s := raw[lo:hi]
	if len(s) == 0 {
		return {}, false
	}

	// Check if purely integral (optional leading +/- followed by digits).
	is_int := true
	idx := 0
	neg := false
	if s[0] == '-' {
		neg = true
		idx = 1
	} else if s[0] == '+' {
		idx = 1
	}
	if idx >= len(s) {
		return {}, false
	}
	for j in idx ..< len(s) {
		if s[j] < '0' || s[j] > '9' {
			is_int = false
			break
		}
	}
	if is_int {
		// Parse exact signed 64-bit integer; fall back to f64 if out of i64 range.
		limit := u64(1) << 63 if neg else u64(max(i64))
		acc := u64(0)
		overflow := false
		for j in idx ..< len(s) {
			d := u64(s[j] - '0')
			if acc > (limit - d) / 10 {
				overflow = true
				break
			}
			acc = acc * 10 + d
		}
		if !overflow {
			val: i64
			if neg {
				val = min(i64) if acc == (u64(1) << 63) else -i64(acc)
			} else {
				val = i64(acc)
			}
			return {kind = .Int, i = val}, true
		}
	}

	// Parse via `spell.number_strict` (normalizing optional leading '+').
	norm := s[1:] if s[0] == '+' else s
	if len(norm) == 0 {
		return {}, false
	}
	num, num_ok := parse_float_text(norm)
	if !num_ok {
		return {}, false
	}
	return {kind = .Float, f = num}, true
}

@(private)
parse_float_text :: proc(s: string) -> (val: f64, ok: bool) {
	b := transmute([]u8)s
	if num, valid := spell.number_strict(b, 0, u64(len(b))); valid {
		switch num.kind {
		case .Int:   return f64(i64(num.bits)), true
		case .Uint:  return f64(num.bits), true
		case .Float:
			fv := transmute(f64)num.bits
			if math.is_nan(fv) || math.is_inf(fv, 0) {
				return 0, false
			}
			return fv, true
		case .Wide:
			fv, fok := strconv.parse_f64(s)
			if !fok || math.is_nan(fv) || math.is_inf(fv, 0) {
				return 0, false
			}
			return fv, true
		}
	}
	// Handle spreadsheet forms like `.5`, `-.5`, `5.`, or `01.5`.
	// Reject strings with more than one decimal point and guard all writes into `buf`.
	buf: [128]u8
	if len(s) == 0 || len(s) > len(buf) - 4 {
		return 0, false
	}
	dots := 0
	for c in b {
		if c == '.' {
			dots += 1
			if dots > 1 {
				return 0, false
			}
		}
	}
	w := 0
	i := 0
	if i < len(s) && s[i] == '-' {
		if w + 2 > len(buf) { return 0, false }
		buf[w] = '-'
		w += 1
		i += 1
	}
	// Skip extra leading zeros before another digit.
	for i + 1 < len(s) && s[i] == '0' && s[i + 1] >= '0' && s[i + 1] <= '9' {
		i += 1
	}
	if i < len(s) && s[i] == '.' {
		if w + 2 > len(buf) { return 0, false }
		buf[w] = '0'
		w += 1
	}
	for i < len(s) {
		if w + 2 > len(buf) { return 0, false }
		c := s[i]
		buf[w] = c
		w += 1
		i += 1
		if c == '.' && (i >= len(s) || s[i] < '0' || s[i] > '9') {
			buf[w] = '0'
			w += 1
		}
	}
	if num, valid := spell.number_strict(buf[:w], 0, u64(w)); valid {
		switch num.kind {
		case .Int:   return f64(i64(num.bits)), true
		case .Uint:  return f64(num.bits), true
		case .Float:
			fv := transmute(f64)num.bits
			if math.is_nan(fv) || math.is_inf(fv, 0) {
				return 0, false
			}
			return fv, true
		case .Wide:
			fv, fok := strconv.parse_f64(string(buf[:w]))
			if !fok || math.is_nan(fv) || math.is_inf(fv, 0) {
				return 0, false
			}
			return fv, true
		}
	}
	return 0, false
}

// Step budget helper.
@(private, require_results)
bump_steps :: #force_inline proc "contextless" (steps: ^u64, limit: u64, delta: u64 = 1) -> tape.Error {
	if limit == 0 {
		return nil
	}
	if delta > limit || steps^ > limit - delta {
		return tape.Exceeded{at = 0, kind = .Steps}
	}
	steps^ += delta
	return nil
}

// Formats a cell value to a string (for header row cells that are numbers or booleans).
@(private)
cell_header_text :: proc "contextless" (wb: ^Parsed_Workbook, cell: Cell, col: int, scratch: []u8) -> string {
	switch cell.kind {
	case .String:
		return wb_str(wb, cell.lo, cell.n)
	case .Int:
		k := spell.put_i64(raw_data(scratch), cell.i)
		return string(scratch[:k])
	case .Float:
		s, ok := spell.float64_text(cell.f, scratch)
		return s if ok else col_index_to_letters(col, scratch)
	case .Bool:
		return "true" if cell.b else "false"
	case .Empty:
		return col_index_to_letters(col, scratch)
	}
	return col_index_to_letters(col, scratch)
}

// Selects a single sheet index by exact name first, then 0-based non-negative integer index.
@(private)
select_sheet_index :: proc "contextless" (names: []string, selector: string) -> (idx: int, ok: bool) {
	if len(names) == 0 {
		return -1, false
	}
	if selector == "" {
		return 0, true
	}
	for nm, i in names {
		if nm == selector {
			return i, true
		}
	}
	// Try 0-based integer index.
	acc := 0
	for c in transmute([]u8)selector {
		if c < '0' || c > '9' {
			return -1, false
		}
		if acc > (max(int) - int(c - '0')) / 10 {
			return -1, false
		}
		acc = acc * 10 + int(c - '0')
	}
	if acc >= 0 && acc < len(names) {
		return acc, true
	}
	return -1, false
}
