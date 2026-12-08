package wasm_xml_probe

import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import wu "stury:testkit/wasmutil"
import "stury:formats/xml"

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
	return wu.run_checks(
		check_validate,
		check_build,
		check_find,
		check_scan,
		check_unmarshal,
		check_write,
		check_marshal,
		check_edit,
		check_records,
	)
}

@(private = "file")
check_validate :: proc() -> i32 {
	good := wu.bytes(`<?xml version="1.0"?><r xmlns:p="urn:x"><p:a k="1 &amp; 2">hi</p:a><b/></r>`)
	bad_mismatch := wu.bytes(`<r><a>hi</b></r>`)
	bad_ns := wu.bytes(`<r><p:a/></r>`)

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
	src := wu.bytes(`<!DOCTYPE r [<!ENTITY g "stury"><!ATTLIST b role CDATA "def">]><r xmlns:p="urn:x"><p:a k="1 &amp; 2">&g;</p:a><b/></r>`)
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
	if !wu.node_text_eq(&doc, pa, "stury") {
		return 24
	}
	if !wu.has_attr(&doc, pa, "k", "1 & 2") {
		return 25
	}
	b_el, bp := tape.member(r, root_el, "b")
	if bp != .Found {
		return 26
	}
	if !wu.has_attr(&doc, b_el, "role", "def") {
		return 27
	}
	return 0
}

@(private = "file")
check_find :: proc() -> i32 {
	src := wu.bytes(`<root><item><name>a</name><v>10</v></item><item><name>b</name><v>20</v></item></root>`)
	path := [?]tape.Step{tape.Name("root"), tape.Name("item"), tape.Name("v")}
	missing := [?]tape.Step{tape.Name("root"), tape.Name("absent")}

	a1, e1 := xml.find(src, path[:])
	if e1 != nil || !wu.span_eq(src, a1, "10") {
		return 30
	}
	a2, e2 := xml.find(src, path[:], .Xml, {stop_early = true}, {dups = .First})
	if e2 != nil || !wu.span_eq(src, a2, "10") {
		return 31
	}
	a3, e3 := xml.find(src, path[:], .Xml, {}, {dups = .Last})
	if e3 != nil || !wu.span_eq(src, a3, "20") {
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
	demand, derr := wu.demand_for(tape.Name("root"), tape.Name("item"), tape.Name("v"))
	if derr != nil {
		return 40
	}
	defer tape.destroy(&demand)

	src := wu.bytes(`<root><skip><deep>x</deep></skip><item><v>10</v></item><item><v>30</v></item></root>`)
	doc, err := xml.scan(src, &demand)
	if err != nil {
		return 41
	}
	defer tape.destroy(&doc)

	if !wu.answer_text_eq(&doc, 0, 1, "30") {
		return 42
	}
	return 0
}

@(private = "file")
check_unmarshal :: proc() -> i32 {
	src := wu.bytes(`<root><item id="7"><name>alpha</name><flag>true</flag></item><item id="9"><name>beta</name><flag>false</flag></item></root>`)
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
	src := wu.bytes(`<!--keep--><root><a k="v">hi &amp; bye</a><b/></root>`)
	doc, err := xml.build(src)
	if err != nil {
		return 60
	}
	defer tape.destroy(&doc)

	out, dropped, werr := xml.write(&doc)
	if werr != nil || dropped != {} || !wu.contains(out, `<a k="v">hi &amp; bye</a>`) || !wu.contains(out, `<b/>`) {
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
	src := wu.bytes(`<!--keep--><root><port>8080</port><host>localhost</host></root>`)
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

	if !wu.contains(res.bytes, `<!--keep-->`) || !wu.contains(res.bytes, `<port>9090</port>`) {
		return 84
	}
	if !wu.path_text_eq(&spliced, "9090", tape.Name("root"), tape.Name("port")) {
		return 85
	}
	return 0
}

@(private = "file")
check_records :: proc() -> i32 {
	src := wu.bytes(`<root><item>1</item><item>2</item><item>3</item></root>`)
	r := xml.records_open(src, .Members, .Xml)
	defer tape.destroy(&r)

	recs: [4]tape.Record
	n := xml.records_validate(&r, recs[:])
	if n != 0 || r.index != 3 || r.err != nil {
		return 90
	}
	return 0
}
