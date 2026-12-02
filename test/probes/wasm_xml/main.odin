package wasm_xml_probe

import "base:runtime"
import "core:mem"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:xml"

@(private = "file")
heap_buf: [2 * 1024 * 1024]u8

@(private = "file")
temp_buf: [512 * 1024]u8

@(private = "file")
Item :: struct {
	id:   int    `xml:"id"`,
	name: string `xml:"name"`,
	flag: bool   `xml:"flag"`,
}

@(private = "file")
Doc_Struct :: struct {
	items: []Item `xml:"item"`,
}

@(private = "file")
Root_Struct :: struct {
	root: Doc_Struct `xml:"root"`,
}

// Freestanding WebAssembly runtime probe exercising `xml` under both `tail-call` and `tail-call,simd128`.
// Returns 0 on pass or a non-zero code identifying the first failure.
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
	good := transmute([]u8)string(`<?xml version="1.0"?><r xmlns:p="urn:x"><p:a k="1 &amp; 2">hi</p:a><b/></r>`)
	bad_mismatch := transmute([]u8)string(`<r><a>hi</b></r>`)
	bad_ns := transmute([]u8)string(`<r><p:a/></r>`)

	if xml.validate(good) != nil {
		return 10
	}
	if xml.validate(bad_mismatch) == nil {
		return 11
	}
	if xml.validate(bad_ns) == nil {
		return 12
	}
	return 0
}

@(private = "file")
check_build :: proc() -> i32 {
	src := transmute([]u8)string(`<!DOCTYPE r [<!ENTITY g "stury"><!ATTLIST b role CDATA "def">]><r xmlns:p="urn:x"><p:a k="1 &amp; 2">&g;</p:a><b/></r>`)
	doc, err := xml.build(src)
	if err != nil {
		return 20
	}
	defer tape.destroy(&doc)

	r := tape.Reader{doc = &doc}
	root_el, rp := tape.member(r, tape.ROOT, "r")
	if rp != .Found {
		return 21
	}
	pa, pap := tape.member(r, root_el, "{urn:x}a")
	if pap != .Found {
		return 22
	}
	uri, up := xml.namespace(&doc, pa)
	if up != .Found || uri != "urn:x" {
		return 23
	}
	buf: [64]u8
	txt, tok := tape.node_text(&doc, pa, buf[:])
	if !tok || txt != "stury" {
		return 24
	}
	found_k := false
	for f in xml.facts_of(&doc, pa) {
		if f.kind == .Attribute {
			nm, vl := xml.attribute(&doc, f)
			ns, nok := tape.node_text(&doc, nm, buf[:])
			if nok && ns == "k" {
				vs, vok := tape.node_text(&doc, vl, buf[:])
				if vok && vs == "1 & 2" {
					found_k = true
				}
			}
		}
	}
	if !found_k {
		return 25
	}
	b_el, bp := tape.member(r, root_el, "b")
	if bp != .Found {
		return 26
	}
	found_def := false
	for f in xml.facts_of(&doc, b_el) {
		if f.kind == .Attribute {
			nm, vl := xml.attribute(&doc, f)
			ns, nok := tape.node_text(&doc, nm, buf[:])
			if nok && ns == "role" {
				vs, vok := tape.node_text(&doc, vl, buf[:])
				if vok && vs == "def" {
					found_def = true
				}
			}
		}
	}
	if !found_def {
		return 27
	}
	return 0
}

@(private = "file")
check_find :: proc() -> i32 {
	src := transmute([]u8)string(`<root><item><name>a</name><v>10</v></item><item><name>b</name><v>20</v></item></root>`)
	path := [?]tape.Step{tape.Name("root"), tape.Name("item"), tape.Name("v")}
	missing := [?]tape.Step{tape.Name("root"), tape.Name("absent")}

	a1, e1 := xml.find(src, path[:])
	if e1 != nil || a1.outcome != .Found || !bytes_eq(src[a1.lo:a1.hi], transmute([]u8)string("10")) {
		return 30
	}
	a2, e2 := xml.find(src, path[:], .Xml, {stop_early = true}, {dups = .First})
	if e2 != nil || a2.outcome != .Found || !bytes_eq(src[a2.lo:a2.hi], transmute([]u8)string("10")) {
		return 31
	}
	a3, e3 := xml.find(src, path[:], .Xml, {}, {dups = .Last})
	if e3 != nil || a3.outcome != .Found || !bytes_eq(src[a3.lo:a3.hi], transmute([]u8)string("20")) {
		return 32
	}
	am, em := xml.find(src, missing[:])
	if em != nil || am.outcome != .Missing {
		return 33
	}
	return 0
}

@(private = "file")
check_scan :: proc() -> i32 {
	path := [?]tape.Step{tape.Name("root"), tape.Name("item"), tape.Name("v")}
	paths := [1][]tape.Step{path[:]}
	demand, derr := tape.demand_of(paths[:])
	if derr != nil {
		return 40
	}
	defer tape.destroy(&demand)

	src := transmute([]u8)string(`<root><skip><deep>x</deep></skip><item><v>10</v></item><item><v>30</v></item></root>`)
	doc, err := xml.scan(src, &demand)
	if err != nil {
		return 41
	}
	defer tape.destroy(&doc)

	ni, pres, _ := tape.answer(tape.Reader{doc = &doc}, 0, 1)
	if pres != .Found {
		return 42
	}
	buf: [32]u8
	s, ok := tape.node_text(&doc, ni, buf[:])
	if !ok || s != "30" {
		return 43
	}
	return 0
}

@(private = "file")
check_unmarshal :: proc() -> i32 {
	src := transmute([]u8)string(`<root><item id="7"><name>alpha</name><flag>true</flag></item><item id="9"><name>beta</name><flag>false</flag></item></root>`)
	val: Root_Struct
	if xml.unmarshal(src, &val) != nil {
		return 50
	}
	if len(val.root.items) != 2 || val.root.items[0].id != 7 || val.root.items[0].name != "alpha" || !val.root.items[0].flag || val.root.items[1].id != 9 || val.root.items[1].name != "beta" || val.root.items[1].flag {
		return 51
	}
	return 0
}

@(private = "file")
check_write :: proc() -> i32 {
	src := transmute([]u8)string(`<!--keep--><root><a k="v">hi &amp; bye</a><b/></root>`)
	doc, err := xml.build(src)
	if err != nil {
		return 60
	}
	defer tape.destroy(&doc)

	out, dropped, werr := xml.write(&doc)
	if werr != nil || dropped != {} || !bytes_contains(out, transmute([]u8)string(`<a k="v">hi &amp; bye</a>`)) || !bytes_contains(out, transmute([]u8)string(`<b/>`)) {
		return 61
	}
	return 0
}

@(private = "file")
check_marshal :: proc() -> i32 {
	items := [2]Item{
		{id = 1, name = "one", flag = true},
		{id = 2, name = "two", flag = false},
	}
	v := Root_Struct{root = {items = items[:]}}
	out, err := xml.marshal(&v)
	if err != nil {
		return 70
	}
	back: Root_Struct
	if xml.unmarshal(out, &back) != nil {
		return 71
	}
	if len(back.root.items) != 2 || back.root.items[0].id != 1 || back.root.items[0].name != "one" || !back.root.items[0].flag || back.root.items[1].id != 2 || back.root.items[1].name != "two" {
		return 72
	}
	return 0
}

@(private = "file")
check_edit :: proc() -> i32 {
	src := transmute([]u8)string(`<!--keep--><root><port>8080</port><host>localhost</host></root>`)
	doc, err := xml.build(src)
	if err != nil {
		return 80
	}
	defer tape.destroy(&doc)

	ov: xml.Overlay
	if xml.edit_init(&ov, &doc) != nil {
		return 81
	}
	defer xml.edit_destroy(&ov)

	if _, e := edit.set_path(&ov, {tape.Name("root"), tape.Name("port")}, edit.val_string("9090")); e != nil {
		return 82
	}
	spliced, res, derr := xml.commit_document(&ov)
	if derr != nil {
		return 83
	}
	defer tape.destroy(&spliced)
	defer edit.destroy_commit_result(&res)

	if !bytes_contains(res.bytes, transmute([]u8)string(`<!--keep-->`)) || !bytes_contains(res.bytes, transmute([]u8)string(`<port>9090</port>`)) {
		return 84
	}
	rd := tape.Reader{doc = &spliced}
	rn, rp := tape.member(rd, tape.ROOT, "root")
	if rp != .Found {
		return 85
	}
	pn, pp := tape.member(rd, rn, "port")
	if pp != .Found {
		return 86
	}
	buf: [16]u8
	ps, pok := tape.node_text(&spliced, pn, buf[:])
	if !pok || ps != "9090" {
		return 87
	}
	return 0
}

@(private = "file")
check_records :: proc() -> i32 {
	src := transmute([]u8)string(`<root><item>1</item><item>2</item><item>3</item></root>`)
	r := xml.records_open(src, .Members, .Xml)
	defer tape.destroy(&r)

	recs: [4]tape.Record
	n := xml.records_validate(&r, recs[:])
	if n != 0 || r.index != 3 || r.err != nil {
		return 90
	}
	return 0
}
