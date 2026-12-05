package render

import "base:runtime"
import "core:math"
import "core:unicode/utf8"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// Scalar/key/number cell formatting, iterative compact JSON for nested containers, cell escaping, and display width.

@(private = "file", rodata)
HEX_DIGITS := "0123456789abcdef"

@(private, require_results)
alloc_err :: #force_inline proc "contextless" (err: runtime.Allocator_Error) -> write.Error {
	return err if err != nil else nil
}

@(private, cold, require_results)
no_text_err :: #force_no_inline proc "contextless" (w: ^write.Tree, at: tape.Node_Index) -> write.Error {
	return w.err if w.err != nil else write.Refused{at, .No_Spelling}
}

@(private, require_results)
buf_put :: #force_inline proc(dst: ^[dynamic]u8, s: string) -> runtime.Allocator_Error {
	_, err := append(dst, s)
	return err
}

@(private = "file", require_results)
buf_byte :: #force_inline proc(dst: ^[dynamic]u8, c: u8) -> runtime.Allocator_Error {
	_, err := append(dst, c)
	return err
}

@(private, require_results)
buf_bytes :: #force_inline proc(dst: ^[dynamic]u8, b: []u8) -> runtime.Allocator_Error {
	_, err := append(dst, ..b)
	return err
}

@(private, require_results)
append_escaped_span :: proc(b: ^Grid_Builder, dst: ^[dynamic]Cell_Span, raw: string, kind: Cell_Kind = .Text) -> write.Error {
	lo := len(b.grid.text_buf)
	width := append_escaped(&b.grid.text_buf, transmute([]u8)raw, b.mode) or_return
	_, err := append(dst, Cell_Span{lo = lo, n = len(b.grid.text_buf) - lo, width = width, kind = kind})
	return alloc_err(err)
}

// Appends a known-clean printable ASCII string directly without escape scanning.
@(private, require_results)
append_raw_span :: proc(b: ^Grid_Builder, dst: ^[dynamic]Cell_Span, raw: string, kind: Cell_Kind = .Text) -> write.Error {
	lo := len(b.grid.text_buf)
	buf_put(&b.grid.text_buf, raw) or_return
	_, err := append(dst, Cell_Span{lo = lo, n = len(raw), width = len(raw), kind = kind})
	return alloc_err(err)
}

@(private, require_results)
append_absent_cell :: proc(b: ^Grid_Builder) -> write.Error {
	_, err := append(&b.grid.cells, Cell_Span{kind = .Empty})
	return alloc_err(err)
}

@(private, require_results)
append_value_cell :: proc(b: ^Grid_Builder, w: ^write.Tree, at: tape.Node_Index) -> write.Error {
	node := w.doc.nodes[at]
	switch node.kind {
	case .Null:
		return append_raw_span(b, &b.grid.cells, "null", .Empty)
	case .True:
		return append_raw_span(b, &b.grid.cells, "true")
	case .False:
		return append_raw_span(b, &b.grid.cells, "false")
	case .Number:
		buf: [write.NUMBER_ROOM]u8 = ---
		s, clean := number_spelling(w, at, &buf) or_return
		return append_raw_span(b, &b.grid.cells, s, .Numeric) if clean else append_escaped_span(b, &b.grid.cells, s, .Numeric)
	case .String, .Plain:
		s, ok := write.text_of(w, at)
		if !ok {
			return no_text_err(w, at)
		}
		return append_escaped_span(b, &b.grid.cells, s)
	case .Bytes:
		encoded, ok := write.bytes_base64(w, at)
		if !ok {
			return no_text_err(w, at)
		}
		return append_raw_span(b, &b.grid.cells, encoded)
	case .Array, .Object:
		clear(&b.scratch)
		append_compact_json(&b.scratch, w.doc, at, b.opts.sort_keys, b.alloc) or_return
		return append_escaped_span(b, &b.grid.cells, string(b.scratch[:]))
	case .End:
		return append_absent_cell(b)
	}
	return nil
}

@(private, require_results)
format_key_raw :: proc(b: ^Grid_Builder, w: ^write.Tree, at: tape.Node_Index) -> write.Error {
	if k := w.doc.nodes[at].kind; k == .Array || k == .Object {
		return append_compact_json(&b.scratch, w.doc, at, b.opts.sort_keys, b.alloc)
	}
	buf: [write.NUMBER_ROOM]u8 = ---
	s, _ := key_scalar_text(w, at, &buf) or_return
	return alloc_err(buf_put(&b.scratch, s))
}

// Canonical text of key node `at`; `clean` means RFC 8259 unescaped ASCII needing no quote-escape scan.
@(private = "file", require_results)
key_scalar_text :: proc(w: ^write.Tree, at: tape.Node_Index, buf: ^[write.NUMBER_ROOM]u8) -> (s: string, clean: bool, err: write.Error) {
	node := w.doc.nodes[at]
	switch node.kind {
	case .Null:  return "null", true, nil
	case .True:  return "true", true, nil
	case .False: return "false", true, nil
	case .Number:
		// Prefer format-canonical key text (`text_of`) so YAML/CBOR keys match `tape.member`, falling back for binary floats.
		if t, ok := write.text_of(w, at); ok && len(t) > 0 {
			return t, false, nil
		}
		if w.err != nil {
			return "", false, w.err
		}
		ns, ns_clean := number_spelling(w, at, buf) or_return
		return ns, ns_clean, nil
	case .String, .Plain:
		t, ok := write.text_of(w, at)
		if !ok {
			return "", false, no_text_err(w, at)
		}
		return t, false, nil
	case .Bytes:
		// Formats with `.Bytes` keys (CBOR, YAML `!!binary`) already return base64 from `text_of` when `role == .Key`.
		if node.role == .Key {
			if t, ok := write.text_of(w, at); ok {
				return t, false, nil
			}
			if w.err != nil {
				return "", false, w.err
			}
		}
		encoded, ok := write.bytes_base64(w, at)
		if !ok {
			return "", false, no_text_err(w, at)
		}
		return encoded, true, nil
	case .Array:  return "[...]", true, nil
	case .Object: return "{...}", true, nil
	case .End:    return "", true, nil
	}
	return "", true, nil
}

@(private = "file", require_results)
number_spelling :: proc(w: ^write.Tree, at: tape.Node_Index, buf: ^[write.NUMBER_ROOM]u8) -> (s: string, clean: bool, err: write.Error) {
	if w.doc.format == nil {
		node := w.doc.nodes[at]
		b := tape.span_bytes(w.doc, node.lo, node.n)
		if tape.is_json_number(b) {
			return string(b), true, nil
		}
		return "", false, write.Refused{at, .No_Spelling}
	}
	if ns, ok := write.number_text(w, at, buf); ok {
		return ns, true, nil
	}
	if w.err != nil {
		return "", false, w.err
	}
	if n, ok := tape.node_number(w.doc, at); ok && n.kind == .Float {
		f := transmute(f64)n.bits
		switch {
		case math.is_nan(f):    return "NaN", true, nil
		case math.is_inf(f, 1): return "Infinity", true, nil
		case math.is_inf(f, -1): return "-Infinity", true, nil
		}
	}
	if w.doc.format != nil && .Binary not_in w.doc.format.caps {
		node := w.doc.nodes[at]
		return string(tape.span_bytes(w.doc, node.lo, node.n)), false, nil
	}
	return "", false, write.Refused{at, .No_Spelling}
}

// Iterative compact JSON for nested containers inside cells; non-finite floats spell as `NaN`/`Infinity`/`-Infinity`,
// and nested container keys collapse to `"[...]"` / `"{...}"` to remain strictly non-recursive.
@(private = "file", require_results)
append_compact_json :: proc(dst: ^[dynamic]u8, doc: ^tape.Document, root: tape.Node_Index, sort_keys: bool, allocator: runtime.Allocator) -> write.Error {
	w: write.Tree
	frames: write.Tree_Frames = ---
	write.tree_start(&w, doc, {node = root, sort_keys = sort_keys}, {}, allocator, frames[:], allow_key = true) or_return
	defer write.tree_end(&w)
	tables := write.tree_tables(&w)
	for w.err == nil {
		s := write.tree_next(&w, false, true) if tables else write.tree_next(&w, false, false)
		if s.kind == .Done {
			break
		}
		if s.kind == .Close {
			buf_byte(dst, '}' if doc.nodes[s.node].kind == .Object else ']') or_return
			continue
		}
		if !s.first {
			buf_byte(dst, ',') or_return
		}
		if s.key != tape.NO_NODE {
			buf: [write.NUMBER_ROOM]u8 = ---
			ks, clean := key_scalar_text(&w, s.key, &buf) or_return
			(append_json_raw_quoted(dst, ks) if clean else append_json_quoted(dst, ks)) or_return
			buf_byte(dst, ':') or_return
		} else if s.cell {
			ks, ok := write.text_of_token(&w, w.cell)
			if !ok {
				return no_text_err(&w, s.node)
			}
			append_json_quoted(dst, ks) or_return
			buf_byte(dst, ':') or_return
		}
		switch doc.nodes[s.node].kind {
		case .Object: buf_byte(dst, '{') or_return
		case .Array:  buf_byte(dst, '[') or_return
		case .Null:   buf_put(dst, "null") or_return
		case .True:   buf_put(dst, "true") or_return
		case .False:  buf_put(dst, "false") or_return
		case .Number:
			buf: [write.NUMBER_ROOM]u8 = ---
			ns, _ := number_spelling(&w, s.node, &buf) or_return
			buf_put(dst, ns) or_return
		case .String, .Plain:
			str, ok := write.text_of(&w, s.node)
			if !ok {
				return no_text_err(&w, s.node)
			}
			append_json_quoted(dst, str) or_return
		case .Bytes:
			encoded, ok := write.bytes_base64(&w, s.node)
			if !ok {
				return no_text_err(&w, s.node)
			}
			append_json_raw_quoted(dst, encoded) or_return
		case .End:
		}
	}
	return w.err
}

@(private = "file", require_results)
append_json_raw_quoted :: proc(dst: ^[dynamic]u8, s: string) -> runtime.Allocator_Error {
	if len(s) > max(int) - 2 - len(dst) {
		return .Out_Of_Memory
	}
	buf_byte(dst, '"') or_return
	buf_put(dst, s) or_return
	return buf_byte(dst, '"')
}

@(private = "file", require_results)
append_json_quoted :: proc(dst: ^[dynamic]u8, s: string) -> runtime.Allocator_Error {
	b := transmute([]u8)s
	if len(b) > max(int) - 2 - len(dst) {
		return .Out_Of_Memory
	}
	buf_byte(dst, '"') or_return
	run := 0
	for c, i in b {
		if c >= 0x20 && c != '"' && c != '\\' && c != 0x7f {
			continue
		}
		if i > run {
			buf_bytes(dst, b[run:i]) or_return
		}
		esc: string
		switch c {
		case '"':  esc = `\"`
		case '\\': esc = `\\`
		case '\b': esc = `\b`
		case '\f': esc = `\f`
		case '\n': esc = `\n`
		case '\r': esc = `\r`
		case '\t': esc = `\t`
		}
		if len(esc) > 0 {
			buf_put(dst, esc) or_return
		} else {
			u := [6]u8{'\\', 'u', '0', '0', HEX_DIGITS[c >> 4], HEX_DIGITS[c & 0xF]}
			buf_bytes(dst, u[:]) or_return
		}
		run = i + 1
	}
	if run < len(b) {
		buf_bytes(dst, b[run:]) or_return
	}
	return buf_byte(dst, '"')
}

// Appends `raw` escaped for `mode` into `dst` and returns its terminal display width.
@(private = "file", require_results)
append_escaped :: proc(dst: ^[dynamic]u8, raw: []u8, mode: Mode) -> (width: int, err: runtime.Allocator_Error) {
	if len(raw) == 0 {
		return 0, nil
	}
	if len(raw) > max(int) - len(dst) {
		return 0, .Out_Of_Memory
	}
	is_md := mode == .Markdown
	for c, i in raw {
		if c < 0x20 || c >= 0x7F || (is_md && (c == '|' || c == '\\')) {
			return append_escaped_slow(dst, raw, i, is_md)
		}
	}
	buf_bytes(dst, raw) or_return
	return len(raw), nil
}

@(private = "file", cold, require_results)
append_escaped_slow :: #force_no_inline proc(dst: ^[dynamic]u8, raw: []u8, first: int, is_md: bool) -> (width: int, err: runtime.Allocator_Error) {
	s := string(raw)
	run := 0
	for i := first; i < len(raw); {
		c := raw[i]
		if c >= 0x20 && c < 0x7F && (!is_md || (c != '|' && c != '\\')) {
			i += 1
			continue
		}
		if i > run {
			buf_bytes(dst, raw[run:i]) or_return
			width += i - run
		}
		if c < 0x80 {
			tok: string
			switch c {
			case '\n': tok = "<br>" if is_md else `\n`
			case '\r':
				if is_md && i + 1 < len(raw) && raw[i + 1] == '\n' {
					i += 1
				}
				tok = "<br>" if is_md else `\r`
			case '\t': tok = " " if is_md else `\t`
			case '|':  tok = `\|`
			case '\\': tok = `\\`
			}
			if len(tok) > 0 {
				buf_put(dst, tok) or_return
				width += len(tok)
			} else {
				esc := [4]u8{'\\', 'x', HEX_DIGITS[c >> 4], HEX_DIGITS[c & 0xF]}
				buf_bytes(dst, esc[:]) or_return
				width += 4
			}
			i += 1
		} else {
			r, sz := utf8.decode_rune_in_string(s[i:])
			// Escape invalid UTF-8 bytes (including raw 8-bit C1 CSI `0x9B`) and UTF-8 C1 controls (U+0080..U+009F).
			if r == utf8.RUNE_ERROR && sz == 1 {
				esc := [4]u8{'\\', 'x', HEX_DIGITS[c >> 4], HEX_DIGITS[c & 0xF]}
				buf_bytes(dst, esc[:]) or_return
				width += 4
				i += 1
			} else if r >= 0x80 && r <= 0x9F {
				esc := [6]u8{'\\', 'u', '0', '0', HEX_DIGITS[(r >> 4) & 0xF], HEX_DIGITS[r & 0xF]}
				buf_bytes(dst, esc[:]) or_return
				width += 6
				i += max(sz, 1)
			} else {
				step := max(sz, 1)
				buf_bytes(dst, raw[i:i + step]) or_return
				width += rune_display_width(r)
				i += step
			}
		}
		run = i
	}
	if run < len(raw) {
		buf_bytes(dst, raw[run:]) or_return
		width += len(raw) - run
	}
	return width, nil
}

@(private = "file")
Rune_Range :: struct {
	lo, hi: rune,
}

// Sorted ascending, non-overlapping zero-width/combining Unicode ranges (required by `in_rune_ranges`).
@(private = "file", rodata)
ZERO_WIDTH_RANGES := [?]Rune_Range{
	{0x0300, 0x036F}, {0x0483, 0x0489}, {0x0591, 0x05BD}, {0x05BF, 0x05BF},
	{0x05C1, 0x05C2}, {0x05C4, 0x05C5}, {0x05C7, 0x05C7}, {0x0610, 0x061A},
	{0x064B, 0x065F}, {0x0670, 0x0670}, {0x06D6, 0x06DC}, {0x06DF, 0x06E4},
	{0x06E7, 0x06E8}, {0x06EA, 0x06ED}, {0x0711, 0x0711}, {0x0730, 0x074A},
	{0x0901, 0x0902}, {0x093C, 0x093C}, {0x0941, 0x0948}, {0x094D, 0x094D},
	{0x0951, 0x0957}, {0x0962, 0x0963}, {0x0E31, 0x0E31}, {0x0E34, 0x0E3A},
	{0x0E47, 0x0E4E}, {0x1160, 0x11FF}, {0x1AB0, 0x1AFF}, {0x1DC0, 0x1DFF},
	{0x200B, 0x200F}, {0x202A, 0x202E}, {0x2060, 0x206F}, {0x20D0, 0x20FF},
	{0x302A, 0x302D}, {0x3099, 0x309A}, {0xFE00, 0xFE0F}, {0xFE20, 0xFE2F},
	{0xFEFF, 0xFEFF}, {0xE0100, 0xE01EF},
}

// Sorted ascending, non-overlapping East Asian Wide/Fullwidth and Emoji ranges (required by `in_rune_ranges`).
@(private = "file", rodata)
WIDE_RANGES := [?]Rune_Range{
	{0x1100, 0x115F}, {0x231A, 0x231B}, {0x2329, 0x232A}, {0x23E9, 0x23EC},
	{0x23F0, 0x23F0}, {0x23F3, 0x23F3}, {0x25FD, 0x25FE}, {0x2614, 0x2615},
	{0x2648, 0x2653}, {0x267F, 0x267F}, {0x2693, 0x2693}, {0x26A1, 0x26A1},
	{0x26AA, 0x26AB}, {0x26BD, 0x26BE}, {0x26C4, 0x26C5}, {0x26CE, 0x26CE},
	{0x26D4, 0x26D4}, {0x26EA, 0x26EA}, {0x26F2, 0x26F3}, {0x26F5, 0x26F5},
	{0x26FA, 0x26FA}, {0x26FD, 0x26FD}, {0x2705, 0x2705}, {0x270A, 0x270B},
	{0x2728, 0x2728}, {0x274C, 0x274C}, {0x274E, 0x274E}, {0x2753, 0x2755},
	{0x2757, 0x2757}, {0x2795, 0x2797}, {0x27B0, 0x27B0}, {0x27BF, 0x27BF},
	{0x2B1B, 0x2B1C}, {0x2B50, 0x2B50}, {0x2B55, 0x2B55}, {0x2E80, 0x303E},
	{0x3041, 0x4DBF}, {0x4E00, 0xA4CF}, {0xA960, 0xA97C}, {0xAC00, 0xD7A3},
	{0xF900, 0xFAFF}, {0xFE10, 0xFE19}, {0xFE30, 0xFE6B}, {0xFF01, 0xFF60},
	{0xFFE0, 0xFFE6}, {0x1F004, 0x1F004}, {0x1F0CF, 0x1F0CF}, {0x1F18E, 0x1F18E},
	{0x1F191, 0x1F19A}, {0x1F200, 0x1F251}, {0x1F300, 0x1F64F}, {0x1F680, 0x1F6FF},
	{0x1F900, 0x1FAFF}, {0x20000, 0x2FFFD}, {0x30000, 0x3FFFD},
}

// Invariant: `ranges` is sorted ascending and non-overlapping, and `lo < hi` guarantees `0 <= mid < len(ranges)`.
@(private = "file", require_results)
in_rune_ranges :: proc "contextless" (ranges: []Rune_Range, r: rune) -> bool #no_bounds_check {
	lo, hi := 0, len(ranges)
	for lo < hi {
		mid := lo + (hi - lo) >> 1
		rng := ranges[mid]
		if r < rng.lo {
			hi = mid
		} else if r > rng.hi {
			lo = mid + 1
		} else {
			return true
		}
	}
	return false
}

// Terminal display width of Unicode code point `r` (0, 1, or 2).
@(private = "file", require_results)
rune_display_width :: proc "contextless" (r: rune) -> int {
	if r < 0x20 || (r >= 0x7F && r < 0xA0) {
		return 0
	}
	if r < 0x0300 {
		return 1
	}
	if r >= 0x4E00 && r <= 0x9FFF {
		return 2
	}
	if in_rune_ranges(ZERO_WIDTH_RANGES[:], r) {
		return 0
	}
	if r < 0x1100 {
		return 1
	}
	return 2 if in_rune_ranges(WIDE_RANGES[:], r) else 1
}
