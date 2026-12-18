package sq_tests

import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:formats/html"
import "stury:formats/json"
import "stury:formats/toml"
import "stury:formats/xml"
import "stury:formats/yaml"
import "stury:lang/sq"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:testkit"

// Ground-truth source `Place` of the first occurrence of `needle` inside `src`.
@(private = "file")
expected_place_of :: proc(t: ^testing.T, src, needle: string, loc := #caller_location) -> tape.Place {
	idx := strings.index(src, needle)
	testing.expectf(t, idx >= 0, "needle %q not found in source", needle, loc = loc)
	return tape.offset_place(transmute([]u8)src, nil, u64(max(idx, 0)))
}

@(private = "file")
expect_place_eq :: proc(t: ^testing.T, got, want: tape.Place, label: string, loc := #caller_location) {
	testing.expectf(
		t,
		got == want,
		"%s: got (byte=%d, line=%d, col=%d, ok=%v), want (byte=%d, line=%d, col=%d, ok=%v)",
		label, got.byte, got.line, got.col, got.ok, want.byte, want.line, want.col, want.ok,
		loc = loc,
	)
}

@(private = "file")
parse_with_provenance :: proc(
	t: ^testing.T,
	h: ^query.Heap,
	val: query.Value,
	grammar: string,
	expect_spans: bool,
	loc := #caller_location,
) -> query.Value {
	q := fmt.aprintf("parse(input, ~peg{{ %s }})", grammar)
	defer delete(q)
	res := run_eval_src(t, q, h, val, sq.Eval_Options{need_provenance = true})
	defer {
		for i in 1 ..< len(res.vals) { query.release(h, res.vals[i]) }
		delete(res.vals)
	}
	testing.expect(t, res.compile_ok, "expected sq compile ok", loc = loc)
	testing.expect_value(t, res.status, query.Status.Ok, loc = loc)
	testing.expect_value(t, len(res.vals), 1, loc = loc)
	if len(res.vals) == 0 { return query.ABSENT }
	out := res.vals[0]
	doc, _, dok := query.value_origin_doc(out)
	testing.expect(t, dok && doc != nil, "expected document-backed parse result", loc = loc)
	has_spans := dok && doc != nil && doc.ext != nil && len(doc.ext.origin_spans) > 0
	if expect_spans {
		testing.expect(t, has_spans, "expected non-empty origin_spans on decoded string", loc = loc)
	} else {
		testing.expect(t, !has_spans, "expected nil origin_spans (zero alloc fast path) on plain string", loc = loc)
	}
	return out
}

@(private = "file")
expect_loc_json :: proc(t: ^testing.T, h: ^query.Heap, q: string, inp: query.Value, want: tape.Place, loc := #caller_location) {
	res := run_eval_src(t, q, h, inp)
	defer release_result(h, &res)
	buf: [128]u8
	expected := fmt.bprintf(buf[:], `{{"byte":%d,"line":%d,"col":%d}}`, want.byte, want.line, want.col)
	expect_json_values(t, h, &res, {expected}, loc = loc)
}

@(test)
decoded_provenance_fast_path_and_json_escapes :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Plain unescaped JSON string takes zero-allocation fast path (`spans == nil`).
	{
		src := `{"plain":"a=1 b=22"}`
		doc, err := json.build(transmute([]u8)src, .Json, {}, context.allocator)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)
		inp, _ := query.document_value(&h, doc, owned = false)
		defer query.release(&h, inp)
		fld, _ := query.member(&h, inp, "plain")
		defer query.release(&h, fld)

		parsed := parse_with_provenance(t, &h, fld, `%skip := [ \t\r\n]+; doc <- @[ { k: [a-z]+, '=', v: [0-9]+ :int }+ ] !.`, expect_spans = false)
		defer query.release(&h, parsed)

		e1, _ := query.element(&h, parsed, 1)
		defer query.release(&h, e1)
		v1, _ := query.member(&h, e1, "v")
		defer query.release(&h, v1)
		pl, ok := query.value_place(&h, v1)
		testing.expect(t, ok)
		expect_place_eq(t, pl, expected_place_of(t, src, "22"), "plain JSON fast path")
	}

	// 2. JSON string with `\n`, `\t`, `\"`, `\u00E9`, and surrogate pair `\uD83D\uDE00`.
	{
		src := `{"s":"a=1\nb=22\tc=\"hi\"\u00E9\uD83D\uDE00d=99"}`
		doc, err := json.build(transmute([]u8)src, .Json, {}, context.allocator)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)
		inp, _ := query.document_value(&h, doc, owned = false)
		defer query.release(&h, inp)
		fld, _ := query.member(&h, inp, "s")
		defer query.release(&h, fld)

		parsed := parse_with_provenance(t, &h, fld, `doc <- { a: 'a=1', '\n', b: 'b=22', '\t', c: 'c="hi"', 'é😀', d: 'd=99' } !.`, expect_spans = true)
		defer query.release(&h, parsed)

		for pair in ([4][2]string{{"a", "a=1"}, {"b", "b=22"}, {"c", `c=\"hi\"`}, {"d", "d=99"}}) {
			mv, _ := query.member(&h, parsed, pair[0])
			defer query.release(&h, mv)
			pl, ok := query.value_place(&h, mv)
			testing.expect(t, ok)
			expect_place_eq(t, pl, expected_place_of(t, src, pair[1]), pair[0])
		}

		// End-to-end `match ~peg{}` and `search(..., ~peg{})` & `search(..., ~r//)` on the same JSON string.
		want_b := expected_place_of(t, src, "22")
		want_d := expected_place_of(t, src, "99")
		expect_loc_json(t, &h, `match input.s { ~peg{ r <- 'a=1\nb=' { num: [0-9]+ :int } .* } -> { byte: loc(num).offset, line: loc(num).line, col: loc(num).column }, _ -> null }`, inp, want_b)
		expect_loc_json(t, &h, `let m = first(search(input.s, ~peg{ p <- { k: 'd', '=', v: [0-9]+ :int } })); { byte: loc(m.value.v).offset, line: loc(m.value.v).line, col: loc(m.value.v).column }`, inp, want_d)
		expect_loc_json(t, &h, `let m = first(search(input.s, ~r/d=99/)); { byte: m.loc.offset, line: m.loc.line, col: m.loc.column }`, inp, expected_place_of(t, src, "d=99"))
	}

	// 3. JSON5 line continuation (`\\\n`) and `\xHH`.
	{
		src := "{\n  s: 'hello \\\n  world \\x21 end'\n}\n"
		doc, err := json.build(transmute([]u8)src, .Json5, {}, context.allocator)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)
		inp, _ := query.document_value(&h, doc, owned = false)
		defer query.release(&h, inp)

		expect_loc_json(t, &h, `let m = first(search(input.s, ~r/world/)); { byte: m.loc.offset, line: m.loc.line, col: m.loc.column }`, inp, expected_place_of(t, src, "world"))
		expect_loc_json(t, &h, `let m = first(search(input.s, ~r/end/)); { byte: m.loc.offset, line: m.loc.line, col: m.loc.column }`, inp, expected_place_of(t, src, "end"))
	}
}

@(test)
decoded_provenance_yaml_block_folded_and_quoted :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. YAML `|` ConfigMap block scalar: `proxy_pass` MUST report exact line 7, col 7 (not shifted col 3!),
	//    and exact byte offset of `proxy_pass` in `cm_yaml`.
	{
		cm_yaml := "apiVersion: v1\nkind: ConfigMap\ndata:\n  nginx.conf: |\n    server {\n      listen 80;\n      proxy_pass http://insecure;\n    }\n"
		doc, yerr := yaml.build(transmute([]u8)cm_yaml, .Yaml_1_2, {}, context.allocator)
		testing.expect_value(t, yerr, nil)
		defer tape.destroy_document(&doc)

		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)
		inp, _ := query.document_value(&h, doc, owned = false)
		defer query.release(&h, inp)
		data_v, _ := query.member(&h, inp, "data")
		defer query.release(&h, data_v)
		conf_v, _ := query.member(&h, data_v, "nginx.conf")
		defer query.release(&h, conf_v)

		parsed := parse_with_provenance(t, &h, conf_v, `
			%skip     := ([ \t\r\n] / '#' [^\n]*)+
			file      <- @[ stmt* ] !.
			stmt      <- block / directive
			block     <- { kind = 'block', name: ident, args: @[ arg* ], '{' body: @[ stmt* ] '}' }
			directive <- { kind = 'directive', name: ident, args: @[ arg+ ] ';' }
			ident     := [a-zA-Z_][a-zA-Z0-9_-]*
			arg       := [^\s;{}#"]+
		`, expect_spans = true)
		defer query.release(&h, parsed)

		srv, _ := query.element(&h, parsed, 0)
		defer query.release(&h, srv)
		body, _ := query.member(&h, srv, "body")
		defer query.release(&h, body)
		d0, _ := query.element(&h, body, 0)
		defer query.release(&h, d0)
		d1, _ := query.element(&h, body, 1)
		defer query.release(&h, d1)
		args1, _ := query.member(&h, d1, "args")
		defer query.release(&h, args1)
		url_v, _ := query.element(&h, args1, 0)
		defer query.release(&h, url_v)

		p_srv, _ := query.value_place(&h, srv)
		p_d0, _ := query.value_place(&h, d0)
		p_d1, _ := query.value_place(&h, d1)
		p_url, _ := query.value_place(&h, url_v)
		expect_place_eq(t, p_srv, expected_place_of(t, cm_yaml, "server {"), "yaml | server")
		expect_place_eq(t, p_d0, expected_place_of(t, cm_yaml, "listen 80;"), "yaml | listen")
		expect_place_eq(t, p_d1, expected_place_of(t, cm_yaml, "proxy_pass"), "yaml | proxy_pass (line 7, col 7)")
		expect_place_eq(t, p_url, expected_place_of(t, cm_yaml, "http://insecure"), "yaml | url")
		testing.expect_value(t, p_d1.line, u64(7))
		testing.expect_value(t, p_d1.col, u64(7))

		// `search(input.data['nginx.conf'], ~peg{...})` projects BOTH `m.loc` AND subnodes `loc(m.value.url)`!
		want_pp := expected_place_of(t, cm_yaml, "proxy_pass")
		want_url := expected_place_of(t, cm_yaml, "http://insecure")
		expect_loc_json(t, &h, `let m = first(search(input.data['nginx.conf'], ~peg{ d <- { kw: 'proxy_pass', ' ', url: [^\s;]+ } })); { byte: m.loc.offset, line: m.loc.line, col: m.loc.column }`, inp, want_pp)
		expect_loc_json(t, &h, `let m = first(search(input.data['nginx.conf'], ~peg{ d <- { kw: 'proxy_pass', ' ', url: [^\s;]+ } })); { byte: loc(m.value.url).offset, line: loc(m.value.url).line, col: loc(m.value.url).column }`, inp, want_url)
		expect_loc_json(t, &h, `let m = first(search(input.data['nginx.conf'], ~r/http:\/\/insecure/)); { byte: m.loc.offset, line: m.loc.line, col: m.loc.column }`, inp, want_url)
	}

	// 2. YAML `|` with explicit indentation indicator `|2` and leading blank line.
	{
		src := "cfg: |2\n\n    alpha\n      beta\n"
		doc, yerr := yaml.build(transmute([]u8)src, .Yaml_1_2, {}, context.allocator)
		testing.expect_value(t, yerr, nil)
		defer tape.destroy_document(&doc)

		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)
		inp, _ := query.document_value(&h, doc, owned = false)
		defer query.release(&h, inp)

		expect_loc_json(t, &h, `let m = first(search(input.cfg, ~r/alpha/)); { byte: m.loc.offset, line: m.loc.line, col: m.loc.column }`, inp, expected_place_of(t, src, "alpha"))
		expect_loc_json(t, &h, `let m = first(search(input.cfg, ~r/beta/)); { byte: m.loc.offset, line: m.loc.line, col: m.loc.column }`, inp, expected_place_of(t, src, "beta"))
	}

	// 3. YAML `>` folded block scalar (folded lines, blank paragraph break, more-indented preserved line).
	{
		src := "desc: >\n  hello\n  world\n\n  para2\n    indented\n  tail\n"
		doc, yerr := yaml.build(transmute([]u8)src, .Yaml_1_2, {}, context.allocator)
		testing.expect_value(t, yerr, nil)
		defer tape.destroy_document(&doc)

		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)
		inp, _ := query.document_value(&h, doc, owned = false)
		defer query.release(&h, inp)
		fld, _ := query.member(&h, inp, "desc")
		defer query.release(&h, fld)

		parsed := parse_with_provenance(t, &h, fld, `%skip := [ \t\r\n]+; doc <- @[ word+ ] !.; word := [a-z0-9]+`, expect_spans = true)
		defer query.release(&h, parsed)

		words := [5]string{"hello", "world", "para2", "indented", "tail"}
		for w, i in words {
			el, _ := query.element(&h, parsed, i)
			defer query.release(&h, el)
			pl, ok := query.value_place(&h, el)
			testing.expect(t, ok)
			expect_place_eq(t, pl, expected_place_of(t, src, w), w)
		}
		expect_loc_json(t, &h, `let m = first(search(input.desc, ~r/world/)); { byte: m.loc.offset, line: m.loc.line, col: m.loc.column }`, inp, expected_place_of(t, src, "world"))
		expect_loc_json(t, &h, `let m = first(search(input.desc, ~r/indented/)); { byte: m.loc.offset, line: m.loc.line, col: m.loc.column }`, inp, expected_place_of(t, src, "indented"))
	}

	// 4. YAML double-quoted `\n`, multiline folded double-quoted + escaped `\\\n`, single-quoted `''`.
	{
		src := "dq: \"a=1\\nb=22\"\nml: \"first\\\n  second\n  third\"\nsq: 'it''s ok'\n"
		doc, yerr := yaml.build(transmute([]u8)src, .Yaml_1_2, {}, context.allocator)
		testing.expect_value(t, yerr, nil)
		defer tape.destroy_document(&doc)

		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)
		inp, _ := query.document_value(&h, doc, owned = false)
		defer query.release(&h, inp)

		expect_loc_json(t, &h, `let m = first(search(input.dq, ~peg{ p <- { k: 'b', '=', v: [0-9]+ :int } })); { byte: loc(m.value.v).offset, line: loc(m.value.v).line, col: loc(m.value.v).column }`, inp, expected_place_of(t, src, "22"))
		expect_loc_json(t, &h, `let m = first(search(input.ml, ~r/second/)); { byte: m.loc.offset, line: m.loc.line, col: m.loc.column }`, inp, expected_place_of(t, src, "second"))
		expect_loc_json(t, &h, `let m = first(search(input.ml, ~r/third/)); { byte: m.loc.offset, line: m.loc.line, col: m.loc.column }`, inp, expected_place_of(t, src, "third"))
		expect_loc_json(t, &h, `let m = first(search(input.sq, ~r/ok/)); { byte: m.loc.offset, line: m.loc.line, col: m.loc.column }`, inp, expected_place_of(t, src, "ok"))
	}
}

@(test)
decoded_provenance_toml_xml_html_and_chained :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. TOML `"""..."""` with leading newline, `\` line-ending backslash, and `\n` / `\u00E9` escapes.
	{
		src := "cfg = \"\"\"\nfirst = 1 \\\n  second = 22\nthird = \"a\\nb\\u00E9z\"\n\"\"\"\n"
		doc, terr := toml.build(transmute([]u8)src, .Toml_1_1, {}, context.allocator)
		testing.expect_value(t, terr, nil)
		defer tape.destroy_document(&doc)

		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)
		inp, _ := query.document_value(&h, doc, owned = false)
		defer query.release(&h, inp)
		fld, _ := query.member(&h, inp, "cfg")
		defer query.release(&h, fld)

		parsed := parse_with_provenance(t, &h, fld, `%skip := [ \t\r\n]+; doc <- { a: 'first = 1', b: 'second = 22', c: 'third = "a', d: 'béz"' }`, expect_spans = true)
		defer query.release(&h, parsed)

		pb, _ := query.member(&h, parsed, "b")
		defer query.release(&h, pb)
		pl_b, ok_b := query.value_place(&h, pb)
		testing.expect(t, ok_b)
		expect_place_eq(t, pl_b, expected_place_of(t, src, "second = 22"), "toml line-continuation")

		expect_loc_json(t, &h, `let m = first(search(input.cfg, ~r/second = 22/)); { byte: m.loc.offset, line: m.loc.line, col: m.loc.column }`, inp, expected_place_of(t, src, "second = 22"))
		expect_loc_json(t, &h, `let m = first(search(input.cfg, ~r/z"/)); { byte: m.loc.offset, line: m.loc.line, col: m.loc.column }`, inp, expected_place_of(t, src, `z"`))
	}

	// 2. XML text nodes with `&amp;`, `&#10;`, `<![CDATA[...]]>`, inline `<!--comment-->`, AND attributes (`.&expr`).
	{
		src := "<root>\n  <msg>a &amp; b&#10;c &lt; d</msg>\n  <cd>pre <![CDATA[line1\n  target=42]]> post</cd>\n  <item expr=\"x &amp; y&#10;z\"/>\n</root>\n"
		doc, xerr := xml.build(transmute([]u8)src, .Xml, {}, context.allocator)
		testing.expect_value(t, xerr, nil)
		defer tape.destroy_document(&doc)

		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)
		inp, _ := query.document_value(&h, doc, owned = false)
		defer query.release(&h, inp)

		// Entities (`&amp;`, `&#10;`, `&lt;`): `c` and `d` stay on XML line 2 at exact columns!
		expect_loc_json(t, &h, `let m = first(search(input.root.msg, ~r/c < d/)); { byte: m.loc.offset, line: m.loc.line, col: m.loc.column }`, inp, expected_place_of(t, src, "c &lt; d"))
		expect_loc_json(t, &h, `let m = first(search(input.root.msg, ~peg{ p <- { k: 'c', ' < ', v: 'd' } })); { byte: loc(m.value.v).offset, line: loc(m.value.v).line, col: loc(m.value.v).column }`, inp, expected_place_of(t, src, "d</msg>"))

		// CDATA multiline + text after `]]>`: `target=42` on line 4 col 3, `post` on line 4 col 16!
		expect_loc_json(t, &h, `let m = first(search(input.root.cd, ~peg{ p <- { k: 'target', '=', v: [0-9]+ :int } })); { byte: loc(m.value.v).offset, line: loc(m.value.v).line, col: loc(m.value.v).column }`, inp, expected_place_of(t, src, "42]]>"))
		expect_loc_json(t, &h, `let m = first(search(input.root.cd, ~r/post/)); { byte: m.loc.offset, line: m.loc.line, col: m.loc.column }`, inp, expected_place_of(t, src, "post"))

		// XML attribute `.&expr` with `&amp;` and `&#10;`: `z` stays on line 5 at exact column!
		expect_loc_json(t, &h, `let m = first(search(input.root.item.&expr, ~r/z/)); { byte: m.loc.offset, line: m.loc.line, col: m.loc.column }`, inp, expected_place_of(t, src, `z"`))
	}

	// 3. HTML `<title>` entity (RCDATA), multi-piece `<p>` across `<!--comment-->`, and `<a href>` attribute entity.
	{
		src := "<!doctype html>\n<html><head><title>Foo &amp; Bar</title></head>\n<body><p>alpha<!--skip-->beta &amp; gamma</p><a href=\"/s?a=1&amp;b=2\">link</a></body></html>\n"
		doc, herr := html.build(transmute([]u8)src, .Html, {}, context.allocator)
		testing.expect_value(t, herr, nil)
		defer tape.destroy_document(&doc)

		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)
		inp, _ := query.document_value(&h, doc, owned = false)
		defer query.release(&h, inp)

		expect_loc_json(t, &h, `let m = first(search(input.html.head.title, ~r/Bar/)); { byte: m.loc.offset, line: m.loc.line, col: m.loc.column }`, inp, expected_place_of(t, src, "Bar"))
		expect_loc_json(t, &h, `let m = first(search(input.html.body.p, ~r/gamma/)); { byte: m.loc.offset, line: m.loc.line, col: m.loc.column }`, inp, expected_place_of(t, src, "gamma"))
		expect_loc_json(t, &h, `let m = first(search(input.html.body.a.&href, ~r/b=2/)); { byte: m.loc.offset, line: m.loc.line, col: m.loc.column }`, inp, expected_place_of(t, src, "b=2"))
	}

	// 4. Chained `parse(parse(v, g1), g2)` and `search(raw(matched), g2)` over a YAML `|` block scalar!
	{
		src := "doc: |\n  section:\n    key = 789\n"
		doc, yerr := yaml.build(transmute([]u8)src, .Yaml_1_2, {}, context.allocator)
		testing.expect_value(t, yerr, nil)
		defer tape.destroy_document(&doc)

		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)
		inp, _ := query.document_value(&h, doc, owned = false)
		defer query.release(&h, inp)
		fld, _ := query.member(&h, inp, "doc")
		defer query.release(&h, fld)

		p1 := parse_with_provenance(t, &h, fld, `outer <- 'section:\n' { inner: [^\n]+ } '\n'? !.`, expect_spans = true)
		defer query.release(&h, p1)
		inner_v, _ := query.member(&h, p1, "inner")
		defer query.release(&h, inner_v)

		p2 := parse_with_provenance(t, &h, inner_v, `%skip := [ \t]+; kv <- { k: [a-z]+, '=', v: [0-9]+ :int } !.`, expect_spans = true)
		defer query.release(&h, p2)
		v_node, _ := query.member(&h, p2, "v")
		defer query.release(&h, v_node)
		pl, ok := query.value_place(&h, v_node)
		testing.expect(t, ok)
		expect_place_eq(t, pl, expected_place_of(t, src, "789"), "chained parse(parse(yaml_block))")

		// End-to-end chained `match` inside `match` AND `search(raw(first(search(...)).value), ...)`!
		want_789 := expected_place_of(t, src, "789")
		expect_loc_json(t, &h, `match input.doc { ~peg{ o <- 'section:\n' { inner: [^\n]+ } '\n'? !. } -> match inner { ~peg{ %skip := [ \t]+; kv <- { k: [a-z]+, '=', v: [0-9]+ :int } !. } -> { byte: loc(v).offset, line: loc(v).line, col: loc(v).column }, _ -> null }, _ -> null }`, inp, want_789)
		expect_loc_json(t, &h, `let m1 = first(search(input.doc, ~peg{ o <- 'section:\n' [^\n]+ })); let m2 = first(search(raw(m1.value), ~peg{ kv <- { k: 'key', ' = ', v: [0-9]+ :int } })); { byte: loc(m2.value.v).offset, line: loc(m2.value.v).line, col: loc(m2.value.v).column }`, inp, want_789)
	}
}
