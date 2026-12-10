package stury_tests

import "base:runtime"
import "core:bytes"
import "core:strings"
import "core:testing"
import "stury:formats/cbor"
import "stury:formats/dsv"
import "stury:engine"
import "stury:formats/html"
import "stury:formats/json"
import "stury:lang/jq"
import "stury:lib/core/tape"
import "stury:formats/msgpack"
import "stury:stury"
import "stury:testkit"
import "stury:formats/toml"
import "stury:formats/xml"
import "stury:formats/yaml"

@(test)
lookup_and_detect_formats :: proc(t: ^testing.T) {
	testkit.deadline(t)

	for tc in ([?]struct {
		name: string,
		id:   engine.Format_Id,
	}{
		{"json", .Json}, {"TOML", .Toml_1_1}, {"xml", .Xml}, {"csv", .Csv}, {"cbor", .Cbor},
		{"yaml", .Yaml}, {"yaml:merge", .Yaml_Merge}, {"html", .Html}, {"html:fragment", .Html_Fragment},
		{"msgpack", .Msgpack}, {"msgpack:compact", .Msgpack_Compact}, {"dotenv", .Dotenv}, {"env", .Dotenv}, {"ini", .Ini}, {"cfg", .Ini}, {"hcl", .Hcl}, {"tf", .Hcl}, {"tfvars", .Hcl},
	}) {
		e, ok := stury.format_by_name(tc.name)
		testing.expectf(t, ok && e.id == tc.id, "format_by_name(%q)", tc.name)
	}
	_, bad_name := stury.format_by_name("nonexistent")
	testing.expect(t, !bad_name)

	for tc in ([?]struct {
		path:     string,
		id:       engine.Format_Id,
		fr:       engine.Framing,
		check_fr: bool,
	}{
		{"/tmp/data.json.gz", .Json, .Single, true}, {"logs.ndjson.zst", .Json, .Lines, true},
		{"config.toml", .Toml_1_1, .Single, false}, {"feed.xml", .Xml, .Single, false},
		{"table.csv", .Csv, .Single, false}, {"blob.cbor", .Cbor, .Single, false},
		{"service.yaml", .Yaml, .Single, false}, {"page.htm", .Html, .Single, false},
		{"blob.mpk", .Msgpack, .Single, false}, {".env.local", .Dotenv, .Single, false}, {"service.ini", .Ini, .Single, false}, {"main.tf", .Hcl, .Single, false},
	}) {
		ep, fr, pok := stury.format_of_path(tc.path)
		testing.expectf(t, pok && ep.id == tc.id && (!tc.check_fr || fr == tc.fr), "format_of_path(%q)", tc.path)
	}
	_, _, bad_path := stury.format_of_path("README")
	testing.expect(t, !bad_path)

	cbor_bytes := [?]u8{0xA1, 0x61, 'a', 0x01}
	for tc in ([?]struct {
		src: []u8,
		id:  engine.Format_Id,
	}{
		{transmute([]u8)string(`{"a":1}`), .Json},
		{transmute([]u8)string("[user]\nname = \"ada\"\n"), .Toml_1_1},
		{transmute([]u8)string(`<root><a>1</a></root>`), .Xml},
		{transmute([]u8)string("id,name\n1,ada\n"), .Csv},
		{transmute([]u8)string("export APP_ENV=prod\nPORT=8080\n"), .Dotenv},
		{transmute([]u8)string("; comment\n[server]\nhost = localhost\nport = 8080\n"), .Ini},
		{transmute([]u8)string("resource \"aws_instance\" \"web\" {\n  ami = \"ami-123\"\n}\n"), .Hcl},
		{cbor_bytes[:], .Cbor},
	}) {
		ed, _, dok := stury.detect_format(tc.src)
		testing.expectf(t, dok && ed.id == tc.id, "detect_format %v", tc.id)
	}
}

@(test)
universal_validate_build_find_scan_write_all_formats :: proc(t: ^testing.T) {
	testkit.deadline(t)

	json_src := transmute([]u8)string(`{"user":{"name":"ada","id":7}}`)
	toml_src := transmute([]u8)string("[user]\nname = \"ada\"\nid = 7\n")
	xml_src := transmute([]u8)string(`<root><user><name>ada</name></user></root>`)
	csv_src := transmute([]u8)string("name,id\nada,7\n")
	cbor_src := [?]u8{0xA1, 0x64, 'u', 's', 'e', 'r', 0xA2, 0x64, 'n', 'a', 'm', 'e', 0x63, 'a', 'd', 'a', 0x62, 'i', 'd', 0x07}

	specs := [?]stury.Spec{json.Spec.Json, toml.Spec.Toml_1_0, xml.Spec.Xml, dsv.Spec.Csv, cbor.Spec.Cbor}
	inputs := [?][]u8{json_src, toml_src, xml_src, csv_src, cbor_src[:]}

	// One concrete `stury.Document` mixes freely across formats in a single array.
	docs: [5]stury.Document
	defer for &d in docs {
		stury.destroy(&d)
	}
	for s, i in specs {
		testing.expect_value(t, stury.validate(inputs[i], s), stury.Error(nil))
		d, err := stury.build(inputs[i], s)
		testing.expect_value(t, err, stury.Error(nil))
		testing.expect(t, len(d.nodes) > 0)
		docs[i] = d

		// Every document writes cleanly to JSON via both `write` and `write_to`.
		out, _, werr := stury.write(&docs[i], json.Spec.Json)
		testing.expect_value(t, werr, stury.Write_Error(nil))
		testing.expect(t, len(out) > 0)
		delete(out)

		buf: bytes.Buffer
		bytes.buffer_init_allocator(&buf, 0, 64)
		_, wterr := stury.write(bytes.buffer_to_stream(&buf), &docs[i], json.Spec.Json)
		testing.expect_value(t, wterr, stury.Write_Error(nil))
		testing.expect(t, bytes.buffer_length(&buf) > 0)
		bytes.buffer_destroy(&buf)
	}

	// `format` streaming conversion.
	fbuf: bytes.Buffer
	bytes.buffer_init_allocator(&fbuf, 0, 64)
	defer bytes.buffer_destroy(&fbuf)
	_, ferr := stury.format(bytes.buffer_to_stream(&fbuf), toml_src, toml.Spec.Toml_1_0, json.Spec.Json)
	testing.expect_value(t, ferr, stury.Format_Error(nil))
	testing.expect_value(t, bytes.buffer_to_string(&fbuf), `{"user":{"name":"ada","id":7}}`)

	// `find` and `scan` via universal facade.
	path := [?]tape.Step{tape.Name("user"), tape.Name("name")}
	ans, find_err := stury.find(cbor_src[:], path[:], cbor.Spec.Cbor)
	testing.expect_value(t, find_err, stury.Error(nil))
	testing.expect_value(t, ans.outcome, tape.Presence.Found)
	testing.expect_value(t, ans.kind, tape.Kind.String)

	paths := [?][]tape.Step{path[:]}
	dem, derr := tape.demand_of(paths[:])
	testing.expect_value(t, derr, nil)
	defer stury.destroy(&dem)

	sdoc, serr := stury.scan(json_src, &dem, json.Spec.Json)
	testing.expect_value(t, serr, stury.Error(nil))
	defer stury.destroy(&sdoc)
	node, pres, has := tape.answer(tape.Reader{doc = &sdoc}, 0, 0)
	testing.expect(t, has && pres == .Found)
	testing.expect_value(t, string(tape.span_bytes(&sdoc, sdoc.nodes[node].lo, sdoc.nodes[node].n)), "ada")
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

	// Cross-format `diff` (JSON vs TOML).
	j_src := transmute([]u8)string(`{"a":1,"b":"old"}`)
	t_src := transmute([]u8)string("a = 1\nb = \"new\"\n")
	dres, derr := stury.diff(j_src, json.Spec.Json, t_src, toml.Spec.Toml_1_0)
	testing.expect_value(t, derr, stury.Diff_Error(nil))
	defer stury.destroy_diff(&dres)
	testing.expect(t, len(dres.changes) == 1 && dres.changes[0].op == .Changed)

	// `diff` between identical JSON and CBOR documents yields zero changes.
	cbor_src := [?]u8{0xA2, 0x61, 'a', 0x01, 0x61, 'b', 0x63, 'o', 'l', 'd'}
	jdoc, jerr := stury.build(j_src, json.Spec.Json)
	cdoc, cerr := stury.build(cbor_src[:], cbor.Spec.Cbor)
	defer stury.destroy(&jdoc)
	defer stury.destroy(&cdoc)
	testing.expect(t, jerr == nil && cerr == nil)

	eq_res, eq_err := stury.diff(&jdoc, &cdoc)
	testing.expect_value(t, eq_err, nil)
	defer stury.destroy_diff(&eq_res)
	testing.expect_value(t, len(eq_res.changes), 0)

	// `schema_compile` + `check_schema` across JSON, TOML, CBOR.
	sc, scerr := stury.schema_compile(transmute([]u8)string(`{"type":"object","required":["a","b"],"properties":{"a":{"type":"integer","minimum":1},"b":{"type":"string"}}}`))
	testing.expect_value(t, scerr.kind, .None)
	defer stury.schema_destroy(sc)

	r1 := stury.check_schema(j_src, json.Spec.Json, sc)
	r2 := stury.check_schema(t_src, toml.Spec.Toml_1_0, sc)
	r3 := stury.check_schema(cbor_src[:], cbor.Spec.Cbor, &sc.plan)
	rdoc := stury.check_document(&jdoc, sc)
	r4 := stury.check_schema(transmute([]u8)string(`{"a":0,"b":"ok"}`), json.Spec.Json, sc)
	defer {
		stury.destroy_check_result(&r1)
		stury.destroy_check_result(&r2)
		stury.destroy_check_result(&r3)
		stury.destroy_check_result(&rdoc)
		stury.destroy_check_result(&r4)
	}
	testing.expect(t, r1.valid && r2.valid && r3.valid && rdoc.valid && !r4.valid)

	// `edit_init` / `set_path` / `commit` preserving JSONC comments via `stury` facade alone.
	jc_doc, jce := stury.build(transmute([]u8)string("{\n  // keep me\n  \"a\": 1,\n  \"b\": \"old\"\n}\n"), json.Spec.Jsonc)
	testing.expect_value(t, jce, stury.Error(nil))
	defer stury.destroy(&jc_doc)

	ov: stury.Overlay
	testing.expect_value(t, stury.edit_init(&ov, &jc_doc), stury.Edit_Error(nil))
	defer stury.edit_destroy(&ov)
	step_a := [?]tape.Step{tape.Name("a")}
	_, sp_err := stury.set_path(&ov, step_a[:], stury.val_int(42))
	testing.expect_value(t, sp_err, stury.Edit_Error(nil))
	cres, cm_err := stury.commit(&ov)
	testing.expect_value(t, cm_err, stury.Edit_Error(nil))
	defer stury.destroy_commit_result(&cres)
	testing.expect(t, strings.contains(string(cres.bytes), "// keep me") && strings.contains(string(cres.bytes), "42"))

	// `commit_document` incremental tape splicing on XML.
	x_doc, x_berr := stury.build(transmute([]u8)string(`<r><a>1</a><b>2</b></r>`), xml.Spec.Xml)
	testing.expect_value(t, x_berr, stury.Error(nil))
	defer stury.destroy(&x_doc)
	x_ov: stury.Overlay
	testing.expect_value(t, stury.edit_init(&x_ov, &x_doc), stury.Edit_Error(nil))
	defer stury.edit_destroy(&x_ov)
	step_b := [?]tape.Step{tape.Name("r"), tape.Name("b")}
	_, xsp_err := stury.set_path(&x_ov, step_b[:], stury.val_string("9"))
	testing.expect_value(t, xsp_err, stury.Edit_Error(nil))
	spliced_doc, sres, sc_err := stury.commit_document(&x_ov, xml.Spec.Xml)
	testing.expect_value(t, sc_err, stury.Edit_Error(nil))
	defer stury.destroy(&spliced_doc)
	defer stury.destroy_commit_result(&sres)
	testing.expect(t, string(sres.bytes) == `<r><a>1</a><b>9</b></r>` && len(spliced_doc.nodes) > 0)

	// SQL DDL schema compile + streaming check across JSON and YAML.
	ddl_sc, ddl_err := stury.schema_compile_ddl(transmute([]u8)string("CREATE TABLE users (\n  name VARCHAR(50) NOT NULL,\n  age INT NOT NULL CHECK (age >= 0)\n);\n"))
	testing.expect_value(t, ddl_err.kind, .None)
	defer stury.schema_destroy(ddl_sc)
	r_json := stury.check_schema(transmute([]u8)string(`{"name":"ada","age":36}`), json.Spec.Json, ddl_sc)
	r_yaml := stury.check_schema(transmute([]u8)string("name: ada\nage: 36\n"), yaml.Spec.Yaml_1_2, ddl_sc)
	r_bad := stury.check_schema(transmute([]u8)string("name: ada\nage: -1\n"), yaml.Spec.Yaml_1_2, ddl_sc)
	defer {
		stury.destroy_check_result(&r_json)
		stury.destroy_check_result(&r_yaml)
		stury.destroy_check_result(&r_bad)
	}
	testing.expect(t, r_json.valid && r_yaml.valid && !r_bad.valid)

	// Table and Markdown writers through `stury`.
	rows_doc, rb_err := stury.build(transmute([]u8)string(`[{"name":"ada","age":36},{"name":"bob","age":42}]`), json.Spec.Json)
	testing.expect_value(t, rb_err, stury.Error(nil))
	defer stury.destroy(&rows_doc)

	tbl, terr := stury.write_table(&rows_doc)
	md, mderr := stury.write_markdown(&rows_doc)
	defer delete(tbl)
	defer delete(md)
	testing.expect(t, terr == nil && strings.contains(string(tbl), "ada") && strings.contains(string(tbl), "42"))
	testing.expect(t, mderr == nil && strings.contains(string(md), "| name") && strings.contains(string(md), "---:"))
}

@(private = "file")
Query_Collector :: struct {
	values: [dynamic]string,
	paths:  [dynamic]string,
	limit:  int,
}

@(private = "file")
collect_jq_out :: proc(ctx: rawptr, b: []u8) -> bool {
	c := (^Query_Collector)(ctx)
	append(&c.values, strings.clone(string(b)))
	return c.limit <= 0 || len(c.values) < c.limit
}

@(private = "file")
collect_jp_out :: proc(ctx: rawptr, b: []u8, norm_path: string) -> bool {
	c := (^Query_Collector)(ctx)
	append(&c.values, strings.clone(string(b)))
	if len(norm_path) > 0 {
		append(&c.paths, strings.clone(norm_path))
	}
	return c.limit <= 0 || len(c.values) < c.limit
}

@(private = "file")
destroy_collector :: proc(c: ^Query_Collector) {
	for v in c.values {
		delete(v)
	}
	delete(c.values)
	for p in c.paths {
		delete(p)
	}
	delete(c.paths)
}

@(private = "file")
expect_jq :: proc(t: ^testing.T, expr: string, src: []u8, spec: stury.Spec, want: []string, opts := stury.Jq_Run_Options{}, want_err := stury.Query_Error.None, loc := #caller_location) {
	prog, errs := stury.jq_compile(expr)
	testing.expect_value(t, len(errs), 0, loc = loc)
	defer stury.jq_destroy(prog)
	col: Query_Collector
	defer destroy_collector(&col)
	res := stury.jq_run(prog, src, spec, collect_jq_out, &col, opts)
	defer stury.jq_run_result_destroy(&res)
	testing.expect_value(t, res.err, want_err, loc = loc)
	if want_err == .None {
		testing.expect_value(t, len(col.values), len(want), loc = loc)
		for w, i in want {
			if i < len(col.values) {
				testing.expect_value(t, col.values[i], w, loc = loc)
			}
		}
	}
}

@(private = "file")
expect_jp :: proc(t: ^testing.T, expr: string, src: []u8, spec: stury.Spec, want: []string, want_paths: []string = nil, opts := stury.Jsonpath_Eval_Options{}, limit := 0, want_err := stury.Query_Error.None, want_emitted := u64(0), check_emitted := false, loc := #caller_location) {
	prog, cerr := stury.jsonpath_compile(expr)
	testing.expect_value(t, cerr.kind, .None, loc = loc)
	defer stury.jsonpath_destroy(prog)
	col := Query_Collector{limit = limit}
	defer destroy_collector(&col)
	res := stury.jsonpath_eval(prog, src, spec, collect_jp_out, &col, opts)
	testing.expect_value(t, res.err, want_err, loc = loc)
	if check_emitted {
		testing.expect_value(t, res.emitted, want_emitted, loc = loc)
	}
	if want != nil {
		testing.expect_value(t, len(col.values), len(want), loc = loc)
		for w, i in want {
			if i < len(col.values) {
				testing.expect_value(t, col.values[i], w, loc = loc)
			}
		}
	}
	if want_paths != nil {
		testing.expect_value(t, len(col.paths), len(want_paths), loc = loc)
		for wp, i in want_paths {
			if i < len(col.paths) {
				testing.expect_value(t, col.paths[i], wp, loc = loc)
			}
		}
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

	want_spec := tape.Error(tape.Bad_Option{"spec"})
	want_edit_spec := dsv.Edit_Error(tape.Bad_Option{"spec"})
	want_edit_target := dsv.Edit_Error(tape.Bad_Option{"target"})
	steps := []tape.Step{tape.Name("a")}
	paths := [?][]tape.Step{steps}
	dem, dem_err := tape.demand_of(paths[:])
	testing.expect_value(t, dem_err, nil)
	defer tape.destroy(&dem)

	// dsv out-of-range Spec
	dsv_src := transmute([]u8)string("a,b\n1,2\n")
	testing.expect_value(t, dsv.validate(dsv_src, dsv.Spec(99)), want_spec)
	_, e_db := dsv.build(dsv_src, dsv.Spec(99))
	testing.expect_value(t, e_db, want_spec)
	_, e_df := dsv.find(dsv_src, steps, dsv.Spec(99))
	testing.expect_value(t, e_df, want_spec)
	_, e_ds := dsv.scan(dsv_src, &dem, dsv.Spec(99))
	testing.expect_value(t, e_ds, want_spec)

	dsv_doc, dsv_berr := dsv.build(dsv_src, .Csv)
	testing.expect_value(t, dsv_berr, nil)
	defer tape.destroy(&dsv_doc)
	dsv_ov: dsv.Overlay
	testing.expect_value(t, dsv.edit_init(&dsv_ov, &dsv_doc), nil)
	defer dsv.edit_destroy(&dsv_ov)
	_, dsv_es := dsv.commit(&dsv_ov, dsv.Spec(99))
	testing.expect_value(t, dsv_es, want_edit_spec)
	_, dsv_et := dsv.commit(&dsv_ov, nil, {target = json.as(.Json)})
	testing.expect_value(t, dsv_et, want_edit_target)

	// xml out-of-range Spec & commit(ov, spec)
	xml_src := transmute([]u8)string("<r><a>1</a></r>")
	testing.expect_value(t, xml.validate(xml_src, xml.Spec(99)), want_spec)
	_, e_xb := xml.build(xml_src, xml.Spec(99))
	testing.expect_value(t, e_xb, want_spec)
	_, e_xf := xml.find(xml_src, steps, xml.Spec(99))
	testing.expect_value(t, e_xf, want_spec)
	_, e_xs := xml.scan(xml_src, &dem, xml.Spec(99))
	testing.expect_value(t, e_xs, want_spec)

	xml_doc, xml_berr := xml.build(xml_src, .Xml)
	testing.expect_value(t, xml_berr, nil)
	defer tape.destroy(&xml_doc)
	xml_ov: xml.Overlay
	testing.expect_value(t, xml.edit_init(&xml_ov, &xml_doc), nil)
	defer xml.edit_destroy(&xml_ov)
	_, xml_es := xml.commit(&xml_ov, xml.Spec(99))
	testing.expect_value(t, xml_es, want_edit_spec)
	_, xml_et := xml.commit(&xml_ov, nil, {target = json.as(.Json)})
	testing.expect_value(t, xml_et, want_edit_target)

	// html out-of-range Spec & commit(ov, .Fragment)
	html_src := transmute([]u8)string("<div><p>1</p></div>")
	testing.expect_value(t, html.validate(html_src, html.Spec(99)), want_spec)
	_, e_hb := html.build(html_src, html.Spec(99))
	testing.expect_value(t, e_hb, want_spec)
	_, e_hf := html.find(html_src, steps, html.Spec(99))
	testing.expect_value(t, e_hf, want_spec)
	_, e_hs := html.scan(html_src, &dem, html.Spec(99))
	testing.expect_value(t, e_hs, want_spec)

	html_doc, html_berr := html.build(html_src, .Fragment)
	testing.expect_value(t, html_berr, nil)
	defer tape.destroy(&html_doc)
	html_ov: html.Overlay
	testing.expect_value(t, html.edit_init(&html_ov, &html_doc), nil)
	defer html.edit_destroy(&html_ov)
	_, html_es := html.commit(&html_ov, html.Spec(99))
	testing.expect_value(t, html_es, want_edit_spec)
	_, html_et := html.commit(&html_ov, nil, {target = json.as(.Json)})
	testing.expect_value(t, html_et, want_edit_target)
	hres, html_ok := html.commit(&html_ov, .Fragment)
	testing.expect_value(t, html_ok, nil)
	stury.destroy(&hres)

	// cbor out-of-range Spec & foreign target
	cbor_src := []u8{0xA1, 0x61, 'a', 0x01}
	testing.expect_value(t, cbor.validate(cbor_src, cbor.Spec(99)), want_spec)
	_, e_cb := cbor.build(cbor_src, cbor.Spec(99))
	testing.expect_value(t, e_cb, want_spec)
	_, e_cf := cbor.find(cbor_src, steps, cbor.Spec(99))
	testing.expect_value(t, e_cf, want_spec)
	_, e_cs := cbor.scan(cbor_src, &dem, cbor.Spec(99))
	testing.expect_value(t, e_cs, want_spec)

	cbor_doc, cbor_berr := cbor.build(cbor_src, .Cbor)
	testing.expect_value(t, cbor_berr, nil)
	defer tape.destroy(&cbor_doc)
	cbor_ov: cbor.Overlay
	testing.expect_value(t, cbor.edit_init(&cbor_ov, &cbor_doc), nil)
	defer cbor.edit_destroy(&cbor_ov)
	_, cbor_es := cbor.commit(&cbor_ov, cbor.Spec(99))
	testing.expect_value(t, cbor_es, want_edit_spec)
	_, cbor_et := cbor.commit(&cbor_ov, nil, {target = json.as(.Json)})
	testing.expect_value(t, cbor_et, want_edit_target)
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
explain_route_and_compression_detection :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Magic-byte compression detection and path suffix stripping.
	gzip_hdr := [?]u8{0x1F, 0x8B, 0x08, 0x00}
	zstd_hdr := [?]u8{0x28, 0xB5, 0x2F, 0xFD}
	zlib_hdr := [?]u8{0x78, 0x9C, 0x03, 0x00}
	testing.expect_value(t, stury.detect_compression(gzip_hdr[:]), stury.Compression_Kind.Gzip)
	testing.expect_value(t, stury.detect_compression(zstd_hdr[:]), stury.Compression_Kind.Zstd)
	testing.expect_value(t, stury.detect_compression(zlib_hdr[:]), stury.Compression_Kind.Zlib)
	testing.expect_value(t, stury.detect_compression(transmute([]u8)string(`{"a":1}`)), stury.Compression_Kind.None)

	stripped, comp := stury.strip_compression_suffix("events.ndjson.zst")
	testing.expect_value(t, stripped, "events.ndjson")
	testing.expect_value(t, comp, stury.Compression_Kind.Zstd)

	// `decide`, `explain`, `explain_plan`, `route_kind_name`, `route_why_text`, and plan pin round-trip.
	prog, errs := stury.jq_compile(".user.name")
	testing.expect_value(t, len(errs), 0)
	defer stury.destroy(prog)

	testing.expect(t, prog.has_plan)
	plan := jq.analyze(prog.prog, {}, context.allocator)
	defer jq.destroy_plan(&plan)

	dec: stury.Decision = stury.decide(&plan.contract, json.Spec.Json, .Single, stury.Route_Options{input_bytes = 256})
	testing.expect(t, len(stury.route_kind_name(dec.kind)) > 0)
	testing.expect(t, len(stury.route_why_text(dec.primary_why)) > 0)

	plan_text := stury.explain_plan(&plan.contract)
	defer delete(plan_text)
	testing.expectf(t, strings.contains(plan_text, ".user.name"), "explain_plan: %q", plan_text)

	full_text := stury.explain(&plan.contract, &dec)
	defer delete(full_text)
	testing.expectf(t, strings.contains(full_text, "format: JSON") && strings.contains(full_text, "route: "), "explain: %q", full_text)

	pin_json := stury.explain_pin_json(&dec)
	defer delete(pin_json)
	parsed_pin, pok := stury.parse_plan_pin_json(pin_json)
	testing.expect(t, pok)
	defer stury.destroy(&parsed_pin)
	testing.expect(t, stury.compare_plan_pin(parsed_pin, stury.plan_pin_of(&dec)))
}

@(test)
html_fragment_parity_all_six_ops :: proc(t: ^testing.T) {
	testkit.deadline(t)

	frag := transmute([]u8)string(`<div><p>hello</p><span>world</span></div>`)

	// 1. `validate`
	testing.expect_value(t, stury.validate(frag, html.Spec.Fragment), stury.Error(nil))

	// 2. `build` (fragment root has `div` directly, unlike full `.Html` which wraps in `html -> body`).
	fdoc, ferr := stury.build(frag, html.Spec.Fragment)
	testing.expect_value(t, ferr, stury.Error(nil))
	defer stury.destroy(&fdoc)
	fjson, _, fwerr := stury.write(&fdoc, json.Spec.Json)
	testing.expect_value(t, fwerr, stury.Write_Error(nil))
	defer delete(fjson)
	testing.expect_value(t, string(fjson), `{"div":{"p":"hello","span":"world"}}`)

	// 3. `find`
	path := [?]tape.Step{tape.Name("div"), tape.Name("p")}
	ans, find_err := stury.find(frag, path[:], html.Spec.Fragment)
	testing.expect_value(t, find_err, stury.Error(nil))
	testing.expect_value(t, ans.outcome, tape.Presence.Found)
	testing.expect_value(t, string(frag[ans.lo:ans.hi]), "hello")

	// 4. `scan`
	paths := [?][]tape.Step{path[:]}
	dem, derr := tape.demand_of(paths[:])
	testing.expect_value(t, derr, nil)
	defer stury.destroy(&dem)
	sdoc, serr := stury.scan(frag, &dem, html.Spec.Fragment)
	testing.expect_value(t, serr, stury.Error(nil))
	defer stury.destroy(&sdoc)
	snode, spres, shas := tape.answer(tape.Reader{doc = &sdoc}, 0, 0)
	testing.expect(t, shas && spres == .Found)
	testing.expect_value(t, string(tape.span_bytes(&sdoc, sdoc.nodes[snode].lo, sdoc.nodes[snode].n)), "hello")

	// 5. `unmarshal`
	Frag_Card :: struct {
		p:    string `stury:"p"`,
		span: string `stury:"span"`,
	}
	Frag_Root :: struct {
		div: Frag_Card `stury:"div"`,
	}
	parsed: Frag_Root
	uerr := stury.unmarshal(frag, &parsed, html.Spec.Fragment)
	testing.expect_value(t, uerr, stury.Error(nil))
	defer {
		delete(parsed.div.p)
		delete(parsed.div.span)
	}
	testing.expect_value(t, parsed.div.p, "hello")
	testing.expect_value(t, parsed.div.span, "world")

	// 6. `check_schema`
	sc, sc_err := stury.schema_compile(transmute([]u8)string(`{
		"type": "object",
		"required": ["div"],
		"properties": {
			"div": {
				"type": "object",
				"required": ["p", "span"],
				"properties": {
					"p": {"type": "string"},
					"span": {"type": "string"}
				}
			}
		}
	}`))
	testing.expect_value(t, sc_err.kind, .None)
	defer stury.destroy(sc)

	chk_ok := stury.check_schema(frag, html.Spec.Fragment, sc)
	defer stury.destroy(&chk_ok)
	testing.expect(t, chk_ok.valid)

	chk_bad := stury.check_schema(transmute([]u8)string(`<section><p>nope</p></section>`), html.Spec.Fragment, sc)
	defer stury.destroy(&chk_bad)
	testing.expect(t, !chk_bad.valid)
}
