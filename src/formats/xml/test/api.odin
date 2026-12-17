package xml_tests

import "core:testing"
import "stury:testkit"
import "stury:lib/core/tape"
import "stury:formats/xml"

// A program that reads XML imports `xml` alone: build and read a document, its attributes and an element's string
// value, scan the values paths reach, and tell a fault from an answer.
@(test)
xml_alone_serves_a_program :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := transmute([]u8)string(`<r id="7"><name>stury</name><tag>a</tag><tag>b</tag><size>12</size></r>`)
	doc, err := xml.build(src)
	defer tape.destroy(&doc)
	testing.expect_value(t, err, nil)
	rd := tape.Reader{&doc, nil}
	r, _ := tape.member(rd, tape.ROOT, "r")
	at, p := tape.member(rd, r, "name")
	buf: [16]u8
	name, ok := tape.node_text(&doc, at, buf[:])
	testing.expect(t, p == .Found && ok && name == "stury")
	attributes := 0
	for f in tape.facts_of(&doc, r) {
		if f.kind == .Attribute {
			k, v := tape.attribute(&doc, f)
			key, _ := tape.node_text(doc.format, doc.src, k, buf[:])
			testing.expect_value(t, key, "id")
			value, _ := tape.node_text(&doc, v, buf[:])
			testing.expect_value(t, value, "7")
			attributes += 1
		}
	}
	testing.expect_value(t, attributes, 1)
	whole, _ := tape.markup_content(&doc, r, context.temp_allocator)
	testing.expect_value(t, whole, "sturyab12")
	path := []tape.Step{tape.Name("r"), tape.Name("tag")}
	d, derr := tape.demand_of({path})
	defer tape.destroy(&d)
	s, serr := xml.scan(src, &d)
	defer tape.destroy(&s)
	first, fp, has := tape.answer({&s, nil}, 0, 0)
	second, sp, more := tape.answer({&s, nil}, 0, 1)
	text, _ := tape.node_text(&s, second, buf[:])
	testing.expect(t, derr == nil && serr == nil && has && more && fp == .Found && sp == .Found && first != second && text == "b")
	bad := transmute([]u8)string("<r>\n<a></b></r>")
	_, berr := xml.build(bad)
	fault, faulted := berr.(tape.Fault)
	testing.expect(t, faulted && fault.at == 9)
	msg: [64]u8
	testing.expect(t, len(xml.error_message(msg[:], berr, bad)) > 0)
	_, refused := xml.scan(src, &d, .Xml, {}, {dups = .All})
	option, is_option := refused.(tape.Bad_Option)
	testing.expect(t, is_option && option.option == "dups")
}
