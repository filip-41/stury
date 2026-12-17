// XML `model.load_document` / `model.dump_document` + `xml.write` tests:
// round-trips, `.Group` repeated-element grouping, single-element slice promotion, attributes, `#text`,
// constraints, redaction, and sinks.
package xml_tests

import "core:bytes"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/schema/model"
import "stury:testkit"
import "stury:formats/xml"

@(test)
xml_model_load_dump_grouping_and_markup_features :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Book :: struct {
		title:  string   `model:"len>=2"`,
		author: string   `model:"optional"`,
		tag:    []string `model:"optional"`,
		secret: string   `model:"secret,optional"`,
		hidden: string   `model:"write_only,optional"`,
		set:    model.Fields_Set,
	}
	Doc :: struct {
		book: Book,
	}

	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register(&reg, Book, "author", "Anonymous"), nil)

	m, cerr := model.compile(&reg, Doc)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	src_doc := Doc{
		book = {
			title  = "Odin & XML",
			author = "Ada",
			tag    = []string{"systems", "data"},
			secret = "s3cr3t",
			hidden = "never-emit",
		},
	}

	ddoc, derr := model.dump_document(&m, &src_doc)
	testing.expect_value(t, derr, nil)
	defer tape.destroy(&ddoc)
	dumped, _, werr := xml.write(&ddoc)
	testing.expect_value(t, werr, nil)
	defer delete(dumped)
	testing.expect(t, !bytes.contains(dumped, transmute([]u8)string("never-emit")))

	// Round-trip: repeated `<tag>` elements group into `[]string` under XML's `.Group` default.
	bdoc, berr := xml.build(dumped)
	testing.expect_value(t, berr, nil)
	defer tape.destroy(&bdoc)
	loaded: Doc
	defer model.free_value(&loaded, type_info_of(Doc), context.allocator)
	testing.expect_value(t, model.load_document(&m, &bdoc, &loaded), nil)
	testing.expect_value(t, loaded.book.title, "Odin & XML")
	testing.expect_value(t, loaded.book.author, "Ada")
	testing.expect(t, len(loaded.book.tag) == 2 && loaded.book.tag[0] == "systems" && loaded.book.tag[1] == "data")

	// Single `<tag>` promotes into a 1-element slice under `.Group`, and missing optional `author` receives default.
	one_tag := transmute([]u8)string(`<book><title>Single</title><tag>solo</tag></book>`)
	odoc, oerr := xml.build(one_tag)
	testing.expect_value(t, oerr, nil)
	defer tape.destroy(&odoc)
	loaded1: Doc
	defer model.free_value(&loaded1, type_info_of(Doc), context.allocator)
	testing.expect_value(t, model.load_document(&m, &odoc, &loaded1), nil)
	testing.expect_value(t, loaded1.book.author, "Anonymous")
	testing.expect(t, len(loaded1.book.tag) == 1 && loaded1.book.tag[0] == "solo")
	testing.expect(t, !model.was_set(&m, Book, loaded1.book.set, "author"))

	// `#text` content, inferred numbers/booleans via `Xml_Options{infer = true}`, and DTD entities.
	Note_Body :: struct {
		text:  string `stury:"#text"`,
		count: i64    `model:">=0"`,
		flag:  bool,
	}
	Note_Doc :: struct {
		note: Note_Body,
	}
	nm, ncerr := model.compile(nil, Note_Doc)
	defer model.destroy(&nm)
	testing.expect_value(t, ncerr, nil)

	note_xml := transmute([]u8)string(`<!DOCTYPE note [<!ENTITY hi "hello">]><note>&hi;<count>42</count><flag>true</flag></note>`)
	ndoc, nerr := xml.build(note_xml, .Xml, {format = tape.Xml_Options{infer = true}})
	testing.expect_value(t, nerr, nil)
	defer tape.destroy(&ndoc)
	nd: Note_Doc
	defer model.free_value(&nd, type_info_of(Note_Doc), context.allocator)
	testing.expect_value(t, model.load_document(&nm, &ndoc, &nd), nil)
	testing.expect_value(t, nd.note.text, "hello")
	testing.expect_value(t, nd.note.count, i64(42))
	testing.expect_value(t, nd.note.flag, true)

	// Redaction hides secret field values.
	rdoc, rerr := model.dump_document(&m, &src_doc, {redact = true})
	testing.expect_value(t, rerr, nil)
	defer tape.destroy(&rdoc)
	redacted, _, rwerr := xml.write(&rdoc)
	defer delete(redacted)
	testing.expect_value(t, rwerr, nil)
	testing.expect(t, !bytes.contains(redacted, transmute([]u8)string("s3cr3t")))
}

@(test)
xml_model_dups_and_diagnostics :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Item :: struct {
		name: string `model:"len>=3"`,
		flt:  f64    `model:"optional"`,
	}
	Root :: struct {
		item: Item,
	}
	m, cerr := model.compile(nil, Root)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	// Duplicate policy `.Refuse` refuses repeated child elements, `.Last` / `.First` pick one.
	dup_xml := transmute([]u8)string(`<item><name>first</name><name>second</name></item>`)
	_, ref_err := xml.build(dup_xml, .Xml, {dups = .Refuse})
	testing.expect(t, ref_err != nil)

	ldoc, lberr := xml.build(dup_xml, .Xml, {dups = .Last})
	testing.expect_value(t, lberr, nil)
	defer tape.destroy(&ldoc)
	v_last: Root
	defer model.free_value(&v_last, type_info_of(Root), context.allocator)
	testing.expect_value(t, model.load_document(&m, &ldoc, &v_last), nil)
	testing.expect_value(t, v_last.item.name, "second")

	fdoc, fberr := xml.build(dup_xml, .Xml, {dups = .First})
	testing.expect_value(t, fberr, nil)
	defer tape.destroy(&fdoc)
	v_first: Root
	defer model.free_value(&v_first, type_info_of(Root), context.allocator)
	testing.expect_value(t, model.load_document(&m, &fdoc, &v_first), nil)
	testing.expect_value(t, v_first.item.name, "first")

	// Diagnostics into `model.Sink`.
	bad_xml := transmute([]u8)string(`<item><name>x</name></item>`)
	bad_doc, bderr := xml.build(bad_xml)
	testing.expect_value(t, bderr, nil)
	defer tape.destroy(&bad_doc)
	sink: model.Sink
	defer model.destroy(&sink)
	out_bad: Root
	lerr := model.load_document(&m, &bad_doc, &out_bad, &sink)
	testing.expect(t, lerr != nil && len(sink.entries) >= 1)
}
