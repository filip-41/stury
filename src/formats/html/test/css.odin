// CSS selectors over built HTML documents: element/attribute case folding, foreign camelCase, combinators, :has/:not/:is, paths.
package html_tests

import "core:strings"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/ops/css"
import "stury:testkit"

@(private = "file")
PAGE :: `<!DOCTYPE html><HTML lang=en><BODY><MAIN id="main" class="page active"><SECTION id="s1" class="card featured"><H1>Heading</H1><P data-tag="alpha beta" lang="en-US">First <A HREF="/x">link</A></P></SECTION><SECTION id="s2" class="card"><P lang="fr">Second</P></SECTION><SVG viewBox="0 0 10 10"><foreignObject><DIV id="inner">hi</DIV></foreignObject><clipPath id="cp"/></SVG></MAIN></BODY></HTML>`

@(private = "file")
matched :: proc(t: ^testing.T, doc: ^tape.Document, selector: string, from := tape.ROOT, loc := #caller_location) -> string {
	sel, serr := css.compile(selector, context.temp_allocator)
	if !testing.expectf(t, serr == nil, "%q: %v", selector, serr, loc = loc) {
		return ""
	}
	defer css.destroy(&sel)
	found, ferr := css.select(doc, from, &sel, {fold = true}, context.temp_allocator)
	testing.expectf(t, ferr == nil, "%v", ferr, loc = loc)
	defer css.destroy_found(&found)
	b := strings.builder_make(context.temp_allocator)
	for m, idx in found.matches {
		if idx > 0 {
			strings.write_byte(&b, ' ')
		}
		strings.write_string(&b, testkit.scalar_text(doc, m.value - 1))
		if id, has := testkit.attribute_value(doc, m.value, "id"); has {
			strings.write_byte(&b, '#')
			strings.write_string(&b, id)
		}
	}
	return strings.to_string(b)
}

@(test)
css_selectors_fold_html_names_and_match_tree :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	doc, ok := built(t, PAGE, .Html)
	if !ok {
		return
	}
	testing.expect_value(t, matched(t, &doc, "P"), "p p")
	testing.expect_value(t, matched(t, &doc, "SECTION.featured > p a[href]"), "a")
	testing.expect_value(t, matched(t, &doc, "#main > section"), "section#s1 section#s2")
	testing.expect_value(t, matched(t, &doc, `.card:not(.featured)`), "section#s2")
	testing.expect_value(t, matched(t, &doc, `:is(h1, clipPath, #inner)`), "h1 div#inner clipPath#cp")
	testing.expect_value(t, matched(t, &doc, `clippath`), "")
	testing.expect_value(t, matched(t, &doc, `section:has(a)`), "section#s1")
	testing.expect_value(t, matched(t, &doc, `p[lang|=en]`), "p")
	testing.expect_value(t, matched(t, &doc, `p[data-tag~=beta]`), "p")
	testing.expect_value(t, matched(t, &doc, `svg[viewBox]`), "svg")
	testing.expect_value(t, matched(t, &doc, `svg[viewbox]`), "")
	testing.expect_value(t, matched(t, &doc, `section + section`), "section#s2")
	testing.expect_value(t, matched(t, &doc, `section:nth-child(2)`), "section#s2")
}

@(test)
css_select_from_subtree_and_steps :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	doc, ok := built(t, PAGE, .Html)
	if !ok {
		return
	}
	sel1, _ := css.compile("#s2")
	defer css.destroy(&sel1)
	f1, _ := css.select(&doc, tape.ROOT, &sel1, {fold = true})
	defer css.destroy_found(&f1)
	if !testing.expect_value(t, len(f1.matches), 1) {
		return
	}
	sub := f1.matches[0].value
	sel2, _ := css.compile("p")
	defer css.destroy(&sel2)
	f2, err := css.select(&doc, sub, &sel2, {fold = true})
	defer css.destroy_found(&f2)
	testing.expect_value(t, err, nil)
	if testing.expect_value(t, len(f2.matches), 1) {
		steps := css.steps_of(&f2, f2.matches[0])
		testing.expect_value(t, len(steps), 1)
		testing.expect_value(t, testkit.scalar_text(&doc, steps[0].key), "p")
	}
}
