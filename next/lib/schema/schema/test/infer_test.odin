// Explicit-stack schema inference (`infer_document`, `inferred`), including 10,000-level
// deep nesting, map collapse, ranges, repeated names read as arrays, and infer -> compile -> check roundtrips.
package schema_test

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:dsv"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"
import "stury:lib/schema/schema"
import "stury:testkit"
import "stury:xml"

@(test)
infer_roundtrip_required_optional_and_ranges :: proc(t: ^testing.T) {
	testkit.deadline(t)
	inf := schema.Inferred{ranges = true}
	defer schema.inferred_destroy(&inf)

	samples := [?]string{
		`{"id": 1, "name": "alice", "score": 9.5, "tags": ["a", "b"]}`,
		`{"id": 2, "name": "bob", "score": 10, "tags": ["c"], "note": "hi"}`,
		`{"id": 3, "name": "charlie", "score": 7.25, "tags": ["d", "e", "f"]}`,
	}
	for s in samples {
		doc := built(t, s)
		defer tape.destroy_document(&doc)
		testing.expect_value(t, schema.infer_document(&inf, &doc), nil)
	}

	desc, ierr := schema.inferred(&inf)
	testing.expect_value(t, ierr, nil)
	defer rules.description_destroy(&desc)

	c, cerr := schema.compile_description(&desc)
	defer schema.error_destroy(&cerr)
	testing.expect_value(t, cerr.kind, schema.Error_Kind.None)
	defer schema.destroy(c)

	// All training samples must pass.
	for s in samples {
		expect_valid(t, c, s, true)
	}
	// Missing required `id` fails, out-of-range `id` fails, optional `note` may be omitted
	expect_valid(t, c, `{"name": "alice", "score": 8, "tags": ["a"]}`, false)
	expect_valid(t, c, `{"id": 99, "name": "alice", "score": 8, "tags": ["a"]}`, false)
	expect_valid(t, c, `{"id": 2, "name": "al", "score": 8, "tags": ["a"]}`, false) // minLength=3 ("bob")
	expect_valid(t, c, `{"id": 2, "name": "dan", "score": 8, "tags": []}`, false) // minItems=1
}

@(test)
infer_map_collapse_and_merge :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// 1. Integer keys collapse to open map (`additionalProperties`)
	inf_int := schema.Inferred{}
	defer schema.inferred_destroy(&inf_int)
	d1 := built(t, `{"10": "a", "20": "b"}`)
	defer tape.destroy_document(&d1)
	testing.expect_value(t, schema.infer_document(&inf_int, &d1), nil)
	desc1, _ := schema.inferred(&inf_int)
	defer rules.description_destroy(&desc1)
	testing.expect(t, len(desc1.objects) == 1)
	testing.expect(t, len(desc1.objects[0].members) == 0)
	testing.expect(t, desc1.objects[0].additional != rules.NONE)

	// 2. >64 distinct member names collapse to open map
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	strings.write_byte(&b, '{')
	for i in 0 ..< 70 {
		if i > 0 {
			strings.write_byte(&b, ',')
		}
		fmt.sbprintf(&b, `"k%d": %d`, i, i)
	}
	strings.write_byte(&b, '}')
	d_wide := built(t, strings.to_string(b))
	defer tape.destroy_document(&d_wide)
	inf_wide := schema.Inferred{}
	defer schema.inferred_destroy(&inf_wide)
	testing.expect_value(t, schema.infer_document(&inf_wide, &d_wide), nil)
	desc_wide, _ := schema.inferred(&inf_wide)
	defer rules.description_destroy(&desc_wide)
	testing.expect(t, len(desc_wide.objects[0].members) == 0)
	testing.expect(t, desc_wide.objects[0].additional != rules.NONE)

	// 3. Two documents inferred into one summary
	a: schema.Inferred
	defer schema.inferred_destroy(&a)
	da := built(t, `{"x": 1, "y": "hi"}`)
	db := built(t, `{"x": 2, "z": true}`)
	defer tape.destroy_document(&da)
	defer tape.destroy_document(&db)
	testing.expect_value(t, schema.infer_document(&a, &da), nil)
	testing.expect_value(t, schema.infer_document(&a, &db), nil)
	dm, _ := schema.inferred(&a)
	defer rules.description_destroy(&dm)
	cm, cerr := schema.compile_description(&dm)
	defer schema.error_destroy(&cerr)
	testing.expect_value(t, cerr.kind, schema.Error_Kind.None)
	defer schema.destroy(cm)
	expect_valid(t, cm, `{"x": 1, "y": "hi"}`, true)
	expect_valid(t, cm, `{"x": 2, "z": true}`, true)
	expect_valid(t, cm, `{"x": 3}`, true) // y and z are optional, x is required
	expect_valid(t, cm, `{"y": "hi"}`, false) // missing required x
}

@(private = "file")
built_xml :: proc(t: ^testing.T, text: string, loc := #caller_location) -> tape.Document {
	doc, err := xml.build(transmute([]u8)text)
	testing.expectf(t, err == nil, "xml.build failed on %q: %v", text, err, loc = loc)
	return doc
}

@(test)
infer_repeated_names_read_as_arrays :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// A markup text reads a repeated member name as one array in document order, and its format records attributes.
	gdoc := built_xml(t, `<book><tag>a</tag><tag>b</tag></book>`)
	defer tape.destroy_document(&gdoc)

	inf := schema.Inferred{}
	defer schema.inferred_destroy(&inf)
	testing.expect_value(t, schema.infer_document(&inf, &gdoc), nil)
	desc, ierr := schema.inferred(&inf)
	testing.expect_value(t, ierr, nil)
	defer rules.description_destroy(&desc)

	root := desc.nodes[desc.root]
	testing.expect(t, root.object >= 0)
	book_node: rules.Node_Index = rules.NONE
	for m in desc.objects[root.object].members {
		if m.name == "book" {
			book_node = m.node
		}
	}
	testing.expect(t, book_node != rules.NONE)
	book := desc.nodes[book_node]
	testing.expect(t, book.object >= 0)
	saw_tag_arr := false
	for m in desc.objects[book.object].members {
		if m.name == "tag" {
			saw_tag_arr = .Array in desc.nodes[m.node].kinds
		}
	}
	testing.expect(t, saw_tag_arr)

	// A document of single names round-trips directly through `compile_description` -> `valid_document`.
	edoc := built_xml(t, `<book><title>Dune</title><year>1965</year></book>`)
	defer tape.destroy_document(&edoc)
	einf := schema.Inferred{}
	defer schema.inferred_destroy(&einf)
	testing.expect_value(t, schema.infer_document(&einf, &edoc), nil)
	edesc, eierr := schema.inferred(&einf)
	testing.expect_value(t, eierr, nil)
	defer rules.description_destroy(&edesc)
	c, cerr := schema.compile_description(&edesc)
	defer schema.error_destroy(&cerr)
	testing.expect_value(t, cerr.kind, schema.Error_Kind.None)
	defer schema.destroy(c)
	testing.expect(t, valid_document(c, &edoc))
}

@(test)
infer_deep_10000_levels_explicit_stack :: proc(t: ^testing.T) {
	testkit.deadline(t)
	when ODIN_OS == .Windows {
		DEPTH :: 10_000
		b := strings.builder_make(0, DEPTH * 6 + 8)
		defer strings.builder_destroy(&b)
		for _ in 0 ..< DEPTH {
			strings.write_string(&b, `{"a":`)
		}
		strings.write_string(&b, `42`)
		for _ in 0 ..< DEPTH {
			strings.write_byte(&b, '}')
		}
		doc, berr := build_text(strings.to_string(b), .Json, {budget = {depth = DEPTH + 16}})
		testing.expectf(t, berr == nil, "build of 10k levels failed: %v", berr)
		if berr != nil {
			return
		}
		defer tape.destroy_document(&doc)

		inf := schema.Inferred{ranges = true}
		defer schema.inferred_destroy(&inf)
		testing.expect_value(t, schema.infer_document(&inf, &doc), nil)

		desc, ierr := schema.inferred(&inf)
		testing.expect_value(t, ierr, nil)
		defer rules.description_destroy(&desc)
		testing.expect_value(t, len(desc.nodes), DEPTH + 1)
	}
}

@(test)
infer_duplicate_policy_follows_the_format_not_its_attribute_fact :: proc(t: ^testing.T) {
	testkit.deadline(t)
	doc := built_xml(t, `<r><a>1</a><a>x</a></r>`)
	defer tape.destroy_document(&doc)
	inf := schema.Inferred{}
	defer schema.inferred_destroy(&inf)
	testing.expect_value(t, schema.infer_document(&inf, &doc), nil)
	desc, ierr := schema.inferred(&inf)
	testing.expect_value(t, ierr, nil)
	defer rules.description_destroy(&desc)
	root := desc.nodes[desc.root]
	testing.expect(t, root.object >= 0)
	for m in desc.objects[root.object].members {
		if m.name == "a" { testing.expect(t, .Array in desc.nodes[m.node].kinds) }
	}
}

@(test)
infer_refuses_a_partial_container :: proc(t: ^testing.T) {
	testkit.deadline(t)
	doc := built(t, `{"a": 1}`)
	defer tape.destroy_document(&doc)
	doc.nodes[0].spelling |= tape.CONTAINER_PARTIAL
	inf := schema.Inferred{}
	defer schema.inferred_destroy(&inf)
	testing.expect_value(t, schema.infer_document(&inf, &doc), runtime.Allocator_Error.Invalid_Argument)
}

@(test)
infer_byte_strings_leave_the_length_range_open :: proc(t: ^testing.T) {
	testkit.deadline(t)
	doc := built(t, `["ab", "abcdefghij"]`)
	defer tape.destroy_document(&doc)
	doc.nodes[2].kind = .Bytes
	inf := schema.Inferred{ranges = true}
	defer schema.inferred_destroy(&inf)
	testing.expect_value(t, schema.infer_document(&inf, &doc), nil)
	desc, ierr := schema.inferred(&inf)
	testing.expect_value(t, ierr, nil)
	defer rules.description_destroy(&desc)
	items := desc.nodes[desc.arrays[desc.nodes[desc.root].array].items]
	testing.expect_value(t, items.rules.max_length, nil)
	testing.expect_value(t, items.rules.min_length, 0)
}

@(test)
infer_refuses_a_markup_scan_that_kept_no_facts :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// A scan without facts drops a markup document's attributes, which would read as an element with none.
	doc := built_xml(t, `<book id="1"><tag>a</tag></book>`)
	defer tape.destroy_document(&doc)
	scan := tape.Partial{facts = false}
	doc.partial = &scan
	defer doc.partial = nil
	inf := schema.Inferred{}
	defer schema.inferred_destroy(&inf)
	testing.expect_value(t, schema.infer_document(&inf, &doc), runtime.Allocator_Error.Invalid_Argument)

	scan.facts = true
	kept := schema.Inferred{}
	defer schema.inferred_destroy(&kept)
	testing.expect_value(t, schema.infer_document(&kept, &doc), nil)
}

@(test)
infer_xml_markup_document :: proc(t: ^testing.T) {
	testkit.deadline(t)
	xdoc, xerr := xml.build(transmute([]u8)string(`<book id="1"><tag>a</tag><tag>b</tag></book>`))
	testing.expect(t, xerr == nil)
	defer tape.destroy_document(&xdoc)

	inf := schema.Inferred{}
	defer schema.inferred_destroy(&inf)
	testing.expect_value(t, schema.infer_document(&inf, &xdoc), nil)
	desc, ierr := schema.inferred(&inf)
	testing.expect_value(t, ierr, nil)
	defer rules.description_destroy(&desc)

	// Verify inferred XML structure: root object has `book`, whose members include
	// `id` marked as `.Attribute` and `tag` collected as an array of strings.
	root := desc.nodes[desc.root]
	testing.expect(t, root.object >= 0)
	book_node: rules.Node_Index = rules.NONE
	for m in desc.objects[root.object].members {
		if m.name == "book" {
			book_node = m.node
		}
	}
	testing.expect(t, book_node != rules.NONE)
	book := desc.nodes[book_node]
	testing.expect(t, book.object >= 0)
	saw_attr := false
	saw_tag_arr := false
	for m in desc.objects[book.object].members {
		if m.name == "id" {
			saw_attr = desc.nodes[m.node].rules.markup == .Attribute
		}
		if m.name == "tag" {
			saw_tag_arr = .Array in desc.nodes[m.node].kinds
		}
	}
	testing.expect(t, saw_attr)
	testing.expect(t, saw_tag_arr)

	// Element-only XML document round-trips directly through `compile_description` -> `valid_document`.
	edoc, eerr := xml.build(transmute([]u8)string(`<book><title>Dune</title><year>1965</year></book>`))
	testing.expect(t, eerr == nil)
	defer tape.destroy_document(&edoc)
	einf := schema.Inferred{}
	defer schema.inferred_destroy(&einf)
	testing.expect_value(t, schema.infer_document(&einf, &edoc), nil)
	edesc, eierr := schema.inferred(&einf)
	testing.expect_value(t, eierr, nil)
	defer rules.description_destroy(&edesc)
	c, cerr := schema.compile_description(&edesc)
	defer schema.error_destroy(&cerr)
	testing.expect_value(t, cerr.kind, schema.Error_Kind.None)
	defer schema.destroy(c)
	testing.expect(t, valid_document(c, &edoc))
}

@(test)
infer_dsv_tabular_column_names :: proc(t: ^testing.T) {
	testkit.deadline(t)
	csv := "name,age\nAda,36\nGrace,85\n"
	doc, berr := dsv.build(transmute([]u8)csv, .Csv)
	testing.expect(t, berr == nil)
	defer tape.destroy_document(&doc)

	inf := schema.Inferred{}
	defer schema.inferred_destroy(&inf)
	testing.expect_value(t, schema.infer_document(&inf, &doc), nil)

	desc, ierr := schema.inferred(&inf)
	testing.expect_value(t, ierr, nil)
	defer rules.description_destroy(&desc)

	root := desc.nodes[desc.root]
	testing.expect(t, .Array in root.kinds && root.array >= 0)
	item_idx := desc.arrays[root.array].items
	testing.expect(t, item_idx != rules.NONE)
	item := desc.nodes[item_idx]
	testing.expect(t, .Object in item.kinds && item.object >= 0)
	saw_name, saw_age := false, false
	for m in desc.objects[item.object].members {
		if m.name == "name" {
			saw_name = true
		}
		if m.name == "age" {
			saw_age = true
		}
	}
	testing.expect(t, saw_name)
	testing.expect(t, saw_age)

	c, cerr := schema.compile_description(&desc)
	defer schema.error_destroy(&cerr)
	testing.expect_value(t, cerr.kind, schema.Error_Kind.None)
	defer schema.destroy(c)
	testing.expect(t, valid_document(c, &doc))
}

// Builds each text on this frame and infers from it through a caller's `Inferred`, which keeps nothing of the document.
@(private = "file")
infer_texts :: proc(t: ^testing.T, inf: ^schema.Inferred, texts: ..string) {
	for text in texts {
		doc := built(t, text)
		testing.expect_value(t, schema.infer_document(inf, &doc), nil)
		tape.destroy_document(&doc)
	}
}

@(test)
infer_reads_documents_held_on_the_callers_frame :: proc(t: ^testing.T) {
	testkit.deadline(t)
	inf: schema.Inferred
	defer schema.inferred_destroy(&inf)
	infer_texts(t, &inf, `{"a": [1, 2]}`, `{"a": [3], "b": "x"}`)
	d, err := schema.inferred(&inf)
	testing.expect_value(t, err, nil)
	defer rules.description_destroy(&d)
	testing.expect(t, .Object in d.nodes[d.root].kinds, "the root of two objects is not an object")
}
