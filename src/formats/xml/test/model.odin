// `xml.load`, `xml.dump`, and `xml.dump_to` tests:
// round-trips, `.Group` repeated-element grouping, single-element slice promotion, attributes, `#text`,
// parity with `model.dump_document` + `xml.write`, constraints, redaction, sinks, and OOM.
package xml_tests

import "base:runtime"
import "core:bytes"
import "core:io"
import "core:math"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import "stury:lib/schema/model"
import "stury:testkit"
import "stury:formats/xml"

@(private = "file")
XML_PARITY_FMT :: testkit.Model_Parity_Format{
	name        = "xml",
	exact_bytes = true,
	write_doc   = proc(_: rawptr, doc: ^tape.Document, wo: write.Options, a: runtime.Allocator) -> ([]u8, tape.Facts, write.Error) {
		return xml.write(doc, .Xml, wo, a)
	},
	validate = proc(_: rawptr, src: []u8) -> tape.Error {
		return xml.validate(src, .Xml)
	},
}

@(private = "file")
expect_xml_dump_parity :: proc(
	t: ^testing.T,
	m: ^model.Model($T),
	v: ^T,
	opts := model.Dump_Opts{},
	wopts := xml.Write_Options{},
	loc := #caller_location,
) {
	testkit.model_expect_dump_parity(
		t, XML_PARITY_FMT, m, v,
		proc(_: rawptr, m: ^model.Model(T), v: ^T, o: model.Dump_Opts, wo: write.Options, a: runtime.Allocator) -> ([]u8, model.Error) {
			return xml.dump(m, v, .Xml, o, wo, nil, a)
		},
		proc(_: rawptr, w: io.Writer, m: ^model.Model(T), v: ^T, o: model.Dump_Opts, wo: write.Options, a: runtime.Allocator) -> model.Error {
			return xml.dump_to(w, m, v, .Xml, o, wo, nil, a)
		},
		opts, wopts, loc,
	)
}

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

	expect_xml_dump_parity(t, &m, &src_doc)
	expect_xml_dump_parity(t, &m, &src_doc, {}, {indent = 2})
	expect_xml_dump_parity(t, &m, &src_doc, {}, {tab = true, ascii = true})
	expect_xml_dump_parity(t, &m, &src_doc, {redact = true})
	expect_xml_dump_parity(t, &m, &src_doc, {check = true})

	dumped, derr := xml.dump(&m, &src_doc)
	testing.expect_value(t, derr, nil)
	defer delete(dumped)
	testing.expect(t, !bytes.contains(dumped, transmute([]u8)string("never-emit")))

	// Round-trip: repeated `<tag>` elements group into `[]string` under XML's `.Group` default.
	loaded: Doc
	defer model.free_value(&loaded, type_info_of(Doc), context.allocator)
	testing.expect_value(t, xml.load(&m, dumped, &loaded), nil)
	testing.expect_value(t, loaded.book.title, "Odin & XML")
	testing.expect_value(t, loaded.book.author, "Ada")
	testing.expect(t, len(loaded.book.tag) == 2 && loaded.book.tag[0] == "systems" && loaded.book.tag[1] == "data")

	// Single `<tag>` promotes into a 1-element slice under `.Group`, and missing optional `author` receives default.
	one_tag := transmute([]u8)string(`<book><title>Single</title><tag>solo</tag></book>`)
	loaded1: Doc
	defer model.free_value(&loaded1, type_info_of(Doc), context.allocator)
	testing.expect_value(t, xml.load(&m, one_tag, &loaded1), nil)
	testing.expect_value(t, loaded1.book.author, "Anonymous")
	testing.expect(t, len(loaded1.book.tag) == 1 && loaded1.book.tag[0] == "solo")
	testing.expect(t, !model.was_set(&m, Book, loaded1.book.set, "author"))

	// `#text` content, inferred numbers/booleans via `xml_opts = {infer = true}`, and DTD entities.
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
	nd: Note_Doc
	defer model.free_value(&nd, type_info_of(Note_Doc), context.allocator)
	testing.expect_value(t, xml.load(&nm, note_xml, &nd, xml_opts = {infer = true}), nil)
	testing.expect_value(t, nd.note.text, "hello")
	testing.expect_value(t, nd.note.count, i64(42))
	testing.expect_value(t, nd.note.flag, true)

	// Redaction hides secret field values.
	redacted, rerr := xml.dump(&m, &src_doc, .Xml, {redact = true})
	defer delete(redacted)
	testing.expect_value(t, rerr, nil)
	testing.expect(t, !bytes.contains(redacted, transmute([]u8)string("s3cr3t")))
}

@(test)
xml_model_dups_diagnostics_errors_and_oom :: proc(t: ^testing.T) {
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
	testkit.model_expect_dup_policies(
		t, &m, dup_xml,
		proc(m: ^model.Model(Root), src: []u8, out: ^Root, opts: model.Load_Opts, a: runtime.Allocator) -> model.Error {
			return xml.load(m, src, out, .Xml, nil, opts, a)
		},
		proc(t: ^testing.T, v: ^Root, loc: runtime.Source_Code_Location) {
			testing.expect_value(t, v.item.name, "second", loc = loc)
		},
		proc(t: ^testing.T, v: ^Root, loc: runtime.Source_Code_Location) {
			testing.expect_value(t, v.item.name, "first", loc = loc)
		},
	)

	// Diagnostics into `model.Sink`.
	bad_xml := transmute([]u8)string(`<item><name>x</name></item>`)
	sink: model.Sink
	defer model.destroy(&sink)
	out_bad: Root
	lerr := xml.load(&m, bad_xml, &out_bad, .Xml, &sink)
	testing.expect(t, lerr != nil && len(sink.entries) >= 1)

	// Checked dump refusal, non-finite float, invalid args, failing sink, nil/zero allocators, and OOM sweeps.
	bad_v := Root{item = {name = "x"}}
	nan_v := Root{item = {name = "abc", flt = math.nan_f64()}}
	ok_v := Root{item = {name = "alice", flt = 2.5}}
	testkit.model_expect_load_dump_errors_and_oom(t, testkit.Model_Error_Suite(Root){
		name          = "xml",
		m             = &m,
		ok_val        = &ok_v,
		bad_check_val = &bad_v,
		nan_val       = &nan_v,
		sample_src    = bad_xml,
		bad_wopts     = {{sort_keys = true}, {framing = .Lines}},
		load_fn       = proc(m: ^model.Model(Root), src: []u8, dst: ^Root, a: runtime.Allocator) -> model.Error {
			return xml.load(m, src, dst, .Xml, nil, {}, a, {infer = true})
		},
		dump_fn = proc(m: ^model.Model(Root), v: ^Root, opts: model.Dump_Opts, wopts: write.Options, sink: ^model.Sink, a: runtime.Allocator) -> ([]u8, model.Error) {
			return xml.dump(m, v, .Xml, opts, wopts, sink, a)
		},
		dump_to_fn = proc(w: io.Writer, m: ^model.Model(Root), v: ^Root, wopts: write.Options) -> model.Error {
			return xml.dump_to(w, m, v, .Xml, {}, wopts)
		},
		bad_spec_check = proc(t: ^testing.T, m: ^model.Model(Root), src: []u8, ok_val: ^Root, loc: runtime.Source_Code_Location) {
			out: Root
			testing.expect(t, xml.load(m, src, &out, xml.Spec(99)) != nil, loc = loc)
			_, d3 := xml.dump(m, ok_val, xml.Spec(99))
			testing.expect(t, d3 != nil, loc = loc)
		},
		sweep_load = true,
		sweep_dump = true,
	})
}
