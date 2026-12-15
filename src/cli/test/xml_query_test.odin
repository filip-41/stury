package cli_tests

import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import "stury:cli"
import "stury:testkit"

@(test)
cli_xml_root_wrapping :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	Root_Case :: struct { args: []string, input, want: string }
	for tc in ([?]Root_Case{
		{{"-c", "--to", "xml", "--root", "doc", "."}, `{"a":1,"b":2}`, "<doc><a>1</a><b>2</b></doc>\n"},
		{{"-c", "--to", "xml", "--root", "nums", "."}, `[1,2,3]`, "<nums><item>1</item><item>2</item><item>3</item></nums>\n"},
		{{"-c", "--to", "xml", "--root", "msg", "."}, `"hello"`, "<msg>hello</msg>\n"},
		{{"-c", "--to", "xml", "--root", "rows", "empty"}, `{}`, "<rows/>\n"},
		{{"-c", "--to", "xml", "--root", "row", ".[]"}, `[{"x":7}]`, "<row><x>7</x></row>\n"},
		{{"-c", "--to", "xml", "--root", "rows", ".[]"}, `[{"x":1},{"x":2}]`, "<rows><item><x>1</x></item><item><x>2</x></item></rows>\n"},
		{{"fmt", "-c", "--from", "ndjson", "--to", "xml", "--root", "items"}, "{\"a\":1}\n{\"a\":2}\n", "<items><item><a>1</a></item><item><a>2</a></item></items>\n"},
	}) {
		expect_cli(t, tc.args, stdin_text = tc.input, want_stdout = tc.want)
	}

	jf := write_tmp_str(t, dir, "v.json", `{"a":1}`); defer delete(jf)
	for bad in ([?][]string{
		{"--to", "xml", "--root", "1bad", "."},
		{"--to", "json", "--root", "doc", "."},
		{"fmt", "--root", "doc", jf},
	}) {
		expect_cli(t, bad, stdin_text = `{}`, want_code = 2)
	}
	expect_cli(t, {"--to", "xml", "."}, stdin_text = `{"a":1,"b":2}`, want_code = 5, stderr_contains = "--root")
}

@(test)
cli_xml_duplicate_attrs_and_xmlns_pairs :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// Duplicate `@attr` keys must not emit invalid XML when duplicates are preserved (fmt --dups all).
	dir_src := `{"a":{"@x":"1","@x":"2"}}`
	df := write_tmp_str(t, dir, "d.json", dir_src); defer delete(df)
	rf := invoke({"fmt", "--to", "xml", "--dups", "all", df}); defer run_out_destroy(&rf)
	testing.expect_value(t, rf.code, 5)
	testing.expect(t, !strings.contains(rf.stdout, `x="1" x="2"`), rf.stdout)

	sch := write_tmp_str(t, dir, "s.json", `{}`); defer delete(sch)
	expect_cli(t, {"check", "--filter", ".a", "--schema", sch, "--dups", "all"}, want_code = 2, stderr_contains = "--dups all")

	// Default query dups policy (last-wins) and `@xmlns:p` prefix bindings.
	Xmlns_Case :: struct { args: []string, input, want: string }
	for xc in ([?]Xmlns_Case{
		{{"-c", "--to", "xml", "."}, dir_src, "<a x=\"2\"/>\n"},
		{{"--from", "json", "--to", "xml", "-c", "."}, `{"a":{"@xmlns:p":"u","@p:x":"1"}}`, "<a xmlns:p=\"u\" p:x=\"1\"/>\n"},
		{{"-c", "--to", "xml", "--root", "wrap", "."}, `{"@xmlns:p":"u","p:b":{}}`, "<wrap xmlns:p=\"u\"><p:b/></wrap>\n"},
		{{"--from", "json", "--to", "xml", "-c", "."}, `{"p:a":{"@xmlns:p":"urn:x","@p:id":"1","#text":"v"}}`, "<p:a xmlns:p=\"urn:x\" p:id=\"1\">v</p:a>\n"},
	}) {
		expect_cli(t, xc.args, stdin_text = xc.input, want_stdout = xc.want)
	}

	// Full XML -> JSON --with-attrs -> XML round trip of a prefixed document.
	xf := write_tmp_str(t, dir, "t.xml", `<p:a xmlns:p="urn:x" p:id="1">v</p:a>`); defer delete(xf)
	rj := invoke({"--from", "xml", "--with-attrs", "-c", ".", xf}); defer run_out_destroy(&rj)
	testing.expect_value(t, rj.code, 0)
	testing.expect(t, strings.contains(rj.stdout, `"@xmlns:p"`), rj.stdout)
	expect_cli(t, {"--from", "json", "--to", "xml", "-c", "."}, stdin_text = rj.stdout, want_stdout = "<p:a xmlns:p=\"urn:x\" p:id=\"1\">v</p:a>\n")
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
	jsonc_src := "// header comment\n{\"a\":1}\n"
	expect_cli(t, {"--from", "xml", "--to", "json", "-c", "."}, stdin_text = xml_src, stdout_contains = `"item":"bolt"`, stderr_contains = "dropped attributes")
	Facts_Case :: struct { args: []string, input, want_out, want_err_sub: string, exact_empty_err: bool }
	for fc in ([?]Facts_Case{
		{{"--from", "xml", "-r", ".r.item"}, xml_src, "bolt\n", "", true},
		{{"--from", "xml", "-c", ".r.item"}, xml_src, "\"bolt\"\n", "", true},
		{{"--from", "xml", "--facts", "-c", ".r.item"}, xml_src, "\"bolt\"\n", "dropped attributes", false},
		{{"--from", "xml", "--to", "json", "-c", ".r.item.&id"}, xml_src, "\"42\"\n", "", true},
		{{"--from", "xml", "--to", "json", "-c", ".r.plain"}, xml_src, "\"ok\"\n", "", true},
		{{"--from", "jsonc", "--facts", "-c", "."}, jsonc_src, "{\"a\":1}\n", "dropped comments", false},
		{{"--from", "jsonc", "-c", "."}, jsonc_src, "{\"a\":1}\n", "", true},
	}) {
		r := invoke_str(fc.args, fc.input); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, fc.want_out)
		if fc.exact_empty_err { testing.expect_value(t, r.stderr, "") }
		if fc.want_err_sub != "" { testing.expect(t, strings.contains(r.stderr, fc.want_err_sub), r.stderr) }
	}
	// Selective XML query keeps partial scanning (does not force whole-doc build without `--facts`).
	r_exp := invoke_str({"--from", "xml", "--explain", "-r", ".r.item"}, xml_src); defer run_out_destroy(&r_exp)
	testing.expect_value(t, r_exp.code, 0)
	testing.expect(t, !strings.contains(r_exp.stderr, "dropped attributes"), r_exp.stderr)
	testing.expect(t, strings.contains(r_exp.stderr, "partial") || strings.contains(r_exp.stderr, "projection_direct"), r_exp.stderr)

	// 2. S3-28: XPath non-finite JSON serialization emits `null` consistently for +Inf, -Inf, and NaN,
	//    while `string(1 div 0)` stays `"Infinity"` and `--to yaml` / `--to json5` stay native.
	for tc in ([?]struct{ args: []string, exact, sub: string }{
		{{"--xpath", "-c", "1 div 0"}, "null\n", ""},
		{{"--xpath", "-c", "-1 div 0"}, "null\n", ""},
		{{"--xpath", "-c", "0 div 0"}, "null\n", ""},
		{{"--xpath", "-r", "string(1 div 0)"}, "Infinity\n", ""},
		{{"--xpath", "--to", "json5", "1 div 0"}, "", "Infinity"},
		{{"--xpath", "--to", "yaml", "-1 div 0"}, "", "-.inf"},
	}) {
		if tc.exact != "" {
			expect_cli(t, tc.args, stdin_text = `<r/>`, want_stdout = tc.exact)
		} else {
			expect_cli(t, tc.args, stdin_text = `<r/>`, stdout_contains = tc.sub)
		}
	}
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
	expect_cli(t, {"--from", "json", "--to", "xml", "--xml-mixed", "maybe", "."}, stdin_text = mixed, want_code = 2, stderr_contains = "--xml-mixed")
}

@(test)
coverage_xinclude_base_and_markup_extensionless :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	inc_dir := make_subdir(t, dir, "inc"); defer delete(inc_dir)

	// Part file lives inside `inc_dir`; main XML file lives OUTSIDE `inc_dir` (in `dir`).
	part_f := write_tmp_str(t, inc_dir, "part.xml", "<item>included</item>"); defer delete(part_f)
	txt_f := write_tmp_str(t, inc_dir, "note.txt", "plain text"); defer delete(txt_f)
	main_xml := `<root xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="part.xml"/><xi:include href="note.txt" parse="text"/><xi:include href="missing.xml"><xi:fallback><fb>ok</fb></xi:fallback></xi:include></root>`
	main_f := write_tmp_str(t, dir, "doc_no_ext", main_xml); defer delete(main_f)

	expect_cli(t, {"--xinclude", "--xinclude-base", inc_dir, "--xpath", "-r", "//item/text()", main_f}, want_stdout = "included\n")
	expect_cli(t, {"--xinclude", "--xinclude-base", inc_dir, "--xpath", "-r", "//fb/text()", main_f}, want_stdout = "ok\n")

	h1 := write_tmp_str(t, dir, "p1.html", `<html><body><a class="x">one</a></body></html>`); defer delete(h1)
	h2 := write_tmp_str(t, dir, "p2.html", `<html><body><a class="x">two</a></body></html>`); defer delete(h2)
	rcss := invoke({"--css", "--each", "-r", "a.x text{}", h1, h2}); defer run_out_destroy(&rcss)
	testing.expect_value(t, rcss.code, 0)
	testing.expect(t, strings.contains(rcss.stdout, "one") && strings.contains(rcss.stdout, "two"), rcss.stdout)
}

@(test)
html_fmt_full_document_carries_doctype :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	want_full :: "<!DOCTYPE html>\n<html>\n  <head></head>\n  <body>\n    <p>x</p>\n  </body>\n</html>\n"
	// Fragmentary input -> full document, fragment stays fragmentary, fragment -> html gains doctype, compact carries doctype.
	Html_Fmt_Case :: struct { args: []string, input, want, check_from: string }
	for hc in ([?]Html_Fmt_Case{
		{{"fmt", "--from", "html", "--to", "html"}, `<p>x</p>`, want_full, "html"},
		{{"fmt", "--from", "html", "--to", "html"}, want_full, want_full, ""},
		{{"fmt", "--from", "html:fragment", "--to", "html:fragment"}, `<p>x</p>`, "<p>x</p>\n", "html:fragment"},
		{{"fmt", "--from", "html:fragment", "--to", "html"}, `<p>x</p>`, "<!DOCTYPE html>\n<p>x</p>\n", "html"},
		{{"fmt", "--from", "html", "--to", "html", "--compact-output"}, `<p>x</p>`, "<!DOCTYPE html><html><head></head><body><p>x</p></body></html>\n", ""},
	}) {
		r := invoke_str(hc.args, hc.input); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stderr, "")
		testing.expect_value(t, r.stdout, hc.want)
		if hc.check_from != "" { expect_cli(t, {"check", "--from", hc.check_from}, stdin_text = r.stdout) }
	}

	// `fmt --check` accepts the formatted file and rejects the same document without a doctype.
	f1 := write_tmp_str(t, dir, "formatted.html", want_full); defer delete(f1)
	f2 := write_tmp_str(t, dir, "plain.html", "<html><body><p>x</p></body></html>\n"); defer delete(f2)
	expect_cli(t, {"fmt", "--check", f1})
	expect_cli(t, {"fmt", "--check", f2}, want_code = 1)

	// Existing doctype stays singular & idempotent; leading comments survive synthesis & check.
	rd := invoke_str({"fmt", "--from", "html", "--to", "html"}, `<!DOCTYPE html><html><head><title>t</title></head><body><p>x</p></body></html>`); defer run_out_destroy(&rd)
	testing.expect_value(t, rd.code, 0)
	testing.expect_value(t, strings.count(rd.stdout, "<!DOCTYPE"), 1)
	expect_cli(t, {"fmt", "--from", "html", "--to", "html"}, stdin_text = rd.stdout, want_stdout = rd.stdout)

	rl := invoke_str({"fmt", "--from", "html", "--to", "html"}, `<!-- lead --><html><body><p>x</p></body></html>`); defer run_out_destroy(&rl)
	testing.expect_value(t, rl.code, 0)
	testing.expect(t, strings.contains(rl.stdout, "<!DOCTYPE html>") && strings.contains(rl.stdout, "<!-- lead -->"), rl.stdout)
	expect_cli(t, {"fmt", "--from", "html", "--to", "html"}, stdin_text = rl.stdout, want_stdout = rl.stdout)
	expect_cli(t, {"check", "--from", "html"}, stdin_text = rl.stdout)
}

@(test)
html_fmt_with_attrs_materialized_round_trip :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Multiple attribute-only `<meta>` siblings materialized by `--with-attrs` spell back with every attribute preserved.
	src := `<html><head><meta charset="utf-8"><meta name="x" content="y"></head><body><p>x</p></body></html>`
	want_meta :: "<!DOCTYPE html>\n<html>\n  <head>\n    <meta charset=\"utf-8\">\n    <meta name=\"x\" content=\"y\">\n  </head>\n  <body>\n    <p>x</p>\n  </body>\n</html>\n"
	r := invoke_str({"fmt", "--from", "html", "--to", "html", "--with-attrs"}, src); defer run_out_destroy(&r)
	testing.expect_value(t, r.code, 0)
	testing.expect_value(t, r.stderr, "")
	testing.expect_value(t, r.stdout, want_meta)
	expect_cli(t, {"check", "--from", "html"}, stdin_text = r.stdout)
	expect_cli(t, {"fmt", "--from", "html", "--to", "html"}, stdin_text = r.stdout, want_stdout = r.stdout)

	for tc in ([?]struct { src, want: string }{
		{`<html><head><meta charset="utf-8"></head><body><p>x</p></body></html>`, `<meta charset="utf-8">`},
		{`<html><body><p class="x">hi</p></body></html>`, `<p class="x">hi</p>`},
		{`<html><body><div class="x"><p>hi</p></div></body></html>`, `<div class="x">`},
		{`<html><body><img src="a.png" alt="A"></body></html>`, `<img src="a.png" alt="A">`},
		{`<html><body><p class="a">1</p><p class="b">2</p></body></html>`, `<p class="b">2</p>`},
	}) {
		expect_cli(t, {"fmt", "--from", "html", "--to", "html", "--with-attrs"}, stdin_text = tc.src, stdout_contains = tc.want)
	}

	expect_cli(t, {"fmt", "--from", "html:fragment", "--to", "html:fragment", "--with-attrs"},
		stdin_text = `<p class="x">hi</p><img src="a.png">`, want_stdout = "<p class=\"x\">hi</p>\n<img src=\"a.png\">\n")
	expect_cli(t, {"--from", "json", "--to", "html", "."},
		stdin_text = `{"br":{"@class":"x","#text":"hi"}}`, want_code = 5, stderr_contains = "cannot be spelled")
}

@(test)
edit_refuses_xinclude_safety_guard :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	inc_xml := `<part>secret</part>`
	main_xml := `<root xmlns:xi="http://www.w3.org/2001/XInclude"><a/><xi:include href="inc.xml"/></root>` + "\n"
	inc_f := write_tmp_str(t, dir, "inc.xml", inc_xml); defer delete(inc_f)
	main_f := write_tmp_str(t, dir, "main.xml", main_xml); defer delete(main_f)
	patch_f := write_tmp_str(t, dir, "patch.json", `[{"op":"replace","path":"/root/a","value":"x"}]`); defer delete(patch_f)

	for args in ([?][]string{
		{"edit", "--xinclude", `.root.a = "x"`, main_f},
		{"--xinclude", "edit", "-i", `.root.a = "x"`, main_f},
		{"--xinclude", "--xinclude-base", dir, "edit", `.root.a = "x"`, main_f},
		{"edit", "-i", "--xinclude", `.root.a = "x"`, main_f},
		{"edit", "-i", "--xinclude", "--xinclude-base", dir, `.root.a = "x"`, main_f},
		{"edit", "-i", "--xinclude", "--patch", patch_f, main_f},
	}) {
		r := invoke(args); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 2, "args=%v expected exit 2, got %d (stderr=%q)", args, r.code, r.stderr)
		testing.expect_value(t, r.stdout, "")
		testing.expectf(t, strings.contains(r.stderr, "--xinclude") && strings.contains(r.stderr, "edit"), "args=%v stderr=%q", args, r.stderr)
	}

	// Both main and included files remain completely untouched.
	got_main, e_m := os.read_entire_file(main_f, context.allocator); testing.expect_value(t, e_m, nil); defer delete(got_main)
	got_inc, e_i := os.read_entire_file(inc_f, context.allocator); testing.expect_value(t, e_i, nil); defer delete(got_inc)
	testing.expect_value(t, string(got_main), main_xml)
	testing.expect_value(t, string(got_inc), inc_xml)

	// Defense-in-depth in `read_input_view` also refuses `--xinclude` when `command == .Edit`.
	err_sb := strings.builder_make(); defer strings.builder_destroy(&err_sb)
	opts := cli.Options{command = .Edit, xinclude = true}
	v, ok := cli.read_input_view(main_f, nil, strings.to_writer(&err_sb), context.allocator, opts = &opts)
	defer cli.input_view_release(&v)
	testing.expect(t, !ok && v.data_err, "read_input_view must refuse xinclude under Edit")
	testing.expect(t, strings.contains(strings.to_string(err_sb), "--xinclude"), strings.to_string(err_sb))
}
