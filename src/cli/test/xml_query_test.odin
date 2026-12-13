package cli_tests

import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import "stury:testkit"

@(test)
cli_xml_root_wrapping :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// Multi-key object
	ro := invoke_str({"-c", "--to", "xml", "--root", "doc", "."}, `{"a":1,"b":2}`); defer run_out_destroy(&ro)
	testing.expect_value(t, ro.code, 0)
	testing.expect_value(t, ro.stdout, "<doc><a>1</a><b>2</b></doc>\n")

	// Array
	ra := invoke_str({"-c", "--to", "xml", "--root", "nums", "."}, `[1,2,3]`); defer run_out_destroy(&ra)
	testing.expect_value(t, ra.code, 0)
	testing.expect_value(t, ra.stdout, "<nums><item>1</item><item>2</item><item>3</item></nums>\n")

	// Scalar
	rs := invoke_str({"-c", "--to", "xml", "--root", "msg", "."}, `"hello"`); defer run_out_destroy(&rs)
	testing.expect_value(t, rs.code, 0)
	testing.expect_value(t, rs.stdout, "<msg>hello</msg>\n")

	// Multi-value query stream (0, 1, and N>1 values)
	r0 := invoke_str({"-c", "--to", "xml", "--root", "rows", "empty"}, `{}`); defer run_out_destroy(&r0)
	testing.expect_value(t, r0.code, 0)
	testing.expect_value(t, r0.stdout, "<rows/>\n")

	r1 := invoke_str({"-c", "--to", "xml", "--root", "row", ".[]"}, `[{"x":7}]`); defer run_out_destroy(&r1)
	testing.expect_value(t, r1.code, 0)
	testing.expect_value(t, r1.stdout, "<row><x>7</x></row>\n")

	rn := invoke_str({"-c", "--to", "xml", "--root", "rows", ".[]"}, `[{"x":1},{"x":2}]`); defer run_out_destroy(&rn)
	testing.expect_value(t, rn.code, 0)
	testing.expect_value(t, rn.stdout, "<rows><item><x>1</x></item><item><x>2</x></item></rows>\n")

	// `fmt --from ndjson --to xml --root items`
	rfmt := invoke_str({"fmt", "-c", "--from", "ndjson", "--to", "xml", "--root", "items"}, "{\"a\":1}\n{\"a\":2}\n"); defer run_out_destroy(&rfmt)
	testing.expect_value(t, rfmt.code, 0)
	testing.expect_value(t, rfmt.stdout, "<items><item><a>1</a></item><item><a>2</a></item></items>\n")

	// Invalid XML name & non-XML output rejected with EXIT_USAGE (2)
	rbad_name := invoke_str({"--to", "xml", "--root", "1bad", "."}, `{}`); defer run_out_destroy(&rbad_name)
	testing.expect_value(t, rbad_name.code, 2)

	rbad_fmt := invoke_str({"--to", "json", "--root", "doc", "."}, `{}`); defer run_out_destroy(&rbad_fmt)
	testing.expect_value(t, rbad_fmt.code, 2)

	jf := write_tmp_file(t, dir, "v.json", transmute([]u8)string(`{"a":1}`)); defer delete(jf)
	rbad_fmt_verb := invoke({"fmt", "--root", "doc", jf}); defer run_out_destroy(&rbad_fmt_verb)
	testing.expect_value(t, rbad_fmt_verb.code, 2)

	// Refusal without `--root` suggests `--root NAME`
	rref := invoke_str({"--to", "xml", "."}, `{"a":1,"b":2}`); defer run_out_destroy(&rref)
	testing.expect_value(t, rref.code, 5)
	testing.expect(t, strings.contains(rref.stderr, "--root"), rref.stderr)
}

@(test)
cli_xml_duplicate_attrs_and_xmlns_pairs :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// Duplicate `@attr` keys must not emit invalid XML when duplicates are preserved (fmt --dups all).
	dir_src := `{"a":{"@x":"1","@x":"2"}}`
	df := write_tmp_file(t, dir, "d.json", transmute([]u8)string(dir_src)); defer delete(df)
	rf := invoke({"fmt", "--to", "xml", "--dups", "all", df}); defer run_out_destroy(&rf)
	testing.expect_value(t, rf.code, 5)
	testing.expect(t, !strings.contains(rf.stdout, `x="1" x="2"`), rf.stdout)
	// Default query dups policy is last-wins, so only one attribute survives.
	rd := invoke_str({"-c", "--to", "xml", "."}, dir_src); defer run_out_destroy(&rd)
	testing.expect_value(t, rd.code, 0)
	testing.expect_value(t, rd.stdout, "<a x=\"2\"/>\n")
	// --dups all rejected for check --filter as well as query runs.
	sch := write_tmp_file(t, dir, "s.json", transmute([]u8)string(`{}`)); defer delete(sch)
	rcf := invoke({"check", "--filter", ".a", "--schema", sch, "--dups", "all"}); defer run_out_destroy(&rcf)
	testing.expect_value(t, rcf.code, 2)
	testing.expect(t, strings.contains(rcf.stderr, "--dups all"), rcf.stderr)

	// `@xmlns:p` members bind prefixes: same element, child of a declaring element, and --root wrapper.
	r1 := invoke_str({"--from", "json", "--to", "xml", "-c", "."}, `{"a":{"@xmlns:p":"u","@p:x":"1"}}`); defer run_out_destroy(&r1)
	testing.expect_value(t, r1.code, 0)
	testing.expect_value(t, r1.stdout, "<a xmlns:p=\"u\" p:x=\"1\"/>\n")
	r2 := invoke_str({"-c", "--to", "xml", "--root", "wrap", "."}, `{"@xmlns:p":"u","p:b":{}}`); defer run_out_destroy(&r2)
	testing.expect_value(t, r2.code, 0)
	testing.expect_value(t, r2.stdout, "<wrap xmlns:p=\"u\"><p:b/></wrap>\n")
	r3 := invoke_str({"--from", "json", "--to", "xml", "-c", "."}, `{"p:a":{"@xmlns:p":"urn:x","@p:id":"1","#text":"v"}}`); defer run_out_destroy(&r3)
	testing.expect_value(t, r3.code, 0)
	testing.expect_value(t, r3.stdout, "<p:a xmlns:p=\"urn:x\" p:id=\"1\">v</p:a>\n")

	// Full XML -> JSON --with-attrs -> XML round trip of a prefixed document.
	xf := write_tmp_file(t, dir, "t.xml", transmute([]u8)string(`<p:a xmlns:p="urn:x" p:id="1">v</p:a>`)); defer delete(xf)
	rj := invoke({"--from", "xml", "--with-attrs", "-c", ".", xf}); defer run_out_destroy(&rj)
	testing.expect_value(t, rj.code, 0)
	testing.expect(t, strings.contains(rj.stdout, `"@xmlns:p"`), rj.stdout)
	rx := invoke_str({"--from", "json", "--to", "xml", "-c", "."}, rj.stdout); defer run_out_destroy(&rx)
	testing.expect_value(t, rx.code, 0)
	testing.expect_value(t, rx.stdout, "<p:a xmlns:p=\"urn:x\" p:id=\"1\">v</p:a>\n")
}

@(test)
cli_xpath_and_css :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	xml_src := `<feed xmlns:a="http://example.com/ns"><a:entry id="1"><a:title>First</a:title></a:entry><a:entry id="2"><a:title>Second</a:title></a:entry></feed>`
	xml_f := write_tmp_file(t, dir, "feed.xml", transmute([]u8)xml_src); defer delete(xml_f)

	html_src := `<!doctype html><html><body><a class="nav" href="/docs">Docs</a><a class="nav" href="/api">API</a><p class="note">Hi</p></body></html>`
	html_f := write_tmp_file(t, dir, "page.html", transmute([]u8)html_src); defer delete(html_f)

	// `--xpath` + `--xpath-ns`
	rxp := invoke({"-r", "--xpath", "--xpath-ns", "x=http://example.com/ns", "//x:title/text()", xml_f}); defer run_out_destroy(&rxp)
	testing.expectf(t, rxp.code == 0, "xpath failed: %s", rxp.stderr)
	testing.expect_value(t, rxp.stdout, "First\nSecond\n")

	// `--xpath` on HTML honors case folding
	rxp_html := invoke({"-r", "--xpath", "//A[@class='nav']/@href", html_f}); defer run_out_destroy(&rxp_html)
	testing.expectf(t, rxp_html.code == 0, "xpath html failed: %s", rxp_html.stderr)
	testing.expect_value(t, rxp_html.stdout, "/docs\n/api\n")

	// `~xpath(...)` inside jq
	remb := invoke({"-c", `[~xpath("//*[local-name()='title']/text()")]`, xml_f}); defer run_out_destroy(&remb)
	testing.expectf(t, remb.code == 0, "~xpath failed: %s", remb.stderr)
	testing.expect_value(t, remb.stdout, `["First","Second"]` + "\n")

	// `--css` with `json{}`, `text{}`, `attr{href}`, `html{}`
	rcss_json := invoke({"-c", "--css", "a.nav json{}", html_f}); defer run_out_destroy(&rcss_json)
	testing.expectf(t, rcss_json.code == 0, "css json{} failed: %s", rcss_json.stderr)
	testing.expect(t, strings.contains(rcss_json.stdout, `"tag":"a"`), rcss_json.stdout)
	testing.expect(t, strings.contains(rcss_json.stdout, `"href":"/docs"`), rcss_json.stdout)
	testing.expect(t, strings.contains(rcss_json.stdout, `"text":"Docs"`), rcss_json.stdout)

	rcss_text := invoke({"-r", "--css", "a.nav text{}", html_f}); defer run_out_destroy(&rcss_text)
	testing.expect_value(t, rcss_text.code, 0)
	testing.expect_value(t, rcss_text.stdout, "Docs\nAPI\n")

	rcss_attr := invoke({"-r", "--css", "a.nav attr{href}", html_f}); defer run_out_destroy(&rcss_attr)
	testing.expect_value(t, rcss_attr.code, 0)
	testing.expect_value(t, rcss_attr.stdout, "/docs\n/api\n")

	rcss_html := invoke({"-r", "--css", "p.note html{}", html_f}); defer run_out_destroy(&rcss_html)
	testing.expect_value(t, rcss_html.code, 0)
	testing.expect(t, strings.contains(rcss_html.stdout, `<p class="note">Hi</p>`), rcss_html.stdout)

	// `--xpath --each --to csv`: file 1 parse failure must not drop file 2's buffered CSV output.
	bad_xml := write_tmp_file(t, dir, "bad.xml", transmute([]u8)string(`<broken>`)); defer delete(bad_xml)
	ok_xml := write_tmp_file(t, dir, "ok.xml", transmute([]u8)string(`<items><item><a>1</a></item></items>`)); defer delete(ok_xml)
	rxe := invoke({"--xpath", "--each", "--no-filename", "--to", "csv", "//item", bad_xml, ok_xml}); defer run_out_destroy(&rxe)
	testing.expect(t, rxe.code != 0, "expected non-zero exit due to bad.xml")
	testing.expect(t, strings.contains(rxe.stdout, "1"), rxe.stdout)

	// XPath depth guard refuses deeply nested expressions cleanly.
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	for i in 0 ..< 5000 {
		if i > 0 { strings.write_byte(&sb, '+') }
		strings.write_byte(&sb, '1')
	}
	rdeep := invoke_str({"--xpath", "--from", "xml", strings.to_string(sb)}, "<r/>"); defer run_out_destroy(&rdeep)
	testing.expect_value(t, rdeep.code, 5)

	// Mutual exclusivity & unsupported flag combinations -> exit 2.
	for args in ([?][]string{
		{"--xpath", "--css", "a", html_f},
		{"--explain", "--xpath", "//a", ok_xml},
		{"--seq", "--css", "a", ok_xml},
	}) {
		rmut := invoke(args); defer run_out_destroy(&rmut)
		testing.expect_value(t, rmut.code, 2)
	}
}

@(test)
cli_xinclude_sandbox_and_budget :: proc(t: ^testing.T) {
	testkit.deadline(t)
	outer := make_tmp_dir(t); defer drop_tmp_dir(outer)
	sub, jerr := filepath.join({outer, "box"}, context.allocator)
	testing.expect_value(t, jerr, nil)
	defer delete(sub)
	testing.expect_value(t, os.make_directory(sub), nil)

	secret := write_tmp_file(t, outer, "secret.xml", transmute([]u8)string(`<secret>TOP</secret>`)); defer delete(secret)
	part := write_tmp_file(t, sub, "part.xml", transmute([]u8)string(`<item>hello</item>`)); defer delete(part)
	// Windows-1252 euro sign (0x80) + "5"
	txt_f := write_tmp_file(t, sub, "price.txt", []u8{0x80, '5'}); defer delete(txt_f)

	main_ok := write_tmp_file(t, sub, "main.xml", transmute([]u8)string(
		`<root xmlns:xi="http://www.w3.org/2001/XInclude">` +
		`<xi:include href="part.xml"/>` +
		`<price><xi:include href="price.txt" parse="text" encoding="windows-1252"/></price>` +
		`<xi:include href="missing.xml"><xi:fallback><fb>ok</fb></xi:fallback></xi:include>` +
		`</root>`,
	)); defer delete(main_ok)

	// Disabled by default (`xi:include` stays literal).
	rdef := invoke({"-c", ".", main_ok}); defer run_out_destroy(&rdef)
	testing.expect_value(t, rdef.code, 0)
	testing.expect(t, !strings.contains(rdef.stdout, `"hello"`), rdef.stdout)

	// Enabled via `--xinclude`: expands xml, windows-1252 text (U+20AC = €), and in-sandbox fallback.
	rxi := invoke({"-c", "--xinclude", ".", main_ok}); defer run_out_destroy(&rxi)
	testing.expectf(t, rxi.code == 0, "--xinclude failed: %s", rxi.stderr)
	testing.expect(t, strings.contains(rxi.stdout, `"hello"`), rxi.stdout)
	testing.expect(t, strings.contains(rxi.stdout, "€5"), rxi.stdout)
	testing.expect(t, strings.contains(rxi.stdout, `"fb":"ok"`), rxi.stdout)

	// Traversal (`../secret.xml`) is forbidden and must not trigger `<xi:fallback>`.
	trav_xml := write_tmp_file(t, sub, "trav.xml", transmute([]u8)string(
		`<root xmlns:xi="http://www.w3.org/2001/XInclude">` +
		`<xi:include href="../secret.xml"><xi:fallback><fb>should-not-run</fb></xi:fallback></xi:include>` +
		`</root>`,
	)); defer delete(trav_xml)

	rtrav := invoke({"-c", "--xinclude", ".", trav_xml}); defer run_out_destroy(&rtrav)
	testing.expect_value(t, rtrav.code, 5)
	testing.expect(t, !strings.contains(rtrav.stdout, "TOP"), rtrav.stdout)
	testing.expect(t, !strings.contains(rtrav.stdout, "should-not-run"), rtrav.stdout)

	// Symlink escape inside sandbox is forbidden and must not trigger `<xi:fallback>`.
	when ODIN_OS != .Windows {
		link_p, _ := filepath.join({sub, "escape.xml"}, context.allocator); defer delete(link_p)
		if os.symlink(secret, link_p) == nil {
			sym_xml := write_tmp_file(t, sub, "sym.xml", transmute([]u8)string(
				`<root xmlns:xi="http://www.w3.org/2001/XInclude">` +
				`<xi:include href="escape.xml"><xi:fallback><fb>no</fb></xi:fallback></xi:include>` +
				`</root>`,
			)); defer delete(sym_xml)
			rsym := invoke({"-c", "--xinclude", ".", sym_xml}); defer run_out_destroy(&rsym)
			testing.expect_value(t, rsym.code, 5)
			testing.expect(t, !strings.contains(rsym.stdout, "TOP"), rsym.stdout)
		}
	}

	// Budget/expansion limit exceeded must not be swallowed by `<xi:fallback>`.
	big_txt := strings.repeat("A", 4096, context.allocator); defer delete(big_txt)
	big_f := write_tmp_file(t, sub, "big.txt", transmute([]u8)big_txt); defer delete(big_f)
	lim_doc := `<root xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="big.txt" parse="text"><xi:fallback>SWALLOWED</xi:fallback></xi:include></root>`
	lim_f := write_tmp_file(t, sub, "lim.xml", transmute([]u8)lim_doc); defer delete(lim_f)
	rlim := invoke({"--xinclude", "--xinclude-base", sub, "--expansion-limit", "512", ".", lim_f}); defer run_out_destroy(&rlim)
	testing.expect(t, rlim.code != 0, "expected expansion limit exceeded to fail")
	testing.expect(t, !strings.contains(rlim.stdout, "SWALLOWED"), "fallback must not swallow budget error")

	// Text transcoding expansion (latin1 1B -> UTF-8 2B) enforces `--expansion-limit`.
	lat := make([]u8, 400, context.allocator); defer delete(lat)
	for &b in lat { b = 0xE9 } // 400 bytes latin1 -> 800 bytes UTF-8
	lat_f := write_tmp_file(t, sub, "lat.txt", lat); defer delete(lat_f)
	tdoc := `<root xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="lat.txt" parse="text" encoding="latin1"/></root>`
	tf := write_tmp_file(t, sub, "trans.xml", transmute([]u8)tdoc); defer delete(tf)
	rt := invoke({"--xinclude", "--xinclude-base", sub, "--expansion-limit", "600", ".", tf}); defer run_out_destroy(&rt)
	testing.expect(t, rt.code != 0, "expected transcode expansion over --expansion-limit to fail")

	// `--xinclude-base` pointing to a regular file is rejected.
	rfile := invoke({"--xinclude", "--xinclude-base", big_f, ".", lim_f}); defer run_out_destroy(&rfile)
	testing.expect(t, rfile.code != 0, "expected regular file as --xinclude-base to fail")
	testing.expect(t, strings.contains(rfile.stderr, "not a directory"), rfile.stderr)

	// XML input with UTF-8 BOM + >64 leading spaces still triggers XInclude.
	inc_f := write_tmp_file(t, sub, "vpart.xml", transmute([]u8)string(`<v>42</v>`)); defer delete(inc_f)
	bom_ws := make([dynamic]u8); defer delete(bom_ws)
	append(&bom_ws, 0xEF, 0xBB, 0xBF)
	for _ in 0 ..< 80 { append(&bom_ws, ' ') }
	append(&bom_ws, ..transmute([]u8)string(`<root xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="vpart.xml"/></root>`))
	rbom := invoke({"--from", "xml", "--xinclude", "--xinclude-base", sub, "-r", ".root.v"}, bom_ws[:]); defer run_out_destroy(&rbom)
	testing.expectf(t, rbom.code == 0, "BOM+whitespace XInclude failed: %s", rbom.stderr)
	testing.expect_value(t, rbom.stdout, "42\n")
}

@(test)
cli_query_dropped_facts_and_xpath_nonfinite :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. S1-11 & DOC-72: XML -> JSON container query emits `dropped attributes` note on stderr,
	//    while raw scalar output (`-r`), leaf scalar projections, and attr/text projections stay silent
	//    unless `--facts` is explicitly passed.
	xml_src := `<r><item id="42">bolt</item><plain>ok</plain></r>`
	r_all := invoke_str({"--from", "xml", "--to", "json", "-c", "."}, xml_src); defer run_out_destroy(&r_all)
	testing.expect_value(t, r_all.code, 0)
	testing.expect(t, strings.contains(r_all.stderr, "dropped attributes"), r_all.stderr)
	testing.expect(t, strings.contains(r_all.stdout, `"item":"bolt"`), r_all.stdout)

	r_raw_leaf := invoke_str({"--from", "xml", "-r", ".r.item"}, xml_src); defer run_out_destroy(&r_raw_leaf)
	testing.expect_value(t, r_raw_leaf.code, 0)
	testing.expect_value(t, r_raw_leaf.stdout, "bolt\n")
	testing.expect_value(t, r_raw_leaf.stderr, "")

	r_leaf := invoke_str({"--from", "xml", "-c", ".r.item"}, xml_src); defer run_out_destroy(&r_leaf)
	testing.expect_value(t, r_leaf.code, 0)
	testing.expect_value(t, r_leaf.stdout, "\"bolt\"\n")
	testing.expect_value(t, r_leaf.stderr, "")

	r_leaf_facts := invoke_str({"--from", "xml", "--facts", "-c", ".r.item"}, xml_src); defer run_out_destroy(&r_leaf_facts)
	testing.expect_value(t, r_leaf_facts.code, 0)
	testing.expect_value(t, r_leaf_facts.stdout, "\"bolt\"\n")
	testing.expect(t, strings.contains(r_leaf_facts.stderr, "dropped attributes"), r_leaf_facts.stderr)

	r_attr := invoke_str({"--from", "xml", "--to", "json", "-c", ".r.item.&id"}, xml_src); defer run_out_destroy(&r_attr)
	testing.expect_value(t, r_attr.code, 0)
	testing.expect_value(t, r_attr.stdout, "\"42\"\n")
	testing.expect_value(t, r_attr.stderr, "")

	r_plain := invoke_str({"--from", "xml", "--to", "json", "-c", ".r.plain"}, xml_src); defer run_out_destroy(&r_plain)
	testing.expect_value(t, r_plain.code, 0)
	testing.expect_value(t, r_plain.stdout, "\"ok\"\n")
	testing.expect_value(t, r_plain.stderr, "")

	// Selective XML query keeps partial scanning (does not force whole-doc build without `--facts`).
	r_exp := invoke_str({"--from", "xml", "--explain", "-r", ".r.item"}, xml_src); defer run_out_destroy(&r_exp)
	testing.expect_value(t, r_exp.code, 0)
	testing.expect(t, !strings.contains(r_exp.stderr, "dropped attributes"), r_exp.stderr)
	testing.expect(t, strings.contains(r_exp.stderr, "partial") || strings.contains(r_exp.stderr, "projection_direct"), r_exp.stderr)

	// `--facts` on JSONC query reports dropped comments (silent without `--facts`).
	jsonc_src := "// header comment\n{\"a\":1}\n"
	r_jc_facts := invoke_str({"--from", "jsonc", "--facts", "-c", "."}, jsonc_src); defer run_out_destroy(&r_jc_facts)
	testing.expect_value(t, r_jc_facts.code, 0)
	testing.expect_value(t, r_jc_facts.stdout, "{\"a\":1}\n")
	testing.expect(t, strings.contains(r_jc_facts.stderr, "dropped comments"), r_jc_facts.stderr)

	r_jc_quiet := invoke_str({"--from", "jsonc", "-c", "."}, jsonc_src); defer run_out_destroy(&r_jc_quiet)
	testing.expect_value(t, r_jc_quiet.code, 0)
	testing.expect_value(t, r_jc_quiet.stderr, "")

	// 2. S3-28: XPath non-finite JSON serialization emits `null` consistently for +Inf, -Inf, and NaN,
	//    while `string(1 div 0)` stays `"Infinity"` and `--to yaml` / `--to json5` stay native.
	r_pinf := invoke_str({"--xpath", "-c", "1 div 0"}, `<r/>`); defer run_out_destroy(&r_pinf)
	testing.expect_value(t, r_pinf.code, 0)
	testing.expect_value(t, r_pinf.stdout, "null\n")

	r_ninf := invoke_str({"--xpath", "-c", "-1 div 0"}, `<r/>`); defer run_out_destroy(&r_ninf)
	testing.expect_value(t, r_ninf.code, 0)
	testing.expect_value(t, r_ninf.stdout, "null\n")

	r_nan := invoke_str({"--xpath", "-c", "0 div 0"}, `<r/>`); defer run_out_destroy(&r_nan)
	testing.expect_value(t, r_nan.code, 0)
	testing.expect_value(t, r_nan.stdout, "null\n")

	r_str := invoke_str({"--xpath", "-r", "string(1 div 0)"}, `<r/>`); defer run_out_destroy(&r_str)
	testing.expect_value(t, r_str.code, 0)
	testing.expect_value(t, r_str.stdout, "Infinity\n")

	r_j5 := invoke_str({"--xpath", "--to", "json5", "1 div 0"}, `<r/>`); defer run_out_destroy(&r_j5)
	testing.expect_value(t, r_j5.code, 0)
	testing.expect(t, strings.contains(r_j5.stdout, "Infinity"), r_j5.stdout)

	r_yaml := invoke_str({"--xpath", "--to", "yaml", "-1 div 0"}, `<r/>`); defer run_out_destroy(&r_yaml)
	testing.expect_value(t, r_yaml.code, 0)
	testing.expect(t, strings.contains(r_yaml.stdout, "-.inf"), r_yaml.stdout)
}

@(test)
cli_xml_attribute_write_and_mixed_policy :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// `@name` members become attributes and `#text` members become text.
	r := invoke_str({"--from", "json", "--to", "xml", "."}, `{"r":{"@a":"1","b":"x","#text":"tail"}}`)
	defer run_out_destroy(&r)
	testing.expect_value(t, r.code, 0)
	testing.expect_value(t, r.stdout, "<r a=\"1\"><b>x</b>tail</r>\n")

	// Plain-JSON mixed content is refused by default because the `#text` run order is lost.
	mixed := `{"r":{"@a":"1","#text":["before "," after"],"b":"x"}}`
	rm := invoke_str({"--from", "json", "--to", "xml", "."}, mixed)
	defer run_out_destroy(&rm)
	testing.expect_value(t, rm.code, 5)
	testing.expect(t, strings.contains(rm.stderr, "value cannot be spelled"), rm.stderr)

	// The explicit lossy opt-in keeps the old projection.
	ra := invoke_str({"--from", "json", "--to", "xml", "--xml-mixed", "allow", "."}, mixed)
	defer run_out_destroy(&ra)
	testing.expect_value(t, ra.code, 0)
	testing.expect_value(t, ra.stdout, "<r a=\"1\">before  after<b>x</b></r>\n")

	// Invalid policy values are usage errors.
	rb := invoke_str({"--from", "json", "--to", "xml", "--xml-mixed", "maybe", "."}, mixed)
	defer run_out_destroy(&rb)
	testing.expect_value(t, rb.code, 2)
	testing.expect(t, strings.contains(rb.stderr, "--xml-mixed"), rb.stderr)
}
