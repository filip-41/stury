// `html.load`, `html.load_fragment`, `html.dump`, and `html.dump_to` tests:
// full HTML5 documents and fragments, `.Group` repeated elements, `#text`, inference,
// parity with `model.dump_document` + `html.write`, constraints, redaction, sinks, and OOM.
package html_tests

import "base:runtime"
import "core:bytes"
import "core:io"
import "core:math"
import "core:mem"
import "core:testing"
import "stury:formats/html"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import "stury:lib/schema/model"
import "stury:testkit"

@(private = "file")
expect_html_dump_parity :: proc(
	t: ^testing.T,
	m: ^model.Model($T),
	v: ^T,
	spec := html.Spec.Html,
	opts := model.Dump_Opts{},
	wopts := html.Write_Options{},
	loc := #caller_location,
) {
	s := spec
	fmt_ops := testkit.Model_Parity_Format{
		name        = "html",
		ctx         = &s,
		exact_bytes = true,
		write_doc   = proc(ctx: rawptr, doc: ^tape.Document, wo: write.Options, a: runtime.Allocator) -> ([]u8, tape.Facts, write.Error) {
			return html.write(doc, (^html.Spec)(ctx)^, wo, a)
		},
		validate = proc(ctx: rawptr, src: []u8) -> tape.Error {
			spec := (^html.Spec)(ctx)^
			if spec == .Fragment {
				return html.validate(src, .Fragment)
			}
			// Model dumps carry no DOCTYPE trivia fact; verify the `.Html` bytes build cleanly as HTML5.
			doc, err := html.build(src, .Html, {}, context.allocator)
			if err == nil {
				tape.destroy(&doc)
			}
			return err
		},
	}
	dump_fn :: proc(ctx: rawptr, m: ^model.Model(T), v: ^T, o: model.Dump_Opts, wo: write.Options, a: runtime.Allocator) -> ([]u8, model.Error) {
		return html.dump(m, v, (^html.Spec)(ctx)^, o, wo, nil, a)
	}
	dump_to_fn :: proc(ctx: rawptr, w: io.Writer, m: ^model.Model(T), v: ^T, o: model.Dump_Opts, wo: write.Options, a: runtime.Allocator) -> model.Error {
		return html.dump_to(w, m, v, (^html.Spec)(ctx)^, o, wo, nil, a)
	}
	testkit.model_expect_dump_parity(t, fmt_ops, m, v, dump_fn, dump_to_fn, opts, wopts, loc)
}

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

	expect_html_dump_parity(t, &m, &page, .Html)
	expect_html_dump_parity(t, &m, &page, .Html, {}, {indent = 2})
	expect_html_dump_parity(t, &m, &page, .Html, {redact = true})
	expect_html_dump_parity(t, &m, &page, .Html, {check = true})

	dumped, derr := html.dump(&m, &page, .Html)
	testing.expect_value(t, derr, nil)
	defer delete(dumped)
	testing.expect(t, !bytes.contains(dumped, transmute([]u8)string("never-dumped")))

	loaded: Page
	defer model.free_value(&loaded, type_info_of(Page), context.allocator)
	testing.expect_value(t, html.load(&m, dumped, &loaded, .Html), nil)
	testing.expect_value(t, loaded.root.head.title, "Welcome")
	testing.expect_value(t, loaded.root.body.h1, "Hello & Welcome")
	testing.expect(t, len(loaded.root.body.p) == 2 && loaded.root.body.p[0] == "first paragraph" && loaded.root.body.p[1] == "second paragraph")

	// Missing optional `h1` applies registered default, single `<p>` promotes to 1-element slice under `.Group`.
	minimal := transmute([]u8)string(`<!DOCTYPE html><html><head><title>Doc</title></head><body><p>only one</p></body></html>`)
	loaded_min: Page
	defer model.free_value(&loaded_min, type_info_of(Page), context.allocator)
	testing.expect_value(t, html.load(&m, minimal, &loaded_min, .Html), nil)
	testing.expect_value(t, loaded_min.root.body.h1, "Untitled")
	testing.expect(t, len(loaded_min.root.body.p) == 1 && loaded_min.root.body.p[0] == "only one")
	testing.expect(t, !model.was_set(&m, Body, loaded_min.root.body.set, "h1"))

	// Redaction hides secret field values.
	redacted, rerr := html.dump(&m, &page, .Html, {redact = true})
	defer delete(redacted)
	testing.expect_value(t, rerr, nil)
	testing.expect(t, !bytes.contains(redacted, transmute([]u8)string("s3cr3t-note")))

	// 2. Fragment round-trip (`html.load_fragment` and `html.dump(..., .Fragment)`).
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
	expect_html_dump_parity(t, &fm, &frag, .Fragment)
	expect_html_dump_parity(t, &fm, &frag, .Fragment, {}, {indent = 2})

	frag_bytes, fderr := html.dump(&fm, &frag, .Fragment)
	testing.expect_value(t, fderr, nil)
	defer delete(frag_bytes)

	got_frag: Frag
	defer model.free_value(&got_frag, type_info_of(Frag), context.allocator)
	testing.expect_value(t, html.load_fragment(&fm, frag_bytes, &got_frag), nil)
	testing.expect_value(t, got_frag.div.h2, "Items")
	testing.expect(t, len(got_frag.div.li) == 2 && got_frag.div.li[0] == "one" && got_frag.div.li[1] == "two")

	// Fragment with `xml_opts = {infer = true}` coerces numeric/boolean elements cleanly.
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
	got_stats: Stats_Frag
	testing.expect_value(t, html.load_fragment(&sm, stats_src, &got_stats, xml_opts = {infer = true}), nil)
	testing.expect_value(t, got_stats.div.b, i64(42))
	testing.expect_value(t, got_stats.div.i, true)
}

@(test)
html_model_dups_diagnostics_errors_and_oom :: proc(t: ^testing.T) {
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
	out_ref: Frag
	defer model.free_value(&out_ref, type_info_of(Frag), context.allocator)
	testing.expect(t, html.load(&m, dup_html, &out_ref, .Fragment, nil, {dups = .Refuse}) != nil)

	out_last: Frag
	defer model.free_value(&out_last, type_info_of(Frag), context.allocator)
	testing.expect_value(t, html.load(&m, dup_html, &out_last, .Fragment, nil, {dups = .Last}), nil)
	testing.expect_value(t, out_last.div.p, "second")

	out_first: Frag
	defer model.free_value(&out_first, type_info_of(Frag), context.allocator)
	testing.expect_value(t, html.load(&m, dup_html, &out_first, .Fragment, nil, {dups = .First}), nil)
	testing.expect_value(t, out_first.div.p, "first")

	// Diagnostics collected into `model.Sink`.
	bad_html := transmute([]u8)string(`<div><p>x</p></div>`)
	sink: model.Sink
	defer model.destroy(&sink)
	out_bad: Frag
	lerr := html.load_fragment(&m, bad_html, &out_bad, {}, &sink)
	testing.expect(t, lerr != nil && len(sink.entries) >= 1)

	// Checked dump refusal, non-finite float, invalid args, failing sink, nil/zero allocators.
	bad_v := Frag{div = {p = "x"}}
	chk_sink: model.Sink
	defer model.destroy(&chk_sink)
	_, cerr_chk := html.dump(&m, &bad_v, .Fragment, {check = true}, {}, &chk_sink)
	me_chk, is_me_chk := cerr_chk.(model.Model_Error)
	testing.expectf(t, is_me_chk && me_chk.kind == .Check_Failed && len(chk_sink.entries) > 0, "check dump: %v", cerr_chk)

	nan_v := Frag{div = {p = "abc", flt = math.nan_f64()}}
	_, nerr := html.dump(&m, &nan_v, .Fragment)
	me_nan, is_me_nan := nerr.(model.Model_Error)
	testing.expectf(t, is_me_nan && me_nan.kind == .Non_Finite, "nan dump: %v", nerr)

	ok_v := Frag{div = {p = "hello", flt = 1.5}}
	testing.expect(t, html.load((^model.Model(Frag))(nil), bad_html, &out_bad) != nil)
	testing.expect(t, html.load(&m, bad_html, (^Frag)(nil)) != nil)
	testing.expect(t, html.load(&m, bad_html, &out_bad, html.Spec(99)) != nil)
	testing.expect(t, html.load_fragment((^model.Model(Frag))(nil), bad_html, &out_bad) != nil)
	testing.expect(t, html.load_fragment(&m, bad_html, (^Frag)(nil)) != nil)

	_, d1 := html.dump((^model.Model(Frag))(nil), &ok_v)
	testing.expect(t, d1 != nil)
	_, d2 := html.dump(&m, (^Frag)(nil))
	testing.expect(t, d2 != nil)
	_, d3 := html.dump(&m, &ok_v, html.Spec(99))
	testing.expect(t, d3 != nil)
	_, d4 := html.dump(&m, &ok_v, .Fragment, {}, {sort_keys = true})
	testing.expect(t, d4 != nil)
	_, d5 := html.dump(&m, &ok_v, .Fragment, {}, {framing = .Lines})
	testing.expect(t, d5 != nil)

	testing.expect(t, html.dump_to({}, &m, &ok_v, .Fragment) != nil)
	testing.expect(t, html.dump_to(testkit.eof_sink(), &m, &ok_v, .Fragment) != nil)

	for bad_alloc in ([?]runtime.Allocator{mem.nil_allocator(), {}}) {
		_, aerr := html.dump(&m, &ok_v, .Fragment, {}, {}, nil, bad_alloc)
		_, is_oom := aerr.(runtime.Allocator_Error)
		testing.expectf(t, is_oom, "nil/zero alloc: %v", aerr)
	}

	// OOM sweep on `html.load_fragment` and `html.dump`.
	dumped_ok, dok_err := html.dump(&m, &ok_v, .Fragment)
	testing.expect_value(t, dok_err, nil)
	defer delete(dumped_ok)

	Sweep_Load :: struct { m: ^model.Model(Frag), src: []u8 }
	swl := testkit.sweep_failures(proc(data: rawptr, a: runtime.Allocator) {
		s := (^Sweep_Load)(data)
		dst: Frag
		if err := html.load_fragment(s.m, s.src, &dst, {}, nil, {}, a, {infer = true}); err == nil {
			model.free_value(&dst, type_info_of(Frag), a)
		} else {
			model.error_destroy(err, a)
		}
	}, &Sweep_Load{&m, dumped_ok})
	testing.expectf(t, swl.bad == 0 && swl.refused >= 1, "html.load OOM sweep: %v", swl)

	Sweep_Dump :: struct { m: ^model.Model(Frag), v: ^Frag }
	swd := testkit.sweep_failures(proc(data: rawptr, a: runtime.Allocator) {
		s := (^Sweep_Dump)(data)
		out_b, err := html.dump(s.m, s.v, .Fragment, {}, {}, nil, a)
		if err == nil {
			delete(out_b, a)
		} else {
			model.error_destroy(err, a)
		}
	}, &Sweep_Dump{&m, &ok_v})
	testing.expectf(t, swd.bad == 0 && swd.refused >= 1, "html.dump OOM sweep: %v", swd)
}
