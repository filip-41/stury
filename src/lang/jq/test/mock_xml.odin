package jq_tests

import "base:runtime"
import "stury:formats/xml"
import "stury:lib/core/tape"
import "stury:lib/ops/css"

@(private)
xml_markup :: proc(data: rawptr, doc: ^tape.Document) -> (css.Options, bool) {
	return {}, doc.format == xml.as(.Xml)
}

@(private)
mock_xml_build :: proc(src: []u8, allocator: runtime.Allocator) -> (tape.Document, tape.Error) {
	return xml.build(src, .Xml, {}, allocator)
}
