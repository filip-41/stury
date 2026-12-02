package wasm_html_probe

import "base:runtime"
import "core:mem"
import "core:time"
import "stury:html"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

@(private = "file")
heap_buf: [4 * 1024 * 1024]u8

@(private = "file")
temp_buf: [1 * 1024 * 1024]u8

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
	context = runtime.default_context()
	heap_arena: mem.Arena
	temp_arena: mem.Arena
	mem.arena_init(&heap_arena, heap_buf[:])
	mem.arena_init(&temp_arena, temp_buf[:])
	context.allocator = mem.arena_allocator(&heap_arena)
	context.temp_allocator = mem.arena_allocator(&temp_arena)

	if rc := check_validate(); rc != 0 {
		return rc
	}
	mem.arena_free_all(&heap_arena)
	mem.arena_free_all(&temp_arena)

	if rc := check_build(); rc != 0 {
		return rc
	}
	mem.arena_free_all(&heap_arena)
	mem.arena_free_all(&temp_arena)

	if rc := check_find(); rc != 0 {
		return rc
	}
	mem.arena_free_all(&heap_arena)
	mem.arena_free_all(&temp_arena)

	if rc := check_scan(); rc != 0 {
		return rc
	}
	mem.arena_free_all(&heap_arena)
	mem.arena_free_all(&temp_arena)

	if rc := check_css(); rc != 0 {
		return rc
	}
	mem.arena_free_all(&heap_arena)
	mem.arena_free_all(&temp_arena)

	if rc := check_unmarshal(); rc != 0 {
		return rc
	}
	mem.arena_free_all(&heap_arena)
	mem.arena_free_all(&temp_arena)

	if rc := check_write(); rc != 0 {
		return rc
	}
	mem.arena_free_all(&heap_arena)
	mem.arena_free_all(&temp_arena)

	if rc := check_marshal(); rc != 0 {
		return rc
	}
	mem.arena_free_all(&heap_arena)
	mem.arena_free_all(&temp_arena)

	if rc := check_edit(); rc != 0 {
		return rc
	}
	mem.arena_free_all(&heap_arena)
	mem.arena_free_all(&temp_arena)

	if rc := check_records(); rc != 0 {
		return rc
	}
	return 0
}

@(private = "file")
bytes_eq :: proc "contextless" (a, b: []u8) -> bool {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

@(private = "file")
bytes_contains :: proc "contextless" (hay, needle: []u8) -> bool {
	if len(needle) == 0 {
		return true
	}
	if len(needle) > len(hay) {
		return false
	}
	for i in 0 ..= len(hay) - len(needle) {
		if bytes_eq(hay[i:i + len(needle)], needle) {
			return true
		}
	}
	return false
}

@(private = "file")
check_validate :: proc() -> i32 {
	valid_doc := transmute([]u8)string("<!DOCTYPE html><html><head><title>Hi</title></head><body><p>ok</p></body></html>")
	valid_frag := transmute([]u8)string("<div id=\"a\"><p>hello &amp; world</p></div>")
	bad_doc := transmute([]u8)string("<!DOCTYPE html><p>unclosed <!--")

	if html.validate(valid_doc, .Html) != nil {
		return 10
	}
	if html.validate(valid_frag, .Fragment) != nil {
		return 11
	}
	if html.validate(bad_doc, .Html) == nil {
		return 12
	}
	return 0
}

@(private = "file")
check_build :: proc() -> i32 {
	src := transmute([]u8)string(`<!DOCTYPE html><html><body><p class="lead">a &amp; b</p><svg VIEWBOX="0 0 10 10"><rect/></svg><math definitionurl="u"><mi>x</mi></math></body></html>`)
	doc, err := html.build(src, .Html)
	if err != nil {
		return 20
	}
	defer tape.destroy(&doc)

	r := tape.Reader{doc = &doc}
	h, hp := tape.member(r, tape.ROOT, "html")
	if hp != .Found {
		return 21
	}
	b, bp := tape.member(r, h, "body")
	if bp != .Found {
		return 22
	}
	p, pp := tape.member(r, b, "p")
	if pp != .Found {
		return 23
	}
	buf: [64]u8
	s, sok := tape.node_text(&doc, p, buf[:])
	if !sok || s != "a & b" {
		return 24
	}
	p_ns, p_nsp := tape.namespace(&doc, p)
	if p_nsp != .Found || p_ns != "http://www.w3.org/1999/xhtml" {
		return 25
	}

	svg, sp := tape.member(r, b, "svg")
	if sp != .Found {
		return 26
	}
	svg_ns, svg_nsp := tape.namespace(&doc, svg)
	if svg_nsp != .Found || svg_ns != "http://www.w3.org/2000/svg" {
		return 27
	}
	found_vb := false
	for f in tape.facts_of(&doc, svg) {
		if f.kind == .Attribute {
			kt, vt := tape.attribute(&doc, f)
			kn, kok := tape.node_text(&doc, kt, buf[:32])
			kv, vok := tape.node_text(&doc, vt, buf[32:])
			if kok && vok && kn == "viewBox" && kv == "0 0 10 10" {
				found_vb = true
			}
		}
	}
	if !found_vb {
		return 28
	}

	m, mp := tape.member(r, b, "math")
	if mp != .Found {
		return 29
	}
	m_ns, m_nsp := tape.namespace(&doc, m)
	if m_nsp != .Found || m_ns != "http://www.w3.org/1998/Math/MathML" {
		return 30
	}
	return 0
}

@(private = "file")
check_find :: proc() -> i32 {
	src := transmute([]u8)string("<!DOCTYPE html><ul><li>one</li><li>two</li></ul>")
	path := [?]tape.Step{tape.Name("html"), tape.Name("body"), tape.Name("ul"), tape.Name("li")}
	missing := [?]tape.Step{tape.Name("html"), tape.Name("body"), tape.Name("absent")}

	a1, e1 := html.find(src, path[:], .Html)
	if e1 != nil || a1.outcome != .Found || !bytes_eq(src[a1.lo:a1.hi], transmute([]u8)string("one")) {
		return 35
	}
	am, em := html.find(src, missing[:], .Html)
	if em != nil || am.outcome != .Missing {
		return 36
	}
	return 0
}

@(private = "file")
check_scan :: proc() -> i32 {
	path := [?]tape.Step{tape.Name("div"), tape.Name("span")}
	paths := [1][]tape.Step{path[:]}
	demand, derr := tape.demand_of(paths[:])
	if derr != nil {
		return 40
	}
	defer tape.destroy(&demand)

	src := transmute([]u8)string("<div><p>skip</p><span>kept</span></div>")
	doc, err := html.scan(src, &demand, .Fragment)
	if err != nil {
		return 41
	}
	defer tape.destroy(&doc)

	ni, pres, _ := tape.answer(tape.Reader{doc = &doc}, 0, 0)
	if pres != .Found {
		return 42
	}
	buf: [32]u8
	s, sok := tape.node_text(&doc, ni, buf[:])
	if !sok || s != "kept" {
		return 43
	}
	return 0
}

@(private = "file")
check_css :: proc() -> i32 {
	src := transmute([]u8)string(`<section><p class="note">first</p><p class="note">second</p></section>`)
	doc, err := html.build(src, .Fragment)
	if err != nil {
		return 45
	}
	defer tape.destroy(&doc)

	sel, serr := html.compile("SECTION > P.note")
	if serr != nil {
		return 46
	}
	defer html.destroy_selector(&sel)

	found, ferr := html.select(&doc, &sel)
	if ferr != nil {
		return 47
	}
	defer html.destroy_found(&found)
	if len(found.matches) != 2 {
		return 48
	}
	return 0
}

@(private = "file")
check_unmarshal :: proc() -> i32 {
	src := transmute([]u8)string(`<item id="i1" at="2024-05-01T10:00:00Z"><title>wasm</title><count>7</count></item>`)
	p: Page
	if html.unmarshal(src, &p, .Fragment) != nil {
		return 50
	}
	if p.item.id != "i1" || p.item.title != "wasm" || p.item.count != 7 || p.item.at._nsec == 0 {
		return 51
	}
	return 0
}

@(private = "file")
check_write :: proc() -> i32 {
	src := transmute([]u8)string(`<!DOCTYPE html><html><head><title>T</title></head><body><p id="a">hi</p><br></body></html>`)
	doc, err := html.build(src, .Html)
	if err != nil {
		return 60
	}
	defer tape.destroy(&doc)

	out, dropped, werr := html.write(&doc, .Html)
	if werr != nil || dropped != {} || !bytes_eq(out, src) {
		return 61
	}
	return 0
}

@(private = "file")
check_marshal :: proc() -> i32 {
	Simple :: struct {
		p: string `html:"p"`,
	}
	s := Simple{p = "hello"}
	out, err := html.marshal(&s, .Fragment)
	if err != nil {
		return 70
	}
	if !bytes_eq(out, transmute([]u8)string("<p>hello</p>")) {
		return 71
	}
	return 0
}

@(private = "file")
check_edit :: proc() -> i32 {
	src := transmute([]u8)string(`<div id="x"><p>old</p></div>`)
	doc, err := html.build(src, .Fragment)
	if err != nil {
		return 80
	}
	defer tape.destroy(&doc)

	ov: html.Overlay
	if html.edit_init(&ov, &doc) != nil {
		return 81
	}
	defer html.edit_destroy(&ov)

	if _, e := edit.set_path(&ov, {tape.Name("div"), tape.Name("p")}, edit.val_string("new")); e != nil {
		return 82
	}
	spliced, res, derr := html.commit_document(&ov)
	if derr != nil {
		return 83
	}
	defer tape.destroy(&spliced)
	defer edit.destroy_commit_result(&res)
	if !bytes_contains(res.bytes, transmute([]u8)string(`<p>new</p>`)) {
		return 84
	}
	return 0
}

@(private = "file")
check_records :: proc() -> i32 {
	src := transmute([]u8)string(`<ul><li>a</li><li>b</li></ul>`)
	path := [1]tape.Step{tape.Name("ul")}
	r := html.records_open(src, .Members, .Fragment, {}, path[:])
	defer tape.destroy(&r)

	recs: [4]tape.Record
	n := html.records_validate(&r, recs[:])
	if n != 0 || r.index != 2 || r.err != nil {
		return 90
	}
	return 0
}
