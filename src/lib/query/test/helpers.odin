package query_test

import "base:runtime"
import "core:mem"
import "core:slice"
import "core:testing"
import "core:unicode/utf8"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"
import "stury:lib/query"
import mt "stury:testkit/mock_tape"
import mw "stury:testkit/mock_walk"

// Format-free mock formats over a JSON-like text, built and scanned through `build`, and the heap the tests share.
//
// Mock grammar:
//   value   := facts? (object | array | string | bytes | number | "true" | "false" | "null") inline?
//   object  := "{" (member ("," member)*)? facts? "}"
//   member  := facts? string ":" value
//   array   := "[" (value ("," value)*)? facts? "]"
//   string  := '"' ... '"' with RFC 8259 escapes, which mark it `SPELLING_DECODE`
//   bytes   := 'b"' hex '"', decoded by the format, or 'r"' ... '"', whose bytes are its value
//   number  := RFC 8259 number, spelled as the JSON walk spells it
//   facts   := ("/*" ... "*/" -> .Comment | "@" ident -> .Tag | "&" ident -> .Anchor | "%" ident -> .Directive
//               | "*" ident -> .Alias | "?" ident -> .Instruction | "$" ident -> .Doctype | "!" ... "!" -> .Comment_Foot
//               | "|" ... "|" -> .Instruction_Foot | "#" digits -> .Tag_Number | "~" ident "=\"" ... "\"" -> .Attribute
//               | "^" ident -> .Namespace, one of `html`, `svg` or `math`)
//   inline  := "//" [^\n]* -> .Comment_Inline
// A key `"#text"` is a text key, as a markup read gives an element's text among its children.

@(rodata)
MOCK_RULES := tape.Rules {
	format  = "mock",
	details = {{}, {"bad_syntax", "Bad mock syntax"}},
}

MOCK_FACTS :: tape.COMMENTS + {.Tag, .Tag_Number, .Anchor, .Alias, .Directive, .Instruction, .Instruction_Foot, .Doctype}

// The JSON-like text: duplicate keys resolve to the last, as JSON's do.
@(rodata)
MOCK := tape.Format {
	name      = "mock",
	id        = tape.Format_Id(200),
	facts     = MOCK_FACTS,
	caps      = {.Rewalk, .Json_Numbers},
	dups      = .Last,
	bounds    = mock_bounds,
	decode    = mock_decode,
	number    = mock_number,
	room      = mock_room,
	same_text = mock_same_text,
	key_hash  = mock_key_hash,
}

// A markup-like text: it reads attributes and namespaces, and a repeated member name reads as one array in document
// order.
@(rodata)
MOCK_MARKUP := tape.Format {
	name      = "mock-markup",
	id        = tape.Format_Id(201),
	facts     = MOCK_FACTS + {.Attribute, .Namespace},
	caps      = {.Rewalk},
	dups      = .Group,
	bounds    = mock_bounds,
	decode    = mock_decode,
	number    = mock_number,
	room      = mock_room,
	same_text = mock_same_text,
	key_hash  = mock_key_hash,
}

// A binary-like text, whose numbers all go through `Format.number`.
@(rodata)
MOCK_BINARY := tape.Format {
	name      = "mock-binary",
	id        = tape.Format_Id(202),
	facts     = MOCK_FACTS,
	caps      = {.Rewalk, .Binary},
	dups      = .Last,
	bounds    = mock_bounds,
	decode    = mock_decode,
	number    = mock_number,
	room      = mock_room,
	same_text = mock_same_text,
	key_hash  = mock_key_hash,
}

// The kind bit a bytes token's spelling holds when the format decodes its hex text.
@(private)
BYTES_HEX :: u16(1 << 12)

mock_bounds :: mt.bounds_quoted
mock_room   :: mt.room_raw
mock_hex    :: mt.hex_val
mock_bound  :: mt.bound

@(private)
mock_decode :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8, _: ^tape.Format_Ext) -> (string, bool) {
	raw := src[t.lo:][:t.n]
	if len(buf) < len(raw) {
		return "", false
	}
	if t.kind == .Bytes {
		if len(raw) % 2 != 0 {
			return "", false
		}
		for i := 0; i < len(raw); i += 2 {
			hi, ok1 := mock_hex(raw[i])
			lo, ok2 := mock_hex(raw[i + 1])
			if !ok1 || !ok2 {
				return "", false
			}
			buf[i / 2] = u8(hi << 4 | lo)
		}
		return string(buf[:len(raw) / 2]), true
	}
	out := 0
	for i := 0; i < len(raw); {
		if raw[i] != '\\' {
			buf[out] = raw[i]
			out += 1
			i += 1
			continue
		}
		r, n := spell.string_escape(([^]u8)(raw_data(raw))[i:], len(raw) - i)
		if n == 0 {
			return "", false
		}
		bytes, w := utf8.encode_rune(r)
		copy(buf[out:], bytes[:w])
		out += w
		i += n
	}
	return string(buf[:out]), true
}

// A number's value, or a tag number's past its `#`.
@(private)
mock_number :: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number {
	lo := t.lo + 1 if t.role == .Tag_Number else t.lo
	num, _ := spell.number_strict(src, lo, t.lo + u64(t.n))
	return num
}

@(private)
mock_same_text :: proc "contextless" (src: []u8, t: tape.Token, other: []u8, o: tape.Token) -> bool {
	return mt.same_text_with(src, t, other, o, mock_decode, raw_if_undecoded = true, fallback_raw = false)
}

@(private)
mock_key_hash :: proc "contextless" (src: []u8, t: tape.Token, seed: u64 = 0) -> u32 {
	return mt.key_hash_with(src, t, mock_decode, raw_if_undecoded = true, seed = seed)
}

// ---------------------------------------------------------------------------
// Walk
// ---------------------------------------------------------------------------

@(private)
mock_run :: proc "contextless" (src: []u8, opts: tape.Options, h: ^$H, regs: ^hook.Regs, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> (u64, tape.Error, bool) {
	at, err, _ := mw.walk(src, opts, &MOCK_RULES, mw.QUERY_FACTS, h, regs, on)
	return at, err, false
}

@(private)
mock_walk_build :: proc "contextless" (src: []u8, opts: tape.Options, h: ^build.Builder, regs: ^hook.Regs, _: runtime.Allocator, _: ^runtime.Context) -> (u64, tape.Error, bool) {
	return mock_run(src, opts, h, regs, build.builder_hook_facts)
}

@(private)
mock_walk_scan :: proc "contextless" (src: []u8, opts: tape.Options, h: ^build.Scanner, regs: ^hook.Regs, _: runtime.Allocator, _: ^runtime.Context) -> (u64, tape.Error, bool) {
	return mock_run(src, opts, h, regs, build.scanner_hook)
}

@(private)
mock_scan_rewalk :: proc "contextless" (h: ^build.Scanner, regs: ^hook.Regs, lo: u64) -> hook.Walk_Result {
	return mw.rewalk(h.b.doc.src, lo, mw.QUERY_FACTS, h, regs, build.scanner_hook)
}

// Builds the document of `text` as `format` reads it, `MOCK` when nil, keeping every fact.
build_text :: proc(text: string, format: ^tape.Format = nil, opts := tape.Options{}, allocator := context.allocator) -> (tape.Document, tape.Error) {
	return build.read_build(transmute([]u8)text, format if format != nil else &MOCK, &MOCK_RULES, opts, allocator, mock_bound, mock_walk_build, build.builder_finish_dups, reserve = false)
}

// Scans `text` as `format` reads it, `MOCK` when nil, for the paths of `demand`.
scan_text :: proc(text: string, demand: ^tape.Demand, format: ^tape.Format = nil, read := tape.Read_Options{}, opts := tape.Options{}, allocator := context.allocator) -> (tape.Document, tape.Error) {
	return build.read_scan(transmute([]u8)text, demand, format if format != nil else &MOCK, read, opts, allocator, mock_scan_rewalk, mock_bound, mock_walk_scan)
}

// A tabular document with one table at the root, as a header-named tabular read gives: `headers` name the cells of every
// row of `rows`, and the rows hold their cells without key nodes.
table_text :: proc(headers: []string, rows: [][]string, allocator := context.allocator) -> (doc: tape.Document, err: tape.Error) {
	src := make([dynamic]u8, context.temp_allocator)
	nodes := make([dynamic]tape.Node, context.temp_allocator)
	put :: proc(src: ^[dynamic]u8, text: string) -> (lo: u64, n: u32) {
		lo = u64(len(src))
		append(src, ..transmute([]u8)text)
		return lo, u32(len(text))
	}
	append(&nodes, tape.Node{lo = 0, kind = .Array, role = .Value, spelling = u16(len(rows))})
	for row in rows {
		first := len(nodes)
		append(&nodes, tape.Node{lo = u64(len(src)), kind = .Object, role = .Value, spelling = u16(len(row))})
		for cell in row {
			lo, n := put(&src, cell)
			append(&nodes, tape.Node{lo = lo, n = n, kind = .Plain, role = .Value})
		}
		nodes[first].n = u32(len(nodes) - first)
	}
	nodes[0].n = u32(len(nodes))
	keys := make([]tape.Node, len(headers), context.temp_allocator)
	for name, i in headers {
		lo, n := put(&src, name)
		keys[i] = {lo = lo, n = n, kind = .Plain, role = .Key}
	}
	tables := [1]tape.Table{{node = tape.ROOT, keys_n = u32(len(keys)), first_row = 1, unique_keys = true}}
	ext := tape.ext_make({format = tape.Tabular_Ext{tables = tables[:], keys = keys}}, allocator) or_return
	return tape.Document {
			src = slice.clone(src[:], allocator) or_return,
			nodes = slice.clone(nodes[:], allocator) or_return,
			flags = {.Owns_Src},
			format = &MOCK,
			ext = ext,
			allocator = allocator,
		},
		nil
}

// ---------------------------------------------------------------------------
// Heap and values
// ---------------------------------------------------------------------------

// A heap over a tracking allocator, which `heap_done` checks gave back every block.
@(private)
Test_Heap :: struct {
	h:     query.Heap,
	track: mem.Tracking_Allocator,
}

@(private)
heap_start :: proc(x: ^Test_Heap) {
	mem.tracking_allocator_init(&x.track, context.allocator)
	query.heap_init(&x.h, mem.tracking_allocator(&x.track))
}

@(private)
heap_done :: proc(t: ^testing.T, x: ^Test_Heap, loc := #caller_location) {
	query.heap_destroy(&x.h)
	testing.expectf(t, len(x.track.allocation_map) == 0, "%d blocks not given back", len(x.track.allocation_map), loc = loc)
	mem.tracking_allocator_destroy(&x.track)
}

// The value of the document `text` reads as in `format`, which the heap owns.
@(private)
read_text :: proc(t: ^testing.T, h: ^query.Heap, text: string, format: ^tape.Format = nil, loc := #caller_location) -> query.Value {
	doc, err := build_text(text, format, allocator = h.allocator)
	testing.expectf(t, err == nil, "%s does not read: %v", text, err, loc = loc)
	v, s := query.document_value(h, doc, true)
	testing.expect(t, s == .Ok, loc = loc)
	return v
}

@(private)
as_json :: proc(h: ^query.Heap, v: query.Value, opts := query.Json_Options{}) -> string {
	out := make([dynamic]u8, context.temp_allocator)
	if query.write_json(h, &out, v, opts) != .Ok {
		query.clear_error(h)
		return "<write_json failed>"
	}
	return string(out[:])
}

@(private)
fact_json :: proc(t: ^testing.T, h: ^query.Heap, v: query.Value, kind: tape.Fact_Kind, attr := "", is_attr := false, loc := #caller_location) -> string {
	f, s := query.fact_read(h, v, kind, attr, is_attr)
	testing.expect_value(t, s, query.Status.Ok, loc = loc)
	defer query.release(h, f)
	return as_json(h, f)
}

@(private)
read_for_sweep :: proc(h: ^query.Heap, text: string, alloc: runtime.Allocator) -> (query.Value, bool) {
	doc, err := build_text(text, allocator = alloc)
	if err != nil {
		return query.ABSENT, false
	}
	v, s := query.document_value(h, doc, true)
	if s != .Ok {
		tape.destroy_document(&doc)
		query.clear_error(h)
		return query.ABSENT, false
	}
	return v, true
}
