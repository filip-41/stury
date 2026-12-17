package jsonpath_tests

import "core:testing"
import "stury:formats/cbor"
import "stury:formats/json"
import "stury:formats/toml"
import "stury:formats/xml"
import "stury:lang/jsonpath"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:testkit"

@(private = "file")
eval_doc_expect :: proc(t: ^testing.T, prog: ^jsonpath.Program, doc: tape.Document, want_vals: []string, want_paths: []string = nil, loc := #caller_location) {
	col, end, _ := eval_doc(t, prog, doc, {want_paths = len(want_paths) > 0}, 0, loc)
	defer destroy_collected(&col)
	expect_collected(t, "eval_doc", &col, end, want_vals, want_paths, len(want_paths) > 0, loc)
}

// Multi-format independence: one compiled JSONPath runs over JSON, TOML, and XML documents through `stury:lib/query`.
@(test)
multi_format_json_toml_xml :: proc(t: ^testing.T) {
	testkit.deadline(t)

	prog, cerr := jsonpath.compile(`$.server[?@.port >= 8000].host`)
	testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
	defer jsonpath.destroy_program(prog)

	// 1. JSON
	{
		doc, err := json.build(transmute([]u8)string(`{"server":[{"host":"a.local","port":80},{"host":"b.local","port":8080},{"host":"c.local","port":9000}]}`), .Json)
		testing.expect(t, err == nil)
		defer tape.destroy(&doc)
		eval_doc_expect(t, prog, doc, {`"b.local"`, `"c.local"`}, {`$['server'][1]['host']`, `$['server'][2]['host']`})
	}

	// 2. TOML
	{
		toml_src := `
[[server]]
host = "a.local"
port = 80

[[server]]
host = "b.local"
port = 8080

[[server]]
host = "c.local"
port = 9000
`
		doc, err := toml.build(transmute([]u8)toml_src)
		testing.expect(t, err == nil)
		defer tape.destroy(&doc)
		eval_doc_expect(t, prog, doc, {`"b.local"`, `"c.local"`}, {`$['server'][1]['host']`, `$['server'][2]['host']`})
	}

	// 3. XML
	{
		xml_src := `<config><server><host>a.local</host><port>80</port></server><server><host>b.local</host><port>8080</port></server></config>`
		xprog, xerr := jsonpath.compile(`$.config.server[?@.host == "b.local"].port`)
		testing.expect_value(t, xerr.kind, query.Compile_Error_Kind.None)
		defer jsonpath.destroy_program(xprog)

		doc, err := xml.build(transmute([]u8)xml_src)
		testing.expect(t, err == nil)
		defer tape.destroy(&doc)
		eval_doc_expect(t, xprog, doc, {`"8080"`})
	}
}

// Reusable `Run` across multiple documents without leaks.
@(test)
reusable_run_across_documents :: proc(t: ^testing.T) {
	testkit.deadline(t)
	prog, cerr := jsonpath.compile(`$.items[?match(@.name, "[a-z]+")].id`)
	testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
	defer jsonpath.destroy_program(prog)

	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer {
		testing.expect_value(t, query.heap_live(&h), u64(0))
		query.heap_destroy(&h)
	}

	run: jsonpath.Run
	jsonpath.run_init(&run, prog, &h, {want_paths = true})
	defer jsonpath.run_destroy(&run)

	Case :: struct {
		src:   string,
		vals:  []string,
		paths: []string,
	}
	cases := [?]Case{
		{`{"items":[{"id":1,"name":"foo"},{"id":2,"name":"BAR"}]}`, {"1"}, {`$['items'][0]['id']`}},
		{`{"items":[{"id":3,"name":"baz"},{"id":4,"name":"qux"}]}`, {"3", "4"}, {`$['items'][0]['id']`, `$['items'][1]['id']`}},
	}

	for c in cases {
		doc, err := json.build(transmute([]u8)c.src, .Json)
		testing.expect(t, err == nil)
		defer tape.destroy(&doc)
		root, _ := query.document_value(&h, doc, false)
		col := collected_init(&h)
		end := jsonpath.run_value(&run, root, collect_cb, &col)
		query.release(&h, root)
		expect_collected(t, "reuse", &col, end, c.vals, c.paths, true)
		destroy_collected(&col)
	}
}

@(test)
cbor_bytes_length_equality_and_comparison :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// CBOR: {"items": [{"id": 1, "raw": h'0102'}, {"id": 2, "raw": h'01ff'}, {"id": 3, "raw": "0102"}], "ref": h'0102'}
	cbor_src := [?]u8{
		0xA2,
		0x65, 'i', 't', 'e', 'm', 's', 0x83,
			0xA2, 0x62, 'i', 'd', 0x01, 0x63, 'r', 'a', 'w', 0x42, 0x01, 0x02,
			0xA2, 0x62, 'i', 'd', 0x02, 0x63, 'r', 'a', 'w', 0x42, 0x01, 0xFF,
			0xA2, 0x62, 'i', 'd', 0x03, 0x63, 'r', 'a', 'w', 0x64, '0', '1', '0', '2',
		0x63, 'r', 'e', 'f', 0x42, 0x01, 0x02,
	}
	doc, derr := cbor.build(cbor_src[:])
	testing.expect(t, derr == nil)
	defer tape.destroy(&doc)

	Case :: struct {
		q:    string,
		want: []string,
	}
	cases := [?]Case{
		{`$.items[?@.raw == $.ref].id`, {"1"}},          // bytes == bytes, not string
		{`$.items[?length(@.raw) == 2].id`, {"1", "2"}}, // 2-byte payloads, not 4-char string
		{`$.items[?$.ref < @.raw].id`, {"2"}},           // 0x0102 < 0x01ff
	}
	for c in cases {
		prog, cerr := jsonpath.compile(c.q)
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
		defer jsonpath.destroy_program(prog)
		eval_doc_expect(t, prog, doc, c.want)
	}
}
