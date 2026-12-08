// `xml.load`, `xml.dump`, and `xml.dump_to` tests:
// round-trips, `.Group` repeated-element grouping, single-element slice promotion, attributes, `#text`,
// parity with `model.dump_document` + `xml.write`, constraints, redaction, sinks, and OOM.
package xml_tests

import "base:runtime"
import "core:bytes"
import "core:io"
import "core:math"
import "core:mem"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import "stury:lib/schema/model"
import "stury:testkit"
import "stury:formats/xml"

@(private = "file")
expect_xml_dump_parity :: proc(
	t: ^testing.T,
	m: ^model.Model($T),
	v: ^T,
	opts := model.Dump_Opts{},
	wopts := xml.Write_Options{},
	loc := #caller_location,
) {
	fmt_ops := testkit.Model_Parity_Format{
		name        = "xml",
		exact_bytes = true,
		write_doc   = proc(_: rawptr, doc: ^tape.Document, wo: write.Options, a: runtime.Allocator) -> ([]u8, tape.Facts, write.Error) {
			return xml.write(doc, .Xml, wo, a)
		},
		validate = proc(_: rawptr, src: []u8) -> tape.Error {
			return xml.validate(src, .Xml)
		},
	}
	dump_fn :: proc(_: rawptr, m: ^model.Model(T), v: ^T, o: model.Dump_Opts, wo: write.Options, a: runtime.Allocator) -> ([]u8, model.Error) {
		return xml.dump(m, v, .Xml, o, wo, nil, a)
	}
	dump_to_fn :: proc(_: rawptr, w: io.Writer, m: ^model.Model(T), v: ^T, o: model.Dump_Opts, wo: write.Options, a: runtime.Allocator) -> model.Error {
		return xml.dump_to(w, m, v, .Xml, o, wo, nil, a)
	}
	testkit.model_expect_dump_parity(t, fmt_ops, m, v, dump_fn, dump_to_fn, opts, wopts, loc)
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
	out_ref: Root
	defer model.free_value(&out_ref, type_info_of(Root), context.allocator)
	testing.expect(t, xml.load(&m, dup_xml, &out_ref, .Xml, nil, {dups = .Refuse}) != nil)

	out_last: Root
	defer model.free_value(&out_last, type_info_of(Root), context.allocator)
	testing.expect_value(t, xml.load(&m, dup_xml, &out_last, .Xml, nil, {dups = .Last}), nil)
	testing.expect_value(t, out_last.item.name, "second")

	out_first: Root
	defer model.free_value(&out_first, type_info_of(Root), context.allocator)
	testing.expect_value(t, xml.load(&m, dup_xml, &out_first, .Xml, nil, {dups = .First}), nil)
	testing.expect_value(t, out_first.item.name, "first")

	// Diagnostics into `model.Sink`.
	bad_xml := transmute([]u8)string(`<item><name>x</name></item>`)
	sink: model.Sink
	defer model.destroy(&sink)
	out_bad: Root
	lerr := xml.load(&m, bad_xml, &out_bad, .Xml, &sink)
	testing.expect(t, lerr != nil && len(sink.entries) >= 1)

	// Checked dump refusal, non-finite float, invalid args, failing sink, nil/zero allocators.
	bad_v := Root{item = {name = "x"}}
	chk_sink: model.Sink
	defer model.destroy(&chk_sink)
	_, cerr_chk := xml.dump(&m, &bad_v, .Xml, {check = true}, {}, &chk_sink)
	me_chk, is_me_chk := cerr_chk.(model.Model_Error)
	testing.expectf(t, is_me_chk && me_chk.kind == .Check_Failed && len(chk_sink.entries) > 0, "check dump: %v", cerr_chk)

	nan_v := Root{item = {name = "abc", flt = math.nan_f64()}}
	_, nerr := xml.dump(&m, &nan_v)
	me_nan, is_me_nan := nerr.(model.Model_Error)
	testing.expectf(t, is_me_nan && me_nan.kind == .Non_Finite, "nan dump: %v", nerr)

	ok_v := Root{item = {name = "alice", flt = 2.5}}
	testing.expect(t, xml.load((^model.Model(Root))(nil), bad_xml, &out_bad) != nil)
	testing.expect(t, xml.load(&m, bad_xml, (^Root)(nil)) != nil)
	testing.expect(t, xml.load(&m, bad_xml, &out_bad, xml.Spec(99)) != nil)

	_, d1 := xml.dump((^model.Model(Root))(nil), &ok_v)
	testing.expect(t, d1 != nil)
	_, d2 := xml.dump(&m, (^Root)(nil))
	testing.expect(t, d2 != nil)
	_, d3 := xml.dump(&m, &ok_v, xml.Spec(99))
	testing.expect(t, d3 != nil)
	_, d4 := xml.dump(&m, &ok_v, .Xml, {}, {sort_keys = true})
	testing.expect(t, d4 != nil)
	_, d5 := xml.dump(&m, &ok_v, .Xml, {}, {framing = .Lines})
	testing.expect(t, d5 != nil)

	testing.expect(t, xml.dump_to({}, &m, &ok_v) != nil)
	testing.expect(t, xml.dump_to(testkit.eof_sink(), &m, &ok_v) != nil)

	for bad_alloc in ([?]runtime.Allocator{mem.nil_allocator(), {}}) {
		_, aerr := xml.dump(&m, &ok_v, .Xml, {}, {}, nil, bad_alloc)
		_, is_oom := aerr.(runtime.Allocator_Error)
		testing.expectf(t, is_oom, "nil/zero alloc: %v", aerr)
	}

	// OOM sweep on `xml.load` and `xml.dump`.
	dumped_ok, dok_err := xml.dump(&m, &ok_v)
	testing.expect_value(t, dok_err, nil)
	defer delete(dumped_ok)

	Sweep_Load :: struct { m: ^model.Model(Root), src: []u8 }
	swl := testkit.sweep_failures(proc(data: rawptr, a: runtime.Allocator) {
		s := (^Sweep_Load)(data)
		dst: Root
		if err := xml.load(s.m, s.src, &dst, .Xml, nil, {}, a, {infer = true}); err == nil {
			model.free_value(&dst, type_info_of(Root), a)
		} else {
			model.error_destroy(err, a)
		}
	}, &Sweep_Load{&m, dumped_ok})
	testing.expectf(t, swl.bad == 0 && swl.refused >= 1, "xml.load OOM sweep: %v", swl)

	Sweep_Dump :: struct { m: ^model.Model(Root), v: ^Root }
	swd := testkit.sweep_failures(proc(data: rawptr, a: runtime.Allocator) {
		s := (^Sweep_Dump)(data)
		out_b, err := xml.dump(s.m, s.v, .Xml, {}, {}, nil, a)
		if err == nil {
			delete(out_b, a)
		} else {
			model.error_destroy(err, a)
		}
	}, &Sweep_Dump{&m, &ok_v})
	testing.expectf(t, swd.bad == 0 && swd.refused >= 1, "xml.dump OOM sweep: %v", swd)
}
