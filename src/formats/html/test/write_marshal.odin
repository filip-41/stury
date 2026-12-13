// HTML5 writer, token writer, marshal, unmarshal, typed checks, and zero `context.temp_allocator` growth verification.
package html_tests

import "base:runtime"
import "core:io"
import "core:math/rand"
import "core:mem"
import "core:strings"
import "core:testing"
import "core:time"
import "stury:formats/dsv"
import "stury:formats/html"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"
import "stury:lib/ops/write"
import "stury:testkit"
import "stury:formats/xml"

@(private = "file")
Write_Case :: struct {
	src:    string,
	xml:    bool,
	at:     []string,
	pretty: bool,
	want:   string,
	kind:   write.Refusal,
}

@(test)
write_reads_back_as_written :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	cases := [?]Write_Case {
		{src = "<!DOCTYPE html><title>T</title><!--c--><p id=a class=\"x y\">hello &amp; <b>bold</b> tail<p>two<br>", want = "<!DOCTYPE html><html><head><title>T</title><!--c--></head><body><p id=a class=\"x y\">hello &amp; <b>bold</b> tail</p><p>two<br></p></body></html>"},
		{src = "<table><td>1<td>2</table><script>if (a<b) x()</script>", want = "<!DOCTYPE html><html><head></head><body><table><tbody><tr><td>1</td><td>2</td></tr></tbody></table><script>if (a<b) x()</script></body></html>"},
		{src = "<pre>\n\nx</pre><textarea>a&lt;b</textarea>", at = {"html", "body"}, want = "<pre>\n\nx</pre><textarea>a&lt;b</textarea>"},
		{src = "<ul><li>a<li><b>b</b></ul>", at = {"html", "body"}, pretty = true, want = "<ul>\n  <li>a</li>\n  <li>\n    <b>b</b>\n  </li>\n</ul>"},
		{src = "<r><!--n--><p k='1&amp;\"'>a&lt;b\u00A0c</p><img src='x'/><svg><circle r='1'/></svg></r>", xml = true, at = {"r"}, want = "<!--n--><p k=\"1&amp;&quot;\">a&lt;b&nbsp;c</p><img src=\"x\"><svg><circle r=\"1\"></circle></svg>"},
		{src = "<div><!--c--><p>x</p></div>", at = {"html", "body"}, want = "<div><!--c--><p>x</p></div>"},
		{src = "<r><e><!--z--></e><p>a<!--w--></p><i/></r>", xml = true, at = {"r"}, want = "<e><!--z--></e><p>a<!--w--></p><i></i>"},
		{src = "<r><td>1</td></r>", xml = true, at = {"r"}, kind = .No_Spelling},
		{src = "<r><p><div>x</div></p></r>", xml = true, at = {"r"}, kind = .No_Spelling},
		{src = "<r><br>x</br></r>", xml = true, at = {"r"}, kind = .No_Spelling},
		{src = "<r><script>a&lt;/script&gt;</script></r>", xml = true, at = {"r"}, kind = .No_Spelling},
		{src = "<r><P>x</P></r>", xml = true, at = {"r"}, kind = .No_Spelling},
		{src = "<r><p A='1'>x</p></r>", xml = true, at = {"r"}, kind = .No_Spelling},
		{src = "<r><a>x</a></r>", xml = true, at = {"r", "a"}, kind = .No_Spelling},
		{src = "<a href=1><table><a href=2>x</table>", kind = .No_Spelling},
		{src = "<plaintext>a</p>", kind = .No_Spelling},
		{src = "x<!--", kind = .No_Spelling},
		{src = "<table>text<tr><td>a</table>", want = "<!DOCTYPE html><html><head></head><body>text<table><tbody><tr><td>a</td></tr></tbody></table></body></html>"},
	}
	for c in cases {
		doc: tape.Document
		err: tape.Error
		if c.xml {
			doc, err = xml.build(transmute([]u8)c.src, .Xml)
		} else {
			doc, err = html.build(transmute([]u8)c.src, .Html)
		}
		testing.expect_value(t, err, nil)
		defer tape.destroy(&doc)
		node := html.ROOT
		if len(c.at) > 0 {
			found: bool
			node, found = testkit.member_at(&doc, c.at)
			testing.expect(t, found)
		}
		opts := html.Write_Options{node = node}
		if c.pretty {
			opts.indent = 2
		}
		text, dropped, werr := html.write(&doc, .Html, opts)
		defer delete(text)
		refusal, _ := werr.(html.Refused)
		testing.expectf(t, string(text) == c.want && refusal.why == c.kind && dropped == {}, "%q: %q %v %v, want %q %v", c.src, string(text), refusal.why, dropped, c.want, c.kind)
	}
}

@(test)
an_html_document_is_written_as_xml_with_its_doctype :: proc(t: ^testing.T) {
	testkit.deadline(t)
	doc, err := html.build(transmute([]u8)string("<!DOCTYPE html><!--h-->\n\n<p>x"))
	defer html.destroy(&doc)
	testing.expect_value(t, err, nil)
	text, dropped, werr := xml.write(&doc, .Xml)
	defer delete(text)
	testing.expect_value(t, werr, nil)
	testing.expect_value(t, dropped, tape.Facts{})
	testing.expect_value(t, string(text), `<!DOCTYPE html><!--h--><html xmlns="http://www.w3.org/1999/xhtml"><head/><body><p>x</p></body></html>`)
	testing.expect_value(t, xml.validate(text), nil)
}

@(test)
html_write_uses_zero_temp_allocator :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := `<!DOCTYPE html><html lang=en><head><title>Title &amp; Co</title></head><body><!--a--><ul><li>1<li><b>two</b><img src="x"></ul><!-- z --></body></html>`
	doc, err := html.build(transmute([]u8)src)
	testing.expect_value(t, err, nil)
	defer html.destroy(&doc)

	Temp_Guard :: struct {
		allocs: int,
	}
	guard: Temp_Guard
	saved := context.temp_allocator
	defer context.temp_allocator = saved
	context.temp_allocator = {
		procedure = proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
			_ = mode
			_ = size
			_ = alignment
			_ = old
			_ = old_size
			_ = loc
			g := (^Temp_Guard)(data)
			g.allocs += 1
			return nil, .Out_Of_Memory
		},
		data = &guard,
	}

	for pretty in ([2]bool{false, true}) {
		opts := html.Write_Options{indent = 2} if pretty else html.Write_Options{}
		text, dropped, werr := html.write(&doc, .Html, opts, context.allocator)
		testing.expect_value(t, werr, nil)
		testing.expect_value(t, dropped, tape.Facts{})
		delete(text)
	}
	testing.expect_value(t, guard.allocs, 0)
}

@(test)
pretty_write_formats_and_round_trips_trailing_newline :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	for text in ([]string{"tail\n", "tail", "tail\n\n", "  tail  \n"}) {
		src := strings.concatenate({"<!DOCTYPE html><body><p>a</p>", text, "</body>"}, context.temp_allocator)
		doc, err := html.build(transmute([]u8)src, .Html, {}, context.temp_allocator)
		testing.expect_value(t, err, nil)
		written, _, werr := html.write(&doc, .Html, {indent = 2}, context.temp_allocator)
		testing.expect_value(t, werr, nil)
		back, berr := html.build(written, .Html, {}, context.temp_allocator)
		testing.expect_value(t, berr, nil)
		testing.expectf(t, markup_shape(&doc) == markup_shape(&back), "%q: %q -> %q", text, markup_shape(&doc), markup_shape(&back))
	}

	doc, err := html.build(transmute([]u8)string("<div><p>1</p>\n<!-- n --></div><pre><b>x</b><!-- z --></pre>"), .Html, {}, context.temp_allocator)
	testing.expect_value(t, err, nil)
	written, _, werr := html.write(&doc, .Html, {indent = 2}, context.temp_allocator)
	testing.expect_value(t, werr, nil)
	testing.expect_value(t, string(written), "<!DOCTYPE html>\n<html>\n  <head></head>\n  <body>\n    <div>\n      <p>1</p>\n      <!-- n -->\n    </div>\n    <pre><b>x</b><!-- z --></pre>\n  </body>\n</html>")

	// Trailing `\n` after `</html>` preserves via `s.line_end` / `s.glued` and re-formats idempotently.
	lined, lerr := html.build(transmute([]u8)string("<!DOCTYPE html><html><head></head><body><p>a</p>tail</body></html>\n"), .Html, {}, context.temp_allocator)
	testing.expect_value(t, lerr, nil)
	lout, _, lwerr := html.write(&lined, .Html, {indent = 2}, context.temp_allocator)
	testing.expect_value(t, lwerr, nil)
	testing.expect(t, strings.has_suffix(string(lout), "</html>\n"))
}

@(test)
marshal_and_unmarshal_round_trip :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	Cell :: struct {
		class: string,
		value: f64 `html:"#text"`,
	}
	Row :: struct {
		td: [dynamic]Cell,
	}
	Page :: struct {
		html: struct {
			head: struct {
				title: string,
			},
			body: struct {
				table: struct {
					tbody: struct {
						tr: [dynamic]Row,
					},
				},
			},
		},
	}

	text := `<!doctype html><title>Prices &amp; more</title>
<table><tr><td class=a>1.5<td class=b>2</tr><tr><td class=c>3</table>`
	v: Page
	context.allocator = context.temp_allocator
	testing.expect_value(t, html.unmarshal(transmute([]u8)text, &v, .Html), nil)
	testing.expect_value(t, v.html.head.title, "Prices & more")
	rows := v.html.body.table.tbody.tr
	if testing.expect_value(t, len(rows), 2) && testing.expect_value(t, len(rows[0].td), 2) {
		testing.expect_value(t, rows[0].td[0].class, "a")
		testing.expect_value(t, rows[0].td[0].value, 1.5)
		testing.expect_value(t, rows[0].td[1].value, 2)
		testing.expect_value(t, rows[1].td[0].class, "c")
	}

	plan, perr := html.plan_make(Page)
	testing.expect_value(t, perr, nil)
	defer html.plan_destroy(&plan)
	planned: Page
	testing.expect_value(t, html.unmarshal(transmute([]u8)text, &planned, .Html, {plan = &plan}), nil)
	testing.expect_value(t, len(planned.html.body.table.tbody.tr), 2)

	// Numeric decode via character references.
	Num_Doc :: struct {
		b: struct {
			n:    int,
			text: f64 `html:"#text"`,
		},
		i: int,
	}
	nv: Num_Doc
	testing.expect_value(t, html.unmarshal(transmute([]u8)string(`<b n="&#45;&#55;">&#49;.&#53;</b><i>&#55;</i>`), &nv, .Fragment), nil)
	testing.expect_value(t, nv.b.n, -7)
	testing.expect_value(t, nv.b.text, 1.5)
	testing.expect_value(t, nv.i, 7)

	// `marshal` & `marshal_to` + round-trip via `unmarshal`.
	List :: struct {
		ul: struct {
			li: [dynamic]string,
		},
		p:  int,
	}
	lv: List
	append(&lv.ul.li, "a<b", "c")
	out, merr := html.marshal(&lv, .Fragment)
	testing.expect_value(t, merr, nil)
	testing.expect_value(t, string(out), "<ul><li>a&lt;b</li><li>c</li></ul><p>0</p>")

	sink: strings.Builder
	strings.builder_init(&sink, context.temp_allocator)
	testing.expect_value(t, html.marshal_to(strings.to_writer(&sink), &lv, .Fragment, {indent = 2}), nil)
	testing.expect_value(t, strings.to_string(sink), "<ul>\n  <li>a&lt;b</li>\n  <li>c</li>\n</ul>\n<p>0</p>")

	back: List
	testing.expect_value(t, html.unmarshal(out, &back, .Fragment), nil)
	if testing.expect_value(t, len(back.ul.li), 2) {
		testing.expect_value(t, back.ul.li[0], "a<b")
	}

	// `typed` refusal reports path & Expected_Integer / refuse_unknown.
	Err_S :: struct {
		a: struct {
			n, m, k: int,
		},
	}
	ev: Err_S
	upath: [dynamic]tape.Step
	upath.allocator = context.temp_allocator
	uerr := html.unmarshal(transmute([]u8)string(`<a n=x m=2 k=y>t</a>`), &ev, .Fragment, {path = &upath})
	f, is_f := uerr.(tape.Fault)
	testing.expect(t, is_f && typed.Typed_Refusal(f.detail) == .Expected_Integer)
	testing.expect_value(t, len(upath), 2)
	uerr2 := html.unmarshal(transmute([]u8)string(`<a n=1 m=2 k=3 extra=9>t</a>`), &ev, .Fragment, {refuse_unknown = true})
	f2, is_f2 := uerr2.(tape.Fault)
	testing.expect(t, is_f2 && typed.Typed_Refusal(f2.detail) == .Unknown_Field)

	// Unwritable struct (bare `<td>` outside `<table>`).
	bad_td := struct{td: int}{}
	_, refused := html.marshal(&bad_td)
	r_td, is_r := refused.(html.Refused)
	testing.expect(t, is_r && r_td.why == .No_Spelling)

	// Escaped `html:"\-"` is NOT skipped when `plan == nil` (unlike `html:"-"`).
	Dash_Doc :: struct {
		div: struct {
			dash:    string `html:"\-"`,
			skipped: string `html:"-"`,
		},
	}
	dv: Dash_Doc
	testing.expect_value(t, html.unmarshal(transmute([]u8)string(`<div -="yes" skipped="no"></div>`), &dv, .Fragment, {}, {}, context.temp_allocator), nil)
	testing.expect_value(t, dv.div.dash, "yes")
	testing.expect_value(t, dv.div.skipped, "")
}

@(test)
token_writer_and_refusals :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	w: html.Writer
	testing.expect_value(t, html.writer_start(&w, .Html, {indent = 2}), nil)
	steps := [?]struct {
		kind: html.Token_Kind,
		text: string,
	}{{.Object, ""}, {.Key, "ul"}, {.Object, ""}, {.Key, "li"}, {.Array, ""}, {.Number, "1"}, {.String, "a<b"}, {.Null, ""}, {.Close, ""}, {.Close, ""}, {.Close, ""}}
	for s in steps {
		testing.expect_value(t, html.token(&w, s.kind, s.text), nil)
	}
	text, werr := html.writer_end(&w)
	defer delete(text)
	testing.expect_value(t, werr, nil)
	testing.expect_value(t, string(text), "<!DOCTYPE html>\n<ul>\n  <li>1</li>\n  <li>a&lt;b</li>\n  <li></li>\n</ul>")

	// Comments on grouped array runs and JSON empty-array refusal.
	src := `{"r": {"ul": {"li": /* l */ [1, 2] // t` + "\n}}}"
	jdoc, jerr := json.build(transmute([]u8)src, .Jsonc, {}, context.temp_allocator)
	testing.expect_value(t, jerr, nil)
	rnode, found := testkit.member_at(&jdoc, {"r"})
	testing.expect(t, found)
	jout, _, jwerr := html.write(&jdoc, .Html, {node = rnode}, context.temp_allocator)
	testing.expect_value(t, jwerr, nil)
	testing.expect_value(t, string(jout), "<ul><!-- l --><li>1</li><li>2</li><!-- t --></ul>")

	empty_arr_doc, _ := json.build(transmute([]u8)string(`{"a": []}`), .Json, {}, context.temp_allocator)
	defer json.destroy(&empty_arr_doc)
	_, _, ea_err := html.write(&empty_arr_doc)
	ea_r, is_ea := ea_err.(html.Refused)
	testing.expect(t, is_ea && ea_r.why == .No_Spelling)

	// Invalid writer options and dropped writer cleanup.
	testing.expect_value(t, html.writer_start(&w, html.Spec(99)), html.Write_Error(html.Bad_Option{"spec"}))
	testing.expect_value(t, html.writer_start(&w, .Html, {node = 1}), html.Write_Error(html.Bad_Option{"node"}))
	testing.expect_value(t, html.writer_start(&w, .Html, {}), nil)
	_ = html.token(&w, .Object)
	_ = html.token(&w, .Key, "p")
	html.writer_drop(&w)
}

@(test)
write_dsv_cells_and_dropped_facts :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// 1. DSV table row written as HTML fragment via `step.cell`.
	ddoc, derr := dsv.build(transmute([]u8)string("p,span\nhello,world\n"), .Csv, {}, context.temp_allocator)
	testing.expect_value(t, derr, nil)
	row0, rp := dsv.element(dsv.Reader{doc = &ddoc}, dsv.ROOT, 0)
	testing.expect_value(t, rp, tape.Presence.Found)
	dout, ddrop, dwerr := html.write(&ddoc, .Fragment, {node = row0}, context.temp_allocator)
	testing.expect_value(t, dwerr, nil)
	testing.expect_value(t, ddrop, tape.Facts{})
	testing.expect_value(t, string(dout), "<p>hello</p><span>world</span>")

	// 2. Dropped facts: `#text` comments (`jsonc`), void element foot comment (`xml`), `.Array` `.Attribute`/`.Doctype`.
	jdoc, jerr := json.build(transmute([]u8)string(`{"div":{"#text":1 /* dropped */}}`), .Jsonc, {}, context.temp_allocator)
	testing.expect_value(t, jerr, nil)
	jout, jdrop, jwerr := html.write(&jdoc, .Fragment, {}, context.temp_allocator)
	testing.expect_value(t, jwerr, nil)
	testing.expect_value(t, string(jout), "<div>1</div>")
	testing.expect(t, .Comment_Inline in jdrop)

	xdoc, xerr := xml.build(transmute([]u8)string(`<r><br><!--foot--></br></r>`), .Xml, {}, context.temp_allocator)
	testing.expect_value(t, xerr, nil)
	rnode, rfound := testkit.member_at(&xdoc, {"r"})
	testing.expect(t, rfound)
	xout, xdrop, xwerr := html.write(&xdoc, .Fragment, {node = rnode}, context.temp_allocator)
	testing.expect_value(t, xwerr, nil)
	testing.expect_value(t, string(xout), "<br>")
	testing.expect(t, .Comment_Foot in xdrop)

	// `.Array` holding `.Attribute` and `.Doctype` facts drops them cleanly.
	arr_src := transmute([]u8)string(`<r><a x='1'>1</a><a>2</a></r>`)
	ax, axerr := xml.build(arr_src, .Xml, {}, context.temp_allocator)
	testing.expect_value(t, axerr, nil)
	axout, axdrop, axwerr := html.write(&ax, .Fragment, {}, context.temp_allocator)
	testing.expect_value(t, axwerr, nil)
	testing.expect_value(t, string(axout), "<r><a x=\"1\">1</a><a>2</a></r>")
	_ = axdrop
	// Synthetic array with `.Attribute` and `.Doctype` facts reports both dropped.
	syn_src := transmute([]u8)string(`p a k="1"<!DOCTYPE html>`)
	syn_nodes := [?]tape.Node {
		{kind = .Object, role = .Value, n = 4, spelling = 1},
		{lo = 0, n = 1, kind = .String, role = .Key},
		{kind = .Array, role = .Value, n = 2, spelling = 1},
		{lo = 2, n = 1, kind = .String, role = .Value},
	}
	syn_facts := [?]tape.Fact {
		{node = 2, lo = 4, n = 5, kind = .Attribute},
		{node = 2, lo = 9, n = 15, kind = .Doctype},
	}
	syn_doc := tape.Document {
		src     = syn_src,
		nodes   = syn_nodes[:],
		facts   = syn_facts[:],
		present = {.Attribute, .Doctype},
		format  = html.as(.Fragment),
	}
	_, sdrop, swerr := html.write(&syn_doc, .Fragment, {}, context.temp_allocator)
	testing.expect_value(t, swerr, nil)
	testing.expect(t, .Attribute in sdrop && .Doctype in sdrop)
}

@(test)
unmarshal_empty_attrs_multi_unions_and_oom :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// 1. Empty void/null elements with attributes (`<img>`, `<input>`, empty `<div></div>`).
	Img :: struct {
		src, alt: string,
	}
	Input :: struct {
		name:   string,
		kind_v: string `html:"type"`,
	}
	Empty_Box :: struct {
		img:   Img,
		input: Input,
		div:   struct {
			id: int,
		},
	}
	ev: Empty_Box
	testing.expect_value(
		t,
		html.unmarshal(transmute([]u8)string(`<img src="x.png" alt="pic"><input name="u" type="email"><div id="7"></div>`), &ev, .Fragment, {}, {}, context.temp_allocator),
		nil,
	)
	testing.expect_value(t, ev.img.src, "x.png")
	testing.expect_value(t, ev.img.alt, "pic")
	testing.expect_value(t, ev.input.name, "u")
	testing.expect_value(t, ev.input.kind_v, "email")
	testing.expect_value(t, ev.div.id, 7)

	// 2. Multi-variant union tries all variants cleanly and rolls back partial heap allocations on failed variant (zero leaks!).
	Val_U :: union {
		int,
		bool,
		string,
	}
	Pair_A :: struct {
		items: [dynamic]int,
		label: string,
		count: int,
	}
	Pair_B :: struct {
		items: [dynamic]int,
		label: string,
	}
	Box_U :: union {
		Pair_A,
		Pair_B,
	}
	Maybe_Box :: struct {
		scalar: Val_U,
		box:    Box_U,
		opt:    Maybe(^int),
	}
	alloc := runtime.heap_allocator()
	mb: Maybe_Box
	u_src := `<scalar>hello</scalar><box><items>10</items><items>20</items><label>win</label><count>not_int</count></box><opt>99</opt>`
	testing.expect_value(t, html.unmarshal(transmute([]u8)u_src, &mb, .Fragment, {}, {}, alloc), nil)
	defer {
		if sv, is_s := mb.scalar.(string); is_s {
			delete(sv, alloc)
		}
		if pb, is_b := mb.box.(Pair_B); is_b {
			delete(pb.items)
			delete(pb.label, alloc)
		}
		if p, has_p := mb.opt.?; has_p {
			free(p, alloc)
		}
	}
	testing.expect_value(t, mb.scalar, Val_U("hello"))
	pb, is_pb := mb.box.(Pair_B)
	testing.expect(t, is_pb)
	if is_pb {
		testing.expect_value(t, pb.label, "win")
		if testing.expect_value(t, len(pb.items), 2) {
			testing.expect_value(t, pb.items[0], 10)
			testing.expect_value(t, pb.items[1], 20)
		}
	}
	p_opt, has_opt := mb.opt.?
	testing.expect(t, has_opt && p_opt^ == 99)

	// 3. Systematic OOM test during `unmarshal` must fail with `Out_Of_Memory` cleanly without leaks.
	Oom_S :: struct {
		ul: struct {
			li: [dynamic]string,
		},
		v:  Box_U,
	}
	oom_src := transmute([]u8)string(`<ul><li>one</li><li>two</li></ul><v><items>1</items><label>hi</label><count>bad</count></v>`)
	for k in 0 ..< 80 {
		fail := testkit.Failing{backing = alloc, fail_at = k}
		ov: Oom_S
		err := html.unmarshal(oom_src, &ov, .Fragment, {}, {}, testkit.failing_allocator(&fail))
		if !fail.failed {
			testing.expect_value(t, err, nil)
			for s in ov.ul.li {
				delete(s, alloc)
			}
			delete(ov.ul.li)
			if pb2, is_b2 := ov.v.(Pair_B); is_b2 {
				delete(pb2.items)
				delete(pb2.label, alloc)
			}
			break
		}
		testing.expect_value(t, err, html.Error(runtime.Allocator_Error.Out_Of_Memory))
	}
}

@(test)
nested_multi_variant_unions_rollback_and_rebase :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	Inner :: union {
		int,
		string,
	}
	Inner_Dyn :: union {
		[dynamic]int,
		bool,
	}
	Inner_Map :: union {
		map[string]int,
		bool,
	}
	Outer_A :: struct {
		a: Inner,
		b: int,
	}
	Outer :: union {
		Outer_A,
		bool,
	}
	Rich_A :: struct {
		a: Inner,
		d: Inner_Dyn,
		m: Inner_Map,
		b: int,
	}
	Rich_Fallback :: struct {
		a: string,
		d: bool,
		b: string,
	}
	Rich_Outer :: union {
		Rich_A,
		Rich_Fallback,
	}
	Rich_Fail :: union {
		Rich_A,
		bool,
	}

	// Verify under both `mem.Tracking_Allocator` and `t` (`ODIN_TEST_FAIL_ON_BAD_MEMORY` / ASan).
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, runtime.heap_allocator())
	defer mem.tracking_allocator_destroy(&track)
	t_alloc := mem.tracking_allocator(&track)

	// 1a. Outer_A commits Inner("hello"), then fails `b` -> outer retries `bool` -> `.No_Arm`, ZERO leaks.
	{
		v: Outer
		err := html.unmarshal(transmute([]u8)string(`<a>hello</a><b>bad</b>`), &v, .Fragment, {}, {}, t_alloc)
		f, is_f := err.(tape.Fault)
		testing.expect(t, is_f && f.kind == .Refused && html.Typed_Refusal(f.detail) == .No_Arm)
		testing.expect_value(t, len(track.allocation_map), 0)
		testing.expect_value(t, len(track.bad_free_array), 0)
	}

	// 1b & 1c. Succeeding outer bool (on element scalar `<v>false</v>`) and succeeding Outer_A.
	{
		Scalar_Wrap :: struct {
			v: Outer,
		}
		v1: Scalar_Wrap
		testing.expect_value(t, html.unmarshal(transmute([]u8)string(`<v>false</v>`), &v1, .Fragment, {}, {}, t_alloc), nil)
		testing.expect_value(t, v1.v, Outer(false))

		v2: Outer
		testing.expect_value(t, html.unmarshal(transmute([]u8)string(`<a>hello</a><b>42</b>`), &v2, .Fragment, {}, {}, t_alloc), nil)
		oa, is_oa := v2.(Outer_A)
		testing.expect(t, is_oa && oa.a == Inner("hello") && oa.b == 42)
		if is_oa {
			if s, is_s := oa.a.(string); is_s {
				delete(s, t_alloc)
			}
		}
		testing.expect_value(t, len(track.allocation_map), 0)
		testing.expect_value(t, len(track.bad_free_array), 0)
	}

	// 2a. Rich_Outer: Inner + Inner_Dyn(bool) + Inner_Map(map) commit in Rich_A, `b` fails -> fallback succeeds, ZERO leaked blocks from Rich_A!
	{
		rf: Rich_Outer
		src := `<a>hello</a><d>true</d><m><k1>1</k1><k2>2</k2></m><b>bad</b>`
		testing.expect_value(t, html.unmarshal(transmute([]u8)src, &rf, .Fragment, {}, {}, t_alloc), nil)
		fb, is_fb := rf.(Rich_Fallback)
		testing.expect(t, is_fb && fb.a == "hello" && fb.d && fb.b == "bad")
		if is_fb {
			delete(fb.a, t_alloc)
			delete(fb.b, t_alloc)
		}
		testing.expect_value(t, len(track.allocation_map), 0)
		testing.expect_value(t, len(track.bad_free_array), 0)
	}

	// 2b. Rich_Fail: Inner("hello") + Inner_Dyn([10, 20]) + Inner_Map(map) commit in Rich_A, `b` fails -> ALL rollback cleanly!
	{
		rf: Rich_Fail
		src := `<a>hello</a><d>10</d><d>20</d><m><k1>1</k1><k2>2</k2></m><b>bad</b>`
		err := html.unmarshal(transmute([]u8)src, &rf, .Fragment, {}, {}, t_alloc)
		f, is_f := err.(tape.Fault)
		testing.expect(t, is_f && f.kind == .Refused && html.Typed_Refusal(f.detail) == .No_Arm)
		testing.expect_value(t, len(track.allocation_map), 0)
		testing.expect_value(t, len(track.bad_free_array), 0)
	}

	// 2c. Rich_Outer succeeds with Rich_A: caller can append to Inner_Dyn and insert into Inner_Map (tests container `.allocator` & `tc.raw` rebasing!).
	{
		ro: Rich_Outer
		src := `<a>hello</a><d>10</d><d>20</d><m><k1>1</k1><k2>2</k2></m><b>42</b>`
		testing.expect_value(t, html.unmarshal(transmute([]u8)src, &ro, .Fragment, {}, {}, t_alloc), nil)
		ra, is_ra := ro.(Rich_A)
		testing.expect(t, is_ra && ra.b == 42 && ra.a == Inner("hello"))
		if is_ra {
			if s, is_s := ra.a.(string); is_s {
				delete(s, t_alloc)
			}
			if da, is_da := ra.d.([dynamic]int); testing.expect(t, is_da && len(da) == 2 && da[0] == 10 && da[1] == 20) {
				append(&da, 30)
				testing.expect_value(t, len(da), 3)
				delete(da)
			}
			if mp, is_mp := ra.m.(map[string]int); testing.expect(t, is_mp && mp["k1"] == 1 && mp["k2"] == 2) {
				k3, _ := strings.clone("k3", t_alloc)
				mp[k3] = 3
				testing.expect_value(t, mp["k3"], 3)
				for mk in mp {
					delete(mk, t_alloc)
				}
				delete(mp)
			}
		}
		testing.expect_value(t, len(track.allocation_map), 0)
		testing.expect_value(t, len(track.bad_free_array), 0)
	}

	// 3. 10-deep nested multi-variant unions forcing `cx.trials` dynamic reallocation (>8) + inner container rebasing & rollback!
	L1 :: union {
		Inner_Dyn,
		bool,
	}
	L2 :: union {
		struct {
			n: L1,
			t: int,
		},
		bool,
	}
	L3 :: union {
		struct {
			n: L2,
		},
		bool,
	}
	L4 :: union {
		struct {
			n: L3,
		},
		bool,
	}
	L5 :: union {
		struct {
			n: L4,
		},
		bool,
	}
	L6 :: union {
		struct {
			n: L5,
		},
		bool,
	}
	L7 :: union {
		struct {
			n: L6,
		},
		bool,
	}
	L8 :: union {
		struct {
			n: L7,
		},
		bool,
	}
	L9 :: union {
		struct {
			n: L8,
		},
		bool,
	}
	L10 :: union {
		struct {
			n: L9,
			w: int,
		},
		bool,
	}
	{
		// Deep fail after innermost [dynamic]int committed, failing at outermost `w`.
		fail_deep := `<n><n><n><n><n><n><n><n><n>1</n><n>2</n></n></n></n></n></n></n></n><t>7</t></n><w>bad</w>`
		v10: L10
		err := html.unmarshal(transmute([]u8)fail_deep, &v10, .Fragment, {}, {}, t_alloc)
		f, is_f := err.(tape.Fault)
		testing.expect(t, is_f && f.kind == .Refused && html.Typed_Refusal(f.detail) == .No_Arm)
		testing.expect_value(t, len(track.allocation_map), 0)
		testing.expect_value(t, len(track.bad_free_array), 0)

		// Deep succeed -> mutate & free innermost [dynamic]int cleanly.
		ok_deep := `<n><n><n><n><n><n><n><n><n>1</n><n>2</n></n></n></n></n></n></n></n><t>7</t></n><w>99</w>`
		v10_ok: L10
		testing.expect_value(t, html.unmarshal(transmute([]u8)ok_deep, &v10_ok, .Fragment, {}, {}, t_alloc), nil)
		outer_s, is_os := v10_ok.(struct {
			n: L9,
			w: int,
		})
		testing.expect(t, is_os && outer_s.w == 99)
		if is_os {
			s9 := outer_s.n.(struct{n: L8})
			s8 := s9.n.(struct{n: L7})
			s7 := s8.n.(struct{n: L6})
			s6 := s7.n.(struct{n: L5})
			s5 := s6.n.(struct{n: L4})
			s4 := s5.n.(struct{n: L3})
			s3 := s4.n.(struct{n: L2})
			s2 := s3.n.(struct {
				n: L1,
				t: int,
			})
			da := s2.n.(Inner_Dyn).([dynamic]int)
			append(&da, 3)
			testing.expect_value(t, len(da), 3)
			testing.expect_value(t, da[2], 3)
			delete(da)
		}
		testing.expect_value(t, len(track.allocation_map), 0)
		testing.expect_value(t, len(track.bad_free_array), 0)
	}

	// 4. Rehash-safe `map[string]Big_Dyn` inside union with 20 keys (exceeds initial map cap 8 -> forces rehash!) + rehash-safe inner `[dynamic]int` mutation.
	{
		Big_Item :: struct {
			item: [dynamic]int,
		}
		Big_Dyn :: union {
			Big_Item,
			bool,
		}
		Big_Map :: map[string]Big_Dyn
		Big_U :: union {
			Big_Map,
			bool,
		}
		b: strings.Builder
		strings.builder_init(&b, context.temp_allocator)
		for i in 0 ..< 20 {
			strings.write_string(&b, "<k")
			strings.write_int(&b, i)
			strings.write_string(&b, "><item>")
			strings.write_int(&b, i * 10)
			strings.write_string(&b, "</item><item>")
			strings.write_int(&b, i * 10 + 1)
			strings.write_string(&b, "</item></k")
			strings.write_int(&b, i)
			strings.write_string(&b, ">")
		}
		bu: Big_U
		testing.expect_value(t, html.unmarshal(transmute([]u8)strings.to_string(b), &bu, .Fragment, {}, {}, t_alloc), nil)
		bm, is_bm := bu.(Big_Map)
		if testing.expect(t, is_bm && len(bm) == 20) {
			it5, has5 := bm["k5"].(Big_Item)
			if testing.expect(t, has5 && len(it5.item) == 2) {
				testing.expect_value(t, it5.item[0], 50)
				testing.expect_value(t, it5.item[1], 51)
				append(&it5.item, 52)
				testing.expect_value(t, len(it5.item), 3)
				bm["k5"] = it5
			}
			for mk, mv in bm {
				delete(mk, t_alloc)
				if bi, ok := mv.(Big_Item); ok {
					delete(bi.item)
				}
			}
			delete(bm)
		}
		testing.expect_value(t, len(track.allocation_map), 0)
		testing.expect_value(t, len(track.bad_free_array), 0)
	}

	// 5. OOM sweep on Rich_Fail verifying zero leaked blocks on any `fail_at`.
	oom_rich := transmute([]u8)string(`<a>hello</a><d>10</d><d>20</d><m><k1>1</k1><k2>2</k2></m><b>bad</b>`)
	for k in 0 ..< 120 {
		fail := testkit.Failing{backing = t_alloc, fail_at = k}
		rf: Rich_Fail
		err := html.unmarshal(oom_rich, &rf, .Fragment, {}, {}, testkit.failing_allocator(&fail))
		if !fail.failed {
			break
		}
		testing.expect_value(t, err, html.Error(runtime.Allocator_Error.Out_Of_Memory))
		testing.expect_value(t, len(track.allocation_map), 0)
		testing.expect_value(t, len(track.bad_free_array), 0)
	}
}

@(test)
unmarshal_large_table_bounded_memory_and_scratch_oom :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	Row :: struct {
		td: []string,
	}
	Table_Doc :: struct {
		html: struct {
			body: struct {
				table: struct {
					tbody: struct {
						tr: []Row,
					},
				},
			},
		},
	}

	NROWS :: 2500
	b: strings.Builder
	strings.builder_init(&b, context.temp_allocator)
	strings.write_string(&b, "<!DOCTYPE html><html><body><table><tbody>")
	for i in 0 ..< NROWS {
		strings.write_string(&b, "<tr><td>r")
		strings.write_int(&b, i)
		strings.write_string(&b, "</td><td>info</td><td>svc</td><td>msg</td><td>200</td><td>1024</td><td>1.5</td><td>id-")
		strings.write_int(&b, i)
		strings.write_string(&b, "</td></tr>")
	}
	strings.write_string(&b, "</tbody></table></body></html>")
	src := transmute([]u8)strings.to_string(b)

	// 1. Both borrow and copy modes stay strictly O(N) in scratch and output memory, with zero leaks.
	for borrow in ([2]bool{true, false}) {
		out_track, sc_track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&out_track, runtime.heap_allocator())
		defer mem.tracking_allocator_destroy(&out_track)
		mem.tracking_allocator_init(&sc_track, runtime.heap_allocator())
		defer mem.tracking_allocator_destroy(&sc_track)
		out_alloc := mem.tracking_allocator(&out_track)
		sc_alloc := mem.tracking_allocator(&sc_track)

		doc: Table_Doc
		err := html.unmarshal(src, &doc, .Html, {borrow_strings = borrow}, {scratch = sc_alloc}, out_alloc)
		testing.expect_value(t, err, nil)
		testing.expect_value(t, len(sc_track.allocation_map), 0)
		testing.expect_value(t, len(sc_track.bad_free_array), 0)
		// Before fixing exact-capacity group_pool resizing, 2,500 rows allocated >120 MiB; linear budget is <16 MiB.
		testing.expectf(t, sc_track.total_memory_allocated < 16 << 20, "borrow=%v scratch total=%d", borrow, sc_track.total_memory_allocated)
		testing.expectf(t, out_track.total_memory_allocated < 2 << 20, "borrow=%v out total=%d", borrow, out_track.total_memory_allocated)

		rows := doc.html.body.table.tbody.tr
		if testing.expect_value(t, len(rows), NROWS) {
			if testing.expect_value(t, len(rows[0].td), 8) {
				testing.expect_value(t, rows[0].td[0], "r0")
				testing.expect_value(t, rows[0].td[7], "id-0")
			}
			mid := NROWS / 2
			if testing.expect_value(t, len(rows[mid].td), 8) {
				testing.expect_value(t, rows[mid].td[0], "r1250")
				testing.expect_value(t, rows[mid].td[7], "id-1250")
			}
			last := NROWS - 1
			if testing.expect_value(t, len(rows[last].td), 8) {
				testing.expect_value(t, rows[last].td[0], "r2499")
				testing.expect_value(t, rows[last].td[7], "id-2499")
			}
		}
		for r in rows {
			if !borrow {
				for cell in r.td {
					delete(cell, out_alloc)
				}
			}
			delete(r.td, out_alloc)
		}
		delete(rows, out_alloc)
		testing.expect_value(t, len(out_track.allocation_map), 0)
		testing.expect_value(t, len(out_track.bad_free_array), 0)
	}

	// 2. Scratch OOM sweep on repeated siblings + nested union verifies zero leaks in both scratch and caller.
	{
		U_Arm :: union {
			struct {
				item: [dynamic]int,
				bad:  int,
			},
			struct {
				item: []string,
				bad:  string,
			},
		}
		Wrap :: struct {
			a: U_Arm,
		}
		u_src := transmute([]u8)string(`<a><item>1</item><item>2</item><item>3</item><bad>text</bad></a>`)
		out_track, sc_track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&out_track, runtime.heap_allocator())
		defer mem.tracking_allocator_destroy(&out_track)
		mem.tracking_allocator_init(&sc_track, runtime.heap_allocator())
		defer mem.tracking_allocator_destroy(&sc_track)
		out_alloc := mem.tracking_allocator(&out_track)
		sc_alloc := mem.tracking_allocator(&sc_track)

		for k in 0 ..< 120 {
			fail := testkit.Failing{backing = sc_alloc, fail_at = k}
			w: Wrap
			err := html.unmarshal(u_src, &w, .Fragment, {}, {scratch = testkit.failing_allocator(&fail)}, out_alloc)
			if err == nil {
				if s, ok := w.a.(struct {
					item: []string,
					bad:  string,
				}); ok {
					for it in s.item {
						delete(it, out_alloc)
					}
					delete(s.item, out_alloc)
					delete(s.bad, out_alloc)
				}
				testing.expect_value(t, len(out_track.allocation_map), 0)
				testing.expect_value(t, len(sc_track.allocation_map), 0)
				if !fail.failed {
					break
				}
				continue
			}
			testing.expect_value(t, err, html.Error(runtime.Allocator_Error.Out_Of_Memory))
			testing.expect_value(t, len(out_track.allocation_map), 0)
			testing.expect_value(t, len(sc_track.allocation_map), 0)
		}
	}

	// 3. Memory budget refusal and container allocator liveness after budgeted unmarshal.
	{
		Box :: struct {
			ul: struct {
				li: [dynamic]string,
			},
			m:  map[string]string,
		}
		box_src := transmute([]u8)string(`<ul><li>one</li><li>two</li></ul><m><k>v</k></m>`)
		out_track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&out_track, runtime.heap_allocator())
		defer mem.tracking_allocator_destroy(&out_track)
		out_alloc := mem.tracking_allocator(&out_track)

		too_small: Box
		berr := html.unmarshal(box_src, &too_small, .Fragment, {}, {budget = {memory = 64}}, out_alloc)
		ex, is_ex := berr.(tape.Exceeded)
		testing.expect(t, is_ex && ex.kind == .Memory)
		testing.expect_value(t, len(out_track.allocation_map), 0)

		ok_box: Box
		oerr := html.unmarshal(box_src, &ok_box, .Fragment, {}, {budget = {memory = 1 << 20}}, out_alloc)
		testing.expect_value(t, oerr, nil)
		testing.expect_value(t, len(ok_box.ul.li), 2)
		testing.expect_value(t, ok_box.m["k"], "v")
		// Verify returned containers hold caller allocator (not stack-local budget wrapper).
		s3, _ := strings.clone("three", out_alloc)
		append(&ok_box.ul.li, s3)
		k2, _ := strings.clone("k2", out_alloc)
		v2, _ := strings.clone("v2", out_alloc)
		ok_box.m[k2] = v2
		for s in ok_box.ul.li {
			delete(s, out_alloc)
		}
		delete(ok_box.ul.li)
		for mk, mv in ok_box.m {
			delete(mk, out_alloc)
			delete(mv, out_alloc)
		}
		delete(ok_box.m)
		testing.expect_value(t, len(out_track.allocation_map), 0)
		testing.expect_value(t, len(out_track.bad_free_array), 0)
	}
}

@(test)
html_xml_conversion_ascii_and_json_grouping :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. HTML -> XML preserves attributes (including decoded entities & boolean attrs) and comments.
	{
		src := `<html><body><!-- c --><p class="a" data-x="1 &amp; 2">x</p><input disabled></body></html>`
		hdoc, herr := html.build(transmute([]u8)src, .Html)
		defer html.destroy(&hdoc)
		testing.expect_value(t, herr, nil)
		xtxt, dropped, xerr := xml.write(&hdoc, .Xml)
		defer delete(xtxt)
		testing.expect_value(t, xerr, nil)
		testing.expect_value(t, dropped, tape.Facts{})
		testing.expect_value(t, string(xtxt), `<html xmlns="http://www.w3.org/1999/xhtml"><head/><body><!-- c --><p class="a" data-x="1 &amp; 2">x</p><input disabled=""/></body></html>`)
		testing.expect_value(t, xml.validate(xtxt), nil)
	}

	// 2. XML -> HTML preserves attributes and comments.
	{
		src := `<r><!-- c --><a k="1">1</a><!-- i --><b>2</b><d><x>1</x></d></r>`
		xdoc, xerr := xml.build(transmute([]u8)src, .Xml)
		defer xml.destroy(&xdoc)
		testing.expect_value(t, xerr, nil)
		htxt, _, herr := html.write(&xdoc, .Fragment)
		defer delete(htxt)
		testing.expect_value(t, herr, nil)
		testing.expect_value(t, string(htxt), `<r><!-- c --><a k="1">1</a><!-- i --><b>2</b><d><x>1</x></d></r>`)
	}

	// 3. HTML `ascii = true` escapes non-ASCII text and attribute values as `&#x...;` (keeping foreign camelCase attrs).
	{
		src := `<html><body><p title="café">xé</p><svg viewBox="0 0 1 1"></svg></body></html>`
		hdoc, herr := html.build(transmute([]u8)src, .Html)
		defer html.destroy(&hdoc)
		testing.expect_value(t, herr, nil)
		htxt, _, werr := html.write(&hdoc, .Html, {ascii = true})
		defer delete(htxt)
		testing.expect_value(t, werr, nil)
		testing.expect_value(t, string(htxt), `<!DOCTYPE html><html><head></head><body><p title="caf&#xe9;">x&#xe9;</p><svg viewBox="0 0 1 1"></svg></body></html>`)
		for c in htxt {
			testing.expect(t, c < 0x80)
		}
	}

	// 4. HTML -> JSON groups repeated sibling elements and `#text` runs into arrays.
	{
		src := `<div>hello <b>1</b> tail<b>2</b></div>`
		hdoc, herr := html.build(transmute([]u8)src, .Fragment)
		defer html.destroy(&hdoc)
		testing.expect_value(t, herr, nil)
		jtxt, _, werr := json.write(&hdoc, .Json)
		defer delete(jtxt)
		testing.expect_value(t, werr, nil)
		testing.expect_value(t, string(jtxt), `{"div":{"#text":["hello "," tail"],"b":["1","2"]}}`)
	}
}

@(test)
xml_html_roundtrip_preserves_markup_facts :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. XML -> HTML preserves DOCTYPE, PIs (leading, inner, foot), and XHTML/SVG/MathML namespaces + foreign camelCase attrs.
	{
		src := `<!DOCTYPE html><?pi head?><html xmlns="http://www.w3.org/1999/xhtml"><head/><body><?pi inner?><p>hi</p><svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 10 10"><circle r="1"/></svg><math xmlns="http://www.w3.org/1998/Math/MathML"><mi>x</mi></math><?pi foot?></body></html>`
		xdoc, xerr := xml.build(transmute([]u8)src, .Xml)
		defer xml.destroy(&xdoc)
		testing.expect_value(t, xerr, nil)

		htxt, dropped, herr := html.write(&xdoc, .Html)
		defer delete(htxt)
		testing.expectf(t, herr == nil && dropped == {}, "xml->html: err=%v dropped=%v out=%q", herr, dropped, string(htxt))
		testing.expect(t, strings.contains(string(htxt), "<!DOCTYPE html>"))
		testing.expect(t, strings.contains(string(htxt), "<?pi head?>"))
		testing.expect(t, strings.contains(string(htxt), "<?pi inner?>"))
		testing.expect(t, strings.contains(string(htxt), "<?pi foot?>"))
		testing.expect(t, strings.contains(string(htxt), `viewBox="0 0 10 10"`))

		hdoc, hberr := html.build(htxt, .Html)
		defer html.destroy(&hdoc)
		testing.expect_value(t, hberr, nil)
		testing.expect(t, .Doctype in hdoc.present)
		testing.expect(t, .Instruction in hdoc.present)
		testing.expect(t, .Instruction_Foot in hdoc.present)
		svg_n, svg_ok := testkit.member_at(&hdoc, {"html", "body", "svg"})
		testing.expect(t, svg_ok)
		svg_ns, svg_p := tape.namespace(&hdoc, svg_n)
		testing.expectf(t, svg_p == .Found && svg_ns == tape.KNOWN_NAMESPACES[.Svg], "svg ns: %v %q", svg_p, svg_ns)
		math_n, math_ok := testkit.member_at(&hdoc, {"html", "body", "math"})
		testing.expect(t, math_ok)
		math_ns, math_p := tape.namespace(&hdoc, math_n)
		testing.expectf(t, math_p == .Found && math_ns == tape.KNOWN_NAMESPACES[.Mathml], "math ns: %v %q", math_p, math_ns)
	}

	// 2. XML -> HTML fragment preserves valid PIs and cleanly drops XML-only DTD internal subset, xml-stylesheet PI, and custom namespaces.
	{
		src := `<!DOCTYPE html [<!ENTITY x "1">]><?xml-stylesheet type="text/css"?><?ok yes?><html xmlns="http://www.w3.org/1999/xhtml"><head/><body><div xmlns="http://example.com/custom">v</div></body></html>`
		xdoc, xerr := xml.build(transmute([]u8)src, .Xml)
		defer xml.destroy(&xdoc)
		testing.expect_value(t, xerr, nil)

		htxt, dropped, herr := html.write(&xdoc, .Html)
		defer delete(htxt)
		testing.expectf(t, herr == nil, "xml->html drop: err=%v", herr)
		testing.expect_value(t, dropped, tape.Facts{.Doctype, .Instruction, .Namespace})
		testing.expect(t, !strings.contains(string(htxt), "<!ENTITY"))
		testing.expect(t, !strings.contains(string(htxt), "xml-stylesheet"))
		testing.expect(t, strings.contains(string(htxt), "<?ok yes?>"))
	}

	// 3. XML fragment (non-html root) drops DOCTYPE (HTML fragment parser ignores it) but preserves valid PI without spurious blank line.
	{
		src := `<!DOCTYPE r><?ok frag?><r><p>x</p></r>`
		xdoc, xerr := xml.build(transmute([]u8)src, .Xml)
		defer xml.destroy(&xdoc)
		testing.expect_value(t, xerr, nil)

		htxt, dropped, herr := html.write(&xdoc, .Fragment)
		defer delete(htxt)
		testing.expectf(t, herr == nil && dropped == {.Doctype}, "xml frag->html: err=%v dropped=%v out=%q", herr, dropped, string(htxt))
		testing.expect_value(t, string(htxt), `<?ok frag?><r><p>x</p></r>`)
	}
}

@(test)
unmarshal_time_and_required_tags :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	Event :: struct {
		id:    string    `html:"id,required"`,
		when_: time.Time `html:"when,required"`,
		at:    time.Time `html:"at"`,
		note:  string    `html:"note"`,
	}
	Doc :: struct {
		event: Event `html:"event,required"`,
	}

	// Valid RFC 3339 in both attribute (`at`) and element (`when`), plus all required fields present.
	ok_src := transmute([]u8)string(`<event id="e1" at="2024-06-15T12:30:00Z"><when>2024-01-02T03:04:05+02:00</when><note>hi</note></event>`)
	d: Doc
	err := html.unmarshal(ok_src, &d, .Fragment, {}, {}, context.temp_allocator)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, d.event.id, "e1")
	testing.expect_value(t, d.event.note, "hi")
	testing.expect(t, d.event.when_._nsec != 0)
	testing.expect(t, d.event.at._nsec != 0)
	testing.expect(t, d.event.at._nsec > d.event.when_._nsec)

	// Missing required child field returns `.Missing_Field`.
	miss_src := transmute([]u8)string(`<event id="e1"><note>no time</note></event>`)
	d2: Doc
	merr := html.unmarshal(miss_src, &d2, .Fragment, {}, {}, context.temp_allocator)
	mf, is_mf := merr.(tape.Fault)
	testing.expectf(t, is_mf && mf.kind == .Refused && typed.Typed_Refusal(mf.detail) == .Missing_Field, "got %v", merr)

	// Missing required attribute on empty leaf element returns `.Missing_Field`.
	miss_leaf := transmute([]u8)string(`<event></event>`)
	d3: Doc
	lerr := html.unmarshal(miss_leaf, &d3, .Fragment, {}, {}, context.temp_allocator)
	lf, is_lf := lerr.(tape.Fault)
	testing.expectf(t, is_lf && lf.kind == .Refused && typed.Typed_Refusal(lf.detail) == .Missing_Field, "got %v", lerr)

	// Invalid date-time string returns `.Bad_Date_Time`.
	bad_time := transmute([]u8)string(`<event id="e1"><when>not-a-date</when></event>`)
	d4: Doc
	berr := html.unmarshal(bad_time, &d4, .Fragment, {}, {}, context.temp_allocator)
	bf, is_bf := berr.(tape.Fault)
	testing.expectf(t, is_bf && bf.kind == .Refused && typed.Typed_Refusal(bf.detail) == .Bad_Date_Time, "got %v", berr)
}

@(test)
stream_verify_pretty_sink_edges_and_refusals :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// 1. Round-trip every HTML fact/layout edge under compact, indent=2, tab=true, ascii=true, buffer AND sink.
	docs := [?]struct {
		src:  string,
		spec: html.Spec,
	} {
		// Empty and whitespace-only body (must not get newline injected between </body> and </html>).
		{`<!DOCTYPE html><html><head></head><body></body></html>`, .Html},
		{`<html><head><title>T</title></head><body><!-- foot --></body></html>`, .Html},
		{`<html><head></head><body></body><!-- a` + "\n" + `--><!-- b --></html>`, .Html},
		{`<html><head></head><body>hi</body><!-- a` + "\n" + `--><!-- b --></html>`, .Html},
		{`<html><head></head><body>` + "\n" + `</body></html>`, .Html},
		{`<html><head></head><body>   </body></html>`, .Html},
		// All comment, PI, and doctype positions.
		{`<!DOCTYPE html><!-- doc-head -->` + "\n\n" + `<!-- html-pre --><html lang="en"><head><title>T</title></head><body><!-- p-pre --><p id="1">hi<!-- lf --></p><!-- inl --><div><b class="x">y</b>` + "\n" + `<!-- df --></div><!-- di -->` + "\n" + `<!-- bf --></body></html><!-- ri -->`, .Html},
		{`<!DOCTYPE html><?pi head?>` + "\n\n" + `<html><head></head><body><?pi inner?><p>a<!-- c1 -->b&amp;d</p><p>x<!-- c2 -->&lt;y&gt;<!-- c3 -->z</p><?pi foot?></body></html>`, .Html},
		// Empty fragments & comment-only / PI-only fragments.
		{``, .Fragment},
		{`<!-- only -->`, .Fragment},
		{`<?pi only?>`, .Fragment},
		// Entities whose emitted spelling differs from source (&apos;, numeric refs, \r\n, \u00A0).
		{`<html><head></head><body><p title="a&apos;b">x&apos;y &#38; &#65; ` + "\u00A0" + `</p><pre>a` + "\r\n" + `b</pre></body></html>`, .Html},
		// Tables: pretty whitespace, empty whitespace-only row, NUL in table text, entity space, implied tbody.
		{`<!DOCTYPE html><html><head></head><body><table><tbody><tr>   </tr><tr><td>1</td><td>2</td></tr></tbody></table></body></html>`, .Html},
		{`<!DOCTYPE html><html><head></head><body><table><tbody><tr>` + "\x00" + `<td>1</td></tr><tr>&#32;<td>2</td></tr></tbody></table></body></html>`, .Html},
		{`<table><td>1<td>2</table>`, .Html},
		// Foreign SVG + MathML with mixed case and HTML integration points.
		{`<!DOCTYPE html><html><head></head><body><svg viewBox="0 0 10 10"><g><circle r="1"></circle><foreignObject><div><p>hi &amp; bye</p></div></foreignObject></g></svg><math><mrow><mi>x</mi><mo>+</mo><mn>1</mn></mrow></math></body></html>`, .Html},
		// Non-ASCII attribute and text under ascii=true and ascii=false.
		{`<!DOCTYPE html><html><head></head><body><p title="café">xé</p></body></html>`, .Html},
	}

	opt_sets := [?]html.Write_Options {
		{},
		{indent = 2},
		{tab = true},
		{indent = 2, ascii = true},
	}

	for c in docs {
		doc, berr := html.build(transmute([]u8)c.src, c.spec, {}, context.temp_allocator)
		testing.expectf(t, berr == nil, "build %q: %v", c.src, berr)
		if berr != nil { continue }
		want_shape := markup_shape_no_doctype(&doc)
		for opts in opt_sets {
			buf_out, buf_drop, werr := html.write(&doc, c.spec, opts, context.temp_allocator)
			testing.expectf(t, werr == nil, "write %q opts=%v: %v", c.src, opts, werr)
			if werr != nil { continue }

			sink: strings.Builder
			strings.builder_init(&sink, context.temp_allocator)
			sink_drop, serr := html.write_to(strings.to_writer(&sink), &doc, c.spec, opts, context.temp_allocator)
			testing.expectf(t, serr == nil, "write_to %q opts=%v: %v", c.src, opts, serr)
			testing.expectf(t, strings.to_string(sink) == string(buf_out), "write vs write_to %q opts=%v", c.src, opts)
			testing.expect_value(t, sink_drop, buf_drop)

			rebuilt, rerr := html.build(buf_out, c.spec, {}, context.temp_allocator)
			testing.expectf(t, rerr == nil, "rebuild %q opts=%v: %v", c.src, opts, rerr)
			if rerr == nil {
				testing.expectf(t, markup_shape_no_doctype(&rebuilt) == want_shape, "shape mismatch %q opts=%v:\n  out=%q\n  got=%s\n want=%s", c.src, opts, string(buf_out), markup_shape_no_doctype(&rebuilt), want_shape)
			}
		}
	}

	// 2. Refusal on `write_to` must NOT emit a single byte to the sink (trust boundary preserved).
	refused_cases := [?]struct {
		src: string,
		xml: bool,
		at:  []string,
	} {
		{`<a href=1><table><a href=2>x</table>`, false, nil},
		{`<plaintext>a</p>`, false, nil},
		{`x<!--`, false, nil},
		{`<r><p><div>x</div></p></r>`, true, {"r"}},
	}
	for rc in refused_cases {
		doc: tape.Document
		err: tape.Error
		if rc.xml {
			doc, err = xml.build(transmute([]u8)rc.src, .Xml, {}, context.temp_allocator)
		} else {
			doc, err = html.build(transmute([]u8)rc.src, .Html, {}, context.temp_allocator)
		}
		testing.expect_value(t, err, nil)
		node := html.ROOT
		if len(rc.at) > 0 {
			ok: bool
			node, ok = testkit.member_at(&doc, rc.at)
			testing.expect(t, ok)
		}
		for pretty in ([2]bool{false, true}) {
			sink: strings.Builder
			strings.builder_init(&sink, context.temp_allocator)
			opts := html.Write_Options{node = node, indent = 2 if pretty else 0}
			_, werr := html.write_to(strings.to_writer(&sink), &doc, .Html, opts, context.temp_allocator)
			ref, is_ref := werr.(html.Refused)
			testing.expectf(t, is_ref && ref.why == .No_Spelling, "refuse %q pretty=%v: got %v", rc.src, pretty, werr)
			testing.expectf(t, strings.builder_len(sink) == 0, "refused write_to leaked %d bytes to sink for %q pretty=%v", strings.builder_len(sink), rc.src, pretty)
		}
	}

	// 3. `infer = true` HTML document, `.Held` (cloned) HTML document, and subtree with facts.
	{
		rich_src := transmute([]u8)string(`<!DOCTYPE html><html lang="en"><head><title>42</title></head><body><!-- pre --><div id="d" class="c"><p>true</p><p>3.14</p><!-- foot --></div><!-- inl --></body></html>`)
		infer_opts := html.Options{format = html.Xml_Options{infer = true}}
		raw_doc, rerr := html.build(rich_src, .Html, infer_opts, context.temp_allocator)
		testing.expect_value(t, rerr, nil)
		cloned, cerr := html.clone_document(&raw_doc, context.temp_allocator)
		testing.expect_value(t, cerr, nil)

		for opts in opt_sets {
			for d in ([2]^tape.Document{&raw_doc, &cloned}) {
				out, _, werr := html.write(d, .Html, opts, context.temp_allocator)
				testing.expectf(t, werr == nil, "held/infer write opts=%v: %v", opts, werr)
				if werr == nil {
					back, berr := html.build(out, .Html, infer_opts, context.temp_allocator)
					testing.expect_value(t, berr, nil)
					if berr == nil {
						testing.expectf(t, markup_shape(&back) == markup_shape(d), "held/infer shape opts=%v", opts)
					}
				}
			}
			// Subtree write (`opts.node != ROOT`) on `<div id="d" class="c">` drops root attributes cleanly.
			div_n, div_ok := testkit.member_at(&raw_doc, {"html", "body", "div"})
			testing.expect(t, div_ok)
			sub_opts := opts
			sub_opts.node = div_n
			sub_out, sub_drop, sub_err := html.write(&raw_doc, .Fragment, sub_opts, context.temp_allocator)
			testing.expectf(t, sub_err == nil, "subtree write opts=%v: %v", opts, sub_err)
			testing.expect(t, .Attribute in sub_drop)
			testing.expect(t, strings.contains(string(sub_out), "<p>true</p>"))
		}
	}

	// 4. Large (>96-row) table with mid-stream foster parenting exercises `verify_table_hold_begin` + fallback.
	{
		tb := strings.builder_make(context.temp_allocator)
		strings.write_string(&tb, `<!DOCTYPE html><html><head></head><body><table>`)
		for i in 0 ..< 120 {
			strings.write_string(&tb, `<tr><td>r`)
			strings.write_int(&tb, i)
			strings.write_string(&tb, `</td></tr>`)
		}
		strings.write_string(&tb, `<div id="f">fostered</div><tr><td>last</td></tr></table></body></html>`)
		fdoc, ferr := html.build(transmute([]u8)strings.to_string(tb), .Html, {}, context.temp_allocator)
		testing.expect_value(t, ferr, nil)
		for opts in ([2]html.Write_Options{{}, {indent = 2}}) {
			out, _, werr := html.write(&fdoc, .Html, opts, context.temp_allocator)
			testing.expectf(t, werr == nil, "fostered table write opts=%v: %v", opts, werr)
			if werr == nil {
				back, berr := html.build(out, .Html, {}, context.temp_allocator)
				testing.expect_value(t, berr, nil)
				if berr == nil {
					testing.expect_value(t, markup_shape(&back), markup_shape(&fdoc))
				}
			}
		}
	}

	// 5. Failing `io.Writer` sink propagates `io.Error` cleanly and reports empty `dropped`.
	{
		fail_sink_proc :: proc(stream_data: rawptr, mode: io.Stream_Mode, p: []byte, offset: i64, whence: io.Seek_From) -> (n: i64, err: io.Error) {
			_, _, _, _ = stream_data, p, offset, whence
			if mode == .Write { return 0, .Short_Write }
			return 0, .Empty
		}
		fdoc, ferr := html.build(transmute([]u8)string(`<!DOCTYPE html><html><head></head><body><p>hi</p></body></html>`), .Html, {}, context.temp_allocator)
		testing.expect_value(t, ferr, nil)
		bad_w := io.Writer{procedure = fail_sink_proc}
		dropped, werr := html.write_to(bad_w, &fdoc, .Html, {indent = 2}, context.temp_allocator)
		testing.expect_value(t, werr, html.Write_Error(io.Error.Short_Write))
		testing.expect_value(t, dropped, tape.Facts{})
	}

	// 6. Verify `fast_verify_html_tree` hits (no fallback) on canonical HTML table, wiki, and foreign pages (compact & pretty).
	when ODIN_TEST || #config(STURY_HTML_INTERNALS, false) {
		fast_cases := [?]string {
			`<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>Table</title></head><body><main><h1>H</h1><table id="t" class="d"><thead><tr><th>A</th><th>B</th></tr></thead><tbody><tr class="r"><td>row-0</td><td>200</td></tr></tbody></table></main></body></html>`,
			`<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>Wiki &amp; Co</title></head><body><div id="empty"></div><div id="c"><!-- infobox --><table><tbody><tr><th>K</th><td>V</td></tr></tbody></table><section id="s0"><h2><span>T &amp; D</span></h2><p>In <b>tape</b>&apos;s walk <i>fast</i>.</p><ul><li class="i">D <b>0</b>: <code>n</code> &amp; <a href="/w">l</a></li></ul><!-- end s0 --></section></div></body></html>`,
			`<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>SVG</title></head><body><main><figure><svg viewBox="0 0 200 100" width="200"><defs><linearGradient id="g0"><stop offset="0%"></stop></linearGradient></defs><g><rect x="2"></rect><foreignObject x="12"><div class="l"><p>Chart <b>0</b> &amp; legend</p></div></foreignObject></g></svg><math definitionURL="https://example.org"><mrow><mi>f</mi><mo>(</mo><mn>2</mn></mrow></math></figure></main></body></html>`,
			// Long (>85 B) entity-containing text in leaf elements, mixed `#text` siblings, SVG `<text>`, and `<foreignObject>` must hit `fast_verify_html_tree`.
			`<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>Long &amp; Entity Title Exceeding Eighty Five Bytes For Fast Verifier Raw Byte Equality Check</title></head><body><article><p>This is a long paragraph exceeding eighty-five bytes with &amp; and &lt;entities&gt; in a single leaf element so raw-byte fast verification must match without decoding.</p><p>Leading long mixed-content text run exceeding eighty-five bytes with &amp; and &lt;entities&gt; before <b>inline</b> and trailing long text exceeding eighty-five bytes with &amp; more &gt; entities.</p><svg viewBox="0 0 10 10"><text>Long SVG foreign text exceeding eighty-five bytes with &amp; and &lt;entities&gt; inside non-integration SVG element.</text><foreignObject><p>Long HTML text inside SVG foreignObject exceeding eighty-five bytes with &amp; and &lt;entities&gt; verifying Mode.Text.</p></foreignObject></svg></article></body></html>`,
		}
		for fc in fast_cases {
			fdoc, ferr := html.build(transmute([]u8)fc, .Html, {}, context.temp_allocator)
			testing.expect_value(t, ferr, nil)
			for opts in ([2]html.Write_Options{{}, {indent = 2}}) {
				out, _, werr := html.write(&fdoc, .Html, opts, context.temp_allocator)
				testing.expect_value(t, werr, nil)
				testing.expectf(t, html.internal_fast_verify(out, &fdoc, html.ROOT, .Html), "expected fast_verify hit for opts=%v out=%q", opts, string(out))
			}
		}
	}
}

when ODIN_TEST || #config(STURY_HTML_INTERNALS, false) {
	@(test)
	fast_verify_wpt_differential_soundness :: proc(t: ^testing.T) {
		testkit.deadline(t)
		defer free_all(context.temp_allocator)

		// Differential oracle across all 1,973 WPT html5lib tree-construction cases + mutations:
		// `internal_fast_verify(cand, &doc) == true` MUST imply `build(cand)` succeeds and
		// `internal_same_html_tree(&doc, ROOT, &rebuilt, ROOT) == true` (zero false positives).
		check_no_false_positive :: proc(t: ^testing.T, label: string, cand: []u8, doc: ^tape.Document, spec: html.Spec) {
			if !html.internal_fast_verify(cand, doc, html.ROOT, spec) {
				return
			}
			rebuilt, rerr := html.build(cand, spec, {}, context.temp_allocator)
			if !testing.expectf(t, rerr == nil, "%s: fast_verify accepted bytes that failed build: %v cand=%q", label, rerr, string(cand)) {
				return
			}
			same := html.internal_same_html_tree(doc, html.ROOT, &rebuilt, html.ROOT, context.temp_allocator)
			testing.expectf(t, same, "%s: FALSE POSITIVE in fast_verify!\ncand=%q\nwant=%s\n got=%s", label, string(cand), markup_shape(doc), markup_shape(&rebuilt))
		}

		state := rand.create(0xfa57_1337)
		context.random_generator = rand.default_random_generator(&state)
		checked := 0
		for file in TREE_CASES {
			if !strings.has_suffix(file.name, ".dat") { continue }
			defer free_all(context.temp_allocator)
			saved := context.allocator
			context.allocator = context.temp_allocator
			cases := tree_cases(string(file.data))
			context.allocator = saved
			for tc in cases {
				if tc.fragment && tc.fragment_context != "" && tc.fragment_context != "body" { continue }
				spec := html.Spec.Fragment if tc.fragment else .Html
				src := transmute([]u8)tc.data
				doc, berr := html.build(src, spec, {}, context.temp_allocator)
				if berr != nil { continue }
				checked += 1

				// 1. Check raw WPT input against its own built doc.
				check_no_false_positive(t, file.name, src, &doc, spec)

				// 2. Check written outputs (compact & pretty) and mutated variants against `doc`.
				for opts in ([2]html.Write_Options{{}, {indent = 2}}) {
					out, _, werr := html.write(&doc, spec, opts, context.temp_allocator)
					if werr != nil { continue }
					check_no_false_positive(t, file.name, out, &doc, spec)
					if len(out) > 0 {
						bad := testkit.mutate(out, "<>&;/=\"' !?-]\n\r\x00A")
						check_no_false_positive(t, file.name, bad, &doc, spec)
					}
				}
			}
		}
		testing.expect(t, checked > 1000)

		// 3. Targeted adversarial false-positive probes for HTML5 edge traps.
		probes := [?]struct {
			orig: string,
			cand: string,
			spec: html.Spec,
		} {
			// Whitespace injected in After_Body when body is empty `.Null`.
			{`<html><head></head><body></body></html>`, "<html><head></head><body></body>\n</html>", .Html},
			// Trailing newline after `</html>` when body is scalar.
			{`<html><head></head><body>hi</body></html>`, "<html><head></head><body>hi</body></html>\n", .Html},
			// Duplicate attribute dropped by HTML5.
			{`<html><head></head><body><p id="1">x</p></body></html>`, `<html><head></head><body><p id="1" id="2">x</p></body></html>`, .Html},
			// `<pre>` leading newline stripped by HTML5.
			{`<html><head></head><body><pre>x</pre></body></html>`, "<html><head></head><body><pre>\n\nx</pre></body></html>", .Html},
			{`<html><head></head><body><pre>` + "\n" + `x</pre></body></html>`, "<html><head></head><body><pre>\nx</pre></body></html>", .Html},
			// Encoding change via `<meta charset="latin2">` with non-ASCII text.
			{`<html><head><meta charset="latin2"></head><body><p>café</p></body></html>`, `<html><head><meta charset="latin2"></head><body><p>café</p></body></html>`, .Html},
			// Inline vs foot comment distinction.
			{`<html><head></head><body><div><p>a</p><!-- c --></div></body></html>`, "<html><head></head><body><div><p>a</p>\n<!-- c --></div></body></html>", .Html},
			{`<html><head></head><body><div><p>a</p>` + "\n" + `<!-- c --></div></body></html>`, `<html><head></head><body><div><p>a</p><!-- c --></div></body></html>`, .Html},
			// SVG breakout tag (`<p>` inside `<svg>` breaks out to HTML).
			{`<html><head></head><body><svg><g></g></svg><p>x</p></body></html>`, `<html><head></head><body><svg><g></g><p>x</p></svg></body></html>`, .Html},
			// MathML `<mglyph>` inside `<mi>` stays in MathML, not HTML.
			{`<html><head></head><body><math><mi><mglyph></mglyph></mi></math></body></html>`, `<html><head></head><body><math><mi><mglyph></mglyph></mi></math></body></html>`, .Html},
			// Self-closing SVG tag vs non-self-closing.
			{`<html><head></head><body><svg><g><circle></circle></g></svg></body></html>`, `<html><head></head><body><svg><g/><circle></circle></svg></body></html>`, .Html},
			// Script HTML comment-like escape.
			{`<html><head></head><body><script><!--a</script>--></script></body></html>`, `<html><head></head><body><script><!--a</script>--></script></body></html>`, .Html},
			// Character reference whitespace `&#32;` inside `.Object`.
			{`<html><head></head><body><div><p>a</p></div></body></html>`, `<html><head></head><body><div>&#32;<p>a</p></div></body></html>`, .Html},
			// Whitespace in After_Body / After_After_Body when `<body>` is `.Object` ending in `#text`.
			{`<html><head></head><body><p>a</p>hi</body></html>`, "<html><head></head><body><p>a</p>hi</body>\n</html>", .Html},
			{`<html><head></head><body><p>a</p>hi</body></html>`, "<html><head></head><body><p>a</p>hi</body></html>\n", .Html},
			{`<html><head></head><body><p>a</p>hi</body></html>`, `<html><head></head><body><p>a</p>hi</body> </html>`, .Html},
			// Non-newline whitespace before or between `.Comment_Inline` followed by `#text`.
			{`<html><head></head><body><div><p>a</p><!-- c -->hi</div></body></html>`, `<html><head></head><body><div><p>a</p> <!-- c -->hi</div></body></html>`, .Html},
			{`<html><head></head><body><div><p>a</p><!-- c1 --><!-- c2 -->hi</div></body></html>`, `<html><head></head><body><div><p>a</p><!-- c1 --> <!-- c2 -->hi</div></body></html>`, .Html},
		}
		for pr in probes {
			doc, berr := html.build(transmute([]u8)pr.orig, pr.spec, {}, context.temp_allocator)
			if berr != nil { continue }
			check_no_false_positive(t, "adversarial_probe", transmute([]u8)pr.cand, &doc, pr.spec)
		}

		// 4. Synthetic-document soundness probes (missing `<body>`, lowercase SVG mixed-case key, out-of-range root).
		{
			// `<html><head></head></html>` vs synthetic doc without `body` must NOT pass fast_verify.
			no_body_src := transmute([]u8)string(`htmlhead`)
			no_body_nodes := [?]tape.Node {
				{kind = .Object, role = .Value, n = 5, spelling = 1},
				{lo = 0, n = 4, kind = .String, role = .Key},
				{kind = .Object, role = .Value, n = 3, spelling = 1},
				{lo = 4, n = 4, kind = .String, role = .Key},
				{kind = .Null, role = .Value},
			}
			no_body_facts := [?]tape.Fact{{node = 2, kind = .Namespace, spelling = 0}}
			no_body_doc := tape.Document{src = no_body_src, nodes = no_body_nodes[:], facts = no_body_facts[:], present = {.Namespace}, format = html.as(.Html)}
			testing.expect(t, !html.internal_fast_verify(transmute([]u8)string(`<html><head></head></html>`), &no_body_doc, html.ROOT, .Html))

			// Out-of-range `orig_root` / empty `orig_doc` must safely return false without OOB.
			empty_doc := tape.Document{format = html.as(.Html)}
			testing.expect(t, !html.internal_fast_verify(transmute([]u8)string(`<html><head></head><body></body></html>`), &empty_doc, html.ROOT, .Html))
			testing.expect(t, !html.internal_fast_verify(transmute([]u8)string(`<html><head></head><body></body></html>`), &no_body_doc, 99, .Html))
		}
	}
}

@(test)
html_write_bounded_memory_and_oom_sweep :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// 1. Large 2,500-row table write must not materialize a second document tape during verification.
	b: strings.Builder
	strings.builder_init(&b, context.temp_allocator)
	strings.write_string(&b, `<!DOCTYPE html><html lang="en"><head><title>Table</title></head><body><main><table id="t"><tbody>`)
	for i in 0 ..< 2500 {
		strings.write_string(&b, `<tr class="r"><td>row-`)
		strings.write_int(&b, i)
		strings.write_string(&b, `</td><td>alpha</td><td>beta</td><td>200</td></tr>`)
	}
	strings.write_string(&b, `</tbody></table></main></body></html>`)
	src := transmute([]u8)strings.to_string(b)

	doc, derr := html.build(src, .Html, {}, context.temp_allocator)
	testing.expect_value(t, derr, nil)

	for pretty in ([2]bool{false, true}) {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, runtime.heap_allocator())
		defer mem.tracking_allocator_destroy(&track)
		talloc := mem.tracking_allocator(&track)

		opts := html.Write_Options{indent = 2} if pretty else html.Write_Options{}
		out, dropped, werr := html.write(&doc, .Html, opts, talloc)
		testing.expect_value(t, werr, nil)
		testing.expect_value(t, dropped, tape.Facts{})
		out_len := len(out)
		delete(out, talloc)
		testing.expect_value(t, len(track.allocation_map), 0)
		testing.expect_value(t, len(track.bad_free_array), 0)
		// Peak memory during compact buffer write should stay well below `out_len + 2nd tape`:
		// `doc.nodes` alone is ~25,000 * 16 = 400 KiB + facts; streaming verify keeps extra peak tiny.
		if !pretty {
			testing.expectf(t, track.peak_memory_allocated < i64(out_len) + 512 << 10, "compact peak=%d out_len=%d", track.peak_memory_allocated, out_len)
		}
	}

	// 2. OOM sweep on both `write` and `write_to` (compact & pretty) verifies zero leaks on any allocation failure.
	oom_src := `<!DOCTYPE html><!-- h -->` + "\n\n" + `<html lang="en"><head><title>T &amp; S</title></head><body><!-- a --><p id="1">x<!-- m -->y</p><!-- i --><table><tbody><tr><td>1</td><td>2</td></tr></tbody></table><svg viewBox="0 0 1 1"><circle r="1"></circle></svg><!-- f --></body></html>`
	oom_doc, oerr := html.build(transmute([]u8)oom_src, .Html, {}, context.temp_allocator)
	testing.expect_value(t, oerr, nil)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, runtime.heap_allocator())
	defer mem.tracking_allocator_destroy(&track)
	talloc := mem.tracking_allocator(&track)

	for pretty in ([2]bool{false, true}) {
		opts := html.Write_Options{indent = 2} if pretty else html.Write_Options{}
		for k in 0 ..< 80 {
			fail := testkit.Failing{backing = talloc, fail_at = k}
			out, _, err := html.write(&oom_doc, .Html, opts, testkit.failing_allocator(&fail))
			if err == nil {
				delete(out, talloc)
				testing.expect_value(t, len(track.allocation_map), 0)
				testing.expect_value(t, len(track.bad_free_array), 0)
				if !fail.failed { break }
				continue
			}
			testing.expect_value(t, err, html.Write_Error(runtime.Allocator_Error.Out_Of_Memory))
			testing.expect_value(t, len(track.allocation_map), 0)
			testing.expect_value(t, len(track.bad_free_array), 0)
		}
		for k in 0 ..< 80 {
			fail := testkit.Failing{backing = talloc, fail_at = k}
			sink: strings.Builder
			strings.builder_init(&sink, context.temp_allocator)
			_, err := html.write_to(strings.to_writer(&sink), &oom_doc, .Html, opts, testkit.failing_allocator(&fail))
			if err == nil {
				testing.expect_value(t, len(track.allocation_map), 0)
				testing.expect_value(t, len(track.bad_free_array), 0)
				if !fail.failed { break }
				continue
			}
			testing.expect_value(t, err, html.Write_Error(runtime.Allocator_Error.Out_Of_Memory))
			testing.expect_value(t, len(track.allocation_map), 0)
			testing.expect_value(t, len(track.bad_free_array), 0)
		}
	}
}

@(test)
random_html_write_pretty_and_sink_roundtrip :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	state := rand.create(0x51a7_4071)
	context.random_generator = rand.default_random_generator(&state)
	tags := [?]string{"div", "section", "ul", "li", "p", "span", "b", "pre"}
	texts := [?]string{"hi", "a&amp;b", "x&apos;y", "1 &lt; 2", "café", "  mid  "}

	emit_rand :: proc(b: ^strings.Builder, tags: []string, texts: []string, depth: int) {
		tag := tags[rand.int_max(len(tags))]
		strings.write_byte(b, '<')
		strings.write_string(b, tag)
		if rand.int_max(2) == 0 {
			strings.write_string(b, ` class="c"`)
		}
		if rand.int_max(3) == 0 {
			strings.write_string(b, ` data-k="1&amp;2"`)
		}
		strings.write_byte(b, '>')
		if tag == "pre" || depth <= 0 || rand.int_max(3) == 0 {
			if rand.int_max(3) > 0 {
				strings.write_string(b, texts[rand.int_max(len(texts))])
			}
			if rand.int_max(4) == 0 {
				strings.write_string(b, "<!-- lf -->")
			}
		} else {
			n := rand.int_max(4)
			for _ in 0 ..< n {
				switch rand.int_max(5) {
				case 0:
					strings.write_string(b, "<!-- c -->")
				case 1:
					if tag != "p" && tag != "ul" {
						emit_rand(b, tags, texts, depth - 1)
					} else {
						strings.write_string(b, "<span>s</span>")
					}
				case 2:
					strings.write_string(b, texts[rand.int_max(len(texts))])
				case 3:
					strings.write_string(b, "<span>")
					strings.write_string(b, texts[rand.int_max(len(texts))])
					strings.write_string(b, "</span>")
				case 4:
					if rand.int_max(2) == 0 {
						strings.write_string(b, "\n<!-- blk -->")
					}
				}
			}
		}
		strings.write_string(b, "</")
		strings.write_string(b, tag)
		strings.write_byte(b, '>')
	}

	opt_sets := [?]html.Write_Options{{}, {indent = 2}, {tab = true}, {indent = 2, ascii = true}}
	for round in 0 ..< 120 {
		if round % 32 == 31 { free_all(context.temp_allocator) }
		b := strings.builder_make(context.temp_allocator)
		if rand.int_max(2) == 0 { strings.write_string(&b, "<!DOCTYPE html>") }
		if rand.int_max(3) == 0 { strings.write_string(&b, "<!-- lead -->\n\n") }
		strings.write_string(&b, "<html><head><title>R</title></head><body>")
		if rand.int_max(4) > 0 {
			for _ in 0 ..< 1 + rand.int_max(3) {
				emit_rand(&b, tags[:], texts[:], 2)
			}
		}
		strings.write_string(&b, "</body></html>")
		if rand.int_max(3) == 0 { strings.write_string(&b, "<!-- end -->") }
		src := transmute([]u8)strings.to_string(b)

		doc, berr := html.build(src, .Html, {}, context.temp_allocator)
		testing.expect_value(t, berr, nil)
		if berr != nil { continue }
		want := markup_shape_no_doctype(&doc)
		for opts in opt_sets {
			out, dropped, werr := html.write(&doc, .Html, opts, context.temp_allocator)
			testing.expectf(t, werr == nil, "round %d opts=%v err=%v src=%q", round, opts, werr, string(src))
			if werr != nil { continue }
			sink: strings.Builder
			strings.builder_init(&sink, context.temp_allocator)
			sdrop, serr := html.write_to(strings.to_writer(&sink), &doc, .Html, opts, context.temp_allocator)
			testing.expectf(t, serr == nil && sdrop == dropped && strings.to_string(sink) == string(out), "round %d sink mismatch", round)
			if dropped == {} {
				rebuilt, rerr := html.build(out, .Html, {}, context.temp_allocator)
				testing.expect_value(t, rerr, nil)
				if rerr == nil {
					testing.expectf(t, markup_shape_no_doctype(&rebuilt) == want, "round %d opts=%v shape mismatch\nsrc=%q\nout=%q", round, opts, string(src), string(out))
				}
			}
		}
	}
}

@(test)
write_full_document_doctype_and_materialized_attrs :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// A full document written as `.Html` carries a canonical doctype it did not parse with;
	// the same document written as `.Fragment` does not gain one.
	doc, err := html.build(transmute([]u8)string("<p>x</p>"), .Html, {}, context.temp_allocator)
	testing.expect_value(t, err, nil)
	full, _, werr := html.write(&doc, .Html, {}, context.temp_allocator)
	testing.expect_value(t, werr, nil)
	testing.expect_value(t, string(full), "<!DOCTYPE html><html><head></head><body><p>x</p></body></html>")
	testing.expect_value(t, html.validate(full, .Html), nil)
	frag, _, ferr := html.write(&doc, .Fragment, {}, context.temp_allocator)
	testing.expect_value(t, ferr, nil)
	testing.expect_value(t, string(frag), "<html><head></head><body><p>x</p></body></html>")

	// Materialized `@attr` members (including attribute-only void siblings under one array)
	// spell back with every attribute preserved and validate as a full document.
	mdoc, merr := html.build(transmute([]u8)string(`<html><head><meta charset="utf-8"><meta name="x" content="y"></head><body><p class="a">1</p><img src="i.png"></body></html>`), .Html, {}, context.temp_allocator)
	testing.expect_value(t, merr, nil)
	testing.expect_value(t, write.materialize_attrs(&mdoc, context.temp_allocator), nil)
	mout, _, mwerr := html.write(&mdoc, .Html, {indent = 2}, context.temp_allocator)
	testing.expect_value(t, mwerr, nil)
	testing.expect_value(t, string(mout), "<!DOCTYPE html>\n<html>\n  <head>\n    <meta charset=\"utf-8\">\n    <meta name=\"x\" content=\"y\">\n  </head>\n  <body>\n    <p class=\"a\">1</p>\n    <img src=\"i.png\">\n  </body>\n</html>")
	testing.expect_value(t, html.validate(mout, .Html), nil)

	// Fragment and non-`html` root documents written as `.Html` synthesize `<!DOCTYPE html>` without inserting `\n\n` after comments.
	{
		fdoc, ferr2 := html.build(transmute([]u8)string("<!-- lead --><p>x</p>"), .Fragment, {}, context.temp_allocator)
		testing.expect_value(t, ferr2, nil)
		fout, _, fwerr := html.write(&fdoc, .Html, {}, context.temp_allocator)
		testing.expect_value(t, fwerr, nil)
		testing.expect_value(t, string(fout), "<!DOCTYPE html><!-- lead --><p>x</p>")
		testing.expect_value(t, html.validate(fout, .Html), nil)

		jdoc, jerr := json.build(transmute([]u8)string(`{"p":"x"}`), .Json, {}, context.temp_allocator)
		testing.expect_value(t, jerr, nil)
		jout, _, jwerr := html.write(&jdoc, .Html, {}, context.temp_allocator)
		testing.expect_value(t, jwerr, nil)
		testing.expect_value(t, string(jout), "<!DOCTYPE html><p>x</p>")
		testing.expect_value(t, html.validate(jout, .Html), nil)
	}

	// Tabular rows opened as child elements (`TABLES == true`) must not walk cells as alternating key/value pairs.
	{
		ddoc, derr := dsv.build(transmute([]u8)string("p\nhello\n"), .Csv, {}, context.temp_allocator)
		testing.expect_value(t, derr, nil)
		tab_ext := ddoc.ext.format.(tape.Tabular_Ext)
		wsrc := strings.concatenate({string(ddoc.src), "div"}, context.temp_allocator)
		wnodes := make([]tape.Node, 2 + len(ddoc.nodes), context.temp_allocator)
		wnodes[0] = tape.Node{kind = .Object, role = .Value, n = u32(len(wnodes)), spelling = 1}
		wnodes[1] = tape.Node{kind = .String, role = .Key, lo = u64(len(ddoc.src)), n = 3, spelling = tape.SPELLING_ASCII}
		copy(wnodes[2:], ddoc.nodes)
		wtables := make([]tape.Table, len(tab_ext.tables), context.temp_allocator)
		copy(wtables, tab_ext.tables)
		for &tb in wtables {
			tb.node += 2
			tb.first_row += 2
		}
		wext := tape.Doc_Ext{
			format = tape.Tabular_Ext{
				tables  = wtables,
				keys    = tab_ext.keys,
				slots   = tab_ext.slots,
				dups    = tab_ext.dups,
				options = tab_ext.options,
			},
		}
		wdoc := tape.Document{
			src    = transmute([]u8)wsrc,
			nodes  = wnodes,
			format = ddoc.format,
			ext    = &wext,
		}
		wout, _, wwerr := html.write(&wdoc, .Fragment, {}, context.temp_allocator)
		testing.expect_value(t, wwerr, nil)
		testing.expect_value(t, string(wout), "<div><p>hello</p></div>")
	}
}
