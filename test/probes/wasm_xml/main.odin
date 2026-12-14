package wasm_xml_probe

import "stury:formats/xml"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import wu "stury:testkit/wasmutil"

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
	return wu.run_probe(run_all)
}

@(private = "file")
run_all :: proc() -> i32 {
	if rc := wu.check_validate(xml.validate, {
		{src = wu.bytes(`<?xml version="1.0"?><r xmlns:p="urn:x"><p:a k="1 &amp; 2">hi</p:a><b/></r>`), ok = true},
		{src = wu.bytes(`<r><a>hi</b></r>`)},
		{src = wu.bytes(`<r><p:a/></r>`)},
	}); rc != 0 { return rc }
	wu.reset()

	if rc := check_build(); rc != 0 { return rc }
	wu.reset()

	src_find := wu.bytes(`<root><item><name>a</name><v>10</v></item><item><name>b</name><v>20</v></item></root>`)
	path := [?]tape.Step{tape.Name("root"), tape.Name("item"), tape.Name("v")}
	if rc := wu.check_find(xml.find, {
		{src = src_find, path = path[:], want_str = "10"},
		{src = src_find, path = path[:], read = {stop_early = true}, opts = {dups = .First}, want_str = "10"},
		{src = src_find, path = path[:], opts = {dups = .Last}, want_str = "20"},
		{src = src_find, path = {tape.Name("root"), tape.Name("absent")}, want = .Missing},
	}); rc != 0 { return rc }
	wu.reset()

	if rc := wu.check_scan(xml.scan, wu.bytes(`<root><skip><deep>x</deep></skip><item><v>10</v></item><item><v>30</v></item></root>`), .Xml, {tape.Name("root"), tape.Name("item"), tape.Name("v")}, 40, hit = 1, want_text = "30"); rc != 0 { return rc }
	wu.reset()

	if rc := check_typed(); rc != 0 { return rc }
	wu.reset()

	if rc := wu.check_write(xml.build, xml.write, wu.bytes(`<!--keep--><root><a k="v">hi &amp; bye</a><b/></root>`), .Xml, .Xml, 60, needles = {`<a k="v">hi &amp; bye</a>`, `<b/>`}); rc != 0 { return rc }
	wu.reset()

	if rc := wu.check_edit_splice(
		xml.build, xml.commit_document,
		wu.bytes(`<!--keep--><root><port>8080</port><host>localhost</host></root>`), .Xml, nil,
		{{path = {tape.Name("root"), tape.Name("port")}, val = edit.val_string("9090")}},
		{want_contains = {`<!--keep-->`, `<port>9090</port>`}, check_path = {tape.Name("root"), tape.Name("port")}, want_text = "9090"},
		80,
	); rc != 0 { return rc }
	wu.reset()

	return wu.check_records_count(xml.records_open, xml.records_validate, wu.bytes(`<root><item>1</item><item>2</item><item>3</item></root>`), .Members, .Xml, 3, 90)
}

@(private = "file")
check_build :: proc() -> i32 {
	doc, err := xml.build(wu.bytes(`<!DOCTYPE r [<!ENTITY g "stury"><!ATTLIST b role CDATA "def">]><r xmlns:p="urn:x"><p:a k="1 &amp; 2">&g;</p:a><b/></r>`))
	if err != nil { return 20 }
	defer tape.destroy(&doc)

	pa, pap := wu.path_node(&doc, tape.Name("r"), tape.Name("{urn:x}a"))
	if pap != .Found { return 22 }
	uri, up := xml.namespace(&doc, pa)
	if up != .Found || uri != "urn:x" { return 23 }
	if !wu.node_text_eq(&doc, pa, "stury") { return 24 }
	if !wu.has_attr(&doc, pa, "k", "1 & 2") { return 25 }
	if !wu.path_has_attr(&doc, "role", "def", tape.Name("r"), tape.Name("b")) { return 27 }
	return 0
}

@(private = "file")
check_typed :: proc() -> i32 {
	val: Root_Struct
	if xml.unmarshal(wu.bytes(`<root><item id="7"><name>alpha</name><flag>true</flag></item><item id="9"><name>beta</name><flag>false</flag></item></root>`), &val) != nil { return 50 }
	if len(val.root.items) != 2 || val.root.items[0].id != 7 || val.root.items[0].name != "alpha" || !val.root.items[0].flag || val.root.items[1].id != 9 || val.root.items[1].name != "beta" || val.root.items[1].flag {
		return 51
	}

	items := [2]Item{{id = 1, name = "one", flag = true}, {id = 2, name = "two", flag = false}}
	v := Root_Struct{root = {items = items[:]}}
	out, err := xml.marshal(&v)
	if err != nil { return 70 }
	back: Root_Struct
	if xml.unmarshal(out, &back) != nil { return 71 }
	if len(back.root.items) != 2 || back.root.items[0].id != 1 || back.root.items[0].name != "one" || !back.root.items[0].flag || back.root.items[1].id != 2 || back.root.items[1].name != "two" {
		return 72
	}
	return 0
}
