package stury_tests

import "core:strings"
import "core:testing"
import "stury:formats/html"
import "stury:stury"
import "stury:testkit"
import "stury:formats/xml"

@(test)
css_pup_display_functions :: proc(t: ^testing.T) {
	testkit.deadline(t)

	expect_css_jq :: proc(t: ^testing.T, query_src, doc_src: string, spec: stury.Spec, want: []string, loc := #caller_location) {
		prog, errs := stury.jq_compile(query_src)
		testing.expectf(t, prog != nil && len(errs) == 0, "compile %q: %v", query_src, errs, loc = loc)
		defer stury.jq_destroy(prog)
		col: Test_Collect
		defer test_collect_destroy(&col)
		res := stury.jq_run(prog, transmute([]u8)doc_src, spec, test_emit, &col)
		defer stury.jq_run_result_destroy(&res)
		testing.expectf(t, res.err == .None, "run %q: err=%v msg=%q", query_src, res.err, res.message, loc = loc)
		assert_items_equal(t, col.items[:], want, loc = loc)
	}

	doc := `<html><body><a class="nav" href="/home">  Home  <span>!</span></a><a class="nav">NoHref</a><p>   </p><br></body></html>`
	expect_css_jq(t, `~css("a.nav json{}")`, doc, html.Spec.Html, {
		`{"class":"nav","href":"/home","tag":"a","text":"Home","children":[{"tag":"span","text":"!"}]}`,
		`{"class":"nav","tag":"a","text":"NoHref"}`,
	})
	expect_css_jq(t, `~css("p json{}")`, doc, html.Spec.Html, {`{"tag":"p"}`})
	expect_css_jq(t, `~css("a.nav text{}")`, doc, html.Spec.Html, {`"  Home  !"`, `"NoHref"`})
	expect_css_jq(t, `~css("a.nav attr{href}")`, doc, html.Spec.Html, {`"/home"`})
	expect_css_jq(t, `~css("a.nav html{}")`, doc, html.Spec.Html, {
		`"<a class=\"nav\" href=\"/home\">  Home  <span>!</span></a>"`,
		`"<a class=\"nav\">NoHref</a>"`,
	})
	expect_css_jq(t, `~css("br html{}")`, doc, html.Spec.Html, {`"<br>"`})
	expect_css_jq(t, `~css("item html{}")`, `<root><item id="1"/><item id="2">hi &amp; bye</item></root>`, xml.Spec.Xml, {
		`"<item id=\"1\"/>"`,
		`"<item id=\"2\">hi &amp; bye</item>"`,
	})
}

@(test)
css_pup_display_rawtext_and_deep_nesting :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Rawtext `<script>` / `<style>` contents are NOT entity-escaped in `html{}`.
	{
		doc := `<html><head><style>.a > .b { content: "x&y"; }</style><script>if (a < b && c > d) {}</script></head></html>`
		for tc in ([][2]string{
			{`~css("script html{}")`, `"<script>if (a < b && c > d) {}</script>"`},
			{`~css("style html{}")`, `"<style>.a > .b { content: \"x&y\"; }</style>"`},
		}) {
			prog, errs := stury.jq_compile(tc[0])
			testing.expectf(t, prog != nil && len(errs) == 0, "%v", errs)
			defer stury.jq_destroy(prog)
			col: Test_Collect
			defer test_collect_destroy(&col)
			res := stury.jq_run(prog, transmute([]u8)doc, html.Spec.Html, test_emit, &col)
			defer stury.jq_run_result_destroy(&res)
			testing.expect_value(t, res.err, stury.Query_Error.None)
			assert_items_equal(t, col.items[:], {tc[1]})
		}
	}

	// 2. Deep nesting (> 512) succeeds iteratively in both `json{}` and `html{}`, and honors depth budget.
	{
		b := strings.builder_make()
		defer strings.builder_destroy(&b)
		strings.write_string(&b, `<html><body><div class="top">`)
		for _ in 0 ..< 600 { strings.write_string(&b, "<div>") }
		strings.write_string(&b, "leaf")
		for _ in 0 ..< 600 { strings.write_string(&b, "</div>") }
		strings.write_string(&b, "</div></body></html>")
		deep := strings.to_string(b)

		for q in ([]string{`~css("div.top json{}")`, `~css("div.top html{}")`}) {
			prog, errs := stury.jq_compile(q)
			testing.expectf(t, prog != nil && len(errs) == 0, "%v", errs)
			defer stury.jq_destroy(prog)

			col: Test_Collect
			defer test_collect_destroy(&col)
			res := stury.jq_run(prog, transmute([]u8)deep, html.Spec.Html, test_emit, &col)
			defer stury.jq_run_result_destroy(&res)
			testing.expectf(t, res.err == .None, "%s: got %v (%q)", q, res.err, res.message)
			testing.expect_value(t, len(col.items), 1)

			// Tight depth budget fails with `.Exceeded` (never `.No_Memory`).
			col2: Test_Collect
			defer test_collect_destroy(&col2)
			res2 := stury.jq_run(prog, transmute([]u8)deep, html.Spec.Html, test_emit, &col2, {budget = {depth = 10}})
			defer stury.jq_run_result_destroy(&res2)
			testing.expect_value(t, res2.err, stury.Query_Error.Exceeded)
		}
	}
}
