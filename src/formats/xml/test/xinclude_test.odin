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

@(test)
xinclude_xml_text_prefixes_and_xml_base :: proc(t: ^testing.T) {
	testkit.deadline(t)

	fs := Mock_Fs{
		files = make(map[string]string),
		forbidden = make(map[string]bool),
	}
	defer delete(fs.files)
	defer delete(fs.forbidden)

	fs.files["part.xml"] = `<?xml version="1.0"?><chapter><title>Intro</title></chapter>`
	fs.files["note.txt"] = `a < b & c > d`

	// Non-standard prefix (`xinc:`), `parse="xml"` with `xml:base`, and `parse="text"` with escaping.
	src := `<book xmlns:xinc="http://www.w3.org/2001/XInclude">` +
		`<xinc:include href="part.xml"/>` +
		`<pre><xinc:include href="note.txt" parse="text"/></pre>` +
		`</book>`

	out, changed, err := xml.expand_xinclude(transmute([]u8)src, {
		base_uri = "book.xml",
		load     = mock_load,
		load_ctx = &fs,
	})
	defer if changed { delete(out) }

	testing.expect_value(t, err.kind, xml.Xinclude_Error_Kind.None)
	testing.expect(t, changed)
	want := `<book xmlns:xinc="http://www.w3.org/2001/XInclude">` +
		`<chapter xml:base="part.xml"><title>Intro</title></chapter>` +
		`<pre>a &lt; b &amp; c &gt; d</pre>` +
		`</book>`
	testing.expect_value(t, string(out), want)
	testing.expect(t, xml.validate(out) == nil)

	// No XInclude namespace -> zero-copy fast path (`changed == false`).
	plain := `<root><a/></root>`
	pout, pchanged, perr := xml.expand_xinclude(transmute([]u8)plain, {load = mock_load, load_ctx = &fs})
	testing.expect(t, perr.kind == .None && !pchanged && string(pout) == plain)
}

@(test)
xinclude_nested_fallback_and_security_non_fallback :: proc(t: ^testing.T) {
	testkit.deadline(t)

	fs := Mock_Fs{
		files     = make(map[string]string),
		forbidden = make(map[string]bool),
	}
	defer delete(fs.files)
	defer delete(fs.forbidden)

	fs.files["a.xml"] = `<a xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="b.xml"/></a>`
	fs.files["b.xml"] = `<b>deep</b>`
	fs.files["fb.xml"] = `<recovered/>`
	fs.forbidden["../secret.xml"] = true

	// 1. Nested includes.
	src_nested := `<root xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="a.xml"/></root>`
	out, changed, err := xml.expand_xinclude(transmute([]u8)src_nested, {
		base_uri = "root.xml",
		load     = mock_load,
		load_ctx = &fs,
	})
	defer if changed { delete(out) }
	testing.expect_value(t, err.kind, xml.Xinclude_Error_Kind.None)
	testing.expect_value(t, string(out), `<root xmlns:xi="http://www.w3.org/2001/XInclude"><a xmlns:xi="http://www.w3.org/2001/XInclude" xml:base="a.xml"><b xml:base="b.xml">deep</b></a></root>`)

	// 2. Missing resource triggers `<xi:fallback>` (including nested `<xi:include>` inside fallback!).
	src_fb := `<root xmlns:xi="http://www.w3.org/2001/XInclude">` +
		`<xi:include href="missing.xml"><xi:fallback><xi:include href="fb.xml"/></xi:fallback></xi:include>` +
		`</root>`
	fb_out, fb_changed, fb_err := xml.expand_xinclude(transmute([]u8)src_fb, {
		base_uri = "root.xml",
		load     = mock_load,
		load_ctx = &fs,
	})
	defer if fb_changed { delete(fb_out) }
	testing.expect_value(t, fb_err.kind, xml.Xinclude_Error_Kind.None)
	testing.expect_value(t, string(fb_out), `<root xmlns:xi="http://www.w3.org/2001/XInclude"><recovered xml:base="fb.xml"/></root>`)

	// 3. Security error (`.Forbidden`) MUST NEVER trigger `<xi:fallback>`!
	src_sec := `<root xmlns:xi="http://www.w3.org/2001/XInclude">` +
		`<xi:include href="../secret.xml"><xi:fallback><safe/></xi:fallback></xi:include>` +
		`</root>`
	_, sec_changed, sec_err := xml.expand_xinclude(transmute([]u8)src_sec, {
		base_uri = "root.xml",
		load     = mock_load,
		load_ctx = &fs,
	})
	testing.expect(t, !sec_changed)
	testing.expect_value(t, sec_err.kind, xml.Xinclude_Error_Kind.Security)
}

@(test)
xinclude_cycles_limits_transcode_and_element_scheme :: proc(t: ^testing.T) {
	testkit.deadline(t)

	fs := Mock_Fs{
		files     = make(map[string]string),
		forbidden = make(map[string]bool),
	}
	defer delete(fs.files)
	defer delete(fs.forbidden)

	fs.files["cyc_a.xml"] = `<a xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="cyc_b.xml"/></a>`
	fs.files["cyc_b.xml"] = `<b xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="cyc_a.xml"/></b>`
	fs.files["big.txt"] = "01234567890123456789"
	fs.files["latin.txt"] = "caf\xe9"
	fs.files["doc.xml"] = `<doc><sec id="s1"><p>one</p><p>two</p></sec><sec id="s2"><p>three</p></sec></doc>`

	// 1. Cycle detection (A -> B -> A) fails with `.Cycle` and never falls back.
	src_cyc := `<r xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="cyc_a.xml"><xi:fallback><ok/></xi:fallback></xi:include></r>`
	_, _, cyc_err := xml.expand_xinclude(transmute([]u8)src_cyc, {base_uri = "r.xml", load = mock_load, load_ctx = &fs})
	testing.expect_value(t, cyc_err.kind, xml.Xinclude_Error_Kind.Cycle)

	// 2. Output byte cap (`max_bytes`).
	src_cap := `<r xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="big.txt" parse="text"/></r>`
	_, _, cap_err := xml.expand_xinclude(transmute([]u8)src_cap, {base_uri = "r.xml", load = mock_load, load_ctx = &fs, max_bytes = 25})
	testing.expect_value(t, cap_err.kind, xml.Xinclude_Error_Kind.Limit_Exceeded)

	// 3. `max_includes` cap.
	src_inc := `<r xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="big.txt" parse="text"/><xi:include href="big.txt" parse="text"/></r>`
	_, _, inc_err := xml.expand_xinclude(transmute([]u8)src_inc, {base_uri = "r.xml", load = mock_load, load_ctx = &fs, max_includes = 1})
	testing.expect_value(t, inc_err.kind, xml.Xinclude_Error_Kind.Limit_Exceeded)

	// 4. `encoding` via transcode hook (ISO-8859-1 -> UTF-8).
	latin1_transcode :: proc(_: rawptr, bytes: []u8, enc: string, alloc: runtime.Allocator) -> ([]u8, bool) {
		if enc != "ISO-8859-1" { return nil, false }
		b: [dynamic]u8
		b.allocator = alloc
		for c in bytes {
			if c < 0x80 {
				append(&b, c)
			} else {
				append(&b, 0xC0 | (c >> 6), 0x80 | (c & 0x3F))
			}
		}
		return b[:], true
	}
	src_enc := `<r xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="latin.txt" parse="text" encoding="ISO-8859-1"/></r>`
	enc_out, enc_ch, enc_err := xml.expand_xinclude(transmute([]u8)src_enc, {
		base_uri  = "r.xml",
		load      = mock_load,
		load_ctx  = &fs,
		transcode = latin1_transcode,
	})
	defer if enc_ch { delete(enc_out) }
	testing.expect_value(t, enc_err.kind, xml.Xinclude_Error_Kind.None)
	testing.expect_value(t, string(enc_out), `<r xmlns:xi="http://www.w3.org/2001/XInclude">café</r>`)

	// 5. Built-in W3C `element(...)` XPointer scheme (`/1/1/2` and `s2/1`).
	src_elem := `<r xmlns:xi="http://www.w3.org/2001/XInclude">` +
		`<xi:include href="doc.xml" xpointer="element(/1/1/2)"/>` +
		`<xi:include href="doc.xml" xpointer="element(s2/1)"/>` +
		`</r>`
	el_out, el_ch, el_err := xml.expand_xinclude(transmute([]u8)src_elem, {
		base_uri    = "r.xml",
		load        = mock_load,
		load_ctx    = &fs,
		no_xml_base = true,
	})
	defer if el_ch { delete(el_out) }
	testing.expect_value(t, el_err.kind, xml.Xinclude_Error_Kind.None)
	testing.expect_value(t, string(el_out), `<r xmlns:xi="http://www.w3.org/2001/XInclude"><p>two</p><p>three</p></r>`)
}

@(test)
xinclude_ns_stack_xpointer_budgets_and_text_edges :: proc(t: ^testing.T) {
	testkit.deadline(t)

	fs := Mock_Fs{
		files     = make(map[string]string),
		forbidden = make(map[string]bool),
	}
	defer delete(fs.files)
	defer delete(fs.forbidden)

	// 1. ns_stack lifetime (multiple sibling tags with attrs between xmlns:xi and xi:include)
	//    + numeric char refs in attr values + fallback's own xmlns scope.
	fs.files["a b.xml"] = `<ok/>`
	src_uaf := `<root xmlns:xi="&#x68;ttp://www.w3.org/2001/XInclude">` +
		`<a k1="val1" k2="val2"/><b k3="val3" k4="val4"/>` +
		`<xi:include href="a&#x20;b.xml"/>` +
		`<xi:include href="missing.xml"><xi:fallback xmlns:f="http://www.w3.org/2001/XInclude"><f:include href="a&#x20;b.xml"/></xi:fallback></xi:include>` +
		`</root>`
	uaf_out, uaf_ch, uaf_err := xml.expand_xinclude(transmute([]u8)src_uaf, {
		base_uri    = "root.xml",
		load        = mock_load,
		load_ctx    = &fs,
		no_xml_base = true,
	})
	defer if uaf_ch { delete(uaf_out) }
	testing.expect_value(t, uaf_err.kind, xml.Xinclude_Error_Kind.None)
	testing.expect(t, uaf_ch)
	testing.expect_value(t, string(uaf_out), `<root xmlns:xi="&#x68;ttp://www.w3.org/2001/XInclude"><a k1="val1" k2="val2"/><b k3="val3" k4="val4"/><ok/><ok/></root>`)

	// 2. Intra-document xpointer (`href == ""`) works, and genuine self-cycle still fails `.Cycle`.
	src_intra := `<doc xmlns:xi="http://www.w3.org/2001/XInclude"><sec id="s1"><p>hi</p></sec><xi:include xpointer="element(s1)"/></doc>`
	intra_out, intra_ch, intra_err := xml.expand_xinclude(transmute([]u8)src_intra, {base_uri = "self.xml"})
	defer if intra_ch { delete(intra_out) }
	testing.expect_value(t, intra_err.kind, xml.Xinclude_Error_Kind.None)
	testing.expect(t, intra_ch && strings.contains(string(intra_out), `<p>hi</p></sec><sec id="s1"`))
	testing.expect(t, xml.validate(intra_out) == nil)

	src_self_cyc := `<doc xmlns:xi="http://www.w3.org/2001/XInclude"><sec id="s1"><xi:include xpointer="element(s1)"/></sec></doc>`
	_, _, sc_err := xml.expand_xinclude(transmute([]u8)src_self_cyc, {base_uri = "self.xml"})
	testing.expect_value(t, sc_err.kind, xml.Xinclude_Error_Kind.Cycle)

	// 3. Namespace-prefixed xpointer extraction (including grouped repeated siblings) preserves inherited xmlns.
	fs.files["ns.xml"] = `<ns:doc xmlns:ns="urn:test"><ns:item id="i1">one</ns:item><ns:item id="i2">two</ns:item></ns:doc>`
	src_ns := `<r xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="ns.xml" xpointer="element(i2)"/></r>`
	ns_out, ns_ch, ns_err := xml.expand_xinclude(transmute([]u8)src_ns, {
		base_uri    = "r.xml",
		load        = mock_load,
		load_ctx    = &fs,
		no_xml_base = true,
	})
	defer if ns_ch { delete(ns_out) }
	testing.expect_value(t, ns_err.kind, xml.Xinclude_Error_Kind.None)
	testing.expect_value(t, string(ns_out), `<r xmlns:xi="http://www.w3.org/2001/XInclude"><ns:item id="i2" xmlns:ns="urn:test">two</ns:item></r>`)
	testing.expect(t, xml.validate(ns_out) == nil)

	// 4. XPointer build enforces budget (Billion Laughs DTD hits `.Limit_Exceeded` and does NOT fall back).
	fs.files["laughs.xml"] = `<!DOCTYPE a [` +
		`<!ENTITY a "0123456789">` +
		`<!ENTITY b "&a;&a;&a;&a;&a;&a;&a;&a;&a;&a;">` +
		`<!ENTITY c "&b;&b;&b;&b;&b;&b;&b;&b;&b;&b;">` +
		`<!ENTITY d "&c;&c;&c;&c;&c;&c;&c;&c;&c;&c;">` +
		`]><a id="x">&d;</a>`
	src_laughs := `<r xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="laughs.xml" xpointer="element(x)"><xi:fallback><fb/></xi:fallback></xi:include></r>`
	_, _, l_err := xml.expand_xinclude(transmute([]u8)src_laughs, {
		base_uri  = "r.xml",
		load      = mock_load,
		load_ctx  = &fs,
		max_bytes = 512,
	})
	testing.expect_value(t, l_err.kind, xml.Xinclude_Error_Kind.Limit_Exceeded)

	// 5. XPointer `.Missing_Resource` triggers `<xi:fallback>` + circumflex unescaping `^(`, `^)`, `^^`.
	src_xp_fb := `<r xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="ns.xml" xpointer="element(nope)"><xi:fallback><fb/></xi:fallback></xi:include></r>`
	xpfb_out, xpfb_ch, xpfb_err := xml.expand_xinclude(transmute([]u8)src_xp_fb, {base_uri = "r.xml", load = mock_load, load_ctx = &fs})
	defer if xpfb_ch { delete(xpfb_out) }
	testing.expect_value(t, xpfb_err.kind, xml.Xinclude_Error_Kind.None)
	testing.expect_value(t, string(xpfb_out), `<r xmlns:xi="http://www.w3.org/2001/XInclude"><fb/></r>`)

	Capture :: struct { got: string }
	cap_xp := Capture{}
	xp_hook :: proc(ctx: rawptr, doc: ^tape.Document, expr: string, alloc: runtime.Allocator) -> ([]tape.Node_Index, bool) {
		c := (^Capture)(ctx)
		c.got = strings.clone(expr, alloc)
		return nil, false
	}
	src_esc := `<r xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="ns.xml" xpointer="xpointer(a^(b^)^^c)"><xi:fallback><ok/></xi:fallback></xi:include></r>`
	esc_out, esc_ch, esc_err := xml.expand_xinclude(transmute([]u8)src_esc, {
		base_uri     = "r.xml",
		load         = mock_load,
		load_ctx     = &fs,
		xpointer     = xp_hook,
		xpointer_ctx = &cap_xp,
	})
	defer if esc_ch { delete(esc_out) }
	defer delete(cap_xp.got)
	testing.expect_value(t, esc_err.kind, xml.Xinclude_Error_Kind.None)
	testing.expect_value(t, cap_xp.got, "a(b)^c")

	// 6. `parse="text"` rejects invalid UTF-8 and U+FFFE/U+FFFF; accepts valid multi-byte UTF-8.
	fs.files["bad_utf8.txt"] = "\xff"
	fs.files["bad_fffe.txt"] = "\xef\xbf\xbe"
	for name in ([]string{"bad_utf8.txt", "bad_fffe.txt"}) {
		src_t := strings.concatenate({`<r xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="`, name, `" parse="text"/></r>`})
		defer delete(src_t)
		_, _, terr := xml.expand_xinclude(transmute([]u8)src_t, {base_uri = "r.xml", load = mock_load, load_ctx = &fs})
		testing.expect_value(t, terr.kind, xml.Xinclude_Error_Kind.Invalid_Syntax)
	}

	// 7. DOCTYPE after leading comment/PI is stripped; xml:base escapes \t/\n/\r; bad element() indices rejected; empty attr rejected.
	fs.files["dt.xml"] = "<?xml version=\"1.0\"?><!--lead--><!DOCTYPE x [<!-- ] -->]><x/>"
	src_dt := `<r xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="dt.xml" /></r>`
	dt_out, dt_ch, dt_err := xml.expand_xinclude(transmute([]u8)src_dt, {base_uri = "r.xml", load = mock_load, load_ctx = &fs, no_xml_base = true})
	defer if dt_ch { delete(dt_out) }
	testing.expect_value(t, dt_err.kind, xml.Xinclude_Error_Kind.None)
	testing.expect_value(t, string(dt_out), `<r xmlns:xi="http://www.w3.org/2001/XInclude"><!--lead--><x/></r>`)

	fs.files["tab\tname.xml"] = `<x/>`
	src_tb := `<r xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="tab&#9;name.xml"/></r>`
	tb_out, tb_ch, tb_err := xml.expand_xinclude(transmute([]u8)src_tb, {base_uri = "r.xml", load = mock_load, load_ctx = &fs})
	defer if tb_ch { delete(tb_out) }
	testing.expect_value(t, tb_err.kind, xml.Xinclude_Error_Kind.None)
	testing.expect(t, strings.contains(string(tb_out), `xml:base="tab&#9;name.xml"`))

	for bad_idx in ([]string{"element(/+1)", "element(/01)", "element(/1_0)"}) {
		src_b := strings.concatenate({`<r xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="ns.xml" xpointer="`, bad_idx, `"/></r>`})
		defer delete(src_b)
		_, _, berr := xml.expand_xinclude(transmute([]u8)src_b, {base_uri = "r.xml", load = mock_load, load_ctx = &fs})
		testing.expect_value(t, berr.kind, xml.Xinclude_Error_Kind.Missing_Resource)
	}

	src_empty_attr := `<r xmlns:xi="http://www.w3.org/2001/XInclude"><a ="1"/></r>`
	_, _, ea_err := xml.expand_xinclude(transmute([]u8)src_empty_attr, {base_uri = "r.xml"})
	testing.expect_value(t, ea_err.kind, xml.Xinclude_Error_Kind.Invalid_Syntax)
}

@(test)
xinclude_intradoc_ns_isolation_and_stray_close_tag :: proc(t: ^testing.T) {
	testkit.deadline(t)

	fs := Mock_Fs{files = make(map[string]string)}
	defer delete(fs.files)
	fs.files["ok.xml"] = `<ok/>`

	// Intra-document XPointer (`href=""`) must not leak default `xmlns` from the `<xi:include>` site into the target fragment.
	src_iso := `<root><target xml:id="t"><include href="missing.xml"/></target><holder xmlns="http://www.w3.org/2001/XInclude" xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="" xpointer="element(t)"/></holder></root>`
	iso_out, iso_ch, iso_err := xml.expand_xinclude(transmute([]u8)src_iso, {base_uri = "r.xml", load = mock_load, load_ctx = &fs})
	defer if iso_ch { delete(iso_out) }
	testing.expect_value(t, iso_err.kind, xml.Xinclude_Error_Kind.None)
	testing.expect(t, strings.contains(string(iso_out), `<target xml:id="t"><include href="missing.xml"/></target>`))

	// A stray closing tag at depth 0 must not corrupt `elem_depth` or namespace stack state.
	src_stray := `</stray><r xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="ok.xml"/></r>`
	st_out, st_ch, st_err := xml.expand_xinclude(transmute([]u8)src_stray, {base_uri = "r.xml", load = mock_load, load_ctx = &fs, no_xml_base = true})
	defer if st_ch { delete(st_out) }
	testing.expect_value(t, st_err.kind, xml.Xinclude_Error_Kind.None)
	testing.expect_value(t, string(st_out), `</stray><r xmlns:xi="http://www.w3.org/2001/XInclude"><ok/></r>`)
}

@(test)
xinclude_internal_dtd_entities_and_fragment_rejection :: proc(t: ^testing.T) {
	testkit.deadline(t)

	fs := Mock_Fs{files = make(map[string]string)}
	defer delete(fs.files)

	// 1. Included XML with internal-subset DTD entities & default ATTLIST expands cleanly (plain + xpointer).
	fs.files["ent.xml"] = `<?xml version="1.0"?>` +
		`<!DOCTYPE part [` +
		`<!ENTITY greet "Hello &amp; Welcome">` +
		`<!ENTITY tag "<b>bold</b>">` +
		`<!ATTLIST sub role CDATA "def">` +
		`]>` +
		`<part id="root" msg="&greet;"><sub id="s1" a="&greet;">&greet; &tag;</sub></part>`

	src_plain := `<r xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="ent.xml"/></r>`
	p_out, p_ch, p_err := xml.expand_xinclude(transmute([]u8)src_plain, {
		base_uri    = "r.xml",
		load        = mock_load,
		load_ctx    = &fs,
		no_xml_base = true,
	})
	defer if p_ch { delete(p_out) }
	testing.expect_value(t, p_err.kind, xml.Xinclude_Error_Kind.None)
	testing.expect_value(t, string(p_out), `<r xmlns:xi="http://www.w3.org/2001/XInclude"><part id="root" msg="Hello &amp; Welcome"><sub id="s1" a="Hello &amp; Welcome" role="def">Hello &amp; Welcome <b>bold</b></sub></part></r>`)
	testing.expect(t, xml.validate(p_out) == nil)

	src_xp := `<r xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="ent.xml" xpointer="element(s1)"/></r>`
	xp_out, xp_ch, xp_err := xml.expand_xinclude(transmute([]u8)src_xp, {
		base_uri    = "r.xml",
		load        = mock_load,
		load_ctx    = &fs,
		no_xml_base = true,
	})
	defer if xp_ch { delete(xp_out) }
	testing.expect_value(t, xp_err.kind, xml.Xinclude_Error_Kind.None)
	testing.expect_value(t, string(xp_out), `<r xmlns:xi="http://www.w3.org/2001/XInclude"><sub id="s1" a="Hello &amp; Welcome" role="def">Hello &amp; Welcome <b>bold</b></sub></r>`)
	testing.expect(t, xml.validate(xp_out) == nil)

	// 2. Billion Laughs in non-xpointer included XML still hits `.Limit_Exceeded` and does NOT fall back.
	fs.files["laughs.xml"] = `<!DOCTYPE a [` +
		`<!ENTITY a "0123456789">` +
		`<!ENTITY b "&a;&a;&a;&a;&a;&a;&a;&a;&a;&a;">` +
		`<!ENTITY c "&b;&b;&b;&b;&b;&b;&b;&b;&b;&b;">` +
		`<!ENTITY d "&c;&c;&c;&c;&c;&c;&c;&c;&c;&c;">` +
		`]><a>&d;</a>`
	src_laughs := `<r xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="laughs.xml"><xi:fallback><fb/></xi:fallback></xi:include></r>`
	_, _, l_err := xml.expand_xinclude(transmute([]u8)src_laughs, {base_uri = "r.xml", load = mock_load, load_ctx = &fs, max_bytes = 512})
	testing.expect_value(t, l_err.kind, xml.Xinclude_Error_Kind.Limit_Exceeded)

	// 3. `#fragment` in `href` is fatal `.Invalid_Syntax` per W3C XInclude §3.1 and never falls back.
	for bad_href in ([2]string{"ent.xml#s1", "#s1"}) {
		src_frag := strings.concatenate({
			`<r xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="`,
			bad_href,
			`"><xi:fallback><fb/></xi:fallback></xi:include></r>`,
		})
		defer delete(src_frag)
		_, f_ch, f_err := xml.expand_xinclude(transmute([]u8)src_frag, {base_uri = "r.xml", load = mock_load, load_ctx = &fs})
		testing.expect(t, !f_ch)
		testing.expect_value(t, f_err.kind, xml.Xinclude_Error_Kind.Invalid_Syntax)
	}
}
