package wasm_html_probe

import "core:time"
import "stury:formats/html"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import wu "stury:testkit/wasmutil"

@(private = "file")
Item :: struct {
	id:    string    `html:"id,required"`,
	title: string    `html:"title,required"`,
	at:    time.Time `html:"at"`,
	count: int       `html:"count"`,
}

@(private = "file")
Page :: struct {
	item: Item `html:"item,required"`,
}

// Freestanding WebAssembly runtime probe exercising `html` across `.Html` and `.Fragment`
// under both `tail-call` and `tail-call,simd128`. Returns 0 on pass or a non-zero code identifying the first failure.
@(export)
run :: proc "c" () -> i32 {
	return wu.run_probe(run_all)
}

@(private = "file")
run_all :: proc() -> i32 {
	if rc := wu.check_validate(html.validate, {
		{src = wu.bytes("<!DOCTYPE html><html><head><title>Hi</title></head><body><p>ok</p></body></html>"), spec = .Html, ok = true},
		{src = wu.bytes("<div id=\"a\"><p>hello &amp; world</p></div>"), spec = .Fragment, ok = true},
		{src = wu.bytes("<!DOCTYPE html><p>unclosed <!--"), spec = .Html},
	}); rc != 0 { return rc }
	wu.reset()

	if rc := check_build(); rc != 0 { return rc }
	wu.reset()

	src_find := wu.bytes("<!DOCTYPE html><ul><li>one</li><li>two</li></ul>")
	if rc := wu.check_find(html.find, {
		{src = src_find, path = {tape.Name("html"), tape.Name("body"), tape.Name("ul"), tape.Name("li")}, spec = .Html, want_str = "one"},
		{src = src_find, path = {tape.Name("html"), tape.Name("body"), tape.Name("absent")}, spec = .Html, want = .Missing},
	}, 35); rc != 0 { return rc }
	wu.reset()

	if rc := wu.check_scan(html.scan, wu.bytes("<div><p>skip</p><span>kept</span></div>"), .Fragment, {tape.Name("div"), tape.Name("span")}, 40, want_text = "kept"); rc != 0 { return rc }
	wu.reset()

	if rc := check_css_and_typed(); rc != 0 { return rc }
	wu.reset()

	if rc := wu.check_write(html.build, html.write, wu.bytes(`<!DOCTYPE html><html><head><title>T</title></head><body><p id="a">hi</p><br></body></html>`), .Html, .Html, 60); rc != 0 { return rc }
	wu.reset()

	if rc := wu.check_edit_splice(
		html.build, html.commit_document,
		wu.bytes(`<div id="x"><p>old</p></div>`), .Fragment, nil,
		{{path = {tape.Name("div"), tape.Name("p")}, val = edit.val_string("new")}},
		{want_contains = {`<p>new</p>`}},
		80,
	); rc != 0 { return rc }
	wu.reset()

	return wu.check_records_count(html.records_open, html.records_validate, wu.bytes(`<ul><li>a</li><li>b</li></ul>`), .Members, .Fragment, 2, 90, path = {tape.Name("ul")})
}

@(private = "file")
check_build :: proc() -> i32 {
	doc, err := html.build(wu.bytes(`<!DOCTYPE html><html><body><p class="lead">a &amp; b</p><svg VIEWBOX="0 0 10 10"><rect/></svg><math definitionurl="u"><mi>x</mi></math></body></html>`), .Html)
	if err != nil { return 20 }
	defer tape.destroy(&doc)

	r := tape.Reader{doc = &doc}
	b, bp := wu.path_node(&doc, tape.Name("html"), tape.Name("body"))
	if bp != .Found { return 21 }
	p, pp := tape.member(r, b, "p")
	if pp != .Found { return 23 }
	if !wu.node_text_eq(&doc, p, "a & b") { return 24 }
	if !wu.node_ns_eq(&doc, p, "http://www.w3.org/1999/xhtml") { return 25 }
	svg, sp := tape.member(r, b, "svg")
	if sp != .Found { return 26 }
	if !wu.node_ns_eq(&doc, svg, "http://www.w3.org/2000/svg") { return 27 }
	if !wu.has_attr(&doc, svg, "viewBox", "0 0 10 10") { return 28 }
	m, mp := tape.member(r, b, "math")
	if mp != .Found { return 29 }
	if !wu.node_ns_eq(&doc, m, "http://www.w3.org/1998/Math/MathML") { return 30 }
	return 0
}

@(private = "file")
check_css_and_typed :: proc() -> i32 {
	doc, err := html.build(wu.bytes(`<section><p class="note">first</p><p class="note">second</p></section>`), .Fragment)
	if err != nil { return 45 }
	defer tape.destroy(&doc)
	sel, serr := html.compile("SECTION > P.note")
	if serr != nil { return 46 }
	defer html.destroy_selector(&sel)
	found, ferr := html.select(&doc, &sel)
	if ferr != nil { return 47 }
	defer html.destroy_found(&found)
	if len(found.matches) != 2 { return 48 }

	p: Page
	if html.unmarshal(wu.bytes(`<item id="i1" at="2024-05-01T10:00:00Z"><title>wasm</title><count>7</count></item>`), &p, .Fragment) != nil { return 50 }
	if p.item.id != "i1" || p.item.title != "wasm" || p.item.count != 7 || p.item.at._nsec == 0 { return 51 }

	Simple :: struct {
		p: string `html:"p"`,
	}
	s := Simple{p = "hello"}
	out, merr := html.marshal(&s, .Fragment)
	if merr != nil { return 70 }
	if !wu.eq(out, "<p>hello</p>") { return 71 }
	return 0
}
