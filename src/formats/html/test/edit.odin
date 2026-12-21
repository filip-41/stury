// Byte-preserving HTML5 editing via Overlay + `html.commit` / `html.commit_document`:
// capitalized attribute preservation, void elements, rawtext, read-on whitespace, constructed/split refusals, reorders, and fuzzing.
package html_tests

import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:testing"
import "stury:formats/html"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:testkit"

@(private)
Edit_Callback :: #type proc(ov: ^html.Overlay, doc: ^tape.Document) -> html.Edit_Error

@(private)
edited :: proc(src: string, fn: Edit_Callback, spec := html.Spec.Fragment, opts := html.Edit_Options{}, build_opts := html.Options{}) -> (out_str: string, err: html.Edit_Error) {
	alloc := runtime.heap_allocator()
	doc, berr := html.build(transmute([]u8)src, spec, build_opts, alloc)
	if berr != nil {
		switch e in berr {
		case tape.Fault:              return "", e
		case tape.Exceeded:           return "", e
		case tape.Bad_Option:         return "", e
		case tape.Piece_Gap:          return "", edit.refuse(.No_Document, "piece gap")
		case runtime.Allocator_Error: return "", e
		}
		return "", edit.refuse(.No_Document, "build error")
	}
	defer tape.destroy(&doc)
	ov: html.Overlay
	html.edit_init(&ov, &doc, alloc) or_return
	defer html.edit_destroy(&ov)
	if fn != nil {
		fn(&ov, &doc) or_return
	}
	res := html.commit(&ov, nil, opts, alloc) or_return
	defer edit.destroy_commit_result(&res)
	return strings.clone(string(res.bytes), context.temp_allocator), nil
}

@(private = "file")
HTML_FRAG_OPS :: testkit.Edit_Ops{
	build = proc(_: rawptr, src: []u8, a: runtime.Allocator) -> (tape.Document, tape.Error) {
		return html.build(src, .Fragment, {}, a)
	},
	commit = proc(_: rawptr, ov: ^edit.Overlay, opts: edit.Options, a: runtime.Allocator) -> (edit.Commit_Result, edit.Error) {
		return html.commit(ov, .Fragment, opts, a)
	},
}

@(private = "file")
expect_edited :: proc(t: ^testing.T, src, want: string, fn: Edit_Callback, spec := html.Spec.Fragment, opts := html.Edit_Options{}, loc := #caller_location) {
	out, err := edited(src, fn, spec, opts)
	testing.expect_value(t, err, nil, loc = loc)
	testing.expect_value(t, out, want, loc = loc)
}

@(private = "file")
expect_edited_refusal :: proc(t: ^testing.T, src: string, kind: edit.Refusal_Kind, fn: Edit_Callback, spec := html.Spec.Fragment, opts := html.Edit_Options{}, loc := #caller_location) {
	_, err := edited(src, fn, spec, opts)
	expect_refusal(t, err, kind, loc)
}

@(private)
at_node :: proc(doc: ^tape.Document, path: ..string) -> tape.Node_Index {
	node, _ := testkit.member_at(doc, path, .First)
	return node
}

@(private)
expect_refusal :: proc(t: ^testing.T, err: html.Edit_Error, kind: edit.Refusal_Kind, loc := #caller_location) {
	r, ok := err.(edit.Refusal)
	testing.expectf(t, ok && r.kind == kind, "got %v, want Refusal.%v", err, kind, loc = loc)
}

@(private)
SRC :: "<div id=a>\n  <p class=x>t</p>\n  <br>\n  <script>run()</script>\n</div>"

@(test)
set_writes_content_and_keeps_tags :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	expect_edited(t, SRC, "<div id=a>\n  <p class=x>new &amp; <b>more</b></p>\n  <br>\n  <script>if (a < b && c) go()</script>\n</div>", proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
		hp := edit.handle_for_base(ov, at_node(d, "div", "p")) or_return
		edit.set(ov, hp, edit.Edit_Value{kind = .Raw, text = "new &amp; <b>more</b>"}) or_return
		hs := edit.handle_for_base(ov, at_node(d, "div", "script")) or_return
		return edit.set(ov, hs, edit.val_string("if (a < b && c) go()"))
	})
}

@(test)
set_escapes_string_and_writes_object_as_elements :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	expect_edited(t, SRC, "<div id=a>\n  <p class=x>a&lt;b &amp; c</p>\n  <br>\n  <script>run()</script>\n</div>", proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
		hp := edit.handle_for_base(ov, at_node(d, "div", "p")) or_return
		return edit.set(ov, hp, edit.val_string("a<b & c"))
	})
	expect_edited(t, SRC, "<div id=a><i>1</i><q></q>t<s>true</s><s>u</s><hr></div>", proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
		hd := edit.handle_for_base(ov, at_node(d, "div")) or_return
		hi := edit.new_node(ov, edit.val_int(1)) or_return
		hq := edit.new_node(ov, edit.val_null()) or_return
		ht := edit.new_node(ov, edit.val_string("t")) or_return
		s0 := edit.new_node(ov, edit.val_bool(true)) or_return
		s1 := edit.new_node(ov, edit.val_string("u")) or_return
		hs := edit.new_node(ov, edit.val_array({s0, s1})) or_return
		hhr := edit.new_node(ov, edit.val_null()) or_return
		entries := [?]edit.Object_Entry{{key = "i", value = hi}, {key = "q", value = hq}, {key = "#text", value = ht}, {key = "s", value = hs}, {key = "hr", value = hhr}}
		return edit.set(ov, hd, edit.val_object(entries[:]))
	})
	expect_edited(t, "<pre>\n\nx</pre><textarea></textarea>", "<pre>\n\ny</pre><textarea>&lt;b&gt;</textarea>", proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
		hpre := edit.handle_for_base(ov, at_node(d, "pre")) or_return
		edit.set(ov, hpre, edit.val_string("\ny")) or_return
		htxa := edit.handle_for_base(ov, at_node(d, "textarea")) or_return
		return edit.set(ov, htxa, edit.val_string("<b>"))
	})
}

@(test)
an_object_reads_back_in_its_element :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	TABLE :: "<table><tr><td>1</td></tr></table>"

	// Valid `<tbody><tr><td>2</td></tr></tbody>` inside `<table>`, insert sibling `<tr>`, refuse direct `<tr>`.
	expect_edited(t, TABLE, "<table><tbody><tr><td>2</td></tr></tbody></table>", proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
		htbl := edit.handle_for_base(ov, at_node(d, "table")) or_return
		htd := edit.new_node(ov, edit.val_int(2)) or_return
		htr := edit.new_node(ov, edit.val_object({{key = "td", value = htd}})) or_return
		htb := edit.new_node(ov, edit.val_object({{key = "tr", value = htr}})) or_return
		return edit.set(ov, htbl, edit.val_object({{key = "tbody", value = htb}}))
	})
	expect_edited(t, TABLE, "<table><tr><td>1</td></tr><tr><td>5</td></tr></table>", proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
		htb := edit.handle_for_base(ov, at_node(d, "table", "tbody")) or_return
		htd := edit.new_node(ov, edit.val_int(5)) or_return
		_, ierr := edit.insert_member(ov, htb, 1, "tr", edit.val_object({{key = "td", value = htd}}))
		return ierr
	})
	expect_edited_refusal(t, TABLE, .Unspellable_Value, proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
		htbl := edit.handle_for_base(ov, at_node(d, "table")) or_return
		htd := edit.new_node(ov, edit.val_int(2)) or_return
		htr := edit.new_node(ov, edit.val_object({{key = "td", value = htd}})) or_return
		return edit.set(ov, htbl, edit.val_object({{key = "tr", value = htr}}))
	})
}

@(test)
set_array_text_base_ref_and_document :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	expect_edited(t, SRC, "<div id=a>\n  <p>1</p>\n  <p></p>\n  <p><i>2</i></p>\n  <br>\n  <script>run()</script>\n</div>", proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
		hp := edit.handle_for_base(ov, at_node(d, "div", "p")) or_return
		e0 := edit.new_node(ov, edit.val_int(1)) or_return
		e1 := edit.new_node(ov, edit.val_null()) or_return
		hi := edit.new_node(ov, edit.val_int(2)) or_return
		e2 := edit.new_node(ov, edit.val_object({{key = "i", value = hi}})) or_return
		return edit.set(ov, hp, edit.val_array({e0, e1, e2}))
	})
	expect_edited(t, "<div><a></a> hi <b></b></div>", "<div><a></a>1 &lt; 2<b></b></div>", proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
		ht := edit.handle_for_base(ov, at_node(d, "div", "#text")) or_return
		return edit.set(ov, ht, edit.val_string("1 < 2"))
	})
	expect_edited_refusal(t, "<div><a></a> hi <b></b></div>", .Text_Markup, proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
		ht := edit.handle_for_base(ov, at_node(d, "div", "#text")) or_return
		hc := edit.new_node(ov, edit.val_int(1)) or_return
		return edit.set(ov, ht, edit.val_object({{key = "c", value = hc}}))
	})
	// Move nodes via `val_base_ref`: `<script>` rawtext moved into `<p>` gets escaped cleanly!
	expect_edited(t, "<div><section><p>1</p></section><span>2</span><script>a<b</script></div>", "<div><section><p>a&lt;b</p></section><span><p>1</p></span><script>a<b</script></div>", proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
		hspan := edit.handle_for_base(ov, at_node(d, "div", "span")) or_return
		edit.set(ov, hspan, edit.val_base_ref(at_node(d, "div", "section"))) or_return
		hp := edit.handle_for_base(ov, at_node(d, "div", "section", "p")) or_return
		return edit.set(ov, hp, edit.val_base_ref(at_node(d, "div", "script")))
	})
	// Full document preserves DOCTYPE, attributes, and indentation.
	expect_edited(
		t,
		"<!DOCTYPE html>\n<html lang=en><head><title>T</title></head>\n<body>\n<p>x</p>\n</body></html>\n",
		"<!DOCTYPE html>\n<html lang=en><head><title>A &amp; B</title></head>\n<body>\n<p>x</p>\n<p>y</p>\n</body></html>\n",
		proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
			ht := edit.handle_for_base(ov, at_node(d, "html", "head", "title")) or_return
			edit.set(ov, ht, edit.val_string("A & B")) or_return
			hb := edit.handle_for_base(ov, at_node(d, "html", "body")) or_return
			_, ierr := edit.insert_member(ov, hb, 1, "p", edit.val_string("y"))
			return ierr
		},
		.Html,
	)
}

@(test)
read_on_whitespace_past_ignored_tags :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	p := []tape.Step{tape.Name("html"), tape.Name("body"), tape.Name("p")}
	option := []tape.Step{tape.Name("html"), tape.Name("body"), tape.Name("select"), tape.Name("option")}
	ul := []tape.Step{tape.Name("html"), tape.Name("body"), tape.Name("ul")}
	li := []tape.Step{tape.Name("html"), tape.Name("body"), tape.Name("ul"), tape.Name("li")}
	td := []tape.Step{tape.Name("html"), tape.Name("body"), tape.Name("table"), tape.Name("tbody"), tape.Name("tr"), tape.Name("td")}
	cases := [?]struct {
		steps:            []tape.Step,
		src, value, want: string,
	} {
		{p, "<p>a</body></html>\n", "A\n", "<p>A</body></html>\n"},
		{p, "<p>a</body></html>\n", "X", "<p>X</body></html>"},
		{p, "<p>a</body> </html>\n", "X \n", "<p>X</body> </html>\n"},
		{option, "<select><option>ab</body> <!--c-->", "Z", "<select><option>Z</body><!--c-->"},
		{option, "<select><option>ab</body> <!--c-->", "Z ", "<select><option>Z</body> <!--c-->"},
		{ul, "<ul><li><b>ab</li></td>\n", "Z", "<ul>Z</td>"},
		{ul, "<ul><li><b>ab</li></td>\n", "Z\n", "<ul>Z</td>\n"},
		{li, "<ul><li><select><option>b</ul>\n</html>", "Z\n", "<ul><li>Z\n</ul></html>"},
		{td, "<table><tr><td>ba</div>\n</span></td>", "Z", "<table><tr><td>Z</div></span></td>"},
	}
	for c in cases {
		doc, err := html.build(transmute([]u8)c.src, .Html, {}, context.temp_allocator)
		ov: html.Overlay
		testing.expect(t, err == nil && html.edit_init(&ov, &doc, context.temp_allocator) == nil)
		_, serr := edit.set_path(&ov, c.steps, edit.val_string(c.value))
		res, cerr := html.commit(&ov, nil, {}, context.temp_allocator)
		testing.expect(t, serr == nil && cerr == nil && string(res.bytes) == c.want)
		dem, _ := tape.demand_of({c.steps}, allocator = context.temp_allocator)
		read_doc, rerr := html.scan(res.bytes, &dem, .Html, {}, {}, context.temp_allocator)
		ans_node, pres, has := tape.answer({&read_doc, nil}, 0, 0)
		testing.expectf(t, rerr == nil && has && pres == .Found && testkit.scalar_text(&read_doc, ans_node) == c.value, "%q reads back other than %q", string(res.bytes), c.value)
	}
}

@(test)
an_edit_replaces_bytes_of_its_element_alone :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	Shape :: struct {
		open, close: string,
		inner:       int,
	}
	SHAPES :: [?]Shape{{"<p>", "</p>", -1}, {"<div>", "</div>", 0}, {"<ul>", "</ul>", 3}, {"<li>", "</li>", 0}, {"<table>", "</table>", 5}, {"<tr>", "</tr>", 6}, {"<td>", "</td>", 0}, {"<select>", "</select>", 8}, {"<option>", "</option>", -1}, {"<b>", "</b>", -1}, {"<svg>", "</svg>", 11}, {"<g>", "</g>", -1}}
	OPENERS :: [?]int{0, 1, 2, 4, 7, 9, 10}
	EDITED :: [?]string{"p", "div", "ul", "li", "td", "select", "option", "b", "svg", "g"}
	TAILS :: [?]string{"</body>", "</html>", "</div>", "</span>", "</td>", "\n", " ", "<!--c-->"}
	Gen :: struct {
		b:     strings.Builder,
		state: u64,
	}
	pick :: proc(g: ^Gen, n: int) -> int {
		g.state ~= g.state << 13; g.state ~= g.state >> 7; g.state ~= g.state << 17
		return int(g.state % u64(n))
	}
	grow :: proc(g: ^Gen, shp, depth: int) {
		shapes, openers := SHAPES, OPENERS
		s := shapes[shp]
		strings.write_string(&g.b, s.open)
		for _ in 0 ..< 1 + pick(g, 2) {
			if s.inner < 0 || depth >= 3 { strings.write_string(&g.b, "a" if pick(g, 2) == 0 else "b"); continue }
			grow(g, openers[pick(g, len(openers))] if s.inner == 0 else s.inner, depth + 1)
		}
		if pick(g, 2) == 0 { strings.write_string(&g.b, s.close) }
	}
	names :: proc(doc: ^tape.Document, v: tape.Node_Index, into: ^[dynamic]string) {
		if doc.nodes[v].kind != .Object { return }
		r := reader(doc)
		c, _, _ := tape.children(r, v, context.temp_allocator)
		for {
			kn, child_v, p := tape.next_child(r, &c, .Group)
			if p != .Found { break }
			append(into, testkit.scalar_text(doc, kn)); names(doc, child_v, into)
		}
	}
	members :: proc(doc: ^tape.Document, v: tape.Node_Index, into: ^[dynamic]tape.Node_Index) {
		if doc.nodes[v].kind != .Object { return }
		r := reader(doc)
		c, _, _ := tape.children(r, v, context.temp_allocator)
		for {
			kn, child_v, p := tape.next_child(r, &c, .Group)
			if p != .Found { break }
			if testkit.scalar_text(doc, kn) != tape.TEXT_KEY { append(into, child_v) }
			members(doc, child_v, into)
		}
	}
	index_path :: proc(doc: ^tape.Document, from, target: tape.Node_Index, into: ^[dynamic]int) -> bool {
		if from == target {
			return true
		}
		if doc.nodes[from].kind != .Object {
			return false
		}
		r := reader(doc)
		c, _, _ := tape.children(r, from, context.temp_allocator)
		idx := 0
		for {
			_, child_v, p := tape.next_child(r, &c, .Group)
			if p != .Found {
				break
			}
			append(into, idx)
			if index_path(doc, child_v, target, into) {
				return true
			}
			pop(into)
			idx += 1
		}
		return false
	}
	follow :: proc(doc: ^tape.Document, idxs: []int) -> tape.Node_Index {
		n := tape.ROOT
		r := reader(doc)
		for idx in idxs {
			c, _, _ := tape.children(r, n, context.temp_allocator)
			for _ in 0 ..< idx {
				_, _, _ = tape.next_child(r, &c, .Group)
			}
			_, n, _ = tape.next_child(r, &c, .Group)
		}
		return n
	}

	g := Gen{state = 0x9e3779b97f4a7c15}
	edits: [len(EDITED)][2]int
	for _ in 0 ..< 60 {
		free_all(context.temp_allocator)
		g.b = strings.builder_make(context.temp_allocator)
		strings.write_string(&g.b, "<html><body>")
		openers := OPENERS
		grow(&g, openers[pick(&g, len(openers))], 0)
		for _ in 0 ..< pick(&g, 5) {
			tails := TAILS
			strings.write_string(&g.b, tails[pick(&g, len(tails))])
		}
		src := strings.to_string(g.b)
		doc, err := html.build(transmute([]u8)src, .Html, {}, context.temp_allocator)
		testing.expect_value(t, err, nil)
		elements := make([dynamic]tape.Node_Index, context.temp_allocator)
		members(&doc, tape.ROOT, &elements)
		for v in elements {
			key := testkit.scalar_text(&doc, v - 1)
			if key == "html" || key == "body" || key == "head" {
				continue
			}
			idxs := make([dynamic]int, context.temp_allocator)
			index_path(&doc, tape.ROOT, v, &idxs)
			for value in ([?]string{"Z\n", "Z"}) {
				ov: html.Overlay
				testing.expect_value(t, html.edit_init(&ov, &doc, context.temp_allocator), nil)
				hv, herr := edit.handle_for_base(&ov, v)
				if herr != nil || edit.set(&ov, hv, edit.val_string(value)) != nil {
					html.edit_destroy(&ov)
					continue
				}
				res, cerr := html.commit(&ov, nil, {}, context.temp_allocator)
				html.edit_destroy(&ov)
				if cerr != nil {
					continue
				}
				out := res.bytes
				for nm, n_idx in EDITED {
					if key == nm {
						edits[n_idx][0 if value == "Z" else 1] += 1
					}
				}
				read_doc, rerr := html.build(out, .Html, {}, context.temp_allocator)
				testing.expect_value(t, rerr, nil)
				testing.expectf(t, testkit.scalar_text(&read_doc, follow(&read_doc, idxs[:])) == value, "%q: setting %s to %q reads back other in %q", src, key, value, string(out))
				if value != "Z" {
					continue
				}
				p, q := 0, 0
				for p < len(src) && p < len(out) && src[p] == out[p] {
					p += 1
				}
				for q < len(src) - p && q < len(out) - p && src[len(src) - 1 - q] == out[len(out) - 1 - q] {
					q += 1
				}
				if rest := src[len(src) - q:]; strings.has_prefix(rest, "</") && strings.has_prefix(rest[2:], key) {
					continue
				}
				i, j := len(src), len(out)
				for i > p && j > p {
					if src[i - 1] == out[j - 1] {
						i, j = i - 1, j - 1
					} else if src[i - 1] == ' ' || src[i - 1] == '\n' {
						i -= 1
					} else {
						break
					}
				}
				inside := make([dynamic]string, context.temp_allocator)
				append(&inside, key)
				names(&doc, v, &inside)
				region := strings.trim_right(src[p:i], " \n")
				last := strings.last_index(region, "</")
				if last < 0 || !strings.has_suffix(region, ">") || strings.contains(region[last:len(region) - 1], ">") {
					continue
				}
				nm := region[last + 2:len(region) - 1]
				testing.expectf(t, slice.contains(inside[:], nm), "%q: setting %s replaced </%s> in %q", src, key, nm, src[p:i])
			}
		}
	}
	for nm, n_idx in EDITED {
		testing.expectf(t, edits[n_idx][0] > 0 && edits[n_idx][1] > 0, "no set of %s committed with both values: %v", nm, edits[n_idx])
	}
}

@(test)
edits_repeated_names_attrs_renames_and_reorders :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// Reach 2nd `<b>`, 2nd `#text`, and insert `<b>` at index 4.
	MIX :: "<div>hello <b k=1>bold</b> tail<b>x</b><i>y</i></div>"
	expect_edited(t, MIX, "<div>hello <b k=1>bold</b> tail<b>y</b><i>y</i></div>", proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
		b1, _ := nth_member(d, at_node(d, "div"), "b", 1)
		hb1 := edit.handle_for_base(ov, b1) or_return
		return edit.set(ov, hb1, edit.val_string("y"))
	})
	expect_edited(t, MIX, "<div>hello <b k=1>bold</b> T<b>x</b><i>y</i></div>", proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
		t1, _ := nth_member(d, at_node(d, "div"), "#text", 1)
		ht1 := edit.handle_for_base(ov, t1) or_return
		return edit.set(ov, ht1, edit.val_string(" T"))
	})
	expect_edited(t, MIX, "<div>hello <b k=1>bold</b> tail<b>x</b><b>n</b><i>y</i></div>", proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
		hdiv := edit.handle_for_base(ov, at_node(d, "div")) or_return
		_, ierr := edit.insert_member(ov, hdiv, 4, "b", edit.val_string("n"))
		return ierr
	})

	// Rename respells tags & refuses non-lowercase HTML name.
	expect_edited(t, "<DIV><P>1</P><li>2</div>", "<section><h1>1</h1><dd>2</section>", proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
		hdiv := edit.handle_for_base(ov, at_node(d, "div")) or_return
		edit.rename_member(ov, hdiv, "p", "h1") or_return
		edit.rename_member(ov, hdiv, "li", "dd") or_return
		hroot := edit.ensure_root(ov) or_return
		return edit.rename_member(ov, hroot, "div", "section")
	})
	expect_edited_refusal(t, "<div></div>", .Bad_Name, proc(ov: ^html.Overlay, _: ^tape.Document) -> html.Edit_Error {
		hroot := edit.ensure_root(ov) or_return
		return edit.rename_member(ov, hroot, "div", "Section")
	})

	// Capitalized existing attribute `<div K=1>` keeps its capital `K=2`, while NEW uppercase attr `M=1` is refused!
	expect_edited(t, "<div K=1></div>", "<div K=2></div>", proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
		hdiv := edit.handle_for_base(ov, at_node(d, "div")) or_return
		return edit.set_fact(ov, hdiv, .Attribute, {"2"}, "K")
	})
	expect_edited_refusal(t, "<div K=1></div>", .Bad_Name, proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
		hdiv := edit.handle_for_base(ov, at_node(d, "div")) or_return
		return edit.set_fact(ov, hdiv, .Attribute, {"2"}, "NEWCAP")
	})

	// Fact edits: inline comment, update/add/delete attributes, bad comment refusal.
	expect_edited(t, "<div x=0 y='1'><a>1</a><b>2</b></div>", "<div y='9' z=\"2\"><a>1</a><!-- after a --><b>2</b></div>", proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
		ha := edit.handle_for_base(ov, at_node(d, "div", "a")) or_return
		edit.set_fact(ov, ha, .Comment_Inline, {"after a"}) or_return
		hdiv := edit.handle_for_base(ov, at_node(d, "div")) or_return
		edit.del_fact(ov, hdiv, .Attribute, "x") or_return
		edit.set_fact(ov, hdiv, .Attribute, {"9"}, "y") or_return
		return edit.set_fact(ov, hdiv, .Attribute, {"2"}, "z")
	})
	expect_edited_refusal(t, "<div></div>", .Fact_No_Place, proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
		hdiv := edit.handle_for_base(ov, at_node(d, "div")) or_return
		return edit.set_fact(ov, hdiv, .Comment, {"a --> b"})
	})

	// Reorder child elements & refuse reorder on `#text`-holding element.
	expect_edited(t, SRC, "<div id=a>\n  <br>\n  <p class=x>t</p>\n  <script>run()</script>\n</div>", proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
		hdiv := edit.handle_for_base(ov, at_node(d, "div")) or_return
		return edit.reorder(ov, hdiv, {1, 0, 2})
	})
	expect_edited_refusal(t, "<p>a<b>x</b>c<i>y</i></p>", .Layout_Reflow_Needed, proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
		hp := edit.handle_for_base(ov, at_node(d, "p")) or_return
		return edit.reorder(ov, hp, {0, 3, 2, 1})
	})

	// Object-element attribute update + delete on unquoted HTML attributes, plus full-doc `--infer` check.
	expect_edited(
		t,
		"<!DOCTYPE html>\n<html><head><title>T</title></head>\n<body>\n<p id=a class=x>Hi <b>there</b></p>\n<ul><li>1<li>2</ul>\n<br>\n</body></html>\n",
		"<!DOCTYPE html>\n<html><head><title>T</title></head>\n<body>\n<p class=\"y z\">Hi <b>there</b></p>\n<ul><li>1<li>2</ul>\n<br>\n</body></html>\n",
		proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
			hp := edit.handle_for_base(ov, at_node(d, "html", "body", "p")) or_return
			edit.set_fact(ov, hp, .Attribute, {"y z"}, "class") or_return
			return edit.del_fact(ov, hp, .Attribute, "id")
		},
		.Html,
	)

	inf_doc, inf_err := html.build(transmute([]u8)string("<a>12</a><b>true</b><i></i>"), .Html, {format = tape.Xml_Options{infer = true}}, context.temp_allocator)
	testing.expect_value(t, inf_err, nil)
	testing.expect_value(t, inf_doc.nodes[at_node(&inf_doc, "html", "body", "a")].kind, tape.Kind.Number)
	testing.expect_value(t, inf_doc.nodes[at_node(&inf_doc, "html", "body", "b")].kind, tape.Kind.True)
	testing.expect_value(t, inf_doc.nodes[at_node(&inf_doc, "html", "body", "i")].kind, tape.Kind.Null)
}

@(test)
void_element_attr_edit_preserves_following_whitespace :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// Editing an attribute on a void `<img>` (both `.Replaced` null+fact and `.Ancestor` fact-only)
	// must NOT excise the following whitespace `#text` node before `<b>`.
	expect_edited(t, `<p><img src=a.png alt=""> <b>y</b></p>`, `<p><img src=b.png alt=""> <b>y</b></p>`, proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
		himg := edit.handle_for_base(ov, at_node(d, "p", "img")) or_return
		edit.set(ov, himg, edit.val_null()) or_return
		return edit.set_fact(ov, himg, .Attribute, {"b.png"}, "src")
	})
	expect_edited(t, `<p><img src=a.png alt=""> <b>y</b></p>`, `<p><img src=b.png alt=""> <b>y</b></p>`, proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
		himg := edit.handle_for_base(ov, at_node(d, "p", "img")) or_return
		return edit.set_fact(ov, himg, .Attribute, {"b.png"}, "src")
	})

	// Full document mode (`<!DOCTYPE html>...`) with `<br>` and foreign self-closing `<path/>`.
	expect_edited(t, `<!DOCTYPE html><html><body><p><br> <b>y</b></p></body></html>`, `<!DOCTYPE html><html><body><p><br class="sep"> <b>y</b></p></body></html>`, proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
		hbr := edit.handle_for_base(ov, at_node(d, "html", "body", "p", "br")) or_return
		edit.set(ov, hbr, edit.val_null()) or_return
		return edit.set_fact(ov, hbr, .Attribute, {"sep"}, "class")
	}, .Html)
	expect_edited(t, `<svg><path d="M0"/> <rect/></svg>`, `<svg><path d="M1"/> <rect/></svg>`, proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
		hp := edit.handle_for_base(ov, at_node(d, "svg", "path")) or_return
		edit.set(ov, hp, edit.val_null()) or_return
		return edit.set_fact(ov, hp, .Attribute, {"M1"}, "d")
	})

	// Repeated HTML elements wrapping child elements: attribute update via grouped array `Base_Ref` splices cleanly.
	expect_edited(t, `<div><a class="ad" href="/a"><span>1</span></a><a class="ad" href="/b"><span>2</span></a></div>`, `<div><a class="ad" href="/a"><span>1</span></a><a class="ad" href="/sale"><span>2</span></a></div>`, proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
		div := at_node(d, "div")
		a0, _ := nth_member(d, div, "a", 0)
		a1, _ := nth_member(d, div, "a", 1)
		ha0 := edit.handle_for_base(ov, a0) or_return
		r0 := edit.new_node(ov, edit.val_base_ref(a0)) or_return
		r1 := edit.new_node(ov, edit.val_base_ref(a1)) or_return
		edit.set_fact(ov, r1, .Attribute, {"/sale"}, "href") or_return
		return edit.set(ov, ha0, edit.val_array({r0, r1}))
	})
}

@(test)
deep_html_edit_verification_iterative_and_fast :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// Build a deeply nested HTML fragment (500 levels) with a wide inner container (> 16 members)
	// exercising iterative `verify_subtree_counts` + hash-backed deleted/renamed/array_rep maps.
	DEPTH :: 500
	b := strings.builder_make(context.temp_allocator)
	for _ in 0 ..< DEPTH { strings.write_string(&b, "<div>") }
	for i in 0 ..< 16 { fmt.sbprintf(&b, "<e%d>v%d</e%d>", i, i, i) }
	for _ in 0 ..< DEPTH { strings.write_string(&b, "</div>") }

	out, cerr := edited(strings.to_string(b), proc(ov: ^html.Overlay, doc: ^tape.Document) -> html.Edit_Error {
		cur := tape.ROOT
		for _ in 0 ..< DEPTH {
			next, p := tape.member({doc, nil}, cur, "div")
			if p != .Found { return edit.refuse(.Bad_Path, "missing div") }
			cur = next
		}
		h_inner := edit.handle_for_base(ov, cur) or_return
		// Delete 6 keys, rename 6 keys, insert a new member, and edit an attribute -> forces full reread verification.
		for i in 0 ..< 6 { edit.del_member(ov, h_inner, fmt.tprintf("e%d", i)) or_return }
		for i in 6 ..< 12 { edit.rename_member(ov, h_inner, fmt.tprintf("e%d", i), fmt.tprintf("r%d", i)) or_return }
		_, ierr := edit.insert_member(ov, h_inner, 16, "extra", edit.val_string("added"))
		if ierr != nil { return ierr }
		return edit.set_fact(ov, h_inner, .Attribute, {"deep"}, "data-k")
	}, .Fragment, {budget = {depth = DEPTH + 64}}, {budget = {depth = DEPTH + 64}})
	testing.expectf(t, cerr == nil, "deep html commit failed: %v", cerr)
	for needle in ([?]string{`<div data-k="deep">`, "<r6>v6</r6>", "<r11>v11</r11>", "<e15>v15</e15>", "<extra>added</extra>"}) {
		testing.expect(t, strings.contains(out, needle))
	}
	testing.expect(t, !strings.contains(out, "<e0>"))
}

@(test)
html_edit_refuses_invalid_utf8_in_text_and_attrs :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := `<div class="ok"><p>hello</p><script>x</script></div>`
	// 1. Invalid UTF-8 in attribute, 2. normal element text, 3. rawtext `<script>`.
	for fn in ([?]testkit.Edit_Mutate_Proc{
		proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			h_div, _ := edit.handle_for_base(ov, at_node(doc, "div"))
			testing.expect_value(t, edit.set_fact(ov, h_div, .Attribute, {"bad\xff"}, "class"), nil)
		},
		proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			_, serr := edit.set_path(ov, {tape.Name("div"), tape.Name("p")}, edit.val_string("bad\xfe"))
			testing.expect_value(t, serr, nil)
		},
		proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			_, serr := edit.set_path(ov, {tape.Name("div"), tape.Name("script")}, edit.val_string("bad\x80"))
			testing.expect_value(t, serr, nil)
		},
	}) {
		testkit.expect_edit_refusal(t, HTML_FRAG_OPS, src, fn, .Format_Impossible, .Unspellable_Value)
	}
}

@(test)
html_edit_regression_fixes :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// 1. Deep nesting (> 8 levels) with read-on element edit forces `text_past` `p.closes` reallocation
	// without double-free or leak under tracking/ASan allocators.
	{
		b := strings.builder_make(context.temp_allocator)
		for _ in 0 ..< 12 { strings.write_string(&b, "<div>") }
		strings.write_string(&b, "<ul><li>one<li>two</ul>")
		for _ in 0 ..< 12 { strings.write_string(&b, "</div>") }
		res, ok := testkit.run_edit(t, HTML_FRAG_OPS, strings.to_string(b), proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			cur := tape.ROOT
			for _ in 0 ..< 12 {
				next, p := tape.member({doc, nil}, cur, "div")
				testing.expect_value(t, p, tape.Presence.Found)
				cur = next
			}
			ul, p_ul := tape.member({doc, nil}, cur, "ul")
			testing.expect_value(t, p_ul, tape.Presence.Found)
			li0, _ := nth_member(doc, ul, "li", 0)
			h_li0, herr := edit.handle_for_base(ov, li0)
			testing.expect_value(t, herr, nil)
			testing.expect_value(t, edit.set(ov, h_li0, edit.val_string("ONE")), nil)
		})
		if ok {
			defer edit.destroy_commit_result(&res)
			testing.expect(t, strings.contains(string(res.bytes), "<ul><li>ONE<li>two</ul>"))
		}
	}

	// 2. HTML5 attribute verification uses ASCII-only case folding (Unicode U+017F `ſ` does NOT fold to `s`).
	expect_edited(t, `<div s="1" ſ="2"><p>a</p></div>`, `<div s="1" ſ="20"><p>a</p></div>`, proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
		hdiv := edit.handle_for_base(ov, at_node(d, "div")) or_return
		return edit.set_fact(ov, hdiv, .Attribute, {"20"}, "ſ")
	})

	// 3. Comments containing NUL are refused by `holds_comment` / `pre_check_overlay`.
	expect_edited_refusal(t, "<div></div>", .Fact_No_Place, proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
		hdiv := edit.handle_for_base(ov, at_node(d, "div")) or_return
		return edit.set_fact(ov, hdiv, .Comment, {"a\x00b"})
	})

	// 4. `Base_Ref` of `<p>a\xffb</p>` decodes `\xff` to U+FFFD (valid UTF-8) and succeeds cleanly.
	if res, ok := testkit.run_edit(t, HTML_FRAG_OPS, "<div><p>a\xffb</p></div>", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		h_div, _ := edit.handle_for_base(ov, at_node(doc, "div"))
		_, ierr := edit.insert_member(ov, h_div, 1, "copy", edit.val_base_ref(at_node(doc, "div", "p")))
		testing.expect_value(t, ierr, nil)
	}); ok {
		defer edit.destroy_commit_result(&res)
		testing.expect(t, strings.contains(string(res.bytes), "<copy>a\uFFFDb</copy>"))
	}

	// 5. Materialized subtrees escape attribute values (`"`, `&`, `\u00A0`) and validate attribute names.
	expect_edited(t, "<div><p>old</p></div>", `<div><p>old</p><section><span title="say &quot;hi&quot; &amp; ok">hi</span></section></div>`, proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
		hdiv := edit.handle_for_base(ov, at_node(d, "div")) or_return
		h_child := edit.new_node(ov, edit.val_string("hi")) or_return
		edit.set_fact(ov, h_child, .Attribute, {`say "hi" & ok`}, "title") or_return
		_, err := edit.insert_member(ov, hdiv, 1, "section", edit.val_object({{key = "span", value = h_child}}))
		return err
	})
	expect_edited_refusal(t, "<div><p>old</p></div>", .Bad_Name, proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
		hdiv := edit.handle_for_base(ov, at_node(d, "div")) or_return
		h_child := edit.new_node(ov, edit.val_string("hi")) or_return
		edit.set_fact(ov, h_child, .Attribute, {"v"}, "bad=name") or_return
		_, err := edit.insert_member(ov, hdiv, 1, "section", edit.val_object({{key = "span", value = h_child}}))
		return err
	})
}

@(test)
multi_run_text_direct_overlay_guard_and_indexed_edit :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// 1. Direct overlay delta deleting `#text` and inserting `#text` on a multi-run element must be refused with `.Text_Markup`.
	expect_edited_refusal(t, "<p>a<b>b</b>c</p>", .Text_Markup, proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
		hp := edit.handle_for_base(ov, at_node(d, "p")) or_return
		edit.del_member(ov, hp, tape.TEXT_KEY) or_return
		_, ierr := edit.insert_member(ov, hp, 0, tape.TEXT_KEY, edit.val_string("replaced"))
		return ierr
	})

	// 2. Editing a single indexed `#text` run (`."#text"[0]`) preserves sibling elements and remaining text runs.
	expect_edited(t, "<p>a<b>b</b>c</p>", "<p>X<b>b</b>c</p>", proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
		ht := edit.handle_for_base(ov, at_node(d, "p", tape.TEXT_KEY)) or_return
		return edit.set(ov, ht, edit.val_string("X"))
	})
}

@(test)
html_edit_delete_mixed_content_child_and_attr_swap :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// 1. Deleting child element in mixed content collapses `<p>` to scalar text or coalesces adjacent `#text`.
	for c in ([?][2]string{
		{"<p>a<b>b</b></p>", "<p>a</p>"},
		{"<p>a<b>b</b>c</p>", "<p>ac</p>"},
		{"<p>a<b>b</b>c<i>d</i></p>", "<p>ac<i>d</i></p>"},
		{"<p><b>b</b></p>", "<p></p>"},
	}) {
		expect_edited(t, c[0], c[1], proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
			hp := edit.handle_for_base(ov, at_node(d, "p")) or_return
			return edit.del_member(ov, hp, "b")
		})
	}

	// 2. Swapping repeated sibling elements with attributes moves attributes with elements.
	expect_edited(t, `<div><v a="1">1</v><v a="2">2</v></div>`, `<div><v a="2">2</v><v a="1">1</v></div>`, proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
		it, p, _ := tape.children(tape.Reader{doc = d}, at_node(d, "div"), context.temp_allocator, .Group)
		defer tape.destroy_children(&it)
		if p != .Found { return edit.refuse(.Bad_Handle, "missing div children") }
		_, v0, _ := tape.next_child(tape.Reader{doc = d}, &it, .Group)
		_, v1, _ := tape.next_child(tape.Reader{doc = d}, &it, .Group)
		h0 := edit.handle_for_base(ov, v0) or_return
		h1 := edit.handle_for_base(ov, v1) or_return
		edit.set(ov, h0, edit.val_base_ref(v1)) or_return
		return edit.set(ov, h1, edit.val_base_ref(v0))
	})
}

@(test)
html_edit_grouped_replace_and_li_reverse :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// Reversing grouped `<li>` elements preserves attributes and nested `<a>` hrefs.
	expect_edited(
		t,
		`<ul><li data-id="1"><a href="/one">One</a></li><li data-id="2"><a href="/two">Two</a></li></ul>`,
		`<ul><li data-id="2"><a href="/two">Two</a></li><li data-id="1"><a href="/one">One</a></li></ul>`,
		proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
			ul := at_node(d, "ul")
			li0, _ := nth_member(d, ul, "li", 0)
			li1, _ := nth_member(d, ul, "li", 1)
			h0 := edit.handle_for_base(ov, li0) or_return
			r0 := edit.new_node(ov, edit.val_base_ref(li0)) or_return
			r1 := edit.new_node(ov, edit.val_base_ref(li1)) or_return
			return edit.set(ov, h0, edit.val_array({r1, r0}))
		},
	)

	expect_edited(t, `<div><p class="x">a</p><p class="y">b</p></div>`, `<div><p>1</p><p>2</p></div>`, proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
		p0, _ := nth_member(d, at_node(d, "div"), "p", 0)
		h0 := edit.handle_for_base(ov, p0) or_return
		e0 := edit.new_node(ov, edit.val_string("1")) or_return
		e1 := edit.new_node(ov, edit.val_string("2")) or_return
		return edit.set(ov, h0, edit.val_array({e0, e1}))
	})
	// Foreign edit read-back keeps enclosing namespace (G065-F02).
	expect_edited(t, `<svg><g></g></svg>`, `<svg><g><input></input><style>a &lt;b</style></g></svg>`, proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
		hg := edit.handle_for_base(ov, at_node(d, "svg", "g")) or_return
		hn := edit.new_node(ov, edit.val_null()) or_return
		hs := edit.new_node(ov, edit.val_string("a <b")) or_return
		return edit.set(ov, hg, edit.val_object({{key = "input", value = hn}, {key = "style", value = hs}}))
	})
	// insert_member with array value expands in verify_container_delta (G271-F01).
	expect_edited(t, `<div><p>a</p></div>`, `<div><p>a</p><span>1</span><span>2</span></div>`, proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
		hdiv := edit.handle_for_base(ov, at_node(d, "div")) or_return
		e0 := edit.new_node(ov, edit.val_string("1")) or_return
		e1 := edit.new_node(ov, edit.val_string("2")) or_return
		_, err := edit.insert_member(ov, hdiv, -1, "span", edit.val_array({e0, e1}))
		return err
	})
}


