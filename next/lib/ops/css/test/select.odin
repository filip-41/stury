// Selectors compiled and matched over XML documents: each family, the case rules, scoping to a node, the paths of the
// elements found, and the faults a selector compiles to.
package css_tests

import "base:runtime"
import "core:strings"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/ops/build"
import "stury:lib/ops/css"
import "stury:testkit"
import "stury:xml"

@(private)
OPTIONS :: css.Options {
	attribute = xml.attribute,
}

@(private)
document :: proc(t: ^testing.T, text: string, loc := #caller_location) -> (doc: tape.Document, ok: bool) {
	d, err := xml.build(transmute([]u8)text, .Xml, {}, context.temp_allocator)
	testing.expectf(t, err == nil, "%v", err, loc = loc)
	return d, err == nil
}

// The elements `selector` selects below node `from` of `doc`, as their names with `#` and their id when they have one.
@(private)
described :: proc(t: ^testing.T, doc: ^tape.Document, selector: string, from: tape.Node_Index, opts := OPTIONS, loc := #caller_location) -> string {
	sel, err := css.compile(selector)
	if !testing.expectf(t, err == nil, "%q: %v", selector, err, loc = loc) {
		return ""
	}
	defer css.destroy(&sel)
	found, e := css.select(doc, from, &sel, opts)
	testing.expectf(t, e == nil, "%v", e, loc = loc)
	defer css.destroy_found(&found)
	b := strings.builder_make(context.temp_allocator)
	for match, i in found.matches {
		if i > 0 {
			strings.write_byte(&b, ' ')
		}
		strings.write_string(&b, testkit.token_text(doc, doc.nodes[match.value - 1]))
		for f in tape.facts_of(doc, match.value) {
			if f.kind != .Attribute {
				continue
			}
			name, value := xml.attribute(doc, f)
			if testkit.token_text(doc, name) == "id" {
				strings.write_byte(&b, '#')
				strings.write_string(&b, testkit.token_text(doc, value))
			}
		}
	}
	return strings.to_string(b)
}

// The elements `selector` matches in `text`.
@(private)
matched :: proc(t: ^testing.T, text, selector: string, opts := OPTIONS, loc := #caller_location) -> string {
	doc, ok := document(t, text, loc)
	if !ok {
		return ""
	}
	return described(t, &doc, selector, tape.ROOT, opts, loc)
}

// The fault `selector` compiles to: its detail, `.None` for a selector cut short, and its byte offset.
@(private)
refused :: proc(t: ^testing.T, selector: string, detail: css.Detail, at: u64, loc := #caller_location) {
	sel, err := css.compile(selector)
	defer css.destroy(&sel)
	f, ok := err.(tape.Fault)
	if !testing.expectf(t, ok, "%q compiled: %v", selector, err, loc = loc) {
		return
	}
	kind := tape.Fault_Kind.Truncated if detail == .None else .Bad_Char
	testing.expectf(t, f.kind == kind && css.Detail(f.detail) == detail && f.at == at, "%q: %v", selector, f, loc = loc)
}

@(private)
BOOK :: `<lib><book id="a" lang="en-GB" class="new  old"><title>A</title><note/></book><mag id="b"/><book id="c" lang="en"><title>C</title></book><book id="d" lang="fr" data-x="a b"/><!--c--><mag id="e">text</mag></lib>`

@(test)
book_selectors :: proc(t: ^testing.T) {
	testkit.deadline(t)
	doc, ok := document(t, BOOK)
	if !ok {
		return
	}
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
		testing.expect_value(t, described(t, &doc, c.sel, tape.ROOT), c.want)
	}
}

@(test)
text_is_no_element :: proc(t: ^testing.T) {
	testkit.deadline(t)
	text := `<p>one<b>two</b>three<i/>four</p>`
	testing.expect_value(t, matched(t, text, "p > *"), "b i")
	testing.expect_value(t, matched(t, text, "b + i"), "i")
	testing.expect_value(t, matched(t, text, "b:first-child, i:last-child"), "b i")
	testing.expect_value(t, matched(t, text, "p:empty, i:empty"), "i")
}

@(test)
names_fold_when_the_options_say_so :: proc(t: ^testing.T) {
	testkit.deadline(t)
	text := `<DIV ID="x" Class="Big"><P>a</P><svg viewBox="0 0 1 1"><foreignObject/></svg></DIV>`
	folded := OPTIONS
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
a_select_reaches_inside_its_node :: proc(t: ^testing.T) {
	testkit.deadline(t)
	doc, ok := document(t, BOOK)
	if !ok {
		return
	}
	first, _ := css.compile("#c")
	defer css.destroy(&first)
	found, err := css.select(&doc, tape.ROOT, &first, OPTIONS)
	defer css.destroy_found(&found)
	if !testing.expect_value(t, err, nil) || !testing.expect_value(t, len(found.matches), 1) {
		return
	}
	inside := found.matches[0].value
	testing.expect_value(t, described(t, &doc, "*", inside), "title")
	testing.expect_value(t, described(t, &doc, "lib > book > title", inside), "title")
	testing.expect_value(t, described(t, &doc, "book", inside), "")
	testing.expect_value(t, described(t, &doc, "title:only-child", inside + 1), "")
}

@(test)
a_node_that_holds_no_element_has_no_matches :: proc(t: ^testing.T) {
	testkit.deadline(t)
	doc, ok := document(t, `<a>text<b/></a>`)
	if !ok {
		return
	}
	testing.expect_value(t, described(t, &doc, "*", 2), "b")
	testing.expect_value(t, described(t, &doc, "*", 2 + tape.Node_Index(doc.nodes[2].n) - 1), "")
	testing.expect_value(t, described(t, &doc, "a", tape.ROOT), "a")
	// The key of a member is no element's value.
	testing.expect_value(t, described(t, &doc, "*", 1), "")
}

@(test)
text_members_are_skipped_in_the_chain_and_the_counts :: proc(t: ^testing.T) {
	testkit.deadline(t)
	testing.expect_value(t, matched(t, `<r>x<a/>y<a/>z</r>`, "a:nth-child(2)"), "a")
	testing.expect_value(t, matched(t, `<r>x<a/>y<a/>z</r>`, "a + a"), "a")
}

// The path of each match, as the names and the places among repeated names a selector's result gives.
@(private)
paths :: proc(t: ^testing.T, text, selector: string, loc := #caller_location) -> string {
	doc, ok := document(t, text, loc)
	if !ok {
		return ""
	}
	sel, err := css.compile(selector)
	if !testing.expectf(t, err == nil, "%q: %v", selector, err, loc = loc) {
		return ""
	}
	defer css.destroy(&sel)
	found, e := css.select(&doc, tape.ROOT, &sel, OPTIONS)
	testing.expect_value(t, e, nil, loc = loc)
	defer css.destroy_found(&found)
	b := strings.builder_make(context.temp_allocator)
	for match, i in found.matches {
		if i > 0 {
			strings.write_byte(&b, ' ')
		}
		for step in css.steps_of(&found, match) {
			strings.write_byte(&b, '/')
			strings.write_string(&b, testkit.token_text(&doc, doc.nodes[step.key]))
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
paths_count_the_members_of_a_repeated_name :: proc(t: ^testing.T) {
	testkit.deadline(t)
	testing.expect_value(t, paths(t, BOOK, "title"), "/lib/book[0]/title /lib/book[1]/title")
	testing.expect_value(t, paths(t, BOOK, "mag, #c > title"), "/lib/mag[0] /lib/book[1]/title /lib/mag[1]")
	testing.expect_value(t, paths(t, BOOK, ":root"), "/lib")
	testing.expect_value(t, paths(t, `<r><a/><b/><a/><a/></r>`, "a:last-child, b"), "/r/b /r/a[2]")
	testing.expect_value(t, paths(t, `<r><a/><b/><a/><a/></r>`, "a"), "/r/a[0] /r/a[1] /r/a[2]")
}

@(test)
paths_through_long_runs_of_siblings :: proc(t: ^testing.T) {
	testkit.deadline(t)
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "<r>")
	for _ in 0 ..< 2000 {
		strings.write_string(&b, "<i><j/><k/><j/></i><o/>")
	}
	strings.write_string(&b, "</r>")
	doc, ok := document(t, strings.to_string(b))
	if !ok {
		return
	}
	sel, _ := css.compile("j + k + j")
	defer css.destroy(&sel)
	found, err := css.select(&doc, tape.ROOT, &sel, OPTIONS)
	defer css.destroy_found(&found)
	testing.expect_value(t, err, nil)
	if testing.expect_value(t, len(found.matches), 2000) {
		last := css.steps_of(&found, found.matches[1999])
		testing.expect_value(t, len(last), 3)
		testing.expect_value(t, last[1].index, 1999)
		testing.expect_value(t, last[2].index, 1)
	}
}

@(test)
faults_say_where_and_why :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for tc in ([?]struct { sel: string, detail: css.Detail, at: u64 }{
		{"", .None, 0}, {"a,", .None, 2}, {"a >", .None, 3}, {"a[b", .None, 3},
		{"a[b=]", .Syntax, 4}, {"a[b=c x]", .Syntax, 6}, {"a:hover", .Pseudo_Class, 1},
		{"a:is(b):focus-within", .Pseudo_Class, 7}, {"p:nth-child(2n+)", .Syntax, 15},
		{"p::before", .Pseudo_Element, 1}, {"p:first-line", .Pseudo_Element, 1},
		{"svg|a", .Namespace, 0}, {"*|a", .Namespace, 0}, {"[svg|href]", .Namespace, 1},
		{"a::", .Pseudo_Element, 1}, {"#1a", .Syntax, 1}, {"a)", .Syntax, 1}, {":has()", .Syntax, 5},
	}) {
		refused(t, tc.sel, tc.detail, tc.at)
	}
}

@(test)
nesting_and_compound_counts_are_bounded :: proc(t: ^testing.T) {
	testkit.deadline(t)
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
	testing.expect(t, ok && css.Detail(f.detail) == .Nesting, "a nesting past the limit compiles")
	long := strings.repeat("a ", css.MAX_COMPOUNDS + 1, context.temp_allocator)
	sel, err = css.compile(long)
	css.destroy(&sel)
	f, ok = err.(tape.Fault)
	testing.expect(t, ok && css.Detail(f.detail) == .Nesting, "a complex past the limit compiles")
}

@(private)
Select_Job :: struct {
	doc:      ^tape.Document,
	selector: string,
}

@(private)
select_with :: proc(data: rawptr, allocator: runtime.Allocator) {
	job := (^Select_Job)(data)
	sel, err := css.compile(job.selector, allocator)
	defer css.destroy(&sel)
	if err != nil {
		return
	}
	found, e := css.select(job.doc, tape.ROOT, &sel, OPTIONS, allocator)
	if e == nil {
		css.destroy_found(&found)
	}
}

@(test)
a_refused_allocation_leaves_nothing_behind :: proc(t: ^testing.T) {
	testkit.deadline(t)
	doc, ok := document(t, BOOK)
	if !ok {
		return
	}
	for selector in ([]string{"book:has(> title), lib > :nth-last-child(2 of [id])", "#a ~ * title"}) {
		job := Select_Job{&doc, selector}
		sweep := testkit.sweep_failures(select_with, &job)
		testing.expectf(t, sweep.bad == 0 && sweep.refused > 0, "%q: %v", selector, sweep)
	}
}

@(test)
nil_attribute_reader_does_not_crash :: proc(t: ^testing.T) {
	testkit.deadline(t)
	doc, ok := document(t, `<root><a id="1"/><b/></root>`)
	if !ok {
		return
	}
	sel, err := css.compile("a[id]")
	testing.expect(t, err == nil)
	defer css.destroy(&sel)
	found, serr := css.select(&doc, tape.ROOT, &sel, {})
	testing.expect(t, serr == nil)
	defer css.destroy_found(&found)
	testing.expect_value(t, len(found.matches), 0)
	testing.expect(t, !found.partial)
}

@(test)
of_type_respects_fold_option :: proc(t: ^testing.T) {
	testkit.deadline(t)
	doc, ok := document(t, `<root><DIV id="1"/><div id="2"/><span id="3"/><DIV id="4"/></root>`)
	if !ok {
		return
	}
	fold_opts := css.Options{attribute = xml.attribute, fold = true}
	testing.expect_value(t, described(t, &doc, "div:nth-of-type(2)", tape.ROOT, fold_opts), "div#2")
	testing.expect_value(t, described(t, &doc, "div:first-of-type", tape.ROOT, fold_opts), "DIV#1")
	testing.expect_value(t, described(t, &doc, "div:last-of-type", tape.ROOT, fold_opts), "DIV#4")
}

@(test)
partial_document_sets_found_partial_flag :: proc(t: ^testing.T) {
	testkit.deadline(t)
	doc, ok := document(t, `<root><a id="1"/></root>`)
	if !ok {
		return
	}
	part: tape.Partial
	doc.partial = &part
	sel, err := css.compile("a")
	testing.expect(t, err == nil)
	defer css.destroy(&sel)
	found, serr := css.select(&doc, tape.ROOT, &sel, OPTIONS)
	testing.expect(t, serr == nil)
	defer css.destroy_found(&found)
	testing.expect(t, found.partial)
	testing.expect_value(t, len(found.matches), 0)
}

@(test)
cut_doc_is_partial_and_borrowed_query_doc_is_complete :: proc(t: ^testing.T) {
	testkit.deadline(t)
	doc, ok := document(t, `<root><DIV id="1"/><div id="2"/><DIV id="3"/></root>`)
	if !ok {
		return
	}
	// A `.Cut` document with `doc.partial == nil` must report `found.partial = true`.
	cut_doc := doc
	cut_doc.flags += {.Cut}
	sel, err := css.compile("div")
	testing.expect(t, err == nil)
	defer css.destroy(&sel)
	cut_found, cerr := css.select(&cut_doc, tape.ROOT, &sel, {attribute = xml.attribute, fold = true})
	testing.expect(t, cerr == nil)
	defer css.destroy_found(&cut_found)
	testing.expect(t, cut_found.partial)

	// A complete `build.query` result (`.Borrowed` with `doc.partial != nil` and no `CONTAINER_PARTIAL`) selects normally.
	paths := [][]tape.Step{{tape.Name("root")}}
	dm, derr := tape.demand_of(paths)
	testing.expect(t, derr == nil)
	defer tape.destroy(&dm)
	qdoc, qerr := build.query({&doc, nil}, &dm)
	testing.expect(t, qerr == nil)
	defer tape.destroy(&qdoc)
	qfound, qserr := css.select(&qdoc, tape.ROOT, &sel, {attribute = xml.attribute, fold = true})
	testing.expect(t, qserr == nil)
	defer css.destroy_found(&qfound)
	testing.expect(t, !qfound.partial)
	testing.expect_value(t, len(qfound.matches), 3)
	// Folded group indices must treat `<DIV>` and `<div>` as one sibling group (0, 1, 2).
	for m, i in qfound.matches {
		steps := qfound.steps[m.lo:][:m.n]
		testing.expect_value(t, steps[len(steps) - 1].index, i32(i))
	}
}

@(test)
nth_of_s_and_has_multi_sibling_and_escapes_regressions :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	doc, ok := document(t, BOOK)
	if !ok {
		return
	}
	// `:nth-child(... of S)` must reject non-matching elements when `p == 0`.
	testing.expect_value(t, described(t, &doc, "lib > :nth-child(even of [lang])", tape.ROOT), "book#c")
	testing.expect_value(t, described(t, &doc, "lib > :nth-child(-n+2 of [lang])", tape.ROOT), "book#a book#c")
	testing.expect_value(t, described(t, &doc, "lib > :nth-child(0 of [lang])", tape.ROOT), "")
	testing.expect_value(t, described(t, &doc, "lib > :nth-last-child(even of book)", tape.ROOT), "book#c")

	// Multi-sibling relative `:has(+ ...)`.
	sibs := `<r><a id="1"/><b id="2"/><c id="3"><d id="4"/></c><a id="5"/><x id="6"/><b id="7"/><c id="8"/></r>`
	testing.expect_value(t, matched(t, sibs, "a:has(+ b + c)"), "a#1")
	testing.expect_value(t, matched(t, sibs, "a:has(+ b ~ c)"), "a#1")
	testing.expect_value(t, matched(t, sibs, "a:has(+ b + c > d)"), "a#1")
	testing.expect_value(t, matched(t, sibs, "b:has(+ c > d)"), "b#2")

	// Escaped pseudo-classes, lexical boundaries, namespace offsets, and nested `:has`.
	testing.expect_value(t, described(t, &doc, `:\72 oot`, tape.ROOT), "lib")
	testing.expect_value(t, described(t, &doc, `book:n\6f t(#a, #d)`, tape.ROOT), "book#c")
	refused(t, `:nth-child(2n+1 of\61)`, .Syntax, 16)
	refused(t, `[lang="en" i\61]`, .Syntax, 11)
	refused(t, `[  svg|href]`, .Namespace, 3)
	refused(t, `[|=a]`, .Syntax, 1)
	refused(t, `[*=a]`, .Syntax, 1)
	refused(t, `a:has(:has(b))`, .Syntax, 6)

	// Cumulative compound depth cap across nested lists.
	half := strings.repeat("a ", 130, context.temp_allocator)
	nested_over := strings.concatenate({half, ":is(", half, "b)"}, context.temp_allocator)
	sel_over, err_over := css.compile(nested_over)
	css.destroy(&sel_over)
	fo, f_ok := err_over.(tape.Fault)
	testing.expect(t, f_ok && css.Detail(fo.detail) == .Nesting)

	// Step budget stops exponential backtracking cleanly.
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
	bdoc, bok := document(t, strings.to_string(b))
	if !bok {
		return
	}
	bsel, berr := css.compile(strings.concatenate({"d ", strings.repeat("a ", 20, context.temp_allocator), "b"}, context.temp_allocator))
	testing.expect_value(t, berr, nil)
	defer css.destroy(&bsel)
	opts := OPTIONS
	opts.budget.steps = 5_000
	bfound, bserr := css.select(&bdoc, tape.ROOT, &bsel, opts)
	defer css.destroy_found(&bfound)
	exc, is_exc := bserr.(tape.Exceeded)
	testing.expect(t, is_exc && exc.kind == .Steps)

	// Non-object `.Array` / `NO_NODE` container safety.
	arr_nodes := [?]tape.Node{
		{lo = 0, n = 3, kind = .Array, role = .Value, spelling = 2},
		{lo = 1, n = 1, kind = .Number, role = .Value},
		{lo = 3, n = 1, kind = .Number, role = .Value},
	}
	arr_doc := tape.Document{src = transmute([]u8)string("[1,2]"), nodes = arr_nodes[:]}
	star, _ := css.compile("*")
	defer css.destroy(&star)
	for from in ([]tape.Node_Index{0, 1, tape.NO_NODE}) {
		af, aerr := css.select(&arr_doc, from, &star, OPTIONS)
		testing.expect_value(t, aerr, nil)
		testing.expect_value(t, len(af.matches), 0)
		css.destroy_found(&af)
	}
}
