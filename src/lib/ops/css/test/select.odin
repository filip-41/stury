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
		{":empty", "note mag#b book#d"},
	}
	for c in cases {
		testing.expect_value(t, described(t, &md.doc, c.sel, tape.ROOT), c.want)
	}
}

@(test)
nth_of_s_rejects_non_matching_elements :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	md := mock_parse(BOOK)
	defer mock_doc_destroy(&md)
	// Regression: `position` returns 0 when element fails `of S`; `nth` must reject `p <= 0`.
	testing.expect_value(t, described(t, &md.doc, "lib > :nth-child(even of [lang])", tape.ROOT), "book#c")
	testing.expect_value(t, described(t, &md.doc, "lib > :nth-child(-n+2 of [lang])", tape.ROOT), "book#a book#c")
	testing.expect_value(t, described(t, &md.doc, "lib > :nth-child(0 of [lang])", tape.ROOT), "")
	testing.expect_value(t, described(t, &md.doc, "lib > :nth-child(3n of [lang])", tape.ROOT), "book#d")
	testing.expect_value(t, described(t, &md.doc, "lib > :nth-child(2n-2 of [lang])", tape.ROOT), "book#c")
	testing.expect_value(t, described(t, &md.doc, "lib > :nth-last-child(even of book)", tape.ROOT), "book#c")
	testing.expect_value(t, described(t, &md.doc, "lib > :nth-last-child(-n+2 of [lang])", tape.ROOT), "book#c book#d")
	testing.expect_value(t, described(t, &md.doc, "lib > :nth-child(-n)", tape.ROOT), "")
	testing.expect_value(t, described(t, &md.doc, "lib > :nth-child(0)", tape.ROOT), "")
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

	// Nesting past MAX_NESTING.
	deep := strings.builder_make(context.temp_allocator)
	for _ in 0 ..< css.MAX_NESTING + 1 {
		strings.write_string(&deep, ":not(")
	}
	strings.write_string(&deep, "a")
	for _ in 0 ..< css.MAX_NESTING + 1 {
		strings.write_byte(&deep, ')')
	}
	sel, err := css.compile(strings.to_string(deep))
	css.destroy(&sel)
	f, ok := err.(tape.Fault)
	testing.expect(t, ok && css.Detail(f.detail) == .Nesting)

	// Flat compounds past MAX_COMPOUNDS.
	long := strings.repeat("a ", css.MAX_COMPOUNDS + 1, context.temp_allocator)
	sel, err = css.compile(long)
	css.destroy(&sel)
	f, ok = err.(tape.Fault)
	testing.expect(t, ok && css.Detail(f.detail) == .Nesting)

	// Cumulative compounds across nested `:is(...)` past MAX_COMPOUNDS (closes 32 * 256 loophole).
	half := strings.repeat("a ", 130, context.temp_allocator)
	nested_over := strings.concatenate({half, ":is(", half, "b)"}, context.temp_allocator)
	sel, err = css.compile(nested_over)
	css.destroy(&sel)
	f, ok = err.(tape.Fault)
	testing.expect(t, ok && css.Detail(f.detail) == .Nesting)

	// Inner compound depth before a long tail also obeys cumulative cap.
	tail := strings.repeat(" c", 255, context.temp_allocator)
	head_nested := strings.concatenate({":is(a b)", tail}, context.temp_allocator)
	sel, err = css.compile(head_nested)
	css.destroy(&sel)
	f, ok = err.(tape.Fault)
	testing.expect(t, ok && css.Detail(f.detail) == .Nesting)

	// Exact MAX_COMPOUNDS still compiles cleanly.
	exact := strings.repeat("a ", css.MAX_COMPOUNDS - 1, context.temp_allocator)
	exact = strings.concatenate({exact, "a"}, context.temp_allocator)
	sel, err = css.compile(exact)
	testing.expect_value(t, err, nil)
	css.destroy(&sel)
}

@(test)
backtracking_step_budget_and_cancellation :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	// Build 40 nested `<a>` elements ending in `<b/>` (under `<c>`, no `<d>`).
	// Selector `d a a ... (20x) ... b` triggers C(40, 20) > 1e11 backtracking paths without a step cap.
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

	sel_text := strings.concatenate({"d ", strings.repeat("a ", 20, context.temp_allocator), "b"}, context.temp_allocator)
	sel, cerr := css.compile(sel_text)
	testing.expect_value(t, cerr, nil)
	defer css.destroy(&sel)

	// Explicit tight step budget returns `tape.Exceeded{kind = .Steps}`.
	opts := MOCK_OPTIONS
	opts.budget.steps = 5_000
	found, err := css.select(&md.doc, tape.ROOT, &sel, opts)
	defer css.destroy_found(&found)
	exc, is_exc := err.(tape.Exceeded)
	testing.expect(t, is_exc && exc.kind == .Steps)

	// Cancellation flag aborts cleanly with `tape.Exceeded{kind = .Steps}`.
	cancel_flag := u32(1)
	opts_cancel := MOCK_OPTIONS
	opts_cancel.cancel = &cancel_flag
	found2, err2 := css.select(&md.doc, tape.ROOT, &sel, opts_cancel)
	defer css.destroy_found(&found2)
	exc2, is_exc2 := err2.(tape.Exceeded)
	testing.expect(t, is_exc2 && exc2.kind == .Steps)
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

	// Cancelling large `An+B` coefficients (`|A|, |B| > 10^15`) reduce exactly without saturation.
	testing.expect_value(t, described(t, &md.doc, "lib > :nth-child(1000000000000000000000000000001n-1000000000000000000000000000000)", tape.ROOT), "book#a")
	testing.expect_value(t, described(t, &md.doc, "lib > :nth-child(-1000000000000000000000000000000n+1000000000000000000000000000001)", tape.ROOT), "book#a")
	// `3n - 10^30`: `10^30 mod 3 = 1` -> matches `3k + 2` (2nd and 5th children).
	testing.expect_value(t, described(t, &md.doc, "lib > :nth-child(3n-1000000000000000000000000000000)", tape.ROOT), "mag#b mag#e")
	// `-3n + 10^30`: `10^30 mod 3 = 1` -> matches `3k + 1` (1st and 4th children).
	testing.expect_value(t, described(t, &md.doc, "lib > :nth-child(-3n+1000000000000000000000000000000)", tape.ROOT), "book#a book#d")
	// Multi-quotient Knuth D: `5*(10^30+1) - (5*10^30+3) = 2` and `(5*10^30+7) - 5*(10^30+1) = 2`.
	testing.expect_value(t, described(t, &md.doc, "lib > :nth-child(1000000000000000000000000000001n-5000000000000000000000000000003)", tape.ROOT), "mag#b")
	testing.expect_value(t, described(t, &md.doc, "lib > :nth-child(-1000000000000000000000000000001n+5000000000000000000000000000007)", tape.ROOT), "mag#b")
	// Exact multiple (`rem == 0`): `(10^30)n - 5*10^30` hits `0` then `10^30`, matching nothing.
	testing.expect_value(t, described(t, &md.doc, "lib > :nth-child(1000000000000000000000000000000n-5000000000000000000000000000000)", tape.ROOT), "")
	// Same signs: `(10^30)n + 2` matches only `n = 0` (2nd child); `0n + 10^30` and `(-10^30)n - 10^30` match nothing.
	testing.expect_value(t, described(t, &md.doc, "lib > :nth-child(1000000000000000000000000000000n+2)", tape.ROOT), "mag#b")
	testing.expect_value(t, described(t, &md.doc, "lib > :nth-child(0n+1000000000000000000000000000000)", tape.ROOT), "")
	testing.expect_value(t, described(t, &md.doc, "lib > :nth-child(-1000000000000000000000000000000n-1000000000000000000000000000000)", tape.ROOT), "")
	// Leading zeros stripped before fast/cold threshold.
	testing.expect_value(t, described(t, &md.doc, "lib > :nth-child(00000000000000000002n+00000000000000000001)", tape.ROOT), "book#a book#c mag#e")

	// Heap-allocated > 400-digit cancelling formula exercises dynamic limb buffer and OOM safety.
	zeros := strings.repeat("0", 420, context.temp_allocator)
	huge_sel := strings.concatenate({"lib > :nth-child(1", zeros, "3n-3", zeros, "6)"}, context.temp_allocator)
	// `3*(10^421 + 3) - (3*10^421 + 6) = 3` -> 3rd child (`book#c`).
	testing.expect_value(t, described(t, &md.doc, huge_sel, tape.ROOT), "book#c")
	job := Select_Job{&md.doc, huge_sel}
	sweep := util.sweep_failures(select_with, &job)
	testing.expectf(t, sweep.bad == 0 && sweep.refused > 0, "huge nth OOM sweep: %v", sweep)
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

	sel_last1, err1 := css.compile("a:nth-last-child(1)")
	testing.expect_value(t, err1, nil)
	defer css.destroy(&sel_last1)

	tight_opts := MOCK_OPTIONS
	tight_opts.budget.steps = 700
	found1, e1 := css.select(&md.doc, tape.ROOT, &sel_last1, tight_opts)
	defer css.destroy_found(&found1)
	exc1, is_exc1 := e1.(tape.Exceeded)
	testing.expect(t, is_exc1 && exc1.kind == .Steps)

	sel_last_odd, err1b := css.compile("a:nth-last-child(2n+1)")
	testing.expect_value(t, err1b, nil)
	defer css.destroy(&sel_last_odd)

	opts := MOCK_OPTIONS
	opts.budget.steps = 2_000
	found1b, e1b := css.select(&md.doc, tape.ROOT, &sel_last_odd, opts)
	defer css.destroy_found(&found1b)
	exc1b, is_exc1b := e1b.(tape.Exceeded)
	testing.expect(t, is_exc1b && exc1b.kind == .Steps)

	// `a:nth-of-type(500)` scans O(N^2) preceding siblings -> also trips tight budget.
	sel_type, err2 := css.compile("a:nth-of-type(500)")
	testing.expect_value(t, err2, nil)
	defer css.destroy(&sel_type)

	found2, e2 := css.select(&md.doc, tape.ROOT, &sel_type, opts)
	defer css.destroy_found(&found2)
	exc2, is_exc2 := e2.(tape.Exceeded)
	testing.expect(t, is_exc2 && exc2.kind == .Steps)

	// Wide `group_index` rescan: 500 alternating `<a/><b/>` siblings matched by `*` with paths enabled.
	b2 := strings.builder_make(context.temp_allocator)
	strings.write_string(&b2, "<r>")
	for _ in 0 ..< 500 {
		strings.write_string(&b2, "<a/><b/>")
	}
	strings.write_string(&b2, "</r>")
	md2 := mock_parse(strings.to_string(b2))
	defer mock_doc_destroy(&md2)

	sel_all, err3 := css.compile("r > *")
	testing.expect_value(t, err3, nil)
	defer css.destroy(&sel_all)

	found3, e3 := css.select(&md2.doc, tape.ROOT, &sel_all, opts)
	defer css.destroy_found(&found3)
	exc3, is_exc3 := e3.(tape.Exceeded)
	testing.expect(t, is_exc3 && exc3.kind == .Steps)
}

@(test)
type_selectors_compare_names_of_every_length :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	xml := `<r><ab id="1"/><abc id="2"/><abcdefgh id="3"/><abcdefghi id="4"/><abcdefghj id="5"/><x id="6"/></r>`
	testing.expect_value(t, matched(t, xml, "ab"), "ab#1")
	testing.expect_value(t, matched(t, xml, "abc"), "abc#2")
	testing.expect_value(t, matched(t, xml, "abcdefgh"), "abcdefgh#3")
	testing.expect_value(t, matched(t, xml, "abcdefghi"), "abcdefghi#4")
	testing.expect_value(t, matched(t, xml, "abcdefghj"), "abcdefghj#5")
	testing.expect_value(t, matched(t, xml, "abcdefg"), "")
	testing.expect_value(t, matched(t, xml, "abcdefghk"), "")
	testing.expect_value(t, matched(t, xml, "x, ab"), "ab#1 x#6")
	// A name too near the end of the source for a word load.
	testing.expect_value(t, matched(t, "<ab/>", "ab"), "ab")
	testing.expect_value(t, matched(t, "<ab/>", "abc"), "")
}

// Container keys (`[1, 2]` / `{"k": 3}`) inside an `.Object` must advance past their subtree in both
// `next_element` and `ancestors_have_partial` without misinterpreting key children as element values.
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
	found, serr := css.select(&md.doc, tape.ROOT, &sel, opts)
	defer css.destroy_found(&found)
	exc, is_exc := serr.(tape.Exceeded)
	testing.expectf(t, is_exc && exc.kind == .Steps, "expected Steps exceeded on deep chain, got %v", serr)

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

	sel_c, e2 := css.compile("c")
	testing.expect_value(t, e2, nil)
	defer css.destroy(&sel_c)

	tight := MOCK_OPTIONS
	tight.budget.steps = 100
	f_tight, e_tight := css.select(&md.doc, from_b, &sel_c, tight)
	defer css.destroy_found(&f_tight)
	exc, is_exc := e_tight.(tape.Exceeded)
	testing.expectf(t, is_exc && exc.kind == .Steps, "expected Steps exceeded in start(), got %v", e_tight)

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

		// Explicit `Options.namespaces` maps selector prefix `p` to `urn:a` regardless of document prefix `a:`.
		ns_bindings := [?]css.Namespace_Binding{{prefix = "p", uri = "urn:a"}, {prefix = "d", uri = "urn:def"}}
		ns_opts := css.Options{namespaces = ns_bindings[:]}
		testing.expect_value(t, described(t, &md.doc, `p|item`, tape.ROOT, ns_opts), "a:item#a1")
		testing.expect_value(t, described(t, &md.doc, `d|item`, tape.ROOT, ns_opts), "item#d1")
		testing.expect_value(t, described(t, &md.doc, `[p|k="2"]`, tape.ROOT, ns_opts), "a:item#a1")
		testing.expect_value(t, described(t, &md.doc, `[*|k]`, tape.ROOT), "item#d1 a:item#a1 item#n1")
		testing.expect_value(t, described(t, &md.doc, `[|k]`, tape.ROOT), "item#d1 item#n1")
		testing.expect_value(t, described(t, &md.doc, `[xlink|href="u1"]`, tape.ROOT), "item#d1")
		testing.expect_value(t, described(t, &md.doc, `[a|k="2"]`, tape.ROOT), "a:item#a1")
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

		// Forgiving `:is()` and `:where()`.
		testing.expect_value(t, described(t, &md.doc, `:is(.a, :bogus)`, tape.ROOT), "p#p1 span#s1")
		testing.expect_value(t, described(t, &md.doc, `:where(:bogus, .b)`, tape.ROOT), "b#b1")
		testing.expect_value(t, described(t, &md.doc, `:is()`, tape.ROOT), "")
		testing.expect_value(t, described(t, &md.doc, `:where( /* empty */ )`, tape.ROOT), "")
		testing.expect_value(t, described(t, &md.doc, `:is(a:not(:bogus), .b)`, tape.ROOT), "b#b1")
		testing.expect_value(t, described(t, &md.doc, `:is(::before, .b)`, tape.ROOT), "b#b1")
		testing.expect_value(t, described(t, &md.doc, `:is(, .b, )`, tape.ROOT), "b#b1")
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
}
