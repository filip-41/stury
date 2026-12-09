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

	Collect :: struct {
		items: [dynamic]string,
	}
	emit_cb :: proc(ctx: rawptr, out_json: []u8) -> bool {
		c := (^Collect)(ctx)
		append(&c.items, strings.clone(string(out_json)))
		return true
	}

	run_jq :: proc(t: ^testing.T, query_src: string, doc_src: string, spec: stury.Spec) -> [dynamic]string {
		prog, errs := stury.jq_compile(query_src)
		testing.expectf(t, prog != nil && len(errs) == 0, "compile %q: %v", query_src, errs)
		defer stury.jq_destroy(prog)
		col: Collect
		res := stury.jq_run(prog, transmute([]u8)doc_src, spec, emit_cb, &col)
		defer stury.jq_run_result_destroy(&res)
		testing.expectf(t, res.err == .None, "run %q: err=%v msg=%q", query_src, res.err, res.message)
		return col.items
	}

	free_items :: proc(items: ^[dynamic]string) {
		for s in items {
			delete(s)
		}
		delete(items^)
	}

	doc := `<html><body><a class="nav" href="/home">  Home  <span>!</span></a><a class="nav">NoHref</a><p>   </p><br></body></html>`

	// 1. `json{}` produces pup-compatible JSON objects (attrs at top level, tag, direct trimmed text, children omitted when empty).
	{
		items := run_jq(t, `~css("a.nav json{}")`, doc, html.Spec.Html)
		defer free_items(&items)
		testing.expect_value(t, len(items), 2)
		if len(items) == 2 {
			testing.expect_value(t, items[0], `{"class":"nav","href":"/home","tag":"a","text":"Home","children":[{"tag":"span","text":"!"}]}`)
			testing.expect_value(t, items[1], `{"class":"nav","tag":"a","text":"NoHref"}`)
		}
	}

	// Empty whitespace-only element omits `text` and `children`.
	{
		items := run_jq(t, `~css("p json{}")`, doc, html.Spec.Html)
		defer free_items(&items)
		testing.expect_value(t, len(items), 1)
		if len(items) == 1 {
			testing.expect_value(t, items[0], `{"tag":"p"}`)
		}
	}

	// 2. `text{}` emits full element text content.
	{
		items := run_jq(t, `~css("a.nav text{}")`, doc, html.Spec.Html)
		defer free_items(&items)
		testing.expect_value(t, len(items), 2)
		if len(items) == 2 {
			testing.expect_value(t, items[0], `"  Home  !"`)
			testing.expect_value(t, items[1], `"NoHref"`)
		}
	}

	// 3. `attr{href}` emits attribute value and skips elements lacking the attribute.
	{
		items := run_jq(t, `~css("a.nav attr{href}")`, doc, html.Spec.Html)
		defer free_items(&items)
		testing.expect_value(t, len(items), 1)
		if len(items) == 1 {
			testing.expect_value(t, items[0], `"/home"`)
		}
	}

	// 4. `html{}` emits serialized HTML / XML markup.
	{
		items := run_jq(t, `~css("a.nav html{}")`, doc, html.Spec.Html)
		defer free_items(&items)
		testing.expect_value(t, len(items), 2)
		if len(items) == 2 {
			testing.expect_value(t, items[0], `"<a class=\"nav\" href=\"/home\">  Home  <span>!</span></a>"`)
			testing.expect_value(t, items[1], `"<a class=\"nav\">NoHref</a>"`)
		}
	}

	// Void tag in HTML vs self-closing in XML.
	{
		items := run_jq(t, `~css("br html{}")`, doc, html.Spec.Html)
		defer free_items(&items)
		testing.expect_value(t, len(items), 1)
		if len(items) == 1 {
			testing.expect_value(t, items[0], `"<br>"`)
		}
	}
	{
		xdoc := `<root><item id="1"/><item id="2">hi &amp; bye</item></root>`
		items := run_jq(t, `~css("item html{}")`, xdoc, xml.Spec.Xml)
		defer free_items(&items)
		testing.expect_value(t, len(items), 2)
		if len(items) == 2 {
			testing.expect_value(t, items[0], `"<item id=\"1\"/>"`)
			testing.expect_value(t, items[1], `"<item id=\"2\">hi &amp; bye</item>"`)
		}
	}
}

@(test)
css_pup_display_rawtext_and_deep_nesting :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Collect :: struct { items: [dynamic]string }
	emit_cb :: proc(ctx: rawptr, out_json: []u8) -> bool {
		c := (^Collect)(ctx)
		append(&c.items, strings.clone(string(out_json)))
		return true
	}
	free_items :: proc(items: ^[dynamic]string) {
		for s in items { delete(s) }
		delete(items^)
	}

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
			col: Collect
			defer free_items(&col.items)
			res := stury.jq_run(prog, transmute([]u8)doc, html.Spec.Html, emit_cb, &col)
			defer stury.jq_run_result_destroy(&res)
			testing.expect_value(t, res.err, stury.Query_Error.None)
			testing.expect_value(t, len(col.items), 1)
			if len(col.items) == 1 {
				testing.expect_value(t, col.items[0], tc[1])
			}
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

			col: Collect
			defer free_items(&col.items)
			res := stury.jq_run(prog, transmute([]u8)deep, html.Spec.Html, emit_cb, &col)
			defer stury.jq_run_result_destroy(&res)
			testing.expectf(t, res.err == .None, "%s: got %v (%q)", q, res.err, res.message)
			testing.expect_value(t, len(col.items), 1)

			// Tight depth budget fails with `.Exceeded` (never `.No_Memory`).
			col2: Collect
			defer free_items(&col2.items)
			res2 := stury.jq_run(prog, transmute([]u8)deep, html.Spec.Html, emit_cb, &col2, {budget = {depth = 10}})
			defer stury.jq_run_result_destroy(&res2)
			testing.expect_value(t, res2.err, stury.Query_Error.Exceeded)
		}
	}
}
