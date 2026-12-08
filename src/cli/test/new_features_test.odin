package cli_tests

import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import "stury:testkit"

@(private = "file")
SAMPLE_BZ2_JSON := [?]u8{
	0x42, 0x5a, 0x68, 0x39, 0x31, 0x41, 0x59, 0x26, 0x53, 0x59, 0x8e, 0x71, 0x5a, 0x38, 0x00, 0x00,
	0x0a, 0x59, 0x80, 0x00, 0x10, 0x10, 0x04, 0x14, 0x10, 0x0e, 0x09, 0x80, 0x0a, 0x20, 0x00, 0x22,
	0x9e, 0x53, 0x43, 0x35, 0x36, 0xa1, 0x00, 0x00, 0x1a, 0x9f, 0x3e, 0xa9, 0x44, 0xe2, 0xc3, 0x60,
	0xd0, 0xb7, 0xf1, 0x77, 0x24, 0x53, 0x85, 0x09, 0x08, 0xe7, 0x15, 0xa3, 0x80,
}

@(private = "file")
SAMPLE_XZ_JSON := [?]u8{
	0xfd, 0x37, 0x7a, 0x58, 0x5a, 0x00, 0x00, 0x04, 0xe6, 0xd6, 0xb4, 0x46, 0x02, 0x00, 0x21, 0x01,
	0x16, 0x00, 0x00, 0x00, 0x74, 0x2f, 0xe5, 0xa3, 0x01, 0x00, 0x15, 0x7b, 0x22, 0x63, 0x6f, 0x64,
	0x65, 0x63, 0x22, 0x3a, 0x22, 0x6f, 0x6b, 0x22, 0x2c, 0x22, 0x6e, 0x22, 0x3a, 0x34, 0x32, 0x7d,
	0x0a, 0x00, 0x00, 0x00, 0x16, 0x67, 0xf4, 0xbb, 0x64, 0x73, 0x5e, 0x22, 0x00, 0x01, 0x2e, 0x16,
	0x56, 0x09, 0x55, 0xdf, 0x1f, 0xb6, 0xf3, 0x7d, 0x01, 0x00, 0x00, 0x00, 0x00, 0x04, 0x59, 0x5a,
}

@(private = "file")
SAMPLE_ZLIB_JSON := [?]u8{
	0x78, 0x9c, 0xab, 0x56, 0x4a, 0xce, 0x4f, 0x49, 0x4d, 0x56, 0xb2, 0x52, 0xca, 0xcf, 0x56, 0xd2,
	0x51, 0xca, 0x53, 0xb2, 0x32, 0x31, 0xaa, 0xe5, 0x02, 0x00, 0x4d, 0x53, 0x06, 0x1b,
}

// 1. `stury inspect` across Parquet, Arrow, XLSX, ODS, CSV, multi-file, stdin, and unsupported format.
@(test)
cli_inspect_verb :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	src := `[{"id":1,"city":"Prague","temp":18.5},{"id":2,"city":"Oslo","temp":7.0}]`
	json_f := write_tmp_file(t, dir, "cities.json", transmute([]u8)src); defer delete(json_f)
	csv_f := write_tmp_file(t, dir, "cities.csv", transmute([]u8)string("id,city,temp\n1,Prague,18.5\n2,Oslo,7.0\n")); defer delete(csv_f)

	rpq := invoke({"fmt", "--to", "parquet", json_f}); defer run_out_destroy(&rpq)
	testing.expect_value(t, rpq.code, 0)
	pq_f := write_tmp_file(t, dir, "cities.parquet", transmute([]u8)rpq.stdout); defer delete(pq_f)

	raf := invoke({"fmt", "--to", "arrow", json_f}); defer run_out_destroy(&raf)
	testing.expect_value(t, raf.code, 0)
	af_f := write_tmp_file(t, dir, "cities.arrow", transmute([]u8)raf.stdout); defer delete(af_f)

	rxlsx := invoke({"fmt", "--to", "xlsx", json_f}); defer run_out_destroy(&rxlsx)
	testing.expect_value(t, rxlsx.code, 0)
	xlsx_f := write_tmp_file(t, dir, "cities.xlsx", transmute([]u8)rxlsx.stdout); defer delete(xlsx_f)

	rods := invoke({"fmt", "--to", "ods", json_f}); defer run_out_destroy(&rods)
	testing.expect_value(t, rods.code, 0)
	ods_f := write_tmp_file(t, dir, "cities.ods", transmute([]u8)rods.stdout); defer delete(ods_f)

	// Parquet inspect (file + stdin auto-detect)
	ipq := invoke({"inspect", "-c", pq_f}); defer run_out_destroy(&ipq)
	testing.expect_value(t, ipq.code, 0)
	testing.expect(t, strings.contains(ipq.stdout, `"format":"parquet"`), ipq.stdout)
	testing.expect(t, strings.contains(ipq.stdout, `"num_rows":2`), ipq.stdout)
	testing.expect(t, strings.contains(ipq.stdout, `"path":"city"`), ipq.stdout)

	ipq_stdin := invoke({"inspect", "-c"}, transmute([]u8)rpq.stdout); defer run_out_destroy(&ipq_stdin)
	testing.expect_value(t, ipq_stdin.code, 0)
	testing.expect(t, strings.contains(ipq_stdin.stdout, `"format":"parquet"`), ipq_stdin.stdout)

	// Arrow inspect
	iaf := invoke({"inspect", "-c", af_f}); defer run_out_destroy(&iaf)
	testing.expect_value(t, iaf.code, 0)
	testing.expect(t, strings.contains(iaf.stdout, `"format":"arrow"`), iaf.stdout)
	testing.expect(t, strings.contains(iaf.stdout, `"is_file":true`), iaf.stdout)
	testing.expect(t, strings.contains(iaf.stdout, `"num_batches":1`), iaf.stdout)

	// XLSX & ODS inspect
	ixlsx := invoke({"inspect", "-c", xlsx_f}); defer run_out_destroy(&ixlsx)
	testing.expect_value(t, ixlsx.code, 0)
	testing.expect(t, strings.contains(ixlsx.stdout, `"format":"xlsx"`), ixlsx.stdout)
	testing.expect(t, strings.contains(ixlsx.stdout, `"headers":["id","city","temp"]`), ixlsx.stdout)

	iods := invoke({"inspect", "-c", ods_f}); defer run_out_destroy(&iods)
	testing.expect_value(t, iods.code, 0)
	testing.expect(t, strings.contains(iods.stdout, `"format":"ods"`), iods.stdout)
	testing.expect(t, strings.contains(iods.stdout, `"row_count":`), iods.stdout)

	// CSV inspect + `--to yaml`
	icsv := invoke({"inspect", "-c", csv_f}); defer run_out_destroy(&icsv)
	testing.expect_value(t, icsv.code, 0)
	testing.expect(t, strings.contains(icsv.stdout, `"format":"csv"`), icsv.stdout)
	testing.expect(t, strings.contains(icsv.stdout, `"num_rows":2`), icsv.stdout)
	testing.expect(t, strings.contains(icsv.stdout, `"columns":["id","city","temp"]`), icsv.stdout)

	iyaml := invoke({"inspect", "--to", "yaml", csv_f}); defer run_out_destroy(&iyaml)
	testing.expect_value(t, iyaml.code, 0)
	testing.expect(t, strings.contains(iyaml.stdout, "format: csv"), iyaml.stdout)

	// Multi-file inspect includes `"file"`
	imulti := invoke({"inspect", "-c", pq_f, csv_f}); defer run_out_destroy(&imulti)
	testing.expect_value(t, imulti.code, 0)
	testing.expect(t, strings.contains(imulti.stdout, `"file":"`), imulti.stdout)
	testing.expect(t, strings.contains(imulti.stdout, `"format":"parquet"`), imulti.stdout)
	testing.expect(t, strings.contains(imulti.stdout, `"format":"csv"`), imulti.stdout)

	// Unsupported JSON gives clean informative error
	ijson := invoke({"inspect", json_f}); defer run_out_destroy(&ijson)
	testing.expect_value(t, ijson.code, 5)
	testing.expect(t, strings.contains(ijson.stderr, "inspect supports"), ijson.stderr)
}

// 2. Nested `--to parquet` round-trip (structs + lists) + `stury inspect` on nested Parquet.
@(test)
cli_nested_parquet_roundtrip :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	nested := `[{"id":1,"user":{"name":"ada","scores":[10,20]},"tags":["a","b"]},{"id":2,"user":{"name":"grace","scores":[30]},"tags":[]}]`
	rpq := invoke_str({"--to", "parquet", "."}, nested); defer run_out_destroy(&rpq)
	testing.expectf(t, rpq.code == 0, "nested --to parquet failed: %s", rpq.stderr)
	testing.expect(t, len(rpq.stdout) >= 12 && rpq.stdout[:4] == "PAR1")

	pq_f := write_tmp_file(t, dir, "nested.parquet", transmute([]u8)rpq.stdout); defer delete(pq_f)

	// Round-trip query back to JSON
	rback := invoke({"-c", "-s", ".", pq_f}); defer run_out_destroy(&rback)
	testing.expectf(t, rback.code == 0, "nested parquet read failed: %s", rback.stderr)
	testing.expect(t, strings.contains(rback.stdout, `"name":"ada"`), rback.stdout)
	testing.expect(t, strings.contains(rback.stdout, `[10,20]`), rback.stdout)
	testing.expect(t, strings.contains(rback.stdout, `"tags":["a","b"]`), rback.stdout)

	// Inspect shows nested leaf paths
	rinsp := invoke({"inspect", "-c", pq_f}); defer run_out_destroy(&rinsp)
	testing.expect_value(t, rinsp.code, 0)
	testing.expect(t, strings.contains(rinsp.stdout, `"user.name"`), rinsp.stdout)
}

// 3. XML `--root NAME` across objects, arrays, scalars, multi-value streams, `fmt`, and validation.
@(test)
cli_xml_root_wrapping :: proc(t: ^testing.T) {
	testkit.deadline(t)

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

	// Refusal without `--root` suggests `--root NAME`
	rref := invoke_str({"--to", "xml", "."}, `{"a":1,"b":2}`); defer run_out_destroy(&rref)
	testing.expect_value(t, rref.code, 5)
	testing.expect(t, strings.contains(rref.stderr, "--root"), rref.stderr)
}

// 4. `--xpath`, `--xpath-ns`, `~xpath(...)`, and `--css` (`json{}`, `text{}`, `attr{href}`, `html{}`, plain).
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

	// `--css` with `json{}`, `text{}`, `attr{href}`, `html{}`, and plain selector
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

	// Mutual exclusivity -> exit 2
	rmut := invoke({"--xpath", "--css", "a", html_f}); defer run_out_destroy(&rmut)
	testing.expect_value(t, rmut.code, 2)
}

// 5. `--xinclude` & `--xinclude-base DIR`: normal xml/text include, fallback, traversal & symlink blocked (no fallback).
@(test)
cli_xinclude_sandbox :: proc(t: ^testing.T) {
	testkit.deadline(t)
	outer := make_tmp_dir(t); defer drop_tmp_dir(outer)
	sub, _ := filepath.join({outer, "box"}, context.allocator); defer delete(sub)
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

	// Disabled by default (xi:include stays literal)
	rdef := invoke({"-c", ".", main_ok}); defer run_out_destroy(&rdef)
	testing.expect_value(t, rdef.code, 0)
	testing.expect(t, !strings.contains(rdef.stdout, `"hello"`), rdef.stdout)

	// Enabled via `--xinclude`: expands xml, windows-1252 text (U+20AC = €), and in-sandbox fallback
	rxi := invoke({"-c", "--xinclude", ".", main_ok}); defer run_out_destroy(&rxi)
	testing.expectf(t, rxi.code == 0, "--xinclude failed: %s", rxi.stderr)
	testing.expect(t, strings.contains(rxi.stdout, `"hello"`), rxi.stdout)
	testing.expect(t, strings.contains(rxi.stdout, "€5"), rxi.stdout)
	testing.expect(t, strings.contains(rxi.stdout, `"fb":"ok"`), rxi.stdout)

	// Traversal (`../secret.xml`) is FORBIDDEN and MUST NOT trigger `<xi:fallback>`!
	trav_xml := write_tmp_file(t, sub, "trav.xml", transmute([]u8)string(
		`<root xmlns:xi="http://www.w3.org/2001/XInclude">` +
		`<xi:include href="../secret.xml"><xi:fallback><fb>should-not-run</fb></xi:fallback></xi:include>` +
		`</root>`,
	)); defer delete(trav_xml)

	rtrav := invoke({"-c", "--xinclude", ".", trav_xml}); defer run_out_destroy(&rtrav)
	testing.expect_value(t, rtrav.code, 5)
	testing.expect(t, !strings.contains(rtrav.stdout, "TOP"), rtrav.stdout)
	testing.expect(t, !strings.contains(rtrav.stdout, "should-not-run"), rtrav.stdout)

	// Symlink escape inside sandbox is FORBIDDEN and MUST NOT trigger `<xi:fallback>`!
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
}

// 6. Compression (`--compress gz|zst|lz4`, `--decompress`, `--zstd-dict`, `--in-place --compress auto`, TTY guard) & Encoding.
@(test)
cli_compression_and_encoding :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 6a. `--compress gz|zst|lz4` round-tripped through auto-detect & explicit `--decompress`
	Codec_Case :: struct { name, payload, want: string }
	for cc in ([3]Codec_Case{
		{"gz",  `{"codec":"gz","v":7}`,  "\"gz\"\n"},
		{"zst", `{"codec":"zst","v":7}`, "\"zst\"\n"},
		{"lz4", `{"codec":"lz4","v":7}`, "\"lz4\"\n"},
	}) {
		rc := invoke_str({"-c", "--compress", cc.name, "--compress-level", "3", "."}, cc.payload); defer run_out_destroy(&rc)
		testing.expectf(t, rc.code == 0, "--compress %s failed: %s", cc.name, rc.stderr)
		testing.expect(t, len(rc.stdout) > 4, "expected compressed bytes")

		rd_auto := invoke({"-c", ".v"}, transmute([]u8)rc.stdout); defer run_out_destroy(&rd_auto)
		testing.expectf(t, rd_auto.code == 0, "auto decompress %s failed: %s", cc.name, rd_auto.stderr)
		testing.expect_value(t, rd_auto.stdout, "7\n")

		rd_exp := invoke({"-c", "--decompress", cc.name, ".codec"}, transmute([]u8)rc.stdout); defer run_out_destroy(&rd_exp)
		testing.expectf(t, rd_exp.code == 0, "--decompress %s failed: %s", cc.name, rd_exp.stderr)
		testing.expect_value(t, rd_exp.stdout, cc.want)
	}

	// 6b. `--decompress bz2|xz|zlib` + auto-detect
	{
		rbz := invoke({"-c", "--decompress", "bz2", ".n"}, SAMPLE_BZ2_JSON[:]); defer run_out_destroy(&rbz)
		testing.expectf(t, rbz.code == 0, "bz2 failed: %s", rbz.stderr)
		testing.expect_value(t, rbz.stdout, "42\n")

		rxz := invoke({"-c", "--decompress", "xz", ".n"}, SAMPLE_XZ_JSON[:]); defer run_out_destroy(&rxz)
		testing.expectf(t, rxz.code == 0, "xz failed: %s", rxz.stderr)
		testing.expect_value(t, rxz.stdout, "42\n")

		rzl := invoke({"-c", "--decompress", "zlib", ".n"}, SAMPLE_ZLIB_JSON[:]); defer run_out_destroy(&rzl)
		testing.expectf(t, rzl.code == 0, "zlib failed: %s", rzl.stderr)
		testing.expect_value(t, rzl.stdout, "42\n")
	}

	// 6c. `--zstd-dict PATH` compress + decompress
	{
		dict_f := write_tmp_file(t, dir, "sample.dict", transmute([]u8)string(`{"service":"billing","region":"us-east-1","status":"ok"}`)); defer delete(dict_f)
		rc := invoke_str({"-c", "--compress", "zst", "--zstd-dict", dict_f, "."}, `{"service":"billing","region":"us-east-1","status":"ok","id":9}`); defer run_out_destroy(&rc)
		testing.expectf(t, rc.code == 0, "--zstd-dict compress failed: %s", rc.stderr)

		rd := invoke({"-c", "--zstd-dict", dict_f, ".id"}, transmute([]u8)rc.stdout); defer run_out_destroy(&rd)
		testing.expectf(t, rd.code == 0, "--zstd-dict decompress failed: %s", rd.stderr)
		testing.expect_value(t, rd.stdout, "9\n")
	}

	// 6d. `--compress auto` with `--in-place` on `.json.gz`
	{
		rc := invoke_str({"-c", "--compress", "gz", "."}, `{"a":1}`); defer run_out_destroy(&rc)
		testing.expect_value(t, rc.code, 0)
		gz_f := write_tmp_file(t, dir, "edit.json.gz", transmute([]u8)rc.stdout); defer delete(gz_f)

		re := invoke({"edit", "-i", "--compress", "auto", ".a = 99", gz_f}); defer run_out_destroy(&re)
		testing.expectf(t, re.code == 0, "edit -i --compress auto failed: %s", re.stderr)

		// File remains gzip-compressed and holds updated value!
		raw_after, rerr := os.read_entire_file_from_path(gz_f, context.allocator)
		testing.expect_value(t, rerr, nil)
		defer delete(raw_after)
		testing.expect(t, len(raw_after) >= 2 && raw_after[0] == 0x1F && raw_after[1] == 0x8B, "expected gzip output on disk")

		rchk := invoke({"-c", ".a", gz_f}); defer run_out_destroy(&rchk)
		testing.expect_value(t, rchk.code, 0)
		testing.expect_value(t, rchk.stdout, "99\n")
	}

	// 6e. TTY safety guard refuses compressed output to a terminal
	{
		rtty := invoke({"--compress", "zst", "."}, transmute([]u8)string(`{"a":1}`), stdout_tty = true); defer run_out_destroy(&rtty)
		testing.expect_value(t, rtty.code, 2)
		testing.expect(t, strings.contains(rtty.stderr, "terminal"), rtty.stderr)
	}

	// 6f. `--encoding` (utf-16le, windows-1252, latin1), BOM auto-detect, `--encoding-lossy`, and binary rejection
	{
		// UTF-16LE with BOM: {"a":"hi"}
		u16_bom := []u8{0xFF, 0xFE, '{', 0, '"', 0, 'a', 0, '"', 0, ':', 0, '"', 0, 'h', 0, 'i', 0, '"', 0, '}', 0}
		r_bom := invoke({"-r", ".a"}, u16_bom); defer run_out_destroy(&r_bom)
		testing.expectf(t, r_bom.code == 0, "UTF-16LE BOM auto-detect failed: %s", r_bom.stderr)
		testing.expect_value(t, r_bom.stdout, "hi\n")

		// UTF-16LE without BOM via explicit `--encoding utf-16le`
		r_u16 := invoke({"-r", "--encoding", "utf-16le", ".a"}, u16_bom[2:]); defer run_out_destroy(&r_u16)
		testing.expectf(t, r_u16.code == 0, "--encoding utf-16le failed: %s", r_u16.stderr)
		testing.expect_value(t, r_u16.stdout, "hi\n")

		// Windows-1252 (0x80 -> €)
		w1252 := []u8{'{', '"', 'p', '"', ':', '"', 0x80, '9', '"', '}'}
		r_w := invoke({"-r", "--encoding", "windows-1252", ".p"}, w1252); defer run_out_destroy(&r_w)
		testing.expectf(t, r_w.code == 0, "--encoding windows-1252 failed: %s", r_w.stderr)
		testing.expect_value(t, r_w.stdout, "€9\n")

		// Latin-1 (0xE9 -> é)
		lat1 := []u8{'{', '"', 's', '"', ':', '"', 'c', 'a', 'f', 0xE9, '"', '}'}
		r_l := invoke({"-r", "--encoding", "latin1", ".s"}, lat1); defer run_out_destroy(&r_l)
		testing.expectf(t, r_l.code == 0, "--encoding latin1 failed: %s", r_l.stderr)
		testing.expect_value(t, r_l.stdout, "café\n")

		// `--encoding-lossy` replaces invalid UTF-8 with U+FFFD
		bad_u8 := []u8{'{', '"', 's', '"', ':', '"', 'a', 0xFF, 'b', '"', '}'}
		r_lossy := invoke({"-r", "--encoding", "utf-8", "--encoding-lossy", ".s"}, bad_u8); defer run_out_destroy(&r_lossy)
		testing.expectf(t, r_lossy.code == 0, "--encoding-lossy failed: %s", r_lossy.stderr)
		testing.expect_value(t, r_lossy.stdout, "a\uFFFD" + "b\n")

		// Non-auto `--encoding` with binary `--from` rejected with EXIT_USAGE (2)
		r_bin := invoke_str({"--from", "parquet", "--encoding", "latin1", "."}, ""); defer run_out_destroy(&r_bin)
		testing.expect_value(t, r_bin.code, 2)
	}
}

// 7. SQL CLI smoke for window functions (`OVER()`), `WITH RECURSIVE`, correlated subquery, `PIVOT`, `DESCRIBE`, `SUMMARIZE`.
@(test)
cli_sql_depth_smoke :: proc(t: ^testing.T) {
	testkit.deadline(t)

	rows := `[{"dept":"eng","name":"ada","sal":100},{"dept":"eng","name":"grace","sal":120},{"dept":"ops","name":"linus","sal":90}]`

	// Window function OVER()
	rw := invoke_str({"-c", "--sql", "SELECT name, ROW_NUMBER() OVER (PARTITION BY dept ORDER BY sal DESC) AS rn FROM input ORDER BY name"}, rows); defer run_out_destroy(&rw)
	testing.expectf(t, rw.code == 0, "SQL OVER() failed: %s", rw.stderr)
	testing.expect_value(t, rw.stdout, "{\"name\":\"ada\",\"rn\":2}\n{\"name\":\"grace\",\"rn\":1}\n{\"name\":\"linus\",\"rn\":1}\n")

	// WITH RECURSIVE
	rr := invoke_str({"-c", "-n", "--sql", "WITH RECURSIVE cnt(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM cnt WHERE x < 4) SELECT x FROM cnt"}, ""); defer run_out_destroy(&rr)
	testing.expectf(t, rr.code == 0, "SQL WITH RECURSIVE failed: %s", rr.stderr)
	testing.expect_value(t, rr.stdout, "{\"x\":1}\n{\"x\":2}\n{\"x\":3}\n{\"x\":4}\n")

	// Correlated subquery
	rsub := invoke_str({"-c", "--sql", "SELECT e.name FROM input e WHERE e.sal > (SELECT AVG(e2.sal) FROM input e2 WHERE e2.dept = e.dept)"}, rows); defer run_out_destroy(&rsub)
	testing.expectf(t, rsub.code == 0, "SQL correlated subquery failed: %s", rsub.stderr)
	testing.expect_value(t, rsub.stdout, "{\"name\":\"grace\"}\n")

	// PIVOT
	piv_in := `[{"dept":"eng","q":"Q1","v":10},{"dept":"eng","q":"Q2","v":20},{"dept":"ops","q":"Q1","v":5}]`
	rpiv := invoke_str({"-c", "--sql", "PIVOT input ON q USING SUM(v) GROUP BY dept"}, piv_in); defer run_out_destroy(&rpiv)
	testing.expectf(t, rpiv.code == 0, "SQL PIVOT failed: %s", rpiv.stderr)
	testing.expect(t, strings.contains(rpiv.stdout, `"dept":"eng"`), rpiv.stdout)
	testing.expect(t, strings.contains(rpiv.stdout, `"Q1":10`), rpiv.stdout)
	testing.expect(t, strings.contains(rpiv.stdout, `"Q2":20`), rpiv.stdout)

	// DESCRIBE & SUMMARIZE
	rdesc := invoke_str({"-c", "--sql", "DESCRIBE input"}, rows); defer run_out_destroy(&rdesc)
	testing.expectf(t, rdesc.code == 0, "SQL DESCRIBE failed: %s", rdesc.stderr)
	testing.expect(t, strings.contains(rdesc.stdout, `"column_name":"sal"`), rdesc.stdout)

	rsumm := invoke_str({"-c", "--sql", "SUMMARIZE input"}, rows); defer run_out_destroy(&rsumm)
	testing.expectf(t, rsumm.code == 0, "SQL SUMMARIZE failed: %s", rsumm.stderr)
	testing.expect(t, strings.contains(rsumm.stdout, `"column_name":"sal"`), rsumm.stdout)
	testing.expect(t, strings.contains(rsumm.stdout, `"max":120`), rsumm.stdout)
}
