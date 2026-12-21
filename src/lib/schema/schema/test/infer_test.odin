// Explicit-stack schema inference (`infer_document`, `inferred`), including 10,000-level
// deep nesting, map collapse, ranges, repeated names read as arrays, and infer -> compile -> check roundtrips.
package schema_test

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"
import "stury:lib/schema/schema"
import "stury:testkit/mock"
import "stury:testkit/util"

@(test)
infer_roundtrip_required_optional_and_ranges :: proc(t: ^testing.T) {
	util.deadline(t)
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
	util.deadline(t)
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
	// `inferred()` must not mutate `inf_int` into collapsed state.
	d_name := built(t, `{"name": "c"}`)
	defer tape.destroy_document(&d_name)
	testing.expect_value(t, schema.infer_document(&inf_int, &d_name), nil)
	desc2, _ := schema.inferred(&inf_int)
	defer rules.description_destroy(&desc2)
	testing.expect_value(t, len(desc2.objects[0].members), 3)
	testing.expect_value(t, desc2.objects[0].additional, rules.NONE)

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

@(test)
infer_repeated_names_read_as_arrays :: proc(t: ^testing.T) {
	util.deadline(t)
	// A markup text reads a repeated member name as one array in document order, and its format records attributes.
	markup := mock.GROUP_FMT
	markup.facts = {.Attribute}
	gdoc := built(t, `{"book": {"tag": "a", "tag": "b"}}`, &markup)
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
	for m in desc.objects[root.object].members { if m.name == "book" { book_node = m.node } }
	testing.expect(t, book_node != rules.NONE)
	book := desc.nodes[book_node]
	testing.expect(t, book.object >= 0)
	saw_tag_arr := false
	for m in desc.objects[book.object].members { if m.name == "tag" { saw_tag_arr = .Array in desc.nodes[m.node].kinds } }
	testing.expect(t, saw_tag_arr)

	// A document of single names round-trips directly through `compile_description` -> `valid_document`.
	edoc := built(t, `{"book": {"title": "Dune", "year": "1965"}}`, &markup)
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
	util.deadline(t)
	DEPTH :: 10_000
	// Build the 10k-level nested object tape directly (avoiding recursive `mock.build_text`,
	// which overflows Windows' 1 MiB worker stack at `-o:minimal`) so `infer_document` and
	// `inferred` run on the default test thread stack across all platforms.
	src := transmute([]u8)string("a42")
	nodes := make([]tape.Node, 2 * DEPTH + 1)
	for i in 0 ..< DEPTH {
		nodes[2 * i] = {kind = .Object, role = .Value, lo = 0, n = u32(2 * (DEPTH - i) + 1), spelling = 1}
		nodes[2 * i + 1] = {kind = .String, role = .Key, lo = 0, n = 1}
	}
	nodes[2 * DEPTH] = {kind = .Number, role = .Value, lo = 1, n = 2}
	doc := tape.Document{src = src, nodes = nodes, format = &mock.FMT, allocator = context.allocator}
	defer tape.destroy_document(&doc)

	inf := schema.Inferred{ranges = true}
	defer schema.inferred_destroy(&inf)
	testing.expect_value(t, schema.infer_document(&inf, &doc), nil)

	desc, ierr := schema.inferred(&inf)
	testing.expect_value(t, ierr, nil)
	defer rules.description_destroy(&desc)
	testing.expect_value(t, len(desc.nodes), DEPTH + 1)
}

@(test)
infer_duplicate_policy_follows_the_format_not_its_attribute_fact :: proc(t: ^testing.T) {
	util.deadline(t)
	doc := built(t, `{"a": 1, "a": "x"}`, &mock.GROUP_FMT)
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
	util.deadline(t)
	doc := built(t, `{"a": 1}`)
	defer tape.destroy_document(&doc)
	mock.mark_partial(&doc, 0)
	inf := schema.Inferred{}
	defer schema.inferred_destroy(&inf)
	testing.expect_value(t, schema.infer_document(&inf, &doc), runtime.Allocator_Error.Invalid_Argument)
}

@(test)
infer_byte_strings_leave_the_length_range_open :: proc(t: ^testing.T) {
	util.deadline(t)
	doc := built(t, `["ab", "abcdefghij"]`)
	defer tape.destroy_document(&doc)
	mock.mark_bytes(&doc, 2)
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
	util.deadline(t)
	// A scan without facts drops a markup document's attributes, which would read as an element with none.
	markup := mock.GROUP_FMT
	markup.facts = {.Attribute}
	doc := built(t, `{"book": {"tag": "a"}}`, &markup)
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
infer_number_oom_propagates_to_inferred :: proc(t: ^testing.T) {
	util.deadline(t)
	// A >512-byte non-canonical number (leading '+') forces heap allocation inside `rules.value_number_text`.
	b := strings.builder_make(context.temp_allocator)
	strings.write_byte(&b, '+')
	for _ in 0 ..< 600 { strings.write_byte(&b, '9') }
	big_num := strings.to_string(b)
	nodes := [1]tape.Token{{kind = .Number, role = .Value, lo = 0, n = u32(len(big_num))}}
	doc := tape.Document{src = transmute([]u8)big_num, nodes = nodes[:]}

	saw_oom := false
	for fail_at in 0 ..< 64 {
		f := util.Failing{backing = context.allocator, fail_at = fail_at}
		fa := util.failing_allocator(&f)
		inf := schema.Inferred{ranges = true}
		defer schema.inferred_destroy(&inf)
		err := schema.infer_document(&inf, &doc, allocator = fa)
		if err == .Out_Of_Memory {
			saw_oom = true
			d, derr := schema.inferred(&inf)
			if derr == nil { rules.description_destroy(&d) }
			testing.expect_value(t, derr, runtime.Allocator_Error.Out_Of_Memory)
		} else {
			testing.expect_value(t, err, runtime.Allocator_Error.None)
			d, derr := schema.inferred(&inf)
			testing.expect_value(t, derr, runtime.Allocator_Error.None)
			defer rules.description_destroy(&d)
			testing.expect(t, .Integer in d.nodes[d.root].kinds)
			break
		}
	}
	testing.expect(t, saw_oom, "expected at least one OOM during long-number inference")
}

@(test)
infer_document_with_nil_format_object :: proc(t: ^testing.T) {
	util.deadline(t)
	src := `{"a":1}`
	nodes := [3]tape.Token{
		{kind = .Object, role = .Value, lo = 0, n = 3, spelling = 1},
		{kind = .String, role = .Key, lo = 2, n = 1, spelling = tape.SPELLING_ASCII},
		{kind = .Number, role = .Value, lo = 5, n = 1, spelling = tape.SPELLING_ASCII},
	}
	doc := tape.Document{src = transmute([]u8)src, nodes = nodes[:]}
	inf := schema.Inferred{}
	defer schema.inferred_destroy(&inf)
	testing.expect_value(t, schema.infer_document(&inf, &doc), runtime.Allocator_Error.None)
	desc, derr := schema.inferred(&inf)
	testing.expect_value(t, derr, runtime.Allocator_Error.None)
	defer rules.description_destroy(&desc)
	root := desc.nodes[desc.root]
	testing.expect(t, root.object >= 0 && len(desc.objects[root.object].members) == 1)
	testing.expect_value(t, desc.objects[root.object].members[0].name, "a")

	// Binary format numeric payloads must not be read as ASCII decimal src bytes.
	bfmt := mock.BINARY_FMT
	bfmt.number = proc "contextless" (_: []u8, _: tape.Token) -> spell.Number { return {bits = 875770417, kind = .Int} }
	bnodes := [1]tape.Token{{kind = .Number, role = .Value, lo = 0, n = 4, spelling = 2}}
	bdoc := tape.Document{src = transmute([]u8)string("1234"), nodes = bnodes[:], format = &bfmt}
	binf := schema.Inferred{ranges = true}; defer schema.inferred_destroy(&binf)
	testing.expect_value(t, schema.infer_document(&binf, &bdoc), runtime.Allocator_Error.None)
	bdesc, bderr := schema.inferred(&binf); defer rules.description_destroy(&bdesc)
	testing.expect_value(t, bderr, runtime.Allocator_Error.None)
	testing.expect_value(t, bdesc.nodes[bdesc.root].rules.minimum, "875770417")
}
