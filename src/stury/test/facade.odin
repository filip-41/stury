package stury_tests

import "base:runtime"
import "core:bytes"
import "core:strings"
import "core:testing"
import "stury:formats/cbor"
import "stury:formats/dsv"
import "stury:formats/html"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:formats/msgpack"
import "stury:stury"
import "stury:testkit"
import "stury:formats/toml"
import "stury:formats/xml"
import "stury:formats/yaml"

@(test)
facade_alias_smoke :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Re-exported format lookup/detection + universal validate/build/write/format/find/scan smoke.
	e, ok := stury.format_by_name("json")
	testing.expect(t, ok && e.id == .Json)
	_, bad_name := stury.format_by_name("nonexistent")
	testing.expect(t, !bad_name)
	ep, fr, pok := stury.format_of_path("logs.ndjson.zst")
	testing.expect(t, pok && ep.id == .Json && fr == .Lines)
	_, _, bad_path := stury.format_of_path("README")
	testing.expect(t, !bad_path)
	ed, _, dok := stury.detect_format(transmute([]u8)string(`{"a":1}`))
	testing.expect(t, dok && ed.id == .Json)

	toml_src := transmute([]u8)string("[user]\nname = \"ada\"\nid = 7\n")
	testing.expect_value(t, stury.validate(toml_src, toml.Spec.Toml_1_0), stury.Error(nil))
	doc, berr := stury.build(toml_src, toml.Spec.Toml_1_0)
	testing.expect_value(t, berr, stury.Error(nil))
	defer stury.destroy(&doc)

	out, _, werr := stury.write(&doc, json.Spec.Json)
	testing.expect_value(t, werr, stury.Write_Error(nil))
	defer delete(out)
	testing.expect_value(t, string(out), `{"user":{"name":"ada","id":7}}`)

	buf: bytes.Buffer
	bytes.buffer_init_allocator(&buf, 0, 64)
	defer bytes.buffer_destroy(&buf)
	_, wterr := stury.write(bytes.buffer_to_stream(&buf), &doc, json.Spec.Json)
	testing.expect_value(t, wterr, stury.Write_Error(nil))
	testing.expect_value(t, bytes.buffer_to_string(&buf), string(out))

	bytes.buffer_reset(&buf)
	_, ferr := stury.format(bytes.buffer_to_stream(&buf), toml_src, toml.Spec.Toml_1_0, json.Spec.Json)
	testing.expect_value(t, ferr, stury.Format_Error(nil))
	testing.expect_value(t, bytes.buffer_to_string(&buf), string(out))

	path := [?]tape.Step{tape.Name("user"), tape.Name("name")}
	ans, find_err := stury.find(out, path[:], json.Spec.Json)
	testing.expect(t, find_err == nil && ans.outcome == .Found && ans.kind == .String)
	dem, derr := tape.demand_of({path[:]})
	testing.expect_value(t, derr, nil)
	defer stury.destroy(&dem)
	sdoc, serr := stury.scan(out, &dem, json.Spec.Json)
	testing.expect_value(t, serr, stury.Error(nil))
	defer stury.destroy(&sdoc)
	node, pres, has := tape.answer(tape.Reader{doc = &sdoc}, 0, 0)
	testing.expect(t, has && pres == .Found && string(tape.span_bytes(&sdoc, sdoc.nodes[node].lo, sdoc.nodes[node].n)) == "ada")
}

@(private = "file")
expect_comments :: proc(t: ^testing.T, doc: ^stury.Document, want: []string, loc := #caller_location) {
	cs, err := stury.comments(doc)
	testing.expect_value(t, err, nil, loc = loc)
	defer delete(cs)
	testing.expect_value(t, len(cs), len(want), loc = loc)
	for w, i in want {
		if i < len(cs) {
			testing.expect_value(t, cs[i].text, w, loc = loc)
		}
	}
}

@(test)
doc_facts_comments_attributes_and_css :: proc(t: ^testing.T) {
	testkit.deadline(t)

	jcdoc, jcerr := stury.build(transmute([]u8)string("// head comment\n{\"a\": 1 /* inline */}\n"), json.Spec.Jsonc)
	tdoc, terr := stury.build(transmute([]u8)string("# toml header\na = 1 # tail\n"), toml.Spec.Toml_1_0)
	xdoc, xerr := stury.build(transmute([]u8)string(`<lib><!-- shelf --><book id="b1" class="story featured" title="A &amp; B"><title>Ada</title></book><note/></lib>`), xml.Spec.Xml)
	jdoc, jerr := stury.build(transmute([]u8)string(`{"a":1}`), json.Spec.Json)
	defer stury.destroy(&jcdoc)
	defer stury.destroy(&tdoc)
	defer stury.destroy(&xdoc)
	defer stury.destroy(&jdoc)
	testing.expect(t, jcerr == nil && terr == nil && xerr == nil && jerr == nil)

	// Facts belong to the document.
	testing.expect(t, stury.doc_facts(&jcdoc) & tape.COMMENTS != {})
	testing.expect(t, stury.doc_facts(&tdoc) & tape.COMMENTS != {})
	testing.expect(t, .Attribute in stury.doc_facts(&xdoc) && stury.doc_facts(&xdoc) & tape.COMMENTS != {})
	testing.expect_value(t, stury.doc_facts(&jdoc), tape.Facts{})
	testing.expect_value(t, stury.doc_facts(nil), tape.Facts{})

	// `comments` works uniformly across all formats.
	expect_comments(t, &jcdoc, {"head comment", "inline"})
	expect_comments(t, &tdoc, {"toml header", "tail"})
	expect_comments(t, &xdoc, {"shelf"})
	expect_comments(t, &jdoc, {})

	// `css` selects on XML and cleanly returns ok=false on JSON/TOML or invalid selectors.
	hits, ok := stury.css(&xdoc, "book.story")
	testing.expect(t, ok && len(hits.matches) == 1)
	defer stury.destroy(&hits)

	attrs, aerr := stury.attributes(&xdoc, hits.matches[0].value)
	testing.expect_value(t, aerr, nil)
	defer stury.destroy(attrs)
	testing.expect_value(t, len(attrs), 3)
	testing.expect(t, attrs[0].name == "id" && attrs[0].value == "b1" && attrs[2].name == "title" && attrs[2].value == "A & B")

	// Non-markup documents cleanly return empty attributes and `css` ok=false.
	no_attrs, naerr := stury.attributes(&jdoc, tape.ROOT)
	testing.expect(t, naerr == nil && len(no_attrs) == 0)
	_, j_css_ok := stury.css(&jdoc, "book")
	_, t_css_ok := stury.css(&tdoc, "book")
	_, bad_css_ok := stury.css(&xdoc, "book[invalid=")
	testing.expect(t, !j_css_ok && !t_css_ok && !bad_css_ok)

	// Writing reports dropped facts accurately.
	out_json, dropped, werr := stury.write(&jcdoc, json.Spec.Json)
	testing.expect_value(t, werr, stury.Write_Error(nil))
	defer delete(out_json)
	testing.expect(t, dropped & tape.COMMENTS != {})

	// YAML comments + Failsafe dialect, and HTML5 CSS selection + attributes.
	yaml_src := transmute([]u8)string("# note\nuser:\n  name: ada\n  age: 36\n")
	ydoc, yerr := stury.build(yaml_src, yaml.Spec.Yaml_1_2)
	testing.expect_value(t, yerr, stury.Error(nil))
	defer stury.destroy(&ydoc)
	expect_comments(t, &ydoc, {"note"})

	fs_doc, fs_err := stury.build(yaml_src, yaml.Spec.Yaml_1_2, {format = tape.Yaml_Options{dialect = .Failsafe}})
	testing.expect_value(t, fs_err, stury.Error(nil))
	defer stury.destroy(&fs_doc)
	fs_json, _, fsw_err := stury.write(&fs_doc, json.Spec.Json)
	testing.expect_value(t, fsw_err, stury.Write_Error(nil))
	defer delete(fs_json)
	testing.expect(t, strings.contains(string(fs_json), `"36"`))

	hdoc, herr := stury.build(transmute([]u8)string(`<!DOCTYPE html><html><body><div class="card" data-id="7"><svg viewBox="0 0 10 10"><foreignObject/></svg><p>ada</p></div></body></html>`), html.Spec.Html)
	testing.expect_value(t, herr, stury.Error(nil))
	defer stury.destroy(&hdoc)
	hhits, hok := stury.css(&hdoc, `DIV.card[DATA-ID="7"]`)
	testing.expect(t, hok && len(hhits.matches) == 1)
	defer stury.destroy(&hhits)
	hattrs, haerr := stury.attributes(&hdoc, hhits.matches[0].value)
	testing.expect_value(t, haerr, nil)
	defer stury.destroy(hattrs)
	testing.expect_value(t, len(hattrs), 2)
	svghits, svgok := stury.css(&hdoc, "svg[viewBox] > foreignObject")
	testing.expect(t, svgok && len(svghits.matches) == 1)
	defer stury.destroy(&svghits)
	svg_ci_hits, svg_ci_ok := stury.css(&hdoc, "svg[viewbox] > foreignobject")
	testing.expect(t, svg_ci_ok && len(svg_ci_hits.matches) == 0)
	defer stury.destroy(&svg_ci_hits)
	expect_jq(t, `[css("DIV.card > P")]`, transmute([]u8)string(`<!DOCTYPE html><html><body><div class="card"><p>ada</p></div></body></html>`), html.Spec.Html, {`["ada"]`})
}

@(test)
html_foreign_attributes_and_xml_namespaces :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// HTML foreign SVG/MathML attribute name adjustment and HTML attribute case folding through `stury.attributes`.
	html_src := transmute([]u8)string(`<!DOCTYPE html><html><body><div DATA-ID="A &amp; B"><svg viewbox="0 0 10 10" preserveaspectratio="xMidYMid"><foreignObject/></svg><math><annotation-xml definitionurl="https://example.test/def"/></math></div></body></html>`)
	hdoc, herr := stury.build(html_src, html.Spec.Html)
	testing.expect_value(t, herr, stury.Error(nil))
	defer stury.destroy(&hdoc)

	checker := Exact_Size_Checker{backing = context.allocator, sizes = make(map[rawptr]int)}
	defer delete(checker.sizes)
	checked_alloc := runtime.Allocator{procedure = exact_size_alloc_proc, data = &checker}

	// Uppercase HTML attribute name folds to lowercase; entity value decodes cleanly with exact-size free.
	div_hits, div_ok := stury.css(&hdoc, "div")
	testing.expect(t, div_ok && len(div_hits.matches) == 1)
	defer stury.destroy(&div_hits)
	div_attrs, daerr := stury.attributes(&hdoc, div_hits.matches[0].value, checked_alloc)
	testing.expect(t, daerr == nil && len(div_attrs) == 1)
	testing.expect_value(t, div_attrs[0].name, "data-id")
	testing.expect_value(t, div_attrs[0].value, "A & B")
	stury.destroy(div_attrs, checked_alloc)
	testing.expect(t, checker.mismatch == 0 && len(checker.sizes) == 0)

	// SVG foreign attributes adjust case (`viewbox` -> `viewBox`, `preserveaspectratio` -> `preserveAspectRatio`)
	// and element reports the SVG namespace URI.
	svg_hits, svg_ok := stury.css(&hdoc, "svg")
	testing.expect(t, svg_ok && len(svg_hits.matches) == 1)
	defer stury.destroy(&svg_hits)
	svg_node := svg_hits.matches[0].value
	svg_ns, svg_p := stury.namespace(&hdoc, svg_node)
	testing.expect(t, svg_p == .Found && svg_ns == tape.KNOWN_NAMESPACES[.Svg])

	svg_attrs, saerr := stury.attributes(&hdoc, svg_node, checked_alloc)
	testing.expect(t, saerr == nil && len(svg_attrs) == 2)
	testing.expect_value(t, svg_attrs[0].name, "viewBox")
	testing.expect_value(t, svg_attrs[0].value, "0 0 10 10")
	testing.expect_value(t, svg_attrs[1].name, "preserveAspectRatio")
	testing.expect_value(t, svg_attrs[1].value, "xMidYMid")
	stury.destroy(svg_attrs, checked_alloc)
	testing.expect(t, checker.mismatch == 0 && len(checker.sizes) == 0)

	// MathML foreign attribute adjusts case (`definitionurl` -> `definitionURL`) and reports the MathML namespace.
	math_hits, math_ok := stury.css(&hdoc, "annotation-xml")
	testing.expect(t, math_ok && len(math_hits.matches) == 1)
	defer stury.destroy(&math_hits)
	math_node := math_hits.matches[0].value
	math_ns, math_p := stury.namespace(&hdoc, math_node)
	testing.expect(t, math_p == .Found && math_ns == tape.KNOWN_NAMESPACES[.Mathml])

	math_attrs, maerr := stury.attributes(&hdoc, math_node, checked_alloc)
	testing.expect(t, maerr == nil && len(math_attrs) == 1)
	testing.expect_value(t, math_attrs[0].name, "definitionURL")
	testing.expect_value(t, math_attrs[0].value, "https://example.test/def")
	stury.destroy(math_attrs, checked_alloc)
	testing.expect(t, checker.mismatch == 0 && len(checker.sizes) == 0)

	// XML default namespace, prefixed namespace, nested override, and empty default undeclaration via `stury.namespace`.
	xml_src := transmute([]u8)string(`<root xmlns="urn:default" xmlns:p="urn:pref"><child/><p:item/><plain xmlns=""/></root>`)
	xdoc, xerr := stury.build(xml_src, xml.Spec.Xml)
	testing.expect_value(t, xerr, stury.Error(nil))
	defer stury.destroy(&xdoc)
	testing.expect(t, .Namespace in stury.doc_facts(&xdoc))

	r := tape.Reader{doc = &xdoc}
	root_node, rp := tape.member(r, tape.ROOT, "root")
	testing.expect(t, rp == .Found)
	ns_root, p_root := stury.namespace(&xdoc, root_node)
	testing.expect(t, p_root == .Found && ns_root == "urn:default")

	child_node, cp := tape.member(r, root_node, "child")
	testing.expect(t, cp == .Found)
	ns_child, p_child := stury.namespace(&xdoc, child_node)
	testing.expect(t, p_child == .Found && ns_child == "urn:default")

	pref_node, pp := tape.member(r, root_node, "{urn:pref}item")
	testing.expect(t, pp == .Found)
	ns_pref, p_pref := stury.namespace(&xdoc, pref_node)
	testing.expect(t, p_pref == .Found && ns_pref == "urn:pref")

	plain_node, plp := tape.member(r, root_node, "plain")
	testing.expect(t, plp == .Found)
	ns_plain, p_plain := stury.namespace(&xdoc, plain_node)
	testing.expect(t, p_plain == .Missing && ns_plain == "")
}

@(test)
universal_diff_schema_and_edit :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Facade smoke: `diff` (bytes & documents), `schema_compile` + `schema_compile_ddl`, `commit`/`commit_document`, `write_table`/`write_markdown`.
	j_src := transmute([]u8)string(`{"a":1,"b":"old"}`)
	t_src := transmute([]u8)string("a = 1\nb = \"new\"\n")
	dres, derr := stury.diff(j_src, json.Spec.Json, t_src, toml.Spec.Toml_1_0)
	testing.expect(t, derr == nil && len(dres.changes) == 1 && dres.changes[0].op == .Changed)
	stury.destroy_diff(&dres)

	jdoc, _ := stury.build(j_src, json.Spec.Json)
	defer stury.destroy(&jdoc)
	eq_res, eq_err := stury.diff(&jdoc, &jdoc)
	testing.expect(t, eq_err == nil && len(eq_res.changes) == 0)
	stury.destroy_diff(&eq_res)

	sc, scerr := stury.schema_compile(transmute([]u8)string(`{"type":"object","required":["a"],"properties":{"a":{"type":"integer","minimum":1}}}`))
	testing.expect_value(t, scerr.kind, .None)
	defer stury.schema_destroy(sc)
	r1 := stury.check_schema(j_src, json.Spec.Json, sc); defer stury.destroy_check_result(&r1)
	rdoc := stury.check_document(&jdoc, sc); defer stury.destroy_check_result(&rdoc)
	r_bad := stury.check_schema(transmute([]u8)string(`{"a":0}`), json.Spec.Json, sc); defer stury.destroy_check_result(&r_bad)
	testing.expect(t, r1.valid && rdoc.valid && !r_bad.valid)

	ddl_sc, ddl_err := stury.schema_compile_ddl(transmute([]u8)string("CREATE TABLE users (name VARCHAR(50) NOT NULL, age INT NOT NULL CHECK (age >= 0));\n"))
	testing.expect_value(t, ddl_err.kind, .None)
	defer stury.schema_destroy(ddl_sc)
	ry := stury.check_schema(transmute([]u8)string("name: ada\nage: 36\n"), yaml.Spec.Yaml_1_2, ddl_sc); defer stury.destroy_check_result(&ry)
	ry_bad := stury.check_schema(transmute([]u8)string("name: ada\nage: -1\n"), yaml.Spec.Yaml_1_2, ddl_sc); defer stury.destroy_check_result(&ry_bad)
	testing.expect(t, ry.valid && !ry_bad.valid)

	x_doc, _ := stury.build(transmute([]u8)string(`<r><a>1</a><b>2</b></r>`), xml.Spec.Xml)
	defer stury.destroy(&x_doc)
	x_ov: stury.Overlay
	testing.expect_value(t, stury.edit_init(&x_ov, &x_doc), stury.Edit_Error(nil))
	defer stury.edit_destroy(&x_ov)
	_, xsp_err := stury.set_path(&x_ov, {tape.Name("r"), tape.Name("b")}, stury.val_string("9"))
	testing.expect_value(t, xsp_err, stury.Edit_Error(nil))
	spliced_doc, sres, sc_err := stury.commit_document(&x_ov, xml.Spec.Xml)
	testing.expect(t, sc_err == nil && string(sres.bytes) == `<r><a>1</a><b>9</b></r>` && len(spliced_doc.nodes) > 0)
	stury.destroy(&spliced_doc)
	stury.destroy_commit_result(&sres)

	rows_doc, _ := stury.build(transmute([]u8)string(`[{"name":"ada","age":36},{"name":"bob","age":42}]`), json.Spec.Json)
	defer stury.destroy(&rows_doc)
	tbl, terr := stury.write_table(&rows_doc); defer delete(tbl)
	md, mderr := stury.write_markdown(&rows_doc); defer delete(md)
	testing.expect(t, terr == nil && strings.contains(string(tbl), "ada") && strings.contains(string(tbl), "42"))
	testing.expect(t, mderr == nil && strings.contains(string(md), "| name") && strings.contains(string(md), "---:"))
}

@(private = "file")
expect_jq :: proc(t: ^testing.T, expr: string, src: []u8, spec: stury.Spec, want: []string, opts := stury.Jq_Run_Options{}, want_err := stury.Query_Error.None, loc := #caller_location) {
	prog, errs := stury.jq_compile(expr)
	testing.expect_value(t, len(errs), 0, loc = loc)
	defer stury.jq_destroy(prog)
	col: Test_Collect
	defer test_collect_destroy(&col)
	res := stury.jq_run(prog, src, spec, test_emit, &col, opts)
	defer stury.jq_run_result_destroy(&res)
	testing.expect_value(t, res.err, want_err, loc = loc)
	if want_err == .None {
		assert_items_equal(t, col.items[:], want, loc = loc)
	}
}

@(private = "file")
expect_jp :: proc(t: ^testing.T, expr: string, src: []u8, spec: stury.Spec, want: []string, want_paths: []string = nil, opts := stury.Jsonpath_Eval_Options{}, limit := 0, want_err := stury.Query_Error.None, want_emitted := u64(0), check_emitted := false, loc := #caller_location) {
	prog, cerr := stury.jsonpath_compile(expr)
	testing.expect_value(t, cerr.kind, .None, loc = loc)
	defer stury.jsonpath_destroy(prog)
	col := Test_Collect{limit = limit}
	defer test_collect_destroy(&col)
	res := stury.jsonpath_eval(prog, src, spec, test_jp_emit, &col, opts)
	testing.expect_value(t, res.err, want_err, loc = loc)
	if check_emitted {
		testing.expect_value(t, res.emitted, want_emitted, loc = loc)
	}
	if want != nil {
		assert_items_equal(t, col.items[:], want, loc = loc)
	}
	if want_paths != nil {
		assert_items_equal(t, col.paths[:], want_paths, loc = loc)
	}
}

@(test)
query_jq_and_jsonpath_across_all_formats :: proc(t: ^testing.T) {
	testkit.deadline(t)

	json_src := transmute([]u8)string(`{"user":{"name":"ada","score":99}}`)
	toml_src := transmute([]u8)string("[user]\nname = \"ada\"\nscore = 99\n")
	xml_src := transmute([]u8)string(`<root><user><name>ada</name></user></root>`)
	csv_src := transmute([]u8)string("name,score\nada,99\n")
	cbor_src := [?]u8{0xA1, 0x64, 'u', 's', 'e', 'r', 0xA2, 0x64, 'n', 'a', 'm', 'e', 0x63, 'a', 'd', 'a', 0x65, 's', 'c', 'o', 'r', 'e', 0x18, 99}
	yaml_src := transmute([]u8)string("user:\n  name: ada\n  score: 99\n")
	html_src := transmute([]u8)string(`<!DOCTYPE html><html><body><div class="card"><p>ada</p></div></body></html>`)
	mp_bytes, _, mp_ferr := stury.format(yaml_src, yaml.Spec.Yaml_1_2, msgpack.Spec.Compact)
	testing.expect_value(t, mp_ferr, stury.Format_Error(nil))
	defer delete(mp_bytes)

	// jq across JSON, TOML, CBOR, YAML, MessagePack, XML, CSV.
	for pair in ([?]struct {
		src:  []u8,
		spec: stury.Spec,
	}{
		{json_src, json.Spec.Json}, {toml_src, toml.Spec.Toml_1_0}, {cbor_src[:], cbor.Spec.Cbor},
		{yaml_src, yaml.Spec.Yaml_1_2}, {mp_bytes, msgpack.Spec.Compact},
	}) {
		expect_jq(t, ".user.name", pair.src, pair.spec, {`"ada"`})
	}
	expect_jq(t, `css("name")`, xml_src, xml.Spec.Xml, {`"ada"`})
	expect_jq(t, ".[0].name", csv_src, dsv.Spec.Csv, {`"ada"`})

	// JSONPath across JSON, TOML, CBOR with normalized paths, plus XML, CSV, HTML, and RFC 9535 absent field.
	for pair in ([?]struct {
		src:  []u8,
		spec: stury.Spec,
	}{
		{json_src, json.Spec.Json}, {toml_src, toml.Spec.Toml_1_0}, {cbor_src[:], cbor.Spec.Cbor},
	}) {
		expect_jp(t, "$.user.name", pair.src, pair.spec, {`"ada"`}, {`$['user']['name']`}, {want_paths = true})
	}
	expect_jp(t, "$.root.user.name", xml_src, xml.Spec.Xml, {`"ada"`})
	expect_jp(t, "$[0].name", csv_src, dsv.Spec.Csv, {`"ada"`})
	expect_jp(t, "$.html.body.div.p", html_src, html.Spec.Html, {`"ada"`})
	expect_jp(t, "$.user.missing", json_src, json.Spec.Json, {})
}

@(private = "file")
Exact_Size_Checker :: struct {
	backing:  runtime.Allocator,
	sizes:    map[rawptr]int,
	mismatch: int,
}

@(private = "file")
exact_size_alloc_proc :: proc(
	allocator_data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	location := #caller_location,
) -> ([]byte, runtime.Allocator_Error) {
	c := (^Exact_Size_Checker)(allocator_data)
	switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if (mode == .Resize || mode == .Resize_Non_Zeroed) && old_memory != nil {
			delete_key(&c.sizes, old_memory)
		}
		data, err := c.backing.procedure(c.backing.data, mode, size, alignment, old_memory, old_size, location)
		if err == nil && raw_data(data) != nil {
			c.sizes[raw_data(data)] = size
		}
		return data, err
	case .Free:
		if old_memory != nil {
			if rec, ok := c.sizes[old_memory]; ok {
				if old_size != 0 && old_size != rec {
					c.mismatch += 1
				}
				delete_key(&c.sizes, old_memory)
			}
		}
		return c.backing.procedure(c.backing.data, mode, size, alignment, old_memory, old_size, location)
	case .Free_All, .Query_Features, .Query_Info:
		return c.backing.procedure(c.backing.data, mode, size, alignment, old_memory, old_size, location)
	}
	return nil, .Mode_Not_Implemented
}

@(test)
facade_attributes_stop_and_budget_safety :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// `attributes` / `destroy` passes exact allocated size on delete when entity decoding shrinks text.
	xdoc, xerr := stury.build(transmute([]u8)string(`<root><item title="A &amp; B &lt; C"/></root>`), xml.Spec.Xml)
	testing.expect_value(t, xerr, stury.Error(nil))
	defer stury.destroy(&xdoc)
	hits, css_ok := stury.css(&xdoc, "item")
	testing.expect(t, css_ok && len(hits.matches) == 1)
	defer stury.destroy(&hits)

	checker := Exact_Size_Checker{backing = context.allocator, sizes = make(map[rawptr]int)}
	defer delete(checker.sizes)
	checked_alloc := runtime.Allocator{procedure = exact_size_alloc_proc, data = &checker}
	attrs, aerr := stury.attributes(&xdoc, hits.matches[0].value, checked_alloc)
	testing.expect(t, aerr == nil && len(attrs) == 1 && attrs[0].value == "A & B < C")
	stury.destroy(attrs, checked_alloc)
	testing.expect(t, checker.mismatch == 0 && len(checker.sizes) == 0)

	// `jsonpath_eval` routes through `engine`'s guarded emitter for accurate `res.emitted` and early stop.
	items_json := transmute([]u8)string(`{"items":[10,20,30]}`)
	expect_jp(t, "$.items[*]", items_json, json.Spec.Json, {"10", "20", "30"}, {"$['items'][0]", "$['items'][1]", "$['items'][2]"}, {want_paths = true}, 0, .None, 3, true)
	expect_jp(t, "$.items[*]", items_json, json.Spec.Json, {"10", "20"}, nil, {want_paths = true}, 2, .Stopped, 1, true)
	ndjson := transmute([]u8)string("{\"items\":[1,2]}\n{\"items\":[3,4]}\n")
	expect_jp(t, "$.items[*]", ndjson, json.Spec.Json, {"1", "2"}, nil, {framing = .Lines}, 2, .Stopped, 1, true)

	// `jq_run` and `jsonpath_eval` enforce memory budgets and clamp large `u32` depths cleanly.
	expect_jq(t, ".a", transmute([]u8)string(`{"a":1}`), json.Spec.Json, nil, {read = {budget = {memory = 16}}}, .Exceeded)
	expect_jq(t, "[range(500)]", transmute([]u8)string(`null`), json.Spec.Json, nil, {budget = {memory = 512}}, .Exceeded)
	expect_jp(t, "$.items[*]", items_json, json.Spec.Json, nil, nil, {budget = {memory = 16}}, 0, .Exceeded)
	expect_jp(t, "$.items[*]", items_json, json.Spec.Json, nil, nil, {budget = {depth = max(u32)}}, 0, .None, 3, true)
}

@(test)
universal_marshal_and_unmarshal_all_formats :: proc(t: ^testing.T) {
	testkit.deadline(t)

	User :: struct {
		name:   string `stury:"name"`,
		age:    int    `stury:"age"`,
		active: bool   `stury:"active"`,
	}
	want := User{name = "ada", age = 36, active = true}

	// Round-trip `marshal` (buffer + `io.Writer` sink) and `unmarshal` across JSON, CBOR, TOML, YAML, and MessagePack.
	for spec in ([?]stury.Spec{
		json.Spec.Json,
		cbor.Spec.Cbor,
		toml.Spec.Toml_1_0,
		yaml.Spec.Yaml_1_2,
		msgpack.Spec.Compact,
	}) {
		encoded, merr := stury.marshal(&want, spec)
		testing.expectf(t, merr == nil, "marshal %v err: %v", spec, merr)
		defer delete(encoded)
		testing.expect(t, len(encoded) > 0)

		got: User
		uerr := stury.unmarshal(encoded, &got, spec)
		testing.expectf(t, uerr == nil, "unmarshal %v err: %v", spec, uerr)
		defer delete(got.name)
		testing.expect_value(t, got, want)

		// Streaming `marshal` into `io.Writer` produces identical bytes.
		buf: bytes.Buffer
		bytes.buffer_init_allocator(&buf, 0, 64)
		defer bytes.buffer_destroy(&buf)
		serr := stury.marshal(bytes.buffer_to_stream(&buf), &want, spec)
		testing.expectf(t, serr == nil, "marshal_to %v err: %v", spec, serr)
		testing.expect_value(t, string(bytes.buffer_to_bytes(&buf)), string(encoded))
	}

	// DSV (CSV & TSV) typed round-trip over slice of structs.
	rows_in := [?]User{
		{name = "ada", age = 36, active = true},
		{name = "bob", age = 42, active = false},
	}
	rows_slice := rows_in[:]
	for dspec in ([?]stury.Spec{dsv.Spec.Csv, dsv.Spec.Tsv}) {
		encoded, merr := stury.marshal(&rows_slice, dspec)
		testing.expectf(t, merr == nil, "marshal %v err: %v", dspec, merr)
		defer delete(encoded)

		rows_out: []User
		uerr := stury.unmarshal(encoded, &rows_out, dspec)
		testing.expectf(t, uerr == nil, "unmarshal %v err: %v", dspec, uerr)
		defer {
			for r in rows_out {
				delete(r.name)
			}
			delete(rows_out)
		}
		testing.expect_value(t, len(rows_out), len(rows_in))
		for r, i in rows_out {
			testing.expect_value(t, r, rows_in[i])
		}
	}

	// XML typed round-trip (marshal + unmarshal) on single-root struct; nil specs return `Bad_Option`.
	Xml_Doc :: struct {
		user: User `xml:"user"`,
	}
	xdoc_val := Xml_Doc{user = want}
	xbytes, xmerr := stury.marshal(&xdoc_val, xml.Spec.Xml)
	testing.expect_value(t, xmerr, stury.Write_Error(nil))
	defer delete(xbytes)
	testing.expect(t, strings.contains(string(xbytes), "<user>") && strings.contains(string(xbytes), "<name>ada</name>"))

	xdoc_out: Xml_Doc
	xml_uerr := stury.unmarshal(xbytes, &xdoc_out, xml.Spec.Xml)
	testing.expect_value(t, xml_uerr, stury.Error(nil))
	defer delete(xdoc_out.user.name)
	testing.expect_value(t, xdoc_out, xdoc_val)

	// Streaming XML marshal into `io.Writer` produces identical bytes.
	xbuf: bytes.Buffer
	bytes.buffer_init_allocator(&xbuf, 0, 64)
	defer bytes.buffer_destroy(&xbuf)
	testing.expect_value(t, stury.marshal(bytes.buffer_to_stream(&xbuf), &xdoc_val, xml.Spec.Xml), stury.Write_Error(nil))
	testing.expect_value(t, string(bytes.buffer_to_bytes(&xbuf)), string(xbytes))

	dummy: User
	nil_uerr := stury.unmarshal(xbytes, &dummy, nil)
	testing.expect_value(t, nil_uerr, stury.Error(tape.Bad_Option{"spec"}))
	_, nil_merr := stury.marshal(&want, nil)
	testing.expect_value(t, nil_merr, stury.Write_Error(tape.Bad_Option{"to"}))
}

@(test)
facade_unified_destroy_overlay_helpers_and_emit_types :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Exported emit proc types and unified `stury.destroy` across query, schema, diff, and overlay handles.
	jq_fn: stury.Jq_Emit_Proc = proc(_: rawptr, _: []u8) -> bool { return true }
	jp_fn: stury.Jsonpath_Emit_Proc = proc(_: rawptr, _: []u8, _: string) -> bool { return true }

	jqp, jq_errs := stury.jq_compile(".")
	testing.expect_value(t, len(jq_errs), 0)
	defer stury.destroy(jqp)
	jq_res := stury.jq_run(jqp, transmute([]u8)string(`{"a":1}`), json.Spec.Json, jq_fn)
	defer stury.destroy(&jq_res)
	testing.expect_value(t, jq_res.err, stury.Query_Error.None)

	jpp, jp_err := stury.jsonpath_compile("$.a")
	testing.expect(t, jp_err.kind == .None && jpp != nil)
	defer stury.destroy(jpp)
	jp_res := stury.jsonpath_eval(jpp, transmute([]u8)string(`{"a":1}`), json.Spec.Json, jp_fn)
	testing.expect_value(t, jp_res.err, stury.Query_Error.None)

	sc, sc_err := stury.schema_compile(transmute([]u8)string(`{"type":"object"}`))
	testing.expect_value(t, sc_err.kind, .None)
	defer stury.destroy(sc)
	chk := stury.check_schema(transmute([]u8)string(`{"a":1}`), json.Spec.Json, sc)
	defer stury.destroy(&chk)
	testing.expect(t, chk.valid)

	bad_sc, bad_err := stury.schema_compile(transmute([]u8)string(`{bad`))
	testing.expect(t, bad_sc == nil && bad_err.kind != .None)
	stury.destroy(&bad_err)

	dres, derr := stury.diff(transmute([]u8)string(`{"a":1}`), json.Spec.Json, transmute([]u8)string(`{"a":2}`), json.Spec.Json)
	testing.expect_value(t, derr, nil)
	defer stury.destroy(&dres)
	testing.expect_value(t, len(dres.changes), 1)

	// Overlay `val_*` helpers + `del_path` + unified `stury.destroy`.
	doc, berr := stury.build(transmute([]u8)string(`{"a":1,"b":2,"c":3,"d":4,"e":5,"f":6,"g":7,"h":8,"drop":9}`), json.Spec.Json)
	testing.expect_value(t, berr, nil)
	defer stury.destroy(&doc)

	ov: stury.Overlay
	testing.expect_value(t, stury.edit_init(&ov, &doc), nil)
	defer stury.destroy(&ov)
	_, e1 := stury.set_path(&ov, {tape.Name("a")}, stury.val_null())
	_, e2 := stury.set_path(&ov, {tape.Name("b")}, stury.val_bool(true))
	_, e3 := stury.set_path(&ov, {tape.Name("c")}, stury.val_uint(42))
	_, e4 := stury.set_path(&ov, {tape.Name("d")}, stury.val_float(1.5))
	_, e5 := stury.set_path(&ov, {tape.Name("e")}, stury.val_raw("[1,2]"))
	_, e6 := stury.set_path(&ov, {tape.Name("f")}, stury.val_array())
	_, e7 := stury.set_path(&ov, {tape.Name("g")}, stury.val_object())
	e8 := stury.del_path(&ov, {tape.Name("drop")})
	testing.expect(t, e1 == nil && e2 == nil && e3 == nil && e4 == nil && e5 == nil && e6 == nil && e7 == nil && e8 == nil)

	cres, cerr := stury.commit(&ov)
	testing.expect_value(t, cerr, nil)
	defer stury.destroy(&cres)
	got := string(cres.bytes)
	testing.expect(t, strings.contains(got, `"a":null`) && strings.contains(got, `"c":42`) && !strings.contains(got, `"drop"`))
}

@(test)
out_of_range_spec_and_foreign_edit_targets_return_bad_option :: proc(t: ^testing.T) {
	testkit.deadline(t)

	steps := []tape.Step{tape.Name("a")}
	dem, dem_err := tape.demand_of({steps})
	testing.expect_value(t, dem_err, nil)
	defer tape.destroy(&dem)

	Kind :: enum { Dsv, Xml, Html, Cbor }
	check_bad :: proc(t: ^testing.T, kind: Kind, src: []u8, steps: []tape.Step, dem: ^tape.Demand) {
		want_spec := tape.Error(tape.Bad_Option{"spec"})
		v, b, f, s: tape.Error
		doc: tape.Document
		berr: tape.Error
		ov: stury.Overlay
		es, et: dsv.Edit_Error
		switch kind {
		case .Dsv:
			v = dsv.validate(src, dsv.Spec(99)); _, b = dsv.build(src, dsv.Spec(99)); _, f = dsv.find(src, steps, dsv.Spec(99)); _, s = dsv.scan(src, dem, dsv.Spec(99))
			doc, berr = dsv.build(src, .Csv); testing.expect_value(t, dsv.edit_init(&ov, &doc), nil)
			_, es = dsv.commit(&ov, dsv.Spec(99)); _, et = dsv.commit(&ov, nil, {target = json.as(.Json)})
		case .Xml:
			v = xml.validate(src, xml.Spec(99)); _, b = xml.build(src, xml.Spec(99)); _, f = xml.find(src, steps, xml.Spec(99)); _, s = xml.scan(src, dem, xml.Spec(99))
			doc, berr = xml.build(src, .Xml); testing.expect_value(t, xml.edit_init(&ov, &doc), nil)
			_, es = xml.commit(&ov, xml.Spec(99)); _, et = xml.commit(&ov, nil, {target = json.as(.Json)})
		case .Html:
			v = html.validate(src, html.Spec(99)); _, b = html.build(src, html.Spec(99)); _, f = html.find(src, steps, html.Spec(99)); _, s = html.scan(src, dem, html.Spec(99))
			doc, berr = html.build(src, .Fragment); testing.expect_value(t, html.edit_init(&ov, &doc), nil)
			_, es = html.commit(&ov, html.Spec(99)); _, et = html.commit(&ov, nil, {target = json.as(.Json)})
			hres, hok := html.commit(&ov, .Fragment); testing.expect_value(t, hok, nil); stury.destroy(&hres)
		case .Cbor:
			v = cbor.validate(src, cbor.Spec(99)); _, b = cbor.build(src, cbor.Spec(99)); _, f = cbor.find(src, steps, cbor.Spec(99)); _, s = cbor.scan(src, dem, cbor.Spec(99))
			doc, berr = cbor.build(src, .Cbor); testing.expect_value(t, cbor.edit_init(&ov, &doc), nil)
			_, es = cbor.commit(&ov, cbor.Spec(99)); _, et = cbor.commit(&ov, nil, {target = json.as(.Json)})
		}
		defer stury.edit_destroy(&ov)
		defer tape.destroy(&doc)
		testing.expect_value(t, berr, nil)
		testing.expect(t, v == want_spec && b == want_spec && f == want_spec && s == want_spec)
		testing.expect_value(t, es, dsv.Edit_Error(tape.Bad_Option{"spec"}))
		testing.expect_value(t, et, dsv.Edit_Error(tape.Bad_Option{"target"}))
	}

	cbor_src := [?]u8{0xA1, 0x61, 'a', 0x01}
	check_bad(t, .Dsv, transmute([]u8)string("a,b\n1,2\n"), steps, &dem)
	check_bad(t, .Xml, transmute([]u8)string("<r><a>1</a></r>"), steps, &dem)
	check_bad(t, .Html, transmute([]u8)string("<div><p>1</p></div>"), steps, &dem)
	check_bad(t, .Cbor, cbor_src[:], steps, &dem)
}

@(test)
jq_plan_sources_and_jsonpath_projection_direct :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// `jq_run` frees `jq.Plan.sources` (allocated when a filter demands `inputs`) and routes `fromjson` via `engine`.
	expect_jq(t, "[inputs | .a]", transmute([]u8)string(`{"a":1}`), json.Spec.Json, {"[]"})
	expect_jq(t, "fromjson | .x", transmute([]u8)string(`"{\"x\":42}"`), json.Spec.Json, {"42"})

	// `jsonpath_eval` uses `Projection_Direct` when `want_paths` is false while honoring RFC 9535 absent omission,
	// wrong-kind root fallback, multi-selector streams, NDJSON framing, and normalized paths when requested.
	obj := transmute([]u8)string(`{"a":1,"b":2,"user":{"name":"ada"}}`)
	expect_jp(t, "$.user.name", obj, json.Spec.Json, {`"ada"`})
	expect_jp(t, "$.user.missing", obj, json.Spec.Json, {})
	expect_jp(t, "$.user.name", transmute([]u8)string(`[1,2]`), json.Spec.Json, {})
	expect_jp(t, "$['a','missing','b']", obj, json.Spec.Json, {"1", "2"})
	expect_jp(t, "$['a','b']", obj, json.Spec.Json, {"1", "2"}, {"$['a']", "$['b']"}, {want_paths = true})
	ndjson := transmute([]u8)string("{\"a\":1}\n{\"b\":2}\n{\"a\":3}\n")
	expect_jp(t, "$.a", ndjson, json.Spec.Json, {"1", "3"}, nil, {framing = .Lines}, 0, .None, 2, true)
}

@(test)
html_fragment_find_scan_and_schema :: proc(t: ^testing.T) {
	testkit.deadline(t)

	frag := transmute([]u8)string(`<div><p>hello</p><span>world</span></div>`)
	path := [?]tape.Step{tape.Name("div"), tape.Name("p")}

	// `find` on `.Fragment`
	ans, find_err := stury.find(frag, path[:], html.Spec.Fragment)
	testing.expect(t, find_err == nil && ans.outcome == .Found && string(frag[ans.lo:ans.hi]) == "hello")

	// `scan` on `.Fragment`
	dem, derr := tape.demand_of({path[:]})
	testing.expect_value(t, derr, nil)
	defer stury.destroy(&dem)
	sdoc, serr := stury.scan(frag, &dem, html.Spec.Fragment)
	testing.expect_value(t, serr, stury.Error(nil))
	defer stury.destroy(&sdoc)
	snode, spres, shas := tape.answer(tape.Reader{doc = &sdoc}, 0, 0)
	testing.expect(t, shas && spres == .Found && string(tape.span_bytes(&sdoc, sdoc.nodes[snode].lo, sdoc.nodes[snode].n)) == "hello")

	// `check_schema` on `.Fragment`
	sc, sc_err := stury.schema_compile(transmute([]u8)string(`{"type":"object","required":["div"],"properties":{"div":{"type":"object","required":["p","span"],"properties":{"p":{"type":"string"},"span":{"type":"string"}}}}}`))
	testing.expect_value(t, sc_err.kind, .None)
	defer stury.destroy(sc)
	chk_ok := stury.check_schema(frag, html.Spec.Fragment, sc); defer stury.destroy(&chk_ok)
	chk_bad := stury.check_schema(transmute([]u8)string(`<section><p>nope</p></section>`), html.Spec.Fragment, sc); defer stury.destroy(&chk_bad)
	testing.expect(t, chk_ok.valid && !chk_bad.valid)
}
