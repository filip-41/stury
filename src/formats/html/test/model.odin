// HTML5 `model.load_document` / `model.dump_document` + `html.write` tests:
// full HTML5 documents and fragments, `.Group` repeated elements, `#text`, inference,
// constraints, redaction, and sinks.
package html_tests

import "core:bytes"
import "core:testing"
import "stury:formats/html"
import "stury:lib/core/tape"
import "stury:lib/schema/model"
import "stury:testkit"

@(test)
html_model_document_and_fragment_roundtrip :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Full HTML5 document round-trip (`<html><head><title>...</title></head><body>...</body></html>`).
	Head :: struct {
		title: string `model:"len>=2"`,
	}
	Body :: struct {
		h1:     string   `model:"optional"`,
		p:      []string `model:"optional"`,
		secret: string   `stury:"span" model:"secret,optional"`,
		hidden: string   `model:"write_only,optional"`,
		set:    model.Fields_Set,
	}
	Html_Root :: struct {
		head: Head,
		body: Body,
	}
	Page :: struct {
		root: Html_Root `stury:"html"`,
	}

	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register(&reg, Body, "h1", "Untitled"), nil)
	m, cerr := model.compile(&reg, Page)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	page := Page{
		root = {
			head = {title = "Welcome"},
			body = {
				h1     = "Hello & Welcome",
				p      = []string{"first paragraph", "second paragraph"},
				secret = "s3cr3t-note",
				hidden = "never-dumped",
			},
		},
	}

	ddoc, derr := model.dump_document(&m, &page)
	testing.expect_value(t, derr, nil)
	defer tape.destroy(&ddoc)
	dumped, _, werr := html.write(&ddoc, .Html)
	testing.expect_value(t, werr, nil)
	defer delete(dumped)
	testing.expect(t, !bytes.contains(dumped, transmute([]u8)string("never-dumped")))

	bdoc, berr := html.build(dumped, .Html)
	testing.expect_value(t, berr, nil)
	defer tape.destroy(&bdoc)
	loaded: Page
	defer model.free_value(&loaded, type_info_of(Page), context.allocator)
	testing.expect_value(t, model.load_document(&m, &bdoc, &loaded), nil)
	testing.expect_value(t, loaded.root.head.title, "Welcome")
	testing.expect_value(t, loaded.root.body.h1, "Hello & Welcome")
	testing.expect(t, len(loaded.root.body.p) == 2 && loaded.root.body.p[0] == "first paragraph" && loaded.root.body.p[1] == "second paragraph")

	// Missing optional `h1` applies registered default, single `<p>` promotes to 1-element slice under `.Group`.
	minimal := transmute([]u8)string(`<!DOCTYPE html><html><head><title>Doc</title></head><body><p>only one</p></body></html>`)
	mdoc, merr := html.build(minimal, .Html)
	testing.expect_value(t, merr, nil)
	defer tape.destroy(&mdoc)
	loaded_min: Page
	defer model.free_value(&loaded_min, type_info_of(Page), context.allocator)
	testing.expect_value(t, model.load_document(&m, &mdoc, &loaded_min), nil)
	testing.expect_value(t, loaded_min.root.body.h1, "Untitled")
	testing.expect(t, len(loaded_min.root.body.p) == 1 && loaded_min.root.body.p[0] == "only one")
	testing.expect(t, !model.was_set(&m, Body, loaded_min.root.body.set, "h1"))

	// Redaction hides secret field values.
	rdoc, rerr := model.dump_document(&m, &page, {redact = true})
	testing.expect_value(t, rerr, nil)
	defer tape.destroy(&rdoc)
	redacted, _, rwerr := html.write(&rdoc, .Html)
	defer delete(redacted)
	testing.expect_value(t, rwerr, nil)
	testing.expect(t, !bytes.contains(redacted, transmute([]u8)string("s3cr3t-note")))

	// 2. Fragment round-trip (`html.build_fragment` + `model.load_document` and `model.dump_document` + `html.write(..., .Fragment)`).
	Card :: struct {
		h2: string   `model:"len>=2"`,
		li: []string `model:"optional"`,
	}
	Frag :: struct {
		div: Card,
	}
	fm, fcerr := model.compile(nil, Frag)
	defer model.destroy(&fm)
	testing.expect_value(t, fcerr, nil)

	frag := Frag{div = {h2 = "Items", li = []string{"one", "two"}}}
	fdoc, fderr := model.dump_document(&fm, &frag)
	testing.expect_value(t, fderr, nil)
	defer tape.destroy(&fdoc)
	frag_bytes, _, fwerr := html.write(&fdoc, .Fragment)
	testing.expect_value(t, fwerr, nil)
	defer delete(frag_bytes)

	fbdoc, fberr := html.build_fragment(frag_bytes)
	testing.expect_value(t, fberr, nil)
	defer tape.destroy(&fbdoc)
	got_frag: Frag
	defer model.free_value(&got_frag, type_info_of(Frag), context.allocator)
	testing.expect_value(t, model.load_document(&fm, &fbdoc, &got_frag), nil)
	testing.expect_value(t, got_frag.div.h2, "Items")
	testing.expect(t, len(got_frag.div.li) == 2 && got_frag.div.li[0] == "one" && got_frag.div.li[1] == "two")

	// Fragment with `Xml_Options{infer = true}` coerces numeric/boolean elements cleanly.
	Stats :: struct {
		b: i64  `model:">=0"`,
		i: bool,
	}
	Stats_Frag :: struct {
		div: Stats,
	}
	sm, scerr := model.compile(nil, Stats_Frag)
	defer model.destroy(&sm)
	testing.expect_value(t, scerr, nil)

	stats_src := transmute([]u8)string(`<div><b>42</b><i>true</i></div>`)
	sdoc, serr := html.build_fragment(stats_src, {}, {format = tape.Xml_Options{infer = true}})
	testing.expect_value(t, serr, nil)
	defer tape.destroy(&sdoc)
	got_stats: Stats_Frag
	testing.expect_value(t, model.load_document(&sm, &sdoc, &got_stats), nil)
	testing.expect_value(t, got_stats.div.b, i64(42))
	testing.expect_value(t, got_stats.div.i, true)
}

@(test)
html_model_dups_and_diagnostics :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Card :: struct {
		p:   string `model:"len>=3"`,
		flt: f64    `stury:"span" model:"optional"`,
	}
	Frag :: struct {
		div: Card,
	}
	m, cerr := model.compile(nil, Frag)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	// Duplicate policy `.Refuse` rejects repeated `<p>`, `.Last` and `.First` select accordingly.
	dup_html := transmute([]u8)string(`<div><p>first</p><p>second</p></div>`)
	_, ref_err := html.build(dup_html, .Fragment, {dups = .Refuse})
	testing.expect(t, ref_err != nil)

	ldoc, lberr := html.build(dup_html, .Fragment, {dups = .Last})
	testing.expect_value(t, lberr, nil)
	defer tape.destroy(&ldoc)
	v_last: Frag
	defer model.free_value(&v_last, type_info_of(Frag), context.allocator)
	testing.expect_value(t, model.load_document(&m, &ldoc, &v_last), nil)
	testing.expect_value(t, v_last.div.p, "second")

	fdoc, fberr := html.build(dup_html, .Fragment, {dups = .First})
	testing.expect_value(t, fberr, nil)
	defer tape.destroy(&fdoc)
	v_first: Frag
	defer model.free_value(&v_first, type_info_of(Frag), context.allocator)
	testing.expect_value(t, model.load_document(&m, &fdoc, &v_first), nil)
	testing.expect_value(t, v_first.div.p, "first")

	// Diagnostics collected into `model.Sink`.
	bad_html := transmute([]u8)string(`<div><p>x</p></div>`)
	bdoc, berr := html.build_fragment(bad_html)
	testing.expect_value(t, berr, nil)
	defer tape.destroy(&bdoc)
	sink: model.Sink
	defer model.destroy(&sink)
	out_bad: Frag
	lerr := model.load_document(&m, &bdoc, &out_bad, &sink)
	testing.expect(t, lerr != nil && len(sink.entries) >= 1)
}
