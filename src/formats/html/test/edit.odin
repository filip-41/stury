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
Edit_Callback :: #type proc(ov: ^html.Overlay, doc: ^html.Document) -> html.Edit_Error

@(private)
edited :: proc(src: string, fn: Edit_Callback, spec := html.Spec.Fragment, opts := html.Edit_Options{}) -> (out_str: string, err: html.Edit_Error) {
	alloc := runtime.heap_allocator()
	doc, berr := html.build(transmute([]u8)src, spec, {}, alloc)
	if berr != nil {
		switch e in berr {
		case tape.Fault:
			return "", e
		case tape.Exceeded:
			return "", e
		case tape.Bad_Option:
			return "", e
		case tape.Piece_Gap:
			return "", edit.refuse(.No_Document, "piece gap")
		case runtime.Allocator_Error:
			return "", e
		}
		return "", edit.refuse(.No_Document, "build error")
	}
	defer html.destroy(&doc)
	ov: html.Overlay
	if ierr := html.edit_init(&ov, &doc, alloc); ierr != nil {
		return "", ierr
	}
	defer html.edit_destroy(&ov)
	if fn != nil {
		fn(&ov, &doc) or_return
	}
	res := html.commit(&ov, nil, opts, alloc) or_return
	defer edit.destroy_commit_result(&res)
	return strings.clone(string(res.bytes), context.temp_allocator), nil
}

@(private)
at_node :: proc(doc: ^html.Document, path: ..string) -> html.Node_Index {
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
	out, err := edited(SRC, proc(ov: ^html.Overlay, d: ^html.Document) -> html.Edit_Error {
		hp := edit.handle_for_base(ov, at_node(d, "div", "p")) or_return
		edit.set(ov, hp, edit.val_raw("new &amp; <b>more</b>")) or_return
		hs := edit.handle_for_base(ov, at_node(d, "div", "script")) or_return
		return edit.set(ov, hs, edit.val_string("if (a < b && c) go()"))
	})
	testing.expect_value(t, err, nil)
	testing.expect_value(t, out, "<div id=a>\n  <p class=x>new &amp; <b>more</b></p>\n  <br>\n  <script>if (a < b && c) go()</script>\n</div>")
}

@(test)
set_escapes_string_and_writes_object_as_elements :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	out, err := edited(SRC, proc(ov: ^html.Overlay, d: ^html.Document) -> html.Edit_Error {
		hp := edit.handle_for_base(ov, at_node(d, "div", "p")) or_return
		return edit.set(ov, hp, edit.val_string("a<b & c"))
	})
	testing.expect_value(t, err, nil)
	testing.expect_value(t, out, "<div id=a>\n  <p class=x>a&lt;b &amp; c</p>\n  <br>\n  <script>run()</script>\n</div>")

	out, err = edited(SRC, proc(ov: ^html.Overlay, d: ^html.Document) -> html.Edit_Error {
		hd := edit.handle_for_base(ov, at_node(d, "div")) or_return
		hi := edit.new_node(ov, edit.val_int(1)) or_return
		hq := edit.new_node(ov, edit.val_null()) or_return
		ht := edit.new_node(ov, edit.val_string("t")) or_return
		s0 := edit.new_node(ov, edit.val_bool(true)) or_return
		s1 := edit.new_node(ov, edit.val_string("u")) or_return
		hs := edit.new_node(ov, edit.val_array({s0, s1})) or_return
		hhr := edit.new_node(ov, edit.val_null()) or_return
		entries := [?]edit.Object_Entry {
			{key = "i", value = hi},
			{key = "q", value = hq},
			{key = "#text", value = ht},
			{key = "s", value = hs},
			{key = "hr", value = hhr},
		}
		return edit.set(ov, hd, edit.val_object(entries[:]))
	})
	testing.expect_value(t, err, nil)
	testing.expect_value(t, out, "<div id=a><i>1</i><q></q>t<s>true</s><s>u</s><hr></div>")

	out, err = edited("<pre>\n\nx</pre><textarea></textarea>", proc(ov: ^html.Overlay, d: ^html.Document) -> html.Edit_Error {
		hpre := edit.handle_for_base(ov, at_node(d, "pre")) or_return
		edit.set(ov, hpre, edit.val_string("\ny")) or_return
		htxa := edit.handle_for_base(ov, at_node(d, "textarea")) or_return
		return edit.set(ov, htxa, edit.val_string("<b>"))
	})
	testing.expect_value(t, err, nil)
	testing.expect_value(t, out, "<pre>\n\ny</pre><textarea>&lt;b&gt;</textarea>")
}

@(test)
an_object_reads_back_in_its_element :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	TABLE :: "<table><tr><td>1</td></tr></table>"

	// Valid `<tbody><tr><td>2</td></tr></tbody>` inside `<table>`.
	out, err := edited(TABLE, proc(ov: ^html.Overlay, d: ^html.Document) -> html.Edit_Error {
		htbl := edit.handle_for_base(ov, at_node(d, "table")) or_return
		htd := edit.new_node(ov, edit.val_int(2)) or_return
		htr := edit.new_node(ov, edit.val_object({{key = "td", value = htd}})) or_return
		htb := edit.new_node(ov, edit.val_object({{key = "tr", value = htr}})) or_return
		return edit.set(ov, htbl, edit.val_object({{key = "tbody", value = htb}}))
	})
	testing.expect_value(t, err, nil)
	testing.expect_value(t, out, "<table><tbody><tr><td>2</td></tr></tbody></table>")

	// Insert sibling `<tr>` inside implied `<tbody>`.
	out, err = edited(TABLE, proc(ov: ^html.Overlay, d: ^html.Document) -> html.Edit_Error {
		htb := edit.handle_for_base(ov, at_node(d, "table", "tbody")) or_return
		htd := edit.new_node(ov, edit.val_int(5)) or_return
		_, ierr := edit.insert_member(ov, htb, 1, "tr", edit.val_object({{key = "td", value = htd}}))
		return ierr
	})
	testing.expect_value(t, err, nil)
	testing.expect_value(t, out, "<table><tr><td>1</td></tr><tr><td>5</td></tr></table>")

	// Direct `<tr>` in `<table>` fails round-trip because HTML5 infers `<tbody>`.
	_, bad := edited(TABLE, proc(ov: ^html.Overlay, d: ^html.Document) -> html.Edit_Error {
		htbl := edit.handle_for_base(ov, at_node(d, "table")) or_return
		htd := edit.new_node(ov, edit.val_int(2)) or_return
		htr := edit.new_node(ov, edit.val_object({{key = "td", value = htd}})) or_return
		return edit.set(ov, htbl, edit.val_object({{key = "tr", value = htr}}))
	})
	expect_refusal(t, bad, .Unspellable_Value)
}

@(test)
set_array_text_base_ref_and_document :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	out, err := edited(SRC, proc(ov: ^html.Overlay, d: ^html.Document) -> html.Edit_Error {
		hp := edit.handle_for_base(ov, at_node(d, "div", "p")) or_return
		e0 := edit.new_node(ov, edit.val_int(1)) or_return
		e1 := edit.new_node(ov, edit.val_null()) or_return
		hi := edit.new_node(ov, edit.val_int(2)) or_return
		e2 := edit.new_node(ov, edit.val_object({{key = "i", value = hi}})) or_return
		return edit.set(ov, hp, edit.val_array({e0, e1, e2}))
	})
	testing.expect_value(t, err, nil)
	testing.expect_value(t, out, "<div id=a>\n  <p class=x>1</p>\n  <p></p>\n  <p><i>2</i></p>\n  <br>\n  <script>run()</script>\n</div>")

	// `#text` replacement + refusal of markup inside `#text`.
	out, err = edited("<div><a></a> hi <b></b></div>", proc(ov: ^html.Overlay, d: ^html.Document) -> html.Edit_Error {
		ht := edit.handle_for_base(ov, at_node(d, "div", "#text")) or_return
		return edit.set(ov, ht, edit.val_string("1 < 2"))
	})
	testing.expect_value(t, err, nil)
	testing.expect_value(t, out, "<div><a></a>1 &lt; 2<b></b></div>")

	_, bad_txt := edited("<div><a></a> hi <b></b></div>", proc(ov: ^html.Overlay, d: ^html.Document) -> html.Edit_Error {
		ht := edit.handle_for_base(ov, at_node(d, "div", "#text")) or_return
		hc := edit.new_node(ov, edit.val_int(1)) or_return
		return edit.set(ov, ht, edit.val_object({{key = "c", value = hc}}))
	})
	expect_refusal(t, bad_txt, .Text_Markup)

	// Move nodes via `val_base_ref`: `<script>` rawtext moved into `<p>` gets escaped cleanly!
	moved, merr := edited("<div><section><p>1</p></section><span>2</span><script>a<b</script></div>", proc(ov: ^html.Overlay, d: ^html.Document) -> html.Edit_Error {
		hspan := edit.handle_for_base(ov, at_node(d, "div", "span")) or_return
		edit.set(ov, hspan, edit.val_base_ref(at_node(d, "div", "section"))) or_return
		hp := edit.handle_for_base(ov, at_node(d, "div", "section", "p")) or_return
		return edit.set(ov, hp, edit.val_base_ref(at_node(d, "div", "script")))
	})
	testing.expect_value(t, merr, nil)
	testing.expect_value(t, moved, "<div><section><p>a&lt;b</p></section><span><p>1</p></span><script>a<b</script></div>")

	// Full document preserves DOCTYPE, attributes, and indentation.
	dout, derr := edited("<!DOCTYPE html>\n<html lang=en><head><title>T</title></head>\n<body>\n<p>x</p>\n</body></html>\n", proc(ov: ^html.Overlay, d: ^html.Document) -> html.Edit_Error {
		ht := edit.handle_for_base(ov, at_node(d, "html", "head", "title")) or_return
		edit.set(ov, ht, edit.val_string("A & B")) or_return
		hb := edit.handle_for_base(ov, at_node(d, "html", "body")) or_return
		_, ierr := edit.insert_member(ov, hb, 1, "p", edit.val_string("y"))
		return ierr
	}, .Html)
	testing.expect_value(t, derr, nil)
	testing.expect_value(t, dout, "<!DOCTYPE html>\n<html lang=en><head><title>A &amp; B</title></head>\n<body>\n<p>x</p>\n<p>y</p>\n</body></html>\n")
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
		testing.expect_value(t, err, nil)
		ov: html.Overlay
		testing.expect_value(t, html.edit_init(&ov, &doc, context.temp_allocator), nil)
		_, serr := edit.set_path(&ov, c.steps, edit.val_string(c.value))
		testing.expect_value(t, serr, nil)
		res, cerr := html.commit(&ov, nil, {}, context.temp_allocator)
		testing.expect_value(t, cerr, nil)
		testing.expect_value(t, string(res.bytes), c.want)
		ans, ferr := html.find(res.bytes, c.steps)
		testing.expect_value(t, ferr, nil)
		read_doc, rerr := html.build(res.bytes, .Html, {}, context.temp_allocator)
		testing.expect_value(t, rerr, nil)
		testing.expectf(t, ans.outcome == .Found && testkit.token_text(&read_doc, html.answer_node(ans)) == c.value, "%q reads back other than %q", string(res.bytes), c.value)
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
		g.state ~= g.state << 13
		g.state ~= g.state >> 7
		g.state ~= g.state << 17
		return int(g.state % u64(n))
	}
	grow :: proc(g: ^Gen, shp, depth: int) {
		shapes := SHAPES
		s := shapes[shp]
		strings.write_string(&g.b, s.open)
		for _ in 0 ..< 1 + pick(g, 2) {
			if s.inner < 0 || depth >= 3 {
				strings.write_string(&g.b, "a" if pick(g, 2) == 0 else "b")
				continue
			}
			openers := OPENERS
			grow(g, openers[pick(g, len(openers))] if s.inner == 0 else s.inner, depth + 1)
		}
		if pick(g, 2) == 0 {
			strings.write_string(&g.b, s.close)
		}
	}
	names :: proc(doc: ^html.Document, v: html.Node_Index, into: ^[dynamic]string) {
		if doc.nodes[v].kind != .Object {
			return
		}
		r := reader(doc)
		c, _, _ := html.children(r, v, context.temp_allocator)
		for {
			kn, child_v, p := html.next_child(r, &c, .Group)
			if p != .Found {
				break
			}
			append(into, testkit.scalar_text(doc, kn))
			names(doc, child_v, into)
		}
	}
	members :: proc(doc: ^html.Document, v: html.Node_Index, into: ^[dynamic]html.Node_Index) {
		if doc.nodes[v].kind != .Object {
			return
		}
		r := reader(doc)
		c, _, _ := html.children(r, v, context.temp_allocator)
		for {
			kn, child_v, p := html.next_child(r, &c, .Group)
			if p != .Found {
				break
			}
			if testkit.scalar_text(doc, kn) != html.TEXT_KEY {
				append(into, child_v)
			}
			members(doc, child_v, into)
		}
	}
	index_path :: proc(doc: ^html.Document, from, target: html.Node_Index, into: ^[dynamic]int) -> bool {
		if from == target {
			return true
		}
		if doc.nodes[from].kind != .Object {
			return false
		}
		r := reader(doc)
		c, _, _ := html.children(r, from, context.temp_allocator)
		idx := 0
		for {
			_, child_v, p := html.next_child(r, &c, .Group)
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
	follow :: proc(doc: ^html.Document, idxs: []int) -> html.Node_Index {
		n := html.ROOT
		r := reader(doc)
		for idx in idxs {
			c, _, _ := html.children(r, n, context.temp_allocator)
			for _ in 0 ..< idx {
				_, _, _ = html.next_child(r, &c, .Group)
			}
			_, n, _ = html.next_child(r, &c, .Group)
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
		elements := make([dynamic]html.Node_Index, context.temp_allocator)
		members(&doc, html.ROOT, &elements)
		for v in elements {
			key := testkit.scalar_text(&doc, v - 1)
			if key == "html" || key == "body" || key == "head" {
				continue
			}
			idxs := make([dynamic]int, context.temp_allocator)
			index_path(&doc, html.ROOT, v, &idxs)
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
	out, err := edited("<div>hello <b k=1>bold</b> tail<b>x</b><i>y</i></div>", proc(ov: ^html.Overlay, d: ^html.Document) -> html.Edit_Error {
		div := at_node(d, "div")
		b1, _ := nth_member(d, div, "b", 1)
		hb1 := edit.handle_for_base(ov, b1) or_return
		return edit.set(ov, hb1, edit.val_string("y"))
	})
	testing.expect_value(t, err, nil)
	testing.expect_value(t, out, "<div>hello <b k=1>bold</b> tail<b>y</b><i>y</i></div>")

	out, err = edited("<div>hello <b k=1>bold</b> tail<b>x</b><i>y</i></div>", proc(ov: ^html.Overlay, d: ^html.Document) -> html.Edit_Error {
		div := at_node(d, "div")
		t1, _ := nth_member(d, div, "#text", 1)
		ht1 := edit.handle_for_base(ov, t1) or_return
		return edit.set(ov, ht1, edit.val_string(" T"))
	})
	testing.expect_value(t, err, nil)
	testing.expect_value(t, out, "<div>hello <b k=1>bold</b> T<b>x</b><i>y</i></div>")

	out, err = edited("<div>hello <b k=1>bold</b> tail<b>x</b><i>y</i></div>", proc(ov: ^html.Overlay, d: ^html.Document) -> html.Edit_Error {
		hdiv := edit.handle_for_base(ov, at_node(d, "div")) or_return
		_, ierr := edit.insert_member(ov, hdiv, 4, "b", edit.val_string("n"))
		return ierr
	})
	testing.expect_value(t, err, nil)
	testing.expect_value(t, out, "<div>hello <b k=1>bold</b> tail<b>x</b><b>n</b><i>y</i></div>")

	// Rename respells tags & refuses non-lowercase HTML name.
	out, err = edited("<DIV><P>1</P><li>2</div>", proc(ov: ^html.Overlay, d: ^html.Document) -> html.Edit_Error {
		hdiv := edit.handle_for_base(ov, at_node(d, "div")) or_return
		edit.rename_member(ov, hdiv, "p", "h1") or_return
		edit.rename_member(ov, hdiv, "li", "dd") or_return
		hroot := edit.ensure_root(ov) or_return
		return edit.rename_member(ov, hroot, "div", "section")
	})
	testing.expect_value(t, err, nil)
	testing.expect_value(t, out, "<section><h1>1</h1><dd>2</section>")

	_, bad_name := edited("<div></div>", proc(ov: ^html.Overlay, _: ^html.Document) -> html.Edit_Error {
		hroot := edit.ensure_root(ov) or_return
		return edit.rename_member(ov, hroot, "div", "Section")
	})
	expect_refusal(t, bad_name, .Bad_Name)

	// Capitalized existing attribute `<div K=1>` keeps its capital `K=2`, while NEW uppercase attr `M=1` is refused!
	out, err = edited("<div K=1></div>", proc(ov: ^html.Overlay, d: ^html.Document) -> html.Edit_Error {
		hdiv := edit.handle_for_base(ov, at_node(d, "div")) or_return
		return edit.set_fact(ov, hdiv, .Attribute, {"2"}, "K")
	})
	testing.expect_value(t, err, nil)
	testing.expect_value(t, out, "<div K=2></div>")

	_, bad_cap := edited("<div K=1></div>", proc(ov: ^html.Overlay, d: ^html.Document) -> html.Edit_Error {
		hdiv := edit.handle_for_base(ov, at_node(d, "div")) or_return
		return edit.set_fact(ov, hdiv, .Attribute, {"2"}, "NEWCAP")
	})
	expect_refusal(t, bad_cap, .Bad_Name)

	// Fact edits: inline comment, update/add/delete attributes, bad comment refusal.
	out, err = edited("<div x=0 y='1'><a>1</a><b>2</b></div>", proc(ov: ^html.Overlay, d: ^html.Document) -> html.Edit_Error {
		ha := edit.handle_for_base(ov, at_node(d, "div", "a")) or_return
		edit.set_fact(ov, ha, .Comment_Inline, {"after a"}) or_return
		hdiv := edit.handle_for_base(ov, at_node(d, "div")) or_return
		edit.del_fact(ov, hdiv, .Attribute, "x") or_return
		edit.set_fact(ov, hdiv, .Attribute, {"9"}, "y") or_return
		return edit.set_fact(ov, hdiv, .Attribute, {"2"}, "z")
	})
	testing.expect_value(t, err, nil)
	testing.expect_value(t, out, "<div y='9' z=\"2\"><a>1</a><!-- after a --><b>2</b></div>")

	_, bad_cmt := edited("<div></div>", proc(ov: ^html.Overlay, d: ^html.Document) -> html.Edit_Error {
		hdiv := edit.handle_for_base(ov, at_node(d, "div")) or_return
		return edit.set_fact(ov, hdiv, .Comment, {"a --> b"})
	})
	expect_refusal(t, bad_cmt, .Fact_No_Place)

	// Reorder child elements & refuse reorder on `#text`-holding element.
	out, err = edited(SRC, proc(ov: ^html.Overlay, d: ^html.Document) -> html.Edit_Error {
		hdiv := edit.handle_for_base(ov, at_node(d, "div")) or_return
		return edit.reorder(ov, hdiv, {1, 0, 2})
	})
	testing.expect_value(t, err, nil)
	testing.expect_value(t, out, "<div id=a>\n  <br>\n  <p class=x>t</p>\n  <script>run()</script>\n</div>")

	_, bad_reord := edited("<p>a<b>x</b>c<i>y</i></p>", proc(ov: ^html.Overlay, d: ^html.Document) -> html.Edit_Error {
		hp := edit.handle_for_base(ov, at_node(d, "p")) or_return
		return edit.reorder(ov, hp, {0, 3, 2, 1})
	})
	expect_refusal(t, bad_reord, .Layout_Reflow_Needed)

	// Object-element attribute update + delete on unquoted HTML attributes, plus full-doc `--infer` check.
	doc_src := "<!DOCTYPE html>\n<html><head><title>T</title></head>\n<body>\n<p id=a class=x>Hi <b>there</b></p>\n<ul><li>1<li>2</ul>\n<br>\n</body></html>\n"
	out, err = edited(doc_src, proc(ov: ^html.Overlay, d: ^html.Document) -> html.Edit_Error {
		hp := edit.handle_for_base(ov, at_node(d, "html", "body", "p")) or_return
		edit.set_fact(ov, hp, .Attribute, {"y z"}, "class") or_return
		return edit.del_fact(ov, hp, .Attribute, "id")
	}, .Html)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, out, "<!DOCTYPE html>\n<html><head><title>T</title></head>\n<body>\n<p class=\"y z\">Hi <b>there</b></p>\n<ul><li>1<li>2</ul>\n<br>\n</body></html>\n")

	inf_doc, inf_err := html.build(transmute([]u8)string("<a>12</a><b>true</b><i></i>"), .Html, {format = html.Xml_Options{infer = true}}, context.temp_allocator)
	testing.expect_value(t, inf_err, nil)
	a_n := at_node(&inf_doc, "html", "body", "a")
	b_n := at_node(&inf_doc, "html", "body", "b")
	i_n := at_node(&inf_doc, "html", "body", "i")
	testing.expect_value(t, inf_doc.nodes[a_n].kind, tape.Kind.Number)
	testing.expect_value(t, inf_doc.nodes[b_n].kind, tape.Kind.True)
	testing.expect_value(t, inf_doc.nodes[i_n].kind, tape.Kind.Null)
}

@(test)
void_element_attr_edit_preserves_following_whitespace :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// Repro: editing an attribute on a void `<img>` (both `.Replaced` null+fact and `.Ancestor` fact-only)
	// must NOT excise the following whitespace `#text` node before `<b>`.
	out, err := edited(`<p><img src=a.png alt=""> <b>y</b></p>`, proc(ov: ^html.Overlay, d: ^html.Document) -> html.Edit_Error {
		himg := edit.handle_for_base(ov, at_node(d, "p", "img")) or_return
		edit.set(ov, himg, edit.val_null()) or_return
		return edit.set_fact(ov, himg, .Attribute, {"b.png"}, "src")
	})
	testing.expect_value(t, err, nil)
	testing.expect_value(t, out, `<p><img src=b.png alt=""> <b>y</b></p>`)

	out, err = edited(`<p><img src=a.png alt=""> <b>y</b></p>`, proc(ov: ^html.Overlay, d: ^html.Document) -> html.Edit_Error {
		himg := edit.handle_for_base(ov, at_node(d, "p", "img")) or_return
		return edit.set_fact(ov, himg, .Attribute, {"b.png"}, "src")
	})
	testing.expect_value(t, err, nil)
	testing.expect_value(t, out, `<p><img src=b.png alt=""> <b>y</b></p>`)

	// Full document mode (`<!DOCTYPE html>...`) with `<br>` and foreign self-closing `<path/>`.
	out, err = edited(`<!DOCTYPE html><html><body><p><br> <b>y</b></p></body></html>`, proc(ov: ^html.Overlay, d: ^html.Document) -> html.Edit_Error {
		hbr := edit.handle_for_base(ov, at_node(d, "html", "body", "p", "br")) or_return
		edit.set(ov, hbr, edit.val_null()) or_return
		return edit.set_fact(ov, hbr, .Attribute, {"sep"}, "class")
	}, .Html)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, out, `<!DOCTYPE html><html><body><p><br class="sep"> <b>y</b></p></body></html>`)

	out, err = edited(`<svg><path d="M0"/> <rect/></svg>`, proc(ov: ^html.Overlay, d: ^html.Document) -> html.Edit_Error {
		hp := edit.handle_for_base(ov, at_node(d, "svg", "path")) or_return
		edit.set(ov, hp, edit.val_null()) or_return
		return edit.set_fact(ov, hp, .Attribute, {"M1"}, "d")
	})
	testing.expect_value(t, err, nil)
	testing.expect_value(t, out, `<svg><path d="M1"/> <rect/></svg>`)

	// Repeated HTML elements wrapping child elements: attribute update via grouped array `Base_Ref` splices cleanly.
	out, err = edited(`<div><a class="ad" href="/a"><span>1</span></a><a class="ad" href="/b"><span>2</span></a></div>`, proc(ov: ^html.Overlay, d: ^html.Document) -> html.Edit_Error {
		div := at_node(d, "div")
		a0, _ := nth_member(d, div, "a", 0)
		a1, _ := nth_member(d, div, "a", 1)
		ha0 := edit.handle_for_base(ov, a0) or_return
		r0 := edit.new_node(ov, edit.val_base_ref(a0)) or_return
		r1 := edit.new_node(ov, edit.val_base_ref(a1)) or_return
		edit.set_fact(ov, r1, .Attribute, {"/sale"}, "href") or_return
		return edit.set(ov, ha0, edit.val_array({r0, r1}))
	})
	testing.expect_value(t, err, nil)
	testing.expect_value(t, out, `<div><a class="ad" href="/a"><span>1</span></a><a class="ad" href="/sale"><span>2</span></a></div>`)
}

@(test)
deep_html_edit_verification_iterative_and_fast :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// Build a deeply nested HTML fragment (500 levels) with a wide inner container (> 16 members)
	// exercising iterative `verify_subtree_counts` + hash-backed deleted/renamed/array_rep maps.
	DEPTH :: 500
	b := strings.builder_make(context.temp_allocator)
	for _ in 0 ..< DEPTH {
		strings.write_string(&b, "<div>")
	}
	for i in 0 ..< 16 {
		fmt.sbprintf(&b, "<e%d>v%d</e%d>", i, i, i)
	}
	for _ in 0 ..< DEPTH {
		strings.write_string(&b, "</div>")
	}
	src := b.buf[:]

	opts := html.Options{budget = {depth = DEPTH + 64}}
	doc, berr := html.build(src, .Fragment, opts)
	defer html.destroy(&doc)
	testing.expect_value(t, berr, nil)

	ov: html.Overlay
	testing.expect_value(t, html.edit_init(&ov, &doc), nil)
	defer html.edit_destroy(&ov)

	// Walk down to the innermost `<div>` container.
	cur := html.ROOT
	for _ in 0 ..< DEPTH {
		next, p := html.member({&doc, nil}, cur, "div")
		testing.expect_value(t, p, tape.Presence.Found)
		cur = next
	}

	h_inner, herr := edit.handle_for_base(&ov, cur)
	testing.expect_value(t, herr, nil)
	// Delete 6 keys, rename 6 keys, insert a new member, and edit an attribute -> forces full reread verification.
	for i in 0 ..< 6 {
		testing.expect_value(t, edit.del_member(&ov, h_inner, fmt.tprintf("e%d", i)), nil)
	}
	for i in 6 ..< 12 {
		testing.expect_value(t, edit.rename_member(&ov, h_inner, fmt.tprintf("e%d", i), fmt.tprintf("r%d", i)), nil)
	}
	_, ierr := edit.insert_member(&ov, h_inner, 16, "extra", edit.val_string("added"))
	testing.expect_value(t, ierr, nil)
	testing.expect_value(t, edit.set_fact(&ov, h_inner, .Attribute, {"deep"}, "data-k"), nil)

	res, cerr := html.commit(&ov, .Fragment, {budget = {depth = DEPTH + 64}})
	defer edit.destroy_commit_result(&res)
	testing.expectf(t, cerr == nil, "deep html commit failed: %v", cerr)
	testing.expect(t, strings.contains(string(res.bytes), `<div data-k="deep">`))
	testing.expect(t, !strings.contains(string(res.bytes), "<e0>"))
	testing.expect(t, strings.contains(string(res.bytes), "<r6>v6</r6>"))
	testing.expect(t, strings.contains(string(res.bytes), "<r11>v11</r11>"))
	testing.expect(t, strings.contains(string(res.bytes), "<e15>v15</e15>"))
	testing.expect(t, strings.contains(string(res.bytes), "<extra>added</extra>"))
}

@(test)
html_edit_refuses_invalid_utf8_in_text_and_attrs :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := transmute([]u8)string(`<div class="ok"><p>hello</p><script>x</script></div>`)
	doc, berr := html.build(src, .Fragment)
	defer html.destroy(&doc)
	testing.expect_value(t, berr, nil)

	// 1. Invalid UTF-8 in attribute value is refused.
	{
		ov: html.Overlay
		testing.expect_value(t, html.edit_init(&ov, &doc), nil)
		defer html.edit_destroy(&ov)
		div_n, _ := html.member({&doc, nil}, html.ROOT, "div")
		h_div, _ := edit.handle_for_base(&ov, div_n)
		testing.expect_value(t, edit.set_fact(&ov, h_div, .Attribute, {"bad\xff"}, "class"), nil)
		_, cerr := html.commit(&ov, .Fragment)
		ref, is_ref := cerr.(edit.Refusal)
		testing.expectf(t, is_ref && ref.kind == .Unspellable_Value, "html attr invalid utf8: %v", cerr)
	}

	// 2. Invalid UTF-8 in normal element text is refused.
	{
		ov: html.Overlay
		testing.expect_value(t, html.edit_init(&ov, &doc), nil)
		defer html.edit_destroy(&ov)
		_, serr := edit.set_path(&ov, {tape.Name("div"), tape.Name("p")}, edit.val_string("bad\xfe"))
		testing.expect_value(t, serr, nil)
		_, cerr := html.commit(&ov, .Fragment)
		ref, is_ref := cerr.(edit.Refusal)
		testing.expectf(t, is_ref && ref.kind == .Unspellable_Value, "html text invalid utf8: %v", cerr)
	}

	// 3. Invalid UTF-8 in rawtext element (`<script>`) is also refused.
	{
		ov: html.Overlay
		testing.expect_value(t, html.edit_init(&ov, &doc), nil)
		defer html.edit_destroy(&ov)
		_, serr := edit.set_path(&ov, {tape.Name("div"), tape.Name("script")}, edit.val_string("bad\x80"))
		testing.expect_value(t, serr, nil)
		_, cerr := html.commit(&ov, .Fragment)
		ref, is_ref := cerr.(edit.Refusal)
		testing.expectf(t, is_ref && ref.kind == .Unspellable_Value, "html rawtext invalid utf8: %v", cerr)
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
		for _ in 0 ..< 12 {
			strings.write_string(&b, "<div>")
		}
		strings.write_string(&b, "<ul><li>one<li>two</ul>")
		for _ in 0 ..< 12 {
			strings.write_string(&b, "</div>")
		}
		src := b.buf[:]
		doc, berr := html.build(src, .Fragment)
		defer html.destroy(&doc)
		testing.expect_value(t, berr, nil)

		ov: html.Overlay
		testing.expect_value(t, html.edit_init(&ov, &doc), nil)
		defer html.edit_destroy(&ov)

		cur := html.ROOT
		for _ in 0 ..< 12 {
			next, p := html.member({&doc, nil}, cur, "div")
			testing.expect_value(t, p, tape.Presence.Found)
			cur = next
		}
		ul, p_ul := html.member({&doc, nil}, cur, "ul")
		testing.expect_value(t, p_ul, tape.Presence.Found)
		li0, _ := nth_member(&doc, ul, "li", 0)
		h_li0, herr := edit.handle_for_base(&ov, li0)
		testing.expect_value(t, herr, nil)
		testing.expect_value(t, edit.set(&ov, h_li0, edit.val_string("ONE")), nil)

		res, cerr := html.commit(&ov, .Fragment)
		defer edit.destroy_commit_result(&res)
		testing.expectf(t, cerr == nil, "deep read-on commit failed: %v", cerr)
		testing.expect(t, strings.contains(string(res.bytes), "<ul><li>ONE<li>two</ul>"))
	}

	// 2. HTML5 attribute verification uses ASCII-only case folding (Unicode U+017F `ſ` does NOT fold to `s`).
	{
		out, err := edited(`<div s="1" ſ="2"><p>a</p></div>`, proc(ov: ^html.Overlay, d: ^html.Document) -> html.Edit_Error {
			hdiv := edit.handle_for_base(ov, at_node(d, "div")) or_return
			return edit.set_fact(ov, hdiv, .Attribute, {"20"}, "ſ")
		})
		testing.expect_value(t, err, nil)
		testing.expect_value(t, out, `<div s="1" ſ="20"><p>a</p></div>`)
	}

	// 3. Comments containing NUL are refused by `holds_comment` / `pre_check_overlay`.
	{
		_, bad_nul := edited("<div></div>", proc(ov: ^html.Overlay, d: ^html.Document) -> html.Edit_Error {
			hdiv := edit.handle_for_base(ov, at_node(d, "div")) or_return
			return edit.set_fact(ov, hdiv, .Comment, {"a\x00b"})
		})
		expect_refusal(t, bad_nul, .Fact_No_Place)
	}

	// 4. `html_spell_content` with `h == NO_HANDLE` and an unspellable base node (`Base_Ref` inside a
	// newly inserted container) refuses cleanly without nil-dereferencing `n.base`.
	{
		// Base has `<script>` containing `</script` split or invalid UTF-8 scalar copied via Base_Ref.
		doc, berr := html.build(transmute([]u8)string("<div><p>a\xffb</p></div>"), .Fragment)
		defer html.destroy(&doc)
		testing.expect_value(t, berr, nil)

		ov: html.Overlay
		testing.expect_value(t, html.edit_init(&ov, &doc), nil)
		defer html.edit_destroy(&ov)

		div_n := at_node(&doc, "div")
		p_n := at_node(&doc, "div", "p")
		h_div, _ := edit.handle_for_base(&ov, div_n)
		_, ierr := edit.insert_member(&ov, h_div, 1, "copy", edit.val_base_ref(p_n))
		testing.expect_value(t, ierr, nil)

		res, cerr := html.commit(&ov, .Fragment)
		defer edit.destroy_commit_result(&res)
		// Base_Ref of `<p>a\xffb</p>` decodes `\xff` to U+FFFD (valid UTF-8) and succeeds cleanly.
		testing.expect_value(t, cerr, nil)
		testing.expect(t, strings.contains(string(res.bytes), "<copy>a\uFFFDb</copy>"))
	}

	// 5. Materialized subtrees inside `html_spell_content` escape attribute values (`"`, `&`, `\u00A0`)
	// and validate attribute names rather than copying synthetic `docbuf` spans raw.
	{
		out, err := edited("<div><p>old</p></div>", proc(ov: ^html.Overlay, d: ^html.Document) -> html.Edit_Error {
			hdiv := edit.handle_for_base(ov, at_node(d, "div")) or_return
			h_child := edit.new_node(ov, edit.val_string("hi")) or_return
			edit.set_fact(ov, h_child, .Attribute, {`say "hi" & ok`}, "title") or_return
			_, err := edit.insert_member(ov, hdiv, 1, "section", edit.val_object({{key = "span", value = h_child}}))
			return err
		})
		testing.expect_value(t, err, nil)
		testing.expect_value(t, out, `<div><p>old</p><section><span title="say &quot;hi&quot; &amp; ok">hi</span></section></div>`)
	}

	{
		_, bad_attr := edited("<div><p>old</p></div>", proc(ov: ^html.Overlay, d: ^html.Document) -> html.Edit_Error {
			hdiv := edit.handle_for_base(ov, at_node(d, "div")) or_return
			h_child := edit.new_node(ov, edit.val_string("hi")) or_return
			edit.set_fact(ov, h_child, .Attribute, {"v"}, "bad=name") or_return
			_, err := edit.insert_member(ov, hdiv, 1, "section", edit.val_object({{key = "span", value = h_child}}))
			return err
		})
		expect_refusal(t, bad_attr, .Bad_Name)
	}
}

@(test)
multi_run_text_direct_overlay_guard_and_indexed_edit :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// 1. Direct overlay delta deleting `#text` and inserting `#text` on a multi-run element (`<p>a<b>b</b>c</p>`)
	// must be refused with `.Text_Markup`.
	_, err := edited("<p>a<b>b</b>c</p>", proc(ov: ^html.Overlay, d: ^html.Document) -> html.Edit_Error {
		hp := edit.handle_for_base(ov, at_node(d, "p")) or_return
		edit.del_member(ov, hp, tape.TEXT_KEY) or_return
		_, ierr := edit.insert_member(ov, hp, 0, tape.TEXT_KEY, edit.val_string("replaced"))
		return ierr
	})
	expect_refusal(t, err, .Text_Markup)

	// 2. Editing a single indexed `#text` run (`."#text"[0]`) preserves sibling elements and remaining text runs.
	out, ok_err := edited("<p>a<b>b</b>c</p>", proc(ov: ^html.Overlay, d: ^html.Document) -> html.Edit_Error {
		t0 := at_node(d, "p", tape.TEXT_KEY)
		ht := edit.handle_for_base(ov, t0) or_return
		return edit.set(ov, ht, edit.val_string("X"))
	})
	testing.expect_value(t, ok_err, nil)
	testing.expect_value(t, out, "<p>X<b>b</b>c</p>")
}

@(test)
html_edit_delete_mixed_content_child_and_attr_swap :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// 1. Deleting child element in mixed content collapses `<p>` to scalar text or coalesces adjacent `#text`.
	cases := [?][2]string{
		{"<p>a<b>b</b></p>", "<p>a</p>"},
		{"<p>a<b>b</b>c</p>", "<p>ac</p>"},
		{"<p>a<b>b</b>c<i>d</i></p>", "<p>ac<i>d</i></p>"},
		{"<p><b>b</b></p>", "<p></p>"},
	}
	for c in cases {
		out, err := edited(c[0], proc(ov: ^html.Overlay, d: ^html.Document) -> html.Edit_Error {
			hp := edit.handle_for_base(ov, at_node(d, "p")) or_return
			return edit.del_member(ov, hp, "b")
		})
		testing.expectf(t, err == nil, "delete b in %q failed: %v", c[0], err)
		testing.expect_value(t, out, c[1])
	}

	// 2. Swapping repeated sibling elements with attributes moves attributes with elements.
	out, err := edited(`<div><v a="1">1</v><v a="2">2</v></div>`, proc(ov: ^html.Overlay, d: ^html.Document) -> html.Edit_Error {
		div_n := at_node(d, "div")
		it, p, _ := tape.children(tape.Reader{doc = d}, div_n, context.temp_allocator, .Group)
		defer tape.destroy_children(&it)
		if p != .Found { return edit.refuse(.Bad_Handle, "missing div children") }
		_, v0, _ := tape.next_child(tape.Reader{doc = d}, &it, .Group)
		_, v1, _ := tape.next_child(tape.Reader{doc = d}, &it, .Group)
		h0 := edit.handle_for_base(ov, v0) or_return
		h1 := edit.handle_for_base(ov, v1) or_return
		edit.set(ov, h0, edit.val_base_ref(v1)) or_return
		return edit.set(ov, h1, edit.val_base_ref(v0))
	})
	testing.expectf(t, err == nil, "HTML attr swap failed: %v", err)
	testing.expect_value(t, out, `<div><v a="2">2</v><v a="1">1</v></div>`)
}


