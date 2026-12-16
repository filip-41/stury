package xpath_test

import "core:strings"
import "core:testing"
import "stury:formats/cbor"
import "stury:formats/html"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:lib/query"
import "stury:testkit"
import "stury:formats/xml"
import "stury:lang/xpath"

@(private = "file")
eval_xml :: proc(t: ^testing.T, xml_src: string, expr: string, opts := xpath.Eval_Options{}, copts := xpath.Compile_Options{}) -> [dynamic]string {
	doc, derr := xml.build(transmute([]u8)xml_src)
	testing.expectf(t, derr == nil, "xml.build failed: %v", derr)
	if derr != nil { return nil }
	defer xml.destroy(&doc)

	prog, cerr := xpath.compile(expr, copts)
	testing.expectf(t, cerr.kind == .None && prog != nil, "compile %q: %v", expr, cerr)
	defer xpath.destroy_program(prog)

	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)

	dv, dst := query.document_value(&h, doc, owned = false)
	testing.expect(t, dst == .Ok)
	defer query.release(&h, dv)

	d_block := (^query.Doc_Block)(dv.p) if dv.kind == .Node else nil

	Collect :: struct {
		h:   ^query.Heap,
		buf: [dynamic]u8,
		out: [dynamic]string,
	}
	col := Collect{h = &h}
	defer delete(col.buf)

	cb :: proc(data: rawptr, v: query.Value) -> bool {
		c := (^Collect)(data)
		defer query.release(c.h, v)
		clear(&c.buf)
		_ = query.write_json(c.h, &c.buf, v)
		append(&c.out, strings.clone(string(c.buf[:])))
		return true
	}

	end, msg := xpath.eval(prog, &h, &doc, d_block, tape.ROOT, cb, &col, opts)
	testing.expectf(t, end == .Done, "eval %q: end=%v msg=%q", expr, end, msg)
	return col.out
}

@(private = "file")
free_strs :: proc(xs: ^[dynamic]string) {
	for s in xs {
		delete(s)
	}
	delete(xs^)
}

@(private = "file")
expect_single :: proc(t: ^testing.T, xml_src: string, expr: string, want: string, opts := xpath.Eval_Options{}, copts := xpath.Compile_Options{}) {
	out := eval_xml(t, xml_src, expr, opts, copts)
	defer free_strs(&out)
	testing.expectf(t, len(out) == 1 && out[0] == want, "%q: got %v want [%s]", expr, out[:], want)
}

@(private = "file")
expect_list :: proc(t: ^testing.T, xml_src: string, expr: string, want: []string, opts := xpath.Eval_Options{}, copts := xpath.Compile_Options{}) {
	out := eval_xml(t, xml_src, expr, opts, copts)
	defer free_strs(&out)
	testing.expectf(t, len(out) == len(want), "%q: len got %d (%v) want %d (%v)", expr, len(out), out[:], len(want), want)
	for i in 0 ..< min(len(out), len(want)) {
		testing.expectf(t, out[i] == want[i], "%q[%d]: got %q want %q", expr, i, out[i], want[i])
	}
}

@(test)
xpath_all_13_axes_and_reverse_predicates :: proc(t: ^testing.T) {
	testkit.deadline(t)

	doc := `<root xmlns:ns="http://example.com/ns" id="r">` +
		`<a id="a1"><x id="x1">1</x><x id="x2">2</x></a>` +
		`<b id="b1" k="v"><y id="y1">3</y></b>` +
		`<c id="c1"><z id="z1">4</z><z id="z2">5</z></c>` +
		`</root>`

	// child, attribute, self, parent
	expect_list(t, doc, `/root/child::*/@id`, {`"a1"`, `"b1"`, `"c1"`})
	expect_list(t, doc, `/root/b/self::b/@id`, {`"b1"`})
	expect_list(t, doc, `//y/parent::*/@id`, {`"b1"`})
	expect_list(t, doc, `/root/b/attribute::k`, {`"v"`})

	// descendant & descendant-or-self
	expect_list(t, doc, `/root/a/descendant::*/@id`, {`"x1"`, `"x2"`})
	expect_list(t, doc, `/root/a/descendant-or-self::*/@id`, {`"a1"`, `"x1"`, `"x2"`})

	// ancestor & ancestor-or-self (reverse axis proximity position!)
	expect_list(t, doc, `//y/ancestor::*/@id`, {`"r"`, `"b1"`})
	expect_single(t, doc, `//y/ancestor::*[1]/@id`, `"b1"`)
	expect_single(t, doc, `//y/ancestor::*[2]/@id`, `"r"`)
	expect_single(t, doc, `//y/ancestor-or-self::*[1]/@id`, `"y1"`)
	expect_single(t, doc, `//y/ancestor-or-self::*[2]/@id`, `"b1"`)
	// FilterExpr `(//y/ancestor::*)[1]` uses forward document order!
	expect_single(t, doc, `(//y/ancestor::*)[1]/@id`, `"r"`)

	// following-sibling & preceding-sibling (reverse axis proximity!)
	expect_list(t, doc, `/root/a/following-sibling::*/@id`, {`"b1"`, `"c1"`})
	expect_single(t, doc, `/root/c/preceding-sibling::*[1]/@id`, `"b1"`)
	expect_single(t, doc, `/root/c/preceding-sibling::*[2]/@id`, `"a1"`)
	expect_single(t, doc, `(/root/c/preceding-sibling::*)[1]/@id`, `"a1"`)

	// following & preceding (reverse axis proximity!)
	expect_list(t, doc, `//x[@id='x2']/following::*/@id`, {`"b1"`, `"y1"`, `"c1"`, `"z1"`, `"z2"`})
	expect_single(t, doc, `//y/preceding::*[1]/@id`, `"x2"`)
	expect_single(t, doc, `//y/preceding::*[2]/@id`, `"x1"`)
	expect_single(t, doc, `//y/preceding::*[3]/@id`, `"a1"`)
	expect_list(t, doc, `//y/preceding::*/@id`, {`"a1"`, `"x1"`, `"x2"`})

	// namespace axis (includes `xml` + `ns`)
	expect_single(t, doc, `count(/root/namespace::*)`, `2`)
	expect_single(t, doc, `string(/root/namespace::ns)`, `"http://example.com/ns"`)
	expect_single(t, doc, `string(/root/namespace::xml)`, `"http://www.w3.org/XML/1998/namespace"`)
	// xmlns:ns must NOT appear on attribute:: axis!
	expect_list(t, doc, `/root/@*`, {`"r"`})
}

@(test)
xpath_all_27_core_functions :: proc(t: ^testing.T) {
	testkit.deadline(t)

	doc := `<!DOCTYPE lib [<!ATTLIST book id ID #IMPLIED>]>` +
		`<lib xml:lang="en-US">` +
		`<book id="b1" xml:lang="fr"><title>  Alpha   Beta  </title><price>10.5</price></book>` +
		`<book id="b2"><title>Café</title><price>20</price></book>` +
		`<book id="b3"><title>Gamma</title><price>30</price></book>` +
		`</lib>`

	// Node-set functions: last, position, count, id, local-name, namespace-uri, name
	expect_single(t, doc, `count(//book)`, `3`)
	expect_single(t, doc, `//book[position() = 2]/@id`, `"b2"`)
	expect_single(t, doc, `//book[last()]/@id`, `"b3"`)
	expect_list(t, doc, `id('b3 b1')/@id`, {`"b1"`, `"b3"`})
	expect_single(t, doc, `local-name(/lib/book[1])`, `"book"`)
	expect_single(t, doc, `name(/lib/book[1])`, `"book"`)
	expect_single(t, doc, `namespace-uri(/lib/book[1])`, `""`)

	// String functions: string, concat, starts-with, contains, substring-before, substring-after,
	// substring, string-length, normalize-space, translate
	expect_single(t, doc, `string(//book[2]/title)`, `"Café"`)
	expect_single(t, doc, `concat('a', '-', 'b', '-', 3)`, `"a-b-3"`)
	expect_single(t, doc, `starts-with('hello world', 'hello')`, `true`)
	expect_single(t, doc, `contains('hello world', 'lo wo')`, `true`)
	expect_single(t, doc, `substring-before('1999/04/01', '/')`, `"1999"`)
	expect_single(t, doc, `substring-after('1999/04/01', '/')`, `"04/01"`)
	expect_single(t, doc, `substring('12345', 2, 3)`, `"234"`)
	expect_single(t, doc, `substring('12345', 1.5, 2.6)`, `"234"`)
	expect_single(t, doc, `substring('12345', 0, 3)`, `"12"`)
	expect_single(t, doc, `substring('12345', 0 div 0, 3)`, `""`)
	expect_single(t, doc, `substring('12345', -42, 1 div 0)`, `"12345"`)
	expect_single(t, doc, `substring('12345', -1 div 0, 1 div 0)`, `""`)
	expect_single(t, doc, `substring('Café!', 4, 2)`, `"é!"`)
	expect_single(t, doc, `string-length('Café')`, `4`)
	expect_single(t, doc, `normalize-space(//book[1]/title)`, `"Alpha Beta"`)
	expect_single(t, doc, `translate('--aaa--', 'abc-', 'ABC')`, `"AAA"`)
	expect_single(t, doc, `translate('bar', 'abc', 'ABC')`, `"BAr"`)

	// Boolean functions: boolean, not, true, false, lang
	expect_single(t, doc, `boolean(//book)`, `true`)
	expect_single(t, doc, `boolean(//missing)`, `false`)
	expect_single(t, doc, `not(false())`, `true`)
	expect_single(t, doc, `true() and not(false())`, `true`)
	expect_single(t, doc, `//book[1]/title[lang('fr')]/../@id`, `"b1"`)
	expect_single(t, doc, `//book[2]/title[lang('en')]/../@id`, `"b2"`)
	expect_single(t, doc, `//book[2]/title[lang('EN-us')]/../@id`, `"b2"`)

	// Number functions: number, sum, floor, ceiling, round
	expect_single(t, doc, `number(' 42.5 ')`, `42.5`)
	expect_single(t, doc, `sum(//price)`, `60.5`)
	expect_single(t, doc, `floor(2.7)`, `2`)
	expect_single(t, doc, `floor(-2.2)`, `-3`)
	expect_single(t, doc, `ceiling(2.1)`, `3`)
	expect_single(t, doc, `ceiling(-2.7)`, `-2`)
	expect_single(t, doc, `round(2.5)`, `3`)
	expect_single(t, doc, `round(-1.5)`, `-1`)
	expect_single(t, doc, `string(round(-0.5))`, `"0"`)
}

@(test)
xpath_comparisons_union_lex_and_namespaces :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Existential comparisons & union `|` dedup
	doc := `<root><item><tag>a</tag><tag>b</tag><v>10</v></item><item><tag>c</tag><v>30</v></item></root>`
	expect_single(t, doc, `count(//item[tag = 'b'])`, `1`)
	expect_single(t, doc, `count(//item[tag != 'a'])`, `2`) // first item has tag 'b' != 'a'!
	expect_single(t, doc, `count(//item[v > 15])`, `1`)
	expect_single(t, doc, `count(//item[1] | //item[2] | //item[1])`, `2`)
	expect_single(t, doc, `//item/tag = 'c'`, `true`)
	expect_single(t, doc, `(//missing) = false()`, `true`)
	expect_single(t, doc, `(//item) = true()`, `true`)

	// XPath 1.0 §3.7 lexical disambiguation (`*`, `and`, `or`, `div`, `mod` as names vs operators)
	lex_doc := `<root><and>6</and><div>2</div><mod>4</mod></root>`
	expect_single(t, lex_doc, `/root/and div /root/div`, `3`)
	expect_single(t, lex_doc, `/root/and mod /root/mod`, `2`)
	expect_single(t, lex_doc, `/root/*[1] * /root/*[2]`, `12`)
	expect_single(t, lex_doc, `boolean(/root/and and /root/div)`, `true`)

	// Namespace bindings, default namespace, prefix:*, and unprefixed attributes
	ns_doc := `<x:feed xmlns:x="urn:feed" xmlns="urn:def"><entry x:id="1" plain="ok"><x:title>Hi</x:title></entry></x:feed>`
	ns := [?]xpath.Ns_Binding{
		{prefix = "f", uri = "urn:feed"},
		{prefix = "d", uri = "urn:def"},
	}
	expect_single(t, ns_doc, `/f:feed/d:entry/f:title/text()`, `"Hi"`, {namespaces = ns[:]})
	expect_single(t, ns_doc, `count(/f:feed/d:entry/f:*)`, `1`, {namespaces = ns[:]})
	expect_single(t, ns_doc, `/f:feed/d:entry/@f:id`, `"1"`, {namespaces = ns[:]})
	expect_single(t, ns_doc, `/f:feed/d:entry/@plain`, `"ok"`, {namespaces = ns[:]})
	expect_single(t, ns_doc, `namespace-uri(/f:feed/d:entry)`, `"urn:def"`, {namespaces = ns[:]})
	expect_single(t, ns_doc, `local-name(/f:feed/d:entry/f:title)`, `"title"`, {namespaces = ns[:]})

	// Comments, PIs, and mixed text
	misc_doc := `<?pi-a hello?><r><!--c1-->pre<b>mid</b>post<?pi-b data?></r>`
	expect_single(t, misc_doc, `/processing-instruction('pi-a')`, `"hello"`)
	expect_single(t, misc_doc, `//processing-instruction('pi-b')`, `"data"`)
	expect_single(t, misc_doc, `//comment()`, `"c1"`)
	expect_list(t, misc_doc, `/r/text()`, {`"pre"`, `"post"`})
	expect_single(t, misc_doc, `string(/r)`, `"premidpost"`)
}

@(test)
xpath_html_fold_budget_cancel_and_errors :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// HTML case-folding via `.Fold_Css`
	hsrc := `<HTML><BODY><DIV CLASS="Main"><A HREF="/x">Go</A></DIV></BODY></HTML>`
	hdoc, herr := html.build(transmute([]u8)hsrc)
	testing.expect(t, herr == nil)
	defer html.destroy(&hdoc)

	prog, cerr := xpath.compile(`//div[@class='Main']/a/@href`)
	testing.expect(t, cerr.kind == .None)
	defer xpath.destroy_program(prog)

	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)
	dv, dst := query.document_value(&h, hdoc, owned = false)
	testing.expect(t, dst == .Ok)
	defer query.release(&h, dv)

	got := ""
	cb :: proc(data: rawptr, v: query.Value) -> bool {
		p := (^struct{h: ^query.Heap, s: ^string})(data)
		p.s^ = strings.clone(query.text_of(v))
		query.release(p.h, v)
		return true
	}
	ctx := struct{h: ^query.Heap, s: ^string}{&h, &got}
	end, _ := xpath.eval(prog, &h, &hdoc, (^query.Doc_Block)(dv.p), tape.ROOT, cb, &ctx)
	defer delete(got)
	testing.expect_value(t, end, xpath.Eval_End.Done)
	testing.expect_value(t, got, "/x")

	// Budget steps exceeded
	end_steps, _ := xpath.eval(prog, &h, &hdoc, (^query.Doc_Block)(dv.p), tape.ROOT, nil, nil, {budget = {steps = 2}})
	testing.expect_value(t, end_steps, xpath.Eval_End.Exceeded)

	// Cancellation flag
	cancel: u32 = 1
	end_cancel, _ := xpath.eval(prog, &h, &hdoc, (^query.Doc_Block)(dv.p), tape.ROOT, nil, nil, {cancel = &cancel})
	testing.expect_value(t, end_cancel, xpath.Eval_End.Stopped)

	// Compile errors
	bad := [?]struct{expr: string, kind: xpath.Compile_Error_Kind}{
		{"", .Syntax},
		{"unknown-fn()", .Semantic},
		{"count()", .Semantic},
		{"count(1, 2)", .Semantic},
		{"badaxis::*", .Syntax},
		{"//a[1", .Syntax},
		{"'unterminated", .Syntax},
	}
	for b in bad {
		p, e := xpath.compile(b.expr)
		if p != nil { xpath.destroy_program(p) }
		testing.expectf(t, e.kind == b.kind, "%q: got %v want %v", b.expr, e.kind, b.kind)
	}
}

@(test)
xpath_depth_cbor_embed_and_ieee754_edges :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Iterative tree build handles deep documents without stack overflow, and depth budget returns `.Exceeded` (no silent truncation).
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	DEEP :: 5000
	for _ in 0 ..< DEEP { strings.write_string(&b, "<a>") }
	for _ in 0 ..< DEEP { strings.write_string(&b, "</a>") }
	deep_doc, derr := xml.build(transmute([]u8)strings.to_string(b))
	testing.expect(t, derr == nil)
	defer xml.destroy(&deep_doc)

	p_cnt, cerr := xpath.compile(`count(//a)`)
	testing.expect(t, cerr.kind == .None)
	defer xpath.destroy_program(p_cnt)

	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)

	got_cnt := i64(0)
	cb_i64 :: proc(data: rawptr, v: query.Value) -> bool {
		p := (^struct{h: ^query.Heap, n: ^i64})(data)
		p.n^ = i64(query.as_f64(v))
		query.release(p.h, v)
		return true
	}
	cc := struct{h: ^query.Heap, n: ^i64}{&h, &got_cnt}
	end_deep, _ := xpath.eval(p_cnt, &h, &deep_doc, nil, tape.ROOT, cb_i64, &cc)
	testing.expect_value(t, end_deep, xpath.Eval_End.Done)
	testing.expect_value(t, got_cnt, i64(DEEP))

	end_depth_cap, _ := xpath.eval(p_cnt, &h, &deep_doc, nil, tape.ROOT, nil, nil, {budget = {depth = 10}})
	testing.expect_value(t, end_depth_cap, xpath.Eval_End.Exceeded)

	// 2. Binary format (CBOR) decodes booleans & numbers properly (not raw wire bytes).
	jdoc, jerr := json.build(transmute([]u8)string(`{"n":42,"ok":true,"no":false,"s":"hi"}`))
	testing.expect(t, jerr == nil)
	defer json.destroy(&jdoc)
	cbor_bytes, _, cwerr := cbor.write(&jdoc)
	testing.expect(t, cwerr == nil)
	defer delete(cbor_bytes)
	cdoc, cberr := cbor.build(cbor_bytes)
	testing.expect(t, cberr == nil)
	defer cbor.destroy(&cdoc)

	p_cbor, pcerr := xpath.compile(`//n = 42 and string(//ok) = 'true' and string(//no) = 'false' and //n + 8 = 50`)
	testing.expect(t, pcerr.kind == .None)
	defer xpath.destroy_program(p_cbor)
	got_bool := false
	cb_bool :: proc(data: rawptr, v: query.Value) -> bool {
		p := (^struct{h: ^query.Heap, b: ^bool})(data)
		p.b^ = query.type_of(v) == .True
		query.release(p.h, v)
		return true
	}
	bc := struct{h: ^query.Heap, b: ^bool}{&h, &got_bool}
	end_cbor, _ := xpath.eval(p_cbor, &h, &cdoc, nil, tape.ROOT, cb_bool, &bc)
	testing.expect_value(t, end_cbor, xpath.Eval_End.Done)
	testing.expect(t, got_bool)

	// 3. embed_provider populates `referenced_vars`, debits `steps_remaining` for internal steps,
	//    and `eval_var_ref` handles `.Node` and `.Big` variable values.
	prov := xpath.embed_provider()
	eres, eerr := prov.compile(nil, {src = `//book[@id = $id and price > $min]`, allocator = context.allocator})
	testing.expect(t, eerr.kind == .None && eres.handle != nil)
	defer {
		prov.destroy(nil, eres.handle, context.allocator)
		for v in eres.referenced_vars { delete(v) }
		delete(eres.referenced_vars)
	}
	testing.expect_value(t, len(eres.referenced_vars), 2)
	testing.expect_value(t, eres.referenced_vars[0], "id")
	testing.expect_value(t, eres.referenced_vars[1], "min")

	books_doc, bkerr := xml.build(transmute([]u8)string(`<lib><book id="b1"><price>25</price></book><book id="b2"><price>5</price></book></lib>`))
	testing.expect(t, bkerr == nil)
	defer xml.destroy(&books_doc)
	bdv, bdst := query.document_value(&h, books_doc, owned = false)
	testing.expect(t, bdst == .Ok)
	defer query.release(&h, bdv)

	vars_doc, vderr := json.build(transmute([]u8)string(`{"id":"b1","min":10}`))
	testing.expect(t, vderr == nil)
	defer json.destroy(&vars_doc)
	vdv, vdst := query.document_value(&h, vars_doc, owned = false)
	testing.expect(t, vdst == .Ok)
	defer query.release(&h, vdv)
	vd_block := (^query.Doc_Block)(vdv.p)
	id_idx, id_res := tape.member(tape.Reader{doc = &vars_doc}, tape.ROOT, "id")
	min_idx, min_res := tape.member(tape.Reader{doc = &vars_doc}, tape.ROOT, "min")
	testing.expect(t, id_res == .Found && min_res == .Found)
	id_node_v, _ := query.node_at(&h, vd_block, id_idx)
	min_node_v, _ := query.node_at(&h, vd_block, min_idx)
	defer query.release(&h, id_node_v)
	defer query.release(&h, min_node_v)

	steps_rem := u64(1000)
	emitted := 0
	evars := [?]query.Embed_Var{
		{name = "id", value = id_node_v},
		{name = "min", value = min_node_v},
	}
	cb_cnt :: proc(data: rawptr, v: query.Value) -> bool {
		p := (^struct{h: ^query.Heap, n: ^int})(data)
		p.n^ += 1
		query.release(p.h, v)
		return true
	}
	ec := struct{h: ^query.Heap, n: ^int}{&h, &emitted}
	eend := prov.run(nil, {
		handle          = eres.handle,
		h               = &h,
		input           = bdv,
		vars            = evars[:],
		steps_remaining = &steps_rem,
	}, cb_cnt, &ec)
	testing.expect_value(t, eend, query.Embed_End.Done)
	testing.expect_value(t, emitted, 1)
	testing.expectf(t, steps_rem < 995, "expected internal steps debited from steps_remaining, got %d", steps_rem)

	// 4. IEEE-754 `round()`, `string_to_number` & literal overflow, `processing-instruction('')`,
	//    unbound prefix on empty axis, `lang('')`, alternate XML ns prefix, `eval_nodes` cancel, `concat` >1024 args.
	expect_single(t, `<r/>`, `round(0.49999999999999994)`, `0`)
	expect_single(t, `<r/>`, `string(round(4503599627370497))`, `"4503599627370497"`)
	expect_single(t, `<r/>`, `string(round(-4503599627370497))`, `"-4503599627370497"`)
	expect_single(t, `<r/>`, `string(1 div round(-0.5))`, `"-Infinity"`)
	expect_single(t, `<r/>`, `1. + 2.`, `3`)

	zeros := strings.repeat("0", 310)
	defer delete(zeros)
	huge := strings.concatenate({"1", zeros})
	defer delete(huge)
	huge_expr := strings.concatenate({"string(number('", huge, "'))"})
	defer delete(huge_expr)
	expect_single(t, `<r/>`, huge_expr, `"Infinity"`)
	huge_lit := strings.concatenate({"string(", huge, ")"})
	defer delete(huge_lit)
	expect_single(t, `<r/>`, huge_lit, `"Infinity"`)

	expect_single(t, `<?pi data?><r/>`, `count(/processing-instruction())`, `1`)
	expect_single(t, `<?pi data?><r/>`, `count(/processing-instruction(''))`, `0`)
	expect_single(t, `<r xml:lang="-x"/>`, `count(/r[lang('')])`, `0`)
	expect_single(t, `<r xml:lang="en-US"/>`, `count(/r[lang('en')])`, `1`)

	// Node-set comparisons (=, !=, <, <=, >, >=) and nested `//a//a` dedup.
	cmp_doc := `<r><l>10</l><l>20</l><m>15</m><m>25</m></r>`
	expect_single(t, cmp_doc, `//l = //m`, `false`)
	expect_single(t, cmp_doc, `//l != //m`, `true`)
	expect_single(t, cmp_doc, `//l < //m`, `true`)
	expect_single(t, cmp_doc, `//l > //m`, `true`)
	expect_single(t, cmp_doc, `//m < 10`, `false`)
	expect_single(t, cmp_doc, `//l < '15'`, `true`)
	expect_single(t, `<a><a><a>x</a></a></a>`, `count(//a//a)`, `2`)

	// Unbound prefix fails even on empty axis.
	p_unb, uerr := xpath.compile(`/r/unbound:foo`)
	testing.expect(t, uerr.kind == .None)
	defer xpath.destroy_program(p_unb)
	empty_doc, _ := xml.build(transmute([]u8)string(`<r/>`))
	defer xml.destroy(&empty_doc)
	_, unb_end, _ := xpath.eval_nodes(p_unb, &empty_doc)
	testing.expect_value(t, unb_end, xpath.Eval_End.Failed)

	// `eval_nodes` honors pre-build `cancel`.
	cancel: u32 = 1
	_, can_end, _ := xpath.eval_nodes(p_cnt, &empty_doc, tape.ROOT, {cancel = &cancel})
	testing.expect_value(t, can_end, xpath.Eval_End.Stopped)

	// `concat()` accepts > 1024 arguments.
	cbuf := strings.builder_make()
	defer strings.builder_destroy(&cbuf)
	strings.write_string(&cbuf, "string-length(concat('a'")
	for _ in 0 ..< 1030 { strings.write_string(&cbuf, ",'a'") }
	strings.write_string(&cbuf, "))")
	expect_single(t, `<r/>`, strings.to_string(cbuf), `1031`)
}

@(test)
xpath_overlay_var_ref_decodes_escapes :: proc(t: ^testing.T) {
	testkit.deadline(t)

	xml_doc, xerr := xml.build(transmute([]u8)string(`<r/>`))
	testing.expect(t, xerr == nil)
	defer xml.destroy(&xml_doc)

	jdoc, jerr := json.build(transmute([]u8)string(`{"s":"a\nb\"c"}`))
	testing.expect(t, jerr == nil)
	defer json.destroy(&jdoc)

	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)

	ov_val, ov, ost := query.overlay_from_doc(&h, jdoc, doc_owned = false)
	testing.expect_value(t, ost, query.Status.Ok)
	defer query.release(&h, ov_val)

	// Node 2 is the escaped string value `"a\nb\"c"` in `{"s":"a\nb\"c"}`.
	val_node := tape.Node_Index(2)
	anc_h, herr := edit.handle_for_base(ov, val_node)
	testing.expect(t, herr == nil)
	ov_anc := query.Value{p = ov_val.p, n = anc_h.idx, kind = .Overlay}

	// Second overlay whose root is replaced with `.Base_Ref` pointing to the same escaped node.
	ov_val2, ov2, ost2 := query.overlay_from_doc(&h, jdoc, doc_owned = false)
	testing.expect_value(t, ost2, query.Status.Ok)
	defer query.release(&h, ov_val2)
	_, r2, ok2 := query.overlay_handle(ov_val2)
	testing.expect(t, ok2)
	testing.expect(t, edit.set(ov2, r2, edit.val_base_ref(val_node)) == nil)

	prog, cerr := xpath.compile(`concat($a, '|', $b)`)
	testing.expect(t, cerr.kind == .None && prog != nil)
	defer xpath.destroy_program(prog)

	Got :: struct {
		h: ^query.Heap,
		s: string,
	}
	got := Got{h = &h}
	cb :: proc(data: rawptr, v: query.Value) -> bool {
		g := (^Got)(data)
		defer query.release(g.h, v)
		g.s = strings.clone(query.text_of(v))
		return true
	}
	defer delete(got.s)

	vars := [?]xpath.Var_Binding{
		{name = "a", value = ov_anc},
		{name = "b", value = ov_val2},
	}
	end, msg := xpath.eval(prog, &h, &xml_doc, nil, tape.ROOT, cb, &got, {vars = vars[:]})
	testing.expectf(t, end == .Done, "end=%v msg=%q", end, msg)
	testing.expect_value(t, got.s, "a\nb\"c|a\nb\"c")
}

@(test)
xpath_number_string_whitespace_and_dtd_id :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// S3-25: number-to-string must not emit leading `+`.
	expect_single(t, `<r/>`, `string(1.5)`, `"1.5"`)
	expect_single(t, `<r/>`, `string(-1.5)`, `"-1.5"`)
	expect_single(t, `<r/>`, `concat("n=", 1.5)`, `"n=1.5"`)
	expect_single(t, `<r/>`, `string(0.25)`, `"0.25"`)

	// S3-26: inter-element whitespace recovery.
	expect_single(t, `<r><a>1</a> <b>2</b></r>`, `count(//text())`, `3`)
	expect_single(t, `<r><a>1</a> <b>2</b></r>`, `string(/r)`, `"1 2"`)
	expect_single(t, `<r> <a>1</a> </r>`, `count(//text())`, `3`)
	expect_single(t, `<r> <a>1</a> </r>`, `string(/r)`, `" 1 "`)
	expect_single(t, `<r><a>1</a><!-- c --> <b>2</b></r>`, `count(//text())`, `3`)
	expect_single(t, `<r><a>1</a><!-- c --> <b>2</b></r>`, `string(/r)`, `"1 2"`)
	expect_single(t, `<r><a>1</a> <!-- c --> <b>2</b></r>`, `string(/r)`, `"1  2"`)
	expect_single(t, "<r><a>1</a>\r\n<b>2</b></r>", `string(/r)`, "\"1\\n2\"")
	expect_single(t, `<r><item>1</item> <item><!-- c -->2</item></r>`, `string(/r)`, `"1 2"`)
	expect_single(t, `<r><item>1</item> <item><!-- c -->2</item></r>`, `count(//text())`, `3`)

	// S3-27: XML `id()` requires DTD `ID` typing or `xml:id`, never untyped `id`.
	expect_single(t, `<r><a id="x"/></r>`, `count(id('x'))`, `0`)
	expect_single(t, `<!DOCTYPE r [<!ATTLIST a custom ID #IMPLIED>]><r><a custom="x"/></r>`, `count(id('x'))`, `1`)
	expect_single(t, `<r><a xml:id="x"/></r>`, `count(id('x'))`, `1`)
}

@(test)
xpath_text_origin_provenance :: proc(t: ^testing.T) {
	testkit.deadline(t)

	xml_src := "<root>\n  <item>bolt</item>\n  <mix>hello <b>world</b></mix>\n</root>"
	doc, derr := xml.build(transmute([]u8)xml_src)
	testing.expect_value(t, derr, nil)
	defer xml.destroy(&doc)

	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)

	dv, dst := query.document_value(&h, doc, owned = false)
	testing.expect_value(t, dst, query.Status.Ok)
	defer query.release(&h, dv)
	d_block := (^query.Doc_Block)(dv.p)

	check_origin :: proc(t: ^testing.T, h: ^query.Heap, doc: ^tape.Document, d_block: ^query.Doc_Block, expr: string, want_segs: int, want_line: u64) {
		prog, cerr := xpath.compile(expr)
		testing.expectf(t, cerr.kind == .None && prog != nil, "compile %q: %v", expr, cerr)
		defer xpath.destroy_program(prog)

		Probe :: struct {
			h:     ^query.Heap,
			count: int,
			segs:  int,
			line:  u64,
		}
		probe := Probe{h = h}
		cb :: proc(data: rawptr, v: query.Value) -> bool {
			p := (^Probe)(data)
			defer query.release(p.h, v)
			np: tape.Node_Path
			defer tape.destroy_node_path(&np)
			ok, perr := query.value_origin_path(p.h, v, &np, count_siblings = true)
			if ok && perr == nil {
				p.segs = len(np.segs)
			}
			if pl, pok := query.value_place(p.h, v); pok {
				p.line = pl.line
			}
			p.count += 1
			return true
		}
		end, msg := xpath.eval(prog, h, doc, d_block, tape.ROOT, cb, &probe)
		testing.expectf(t, end == .Done, "%q: end=%v msg=%q", expr, end, msg)
		testing.expect_value(t, probe.count, 1)
		testing.expectf(t, probe.segs == want_segs, "%q: segs=%d want %d", expr, probe.segs, want_segs)
		testing.expectf(t, probe.line == want_line, "%q: line=%d want %d", expr, probe.line, want_line)
	}

	check_origin(t, &h, &doc, d_block, `//item/text()`, 2, 2)
	check_origin(t, &h, &doc, d_block, `//mix/text()`, 3, 3)
}
