package diff_test

import "base:runtime"
import "core:math"
import "core:strconv"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Format-free mock formats, lightweight JSON-like parser, and synthetic document builders
// for `lib/ops/diff` root unit tests (zero format-package imports).

// Custom format spelling bits (bits 12..15) for testing spelled `.Tag` and synthetic number decoding.
MOCK_TAG_DATE    :: u16(1 << 12)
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
	fact_name = mock_fact_name,
	attribute = mock_attribute,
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
	attribute = mock_attribute,
}

mock_bounds :: proc "contextless" (_: []u8, t: tape.Token) -> (u8, u8) {
	if t.spelling & tape.SPELLING_QUOTED != 0 {
		return 1, 1
	}
	return 0, 0
}

mock_room :: proc "contextless" (src: []u8, t: tape.Node, _: ^tape.Format_Ext) -> int {
	if t.kind == .Number {
		if t.spelling & tape.NUMBER_KIND == MOCK_NUM_FAIL {
			return 0
		}
		return int(t.n) + 2
	}
	if t.spelling & tape.SPELLING_PLACED != 0 {
		return 24
	}
	_ = src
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
		// Strip leading/trailing whitespace and optional enclosing quotes or `|` block prefix for synthetic tests.
		s := raw
		if len(s) >= 2 && s[0] == '|' && s[1] == '\n' {
			s = s[2:]
			for len(s) > 0 && s[0] == ' ' {
				s = s[1:]
			}
			for len(s) > 0 && s[len(s) - 1] == '\n' {
				s = s[:len(s) - 1]
			}
		}
		n := copy(buf, s)
		return string(buf[:n]), true
	}
	if t.spelling & tape.SPELLING_PLACED != 0 {
		if len(buf) < 24 {
			return "", false
		}
		v := t.lo
		at := len(buf)
		for {
			at -= 1
			buf[at] = '0' + u8(v % 10)
			v /= 10
			if v == 0 {
				break
			}
		}
		return string(buf[at:]), true
	}
	raw := src[t.lo:][:t.n]
	if t.spelling & tape.SPELLING_DECODE == 0 {
		return string(raw), true
	}
	if len(buf) < len(raw) {
		return "", false
	}
	w := 0
	for i := 0; i < len(raw); i += 1 {
		if raw[i] == '\\' && i + 1 < len(raw) {
			i += 1
			switch raw[i] {
			case 'n':  buf[w] = '\n'
			case 't':  buf[w] = '\t'
			case 'r':  buf[w] = '\r'
			case '"':  buf[w] = '"'
			case '\\': buf[w] = '\\'
			case:      buf[w] = raw[i]
			}
		} else {
			buf[w] = raw[i]
		}
		w += 1
	}
	return string(buf[:w]), true
}

mock_number :: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number {
	raw := src[t.lo:][:t.n]
	if t.spelling & tape.NUMBER_KIND == MOCK_NUM_FAIL {
		return {kind = .Wide}
	}
	if len(raw) >= 2 && raw[0] == '|' && raw[1] == '\n' {
		return {kind = .Wide}
	}
	s := string(raw)
	switch s {
	case "NaN":
		return {bits = transmute(u64)math.nan_f64(), kind = .Float}
	case "Inf", "+Inf":
		return {bits = transmute(u64)math.inf_f64(1), kind = .Float}
	case "-Inf":
		return {bits = transmute(u64)math.inf_f64(-1), kind = .Float}
	}
	lo := t.lo + 1 if len(raw) > 0 && raw[0] == '+' else t.lo
	if n, ok := spell.number_strict(src, lo, t.lo + u64(t.n)); ok {
		return n
	}
	return {kind = .Wide}
}

mock_same :: proc "contextless" (src: []u8, t: tape.Token, other: []u8, o: tape.Token) -> bool {
	ba, bb: [256]u8 = ---, ---
	sa, oka := mock_decode(src, t, ba[:], nil)
	sb, okb := mock_decode(other, o, bb[:], nil)
	if oka && okb {
		return sa == sb
	}
	return t.n == o.n && string(src[t.lo:][:t.n]) == string(other[o.lo:][:o.n])
}

mock_hash :: proc "contextless" (src: []u8, t: tape.Token) -> u32 {
	buf: [256]u8 = ---
	if s, ok := mock_decode(src, t, buf[:], nil); ok {
		return tape.text_hash(transmute([]u8)s)
	}
	return tape.text_hash(src[t.lo:][:t.n])
}

mock_fact_name :: proc "contextless" (doc: ^tape.Document, at: tape.Node_Index, kind: tape.Fact_Kind) -> (string, bool) {
	if kind == .Tag && doc.nodes[at].spelling & MOCK_TAG_DATE != 0 {
		return "date-local", true
	}
	return "", false
}

// Decodes a mock `.Attribute` fact whose source span is `key=value` (supports escaped values via `SPELLING_DECODE`).
mock_attribute :: proc "contextless" (doc: ^tape.Document, f: tape.Fact) -> (k, v: tape.Token) {
	raw := tape.span_bytes(doc, f.lo, f.n)
	eq := -1
	for b, i in raw {
		if b == '=' {
			eq = i
			break
		}
	}
	if eq < 0 {
		return {lo = f.lo, n = f.n, kind = .String, role = .Key}, {lo = f.lo + u64(f.n), n = 0, kind = .String, role = .Value}
	}
	vsp := tape.SPELLING_DECODE if f.spelling & tape.SPELLING_DECODE != 0 else u16(0)
	return {lo = f.lo, n = u32(eq), kind = .String, role = .Key},
		{lo = f.lo + u64(eq + 1), n = f.n - u32(eq + 1), kind = .String, role = .Value, spelling = vsp}
}

// ---------------------------------------------------------------------------
// Synthetic document builder
// ---------------------------------------------------------------------------

Doc_Store :: struct {
	src:     [dynamic]u8,
	nodes:   [dynamic]tape.Node,
	facts:   [dynamic]tape.Fact,
	counts:  [dynamic]tape.Child_Count,
	present: tape.Facts,
	ext:     ^tape.Doc_Ext,
	doc:     tape.Document,
}

doc_store_destroy :: proc(ds: ^Doc_Store) {
	if ds.ext != nil {
		if tab, ok := ds.ext.format.(tape.Tabular_Ext); ok {
			delete(tab.keys)
			delete(tab.tables)
		}
		free(ds.ext)
		ds.ext = nil
	}
	delete(ds.src)
	delete(ds.nodes)
	delete(ds.facts)
	delete(ds.counts)
}

doc_open :: proc(ds: ^Doc_Store, kind: tape.Kind) -> tape.Node_Index {
	lo := u64(len(ds.src))
	append(&ds.src, u8('{') if kind == .Object else u8('['))
	idx := tape.Node_Index(len(ds.nodes))
	append(&ds.nodes, tape.Node{lo = lo, n = 1, kind = kind, role = .Value})
	return idx
}

doc_close :: proc(ds: ^Doc_Store, open_idx: tape.Node_Index, children: int, kind: tape.Kind) {
	append(&ds.src, u8('}') if kind == .Object else u8(']'))
	ds.nodes[open_idx].n = u32(len(ds.nodes)) - u32(open_idx)
	ds.nodes[open_idx].spelling = u16(min(children, int(tape.MAX_CHILDREN)))
	if children >= int(tape.MAX_CHILDREN) {
		append(&ds.counts, tape.Child_Count{node = open_idx, count = u32(children)})
	}
}

doc_str :: proc(ds: ^Doc_Store, role: tape.Role, text: string, extra_sp: u16 = 0) -> tape.Node_Index {
	lo := u64(len(ds.src))
	append(&ds.src, text)
	idx := tape.Node_Index(len(ds.nodes))
	append(&ds.nodes, tape.Node{lo = lo, n = u32(len(text)), kind = .String, role = role, spelling = extra_sp})
	return idx
}

doc_bytes :: proc(ds: ^Doc_Store, raw: []u8) -> tape.Node_Index {
	lo := u64(len(ds.src))
	append(&ds.src, ..raw)
	idx := tape.Node_Index(len(ds.nodes))
	append(&ds.nodes, tape.Node{lo = lo, n = u32(len(raw)), kind = .Bytes, role = .Value})
	return idx
}

doc_num :: proc(ds: ^Doc_Store, text: string, spelling: u16 = 0) -> tape.Node_Index {
	lo := u64(len(ds.src))
	append(&ds.src, text)
	idx := tape.Node_Index(len(ds.nodes))
	sp := spelling
	if sp == 0 {
		has_point, has_exp := false, false
		for b in transmute([]u8)text {
			if b == '.' {
				has_point = true
			} else if b == 'e' || b == 'E' {
				has_exp = true
			}
		}
		if has_point {
			sp |= tape.NUMBER_POINT
		}
		if has_exp {
			sp |= tape.NUMBER_EXP
		}
	}
	append(&ds.nodes, tape.Node{lo = lo, n = u32(len(text)), kind = .Number, role = .Value, spelling = sp})
	return idx
}

doc_bool :: proc(ds: ^Doc_Store, v: bool) -> tape.Node_Index {
	s := "true" if v else "false"
	lo := u64(len(ds.src))
	append(&ds.src, s)
	idx := tape.Node_Index(len(ds.nodes))
	append(&ds.nodes, tape.Node{lo = lo, n = u32(len(s)), kind = .True if v else .False, role = .Value})
	return idx
}

doc_null :: proc(ds: ^Doc_Store) -> tape.Node_Index {
	lo := u64(len(ds.src))
	append(&ds.src, "null")
	idx := tape.Node_Index(len(ds.nodes))
	append(&ds.nodes, tape.Node{lo = lo, n = 4, kind = .Null, role = .Value})
	return idx
}

doc_fact :: proc(ds: ^Doc_Store, node: tape.Node_Index, kind: tape.Fact_Kind, raw: string, lead := u8(0), tail := u8(0), extra_sp := u16(0)) {
	lo := u64(len(ds.src))
	append(&ds.src, raw)
	sp := tape.fact_spelling(lead, tail) | extra_sp
	append(&ds.facts, tape.Fact{lo = lo, n = u32(len(raw)), node = node, kind = kind, spelling = sp})
	ds.present += {kind}
}

doc_finalize :: proc(ds: ^Doc_Store, format: ^tape.Format = nil) {
	ds.doc = tape.Document {
		src        = ds.src[:],
		nodes      = ds.nodes[:],
		facts      = ds.facts[:],
		counts     = ds.counts[:],
		present    = ds.present,
		format     = format if format != nil else &MOCK_FMT,
		ext        = ds.ext,
		root_close = u64(len(ds.src)),
	}
}

// ---------------------------------------------------------------------------
// Lightweight mock JSON parser (zero format imports, iterative-free for small test fixtures)
// ---------------------------------------------------------------------------

@(private = "file")
Mock_Parser :: struct {
	src: []u8,
	p:   int,
	ds:  ^Doc_Store,
}

@(private = "file")
mp_skip_ws :: proc(mp: ^Mock_Parser) {
	for mp.p < len(mp.src) {
		switch mp.src[mp.p] {
		case ' ', '\t', '\r', '\n':
			mp.p += 1
		case:
			return
		}
	}
}

@(private = "file")
mp_parse_string :: proc(mp: ^Mock_Parser, role: tape.Role) -> bool {
	if mp.p >= len(mp.src) || mp.src[mp.p] != '"' {
		return false
	}
	mp.p += 1
	lo := u64(mp.p)
	escaped := false
	for mp.p < len(mp.src) && mp.src[mp.p] != '"' {
		if mp.src[mp.p] == '\\' {
			escaped = true
			mp.p += 2
			continue
		}
		mp.p += 1
	}
	if mp.p >= len(mp.src) {
		return false
	}
	n := u32(u64(mp.p) - lo)
	mp.p += 1
	sp := tape.SPELLING_QUOTED | (tape.SPELLING_DECODE if escaped else u16(0))
	append(&mp.ds.nodes, tape.Node{lo = lo, n = n, kind = .String, role = role, spelling = sp})
	return true
}

@(private = "file")
mp_parse_val :: proc(mp: ^Mock_Parser) -> bool {
	mp_skip_ws(mp)
	if mp.p >= len(mp.src) {
		return false
	}
	switch mp.src[mp.p] {
	case '{':
		lo := u64(mp.p)
		mp.p += 1
		idx := tape.Node_Index(len(mp.ds.nodes))
		append(&mp.ds.nodes, tape.Node{lo = lo, n = 1, kind = .Object, role = .Value})
		count := 0
		mp_skip_ws(mp)
		if mp.p < len(mp.src) && mp.src[mp.p] == '}' {
			mp.p += 1
		} else {
			for {
				mp_skip_ws(mp)
				if !mp_parse_string(mp, .Key) {
					return false
				}
				mp_skip_ws(mp)
				if mp.p >= len(mp.src) || mp.src[mp.p] != ':' {
					return false
				}
				mp.p += 1
				if !mp_parse_val(mp) {
					return false
				}
				count += 1
				mp_skip_ws(mp)
				if mp.p < len(mp.src) && mp.src[mp.p] == ',' {
					mp.p += 1
					continue
				}
				if mp.p < len(mp.src) && mp.src[mp.p] == '}' {
					mp.p += 1
					break
				}
				return false
			}
		}
		mp.ds.nodes[idx].n = u32(len(mp.ds.nodes)) - u32(idx)
		mp.ds.nodes[idx].spelling = u16(min(count, int(tape.MAX_CHILDREN)))
		if count >= int(tape.MAX_CHILDREN) {
			append(&mp.ds.counts, tape.Child_Count{node = idx, count = u32(count)})
		}
		return true
	case '[':
		lo := u64(mp.p)
		mp.p += 1
		idx := tape.Node_Index(len(mp.ds.nodes))
		append(&mp.ds.nodes, tape.Node{lo = lo, n = 1, kind = .Array, role = .Value})
		count := 0
		mp_skip_ws(mp)
		if mp.p < len(mp.src) && mp.src[mp.p] == ']' {
			mp.p += 1
		} else {
			for {
				if !mp_parse_val(mp) {
					return false
				}
				count += 1
				mp_skip_ws(mp)
				if mp.p < len(mp.src) && mp.src[mp.p] == ',' {
					mp.p += 1
					continue
				}
				if mp.p < len(mp.src) && mp.src[mp.p] == ']' {
					mp.p += 1
					break
				}
				return false
			}
		}
		mp.ds.nodes[idx].n = u32(len(mp.ds.nodes)) - u32(idx)
		mp.ds.nodes[idx].spelling = u16(min(count, int(tape.MAX_CHILDREN)))
		if count >= int(tape.MAX_CHILDREN) {
			append(&mp.ds.counts, tape.Child_Count{node = idx, count = u32(count)})
		}
		return true
	case '"':
		return mp_parse_string(mp, .Value)
	case 't':
		if mp.p + 4 <= len(mp.src) && string(mp.src[mp.p:mp.p + 4]) == "true" {
			append(&mp.ds.nodes, tape.Node{lo = u64(mp.p), n = 4, kind = .True, role = .Value})
			mp.p += 4
			return true
		}
	case 'f':
		if mp.p + 5 <= len(mp.src) && string(mp.src[mp.p:mp.p + 5]) == "false" {
			append(&mp.ds.nodes, tape.Node{lo = u64(mp.p), n = 5, kind = .False, role = .Value})
			mp.p += 5
			return true
		}
	case 'n':
		if mp.p + 4 <= len(mp.src) && string(mp.src[mp.p:mp.p + 4]) == "null" {
			append(&mp.ds.nodes, tape.Node{lo = u64(mp.p), n = 4, kind = .Null, role = .Value})
			mp.p += 4
			return true
		}
	case:
		lo := mp.p
		has_point, has_exp, has_plus := false, false, false
		if mp.src[mp.p] == '+' {
			has_plus = true
		}
		for mp.p < len(mp.src) {
			c := mp.src[mp.p]
			if c == ',' || c == ']' || c == '}' || c == ' ' || c == '\t' || c == '\r' || c == '\n' {
				break
			}
			if c == '.' {
				has_point = true
			}
			if c == 'e' || c == 'E' {
				has_exp = true
			}
			mp.p += 1
		}
		if mp.p == lo {
			return false
		}
		sp := MOCK_NUM_DECODED if has_plus else u16(0)
		if !has_plus {
			if has_point {
				sp |= tape.NUMBER_POINT
			}
			if has_exp {
				sp |= tape.NUMBER_EXP
			}
		}
		append(&mp.ds.nodes, tape.Node{lo = u64(lo), n = u32(mp.p - lo), kind = .Number, role = .Value, spelling = sp})
		return true
	}
	return false
}

// Parses a small JSON-like string into `ds` without importing any format package.
parse_mock_json :: proc(text: string, format: ^tape.Format = nil) -> (ds: Doc_Store, ok: bool) {
	append(&ds.src, text)
	mp := Mock_Parser{src = ds.src[:], ds = &ds}
	if !mp_parse_val(&mp) {
		doc_store_destroy(&ds)
		return {}, false
	}
	doc_finalize(&ds, format)
	return ds, true
}

// Builds a synthetic `Tabular_Ext` document (equivalent to CSV rows with optional duplicate headers & ragged rows).
build_tabular_doc :: proc(headers: []string, rows: [][]string, unique_keys := true) -> (ds: Doc_Store) {
	ds.ext = new(tape.Doc_Ext)
	max_cols := len(headers)
	for row in rows {
		max_cols = max(max_cols, len(row))
	}
	keys := make([]tape.Token, max_cols)
	for i in 0 ..< max_cols {
		if i < len(headers) {
			lo := u64(len(ds.src))
			append(&ds.src, headers[i])
			keys[i] = tape.Token{lo = lo, n = u32(len(headers[i])), kind = .String, role = .Key}
		} else {
			keys[i] = tape.Token{lo = u64(i + 1), n = 0, kind = .String, role = .Key, spelling = tape.SPELLING_DECODE | tape.SPELLING_PLACED}
		}
	}
	root := tape.Node_Index(len(ds.nodes))
	append(&ds.nodes, tape.Node{lo = 0, n = 1, kind = .Array, role = .Value})
	first_row := tape.Node_Index(len(ds.nodes))
	for row in rows {
		r_idx := tape.Node_Index(len(ds.nodes))
		append(&ds.nodes, tape.Node{lo = u64(len(ds.src)), n = 1, kind = .Object, role = .Value})
		for cell in row {
			lo := u64(len(ds.src))
			append(&ds.src, cell)
			append(&ds.nodes, tape.Node{lo = lo, n = u32(len(cell)), kind = .String, role = .Value})
		}
		ds.nodes[r_idx].n = u32(len(ds.nodes)) - u32(r_idx)
		ds.nodes[r_idx].spelling = u16(min(len(row), int(tape.MAX_CHILDREN)))
	}
	ds.nodes[root].n = u32(len(ds.nodes)) - u32(root)
	ds.nodes[root].spelling = u16(min(len(rows), int(tape.MAX_CHILDREN)))

	tables := make([]tape.Table, 1)
	tables[0] = tape.Table {
		node        = root,
		first_row   = first_row,
		keys_lo     = 0,
		keys_n      = u32(max_cols),
		unique_keys = b32(unique_keys),
	}
	ds.ext.format = tape.Tabular_Ext{tables = tables, keys = keys}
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
