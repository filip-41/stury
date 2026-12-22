// Format-free unit and regression tests for `lib/ops/css`: every selector family, case folding, scoping, path steps,
// faults, stack/step bounds, non-object container safety, and OOM sweeps.
package css_test

import "base:runtime"
import "core:strings"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/ops/css"
import "stury:testkit/util"

@(private = "file")
BOOK :: `<lib><book id="a" lang="en-GB" class="new  old"><title>A</title><note/></book><mag id="b"/><book id="c" lang="en"><title>C</title></book><book id="d" lang="fr" data-x="a b"/><!--c--><mag id="e">text</mag></lib>`

@(test)
book_selectors :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	md := mock_parse(BOOK)
	defer mock_doc_destroy(&md)
	Case :: struct {
		sel, want: string,
	}
	cases := [?]Case{
		// Types, ids, and classes.
		{"book", "book#a book#c book#d"},
		{"*", "lib book#a title note mag#b book#c title book#d mag#e"},
		{"#c", "book#c"},
		{"book#c, mag#b", "mag#b book#c"},
		{".old", "book#a"},
		{".new.old", "book#a"},
		{".ne", ""},
		{"Book", ""},
		// Attributes by each operator.
		{"[lang]", "book#a book#c book#d"},
		{"[lang=en]", "book#c"},
		{`[lang="EN" i]`, "book#c"},
		{`[lang="EN" s]`, ""},
		{"[lang|=en]", "book#a book#c"},
		{"[lang^=en]", "book#a book#c"},
		{"[lang$='GB']", "book#a"},
		{"[lang*=n-]", "book#a"},
		{`[lang*="N-" i]`, "book#a"},
		{"[data-x~=b]", "book#d"},
		{"[data-x~='a b']", ""},
		{"[lang^='']", ""},
		{`[id="\61"]`, "book#a"},
		// Combinators.
		{"lib title", "title title"},
		{"lib > title", ""},
		{"#a > *", "title note"},
		{"book + mag", "mag#b mag#e"},
		{"mag + book", "book#c"},
		{"#b ~ *", "book#c book#d mag#e"},
		{"lib>book~book title", "title"},
		// Logical pseudo-classes.
		{"book:not(#a, [lang=fr])", "book#c"},
		{":is(mag, #a) > title, :where(#d)", "title book#d"},
		{"book:has(> title)", "book#a book#c"},
		{"lib:has(note)", "lib"},
		{"*:has(+ mag)", "book#a book#d"},
		{"*:has(~ #e)", "book#a mag#b book#c book#d"},
		{"book:has(title + note)", "book#a"},
		{"book:not(:has(*))", "book#d"},
		{"lib:has(:not(mag))", "lib"},
		// Structural pseudo-classes.
		{":root", "lib"},
		{"lib > :first-child, lib > :last-child", "book#a mag#e"},
		{":only-child", "lib title"},
		{"lib > :first-of-type", "book#a mag#b"},
		{"lib > :last-of-type", "book#d mag#e"},
		{":only-of-type", "lib title note title"},
		{"lib > :nth-child(2n+1)", "book#a book#c mag#e"},
		{"lib > :nth-child(even)", "mag#b book#d"},
		{"lib > :nth-child(-n+2)", "book#a mag#b"},
		{"lib > :nth-last-child(2)", "book#d"},
		{"book:nth-of-type(2)", "book#c"},
		{"book:nth-last-of-type(n+2)", "book#a book#c"},
		{":nth-child(2 of [lang])", "book#c"},
		{":nth-last-child(1 of book)", "book#d"},
		{"lib > :nth-child(even of [lang])", "book#c"},
		{"lib > :nth-child(-n+2 of [lang])", "book#a book#c"},
		{"lib > :nth-child(0 of [lang])", ""},
		{"lib > :nth-child(3n of [lang])", "book#d"},
		{"lib > :nth-child(2n-2 of [lang])", "book#c"},
		{"lib > :nth-last-child(even of book)", "book#c"},
		{"lib > :nth-last-child(-n+2 of [lang])", "book#c book#d"},
		{"lib > :nth-child(-n)", ""},
		{"lib > :nth-child(0)", ""},
		{":empty", "note mag#b book#d"},
	}
	for c in cases {
		testing.expect_value(t, described(t, &md.doc, c.sel, tape.ROOT), c.want)
	}
}

@(test)
has_multi_sibling_relative_selectors :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	// Regression: `:has(+ ...)` must not break after 1st sibling when compound 1 is `+` or `~`.
	xml := `<r><a id="1"/><b id="2"/><c id="3"><d id="4"/></c><a id="5"/><x id="6"/><b id="7"/><c id="8"/></r>`
	testing.expect_value(t, matched(t, xml, "a:has(+ b + c)"), "a#1")
	testing.expect_value(t, matched(t, xml, "a:has(+ b ~ c)"), "a#1")
	testing.expect_value(t, matched(t, xml, "a:has(+ b + c > d)"), "a#1")
	testing.expect_value(t, matched(t, xml, "a:has(+ b + c d)"), "a#1")
	testing.expect_value(t, matched(t, xml, "b:has(+ c > d)"), "b#2")
	testing.expect_value(t, matched(t, xml, "a:has(~ b + c)"), "a#1 a#5")
	testing.expect_value(t, matched(t, xml, "a:has(+ x + b + c)"), "a#5")
	// Direct child 1-compound `:has(> s)` must not match grandchildren.
	testing.expect_value(t, matched(t, `<r><a id="1"><b id="2"><c id="3"/></b></a></r>`, "a:has(> c)"), "")
	testing.expect_value(t, matched(t, `<r><a id="1"><b id="2"><c id="3"/></b></a></r>`, "a:has(> b)"), "a#1")
}

@(test)
escaped_pseudos_and_lexical_boundaries :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	md := mock_parse(BOOK)
	defer mock_doc_destroy(&md)
	// Escaped pseudo-class names decode properly.
	testing.expect_value(t, described(t, &md.doc, `:\72 oot`, tape.ROOT), "lib")
	testing.expect_value(t, described(t, &md.doc, `book:n\6f t(#a, #d)`, tape.ROOT), "book#c")
	testing.expect_value(t, described(t, &md.doc, `lib > :\66 irst-child`, tape.ROOT), "book#a")
	refused(t, `:\62 efore`, .Pseudo_Element, 0)
	refused(t, `:\66 oo`, .Pseudo_Class, 0)
	refused(t, `:\61 aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa`, .Pseudo_Class, 0)

	// Escape after `of`, `i`/`s`, `odd`/`even` must not split an identifier.
	refused(t, `:nth-child(2n+1 of\61)`, .Syntax, 16)
	refused(t, `[lang="en" i\61]`, .Syntax, 11)
	refused(t, `:nth-child(odd\61)`, .Syntax, 11)
	refused(t, `:nth-child(even\61)`, .Syntax, 11)

	// Namespace syntax boundaries: valid `*|`, `|`, `p|` compile; `[|=a]`/`[*=a]`/`|=` are syntax faults.
	for valid_ns in ([?]string{"[  svg|href]", "[|a]", "[*|a]", "svg|a", "*|a", "|a", "*|*", "|*", "svg|*"}) {
		sel, err := css.compile(valid_ns)
		testing.expectf(t, err == nil, "expected %q to compile, got %v", valid_ns, err)
		css.destroy(&sel)
	}
	refused(t, `[|=a]`, .Syntax, 1)
	refused(t, `[*=a]`, .Syntax, 1)
	refused(t, `|=`, .Syntax, 0)
	refused(t, `[*|*]`, .Syntax, 3)
	refused(t, `[|]`, .Syntax, 2)
	refused(t, `svg|`, .None, 4)

	// Nested `:has(:has(...))` rejected directly, while forgiving `:is()` inside `:has()` drops invalid `:has(c)`.
	refused(t, `a:has(:has(b))`, .Syntax, 6)
	testing.expect_value(t, matched(t, `<a><b><c/></b></a>`, `a:has(b:is(:has(c)))`), "")
	testing.expect_value(t, matched(t, `<a><b class="ok"><c/></b></a>`, `a:has(b:is(:has(c), .ok))`), "a")

	// Raw NUL and escaped NUL decode to U+FFFD in names and strings without shifting offsets.
	nul_xml := "<r><x id=\"A\uFFFD\" data-n=\"\uFFFD\"/></r>"
	testing.expect_value(t, matched(t, nul_xml, "[data-n=\"\x00\"]"), "x#A\uFFFD")
	testing.expect_value(t, matched(t, nul_xml, "[data-n=\"\\\x00\"]"), "x#A\uFFFD")
	testing.expect_value(t, matched(t, nul_xml, "#A\x00"), "x#A\uFFFD")
}

@(test)
text_is_no_element :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	text := `<p>one<b>two</b>three<i/>four</p>`
	testing.expect_value(t, matched(t, text, "p > *"), "b i")
	testing.expect_value(t, matched(t, text, "b + i"), "i")
	testing.expect_value(t, matched(t, text, "b:first-child, i:last-child"), "b i")
	testing.expect_value(t, matched(t, text, "p:empty, i:empty"), "i")
}

@(test)
names_fold_when_the_options_say_so :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	text := `<DIV ID="x" Class="Big"><P>a</P><svg viewBox="0 0 1 1"><foreignObject/></svg></DIV>`
	folded := MOCK_OPTIONS
	folded.fold = true
	testing.expect_value(t, matched(t, text, "div > p", folded), "P")
	testing.expect_value(t, matched(t, text, "DIV[CLASS=Big]", folded), "DIV")
	testing.expect_value(t, matched(t, text, ".big", folded), "")
	testing.expect_value(t, matched(t, text, "[viewbox]", folded), "svg")
	testing.expect_value(t, matched(t, text, "foreignobject", folded), "foreignObject")
	testing.expect_value(t, matched(t, text, "div > p"), "")
	testing.expect_value(t, matched(t, text, "[viewbox]"), "")
}

@(test)
multi_root_fragment_has_no_root :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	testing.expect_value(t, matched(t, `<a id="1"/><b id="2"/><c id="3"/>`, ":root"), "")
	testing.expect_value(t, matched(t, `text<a id="1"/>more`, ":root"), "a#1")
}

@(test)
a_select_reaches_inside_its_node :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	md := mock_parse(BOOK)
	defer mock_doc_destroy(&md)
	first, _ := css.compile("#c")
	defer css.destroy(&first)
	found, err := css.select(&md.doc, tape.ROOT, &first, MOCK_OPTIONS)
	defer css.destroy_found(&found)
	if !testing.expect_value(t, err, nil) || !testing.expect_value(t, len(found.matches), 1) {
		return
	}
	inside := found.matches[0].value
	testing.expect_value(t, described(t, &md.doc, "*", inside), "title")
	testing.expect_value(t, described(t, &md.doc, "lib > book > title", inside), "title")
	testing.expect_value(t, described(t, &md.doc, "book", inside), "")
	testing.expect_value(t, described(t, &md.doc, "title:only-child", inside + 1), "")
}

@(test)
non_object_tabular_and_oob_from_do_not_panic :: proc(t: ^testing.T) {
	util.deadline(t)
	sel, serr := css.compile("*")
	testing.expect_value(t, serr, nil)
	defer css.destroy(&sel)

	// `.Array` root with `from = 0` and `from = 1`.
	arr_nodes := [?]tape.Node{
		{lo = 0, n = 3, kind = .Array, role = .Value, spelling = 2},
		{lo = 1, n = 1, kind = .Number, role = .Value},
		{lo = 3, n = 1, kind = .Number, role = .Value},
	}
	arr_doc := tape.Document{src = transmute([]u8)string("[1,2]"), nodes = arr_nodes[:], format = &MOCK_MARKUP_FMT}
	for from in ([]tape.Node_Index{0, 1, 2, 99, tape.NO_NODE}) {
		f, err := css.select(&arr_doc, from, &sel, MOCK_OPTIONS)
		testing.expect_value(t, err, nil)
		testing.expect_value(t, len(f.matches), 0)
		css.destroy_found(&f)
	}

	// Object containing `.Array` child with `from` inside the array.
	mix_nodes := [?]tape.Node{
		{lo = 0, n = 5, kind = .Object, role = .Value, spelling = 1},
		{lo = 1, n = 1, kind = .String, role = .Key},
		{lo = 4, n = 3, kind = .Array, role = .Value, spelling = 2},
		{lo = 5, n = 1, kind = .Number, role = .Value},
		{lo = 7, n = 1, kind = .Number, role = .Value},
	}
	mix_doc := tape.Document{src = transmute([]u8)string(`{"a":[1,2]}`), nodes = mix_nodes[:], format = &MOCK_MARKUP_FMT}
	f_arr, err_arr := css.select(&mix_doc, 3, &sel, MOCK_OPTIONS)
	testing.expect_value(t, err_arr, nil)
	testing.expect_value(t, len(f_arr.matches), 0)
	css.destroy_found(&f_arr)

	// Tabular document returns empty cleanly.
	tab_ext := tape.Doc_Ext{format = tape.Tabular_Ext{}}
	tab_doc := tape.Document{src = transmute([]u8)string("a,b\n1,2"), nodes = mix_nodes[:], ext = &tab_ext, format = &MOCK_MARKUP_FMT}
	f_tab, err_tab := css.select(&tab_doc, tape.ROOT, &sel, MOCK_OPTIONS)
	testing.expect_value(t, err_tab, nil)
	testing.expect_value(t, len(f_tab.matches), 0)
	css.destroy_found(&f_tab)

	// `from == tape.NO_NODE` on a borrowed partial document must not crash `subtree_has_partial` (wasm32 signed cast).
	part: tape.Partial
	part_doc := mix_doc
	part_doc.flags = {.Borrowed}
	part_doc.partial = &part
	f_no, err_no := css.select(&part_doc, tape.NO_NODE, &sel, MOCK_OPTIONS)
	testing.expect_value(t, err_no, nil)
	testing.expect(t, !f_no.partial)
	testing.expect_value(t, len(f_no.matches), 0)
	css.destroy_found(&f_no)

	// Grouped repeated-element `.Array` (`<r><a><b id="1"/></a><a><b id="2"/></a><c/></r>` where `a` holds `[e0, e1]`).
	gsrc := transmute([]u8)string("rabid12c")
	gnodes := [?]tape.Node{
		{lo = 0, n = 11, kind = .Object, role = .Value, spelling = 2},
		{lo = 0, n = 1, kind = .String, role = .Key},
		{lo = 0, n = 10, kind = .Object, role = .Value, spelling = 2},
		{lo = 1, n = 1, kind = .String, role = .Key},
		{lo = 1, n = 7, kind = .Array, role = .Value, spelling = 2},
		{lo = 1, n = 3, kind = .Object, role = .Value, spelling = 1},
		{lo = 2, n = 1, kind = .String, role = .Key},
		{lo = 2, n = 0, kind = .Null, role = .Value},
		{lo = 1, n = 3, kind = .Object, role = .Value, spelling = 1},
		{lo = 2, n = 1, kind = .String, role = .Key},
		{lo = 2, n = 0, kind = .Null, role = .Value},
		{lo = 7, n = 1, kind = .String, role = .Key},
		{lo = 7, n = 0, kind = .Null, role = .Value},
	}
	gnodes[0].n = u32(len(gnodes))
	gnodes[2].n = u32(len(gnodes) - 2)
	gdoc := tape.Document{src = gsrc, nodes = gnodes[:], format = &MOCK_MARKUP_FMT}
	testing.expect_value(t, described(t, &gdoc, "a b", tape.ROOT), "b b")
	testing.expect_value(t, described(t, &gdoc, "r > *", tape.ROOT), "a a c")
	testing.expect_value(t, described(t, &gdoc, "r > :nth-child(3)", tape.ROOT), "c")
}

@(test)
partial_ancestors_and_cut_docs_are_reported_partial :: proc(t: ^testing.T) {
	util.deadline(t)
	md := mock_parse(`<r><a><b/></a></r>`)
	defer mock_doc_destroy(&md)
	sel, serr := css.compile("b")
	testing.expect_value(t, serr, nil)
	defer css.destroy(&sel)

	// Mark root `.Object` with `CONTAINER_PARTIAL` while child `<a>` is complete; selecting from `<a>` must report partial.
	part: tape.Partial
	pdoc := md.doc
	pdoc.flags = {.Borrowed}
	pdoc.partial = &part
	nodes_copy := make([]tape.Node, len(md.nodes))
	defer delete(nodes_copy)
	copy(nodes_copy, md.nodes[:])
	nodes_copy[0].spelling |= tape.CONTAINER_PARTIAL
	pdoc.nodes = nodes_copy

	// Node 4 is the value of `<a>` (0=root, 1=r-key, 2=r-val, 3=a-key, 4=a-val).
	found, err := css.select(&pdoc, 4, &sel, MOCK_OPTIONS)
	testing.expect_value(t, err, nil)
	testing.expect(t, found.partial)
	testing.expect_value(t, len(found.matches), 0)
	css.destroy_found(&found)

	// `.Cut` flag with `partial == nil` must also report partial.
	cdoc := md.doc
	cdoc.flags = {.Cut}
	cfound, cerr := css.select(&cdoc, tape.ROOT, &sel, MOCK_OPTIONS)
	testing.expect_value(t, cerr, nil)
	testing.expect(t, cfound.partial)
	css.destroy_found(&cfound)

	// Sibling container outside `[from, node_after(from))` marked `CONTAINER_PARTIAL` must report partial when inspected.
	smd := mock_parse(`<r><x><z/></x><y><d/></y></r>`)
	defer mock_doc_destroy(&smd)
	sdoc := smd.doc
	sdoc.flags = {.Borrowed}
	sdoc.partial = &part
	snodes := make([]tape.Node, len(smd.nodes))
	defer delete(snodes)
	copy(snodes, smd.nodes[:])
	snodes[4].spelling |= tape.CONTAINER_PARTIAL
	sdoc.nodes = snodes
	ssel, _ := css.compile("x:not(:has(w)) + y > d")
	defer css.destroy(&ssel)
	sfound, serr2 := css.select(&sdoc, 8, &ssel, MOCK_OPTIONS)
	defer css.destroy_found(&sfound)
	testing.expect(t, serr2 == nil && sfound.partial && len(sfound.matches) == 0)
}

@(private = "file")
paths :: proc(t: ^testing.T, text, selector: string, loc := #caller_location) -> string {
	md := mock_parse(text)
	defer mock_doc_destroy(&md)
	sel, err := css.compile(selector)
	if !testing.expectf(t, err == nil, "%q: %v", selector, err, loc = loc) {
		return ""
	}
	defer css.destroy(&sel)
	found, e := css.select(&md.doc, tape.ROOT, &sel, MOCK_OPTIONS)
	testing.expect_value(t, e, nil, loc = loc)
	defer css.destroy_found(&found)
	b := strings.builder_make(context.temp_allocator)
	for match, i in found.matches {
		if i > 0 {
			strings.write_byte(&b, ' ')
		}
		for step in css.steps_of(&found, match) {
			strings.write_byte(&b, '/')
			strings.write_string(&b, token_str(&md.doc, md.doc.nodes[step.key]))
			if step.index >= 0 {
				strings.write_byte(&b, '[')
				strings.write_int(&b, int(step.index))
				strings.write_byte(&b, ']')
			}
		}
	}
	return strings.to_string(b)
}

@(test)
paths_count_repeated_names_and_shared_ancestors :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	testing.expect_value(t, paths(t, BOOK, "title"), "/lib/book[0]/title /lib/book[1]/title")
	testing.expect_value(t, paths(t, BOOK, "mag, #c > title"), "/lib/mag[0] /lib/book[1]/title /lib/mag[1]")
	testing.expect_value(t, paths(t, BOOK, ":root"), "/lib")
	testing.expect_value(t, paths(t, `<r><a/><b/><a/><a/></r>`, "a:last-child, b"), "/r/b /r/a[2]")
	testing.expect_value(t, paths(t, `<r><a/><b/><a/><a/></r>`, "a"), "/r/a[0] /r/a[1] /r/a[2]")

	// Shared ancestor `<b>` behind many `<x/>` siblings exercises `group_index` cache hit (`at.value == run.value`).
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "<r>")
	for _ in 0 ..< 1000 {
		strings.write_string(&b, "<x/>")
	}
	strings.write_string(&b, "<b>")
	for _ in 0 ..< 1000 {
		strings.write_string(&b, "<c/>")
	}
	strings.write_string(&b, "</b></r>")
	md := mock_parse(strings.to_string(b))
	defer mock_doc_destroy(&md)
	sel, _ := css.compile("c")
	defer css.destroy(&sel)
	found, err := css.select(&md.doc, tape.ROOT, &sel, MOCK_OPTIONS)
	defer css.destroy_found(&found)
	testing.expect_value(t, err, nil)
	if testing.expect_value(t, len(found.matches), 1000) {
		last := css.steps_of(&found, found.matches[999])
		testing.expect_value(t, len(last), 3)
		testing.expect_value(t, last[1].index, i32(-1))
		testing.expect_value(t, last[2].index, i32(999))
	}
}

@(test)
paths_through_long_runs_of_siblings :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "<r>")
	for _ in 0 ..< 2000 {
		strings.write_string(&b, "<i><j/><k/><j/></i><o/>")
	}
	strings.write_string(&b, "</r>")
	md := mock_parse(strings.to_string(b))
	defer mock_doc_destroy(&md)
	sel, _ := css.compile("j + k + j")
	defer css.destroy(&sel)
	found, err := css.select(&md.doc, tape.ROOT, &sel, MOCK_OPTIONS)
	defer css.destroy_found(&found)
	testing.expect_value(t, err, nil)
	if testing.expect_value(t, len(found.matches), 2000) {
		last := css.steps_of(&found, found.matches[1999])
		testing.expect_value(t, len(last), 3)
		testing.expect_value(t, last[1].index, i32(1999))
		testing.expect_value(t, last[2].index, i32(1))
	}
}

@(test)
faults_and_cumulative_nesting_bounds :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	for tc in ([?]struct { sel: string, detail: css.Detail, at: u64 }{
		{"", .None, 0}, {"a,", .None, 2}, {"a >", .None, 3}, {"a[b", .None, 3},
		{"a[b=]", .Syntax, 4}, {"a[b=c x]", .Syntax, 6}, {"a:hover", .Pseudo_Class, 1},
		{"a:is(b):focus-within", .Pseudo_Class, 7}, {"p:nth-child(2n+)", .Syntax, 15},
		{"p::before", .Pseudo_Element, 1}, {"p:first-line", .Pseudo_Element, 1},
		{"a::", .Pseudo_Element, 1}, {"#1a", .Syntax, 1}, {"a)", .Syntax, 1}, {":has()", .Syntax, 5},
	}) {
		refused(t, tc.sel, tc.detail, tc.at)
	}

	// Nesting past MAX_NESTING, flat/nested/tail compounds past MAX_COMPOUNDS.
	deep := strings.builder_make(context.temp_allocator)
	for _ in 0 ..< css.MAX_NESTING + 1 {
		strings.write_string(&deep, ":not(")
	}
	strings.write_string(&deep, "a")
	for _ in 0 ..< css.MAX_NESTING + 1 {
		strings.write_byte(&deep, ')')
	}
	long := strings.repeat("a ", css.MAX_COMPOUNDS + 1, context.temp_allocator)
	half := strings.repeat("a ", 130, context.temp_allocator)
	nested_over := strings.concatenate({half, ":is(", half, "b)"}, context.temp_allocator)
	head_nested := strings.concatenate({":is(a b)", strings.repeat(" c", 255, context.temp_allocator)}, context.temp_allocator)
	for bad in ([?]string{strings.to_string(deep), long, nested_over, head_nested}) {
		sel, err := css.compile(bad)
		css.destroy(&sel)
		f, ok := err.(tape.Fault)
		testing.expect(t, ok && css.Detail(f.detail) == .Nesting)
	}

	// Exact MAX_COMPOUNDS still compiles cleanly.
	exact := strings.concatenate({strings.repeat("a ", css.MAX_COMPOUNDS - 1, context.temp_allocator), "a"}, context.temp_allocator)
	sel, err := css.compile(exact)
	testing.expect_value(t, err, nil)
	css.destroy(&sel)
}

@(private = "file")
expect_steps_exceeded :: proc(t: ^testing.T, doc: ^tape.Document, from: tape.Node_Index, sel_text: string, opts: css.Options, loc := #caller_location) {
	sel, cerr := css.compile(sel_text)
	testing.expect_value(t, cerr, nil, loc = loc)
	defer css.destroy(&sel)
	found, err := css.select(doc, from, &sel, opts)
	defer css.destroy_found(&found)
	exc, is_exc := err.(tape.Exceeded)
	testing.expectf(t, is_exc && exc.kind == .Steps, "%q: expected Steps exceeded, got %v", sel_text, err, loc = loc)
}

@(test)
backtracking_step_budget_and_cancellation :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	// Build 40 nested `<a>` elements ending in `<b/>` (under `<c>`, no `<d>`).
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "<c>")
	for _ in 0 ..< 40 {
		strings.write_string(&b, "<a>")
	}
	strings.write_string(&b, "<b/>")
	for _ in 0 ..< 40 {
		strings.write_string(&b, "</a>")
	}
	strings.write_string(&b, "</c>")
	md := mock_parse(strings.to_string(b))
	defer mock_doc_destroy(&md)

	// Pure `.Descendant` chain finishes fast via dominance; alternating `a > a` still hits step cap / cancellation.
	greedy_sel := strings.concatenate({"d ", strings.repeat("a ", 20, context.temp_allocator), "b"}, context.temp_allocator)
	testing.expect_value(t, described(t, &md.doc, greedy_sel, tape.ROOT, {no_paths = true, budget = {steps = 500}}), "")

	sel_text := strings.concatenate({"d ", strings.repeat("a > a ", 10, context.temp_allocator), "b"}, context.temp_allocator)
	opts := MOCK_OPTIONS
	opts.budget.steps = 5_000
	expect_steps_exceeded(t, &md.doc, tape.ROOT, sel_text, opts)

	cancel_flag := u32(1)
	opts_cancel := MOCK_OPTIONS
	opts_cancel.cancel = &cancel_flag
	expect_steps_exceeded(t, &md.doc, tape.ROOT, sel_text, opts_cancel)
}

@(test)
long_decoded_names_and_values_use_scratch :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	long_tag := strings.repeat("t", 80, context.temp_allocator)
	long_val := strings.concatenate({strings.repeat("x", 150, context.temp_allocator), "NEEDLE", strings.repeat("y", 150, context.temp_allocator)}, context.temp_allocator)
	xml := strings.concatenate({"<r><", long_tag, ` data="`, long_val, `"/></r>`}, context.temp_allocator)
	md := mock_parse(xml)
	defer mock_doc_destroy(&md)
	// Force `SPELLING_DECODE` on the long key and attribute fact to exercise `non_zero_resize(&m.scratch, ...)`.
	md.nodes[3].spelling |= tape.SPELLING_DECODE
	md.facts[0].marks += {.Decodes}

	sel_cs := strings.concatenate({long_tag, `[data*="NEEDLE"]`}, context.temp_allocator)
	sel_ci := strings.concatenate({long_tag, `[data*="needle" i]`}, context.temp_allocator)
	testing.expect_value(t, described(t, &md.doc, sel_cs, tape.ROOT), long_tag)
	testing.expect_value(t, described(t, &md.doc, sel_ci, tape.ROOT), long_tag)

	// Two >64B decoded names in the same namespace must not alias `m.scratch` during `:nth-of-type`.
	la := strings.concatenate({strings.repeat("p", 70, context.temp_allocator), "a"}, context.temp_allocator)
	lb := strings.concatenate({strings.repeat("p", 70, context.temp_allocator), "b"}, context.temp_allocator)
	md_nt := mock_parse(strings.concatenate({`<r xmlns="urn:x"><`, la, `/><`, lb, `/></r>`}, context.temp_allocator))
	defer mock_doc_destroy(&md_nt)
	md_nt.nodes[3].spelling |= tape.SPELLING_DECODE
	md_nt.nodes[5].spelling |= tape.SPELLING_DECODE
	testing.expect_value(t, described(t, &md_nt.doc, ":nth-of-type(1)", tape.ROOT), strings.concatenate({"r ", la, " ", lb}, context.temp_allocator))
	testing.expect_value(t, described(t, &md_nt.doc, ":nth-of-type(2)", tape.ROOT), "")

	// >64B decoded prefixed attribute name + >256B decoded `xmlns:` value must not dangle `apfx`.
	lp := strings.repeat("q", 70, context.temp_allocator)
	md_ns := mock_parse(strings.concatenate({`<r xmlns:`, lp, `="urn:ok" `, lp, `:attr="1" data-pad="`, long_val, `"/>`}, context.temp_allocator))
	defer mock_doc_destroy(&md_ns)
	md_ns.facts[0].marks += {.Decodes}
	md_ns.facts[1].marks += {.Decodes}
	testing.expect_value(t, described(t, &md_ns.doc, strings.concatenate({"[", lp, `|attr="1"]`}, context.temp_allocator), tape.ROOT), "r")
	testing.expect_value(t, described(t, &md_ns.doc, strings.concatenate({"[", lp, `x|attr="1"]`}, context.temp_allocator), tape.ROOT), "")
}

@(private = "file")
Select_Job :: struct {
	doc:      ^tape.Document,
	selector: string,
}

@(private = "file")
select_with :: proc(data: rawptr, allocator: runtime.Allocator) {
	job := (^Select_Job)(data)
	sel, err := css.compile(job.selector, allocator)
	defer css.destroy(&sel)
	if err != nil {
		return
	}
	found, e := css.select(job.doc, tape.ROOT, &sel, MOCK_OPTIONS, allocator)
	if e == nil {
		css.destroy_found(&found)
	}
}

@(test)
a_refused_allocation_leaves_nothing_behind :: proc(t: ^testing.T) {
	util.deadline(t)
	md := mock_parse(BOOK)
	defer mock_doc_destroy(&md)
	for selector in ([]string{"book:has(> title), lib > :nth-last-child(2 of [id])", "#a ~ * title", "book:has(+ mag)"}) {
		job := Select_Job{&md.doc, selector}
		sweep := util.sweep_failures(select_with, &job)
		testing.expectf(t, sweep.bad == 0 && sweep.refused > 0, "%q: %v", selector, sweep)
	}
}

@(test)
no_paths_skips_steps :: proc(t: ^testing.T) {
	util.deadline(t)
	md := mock_parse(BOOK)
	defer mock_doc_destroy(&md)
	sel, err := css.compile("book title, book > p", context.allocator)
	defer css.destroy(&sel)
	testing.expect(t, err == nil)

	with_paths, e1 := css.select(&md.doc, tape.ROOT, &sel, MOCK_OPTIONS)
	defer css.destroy_found(&with_paths)
	testing.expect(t, e1 == nil)

	opts := MOCK_OPTIONS
	opts.no_paths = true
	no_paths, e2 := css.select(&md.doc, tape.ROOT, &sel, opts)
	defer css.destroy_found(&no_paths)
	testing.expect(t, e2 == nil)

	testing.expect_value(t, len(no_paths.matches), len(with_paths.matches))
	testing.expect_value(t, len(no_paths.steps), 0)
	for i in 0 ..< min(len(no_paths.matches), len(with_paths.matches)) {
		testing.expect_value(t, no_paths.matches[i].value, with_paths.matches[i].value)
		testing.expect_value(t, len(css.steps_of(&no_paths, no_paths.matches[i])), 0)
	}
}

@(test)
nth_large_coefficients_exact_reduction :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	md := mock_parse(BOOK)
	defer mock_doc_destroy(&md)

	// Exact `u128` streaming mod for `|A| <= 10^15` with large `|B|`; `|A| > 10^15` and huge `|B|` match nothing.
	testing.expect_value(t, described(t, &md.doc, "lib > :nth-child(3n-1000000000000000000000000000000)", tape.ROOT), "mag#b mag#e")
	testing.expect_value(t, described(t, &md.doc, "lib > :nth-child(-3n+1000000000000000000000000000000)", tape.ROOT), "book#a book#d")
	testing.expect_value(t, described(t, &md.doc, "lib > :nth-child(1000000000000000000000000000000n+2)", tape.ROOT), "")
	testing.expect_value(t, described(t, &md.doc, "lib > :nth-child(0n+1000000000000000000000000000000)", tape.ROOT), "")
	testing.expect_value(t, described(t, &md.doc, "lib > :nth-child(00000000000000000002n+00000000000000000001)", tape.ROOT), "book#a book#c mag#e")
	// 2,000-digit coefficients rejected cleanly with zero heap allocation.
	d2k := strings.repeat("9", 2000, context.temp_allocator)
	testing.expect_value(t, described(t, &md.doc, strings.concatenate({"lib > :nth-child(", d2k, "n-", d2k, ")"}, context.temp_allocator), tape.ROOT), "")
	testing.expect_value(t, described(t, &md.doc, strings.concatenate({"lib > :nth-child(3n-", d2k, ")"}, context.temp_allocator), tape.ROOT), "")
}

@(test)
sibling_scans_enforce_step_budget :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)

	// 500 `<a>` siblings: `a:nth-last-child(1)` checks the following sibling on every element (~1,000 steps > 700),
	// and `a:nth-last-child(2n+1)` / `a:nth-last-child(1 of b)` scan O(N^2) ~ 125,000 sibling steps.
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "<r>")
	for _ in 0 ..< 500 {
		strings.write_string(&b, "<a/>")
	}
	strings.write_string(&b, "</r>")
	md := mock_parse(strings.to_string(b))
	defer mock_doc_destroy(&md)

	tight_opts := MOCK_OPTIONS
	tight_opts.budget.steps = 700
	expect_steps_exceeded(t, &md.doc, tape.ROOT, "a:nth-last-child(1)", tight_opts)

	opts := MOCK_OPTIONS
	opts.budget.steps = 2_000
	expect_steps_exceeded(t, &md.doc, tape.ROOT, "a:nth-last-child(2n+1)", opts)
	expect_steps_exceeded(t, &md.doc, tape.ROOT, "a:nth-of-type(500)", opts)

	// Wide `group_index` rescan: 500 alternating `<a/><b/>` siblings matched by `*` with paths enabled.
	b2 := strings.builder_make(context.temp_allocator)
	strings.write_string(&b2, "<r>")
	for _ in 0 ..< 500 {
		strings.write_string(&b2, "<a/><b/>")
	}
	strings.write_string(&b2, "</r>")
	md2 := mock_parse(strings.to_string(b2))
	defer mock_doc_destroy(&md2)
	expect_steps_exceeded(t, &md2.doc, tape.ROOT, "r > *", opts)

	// Wide `xmlns:` attribute list enforces step budget in `attr_ns_matches`.
	bx := strings.builder_make(context.temp_allocator)
	strings.write_string(&bx, "<r")
	for _ in 0 ..< 250 {
		strings.write_string(&bx, ` xmlns:q="urn:q"`)
	}
	strings.write_string(&bx, ` svg:a="1"/>`)
	mdx := mock_parse(strings.to_string(bx))
	defer mock_doc_destroy(&mdx)
	expect_steps_exceeded(t, &mdx.doc, tape.ROOT, `[svg|a="1"]`, {no_paths = true, budget = {steps = 50}})

	// Many `#text` siblings enforce step budget in `walk_next`.
	md_txt := mock_parse(strings.concatenate({"<r>", strings.repeat("t<a/>", 600, context.temp_allocator), "</r>"}, context.temp_allocator))
	defer mock_doc_destroy(&md_txt)
	expect_steps_exceeded(t, &md_txt.doc, tape.ROOT, "z", {no_paths = true, budget = {steps = 1_000}})
}

@(test)
type_selectors_compare_names_of_every_length :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	xml := `<r><ab id="1"/><abc id="2"/><abcdefgh id="3"/><abcdefghi id="4"/><abcdefghj id="5"/><x id="6"/></r>`
	for c in ([?]struct{ src, sel, want: string }{
		{xml, "ab", "ab#1"}, {xml, "abc", "abc#2"}, {xml, "abcdefgh", "abcdefgh#3"},
		{xml, "abcdefghi", "abcdefghi#4"}, {xml, "abcdefghj", "abcdefghj#5"},
		{xml, "abcdefg", ""}, {xml, "abcdefghk", ""}, {xml, "x, ab", "ab#1 x#6"},
		{"<ab/>", "ab", "ab"}, {"<ab/>", "abc", ""},
	}) {
		testing.expect_value(t, matched(t, c.src, c.sel), c.want)
	}
}

// Container keys (`[1, 2]` / `{"k": 3}`) inside an `.Object` must advance past their subtree in both
// `next_element` and `start` without misinterpreting key children as element values.
@(test)
container_keys_do_not_corrupt_select_or_partial_ancestors :: proc(t: ^testing.T) {
	util.deadline(t)

	src := transmute([]u8)string("12divinsidek3skipphit")
	nodes := [?]tape.Node{
		{lo = 0, n = 13, kind = .Object, role = .Value, spelling = 3},
		// Member 0: container key `[1, 2]` -> value `{div: "inside"}`
		{lo = 0, n = 3, kind = .Array, role = .Key, spelling = 2},
		{lo = 0, n = 1, kind = .Number, role = .Value},
		{lo = 1, n = 1, kind = .Number, role = .Value},
		{lo = 2, n = 3, kind = .Object, role = .Value, spelling = 1},
		{lo = 2, n = 3, kind = .String, role = .Key},
		{lo = 5, n = 6, kind = .String, role = .Value},
		// Member 1: container key `{"k": 3}` -> value `"skip"`
		{lo = 11, n = 3, kind = .Object, role = .Key, spelling = 1},
		{lo = 11, n = 1, kind = .String, role = .Key},
		{lo = 12, n = 1, kind = .Number, role = .Value},
		{lo = 13, n = 4, kind = .String, role = .Value},
		// Member 2: scalar key `"p"` (index 11) -> value `"hit"` (index 12)
		{lo = 17, n = 1, kind = .String, role = .Key},
		{lo = 18, n = 3, kind = .String, role = .Value},
	}
	doc := tape.Document{src = src, nodes = nodes[:], format = &MOCK_MARKUP_FMT}

	sel_p, ep := css.compile("p")
	testing.expect_value(t, ep, nil)
	defer css.destroy(&sel_p)
	found_p, err_p := css.select(&doc, tape.ROOT, &sel_p, MOCK_OPTIONS)
	testing.expect_value(t, err_p, nil)
	defer css.destroy_found(&found_p)
	testing.expect_value(t, len(found_p.matches), 1)
	if len(found_p.matches) == 1 {
		testing.expect_value(t, found_p.matches[0].value, tape.Node_Index(12))
	}

	sel_all, ea := css.compile("*")
	testing.expect_value(t, ea, nil)
	defer css.destroy(&sel_all)
	found_all, err_all := css.select(&doc, tape.ROOT, &sel_all, MOCK_OPTIONS)
	testing.expect_value(t, err_all, nil)
	defer css.destroy_found(&found_all)
	testing.expect_value(t, len(found_all.matches), 1)
	if len(found_all.matches) == 1 {
		testing.expect_value(t, found_all.matches[0].value, tape.Node_Index(12))
	}

	// Borrowed partial doc with `CONTAINER_PARTIAL` on an enclosing container after container keys:
	// `ancestors_have_partial` must step past container keys cleanly to detect partial ancestors of `from`.
	pinfo: tape.Partial
	pdoc := doc
	pdoc.partial = &pinfo
	pdoc.flags += {.Borrowed}
	// Mark member 0's value (`{div: "inside"}`, index 4) as partial, then select from node 6 (`"inside"`).
	pnodes := nodes
	pnodes[4].spelling |= tape.CONTAINER_PARTIAL
	pdoc.nodes = pnodes[:]
	found_part, err_part := css.select(&pdoc, tape.Node_Index(6), &sel_all, MOCK_OPTIONS)
	testing.expect_value(t, err_part, nil)
	defer css.destroy_found(&found_part)
	testing.expect(t, found_part.partial)
}

// `record()` must charge `take_step` for every emitted ancestor path step (even when cached in `m.runs`),
// preventing O(N^2) path recording on deep chains matching `*` from bypassing `opts.budget.steps`.
@(test)
deep_chain_record_enforces_step_budget :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)

	DEPTH :: 200
	b := strings.builder_make(context.temp_allocator)
	for _ in 0 ..< DEPTH {
		strings.write_string(&b, "<a>")
	}
	for _ in 0 ..< DEPTH {
		strings.write_string(&b, "</a>")
	}
	md := mock_parse(strings.to_string(b))
	defer mock_doc_destroy(&md)

	sel, err := css.compile("*")
	testing.expect_value(t, err, nil)
	defer css.destroy(&sel)

	// With paths enabled, 200-deep chain needs 200*201/2 = 20,100 recorded steps -> must trip budget=500.
	opts := MOCK_OPTIONS
	opts.budget.steps = 500
	expect_steps_exceeded(t, &md.doc, tape.ROOT, "*", opts)

	// With `no_paths = true`, only 200 match steps are taken -> succeeds within budget=500.
	opts.no_paths = true
	found_np, err_np := css.select(&md.doc, tape.ROOT, &sel, opts)
	defer css.destroy_found(&found_np)
	testing.expect_value(t, err_np, nil)
	testing.expect_value(t, len(found_np.matches), DEPTH)
}

// OOM while decoding a >256-byte escaped attribute/text into `m.scratch` returns `""` and sets `m.err`;
// `select` must propagate `.Out_Of_Memory` and NEVER record a false match for `[attr=""]` or `:empty`.
@(test)
oom_in_node_string_never_produces_false_match :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)

	long_val := strings.repeat("x&amp;", 60, context.temp_allocator) // 360 bytes (> 256-byte stack buf)
	xml := strings.concatenate({"<item data=\"", long_val, "\">", long_val, "</item>"}, context.temp_allocator)
	md := mock_parse(xml)
	defer mock_doc_destroy(&md)

	for sel_text in ([?]string{`[data=""]`, `:empty`}) {
		sel, cerr := css.compile(sel_text)
		testing.expect_value(t, cerr, nil)
		defer css.destroy(&sel)

		// Under normal allocator, neither selector matches the non-empty element.
		ok_found, ok_err := css.select(&md.doc, tape.ROOT, &sel, MOCK_OPTIONS)
		testing.expect_value(t, ok_err, nil)
		testing.expect_value(t, len(ok_found.matches), 0)
		css.destroy_found(&ok_found)

		// Under failing allocator at every allocation point, must NEVER return `(matches > 0, nil)`.
		saw_oom := false
		for fail_at in 0 ..< 16 {
			f := util.Failing{backing = context.allocator, fail_at = fail_at}
			fa := util.failing_allocator(&f)
			got, gerr := css.select(&md.doc, tape.ROOT, &sel, MOCK_OPTIONS, fa)
			if gerr != nil {
				testing.expect_value(t, gerr, tape.Error(runtime.Allocator_Error.Out_Of_Memory))
				testing.expect_value(t, len(got.matches), 0)
				saw_oom = true
			} else {
				testing.expectf(t, len(got.matches) == 0, "%s falsely matched on OOM at fail_at=%d", sel_text, fail_at)
			}
			css.destroy_found(&got)
		}
		testing.expectf(t, saw_oom, "%s: expected at least one OOM failure", sel_text)
	}
}

@(test)
start_walk_enforces_step_budget_and_empty_object_matches_empty :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)

	// Wide parent where `from` is the 500th child: `start()` must charge `budget.steps`.
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "<r>")
	for _ in 0 ..< 499 {
		strings.write_string(&b, "<a/>")
	}
	strings.write_string(&b, "<b><c/></b></r>")
	md := mock_parse(strings.to_string(b))
	defer mock_doc_destroy(&md)

	sel_b, e0 := css.compile("b")
	testing.expect_value(t, e0, nil)
	defer css.destroy(&sel_b)
	fb, e1 := css.select(&md.doc, tape.ROOT, &sel_b, {no_paths = true})
	testing.expect_value(t, e1, nil)
	defer css.destroy_found(&fb)
	if !testing.expect_value(t, len(fb.matches), 1) {
		return
	}
	from_b := fb.matches[0].value

	tight := MOCK_OPTIONS
	tight.budget.steps = 100
	expect_steps_exceeded(t, &md.doc, from_b, "c", tight)

	// Empty `.Object` element (`v.n == 1`) matches `:empty`, non-empty `.Object` does not.
	empty_obj_src := transmute([]u8)string("ab")
	empty_obj_nodes := [?]tape.Node{
		{lo = 0, n = 5, kind = .Object, role = .Value, spelling = 2},
		{lo = 0, n = 1, kind = .String, role = .Key},
		{lo = 0, n = 1, kind = .Object, role = .Value, spelling = 0},
		{lo = 1, n = 1, kind = .String, role = .Key},
		{lo = 1, n = 1, kind = .String, role = .Value},
	}
	empty_doc := tape.Document{src = empty_obj_src, nodes = empty_obj_nodes[:], format = &MOCK_MARKUP_FMT}
	sel_empty, e3 := css.compile(":empty")
	testing.expect_value(t, e3, nil)
	defer css.destroy(&sel_empty)
	fe, e4 := css.select(&empty_doc, tape.ROOT, &sel_empty, MOCK_OPTIONS)
	testing.expect_value(t, e4, nil)
	defer css.destroy_found(&fe)
	testing.expect_value(t, len(fe.matches), 1)
	if len(fe.matches) == 1 {
		testing.expect_value(t, fe.matches[0].value, tape.Node_Index(2))
	}
}

@(test)
namespace_selectors_comments_forgiving_and_html_case_folding :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)

	// S3-29: Namespace prefixes `*|`, `|`, `p|` on types, universals, and attributes.
	{
		xml_src := `<root xmlns="urn:def" xmlns:a="urn:a" xmlns:xlink="http://www.w3.org/1999/xlink">` +
			`<item id="d1" k="1" xlink:href="u1"/>` +
			`<a:item id="a1" a:k="2"/>` +
			`<item id="n1" xmlns="" k="3"/>` +
			`</root>`
		md := mock_parse(xml_src)
		defer mock_doc_destroy(&md)

		testing.expect_value(t, described(t, &md.doc, `*|item`, tape.ROOT), "item#d1 a:item#a1 item#n1")
		testing.expect_value(t, described(t, &md.doc, `|item`, tape.ROOT), "item#n1")
		testing.expect_value(t, described(t, &md.doc, `|*`, tape.ROOT), "item#n1")
		testing.expect_value(t, described(t, &md.doc, `*|*`, tape.ROOT), "root item#d1 a:item#a1 item#n1")
		testing.expect_value(t, described(t, &md.doc, `a|item`, tape.ROOT), "a:item#a1")
		testing.expect_value(t, described(t, &md.doc, `a|*`, tape.ROOT), "a:item#a1")
		testing.expect_value(t, described(t, &md.doc, `[*|k]`, tape.ROOT), "item#d1 a:item#a1 item#n1")
		testing.expect_value(t, described(t, &md.doc, `[|k]`, tape.ROOT), "item#d1 item#n1")
		testing.expect_value(t, described(t, &md.doc, `[xlink|href="u1"]`, tape.ROOT), "item#d1")
		testing.expect_value(t, described(t, &md.doc, `[a|k="2"]`, tape.ROOT), "a:item#a1")
		// Empty `xmlns:xlink=""` undeclares prefix and blocks outer declaration leak.
		md_undec := mock_parse(`<root xmlns:xlink="http://www.w3.org/1999/xlink"><child xmlns:xlink="" xlink:href="u"/></root>`)
		defer mock_doc_destroy(&md_undec)
		testing.expect_value(t, described(t, &md_undec.doc, `[xlink|href="u"]`, tape.ROOT), "")
	}

	// S3-30: CSS `/* ... */` comments and forgiving `:is()` / `:where()`.
	{
		src := `<div><p id="p1" class="a"><span id="s1" class="a"/><b id="b1" class="b"/></p></div>`
		md := mock_parse(src)
		defer mock_doc_destroy(&md)

		// `p/*x*/.a` is compound `p.a`; `p /*x*/ .a` is descendant `p .a`.
		testing.expect_value(t, described(t, &md.doc, `p/*x*/.a`, tape.ROOT), "p#p1")
		testing.expect_value(t, described(t, &md.doc, `p /*x*/ .a`, tape.ROOT), "span#s1")
		testing.expect_value(t, described(t, &md.doc, `/*lead*/p/*c*/[/*c*/class/*c*/=/*c*/"a"/*c*/]/*trail*/`, tape.ROOT), "p#p1")
		testing.expect_value(t, described(t, &md.doc, `p > /*c*/ :nth-child(/*c*/ 2n /*c*/ + /*c*/ 1 /*c*/)`, tape.ROOT), "span#s1")
		testing.expect_value(t, described(t, &md.doc, `p /*x`, tape.ROOT), "p#p1")
		testing.expect_value(t, described(t, &md.doc, `p/*x`, tape.ROOT), "p#p1")
		refused(t, `/*x`, .None, 3)

		// Forgiving `:is()` and `:where()`.
		testing.expect_value(t, described(t, &md.doc, `:is(.a, :bogus)`, tape.ROOT), "p#p1 span#s1")
		testing.expect_value(t, described(t, &md.doc, `:where(:bogus, .b)`, tape.ROOT), "b#b1")
		testing.expect_value(t, described(t, &md.doc, `:is()`, tape.ROOT), "")
		testing.expect_value(t, described(t, &md.doc, `:where( /* empty */ )`, tape.ROOT), "")
		testing.expect_value(t, described(t, &md.doc, `:is(a:not(:bogus), .b)`, tape.ROOT), "b#b1")
		testing.expect_value(t, described(t, &md.doc, `:is(::before, .b)`, tape.ROOT), "b#b1")
		testing.expect_value(t, described(t, &md.doc, `:is(, .b, )`, tape.ROOT), "b#b1")
		testing.expect_value(t, described(t, &md.doc, ":is(\"a\n, .b)", tape.ROOT), "b#b1")
		testing.expect_value(t, described(t, &md.doc, ":is(\"a\\\r\n\", .b)", tape.ROOT), "b#b1")
	}

	// S3-31: Foreign SVG/MathML elements stay case-sensitive under `fold = true`, HTML elements fold,
	// and enumerated HTML attributes (e.g. `type`) fold unless overridden by `s`.
	{
		html_src := `<div><ol id="o1" type="A"><li id="l1"/></ol><svg id="s1" viewBox="0 0 10 10"><linearGradient id="g1"/><foreignObject><div id="d2" class="X"/></foreignObject></svg><math id="m1"><mi id="mi1"/></math></div>`
		md := mock_parse(html_src, html_ns = true)
		defer mock_doc_destroy(&md)
		folded := css.Options{fold = true}

		// SVG element & attribute names stay case-sensitive!
		testing.expect_value(t, described(t, &md.doc, `[viewBox]`, tape.ROOT, folded), "svg#s1")
		testing.expect_value(t, described(t, &md.doc, `[viewbox]`, tape.ROOT, folded), "")
		testing.expect_value(t, described(t, &md.doc, `linearGradient`, tape.ROOT, folded), "linearGradient#g1")
		testing.expect_value(t, described(t, &md.doc, `lineargradient`, tape.ROOT, folded), "")
		// HTML element inside `<foreignObject>` folds again!
		testing.expect_value(t, described(t, &md.doc, `DIV#d2`, tape.ROOT, folded), "div#d2")
		// Built-in `svg|`, `html|`, `math|` namespace selectors work on `.Namespace` facts!
		testing.expect_value(t, described(t, &md.doc, `svg|*`, tape.ROOT, folded), "svg#s1 linearGradient#g1 foreignObject")
		testing.expect_value(t, described(t, &md.doc, `math|mi`, tape.ROOT, folded), "mi#mi1")
		testing.expect_value(t, described(t, &md.doc, `html|ol`, tape.ROOT, folded), "ol#o1")

		// Enumerated HTML attribute `type` matches case-insensitively (`[type="a"]`), NOT with `s` (`[type="a" s]`).
		testing.expect_value(t, described(t, &md.doc, `[type="a"]`, tape.ROOT, folded), "ol#o1")
		testing.expect_value(t, described(t, &md.doc, `[type="a" s]`, tape.ROOT, folded), "")
		testing.expect_value(t, described(t, &md.doc, `[type="A" s]`, tape.ROOT, folded), "ol#o1")
		// Non-CI attribute `class` stays case-sensitive unless `i` flag is set.
		testing.expect_value(t, described(t, &md.doc, `[class="x"]`, tape.ROOT, folded), "")
		testing.expect_value(t, described(t, &md.doc, `[class="x" i]`, tape.ROOT, folded), "div#d2")
	}

	// Document `xmlns:` bindings override built-in `svg`/`xlink` prefix fallbacks in XML,
	// and `same_element_type` distinguishes custom XML namespace URIs even under `fold = true`.
	{
		xml_src := `<root xmlns:svg="urn:custom"><svg:item id="c1"/><item id="s1" xmlns="http://www.w3.org/2000/svg"/></root>`
		md := mock_parse(xml_src)
		defer mock_doc_destroy(&md)
		testing.expect_value(t, described(t, &md.doc, `svg|item`, tape.ROOT), "svg:item#c1")

		xl_src := `<root xmlns:xlink="urn:custom"><child id="x1" xlink:href="u"/></root>`
		md_xl := mock_parse(xl_src)
		defer mock_doc_destroy(&md_xl)
		testing.expect_value(t, described(t, &md_xl.doc, `[xlink|href="u"]`, tape.ROOT), "child#x1")

		ns_src := `<r><a id="a1" xmlns="urn:1"/><a id="a2" xmlns="urn:2"/><a id="a3" xmlns="urn:1"/></r>`
		md_ns := mock_parse(ns_src)
		defer mock_doc_destroy(&md_ns)
		folded := css.Options{fold = true}
		testing.expect_value(t, described(t, &md_ns.doc, `r > :nth-of-type(1)`, tape.ROOT, folded), "a#a1 a#a2")
		testing.expect_value(t, described(t, &md_ns.doc, `r > :nth-of-type(2)`, tape.ROOT, folded), "a#a3")
	}
}
