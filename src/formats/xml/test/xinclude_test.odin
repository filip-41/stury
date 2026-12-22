package xml_tests

import "base:runtime"
import "core:strings"
import "core:testing"
import "stury:testkit"
import "stury:lib/core/tape"
import "stury:formats/xml"

@(private = "file")
Mock_Fs :: struct {
	files:     map[string]string,
	forbidden: map[string]bool,
}

@(private = "file")
mock_load :: proc(
	ctx: rawptr,
	_: string,
	href: string,
	alloc: runtime.Allocator,
) -> (
	bytes: []u8,
	resolved: string,
	status: xml.Xinclude_Load_Status,
) {
	fs := (^Mock_Fs)(ctx)
	if fs.forbidden[href] {
		return nil, "", .Forbidden
	}
	content, ok := fs.files[href]
	if !ok {
		return nil, "", .Not_Found
	}
	b, berr := make([]u8, len(content), alloc)
	if berr != nil { return nil, "", .Out_Of_Memory }
	copy(b, content)
	r, rerr := strings.clone(href, alloc)
	if rerr != nil {
		delete(b, alloc)
		return nil, "", .Out_Of_Memory
	}
	return b, r, .Ok
}

@(private = "file")
make_mock_fs :: proc() -> Mock_Fs {
	return {files = make(map[string]string), forbidden = make(map[string]bool)}
}

@(private = "file")
destroy_mock_fs :: proc(fs: ^Mock_Fs) {
	delete(fs.files)
	delete(fs.forbidden)
}

@(private = "file")
xi_run :: proc(src: string, fs: ^Mock_Fs, opts := xml.Xinclude_Options{}) -> ([]u8, bool, xml.Xinclude_Error) {
	o := opts
	if o.base_uri == "" { o.base_uri = "r.xml" }
	o.load, o.load_ctx = mock_load, fs
	return xml.expand_xinclude(transmute([]u8)src, o)
}

@(test)
xinclude_xml_text_prefixes_and_xml_base :: proc(t: ^testing.T) {
	testkit.deadline(t)
	fs := make_mock_fs(); defer destroy_mock_fs(&fs)
	fs.files["part.xml"] = `<?xml version="1.0"?><chapter><title>Intro</title></chapter>`
	fs.files["note.txt"] = `a < b & c > d`

	// Non-standard prefix (`xinc:`), `parse="xml"` with `xml:base`, and `parse="text"` with escaping.
	src := `<book xmlns:xinc="http://www.w3.org/2001/XInclude"><xinc:include href="part.xml"/><pre><xinc:include href="note.txt" parse="text"/></pre></book>`
	out, changed, err := xi_run(src, &fs, {base_uri = "book.xml"})
	defer if changed { delete(out) }

	testing.expect_value(t, err.kind, xml.Xinclude_Error_Kind.None)
	testing.expect(t, changed)
	want := `<book xmlns:xinc="http://www.w3.org/2001/XInclude"><chapter xml:base="part.xml"><title>Intro</title></chapter><pre>a &lt; b &amp; c &gt; d</pre></book>`
	testing.expect_value(t, string(out), want)
	testing.expect(t, xml.validate(out) == nil)

	// No XInclude namespace -> zero-copy fast path (`changed == false`).
	plain := `<root><a/></root>`
	pout, pchanged, perr := xi_run(plain, &fs)
	testing.expect(t, perr.kind == .None && !pchanged && string(pout) == plain)
}

@(test)
xinclude_nested_fallback_and_security_non_fallback :: proc(t: ^testing.T) {
	testkit.deadline(t)
	fs := make_mock_fs(); defer destroy_mock_fs(&fs)
	fs.files["a.xml"] = `<a xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="b.xml"/></a>`
	fs.files["b.xml"] = `<b>deep</b>`
	fs.files["fb.xml"] = `<recovered/>`
	fs.forbidden["../secret.xml"] = true

	// 1. Nested includes.
	out, changed, err := xi_run(`<root xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="a.xml"/></root>`, &fs, {base_uri = "root.xml"})
	defer if changed { delete(out) }
	testing.expect_value(t, err.kind, xml.Xinclude_Error_Kind.None)
	testing.expect_value(t, string(out), `<root xmlns:xi="http://www.w3.org/2001/XInclude"><a xmlns:xi="http://www.w3.org/2001/XInclude" xml:base="a.xml"><b xml:base="b.xml">deep</b></a></root>`)

	// 2. Missing resource triggers `<xi:fallback>` (including nested `<xi:include>` inside fallback!).
	fb_out, fb_changed, fb_err := xi_run(`<root xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="missing.xml"><xi:fallback><xi:include href="fb.xml"/></xi:fallback></xi:include></root>`, &fs, {base_uri = "root.xml"})
	defer if fb_changed { delete(fb_out) }
	testing.expect_value(t, fb_err.kind, xml.Xinclude_Error_Kind.None)
	testing.expect_value(t, string(fb_out), `<root xmlns:xi="http://www.w3.org/2001/XInclude"><recovered xml:base="fb.xml"/></root>`)

	// 3. Security error (`.Forbidden`) MUST NEVER trigger `<xi:fallback>`!
	_, sec_changed, sec_err := xi_run(`<root xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="../secret.xml"><xi:fallback><safe/></xi:fallback></xi:include></root>`, &fs, {base_uri = "root.xml"})
	testing.expect(t, !sec_changed)
	testing.expect_value(t, sec_err.kind, xml.Xinclude_Error_Kind.Security)
}

@(test)
xinclude_cycles_limits_transcode_and_element_scheme :: proc(t: ^testing.T) {
	testkit.deadline(t)
	fs := make_mock_fs(); defer destroy_mock_fs(&fs)
	fs.files["cyc_a.xml"] = `<a xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="cyc_b.xml"/></a>`
	fs.files["cyc_b.xml"] = `<b xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="cyc_a.xml"/></b>`
	fs.files["big.txt"] = "01234567890123456789"
	fs.files["latin.txt"] = "caf\xe9"
	fs.files["doc.xml"] = `<doc><sec id="s1"><p>one</p><p>two</p></sec><sec id="s2"><p>three</p></sec></doc>`

	_, _, cyc_err := xi_run(`<r xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="cyc_a.xml"><xi:fallback><ok/></xi:fallback></xi:include></r>`, &fs)
	testing.expect_value(t, cyc_err.kind, xml.Xinclude_Error_Kind.Cycle)
	_, _, cap_err := xi_run(`<r xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="big.txt" parse="text"/></r>`, &fs, {max_bytes = 25})
	testing.expect_value(t, cap_err.kind, xml.Xinclude_Error_Kind.Limit_Exceeded)
	_, _, inc_err := xi_run(`<r xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="big.txt" parse="text"/><xi:include href="big.txt" parse="text"/></r>`, &fs, {max_includes = 1})
	testing.expect_value(t, inc_err.kind, xml.Xinclude_Error_Kind.Limit_Exceeded)

	latin1_transcode :: proc(_: rawptr, bytes: []u8, enc: string, alloc: runtime.Allocator) -> ([]u8, bool) {
		if enc != "ISO-8859-1" { return nil, false }
		b := make([dynamic]u8, alloc)
		for c in bytes { if c < 0x80 { append(&b, c) } else { append(&b, 0xC0 | (c >> 6), 0x80 | (c & 0x3F)) } }
		return b[:], true
	}
	enc_out, enc_ch, enc_err := xi_run(`<r xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="latin.txt" parse="text" encoding="ISO-8859-1"/></r>`, &fs, {transcode = latin1_transcode})
	defer if enc_ch { delete(enc_out) }
	testing.expect_value(t, enc_err.kind, xml.Xinclude_Error_Kind.None)
	testing.expect_value(t, string(enc_out), `<r xmlns:xi="http://www.w3.org/2001/XInclude">café</r>`)

	el_out, el_ch, el_err := xi_run(`<r xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="doc.xml" xpointer="element(/1/1/2)"/><xi:include href="doc.xml" xpointer="element(s2/1)"/></r>`, &fs, {no_xml_base = true})
	defer if el_ch { delete(el_out) }
	testing.expect_value(t, el_err.kind, xml.Xinclude_Error_Kind.None)
	testing.expect_value(t, string(el_out), `<r xmlns:xi="http://www.w3.org/2001/XInclude"><p>two</p><p>three</p></r>`)
}

@(test)
xinclude_ns_stack_xpointer_budgets_and_text_edges :: proc(t: ^testing.T) {
	testkit.deadline(t)
	fs := make_mock_fs(); defer destroy_mock_fs(&fs)
	fs.files["a b.xml"] = `<ok/>`
	uaf_out, uaf_ch, uaf_err := xi_run(`<root xmlns:xi="&#x68;ttp://www.w3.org/2001/XInclude"><a k1="val1" k2="val2"/><b k3="val3" k4="val4"/><xi:include href="a&#x20;b.xml"/><xi:include href="missing.xml"><xi:fallback xmlns:f="http://www.w3.org/2001/XInclude"><f:include href="a&#x20;b.xml"/></xi:fallback></xi:include></root>`, &fs, {base_uri = "root.xml", no_xml_base = true})
	defer if uaf_ch { delete(uaf_out) }
	testing.expect_value(t, uaf_err.kind, xml.Xinclude_Error_Kind.None)
	testing.expect(t, uaf_ch)
	testing.expect_value(t, string(uaf_out), `<root xmlns:xi="&#x68;ttp://www.w3.org/2001/XInclude"><a k1="val1" k2="val2"/><b k3="val3" k4="val4"/><ok/><ok/></root>`)

	intra_out, intra_ch, intra_err := xml.expand_xinclude(transmute([]u8)string(`<doc xmlns:xi="http://www.w3.org/2001/XInclude"><sec id="s1"><p>hi</p></sec><xi:include xpointer="element(s1)"/></doc>`), {base_uri = "self.xml"})
	defer if intra_ch { delete(intra_out) }
	testing.expect_value(t, intra_err.kind, xml.Xinclude_Error_Kind.None)
	testing.expect(t, intra_ch && strings.contains(string(intra_out), `<p>hi</p></sec><sec id="s1"`))
	testing.expect(t, xml.validate(intra_out) == nil)
	_, _, sc_err := xml.expand_xinclude(transmute([]u8)string(`<doc xmlns:xi="http://www.w3.org/2001/XInclude"><sec id="s1"><xi:include xpointer="element(s1)"/></sec></doc>`), {base_uri = "self.xml"})
	testing.expect_value(t, sc_err.kind, xml.Xinclude_Error_Kind.Cycle)

	fs.files["ns.xml"] = `<ns:doc xmlns:ns="urn:test"><ns:item id="i1">one</ns:item><ns:item id="i2">two</ns:item></ns:doc>`
	ns_out, ns_ch, ns_err := xi_run(`<r xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="ns.xml" xpointer="element(i2)"/></r>`, &fs, {no_xml_base = true})
	defer if ns_ch { delete(ns_out) }
	testing.expect_value(t, ns_err.kind, xml.Xinclude_Error_Kind.None)
	testing.expect_value(t, string(ns_out), `<r xmlns:xi="http://www.w3.org/2001/XInclude"><ns:item id="i2" xmlns:ns="urn:test">two</ns:item></r>`)
	testing.expect(t, xml.validate(ns_out) == nil)

	fs.files["laughs.xml"] = `<!DOCTYPE a [<!ENTITY a "0123456789"><!ENTITY b "&a;&a;&a;&a;&a;&a;&a;&a;&a;&a;"><!ENTITY c "&b;&b;&b;&b;&b;&b;&b;&b;&b;&b;"><!ENTITY d "&c;&c;&c;&c;&c;&c;&c;&c;&c;&c;">]><a id="x">&d;</a>`
	_, _, l_err := xi_run(`<r xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="laughs.xml" xpointer="element(x)"><xi:fallback><fb/></xi:fallback></xi:include></r>`, &fs, {max_bytes = 512})
	testing.expect_value(t, l_err.kind, xml.Xinclude_Error_Kind.Limit_Exceeded)

	xpfb_out, xpfb_ch, xpfb_err := xi_run(`<r xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="ns.xml" xpointer="element(nope)"><xi:fallback><fb/></xi:fallback></xi:include></r>`, &fs)
	defer if xpfb_ch { delete(xpfb_out) }
	testing.expect_value(t, xpfb_err.kind, xml.Xinclude_Error_Kind.None)
	testing.expect_value(t, string(xpfb_out), `<r xmlns:xi="http://www.w3.org/2001/XInclude"><fb/></r>`)

	Capture :: struct { got: string }
	cap_xp := Capture{}
	xp_hook :: proc(ctx: rawptr, _: ^tape.Document, expr: string, alloc: runtime.Allocator) -> ([]tape.Node_Index, bool) {
		(^Capture)(ctx).got = strings.clone(expr, alloc); return nil, false
	}
	esc_out, esc_ch, esc_err := xi_run(`<r xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="ns.xml" xpointer="xpointer(a^(b^)^^c)"><xi:fallback><ok/></xi:fallback></xi:include></r>`, &fs, {xpointer = xp_hook, xpointer_ctx = &cap_xp})
	defer if esc_ch { delete(esc_out) }
	defer delete(cap_xp.got)
	testing.expect_value(t, esc_err.kind, xml.Xinclude_Error_Kind.None)
	testing.expect_value(t, cap_xp.got, "a(b)^c")

	fs.files["bad_utf8.txt"] = "\xff"; fs.files["bad_fffe.txt"] = "\xef\xbf\xbe"
	for name in ([]string{"bad_utf8.txt", "bad_fffe.txt"}) {
		src_t := strings.concatenate({`<r xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="`, name, `" parse="text"/></r>`}); defer delete(src_t)
		_, _, terr := xi_run(src_t, &fs)
		testing.expect_value(t, terr.kind, xml.Xinclude_Error_Kind.Invalid_Syntax)
	}

	fs.files["dt.xml"] = "<?xml version=\"1.0\"?><!--lead--><!DOCTYPE x [<!-- ] -->]><x/>"
	dt_out, dt_ch, dt_err := xi_run(`<r xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="dt.xml" /></r>`, &fs, {no_xml_base = true})
	defer if dt_ch { delete(dt_out) }
	testing.expect_value(t, dt_err.kind, xml.Xinclude_Error_Kind.None)
	testing.expect_value(t, string(dt_out), `<r xmlns:xi="http://www.w3.org/2001/XInclude"><!--lead--><x/></r>`)

	fs.files["tab\tname.xml"] = `<x/>`
	tb_out, tb_ch, tb_err := xi_run(`<r xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="tab&#9;name.xml"/></r>`, &fs)
	defer if tb_ch { delete(tb_out) }
	testing.expect_value(t, tb_err.kind, xml.Xinclude_Error_Kind.None)
	testing.expect(t, strings.contains(string(tb_out), `xml:base="tab&#9;name.xml"`))

	for bad_idx in ([]string{"element(/+1)", "element(/01)", "element(/1_0)"}) {
		src_b := strings.concatenate({`<r xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="ns.xml" xpointer="`, bad_idx, `"/></r>`}); defer delete(src_b)
		_, _, berr := xi_run(src_b, &fs)
		testing.expect_value(t, berr.kind, xml.Xinclude_Error_Kind.Missing_Resource)
	}
	_, _, ea_err := xi_run(`<r xmlns:xi="http://www.w3.org/2001/XInclude"><a ="1"/></r>`, &fs)
	testing.expect_value(t, ea_err.kind, xml.Xinclude_Error_Kind.Invalid_Syntax)
}

@(test)
xinclude_intradoc_ns_isolation_and_stray_close_tag :: proc(t: ^testing.T) {
	testkit.deadline(t)
	fs := make_mock_fs(); defer destroy_mock_fs(&fs)
	fs.files["ok.xml"] = `<ok/>`
	iso_out, iso_ch, iso_err := xi_run(`<root><target xml:id="t"><include href="missing.xml"/></target><holder xmlns="http://www.w3.org/2001/XInclude" xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="" xpointer="element(t)"/></holder></root>`, &fs)
	defer if iso_ch { delete(iso_out) }
	testing.expect_value(t, iso_err.kind, xml.Xinclude_Error_Kind.None)
	testing.expect(t, strings.contains(string(iso_out), `<target xml:id="t"><include href="missing.xml"/></target>`))
	st_out, st_ch, st_err := xi_run(`</stray><r xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="ok.xml"/></r>`, &fs, {no_xml_base = true})
	defer if st_ch { delete(st_out) }
	testing.expect_value(t, st_err.kind, xml.Xinclude_Error_Kind.None)
	testing.expect_value(t, string(st_out), `</stray><r xmlns:xi="http://www.w3.org/2001/XInclude"><ok/></r>`)
}

@(test)
xinclude_internal_dtd_entities_and_fragment_rejection :: proc(t: ^testing.T) {
	testkit.deadline(t)
	fs := make_mock_fs(); defer destroy_mock_fs(&fs)
	fs.files["ent.xml"] = `<?xml version="1.0"?><!DOCTYPE part [<!ENTITY greet "Hello &amp; Welcome"><!ENTITY tag "<b>bold</b>"><!ATTLIST sub role CDATA "def">]><part id="root" msg="&greet;"><sub id="s1" a="&greet;">&greet; &tag;</sub></part>`
	p_out, p_ch, p_err := xi_run(`<r xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="ent.xml"/></r>`, &fs, {no_xml_base = true})
	defer if p_ch { delete(p_out) }
	testing.expect_value(t, p_err.kind, xml.Xinclude_Error_Kind.None)
	testing.expect_value(t, string(p_out), `<r xmlns:xi="http://www.w3.org/2001/XInclude"><part id="root" msg="Hello &amp; Welcome"><sub id="s1" a="Hello &amp; Welcome" role="def">Hello &amp; Welcome <b>bold</b></sub></part></r>`)
	testing.expect(t, xml.validate(p_out) == nil)
	xp_out, xp_ch, xp_err := xi_run(`<r xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="ent.xml" xpointer="element(s1)"/></r>`, &fs, {no_xml_base = true})
	defer if xp_ch { delete(xp_out) }
	testing.expect_value(t, xp_err.kind, xml.Xinclude_Error_Kind.None)
	testing.expect_value(t, string(xp_out), `<r xmlns:xi="http://www.w3.org/2001/XInclude"><sub id="s1" a="Hello &amp; Welcome" role="def">Hello &amp; Welcome <b>bold</b></sub></r>`)
	testing.expect(t, xml.validate(xp_out) == nil)
	fs.files["laughs.xml"] = `<!DOCTYPE a [<!ENTITY a "0123456789"><!ENTITY b "&a;&a;&a;&a;&a;&a;&a;&a;&a;&a;"><!ENTITY c "&b;&b;&b;&b;&b;&b;&b;&b;&b;&b;"><!ENTITY d "&c;&c;&c;&c;&c;&c;&c;&c;&c;&c;">]><a>&d;</a>`
	_, _, l_err := xi_run(`<r xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="laughs.xml"><xi:fallback><fb/></xi:fallback></xi:include></r>`, &fs, {max_bytes = 512})
	testing.expect_value(t, l_err.kind, xml.Xinclude_Error_Kind.Limit_Exceeded)
	for bad_href in ([2]string{"ent.xml#s1", "#s1"}) {
		src_frag := strings.concatenate({`<r xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="`, bad_href, `"><xi:fallback><fb/></xi:fallback></xi:include></r>`}); defer delete(src_frag)
		_, f_ch, f_err := xi_run(src_frag, &fs)
		testing.expect(t, !f_ch)
		testing.expect_value(t, f_err.kind, xml.Xinclude_Error_Kind.Invalid_Syntax)
	}
	// G083-F02: external parse="xml" with ISO-8859-1 decl transcodes via hook; G083-F03: tab in href normalizes to space.
	fs.files["l1.xml"] = "<?xml version=\"1.0\" encoding=\"ISO-8859-1\"?><x>caf\xe9</x>"
	fs.files["a b.xml"] = `<ok/>`
	l1_hook :: proc(_: rawptr, b: []u8, enc: string, a: runtime.Allocator) -> ([]u8, bool) {
		if enc != "latin1" && enc != "ISO-8859-1" { return nil, false }
		o := make([dynamic]u8, a); for c in b { if c < 0x80 { append(&o, c) } else { append(&o, 0xC0 | (c >> 6), 0x80 | (c & 0x3F)) } }
		return o[:], true
	}
	lo, lc, le := xi_run("<r xmlns:xi=\"http://www.w3.org/2001/XInclude\"><xi:include href=\"l1.xml\"/><xi:include href=\"a\tb.xml\"/></r>", &fs, {transcode = l1_hook, no_xml_base = true})
	defer if lc { delete(lo) }
	testing.expect_value(t, le.kind, xml.Xinclude_Error_Kind.None)
	testing.expect_value(t, string(lo), `<r xmlns:xi="http://www.w3.org/2001/XInclude"><x>café</x><ok/></r>`)

	// Source map tracks root vs included file spans and line numbers.
	fs.files["part.xml"] = "<part>\n  <v>42</v>\n</part>"
	smap: [dynamic]xml.Xinclude_Span
	defer xml.destroy_xinclude_source_map(&smap)
	so, sc, se := xi_run("<r xmlns:xi=\"http://www.w3.org/2001/XInclude\">\n  <xi:include href=\"part.xml\"/>\n  <end/>\n</r>", &fs, {no_xml_base = true, source_map = &smap})
	defer if sc { delete(so) }
	testing.expect_value(t, se.kind, xml.Xinclude_Error_Kind.None)
	testing.expect(t, sc && len(smap) >= 3)
	found_part := false
	for sp in smap {
		if sp.included && sp.file == "part.xml" {
			found_part = true
			testing.expect_value(t, sp.src_line, u64(1))
			testing.expect(t, strings.contains(string(so[sp.out_lo:sp.out_hi]), "<v>42</v>"))
		}
	}
	testing.expect(t, found_part)
}
